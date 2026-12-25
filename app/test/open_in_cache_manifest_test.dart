// The Android manifest's "Open in Cache" parts that no phone-free test can run: which files the system offers Cache for, and how
// MainActivity is launched. A guard on the text of the manifest; the behaviour itself is checked on a phone.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
  final filters = [for (final f in manifest.split('<intent-filter').skip(1)) f.substring(0, f.indexOf('</intent-filter>'))];

  test('a file from the Files app (octet-stream, a content: URI with no extension in its path) is offered to Cache', () {
    final open = filters.where((f) =>
        f.contains('android.intent.action.VIEW') && f.contains('android:mimeType="application/octet-stream"') && f.contains('android:scheme="content"'));
    expect(open, isNotEmpty);
    expect(open.any((f) => !f.contains('pathPattern') && !f.contains('pathSuffix')), isTrue,
        reason: 'a path pattern hides every file whose content: URI has no .gpx in its path');
  });

  test('Cache is not offered every file: no */* type', () {
    expect(manifest.contains('android:mimeType="*/*"'), isFalse);
  });

  test('MainActivity is one instance that other apps reach through onNewIntent, with no shared task', () {
    expect(manifest, contains('android:launchMode="singleTask"'));
    expect(manifest, contains('android:taskAffinity=""'));
  });
}
