import 'dart:async';
import 'dart:convert';

import 'package:cache_search/diagnostics.dart';
import 'package:cache_search/diagnostic_save.dart';
import 'package:cache_search/src/core_transport.dart';
import 'package:cache_search/src/transport_http.dart';
import 'package:flutter/widgets.dart';

import '../share/share_fallback.dart';
import 'app_recording_base.dart';
import 'diagnostic_controller.dart';

/// Tests may supply a transport without opening a network connection.
CoreTransport? debugWebRecordingTransport;

AppRecording createAppRecording({
  required AppRecordingPolicy policy,
  required int build,
  required DiagnosticPlatform platform,
  DiagnosticNativeEndpoint? Function()? nativeEndpoint,
  Future<String> Function()? supportPath,
  Future<String> Function()? tempPath,
  DiagnosticRecordWriter Function(String path, DiagnosticLimits limits)? writerFactory,
}) => WebAppRecording(policy: policy, transport: debugWebRecordingTransport);

/// A remote control for the one Linux helper owner. Closing a tab never stops
/// the host recording. Native endpoints, filesystem paths and writer factories
/// supplied to the public app factory are deliberately unused in a browser.
class WebAppRecording extends AppRecording {
  WebAppRecording({
    required this.policy,
    CoreTransport? transport,
    this.pollEvery = const Duration(seconds: 2),
    void Function(String fileName, String text)? download,
  }) : _transport = transport ?? HttpTransport(
         // JSON quoting can expand schema text to twice its original byte size;
         // the small remainder covers the status and protocol envelopes.
         maxResponseBytes: policy.maxExportBytes * 2 + 65536,
         requestTimeout: const Duration(seconds: 30),
       ),
       _download = download ?? startWebDownload;

  final AppRecordingPolicy policy;
  final CoreTransport _transport;
  final Duration pollEvery;
  final void Function(String, String) _download;
  Timer? _poll;
  bool _busy = false, _disposed = false;
  bool _canStart = false, _canStop = false, _canShare = false;
  AppRecordingStatus _status = const AppRecordingStatus(
    phase: AppRecordingPhase.off, failure: AppRecordingFailure.none,
    sessions: 0, hasLoss: false,
  );

  @override
  DiagnosticRecorder? get currentRecorder => null;
  @override
  AppRecordingStatus get status => _status;
  @override
  bool get canStart => !_busy && !_disposed && _canStart;
  @override
  bool get canStop => !_busy && !_disposed && _canStop;
  @override
  bool get canShare => !_busy && !_disposed && _canShare;

  void _changed() { if (!_disposed) notifyListeners(); }
  void _failure(AppRecordingFailure failure) {
    _status = AppRecordingStatus(phase: _status.phase, failure: failure,
      sessions: _status.sessions, hasLoss: _status.hasLoss,
      nativeAvailable: _status.nativeAvailable, native: _status.native);
  }

  void _readStatus(Map value) {
    if (value['schema'] != 1 || value['sessions'] is! int ||
        (value['sessions'] as int) < 0 || (value['sessions'] as int) > 2) {
      throw const FormatException('Invalid recording status');
    }
    bool flag(String key) {
      final v = value[key];
      if (v is! bool) throw const FormatException('Invalid recording status');
      return v;
    }
    final n = value['native'];
    DiagnosticNativeReport? native;
    if (n is Map) {
      bool nativeFlag(String key) {
        final v = n[key];
        if (v is! bool) throw const FormatException('Invalid native recording status');
        return v;
      }
      native = DiagnosticNativeReport(
        state: DiagnosticNativeState.values.byName(n['state'] as String),
        callInFlight: nativeFlag('call_in_flight'), retainedSource: nativeFlag('retained_source'),
        retiringSdkActive: nativeFlag('retiring_sdk_active'), nativeFrozen: nativeFlag('native_frozen'),
        fullyDrained: nativeFlag('fully_drained'),
      );
    }
    _status = AppRecordingStatus(
      phase: AppRecordingPhase.values.byName(value['phase'] as String),
      failure: AppRecordingFailure.values.byName(value['failure'] as String),
      sessions: value['sessions'] as int, hasLoss: flag('has_loss'),
      nativeAvailable: flag('native_available'), native: native,
    );
    _canStart = flag('can_start');
    _canStop = flag('can_stop');
    _canShare = flag('can_share');
  }

  Future<Map?> _request(String op) async {
    if (_disposed || _busy) return null;
    _busy = true;
    _changed();
    try {
      final value = await _transport.call(op, const {});
      if (_disposed) return null;
      if (value is! Map) throw const FormatException('Invalid recording response');
      _readStatus(value);
      return value;
    } on FormatException {
      _failure(AppRecordingFailure.invalidData);
    } catch (_) {
      _failure(AppRecordingFailure.unavailable);
    } finally {
      _busy = false;
      _changed();
    }
    return null;
  }

  @override
  Future<void> prepare() async {
    await _request('recording.prepare');
    if (!_disposed && _poll == null && pollEvery > Duration.zero) {
      _poll = Timer.periodic(pollEvery, (_) => unawaited(_request('recording.status').then<void>((_) {})));
    }
  }
  @override
  Future<void> start() async { await _request('recording.start'); }
  @override
  Future<void> stop() async { await _request('recording.stop'); }
  @override
  void onSharingSignal(Object? status) {} // The host owns native pumping.

  @override
  Future<DiagnosticExportBundle?> export() async {
    final value = await _request('recording.export');
    final data = value?['bundle'];
    if (data == null || _disposed) return null;
    try {
      if (data is! Map || data['records'] is! String || data['manifest'] is! String) {
        throw const FormatException('Invalid recording export');
      }
      return DiagnosticExportBundle.fromSerialized(
        recordsJsonl: data['records'] as String,
        manifestJson: data['manifest'] as String,
        maxBytes: policy.maxExportBytes,
        maxRecords: policy.limits.maxRecords * 2,
      );
    } catch (_) {
      _failure(AppRecordingFailure.invalidData);
      _changed();
      return null;
    }
  }

  String _saveText(DiagnosticExportBundle bundle) => utf8.decode(
    encodeDiagnosticSaveBundle(bundle, maxContentBytes: policy.maxExportBytes));

  @override
  Future<void> share(BuildContext context) async {
    final bundle = await export();
    if (bundle == null || _disposed || !context.mounted) return;
    try {
      await showShareFallback(context, title: 'Share technical recording',
        blurb: 'The Linux host recording contains technical events and coverage information.',
        text: _saveText(bundle), fileName: 'cache-technical-recording.json');
    } on DiagnosticSaveCapacityException {
      _failure(AppRecordingFailure.capacity);
      _changed();
    } catch (_) {
      _failure(AppRecordingFailure.shareFailed);
      _changed();
    }
  }

  @override
  Future<void> save() async {
    final bundle = await export();
    if (bundle == null || _disposed) return;
    try {
      _download('cache-technical-recording.json', _saveText(bundle));
    } on DiagnosticSaveCapacityException {
      _failure(AppRecordingFailure.capacity);
      _changed();
    } catch (_) {
      _failure(AppRecordingFailure.saveFailed);
      _changed();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _poll?.cancel();
    unawaited(_transport.close());
    // Deliberately no recording.stop: other tabs and headless work share it.
    super.dispose();
  }
}
