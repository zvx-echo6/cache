/// SDK-only diagnostic recording. Importing this library loads no Flutter, FFI,
/// filesystem, network or application code. Nothing records until [DiagnosticRecorder.start].
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';

part 'src/diagnostics/schema.dart';
part 'src/diagnostics/recorder.dart';
part 'src/diagnostics/export.dart';
part 'src/diagnostics/context.dart';

part 'src/diagnostics/external.dart';
