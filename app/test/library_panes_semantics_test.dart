import 'dart:io';

import 'package:cache/layout/adaptive.dart';
import 'package:cache/library/library_panes.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';

/// The Library's panes beside a sidebar, as the Linux desktop window has them. Each pane has a Navigator whose page route has a
/// barrier, and a barrier blocks the semantics of everything painted before it in its container: so a screen reader (and the
/// browser's accessibility tree) lost the sidebar and the panes to the left of the last one.
List<String> _reachable(WidgetTester tester) {
  final out = <String>[];
  bool visit(SemanticsNode n) {
    if (n.label.isNotEmpty) out.add(n.label);
    n.visitChildren(visit);
    return true;
  }

  visit(tester.getSemantics(find.byType(Navigator).first).owner!.rootSemanticsNode!);
  return out;
}

Widget _page(String title, List<String> rows, {void Function(BuildContext, String)? onTap}) => Scaffold(
  appBar: AppBar(title: Text(title)),
  body: ListView(children: [
    for (final r in rows) ListTile(title: Text(r), onTap: onTap == null ? null : () => onTap(_ctx!, r)),
  ]),
);

BuildContext? _ctx;

void main() {
  for (final size in [const Size(1920, 1080), const Size(1180, 820)]) {
    testWidgets('at ${size.width.toInt()}x${size.height.toInt()} the sidebar and every Library pane are in the semantics tree', (tester) async {
      final dir = Directory.systemTemp.createTempSync('lib-panes-');
      PanePrefs.testDir = dir;
      addTearDown(() {
        PanePrefs.testDir = null;
        dir.deleteSync(recursive: true);
      });
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final semantics = tester.ensureSemantics();
      final panes = GlobalKey<LibraryPanesState>();
      await tester.pumpWidget(MaterialApp(
        theme: buildTheme(CacheThemeId.dark),
        home: Scaffold(
          body: Row(
            children: [
              SizedBox(width: 200, child: ListView(children: const [ListTile(title: Text('Sidebar Home')), ListTile(title: Text('Sidebar Library'))])),
              Expanded(
                child: LibraryPanes(
                  key: panes,
                  root: (c) {
                    _ctx = c;
                    return _page('Library', ['Bookshelves', 'Wikipedia']);
                  },
                ),
              ),
            ],
          ),
        ),
      ));
      await tester.pumpAndSettle();
      panes.currentState!.open(_ctx!, 0, LibraryPageSpec('shelves', (_) => _page('Bookshelves page', ['Medical', 'Survival'])));
      await tester.pumpAndSettle();
      final reached = _reachable(tester);
      expect(reached, containsAll(['Sidebar Home', 'Sidebar Library']), reason: 'the sidebar is reachable');
      expect(reached, containsAll(['Bookshelves', 'Wikipedia']), reason: "the Library's own list is reachable");
      expect(reached, containsAll(['Medical', 'Survival']), reason: 'the open list is reachable');
      semantics.dispose();
    });
  }
}
