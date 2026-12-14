import 'dart:io' show Directory;

import 'package:web/web.dart' as web;

/// The current tab can recover its text after a reload or OS discard. Closing
/// the tab discards it. Other tabs and the server never receive the draft.
class FirstQuestionDraft {
  FirstQuestionDraft(Directory? supportOverride);
  static const _key = 'cache.ask.first-question';

  Future<String?> read() async => web.window.sessionStorage.getItem(_key);

  void save(String text) => web.window.sessionStorage.setItem(_key, text);

  void clear(String expected) {
    if (web.window.sessionStorage.getItem(_key) == expected) web.window.sessionStorage.removeItem(_key);
  }
}
