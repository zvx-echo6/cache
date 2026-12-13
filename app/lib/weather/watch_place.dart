enum PlaceKind { here, saved, region }

/// What a button or a choice that uses the phone's position says, and what "Where I am" is called while no town is known for it.
const String kCurrentLocation = 'Current location';

/// A place weather, alerts and fires can be kept for.
class WatchPlace {
  const WatchPlace({required this.id, required this.kind, required this.name, required this.subtitle, this.lat, this.lon, this.key, this.area});

  /// What AppSettings stores: `here`, `place:<key>` or `region:<name>`.
  final String id;
  final PlaceKind kind;
  final String name;
  final String subtitle;

  /// Null when the position is not known ("Where I am" before the first fix).
  final double? lat;
  final double? lon;

  /// The key the core stores the data under (see [WeatherState.placeRequest]).
  final String? key;

  /// A region's whole area (GeoJSON, the boxes of its downloaded maps): alert sources that match by area match all of it, not
  /// only [lat], [lon] (its middle). Null for a point.
  final Map<String, Object>? area;

  bool get located => lat != null && lon != null;
}
