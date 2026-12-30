import 'dart:convert';

import 'package:flutter/foundation.dart' show debugPrint;

/// True only in a test build made with `--dart-define=CACHE_LITERT_DEBUG_LOG=true`. With it false the LiteRT path logs nothing extra.
const bool kLiteRtDebugLog = bool.fromEnvironment('CACHE_LITERT_DEBUG_LOG');

/// Debug-only log of what the app sends the LiteRT engine and what the engine returns, for a test build (not for release builds
/// people use: the lines carry the whole prompt and answer). Lines go to the system log (debugPrint, logcat tag `flutter`) and
/// start with [prefix]; filter with `adb logcat -s flutter | grep LITERT_DEBUG`.
///
/// Every line is `LITERT_DEBUG id=<id> <label> <n>/<total>: <text>`. The text is cut into pieces of at most [kPieceBytes] raw
/// UTF-8 bytes (so a line stays under 1,000 bytes even when every character is escaped: the system log cuts long lines) and
/// escaped so a piece is one line:
/// `\` is `\\`, newline `\n`, carriage return `\r`, tab `\t`. Join the pieces of one label in order, then unescape.
class LiteRtDebugLog {
  LiteRtDebugLog({this.enabled = kLiteRtDebugLog, void Function(String)? log}) : _log = log ?? ((s) => debugPrint(s));

  static const String prefix = 'LITERT_DEBUG';

  /// Raw bytes per piece; escaping at most doubles them, and the line head is under 100 bytes.
  static const int kPieceBytes = 450;

  final bool enabled;
  final void Function(String) _log;

  /// One request: ids, sizes, the end of the prompt, sampling, and the whole prompt.
  void request({required int id, required String prompt, required int split, required Object? maxTokens, required Object? temperature, required bool fedCloseThink}) {
    if (!enabled) return;
    final tail = prompt.length > 200 ? prompt.substring(prompt.length - 200) : prompt;
    _log('$prefix id=$id request: promptChars=${prompt.length} split=$split maxTokens=$maxTokens temperature=$temperature fedCloseThink=$fedCloseThink');
    _text(id, 'prompt-last200', tail);
    _text(id, 'prompt', prompt);
  }

  /// One engine chunk as received, before the guard.
  void chunk(int id, int index, String chunk) {
    if (!enabled) return;
    _text(id, 'chunk#$index', chunk);
  }

  /// What the guard did with chunk [index]: logged only when it held back or cut text, or asked to cancel.
  void guard(int id, int index, String chunk, String fed, bool cancel) {
    if (!enabled || (fed == chunk && !cancel)) return;
    _log('$prefix id=$id guard chunk#$index: chunkChars=${chunk.length} fedChars=${fed.length} cancel=$cancel');
  }

  /// The end: all the engine's text, what the guard let through, and the done event's fields.
  void end(int id, {required String engineText, required String raw, required Map<Object?, Object?> event, required int chunks}) {
    if (!enabled) return;
    _text(id, 'engine-text', engineText);
    _text(id, 'guarded-raw', raw);
    final f = {for (final k in ['alone', 'error', 'code', 'reusedChars', 'checkpoint', 'generated', 'chunks', 'contextCut']) k: event[k]};
    _log('$prefix id=$id done: chunksReceived=$chunks engineChars=${engineText.length} rawChars=${raw.length} event=${jsonEncode(f.map((k, v) => MapEntry(k, v is num || v is bool || v == null ? v : v.toString())))}');
  }

  void _text(int id, String label, String text) {
    final pieces = <String>[];
    var b = StringBuffer();
    var bytes = 0;
    for (final r in text.runes) {
      final s = String.fromCharCode(r);
      final n = utf8.encode(s).length;
      if (bytes + n > kPieceBytes) {
        pieces.add(b.toString());
        b = StringBuffer();
        bytes = 0;
      }
      b.write(s);
      bytes += n;
    }
    if (bytes > 0 || pieces.isEmpty) pieces.add(b.toString());
    for (var i = 0; i < pieces.length; i++) {
      _log('$prefix id=$id $label ${i + 1}/${pieces.length}: ${escape(pieces[i])}');
    }
  }

  /// One line: `\` doubled, newline, carriage return and tab as `\n`, `\r`, `\t`.
  static String escape(String s) => s.replaceAll(r'\', r'\\').replaceAll('\n', r'\n').replaceAll('\r', r'\r').replaceAll('\t', r'\t');
}
