import 'dart:convert';
import 'dart:io';

import 'package:cache/actions/action_registry.dart';
import 'package:cache/actions/app_actions.dart';
import 'package:cache/actions/notebook_actions.dart';
import 'package:cache/actions/setup_status.dart';
import 'package:cache/search/core_config.dart';
import 'package:cache/weather/places.dart';
import 'package:cache_search/cache_search.dart';

/// A disposable app-layout profile. The native core may write databases and
/// index state here; immutable ZIM files may be linked into docs/zims.
Future<SearchCore> openProfile(Directory profile, String shim, DateTime clock) async {
  final docs = Directory('${profile.path}/docs');
  final support = Directory('${profile.path}/support');
  final sources = <SourceConfig>[];
  for (final entry in Directory('${docs.path}/zims').listSync()) {
    if (entry.path.endsWith('.zim')) {
      sources.add(
        SourceConfig.zim(
          path: entry.path,
          indexDir:
              '${support.path}/indexes/${entry.uri.pathSegments.last}.idx',
        ),
      );
    }
  }
  for (final dir in Directory(
    '${docs.path}/libraries',
  ).listSync().whereType<Directory>()) {
    sources.add(
      SourceConfig.library(
        path: '${dir.path}/shard',
        indexDir: '${support.path}/indexes/recon-library',
        settings: jsonDecode(
          File('${dir.path}/cache-library.json').readAsStringSync(),
        ),
      ),
    );
  }
  sources.sort((a, b) => a.path.compareTo(b.path));
  if (sources.isEmpty) {
    throw StateError('The evaluation profile has no library sources.');
  }
  final extra = buildCoreExtras(
    filesDir: docs,
    supportDir: support,
    shim: shim,
  );
  // Use only local data. The app's region service normally selects the local
  // road build; a headless profile supplies it without starting that service.
  extra.remove('regions');
  extra.remove('layers');
  extra.remove('video');
  extra.remove('routing');
  extra['places'] = jsonDecode(File('${profile.path}/places.json').readAsStringSync())['places'];
  extra['indexes_dir'] = '${support.path}/shared-indexes';
  final core = await SearchCore.open(sources, extra: extra);
  try {
    await core.liveSetFetchPolicy(null);
    await core.setWeb(online: false);
    // Fixed, public city-center location for questions relative to the phone.
    await core.setLocation(
      43.615,
      -116.202,
      accuracyM: 100,
      fixedAt: clock.toUtc().toIso8601String(),
    );
    return core;
  } catch (_) {
    await core.close();
    rethrow;
  }
}

Future<ActionRegistry> installActions(SearchCore core, String model, EvalState state) async {
  final registry = ActionRegistry();
  final status = await core.status();
  Future<List<SetupItem>> empty() async => [];
  Never noUi() => throw const ActionFailure(
    'not_set_up',
    'No interactive screen in this evaluation.',
  );
  final actions = AppActions(
    registry: registry,
    setup: SetupDeps(
      connection: () async => [const SetupItem('Network', 'Offline')],
      regions: empty,
      libraries: () async => [
        for (final s in status) SetupItem('Source', s.title),
      ],
      liveData: empty,
      webSearch: () async => [const SetupItem('Web search', 'Off')],
      places: empty,
      models: () async => [const SetupItem('Model', 'Comparison arm')],
      location: () async => [SetupItem('Location', state.locationName)],
    ),
    // Saving a place needs no screen in the app (the action's card is the confirmation), so the evaluation records the
    // save and answers as the app would; the harness writes the saves into the question's result.
    places: PlacesDeps(
      save: ({required name, required lat, required lon, label}) async =>
          state.save(name: name, lat: lat, lon: lon, label: label),
      list: () async => [
        for (final (i, p) in state.saved.indexed)
          SavedPlaceRecord(
            key: 'eval-${i + 1}',
            name: p['name'] as String,
            lat: p['lat'] as double,
            lon: p['lon'] as double,
            label: p['label'] as String?,
          ),
      ],
    ),
    watch: WatchDeps(
      choices: () async => [
        const WatchPlace(
          id: 'here',
          kind: PlaceKind.here,
          name: 'Boise',
          subtitle: '',
        ),
      ],
      watched: () => {},
      setWatched: (_, _) => noUi(),
    ),
    sources: SourceDeps(
      available: (_) => false,
      needsKey: (_) => false,
      setOn: (_, _) async => noUi(),
    ),
  );
  await actions.publishAll();
  // Setup status reports the replay clock, the same "now" the model is told, not the machine's clock. The app's own
  // handler takes the time from DateTime.now; the evaluation publishes the same definition with the replay clock.
  final setup = actions.setup;
  registry.publish('app', [kSetupStatusDefinition], {
    'app.setup_status': (f) => runSetupStatus(setup, f, now: () => state.clock),
  });
  final installed = await core.actSetDefinitions([
    ...registry.definitions,
    ...notebookActions([]),
  ]);
  if ((installed['rejected'] as List).isNotEmpty ||
      (installed['not_listed'] as List).isNotEmpty) {
    throw StateError('Core did not install the evaluation actions: $installed');
  }
  return registry;
}

/// What the evaluation's stand-in screens hold for the question being run: where the phone is (per question) and the
/// places the assistant saved. The harness writes the saves into that question's result row.
class EvalState {
  EvalState({required this.clock});

  /// The replay clock: setup status reports this time, the same "now" the model is told.
  final DateTime clock;
  String locationName = 'Boise, Idaho';
  final List<Map<String, dynamic>> saved = [];
  var _next = 1;

  /// A save made during the evaluation: recorded and answered as the app's saved place would be.
  SavedPlaceRecord save({required String name, required double lat, required double lon, String? label}) {
    final record = SavedPlaceRecord(key: 'eval-${_next++}', name: name, lat: lat, lon: lon, label: label);
    saved.add({'name': name, 'lat': lat, 'lon': lon, 'label': ?label});
    return record;
  }

  /// Before each question: that question's location, and no saves carried over from the one before.
  void startQuestion(String location) {
    locationName = location;
    saved.clear();
    _next = 1;
  }
}
