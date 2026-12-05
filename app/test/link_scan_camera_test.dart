import 'dart:async';

import 'package:cache/sharing/link_scan_camera.dart';
import 'package:flutter_test/flutter_test.dart';

class _Camera {
  int stops = 0;
}

void main() {
  test('cancel while permission is pending stops the camera when permission eventually succeeds', () async {
    final permission = Completer<_Camera>();
    final camera = _Camera();
    final session = LinkCameraSession(acquire: () => permission.future, release: (_Camera c) => c.stops++);
    final opening = session.open();
    session.dispose();
    permission.complete(camera);
    expect(await opening, isNull);
    expect(camera.stops, 1);
    expect(session.owns(camera), isFalse);
  });

  test('an old permission success cannot replace or stop a newer camera', () async {
    final first = Completer<_Camera>();
    final second = Completer<_Camera>();
    var starts = 0;
    final session = LinkCameraSession(acquire: () => starts++ == 0 ? first.future : second.future, release: (_Camera c) => c.stops++);
    final oldOpening = session.open();
    final newOpening = session.open();
    final oldCamera = _Camera(), newCamera = _Camera();
    second.complete(newCamera);
    expect(await newOpening, same(newCamera));
    first.complete(oldCamera);
    expect(await oldOpening, isNull);
    expect(oldCamera.stops, 1);
    expect(newCamera.stops, 0);
    expect(session.owns(newCamera), isTrue);
    session.dispose();
    expect(newCamera.stops, 1);
  });

  test('a retired permission denial does not fail the new attempt', () async {
    final first = Completer<_Camera>();
    final second = Completer<_Camera>();
    var starts = 0;
    final session = LinkCameraSession(acquire: () => starts++ == 0 ? first.future : second.future, release: (_Camera c) => c.stops++);
    final oldOpening = session.open();
    final newOpening = session.open();
    first.completeError(StateError('permission denied'));
    expect(await oldOpening, isNull);
    final camera = _Camera();
    second.complete(camera);
    expect(await newOpening, same(camera));
    expect(session.owns(camera), isTrue);
    session.dispose();
  });

  test('current permission failures remain visible to the caller', () async {
    final session = LinkCameraSession<_Camera>(acquire: () => Future.error(StateError('permission denied')), release: (c) => c.stops++);
    await expectLater(session.open(), throwsStateError);
    session.dispose();
  });

  test('hiding or closing releases once, and a disposed scanner cannot reopen', () async {
    final camera = _Camera();
    var starts = 0;
    final session = LinkCameraSession(acquire: () async { starts++; return camera; }, release: (_Camera c) => c.stops++);
    expect(starts, 0, reason: 'constructing a scanner does not open the camera');
    expect(await session.open(), same(camera));
    session.stop();
    session.stop();
    session.dispose();
    expect(camera.stops, 1);
    expect(await session.open(), isNull);
    expect(starts, 1);
  });
}
