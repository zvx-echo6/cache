import 'dart:js_interop';

import 'package:web/web.dart' as web;

import 'link_url.dart';

@JS('cacheLinkHandoff')
external _Handoff? get _handoff;

extension type _Handoff._(JSObject _) implements JSObject {
  external JSString? take();
}

final _asciiUri = RegExp(r'^[\x21-\x7e]+$');

/// The early, shared bootstrap removes the URL before Flutter's router starts.
/// This adapter only transfers its one in-memory item into the existing inbox;
/// no transport, clipboard, storage or pairing operation is performed here.
void Function() listenBrowserLinks(void Function(String) offer) {
  var disposed = false;
  void drain() {
    if (disposed) return;
    final String? link;
    try {
      link = _handoff?.take()?.toDart;
    } catch (_) {
      return; // No bootstrap is present in an older host or a native test.
    }
    if (link == null) return;
    final bounded = link.length <= kLinkMaxPayload + kLinkPrefix.length && _asciiUri.hasMatch(link) && isLinkUrl(link);
    offer(bounded ? link : '$kLinkScheme:');
  }

  final listener = ((web.Event _) => drain()).toJS;
  web.window.addEventListener('cache-link-ready', listener);
  drain();
  return () {
    if (disposed) return;
    disposed = true;
    web.window.removeEventListener('cache-link-ready', listener);
  };
}
