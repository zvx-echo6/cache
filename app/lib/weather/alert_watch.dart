import 'dart:convert';
import 'dart:io';

import '../app_fs.dart';
import '../files.dart';
import 'alert_policy.dart';

export 'alert_policy.dart';

/// What a [ToldStore] holds: the addresses told about and what is remembered of each alert. [known] is false when the list
/// is there but cannot be read and no earlier copy of it is left: then nothing is known of what was told, and the list is
/// empty (the alert check then tells what is in force once more, and logs it: repeating an alert is better than missing one).
typedef ToldList = ({Set<String> addresses, List<ToldAlert> alerts, bool known});

/// What has been told about, kept in a small file so restarts and background runs never repeat a pop-up: the addresses of the
/// items told about (the file's strings, as before) and what is remembered of each alert ([ToldAlert], the file's objects).
/// A second copy is kept beside it (`<file>.bak`), and the store remembers the last list it read or wrote: a file that cannot
/// be read falls back to those, and only when none is left is it an empty list (see [ToldList]).
class ToldStore {
  ToldStore(File file) : _where = (() async => file), _fs = null, _path = '';

  /// For when the folder is only known later (the app reads its support folder at start).
  ToldStore.lazy(Future<File> Function() where) : _where = where, _fs = null, _path = '';

  /// A browser: the file is `alerts_told.json` in the support folder on Cache Server, reached through [AppFs] (so the server's own
  /// timer and every tab share one memory of what was told).
  ToldStore.appFs(AppFs fs, [this._path = 'alerts_told.json']) : _where = null, _fs = fs;

  final Future<File> Function()? _where;
  final AppFs? _fs;
  final String _path;

  /// The most kept; older ones drop off (an alert that old has long ended).
  static const int keep = 500;

  /// The last list read from the file or written to it by this store.
  List<Object?>? _last;

  /// The list in [f]; null when it cannot be read as one.
  static Future<List<Object?>?> _listIn(File f) async {
    try {
      final j = jsonDecode(await f.readAsString());
      return j is List ? j : null;
    } catch (_) {
      return null;
    }
  }

  /// The list, and whether it is known: from the file; when that cannot be read, from the copy beside it, then from what this
  /// store last had. No file at all is a list that is known to be empty (nothing was told yet).
  Future<({List<Object?> list, bool known})> _all() async {
    final main = await _readAt('');
    final list = main.list;
    if (list != null) {
      _last = list;
      return (list: list, known: true);
    }
    final copy = (await _readAt('.bak')).list;
    if (copy != null) {
      _last = copy;
      return (list: copy, known: true);
    }
    final last = _last;
    if (last != null) return (list: last, known: true);
    return (list: const <Object?>[], known: !main.there);
  }

  /// The store's file ([suffix] '' ) or the copy beside it ('.bak'): whether it is there, and its list (null when it cannot be
  /// read as one). A file that cannot be reached at all counts as there and unreadable. A browser's is read through [AppFs].
  Future<({bool there, List<Object?>? list})> _readAt(String suffix) async {
    final fs = _fs;
    if (fs != null) {
      try {
        final text = await fs.readString(AppRoot.support, '$_path$suffix');
        if (text == null) return (there: false, list: null);
        final j = jsonDecode(text);
        return (there: true, list: j is List ? j : null);
      } catch (_) {
        return (there: true, list: null);
      }
    }
    final File file;
    try {
      file = File('${(await _where!()).path}$suffix');
    } catch (_) {
      return (there: true, list: null);
    }
    var there = true;
    try {
      there = await file.exists();
    } catch (_) {}
    return (there: there, list: there ? await _listIn(file) : null);
  }

  /// Everything told about, read once.
  Future<ToldList> load() async {
    final all = await _all();
    return (
      addresses: {for (final a in all.list) if (a is String) a},
      alerts: [for (final a in all.list) ?ToldAlert.fromJson(a)],
      known: all.known,
    );
  }

  /// The addresses told about.
  Future<Set<String>> read() async => (await load()).addresses;

  /// What is remembered of the alerts told about.
  Future<List<ToldAlert>> readAlerts() async => (await load()).alerts;

  /// Adds to the list. Each file is written whole under a name of its own and renamed into place, so a reader never sees half
  /// a list and two writers (the app and a background run) never share a temporary file. When it cannot be saved, this store
  /// still remembers it for as long as it lives.
  Future<void> add(Iterable<String> addresses, {Iterable<ToldAlert> alerts = const []}) async {
    final list = [...(await _all()).list, ...addresses, for (final a in alerts) a.toJson()];
    final kept = list.length > keep ? list.sublist(list.length - keep) : list;
    _last = kept;
    final text = jsonEncode(kept);
    try {
      final fs = _fs;
      if (fs != null) {
        await fs.writeStringAtomic(AppRoot.support, _path, text);
        await fs.writeStringAtomic(AppRoot.support, '$_path.bak', text);
        return;
      }
      final file = await _where!();
      await file.parent.create(recursive: true);
      await writeStringAtomic(file, text);
      await writeStringAtomic(File('${file.path}.bak'), text);
    } catch (_) {}
  }
}
