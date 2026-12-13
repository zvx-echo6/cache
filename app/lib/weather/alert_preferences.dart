/// "10 PM", "6:30 AM": a time of day in minutes after midnight, as people say it.
String formatMinutes(int minutes) {
  final m = ((minutes % 1440) + 1440) % 1440;
  final h24 = m ~/ 60;
  final min = m % 60;
  final h12 = h24 % 12 == 0 ? 12 : h24 % 12;
  final suffix = h24 < 12 ? 'AM' : 'PM';
  return min == 0 ? '$h12 $suffix' : '$h12:${min.toString().padLeft(2, '0')} $suffix';
}

/// The hours when alerts arrive silently. [from] and [to] are minutes after midnight; a window may cross midnight
/// (10 PM to 6 AM). Equal times are an empty window.
class QuietHours {
  const QuietHours({this.on = true, this.from = 22 * 60, this.to = 6 * 60});

  final bool on;
  final int from;
  final int to;

  QuietHours copyWith({bool? on, int? from, int? to}) => QuietHours(on: on ?? this.on, from: from ?? this.from, to: to ?? this.to);

  /// True when [t] (local time) falls inside the window and the window is switched on.
  bool contains(DateTime t) {
    if (!on || from == to) return false;
    final m = t.hour * 60 + t.minute;
    return from < to ? (m >= from && m < to) : (m >= from || m < to);
  }

  /// "10 PM to 6 AM".
  String get label => '${formatMinutes(from)} to ${formatMinutes(to)}';
}

/// Which alerts pop up: the one choice in Settings > Notifications. Every alert is listed in Weather either way.
enum PopUpFor {
  /// Evacuations, extreme and severe warnings, and fires near a place (the default).
  serious,

  /// Watches and advisories too.
  all,

  /// Nothing pops up.
  none;

  static PopUpFor byName(Object? n) => PopUpFor.values.firstWhere((v) => v.name == n, orElse: () => PopUpFor.serious);
}

/// What an alert should do when it arrives: the result of the alert delivery policy.
enum AlertDelivery {
  /// It does not pop up.
  none,

  /// A notification with no sound or vibration (quiet hours).
  silent,

  /// A normal notification.
  normal,
}

AlertDelivery decideAlertDelivery(PopUpFor choice, QuietHours quiet, {required bool serious, bool custom = false, required DateTime now}) {
  if (!custom && (choice == PopUpFor.none || (choice == PopUpFor.serious && !serious))) return AlertDelivery.none;
  return !serious && quiet.contains(now) ? AlertDelivery.silent : AlertDelivery.normal;
}
