import 'dart:convert';

import 'package:cache_search/cache_search.dart';
import 'package:cache_search/diagnostics.dart';

import '../actions/setup_inventory.dart';
import '../chat/system_prompt.dart';
import '../chat/navigation_action.dart';
import '../chat/tool.dart';
import '../platform/app_log.dart';
import 'core_numbering.dart';

/// The search core's tools for one chat: the schemas of every installed tool (cs_tool_schemas) and one call
/// through the core's dispatch (cs_tool). It numbers sources in the chat's [CoreNumbering] conversation, which
/// is the one saved and restored with the chat; that numbering is freed by the loop, not here.
class CoreToolHost implements ToolHost {
  CoreToolHost({required this.core, required this.numbering, this.lookupRoute, this.queryVector, this.runAction, this.onWebSearch, this.diagnostics, this.snippetChars, this.maxChars});

  final SearchCore core;
  final DiagnosticRecorderGetter? diagnostics;
  final CoreNumbering numbering;
  final Future<MapRoute> Function(String routeId)? lookupRoute;

  /// The query vector of a `search` call, made with the app's search model (null: the search runs on keywords). It goes
  /// to the core with the call as `query_vector`, which is not one of the arguments the model gives.
  final Future<QueryVector?> Function(String query)? queryVector;

  /// Shorter tool results, host-only like the query vector: `snippet_chars` goes with a `search` call, `max_chars` with a
  /// `read` call. Null: the core's own sizes.
  final int? snippetChars;
  final int? maxChars;

  /// Runs a read or open action the core handed back from an `act` call (host_run) and returns the contract's tool result
  /// (ActionRegistry.run: `{"ok":true,"status":"done",...,"result"}` or `{"ok":false,"status":"failed",...,"error"}`). Null: the
  /// action fails as not installed.
  final Future<Map<String, dynamic>> Function(String action, Map<String, dynamic> fields)? runAction;

  /// Told what the core answered to the assistant's web search (its results or its error), so Settings can say how the last one went.
  /// Nothing is asked of the provider for it.
  final void Function(String content)? onWebSearch;

  /// The host_run of an act call's [content], or null when the core answered it itself (a confirm card or an error).
  static Map<String, dynamic>? hostRun(String content) {
    try {
      final j = jsonDecode(content);
      if (j is Map && j['ok'] == true && j['status'] == 'host_run' && j['run_id'] is String && j['action'] is String) {
        return j.cast<String, dynamic>();
      }
    } catch (_) {}
    return null;
  }

  /// The reply cs_act_finish takes, from the action's tool result.
  static Map<String, dynamic> finishReply(Map<String, dynamic> run) => run['ok'] == true
      ? {'ok': true, 'result': run['result'] ?? const <String, dynamic>{}}
      : {'ok': false, 'error': run['error'] ?? const {'type': 'failed'}};

  /// The successful structured tool result is authoritative even when numbering
  /// reuses an existing n and returns no new ids. Never inspect model prose.
  static Future<List<NavigationAction>> actionsFor(String name, String content, List<NumberedAddress> ids,
      Future<MapRoute> Function(String) lookup) async {
    if (name != 'navigate') return const [];
    String routeId;
    try {
      final result = jsonDecode(content);
      if (result is! Map || result['ok'] != true || result['route_id'] is! String) return const [];
      routeId = result['route_id'] as String;
      if (routeId.isEmpty) return const [];
    } catch (_) {
      return const [];
    }
    final address = 'nav:$routeId';
    final navIds = ids.where((id) => id.address.startsWith('nav:'));
    if (navIds.isNotEmpty && !navIds.any((id) => id.address == address)) return const [];
    MapRoute? route;
    try {
      route = await lookup(routeId);
    } catch (_) {
      // Native eviction or an older core must not break the answer.
    }
    return [NavigationAction(address: address, route: route)];
  }

  @override
  Future<List<Map<String, dynamic>>> schemas() => core.toolSchemas();

  @override
  Future<HostToolResult> call(String name, Map<String, dynamic> args, DateTime now) {
    final span = diagnosticBegin(diagnostics, DiagnosticOperation.toolCall, suboperation: diagnosticToolSuboperation(name));
    return runWithDiagnosticContext(span, () => _call(name, args, now, span));
  }

  Future<HostToolResult> _call(String name, Map<String, dynamic> args, DateTime now, DiagnosticSpan? span) async {
    var outcome = DiagnosticOutcome.completedUnknown;
    try {
      // the result sizes are the host's alone: one a model wrote is dropped
      var sent = name == 'search' || name == 'read' ? ({...args}..remove('snippet_chars')..remove('max_chars')) : args;
      final query = args['query'];
      final timing = Stopwatch()..start();
      if (name == 'search' && query is String && queryVector != null) {
        final v = await queryVector!(query);
        if (v != null) sent = {...sent, 'query_vector': v.toJson()};
      }
      if (name == 'search' && snippetChars != null) sent = {...sent, 'snippet_chars': snippetChars};
      if (name == 'read' && maxChars != null) sent = {...sent, 'max_chars': maxChars};
      final embedMs = timing.elapsedMilliseconds;
      final conv = await numbering.conversation;
      final o = await conv.tool(name, sent, now: isoWithOffset(now));
      if (name == 'web_search') onWebSearch?.call(o.content);
      if (name == 'search') logInfo('Search timing: embed $embedMs ms, core ${timing.elapsedMilliseconds - embedMs} ms');
      var content = o.content;
      var ids = [for (final i in o.ids) NumberedAddress(n: i.n, address: i.address, title: i.title, link: i.link, time: i.time, pdfPage: i.pdfPage, quote: i.quote, timeEnd: i.timeEnd, lang: i.lang)];
      final run = name == 'act' ? hostRun(content) : null;
      if (run != null) {
        // A read or open action: the app runs it and the core's answer to the reply is what the model sees, numbered in this chat.
        final before = {for (final i in await conv.ids()) i.n};
        final fields = run['fields'] is Map ? (run['fields'] as Map).cast<String, dynamic>() : <String, dynamic>{};
        final action = run['action'] as String;
        final result = runAction == null
            ? {'ok': false, 'error': {'type': 'unknown_action', 'detail': 'This action is not installed.'}}
            : await runAction!(action, fields);
        // Existing action contract fields, not the model-visible tool text.
        if (result['ok'] == false) outcome = DiagnosticOutcome.failed;
        if (result['ok'] == true && result['status'] == 'done') outcome = DiagnosticOutcome.succeeded;
        final completed = action == 'app.setup_status' ? await setupWithCoreInventory(core, result) : result;
        content = await conv.actFinish(run['run_id'] as String, finishReply(completed));
        ids = [for (final i in await conv.ids()) if (!before.contains(i.n)) NumberedAddress(n: i.n, address: i.address, title: i.title, link: i.link, time: i.time, pdfPage: i.pdfPage, quote: i.quote, timeEnd: i.timeEnd, lang: i.lang)];
      }
      final result = HostToolResult(
        content: content,
        ids: ids,
        navigationActions: await actionsFor(name, content, ids, lookupRoute ?? core.mapRouteById),
      );
      span?.end(outcome, reason: outcome == DiagnosticOutcome.succeeded ? DiagnosticReason.none : DiagnosticReason.unknown);
      return result;
    } catch (_) {
      span?.end(DiagnosticOutcome.failed, reason: DiagnosticReason.exception);
      rethrow;
    }
  }

  @override
  Future<void> dispose() async {}
}
