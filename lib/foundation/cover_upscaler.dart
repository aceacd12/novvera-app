import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'dart:math' show max, min;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show WidgetsBinding;
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';
import 'package:image/image.dart' as imgpkg;
import 'package:novvera/foundation/app.dart';
import 'package:novvera/foundation/log.dart';
import 'package:novvera/network/images.dart';

/// 封面/插画超分服务：Real-CUGAN 两级模型（2x 快档 + 4x 高清档，均内置）。
///
/// 渐进策略：原图立即显示（低延时）→ 后台 2x（列表瓦片，快档）→
/// 详情页/大图按需 4x（终档，4K 级），每级完成通过 [version] 通知 UI
/// 即时热替换。推理分块进行（峰值内存与倍率无关，真机已验证不触发
/// 内存保护）。抓图走 AppDio（带 cookie 与 CF 处理）。
class CoverUpscaler {
  CoverUpscaler._();
  static final CoverUpscaler instance = CoverUpscaler._();

  static const _model2xAsset = 'assets/models/rcugan_pro_2x.onnx';
  static const _srDirName = 'covers_sr';
  static const _maxCacheFiles = 500;

  OrtSession? _session2x;
  final _pending = <String>{};
  final _done = <String>{};
  final _queue = <(String, int, String?, String?)>[];
  bool _draining = false;

  /// 每完成一张 +1；UI 层可用 [versionOf] 精确监听单个 URL，避免整页重绘。
  final ValueNotifier<int> version = ValueNotifier(0);

  final Map<String, ValueNotifier<int>> _urlVersions = {};

  /// 某个封面 URL 专属的完成通知器：只有该 URL 的 SR 落盘才触发重建。
  ValueNotifier<int> versionOf(String coverUrl) =>
      _urlVersions.putIfAbsent(coverUrl, () => ValueNotifier<int>(0));

  // ---- 可见性驱动调度：可见优先 + 静止边界向下预取 N 张 ----
  /// 静止时最后一张可见图往下最多预取的张数（3~5）。
  static const int prefetchBoundary = 3;

  final Map<int, _CoverProbe> _probes = {};
  int _nextProbeId = 0;

  Set<String> _visibleUrls = {};
  Map<String, double> _probeTops = {};
  double? _lastVisibleBottom;
  Set<String> _prefetchAllowed = {};
  Set<String> _prevVisible = {};
  double? _prevLastBottom;
  Timer? _visTimer;

  /// 由 UI 探针注册：rect 返回该组件在屏幕坐标中的矩形（不可用返回 null），
  /// active 表示所在路由是否为当前页面。
  int registerProbe(
      String url, Rect? Function() rect, bool Function() active) {
    final id = _nextProbeId++;
    _probes[id] = _CoverProbe(url, rect, active);
    _ensureVisTimer();
    return id;
  }

  void unregisterProbe(int id) {
    _probes.remove(id);
  }

  void _ensureVisTimer() {
    if (_queue.isEmpty) {
      _visTimer?.cancel();
      _visTimer = null;
      return;
    }
    _visTimer ??= Timer.periodic(const Duration(milliseconds: 400), (_) {
      if (_queue.isEmpty) {
        _visTimer?.cancel();
        _visTimer = null;
        return;
      }
      _recheckVisibility();
      if (!_draining) unawaited(_drain());
    });
  }

  void _recheckVisibility() {
    final views = WidgetsBinding.instance.platformDispatcher.views;
    if (views.isEmpty) return;
    final v = views.first;
    final size = v.physicalSize / v.devicePixelRatio;
    final screen = Rect.fromLTWH(0, 0, size.width, size.height);
    final vis = <String>{};
    final tops = <String, double>{};
    double? lastBottom;
    for (final p in _probes.values) {
      if (!p.active()) continue;
      final r = p.rect();
      if (r == null || r.isEmpty) continue;
      final prevTop = tops[p.url];
      if (prevTop == null || r.top < prevTop) tops[p.url] = r.top;
      if (r.overlaps(screen)) {
        vis.add(p.url);
        if (lastBottom == null || r.bottom > lastBottom) lastBottom = r.bottom;
      }
    }
    _visibleUrls = vis;
    _probeTops = tops;
    _lastVisibleBottom = lastBottom;
    if (!setEquals(vis, _prevVisible) || lastBottom != _prevLastBottom) {
      _prevVisible = {...vis};
      _prevLastBottom = lastBottom;
      // 静止边界：最后一张可见图之下、按位置最近的 N 张。
      final below = <(String, double)>[];
      if (lastBottom != null) {
        for (final job in _queue) {
          final t = tops[job.$1];
          if (t != null && t >= lastBottom - 1) below.add((job.$1, t));
        }
        below.sort((a, b) => a.$2.compareTo(b.$2));
      }
      _prefetchAllowed =
          below.take(prefetchBoundary).map((e) => e.$1).toSet();
    }
  }

  /// 挑下一个要重绘的任务：
  /// 1) 可见项优先（从上往下）；
  /// 2) 静止时只允许边界内向下预取的 N 张；
  /// 3) 其余（滚动出屏/切栏后不可见的）挂起不动，等再次可见。
  (String, int, String?, String?)? _pickNext() {
    if (_queue.isEmpty) return null;
    if (_probes.isEmpty) {
      // 无 UI 探针（如 VM service 直接调用）时退化为 FIFO。
      return _queue.removeAt(0);
    }
    _recheckVisibility();
    int? bestIdx;
    var bestTop = double.infinity;
    for (var i = 0; i < _queue.length; i++) {
      final url = _queue[i].$1;
      if (_visibleUrls.contains(url)) {
        final top = _probeTops[url] ?? double.infinity;
        if (top < bestTop) {
          bestTop = top;
          bestIdx = i;
        }
      }
    }
    if (bestIdx != null) return _queue.removeAt(bestIdx);
    for (var i = 0; i < _queue.length; i++) {
      if (_prefetchAllowed.contains(_queue[i].$1)) {
        return _queue.removeAt(i);
      }
    }
    return null;
  }

  Directory? _dir;
  Future<Directory> _srDir() async {
    final d = _dir;
    if (d != null) return d;
    final dir = Directory('${App.dataPath}/$_srDirName');
    await dir.create(recursive: true);
    _dir = dir;
    return dir;
  }

  String _hash(String url) {
    var h = 0x811c9dc5;
    for (final c in url.codeUnits) {
      h ^= c;
      h = (h * 0x01000193) & 0x7fffffff;
    }
    return h.toRadixString(36);
  }

  Future<String> _srPath(String coverUrl, int scale) async {
    final dir = await _srDir();
    return '${dir.path}/${_hash(coverUrl)}_${scale}x.jpg';
  }

  /// SR 缓存查找：优先 [scale] 档；[fallback] 为真时允许复用另一档
  /// （详情页 4x 未生成前可先显示 2x）。
  File? lookupSync(String coverUrl, {int scale = 2, bool fallback = true}) {
    if (coverUrl.isEmpty) return null;
    final candidates =
        fallback ? (scale == 2 ? [2, 4] : [scale, 2]) : [scale];
    for (final s in candidates) {
      final f = File(
          '${App.dataPath}/$_srDirName/${_hash(coverUrl)}_${s}x.jpg');
      if (f.existsSync()) return f;
    }
    return null;
  }

  /// 清理旧版无倍率后缀的黑图缓存（0.x 版 bug 遗留，避免被误命中）。
  Future<void> purgeLegacyCache() async {
    final dir = await _srDir();
    for (final f in dir.listSync().whereType<File>()) {
      final name = f.path.split('/').last;
      if (!name.endsWith('_2x.jpg') && !name.endsWith('_4x.jpg')) {
        try {
          f.deleteSync();
        } catch (_) {}
      }
    }
  }

  bool isHandled(String coverUrl, int scale) =>
      coverUrl.isEmpty ||
      _done.contains('$coverUrl#$scale') ||
      _pending.contains('$coverUrl#$scale');

  /// 排队超分。[sourceKey]/[cid] 用于走源特定抓图逻辑（linovelib CF /
  /// wenku8 App API / huanmeng cover resolve）。已落盘则视为完成跳过。
  void enqueue(String coverUrl,
      {int scale = 2, String? sourceKey, String? cid}) {
    final key = '$coverUrl#$scale';
    if (coverUrl.isEmpty || isHandled(coverUrl, scale)) return;
    if (lookupSync(coverUrl, scale: scale, fallback: false) != null) {
      _done.add(key);
      return;
    }
    _pending.add(key);
    _queue.add((coverUrl, scale, sourceKey, cid));
    unawaited(_drain());
    _ensureVisTimer();
  }

  /// 渐进式：先 2x（快档）再 4x（终档）。详情页/大图用。
  void enqueueProgressive(String coverUrl, {String? sourceKey, String? cid}) {
    enqueue(coverUrl, scale: 2, sourceKey: sourceKey, cid: cid);
    enqueue(coverUrl, scale: 4, sourceKey: sourceKey, cid: cid);
  }

  Future<void> _drain() async {
    if (_draining) return;
    _draining = true;
    try {
      while (true) {
        final job = _pickNext();
        if (job == null) break;
        final (url, scale, sourceKey, cid) = job;
        if (kDebugMode) {
          Log.info('CoverUpscaler',
              'sr: pick ${scale}x ${url.split('/').last} visible=${_visibleUrls.length} queue=${_queue.length}');
        }
        try {
          await _upscale(url, scale, sourceKey, cid);
          _done.add('$url#$scale');
          version.value++;
          // 只通知该 URL 的监听者：瓦片逐个即时替换，而不是整页重绘。
          _urlVersions[url]?.value++;
        } catch (e) {
          Log.warning('CoverUpscaler', '${scale}x $url: $e');
        }
        _pending.remove('$url#$scale');
      }
    } finally {
      _draining = false;
    }
    // 队列里还有挂起任务（不在可见区/边界外）时保持可见性巡检。
    if (_queue.isNotEmpty) {
      _ensureVisTimer();
    }
  }

  Future<OrtSession> _ensureSession() async {
    return _session2x ??=
        await OnnxRuntime().createSessionFromAsset(_model2xAsset);
  }

  Future<Uint8List> _fetchOriginal(
      String coverUrl, String? sourceKey, String? cid) async {
    // 复用 app 的缩略图下载链：按源处理 linovelib CF / wenku8 App API /
    // huanmeng cover 解析 / headers / 本地缓存。
    await for (final p in ImageDownloader.loadThumbnail(coverUrl, sourceKey, cid)) {
      final b = p.imageBytes;
      if (b != null && b.isNotEmpty) return b;
    }
    throw 'cover fetch empty';
  }

  Future<void> _upscale(
      String coverUrl, int scale, String? sourceKey, String? cid) async {
    if (scale == 4) {
      // 4x 档不再使用 weights_v3 4x 模型：实测其输出在显示尺寸下比 2x 更糊
      // 且带光晕（grad 37.2 vs 2x 41.8，光晕 1.75%）。改为 2x 结果 ×2 三次
      // 插值放大——观感与 2x 一致、零光晕、无额外推理、省 5.6MB 模型。
      final p2 = await _srPath(coverUrl, 2);
      if (!await File(p2).exists()) {
        await _upscale(coverUrl, 2, sourceKey, cid);
        _queue.removeWhere((j) => j.$1 == coverUrl && j.$2 == 2);
        _pending.remove('$coverUrl#2');
        _done.add('$coverUrl#2');
      }
      final bytes2 = await File(p2).readAsBytes();
      final jpg4 = await Isolate.run(() => _resize2xJpg(bytes2));
      final path = await _srPath(coverUrl, 4);
      final f = File(path);
      await f.parent.create(recursive: true);
      await f.writeAsBytes(jpg4, flush: true);
      await _capCacheFiles();
      return;
    }
    final session = await _ensureSession();
    final origBytes = await _fetchOriginal(coverUrl, sourceKey, cid);
    final src = await Isolate.run(() => _decodeRgba(origBytes));
    final outW = src.width * scale, outH = src.height * scale;
    final canvas = Uint8List(outW * outH * 3);
    // 分块：2x 用 112x160 块，4x 用 80x112 块（控制单块峰值内存，
    // 真机验证：不分块的全图 fp32 推理会到 200-400MB 触发内存保护）。
    final tileW = scale == 4 ? 80 : 112;
    final tileH = scale == 4 ? 112 : 160;
    const ov = 16;
    for (var ty = 0; ty < src.height; ty += tileH) {
      for (var tx = 0; tx < src.width; tx += tileW) {
        final sx0 = max(0, tx - ov), sy0 = max(0, ty - ov);
        final sx1 = min(src.width, tx + tileW + ov);
        final sy1 = min(src.height, ty + tileH + ov);
        final tile = await Isolate.run(() =>
            _tileTensor(src.rgba, src.width, src.height, sx0, sy0, sx1, sy1,
                scale));
        final inputs = <String, OrtValue>{
          'image':
              await OrtValue.fromList(tile.flat, [1, 3, tile.ph, tile.pw]),
          'alpha': await OrtValue.fromList([1.0], []),
        };
        final outputs = await session.run(inputs);
        final outValue = outputs['output'];
        if (outValue == null) throw 'model output missing';
        final flat = await outValue.asFlattenedList();
        // composite 必须在主 isolate 内执行：Isolate.run 的闭包拿到的是
        // 深拷贝，改写不回传（曾导致全部 SR 输出纯黑）。
        final coreX0 = max(0, tx * scale), coreY0 = max(0, ty * scale);
        final coreX1 = min(outW, (tx + tileW) * scale);
        final coreY1 = min(outH, (ty + tileH) * scale);
        _composite(flat, tile.pw * scale, tile.ph * scale, tile.outX0,
            tile.outY0, coreX0, coreY0, coreX1, coreY1, canvas, outW);
        await outValue.dispose();
        for (final t in inputs.values) {
          await t.dispose();
        }
      }
    }
    final jpg = await Isolate.run(() => _encodeRgba(canvas, outW, outH));
    final path = await _srPath(coverUrl, scale);
    final f = File(path);
    await f.parent.create(recursive: true);
    await f.writeAsBytes(jpg, flush: true);
    await _capCacheFiles();
  }

  Future<void> _capCacheFiles() async {
    final dir = await _srDir();
    final files = dir
        .listSync()
        .whereType<File>()
        .toList()
      ..sort((a, b) => a.lastModifiedSync().compareTo(b.lastModifiedSync()));
    while (files.length > _maxCacheFiles) {
      try {
        files.removeAt(0).deleteSync();
      } catch (_) {
        break;
      }
    }
  }
}

class _CoverProbe {
  const _CoverProbe(this.url, this.rect, this.active);
  final String url;
  final Rect? Function() rect;
  final bool Function() active;
}

class _SrcImage {
  const _SrcImage(this.rgba, this.width, this.height);
  final Uint8List rgba;
  final int width;
  final int height;
}

class _Tile {
  const _Tile(this.flat, this.pw, this.ph, this.outX0, this.outY0);
  final Float32List flat;
  final int pw;
  final int ph;
  final int outX0;
  final int outY0;
}

/// 解码为 RGBA（uint8）。
_SrcImage _decodeRgba(Uint8List bytes) {
  final im = imgpkg.decodeImage(bytes);
  if (im == null) throw 'cover decode failed';
  final rgba = Uint8List(im.width * im.height * 4);
  for (var y = 0; y < im.height; y++) {
    for (var x = 0; x < im.width; x++) {
      final p = im.getPixel(x, y);
      final i = (y * im.width + x) * 4;
      rgba[i] = p.r.toInt();
      rgba[i + 1] = p.g.toInt();
      rgba[i + 2] = p.b.toInt();
      rgba[i + 3] = p.a.toInt();
    }
  }
  return _SrcImage(rgba, im.width, im.height);
}

/// 切出源块（含 4 倍数 padding 填白），NCHW 0-1。
/// outX0/outY0 = 块左上角在 scale 倍输出画布上的坐标。
_Tile _tileTensor(Uint8List rgba, int srcW, int srcH, int sx0, int sy0,
    int sx1, int sy1, int scale) {
  final w = sx1 - sx0;
  final h = sy1 - sy0;
  final pw = (w + 3) ~/ 4 * 4;
  final ph = (h + 3) ~/ 4 * 4;
  final flat = Float32List(3 * ph * pw);
  for (var c = 0; c < 3; c++) {
    final plane = c * ph * pw;
    for (var i = 0; i < ph * pw; i++) {
      flat[plane + i] = 1.0;
    }
  }
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final si = ((sy0 + y) * srcW + (sx0 + x)) * 4;
      final base = y * pw + x;
      flat[0 * ph * pw + base] = rgba[si] / 255.0;
      flat[1 * ph * pw + base] = rgba[si + 1] / 255.0;
      flat[2 * ph * pw + base] = rgba[si + 2] / 255.0;
    }
  }
  return _Tile(flat, pw, ph, sx0 * scale, sy0 * scale);
}

/// 把模型输出（uint8 NCHW，scale 倍于 tile 源尺寸）的核心区写进 RGB 画布。
/// [tw]/[th] = tile 输出尺寸（输入块尺寸 × scale），NCHW 各通道平面长 th*tw。
void _composite(List flat, int tw, int th, int outX0, int outY0, int coreX0,
    int coreY0, int coreX1, int coreY1, Uint8List canvas, int canvasW) {
  final planeLen = th * tw;
  for (var y = coreY0; y < coreY1; y++) {
    final ty = y - outY0;
    if (ty < 0 || ty >= th) continue;
    for (var x = coreX0; x < coreX1; x++) {
      final tx = x - outX0;
      if (tx < 0 || tx >= tw) continue;
      final di = (y * canvasW + x) * 3;
      final srcBase = ty * tw + tx;
      canvas[di] = (flat[srcBase] as num).toInt();
      canvas[di + 1] = (flat[planeLen + srcBase] as num).toInt();
      canvas[di + 2] = (flat[2 * planeLen + srcBase] as num).toInt();
    }
  }
}

/// 2x SR 结果（JPEG bytes）→ ×2 三次插值放大为 4x JPEG（与 2x 同观感）。
Uint8List _resize2xJpg(Uint8List bytes) {
  final im = imgpkg.decodeImage(bytes);
  if (im == null) throw 'decode 2x failed';
  final big = imgpkg.copyResize(im,
      width: im.width * 2,
      height: im.height * 2,
      interpolation: imgpkg.Interpolation.cubic);
  return imgpkg.encodeJpg(big, quality: 92);
}

/// RGB(uint8) 画布 → JPEG。
Uint8List _encodeRgba(Uint8List rgb, int w, int h) {
  final out = imgpkg.Image(width: w, height: h);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final i = (y * w + x) * 3;
      out.setPixelRgba(x, y, rgb[i], rgb[i + 1], rgb[i + 2], 255);
    }
  }
  return imgpkg.encodeJpg(out, quality: 92);
}
