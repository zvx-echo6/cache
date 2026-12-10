// The Groups screens as built (feat/groups-screens-20261209), drawn in the app's real themes at 360 x 800 points, 3x (1080 x 2400), in the
// order of the owner-approved "Groups pictures v2". The screens are the real pages on a fake sharing engine (test/support/groups_rig.dart),
// reached by the real taps. The live map is a platform view and is not drawn in a test: the map behind the member pictures is a stand-in
// painted here, and the members on it are drawn from the same GeoJSON the map layer receives (GroupsMapState.geoJson), not from the layer.
// flutter test test_shots/groups_screens_renders_test.dart --update-goldens  (pictures in test_shots/groups_screens/)

import 'dart:math' as math;

import 'package:cache/groups/groups_env.dart';
import 'package:cache/groups/groups_map_state.dart';
import 'package:cache/groups/groups_map_ui.dart';
import 'package:cache/groups/groups_pages.dart';
import 'package:cache/location/location_service.dart';
import 'package:cache/maps/ui/layer_sheet.dart';
import 'package:cache/nav/units.dart';
import 'package:cache/settings/location_access.dart';
import 'package:cache/sharing/nearby.dart';
import 'package:cache/screens/settings/sharing_page.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test/support/groups_rig.dart';
import '../test/support/settings_rig.dart';
import 'shot_kit.dart';

const _out = 'groups_screens';

/// A place `dx` metres east and `dy` metres north of the stand-in map's centre (43.600, -116.212).
({double lat, double lon}) _ll(double dx, double dy) => (lat: 43.600 + dy / 111320, lon: -116.212 + dx / (111320 * math.cos(43.6 * math.pi / 180)));

Future<void> _show(WidgetTester tester, GroupsRig g, Widget page, CacheThemeId theme) async {
  phone(tester, size: const Size(360, 800), ratio: 3);
  await tester.pumpWidget(shotApp(page, theme: theme, insets: const EdgeInsets.only(top: 40, bottom: 24)));
  await g.settle(tester, ms: 80);
}

Future<void> _tap(WidgetTester tester, GroupsRig g, String key) async {
  final f = find.byKey(ValueKey(key));
  await tester.ensureVisible(f);
  await tester.tap(f);
  await g.settle(tester, ms: 80);
}

Future<void> _scrollEnd(WidgetTester tester, GroupsRig g) async {
  await tester.drag(find.byType(ListView).first, const Offset(0, -3000));
  await g.settle(tester);
}

String _t(CacheThemeId t) => t.name;

// ---- the made-up family (the names and times of the v2 pictures) ----

Future<GroupsRig> _family(WidgetTester tester, {bool admin = true, bool sharing = true, bool empty = false, String me = 'Matt\'s Pixel', bool paused = false}) async {
  final g = await GroupsRig.create(tester);
  g.clock = DateTime(2026, 12, 9, 15, 0);
  final now = g.clock;
  final real = DateTime.now();
  final noon = DateTime(now.year, now.month, now.day, 13, 5);
  final until = DateTime(now.year, now.month, now.day, 15, 15);
  List<Map<String, Object?>> who() => empty
      ? [member('me', me, admin: true, me: true)]
      : [
          admin ? member('me', me, admin: true, me: true) : member('adm', 'Matt\'s Pixel', admin: true),
          member('iph', 'iPhone'),
          admin ? member('jake', 'Jake\'s phone') : member('me', me, me: true),
          member('truck', 'Truck tablet'),
          member('kid', 'Kids\' tablet'),
          member('dad', 'Dad\'s phone'),
          member('mom', 'Mom\'s phone'),
        ];
  g.fake
    ..add('g1', 'Family', admin: admin, state: paused ? 'paused' : (sharing ? 'sharing' : 'off'), precision: 'exact', pausedUntil: paused ? until.millisecondsSinceEpoch ~/ 1000 : null, who: who())
    ..add('g2', 'Hunting camp', who: [for (var i = 0; i < 9; i++) member(i == 0 ? 'me' : 'h$i', i == 0 ? me : 'Hunter $i', admin: i == 0, me: i == 0)])
    ..positions['g1'] = empty
        ? []
        : [
            position('iph', 'iPhone', at: now.subtract(const Duration(minutes: 2)), lat: _ll(-1300, -300).lat, lon: _ll(-1300, -300).lon),
            position('jake', 'Jake\'s phone', precision: 'approx', lat: _ll(1000, -1500).lat, lon: _ll(1000, -1500).lon, acc: 1609, at: now.subtract(const Duration(minutes: 10))),
            position('truck', 'Truck tablet', at: now.subtract(const Duration(minutes: 2)), lat: _ll(0, 1700).lat, lon: _ll(0, 1700).lon),
            position('kid', 'Kids\' tablet', state: 'last_known', lat: _ll(-900, -2300).lat, lon: _ll(-900, -2300).lon, at: noon),
            position('dad', 'Dad\'s phone', state: 'paused', lat: null, lon: null, until: until),
            position('mom', 'Mom\'s phone', state: 'off', lat: null, lon: null),
          ];
  // the second group: three of its members sharing now
  g.fake.positions['g2'] = [for (var i = 1; i <= 3; i++) position('h$i', 'Hunter $i', lat: 43.7 + i / 100, lon: -116.1, at: now)];
  g.fake.peers
    ..add({'id': 'iph', 'name': 'iPhone', 'linked': 1, 'last_seen': real.millisecondsSinceEpoch, 'via': 'wifi'})
    ..add({'id': 'kid', 'name': 'Kids\' tablet', 'linked': 1, 'last_seen': real.subtract(const Duration(hours: 2)).millisecondsSinceEpoch, 'via': null, 'error': 'unreachable'})
    ..add({'id': 'truck', 'name': 'Truck tablet', 'linked': 1, 'last_seen': real.subtract(const Duration(minutes: 2)).millisecondsSinceEpoch, 'via': 'entry:e1'})
    ..add({'id': 'laptop', 'name': 'Work laptop', 'linked': 1, 'last_seen': real.millisecondsSinceEpoch, 'via': 'wifi'});
  g.fake.entries.add({'id': 'e1', 'host': 'relay.example.net', 'port': 4242, 'private': false, 'network_name': null, 'has_passphrase': false, 'on': true, 'cap_bytes': 50 << 20, 't': 1, 'dev': 'me', 'status': 'connected', 'checked': real.millisecondsSinceEpoch});
  g.fake.nearby.add({'id': 'n1', 'name': 'Jake\'s phone', 'via': 'wifi', 'kind': 'phone'});
  await g.start(tester, nearby: () => NearbyController(g.sharing.callQuiet, every: const Duration(days: 1)));
  await g.sharing.refresh();
  return g;
}

void _both(String name, Future<void> Function(WidgetTester tester, CacheThemeId theme) body) {
  for (final theme in [CacheThemeId.dark, CacheThemeId.light]) {
    testWidgets('$name (${theme.name})', (tester) => body(tester, theme));
  }
}

// ---- the drawn stand-in map (as in v2: not the real map widget) ----
class _MapPainter extends CustomPainter {
  _MapPainter(this.bg, this.road, this.major);
  final Color bg, road, major;
  @override
  void paint(Canvas c, Size s) {
    c.drawRect(Offset.zero & s, Paint()..color = bg);
    final p = Paint()..color = road..style = PaintingStyle.stroke..strokeWidth = 5..strokeCap = StrokeCap.round;
    final m = Paint()..color = major..style = PaintingStyle.stroke..strokeWidth = 11..strokeCap = StrokeCap.round;
    for (var i = 0; i < 9; i++) {
      c.drawLine(Offset(-10, 90.0 + i * 85), Offset(s.width + 10, 70.0 + i * 85 + (i.isEven ? 14 : -10)), p);
    }
    for (var i = 0; i < 6; i++) {
      c.drawLine(Offset(30.0 + i * 70, -10), Offset(50.0 + i * 70 - (i.isOdd ? 20 : 0), s.height + 10), p);
    }
    c.drawPath(Path()..moveTo(-10, s.height * .72)..cubicTo(s.width * .3, s.height * .6, s.width * .6, s.height * .5, s.width + 10, s.height * .3), m);
    c.drawPath(Path()..moveTo(s.width * .25, -10)..cubicTo(s.width * .3, s.height * .3, s.width * .55, s.height * .55, s.width * .6, s.height + 10), m);
  }

  @override
  bool shouldRepaint(_) => false;
}

/// The members, drawn from the GeoJSON the map layer gets: an exact member a dot with their initial and a label, an approximate one an
/// area (a circle to scale) with the initial in the middle, a last-known member faded. [ptPerM] is the stand-in map's scale.
class _MembersDrawn extends StatelessWidget {
  const _MembersDrawn(this.state, {required this.centre, required this.size});
  final GroupsMapState state;
  final ({double lat, double lon}) centre;
  final Size size;

  static const ptPerM = 130 / 1609.0;

  Offset _at(double lat, double lon) {
    final dy = (centre.lat - lat) * 111320;
    final dx = (lon - centre.lon) * 111320 * math.cos(centre.lat * math.pi / 180);
    return Offset(size.width / 2 + dx * ptPerM, size.height / 2 + dy * ptPerM);
  }

  @override
  Widget build(BuildContext context) {
    final out = <Widget>[];
    for (final m in state.members) {
      final p = m.position;
      final o = _at(p.lat!, p.lon!);
      final dim = m.lastKnown ? 0.4 : 1.0;
      final age = shortAgeOf(m, state);
      final label = m.lastKnown ? '${m.name} · last known $age' : '${m.name} · $age';
      Widget pill() => Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
        decoration: BoxDecoration(color: const Color(0xCC000000), borderRadius: BorderRadius.circular(10)),
        child: Text(label, softWrap: false, style: const TextStyle(fontSize: 12, color: Colors.white)),
      );
      if (m.approximate) {
        final r = math.max((p.accuracyM ?? 0) / 2, kApproxRadiusM) * ptPerM;
        out.add(Positioned(
          left: o.dx - r, top: o.dy - r,
          child: Opacity(
            opacity: dim,
            child: Container(
              width: r * 2, height: r * 2,
              decoration: BoxDecoration(color: m.color.withValues(alpha: 0.2), shape: BoxShape.circle, border: Border.all(color: m.color.withValues(alpha: 0.75), width: 1.5)),
              alignment: Alignment.center,
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                CircleAvatar(radius: 11, backgroundColor: m.color, child: Text(m.initial, style: const TextStyle(fontSize: 13, color: Color(0xFF101010), fontWeight: FontWeight.w600))),
                const SizedBox(height: 4),
                SizedBox(height: 24, child: OverflowBox(maxWidth: 260, child: pill())),
              ]),
            ),
          ),
        ));
      } else {
        out.add(Positioned(
          left: o.dx - 100, top: o.dy - 11, width: 200,
          child: Opacity(
            opacity: dim,
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Container(
                width: 22, height: 22,
                alignment: Alignment.center,
                decoration: BoxDecoration(color: m.color, shape: BoxShape.circle, border: Border.all(color: Colors.white, width: 2)),
                child: Text(m.initial, style: const TextStyle(fontSize: 13, color: Color(0xFF101010), fontWeight: FontWeight.w600)),
              ),
              const SizedBox(height: 3),
              pill(),
            ]),
          ),
        ));
      }
    }
    // this phone's own position, as the map draws it (blue)
    final me = _at(centre.lat, centre.lon);
    out.add(Positioned(
      left: me.dx - 20, top: me.dy - 20,
      child: Container(width: 40, height: 40, decoration: BoxDecoration(color: const Color(0xFF4285F4).withValues(alpha: 0.25), shape: BoxShape.circle), alignment: Alignment.center,
        child: Container(width: 18, height: 18, decoration: BoxDecoration(color: const Color(0xFF4285F4), shape: BoxShape.circle, border: Border.all(color: Colors.white, width: 3)))),
    ));
    return Stack(children: out);
  }

  static String shortAgeOf(MapMember m, GroupsMapState s) {
    final at = m.position.at;
    if (at == null) return '';
    final d = s.now.difference(at);
    if (d.inSeconds < 60) return 'now';
    if (d.inMinutes < 60) return '${d.inMinutes} min';
    return '${d.inHours} h';
  }
}

Widget _mapScreen(GroupsRig g) => Builder(builder: (c) {
  final k = c.t;
  const dark = [Color(0xFF1B2227), Color(0xFF2E383F), Color(0xFF45525B)];
  const light = [Color(0xFFE9EDE6), Color(0xFFFFFFFF), Color(0xFFF4C86A)];
  final isDark = Theme.of(c).brightness == Brightness.dark;
  final pal = isDark ? dark : light;
  return Scaffold(
    body: Stack(children: [
      Positioned.fill(child: CustomPaint(painter: _MapPainter(pal[0], pal[1], pal[2]))),
      Positioned.fill(child: LayoutBuilder(builder: (c, box) => _MembersDrawn(g.map, centre: (lat: 43.600, lon: -116.212), size: box.biggest))),
      Positioned(
        left: 14, bottom: 40,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('about 1 mile', style: TextStyle(fontSize: 11, color: k.secondary)),
          Container(width: 130, height: 4, margin: const EdgeInsets.only(top: 2), decoration: BoxDecoration(color: k.secondary, borderRadius: BorderRadius.circular(2))),
        ]),
      ),
      Positioned(left: 12, top: 52, child: GroupSharingChip(state: g.map, onTap: () => showGroupSharingSheet(c, g.map))),
      Positioned(
        right: 12, top: 52,
        child: Column(children: [
          for (final i in [Icons.layers_outlined, Icons.my_location])
            Padding(padding: const EdgeInsets.only(bottom: 10), child: CircleAvatar(radius: 22, backgroundColor: k.surface, child: Icon(i, color: k.text))),
        ]),
      ),
    ]),
  );
});

Future<void> _mapShown(WidgetTester tester, GroupsRig g, CacheThemeId theme) async {
  g.map.setActive(true);
  await g.settle(tester, ms: 120);
  await _show(tester, g, _mapScreen(g), theme);
  await g.settle(tester, ms: 120);
}

void main() {
  setUpAll(loadShotFonts);

  _both('01 sharing groups', (tester, theme) async {
    final g = await _family(tester);
    await _show(tester, g, SharingPage(sharing: g.sharing, groups: g.env), theme);
    await _scrollEnd(tester, g);
    // scroll so the Groups section sits at the bottom of the screen, as in v2: the page is long (the kinds below it): scroll up a bit
    await tester.dragUntilVisible(find.text('Ways to connect').first, find.byType(ListView).first, const Offset(0, 80));
    await g.settle(tester);
    await snap(tester, _out, '01-sharing-groups-${_t(theme)}');
    await g.dispose(tester);
  });

  _both('02 create group', (tester, theme) async {
    final g = await _family(tester);
    await _show(tester, g, CreateGroupPage(env: g.env), theme);
    await tester.enterText(find.byKey(const ValueKey('group-name')), 'Family');
    FocusManager.instance.primaryFocus?.unfocus();
    await g.settle(tester);
    await snap(tester, _out, '02-create-group-${_t(theme)}');
    await g.dispose(tester);
  });

  _both('03a group page top', (tester, theme) async {
    final g = await _family(tester);
    await _show(tester, g, GroupPage(env: g.env, groupId: 'g1'), theme);
    await snap(tester, _out, '03a-group-page-top-${_t(theme)}');
    await g.dispose(tester);
  });

  _both('03b group page scrolled', (tester, theme) async {
    final g = await _family(tester);
    await _show(tester, g, GroupPage(env: g.env, groupId: 'g1'), theme);
    await _scrollEnd(tester, g);
    await snap(tester, _out, '03b-group-page-scrolled-${_t(theme)}');
    await g.dispose(tester);
  });

  _both('03c group page empty', (tester, theme) async {
    final g = await _family(tester, empty: true, sharing: false);
    await _show(tester, g, GroupPage(env: g.env, groupId: 'g1'), theme);
    await snap(tester, _out, '03c-group-page-empty-${_t(theme)}');
    await g.dispose(tester);
  });

  _both('03d group page paused', (tester, theme) async {
    final g = await _family(tester, paused: true);
    await _show(tester, g, GroupPage(env: g.env, groupId: 'g1'), theme);
    await snap(tester, _out, '03d-group-page-paused-${_t(theme)}');
    await g.dispose(tester);
  });

  _both('04 add device', (tester, theme) async {
    final g = await _family(tester);
    // the group has the iPhone and Kids' tablet already; the truck tablet and the work laptop are not in it
    g.fake.members['g1']!.removeWhere((m) => m['dev'] == 'truck');
    await _show(tester, g, AddDevicesPage(env: g.env, groupId: 'g1'), theme);
    await g.settle(tester, ms: 120);
    await tester.tap(find.byKey(const ValueKey('linked-truck')));
    await g.settle(tester);
    await snap(tester, _out, '04-add-device-${_t(theme)}');
    await g.dispose(tester);
  });

  _both('04b invite code', (tester, theme) async {
    final g = await _family(tester);
    await _show(tester, g, InviteCodePage(env: g.env, groupId: 'g1'), theme);
    await snap(tester, _out, '04b-invite-code-${_t(theme)}');
    await g.dispose(tester);
  });

  _both('04c nearby invite, inviting phone', (tester, theme) async {
    final g = await _family(tester);
    g.fake.members['g1']!.removeWhere((m) => m['dev'] == 'truck');
    await _show(tester, g, AddDevicesPage(env: g.env, groupId: 'g1'), theme);
    await g.settle(tester, ms: 120);
    await _tap(tester, g, 'invite-n1');
    await snap(tester, _out, '04c-nearby-invite-${_t(theme)}');
    await g.dispose(tester);
  });

  _both('04d nearby invite, invited phone', (tester, theme) async {
    final g = await _family(tester);
    g.fake.invites.add({'invite': 'inv1', 'group': 'g9', 'name': 'Family', 'members': 4, 'from': 'Matt\'s Pixel', 'words': ['maple', 'river', 'lamp'], 'expires': DateTime.now().millisecondsSinceEpoch + 100000});
    g.fake.groups.clear();
    g.fake.bump();
    await g.groups.refresh();
    await _show(tester, g, SharingPage(sharing: g.sharing, groups: g.env), theme);
    await g.settle(tester, ms: 120);
    await snap(tester, _out, '04d-nearby-invite-invited-phone-${_t(theme)}');
    await g.dispose(tester);
  });

  _both('05 join group', (tester, theme) async {
    final g = await _family(tester);
    await _show(tester, g, JoinGroupPage(env: GroupsEnv(groups: g.groups, scanner: FakeLinkScanner('CACHE-7K2M-Q9XD-4HPA-R3WE')), initialCode: 'CACHE-7K2M-Q9XD-4HPA-R3WE'), theme);
    await g.settle(tester);
    await snap(tester, _out, '05-join-group-${_t(theme)}');
    await g.dispose(tester);
  });

  _both('05b share your location', (tester, theme) async {
    final g = await _family(tester, admin: false, sharing: false, me: 'Jake\'s phone');
    await _show(tester, g, GroupPage(env: g.env, groupId: 'g1', askToShare: true), theme);
    await g.settle(tester, ms: 120);
    await snap(tester, _out, '05b-share-your-location-${_t(theme)}');
    await g.dispose(tester);
  });

  _both('06 remove device', (tester, theme) async {
    final g = await _family(tester);
    await _show(tester, g, GroupPage(env: g.env, groupId: 'g1'), theme);
    await _scrollEnd(tester, g);
    await _tap(tester, g, 'member-kid');
    await _tap(tester, g, 'member-remove');
    await snap(tester, _out, '06-remove-device-${_t(theme)}');
    await g.dispose(tester);
  });

  _both('06b only admin leaving', (tester, theme) async {
    final g = await _family(tester);
    await _show(tester, g, GroupPage(env: g.env, groupId: 'g1'), theme);
    await _scrollEnd(tester, g);
    await _tap(tester, g, 'leave-group');
    await snap(tester, _out, '06b-only-admin-leaving-${_t(theme)}');
    await g.dispose(tester);
  });

  _both('07 map members', (tester, theme) async {
    final g = await _family(tester);
    await _mapShown(tester, g, theme);
    await snap(tester, _out, '07-map-members-${_t(theme)}');
    await g.dispose(tester);
  });

  _both('07b sharing sheet', (tester, theme) async {
    final g = await _family(tester);
    await _mapShown(tester, g, theme);
    await _tap(tester, g, 'group-chip');
    await snap(tester, _out, '07b-sharing-sheet-${_t(theme)}');
    await g.dispose(tester);
  });

  _both('07c layers groups', (tester, theme) async {
    final g = await _family(tester);
    await _mapShown(tester, g, theme);
    final ctx = tester.element(find.byType(Scaffold).first);
    showModalBottomSheet<void>(
      context: ctx,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      constraints: BoxConstraints(maxWidth: 560, maxHeight: 800 * 0.8),
      builder: (c) => LayerSheet(maps: g.r.maps, location: g.r.location, groupsMap: g.map),
    );
    await g.settle(tester, ms: 120);
    await tester.drag(find.byType(ListView).last, const Offset(0, -2000));
    await g.settle(tester);
    await snap(tester, _out, '07c-layers-groups-${_t(theme)}');
    await g.dispose(tester);
  });

  _both('08 member sheet', (tester, theme) async {
    final g = await _family(tester);
    await _mapShown(tester, g, theme);
    final m = g.map.members.firstWhere((m) => m.name == 'Truck tablet');
    final ctx = tester.element(find.byType(Scaffold).first);
    showMemberSheet(ctx, state: g.map, member: m, fmt: const Fmt(UnitSystem.imperial), from: (lat: 43.60, lon: -116.18), onDirections: (_) {});
    await g.settle(tester, ms: 120);
    await snap(tester, _out, '08-member-sheet-${_t(theme)}');
    await g.dispose(tester);
  });

  for (final ios in [false, true]) {
    _both('09 explainer ${ios ? 'iphone' : 'android'}', (tester, theme) async {
      final g = await _family(tester, sharing: false);
      final loc = LocationService(source: RigPositionSource(), settingsDirOverride: g.r.dir);
      final env = GroupsEnv(groups: g.groups, location: loc, access: FakeAccess(LocationAccess.whileUsing), ios: ios, nearby: g.env.nearby);
      await _show(tester, g, GroupPage(env: env, groupId: 'g1'), theme);
      await _tap(tester, g, 'share-switch');
      await snap(tester, _out, '${ios ? '09b-location-iphone' : '09a-location-android'}-${_t(theme)}');
      loc.dispose();
      await g.dispose(tester);
    });
  }
}
