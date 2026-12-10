// The Nearby group invite as it shows over a page that is not Sharing (here a stand-in Library page), dark and light, 360 x 800 points at 3x.
// flutter test test_shots/groups_nearby_invite_renders_test.dart --update-goldens  (pictures in test_shots/groups_nearby/)

import 'package:cache/groups/groups_pages.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test/support/groups_rig.dart';
import 'shot_kit.dart';

class _OtherPage extends StatelessWidget {
  const _OtherPage();
  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Library')),
        body: ListView(children: const [
          ListTile(leading: Icon(Icons.menu_book_outlined), title: Text('Field guide to Idaho birds'), subtitle: Text('Book')),
          ListTile(leading: Icon(Icons.map_outlined), title: Text('Boise National Forest'), subtitle: Text('Map area')),
          ListTile(leading: Icon(Icons.article_outlined), title: Text('Wilderness first aid'), subtitle: Text('Guide')),
        ]),
      );
}

void main() {
  for (final theme in [CacheThemeId.dark, CacheThemeId.light]) {
    testWidgets('nearby invite over another page (${theme.name})', (tester) async {
      await loadShotFonts();
      final g = await GroupsRig.create(tester);
      g.fake.invites.add({'invite': 'inv1', 'group': 'g9', 'name': 'Family', 'members': 4, 'from': 'Matt\'s Pixel', 'words': ['maple', 'river', 'lamp'], 'expires': DateTime.now().millisecondsSinceEpoch + 100000});
      await g.start(tester);
      phone(tester, size: const Size(360, 800), ratio: 3);
      await tester.pumpWidget(shotApp(GroupInviteGate(env: g.env, child: const _OtherPage()), theme: theme, insets: const EdgeInsets.only(top: 40, bottom: 24)));
      await g.settle(tester, ms: 120);
      expect(find.text('Matt\'s Pixel invites you to Family'), findsOneWidget);
      await snap(tester, 'groups_nearby', 'nearby-invite-over-library-${theme.name}');
      await g.dispose(tester);
    });
  }
}
