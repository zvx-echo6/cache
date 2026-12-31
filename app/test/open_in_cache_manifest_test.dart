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

  List<String> mimeTypes(String filter) => [for (final m in RegExp(r'android:mimeType="([^"]*)"').allMatches(filter)) m.group(1)!];
  final sends = filters.where((f) => f.contains('android.intent.action.SEND')).toList(); // matches SEND_MULTIPLE too

  test('the share menu offers Cache for contacts: one SEND / SEND_MULTIPLE filter, vCard types only', () {
    final share = sends.where((f) => f.contains('"android.intent.action.SEND"') && f.contains('"android.intent.action.SEND_MULTIPLE"'));
    expect(share, hasLength(1));
    expect(share.single, contains('android.intent.category.DEFAULT'));
    expect(mimeTypes(share.single).toSet(), {'text/vcard', 'text/x-vcard'});
    expect(mimeTypes(share.single), hasLength(2));
  });

  test('no SEND filter anywhere has a wildcard or any type but vCard', () {
    for (final f in sends) {
      final types = mimeTypes(f);
      expect(types, isNotEmpty);
      expect(types.every((t) => t == 'text/vcard' || t == 'text/x-vcard'), isTrue, reason: 'Cache must not appear in the share menu for anything but contacts: $types');
      expect(f.contains('*'), isFalse);
    }
  });

  test('MainActivity is one instance that other apps reach through onNewIntent, with no shared task', () {
    expect(manifest, contains('android:launchMode="singleTask"'));
    expect(manifest, contains('android:taskAffinity=""'));
  });
}
