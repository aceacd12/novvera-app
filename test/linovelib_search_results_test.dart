import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:novvera/foundation/novel_backend/linovelib_search_results.dart';

// 用真实抓取的结果页验证专用提取器（通用提取器对此结构会丢弃全部条目）。
void main() {
  test('extract search results from the real /S6/ results page', () {
    final f = File('/tmp/ln_results.html');
    final html = f.readAsStringSync();
    final items = extractLinovelibSearchResults(html);
    // ignore: avoid_print
    print('items: ${items.length}');
    for (final it in items) {
      // ignore: avoid_print
      print('  aid=${it['aid']} name=${it['name']} '
          'author=${it['author']} cover=${(it['cover'] as String?)?.length}');
    }
    expect(items, isNotEmpty);
    expect(items.first['aid'], '2014');
    expect(items.first['name'], contains('OVERLORD'));
    expect(items.first['author'], isNotEmpty);
  });
}
