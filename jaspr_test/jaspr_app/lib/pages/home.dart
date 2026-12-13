import 'package:jaspr/dom.dart';
import 'package:jaspr/jaspr.dart';

import '../fixture.dart';
import '../extract.dart';

/// jaspr-runtime test: run the novvera list-extraction logic (ported from
/// LinovelibClient) against the bundled real linovelib homepage snapshot and
/// render the parsed sections.
class Home extends StatelessComponent {
  const Home({super.key});

  @override
  Component build(BuildContext context) {
    final sections = homeSections(kLinovelibHomeHtml);
    final totalItems = sections.fold<int>(0, (n, s) => n + s.$2.length);
    final withCovers = sections.fold<int>(
        0,
        (n, s) =>
            n + s.$2.where((i) => i['cover']!.startsWith('http')).length);

    return section([
      h1([.text('Jaspr APK harness')]),
      p([.text('extraction test vs bundled linovelib homepage snapshot:')]),
      div(classes: 'stats', [
        p([.text('sections parsed: ${sections.length}')]),
        p([.text('items extracted: $totalItems')]),
        p([.text('items with cover url: $withCovers')]),
      ]),
      if (sections.isEmpty)
        p([.text('NO SECTIONS PARSED — logic/runtime check FAILED')])
      else
        for (final (title, items) in sections)
          div(classes: 'sec', [
            h2([.text('$title (${items.length})')]),
            p([.text(items.take(3).map((i) => i['name']).join(' · '))]),
          ]),
    ]);
  }
}
