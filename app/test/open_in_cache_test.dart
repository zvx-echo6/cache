// "Open in Cache": a GPX, KML or Markdown file another app opens in Cache. Routing by file type, Undo, the message for a file Cache
// does not know, and the inbox that carries the file from the phone to the app. The Kotlin and Swift that copy the file are not
// tested here (they need a phone).

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cache/notebook/notebook_model.dart';
import 'package:cache/notebook/notebook_state.dart';
import 'package:cache/notebook/templates.dart';
import 'package:cache/sharing/file_inbox.dart';
import 'package:cache/sharing/imported_bar.dart' show rootMessengerKey;
import 'package:cache/sharing/open_in_cache.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/notebook_fake.dart';

final DateTime _now = DateTime(2026, 12, 24, 10, 0);

Templates _templates() => Templates.parse(File('assets/notebook/templates.json').readAsStringSync(), File('assets/notebook/starters.json').readAsStringSync());

class _Rig {
  _Rig([FakeNotebookBackend? backend]) : store = backend ?? FakeNotebookBackend() {
    nb = fakeNotebook(store);
  }

  final FakeNotebookBackend store;
  late final NotebookState nb;
  final List<String> shownLists = [];
  final List<NbEntry> shownTracks = [];
  final List<NbEntry> shownEntries = [];
  final List<Directory> temp = [];
  late BuildContext context;

  Future<void> pump(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await nb.start();
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(CacheThemeId.dark),
      home: Scaffold(body: Builder(builder: (c) {
        context = c;
        return const SizedBox();
      })),
    ));
  }

  /// A file with this [name] and [content] opened in Cache; returns once the snackbar is up.
  Future<File> open(WidgetTester tester, String name, Object content) async {
    final dir = Directory.systemTemp.createTempSync('open-in-cache-test');
    temp.add(dir);
    addTearDown(() => dir.existsSync() ? dir.deleteSync(recursive: true) : null);
    final file = File('${dir.path}/$name');
    content is List<int> ? file.writeAsBytesSync(content) : file.writeAsStringSync('$content');
    await openAt(tester, IncomingFile(name: name, path: file.path));
    return file;
  }

  Future<void> openAt(WidgetTester tester, IncomingFile f) async {
    await tester.runAsync(() => openIncomingFile(
          context,
          f,
          nb: nb,
          now: () => _now,
          templates: () async => _templates(),
          onShowList: shownLists.add,
          onOpenTrack: shownTracks.add,
          onOpenEntry: shownEntries.add,
        ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 500));
  }

  Future<void> tap(WidgetTester tester, String key) async {
    await tester.tap(find.byKey(ValueKey(key)));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 500));
  }

  Notebook? bookNamed(String name) => nb.notebooks.where((n) => n.name == name).firstOrNull;
  Future<List<NbEntry>> entriesOf(String id) => nb.entries(id);
}

const _gpxTrack = '<?xml version="1.0"?><gpx version="1.1"><trk><name>Loop</name><trkseg><trkpt lat="43.6" lon="-116.2"/></trkseg></trk></gpx>';
const _gpxWaypoints = '<?xml version="1.0"?><gpx version="1.1"><wpt lat="42.1" lon="-114.1"><name>Spring</name></wpt></gpx>';
const _kml = '<?xml version="1.0"?><kml><Document><Placemark><name>Camp</name><Point><coordinates>-114.1,42.1</coordinates></Point></Placemark></Document></kml>';

void main() {
  group('which kind of file', () {
    test('by extension, in any case', () {
      expect(incomingKindOf('Loop.GPX', const []), IncomingKind.gpx);
      expect(incomingKindOf('camp.kml', const []), IncomingKind.kml);
      expect(incomingKindOf('camp.kmz', const []), IncomingKind.kml);
      expect(incomingKindOf('note.md', const []), IncomingKind.markdown);
      expect(incomingKindOf('note.markdown', const []), IncomingKind.markdown);
    });

    test('a name with no extension is told by what the file starts with', () {
      expect(incomingKindOf('download', utf8.encode(_gpxTrack)), IncomingKind.gpx);
      expect(incomingKindOf('download', utf8.encode(_kml)), IncomingKind.kml);
      expect(incomingKindOf('download', utf8.encode('hello')), isNull);
    });

    test('any other extension is not known, whatever is inside', () {
      expect(incomingKindOf('photo.jpg', utf8.encode(_gpxTrack)), isNull);
      expect(incomingKindOf('card.docx', const []), isNull);
    });
  });

  group('GPX and KML go through the "Add from a file" importer', () {
    testWidgets('a GPX with a track imports as a track: Show opens the track', (tester) async {
      final r = _Rig();
      r.store.importTracks = 1;
      await r.pump(tester);
      await r.open(tester, 'loop.gpx', _gpxTrack);
      expect(r.store.importPaths.single, endsWith('/loop.gpx'));
      expect(r.store.calls, isNot(contains('repeaters_import')));
      expect(find.text('Added 1 track to Tracks.'), findsOneWidget);
      final tracks = r.bookNamed('Tracks')!;
      expect(tracks.tracksBook, isTrue);
      expect((await r.entriesOf(tracks.id)), hasLength(1));
      await r.tap(tester, 'imported-show');
      expect(r.shownTracks.map((e) => e.notebookId), [tracks.id]);
    });

    testWidgets('a GPX with waypoints imports as places: Show opens the list', (tester) async {
      final r = _Rig();
      r.store.importPoints = [
        {'name': 'Spring', 'lat': 42.1, 'lon': -114.1, 'notes': null},
      ];
      await r.pump(tester);
      await r.open(tester, 'water.gpx', _gpxWaypoints);
      expect(find.textContaining('1 place added to'), findsOneWidget);
      final book = r.nb.notebooks.firstWhere((n) => n.template == 'places');
      expect((await r.entriesOf(book.id)).single.title, 'Spring');
      await r.tap(tester, 'imported-show');
      expect(r.shownLists, [book.id]);
    });

    testWidgets('a GPX with a track and waypoints brings both', (tester) async {
      final r = _Rig();
      r.store.importTracks = 2;
      r.store.importPoints = [
        {'name': 'Spring', 'lat': 42.1, 'lon': -114.1, 'notes': null},
      ];
      await r.pump(tester);
      await r.open(tester, 'both.gpx', _gpxTrack);
      expect(find.textContaining('1 place added'), findsOneWidget);
      expect(find.textContaining('Added 2 tracks to Tracks'), findsOneWidget);
    });

    testWidgets('a KML imports its points as places, into the saved places notebook when there is one', (tester) async {
      final r = _Rig();
      r.store.importPoints = [
        {'name': 'Camp', 'lat': 42.1, 'lon': -114.1, 'notes': null},
      ];
      await r.pump(tester);
      final mine = await r.nb.ensureSavedPlaces();
      await r.open(tester, 'camp.kml', _kml);
      expect(r.store.importPaths.single, endsWith('/camp.kml'));
      expect((await r.entriesOf(mine.id)).map((e) => e.title), ['Camp']);
    });

    testWidgets('Undo removes the notebook the file made', (tester) async {
      final r = _Rig();
      r.store.importPoints = [
        {'name': 'Camp', 'lat': 42.1, 'lon': -114.1, 'notes': null},
      ];
      await r.pump(tester);
      final before = r.nb.notebooks.length;
      await r.open(tester, 'camp.kml', _kml);
      expect(r.nb.notebooks.length, before + 1);
      await r.tap(tester, 'imported-undo');
      expect(r.nb.notebooks.length, before);
      expect(find.text('Removed what was added.'), findsOneWidget);
    });

    testWidgets('Undo removes only the places the file added to an existing notebook', (tester) async {
      final r = _Rig();
      await r.pump(tester);
      final mine = await r.nb.ensureSavedPlaces();
      await r.nb.saveEntry(notebookId: mine.id, occurredAt: '2026-12-01T10:00:00-07:00', title: 'Home', place: const NbPlace(lat: 1, lon: 2));
      r.store.importPoints = [
        {'name': 'Camp', 'lat': 42.1, 'lon': -114.1, 'notes': null},
        {'name': 'Spring', 'lat': 42.2, 'lon': -114.2, 'notes': null},
      ];
      await r.open(tester, 'camp.kml', _kml);
      expect((await r.entriesOf(mine.id)).map((e) => e.title), unorderedEquals(['Home', 'Camp', 'Spring']));
      await r.tap(tester, 'imported-undo');
      expect((await r.entriesOf(mine.id)).map((e) => e.title), ['Home']);
    });

    testWidgets('Undo removes the tracks the file added, and the Tracks notebook it made', (tester) async {
      final r = _Rig();
      r.store.importTracks = 2;
      await r.pump(tester);
      await r.open(tester, 'loop.gpx', _gpxTrack);
      expect(r.bookNamed('Tracks'), isNotNull);
      await r.tap(tester, 'imported-undo');
      expect(r.bookNamed('Tracks'), isNull);
    });

    testWidgets('Undo keeps tracks that were there already', (tester) async {
      final r = _Rig();
      await r.pump(tester);
      r.store.importTracks = 1;
      await r.open(tester, 'one.gpx', _gpxTrack);
      final tracks = r.bookNamed('Tracks')!;
      r.store.importTracks = 1;
      await r.open(tester, 'two.gpx', _gpxTrack);
      expect(await r.entriesOf(tracks.id), hasLength(2));
      await r.tap(tester, 'imported-undo');
      expect(await r.entriesOf(tracks.id), hasLength(1), reason: 'the first file stays');
    });

    testWidgets('a file the importer cannot read says so, with no dialog', (tester) async {
      final r = _Rig();
      r.store.importFails = true;
      await r.pump(tester);
      await r.open(tester, 'broken.gpx', 'not xml');
      expect(find.text("Cache can't open this file."), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
    });
  });

  group('Markdown goes into the Notes notebook as an ordinary entry', () {
    testWidgets('with no Notes notebook one is made, named Notes, from the notes template', (tester) async {
      final r = _Rig();
      await r.pump(tester);
      expect(r.nb.notebooks.where((n) => n.template == 'notes'), isEmpty);
      await r.open(tester, 'Packing list.md', 'Tent\n\nStove\n');
      final notes = r.bookNamed('Notes')!;
      expect(notes.template, 'notes');
      final e = (await r.entriesOf(notes.id)).single;
      expect(e.title, 'Packing list', reason: 'the file name when the note has no title');
      expect(e.body, 'Tent\n\nStove');
      expect(find.textContaining('Added "Packing list" to Notes.'), findsOneWidget);
    });

    testWidgets('an existing Notes notebook is used, not a second one', (tester) async {
      final r = _Rig();
      await r.pump(tester);
      await r.open(tester, 'a.md', 'one');
      await r.open(tester, 'b.md', 'two');
      final books = r.nb.notebooks.where((n) => n.template == 'notes').toList();
      expect(books, hasLength(1));
      expect(await r.entriesOf(books.single.id), hasLength(2));
    });

    testWidgets('the entry has a fresh id and is an ordinary one: the file\'s cache_id and notebook are not taken over', (tester) async {
      final r = _Rig();
      await r.pump(tester);
      await r.open(tester, 'from-obsidian.md', '---\ncache_id: abc123\nnotebook: Journal\ntitle: Stove check\ndate: 2026-11-02\n---\nGas is low.\n');
      final notes = r.bookNamed('Notes')!;
      final e = (await r.entriesOf(notes.id)).single;
      expect(e.id, isNot('abc123'));
      expect(e.notebookId, notes.id, reason: 'not the Journal the file names');
      expect(e.title, 'Stove check');
      expect(e.body, 'Gas is low.');
      expect(e.occurredAt, startsWith('2026-11-02'));
      // saved by the plain entry call: no held Obsidian edit, no sync lines
      final saves = r.store.calls.where((c) => c == 'entry_save');
      expect(saves, hasLength(1));
      // opening the same file again is a second, separate entry with another id
      await r.open(tester, 'from-obsidian.md', '---\ncache_id: abc123\ntitle: Stove check\n---\nGas is low.\n');
      final ids = (await r.entriesOf(notes.id)).map((x) => x.id).toSet();
      expect(ids, hasLength(2));
    });

    testWidgets('Show opens the entry', (tester) async {
      final r = _Rig();
      await r.pump(tester);
      await r.open(tester, 'n.md', '# Heading\n\ntext');
      await r.tap(tester, 'imported-show');
      expect(r.shownEntries.single.title, 'n');
    });

    testWidgets('Undo removes the entry and the Notes notebook it made', (tester) async {
      final r = _Rig();
      await r.pump(tester);
      await r.open(tester, 'n.md', 'text');
      expect(r.bookNamed('Notes'), isNotNull);
      await r.tap(tester, 'imported-undo');
      expect(r.bookNamed('Notes'), isNull);
    });

    testWidgets('Undo from an existing Notes notebook removes only the new entry', (tester) async {
      final r = _Rig();
      await r.pump(tester);
      await r.open(tester, 'first.md', 'one');
      final notes = r.bookNamed('Notes')!;
      await r.open(tester, 'second.md', 'two');
      await r.tap(tester, 'imported-undo');
      expect((await r.entriesOf(notes.id)).map((e) => e.title), ['first']);
    });

    testWidgets('a note with a damaged header is kept as plain text', (tester) async {
      final r = _Rig();
      await r.pump(tester);
      await r.open(tester, 'odd.md', '---\nnever closed\n\ntext');
      final e = (await r.entriesOf(r.bookNamed('Notes')!.id)).single;
      expect(e.title, 'odd');
      expect(e.body, contains('never closed'));
    });

    testWidgets('a file that is not text says so', (tester) async {
      final r = _Rig();
      await r.pump(tester);
      await r.open(tester, 'bad.md', [0xff, 0xfe, 0xfd, 0x00, 0x80]);
      expect(find.text("Cache can't open this file."), findsOneWidget);
      expect(r.bookNamed('Notes'), isNull);
    });
  });

  group('a vCard goes into the Contacts notebook, one entry per card', () {
    const one = 'BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Ada Lovelace\r\nEMAIL:ada@example.com\r\nX-CALLSIGN:W1AW\r\nNOTE:Met at the swap\r\nEND:VCARD\r\n';
    const two = 'BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Grace Hopper\r\nEND:VCARD\r\nBEGIN:VCARD\r\nVERSION:4.0\r\nFN:Alan Turing\r\nEMAIL:alan@example.com\r\nEND:VCARD\r\n';

    test('is told by extension or by its first line', () {
      expect(incomingKindOf('ada.vcf', const []), IncomingKind.vcard);
      expect(incomingKindOf('download', utf8.encode(one)), IncomingKind.vcard);
    });

    testWidgets('a single card: a Contacts notebook is made when there is none, and the card is an entry in it', (tester) async {
      final r = _Rig();
      await r.pump(tester);
      expect(r.nb.notebooks.where((n) => n.template == 'contacts'), isEmpty);
      await r.open(tester, 'ada.vcf', one);
      final book = r.bookNamed('Contacts')!;
      expect(book.template, 'contacts');
      final e = (await r.entriesOf(book.id)).single;
      expect(e.title, 'Ada Lovelace');
      expect(e.body, 'Met at the swap');
      expect(e.values.values, containsAll(['ada@example.com', 'W1AW']));
      expect(find.text('Added "Ada Lovelace" to Contacts.'), findsOneWidget);
    });

    testWidgets('several cards: one entry each, in the existing Contacts notebook; Show opens it', (tester) async {
      final r = _Rig();
      await r.pump(tester);
      await r.open(tester, 'ada.vcf', one);
      final book = r.bookNamed('Contacts')!;
      await r.open(tester, 'two.vcf', two);
      expect(r.nb.notebooks.where((n) => n.template == 'contacts'), hasLength(1));
      expect((await r.entriesOf(book.id)).map((e) => e.title), unorderedEquals(['Ada Lovelace', 'Grace Hopper', 'Alan Turing']));
      expect(find.text('Added 2 contacts to Contacts.'), findsOneWidget);
      await r.tap(tester, 'imported-show');
      expect(r.shownLists, [book.id]);
    });

    testWidgets('Undo removes every entry the file added, and keeps earlier ones', (tester) async {
      final r = _Rig();
      await r.pump(tester);
      await r.open(tester, 'ada.vcf', one);
      final book = r.bookNamed('Contacts')!;
      await r.open(tester, 'two.vcf', two);
      await r.tap(tester, 'imported-undo');
      expect((await r.entriesOf(book.id)).map((e) => e.title), ['Ada Lovelace']);
    });

    testWidgets('Undo also removes the Contacts notebook the file made', (tester) async {
      final r = _Rig();
      await r.pump(tester);
      await r.open(tester, 'two.vcf', two);
      expect(r.bookNamed('Contacts'), isNotNull);
      await r.tap(tester, 'imported-undo');
      expect(r.bookNamed('Contacts'), isNull);
    });

    testWidgets('a file with no card in it says Cache can\'t open it', (tester) async {
      final r = _Rig();
      await r.pump(tester);
      await r.open(tester, 'empty.vcf', 'nothing here');
      expect(find.text("Cache can't open this file."), findsOneWidget);
      expect(r.bookNamed('Contacts'), isNull);
    });
  });

  group('a file Cache does not know', () {
    testWidgets('says "Cache can\'t open this file." and imports nothing; no dialog', (tester) async {
      final r = _Rig();
      await r.pump(tester);
      final before = r.store.calls.length;
      await r.open(tester, 'photo.jpg', [1, 2, 3]);
      expect(find.text("Cache can't open this file."), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
      expect(r.store.calls.length, before);
    });

    testWidgets('a file the phone could not copy (empty path) says the same', (tester) async {
      final r = _Rig();
      await r.pump(tester);
      await r.openAt(tester, const IncomingFile(name: 'loop.gpx', path: ''));
      expect(find.text("Cache can't open this file."), findsOneWidget);
    });

    testWidgets('a file that is gone says the same', (tester) async {
      final r = _Rig();
      await r.pump(tester);
      await r.openAt(tester, const IncomingFile(name: 'loop.gpx', path: '/nonexistent/loop.gpx'));
      expect(find.text("Cache can't open this file."), findsOneWidget);
    });

    testWidgets('the copy in the cache folder is removed after it is read', (tester) async {
      final r = _Rig();
      await r.pump(tester);
      final f = await r.open(tester, 'x.txt', 'hi');
      expect(f.existsSync(), isFalse);
    });
  });

  group('the inbox', () {
    const ch = MethodChannel('co.cache/file-test');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    tearDown(() => messenger.setMockMethodCallHandler(ch, null));

    Future<void> push(Object? args) => messenger.handlePlatformMessage(ch.name, const StandardMethodCodec().encodeMethodCall(MethodCall('opened', args)), (_) {});

    // On Android the app outlives its phone screen: with the screen closed, the old interface is still built, and a file the new
    // activity pushes arrives before the lifecycle says "resumed" and the old interface is replaced (platform/phone_screen.dart).
    // An old interface that took the file would lose it with itself, so the file waits for the screen.
    testWidgets('no phone screen yet: a file waits and is not handed to the interface that is about to be replaced', (tester) async {
      final inbox = FileInbox(channel: ch);
      addTearDown(inbox.dispose);
      const file = IncomingFile(name: 'a.kml', path: '/c/1/a.kml');
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
      inbox.offer(file);
      expect(inbox.take(), isNull);
      expect(inbox.pending, [file]);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(inbox.take(), file);
    });

    testWidgets('a screen that comes after the file tells the listeners once its first frame is drawn', (tester) async {
      final inbox = FileInbox(channel: ch)..listenForScreen();
      addTearDown(inbox.dispose);
      var told = 0;
      inbox.addListener(() => told++);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
      inbox.offer(const IncomingFile(name: 'a.kml', path: '/c/1/a.kml'));
      expect(told, 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(told, 2, reason: 'a shell that was built before the screen resumed would otherwise never look again');
      expect(inbox.take()?.name, 'a.kml');
    });

    test('cold start: files the app was opened with are taken once at start', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      var taken = 0;
      messenger.setMockMethodCallHandler(ch, (call) async {
        if (call.method == 'take') {
          return taken++ == 0
              ? [
                  {'name': 'a.gpx', 'path': '/c/1/a.gpx'},
                  {'name': 'b.md', 'path': '/c/2/b.md'},
                ]
              : <Object?>[];
        }
        return null;
      });
      final inbox = FileInbox(channel: ch);
      await inbox.start();
      expect(inbox.pending, hasLength(2));
      expect(inbox.take(), const IncomingFile(name: 'a.gpx', path: '/c/1/a.gpx'));
      expect(inbox.take(), const IncomingFile(name: 'b.md', path: '/c/2/b.md'));
      expect(inbox.take(), isNull, reason: 'handed over once');
    });

    test('warm start: a file pushed while running is held and listeners are told', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      messenger.setMockMethodCallHandler(ch, (call) async => call.method == 'take' ? <Object?>[] : null);
      final inbox = FileInbox(channel: ch);
      var told = 0;
      inbox.addListener(() => told++);
      await inbox.start();
      expect(inbox.pending, isEmpty);
      await push({'name': 'a.kml', 'path': '/c/1/a.kml'});
      expect(told, 1);
      expect(inbox.take()?.name, 'a.kml');
      await push({'name': 'unreadable.gpx', 'path': ''});
      expect(inbox.take(), const IncomingFile(name: 'unreadable.gpx', path: ''));
    });

    test('the same file arriving twice (both native paths firing) is kept once; something that is not a file is ignored', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      messenger.setMockMethodCallHandler(ch, (call) async => call.method == 'take' ? <Object?>[] : null);
      final inbox = FileInbox(channel: ch);
      await inbox.start();
      await push({'name': 'a.gpx', 'path': '/c/1/a.gpx'});
      await push({'name': 'a.gpx', 'path': '/c/1/a.gpx'});
      await push('cachelink:x');
      expect(inbox.pending, hasLength(1));
    });

    test('with no native side nothing happens', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final inbox = FileInbox(channel: const MethodChannel('co.cache/none'));
      await inbox.start();
      expect(inbox.pending, isEmpty);
    });
  });

  // The screen that began the import is replaced while the import runs (the phone's second window, a rebuilt app): its own
  // messenger is gone when the line is due, so the line goes to the app's own messenger instead of throwing.
  group('the screen is gone when the import finishes', () {
    Future<_Rig> start(WidgetTester tester, ValueNotifier<bool> up, {_SlowStore? store}) async {
      final r = _Rig(store);
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      await r.nb.start();
      await tester.pumpWidget(MaterialApp(
        scaffoldMessengerKey: rootMessengerKey,
        theme: buildTheme(CacheThemeId.dark),
        home: ValueListenableBuilder<bool>(
          valueListenable: up,
          builder: (_, on, _) => on
              ? ScaffoldMessenger(
                  child: Scaffold(body: Builder(builder: (c) {
                    r.context = c;
                    return const SizedBox();
                  })))
              : const Scaffold(body: SizedBox()),
        ),
      ));
      return r;
    }

    Future<void> openThenDrop(WidgetTester tester, _Rig r, ValueNotifier<bool> up, String name, String content, {bool inStore = false}) async {
      final dir = Directory.systemTemp.createTempSync('open-in-cache-test');
      addTearDown(() => dir.existsSync() ? dir.deleteSync(recursive: true) : null);
      final file = File('${dir.path}/$name')..writeAsStringSync(content);
      Future<void> drop() async {
        up.value = false;
        await tester.pump();
      }

      if (inStore) (r.store as _SlowStore).beforeImport = drop;
      await tester.runAsync(() => openIncomingFile(
            r.context,
            IncomingFile(name: name, path: file.path),
            nb: r.nb,
            now: () => _now,
            templates: () async {
              if (!inStore) await drop();
              return _templates();
            },
            onShowList: r.shownLists.add,
            onOpenEntry: r.shownEntries.add,
          ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 500));
    }

    testWidgets('a KML: the places are added and the line shows', (tester) async {
      final up = ValueNotifier(true);
      final store = _SlowStore()..importPoints = [{'name': 'Camp', 'lat': 42.1, 'lon': -114.1, 'notes': null}];
      final r = await start(tester, up, store: store);
      await openThenDrop(tester, r, up, 'camp.kml', _kml, inStore: true);
      expect(find.byKey(const ValueKey('imported-bar')), findsOneWidget);
      expect(find.textContaining('1 place added to'), findsOneWidget);
    });

    testWidgets('a Markdown note: the entry is added and the line shows', (tester) async {
      final up = ValueNotifier(true);
      final r = await start(tester, up);
      await openThenDrop(tester, r, up, 'trip.md', 'Water at the spring.');
      expect(find.byKey(const ValueKey('imported-bar')), findsOneWidget);
      expect(find.textContaining('Added "trip" to'), findsOneWidget);
    });

    testWidgets('a vCard: the contact is added and the line shows', (tester) async {
      final up = ValueNotifier(true);
      final r = await start(tester, up);
      await openThenDrop(tester, r, up, 'ann.vcf', 'BEGIN:VCARD\nVERSION:3.0\nFN:Ann Lee\nEND:VCARD\n');
      expect(find.byKey(const ValueKey('imported-bar')), findsOneWidget);
      expect(find.textContaining('Added "Ann Lee" to'), findsOneWidget);
    });
  });

  // A file that opens Cache from closed arrives before the notebook list has been read. Handled then, it sees no notebooks and makes
  // new ones (a notebook named after the KML, a second "Notes"). It waits for the first load, so it behaves as it does warm.
  group('the notebook list is still loading when the file arrives', () {
    Future<(_Rig, Completer<void>)> start(WidgetTester tester, {required Future<void> Function(_SlowStore) seed}) async {
      final store = _SlowStore();
      await seed(store);
      store.calls.clear();
      final r = _Rig(store);
      final gate = Completer<void>();
      store.gateNotebooks = gate.future;
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        theme: buildTheme(CacheThemeId.dark),
        home: Scaffold(body: Builder(builder: (c) {
          r.context = c;
          return const SizedBox();
        })),
      ));
      return (r, gate);
    }

    Future<File> fileOf(String name, String content) async {
      final dir = Directory.systemTemp.createTempSync('open-in-cache-test');
      addTearDown(() => dir.existsSync() ? dir.deleteSync(recursive: true) : null);
      return File('${dir.path}/$name')..writeAsStringSync(content);
    }

    Future<void> settle(WidgetTester tester) async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 500));
    }

    Future<void> seedPlaces(_SlowStore s) async => s.call('saved_places');
    Future<void> seedNotes(_SlowStore s) async =>
        s.call('notebook_save', {'template': 'notes', 'def': {'name': 'Mesh Infrastructure', 'due_every': null, 'fields': []}});

    testWidgets('a KML is not handled until the list is read, and then lands in Places, not in a new notebook', (tester) async {
      final (r, gate) = await start(tester, seed: seedPlaces);
      r.store.importPoints = [
        {'name': 'Camp', 'lat': 42.1, 'lon': -114.1, 'notes': null},
      ];
      final file = await fileOf('camp.kml', _kml);
      await tester.runAsync(() async {
        final done = openIncomingFile(r.context, IncomingFile(name: 'camp.kml', path: file.path), nb: r.nb, now: () => _now, templates: () async => _templates());
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(r.store.importPaths, isEmpty, reason: 'not handled while the notebooks are still being read');
        gate.complete();
        await done;
      });
      await settle(tester);
      final places = r.nb.notebooks.singleWhere((n) => n.savedPlaces);
      expect((await r.entriesOf(places.id)).map((e) => e.title), ['Camp']);
      expect(r.nb.notebooks.where((n) => n.name == 'Imported places'), isEmpty);
      expect(find.textContaining('1 place added to'), findsOneWidget);
    });

    testWidgets('a Markdown note lands in the existing Notes-template notebook and no "Notes" is made', (tester) async {
      final (r, gate) = await start(tester, seed: seedNotes);
      final file = await fileOf('trip.md', 'Water at the spring.');
      await tester.runAsync(() async {
        final done = openIncomingFile(r.context, IncomingFile(name: 'trip.md', path: file.path), nb: r.nb, now: () => _now, templates: () async => _templates());
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(r.store.calls, isNot(contains('notebook_save')), reason: 'nothing is made before the list is read');
        gate.complete();
        await done;
      });
      await settle(tester);
      expect(r.bookNamed('Notes'), isNull);
      final mesh = r.bookNamed('Mesh Infrastructure')!;
      expect((await r.entriesOf(mesh.id)).map((e) => e.title), ['trip']);
      expect(find.textContaining('Added "trip" to Mesh Infrastructure.'), findsOneWidget);
    });

    testWidgets('a second note, after the wait, finds the same notebook and does not fail', (tester) async {
      final (r, gate) = await start(tester, seed: seedNotes);
      final first = await fileOf('one.md', 'One.');
      final second = await fileOf('two.md', 'Two.');
      await tester.runAsync(() async {
        final a = openIncomingFile(r.context, IncomingFile(name: 'one.md', path: first.path), nb: r.nb, now: () => _now, templates: () async => _templates());
        gate.complete();
        await a;
      });
      await settle(tester);
      await r.openAt(tester, IncomingFile(name: 'two.md', path: second.path));
      expect(r.bookNamed('Notes'), isNull);
      final mesh = r.bookNamed('Mesh Infrastructure')!;
      expect((await r.entriesOf(mesh.id)).map((e) => e.title).toSet(), {'one', 'two'});
      expect(find.text(kCantOpenFile), findsNothing);
      expect(find.textContaining('Added "two" to Mesh Infrastructure.'), findsOneWidget);
    });
  });
}

/// A notebook backend that can stop at the import, so a test can change the screen while the import runs, and can hold the
/// notebook list back, as a phone does while the app starts.
class _SlowStore extends FakeNotebookBackend {
  Future<void> Function()? beforeImport;
  Future<void>? gateNotebooks;

  @override
  Future<Map<String, dynamic>> call(String op, [Map<String, dynamic> args = const {}]) async {
    if (op == 'import') await beforeImport?.call();
    // The wait is capped, so a test that does not release the list in time fails instead of hanging.
    if (op == 'notebooks') await gateNotebooks?.timeout(const Duration(seconds: 2), onTimeout: () {});
    return super.call(op, args);
  }
}
