import 'dart:async';

import 'package:cache_voice/prepare.dart';

/// Builds the audio of prompt pieces one at a time on the one engine, and keeps what it has built.
///
/// Two kinds of work, never together: a piece a prompt that is being said needs now ([need], in the order asked) always goes before
/// one that is only wanted for later ([want], in the order given). One piece is being built at any moment, so a needed piece waits
/// for at most the piece already under way, and playback, which is on the player's own thread, never waits for building.
///
/// Nothing here reads, logs or keeps the words of a prompt for longer than the audio is kept: the log gets counts only.
class PieceBuilder {
  PieceBuilder({required this.build, required this.canBuild, this.log, this.maxReady = 400, this.maxBytes = 16 * 1024 * 1024});

  /// Makes the audio of one piece (the engine). Throws when it cannot.
  final Future<PcmAudio> Function(String piece) build;

  /// False while there is no engine to build with (not loaded yet, or let go).
  final bool Function() canBuild;
  final void Function(String line)? log;

  /// Most pieces kept ready (about 150 KB each at most).
  final int maxReady;

  /// Most bytes of audio kept (16 MiB is about 340 s of speech): when it is reached nothing more is built ahead until some is let go.
  final int maxBytes;

  final Map<String, PcmAudio> _ready = {};
  final Map<String, List<Completer<PcmAudio>>> _waiters = {};
  final List<String> _urgent = [];
  List<String> _wanted = [];
  final Set<String> _failed = {};
  bool _busy = false;
  int _generation = 0;

  int builtForNow = 0;
  int builtAhead = 0;

  int get readyCount => _ready.length;

  /// Bytes of audio held.
  int get bytes {
    var n = 0;
    for (final a in _ready.values) {
      n += a.samples.lengthInBytes;
    }
    return n;
  }
  bool isReady(String piece) => _ready.containsKey(piece);
  PcmAudio? audio(String piece) => _ready[piece];

  /// Whether [piece] is in the prepared set (the pieces wanted for later).
  bool isWanted(String piece) => _wanted.contains(piece);

  /// How many different pieces are in the prepared set.
  int get wantedCount => _wanted.toSet().length;

  /// The [n] prepared pieces closest in wording to [piece] (fewest single-character edits first), to see why it was not among
  /// them. The text holds street names: it is never logged whole.
  List<String> nearestWanted(String piece, {int n = 2}) {
    final scored = <(int, String)>[for (final p in _wanted.toSet()) (_edits(piece, p), p)]..sort((a, b) => a.$1.compareTo(b.$1));
    return [for (final s in scored.take(n)) s.$2];
  }

  static int _edits(String a, String b) {
    var prev = List<int>.generate(b.length + 1, (j) => j);
    for (var i = 1; i <= a.length; i++) {
      final cur = List<int>.filled(b.length + 1, 0)..[0] = i;
      for (var j = 1; j <= b.length; j++) {
        final cost = a.codeUnitAt(i - 1) == b.codeUnitAt(j - 1) ? 0 : 1;
        cur[j] = [prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost].reduce((x, y) => x < y ? x : y);
      }
      prev = cur;
    }
    return prev[b.length];
  }

  /// Where [piece] stands in the queue of pieces still to build: 1 is the next one built. Null when it is not wanted, or already
  /// built or failed (it is not waiting).
  int? wantedRank(String piece) {
    var n = 0;
    for (final p in _wanted) {
      if (_ready.containsKey(p) || _failed.contains(p)) continue;
      n++;
      if (p == piece) return n;
    }
    return null;
  }

  /// Pieces wanted and not ready yet (what is still to build).
  List<String> get pending => [for (final p in _wanted) if (!_ready.containsKey(p) && !_failed.contains(p)) p];

  /// The audio of [piece] for a prompt being said: at once when it is ready, else when it is built (before any ahead piece).
  /// Completes with an error when it cannot be built or the voice is let go.
  Future<PcmAudio> need(String piece) {
    final have = _ready[piece];
    if (have != null) return Future.value(have);
    final c = Completer<PcmAudio>();
    (_waiters[piece] ??= []).add(c);
    if (!_urgent.contains(piece)) _urgent.add(piece);
    _failed.remove(piece);
    _pump();
    return c.future;
  }

  /// What to have ready for later, most needed first. Replaces the earlier list; audio of pieces that are no longer wanted is let go.
  void want(Iterable<String> pieces) {
    _wanted = pieces.toList();
    final keep = _wanted.toSet();
    _ready.removeWhere((k, _) => !keep.contains(k));
    _failed.removeWhere((k) => !keep.contains(k));
    _pump();
  }

  /// A new route: what was built or wanted for the old one is dropped. A prompt being said keeps its pieces coming.
  void clear() {
    _generation++;
    _ready.clear();
    _wanted = [];
    _failed.clear();
  }

  /// The voice is let go: everything is dropped and whoever waited gets an error.
  void abort() {
    clear();
    _urgent.clear();
    final waiting = _waiters.values.expand((l) => l).toList();
    _waiters.clear();
    for (final c in waiting) {
      if (!c.isCompleted) c.completeError(SpeechException('the voice was let go'));
    }
  }

  /// The engine may have become usable.
  void kick() => _pump();

  String? _next() {
    while (_urgent.isNotEmpty) {
      final p = _urgent.first;
      if (_ready.containsKey(p) || !(_waiters[p]?.isNotEmpty ?? false)) {
        _urgent.removeAt(0);
        continue;
      }
      return p;
    }
    if (bytes >= maxBytes) return null;
    for (final p in _wanted) {
      if (!_ready.containsKey(p) && !_failed.contains(p)) return p;
    }
    return null;
  }

  void _pump() {
    if (_busy || !canBuild()) return;
    final piece = _next();
    if (piece == null) return;
    _busy = true;
    final generation = _generation;
    final urgent = _urgent.isNotEmpty && _urgent.first == piece;
    final sw = Stopwatch()..start();
    unawaited(() async {
      PcmAudio? made;
      Object? error;
      try {
        made = await build(piece);
        if (made.isEmpty) throw SpeechException('the voice made no audio');
      } catch (e) {
        error = e;
      }
      _busy = false;
      final waiting = _waiters.remove(piece) ?? const <Completer<PcmAudio>>[];
      if (made != null && error == null) {
        if (generation == _generation) {
          _ready[piece] = made;
          while (_ready.length > maxReady) {
            _ready.remove(_ready.keys.first);
          }
        }
        if (urgent) {
          builtForNow++;
        } else {
          builtAhead++;
        }
        log?.call('Voice: a piece of ${made.duration.inMilliseconds} ms built in ${sw.elapsedMilliseconds} ms (${urgent ? 'for now' : 'ahead'}), $readyCount ready, ${(bytes / 1024).round()} KiB held');
        for (final c in waiting) {
          if (!c.isCompleted) c.complete(made);
        }
      } else {
        _failed.add(piece);
        log?.call('Voice: a piece could not be built (${error is SpeechException ? error.message : error.runtimeType})');
        for (final c in waiting) {
          if (!c.isCompleted) c.completeError(error!);
        }
      }
      _pump();
    }());
  }
}
