import 'package:cache/actions/action_registry.dart';
import 'package:cache/actions/app_actions.dart';
import 'package:cache/actions/setup_status.dart';
import 'package:cache/chat/ask_target.dart';
import 'package:cache/weather/curated.dart';
import 'package:cache/weather/places.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter_test/flutter_test.dart';

import 'nav_fakes.dart';

class Fakes {
  final saved = <SavedPlaceRecord>[const SavedPlaceRecord(key: 'k1', name: 'Home', lat: 43.6, lon: -116.2, label: 'Boise')];
  final watched = <String>{'here'};
  final rowsOn = <String>{};
  bool available = true;
  bool missingKey = false;
  bool guiding = false;
  bool supportsLiveNavigation = true;
  bool previewOk = true;
  final calls = <String>[];

  AppActions actions(ActionRegistry reg) => AppActions(
        registry: reg,
        setup: SetupDeps(
          connection: () async => [const SetupItem('Network', 'Wi-Fi')],
          regions: () async => const [],
          libraries: () async => const [],
          liveData: () async => const [],
          webSearch: () async => [const SetupItem('Kagi key', 'not set')],
          places: () async => const [],
          models: () async => const [],
          location: () async => const [],
        ),
        places: PlacesDeps(
          save: ({required name, required lat, required lon, label}) async {
            final p = SavedPlaceRecord(key: 'k${saved.length + 1}', name: name, lat: lat, lon: lon, label: label);
            saved.add(p);
            return p;
          },
          list: () async => List.of(saved),
        ),
        watch: WatchDeps(
          choices: () async => [
            const WatchPlace(id: 'here', kind: PlaceKind.here, name: 'Pine Hollow, ID', subtitle: ''),
            for (final s in saved) WatchPlace(id: 'place:${s.key}', kind: PlaceKind.saved, name: s.name, subtitle: '', lat: s.lat, lon: s.lon, key: s.key),
          ],
          watched: () => watched,
          setWatched: (id, on) => on ? watched.add(id) : watched.remove(id),
        ),
        sources: SourceDeps(
          available: (_) => available,
          needsKey: (_) => missingKey,
          setOn: (r, on) async => on ? rowsOn.add(r.title) : rowsOn.remove(r.title),
        ),
        navigation: NavigationDeps(
          supportsLiveNavigation: supportsLiveNavigation,
          route: (id) async => id == 'r1' ? MapRoute.fromJson(fakeRouteJson(id: 'r1')) : throw StateError('evicted'),
          guiding: () => guiding,
          preview: (r) {
            calls.add('preview ${r.routeId}');
            return previewOk;
          },
          start: () async => calls.add('start'),
          show: () => calls.add('show'),
        ),
      );
}

void main() {
  late ActionRegistry reg;
  late Fakes f;

  setUp(() async {
    reg = ActionRegistry();
    f = Fakes();
    await f.actions(reg).publishAll();
  });

  test('every app action is installed, in module order', () {
    expect(reg.rejected, isEmpty);
    expect([for (final d in reg.definitions) d['id']],
        ['app.setup_status', 'places.save', 'places.list', 'weather.watch_add', 'weather.watch_remove', 'home.source_switch', 'navigation.start']);
    expect(reg.definition('places.save')!.json['effect'], 'change');
    expect(reg.definition('places.list')!.json['effect'], 'read');
    expect(reg.definition('navigation.start')!.json['effect'], 'open');
    expect((reg.definition('weather.watch_add')!.json['fields'] as Map)['place']['enum'], ['Where I am', 'Home']);
    expect((reg.definition('home.source_switch')!.json['fields'] as Map)['source']['enum'], [for (final r in kCurated) sourceValue(r)]);
  });

  test('app.setup_status is listed first and answers with the setup', () async {
    expect(reg.definitions.first, kSetupStatusDefinition);
    final r = await reg.run('app.setup_status', {'area': 'web_search'});
    expect(r['status'], 'done');
    expect((r['result'] as Map)['sections'], [
      {'address': 'app:setup/web_search', 'title': 'Web search', 'items': [{'label': 'Kagi key', 'value': 'not set'}], 'guide': 'Cache guide: 4. Services and keys: Web search with Kagi'},
    ]);
  });

  test('places.save saves the resolved place and the watch list learns it', () async {
    final r = await reg.run('places.save', {'name': 'Elk camp', 'place': {'lat': 44.21, 'lon': -114.93, 'label': 'Near Stanley'}, 'note': ''}, confirmId: 'c1');
    expect(r['status'], 'done');
    expect(r['result'], {'name': 'Elk camp', 'lat': 44.21, 'lon': -114.93, 'label': 'Near Stanley'});
    expect(f.saved.last.name, 'Elk camp');
    expect((reg.definition('weather.watch_add')!.json['fields'] as Map)['place']['enum'], ['Where I am', 'Home', 'Elk camp']);
    await reg.run('places.save', {'name': 'Spring', 'place': {'lat': 44.0, 'lon': -115.0}, 'note': 'Good water'});
    expect(f.saved.last.label, 'Good water');
  });

  test('places.list returns the saved places', () async {
    final r = await reg.run('places.list', {});
    expect(r['result'], {
      'places': [
        {'name': 'Home', 'lat': 43.6, 'lon': -116.2, 'label': 'Boise'},
      ],
    });
  });

  // The screens name "Where I am" after its town; the assistant's list keeps the old label (model input, undecided).
  test('the assistant still sees "Where I am" whatever the screens call it', () async {
    expect((reg.definition('weather.watch_add')!.json['fields'] as Map)['place']['enum'], ['Where I am', 'Home']);
    expect((reg.definition('weather.watch_add')!.json['fields'] as Map)['place']['enum'], isNot(contains('Pine Hollow, ID')));
  });

  test('watch add and remove change the Places list', () async {
    expect((await reg.run('weather.watch_add', {'place': 'Home'}))['result'], {'place': 'Home', 'watched': true});
    expect(f.watched, {'here', 'place:k1'});
    await reg.run('weather.watch_remove', {'place': 'Where I am'});
    expect(f.watched, {'place:k1'});
    f.saved.clear();
    final gone = (await reg.run('weather.watch_add', {'place': 'Home'}))['error'];
    expect(gone, {'type': 'not_found', 'detail': 'That place is no longer saved or downloaded.'});
    expect((await reg.run('weather.watch_remove', {'place': 'Home'}))['error'], gone);
  });

  test('home.source_switch switches the row, or says why not', () async {
    expect((await reg.run('home.source_switch', {'source': 'wildfires', 'on': true}))['result'], {'source': 'Wildfires', 'on': true});
    expect(f.rowsOn, {'Wildfires'});
    await reg.run('home.source_switch', {'source': 'wildfires', 'on': false});
    expect(f.rowsOn, isEmpty);
    f.missingKey = true;
    final noKey = (await reg.run('home.source_switch', {'source': 'satellite_fire_hotspots', 'on': true}))['error'];
    expect(noKey['type'], 'needs_key');
    expect(noKey['detail'], "That source isn't available right now.");
    f.available = false;
    expect((await reg.run('home.source_switch', {'source': 'weather_alerts', 'on': true}))['error']['type'], 'not_set_up');
  });

  test('navigation.start previews the planned route, opens Maps and starts guidance', () async {
    final r = await reg.run('navigation.start', {'route_id': 'r1'});
    expect(r['result'], {'opened': 'Guidance to Cassia Regional Hospital'});
    expect(f.calls, ['preview r1', 'show', 'start']);
  });

  test('a Linux host omits live guidance and rejects a stale action without opening Maps', () async {
    f.supportsLiveNavigation = false;
    f.actions(reg).publishNavigation();
    expect(reg.definition('navigation.start'), isNull);
    final result = await reg.run('navigation.start', {'route_id': 'r1'});
    expect(result['ok'], isFalse);
    expect(result['error']['type'], 'unknown_action');
    expect(result.containsKey('result'), isFalse);
    expect(f.calls, isEmpty, reason: 'unsupported guidance must not preview, show or start');
    expect(reg.definition('places.list'), isNotNull);
    expect(reg.definition('places.save'), isNotNull);
    expect(reg.rejected, isEmpty);
  });

  test('navigation.start fails when guiding or the route is gone', () async {
    f.guiding = true;
    expect((await reg.run('navigation.start', {'route_id': 'r1'}))['error']['type'], 'busy');
    f.guiding = false;
    expect((await reg.run('navigation.start', {'route_id': 'old'}))['error']['type'], 'not_found');
    f.previewOk = false;
    expect((await reg.run('navigation.start', {'route_id': 'r1'}))['error']['type'], 'not_found');
    expect(f.calls, ['preview r1']);
  });

  test('places.save gives its card the place to open, and its Done the place that was saved', () async {
    const fields = {'name': 'Elk camp', 'place': {'lat': 44.21, 'lon': -114.93}};
    final before = reg.cardTargets('places.save', fields, null);
    expect(before?.lines.keys, ['Place']);
    expect(before?.done, isNull);
    final done = reg.cardTargets('places.save', fields, {'name': 'Elk camp', 'lat': 44.21, 'lon': -114.93});
    expect(done?.done, isA<AskPlace>());
    expect((done!.done! as AskPlace).title, 'Elk camp');
  });
}
