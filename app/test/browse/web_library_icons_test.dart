import 'dart:convert';
import 'dart:typed_data';

import 'package:cache/app_fs.dart';
import 'package:cache/browse/browse_screen.dart';
import 'package:cache/browse/web/device_api.dart';
import 'package:cache/browse/web/library_icons.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;

import 'web_fakes.dart';

Uint8List picture(int r, int g, int b, {int width = 8, int height = 8}) {
  final image = img.Image(width: width, height: height);
  img.fill(image, color: img.ColorRgb8(r, g, b));
  return img.encodePng(image);
}

/// Stable timestamps and reported sizes deliberately model two same-sized edits:
/// icon refresh must use the bytes rather than an mtime/size-only cache key.
class _IconFs extends MemoryAppFs {
  final Map<String, Uint8List> data = {};
  final Set<String> directories = {};
  final Map<String, (String, String)> installedIds = {};
  final List<String> savedIds = [];
  final List<String> writes = [];

  String key(AppRoot root, String path) => '${root.name}:$path';

  void install(String kind, String name, {String? id}) {
    installedIds[id ?? '$kind-$name'] = (kind, name);
    if (kind == 'zim') {
      data['docs:zims/$name'] = Uint8List(0);
    } else {
      directories.add('docs:libraries/$name');
    }
  }

  // A stand-in for the item-icon API, not the AppFs writer. Actual shared-lock
  // serialization is exercised by the server's deterministic regression.
  Future<void> saveItem(String id, List<int> bytes) async {
    final selected = installedIds[id];
    if (selected == null) throw StateError('no such item');
    final (kind, name) = selected;
    final present = kind == 'zim' ? data.containsKey('docs:zims/$name') : directories.contains('docs:libraries/$name');
    if (!present) throw StateError('no such item');
    final path = kind == 'zim' ? 'docs:zims/$name.icon.png' : 'docs:libraries/$name/icon.png';
    savedIds.add(id);
    writes.add(path);
    data[path] = Uint8List.fromList(bytes);
  }

  @override
  Future<AppFsEntry?> stat(AppRoot root, String path) async {
    final k = key(root, path);
    if (!data.containsKey(k) && !directories.contains(k)) return null;
    return AppFsEntry(name: path.split('/').last, isDir: directories.contains(k), size: 100,
      mtime: DateTime.fromMillisecondsSinceEpoch(1));
  }

  @override
  Future<Uint8List?> readBytes(AppRoot root, String path) async => data[key(root, path)];

  @override
  Future<bool> exists(AppRoot root, String path) async => data.containsKey(key(root, path)) || directories.contains(key(root, path));

  @override
  Future<void> writeBytesAtomic(AppRoot root, String path, List<int> bytes) async {
    fail('Icon changes must use the item-icon API, never a generic filesystem write.');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('HTTP icon changes use the same-origin opaque-id route and preserve host errors', () async {
    final png = picture(255, 0, 0);
    final seen = <String>[];
    final client = MockClient((request) async {
      expect(request.method, 'POST');
      expect(request.url.hasAuthority, isFalse);
      expect(request.url.hasQuery, isFalse);
      expect(jsonDecode(request.body), {'png': base64Encode(png)});
      seen.add(request.url.path);
      if (request.url.path == '/api/library/items/zim-123/icon') {
        return http.Response(jsonEncode({'ok': true, 'result': {'saved': true, 'id': 'zim-123'}}), 200);
      }
      return http.Response(jsonEncode({'ok': false, 'error': {'code': 'not_found', 'message': 'no such item'}}), 404);
    });
    addTearDown(client.close);
    final api = HttpDeviceApi(client: client);
    await api.setItemIcon('zim-123', png);
    await expectLater(api.setItemIcon('missing', png), throwsA(isA<DeviceException>()
      .having((error) => error.code, 'code', 'not_found').having((error) => error.status, 'status', 404)));
    expect(seen, ['/api/library/items/zim-123/icon', '/api/library/items/missing/icon']);
  });

  test('chosen artwork becomes a bounded PNG with its aspect ratio preserved', () async {
    final result = await libraryIconPng(picture(255, 0, 0, width: 512, height: 128));
    final decoded = img.decodePng(result)!;
    expect(decoded.width, kLibraryIconEdge);
    expect(decoded.height, 64);
    await expectLater(libraryIconPng(Uint8List.fromList([1, 2, 3])), throwsFormatException);
    await expectLater(libraryIconPng(Uint8List(kLibraryIconMaxBytes + 1)), throwsFormatException);
  });

  test('only installed names select opaque ids and reported host paths are ignored', () async {
    final fs = _IconFs()..install('zim', 'maps.zim', id: 'z')..install('library', 'guide');
    final icons = LibraryIconStore(fs, saveItem: fs.saveItem);
    addTearDown(icons.dispose);
    await icons.refresh([
      // An item's reported absolute/data path is never used as a write target.
      const DeviceItem(id: 'z', kind: 'zim', name: 'maps.zim', title: 'Maps', bytes: 1, path: '/outside/anything'),
      item('guide', kind: 'library'),
      item('../escape.zim'),
    ]);
    await icons.save('zim', 'maps.zim', picture(255, 0, 0));
    await icons.save('library', 'guide', picture(0, 255, 0));
    expect(fs.savedIds, ['z', 'library-guide']);
    expect(fs.writes, ['docs:zims/maps.zim.icon.png', 'docs:libraries/guide/icon.png']);
    for (final name in ['../escape.zim', '/absolute.zim', r'folder\escape.zim', 'missing.zim']) {
      await expectLater(icons.save('zim', name, picture(0, 0, 255)), throwsStateError);
    }
    await expectLater(icons.save('unknown', 'guide', picture(0, 0, 255)), throwsStateError);
    expect(fs.writes, hasLength(2));
  });

  test('invalid images leave the previous icon unchanged', () async {
    final fs = _IconFs()..install('zim', 'maps.zim');
    final icons = LibraryIconStore(fs, saveItem: fs.saveItem);
    addTearDown(icons.dispose);
    await icons.refresh([item('maps.zim')]);
    await icons.save('zim', 'maps.zim', picture(255, 0, 0));
    final original = fs.data['docs:zims/maps.zim.icon.png'];
    await expectLater(icons.save('zim', 'maps.zim', Uint8List.fromList([0, 1])), throwsFormatException);
    expect(fs.data['docs:zims/maps.zim.icon.png'], orderedEquals(original!));
    expect(fs.writes, hasLength(1));
  });

  test('another tab sees replacement bytes even when size and mtime are unchanged', () async {
    final fs = _IconFs()..install('zim', 'maps.zim');
    final first = LibraryIconStore(fs, saveItem: fs.saveItem), second = LibraryIconStore(fs, saveItem: fs.saveItem);
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    await first.refresh([item('maps.zim')]);
    await second.refresh([item('maps.zim')]);
    await first.save('zim', 'maps.zim', picture(255, 0, 0));
    second.bytesFor('zim', 'maps.zim');
    await second.refresh([item('maps.zim')]);
    expect(img.decodePng(second.bytesFor('zim', 'maps.zim')!)!.getPixel(0, 0).r, 255);
    await first.save('zim', 'maps.zim', picture(0, 0, 255));
    await second.refresh([item('maps.zim')]);
    final now = img.decodePng(second.bytesFor('zim', 'maps.zim')!)!.getPixel(0, 0);
    expect(now.r, 0);
    expect(now.b, 255);
  });

  test('ZIM artwork never replaces a selected icon and becomes the fallback when it is removed', () async {
    final fs = _IconFs()..install('zim', 'maps.zim');
    final icons = LibraryIconStore(fs, saveItem: fs.saveItem);
    addTearDown(icons.dispose);
    await icons.refresh([item('maps.zim')]);
    await icons.save('zim', 'maps.zim', picture(255, 0, 0));
    expect(await icons.refreshIllustration('maps.zim', () async => picture(0, 0, 255)), isFalse);
    expect(img.decodePng(icons.bytesFor('zim', 'maps.zim')!)!.getPixel(0, 0).r, 255);
    fs.data.remove('docs:zims/maps.zim.icon.png');
    await icons.refresh([item('maps.zim')]);
    expect(img.decodePng(icons.bytesFor('zim', 'maps.zim')!)!.getPixel(0, 0).b, 255);
  });

  test('core artwork stays in memory and is reread on refresh after replacement', () async {
    final fs = _IconFs()..install('zim', 'maps.zim');
    final icons = LibraryIconStore(fs, saveItem: fs.saveItem);
    addTearDown(icons.dispose);
    await icons.refresh([item('maps.zim')]);
    var reads = 0;
    var own = picture(0, 255, 0);
    expect(await icons.refreshIllustration('maps.zim', () async { reads++; return own; }), isTrue);
    icons.bytesFor('zim', 'maps.zim');
    icons.bytesFor('zim', 'maps.zim');
    expect(reads, 1);
    expect(img.decodePng(icons.bytesFor('zim', 'maps.zim')!)!.getPixel(0, 0).g, 255);
    own = picture(0, 0, 255);
    await icons.refresh([item('maps.zim')]);
    expect(reads, 2);
    expect(img.decodePng(icons.bytesFor('zim', 'maps.zim')!)!.getPixel(0, 0).b, 255);
    expect(fs.writes, isEmpty);
    expect(fs.data.containsKey('docs:zims/maps.zim.illustration.png'), isFalse);
  });

  test('a host rejection after removing the chosen library is surfaced without any filesystem write', () async {
    final fs = _IconFs()..install('library', 'guide');
    final icons = LibraryIconStore(fs, saveItem: fs.saveItem);
    addTearDown(icons.dispose);
    await icons.refresh([item('guide', kind: 'library')]);
    fs.directories.remove('docs:libraries/guide');
    await expectLater(icons.save('library', 'guide', picture(255, 0, 0)), throwsStateError);
    expect(fs.writes, isEmpty);
    await icons.refresh([]);
    expect(icons.contains('library', 'guide'), isFalse);
  });

  test('hosts without the item-icon operation remain read only', () async {
    final fs = _IconFs()..install('zim', 'maps.zim');
    final icons = LibraryIconStore(fs);
    addTearDown(icons.dispose);
    await icons.refresh([item('maps.zim')]);
    expect(icons.contains('zim', 'maps.zim'), isFalse);
    await expectLater(icons.save('zim', 'maps.zim', picture(255, 0, 0)), throwsStateError);
    expect(fs.writes, isEmpty);
  });

  test('browser chooser cancellation is quiet and oversized files are refused before reading', () async {
    expect(await pickBrowserLibraryIcon(pick: () async => null), isNull);
    await expectLater(pickBrowserLibraryIcon(pick: () async => FakeLocalFile('huge.png', kLibraryIconMaxBytes + 1)), throwsFormatException);
  });

  testWidgets('host image bytes use MemoryImage and keep Tactical tinting', (tester) async {
    final bytes = picture(255, 0, 0);
    await tester.pumpWidget(MaterialApp(theme: buildTheme(CacheThemeId.tactical), home: Scaffold(
      body: LibraryRow(title: 'Maps', detail: 'Saved', iconBytes: bytes, tintIcon: true),
    )));
    expect(tester.widget<Image>(find.byType(Image)).image, isA<MemoryImage>());
    expect(find.byType(ColorFiltered), findsOneWidget);
    expect(tester.widget<LetterIcon>(find.byType(LetterIcon)).file, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
