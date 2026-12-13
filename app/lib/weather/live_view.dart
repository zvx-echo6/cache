import 'connector.dart';
import 'alert_source_view.dart';

export 'alert_source_view.dart' show LiveItem;

/// Which part of the Weather screen a source belongs to.
enum LiveGroup {
  /// Forecasts and current conditions.
  forecast,

  /// Things that are happening: warnings, fires, earthquakes, river and avalanche danger, road events.
  alerts,
}

/// The group of a source, from its catalogue category (built-in sources have none, so their ids decide).
LiveGroup groupOf(Connector c) {
  final cat = c.category == 'other' ? (c.id == 'weather' ? 'weather' : c.id == 'alerts' ? 'alerts' : 'other') : c.category;
  return cat == 'weather' ? LiveGroup.forecast : LiveGroup.alerts;
}

class SourceView extends AlertSourceView<Connector> {
  const SourceView({required super.source, required super.place, super.items, super.age, super.fetchedAt, super.expired, super.missing, super.error});

  LiveGroup get group => groupOf(source);
}
