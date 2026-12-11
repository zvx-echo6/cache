import '../maps/maps_state.dart';
import '../nav/nav_state.dart';
import 'group_place_events.dart';

/// Opens the Maps tab on [e]: the existing "show this spot" ([NavState.showOnMap]) for a pin (a member that shares exactly), the
/// existing "show this area" ([MapsState.showAreaOnMap]) for an area (a member that shares approximately). This is what tapping an
/// event in the group's Activity list does.
void openPlaceEventOnMap(GroupPlaceEvent e, {required NavState nav, required MapsState maps}) {
  final t = placeEventMapTarget(e);
  if (t.point != null) {
    nav.showOnMap(t.point!);
  } else if (t.area != null) {
    maps.showAreaOnMap(t.area!);
  }
}
