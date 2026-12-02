import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

const internalAcceptanceEnabled = bool.fromEnvironment(
  'CACHE_INTERNAL_ACCEPTANCE',
  defaultValue: false,
);

const _safeMax = 9007199254740991;
const _kinds = {'bluetooth', 'iroh_ip', 'wifi_rns', 'entry_rns'};
const _codes = {
  'not_compiled',
  'invalid_action',
  'invalid_target',
  'invalid_duration',
  'stale_action',
  'capacity',
};
const _states = {'waiting', 'armed', 'released', 'expired', 'target_retired'};
const _durations = [15000, 45000, 60000];
const _thresholds = [0, 65536, 262144, 1048576];

Map<String, dynamic> _object(Object? value) {
  if (value is! Map<String, dynamic>) {
    throw const FormatException('Invalid acceptance reply');
  }
  return value;
}

void _keys(Map<String, dynamic> value, Set<String> keys) {
  if (value.length != keys.length || !value.keys.every(keys.contains)) {
    throw const FormatException('Invalid acceptance reply');
  }
}

int _number(Object? value, {int minimum = 0, int maximum = _safeMax}) {
  if (value is! int || value < minimum || value > maximum) {
    throw const FormatException('Invalid acceptance reply');
  }
  return value;
}

class InternalFaultAction {
  InternalFaultAction._(
    this.id,
    this.alias,
    this.state,
    this.remainingMs,
    this.clockId,
    this.unixAnchorMs,
    this.requestedUnixMs,
    this.requestedMonoMs,
    this.afterBytes,
    this.observedBytes,
    this.waitingExpiresMonoMs,
    this.durationMs,
    this.armedUnixMs,
    this.armedMonoMs,
    this.expiresMonoMs,
    this.observedMonoMs,
    this.endedMonoMs,
    this.txDrops,
    this.rxDrops,
  );
  final int id, alias, clockId, unixAnchorMs, requestedUnixMs, requestedMonoMs;
  final int afterBytes,
      observedBytes,
      waitingExpiresMonoMs,
      durationMs,
      remainingMs;
  final int observedMonoMs, txDrops, rxDrops;
  final int? armedUnixMs, armedMonoMs, expiresMonoMs, endedMonoMs;
  final String state;

  factory InternalFaultAction.parse(Object? value, {required bool active}) {
    final v = _object(value);
    _keys(v, {
      'actionId',
      'targetAlias',
      'state',
      'remainingMs',
      'clock',
      'requestedAtUnixMs',
      'requestedAtMonotonicMs',
      'afterBytes',
      'observedBytes',
      'waitingExpiresAtMonotonicMs',
      'durationMs',
      'armedAtUnixMs',
      'armedAtMonotonicMs',
      'expiresAtMonotonicMs',
      'observedAtMonotonicMs',
      'endedAtMonotonicMs',
      'txDrops',
      'rxDrops',
    });
    final clock = _object(v['clock']);
    _keys(clock, {'id', 'unixAnchorMs', 'monotonicAnchorMs'});
    final state = v['state'];
    if (clock['monotonicAnchorMs'] != 0 ||
        clock['monotonicAnchorMs'] is! int ||
        !_states.contains(state) ||
        active && state != 'waiting' && state != 'armed') {
      throw const FormatException('Invalid acceptance reply');
    }
    int? optional(String key) => v[key] == null ? null : _number(v[key]);
    final requested = _number(v['requestedAtMonotonicMs']);
    final waitingExpires = _number(v['waitingExpiresAtMonotonicMs']);
    final duration = _number(v['durationMs'], minimum: 1, maximum: 60000);
    final armedUnix = optional('armedAtUnixMs');
    final armed = optional('armedAtMonotonicMs');
    final expires = optional('expiresAtMonotonicMs');
    final observed = _number(v['observedAtMonotonicMs']);
    final ended = optional('endedAtMonotonicMs');
    final remaining = _number(v['remainingMs'], maximum: 60000);
    final after = _number(v['afterBytes'], maximum: 67108864);
    final observedBytes = _number(v['observedBytes']);
    final txDrops = _number(v['txDrops']), rxDrops = _number(v['rxDrops']);
    if (waitingExpires != requested + 60000 ||
        observed < requested ||
        armed != null && (armed > waitingExpires || observedBytes < after) ||
        armed == null && (txDrops != 0 || rxDrops != 0) ||
        state == 'waiting' &&
            (observed > waitingExpires ||
                after == 0 ||
                observedBytes >= after) ||
        (armed == null) != (armedUnix == null) ||
        (armed == null) != (expires == null) ||
        armed != null &&
            (armed < requested ||
                armed > observed ||
                expires != armed + duration) ||
        state == 'waiting' && armed != null ||
        state == 'armed' && armed == null ||
        state != 'waiting' && state != 'armed' && remaining != 0 ||
        ended != null && (ended < requested || ended > observed)) {
      throw const FormatException('Invalid acceptance clock');
    }
    return InternalFaultAction._(
      _number(v['actionId'], minimum: 1),
      _number(v['targetAlias'], minimum: 1),
      state as String,
      remaining,
      _number(clock['id'], minimum: 1),
      _number(clock['unixAnchorMs']),
      _number(v['requestedAtUnixMs']),
      requested,
      after,
      observedBytes,
      waitingExpires,
      duration,
      armedUnix,
      armed,
      expires,
      observed,
      ended,
      txDrops,
      rxDrops,
    );
  }

  bool sameRequest(InternalFaultAction other) =>
      id == other.id &&
      alias == other.alias &&
      clockId == other.clockId &&
      unixAnchorMs == other.unixAnchorMs &&
      requestedUnixMs == other.requestedUnixMs &&
      requestedMonoMs == other.requestedMonoMs &&
      afterBytes == other.afterBytes &&
      waitingExpiresMonoMs == other.waitingExpiresMonoMs &&
      durationMs == other.durationMs;
  bool sameArm(InternalFaultAction other) =>
      sameRequest(other) &&
      armedUnixMs == other.armedUnixMs &&
      armedMonoMs == other.armedMonoMs &&
      expiresMonoMs == other.expiresMonoMs;
}

class InternalFaultReply {
  InternalFaultReply._(
    this.enabled,
    this.code,
    this.targets,
    this.active,
    this.receipt,
  );
  final bool enabled;
  final String? code;
  final List<({int alias, String kind})> targets;
  final InternalFaultAction? active, receipt;
  bool get ready => enabled && code == null;

  factory InternalFaultReply.parse(Map<String, dynamic> value) {
    if (value['schemaVersion'] is! int ||
        value['schemaVersion'] != 1 ||
        value['enabled'] is! bool ||
        value['ok'] is! bool) {
      throw const FormatException('Acceptance mode or schema mismatch');
    }
    if (value['ok'] == false) {
      _keys(value, {'schemaVersion', 'enabled', 'ok', 'code'});
      if (!_codes.contains(value['code']) ||
          value['enabled'] == false && value['code'] != 'not_compiled') {
        throw const FormatException('Invalid acceptance reply');
      }
      return InternalFaultReply._(
        value['enabled'] as bool,
        value['code'] as String,
        const [],
        null,
        null,
      );
    }
    _keys(value, {
      'schemaVersion',
      'enabled',
      'ok',
      'targets',
      'active',
      if (value.containsKey('receipt')) 'receipt',
    });
    final raw = value['targets'];
    if (value['enabled'] != true || raw is! List || raw.length > 16) {
      throw const FormatException('Acceptance mode or target mismatch');
    }
    final targets = <({int alias, String kind})>[];
    for (final item in raw) {
      final target = _object(item);
      _keys(target, {'alias', 'kind'});
      final alias = _number(target['alias'], minimum: 1);
      if (!_kinds.contains(target['kind']) ||
          targets.any((t) => t.alias == alias)) {
        throw const FormatException('Invalid acceptance target');
      }
      targets.add((alias: alias, kind: target['kind'] as String));
    }
    return InternalFaultReply._(
      true,
      null,
      List.unmodifiable(targets),
      value['active'] == null
          ? null
          : InternalFaultAction.parse(value['active'], active: true),
      value.containsKey('receipt')
          ? InternalFaultAction.parse(value['receipt'], active: false)
          : null,
    );
  }
}

enum InternalAppRoute {
  bluetooth,
  wifi,
  ip,
  relay,
  checking,
  idle,
  unreachable,
  attachmentUnknown,
}

String _routeLabel(InternalAppRoute route) => switch (route) {
  InternalAppRoute.bluetooth => 'Bluetooth',
  InternalAppRoute.wifi => 'Wi-Fi',
  InternalAppRoute.ip => 'IP',
  InternalAppRoute.relay => 'Relay',
  InternalAppRoute.checking => 'Checking',
  InternalAppRoute.idle => 'Idle',
  InternalAppRoute.unreachable => 'Unreachable',
  InternalAppRoute.attachmentUnknown => 'Attachment unknown',
};
String _kindLabel(String kind) => switch (kind) {
  'bluetooth' => 'Bluetooth',
  'iroh_ip' => 'Iroh IP',
  'wifi_rns' => 'Wi-Fi RNS',
  'entry_rns' => 'Entry RNS',
  _ => 'Unavailable',
};

/// Internal builds only. Borrows one existing local engine; never opens it or selects a peer.
class InternalAcceptancePage extends StatefulWidget {
  const InternalAcceptancePage({
    super.key,
    required this.call,
    this.sharingChanges,
    this.reportedRoutes,
    this.reportedProgress,
  });
  final Future<Map<String, dynamic>> Function(Map<String, Object?> args) call;
  final Listenable? sharingChanges;
  final List<InternalAppRoute> Function()? reportedRoutes;
  final ({int done, int? size})? Function()? reportedProgress;
  @override
  State<InternalAcceptancePage> createState() => _InternalAcceptancePageState();
}

class _InternalAcceptancePageState extends State<InternalAcceptancePage> {
  InternalFaultReply? _reply;
  InternalFaultAction? _firstObserved, _firstArmed, _lastAction;
  int? _alias;
  int _duration = 45000;
  int _afterBytes = 0;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    if (internalAcceptanceEnabled && !kIsWeb) {
      _request({'action': 'status'});
    }
  }

  Future<void> _request(Map<String, Object?> args) async {
    if (!internalAcceptanceEnabled ||
        kIsWeb ||
        _busy ||
        args['action'] != 'status' && _reply?.ready != true) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final reply = InternalFaultReply.parse(await widget.call(args));
      final action = reply.active ?? reply.receipt;
      if (args['action'] == 'arm' && reply.ready) {
        final receipt = reply.receipt;
        if (receipt == null ||
            receipt.alias != args['targetAlias'] ||
            receipt.durationMs != args['durationMs'] ||
            receipt.afterBytes != args['afterBytes']) {
          throw const FormatException(
            'Native arm receipt does not match request',
          );
        }
      }
      if (args['action'] == 'release' &&
          reply.ready &&
          reply.receipt?.id != args['actionId']) {
        throw const FormatException(
          'Native release receipt does not match request',
        );
      }
      final previous = _lastAction;
      if (reply.ready &&
          action == null &&
          (previous?.state == 'waiting' || previous?.state == 'armed')) {
        throw const FormatException('Native terminal receipt is missing');
      }

      if (action != null &&
          previous?.id == action.id &&
          (!previous!.sameRequest(action) ||
              previous.armedMonoMs != null && !previous.sameArm(action) ||
              action.observedMonoMs < previous.observedMonoMs ||
              action.observedBytes < previous.observedBytes ||
              action.txDrops < previous.txDrops ||
              action.rxDrops < previous.rxDrops)) {
        throw const FormatException('Native receipt moved backwards');
      }
      if (reply.active != null &&
          reply.receipt?.state == 'armed' &&
          !reply.active!.sameArm(reply.receipt!)) {
        throw const FormatException('Native arm receipts disagree');
      }
      if (action != null &&
          _firstObserved?.id == action.id &&
          !_firstObserved!.sameRequest(action)) {
        throw const FormatException('Native waiting clock changed');
      }
      if (action != null &&
          _firstArmed?.id == action.id &&
          !_firstArmed!.sameArm(action)) {
        throw const FormatException('Native arm clock changed');
      }
      if (!mounted) return;
      setState(() {
        _reply = reply;
        if (action != null) _lastAction = action;
        if (action != null && _firstObserved?.id != action.id) {
          _firstObserved = action;
          _firstArmed = null;
        }
        if (action != null &&
            action.state == 'armed' &&
            _firstArmed?.id != action.id) {
          _firstArmed = action;
        }
        if (!reply.targets.any((t) => t.alias == _alias)) _alias = null;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _reply = null;
          _error =
              'Native request failed or mode/schema disagreed. No result confirmed.';
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _routes() {
    Widget line() {
      final routes =
          widget.reportedRoutes?.call().toSet() ?? <InternalAppRoute>{};
      final progress = widget.reportedProgress?.call();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Sharing last reports: ${routes.isEmpty ? 'no route sample' : routes.map(_routeLabel).join(', ')}',
            key: const ValueKey('acceptance-app-routes'),
          ),
          Text(
            progress == null
                ? 'App-reported transfer bytes: no sample'
                : 'App-reported transfer bytes: ${progress.done} / ${progress.size ?? 'unknown'} (not verified completion)',
            key: const ValueKey('acceptance-app-progress'),
          ),
        ],
      );
    }

    final changes = widget.sharingChanges;
    return changes == null
        ? line()
        : ListenableBuilder(listenable: changes, builder: (_, _) => line());
  }

  @override
  Widget build(BuildContext context) {
    if (!internalAcceptanceEnabled || kIsWeb) return const SizedBox.shrink();
    final reply = _reply;
    final active = reply?.active;
    final ready = !_busy && reply?.ready == true;
    final action = active ?? reply?.receipt;
    return Scaffold(
      appBar: AppBar(title: const Text('Internal connection acceptance')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text(
            'Drops bytes on one native connector for a bounded interval. This does not identify a saved peer or the preferred app route.',
          ),
          const SizedBox(height: 12),
          _routes(),
          const Text(
            'The Sharing status keeps its existing poll. Native receipts below change only after a request or Refresh.',
          ),
          if (_busy)
            const Text(
              'Waiting for native receipt',
              key: ValueKey('acceptance-pending'),
            ),
          if (_error != null)
            Text(_error!, key: const ValueKey('acceptance-error')),
          if (reply?.code case final String code)
            Text(
              'Native refusal: $code',
              key: const ValueKey('acceptance-refusal'),
            ),
          if (reply?.ready == true && reply!.targets.isEmpty)
            const Text('No native connector targets are currently available.'),
          InputDecorator(
            decoration: const InputDecoration(
              labelText: 'Native connector alias',
            ),
            child: DropdownButton<int>(
              key: const ValueKey('acceptance-target'),
              value: _alias,
              isExpanded: true,
              hint: const Text('Choose one connector'),
              items: [
                for (final t
                    in reply?.targets ?? <({int alias, String kind})>[])
                  DropdownMenuItem(
                    value: t.alias,
                    child: Text('#${t.alias} · ${_kindLabel(t.kind)}'),
                  ),
              ],
              onChanged: ready && active == null
                  ? (value) => setState(() => _alias = value)
                  : null,
            ),
          ),
          InputDecorator(
            decoration: const InputDecoration(
              labelText: 'Maximum drop duration',
            ),
            child: DropdownButton<int>(
              key: const ValueKey('acceptance-duration'),
              value: _duration,
              isExpanded: true,
              items: [
                for (final ms in _durations)
                  DropdownMenuItem(
                    value: ms,
                    child: Text('${ms ~/ 1000} seconds'),
                  ),
              ],
              onChanged: ready && active == null
                  ? (value) => setState(() => _duration = value!)
                  : null,
            ),
          ),
          InputDecorator(
            decoration: const InputDecoration(
              labelText: 'Activation threshold',
            ),
            child: DropdownButton<int>(
              key: const ValueKey('acceptance-after-bytes'),
              value: _afterBytes,
              isExpanded: true,
              items: [
                for (final bytes in _thresholds)
                  DropdownMenuItem(
                    value: bytes,
                    child: Text(
                      bytes == 0
                          ? 'Immediately'
                          : bytes == 1048576
                          ? '1 MiB accepted ciphertext'
                          : '${bytes ~/ 1024} KiB accepted ciphertext',
                    ),
                  ),
              ],
              onChanged: ready && active == null
                  ? (value) => setState(() => _afterBytes = value!)
                  : null,
            ),
          ),
          const Text(
            'Ciphertext counters are backend traffic, not delivered or verified file progress. A waiting gate is not a loss.',
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            children: [
              FilledButton(
                key: const ValueKey('acceptance-arm'),
                onPressed:
                    ready &&
                        active == null &&
                        reply!.targets.any((t) => t.alias == _alias)
                    ? () => _request({
                        'action': 'arm',
                        'targetAlias': _alias,
                        'durationMs': _duration,
                        'afterBytes': _afterBytes,
                      })
                    : null,
                child: const Text('Arm silent drop'),
              ),
              OutlinedButton(
                key: const ValueKey('acceptance-release'),
                onPressed: ready && active != null
                    ? () =>
                          _request({'action': 'release', 'actionId': active.id})
                    : null,
                child: const Text('Release'),
              ),
              TextButton(
                key: const ValueKey('acceptance-refresh'),
                onPressed: _busy ? null : () => _request({'action': 'status'}),
                child: const Text('Refresh status'),
              ),
            ],
          ),
          if (action != null) ...[
            Text(
              'Receipt: ${action.state} · action #${action.id} · target #${action.alias}',
              key: const ValueKey('acceptance-receipt'),
            ),
            Text(
              'Requested native unix ms: ${action.requestedUnixMs} · monotonic ms: ${action.requestedMonoMs}',
              key: const ValueKey('acceptance-request-clock'),
            ),
            Text(
              'Waiting deadline native monotonic ms: ${action.waitingExpiresMonoMs} · fault duration: ${action.durationMs} ms',
              key: const ValueKey('acceptance-wait-clock'),
            ),
            Text(
              'Accepted ciphertext since request: ${action.observedBytes} / ${action.afterBytes} bytes',
              key: const ValueKey('acceptance-gate-bytes'),
            ),
            if (action.armedMonoMs == null)
              Text(
                action.state == 'expired'
                    ? 'Waiting gate expired without activation: no loss confirmed.'
                    : 'No native activation/loss confirmed.',
                key: const ValueKey('acceptance-no-loss'),
              ),
            Text(
              'TX bytes dropped: ${action.txDrops} · RX bytes dropped: ${action.rxDrops}',
              key: const ValueKey('acceptance-drops'),
            ),
            Text(
              'Observed native monotonic ms: ${action.observedMonoMs} · ended: ${action.endedMonoMs ?? 'not confirmed'}',
            ),
            if (active != null)
              Text(
                '${active.state == 'waiting' ? 'Waiting deadline' : 'Fault duration'} remaining at receipt: ${active.remainingMs} ms. Refresh to confirm expiry.',
              ),
          ],
          if (_firstArmed case final InternalFaultAction first) ...[
            const SizedBox(height: 12),
            const Text(
              'First observed armed receipt (immutable native timing)',
            ),
            Text(
              'Clock #${first.clockId} · unix anchor ms ${first.unixAnchorMs}',
            ),
            Text(
              'Armed unix ms ${first.armedUnixMs} · armed monotonic ms ${first.armedMonoMs}',
              key: const ValueKey('acceptance-arm-clock'),
            ),
            Text(
              'Expires monotonic ms ${first.expiresMonoMs}',
              key: const ValueKey('acceptance-expiry-clock'),
            ),
          ],
        ],
      ),
    );
  }
}
