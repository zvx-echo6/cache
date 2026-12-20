import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show Color;

import '../sharing/groups_models.dart';
import '../sharing/sharing_state.dart';
import 'groups_controller.dart';
import 'groups_text.dart';

/// One member of a group, as the map draws and the member sheet describes them.
class MapMember {
  const MapMember({required this.group, required this.groupName, required this.position, this.contributingGroups = const [], this.label});

  final String group;
  final String groupName;
  final GroupPosition position;
  /// The shown groups whose member rows contributed a usable position for this device.
  final List<String> contributingGroups;
  /// What the member is called, numbered where two share a name ("iPhone (2)"); null: just their name.
  final String? label;

  String get dev => position.dev;
  String get key => dev;
  String get name => label ?? memberName(position.name);
  String get initial => memberInitial(position.name);
  Color get color => memberColor(position.dev);
  bool get approximate => position.precision == GroupPrecision.approx;
  bool get lastKnown => position.state == GroupPositionState.lastKnown;

  /// Picks the place to draw when the same device is shown in more than one group.
  /// Live beats last-known, then exact beats approximate, then newer wins. A tie keeps [a].
  static MapMember prefer(MapMember a, MapMember b) {
    final aLive = a.position.state == GroupPositionState.live;
    final bLive = b.position.state == GroupPositionState.live;
    if (aLive != bLive) return aLive ? a : b;
    final aExact = a.position.precision == GroupPrecision.exact;
    final bExact = b.position.precision == GroupPrecision.exact;
    if (aExact != bExact) return aExact ? a : b;
    final aAt = a.position.at;
    final bAt = b.position.at;
    if (aAt == null) return bAt == null ? a : b;
    if (bAt == null) return a;
    return bAt.isAfter(aAt) ? b : a;
  }
}

/// A circle of [radiusM] metres around a point, as a closed GeoJSON ring (so an approximate member is drawn as an area).
List<List<double>> groupAreaRing(double lat, double lon, double radiusM, {int steps = 48}) {
  const r = 6371000.0;
  final latR = lat * math.pi / 180;
  final dLat = radiusM / r;
  final dLon = radiusM / (r * math.cos(latR).abs().clamp(0.01, 1.0));
  return [
    for (var i = 0; i <= steps; i++)
      [lon + dLon * math.sin(2 * math.pi * i / steps) * 180 / math.pi, lat + dLat * math.cos(2 * math.pi * i / steps) * 180 / math.pi],
  ];
}

/// The radius an approximate member's area is drawn at: at least half the grid the engine snaps to (a cell is about a mile across), more
/// when its accuracy says the area is bigger (the accuracy is the area's width).
const double kApproxRadiusM = 805;

/// Where the groups' members are, for the map: listens to every group's positions while the map is in view, and keeps what the layer
/// sheet, the sharing chip and the map's members layer show. Which groups and members are hidden on the map is remembered for this run.
class GroupsMapState extends ChangeNotifier {
  GroupsMapState(this.groups, {DateTime Function()? clock}) : _clock = clock ?? DateTime.now {
    groups.addListener(_onGroups);
  }

  final GroupsController groups;
  final DateTime Function() _clock;

  SharingState get sharing => groups.sharing;
  DateTime get now => _clock();

  final Map<String, StreamSubscription<List<GroupPosition>>> _subs = {};
  final Map<String, List<GroupPosition>> _positions = {};
  final Set<String> _hiddenGroups = {};
  final Set<String> _hiddenMembers = {};
  bool _active = false, _disposed = false;

  /// The map is in view: positions are listened to only then.
  bool get active => _active;

  void setActive(bool on) {
    if (_active == on || _disposed) return;
    _active = on;
    _sync();
  }

  void _onGroups() {
    _sync();
    notifyListeners();
  }

  void _sync() {
    final want = _active ? {for (final g in groups.groups) g.id} : <String>{};
    for (final id in _subs.keys.toList()) {
      if (!want.contains(id)) {
        unawaited(_subs.remove(id)!.cancel());
        _positions.remove(id);
      }
    }
    for (final id in want) {
      if (_subs.containsKey(id)) continue;
      _subs[id] = sharing.positions(id).listen(
        (rows) {
          _positions[id] = rows;
          if (!_disposed) notifyListeners();
        },
        onError: (Object _) {},
      );
    }
  }

  bool groupShown(String group) => !_hiddenGroups.contains(group);

  void setGroupShown(String group, bool shown) {
    shown ? _hiddenGroups.remove(group) : _hiddenGroups.add(group);
    notifyListeners();
  }

  int get hiddenMemberCount => _hiddenMembers.length;

  void showAllMembers() {
    _hiddenMembers.clear();
    notifyListeners();
  }

  bool memberShown(String group, String dev) => !_hiddenMembers.contains('$group|$dev');

  void setMemberShown(String group, String dev, bool shown) {
    shown ? _hiddenMembers.remove('$group|$dev') : _hiddenMembers.add('$group|$dev');
    notifyListeners();
  }

  void setMemberShownForGroups(Iterable<String> groups, String dev, bool shown) {
    for (final group in groups) {
      shown ? _hiddenMembers.remove('$group|$dev') : _hiddenMembers.add('$group|$dev');
    }
    notifyListeners();
  }

  /// The positions heard in [group] (this device's own included).
  List<GroupPosition> positionsOf(String group) => _positions[group] ?? const [];

  /// How many in [group] are sharing now (the layer sheet's "3 sharing"); other devices only.
  int sharingCount(String group) => positionsOf(group).where((p) => !p.thisDevice && p.state == GroupPositionState.live).length;

  /// The names in [group], numbered where two share one (the same rule as the group page: see [memberLabels]).
  Map<String, String> _labelsOf(String group) => memberLabels([for (final p in positionsOf(group)) (dev: p.dev, name: p.name, me: p.thisDevice)]);

  /// The members to draw: other devices with a place, in a group and as a member not hidden.
  List<MapMember> get members {
    final candidates = <String, List<MapMember>>{};
    for (final g in groups.groups) {
      if (!groupShown(g.id)) continue;
      final labels = _labelsOf(g.id);
      for (final p in positionsOf(g.id)) {
        if (p.dev.isNotEmpty && !p.thisDevice && p.hasPlace && p.state != GroupPositionState.paused && p.state != GroupPositionState.off && memberShown(g.id, p.dev)) {
          candidates.putIfAbsent(p.dev, () => []).add(MapMember(group: g.id, groupName: g.name, position: p, label: labels[p.dev]));
        }
      }
    }
    final out = <MapMember>[];
    for (final choices in candidates.values) {
      final chosen = choices.reduce(MapMember.prefer);
      final contributingGroups = <String>{};
      final names = <String>[];
      for (final choice in choices) {
        if (contributingGroups.add(choice.group)) names.add(choice.groupName);
      }
      out.add(MapMember(group: chosen.group, groupName: names.join(' · '), position: chosen.position, contributingGroups: contributingGroups.toList(growable: false), label: chosen.label));
    }
    return out;
  }

  /// The groups this device shares with now or has paused (the chip's and its sheet's subject).
  List<Group> get mine => [for (final g in groups.groups) if (g.sharing.isSharing || g.sharing.isPaused) g];

  /// The text on the map's chip: "Sharing with Family", "Sharing with Family and Hunting camp", "Location paused"; null: no chip.
  String? get chipText {
    final sharing = [for (final g in groups.groups) if (g.sharing.isSharing) g.name];
    if (sharing.isNotEmpty) return sharing.length == 1 ? 'Sharing with ${sharing.first}' : 'Sharing with ${sharing.first} and ${sharing.length - 1} more';
    if (groups.groups.any((g) => g.sharing.isPaused)) return 'Location sharing paused';
    return null;
  }

  /// The GeoJSON of the members layer: an exact member is a dot with their initial and a label; an approximate one an area (a circle)
  /// with their initial in the middle; a member not heard from for 30 minutes is faded (`dim`) and says "last known".
  Map<String, dynamic> geoJson() {
    final t = now;
    final features = <Map<String, dynamic>>[];
    for (final m in members) {
      final p = m.position;
      final dim = m.lastKnown;
      final age = shortAge(p.at, t);
      final label = dim ? '${m.name} · last known $age' : (age.isEmpty ? m.name : '${m.name} · $age');
      final props = {'id': m.key, 'color': cssColor(m.color), 'initial': m.initial, 'label': label, 'dim': dim};
      if (m.approximate) {
        features.add({
          'type': 'Feature',
          'properties': {...props, 'role': 'area'},
          'geometry': {'type': 'Polygon', 'coordinates': [groupAreaRing(p.lat!, p.lon!, math.max((p.accuracyM ?? 0) / 2, kApproxRadiusM))]},
        });
        features.add({
          'type': 'Feature',
          'properties': {...props, 'role': 'area-centre'},
          'geometry': {'type': 'Point', 'coordinates': [p.lon, p.lat]},
        });
      } else {
        features.add({
          'type': 'Feature',
          'properties': {...props, 'role': 'dot'},
          'geometry': {'type': 'Point', 'coordinates': [p.lon, p.lat]},
        });
      }
    }
    return {'type': 'FeatureCollection', 'features': features};
  }

  @override
  void dispose() {
    _disposed = true;
    groups.removeListener(_onGroups);
    for (final s in _subs.values) {
      unawaited(s.cancel());
    }
    _subs.clear();
    super.dispose();
  }
}

/// The box an approximate member's area fills, for "Show approximate area": the area drawn on the map, with a little room around it.
({double south, double west, double north, double east}) groupAreaBox(GroupPosition p) {
  final r = math.max((p.accuracyM ?? 0) / 2, kApproxRadiusM) * 1.3;
  const m = 6371000.0;
  final dLat = r / m * 180 / math.pi;
  final dLon = r / (m * math.cos(p.lat! * math.pi / 180).abs().clamp(0.01, 1.0)) * 180 / math.pi;
  return (south: p.lat! - dLat, west: p.lon! - dLon, north: p.lat! + dLat, east: p.lon! + dLon);
}
