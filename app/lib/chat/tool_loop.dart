import 'dart:convert';

import 'package:cache_llama/cache_llama.dart';
import 'package:cache_search/diagnostics.dart';

import '../actions/confirm.dart';

import 'chat_config.dart';
import 'litert_test_options.dart';
import 'citations.dart';
import 'model_backend.dart';
import 'progress_steps.dart';
import 'runaway_guard.dart';
import 'navigation_action.dart';
import 'system_prompt.dart';
import 'tool.dart';
import 'tool_call_text.dart';
import 'tools_text.dart';
import '../platform/app_log.dart';
import '../platform/ask_diagnostics.dart';

/// The plain prompt of the loop when no builder is given (tests). The app passes [buildSystemPrompt].
const String kSystemPrompt =
    'You are Cache, an offline survival and preparedness assistant. Use your tools to look things up '
    'before answering questions about facts or how to do things. Cite every fact you take from a tool '
    'result with its number in square brackets, like [1]. If your tools find nothing useful, say it is '
    "not in the user's sources.";

const int kMaxToolRounds = 3;

/// Sent (not kept in the conversation) with every request after the cap: the tool schemas stay in the request (so the
/// prompt start the engine keeps is not read again), but `tool_choice` "none" stops the model from calling them.
const Map<String, dynamic> _kAnswerNow = {
  'role': 'user',
  'content': 'Answer now from the tool results above. No more tools are available.',
};

/// The nudge of the one retry after a capped request that gave no answer. With native tools only this trailing message differs
/// from the capped request: the prompt start is identical, so the engine reuses its checkpoint, and `tool_choice` "none" still
/// stops calls. With text tools nothing but wording stops a call while the tool signatures are in the system prompt, so the retry
/// sends a flattened request instead ([_flattened]).
const Map<String, dynamic> _kAnswerPlain = {
  'role': 'user',
  'content': 'Answer the question now in plain text, using only the tool results above. No tools are available: do not call any tool.',
};

/// The request to answer at the end of the flattened retry's last message ([_flattened]).
const String _kAnswerFromSources =
    'Answer the question now in plain text, using only the sources above, and cite them by their numbers in square brackets, like [1]. '
    'No tools are available: do not call any tool.';

/// [_kAnswerFromSources] for the final try that does not mention tools ([FinalTry.dropsTools]).
const String _kAnswerFromSourcesPlain =
    'Answer the question now in plain text, using only the sources above, and cite them by their numbers in square brackets, like [1].';

/// The most calls the one-time read allowance runs after the cap.
const int _kAllowedReads = 2;

/// The messages of the flattened retry (text tools only), with no call or result turn in them: a model that sees earlier call
/// turns goes on calling. The earlier questions and answers of [messages] stay as they are; one last user message holds this
/// turn's tool results as the tools wrote them (with their [n] numbers), then this turn's question and the request to answer.
List<Map<String, dynamic>> _flattened(List<Map<String, dynamic>> messages, {String closing = _kAnswerFromSources}) {
  final at = messages.lastIndexWhere((m) => m['role'] == 'user');
  return [
    for (var i = 0; i < messages.length; i++)
      if (i != at && messages[i]['role'] != 'tool' && messages[i]['tool_calls'] == null) messages[i],
    {
      'role': 'user',
      'content': [
        'Sources:',
        for (final m in messages.skip(at + 1))
          if (m['role'] == 'tool') '${m['content']}',
        if (at >= 0) 'Question: ${messages[at]['content']}',
        closing,
      ].join('\n\n'),
    },
  ];
}

enum TurnPhase {
  /// The search core is still starting; the question waits for it (it is never answered without the core's tools).
  starting,
  thinking,
  searching,
  answering,
  done,
}

/// What the UI needs while an answer is being produced.
class TurnUpdate {
  const TurnUpdate({
    required this.phase,
    this.text = '',
    this.cited = const [],
    this.error,
    this.activeTool,
    this.step,
    this.finishedStep,
    this.completedToolText,
    this.promptTokens = 0,
    this.generatedTokens = 0,
    this.chatFull = false,
    this.cutShort = false,
    this.searchedSources = false,
  });

  final TurnPhase phase;

  /// Visible answer text so far (no tool-call or thinking syntax; unknown citation markers removed).
  final String text;

  /// Only set when [phase] is done: the valid cited results; with no [text], the safety net's passages ([passagesOf]).
  final List<NumberedResult> cited;
  final String? error;

  /// Machine tool name for the current progress label; never sent to the model.
  final String? activeTool;

  /// The tool call that runs now, with its own arguments, for the progress line; never sent to the model.
  final ToolStep? step;

  /// A tool call that just finished, for the trail of steps above the progress line; never sent to the model.
  final ToolStep? finishedStep;

  /// A completed tool round's commentary, retained in the visible work flow.
  final String? completedToolText;
  final int promptTokens;
  final int generatedTokens;

  /// Only with [phase] done: the next request did not fit the context, so there is no answer and the chat is full.
  final bool chatFull;

  /// Only with [phase] done: the answer ended because the context filled up, so it is cut off.
  final bool cutShort;

  /// Only with [phase] done: this turn searched or read the person's sources ([usesSources]). With nothing [cited] the answer is
  /// then labelled as searched but citing none, not as "Not from your sources".
  final bool searchedSources;
}

/// Whether the tool [name] searches or reads the person's sources (the library, ZIMs, documents): `search` and `read`.
bool usesSources(String name) => name == 'search' || name == 'read';

/// The safety net of a turn that ends with no answer text: the screen shows what the turn's searches and reads found.
/// At most this many passages, each with at most this many characters of its text.
const int kSafetyNetPassages = 5;
const int kSafetyNetChars = 300;

/// The passages in [content], the tool message of a `search` (`[n] title — snippet` lines) or a `read` ([readNumber]: its
/// number; `[n] title`, then the text), by number. [titleOf] is the title of a number, so a title with a dash in it is not cut;
/// null: the number is not a result of this conversation.
Map<int, String> passagesOf(String content, {int? readNumber, required String? Function(int n) titleOf}) {
  String short(String text) {
    final runes = text.replaceAll(RegExp(r'\s+'), ' ').trim().runes;
    return runes.length <= kSafetyNetChars ? String.fromCharCodes(runes) : '${String.fromCharCodes(runes.take(kSafetyNetChars)).trimRight()}…';
  }

  final lines = content.split('\n');
  if (readNumber != null) {
    if (!lines.first.startsWith('[$readNumber] ') || titleOf(readNumber) == null) return const {};
    var from = 1;
    while (from < lines.length && (lines[from].isEmpty || lines[from].startsWith('Author: ') || lines[from].startsWith('Page: '))) {
      from++;
    }
    return {readNumber: short(lines.skip(from).where((l) => l != '[truncated]').join(' '))};
  }
  final found = <int, String>{};
  for (final line in lines) {
    final m = _numberedResultLine.firstMatch(line);
    if (m == null) continue;
    final n = int.tryParse(m.group(1)!);
    final title = n == null ? null : titleOf(n);
    if (title == null) continue;
    var rest = line.substring('[${m.group(1)}] '.length);
    if (title.isNotEmpty && rest.startsWith(title)) {
      rest = rest.substring(title.length);
    } else {
      final dash = rest.indexOf(' — ');
      rest = dash < 0 ? '' : rest.substring(dash);
    }
    found.putIfAbsent(n!, () => short(rest.startsWith(' — ') ? rest.substring(3) : rest));
  }
  return found;
}

/// Whether a stored turn's transcript ([turn]: its messages after the question) has a tool call that [usesSources]. A reopened
/// chat labels its answers from it, as the live turn did.
bool turnUsedSources(Iterable<Map<String, dynamic>> turn) {
  for (final m in turn) {
    final calls = m['tool_calls'];
    if (calls is! List) continue;
    for (final c in calls) {
      final f = c is Map ? c['function'] : null;
      final name = f is Map ? f['name'] : null;
      if (name is String && usesSources(name)) return true;
    }
  }
  return false;
}

/// The line that ends a stub made by [compactForModel].
const kEarlierResultStub = '(earlier result text not repeated)';

final RegExp _numberedResultLine = RegExp(r'^\[(\d+)\] (.*?)(?: — .*)?$');

/// The history size (characters, see [compactForModel]) above which older tool results are shortened. The 8,192-token
/// context is about 31,000 characters at about 3.8 characters per token (LFM2.5 and Gemma tokenizers measured on Cache
/// prompts). The system prompt plus the tool text is about 5,200 characters and is not in the history. About 7,000
/// characters are kept free for the current turn (search and read results plus the answer).
/// 31,000 - 5,200 - 7,000 is about 18,800, rounded down to 18,000.
const int kCompactAtChars = 18000;

/// What the model is sent: [messages], unchanged until the history is nearly full. Then the tool results of the older
/// turns are shortened once and stay shortened; later turns stay complete until the next time [compactAtChars] is
/// crossed. So the start of the prompt is the same from turn to turn and both engines can reuse it.
///
/// A turn starts at each user message. From the third turn on, when the history up to that turn's question (with the
/// shortening already done) is larger than [compactAtChars] characters (contents plus the JSON of the tool calls), every
/// turn before the previous one is shortened. This depends only on [messages], so it is the same on every call and after
/// a restart. In a shortened turn the question, the tool calls and the answer stay, and each tool message keeps its
/// tool_call_id but its content becomes a stub: for a search result the `[n] title` lines (title cut to 80 characters)
/// and a last line [kEarlierResultStub]; for any other tool content that single line. The input is not changed.
List<Map<String, dynamic>> compactForModel(List<Map<String, dynamic>> messages, {int compactAtChars = kCompactAtChars}) {
  final users = [for (var i = 0; i < messages.length; i++) if (messages[i]['role'] == 'user') i];
  if (users.length < 3) return messages;
  String stub(Object? content) {
    final lines = <String>[];
    if (content is String) {
      for (final line in content.split('\n')) {
        final m = _numberedResultLine.firstMatch(line);
        if (m == null) continue;
        final title = m.group(2)!;
        lines.add('[${m.group(1)}] ${title.length > 80 ? title.substring(0, 80) : title}');
      }
    }
    return [...lines, kEarlierResultStub].join('\n');
  }

  Map<String, dynamic> sent(int i, int boundary) => i < boundary && messages[i]['role'] == 'tool'
      ? {...messages[i], 'content': stub(messages[i]['content'])}
      : messages[i];
  int size(Map<String, dynamic> message) {
    final content = message['content'];
    final calls = message['tool_calls'];
    return (content is String ? content.length : 0) + (calls == null ? 0 : jsonEncode(calls).length);
  }

  // The messages before this index are shortened. It only moves forward.
  var boundary = 0;
  for (var k = 2; k < users.length; k++) {
    var total = 0;
    for (var i = 0; i <= users[k]; i++) {
      total += size(sent(i, boundary));
    }
    if (total > compactAtChars) boundary = users[k - 1];
  }
  if (boundary == 0) return messages;
  return [for (var i = 0; i < messages.length; i++) sent(i, boundary)];
}

/// [call] as the progress line shows it, live or rebuilt from storage. A `read` carries the title and the source of the earlier
/// result it opens ([title] and [source] by its number; null when not known).
ToolStep toolStepOf(ToolCall call, {required String? Function(int n) title, required SourceResult? Function(int n) source}) {
  final args = call.argumentsMap;
  if (call.name != 'read') return ToolStep(call.name, args);
  final n = args['n'];
  if (n is! num) return ToolStep(call.name, args);
  return ToolStep(call.name, args, title(n.toInt()), source(n.toInt()));
}

/// [step] as it finished: a `navigate` step keeps the routes it planned and an `act` step its first result.
ToolStep finishedToolStep(ToolStep step, {List<SourceResult> results = const [], List<NavigationAction> routes = const []}) =>
    switch (step.tool) {
      'navigate' => step.withResult(routes: routes),
      'act' => step.withResult(source: results.firstOrNull),
      _ => step,
    };

/// Rebuilds the steps of a reopened chat's answers from its stored transcript: the calls the model made that have a stored
/// result. Feed the messages in order with [add]; [take] gives the steps since the last [take] or [clear]. What storage does not
/// hold is left out of the step: a source is known only when an answer of this conversation cited it ([cited], by number), and a
/// title otherwise comes from the numbered line of an earlier result. A call that cannot be read is skipped.
class StoredSteps {
  StoredSteps(this.cited);

  final Map<int, SourceResult> cited;
  final Map<int, String> _titles = {};
  final Map<String, ToolCall> _open = {};
  final List<(ToolStep, String)> _done = [];

  void add(Map<String, dynamic> message) {
    final calls = message['tool_calls'];
    if (calls is List) {
      _open.clear();
      for (final c in calls) {
        if (c is! Map) continue;
        final id = c['id'], f = c['function'];
        if (id is! String || f is! Map) continue;
        final name = f['name'], arguments = f['arguments'];
        if (name is! String || name.isEmpty || arguments is! String) continue;
        _open[id] = ToolCall(id: id, name: name, arguments: arguments);
      }
      return;
    }
    if (message['role'] != 'tool') return;
    final content = message['content'];
    if (content is! String) return;
    final call = _open.remove(message['tool_call_id']);
    if (call != null) {
      try {
        _done.add((toolStepOf(call, title: (n) => cited[n]?.title ?? _titles[n], source: (n) => cited[n]), content));
      } catch (_) {
        // A step is never a reason not to open a conversation.
      }
    }
    for (final line in content.split('\n')) {
      final match = _numberedResultLine.firstMatch(line);
      final n = match == null ? null : int.tryParse(match.group(1)!);
      if (n != null) _titles.putIfAbsent(n, () => match!.group(2)!);
    }
  }

  void clear() {
    _open.clear();
    _done.clear();
  }

  /// [routes]: the ones stored with the answer. An `act` call's source is a cited result whose address is in its stored reply.
  List<ToolStep> take(List<NavigationAction> routes) {
    final navigations = _done.where((d) => d.$1.tool == 'navigate').length;
    final numbers = cited.keys.toList()..sort();
    final steps = [
      for (final (step, content) in _done)
        finishedToolStep(
          step,
          routes: navigations == 1 ? routes : [for (final r in routes) if (content.contains(r.address.substring(4))) r],
          results: [for (final n in numbers) if (content.contains(jsonEncode(cited[n]!.address))) cited[n]!],
        ),
    ];
    clear();
    return steps;
  }
}

/// The engine may finish a call before the argument object is complete. Only complete objects are safe to replay.
bool _validToolArguments(Object? value) {
  if (value is Map<String, dynamic>) return true;
  if (value is! String) return false;
  try {
    return jsonDecode(value) is Map<String, dynamic>;
  } on FormatException {
    return false;
  }
}

/// Keep old routes and malformed calls in the stored transcript; omit their calls and replies from model history.
Iterable<Map<String, dynamic>> _replayHistory(List<Map<String, dynamic>> history) sync* {
  bool omitCall(dynamic call) {
    final function = call is Map ? call['function'] : null;
    return function is! Map || function['name'] == 'navigate' || !_validToolArguments(function['arguments']);
  }

  final removedIds = <Object>{};
  for (final message in history) {
    final calls = message['tool_calls'];
    if (calls is! List) continue;
    for (final call in calls.where(omitCall)) {
      final id = call is Map ? call['id'] : null;
      if (id != null) removedIds.add(id);
    }
  }
  for (final message in history) {
    if (message['role'] == 'tool' && removedIds.contains(message['tool_call_id'])) continue;
    final calls = message['tool_calls'];
    if (calls is! List || !calls.any(omitCall)) {
      yield message;
      continue;
    }
    final remaining = calls.where((call) => !omitCall(call)).toList();
    if (remaining.isNotEmpty) {
      yield {...message, 'tool_calls': remaining};
    } else if (message['content'] case final String text when text.trim().isNotEmpty) {
      yield {...message}..remove('tool_calls');
    }
  }
}

/// Runs one conversation: sends messages and tool schemas, runs the tools the model asks for (at most
/// [kMaxToolRounds] rounds per answer), numbers every result conversation-wide and continues until the
/// model answers.
class ToolLoop {
  ToolLoop({
    required this.backend,
    required List<Tool> tools,
    this.systemPrompt,
    this.timeLine,
    this.finalTry,
    this.finalSystemPrompt,
    this.backendName,
    this.enableThinking = kEnableThinking,
    this.numbering,
    this.host,
    this.diagnostics,
    bool? toolsText,
    String? toolFamily,
    List<Map<String, dynamic>> history = const [],
    Iterable<NumberedResult> knownResults = const [],
  })
      : _tools = {for (final t in tools) t.name: t},
        _toolsTextRequested = toolsText ?? toolsTextOn,
        _toolsTextExplicit = toolsText == true || kToolsText.isNotEmpty,
        _toolFamily = ToolFamily.ofArchitecture(toolFamily ?? forcedToolFamily) {
    // A conversation reopened from storage: its transcript and the results already numbered in it.
    _messages.addAll(_replayHistory(history));
    for (final r in knownResults) {
      _results[r.id] = r;
    }
    _nextId = _results.keys.fold(0, (a, b) => b > a ? b : a) + 1;
    for (final m in history) {
      for (final c in m['tool_calls'] is List ? m['tool_calls'] as List : const []) {
        final n = c is Map ? _callNumber.firstMatch('${c['id']}') : null;
        final k = n == null ? 0 : int.parse(n.group(1)!);
        if (k >= _nextCall) _nextCall = k + 1;
      }
    }
  }

  static final _callNumber = RegExp(r'^call_(\d+)$');

  final ModelBackend backend;
  final DiagnosticRecorderGetter? diagnostics;

  /// Builds the system prompt for each turn (local time and location change); null: [kSystemPrompt].
  final String Function()? systemPrompt;

  /// Builds the local time line of a new question, put at the start of its user message ([withTimeLine]); null: the question
  /// goes alone.
  final String Function()? timeLine;

  /// The test-only choice for the final try; null: [FinalTry.flattened].
  final FinalTry Function()? finalTry;

  /// The system prompt of a final try that drops the tools; null: [buildNoToolsSystemPrompt].
  final String Function()? finalSystemPrompt;

  /// The engine's backend, for the log line.
  final String Function()? backendName;
  final bool enableThinking;
  final Map<String, Tool> _tools;

  /// The text tools switch ([kToolsText]) asked for: the tools as signatures in the system prompt, the model's call text parsed here.
  final bool _toolsTextRequested;

  /// Asked for by the build's switch or the caller, not only by the default: then an unknown family is worth a log line.
  final bool _toolsTextExplicit;
  final ToolFamily? _toolFamily;
  bool _toolsTextLogged = false;

  /// The text tools are used: asked for, and the model family (its call syntax) is known. Asked for with an unknown family, the
  /// structured `tools` path stays (and the loop says so in the log, once).
  bool get _textTools {
    if (!_toolsTextRequested) return false;
    if (_toolFamily != null) return true;
    if (_toolsTextExplicit && !_toolsTextLogged) {
      _toolsTextLogged = true;
      logInfo('Ask text tools requested, but the model family is not known: the structured tools field is used');
    }
    return false;
  }

  /// Numbers the results in the search core. Null: the loop numbers them itself (tests).
  final ResultNumbering? numbering;

  /// The core's tools: when set, its schemas are offered and every call goes through cs_tool (which numbers the
  /// sources itself); [tools] and [numbering] are not used.
  final ToolHost? host;

  /// Synchronous app sideband, saved before the next model request.
  void Function(List<NavigationAction>)? onNavigationActions;

  /// Synchronous app sideband: the confirm cards an `act` call asked for (change actions).
  void Function(List<ConfirmCard>)? onConfirmations;
  final List<Map<String, dynamic>> _messages = [];
  final Map<int, NumberedResult> _results = {};
  int _nextId = 1;

  /// Tool-call ids are one sequence per conversation, call_1, call_2, ... in the order the calls are made, across turns, as in the
  /// training captures (the model's parser numbers each message from call_0, so the loop gives the ids).
  int _nextCall = 1;
  bool _stopped = false;

  /// Every result returned in this conversation, by ID.
  Map<int, NumberedResult> get results => Map.unmodifiable(_results);

  /// The conversation so far (without the system prompt), OpenAI style.
  List<Map<String, dynamic>> get messages => List.unmodifiable(_messages);

  void stop() {
    _stopped = true;
    backend.stop();
  }

  /// Takes the numbers already given from [numbering] (a restored conversation), so the citation check
  /// knows them.
  Future<void> syncNumbering() async {
    final n = numbering;
    if (n != null) await _syncIds(n, const []);
  }

  /// A request for the model made of this conversation plus [extra] (one more message that is not kept in
  /// it), for side questions such as a title. With [withTools] the request carries the same tool
  /// definitions as a normal turn, so the model's cached prompt start stays valid.
  /// `cache_side_request` is read by the LiteRT runtime so the side question does not take a prefix checkpoint.
  Map<String, dynamic> requestWith(Map<String, dynamic> extra, {bool withTools = false}) =>
      {
        ..._request(compactForModel(_messages), withTools && _schemas.isNotEmpty, prompt: _prompt, extra: extra),
        'cache_side_request': true,
      };

  /// The system prompt and tool schemas of the last turn are reused, so a side question keeps the model's cached
  /// prompt start.
  String? _lastPrompt;
  String get _prompt => _lastPrompt ?? (systemPrompt?.call() ?? kSystemPrompt);
  List<Map<String, dynamic>> _hostSchemas = const [];

  List<Map<String, dynamic>> get _schemas => host == null ? [for (final t in _tools.values) t.toSchema()] : _hostSchemas;

  /// Reads the core's tool schemas for the next request (a turn does it first, and so does [warmRequest]).
  Future<void> _loadSchemas() async {
    if (host == null) return;
    _hostSchemas = await host!.schemas();
    logDetail('Ask tools offered: ${[for (final t in _hostSchemas) (t['function'] as Map?)?['name']]}');
  }

  /// The request of the prompt read ahead: the request of a conversation's first model round (the same [_request] a turn builds,
  /// with the system prompt and the tool schemas as a turn reads them now), with no messages after the system prompt. The engine
  /// reads the part of the prompt the template renders before any question (the system prompt and the tools) from it, so this is the
  /// only way the read ahead builds a request, and a change to a turn's request reaches it.
  Future<Map<String, dynamic>> warmRequest() async {
    await _loadSchemas();
    return _request(const [], _schemas.isNotEmpty, prompt: systemPrompt?.call() ?? kSystemPrompt);
  }

  /// The request to read ahead after an answer when the next question's history will be compacted: the system prompt and the
  /// history as [compactForModel] will send it then, with no new question. Null when the next request keeps the history as it
  /// is (the engine's checkpoint of the last turn is still good). The next question is not known yet, so it is sized as an empty
  /// one (its time line only): a crossing that only the question's own length causes is not predicted.
  Future<Map<String, dynamic>?> compactedWarmRequest() async {
    await _loadSchemas();
    final now = compactForModel(_messages);
    final next = compactForModel([..._messages, userMessage('')]).sublist(0, _messages.length);
    var same = true;
    for (var i = 0; i < next.length; i++) {
      if (next[i]['content'] != now[i]['content']) same = false;
    }
    if (same) return null;
    return _request(next, _schemas.isNotEmpty, prompt: systemPrompt?.call() ?? kSystemPrompt);
  }

  /// [noToolCalls]: the tools stay in the request, so the rendered prompt start is the same as in the rounds before, but the
  /// model may not call them (`tool_choice` "none": no tool-call grammar, and the engine stops at a tool-call opening).
  Map<String, dynamic> _request(List<Map<String, dynamic>> messages, bool withTools,
          {required String prompt, Map<String, dynamic>? extra, bool noToolCalls = false}) =>
      {
        'messages': [
          {'role': 'system', 'content': withTools && _textTools && _schemas.isNotEmpty ? '$prompt\n${renderToolSignatures(_schemas)}' : prompt},
          ...messages,
          ?extra,
        ],
        'enable_thinking': enableThinking,
        'max_tokens': kMaxTokens,
        if (withTools && !_textTools) 'tools': _schemas,
        if (withTools && !_textTools && noToolCalls) 'tool_choice': 'none',
      };

  /// Frees the numbering in the core. The loop is not used afterwards.
  Future<void> dispose() async {
    await numbering?.dispose();
    await host?.dispose();
  }

  String _clean(String s) => checkCitations(stripToolCalls(s), _results.keys.toSet()).text;

  /// The user message for [userText] as the model reads it: the question's time line ([timeLine]) first, then the question.
  /// The conversation keeps this message as it is, so later turns render it the same way.
  Map<String, dynamic> userMessage(String userText) {
    final line = timeLine?.call();
    return {'role': 'user', 'content': line == null ? userText : withTimeLine(line, userText)};
  }

  /// Asks [userText] ([message]: its user message from [userMessage], when the caller stored it already). With [seed], the turn
  /// starts with that tool call (its arguments as JSON text) and its real result, as if the model had made it (Ask about this);
  /// the seed is not one of the turn's tool rounds.
  Stream<TurnUpdate> ask(String userText, {({String name, String arguments})? seed, Map<String, dynamic>? message}) {
    _messages.add(message ?? userMessage(userText));
    return _turn(seed: seed);
  }

  ToolCall _numbered(String name, String arguments) => ToolCall(id: 'call_${_nextCall++}', name: name, arguments: arguments);

  /// Adds a message the host writes (the outcome of a confirm card) to the conversation.
  void addMessage(Map<String, dynamic> message) => _messages.add(message);

  /// Lets the model answer the conversation as it stands (its short follow-up after [addMessage]), as after a question.
  Stream<TurnUpdate> resume() => _turn();

  Stream<TurnUpdate> _turn({({String name, String arguments})? seed}) async* {
    _stopped = false;
    var rounds = 0;
    var modelRequests = 0;
    var promptTokens = 0, generatedTokens = 0;
    final prompt = _lastPrompt = systemPrompt?.call() ?? kSystemPrompt;
    var finalAnswer = false;
    // Set once, when the capped request gave no answer: the one extra request then ends with the firmer nudge.
    var retried = false;
    var searched = false;
    // The calls this turn has run ([_callKey]).
    final ran = <String>{};
    final cautions = <String>{};
    // For the one-time read allowance after the cap: the result numbers this turn's searches gave, the ones already read, and
    // whether the allowance was used.
    final offered = <int>{};
    final read = <int>{};
    var readAllowed = false;
    // For the safety net: the passages this turn's searches and reads gave, by number.
    final searchPassages = <int, String>{};
    final readPassages = <int, String>{};
    // The passages shown for an answer with no text: the ones read first, then the rest of the search results, by number.
    List<NumberedResult> safetyNet() {
      final numbers = [
        ...readPassages.keys.toList()..sort(),
        ...searchPassages.keys.where((n) => !readPassages.containsKey(n)).toList()..sort(),
      ];
      return [
        for (final n in numbers.take(kSafetyNetPassages))
          if (_results[n]!.result case final r)
            NumberedResult(n, SourceResult(title: r.title, snippet: readPassages[n] ?? searchPassages[n]!, address: r.address, link: r.link, time: r.time, pdfPage: r.pdfPage, quote: r.quote, timeEnd: r.timeEnd, lang: r.lang)),
      ];
    }
    Future<void> addResult(ToolCall call) async {
      final before = _results.keys.toSet();
      final n = _readNumber(call);
      if (n != null) read.add(n);
      final caution = await _addResult(call);
      if (usesSources(call.name)) {
        final content = _messages.lastWhere((m) => m['role'] == 'tool')['content'] as String;
        final asked = call.name == 'read' ? n : null;
        if (call.name == 'search' || asked != null) {
          (asked == null ? searchPassages : readPassages)
              .addAll(passagesOf(content, readNumber: asked, titleOf: (i) => _results[i]?.result.title));
        }
      }
      if (call.name == 'search') {
        offered
          ..addAll(_results.keys.toSet().difference(before))
          ..addAll(_callIds);
      }
      if (caution != null) cautions.add(caution);
    }

    String withCautions(String text) {
      final missing = cautions.where((caution) => !text.contains(caution));
      return [
        if (text.isNotEmpty) text,
        ...missing,
      ].join('\n\n');
    }

    try {
      await _loadSchemas();
      if (seed != null) {
        if (usesSources(seed.name)) searched = true;
        final call = _numbered(seed.name, seed.arguments);
        ran.add(_callKey(call));
        final step = _stepOf(call);
        yield TurnUpdate(phase: TurnPhase.searching, activeTool: seed.name, step: step);
        _messages.add({'role': 'assistant', 'content': null, 'tool_calls': [call.toJson()]});
        await addResult(call);
        yield TurnUpdate(phase: TurnPhase.thinking, finishedStep: _finished(step));
      }
      while (true) {
        // Stop came while no generation was running (the tool schemas were being read, or a tool was running): the step has
        // finished and its result is kept, but no further generation starts. The turn ends as one stopped before the model's
        // first word does: an empty answer in the conversation and the done update.
        if (_stopped) {
          final text = withCautions('');
          _messages.add({'role': 'assistant', 'content': text});
          yield TurnUpdate(phase: TurnPhase.done, text: text, promptTokens: promptTokens, generatedTokens: generatedTokens);
          return;
        }
        // After kMaxToolRounds rounds the same tool schemas are still sent (a request without them renders a different prompt,
        // which the engine would read again from the tool schemas on), with tool calls switched off and the nudge.
        final capped = rounds >= kMaxToolRounds || finalAnswer;
        // If that capped request gives no answer (an empty text, or only a tool-call marker), one last request goes out with a
        // firmer nudge. With native tools it has the same shape (same system prompt, tools and `tool_choice`), so the prompt
        // start is identical and the engine reuses its checkpoint. With text tools it is flattened ([_flattened]) and goes
        // without the tool signatures: there is no `tool_choice` to stop calls, and a model that ignores the nudge calls again
        // as long as it sees signatures or call turns. The engine then reads the prompt again from the system prompt on; that
        // cost is accepted, as this is the failure path only.
        final flatten = retried && _textTools;
        final toolsInPrompt = _schemas.isNotEmpty && !flatten;
        final mode = finalTry?.call() ?? FinalTry.flattened;
        final request = flatten
            ? _request(
                mode.dropsTools
                    ? [
                        for (final m in _flattened(_messages, closing: _kAnswerFromSourcesPlain))
                          m['role'] == 'user' ? {...m, 'content': withoutToolTimeSentence('${m['content']}')} : m,
                      ]
                    : _flattened(_messages),
                false,
                prompt: mode.dropsTools ? (finalSystemPrompt?.call() ?? buildNoToolsSystemPrompt()) : prompt)
            : _request(compactForModel(_messages), toolsInPrompt,
                prompt: prompt, extra: retried ? _kAnswerPlain : capped ? _kAnswerNow : null, noToolCalls: capped);
        if (flatten && mode.closesThink) request[kCloseThinkKey] = true;
        // Text tools have no tool_choice: on the final try the engine also suppresses the tool-call tokens, when it can.
        if (flatten) request[kBanCallsKey] = true;
        final engine = backend;
        final banned = flatten && engine is CallBanBackend ? engine.bannedTokenCount : 0;
        // The capped request's extra message is never kept, so a checkpoint taken for it can't be reused: a side request
        // (the retry too), which leaves the chat's earlier checkpoint in place.
        if (capped) request['cache_side_request'] = true;

        final roundClock = Stopwatch()..start();
        final requestNumber = ++modelRequests;
        int? firstTextMs;
        logInfo('Ask round $requestNumber starts: messages=${(request['messages'] as List).length}, '
            'system_chars=${((request['messages'] as List).first as Map)['content'].toString().length}, tools_chars=${jsonEncode(request['tools'] ?? const []).length}, '
            'thinking_requested=$enableThinking, tool_calls_off=${request['tool_choice'] == 'none' || (capped && _textTools)}, '
            'tools_in_prompt=$toolsInPrompt, flattened=$flatten, banned_tokens=$banned, backend=${backendName?.call() ?? 'unknown'}, final_try=${mode.logName}');
        PartialMessage? last;
        String? runaway; // the text kept when the reply was stopped as a loop
        final diagnostics = AskDiagnostics.start(requestNumber);
        try {
          final family = _textTools ? _toolFamily : null;
          await for (final raw in backend.generate(request)) {
            final p = family == null ? raw : withParsedToolCalls(raw, family);
            if (runaway != null) {
              // Stopped as a loop: only the end of the generation is still wanted, for its counts.
              last = p;
              if (p.isFinal) break;
              continue;
            }
            last = p;
            runaway = cutRunaway(p.content);
            if (runaway != null) {
              if (!p.isFinal) backend.stop();
              yield TurnUpdate(phase: TurnPhase.answering, text: _clean(runaway));
              if (p.isFinal) break;
              continue;
            }
            if (p.isFinal) break;
            if (p.hasToolCalls) {
              yield TurnUpdate(phase: TurnPhase.searching, text: _clean(p.content), activeTool: p.toolCalls.first.name);
            } else if (p.content.isNotEmpty) {
              final text = _clean(p.content);
              if (text.trim().isNotEmpty) firstTextMs ??= roundClock.elapsedMilliseconds;
              yield TurnUpdate(phase: TurnPhase.answering, text: text);
            } else {
              yield const TurnUpdate(phase: TurnPhase.thinking);
            }
          }
        } on ContextFullException {
          rethrow;
        } catch (e) {
          // The final try failed: the turn ends with no answer text, so what was found is shown (the safety net).
          if (!flatten && runaway == null) rethrow;
          logError('Ask: the generation failed: $e');
          if (runaway == null) last = const PartialMessage(isFinal: true);
        } finally {
          diagnostics?.stop();
        }
        if (runaway != null) {
          // The turn ends normally with one copy of the repeated text; a looping reply's calls are not run.
          last = PartialMessage(
            content: runaway,
            isFinal: true,
            promptTokens: last!.promptTokens,
            generatedTokens: last.generatedTokens,
            reusedTokens: last.reusedTokens,
            startMs: last.startMs,
            firstTokenMs: last.firstTokenMs,
            totalMs: last.totalMs,
            prefixNote: last.prefixNote,
          );
          logInfo('Ask round $requestNumber stopped: runaway=repeat generated=${last.generatedTokens}');
        }
        if (last == null || !last.isFinal) {
          throw StateError('The model stopped without an answer');
        }
        if (runaway == null && last.generatedTokens >= kMaxTokens - 8) {
          logInfo('Ask round $requestNumber stopped: runaway=length generated=${last.generatedTokens}');
        }
        if (!last.hasToolCalls && _clean(last.content).trim().isNotEmpty) {
          firstTextMs ??= roundClock.elapsedMilliseconds;
        }
        logInfo('Ask round $requestNumber done: prompt=${last.promptTokens}, '
            'reused=${last.reusedTokens ?? 'unknown'}, evaluated=${last.evaluatedPromptTokens ?? 'unknown'}, '
            'start_ms=${last.startMs ?? 'unknown'}, first_token_ms=${last.firstTokenMs ?? 'unknown'}, '
            'first_text_ms=${firstTextMs ?? 'none'}, generated=${last.generatedTokens}, '
            'content_chars=${last.content.length}, reasoning_chars=${last.reasoning.length}, '
            'tool_calls=${last.toolCalls.length}, parse_error=${last.parseError != null}, '
            'native_ms=${last.totalMs ?? 'unknown'}, round_ms=${roundClock.elapsedMilliseconds}');
        if (last.prefixNote != null) logInfo(last.prefixNote!);
        promptTokens += last.promptTokens;
        generatedTokens += last.generatedTokens;

        // The cap is enforced here too, not only by tool_choice "none": a tool call the capped request returns anyway is
        // ignored. Its text, if any, is the answer; with none, the retry below goes out (the capped request
        // is not re-sent: the identical request gives the same output). One exception, once per turn: a capped request with no
        // text that only asks to read results this turn's searches offered and nothing has read gets those reads, and then
        // goes out again.
        final validCalls = [for (final call in last.toolCalls) if (_validToolArguments(call.arguments)) call];
        final rejected = last.toolCalls.length - validCalls.length;
        if (rejected > 0) logInfo('Ask round $requestNumber rejected $rejected tool call(s) with invalid JSON arguments');
        final noAnswer = _clean(last.content).trim().isEmpty;
        var wanted = const <ToolCall>[];
        if (!_stopped && !capped && validCalls.isEmpty && noAnswer &&
            (rejected > 0 || (last.parseError != null && (readPassages.isNotEmpty || searchPassages.isNotEmpty)))) {
          // Keep the valid results already in the conversation and move to the existing answer-only recovery.
          finalAnswer = true;
          continue;
        }
        if (validCalls.isNotEmpty && !_stopped) {
          if (!capped) {
            // Nothing but calls this turn has run already: the same calls give the same results, so straight to the answer.
            if (validCalls.every((c) => ran.contains(_callKey(c)))) {
              finalAnswer = true;
              continue;
            }
            wanted = validCalls;
          } else if (!retried && !readAllowed && noAnswer) {
            wanted = _allowedReads(validCalls, offered, read);
            readAllowed = wanted.isNotEmpty;
          }
        }
        if (wanted.isNotEmpty) {
          final calls = [for (final c in wanted) _numbered(c.name, c.arguments)];
          _messages.add({...last.toMessage(), 'tool_calls': [for (final c in calls) c.toJson()]});
          yield TurnUpdate(phase: TurnPhase.searching, activeTool: calls.first.name, completedToolText: _clean(last.content).trim());
          for (final call in calls) {
            final step = _stepOf(call);
            yield TurnUpdate(phase: TurnPhase.searching, activeTool: call.name, step: step);
            if (usesSources(call.name)) searched = true;
            ran.add(_callKey(call));
            await addResult(call);
            yield TurnUpdate(phase: TurnPhase.thinking, finishedStep: _finished(step));
          }
          rounds++;
          continue;
        }

        // The capped request gave no answer: nothing, or only a tool-call marker (Gemma stops at the opening of a call when calls
        // are off; LFM writes its marker as text). One more request, with the firmer nudge; if that gives nothing too, the empty
        // answer below stands.
        if (capped && noAnswer && !retried && !_stopped) {
          retried = true;
          continue;
        }

        // The shared text/voice answer and its saved transcript both carry the calculator's required cautions. After the cap a reply with no
        // text outside tool-call markers is saved as empty, so a raw marker never goes back to the model as history.
        final answer = withCautions(capped && noAnswer ? '' : last.content);
        final check = checkCitations(stripToolCalls(answer), _results.keys.toSet());
        _messages.add({'role': 'assistant', 'content': answer});
        yield TurnUpdate(
          phase: TurnPhase.done,
          text: check.text.trim(),
          cited: check.text.trim().isEmpty && !_stopped ? safetyNet() : [for (final n in check.kept) _results[n]!],
          promptTokens: promptTokens,
          generatedTokens: generatedTokens,
          cutShort: last.cutByContext,
          searchedSources: searched,
        );
        return;
      }
    } on ContextFullException catch (e) {
      logError('Ask: the chat is full (${e.detail})');  // the engine text goes to the log, never to the screen
      yield TurnUpdate(phase: TurnPhase.done, text: withCautions(''), chatFull: true);
    } catch (e) {
      yield TurnUpdate(phase: TurnPhase.done, text: withCautions(''), error: e.toString().replaceFirst('Bad state: ', ''));
    }
  }

  /// The result number a `read` call asks for; null for any other call.
  int? _readNumber(ToolCall call) {
    if (call.name != 'read') return null;
    final n = call.argumentsMap['n'];
    return n is num ? n.toInt() : null;
  }

  /// The calls the one-time allowance after the cap runs: none unless every one of [calls] is a `read` of a number in [offered]
  /// and not in [read]; else one call for each of the first [_kAllowedReads] different numbers.
  List<ToolCall> _allowedReads(List<ToolCall> calls, Set<int> offered, Set<int> read) {
    final wanted = <int, ToolCall>{};
    for (final c in calls) {
      final n = _readNumber(c);
      if (n == null || !offered.contains(n) || read.contains(n)) return const [];
      wanted.putIfAbsent(n, () => c);
    }
    return wanted.values.take(_kAllowedReads).toList();
  }

  /// A call's name and arguments as one text, the same for the same arguments in any key order.
  String _callKey(ToolCall call) {
    Object? sorted(Object? v) => switch (v) {
          Map() => {for (final k in v.keys.cast<String>().toList()..sort()) k: sorted(v[k])},
          List() => [for (final x in v) sorted(x)],
          _ => v,
        };
    return jsonEncode([call.name, sorted(call.argumentsMap)]);
  }

  ToolStep _stepOf(ToolCall call) =>
      toolStepOf(call, title: (n) => _results[n]?.result.title, source: (n) => _results[n]?.result);

  /// What the last call gave, for its step's line to open (app side only): its new results and the routes it planned.
  List<SourceResult> _callResults = const [];
  List<NavigationAction> _callRoutes = const [];

  /// The numbers the host gave for the last call.
  List<int> _callIds = const [];

  ToolStep _finished(ToolStep step) => finishedToolStep(step, results: _callResults, routes: _callRoutes);

  /// Runs [call] and adds its tool message; an `act` call that needs a tap shows its confirm card.
  Future<String?> _addResult(ToolCall call) async {
    final content = await _runCall(call);
    _messages.add({'role': 'tool', 'tool_call_id': call.id, 'content': content});
    if (call.name == 'act') {
      final card = ConfirmCard.fromResult(call.id, call.argumentsMap, content);
      if (card != null) onConfirmations?.call([card]);
    }
    if (call.name != 'calculate') return null;
    try {
      final reply = jsonDecode(content);
      if (reply case {'ok': true, 'caution': final String caution} when caution.isNotEmpty) return caution;
    } on FormatException {
      // A failed tool may return a plain-text error.
    }
    return null;
  }

  /// Runs one tool call and returns the tool message content: `[n] title — snippet`, one per line.
  Future<String> _runCall(ToolCall call) async {
    final span = diagnosticBegin(diagnostics, DiagnosticOperation.toolCall, suboperation: diagnosticToolSuboperation(call.name));
    final clock = Stopwatch()..start();
    logInfo('Ask tool ${call.name} starts');
    try {
      return await runWithDiagnosticContext(span, () => _runCallInner(call, span));
    } catch (_) {
      span?.end(DiagnosticOutcome.failed, reason: DiagnosticReason.exception);
      rethrow;
    } finally {
      logInfo('Ask tool ${call.name} finished in ${clock.elapsedMilliseconds} ms');
    }
  }

  Future<String> _runCallInner(ToolCall call, DiagnosticSpan? span) async {
    _callResults = const [];
    _callRoutes = const [];
    _callIds = const [];
    final host = this.host;
    if (host != null) {
      try {
        final r = await host.call(call.name, call.argumentsMap, DateTime.now());
        // One line per call for logcat (no arguments or text): which tool ran and which [n] it gave.
        logInfo('Ask tool ${call.name}: new ids ${[for (final i in r.ids) i.n]}, ${r.content.length} chars');
        for (final id in r.ids) {
          _results.putIfAbsent(id.n, () => NumberedResult(id.n, SourceResult(title: id.title, snippet: '', address: id.address, link: id.link, time: id.time, pdfPage: id.pdfPage, quote: id.quote, timeEnd: id.timeEnd, lang: id.lang)));
        }
        _callIds = [for (final id in r.ids) id.n];
        _callResults = [for (final id in r.ids) _results[id.n]!.result];
        _callRoutes = r.navigationActions;
        if (r.navigationActions.isNotEmpty) onNavigationActions?.call(r.navigationActions);
        // The host result is opaque text, not a typed tool outcome.
        span?.end(DiagnosticOutcome.completedUnknown, reason: DiagnosticReason.unknown);
        return r.content;
      } catch (e) {
        span?.end(DiagnosticOutcome.failed, reason: DiagnosticReason.exception);
        return 'Error: the tool failed ($e).';
      }
    }
    final tool = _tools[call.name];
    if (tool == null) {
      span?.end(DiagnosticOutcome.failed, reason: DiagnosticReason.unavailable);
      return 'Error: there is no tool called ${call.name}.';
    }
    try {
      if (tool is TextTool) {
        final text = await tool.runText(call.argumentsMap, (n) => _results[n]);
        span?.end(DiagnosticOutcome.completedUnknown, reason: DiagnosticReason.unknown);
        return text;
      }
      final found = await tool.run(call.argumentsMap);
      if (found.isEmpty) {
        span?.end(DiagnosticOutcome.succeeded, measures: {DiagnosticMeasure.count: 0});
        return 'No results.';
      }
      final numbering = this.numbering;
      if (numbering != null) {
        final message = await numbering.format(found);
        await _syncIds(numbering, found);
        span?.end(DiagnosticOutcome.succeeded, measures: {DiagnosticMeasure.count: found.length});
        return message;
      }
      final lines = <String>[];
      for (final r in found) {
        final n = NumberedResult(_nextId++, r);
        _results[n.id] = n;
        lines.add('[${n.id}] ${r.title} — ${r.snippet}');
      }
      span?.end(DiagnosticOutcome.succeeded, measures: {DiagnosticMeasure.count: found.length});
      return lines.join('\n');
    } catch (e) {
      span?.end(DiagnosticOutcome.failed, reason: DiagnosticReason.exception);
      return 'Error: the tool failed ($e).';
    }
  }

  /// Takes the id map from the core (cs_conversation_ids), the source of truth for the citation check.
  Future<void> _syncIds(ResultNumbering numbering, List<SourceResult> found) async {
    final snippets = {for (final r in found) r.address: r.snippet};
    for (final id in await numbering.ids()) {
      _results.putIfAbsent(
        id.n,
        () => NumberedResult(id.n, SourceResult(title: id.title, snippet: snippets[id.address] ?? '', address: id.address, link: id.link, time: id.time, pdfPage: id.pdfPage, quote: id.quote, timeEnd: id.timeEnd, lang: id.lang)),
      );
    }
  }
}
