import 'package:flutter/widgets.dart';

import '../platform.dart' as plat;
// Phones use zxing-cpp; the browser reads local camera frames with the bundled Dart decoder.
import 'link_scan_zxing.dart' if (dart.library.js_interop) 'link_scan_zxing_web.dart';
import 'link_url.dart';

/// Why the camera could not be used.
enum ScanProblem {
  /// The person refused the camera (or it is turned off for Cache in the phone's settings).
  denied,

  /// No camera, or it could not be opened.
  unavailable,

  /// The browser blocked this site's camera permission.
  browserDenied,

  /// Browsers require HTTPS (or localhost) before granting camera access.
  insecureContext,

  /// The tab was hidden while scanning. Resume only after another explicit attempt.
  paused,
}

/// The camera that reads a QR code: a widget that shows it and reports what it reads. The scan screen owns everything around it
/// (the guide, the instruction, Cancel, what is said about a wrong code), so a test can stand in a fake with no camera.
abstract class LinkScanner {
  /// The live camera view, full size. [onText] gets the text of each QR code read (the same code may arrive again and again while
  /// it stays in view). [onProblem] is called when the camera cannot be used. The camera permission is asked when this is built,
  /// which is when the scan screen opens and not before. The view carries its own torch control when the phone has one.
  Widget view({required void Function(String text) onText, required void Function(ScanProblem problem) onProblem});

  /// Opens the system settings page of Cache (where the camera can be switched on again).
  Future<void> openSettings();
}

/// Linux uses the browser scanner. Other native desktop builds retain type/paste.
LinkScanner? linkScannerFor({required bool android, required bool ios, bool web = false}) => (android || ios || web) ? ZxingLinkScanner() : null;

/// [linkScannerFor] for the platform this runs on.
LinkScanner? defaultLinkScanner() => linkScannerFor(android: plat.isAndroid, ios: plat.isIOS, web: plat.isWeb);

final _code = RegExp(r'^CACHE\d*-[A-Z0-9-]+$', caseSensitive: false);

/// The scanned code and, for group invites, its bound metadata.
({String code, GroupInviteLink? invite})? scannedCacheLink(String text) {
  try {
    final invite = groupInviteFrom(text);
    if (invite != null) return (code: invite.code, invite: invite);
    final code = linkCodeFrom(text);
    return _code.hasMatch(code) ? (code: code, invite: null) : null;
  } on BadLinkCode {
    return null;
  }
}

String? scannedLinkCode(String text) => scannedCacheLink(text)?.code;
