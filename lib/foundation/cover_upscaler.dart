import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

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
    // 在 isolate 中运行：直接用 dart:io HttpClient（带 UA/Referer），
    // 不依赖主 isolate 的 Dio 会话。
    final uri = Uri.parse(coverUrl);
    final client = HttpClient();
    client.userAgent =
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';
    return client
        .getUrl(uri)
        .then((req) {
          req.headers.set('Referer', '${uri.scheme}://${uri.host}/');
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
    await _ensureSession();
    final origBytes = await _fetchOriginalAsync(coverUrl);
    if (origBytes == null) throw 'cover fetch failed';
    // 解码 + 预处理在 isolate（纯 Dart CPU 工作）。
    final prep = await Isolate.run(() => _prepare(origBytes));
    final inputs = <String, OrtValue>{
      'image': await OrtValue.fromList(
        prep.flat,
        [1, 3, prep.paddedH, prep.paddedW],
      ),
      'alpha': await OrtValue.fromList([1.0], []),
    };
    final outputs = await _session!.run(inputs);
    final outValue = outputs['output'];
    if (outValue == null) throw 'model output missing';
    final flat = await outValue.asList();
    // 编码在 isolate：裁回原尺寸 2x → JPEG。
    final jpg = await Isolate.run(
      () => _encode(flat, prep.paddedW, prep.paddedH, prep.width, prep.height),
    );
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

class _Prepared {
  const _Prepared(this.flat, this.width, this.height, this.paddedW, this.paddedH);
  final Float32List flat;
  final int width;
  final int height;
  final int paddedW;
  final int paddedH;
}

/// 解码 + NCHW 归一化（输入 padding 到 4 的倍数，右/下填白）。
_Prepared _prepare(Uint8List bytes) {
  final im = imgpkg.decodeImage(bytes);
  if (im == null) throw 'cover decode failed';
  final w = im.width;
  final h = im.height;
  final pw = (w + 3) ~/ 4 * 4;
  final ph = (h + 3) ~/ 4 * 4;
  final flat = Float32List(3 * ph * pw);
  // NCHW 填充：先铺白底（255），再拷贝原图像素。
  for (var c = 0; c < 3; c++) {
    final plane = c * ph * pw;
    final fill = 255.0;
    for (var i = 0; i < ph * pw; i++) {
      flat[plane + i] = fill;
    }
  }
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final p = im.getPixel(x, y);
      final base = y * pw + x;
      flat[0 * ph * pw + base] = p.r.toDouble() / 255.0;
      flat[1 * ph * pw + base] = p.g.toDouble() / 255.0;
      flat[2 * ph * pw + base] = p.b.toDouble() / 255.0;
    }
  }
  return _Prepared(flat, w, h, pw, ph);
}

/// 输出展平列表（uint8，NCHW 1x3xPW2xPH2）→ 裁回原尺寸 2x → JPEG。
Uint8List _encode(List flat, int pw, int ph, int w, int h) {
  final planes = <Uint8List>[];
  final planeLen = ph * pw;
  for (var c = 0; c < 3; c++) {
    final p = Uint8List(planeLen);
    final base = c * planeLen;
    for (var i = 0; i < planeLen; i++) {
      p[i] = (flat[base + i] as num).toInt();
    }
    planes.add(p);
  }
  final out = imgpkg.Image(width: pw * 2, height: ph * 2);
  for (var y = 0; y < ph * 2; y++) {
    for (var x = 0; x < pw * 2; x++) {
      final srcY = y ~/ 2;
      final srcX = x ~/ 2;
      final idx = srcY * pw + srcX;
      out.setPixelRgba(
        x,
        y,
        planes[0][idx],
        planes[1][idx],
        planes[2][idx],
        255,
      );
    }
  }
  final cropped = imgpkg.copyCrop(out, x: 0, y: 0, width: w * 2, height: h * 2);
  return imgpkg.encodeJpg(cropped, quality: 92);
}
