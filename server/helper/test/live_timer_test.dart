import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../../../packages/cache_search/lib/src/core_dispatch.dart';
import '../../../packages/cache_search/lib/src/native_api.dart';
import '../bin/live_timer.dart';
import '../bin/desktop_alerts.dart';
import 'fake_native.dart';

/// The core with live data: downloads are jobs (cs_live_fetch_start) that finish at the first poll, and the stored data is canned.
class _LiveFake extends FakeNative implements CsLiveJobNative {
  final Map<int, String> results = {};
  final Set<String> failSources = {};
  final Map<String, String> stored = {};
  final List<String> liveOps = [];
  String? policy;
  int jobsStarted = 0;

  @override
  bool get hasLivePolicy => true;

  @override
  int liveSetFetchPolicy(int handle, String? policyJson) {
    policy = policyJson;
    return 0;
  }

  @override
  String? live(int handle, String op, String requestJson) {
    liveOps.add(op);
    if (op == 'sources') return '{"sources":[],"errors":[]}';
    final r = jsonDecode(requestJson) as Map;
    if (op == 'get') return stored['${r['source']}'] ?? '{"items":[]}';
    return '{"fetched":true}';
  }

  @override
  int liveFetchStart(int handle, String requestJson) {
    final r = jsonDecode(requestJson) as Map;
    final id = 500 + jobsStarted++;
    results[id] = failSources.contains(r['source'])
        ? '{"state":"failed","done":0,"total":1,"error":{"code":"fetch_failed","message":"HTTP 503"}}'
        : '{"state":"done","done":1,"total":1,"result":{"fetched":true}}';
    return id;
  }

  @override
  String? jobProgress(int job) => results[job];
}

void main() {
  late _LiveFake fake;
  late CoreDispatcher d;
  late Directory support;
  late LiveTimer timer;
  var clock = DateTime(2026, 11, 9, 12);

  File plan() => File('${support.path}/live_plan.json');

  void writePlan(Map<String, dynamic> p) => plan().writeAsStringSync(jsonEncode(p));

  Map<String, dynamic> planOf(List<Map<String, dynamic>> sources) => {
        'sources': sources,
        'places': [
          {'id': 'here', 'name': 'Home', 'request': {'key': 'at:43.61,-116.20', 'name': 'current location', 'lat': 43.61, 'lon': -116.2}},
        ],
      };

  setUp(() {
    fake = _LiveFake();
    d = CoreDispatcher(() => fake);
    d.handle('open', {'sources': <Object>[], 'extra': null});
    support = Directory.systemTemp.createTempSync('live-timer');
    clock = DateTime(2026, 11, 9, 12);
    timer = LiveTimer(d, support: support, poll: const Duration(milliseconds: 1), clock: () => clock);
  });
  tearDown(() {
    timer.stop();
    support.deleteSync(recursive: true);
  });

  test('with no plan a run does nothing', () async {
    expect(await timer.runOnce(), isNull);
    expect(fake.policy, isNull);
  });

  group('desktop delivery', () {
    var available = true;
    final sent = <String>[];
    final source = {'id': 'alerts', 'title': 'Warnings', 'category': 'alerts', 'alerts': true};
    void items(String id, List<Map<String, dynamic>> values) => fake.stored[id] = jsonEncode({'items': values});
    Map<String, dynamic> item(String key, {String severity = 'Moderate'}) =>
        {'address': 'live:alerts/here/$key', 'label': key, 'fields': {'Severity': severity}};
    void put(String name, Object value) => File('${support.path}/$name').writeAsStringSync(jsonEncode(value));
    setUp(() {
      available = true;
      sent.clear();
      clock = DateTime(2026, 11, 9, 23);
      final desktop = DesktopAlerts(support: support, enabledFile: File('${support.path}/private/enabled'),
        available: () async => available, show: (a, how, origin) async {
          await Future<void>.delayed(Duration.zero);
          if (available) sent.add('${a.title}:${how.name}');
          return available;
        });
      timer = LiveTimer(d, support: support, desktop: desktop, clock: () => clock);
      writePlan(planOf([source]));
    });

    test('requires consent; a session loss retries, and the next tab and timer do not repeat it', () async {
      items('alerts', [item('Serious', severity: 'Severe')]);
      expect(await timer.handle('desktopAlerts.check', {}), isNull);
      await timer.handle('desktopAlerts.check', {});
      expect(sent, isEmpty);
      await timer.handle('desktopAlerts.set', {'enabled': true, 'origin': 'https://localhost:8443'});
      available = false;
      await timer.handle('desktopAlerts.check', {});
      expect(sent, isEmpty);
      available = true;
      await Future.wait([timer.handle('desktopAlerts.check', {}), timer.handle('desktopAlerts.check', {})]);
      await timer.handle('desktopAlerts.check', {});
      expect(sent, ['Serious near Home:normal']);
      await timer.handle('desktopAlerts.set', {'enabled': false});
      expect(await timer.handle('desktopAlerts.check', {}), isNull);
      expect(jsonDecode(File('${support.path}/alerts_told.json').readAsStringSync()), contains('live:alerts/here/Serious'));
    });

    test('quiet, suppressed and withdrawn warnings follow the same policy across overlapping places', () async {
      final plan = planOf([source]);
      (plan['places'] as List).add({'id': 'place:2', 'name': 'Cabin', 'request': {'key': 'cabin'}});
      writePlan(plan);
      put('preferences.json', {'popUpFor': 'none'});
      await timer.handle('desktopAlerts.set', {'enabled': true, 'origin': 'https://localhost:8443'});
      items('alerts', [item('Unwanted')]);
      await timer.handle('desktopAlerts.check', {});
      expect(sent, isEmpty);
      put('preferences.json', {'popUpFor': 'all', 'quiet': {'on': true, 'from': 1320, 'to': 360}});
      items('alerts', [item('Unwanted'), item('Watch'), item('Old'), {
        ...item('Cancelled'), 'app': {'message_type': 'Cancel', 'references': [{'identifier': 'Old'}]},
      }]);
      await timer.handle('desktopAlerts.check', {});
      expect(sent, ['Watch near Home and Cabin:silent']);
    });

    test('a custom place rule overrides None and limits by distance; Off suppresses delivery', () async {
      writePlan(planOf([{'id': 'quakes', 'title': 'Quakes', 'category': 'earthquakes', 'alerts': false}]));
      put('preferences.json', {'popUpFor': 'none'});
      put('place_alerts.json', {'here': {'mode': 'off'}});
      items('quakes', [
        for (final km in [1, 65]) {'address': 'live:quakes/here/$km', 'label': 'Quake $km', 'fields': {'Distance': '$km km'}, 'distances': {'Distance': {'km': km}}},
      ]);
      await timer.handle('desktopAlerts.set', {'enabled': true, 'origin': 'https://localhost:8443'});
      await timer.handle('desktopAlerts.check', {});
      expect(sent, isEmpty);
      put('place_alerts.json', {'here': {'mode': 'custom', 'kinds': ['earthquakes'], 'miles': 10}});
      await timer.handle('desktopAlerts.check', {});
      expect(sent, ['Quake 1 near Home:silent']);
    });

    test('a tab reserves one clickable notice; timer and second tab wait until it acknowledges', () async {
      await timer.handle('desktopAlerts.set', {'enabled': true, 'origin': 'http://127.0.0.1:8555'});
      items('alerts', [item('Fire warning', severity: 'Severe')]);
      final batch = await timer.handle('desktopAlerts.claim', {}) as Map;
      final notice = (batch['notices'] as List).single as Map;
      expect(jsonDecode(notice['payload'] as String), {'place': 'here', 'address': 'live:alerts/here/Fire warning'});
      expect((await timer.handle('desktopAlerts.claim', {}) as Map)['notices'], isEmpty);
      await timer.handle('desktopAlerts.check', {});
      expect(sent, isEmpty);
      expect(await timer.handle('desktopAlerts.ack', {'token': batch['token'], 'shown': [0]}), isTrue);
      await timer.handle('desktopAlerts.check', {});
      expect(sent, isEmpty);
      items('alerts', [item('Abandoned', severity: 'Severe')]);
      await timer.handle('desktopAlerts.claim', {});
      clock = clock.add(const Duration(minutes: 1));
      await timer.handle('desktopAlerts.check', {});
      expect(sent, ['Abandoned near Home:normal']);
    });

    test('the native alert link uses the chosen loopback origin and carries its location only in the fragment', () async {
      await expectLater(timer.handle('desktopAlerts.set', {'enabled': true, 'origin': 'https://remote.example'}), throwsA(anything));
      expect(localAlertOrigin('https://localhost:8443/other'), isNull);
      expect(localAlertOrigin('https://localhost:8443/#secret'), isNull);
      String? link;
      final desktop = DesktopAlerts(support: support, enabledFile: File('${support.path}/private/enabled'),
        available: () async => true, show: (a, how, origin) async { link = desktopAlertLink(origin!, a); return true; });
      timer = LiveTimer(d, support: support, desktop: desktop, clock: () => clock);
      await timer.handle('desktopAlerts.set', {'enabled': true, 'origin': 'http://127.0.0.1:8555'});
      items('alerts', [item('Fire & wind', severity: 'Severe')]);
      await timer.handle('desktopAlerts.check', {});
      final uri = Uri.parse(link!);
      expect(uri.removeFragment().toString(), 'http://127.0.0.1:8555/');
      expect(jsonDecode(Uri.decodeComponent(link!.split('#cachealert=').last)), {'place': 'here', 'address': 'live:alerts/here/Fire & wind'});
    });
  });

  test('a run grants the policy for the planned sources, fetches each for each place and writes the status', () async {
    writePlan(planOf([
      {'id': 'weather', 'title': 'Weather', 'alerts': false},
      {'id': 'alerts', 'title': 'Alerts', 'alerts': true},
    ]));
    final r = await timer.runOnce();
    expect(r, (ok: 2, failed: 0));
    expect(jsonDecode(fake.policy!)['enabled_sources'], ['alerts', 'weather']);
    expect(jsonDecode(fake.policy!)['online'], true);
    expect(fake.calls.where((c) => c.startsWith('jobFree:')).length, 2);
    final status = jsonDecode(File('${support.path}/live-catalogues/status.json').readAsStringSync()) as Map;
    expect(status['run'], clock.millisecondsSinceEpoch);
    expect(status['ok'], clock.millisecondsSinceEpoch);
    expect(status['failure'], isNull);
  });

  test('a failed download is counted, and a source that works still marks the run ok', () async {
    fake.failSources.add('weather');
    writePlan(planOf([
      {'id': 'weather', 'title': 'Weather', 'alerts': false},
      {'id': 'alerts', 'title': 'Alerts', 'alerts': true},
    ]));
    expect(await timer.runOnce(), (ok: 1, failed: 1));
    final status = jsonDecode(File('${support.path}/live-catalogues/status.json').readAsStringSync()) as Map;
    expect(status['ok'], isNotNull);
    expect(status['failure'], 'HTTP 503');
  });

  test('alerts in force are recorded once in the inbox; expired and "none active" items are not', () async {
    fake.stored['alerts'] = jsonEncode({
      'expired': false,
      'items': [
        {'address': 'live:alerts/here/a1', 'label': 'Red Flag Warning', 'fields': {'Severity': 'Moderate', 'Area': 'Ada'}},
        {'address': 'live:alerts/here/none', 'label': 'No active alerts', 'none_active': true},
      ],
    });
    writePlan(planOf([
      {'id': 'weather', 'title': 'Weather', 'alerts': false},
      {'id': 'alerts', 'title': 'Alerts', 'alerts': true},
    ]));
    await timer.runOnce();
    await timer.runOnce();
    final inbox = jsonDecode(File('${support.path}/alerts_inbox.json').readAsStringSync()) as List;
    expect(inbox, hasLength(1));
    expect((inbox.single as Map)['label'], 'Red Flag Warning');
    expect((inbox.single as Map)['summary'], 'Severity Moderate · Area Ada');
    expect((inbox.single as Map)['place_name'], 'Home');

    fake.stored['alerts'] = jsonEncode({'expired': true, 'items': [{'address': 'live:alerts/here/a2', 'label': 'Old'}]});
    await timer.runOnce();
    expect((jsonDecode(File('${support.path}/alerts_inbox.json').readAsStringSync()) as List), hasLength(1));
  });

  test('a core that is not open is waited for, not an error', () async {
    d.handle('close', const {});
    writePlan(planOf([{'id': 'weather', 'title': 'Weather', 'alerts': false}]));
    expect(await timer.runOnce(), isNull);
  });
}
