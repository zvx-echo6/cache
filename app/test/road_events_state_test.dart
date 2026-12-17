import 'package:cache/roads/road_event.dart';
import 'package:cache/roads/road_events_state.dart';
import 'package:cache/roads/road_geo.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

RoadEvent _event({
  List<LL> line = const [],
  LL point = const LL(42.5, -113.5),
  int? endUnix = 1_800_000_000,
  bool stale = false,
}) => RoadEvent(
  id: 'idaho511-events/closure-1',
  source: RoadEventSource.event511,
  sourceId: 'idaho511-events',
  kind: RoadEventKind.closure,
  road: 'US-20',
  line: line,
  point: point,
  endUnix: endUnix,
  fields: const {'Details': 'Bridge work'},
  credit: 'Road events: Idaho 511',
  stale: stale,
  fetchedAt: DateTime.utc(2026, 12, 16, 12),
);

void main() {
  late ChangeNotifier changes;
  late RoadEventsState state;
  late List<RoadEvent> stored;
  var notifications = 0;

  setUp(() {
    changes = ChangeNotifier();
    stored = [_event()];
    state = RoadEventsState(changes: changes, read: () async => stored);
    notifications = 0;
    state.addListener(() => notifications++);
  });

  tearDown(() {
    state.dispose();
    changes.dispose();
  });

  test('a moved closure replaces its geometry under the same id', () async {
    await state.refresh();
    final firstNotificationCount = notifications;
    stored = [_event(line: const [LL(42.5, -113.5), LL(42.501, -113.49)], point: const LL(42.5005, -113.495))];

    await state.refresh();

    expect(state.events.single.line, [const LL(42.5, -113.5), const LL(42.501, -113.49)]);
    expect(state.events.single.point, const LL(42.5005, -113.495));
    expect(notifications, firstNotificationCount + 1);
  });

  test('a changed end time replaces the event under the same id', () async {
    await state.refresh();
    final firstNotificationCount = notifications;
    stored = [_event(endUnix: 1_800_086_400)];

    await state.refresh();

    expect(state.events.single.endUnix, 1_800_086_400);
    expect(notifications, firstNotificationCount + 1);
  });

  test('an unchanged refresh does not notify', () async {
    await state.refresh();
    final firstNotificationCount = notifications;

    await state.refresh();

    expect(notifications, firstNotificationCount);
  });

  test('a removed event disappears and notifies', () async {
    await state.refresh();
    final firstNotificationCount = notifications;
    state.select(state.events.single.id);
    final selectedNotificationCount = notifications;
    stored = [];

    await state.refresh();

    expect(state.events, isEmpty);
    expect(state.selected, isNull);
    expect(notifications, selectedNotificationCount + 1);
    expect(selectedNotificationCount, firstNotificationCount + 1);
  });

  test('a stale flip replaces the event and notifies', () async {
    await state.refresh();
    final firstNotificationCount = notifications;
    stored = [_event(stale: true)];

    await state.refresh();

    expect(state.events.single.stale, isTrue);
    expect(notifications, firstNotificationCount + 1);
  });
}
