import 'dart:async';
import 'dart:convert';

import 'package:cache_search/src/errors.dart';
import 'package:cache_search/src/sync_core_io.dart' show decodeSyncReply;
import 'package:cache_search/src/sync_core_lifetime.dart';
import 'package:flutter_test/flutter_test.dart';

Future<T> invoke<T>(
  SyncCoreLifetime life,
  Future<T> Function() operation,
) async {
  if (!life.tryAcquire()) {
    throw StateError('closed');
  }
  try {
    return await operation();
  } finally {
    life.release();
  }
}

void main() {
  test('the native file restore proof refusal remains a structured reply', () {
    const reply = '{"ok":false,"error":"proof_required","reshares":true}';
    expect(decodeSyncReply('group_recovery_restore', reply), {
      'ok': false, 'error': 'proof_required', 'reshares': true,
    });
    expect(() => decodeSyncReply('group_share_commit', reply), throwsA(isA<CacheSearchException>()));
    expect(
      () => decodeSyncReply('group_recovery_restore', '{"kind":"io","error":"Restore failed"}'),
      throwsA(isA<CacheSearchException>().having((error) => error.code, 'code', 'io')),
    );
  });

  test(
    'concurrent calls finish independently before one shared close',
    () async {
      final life = SyncCoreLifetime();
      final a = Completer<Object>(), b = Completer<Object>();
      var started = 0, freed = 0;
      final first = invoke(life, () {
        started++;
        return a.future;
      });
      final second = invoke(life, () {
        started++;
        return b.future;
      });
      expect(started, 2, reason: 'business calls are not serialized');
      final closing = life.close(() async {
        freed++;
      });
      expect(
        identical(
          closing,
          life.close(() async {
            fail('second native close');
          }),
        ),
        isTrue,
      );
      expect(life.tryAcquire(), isFalse, reason: 'fence is synchronous');
      var invokedAfterClose = false;
      await expectLater(
        invoke(life, () async {
          invokedAfterClose = true;
          return 1;
        }),
        throwsStateError,
      );
      expect(invokedAfterClose, isFalse);
      final resultB = Object();
      b.complete(resultB);
      expect(await second, same(resultB));
      expect(freed, 0);
      final resultA = Object();
      a.complete(resultA);
      expect(await first, same(resultA));
      await closing;
      expect(freed, 1);
      expect(
        identical(
          closing,
          life.close(() async {
            fail('repeat free');
          }),
        ),
        isTrue,
      );
    },
  );

  test(
    'failure releases only on actual settlement and preserves error and stack',
    () async {
      final life = SyncCoreLifetime();
      final pending = Completer<Object>();
      final original = StateError('original');
      final stack = StackTrace.current;
      Object? observed;
      StackTrace? observedStack;
      final call = invoke(life, () => pending.future).then<void>(
        (_) {
          fail('unexpected success');
        },
        onError: (Object e, StackTrace s) {
          observed = e;
          observedStack = s;
        },
      );
      var freed = 0;
      final closing = life.close(() async {
        freed++;
      });
      expect(freed, 0);
      pending.completeError(original, stack);
      await call;
      await closing;
      expect(observed, same(original));
      expect(observedStack, same(stack));
      expect(freed, 1);
    },
  );

  test('caller timeout does not release a still-running native call', () async {
    final life = SyncCoreLifetime();
    final pending = Completer<int>();
    final call = invoke(life, () => pending.future);
    await expectLater(
      call.timeout(Duration.zero),
      throwsA(isA<TimeoutException>()),
    );
    var freed = 0;
    final closing = life.close(() async {
      freed++;
    });
    await Future<void>.delayed(Duration.zero);
    expect(freed, 0);
    expect(life.tryAcquire(), isFalse);
    pending.complete(7);
    expect(await call, 7);
    await closing;
    expect(freed, 1);
  });

  test(
    'synchronous JSON encoding error releases admission before close',
    () async {
      final life = SyncCoreLifetime();
      await expectLater(
        invoke(life, () {
          jsonEncode(Object());
          return Future.value(1);
        }),
        throwsA(isA<JsonUnsupportedObjectError>()),
      );
      var freed = 0;
      await life.close(() async {
        freed++;
      });
      expect(freed, 1);
    },
  );

  test('native close failure is preserved and never retried', () async {
    final life = SyncCoreLifetime();
    final original = StateError('close failed');
    final stack = StackTrace.current;
    var freed = 0;
    final closing = life.close(() {
      freed++;
      return Future<void>.error(original, stack);
    });
    Object? observed;
    StackTrace? observedStack;
    await closing.then<void>(
      (_) {
        fail('unexpected success');
      },
      onError: (Object e, StackTrace s) {
        observed = e;
        observedStack = s;
      },
    );
    expect(observed, same(original));
    expect(observedStack, same(stack));
    expect(
      identical(
        closing,
        life.close(() async {
          fail('retry');
        }),
      ),
      isTrue,
    );
    expect(life.tryAcquire(), isFalse);
    expect(freed, 1);
  });
}
