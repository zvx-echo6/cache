import 'package:cache_search/diagnostics.dart';

import 'app_recording_base.dart';
import 'app_recording_io.dart'
    if (dart.library.js_interop) 'app_recording_web.dart'
    as impl;
import 'diagnostic_controller.dart';

export 'app_recording_base.dart';

AppRecording createAppRecording({
  required AppRecordingPolicy policy,
  required int build,
  required DiagnosticPlatform platform,
  DiagnosticNativeEndpoint? Function()? nativeEndpoint,
  Future<String> Function()? supportPath,
  Future<String> Function()? tempPath,
  DiagnosticRecordWriter Function(String path, DiagnosticLimits limits)?
  writerFactory,
}) => impl.createAppRecording(
  policy: policy,
  build: build,
  platform: platform,
  nativeEndpoint: nativeEndpoint,
  supportPath: supportPath,
  tempPath: tempPath,
  writerFactory: writerFactory,
);
