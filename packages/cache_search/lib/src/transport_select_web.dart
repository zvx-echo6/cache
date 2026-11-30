import '../diagnostics.dart';

import 'core_dispatch.dart';
import 'core_transport.dart';
import 'transport_http.dart';

/// The browser: HTTPS to Cache Server. There is no native library here, so [native] is not used.
Future<CoreTransport> openDefaultTransport(CsNativeFactory native, {DiagnosticRecorderGetter? diagnostics}) async => HttpTransport(diagnostics: diagnostics);
