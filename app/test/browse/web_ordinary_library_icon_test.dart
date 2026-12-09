import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cache/app_fs.dart';
import 'package:cache/browse/browse_screen.dart';
import 'package:cache/browse/browse_state.dart';
import 'package:cache/browse/web/device_api.dart';
import 'package:cache/browse/web/device_library.dart';
import 'package:cache/library/catalog_page.dart';
import 'package:cache/library/library_pages.dart';
import 'package:cache/library/library_prefs.dart';
import 'package:cache/library/shelf_source.dart';
import 'package:cache/sources/libraries_state.dart';
import 'package:cache/sources/sources_state.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'web_fakes.dart';

const _folder = 'imported-field';
const _title = 'Field reference';
const _iconPath = 'libraries/$_folder/icon.png';
const _catalogKey = ValueKey('catalog-library/field-library');
const _detailKey = ValueKey('ordinary-library-detail');

Uint8List _picture(int red, int green) {
  final picture = img.Image(width: 8, height: 8);
  img.fill(picture, color: img.ColorRgb8(red, green, 0));
  return img.encodePng(picture);
}

/// A host keeps the same library size and icon metadata across replacements.
/// The two tabs share these files, but have independent DeviceLibrary caches.
class _HostFiles extends MemoryAppFs {
  Uint8List? icon;
  int iconStats = 0;
  int iconReads = 0;

  _HostFiles([this.icon]) {
    files['docs:libraries/$_folder/cache-library.json'] = jsonEncode({
      'format': 1, 'library_id': 'field-library', 'title': _title, 'version': '1',
    });
  }

  @override
  Future<AppFsEntry?> stat(AppRoot root, String path) async {
    if (root != AppRoot.docs || path != _iconPath) return null;
    iconStats++;
    if (icon == null) return null;
    return AppFsEntry(name: 'icon.png', isDir: false, size: 100,
      mtime: DateTime.fromMillisecondsSinceEpoch(1));
  }

  @override
  Future<Uint8List?> readBytes(AppRoot root, String path) async {
    if (root != AppRoot.docs || path != _iconPath) return null;
    iconReads++;
    return icon;
  }
}

class _HostApi extends FakeDeviceApi implements DeviceIconApi {
  _HostApi(this.fs) {
    itemList = [item(_folder, kind: 'library')];
  }

  final _HostFiles fs;

  @override
  Future<void> setItemIcon(String id, List<int> png) async {
    expect(id, 'library-$_folder');
    fs.icon = Uint8List.fromList(png);
  }
}

// Catalog only needs this source's change notifications: the ordinary library
// is not a bookshelf and cannot accidentally take the books or ZIM row path.
class _NoShelves extends ChangeNotifier implements ShelfSource {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError('${invocation.memberName}');
}

class _Tab {
  _Tab(this.fs) {
    device = DeviceLibrary(api: _HostApi(fs), fs: fs, leaveWarning: (_) {});
    libraries = LibrariesState(sources: sources, device: device, appFs: fs);
    browse = BrowseState(sources: sources, libraries: libraries, device: device);
    deps = LibraryDeps(
      browse: browse, shelves: shelves, files: files, looks: looks,
      zims: (_) => const SizedBox.shrink(), addToLibrary: (_) {}, openGuide: (_) async {},
      openOwnLibrary: (context, library) => Navigator.of(context).push<void>(
        MaterialPageRoute(builder: (_) => detail(library)),
      ),
      holdsBooks: (_) => false, booksIn: (_) => 0,
    );
  }

  final _HostFiles fs;
  final sources = SourcesState();
  final shelves = _NoShelves();
  final files = BookFilesUnavailable();
  final looks = ShelfLookPrefs();
  late final DeviceLibrary device;
  late final LibrariesState libraries;
  late final BrowseState browse;
  late final LibraryDeps deps;

  Future<void> load() async {
    final ready = Completer<void>();
    void loaded() {
      if (!ready.isCompleted && libraries.libraries.isNotEmpty) ready.complete();
    }
    libraries.addListener(loaded);
    try {
      await device.refresh();
      await ready.future;
      expect(libraries.libraries.single.folderName, _folder);
    } finally {
      libraries.removeListener(loaded);
    }
  }

  Widget detail([LibraryItem? library]) => LibraryItemScreen(
    key: _detailKey, libraries: libraries, item: library ?? libraries.libraries.single,
    menu: (_) async {},
  );

  Widget both() => Row(children: [
    Expanded(child: CatalogPage(deps: deps)),
    Expanded(child: detail()),
  ]);

  void dispose() {
    browse.dispose();
    libraries.dispose();
    device.dispose();
    sources.dispose();
    shelves.dispose();
    files.dispose();
    looks.dispose();
  }
}

Finder _in(Key key, Type type) => find.descendant(of: find.byKey(key), matching: find.byType(type));

void _expectPicture(WidgetTester tester, Key key, {required int red, required int green}) {
  final picture = tester.widget<Image>(_in(key, Image));
  final bytes = (picture.image as MemoryImage).bytes;
  final pixel = img.decodePng(bytes)!.getPixel(0, 0);
  expect(pixel.r, red);
  expect(pixel.g, green);
  expect(_in(key, LetterIcon), findsOneWidget);
}

void main() {
  Future<_Tab> open(WidgetTester tester, _HostFiles fs, {CacheThemeId theme = CacheThemeId.light, bool both = true}) async {
    final tab = _Tab(fs);
    addTearDown(tab.dispose);
    await tab.load();
    await tester.pumpWidget(MaterialApp(theme: buildTheme(theme), home: both ? tab.both() : CatalogPage(deps: tab.deps)));
    // All host operations and PNG normalization are in-memory futures. Keep
    // them in the test's zone, including the icon store's serial future queue.
    await tab.device.icons.refresh(tab.device.items);
    await tester.pumpAndSettle();
    return tab;
  }

  testWidgets('Catalog readiness counting leaves undisplayed host icons unread', (tester) async {
    final fs = _HostFiles(_picture(255, 0));
    final tab = _Tab(fs);
    addTearDown(tab.dispose);
    await tab.load();
    expect(catalogEntries(tab.deps).where((entry) => entry.ready), isEmpty);
    await tab.device.icons.refresh(tab.device.items);
    expect(fs.iconStats, 0);
    expect(fs.iconReads, 0);

    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.light), home: CatalogPage(deps: tab.deps)));
    await tab.device.icons.refresh(tab.device.items);
    await tester.pumpAndSettle();
    expect(fs.iconStats, greaterThan(0));
    expect(fs.iconReads, greaterThan(0));
    _expectPicture(tester, _catalogKey, red: 255, green: 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('active Catalog opens the ordinary library with its saved host icon', (tester) async {
    await open(tester, _HostFiles(_picture(255, 0)), both: false);
    _expectPicture(tester, _catalogKey, red: 255, green: 0);
    await tester.tap(find.byKey(_catalogKey));
    await tester.pumpAndSettle();
    _expectPicture(tester, _detailKey, red: 255, green: 0);
    expect(find.text('Cache searches and cites this library when you ask.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('open Catalog and detail update after same-size icon replacement without a library rescan', (tester) async {
    final fs = _HostFiles(_picture(255, 0));
    final tab = await open(tester, fs);
    final oldMetadata = await fs.stat(AppRoot.docs, _iconPath);
    var libraryChanges = 0;
    tab.libraries.addListener(() => libraryChanges++);
    await tab.device.icons.save('library', _folder, _picture(0, 255));
    await tester.pumpAndSettle();
    final newMetadata = await fs.stat(AppRoot.docs, _iconPath);
    expect(newMetadata!.size, oldMetadata!.size);
    expect(newMetadata.mtime, oldMetadata.mtime);
    expect(libraryChanges, 0, reason: 'icon notifications must reach the detail even with the same library inventory');
    _expectPicture(tester, _detailKey, red: 0, green: 255);
    _expectPicture(tester, _catalogKey, red: 0, green: 255);
    expect(tester.takeException(), isNull);
  });

  testWidgets('independent tab refresh and reopening show the replaced saved icon', (tester) async {
    final fs = _HostFiles(_picture(255, 0));
    final writer = _Tab(fs);
    addTearDown(writer.dispose);
    await writer.load();
    final reader = await open(tester, fs);
    _expectPicture(tester, _catalogKey, red: 255, green: 0);
    _expectPicture(tester, _detailKey, red: 255, green: 0);
    await writer.device.icons.save('library', _folder, _picture(0, 255));
    await tester.pump();
    _expectPicture(tester, _detailKey, red: 255, green: 0);
    await reader.device.refresh();
    await reader.device.icons.refresh(reader.device.items);
    await tester.pumpAndSettle();
    _expectPicture(tester, _catalogKey, red: 0, green: 255);
    _expectPicture(tester, _detailKey, red: 0, green: 255);
    await tester.pumpWidget(const SizedBox.shrink());
    await open(tester, fs);
    _expectPicture(tester, _catalogKey, red: 0, green: 255);
    _expectPicture(tester, _detailKey, red: 0, green: 255);
    expect(tester.takeException(), isNull);
  });

  testWidgets('both ordinary-library views tint chosen artwork in Tactical', (tester) async {
    await open(tester, _HostFiles(_picture(255, 0)), theme: CacheThemeId.tactical);
    for (final key in [_catalogKey, _detailKey]) {
      _expectPicture(tester, key, red: 255, green: 0);
      final filter = tester.widget<ColorFiltered>(_in(key, ColorFiltered));
      expect(filter.colorFilter, cacheTokens[CacheThemeId.tactical]!.brandFilter);
    }
    expect(tester.takeException(), isNull);
  });

  for (final invalid in [false, true]) {
    testWidgets('ordinary library uses its letter for ${invalid ? 'invalid' : 'missing'} artwork', (tester) async {
      await open(tester, _HostFiles(invalid ? Uint8List.fromList([1, 2, 3]) : null));
      for (final key in [_catalogKey, _detailKey]) {
        expect(_in(key, Image), findsNothing);
        final icon = _in(key, LetterIcon);
        expect(icon, findsOneWidget);
        expect(find.descendant(of: icon, matching: find.text('F')), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    });
  }
}
