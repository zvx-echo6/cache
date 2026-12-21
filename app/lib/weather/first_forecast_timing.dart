import 'package:flutter/widgets.dart';

import '../platform/app_log.dart';

/// One first-show measurement per weather surface. Timestamps stay in memory;
/// the log contains only elapsed durations.
class FirstForecastTiming {
  FirstForecastTiming(this.surface, DateTime openedAt)
    : openedAt = DateTime.fromMillisecondsSinceEpoch(openedAt.millisecondsSinceEpoch ~/ 1000 * 1000, isUtc: true);

  final String surface;
  final DateTime openedAt;
  final _clock = Stopwatch()..start();
  bool _local = false;
  bool _useful = false;
  bool _fresh = false;

  void shown({required bool local, required bool useful, DateTime? fetchedAt}) {
    final fresh = useful && fetchedAt != null && !fetchedAt.isBefore(openedAt);
    if ((!local || _local) && (!useful || _useful) && (!fresh || _fresh)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ms = _clock.elapsedMilliseconds;
      if (local && !_local) {
        _local = true;
        logInfo('Weather $surface: local cache ready $ms ms');
      }
      if (useful && !_useful) {
        _useful = true;
        logInfo('Weather $surface: first useful forecast $ms ms');
      }
      if (fresh && !_fresh) {
        _fresh = true;
        logInfo('Weather $surface: first fresh forecast $ms ms');
      }
    });
  }
}
