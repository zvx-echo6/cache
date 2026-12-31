import 'dart:math' as math;

/// What to do with a chunk of streamed model text: [feed] goes to the parser, and when [cancel] is true the generation is cancelled
/// (the text after [feed] is dropped).
class GuardStep {
  const GuardStep(this.feed, this.cancel);
  final String feed;
  final bool cancel;
}

/// Watches the text a LiteRT generation streams for the two cuts the engine cannot make itself (it has no stop strings and no
/// grammar):
///
/// - [cutAtOpen] (tool_choice "none" with tools): the text from the first tool-call opening on is dropped and the generation
///   cancelled. A partial opening at the end of the text is held back until the next chunk shows what it is.
/// - A call that has been closed (Gemma `<tool_call|>`, LFM `<|tool_call_end|>`) and is followed by something that is not another
///   call opening is the end of the model's answer, whatever it goes on to write: the generation is cancelled, and the text after the
///   closing is dropped. Whitespace, or a partial opening of another call, waits for the next chunk (back-to-back calls survive).
///
/// The markers are the formats' own control texts (machine to machine), not words of a person.
class ToolStreamGuard {
  ToolStreamGuard({required this.cutAtOpen});

  /// The tool-call openings: Gemma 4, LFM2.5, and the plain tag the template layer's own stop list has.
  static const List<String> openMarkers = ['<|tool_call>', '<|tool_call_start|>', '<tool_call>'];

  /// The tool-call closings: Gemma 4, LFM2.5.
  static const List<String> closeMarkers = ['<tool_call|>', '<|tool_call_end|>'];

  final bool cutAtOpen;

  String _all = '';
  int _fed = 0;
  bool _stopped = false;

  /// The cut was made: later chunks are ignored.
  bool get stopped => _stopped;

  /// Everything handed to the parser so far.
  String get fedText => _all.substring(0, _fed);

  /// Takes the next chunk of model text.
  GuardStep add(String chunk) {
    if (_stopped) return const GuardStep('', false);
    _all += chunk;
    var limit = _all.length;
    var cancel = false;

    if (cutAtOpen) {
      var at = -1;
      for (final m in openMarkers) {
        final i = _all.indexOf(m, math.max(0, _fed - m.length));
        if (i >= 0 && (at < 0 || i < at)) at = i;
      }
      if (at >= 0) {
        limit = at;
        cancel = true;
      } else {
        limit = _all.length - _heldSuffix();
      }
    }
    if (!cancel) {
      final end = _closedCallEnd();
      if (end != null) {
        final tail = _all.substring(end).trimLeft();
        final waits = tail.isEmpty || openMarkers.any((m) => m.startsWith(tail));
        if (!waits) {
          limit = math.min(limit, end);
          cancel = true;
        }
      }
    }
    if (limit < _fed) limit = _fed;
    final out = _all.substring(_fed, limit);
    _fed = limit;
    if (cancel) {
      _stopped = true;
      _all = _all.substring(0, _fed);
    }
    return GuardStep(out, cancel);
  }

  /// The generation ended by itself: what was held back (a partial opening that never completed) goes to the parser.
  String flush() {
    if (_stopped) return '';
    final out = _all.substring(_fed);
    _fed = _all.length;
    return out;
  }

  // The length of the longest end of the text that begins an opening marker.
  int _heldSuffix() {
    var best = 0;
    for (final m in openMarkers) {
      for (var k = math.min(m.length - 1, _all.length); k > best; k--) {
        if (_all.endsWith(m.substring(0, k))) {
          best = k;
          break;
        }
      }
    }
    return best;
  }

  // Where the last closed call ends, when a call was opened and the last thing seen is its closing; else null.
  int? _closedCallEnd() {
    var lastOpen = -1;
    for (final m in openMarkers) {
      lastOpen = math.max(lastOpen, _all.lastIndexOf(m));
    }
    if (lastOpen < 0) return null;
    var closeAt = -1, closeLen = 0;
    for (final m in closeMarkers) {
      final i = _all.lastIndexOf(m);
      if (i > closeAt) {
        closeAt = i;
        closeLen = m.length;
      }
    }
    if (closeAt < 0 || closeAt < lastOpen) return null;
    return closeAt + closeLen;
  }
}
