import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:novvera/foundation/novel_backend/linovelib_search_captcha.dart';

// 逐步跑 app 在结果页上的解析路径，定位设备端冻结的卡点。
void main() {
  test('parse stages on the real search-results page', () {
    final html = File('/tmp/ln_results.html').readAsStringSync();
    // ignore: avoid_print
    print('stage0: html ${html.length}B');

    final sw = Stopwatch()..start();
    final countMatch = RegExp(r'共搜索到(\d+)\s*[部个]').firstMatch(html);
    // ignore: avoid_print
    print('stage1 count regex: ${countMatch?.group(1)} in ${sw.elapsedMilliseconds}ms');

    final doc = html_parser.parse(html);
    // ignore: avoid_print
    print('stage2 parseHtml done in ${sw.elapsedMilliseconds}ms');

    final container = doc.querySelector('.search-result-list');
    // ignore: avoid_print
    print('stage3 querySelector .search-result-list: '
        '${container != null} in ${sw.elapsedMilliseconds}ms');

    final anchors = (container ?? doc.documentElement!)
        .querySelectorAll('a[href*="/novel/"]');
    // ignore: avoid_print
    print('stage4 anchors: ${anchors.length} in ${sw.elapsedMilliseconds}ms');

    for (final a in anchors.take(6)) {
      final href = a.attributes['href'] ?? '';
      dom.Element? scope = a;
      for (var i = 0; i < 5 && scope != null; i++) {
        if (scope.querySelector('img') != null) break;
        scope = scope.parent;
      }
      final img = scope?.querySelector('img');
      // ignore: avoid_print
      print('  anchor $href scope-img=${img != null} '
          'alt=${img?.attributes['alt'] ?? '-'}');
    }
    // ignore: avoid_print
    print('stage5 walk done in ${sw.elapsedMilliseconds}ms');
    expect(countMatch, isNotNull);
  }, timeout: const Timeout(Duration(seconds: 60)));
}
