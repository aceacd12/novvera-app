import 'dart:math' show min;
import 'dart:typed_data';
import 'dart:ui' as ui;

/// linovelib.com 搜索验证码结构（2026-11 起）：4 位数字，站点用固定 10x10
/// 点阵字体逐字渲染，每个数字一个纯色 + 右下 (+1,+1) 同形阴影。
/// 解码 = 逐列取背景色 → 非背景像素按颜色分组 → 剔除阴影组 → 点阵模板匹配。
/// 确定性算法，无 OCR / 无 ML；字体表即站点 checkcode.php 的实际字形。
const _digitFont = <List<String>>[
  [
    '...##...',
    '..####..',
    '.##..##.',
    '##....##',
    '##....##',
    '##....##',
    '##....##',
    '.##..##.',
    '..####..',
    '...##...',
  ],
  [
    '..##..',
    '.###..',
    '####..',
    '..##..',
    '..##..',
    '..##..',
    '..##..',
    '..##..',
    '..##..',
    '######',
  ],
  [
    '..####..',
    '.##..##.',
    '##....##',
    '......##',
    '.....##.',
    '....##..',
    '...##...',
    '..##....',
    '.##.....',
    '########',
  ],
  [
    '.#####..',
    '##...##.',
    '......##',
    '.....##.',
    '...###..',
    '.....##.',
    '......##',
    '......##',
    '##...##.',
    '.#####..',
  ],
  [
    '.....##.',
    '....###.',
    '...####.',
    '..##.##.',
    '.##..##.',
    '##...##.',
    '########',
    '.....##.',
    '.....##.',
    '.....##.',
  ],
  [
    '#######.',
    '##......',
    '##......',
    '##.###..',
    '###..##.',
    '......##',
    '......##',
    '##....##',
    '.##..##.',
    '..####..',
  ],
  [
    '..####..',
    '.##..##.',
    '##....#.',
    '##......',
    '##.###..',
    '###..##.',
    '##....##',
    '##....##',
    '.##..##.',
    '..####..',
  ],
  [
    '########',
    '......##',
    '......##',
    '.....##.',
    '....##..',
    '...##...',
    '..##....',
    '.##.....',
    '##......',
    '##......',
  ],
  [
    '..####..',
    '.##..##.',
    '##....##',
    '.##..##.',
    '..####..',
    '.##..##.',
    '##....##',
    '##....##',
    '.##..##.',
    '..####..',
  ],
  [
    '..####..',
    '.##..##.',
    '##....##',
    '##....##',
    '.##..###',
    '..###.##',
    '......##',
    '.#....##',
    '.##..##.',
    '..####..',
  ],
];

class _GlyphMatch {
  const _GlyphMatch(this.score, this.x, this.digit);

  final double score;
  final int x;
  final int digit;
}

/// 解码验证码 PNG。返回 code 与置信度（4 个字形中最差的模板匹配分：
/// 干净图恒为 1.0，噪声/字形粘连时显著低于 1，实测失败样本 ≤0.35）。
/// 字形不足 4 个时返回 null。调用方以置信度门槛决定是否提交。
Future<({String code, double confidence})?> solveLinovelibSearchCaptcha(
  Uint8List png,
) async {
  final codec = await ui.instantiateImageCodec(png);
  final frame = await codec.getNextFrame();
  final image = frame.image;
  final w = image.width;
  final h = image.height;
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  image.dispose();
  codec.dispose();
  if (data == null) return null;
  final bytes = data.buffer.asUint8List();
  final px = List<int>.generate(w * h, (i) {
    final o = i * 4;
    return (bytes[o] << 16) | (bytes[o + 1] << 8) | bytes[o + 2];
  });

  // 每列的背景色 = 该列出现次数最多的颜色。
  final bg = List<int>.generate(w, (x) {
    final counts = <int, int>{};
    for (var y = 0; y < h; y++) {
      final c = px[y * w + x];
      counts[c] = (counts[c] ?? 0) + 1;
    }
    var bestC = px[0];
    var bestN = 0;
    counts.forEach((c, n) {
      if (n > bestN) {
        bestC = c;
        bestN = n;
      }
    });
    return bestC;
  });

  // 非背景像素按颜色分组。
  final groups = <int, Set<int>>{};
  for (var i = 0; i < px.length; i++) {
    final c = px[i];
    if (c != bg[i % w]) {
      (groups[c] ??= <int>{}).add(i);
    }
  }
  final sets = groups.values
      .where((s) => s.length >= 12)
      .toList(growable: false);

  // 剔除阴影组：组内超过一半像素的左上邻位属于另一组，则本组是阴影。
  bool isShadow(Set<int> s) {
    for (final o in sets) {
      if (identical(o, s)) continue;
      var cnt = 0;
      for (final i in s) {
        if (i % w > 0 && i >= w && s.contains(i)) {
          if (o.contains(i - w - 1)) cnt++;
        }
      }
      if (cnt * 2 > s.length) return true;
    }
    return false;
  }

  final glyphs = sets.where((s) => !isShadow(s)).toList(growable: false);
  if (glyphs.length < 4) return null;

  _GlyphMatch matchDigit(Set<int> s) {
    var minX = w;
    var minY = h;
    for (final i in s) {
      final x = i % w;
      if (x < minX) minX = x;
      final y = i ~/ w;
      if (y < minY) minY = y;
    }
    bool inSet(int x, int y) =>
        x >= 0 && x < w && y >= 0 && y < h && s.contains(y * w + x);
    var best = const _GlyphMatch(double.negativeInfinity, 0, 0);
    var hasBest = false;
    for (var digit = 0; digit < _digitFont.length; digit++) {
      final rows = _digitFont[digit];
      final tw = rows[0].length;
      var size = 0;
      for (final row in rows) {
        for (var k = 0; k < row.length; k++) {
          if (row[k] == '#') size++;
        }
      }
      for (var ox = minX - 2; ox <= minX + 2; ox++) {
        for (var oy = minY - 2; oy <= minY + 2; oy++) {
          var hits = 0;
          var extra = 0;
          for (var ry = 0; ry < rows.length; ry++) {
            final row = rows[ry];
            for (var cx = 0; cx < tw; cx++) {
              final inside = inSet(ox + cx, oy + ry);
              if (row[cx] == '#') {
                if (inside) hits++;
              } else if (inside) {
                extra++;
              }
            }
          }
          final score = (2 * hits - size - extra) / size;
          if (!hasBest || score > best.score) {
            best = _GlyphMatch(score, minX, digit);
            hasBest = true;
          }
        }
      }
    }
    return best;
  }

  final matches = glyphs.map(matchDigit).toList()
    ..sort((a, b) => b.score.compareTo(a.score));
  final top4 = matches.take(4).toList()..sort((a, b) => a.x.compareTo(b.x));
  final confidence = top4
      .map((m) => m.score)
      .reduce((a, b) => a < b ? a : min(a, b));
  return (
    code: top4.map((m) => m.digit.toString()).join(),
    confidence: confidence,
  );
}
