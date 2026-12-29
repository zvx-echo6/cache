/// Everything the guidance may say for one maneuver of the route, in the order it would be said (far, near, at it), with each
/// distance the app may say for it as its own prompt.
class PromptGroup {
  const PromptGroup(this.key, this.prompts);

  /// The maneuver's index in the route.
  final int key;
  final List<String> prompts;
}

/// What a route may say: the opening, then each maneuver's prompts in route order.
class RoutePrompts {
  const RoutePrompts({this.opening = const [], this.groups = const []});

  final List<String> opening;
  final List<PromptGroup> groups;
}

/// The rolling queue of prompts to have ready: the opening until guidance has moved on, then the prompts of the next [ahead]
/// maneuvers from the one that is coming up. A new route drops everything ([plan]); [advance] moves the window as maneuvers pass.
/// It only decides which prompt texts are wanted; the audio is built from them (see PiperSpeaker).
class AheadQueue {
  AheadQueue({this.ahead = 4});

  /// Maneuvers prepared ahead of the one coming up (the one coming up counts).
  final int ahead;

  RoutePrompts _route = const RoutePrompts();
  int _from = 0;
  bool _moved = false;

  bool get hasRoute => _route.groups.isNotEmpty || _route.opening.isNotEmpty;

  /// A new route (the first, a re-route, an added stop): what was prepared for the old one is dropped.
  void plan(RoutePrompts route) {
    _route = route;
    _from = 0;
    _moved = false;
  }

  /// The same route with its prompts worked out again (voice notes arrived after Start): the window stays at the maneuver it was
  /// at, and what was passed stays passed.
  void replan(RoutePrompts route) {
    final key = _from < _route.groups.length ? _route.groups[_from].key : null;
    _route = route;
    if (key == null) {
      _from = _moved ? route.groups.length : 0;
      return;
    }
    final at = route.groups.indexWhere((g) => g.key >= key);
    _from = at < 0 ? route.groups.length : at;
  }

  void clear() => plan(const RoutePrompts());

  /// The maneuver [key] is the next one coming up; those before it are passed. The opening stays wanted until the drive has passed
  /// the first maneuver: guidance names the first maneuver as the next one the moment it starts, before the opening is said, and
  /// the opening must still be ready then.
  void advance(int key) {
    final at = _route.groups.indexWhere((g) => g.key >= key);
    final next = at < 0 ? _route.groups.length : at;
    if (next == _from) return;
    _moved = true;
    _from = next;
  }

  /// The prompts to have ready, in the order they are needed: the opening (before guidance moves on), then each of the next
  /// [ahead] maneuvers' prompts. A prompt that appears twice is listed once.
  List<String> get wanted {
    final out = <String>[];
    final seen = <String>{};
    void add(String p) {
      if (seen.add(p)) out.add(p);
    }

    if (!_moved) _route.opening.forEach(add);
    final end = (_from + ahead).clamp(0, _route.groups.length);
    for (var i = _from; i < end; i++) {
      _route.groups[i].prompts.forEach(add);
    }
    return out;
  }

  /// The maneuver keys in the window.
  List<int> get window => [for (var i = _from; i < (_from + ahead).clamp(0, _route.groups.length); i++) _route.groups[i].key];
}
