import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

import '../../../packages/cache_search/lib/src/core_dispatch.dart';
import '../bin/core_open.dart';
import '../bin/fs_ops.dart';
import '../bin/line_protocol.dart';
import '../../../packages/cache_search/lib/temporary_file.dart';
import 'fake_native.dart';

void main() {
  late Directory tmp;
  late Directory support, docs;
  late FsOps fs;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('fs_ops_test');
    support = Directory('${tmp.path}/support')..createSync();
    docs = Directory('${tmp.path}/docs')..createSync();
    fs = FsOps(support: support, docs: docs);
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test('generic file writes leave notebook privacy state with the notebook APIs', () {
    final guarded = FsOps(support: support, docs: docs, protectNotebookSharing: true);
    final notebook = Directory('${support.path}/notebook')..createSync();
    File('${notebook.path}/notebook.sqlite').createSync();
    Link('${support.path}/notebook-alias').createSync(notebook.path);
    for (final path in ['notebook/notebook.sqlite', 'notebook/notebook.sqlite-wal', 'notebook-alias/notebook.sqlite',
        'notebook-sync/targets.json', 'notebook-share/example.json']) {
      expect(() => guarded.handle('fs.write', {'root': 'support', 'path': path, 'string': ''}), throwsA(isA<Exception>()));
    }
    expect(() => guarded.handle('fs.rename', {'root': 'support', 'from': 'notebook', 'to': 'other'}), throwsA(isA<Exception>()));
    expect(guarded.handle('fs.write', {'root': 'support', 'path': 'notebook/photos/photo.jpg', 'string': 'fixture'}), isNull);
  });

  test('cleanup helper measures the same unleased PDF scratch it removes and preserves active readers', () async {
    final root = Directory('${support.path}/tmp/pdf-text')..createSync(recursive: true);
    final active = await TemporaryDirectory.create(root, 'pdf-text-');
    final orphan = Directory('${root.path}/pdf-text-orphan')..createSync();
    File('${orphan.path}/.lease.cache-write-lock').writeAsStringSync('');
    File('${orphan.path}/input.pdf').writeAsStringSync('stranded');
    File('${active.directory.path}/input.pdf').writeAsStringSync('leased');
    final ordinary = File('${docs.path}/manual.cache-library')..writeAsStringSync('saved');
    final packs = Directory('${docs.path}/packs')..createSync();
    File('${packs.path}/old.pack').writeAsStringSync('counted by the server');
    expect(fs.handle('fs.cleanupTemps', {'delete': false}), {'bytes': 8});
    expect(orphan.existsSync(), isTrue);
    expect(fs.handle('fs.cleanupTemps', {'delete': true}), {'bytes': 8});
    expect(orphan.existsSync(), isFalse);
    expect(active.directory.existsSync() && ordinary.existsSync() && packs.existsSync(), isTrue);
    await active.close();
  });

  String codeOf(void Function() f) {
    try {
      f();
    } on Exception catch (e) {
      return (e as dynamic).code as String;
    }
    return 'none';
  }

  test('write then read, readString, stat, exists, list in both roots', () {
    fs.handle('fs.write', {'root': 'support', 'path': 'a/b/c.txt', 'string': 'héllo'});
    fs.handle('fs.write', {'root': 'docs', 'path': 'bin.dat', 'bytes': Uint8List.fromList([0, 1, 255])});
    expect(fs.handle('fs.readString', {'root': 'support', 'path': 'a/b/c.txt'}), 'héllo');
    expect(fs.handle('fs.read', {'root': 'docs', 'path': './bin.dat'}), Uint8List.fromList([0, 1, 255]));
    expect(File('${support.path}/a/b/c.txt').existsSync(), isTrue);
    expect(File('${docs.path}/a/b/c.txt').existsSync(), isFalse);
    expect(fs.handle('fs.exists', {'root': 'support', 'path': 'a'}), isTrue);
    expect(fs.handle('fs.exists', {'root': 'support', 'path': 'nope'}), isFalse);
    final st = fs.handle('fs.stat', {'root': 'support', 'path': 'a/b/c.txt'}) as Map;
    expect(st['isDir'], isFalse);
    expect(st['size'], 6);
    final l = fs.handle('fs.list', {'root': 'support', 'path': 'a'}) as List;
    expect(l.single, containsPair('name', 'b'));
    expect((l.single as Map)['isDir'], isTrue);
    final top = fs.handle('fs.list', {'root': 'docs', 'path': ''}) as List;
    expect((top.single as Map)['name'], 'bin.dat');
  });

  test('history files are accessible only through the history operations', () {
    final history = Directory('${support.path}/history')..createSync();
    final chat = File('${history.path}/c1.json')..writeAsStringSync('held transcript');
    expect(codeOf(() => fs.handle('fs.readString', {'root': 'support', 'path': './history/c1.json'})), 'bad_path');
    expect(codeOf(() => fs.handle('fs.list', {'root': 'support', 'path': 'history'})), 'bad_path');
    expect(fs.handle('fs.list', {'root': 'support', 'path': ''}), isEmpty);
    expect(codeOf(() => fs.handle('fs.rename', {'root': 'support', 'from': 'history', 'to': 'moved'})), 'bad_path');
    expect(codeOf(() => fs.handle('fs.delete', {'root': 'support', 'path': 'history', 'recursive': true})), 'bad_path');
    if (!Platform.isWindows) {
      Link('${support.path}/alias').createSync(history.path);
      expect(codeOf(() => fs.handle('fs.read', {'root': 'support', 'path': 'alias/c1.json'})), 'bad_path');
      expect(codeOf(() => fs.handle('fs.write', {'root': 'support', 'path': 'alias/c2.json', 'string': 'new'})), 'bad_path');
      expect(fs.handle('fs.list', {'root': 'support', 'path': ''}), isEmpty);
    }
    expect(chat.readAsStringSync(), 'held transcript');
  });

  test('a normal settings save writes the supplied model exactly', () {
    final file = File('${support.path}/preferences.json');
    const base = '{"newSetting":false}';
    const next = '{ "newSetting": true }';
    file.writeAsStringSync(base);
    fs.handle('fs.write', {'root': 'support', 'path': 'preferences.json', 'string': next, 'settingsBase': base});
    expect(file.readAsStringSync(), next);
  });

  test('a stale tab saves its changes without undoing recovery in any settings file', () {
    Map<String, dynamic> save(String file, Map before, Map host, Map tab) {
      File('${support.path}/$file').writeAsStringSync(jsonEncode(host));
      fs.handle('fs.write', {
        'root': 'support', 'path': file, 'string': jsonEncode(tab),
        'settingsBase': jsonEncode(before),
      });
      return (jsonDecode(File('${support.path}/$file').readAsStringSync()) as Map).cast<String, dynamic>();
    }

    Map<String, dynamic> prefs(List<String> places, {bool web = false}) => {
      'weatherWatch': {'format': 1, 'here': true, 'places': places},
      'watchedPlaces': ['here', for (final p in places) 'place:$p'],
      'webSearchOn': web,
    };
    expect(
      save('preferences.json', prefs(['cabin', 'home']), prefs(['home']), prefs(['cabin', 'home', 'lake'], web: true)),
      prefs(['home', 'lake'], web: true),
    );

    final book = {'kind': 'notebook', 'data': {'id': 'book'}, 'title': 'Journal'};
    final maps = {'kind': 'module', 'data': {'module': 'maps'}, 'title': 'Maps'};
    final ask = {'kind': 'module', 'data': {'module': 'ask'}, 'title': 'Ask'};
    expect(save('layout.json', {'shortcuts': [book, maps]}, {'shortcuts': [maps]},
      {'shortcuts': [book, maps, ask]}), {'shortcuts': [maps, ask]});
    expect(save('layout.json', {'shortcuts': [maps]}, {'shortcuts': [book, maps]},
      {'shortcuts': [maps, ask]}), {'shortcuts': [book, maps, ask]});

    const off = {'mode': 'off'};
    expect(save('place_alerts.json', {'place:cabin': off}, {}, {'place:cabin': off, 'place:lake': off}), {'place:lake': off});
    expect(save('place_alerts.json', {}, {'place:cabin': off}, {'place:lake': off}), {'place:cabin': off, 'place:lake': off});
  });

  test('opening the helper reclaims aged browser exports, preserving active descendants and uploaded archives', () {
    final incoming = Directory('${docs.path}/incoming')..createSync();
    final settings = File('${incoming.path}/.settings-123.json')..writeAsStringSync('left over');
    final template = Directory('${incoming.path}/.template-123')..createSync();
    File('${template.path}/archive.tar').writeAsStringSync('unfinished template');
    final active = Directory('${incoming.path}/.template-456')..createSync();
    final future = DateTime.now().add(const Duration(days: 2));
    File('${active.path}/archive.tar').writeAsStringSync('still writing');
    File('${active.path}/archive.tar').setLastModifiedSync(future);
    final upload = File('${incoming.path}/manual.cache-library')..writeAsStringSync('user upload');
    FsOps(support: support, docs: docs, clock: () => future);
    expect(settings.existsSync(), isFalse);
    expect(template.existsSync(), isFalse);
    expect(active.existsSync(), isTrue);
    expect(upload.readAsStringSync(), 'user upload');
  });

  test('onWritten gets the support-relative path after a successful write or rename on support, and nothing for docs or a refused path', () {
    final told = <String>[];
    final f = FsOps(support: support, docs: docs, onWritten: told.add);
    f.handle('fs.write', {'root': 'support', 'path': 'sub/a.json', 'string': '{}'});
    expect(told, ['sub/a.json']);
    f.handle('fs.rename', {'root': 'support', 'from': 'sub/a.json', 'to': 'sub/b.json'});
    expect(told, ['sub/a.json', 'sub/b.json']);
    f.handle('fs.write', {'root': 'docs', 'path': 'd.json', 'string': '{}'});
    f.handle('fs.rename', {'root': 'docs', 'from': 'd.json', 'to': 'e.json'});
    expect(told.length, 2, reason: 'the docs root is never told');
    expect(codeOf(() => f.handle('fs.write', {'root': 'support', 'path': '../x.json', 'string': '{}'})), 'bad_path');
    expect(codeOf(() => f.handle('fs.rename', {'root': 'support', 'from': 'nope.json', 'to': 'z.json'})), 'not_found');
    expect(codeOf(() => f.handle('fs.rename', {'root': 'support', 'from': 'sub/b.json', 'to': '../z.json'})), 'bad_path');
    expect(told.length, 2, reason: 'a refused or failed call tells nothing');
  });

  test('missing things are not_found', () {
    expect(codeOf(() => fs.handle('fs.read', {'root': 'docs', 'path': 'x'})), 'not_found');
    expect(codeOf(() => fs.handle('fs.list', {'root': 'docs', 'path': 'x'})), 'not_found');
    expect(codeOf(() => fs.handle('fs.stat', {'root': 'docs', 'path': 'x'})), 'not_found');
    expect(fs.handle('fs.delete', {'root': 'docs', 'path': 'x'}), isFalse);
  });

  test('paths that leave the root are bad_path', () {
    for (final p in ['../x', 'a/../../x', '/etc/passwd', 'C:/x', 'a\\b', '..', 'a/..']) {
      expect(codeOf(() => fs.handle('fs.read', {'root': 'docs', 'path': p})), 'bad_path', reason: p);
      expect(codeOf(() => fs.handle('fs.write', {'root': 'docs', 'path': p, 'string': 'x'})), 'bad_path', reason: p);
    }
    expect(codeOf(() => fs.handle('fs.read', {'root': 'other', 'path': 'x'})), 'bad_path');
    expect(codeOf(() => fs.handle('fs.write', {'root': 'docs', 'path': '', 'string': 'x'})), 'bad_path');
    expect(codeOf(() => fs.handle('fs.delete', {'root': 'docs', 'path': '.'})), 'bad_path');
    expect(tmp.listSync().length, 2, reason: 'nothing was made beside the roots');
  });

  test('a symlink that points out of the root is refused (and not listed)', () {
    final outside = Directory('${tmp.path}/outside')..createSync();
    File('${outside.path}/secret.txt').writeAsStringSync('s');
    try {
      Link('${docs.path}/out').createSync(outside.path);
    } on FileSystemException {
      markTestSkipped('symlinks are not allowed here');
      return;
    }
    expect(codeOf(() => fs.handle('fs.readString', {'root': 'docs', 'path': 'out/secret.txt'})), 'bad_path');
    expect(codeOf(() => fs.handle('fs.write', {'root': 'docs', 'path': 'out/new.txt', 'string': 'x'})), 'bad_path');
    expect(File('${outside.path}/new.txt').existsSync(), isFalse);
    expect(codeOf(() => fs.handle('fs.list', {'root': 'docs', 'path': 'out'})), 'bad_path');
    expect((fs.handle('fs.list', {'root': 'docs', 'path': ''}) as List), isEmpty);
    // deleting the link removes the link only
    expect(fs.handle('fs.delete', {'root': 'docs', 'path': 'out'}), isTrue);
    expect(File('${outside.path}/secret.txt').existsSync(), isTrue);
  });

  test('a write is atomic: replaces whole, leaves no temp file, and a failed write keeps the old file', () {
    final stranded = File('${support.path}/.f.json.2147483647.tmp');
    if (!Platform.isWindows) stranded.writeAsStringSync('interrupted');
    fs.handle('fs.write', {'root': 'support', 'path': 'f.json', 'string': 'old'});
    if (!Platform.isWindows) expect(stranded.existsSync(), isFalse);
    fs.handle('fs.write', {'root': 'support', 'path': 'f.json', 'string': 'new!'});
    expect(File('${support.path}/f.json').readAsStringSync(), 'new!');
    expect(support.listSync().where((e) => !e.path.endsWith('.cache-write-lock')).map((e) => e.uri.pathSegments.where((s) => s.isNotEmpty).last), ['f.json']);
    // a target that is a folder fails and leaves no temp file
    Directory('${support.path}/d').createSync();
    expect(codeOf(() => fs.handle('fs.write', {'root': 'support', 'path': 'd', 'string': 'x'})), 'io_error');
    expect(support.listSync().where((e) => !e.path.endsWith('.cache-write-lock')).length, 2);
    // a bad payload fails before touching the file
    expect(codeOf(() => fs.handle('fs.write', {'root': 'support', 'path': 'f.json', 'string': null})), 'bad_path');
    expect(File('${support.path}/f.json').readAsStringSync(), 'new!');
  });

  test('delete (recursive or not) and mkdir', () {
    fs.handle('fs.mkdir', {'root': 'docs', 'path': 'x/y'});
    fs.handle('fs.write', {'root': 'docs', 'path': 'x/y/f', 'string': '1'});
    expect(codeOf(() => fs.handle('fs.delete', {'root': 'docs', 'path': 'x'})), 'io_error');
    expect(fs.handle('fs.delete', {'root': 'docs', 'path': 'x', 'recursive': true}), isTrue);
    expect(Directory('${docs.path}/x').existsSync(), isFalse);
  });

  test('rename moves a file or a folder inside a root and stays confined', () {
    fs.handle('fs.write', {'root': 'docs', 'path': 'libraries/.add-1/shard/s', 'string': 'x'});
    fs.handle('fs.write', {'root': 'docs', 'path': 'f.txt', 'string': 'one'});
    fs.handle('fs.write', {'root': 'docs', 'path': 'g.txt', 'string': 'two'});
    // a folder moves whole
    fs.handle('fs.rename', {'root': 'docs', 'from': 'libraries/.add-1', 'to': 'libraries/guide'});
    expect(fs.handle('fs.readString', {'root': 'docs', 'path': 'libraries/guide/shard/s'}), 'x');
    expect(fs.handle('fs.exists', {'root': 'docs', 'path': 'libraries/.add-1'}), isFalse);
    // a file replaces a file
    fs.handle('fs.rename', {'root': 'docs', 'from': 'f.txt', 'to': 'g.txt'});
    expect(fs.handle('fs.readString', {'root': 'docs', 'path': 'g.txt'}), 'one');
    expect(fs.handle('fs.exists', {'root': 'docs', 'path': 'f.txt'}), isFalse);
    // a folder does not replace a folder that has something in it, and nothing is lost
    fs.handle('fs.write', {'root': 'docs', 'path': 'other/a', 'string': 'a'});
    expect(codeOf(() => fs.handle('fs.rename', {'root': 'docs', 'from': 'other', 'to': 'libraries/guide'})), 'io_error');
    expect(fs.handle('fs.readString', {'root': 'docs', 'path': 'other/a'}), 'a');
    expect(fs.handle('fs.readString', {'root': 'docs', 'path': 'libraries/guide/shard/s'}), 'x');
    // missing, and out of the root
    expect(codeOf(() => fs.handle('fs.rename', {'root': 'docs', 'from': 'nope', 'to': 'z'})), 'not_found');
    expect(codeOf(() => fs.handle('fs.rename', {'root': 'docs', 'from': 'g.txt', 'to': '../escaped.txt'})), 'bad_path');
    expect(codeOf(() => fs.handle('fs.rename', {'root': 'docs', 'from': '../support', 'to': 'z'})), 'bad_path');
    expect(codeOf(() => fs.handle('fs.rename', {'root': 'docs', 'from': '', 'to': 'z'})), 'bad_path');
    expect(codeOf(() => fs.handle('fs.rename', {'root': 'other', 'from': 'a', 'to': 'b'})), 'bad_path');
    expect(File('${tmp.path}/escaped.txt').existsSync(), isFalse);
    expect(fs.handle('fs.readString', {'root': 'docs', 'path': 'g.txt'}), 'one');
  });

  test('rename does not follow a link out of the root', () {
    final outside = Directory('${tmp.path}/outside')..createSync();
    File('${outside.path}/secret').writeAsStringSync('s');
    Link('${docs.path}/out').createSync(outside.path);
    expect(codeOf(() => fs.handle('fs.rename', {'root': 'docs', 'from': 'out/secret', 'to': 'stolen'})), 'bad_path');
    expect(File('${outside.path}/secret').existsSync(), isTrue);
    // the link itself can be moved; what it points at stays
    fs.handle('fs.rename', {'root': 'docs', 'from': 'out', 'to': 'out2'});
    expect(File('${outside.path}/secret').existsSync(), isTrue);
  }, skip: Platform.isWindows ? 'links need rights on Windows' : false);

  test('roots are the absolute paths of the two folders', () {
    final r = fs.handle('fs.roots', {}) as Map;
    expect(r['support'], support.absolute.path);
    expect(r['docs'], docs.absolute.path);
    expect(Directory(r['docs'] as String).existsSync(), isTrue);
    expect(fs.handles('fs.roots'), isTrue);
  });

  test('over the line protocol: bytes travel as {"\$bytes"}, errors carry the code', () async {
    final d = CoreDispatcher(() => FakeNative());
    Future<String> run(Map<String, dynamic> req) => handleLine(jsonEncode(req), d, handlers: [fs]);
    var r = jsonDecode(await run({'id': 1, 'op': 'fs.write', 'args': {'root': 'docs', 'path': 'p', 'bytes': {r'$bytes': base64Encode([9, 8])}}}));
    expect(r, {'id': 1, 'ok': true, 'result': null});
    r = jsonDecode(await run({'id': 2, 'op': 'fs.read', 'args': {'root': 'docs', 'path': 'p'}}));
    expect(r['result'], {r'$bytes': base64Encode([9, 8])});
    r = jsonDecode(await run({'id': 3, 'op': 'fs.read', 'args': {'root': 'docs', 'path': '../p'}}));
    expect(r['ok'], isFalse);
    expect(r['error']['code'], 'bad_path');
  });

  test('scanSources lists zims and libraries like the app, and the extras come from buildCoreExtras', () {
    Directory('${docs.path}/zims').createSync();
    File('${docs.path}/zims/Wiki.zim').writeAsStringSync('');
    File('${docs.path}/zims/.hidden.zim').writeAsStringSync('');
    File('${docs.path}/zims/notes.txt').writeAsStringSync('');
    Directory('${docs.path}/libraries/guide/shard').createSync(recursive: true);
    File('${docs.path}/libraries/guide/cache-library.json').writeAsStringSync('{"name":"Guide"}');
    Directory('${docs.path}/libraries/noshard').createSync(recursive: true);
    final dirs = AppDirs(support, docs);
    final s = scanSources(dirs);
    expect(s.length, 2);
    expect(s[0], {'kind': 'zim', 'path': '${docs.path}/zims/Wiki.zim', 'index_dir': '${support.path}/indexes/Wiki.zim.idx'});
    expect(s[1], {
      'kind': 'library',
      'path': '${docs.path}/libraries/guide/shard',
      'index_dir': '${docs.path}/libraries/guide/index',
      'settings': {'name': 'Guide'},
    });
    final x = serverCoreExtras(dirs);
    expect(x.keys.toSet(), {'indexes_dir', 'user', 'live', 'places', 'layers', 'routing', 'video', 'notebook', 'regions'});
    expect((x['live'] as Map)['sources_dir'], '${docs.path}/live-defs');
    // the saved videos' folder the video ops keep them in, so the core attaches their caption indexes
    expect(x['video'], {'dir': '${docs.path}/videos'});
    expect((x['notebook'] as Map)['db_path'], '${support.path}/notebook/notebook.sqlite');
    expect(Directory('${docs.path}/live-defs').existsSync(), isTrue);
  });

  test('the helper open sends the core the sources and the full extras', () {
    final fake = FakeNative();
    final d = CoreDispatcher(() => fake);
    final open = OpenOp(AppDirs(support, docs), d);
    final r = open.handle('open', {'sources': null}) as Map;
    expect(r['sources'], 0);
    expect(r['extras'], contains('notebook'));
    final sent = jsonDecode(fake.calls.firstWhere((c) => c.startsWith('open:')).substring(5)) as Map;
    expect(sent['notebook'], isNotNull);
    expect(sent['sources'], isEmpty);
  });

  test('publication quarantine excludes a still-present shard on open and rescan', () {
    final dirs = AppDirs(support, docs);
    for (final id in ['unavailable', 'healthy']) {
      Directory('${docs.path}/libraries/$id/shard').createSync(recursive: true);
    }
    final fake = FakeNative();
    final dispatcher = CoreDispatcher(() => fake);
    final open = OpenOp(dirs, dispatcher);
    final args = {'unavailable_libraries': ['unavailable']};
    expect((open.handle('open', args) as Map)['sources'], 1);
    expect(scanSources(dirs).single['path'], '${docs.path}/libraries/healthy/shard');
    final rescan = RescanOp(dirs, dispatcher);
    final sources = [
      {'kind': 'library', 'path': '${docs.path}/libraries/unavailable/shard', 'index_dir': '${docs.path}/libraries/unavailable/index'},
      {'kind': 'library', 'path': '${docs.path}/libraries/healthy/shard', 'index_dir': '${docs.path}/libraries/healthy/index'},
    ];
    expect(rescan.handle('sources.rescan', {...args, 'sources': sources}), {'sources': 1});
    expect(rescan.handle('sources.rescan', {'unavailable_libraries': [], 'sources': sources}), {'sources': 2});
  });

  test('sources.rescan scans the app folders and hands the core the new list', () {
    final fake = FakeNative();
    final d = CoreDispatcher(() => fake);
    d.handle('open', {'sources': [], 'extra': null});
    final logs = <String>[];
    final rescan = RescanOp(AppDirs(support, docs), d, log: logs.add);
    expect(rescan.handles('sources.rescan'), isTrue);
    expect(rescan.handles('open'), isFalse);
    Directory('${docs.path}/zims').createSync();
    File('${docs.path}/zims/Wiki.zim').writeAsStringSync('');
    Directory('${docs.path}/libraries/guide/shard').createSync(recursive: true);
    var r = rescan.handle('sources.rescan', {'sources': null}) as Map;
    expect(r, {'sources': 2});
    expect(logs.last, 'sources rescanned (2)');
    var sent = jsonDecode(fake.calls.lastWhere((c) => c.startsWith('setSources:')).substring('setSources:'.length)) as Map;
    expect((sent['sources'] as List).map((s) => (s as Map)['kind']), ['zim', 'library']);
    // a ZIM taken away is gone after the next rescan
    File('${docs.path}/zims/Wiki.zim').deleteSync();
    r = rescan.handle('sources.rescan', {}) as Map;
    expect(r, {'sources': 1});
    expect(logs.last, 'sources rescanned (1)');
    sent = jsonDecode(fake.calls.lastWhere((c) => c.startsWith('setSources:')).substring('setSources:'.length)) as Map;
    expect((sent['sources'] as List).single['kind'], 'library');
    // the server's own list (sources.json) wins over the scan
    r = rescan.handle('sources.rescan', {
      'sources': [
        {'kind': 'zim', 'path': '/z/a.zim', 'index_dir': '/i/a'},
      ],
    }) as Map;
    expect(r, {'sources': 1});
    sent = jsonDecode(fake.calls.lastWhere((c) => c.startsWith('setSources:')).substring('setSources:'.length)) as Map;
    expect((sent['sources'] as List).single['path'], '/z/a.zim');
    expect(logs.last, 'sources rescanned (1)');
  });
}
