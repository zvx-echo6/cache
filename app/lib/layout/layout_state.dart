import 'dart:convert';
import 'dart:io';

import 'package:cache_search/cache_search.dart' show MapPlace;
import 'package:flutter/foundation.dart';

import '../app_fs.dart';
import '../notebook/recovery_preferences.dart';
import 'modules.dart';

/// The blocks Home can show.
enum HomeBlock {
  setup('Set up Cache', 'Goes away by itself once everything is set up'),
  ask('Search box', null),
  weather('Weather and alerts', 'Needs a connection to stay current'),
  shortcuts('Shortcuts', null);

  const HomeBlock(this.label, this.note);

  final String label;

  /// A line under the name in Edit Home.
  final String? note;

  static HomeBlock? byName(String? n) {
    for (final b in HomeBlock.values) {
      if (b.name == n) return b;
    }
    return null;
  }
}

enum ShortcutKind { module, place, page, chat, notebook }

/// One card in Home's Shortcuts: a way straight to a module, a saved place, a Library page, a chat or a notebook (a log's card
/// opens its quick add over Home).
class Shortcut {
  const Shortcut({required this.kind, required this.title, this.subtitle = '', required this.data});

  factory Shortcut.module(ModuleId m) => Shortcut(kind: ShortcutKind.module, title: m.label, data: {'module': m.name});

  factory Shortcut.place(MapPlace p) => Shortcut(
        kind: ShortcutKind.place,
        title: p.name,
        subtitle: p.kind.isEmpty ? 'Place' : p.kind,
        data: {
          'id': p.id,
          'type': p.type,
          'kind': p.kind,
          'address': p.address,
          'lat': p.lat,
          'lon': p.lon,
          'matched': p.matched,
          'formats': p.formats,
        },
      );

  /// A page of a ZIM, by its `zim:<uuid>/<path>` address.
  factory Shortcut.page({required String address, required String title, String library = ''}) =>
      Shortcut(kind: ShortcutKind.page, title: title, subtitle: library.isEmpty ? 'Library page' : library, data: {'address': address});

  factory Shortcut.chat({required int id, required String title}) =>
      Shortcut(kind: ShortcutKind.chat, title: title, subtitle: 'Chat', data: {'id': id});

  /// A notebook; [log] makes it `Log: <name>`, which opens the log's quick add.
  factory Shortcut.notebook({required String id, required String name, bool log = false}) => Shortcut(
        kind: ShortcutKind.notebook,
        title: log ? 'Log: $name' : name,
        subtitle: log ? 'Quick add' : 'Notebook',
        data: {'id': id, 'log': log},
      );

  factory Shortcut.journalEntry({required String id, required String name}) => Shortcut(
        kind: ShortcutKind.notebook,
        title: 'New entry in $name',
        subtitle: 'Journal',
        data: {'id': id, 'newEntry': true},
      );

  final ShortcutKind kind;
  final String title;
  final String subtitle;
  final Map<String, dynamic> data;

  /// What makes two shortcuts the same thing.
  String get key => switch (kind) {
        ShortcutKind.module => 'module:${data['module']}',
        ShortcutKind.place => 'place:${data['id']}',
        ShortcutKind.page => 'page:${data['address']}',
        ShortcutKind.chat => 'chat:${data['id']}',
        ShortcutKind.notebook => data['newEntry'] == true ? 'journal-entry:${data['id']}' : 'notebook:${data['id']}',
      };

  ModuleId? get module => kind == ShortcutKind.module ? ModuleId.byName(data['module'] as String?) : null;
  String? get address => kind == ShortcutKind.page ? data['address'] as String? : null;
  int? get chatId => kind == ShortcutKind.chat ? (data['id'] as num?)?.toInt() : null;
  String? get notebookId => kind == ShortcutKind.notebook && data['id'] is String ? data['id'] as String : null;

  MapPlace? get place {
    if (kind != ShortcutKind.place) return null;
    final lat = (data['lat'] as num?)?.toDouble();
    final lon = (data['lon'] as num?)?.toDouble();
    if (lat == null || lon == null) return null;
    return MapPlace(
      id: (data['id'] ?? '') as String,
      type: (data['type'] ?? 'place') as String,
      name: title,
      kind: (data['kind'] ?? '') as String,
      address: (data['address'] ?? '') as String,
      lat: lat,
      lon: lon,
      matched: (data['matched'] ?? '') as String,
      formats: {for (final e in ((data['formats'] as Map?) ?? const {}).entries) '${e.key}': '${e.value}'},
    );
  }

  Map<String, dynamic> toJson() => {'kind': kind.name, 'title': title, 'subtitle': subtitle, 'data': data};

  static Shortcut? fromJson(Object? j) {
    if (j is! Map) return null;
    ShortcutKind? kind;
    for (final k in ShortcutKind.values) {
      if (k.name == j['kind']) kind = k;
    }
    final data = j['data'];
    if (kind == null || data is! Map) return null;
    final s = Shortcut(
      kind: kind,
      title: '${j['title'] ?? ''}',
      subtitle: '${j['subtitle'] ?? ''}',
      data: Map<String, dynamic>.from(data),
    );
    // A module that no longer exists, or a shortcut with no target, is dropped.
    if (kind == ShortcutKind.module && s.module == null) return null;
    if (kind == ShortcutKind.place && s.place == null) return null;
    if (kind == ShortcutKind.page && s.address == null) return null;
    if (kind == ShortcutKind.chat && s.chatId == null) return null;
    if (kind == ShortcutKind.notebook && s.notebookId == null) return null;
    return s;
  }
}

/// Membership and request IDs present before an invite temporarily enabled Groups.
class InviteGroupsActivation {
  const InviteGroupsActivation(this.groupsBefore, this.requestsBefore);

  final Set<String> groupsBefore;
  final Set<String> requestsBefore;

  factory InviteGroupsActivation.fromJson(Map<String, dynamic> json) => InviteGroupsActivation(
    (json['groupsBefore'] as List).cast<String>().toSet(),
    (json['requestsBefore'] as List).cast<String>().toSet(),
  );

  Map<String, Object?> toJson() => {'groupsBefore': groupsBefore.toList(), 'requestsBefore': requestsBefore.toList()};
}

/// How the app is laid out, and what the person changed: which modules sit in the bottom bar, which blocks Home shows and in
/// what order, and the Shortcuts. Saved on the phone (layout.json beside the app's settings) and read back at start.
class LayoutState extends ChangeNotifier {
  LayoutState({this.settingsDirOverride});

  /// Test hook.
  final Directory? settingsDirOverride;

  static const List<ModuleId> defaultPinned = [ModuleId.ask, ModuleId.maps, ModuleId.library];
  static const List<HomeBlock> defaultBlocks = [HomeBlock.setup, HomeBlock.ask, HomeBlock.weather, HomeBlock.shortcuts];

  List<ModuleId> _pinned = List.of(defaultPinned);

  /// The optional modules that are on; null until the first start after this was added (then [seedModules] decides).
  Set<OptionalModule>? _modulesOn;
  List<HomeBlock> _order = List.of(defaultBlocks);
  final Set<HomeBlock> _off = {};
  final List<Shortcut> _shortcuts = [];
  AppFs? _fs;
  bool? _groupsReadFailed;
  InviteGroupsActivation? _inviteGroupsActivation;
  bool _inviteActivationLoaded = false;

  InviteGroupsActivation? get inviteGroupsActivation => _inviteGroupsActivation;

  /// Only an established On or a readable legacy layout may preserve the engine's previous setting.
  bool? get groupsOffAtStart => !ready || !optionalOn(OptionalModule.groups) ? true : null;

  /// The modules in the bar between Home and Modules, in bar order (at most [kMaxPinned]).
  List<ModuleId> get pinned => [for (final m in _pinned) if (moduleOn(m)) m];
  bool isPinned(ModuleId m) => _pinned.contains(m) && moduleOn(m);
  bool get barFull => pinned.length >= kMaxPinned;

  // ---- optional modules (Settings > More modules) --------------------------------------------------------

  /// Whether the first-start decision for the optional modules has been made.
  /// layout.json has been read (switches can be seeded).
  bool get ready => _groupsReadFailed == false;

  bool get modulesSeeded => _modulesOn != null;

  /// Whether [m] is on. Core modules always are; before the first decision every module counts as on, so nothing flickers away.
  bool moduleOn(ModuleId m) {
    final o = OptionalModule.of(m);
    return o == null || optionalOn(o);
  }

  bool optionalOn(OptionalModule o) => _modulesOn == null || _modulesOn!.contains(o);

  /// The modules that are on, in the Modules list's order.
  List<ModuleId> get activeModules => [for (final m in ModuleId.values) if (moduleOn(m)) m];

  /// How many of the optional modules are on (the "3 more, N on" line).
  int get optionalOnCount => [for (final o in OptionalModule.values) if (optionalOn(o)) o].length;

  /// The first start with switches: [on] are the optional modules whose data is present or in use today (an existing install keeps
  /// them); empty on a fresh install. Does nothing once decided.
  void seedModules(Set<OptionalModule> on) {
    if (_modulesOn != null || _groupsReadFailed == true) return;
    _modulesOn = Set.of(on);
    _pinned.removeWhere((m) => !moduleOn(m));
    _save();
  }

  /// Turns [o] on or off. Turning on puts its module in the free bar spot when there is one; otherwise it is only in the Modules
  /// list. Turning off hides it and takes it off the bar (its data stays).
  void setOptionalOn(OptionalModule o, bool on) {
    if (_changeOptionalOn(o, on)) {
      if (o == OptionalModule.groups && _inviteGroupsActivation != null) {
        try {
          _fs!.writeStringAtomicSync(AppRoot.support, _inviteActivationFile, 'null');
          _inviteGroupsActivation = null;
        } catch (_) {
          // Keep the durable marker so the controller can reconcile it again.
        }
      }
      _save();
    }
  }

  bool _changeOptionalOn(OptionalModule o, bool on) {
    final set = _modulesOn ??= OptionalModule.values.where(optionalOn).toSet();
    if (on ? !set.add(o) : !set.remove(o)) return false;
    final m = o.module;
    if (m != null) {
      if (!on) {
        _pinned.remove(m);
      } else if (!_pinned.contains(m) && _pinned.length < kMaxPinned) {
        _pinned.add(m);
      }
    }
    return true;
  }

  /// Joining requires a durable switch before the membership request is sent.
  Future<void> persistOptionalOn(OptionalModule module, bool on, {bool finishInviteActivation = false}) async {
    if (!ready || !modulesSeeded) throw StateError('Module settings are not ready');
    final savedModules = Set<OptionalModule>.of(_modulesOn!);
    final savedPinned = List<ModuleId>.of(_pinned);
    final changed = _changeOptionalOn(module, on);
    if (changed) {
      try {
        await _fs!.writeStringAtomic(AppRoot.support, _name, jsonEncode(_layoutJson()));
      } catch (_) {
        _modulesOn = savedModules;
        _pinned = savedPinned;
        rethrow;
      }
      notifyListeners();
    }
    if (finishInviteActivation && _inviteGroupsActivation != null) {
      await _writeInviteActivation(null);
    }
  }

  Future<void> persistInviteGroupsActivation(InviteGroupsActivation activation) async {
    if (!ready || !modulesSeeded) throw StateError('Module settings are not ready');
    await _writeInviteActivation(activation);
  }

  Future<void> _writeInviteActivation(InviteGroupsActivation? activation) async {
    await _fs!.writeStringAtomic(AppRoot.support, _inviteActivationFile, jsonEncode(activation?.toJson()));
    _inviteGroupsActivation = activation;
  }

  /// Every Home block, in the order Home shows them.
  List<HomeBlock> get blockOrder => List.unmodifiable(_order);
  bool isOn(HomeBlock b) => !_off.contains(b);

  /// The blocks Home shows now.
  List<HomeBlock> get visibleBlocks => [for (final b in _order) if (isOn(b)) b];
  List<Shortcut> get shortcuts => List.unmodifiable(_shortcuts);

  Future<void> init() async {
    final fs = createAppFs(supportOverride: settingsDirOverride);
    await fs.mkdir(AppRoot.support, '');
    _fs = fs;
    await _read();
    notifyListeners();
  }

  /// Reads layout.json again (a change from a linked device was applied to the file on the server) and tells listeners, without
  /// saving: the change came from the file.
  Future<void> reload() async {
    if (_fs == null) {
      try {
        await init();
      } catch (_) {
        // The support directory is still unavailable.
      }
      return;
    }
    await _read();
    notifyListeners();
  }

  static const String _name = 'layout.json';
  static const String _inviteActivationFile = 'invite-groups-activation.json';

  Future<void> _read() async {
    try {
      final text = await readSettingsString(_fs!, _name);
      final j = text == null ? <String, dynamic>{} : jsonDecode(text) as Map<String, dynamic>;
      final legacyActivation = j['inviteGroupsActivation'];
      if (!_inviteActivationLoaded) {
        // This file is device-local, outside the backup and settings-sync allow-lists.
        final stored = await _fs!.readString(AppRoot.support, _inviteActivationFile);
        final value = stored == null ? legacyActivation : jsonDecode(stored);
        if (value is Map<String, dynamic>) {
          final activation = InviteGroupsActivation.fromJson(value);
          if (stored == null) {
            await _writeInviteActivation(activation);
          } else {
            _inviteGroupsActivation = activation;
          }
        }
      }
      if (text == null) {
        _inviteActivationLoaded = true;
        _groupsReadFailed = false;
        return;
      }
      final pinned = <ModuleId>[];
      for (final n in (j['pinned'] as List? ?? const [])) {
        final m = ModuleId.byName(n as String?);
        if (m != null && !pinned.contains(m) && pinned.length < kMaxPinned) pinned.add(m);
      }
      final order = <HomeBlock>[];
      for (final n in (j['blocks'] as List? ?? const [])) {
        final b = HomeBlock.byName(n as String?);
        if (b != null && !order.contains(b)) order.add(b);
      }
      // A block added since the file was written takes its default place (Set up Cache goes first).
      for (final b in defaultBlocks) {
        if (!order.contains(b)) b == HomeBlock.setup ? order.insert(0, b) : order.add(b);
      }
      // A file with no list keeps what this device decided (a linked device that has no switches does not undo them).
      final modules = j.containsKey('modulesOn')
          ? {for (final n in (j['modulesOn'] as List? ?? const [])) ?OptionalModule.byName(n as String?)}
          : _modulesOn;
      final off = {for (final n in (j['off'] as List? ?? const [])) ?HomeBlock.byName(n as String?)};
      final shortcuts = <Shortcut>[];
      for (final s in (j['shortcuts'] as List? ?? const [])) {
        final sc = Shortcut.fromJson(s);
        if (sc != null && !shortcuts.any((x) => x.key == sc.key)) shortcuts.add(sc);
      }
      // The card could be hidden before it was a block: hidden is the block switched off.
      if (j['setupHidden'] == true) off.add(HomeBlock.setup);
      _pinned = pinned;
      _modulesOn = modules;
      _order = order;
      _off
        ..clear()
        ..addAll(off);
      _shortcuts
        ..clear()
        ..addAll(shortcuts);
      if (!_inviteActivationLoaded && j.containsKey('inviteGroupsActivation')) {
        await _fs!.writeStringAtomic(AppRoot.support, _name, jsonEncode(_layoutJson()));
      }
      _inviteActivationLoaded = true;
      _groupsReadFailed = false;
    } catch (_) {
      // A damaged or inaccessible layout might be the only saved record of Groups being off.
      _groupsReadFailed = true;
    }
  }

  void _save() {
    notifyListeners();
    try {
      if (ready) _writeLayout();
    } catch (_) {}
  }

  Map<String, dynamic> _layoutJson() => {
        'pinned': [for (final m in _pinned) m.name],
        if (_modulesOn != null) 'modulesOn': [for (final o in _modulesOn!) o.name],
        'blocks': [for (final b in _order) b.name],
        'off': [for (final b in _off) b.name],
        'shortcuts': [for (final s in _shortcuts) s.toJson()],
      };

  void _writeLayout() {
    final fs = _fs ?? (throw StateError('Layout has not been opened'));
    fs.writeStringAtomicSync(AppRoot.support, _name, jsonEncode(_layoutJson()));
  }

  // ---- settings from a linked device ---------------------------------------------------------------------

  /// The bar, Home's blocks and the Shortcuts as JSON, the way a linked device takes them (Settings > Sharing and sync).
  List<String> get pinnedNames => [for (final m in _pinned) m.name];
  Map<String, Object?> get blocksJson => {'order': [for (final b in _order) b.name], 'off': [for (final b in _off) b.name]..sort()};
  List<Map<String, dynamic>> get shortcutsJson => [for (final s in _shortcuts) s.toJson()];

  Map<String, dynamic>? recoveryShortcuts(String notebookId) {
    if (_groupsReadFailed != false) {
      return {'notebook_id': notebookId, 'capture_shortcuts': true};
    }
    return captureNotebookShortcuts({'shortcuts': shortcutsJson}, notebookId);
  }

  Map<String, dynamic> capturePendingRecoveryShortcuts(String notebookId) {
    if (_groupsReadFailed != false) throw StateError('Home shortcuts could not be read');
    return recoveryShortcuts(notebookId) ?? {'notebook_id': notebookId, 'shortcuts': []};
  }

  void applyRecoveryShortcuts(Map payload, {required bool restore}) {
    if (_groupsReadFailed != false) throw StateError('Home shortcuts could not be read');
    final json = <String, dynamic>{'shortcuts': shortcutsJson};
    if (applyNotebookShortcuts(json, payload, restore)) {
      _shortcuts
        ..clear()
        ..addAll([for (final row in json['shortcuts'] as List) ?Shortcut.fromJson(row)]);
    }
    final fs = _fs;
    if (fs is RecoveryPreferenceWriter) {
      (fs as RecoveryPreferenceWriter).writeRecoveryEffect(_name, _layoutJson(),
        (current) => applyNotebookShortcuts(current, payload, restore));
    } else {
      _writeLayout();
    }
    notifyListeners();
  }

  /// The bar as a linked device has it; modules this version does not know are left out.
  void applyPinned(Object? names) {
    final next = <ModuleId>[];
    for (final n in (names is List ? names : const [])) {
      final m = ModuleId.byName(n is String ? n : null);
      if (m != null && !next.contains(m) && next.length < kMaxPinned) next.add(m);
    }
    _pinned = next;
    _save();
  }

  /// Home's blocks, their order and which are off, as a linked device has them; a block this version has and the other does
  /// not keeps its default place.
  void applyBlocks(Object? j) {
    final m = j is Map ? j : const {};
    final order = <HomeBlock>[];
    for (final n in (m['order'] as List? ?? const [])) {
      final b = HomeBlock.byName(n is String ? n : null);
      if (b != null && !order.contains(b)) order.add(b);
    }
    for (final b in defaultBlocks) {
      if (!order.contains(b)) b == HomeBlock.setup ? order.insert(0, b) : order.add(b);
    }
    _order = order;
    _off
      ..clear()
      ..addAll([for (final n in (m['off'] as List? ?? const [])) ?HomeBlock.byName(n is String ? n : null)]);
    _save();
  }

  /// The Shortcuts as a linked device has them.
  void applyShortcuts(Object? list) {
    _shortcuts.clear();
    for (final s in (list is List ? list : const [])) {
      final sc = Shortcut.fromJson(s);
      if (sc != null && !_shortcuts.any((x) => x.key == sc.key)) _shortcuts.add(sc);
    }
    _save();
  }

  // ---- the bottom bar ----------------------------------------------------------------------------------------

  /// Pins [m] at the end of the bar. False when the bar is full (nothing changes) or [m] is already pinned.
  bool pin(ModuleId m) {
    if (isPinned(m) || barFull) return false;
    _pinned.add(m);
    _save();
    return true;
  }

  void unpin(ModuleId m) {
    if (_pinned.remove(m)) _save();
  }

  /// Puts [m] in the place of the pinned module [old].
  void replace(ModuleId old, ModuleId m) {
    final i = _pinned.indexOf(old);
    if (i < 0 || isPinned(m)) return;
    _pinned[i] = m;
    _save();
  }

  // ---- Home --------------------------------------------------------------------------------------------------

  void setBlockOn(HomeBlock b, bool on) {
    if (on ? !_off.remove(b) : !_off.add(b)) return;
    _save();
  }

  /// Moves the block at [from] to place [to] (the index it ends up at, as ReorderableListView.onReorderItem reports it).
  void moveBlock(int from, int to) {
    if (from < 0 || from >= _order.length) return;
    to = to.clamp(0, _order.length - 1);
    if (to == from) return;
    _order.insert(to, _order.removeAt(from));
    _save();
  }

  /// Blocks back to the default order, all on. Shortcuts are the person's own and stay.
  void resetBlocks() {
    _order = List.of(defaultBlocks);
    _off.clear();
    _save();
  }

  // ---- Shortcuts ---------------------------------------------------------------------------------------------

  bool hasShortcut(Shortcut s) => _shortcuts.any((x) => x.key == s.key);

  /// Adds [s] to the end. False when it is already there.
  bool addShortcut(Shortcut s) {
    if (hasShortcut(s)) return false;
    _shortcuts.add(s);
    _save();
    return true;
  }

  void removeShortcut(Shortcut s) {
    final n = _shortcuts.length;
    _shortcuts.removeWhere((x) => x.key == s.key);
    if (_shortcuts.length != n) _save();
  }

  /// Moves a shortcut one place earlier (-1) or later (+1).
  void nudgeShortcut(Shortcut s, int by) {
    final i = _shortcuts.indexWhere((x) => x.key == s.key);
    final j = i + by;
    if (i < 0 || j < 0 || j >= _shortcuts.length) return;
    _shortcuts.insert(j, _shortcuts.removeAt(i));
    _save();
  }
}
