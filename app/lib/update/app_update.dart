import 'dart:async';
import 'dart:convert';

import 'package:cache_search/diagnostics.dart';
import 'package:cache_search/cache_search.dart' show CacheSearchException;

import '../net/fetch.dart';
import '../search/core_config.dart' show kDataBaseUrl;
import '../platform.dart' as plat;

/// Where Cache's newest release is described: a small file on cached.info that the release workflow writes. The iPhone's
/// "New version available: open TestFlight" banner reads it (TestFlight's own auto-update stays the main path); Android reads
/// it too until Google Play's in-app updates are wired (see [AppUpdateSource]).
final String kAppReleaseUrl = '$kDataBaseUrl/app/latest.json';

/// The format of [kAppReleaseUrl] this build reads.
const int kAppReleaseFormat = 1;

/// A newer Cache than the one installed, and where to get it on this phone.
class AppUpdate {
  const AppUpdate({required this.version, required this.build, this.notes, this.link, this.published});

  /// "1.0.30" and 30.
  final String version;
  final int build;

  /// The release's short notes, as the release file has them.
  final String? notes;

  /// Where this phone gets it: the TestFlight link on iPhone, the Play listing on Android.
  final Uri? link;

  /// "2026-11-02".
  final String? published;
}

/// Asks whether a newer Cache is out. The screens (a banner, a Settings line) drop in later and only read this.
abstract class AppUpdateSource {
  /// The newer release, or null when this is the newest (or nothing could be read: no connection is not an update).
  Future<AppUpdate?> check();
}

/// The release file on cached.info (`app/latest.json`):
///
/// ```json
/// {"format": 1, "version": "1.0.30", "build": 30, "published": "2026-11-02", "notes": "…",
///  "ios": {"build": 30, "link": "https://testflight.apple.com/join/…"},
///  "android": {"build": 30, "link": "https://play.google.com/store/apps/details?id=com.happylittlellc.cache"}}
/// ```
///
/// Each platform names the build that is out for it (a store can lag the other). Phone clients retain the top-level build
/// fallback. Linux requires an explicit `linux.build`: a newer phone release does not mean a Linux package was published.
/// A platform block may also carry its own `version`, `notes` and `published` when it ships separately; otherwise those
/// fields use the top-level values. A file in another format, or one that cannot be read, is no update.
class ReleaseFileSource implements AppUpdateSource {
  ReleaseFileSource({required this.installedBuild, String? platform, Future<String> Function(Uri url)? fetch, Uri? url, this.diagnostics})
      : platform = platform ?? (plat.isIOS ? 'ios' : 'android'),
        _fetch = fetch ?? ((u) => fetchText(u, maxBytes: 64 * 1024, timeout: const Duration(seconds: 20))),
        url = url ?? Uri.parse(kAppReleaseUrl);

  /// The installed build number (pubspec's `+<build>`, the same on both phones).
  final int installedBuild;
  final DiagnosticRecorderGetter? diagnostics;

  /// `ios`, `android` or `linux`.
  final String platform;
  final Uri url;
  final Future<String> Function(Uri url) _fetch;

  @override
  Future<AppUpdate?> check() async {
    final recorder = diagnosticRecorder(diagnostics);
    final span = _updateSpan(recorder, DiagnosticSuboperation.updateReleaseCheck);
    try {
      final fetching = _updateSpan(recorder, DiagnosticSuboperation.updateReleaseFetch);
      final String text;
      try {
        text = await _fetch(url);
        fetching?.end(DiagnosticOutcome.succeeded);
      } catch (e) {
        _updateFailure(fetching, e);
        rethrow;
      }
      final result = parse(text, diagnostics: () => recorder);
      span?.end(DiagnosticOutcome.completedUnknown, reason: DiagnosticReason.unknown);
      return result;
    } catch (e) {
      _updateFailure(span, e);
      return null;
    }
  }

  /// The update [text] (the release file) offers this phone, or null.
  AppUpdate? parse(String text, {DiagnosticRecorderGetter? diagnostics}) {
    final recorder = diagnosticRecorder(diagnostics ?? this.diagnostics);
    final span = _updateSpan(recorder, DiagnosticSuboperation.updateReleaseParse);
    try {
      final j = jsonDecode(text);
      if (j is! Map || j['format'] != kAppReleaseFormat) {
        span?.end(DiagnosticOutcome.skipped, reason: DiagnosticReason.unsupported);
        return null;
      }
      final mine = j[platform] is Map ? j[platform] as Map : const {};
      if (platform == 'linux' && mine['build'] == null) {
        // Linux packages are published independently. Do not offer an unavailable Linux update just because a phone
        // build advanced, including when the publisher supplied a Linux link without a build number.
        span?.end(DiagnosticOutcome.succeeded, flags: {DiagnosticFlag.available: false});
        return null;
      }
      final build = (mine['build'] ?? j['build']) as num?;
      final version = mine['version'] ?? j['version'];
      if (build == null || version is! String) {
        span?.end(DiagnosticOutcome.failed, reason: DiagnosticReason.decode);
        return null;
      }
      if (build.toInt() <= installedBuild) {
        span?.end(DiagnosticOutcome.succeeded, flags: {DiagnosticFlag.available: false});
        return null;
      }
      final link = mine['link'];
      final notes = mine['notes'] ?? j['notes'];
      final published = mine['published'] ?? j['published'];
      final result = AppUpdate(
        version: version,
        build: build.toInt(),
        notes: notes is String ? notes : null,
        link: link is String ? Uri.tryParse(link) : null,
        published: published is String ? published : null,
      );
      span?.end(DiagnosticOutcome.succeeded, flags: {DiagnosticFlag.available: true});
      return result;
    } catch (e) {
      _updateFailure(span, e);
      rethrow;
    }
  }
}

DiagnosticSpan? _updateSpan(DiagnosticRecorder? recorder, DiagnosticSuboperation operation) =>
    diagnosticBegin(() => recorder, DiagnosticOperation.updateCheck, suboperation: operation);
void _updateFailure(DiagnosticSpan? span, Object error) => span?.end(
    error is CacheSearchException && diagnosticCoreFailureIsCancellation(error.code)
        ? DiagnosticOutcome.cancelled : error is TimeoutException ? DiagnosticOutcome.timedOut : DiagnosticOutcome.failed,
    reason: error is CacheSearchException ? diagnosticCoreFailureReason(error.code)
        : error is TimeoutException ? DiagnosticReason.timeout : error is FormatException || error is TypeError
        ? DiagnosticReason.decode : DiagnosticReason.exception);
