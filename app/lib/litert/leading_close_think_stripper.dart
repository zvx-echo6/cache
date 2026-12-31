/// Drops ONE leading `</think>` from the engine's output: optional whitespace before it and one optional newline after it.
///
/// Used when the prompt already ended with an open `<think>` that the parser was told is closed, because the model also writes
/// the closer as its first output. Chunks may split the tag, so text is held back only while everything so far is still a prefix
/// of whitespace + `</think>`; once the tag is matched or ruled out, everything passes unchanged.
class LeadingCloseThinkStripper {
  static const String _tag = '</think>';

  final StringBuffer _held = StringBuffer();
  bool _matched = false; // the tag was dropped; a newline right after it is still to be dropped
  bool _done = false; // nothing more to strip

  /// The text of [chunk] that may go on (possibly empty while still deciding).
  String add(String chunk) {
    if (_done) return chunk;
    if (_matched) {
      _done = true;
      return chunk.startsWith('\n') ? chunk.substring(1) : chunk;
    }
    _held.write(chunk);
    final text = _held.toString();
    final body = text.trimLeft();
    if (body.isEmpty) return ''; // only whitespace so far
    if (body.startsWith(_tag)) {
      _held.clear();
      final after = body.substring(_tag.length);
      if (after.isEmpty) {
        _matched = true;
        return '';
      }
      _done = true;
      return after.startsWith('\n') ? after.substring(1) : after;
    }
    if (_tag.startsWith(body)) return ''; // still a prefix of the tag
    _held.clear();
    _done = true;
    return text;
  }

  /// What is still held back when the stream ends early.
  String flush() {
    final text = _held.toString();
    _held.clear();
    _done = true;
    return text;
  }
}
