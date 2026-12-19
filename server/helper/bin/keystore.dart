import 'dart:convert';
import 'dart:io';

import '../../../app/lib/settings/key_names.dart';
import '../../../packages/cache_search/lib/src/core_dispatch.dart';
import '../../../packages/cache_search/lib/src/errors.dart';
import '../../../packages/cache_search/lib/temporary_file.dart';
import 'line_protocol.dart';

/// The server's keystore: the web search key, the data-source keys, the video tokens and the app PIN, kept on the server so every
/// browser sees the same ones and a restart loses nothing. One JSON file (`CACHE_KEYSTORE`, `<data>/keystore.json`), outside the
/// `fs.*` roots, written atomically and owner-only (0600). It is not the sign-in keys of the Rust server (server/src/keys.rs).
///
/// Browser ops (through `/api/core`; names are 1-120 characters of letters, digits and `._:-`):
///   keys.names {} -> [name]            names only, never values
///   keys.set {name,value} -> null      value is a non-empty string (at most 64 KB)
///   keys.delete {name} -> bool
///   keys.get {name} -> string|null     raw, but only for names the phone UI shows or that are not secret: `*.user` (a video
///                                      sign-in name) and `app.pin` (a salted hash the page checks). Any other name: `forbidden`.
///
/// References: a browser that wants to hand a key to the engine uses [refOf] (`keystore://<name>`) instead of the value. [CoreHook]
/// swaps every string argument that is exactly a reference for the stored value before one of the key-carrying core ops ([keyOps]) runs, so the browser never holds
/// the key. `setWeb` is also remembered (provider, reference, online; never a raw key) and [replay]ed after the engine opens.
///
/// Inside the helper, other code (the sharing host's `set_secrets` and `take_secrets`) calls [get], [set], [delete] and [names]
/// directly; those are not limited by the browser read rule.
class KeyStore implements OpHandler, CoreHook {
  KeyStore(this.file, {this.log, this.trackGroupKeys = false, DateTime Function()? now}) : _now = now ?? DateTime.now {
    _load();
  }

  /// The keystore file.
  final File file;
  final void Function(String message)? log;
  final bool trackGroupKeys;
  final DateTime Function() _now;

  static const String refPrefix = 'keystore://';
  static const int _maxValue = 64 * 1024;
  static final RegExp _name = RegExp(r'^[A-Za-z0-9._:-]{1,120}$');

  final Map<String, String> _values = {};
  final Map<String, String> _groupPrivate = {};
  final Set<String> _importedHolds = {};
  final Map<String, String> _legacyGroupPrivate = {};
  // Older versions only rewrite the active keystore. Holds and the journal
  // outlive those writes in their own owner-only file.
  late final File _groupFile = File('${file.path}.group-keys');
  bool _groupFileReadable = true;
  final Map<String, int> _modified = {};
  Map<String, dynamic>? _web;

  /// The reference that stands for the key [name] in a core op's arguments.
  static String refOf(String name) => '$refPrefix$name';

  void _load() {
    final legacyPrivate = <String, String>{};
    try {
      final j = file.existsSync() ? jsonDecode(file.readAsStringSync()) as Map : const {};
      final keys = j['keys'];
      if (keys is Map) {
        for (final e in keys.entries) {
          if (e.key is String && e.value is String && _name.hasMatch(e.key as String)) _values[e.key as String] = e.value as String;
        }
      }
      final w = j['web'];
      if (w is Map) _web = w.cast<String, dynamic>();
      if (j['group_private'] is Map) {
        for (final e in (j['group_private'] as Map).entries) {
          if (e.key is String && e.value is String) legacyPrivate[e.key as String] = e.value as String;
        }
      }
      if (j['key_modified'] is Map) {
        for (final e in (j['key_modified'] as Map).entries) {
          if (e.key is String && e.value is int) _modified[e.key as String] = e.value as int;
        }
      }
    } catch (e) {
      log?.call('keystore: cannot read ${file.path} (${e.runtimeType})');
    }
    try {
      final migrated = _groupFile.existsSync();
      if (migrated) {
        final stored = jsonDecode(_groupFile.readAsStringSync()) as Map;
        _groupPrivate.addAll((stored['slots'] as Map).cast<String, String>());
        _importedHolds.addAll((stored['imported_holds'] as List? ?? const []).whereType<String>());
      }
      var changed = false;
      for (final entry in legacyPrivate.entries) {
        if (entry.key.startsWith('held.')) {
          if (!_importedHolds.add(entry.key)) continue;
          changed = true;
        } else if (migrated) {
          // The current journal owns the live key versions and pending writes.
          continue;
        }
        if (!_groupPrivate.containsKey(entry.key)) {
          _groupPrivate[entry.key] = entry.value;
          changed = true;
        }
      }
      if (changed) _saveGroupPrivate(_groupPrivate);
    } catch (e) {
      _groupFileReadable = false;
      _legacyGroupPrivate.addAll(legacyPrivate);
      log?.call('keystore: group key recovery unavailable (${e.runtimeType})');
    }
  }

  void _save({Map<String, String>? values, Map<String, int>? modified}) {
    final revisions = modified ?? _modified;
    _saveFile(file, {
      'v': 1, 'keys': values ?? _values, if (_web != null) 'web': _web,
      if (revisions.isNotEmpty) 'key_modified': revisions,
      // Keep a legacy hold on a recoverable migration failure.
      if (!_groupFileReadable && _legacyGroupPrivate.isNotEmpty) 'group_private': _legacyGroupPrivate,
    });
  }

  void _saveGroupPrivate(Map<String, String> slots) {
    _saveFile(_groupFile, {
      'v': 1, 'slots': slots,
      if (_importedHolds.isNotEmpty) 'imported_holds': _importedHolds.toList()..sort(),
    }, ownerOnly: true);
  }

  void _saveFile(File target, Map<String, Object?> contents, {bool ownerOnly = false}) {
    final dir = target.parent;
    TemporaryFile? writer;
    File? tmp;
    try {
      writer = TemporaryFile.acquireSync(target);
      tmp = writer.file;
      writer.recoverLegacy('.${target.uri.pathSegments.last}.', '.tmp', pidToken: true);
      dir.createSync(recursive: true);
      tmp.createSync();
      if (!Platform.isWindows) {
        try {
          final permission = Process.runSync('chmod', ['600', tmp.path]);
          if (ownerOnly && permission.exitCode != 0) {
            throw const CacheSearchException('io_error', 'Could not protect the group key store');
          }
        } catch (_) {
          if (ownerOnly) rethrow;
        }
      }
      tmp.writeAsStringSync(jsonEncode(contents), flush: true);
      tmp.renameSync(target.path);
    } catch (_) {
      try {
        if (tmp != null && tmp.existsSync()) tmp.deleteSync();
      } catch (_) {}
      throw const CacheSearchException('io_error', 'The keystore could not be saved');
    } finally { writer?.close(); }
  }

  static String _check(Object? name) {
    if (name is! String || !_name.hasMatch(name)) throw const CacheSearchException('bad_args', 'A key name is 1-120 letters, digits or . _ : -');
    return name;
  }

  /// The value of [name], or null.
  String? get(String name) => _values[name];

  int? modifiedAt(String name) => _modified[name];

  /// Group expiry and restore use these slots. Ordinary keys.*, references
  /// and names never resolve to the private recovery entries.
  void _requireGroupFile() {
    if (!_groupFileReadable) throw const CacheSearchException('io_error', 'Group key recovery is unavailable');
  }

  String? readGroupPrivate(String slot) {
    _requireGroupFile();
    return _groupPrivate[slot];
  }

  Iterable<String> groupPrivateSlots() {
    _requireGroupFile();
    return _groupPrivate.keys;
  }

  void writeGroupPrivate(String slot, String? value) {
    _requireGroupFile();
    if (_groupPrivate[slot] == value) return;
    final next = {..._groupPrivate};
    if (value == null) {
      next.remove(slot);
    } else {
      next[slot] = value;
    }
    _saveGroupPrivate(next);
    _groupPrivate
      ..clear()
      ..addAll(next);
  }

  void _saveChangedKey(String name, Map<String, String> values) {
    if (!trackGroupKeys || (name != 'search.kagi.key' && !name.startsWith('live.key.'))) {
      _save(values: values);
      return;
    }
    final now = _now().millisecondsSinceEpoch;
    final before = _modified[name] ?? 0;
    final at = now > before ? now : before + 1;
    _save(values: values, modified: {..._modified, name: at});
    _modified[name] = at;
  }

  /// Saves [value] under [name].
  void set(String name, String value) {
    _check(name);
    if (value.isEmpty || value.length > _maxValue) throw const CacheSearchException('bad_args', 'A key value is 1 to 65536 characters');
    if (_values[name] == value) return;
    // Memory changes only once the file is written: a failed save leaves both as they were.
    _saveChangedKey(name, {..._values, name: value});
    _values[name] = value;
  }

  /// Removes [name]; false when it was not there.
  bool delete(String name) {
    if (!_values.containsKey(name)) return false;
    _saveChangedKey(name, {..._values}..remove(name));
    _values.remove(name);
    return true;
  }

  /// All names, sorted.
  List<String> names() => _values.keys.toList()..sort();

  static bool _browserMayRead(String name) => name == 'app.pin' || name.endsWith('.user');

  @override
  bool handles(String op) => op.startsWith('keys.');

  @override
  Object? handle(String op, Map<String, dynamic> a) {
    switch (op) {
      case 'keys.names':
        return names();
      case 'keys.set':
        final v = a['value'];
        if (v is! String) throw const CacheSearchException('bad_args', 'keys.set needs a string "value"');
        set(_check(a['name']), v);
        return null;
      case 'keys.delete':
        return delete(_check(a['name']));
      case 'keys.expandUrl':
        // For the server's own `/api/fetch` (it refuses a tab's call to this op): an address with its references swapped.
        final u = a['url'];
        if (u is! String) throw const CacheSearchException('bad_args', 'keys.expandUrl needs a string "url"');
        return expandUrl(u);
      case 'keys.get':
        final n = _check(a['name']);
        if (!_browserMayRead(n)) throw const CacheSearchException('forbidden', 'That key is never handed out; use its reference');
        return get(n);
      default:
        throw CacheSearchException('bad_op', 'No such op: $op');
    }
  }

  /// [args] with every string that is a reference replaced by the stored value (maps and lists are walked; other values stay).
  Object? resolve(Object? v) {
    if (v is String) {
      if (!v.startsWith(refPrefix)) return v;
      final value = _values[v.substring(refPrefix.length)];
      if (value == null) throw const CacheSearchException('not_found', 'That key is not saved on the server');
      return value;
    }
    if (v is Map) return {for (final e in v.entries) e.key: resolve(e.value)};
    if (v is List) return [for (final e in v) resolve(e)];
    return v;
  }

  static final RegExp _urlRef = RegExp(r'keystore(?::|%3A)(?:/|%2F)(?:/|%2F)((?:[A-Za-z0-9._-]|:|%3A){1,120})', caseSensitive: false);

  /// [url] with every reference in it (`keystore://name`, or percent-encoded as an own-source address carries it) replaced by the
  /// stored key, percent-encoded as a query value. Used by the server's `/api/fetch` so a saved key is spliced in on the server.
  String expandUrl(String url) => url.replaceAllMapped(_urlRef, (m) {
        final name = m.group(1)!.replaceAll(RegExp('%3A', caseSensitive: false), ':');
        final value = _values[name];
        if (value == null) throw const CacheSearchException('not_found', 'That key is not saved on the server');
        return Uri.encodeComponent(value);
      });

  /// The core ops that carry a key or token. Only these get references swapped: an op that carries what the person or the model
  /// wrote (`convTool`, `convImport`, `search`, `notebook`, ...) is passed on exactly as it came, so nothing the model sees changes.
  static const Set<String> keyOps = {'setWeb', 'liveSetKey', 'liveFetch', 'liveFetchStart', 'liveGet', 'jobStart', 'jobSet'};

  @override
  Map<String, dynamic> before(String op, Map<String, dynamic> args) => keyOps.contains(op) ? (resolve(args) as Map).cast<String, dynamic>() : args;

  @override
  void after(String op, Map<String, dynamic> args) {
    if (op != 'setWeb') return;
    final key = args['key'];
    if (key != null && !(key is String && key.startsWith(refPrefix))) return; // a raw key (a check) is never kept
    final provider = args['provider'];
    _web = {'provider': provider is String ? provider : null, 'key': key, 'online': args['online'] == true};
    try {
      _save();
    } catch (e) {
      log?.call('keystore: $e');
    }
  }

  /// Gives the engine its web search settings again, as the browser last set them. Call once the engine is open.
  void replay(CoreDispatcher dispatcher) {
    final w = _web;
    if (w == null) return;
    try {
      dispatcher.handle('setWeb', (resolve(w) as Map).cast<String, dynamic>());
      log?.call('keystore: web search settings restored');
    } catch (e) {
      log?.call('keystore: could not restore web search settings (${e.runtimeType})');
    }
  }

  /// Make a received or restored group key available to the headless core
  /// immediately, using the source definitions already registered there.
  void applyGroupKey(String name, CoreDispatcher dispatcher) {
    final value = get(encodeKeyName(name));
    try {
      if (name == 'search.kagi.key') {
        final web = _web;
        if (web == null || web['key'] != refOf(name)) return;
        dispatcher.handle('setWeb', {...web, 'provider': value == null ? null : web['provider'], 'key': value});
        return;
      }
      final result = dispatcher.handle('liveSources', const {}) as Map;
      for (final source in (result['sources'] as List? ?? const []).whereType<Map>()) {
        final key = source['api_key'];
        if (key is Map && 'live.key.${key['alias']}' == name) {
          dispatcher.handle('liveSetKey', {'source': source['id'], 'key': value});
        }
      }
    } catch (_) {
      log?.call('Could not apply API key $name');
    }
  }
}
