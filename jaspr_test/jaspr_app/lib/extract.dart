import 'package:html/dom.dart';
import 'package:html/parser.dart' show parse;

/// Port of LinovelibClient's new list-extraction logic (pure Dart, no
/// Flutter dependencies) so the jaspr runtime can be tested against the
/// exact code path the app uses for explore/rank lists.

const _base = 'https://www.linovelib.com';

String _clean(String? s) =>
    s == null ? '' : s.replaceAll(RegExp(r'\s+'), ' ').trim();

String _abs(String base, String? href) {
  if (href == null || href.isEmpty) return '';
  if (href.startsWith('//')) return 'https:$href';
  if (href.startsWith('http://') || href.startsWith('https://')) return href;
  return Uri.parse(base).resolve(href).toString();
}

String linovelibCoverUrl(String aid) =>
    '$_base/files/article/image/${int.parse(aid) ~/ 1000}/$aid/${aid}s.jpg';

String? _coverFromScope(Element? scope) {
  if (scope == null) return null;
  for (final img in scope.querySelectorAll('img')) {
    final raw = img.attributes['data-original'] ??
        img.attributes['data-src'] ??
        img.attributes['src'] ??
        '';
    if (raw.contains('/files/article/image/')) {
      return _abs(_base, raw);
    }
  }
  return null;
}

String _authorFromScope(Element? scope) {
  if (scope == null) return '';
  for (final sel in ['.rank_d_b_cate a', '.book-author', '.author']) {
    final el = scope.querySelector(sel);
    final t = _clean(el?.text);
    if (t.isNotEmpty) return t;
  }
  return '';
}

List<Map<String, String>> extractItems(Element root) {
  final items = <Map<String, String>>[];
  final seen = <String>{};

  for (final a in root.querySelectorAll('a[href*="/novel/"]')) {
    final m = RegExp(r'/novel/(\d+)\.html').firstMatch(
        a.attributes['href'] ?? '');
    final aid = m?.group(1) ?? '';
    if (aid.isEmpty || !seen.add(aid)) continue;
    var label = _clean(a.attributes['title'] ?? a.text);
    if (label == '书籍详情' || label == '加入书架' || label == '立即阅读') {
      continue;
    }
    Element? scope = a;
    for (var i = 0; i < 5 && scope != null; i++) {
      if (scope.querySelector('img') != null) break;
      scope = scope.parent;
    }
    if (label.isEmpty) {
      final img = scope?.querySelector('img');
      label = _clean(img?.attributes['alt'] ?? '');
      if (label.isEmpty) continue;
    }
    items.add({
      'aid': aid,
      'name': label,
      'author': _authorFromScope(scope),
      'cover': _coverFromScope(scope) ?? linovelibCoverUrl(aid),
    });
  }
  return items;
}

/// Homepage section walk — same contract as LinovelibClient.homeStream.
List<(String, List<Map<String, String>>)> homeSections(String html) {
  final doc = parse(html);
  final out = <(String, List<Map<String, String>>)>[];
  final seenTitles = <String>{};

  for (final titleEl in doc.querySelectorAll('.top-title, .top-title-two')) {
    var title = _clean(titleEl.text).replaceAll('更多', '').trim();
    if (title.isEmpty || title.length > 24) continue;
    if (!seenTitles.add(title)) continue;
    Element? section = titleEl.parent;
    for (var i = 0; i < 5 && section != null; i++) {
      if (section.querySelectorAll('a[href*="/novel/"]').length >= 3) break;
      section = section.parent;
    }
    if (section == null) continue;
    final items = extractItems(section);
    if (items.length < 3) continue;
    out.add((title, items));
  }
  return out;
}
