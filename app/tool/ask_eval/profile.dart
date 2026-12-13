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
Future<SearchCore> openProfile(Directory profile, String shim) async {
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
        indexDir: '${dir.path}/index',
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
  final tiles = Platform.environment['ASK_ROAD_TILES'];
  if (tiles != null) extra['routing']['valhalla']['tiles'] = tiles;
  final core = await SearchCore.open(sources, extra: extra);
  try {
    await core.liveSetFetchPolicy(null);
    await core.setWeb(online: false);
    // Fixed, public city-center location for questions relative to the phone.
    await core.setLocation(
      43.615,
      -116.202,
      accuracyM: 100,
      fixedAt: DateTime.now().toUtc().toIso8601String(),
    );
    return core;
  } catch (_) {
    await core.close();
    rethrow;
  }
}

Future<ActionRegistry> installActions(SearchCore core, String model) async {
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
      models: () async => [SetupItem('Model', model)],
      location: () async => [const SetupItem('Location', 'Boise, Idaho')],
    ),
    places: PlacesDeps(
      save: ({required name, required lat, required lon, label}) async =>
          noUi(),
      list: () async => [],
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
    navigation: NavigationDeps(
      route: core.mapRouteById,
      guiding: () => false,
      preview: (_) => false,
      start: () async => noUi(),
      show: noUi,
    ),
  );
  await actions.publishAll();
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
