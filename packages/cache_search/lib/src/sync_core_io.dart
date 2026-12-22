// dart:ffi binding of the sharing and sync functions (cs_sync_* in native/include/cache_search.h).
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

import 'errors.dart';
import 'sync_core_lifetime.dart';

typedef _OpenC = Pointer<Void> Function(Pointer<Utf8>);
typedef _OpenReservedC = Pointer<Void> Function(Pointer<Utf8>, Pointer<Void>);
typedef _CallC =
    Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>);
typedef _CloseC = Void Function(Pointer<Void>);
typedef _Close = void Function(Pointer<Void>);
typedef _FreeC = Void Function(Pointer<Utf8>);
typedef _Free = void Function(Pointer<Utf8>);
typedef _TakeLogC = Pointer<Utf8> Function();
typedef _TakeLog = Pointer<Utf8> Function();
typedef _ErrC = Pointer<Utf8> Function(Pointer<Void>);

/// The core library: [path] when given (the Cache Server helper, which is told the library's full path), else the platform's name.
DynamicLibrary _openLib([String? path]) {
  if (path != null) return DynamicLibrary.open(path);
  if (Platform.isAndroid || Platform.isLinux) {
    return DynamicLibrary.open('libcache_search.so');
  }
  if (Platform.isWindows) return DynamicLibrary.open('cache_search.dll');
  if (Platform.isIOS || Platform.isMacOS) return DynamicLibrary.process();
  throw UnsupportedError('Unsupported platform: ${Platform.operatingSystem}');
}

String? _take(DynamicLibrary lib, Pointer<Utf8> p) {
  if (p == nullptr) return null;
  final s = p.toDartString();
  lib.lookupFunction<_FreeC, _Free>('cs_free_string')(p);
  return s;
}

Map<String, dynamic> decodeSyncReply(String method, String? reply) {
  final value = reply == null ? null : jsonDecode(reply);
  if (value is! Map<String, dynamic>) {
    throw CacheSearchException('sync', 'No answer from the sync engine');
  }
  // This refusal tells the caller to run the owner check and retry.
  if (method == 'group_recovery_restore' &&
      value['ok'] == false &&
      value['error'] == 'proof_required' &&
      value['reshares'] == true) {
    return value;
  }
  // The stable failure kind is for callers. The error text is for people.
  // Bluetooth session health is part of the successful status payload.
  if (value['error'] is String) {
    throw CacheSearchException.fromWire({
      'code': value['kind'] is String ? value['kind'] : 'sync',
      'message': value['error'],
      'items': value['items'],
    });
  }
  return value;
}

/// The sync engine: identity, links, shared folders and transfers, all in the Rust core. Every call runs off the UI thread (a
/// call such as `link` waits for the other device).
class SyncCore {
  SyncCore._(this._address, this._path);

  final int _address;
  final String? _path;
  final _lifetime = SyncCoreLifetime();

  /// The lines the engine has said about its start (one per step, with the time since it began) since the last call, oldest first;
  /// they are cleared. The engine never calls into Dart (a callback aborted the process in a background isolate): the app asks, after
  /// an open returns and now and then while one is still running. Quick, and safe from any isolate. Where the core is not there, or is
  /// older and lacks the function, there are none.
  static List<String> takeLog({String? libraryPath}) {
    try {
      final lib = _openLib(libraryPath);
      final take = lib.lookupFunction<_TakeLogC, _TakeLog>('cs_sync_take_log');
      final text = _take(lib, take());
      if (text == null) return const [];
      final j = jsonDecode(text);
      return j is List
          ? [
              for (final l in j)
                if (l is String) l,
            ]
          : const [];
    } catch (_) {
      return const [];
    }
  }

  /// Starts the engine with [config] (`dir`, `name`, and the optional discovery and relay settings). [libraryPath] is the full path of
  /// the core library, for a host that was given it (the Cache Server helper); the apps leave it out and the platform's name is used.
  static Future<SyncCore> open(
    Map<String, Object?> config, {
    String? libraryPath,
    Future<Map<String, Object?>> Function()? prepare,
  }) async {
    final reservation = prepare == null ? 0 : await _reserveFolder(config['dir'] as String, libraryPath);
    try {
      final cfg = jsonEncode(prepare == null ? config : await prepare());
      final address = await _openSyncNative(cfg, reservation, libraryPath);
      return SyncCore._(address, libraryPath);
    } finally {
      if (reservation != 0) {
        _openLib(libraryPath).lookupFunction<_CloseC, _Close>('cs_sync_release')(Pointer<Void>.fromAddress(reservation));
      }
    }
  }

  /// One method with [args]; the answer, or a [CacheSearchException] with the engine's reason.
  Future<Map<String, dynamic>> call(
    String method, [
    Map<String, Object?> args = const {},
  ]) async {
    if (!_lifetime.tryAcquire()) {
      throw CacheSearchException('sync', 'Sharing is stopped');
    }
    try {
      final address = _address;
      final path = _path;
      final a = jsonEncode(args);
      final out = await _callNative(address, path, method, a);
      return decodeSyncReply(method, out);
    } finally {
      _lifetime.release();
    }
  }

  Future<void> close() {
    // Capture only primitives for the worker. The lifetime object/this must not
    // enter Isolate.run's closure context.
    final address = _address;
    final path = _path;
    return _lifetime.close(() => _closeNative(address, path));
  }
}

int _requireHandle(DynamicLibrary lib, Pointer<Void> handle) {
  if (handle != nullptr) return handle.address;
  final err = _take(lib, lib.lookupFunction<_ErrC, _ErrC>('cs_last_error')(nullptr));
  throw CacheSearchException.fromJson(err);
}

Future<int> _reserveFolder(String dir, String? path) => Isolate.run(() {
  final lib = _openLib(path);
  final reserve = lib.lookupFunction<_OpenC, _OpenC>('cs_sync_reserve');
  return _requireHandle(lib, using((a) => reserve(dir.toNativeUtf8(allocator: a))));
});

Future<int> _openSyncNative(String cfg, int reservation, String? path) => Isolate.run(() {
  final lib = _openLib(path);
  final handle = using((a) {
    final json = cfg.toNativeUtf8(allocator: a);
    if (reservation == 0) return lib.lookupFunction<_OpenC, _OpenC>('cs_sync_open')(json);
    final open = lib.lookupFunction<_OpenReservedC, _OpenReservedC>('cs_sync_open_reserved');
    return open(json, Pointer<Void>.fromAddress(reservation));
  });
  return _requireHandle(lib, handle);
});

Future<void> _closeNative(int address, String? path) => Isolate.run(() {
  final lib = _openLib(path);
  lib.lookupFunction<_CloseC, _Close>('cs_sync_close')(
    Pointer<Void>.fromAddress(address),
  );
});

Future<String?> _callNative(
  int address,
  String? path,
  String method,
  String a,
) => Isolate.run(() {
  final lib = _openLib(path);
  final call = lib.lookupFunction<_CallC, _CallC>('cs_sync_call');
  return using(
    (al) => _take(
      lib,
      call(
        Pointer<Void>.fromAddress(address),
        method.toNativeUtf8(allocator: al),
        a.toNativeUtf8(allocator: al),
      ),
    ),
  );
});
