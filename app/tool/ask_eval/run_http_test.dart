import 'dart:convert';
import 'dart:io';

import 'package:cache/chat/system_prompt.dart';
import 'package:cache/chat/tool_loop.dart';
import 'package:cache/search/core_numbering.dart';
import 'package:cache/search/core_tool_host.dart';
import 'package:cache_llama/cache_llama.dart';
import 'package:cache_search/cache_search.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'corpus.dart';
import 'http_backend.dart';
import 'profile.dart';
import 'round_profile.dart';

// Bake-off round 2. Identical to run_test.dart except that generation goes to
// an OpenAI-compatible llama-server (ASK_BACKEND_URL) rather than the
// in-process native engine. Everything else (corpus, profile, tool loop,
// embedder, system prompt, per-turn logic, ledger) is the same code.

String requiredEnv(String key) =>
    Platform.environment[key] ?? (throw ArgumentError('Missing $key'));

int? peakRssKiB() {
  if (!Platform.isLinux) return null;
  final status = File('/proc/self/status').readAsStringSync();
  final match = RegExp(r'VmHWM:\s+(\d+)').firstMatch(status);
  return match == null ? null : int.parse(match.group(1)!);
}

/// When the model server answered one question with an HTTP error, the row's
/// status becomes `backend_error` (a failed answer) and the run goes on.
/// Adds `http_code`, `backend_error` (message cut to 500 characters) and
/// `partial_transcript` (the messages so far). Any other row is returned as is.
Row asBackendError(Row result, List<Map<String, dynamic>> messages) {
  final error = result['error'];
  if (result['status'] != 'error' || error is! String) return result;
  final match = RegExp(r'^HTTP (\d{3})\b').firstMatch(error);
  if (match == null) return result;
  final cut = error.length > 500 ? error.substring(0, 500) : error;
  return {
    ...result,
    'status': 'backend_error',
    'error': cut,
    'http_code': int.parse(match.group(1)!),
    'backend_error': cut,
    'partial_transcript': [...messages],
  };
}

/// Observe dispatched steps, not streamed partial names (which can repeat).
/// A read of a web or place citation is not an offline-library visit.
Future<Row> measure(ToolLoop loop, String question, {bool recordAnswer = false}) async {
  final elapsed = Stopwatch()..start();
  final calls = <String>[];
  final callMs = <int>[];
  final liveSources = <String?>[];
  final backend = loop.backend;
  final profile = backend is RoundProfile ? backend : null;
  final executions = <Row>[];
  var toolStartUs = 0;
  var library = false;
  TurnUpdate? done;
  await for (final update in loop.ask(question)) {
    final step = update.step;
    if (step != null) {
      if (profile != null) toolStartUs = elapsed.elapsedMicroseconds;
      calls.add(step.tool);
      callMs.add(elapsed.elapsedMilliseconds);
      if (step.tool == 'live_data') {
        liveSources.add(step.arguments['source']?.toString());
      }
      if (step.tool == 'search') library = true;
      if (step.tool == 'read') {
        final kind = step.source?.address.split(':').first;
        library |= const {
          'lib',
          'zim',
          'zimpdf',
          'zimcap',
          'zimepub',
        }.contains(kind);
      }
    }
    if (profile != null && update.finishedStep != null) {
      executions.add({
        'request': profile.rounds.length,
        'tool': update.finishedStep!.tool,
        'elapsed_us': elapsed.elapsedMicroseconds - toolStartUs,
      });
    }
    if (update.phase == TurnPhase.done) done = update;
  }
  elapsed.stop();
  return {
    'status': done == null || done.error != null
        ? 'error'
        : done.chatFull
        ? 'context_full'
        : 'completed',
    if (done?.error != null) 'error': done!.error,
    'tools': calls,
    'call_ms': callMs,
    'live_sources': liveSources,
    'library_attempted': library,
    'live_attempted':
        calls.contains('live_data') || calls.contains('web_search'),
    'latency_ms': elapsed.elapsedMilliseconds,
    'peak_rss_kib': peakRssKiB(),
    'prompt_tokens': done?.promptTokens,
    'generated_tokens': done?.generatedTokens,
    'cut_short': done?.cutShort,
    'has_answer': done?.text.isNotEmpty,
    if (recordAnswer) 'answer_for_review': done?.text,
    if (recordAnswer) 'tool_results_for_review': [
      for (final message in loop.messages)
        if (message['role'] == 'tool') message,
    ],
    if (profile != null) ...{
      'rounds': profile.rounds,
      'tool_execution': executions,
      'tool_rounds': executions.map((e) => e['request']).toSet().length,
    },
  };
}

/// For a first-decision probe only. Stop on the first recognized tool name or
/// visible prose. Never dispatch a tool. A prose prefix can precede a tool,
/// so these bounded observations do not enter complete-turn metrics.
Future<Row> firstSignal(ToolLoop loop, String question) async {
  final timer = Stopwatch()..start();
  final request = await loop.warmRequest();
  (request['messages'] as List).add(loop.userMessage(question));
  final names = {for (final tool in request['tools']) tool['function']['name']};
  final tools = <String>[];
  var signal = 'undecided';
  // Bound even a malformed tool call that never becomes a parseable partial.
  await for (final part in loop.backend.generate({
    ...request,
    'max_tokens': 16,
  })) {
    if (part.hasToolCalls && names.contains(part.toolCalls.first.name)) {
      tools.add(part.toolCalls.first.name);
      signal = 'tool';
    } else if (part.content.trim().isNotEmpty) {
      signal = 'prose_prefix';
    } else if (!part.isFinal) {
      continue;
    }
    loop.backend.stop();
    break;
  }
  return {
    'status': 'first_signal_only',
    'signal': signal,
    'tools': tools,
    'dispatched': false,
    'latency_ms': timer.elapsedMilliseconds,
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // The test binding blocks real HTTP. This run talks to the model server.
  HttpOverrides.global = null;
  test('measure Ask tool use with a network model server', () async {
    final corpus = File(requiredEnv('ASK_CORPUS'));
    final review = Platform.environment['ASK_REVIEW'];
    final questions = loadQuestions(
      corpus,
      review: review == null ? null : File(review),
    );
    final probeIds = (Platform.environment['ASK_PROBE_IDS'] ?? '')
        .split(',')
        .toSet();
    final reviewTextIds = (Platform.environment['ASK_REVIEW_TEXT_IDS'] ?? '').split(',').toSet();
    final out = File(requiredEnv('ASK_OUT'));
    if (out.existsSync()) {
      throw StateError('Output already exists: ${out.path}');
    }

    final identity = jsonDecode(File(requiredEnv('ASK_MODEL_IDENTITY')).readAsStringSync()) as Map<String, dynamic>;
    final fetchFirst = Platform.environment['ASK_FETCH_FIRST'] == '1';
    final sampling = Platform.environment['ASK_SAMPLING'] == null
        ? <String, dynamic>{}
        : (jsonDecode(Platform.environment['ASK_SAMPLING']!) as Map).cast<String, dynamic>();
    final httpBackend = HttpBackend(
      Uri.parse(requiredEnv('ASK_BACKEND_URL')),
      sampling: sampling,
    );
    final props = await httpBackend.props();
    stdout.writeln('Model server answers; opening the evaluation profile.');
    final replayClock = DateTime.parse(File('${requiredEnv('ASK_PROFILE')}/weather-replay-clock.txt').readAsStringSync().trim()).toLocal();
    final core = await openProfile(
      Directory(requiredEnv('ASK_PROFILE')),
      requiredEnv('ASK_SHIM'),
      replayClock,
    );
    addTearDown(core.close);
    final state = EvalState(clock: replayClock);
    final registry = await installActions(core, identity['repo'] as String, state);
    // Test data beside the corpus (both optional): each question's stated location, and corrected labels.
    final locationsPath = Platform.environment['ASK_LOCATIONS'];
    final locations = locationsPath == null ? <String, Row>{} : loadById(File(locationsPath));
    final labelsPath = Platform.environment['ASK_LABELS'];
    final labels = labelsPath == null ? <String, Row>{} : loadById(File(labelsPath));
    final schemas = await core.toolSchemas();
    final names = [for (final schema in schemas) schema['function']['name']];
    expect(names, containsAll(['search', 'read', 'calculate', 'live_data']));
    expect(names, isNot(contains('web_search')));
    stdout.writeln('Core tools: ${names.join(', ')}.');
    final backend = httpBackend;
    final embedPath = Platform.environment['ASK_EMBED_MODEL'];
    final embedder = embedPath == null
        ? null
        : CacheEmbedder(modelPath: embedPath);
    if (embedder != null) addTearDown(embedder.dispose);
    final waitForSources = Stopwatch()..start();
    var sources = await core.status();
    while (sources.any((s) => s.opening || (s.kind == 'library' && !s.indexed))) {
      if (waitForSources.elapsed > const Duration(minutes: 3)) {
        throw StateError('Offline sources did not finish opening');
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
      sources = await core.status();
    }
    for (final source in sources) {
      if (source.error != null) {
        throw StateError('${source.path}: ${source.error!.message}');
      }
    }
    final manifest = File('${out.path}.manifest.json');
    await manifest.create(exclusive: true);
    final dgs = props['default_generation_settings'];
    await manifest.writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'started': DateTime.now().toUtc().toIso8601String(),
        'model': identity['file'],
        'model_identity': identity,
        'backend': 'llama-server over reverse tunnel (round 2)',
        'server_build': props['build_info'],
        'sampling_overrides': sampling,
        'thinking': false,
        'fetch_first': fetchFirst,
        'sha256': identity['sha256'],
        'n_ctx': dgs is Map ? dgs['n_ctx'] : null,
        'chat_template_sha256': props['chat_template'] is String
            ? sha256.convert(utf8.encode(props['chat_template'] as String)).toString()
            : null,
        'corpus_sha256': (await sha256.bind(corpus.openRead()).first)
            .toString(),
        'review_sha256': review == null
            ? null
            : (await sha256.bind(File(review).openRead()).first).toString(),
        'questions': questions.length,
        'schemas': schemas,
        'embed_model': embedPath,
        'location': [43.615, -116.202],
        'locations_file': locationsPath,
        'locations_sha256': locationsPath == null ? null : (await sha256.bind(File(locationsPath).openRead()).first).toString(),
        'labels_file': labelsPath,
        'labels_sha256': labelsPath == null ? null : (await sha256.bind(File(labelsPath).openRead()).first).toString(),
        'setup_status_clock': replayClock.toIso8601String(),
        'network': 'offline',
        'sources': [
          for (final s in sources)
            {
              'title': s.title,
              'path': s.path,
              'kind': s.kind,
              'keyword_source': s.keywordSource,
              'indexed': s.indexed,
              'docs': s.docs,
            },
        ],
      }),
    );
    await out.create(exclusive: true);
    final sink = out.openWrite();
    final profilePhases = Platform.environment['ASK_PROFILE_PHASES'] == '1';
    Row? schemaRequest;
    try {
      for (final row in questions) {
        final numbering = CoreNumbering(core.newConversation);
        final now = replayClock;
        // The question's stated location, else the fixed Boise city centre.
        final at = locations[row['id']];
        final lat = (at?['lat'] as num?)?.toDouble() ?? 43.615;
        final lon = (at?['lon'] as num?)?.toDouble() ?? -116.202;
        final placeName = at?['name'] as String? ?? 'Boise, Idaho';
        await core.setLocation(lat, lon, accuracyM: 100, fixedAt: replayClock.toUtc().toIso8601String());
        state.startQuestion(placeName);
        final label = labels[row['id']];
        final loop = ToolLoop(
          enableThinking: false,
          backend: profilePhases && !probeIds.contains(row['id'])
              ? RoundProfile(backend)
              : backend,
          tools: const [],
          numbering: numbering,
          host: CoreToolHost(
            core: core,
            numbering: numbering,
            runAction: registry.run,
            queryVector: embedder == null
                ? null
                : (q) async =>
                      QueryVector(embedder.modelId, await embedder.embed(q)),
          ),
          systemPrompt: () => buildSystemPrompt(now: now, locationKnown: true),
          timeLine: () => buildTimeLine(now),
        );
        try {
          final question = row['question_verbatim'] as String;
          final measured = probeIds.contains(row['id'])
              ? await firstSignal(loop, question)
              : await measure(loop, question, recordAnswer: Platform.environment['ASK_REVIEW_ALL'] == '1' || reviewTextIds.contains(row['id']));
          // A backend HTTP error on one question is recorded as a failed
          // answer and the run continues with the next question.
          final result = asBackendError(measured, loop.messages);
          sink.writeln(
            jsonEncode({
              for (final key in [
                'id',
                'question_verbatim',
                'category',
                'offline_answerable',
                'time_sensitive',
                'needs',
                'flags',
                'source_set',
              ])
                key: row[key],
              'location': {'name': placeName, 'lat': lat, 'lon': lon},
              'saved_places': [...state.saved],
              'labels': ?label,
              ...result,
              if (result['status'] == 'completed')
                ...labelScore(
                  row,
                  library: result['library_attempted'],
                  live: result['live_attempted'],
                  label: label,
                ),
            }),
          );
          await sink.flush();
          if (result['status'] == 'error') {
            throw StateError('${row['id']}: ${result['error']}');
          }
          if (profilePhases) schemaRequest ??= await loop.warmRequest();
        } finally {
          await loop.dispose();
        }
      }
      if (schemaRequest != null) {
        final cost = await renderedSchemaCost(backend, schemaRequest);
        final costFile = File('${out.path}.schema.json');
        await costFile.create(exclusive: true);
        await costFile.writeAsString(jsonEncode(cost));
      }
    } finally {
      await sink.close();
    }
  }, timeout: Timeout.none);
}
