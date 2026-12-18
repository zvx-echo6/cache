import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../../../app/lib/notebook/notebook_store.dart';
import '../../../app/test/support/group_notebook_fixture.dart';
import '../../../packages/cache_search/lib/src/core_dispatch.dart';
import '../bin/line_protocol.dart';
import '../bin/notebook_sync_host.dart';

void main() {
  test('browser requests cannot call the helper’s internal group notebook store operations', () async {
    final dispatcher = CoreDispatcher(() => throw StateError('An internal notebook op reached the browser dispatcher'));
    for (final op in ['group_sync_identities', 'group_sync_save_notebook', 'group_sync_save_entry']) {
      final reply =
          jsonDecode(
                await handleLine(
                  jsonEncode({
                    'id': 1,
                    'op': 'notebook',
                    'args': {'op': op, 'args': {}},
                  }),
                  dispatcher,
                ),
              )
              as Map;
      expect(reply['ok'], isFalse);
      expect(reply['error']['code'], 'forbidden');
    }
  });

  test('headless group notebook passes run with the linked share off and call recovery', () async {
    final root = Directory.systemTemp.createTempSync('group-notebook-helper');
    addTearDown(() => root.deleteSync(recursive: true));
    final network = GroupNotebookNetwork();
    final phone = GroupNotebookDevice(root, 'phone', network);
    final helper = GroupNotebookDevice(root, 'helper', network);
    final host = NotebookSyncHost(
      support: helper.support,
      store: helper.store,
      shareOn: () => false,
      groupExchange: helper.exchange,
      holdGroupDelete: helper.hold,
      onHeldDelete: (text, key) => helper.activities.add((text, key)),
      log: helper.logs.add,
      clock: () => DateTime.fromMillisecondsSinceEpoch(helper.clock, isUtc: true),
    );
    addTearDown(host.stop);
    final camp = phone.book('Camp');
    final entry = phone.entry(camp, 'Field entry', photos: ['image']);
    await phone.photo('image', [7, 8, 9]);
    await phone.pass();
    await host.start();
    expect(host.passes, 0);
    expect(helper.entries[entry.id]!['title'], 'Field entry');
    final photo = (helper.entries[entry.id]!['photos'] as List).single['id'] as String;
    expect(await helper.store.photoBytes(photo), [7, 8, 9]);
    phone.advance(1000);
    phone.entries.remove(entry.id);
    await phone.pass();
    await host.shareChanged({'group-notebooks'});
    expect(helper.entries.containsKey(entry.id), isFalse);
    expect(helper.held.single.kind, IncomingNotebookDeleteKind.entry);
    expect(helper.held.single.attribution.memberId, 'phone');
    expect(helper.activities.single, (
      'PHONE deleted held fixture in Family · Restore it from Recently deleted',
      'notebook:held-1',
    ));
    expect(helper.logs.any((line) => line.startsWith('delete held: key=linked:held-1 kind=entry ')), isTrue);
    expect(helper.hardDeletes, isEmpty);
  });
}
