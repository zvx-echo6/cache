import 'package:flutter/material.dart';

import '../brand.dart';

/// The big pieces of the app. Each has a screen of its own; the bottom bar pins up to [kMaxPinned] of them.
/// (Games joins this list when its screens exist.)
enum ModuleId {
  ask('Ask', Icons.chat_bubble_outline, Icons.chat_bubble, BrandTile.ask),
  library('Library', Icons.menu_book_outlined, Icons.menu_book, BrandTile.library),
  maps('Maps', Icons.map_outlined, Icons.map, BrandTile.maps),
  videos('Videos', Icons.play_circle_outline, Icons.play_circle, BrandTile.videos),
  weather('Weather', Icons.cloud_outlined, Icons.cloud, BrandTile.weather),
  groups('Groups', Icons.group_outlined, Icons.group, null),
  discover('Discover', Icons.collections_bookmark_outlined, Icons.collections_bookmark, null),
  notebooks('Notebooks', Icons.book_outlined, Icons.book, BrandTile.journal),
  firstAid('First aid', Icons.medical_services_outlined, Icons.medical_services, null),
  settings('Settings', Icons.settings_outlined, Icons.settings, BrandTile.settings);

  const ModuleId(this.label, this.icon, this.selectedIcon, this.tile);

  final String label;

  /// The simple line icon used in the bottom bar (recoloured by the theme).
  final IconData icon;
  final IconData selectedIcon;

  /// The painted tile used on Home shortcuts; null (Discover has no painted art) shows the module's icon in a plain tile.
  final BrandTile? tile;

  static ModuleId? byName(String? n) {
    for (final m in ModuleId.values) {
      if (m.name == n) return m;
    }
    return null;
  }
}

/// The most modules the bottom bar holds between Home and Modules.
const int kMaxPinned = 3;

/// The modules that have a switch in Settings > More modules. Every other module is core and always on.
/// Groups has its own screen (its tile in Modules, and the free bar spot when it is turned on): what the Groups section of Sharing and
/// sync held.
enum OptionalModule {
  ask('Ask', 'Ask questions and get answers from the model on this device.', 'Needs a model download', ModuleId.ask),
  groups('Groups', 'Share where you are with people you choose, and keep shared places.', 'Small. Sets up sharing on this device', ModuleId.groups),
  videos('Videos', 'Watch and download videos from PeerTube.', 'Small. Videos you download take space', ModuleId.videos);

  const OptionalModule(this.label, this.blurb, this.sizeLine, this.module);

  final String label;
  final String blurb;
  final String sizeLine;

  /// The module's own screen (tile and bar button), null when it has none.
  final ModuleId? module;

  static OptionalModule? byName(String? n) {
    for (final m in OptionalModule.values) {
      if (m.name == n) return m;
    }
    return null;
  }

  /// The switch that governs [m]; null for a core module.
  static OptionalModule? of(ModuleId m) {
    for (final o in OptionalModule.values) {
      if (o.module == m) return o;
    }
    return null;
  }
}

/// What the More modules page says under its switches.
const String kCoreModulesNote = 'Maps, First aid, Library, Notebooks, Weather, Search, and Sharing and sync are always on.';

/// The optional modules an existing install keeps on after the update: the ones whose data is present or in use today.
Set<OptionalModule> modulesInUse({required bool modelOnDevice, required bool anyGroup, required bool videosInUse}) => {
      if (modelOnDevice) OptionalModule.ask,
      if (anyGroup) OptionalModule.groups,
      if (videosInUse) OptionalModule.videos,
    };
