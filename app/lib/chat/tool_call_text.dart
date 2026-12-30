/// The tool call markers of the models. A call the model writes as text instead of a parsed call must never reach the person: the
/// answer they read has every span from an opening marker through the next closing marker taken out, and an opening marker with no
/// closing one takes the rest of the text with it. The conversation keeps exactly what the model wrote; only the shown text is
/// stripped.
///
/// Gemma 4: `<|tool_call>call:search{...}<tool_call|>`. LFM: `<|tool_call_start|>[search(...)]<|tool_call_end|>`.
const String kToolCallOpen = '<|tool_call>';
const String kToolCallClose = '<tool_call|>';
const String kLfmToolCallOpen = '<|tool_call_start|>';
const String kLfmToolCallClose = '<|tool_call_end|>';

const List<(String, String)> _kToolCallMarkers = [
  (kToolCallOpen, kToolCallClose),
  (kLfmToolCallOpen, kLfmToolCallClose),
];

/// [text] without its written tool calls (back to back calls included).
String stripToolCalls(String text) {
  if (!_kToolCallMarkers.any((m) => text.contains(m.$1))) return text;
  final out = StringBuffer();
  var i = 0;
  while (true) {
    var open = -1;
    var pair = _kToolCallMarkers.first;
    for (final m in _kToolCallMarkers) {
      final at = text.indexOf(m.$1, i);
      if (at >= 0 && (open < 0 || at < open)) {
        open = at;
        pair = m;
      }
    }
    if (open < 0) {
      out.write(text.substring(i));
      break;
    }
    out.write(text.substring(i, open));
    final close = text.indexOf(pair.$2, open + pair.$1.length);
    if (close < 0) break;
    i = close + pair.$2.length;
  }
  return out.toString();
}
