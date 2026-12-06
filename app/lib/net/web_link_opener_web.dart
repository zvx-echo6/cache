import 'package:web/web.dart' as web;

/// Browser citations use the browser directly; the native system-browser
/// plugin has no web implementation. Keep the Cache page isolated from it.
Future<void> openBrowserLink(String url) async {
  web.window.open(url, '_blank', 'noopener,noreferrer');
}
