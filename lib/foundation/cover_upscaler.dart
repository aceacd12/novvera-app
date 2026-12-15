import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'dart:math' show max, min;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';
import 'package:image/image.dart' as imgpkg;
import 'package:novvera/foundation/app.dart';
import 'package:novvera/foundation/log.dart';

/// 封面超分服务：Real-CUGAN pro-conservative 2x（ONNX 5.2MB 资产内置）。
///
/// 策略：封面 tile 首次可见时 enqueue → 串行队列后台处理：抓原图 →
/// 解码 → 推理（onnxruntime 原生线程，UI 不卡）→ 存 JPEG 到 SR 缓存 →
/// 之后所有渲染直接走缓存文件，零推理成本。失败/超时静默跳过（保留原图）。
class CoverUpscaler {
  CoverUpscaler._();
  static final CoverUpscaler instance = CoverUpscaler._();

  static const _modelAsset = 'assets/models/rcugan_pro_2x.onnx';
  static const _srDirName = 'covers_sr';
  static const _maxCacheFiles = 500;

  OrtSession? _session;
  final _pending = <String>{};
  final _done = <String>{};
  final _queue = <String>[];
  bool _draining = false;

  /// 每完成一张 +1；UI 层可监听以触发重渲染。
  final ValueNotifier<int> version = ValueNotifier(0);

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
    // 简单稳定哈希：足够区分封面 URL。
    var h = 0x811c9dc5;
    for (final c in url.codeUnits) {
      h ^= c;
      h = (h * 0x01000193) & 0x7fffffff;
    }
    return h.toRadixString(36);
  }

  Future<String> _srPath(String coverUrl) async {
    final dir = await _srDir();
    return '${dir.path}/${_hash(coverUrl)}.jpg';
  }

  /// SR 缓存文件存在则返回（渲染方优先用它）。
  Future<File?> lookup(String coverUrl) async {
    if (coverUrl.isEmpty) return null;
    final path = await _srPath(coverUrl);
    final f = File(path);
    if (f.existsSync()) return f;
    return null;
  }

  /// SR 缓存文件存在则返回（渲染方优先用它）。同步版（tile 渲染路径用）。
  File? lookupSync(String coverUrl) {
    if (coverUrl.isEmpty) return null;
    final f = File('${App.dataPath}/$_srDirName/${_hash(coverUrl)}.jpg');
    if (f.existsSync()) return f;
    return null;
  }

  /// 是否已排队/已完成/已有缓存。
  bool isHandled(String coverUrl) =>
      coverUrl.isEmpty ||
      _done.contains(coverUrl) ||
      _pending.contains(coverUrl);

  void enqueue(String coverUrl) {
    if (coverUrl.isEmpty ||
        isHandled(coverUrl) ||
        _queue.contains(coverUrl)) {
      return;
    }
    _pending.add(coverUrl);
    _queue.add(coverUrl);
    unawaited(_drain());
  }

  Future<void> _drain() async {
    if (_draining) return;
    _draining = true;
    try {
      while (_queue.isNotEmpty) {
        final url = _queue.removeAt(0);
        try {
          await _upscale(url);
          _done.add(url);
          version.value++;
        } catch (e) {
          Log.warning('CoverUpscaler', '$url: $e');
        }
        _pending.remove(url);
      }
    } finally {
      _draining = false;
    }
  }

  Future<void> _ensureSession() async {
    _session ??= await OnnxRuntime().createSessionFromAsset(_modelAsset);
  }

  Future<Uint8List?> _fetchOriginalAsync(String coverUrl) {
    // 在 isolate 中运行：直接用 dart:io HttpClient。Referer 按图床分源：
    // img.wenku8.com 要求 www.wenku8.net，其余用图片域名自身的站点根。
    final uri = Uri.parse(coverUrl);
    final referer = uri.host.contains('wenku8')
        ? 'https://www.wenku8.net/'
        : '${uri.scheme}://${uri.host}/';
    final client = HttpClient();
    client.userAgent =
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';
    return client
        .getUrl(uri)
        .then((req) {
          req.headers.set('Referer', referer);
          return req.close();
        })
        .then((res) async {
          if (res.statusCode != 200) {
            throw 'cover fetch ${res.statusCode}';
          }
          final builder = BytesBuilder();
          await for (final chunk in res) {
            builder.add(chunk);
          }
          return builder.takeBytes();
        })
        .whenComplete(client.close)
        .timeout(const Duration(seconds: 20));
  }

  Future<void> _upscale(String coverUrl) async {
    Log.info('CoverUpscaler', 'sr: start $coverUrl');
    await _ensureSession();
    Log.info('CoverUpscaler', 'sr: session ready');
    final origBytes = await _fetchOriginalAsync(coverUrl);
    Log.info('CoverUpscaler', 'sr: fetched ${origBytes?.length ?? 0} bytes');
    if (origBytes == null) throw 'cover fetch failed';
    // 解码原始 RGBA（isolate，纯 CPU）。
    final src = await Isolate.run(() => _decodeRgba(origBytes));
    Log.info('CoverUpscaler', 'sr: decoded ${src.width}x${src.height}');
    final outW = src.width * 2, outH = src.height * 2;
    final canvas = Uint8List(outW * outH * 3);    // 分块推理：块 112x160 + 16px 重叠上下文。全图 fp32 推理的中间张量
    // 峰值 200-400MB，会触发移动端内存保护把 app 杀掉重启（骁龙 7 系真机
    // 实测）；fp16 + 小块把单次峰值压到 ~10-30MB。
    const tileW = 112, tileH = 160, ov = 16;
    for (var ty = 0; ty < src.height; ty += tileH) {
      for (var tx = 0; tx < src.width; tx += tileW) {
        final sx0 = max(0, tx - ov), sy0 = max(0, ty - ov);
        final sx1 = min(src.width, tx + tileW + ov);
        final sy1 = min(src.height, ty + tileH + ov);
        final tile = await Isolate.run(() => _tileTensor(
            src.rgba, src.width, src.height, sx0, sy0, sx1, sy1));
        final inputs = <String, OrtValue>{
          'image': await OrtValue.fromList(
            tile.flat,
            [1, 3, tile.ph, tile.pw],
          ),
          'alpha': await OrtValue.fromList([1.0], []),
        };
        final outputs = await _session!.run(inputs);
        final outValue = outputs['output'];
        if (outValue == null) throw 'model output missing';
        final flat = await outValue.asFlattenedList();
        // 核心 region（输出空间）直写画布。注意：canvas 的改写必须在主
        // isolate 内执行——Isolate.run 的闭包拿到的是深拷贝，改动不回传
        // （曾导致全部 SR 封面输出纯黑）。写 725KB 仅 ~5ms，无需隔离。
        final coreX0 = max(0, tx * 2), coreY0 = max(0, ty * 2);
        final coreX1 = min(outW, (tx + tileW) * 2);
        final coreY1 = min(outH, (ty + tileH) * 2);
        _composite(flat, tile.pw, tile.ph, tile.outX0, tile.outY0, coreX0,
            coreY0, coreX1, coreY1, canvas, outW);
        await outValue.dispose();
        for (final t in inputs.values) {
          await t.dispose();
        }
      }
    }
    final jpg = await Isolate.run(() => _encodeRgba(canvas, outW, outH));
    Log.info('CoverUpscaler', 'sr: encoded ${jpg.length} bytes');
    final path = await _srPath(coverUrl);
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

/// 切出 [sx0,sy0)-[sx1,sy1) 块（含 4 倍数 padding，填白），NCHW 0-1。
/// outX0/outY0 = 该块左上角在 2x 输出画布上的坐标。
_Tile _tileTensor(Uint8List rgba, int srcW, int srcH, int sx0, int sy0,
    int sx1, int sy1) {
  final w = sx1 - sx0;
  final h = sy1 - sy0;
  final pw = (w + 3) ~/ 4 * 4;
  final ph = (h + 3) ~/ 4 * 4;
  final flat = Float32List(3 * ph * pw);
  for (var c = 0; c < 3; c++) {
    final plane = c * ph * pw;
    for (var i = 0; i < ph * pw; i++) {
      flat[plane + i] = 1.0; // 白底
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
  return _Tile(flat, pw, ph, sx0 * 2, sy0 * 2);
}

/// 把模型输出（NCHW uint8，2x 于 tile 尺寸）的核心区写进 RGB 画布。
/// 模型输出覆盖整个 padded tile；核心区从 tile 内 (max(0,ov)-offset) 起。
void _composite(List flat, int pw, int ph, int outX0, int outY0, int coreX0,
    int coreY0, int coreX1, int coreY1, Uint8List canvas, int canvasW) {
  final planeLen = ph * pw;
  // 模型输出坐标 → 画布坐标：tile 输出左上 = (outX0, outY0)。
  for (var y = coreY0; y < coreY1; y++) {
    final ty = y - outY0; // 在 tile 输出中的 y
    if (ty < 0 || ty >= ph * 2) continue;
    for (var x = coreX0; x < coreX1; x++) {
      final tx = x - outX0;
      if (tx < 0 || tx >= pw * 2) continue;
      final di = (y * canvasW + x) * 3;
      final srcBase = ty * pw * 2 + tx;
      canvas[di] = (flat[srcBase] as num).toInt();
      canvas[di + 1] = (flat[planeLen + srcBase] as num).toInt();
      canvas[di + 2] = (flat[2 * planeLen + srcBase] as num).toInt();
    }
  }
}

/// RGBA(uint8) 画布 → JPEG。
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
