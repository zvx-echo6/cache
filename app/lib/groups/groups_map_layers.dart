/// The map's group members layer: one GeoJSON source and a few style layers, above the base map and the road events, under the phone's
/// own position. An exact member is a dot with their initial and a name label; an approximate one an area (a circle about a mile
/// across) with their initial in the middle and the label under it; a member not heard from for 30 minutes is faded. The colour of each
/// feature is its member's own colour (`color`, from the device key), so a member looks the same everywhere.
library;

/// The source and layer ids.
const String kGroupMembersSource = 'cache-group-members';
const String kGroupAreaFill = 'group-area-fill';
const String kGroupAreaLine = 'group-area-line';
const String kGroupDots = 'group-dots';
const String kGroupInitials = 'group-initials';
const String kGroupLabels = 'group-labels';

/// What a tap on a member can hit.
const List<String> groupTapLayers = [kGroupDots, kGroupAreaFill, kGroupInitials];

/// The style layers of the members, for the map's theme ([dark] picks the label halo).
List<Map<String, dynamic>> groupMemberLayers({bool dark = true}) {
  final dim = ['case', ['get', 'dim'], 0.4, 1.0];
  final isArea = ['==', ['get', 'role'], 'area'];
  final halo = dark ? 'rgba(0,0,0,0.85)' : 'rgba(255,255,255,0.9)';
  final text = dark ? '#ffffff' : '#1b1b1b';
  return [
    {
      'id': kGroupAreaFill,
      'type': 'fill',
      'source': kGroupMembersSource,
      'filter': ['all', ['==', ['geometry-type'], 'Polygon'], isArea],
      'paint': {'fill-color': ['get', 'color'], 'fill-opacity': ['case', ['get', 'dim'], 0.08, 0.2]},
    },
    {
      'id': kGroupAreaLine,
      'type': 'line',
      'source': kGroupMembersSource,
      'filter': ['all', ['==', ['geometry-type'], 'Polygon'], isArea],
      'paint': {'line-color': ['get', 'color'], 'line-width': 1.5, 'line-opacity': ['case', ['get', 'dim'], 0.3, 0.75]},
    },
    {
      'id': kGroupDots,
      'type': 'circle',
      'source': kGroupMembersSource,
      'filter': ['all', ['==', ['geometry-type'], 'Point'], ['==', ['get', 'role'], 'dot']],
      'paint': {
        'circle-radius': 11,
        'circle-color': ['get', 'color'],
        'circle-stroke-width': 2,
        'circle-stroke-color': '#ffffff',
        'circle-opacity': dim,
        'circle-stroke-opacity': dim,
      },
    },
    {
      'id': kGroupInitials,
      'type': 'symbol',
      'source': kGroupMembersSource,
      'filter': ['all', ['==', ['geometry-type'], 'Point'], ['in', ['get', 'role'], ['literal', ['dot', 'area-centre']]]],
      'layout': {'text-field': ['get', 'initial'], 'text-font': ['NotoSans-Regular'], 'text-size': 13, 'text-allow-overlap': true, 'text-ignore-placement': true},
      'paint': {'text-color': '#101010', 'text-opacity': dim},
    },
    {
      'id': kGroupLabels,
      'type': 'symbol',
      'source': kGroupMembersSource,
      'filter': ['all', ['==', ['geometry-type'], 'Point'], ['in', ['get', 'role'], ['literal', ['dot', 'area-centre']]]],
      'layout': {
        'text-field': ['get', 'label'],
        'text-font': ['NotoSans-Regular'],
        'text-size': 12,
        'text-anchor': 'top',
        'text-offset': [0, 1.1],
        'text-allow-overlap': true,
        'text-ignore-placement': true,
      },
      'paint': {'text-color': text, 'text-halo-color': halo, 'text-halo-width': 1.5, 'text-opacity': dim},
    },
  ];
}
