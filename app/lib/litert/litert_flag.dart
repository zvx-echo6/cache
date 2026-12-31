import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;

/// The licence text of LiteRT-LM v0.19.1 (Apache-2.0), shown under Open-source licenses.
const String kLiteRtLmLicenseAsset = 'assets/litert/LiteRT-LM-LICENSE';

/// The build's LiteRT switch: on unless built with `--dart-define=CACHE_LITERT=false`. An Android build turned off this way also takes
/// the Gradle property `cacheLiteRt=false`, which leaves the engine out of the package.
const bool kLiteRtBuild = bool.fromEnvironment('CACHE_LITERT', defaultValue: true);

/// Whether LiteRT runs: the build has it on and the platform has a bridge (Android and iOS only; not the web, Linux, macOS or Windows).
bool liteRtFor({required bool build, required bool web, required bool android, required bool ios}) => build && !web && (android || ios);

/// Whether this app runs LiteRT ([liteRtFor] of this build and platform). With it false nothing of the LiteRT-LM path runs: no
/// .litertlm files are listed, offered or loaded, and no channel is called.
final bool kLiteRt = liteRtFor(build: kLiteRtBuild, web: kIsWeb, android: !kIsWeb && Platform.isAndroid, ios: !kIsWeb && Platform.isIOS);
