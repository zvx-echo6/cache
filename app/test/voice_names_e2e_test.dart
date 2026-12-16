import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cache/car/car_bridge.dart';
import 'package:cache/maps/maps_state.dart';
import 'package:cache/nav/named_prompt.dart';
import 'package:cache/nav/speaker.dart';
import 'package:cache/nav/street_names.dart';
import 'package:cache/nav/voice/piper_speaker.dart';
import 'package:cache/nav/voice/voice_catalogue.dart';
import 'package:cache/nav/voice_guidance/voice_note.dart';
import 'package:cache/nav/voice_names.dart';
import 'package:cache/regions/region_catalogue.dart';
import 'package:cache/regions/regions_core.dart';
import 'package:cache/regions/regions_state.dart';
import 'package:cache_search/cache_search.dart';
import 'package:cache_voice/cache_voice.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter_test/flutter_test.dart';

import 'browse/fakes.dart' show testPolicy;
import 'nav_fakes.dart';
import 'support/test_layer_engine.dart';
import 'support/voice_nav_rig.dart';
import 'voice_fakes.dart' show FakePhoneVoice;

const _boise = GeoPoint(43.61, -116.20);
const _coeur = GeoPoint(47.70, -116.78);
const _road = "Coeur d'Alene River Road";
const _coeurIpa = 'kˌɔːɹ dəlˈeɪn';
const _boiseIpa = 'bˈɔɪzi';
const _packed =
    '../packages/cache_search/native/cache_regions/tests/fixtures/voice_names';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment;
  final model = env['CACHE_VOICE_JOE_ONNX'];
  final sherpa = env['CACHE_VOICE_SHERPA_DIR'];
  final voiceLib = env['CACHE_VOICE_LIB'];
  final output = env['CACHE_NAMES_GUIDANCE_OUTPUT'];

  test(
    'delivered synthetic Idaho pronunciations reach Joe through guidance',
    () async {
      final dir = await Directory.systemTemp.createTemp('names_e2e_');
      addTearDown(() => dir.delete(recursive: true));
      final feed = await _IdahoFeed.start();
      addTearDown(() => feed.server.close(force: true));
      final policy = testPolicy();
      addTearDown(policy.settings.dispose);
      final maps = MapsState(engine: TestLayerEngine());
      addTearDown(maps.dispose);
      late RegionsCoreLike core;
      final regions = RegionsState(
        policy: policy,
        supportDir: () async => dir,
        maps: maps,
        catalogue: RegionCatalogue(
          dir: () async => dir,
          fetch: (uri) async =>
              throw StateError('Unexpected catalogue read: ${uri.path}'),
        ),
        baseUrl: feed.url,
        placesBaseUrl: feed.url,
        opener: (config) async => core = await openRealRegions({
          ...config,
          'places_base_url': null,
          'reserve_bytes': 0,
          'voice_names': {
            'voice': kJoeVoice.id,
            'config_sha256': kJoeVoice.config.sha256,
            'espeak_data': kJoeEspeakDataVersion,
          },
        }),
      );
      await regions.init();
      expect(regions.routingUnavailable, isNull);
      addTearDown(() async {
        regions.dispose();
        await core.close();
      });
      await core.call('add', {
        'id': 'idaho-test',
        'name': 'Synthetic Idaho',
        'parts': ['routing'],
        'geometry': {
          'type': 'MultiPolygon',
          'coordinates': [
            _rect(-116.4, 43.4, -116.1, 43.9),
            _rect(-116.9, 47.4, -116.6, 47.9),
          ],
        },
      });
      await _ready(core);
      await regions.refresh();

      const road = (
        source: 'test-road',
        kind: VoiceNameKind.road,
        text: _road,
        point: _coeur,
      );
      const place = (
        source: 'test-place',
        kind: VoiceNameKind.place,
        text: _road,
        point: _coeur,
      );
      const boise = (
        source: 'test-boise',
        kind: VoiceNameKind.place,
        text: 'Boise',
        point: _boise,
      );
      final original = (await regions.lookupVoiceNames([road, place, boise]))!;
      expect(original.hits.map((h) => (h.id, h.ipa)), [
        (1, _coeurIpa),
        (2, _boiseIpa),
      ]);

      // The inventory feed has place rows only. Preserve both those rows, and
      // explicitly add a synthetic road row using its Coeur d'Alene phones.
      feed.addRoadScope();
      await core.call('check_update', {'component': 'routing'});
      await core.call('update', {'component': 'routing'});
      final generation = await _ready(core, after: original.generation);
      await regions.refresh();
      expect(regions.voiceNamesGeneration.value, generation);
      final delivered = (await regions.lookupVoiceNames([road, place, boise]))!;
      expect(delivered.hits.map((h) => (h.id, h.start, h.end, h.ipa)), [
        (0, 0, "Coeur d'Alene".length, _coeurIpa),
        (1, 0, "Coeur d'Alene".length, _coeurIpa),
        (2, 0, 5, _boiseIpa),
      ]);
      final fetches = feed.requests.length;

      final configPath = File(
        '../packages/cache_voice/test/fixtures/en_US-joe-medium.onnx.json',
      ).absolute.path;
      final config = PiperVoiceConfig.fromJsonString(
        await File(configPath).readAsString(),
      );
      final espeak = await EspeakDataInstaller(
        assets: DirectoryEspeakAssets(
          Directory(
            '../packages/cache_voice/assets/espeak-ng-data',
          ).absolute.path,
        ),
      ).ensureInstalled(dir.path);
      final prepared = '${dir.path}/joe.onnx';
      await prepareSherpaModel(
        sourcePath: model!,
        expectedSha256: kJoeVoice.model.sha256,
        destPath: prepared,
        config: config,
      );
      final tokens = File('${dir.path}/tokens.txt');
      await tokens.writeAsString(sherpaTokensTxt(config));
      final voice = PreparedVoice(
        id: kJoeVoice.id,
        modelPath: prepared,
        tokensPath: tokens.path,
        configPath: configPath,
        espeakDataDir: espeak,
        noiseScale: kJoeVoice.noiseScale,
        noiseScaleW: kJoeVoice.noiseScaleW,
        lengthScale: kJoeVoice.lengthScale,
        sampleRate: kJoeVoice.sampleRate,
      );
      final joe = PiperEngine(
        sherpaLibraryDir: sherpa,
        espeakLibraryPath: voiceLib,
      );
      addTearDown(joe.unload);
      await joe.load(voice);
      final player = _CapturePlayer();
      final engine = _ObservedJoe(joe, player.clock);
      final phone = FakePhoneVoice();
      final piper = PiperSpeaker(
        fallback: phone,
        engine: engine,
        player: player,
        voice: () => voice,
      );
      final speaker = CarAwareSpeaker(piper, car: () => null);
      final noNames = ValueNotifier<int?>(null);
      addTearDown(noNames.dispose);
      final replies = <Future<VoiceNamesReply?>>[];
      var now = DateTime(2026, 12, 15, 19);
      final route = _route();
      final distance = route.distanceM;

      Future<VoiceNavRig> rig(bool named) async {
        final backend = FakeBackend()
          ..voiceNotesToReturn = [
            VoiceNote(
              id: 'lm:2',
              kind: VoiceNote.turnLandmark,
              maneuverIndex: 2,
              fromM: distance * 27 / 40 - 1000,
              toM: distance * 27 / 40,
              phrase: 'the Boise shop',
              spokenName: (start: 4, end: 9),
              place: const VoicePlace(
                id: 'synthetic-shop',
                brand: 'Boise',
                lat: 43.61,
                lon: -116.20,
              ),
            ),
          ];
        return VoiceNavRig.create(
          speaker: speaker,
          generation: named ? regions.voiceNamesGeneration : noNames,
          resolver: (names) {
            final reply = regions.lookupVoiceNames(names);
            replies.add(reply);
            return reply;
          },
          backend: backend,
          clock: () => now,
        );
      }

      final plainRig = await rig(false);
      final namedRig = await rig(true);

      Future<void> start(VoiceNavRig rig, {bool quiet = false}) async {
        rig.location.forgetPublished();
        replies.clear();
        expect(rig.nav.previewSnapshot(route), isTrue);
        await rig.nav.start(quietOpening: quiet);
        await pumpEventQueue(times: 2);
        await Future.wait(replies);
        await pumpEventQueue(times: 2);
      }

      Future<_Capture> fix(
        VoiceNavRig rig,
        double fraction, {
        bool arrived = false,
      }) async {
        now = now.add(const Duration(hours: 1));
        final playback = player.arm();
        await rig.progress(
          fraction,
          arrived: arrived,
          beforeFix: player.clock.start,
        );
        final capture = await playback.timeout(const Duration(seconds: 15));
        await piper.settled;
        return (
          elapsed: capture.$1,
          dispatch: engine.dispatchUs,
          prompt: engine.prompt!,
          audio: capture.$2,
        );
      }

      Future<List<_Capture>> drive(VoiceNavRig rig) async {
        await start(rig);
        final captures = [
          await fix(rig, 0),
          await fix(rig, 13 / 40 - 60 / distance),
          await fix(rig, 27 / 40 - 250 / distance),
          await fix(rig, 1, arrived: true),
        ];
        await rig.nav.end();
        return captures;
      }

      final before = await drive(plainRig);
      final after = await drive(namedRig);
      expect(before.map((c) => c.prompt.text), after.map((c) => c.prompt.text));
      expect(before.expand((c) => c.prompt.phones), isEmpty);
      expect(after.map((c) => c.prompt.phones.map((p) => p.ipa).toList()), [
        [_boiseIpa, _coeurIpa],
        [_coeurIpa],
        [_boiseIpa],
        [_boiseIpa],
      ]);
      final turn = after[1].prompt;
      expect(turn.text, contains(_road));
      final hit = turn.phones.single;
      expect(turn.text.substring(hit.start16, hit.end16), "Coeur d'Alene");
      expect(
        plainRig.nav.voice.spoken.map((n) => n.phrase),
        namedRig.nav.voice.spoken.map((n) => n.phrase),
      );
      expect(
        route.maneuvers[1].shownInstruction,
        'Turn left onto $_road (US 95).',
      );
      expect(phone.said, isEmpty);

      final samples = <Map<String, int>>[];
      if (output != null) {
        Future<_Capture> measure(VoiceNavRig rig) async {
          await start(rig, quiet: true);
          final result = await fix(rig, 13 / 40 - 60 / distance);
          await rig.nav.end();
          return result;
        }

        // Warm the full progress-to-player path, then alternate the order of
        // the paired trials. The same Joe worker stays loaded throughout.
        for (var i = 0; i < 4; i++) {
          await measure(plainRig);
          await measure(namedRig);
        }
        for (var i = 0; i < 48; i++) {
          final _Capture base, named;
          if (i.isEven) {
            base = await measure(plainRig);
            named = await measure(namedRig);
          } else {
            named = await measure(namedRig);
            base = await measure(plainRig);
          }
          expect(base.prompt.text, named.prompt.text);
          expect(base.prompt.phones, isEmpty);
          expect(named.prompt.phones.single.ipa, _coeurIpa);
          samples.add({
            'plain_play_us': base.elapsed,
            'named_play_us': named.elapsed,
            'plain_dispatch_us': base.dispatch,
            'named_dispatch_us': named.dispatch,
          });
        }
      }
      expect(
        feed.requests,
        hasLength(fetches),
        reason: 'lookup and guidance used only installed data',
      );
      await regions.remove('idaho-test', everywhere: false);
      final removed = (await regions.lookupVoiceNames([road, place, boise]))!;
      expect(removed.generation, greaterThan(generation));
      expect(regions.voiceNamesGeneration.value, removed.generation);
      expect(removed.hits, isEmpty);
      await joe.unload();

      final phonemizer = PiperPhonemizer(
        config,
        NativeEspeak(espeak, bindings: CacheVoiceBindings.open(voiceLib)),
      );
      final evidence = <Map<String, Object?>>[];
      for (final (i, named) in after.indexed) {
        final base = before[i];
        final ordinary = phonemizer.sentences(base.prompt.text);
        final changed = phonemizer.sentences(
          named.prompt.text,
          overrides: named.prompt.phones,
        );
        final beforeTokens = ordinary.map((s) => s.tokens).toList();
        final afterTokens = changed.map((s) => s.tokens).toList();
        expect(afterTokens, isNot(equals(beforeTokens)));
        final joined = changed.map((s) => s.phonemes.join()).join(' ');
        expect(named.prompt.phones.any((p) => joined.contains(p.ipa)), isTrue);
        for (final c in [base, named]) {
          expect(c.audio.sampleRate, 22050);
          expect(c.audio.samples.length, greaterThan(22050));
          expect(c.audio.samples.any((p) => p != 0), isTrue);
        }
        final label = [
          '01-opening',
          '02-river-road',
          '03-landmark',
          '04-arrival',
        ][i];
        if (output != null) {
          await _wav('$output/$label-before.wav', base.audio);
          await _wav('$output/$label-after.wav', named.audio);
        }
        evidence.add({
          'label': label,
          'text': named.prompt.text,
          'overrides': [
            for (final p in named.prompt.phones)
              {'start16': p.start16, 'end16': p.end16, 'ipa': p.ipa},
          ],
          'plain_phones': ordinary.map((s) => s.phonemes.join()).toList(),
          'named_phones': changed.map((s) => s.phonemes.join()).toList(),
          'plain_frames': base.audio.samples.length,
          'named_frames': named.audio.samples.length,
        });
      }
      if (output != null) {
        await File('$output/measurements.json').writeAsString(
          const JsonEncoder.withIndent('  ').convert({
            'source_pack_sha256': {
              for (final e in feed.originalSha.entries) '${e.key}': e.value,
            },
            'road_scope_pack_sha256': feed.roadScopeSha,
            'original_generation': original.generation,
            'guidance_generation': generation,
            'prepared_model_sha256': await sha256
                .bind(File(prepared).openRead())
                .first
                .then((d) => d.toString()),
            'audio': evidence,
            'samples': samples,
          }),
        );
      }
    },
    skip: model == null || sherpa == null || voiceLib == null
        ? 'Set CACHE_VOICE_JOE_ONNX, CACHE_VOICE_SHERPA_DIR and CACHE_VOICE_LIB, and put the Cache core on LD_LIBRARY_PATH.'
        : null,
    timeout: const Timeout(Duration(minutes: 12)),
  );
}

typedef _Capture = ({
  int elapsed,
  int dispatch,
  SpeechPrompt prompt,
  PcmAudio audio,
});

class _CapturePlayer implements PcmPlayer {
  final clock = Stopwatch();
  Completer<(int, PcmAudio)>? waiting;

  Future<(int, PcmAudio)> arm() {
    clock
      ..stop()
      ..reset();
    return (waiting = Completer<(int, PcmAudio)>()).future;
  }

  @override
  Future<bool> play(PcmAudio audio) async {
    final at = clock.elapsedMicroseconds;
    clock.stop();
    waiting!.complete((at, audio));
    return true;
  }

  @override
  Future<void> releaseFocus() async {}

  @override
  Future<void> stop() async {}
}

class _ObservedJoe implements NamedSpeechEngine {
  _ObservedJoe(this.joe, this.clock);

  final PiperEngine joe;
  final Stopwatch clock;
  SpeechPrompt? prompt;
  int dispatchUs = 0;

  @override
  bool get isLoaded => joe.isLoaded;

  @override
  Future<void> load(PreparedVoice voice) => joe.load(voice);

  @override
  Future<PcmAudio> synthesize(String text) {
    dispatchUs = clock.elapsedMicroseconds;
    prompt = SpeechPrompt.plain(text);
    return joe.synthesize(text);
  }

  @override
  Future<PcmAudio> synthesizeNamed(String text, List<PhoneOverride> overrides) {
    dispatchUs = clock.elapsedMicroseconds;
    prompt = SpeechPrompt(text, overrides);
    return joe.synthesizeNamed(text, overrides);
  }

  @override
  Future<void> unload() => joe.unload();
}

MapRoute _route() {
  final j = fakeRouteJson(id: 'synthetic-idaho', name: 'Boise');
  (j['to'] as Map)
    ..['lat'] = _boise.lat
    ..['lon'] = _boise.lon;
  final maneuvers = (j['maneuvers'] as List).cast<Map<String, dynamic>>();
  for (final (index, instruction) in [
    (0, 'Drive east on $_road.'),
    (1, 'Turn left onto US 95/$_road.'),
  ]) {
    maneuvers[index].addAll({
      'instruction': instruction,
      'lat': _coeur.lat,
      'lon': _coeur.lon,
      'streets': [
        if (index == 1) {'text': 'US 95', 'is_route_number': true},
        {'text': _road, 'is_route_number': false},
      ],
    });
  }
  return MapRoute.fromJson(j);
}

List<Object> _rect(double w, double s, double e, double n) => [
  [
    [w, s],
    [e, s],
    [e, n],
    [w, n],
    [w, s],
  ],
];

Future<int> _ready(RegionsCoreLike core, {int? after}) async {
  final timeout = Stopwatch()..start();
  Map<String, dynamic> status;
  do {
    status = await core.call('status');
    final generation = status['names_generation'] as int;
    if (status['regions'] case [{'voice_names': {'state': 'ready'}}]) {
      if (after == null || generation > after) return generation;
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
  } while (timeout.elapsed < const Duration(seconds: 10));
  fail('Synthetic Directions download did not finish: $status');
}

String _sha(List<int> data) => sha256.convert(data).toString();

class _IdahoFeed {
  _IdahoFeed(this.server);

  final HttpServer server;
  final _objects = <String, List<int>>{};
  final requests = <String>[];
  final originalSha = <int, String>{};
  late final Map<int, List<int>> _original;
  late final Map<String, Object> _roads;
  String? roadScopeSha;

  String get url => 'http://127.0.0.1:${server.port}/';

  static Future<_IdahoFeed> start() async {
    final feed = _IdahoFeed(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    feed.server.listen((request) async {
      final path = request.uri.path;
      feed.requests.add(path);
      final bytes = feed._objects[path];
      if (bytes == null) {
        request.response.statusCode = HttpStatus.notFound;
      } else {
        request.response.contentLength = bytes.length;
        request.response.add(bytes);
      }
      await request.response.close();
    });
    final manifest = await File('$_packed/index.tsv').readAsLines();
    feed._original = {
      for (final row
          in manifest.where((r) => r.isNotEmpty).map((r) => r.split('\t')))
        int.parse(row.first): await File(
          '$_packed/${row.last}.json.gz',
        ).readAsBytes(),
    };
    for (final row
        in manifest.where((r) => r.isNotEmpty).map((r) => r.split('\t'))) {
      final id = int.parse(row.first);
      final bytes = feed._original[id]!;
      expect(_sha(bytes), row.last);
      expect(_sha(gzip.decode(bytes)), row[2]);
      feed.originalSha[id] = row.last;
    }
    const build = 'synthetic-roads';
    const roadsIndex = '$build/index.tsv.gz';
    final rows = StringBuffer();
    for (final id in feed._original.keys) {
      final digits = id.toString().padLeft(6, '0');
      final path = '1/${digits.substring(0, 3)}/${digits.substring(3)}';
      final raw = utf8.encode('Synthetic tile $id');
      final gz = gzip.encode(raw);
      feed._objects['/$build/$path.gph.gz'] = gz;
      rows.writeln('$path\t${raw.length}\t${_sha(raw)}\t${gz.length}');
    }
    final index = gzip.encode(utf8.encode(rows.toString()));
    feed._objects['/$roadsIndex'] = index;
    feed._roads = {
      'format': 1,
      'build': build,
      'index': roadsIndex,
      'index_sha256': _sha(index),
    };
    feed._release('id-original', feed._original);
    return feed;
  }

  void addRoadScope() {
    const cell = 49383;
    final shard =
        jsonDecode(utf8.decode(gzip.decode(_original[cell]!)))
            as Map<String, dynamic>;
    final rows = shard['rows'] as List;
    final place = rows.single as List;
    expect(place, ['place', "coeur d'alene", _coeurIpa, 'model']);
    rows.add(['road', ...place.skip(1)]);
    final replacement = gzip.encode(utf8.encode(jsonEncode(shard)));
    roadScopeSha = _sha(replacement);
    _release('id-guidance', {..._original, cell: replacement});
  }

  void _release(String revision, Map<int, List<int>> shards) {
    final rows = StringBuffer(
      '# voice_names\t1\t${_roads['build']}\t${_roads['index_sha256']}\n',
    );
    for (final MapEntry(key: cell, value: gz) in shards.entries) {
      final raw = gzip.decode(gz);
      final sha = _sha(gz);
      rows.writeln('$cell\t${raw.length}\t${_sha(raw)}\t${gz.length}\t$sha');
      _objects['/voice-names/objects/$sha.json.gz'] = gz;
    }
    final raw = utf8.encode(rows.toString());
    final index = gzip.encode(raw);
    final path = 'voice-names/$revision/index.tsv.gz';
    _objects['/$path'] = index;
    _objects['/current.json'] = utf8.encode(
      jsonEncode({
        ..._roads,
        'voice_names': {
          'format': 1,
          'revision': revision,
          'voice': kJoeVoice.id,
          'config_sha256': kJoeVoice.config.sha256,
          'espeak_data': kJoeEspeakDataVersion,
          'index': path,
          'index_sha256': _sha(index),
          'gz_bytes': index.length,
          'bytes': raw.length,
        },
      }),
    );
  }
}

Future<void> _wav(String path, PcmAudio audio) async {
  final bytes = Uint8List(44 + 2 * audio.samples.length);
  final data = ByteData.sublistView(bytes);
  void ascii(int offset, String text) =>
      bytes.setRange(offset, offset + text.length, text.codeUnits);
  ascii(0, 'RIFF');
  data.setUint32(4, bytes.length - 8, Endian.little);
  ascii(8, 'WAVEfmt ');
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, audio.sampleRate, Endian.little);
  data.setUint32(28, audio.sampleRate * 2, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  data.setUint32(40, bytes.length - 44, Endian.little);
  for (final (i, value) in audio.samples.indexed) {
    data.setInt16(44 + 2 * i, value, Endian.little);
  }
  await File(path).writeAsBytes(bytes);
}
