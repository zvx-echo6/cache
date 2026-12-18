import 'dart:io';

import 'package:cache/sharing/groups_models.dart';
import 'package:cache/video/token_store.dart';
import 'package:cache/video/video_prefs.dart';
import 'package:cache/video/video_state.dart';
import 'package:cache_search/cache_search.dart';
import 'package:flutter_test/flutter_test.dart';

import 'video_fake.dart';

void main() {
  late Directory dir;
  late MemoryTokenStore tokens;
  late VideoState v;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('video-state');
    tokens = MemoryTokenStore();
    v = VideoState(dirOverride: dir, nativeFactory: fakeVideoNative, tokens: tokens);
    await v.init();
  });

  tearDown(() async {
    v.dispose();
    await dir.delete(recursive: true);
  });

  test('adding and removing an instance', () async {
    expect(v.ready, isTrue);
    expect(v.instances, isEmpty);
    final i = await v.addInstance('tube.example.org');
    expect(i.name, 'Example PeerTube');
    expect(v.instances.single.host, 'tube.example.org');
    await expectLater(v.addInstance('nope.example'), throwsA(isA<CacheSearchException>()));
    await v.removeInstance(i.id);
    expect(v.instances, isEmpty);
  });

  test('login keeps tokens in the secure store, not the core, and logout forgets them', () async {
    final i = await v.addInstance('tube.example.org');
    await expectLater(v.login(i.id, 'alice', 'wrong'), throwsA(isA<CacheSearchException>().having((e) => e.code, 'code', 'auth_failed')));
    expect(tokens.values, isEmpty);
    await v.login(i.id, 'alice', 'right');
    expect(v.userOf(i.id), 'alice');
    expect(tokens.values['video.${i.id}.access'], 'A1');
    expect(tokens.values['video.${i.id}.refresh'], 'R1');
    expect(tokens.values.values.any((x) => x == 'right'), isFalse, reason: 'the password is never stored');
    await v.logout(i.id);
    expect(tokens.values, isEmpty);
    expect(v.userOf(i.id), isNull);
  });

  test('an expired access token is refreshed once and the call repeated', () async {
    final i = await v.addInstance('tube.example.org');
    await v.login(i.id, 'alice', 'right');
    final calls = <String?>[];
    var first = true;
    final out = await v.withToken<String>(i.id, (t) async {
      calls.add(t);
      if (first) {
        first = false;
        throw const CacheSearchException('auth_failed', 'expired');
      }
      return 'ok';
    });
    expect(out, 'ok');
    expect(calls, ['A1', 'A2'], reason: 'the second try uses the refreshed token');
    expect(tokens.values['video.${i.id}.access'], 'A2');
    expect(tokens.values['video.${i.id}.refresh'], 'R2');
  });

  test('a failed refresh drops the login', () async {
    final i = await v.addInstance('tube.example.org');
    await v.login(i.id, 'alice', 'right');
    tokens.values['video.${i.id}.refresh'] = 'R1';
    // the call is refused again after the refresh: the login is dropped
    await expectLater(
      v.withToken<String>(i.id, (t) async => throw const CacheSearchException('auth_failed', 'expired')),
      throwsA(isA<CacheSearchException>()),
    );
    expect(v.userOf(i.id), isNull, reason: 'still refused after the refresh: signed out');
    expect(tokens.values, isEmpty);
  });

  test('browse calls go through to the core', () async {
    final i = await v.addInstance('tube.example.org');
    final p = await v.list(i.id);
    expect(p.videos.single.title, 'Merry Christmas');
    expect((await v.channels(i.id)).channels.single.handle, 'big-clive');
    final d = await v.details(i.id, VideoFakeNative.uuid);
    expect(d.options.map((o) => o.key), ['720', '360', 'audio']);
    expect(d.options.first.size, 9000000);
    expect(d.downloadEnabled, isTrue);
    expect(d.captions.single.language, 'en');
  });

  test('a download shows progress, ends in the saved list, and resolves to the file', () async {
    final i = await v.addInstance('tube.example.org');
    final d = await v.details(i.id, VideoFakeNative.uuid);
    final task = await v.download(d, d.options[1]);
    expect(task.isActive, isTrue);
    await v.pollOnce();
    expect(task.done, 1000000);
    expect(task.fraction, closeTo(1 / 3, 0.001));
    await v.pollOnce();
    expect(task.phase, DownloadPhase.done);
    expect(v.saved.single.resolutionLabel, '360p');
    expect(v.savedBytes, 3000000);
    final t = await v.resolve(VideoFakeNative.uuid, instance: i.id, offsetS: 5);
    expect(t.isLocal, isTrue);
    expect(t.location, '/data/video.mp4');
    expect(t.offsetS, 5);
    await v.deleteSaved(v.saved.single);
    expect(v.saved, isEmpty);
    final s = await v.resolve('https://example.org/w/1TesHJPJ33Jz5TUP7TA7cu?start=1m', offsetS: 7);
    expect(s.isLocal, isFalse);
    expect(s.location, 'https://example.org/v.mp4');
  });

  test('a saved HLS video from before is rewritten as a plain MP4 in the background after start, and the list says so', () async {
    final hls = {...savedManifest(uuid: 'aaaaaaaa-0000-4000-8000-000000000001', title: 'Saved as HLS'), 'source': 'hls'};
    final w = VideoState(dirOverride: dir, nativeFactory: seededVideoNative([hls]), tokens: tokens)..repairAfter = Duration.zero;
    await w.init();
    expect(w.saved.single.source, 'hls');
    for (var i = 0; i < 100 && !w.saved.single.remuxed; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(w.saved.single.remuxed, isTrue, reason: 'the repair ran on its own after start and the list was read again');
    w.dispose();
  });

  test('a repair uses the local video delete, while a confirmed delete uses only the group hold', () async {
    final saved = savedManifest(uuid: VideoFakeNative.uuid, title: 'Saved video');
    final repaired = VideoState(dirOverride: dir, nativeFactory: seededVideoNative([saved]), tokens: tokens);
    final group = VideoState(dirOverride: dir, nativeFactory: seededVideoNative([saved]), tokens: tokens);
    addTearDown(repaired.dispose);
    addTearDown(group.dispose);
    final calls = <String>[];
    final deletion = GroupDeletion((method, args) async {
      calls.add(method);
      if (method == 'group_delete_item') {
        expect(args['id'], 'catalogue-video');
        return {'ok': true};
      }
      expect(args['path'], saved['path']);
      return {
        'enabled': true,
        'item': {'id': 'catalogue-video', 'active_circles': [{'group': 'g', 'kind': 'videos'}]},
      };
    }, enabled: () => true);
    repaired.groupDeletion = deletion;
    group.groupDeletion = deletion;
    await repaired.init();
    await repaired.deleteSaved(repaired.saved.single, groupDelete: false);
    expect(repaired.saved, isEmpty);
    expect(calls, isEmpty);
    await group.init();
    await group.deleteSaved(group.saved.single);
    expect(calls, ['group_item_for_path', 'group_delete_item']);
    // The fake video core still returns its immutable test manifest. An
    // ordinary core delete would have removed it.
    expect(group.saved, hasLength(1));
  });

  test('partial video removal stays local; installed rows and instance removal hold their catalogue item', () async {
    final saved = savedManifest(uuid: VideoFakeNative.uuid, title: 'Saved video');
    final group = VideoState(dirOverride: dir, nativeFactory: seededVideoNative([saved]), tokens: tokens);
    addTearDown(group.dispose);
    final held = <Object?>[];
    group.groupDeletion = GroupDeletion((method, args) async {
      if (method == 'group_delete_item') {
        held.add(args['id']);
        return {'ok': true};
      }
      expect(args['path'], saved['path']);
      return {
        'enabled': true,
        'item': {'id': 'catalogue-video', 'active_circles': [{'group': 'g', 'kind': 'videos'}]},
      };
    }, enabled: () => true);
    await group.init();
    final site = group.saved.single.instance;
    DownloadTask task(String uuid) => DownloadTask(instance: site, uuid: uuid, title: uuid, choice: '360', label: '360p')
      ..phase = DownloadPhase.failed;
    final partial = task('not-installed');
    group.tasks.add(partial);
    await group.remove(partial);
    expect(held, isEmpty);
    final installed = task(VideoFakeNative.uuid);
    group.tasks.add(installed);
    await group.remove(installed);
    expect(held, ['catalogue-video']);
    held.clear();
    await group.removeInstance(site, deleteDownloads: true);
    expect(held, ['catalogue-video']);
    expect(group.saved, hasLength(1), reason: 'the fake native list is unchanged when no local delete ran');
  });

  test('error texts are for people', () {
    expect(videoErrorText(const CacheSearchException('fetch_failed', 'x')), contains("Can't reach"));
    expect(videoErrorText(const CacheSearchException('no_space', 'x')), contains('free space'));
    expect(videoErrorText(const CacheSearchException('unsupported', 'turned downloads off')), 'turned downloads off');
  });

  test('a full inventory pass with a confirmed hold drops video positions and finished rows', () async {
    const site = 'site';
    DownloadTask task(String uuid, DownloadPhase phase) =>
        DownloadTask(instance: site, uuid: uuid, title: uuid, choice: '360', label: '360p')..phase = phase;
    final removed = task('removed', DownloadPhase.done);
    final kept = task('kept', DownloadPhase.done);
    final retry = task('failed', DownloadPhase.failed);
    v.tasks.addAll([removed, kept, retry]);
    String key(String uuid) => VideoPrefs.keyOf(instance: site, uuid: uuid);
    for (final id in ['removed', 'kept', 'stream']) {
      v.prefs.setPosition(key(id), const Duration(seconds: 25), const Duration(minutes: 2));
    }
    final snapshot = GroupSyncSnapshot.fromJson({
      'enabled': true, 'state': 'ok', 'epoch': 'reset', 'cursor': 1, 'groups': [],
      'inventory': [{
        'id': 'kept', 'kind': 'videos', 'private': false, 'managed': false, 'active_circles': [],
        'unit': {'folder': 'videos', 'name': 'site/kept', 'path': '${dir.path}/downloads/site/kept'},
        'files': [{'folder': 'videos', 'relative_path': 'downloads/site/kept/manifest.json', 'path': '${dir.path}/downloads/site/kept/manifest.json'}],
      }],
    });
    final hold = GroupSyncChange.fromJson({
      'epoch': 'reset', 'cursor': 1, 'id': 'removed', 'kind': 'videos', 'type': 'hold',
      'files': [], 'previous_files': [
        {'folder': 'videos', 'relative_path': 'downloads/site/removed/manifest.json', 'path': '${dir.path}/downloads/site/removed/manifest.json'},
      ],
    });
    await v.applyGroupChanges(GroupSyncUpdate(snapshot, [hold], full: true));
    expect(v.tasks, [kept, retry]);
    expect(v.prefs.positionOf(key('removed')), isNull);
    expect(v.prefs.positionOf(key('kept')), const Duration(seconds: 25));
    expect(v.prefs.positionOf(key('stream')), const Duration(seconds: 25));
  });

  test('a restart with no proven hold keeps the saved and streamed positions', () async {
    final file = File('${dir.path}/video-prefs.json');
    final before = VideoPrefs(file: file);
    const position = Duration(seconds: 25);
    const length = Duration(minutes: 2);
    String key(String uuid) => VideoPrefs.keyOf(instance: 'site', uuid: uuid);
    GroupSyncUpdate pass(String epoch, List<String> videos) => GroupSyncUpdate(GroupSyncSnapshot.fromJson({
      'enabled': true, 'state': 'ok', 'epoch': epoch, 'cursor': 1, 'groups': [],
      'inventory': [
        for (final video in videos)
          {
            'id': video, 'kind': 'videos', 'private': false, 'managed': false, 'active_circles': [],
            'unit': {'folder': 'videos', 'name': 'site/$video', 'path': '${dir.path}/downloads/site/$video'},
            'files': [],
          },
      ],
    }), [], full: true);
    before.setPosition(key('held'), position, length);
    before.setPosition(key('ordinary'), position, length);
    await before.applyGroupDeletes(pass('original', ['held', 'ordinary']));
    before.setPosition(key('stream'), position, length);
    await before.flush();
    File('${dir.path}/downloads/site/ordinary/manifest.json').createSync(recursive: true);

    final after = VideoPrefs(file: file);
    await after.applyGroupDeletes(pass('reset', []), videosRoot: dir);
    await after.load();
    expect(after.positionOf(key('held')), position);
    expect(after.positionOf(key('ordinary')), position);
    expect(after.positionOf(key('stream')), position);
    final reloaded = VideoPrefs(file: file);
    await reloaded.load();
    expect(reloaded.positionOf(key('held')), position);
  });

  test('an unready video reader keeps positions and task rows during reconciliation', () async {
    final state = VideoState(dirOverride: dir, nativeFactory: fakeVideoNative, tokens: tokens);
    addTearDown(state.dispose);
    final task = DownloadTask(instance: 'site', uuid: 'held', title: 'Held', choice: '360', label: '360p')..phase = DownloadPhase.done;
    state.tasks.add(task);
    const position = Duration(seconds: 25);
    final key = VideoPrefs.keyOf(instance: 'site', uuid: 'held');
    state.prefs.setPosition(key, position, const Duration(minutes: 2));
    final snapshot = GroupSyncSnapshot.fromJson({
      'enabled': true, 'state': 'ok', 'epoch': 'reset', 'cursor': 1, 'groups': [], 'inventory': [],
    });
    await state.applyGroupChanges(GroupSyncUpdate(snapshot, [], full: true));
    expect(state.tasks, [task]);
    expect(state.prefs.positionOf(key), position);
  });

  test('a reset keeps unavailable and Linked-arriving videos and reconciles the confirmed hold', () async {
    String key(String uuid) => VideoPrefs.keyOf(instance: 'site', uuid: uuid);
    const position = Duration(seconds: 25);
    Map<String, dynamic> item(String id) => {
      'id': id, 'kind': 'videos', 'private': false, 'managed': false, 'active_circles': [],
      'files': [
        {'folder': 'videos', 'relative_path': 'downloads/site/$id/manifest.json', 'path': '${dir.path}/downloads/site/$id/manifest.json'},
      ],
    };
    final previous = GroupSyncSnapshot.fromJson({
      'enabled': true, 'state': 'ok', 'epoch': 'old', 'cursor': 1, 'groups': [],
      'inventory': [item('held'), item('unavailable'), item('linked')],
    });
    // Linked has installed a manifest at the held video's old path before the
    // video reader picks up the replacement.
    File('${dir.path}/downloads/site/linked/manifest.json').createSync(recursive: true);
    for (final id in ['held', 'unavailable', 'linked']) {
      v.tasks.add(DownloadTask(instance: 'site', uuid: id, title: id, choice: '360', label: '360p')..phase = DownloadPhase.done);
      v.prefs.setPosition(key(id), position, const Duration(minutes: 2));
    }
    final current = {
      'enabled': true, 'state': 'ok', 'epoch': 'new', 'cursor': 1, 'inventory': [],
      'groups': [
        {'group': 'group', 'name': 'Group', 'on': true, 'kinds': [
          {'kind': 'videos', 'on': true, 'publication': 'received', 'status': 'unavailable', 'selection': [
            {'id': 'unavailable', 'kind': 'videos', 'selected': true, 'private': false,
              'publication': 'received', 'status': 'unavailable', 'active_circles': []},
          ]},
        ]},
      ],
    };
    final update = await GroupSyncUpdate.read((method, _) async => switch (method) {
      'group_changes_since' => {'enabled': true, 'state': 'ok', 'epoch': 'new', 'cursor': 1, 'reset': true, 'changes': []},
      'group_snapshot' => current,
      'group_recovery_list' => {'items': [{'itemId': 'held'}, {'itemId': 'unavailable'}, {'itemId': 'linked'}]},
      _ => throw StateError(method),
    }, previous.checkpoint, current: previous);
    await v.applyGroupChanges(update!);
    expect(v.tasks.map((task) => task.uuid), ['unavailable', 'linked']);
    expect(v.prefs.positionOf(key('held')), isNull);
    expect(v.prefs.positionOf(key('unavailable')), position);
    expect(v.prefs.positionOf(key('linked')), position);
  });
}
