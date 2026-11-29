import 'package:web/web.dart' as web;
import 'tccc_browser_base.dart';

TcccBrowserRecords createBrowserRecords() => _LocalRecords();

/// setItem atomically replaces one complete versioned record. Quota/privacy-mode errors propagate to the UI; no server fallback.
class _LocalRecords implements TcccBrowserRecords {
  static const _prefix = 'cache.tccc.v1.';
  @override
  Future<List<String>> ids() async {
    final storage = web.window.localStorage;
    return [
      for (var i = 0; i < storage.length; i++)
        if (storage.key(i)?.startsWith(_prefix) == true)
          storage.key(i)!.substring(_prefix.length),
    ];
  }

  @override
  Future<String?> read(String id) async =>
      web.window.localStorage.getItem('$_prefix$id');
  @override
  Future<void> write(String id, String text) async =>
      web.window.localStorage.setItem('$_prefix$id', text);
  @override
  Future<void> delete(String id) async =>
      web.window.localStorage.removeItem('$_prefix$id');
}
