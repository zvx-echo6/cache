import 'package:cache_search/cache_search.dart';

import 'setup_status.dart';

/// Fills empty setup sections for a host that opens installed packs and source
/// definitions directly, without running the app's Regions and Weather states.
/// The host's own inventory and preferences take precedence when it has them.
Future<Map<String, dynamic>> setupWithCoreInventory(
  SearchCore core,
  Map<String, dynamic> reply,
) async {
  final result = reply['result'];
  if (reply['ok'] != true || result is! Map) return reply;
  final sections = result['sections'];
  if (sections is! List) return reply;

  Future<List<String>>? packRegions;
  final updated = <dynamic>[];
  for (final section in sections) {
    if (section is! Map) {
      updated.add(section);
      continue;
    }
    final area = kSetupAreas
        .where((area) => section['address'] == 'app:setup/${area.id}')
        .firstOrNull;
    final items = section['items'];
    if (area == null ||
        items is! List ||
        items.length != 1 ||
        items.single is! Map ||
        items.single['label'] != area.title ||
        items.single['value'] != area.empty) {
      updated.add(section);
      continue;
    }
    final replacement = switch (area.id) {
      'regions' => [
        for (final region in await (packRegions ??= _packRegions(core)))
          SetupItem(region, 'places'),
      ],
      'places' => _placeDetails(await (packRegions ??= _packRegions(core))),
      'live_data' => await _liveSources(core),
      _ => const <SetupItem>[],
    };
    updated.add(
      replacement.isEmpty
          ? section
          : {
              ...section,
              'items': [for (final item in replacement) item.toJson()],
            },
    );
  }
  return {
    ...reply,
    'result': {...result, 'sections': updated},
  };
}

Future<List<String>> _packRegions(SearchCore core) async {
  try {
    return await core.placePackRegions();
  } on CacheSearchException {
    return const [];
  }
}

List<SetupItem> _placeDetails(List<String> regions) => [
  if (regions.isNotEmpty)
    SetupItem(
      'Opening hours and phone numbers',
      'from the ${regions.join(', ')} region${regions.length == 1 ? '' : 's'}',
    ),
];

Future<List<SetupItem>> _liveSources(SearchCore core) async {
  try {
    final sources = (await core.liveSources())['sources'];
    if (sources is! List) return const [];
    return [
      for (final source in sources)
        if (source is Map && source['title'] is String)
          SetupItem(source['title'] as String, 'installed'),
    ];
  } on CacheSearchException {
    return const [];
  }
}
