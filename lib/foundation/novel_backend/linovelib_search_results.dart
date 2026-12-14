import 'package:html/dom.dart';
import 'package:html/parser.dart' as html_parser;

const _linovelibBase = 'https://www.linovelib.com';

/// 解析 /S6/ 搜索结果页，提取结果条目。
///
/// 2026-11 起的结果页行结构（每行三处 /novel/ 链接 + 无 alt 封面图）：
/// ```html
/// <div class="imgbox fl se-result-book"><a href="/novel/2014.html"><img src="…/2014s.jpg"></a></div>
/// <div class="fl se-result-infos">
///   <h2 class="tit"><a href="/novel/2014.html">OVERLORD不死者之王</a></h2>
///   <div class="bookinfo"><a href="…authorarticle.php?author=…">丸山くがね</a>…</div>
///   <p>简介…</p><div class="key-word">转生 奇幻 …</div>
/// </div>
/// <div class="btn">…书籍详情 / 加入书架…</div>
/// ```
/// 以 .se-result-infos 为行锚点：标题在 h2.tit a，作者在
/// .bookinfo a[href*=authorarticle]，封面在同行 .se-result-book img。
/// （通用 _extractItemsFromRoot 会因封面锚点无文字/无 alt 丢弃全部条目。）
List<Map<String, dynamic>> extractLinovelibSearchResults(
  String html, {
  String baseUrl = _linovelibBase,
}) {
  final doc = html_parser.parse(html);
  final items = <Map<String, dynamic>>[];
  final seen = <String>{};
  for (final infos in doc.querySelectorAll('.se-result-infos')) {
    final titA = infos.querySelector('h2.tit a');
    if (titA == null) continue;
    final href = titA.attributes['href'] ?? '';
    final aidMatch = RegExp(r'/novel/(\d+)\.html').firstMatch(href);
    final aid = aidMatch?.group(1);
    if (aid == null || aid.isEmpty || !seen.add(aid)) continue;
    final name = titA.text.trim();
    if (name.isEmpty) continue;
    var author = '';
    final authorEl = infos.querySelector('.bookinfo a[href*="authorarticle"]');
    if (authorEl != null) author = authorEl.text.trim();
    String? cover;
    final wrapper = infos.parent;
    if (wrapper != null) {
      final img = wrapper.querySelector('.se-result-book img');
      final raw = img?.attributes['src'] ?? '';
      if (raw.contains('/files/article/image/')) {
        cover = Uri.parse(baseUrl).resolve(raw).toString();
      }
    }
    items.add({
      'aid': aid,
      'name': name,
      'author': author,
      'cover': cover ?? '$baseUrl/files/article/image/${_coverPath(aid)}',
      'update_time': '',
    });
  }
  return items;
}

/// jieqi 封面兜底路径：/files/article/image/<首位>/<aid>/<aid>s.jpg，
/// 首位 = 4 位补零后的首位（2014→2，1→0，与详情页封面规则一致）。
String _coverPath(String aid) {
  final padded = aid.padLeft(4, '0');
  return '${padded[0]}/$aid/${aid}s.jpg';
}
