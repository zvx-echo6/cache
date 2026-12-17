import 'dart:io';
import 'dart:typed_data';

import 'package:cache/app_fs.dart';
import 'package:cache/browse/web/file_drop_zone.dart';
import 'package:cache/browse/web/local_files.dart';
import 'package:cache/notebook/notebook_state.dart';
import 'package:cache/notebook/places.dart';
import 'package:cache/screens/notebooks/entry_editor.dart';
import 'package:cache/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/notebook_fake.dart';

class _File implements LocalFile {
  _File(this.name, this.bytes);

  @override
  final String name;
  final List<int> bytes;

  @override
  int get size => bytes.length;

  @override
  Future<Uint8List> readAll() async => Uint8List.fromList(bytes);
}

/// The browser's drop listener, driven by the test.
class _Drops implements DropListener {
  void Function(bool active)? onActive;
  void Function(List<LocalFile> files)? onDrop;
  bool disposed = false;

  DropListener make({required void Function(bool active) onActive, required void Function(List<LocalFile> files) onDrop}) {
    this.onActive = onActive;
    this.onDrop = onDrop;
    return this;
  }

  @override
  void dispose() => disposed = true;
}

void main() {
  testWidgets('files dropped on an entry are attached as the Attach file chooser attaches them', (tester) async {
    tester.view.physicalSize = const Size(900, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final dir = Directory.systemTemp.createTempSync('cache-drop-test');
    addTearDown(() => dir.deleteSync(recursive: true));
    // the server's file ops make the folders; the VM's stand-in does not
    Directory('${dir.path}/notebook/files').createSync(recursive: true);
    final store = FakeNotebookBackend();
    final nb = NotebookState(backend: store, mediaDir: () async => dir, fs: createAppFs(supportOverride: dir));
    await tester.runAsync(nb.start);
    final drops = _Drops();
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(CacheThemeId.dark),
      home: EntryEditor(notebook: nb, book: nb.journal!, places: PlaceChoices.none, dropListener: drops.make),
    ));
    await tester.pump();
    expect(find.byKey(const ValueKey('file-drop-overlay')), findsNothing);
    // dragging a file over the page shows what dropping does
    drops.onActive!(true);
    await tester.pump();
    expect(find.byKey(const ValueKey('file-drop-overlay')), findsOneWidget);
    expect(find.text('Drop to attach to this entry'), findsOneWidget);
    drops.onActive!(false);
    await tester.pump();
    expect(find.byKey(const ValueKey('file-drop-overlay')), findsNothing);
    // two files dropped: both are written on the server's side and listed under Documents
    await tester.runAsync(() async {
      drops.onDrop!([_File('scan.pdf', [1, 2, 3]), _File('notes.txt', [4, 5])]);
    });
    for (var i = 0; i < 100 && find.text('notes.txt').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pump();
    }
    expect(find.text('scan.pdf'), findsOneWidget);
    expect(find.text('notes.txt'), findsOneWidget);
    final written = dir.listSync(recursive: true).whereType<File>().map((f) => f.lengthSync()).toList()..sort();
    expect(written, containsAll([2, 3]));
    // leaving the entry takes the listener off the page
    await tester.pumpWidget(const SizedBox());
    expect(drops.disposed, isTrue);
  });

  testWidgets('a disabled drop zone shows nothing and passes nothing on', (tester) async {
    final drops = _Drops();
    var got = 0;
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(CacheThemeId.dark),
      home: FileDropZone(label: 'Drop here', enabled: false, onFiles: (_) => got++, makeListener: drops.make, child: const Text('page')),
    ));
    drops.onActive!(true);
    drops.onDrop!([_File('a.pdf', [1])]);
    await tester.pump();
    expect(find.byKey(const ValueKey('file-drop-overlay')), findsNothing);
    expect(got, 0);
  });
}
