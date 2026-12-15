import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'package:ffi/ffi.dart';
import 'package:cache_files/temporary_cleanup.dart';
import 'package:cache_files/temporary_file.dart';

typedef _CleanupC = Int64 Function(Pointer<Utf8>, Int32);
typedef _Cleanup = int Function(Pointer<Utf8>, int);

/// No core handle is needed: recovery must also work when a full disk prevents
/// SQLite initialization. Both app and helper ship this native entry point.
Future<int> recoverTemporaryFiles(
  Directory root, {
  bool delete = true,
  bool scratch = false,
  bool retiredPacks = false,
}) => Isolate.run(
  () => _recoverTemporaryFiles(
    root,
    delete: delete,
    scratch: scratch,
    retiredPacks: retiredPacks,
  ),
);

int _recoverTemporaryFiles(
  Directory root, {
  bool delete = true,
  bool scratch = false,
  bool retiredPacks = false,
}) {
  return _nativeCleanup(root, (delete ? 1 : 0) | (retiredPacks ? 2 : 0) | (scratch ? 8 : 0)) +
      recoverDartTemps(
        root,
        delete: delete,
        retiredPacks: retiredPacks,
        scratchPrefixes: scratch ? const ['own-library', 'template'] : const [],
      ) +
      (scratch
          ? TemporaryDirectory.recover(
              Directory('${root.path}/technical-recording-share'),
              'diagnostic-export-',
              delete: delete,
            )
          : 0);
}

int _nativeCleanup(Directory root, int flags) {
  final lib = Platform.isIOS || Platform.isMacOS
      ? DynamicLibrary.process()
      : DynamicLibrary.open(
          Platform.isWindows ? 'cache_search.dll' : 'libcache_search.so',
        );
  final call = lib.lookupFunction<_CleanupC, _Cleanup>('cs_temp_cleanup');
  final path = root.path.toNativeUtf8();
  final int native;
  try {
    native = call(path, flags);
  } finally {
    malloc.free(path);
  }
  if (native < 0) {
    throw FileSystemException(
      'Temporary files could not be checked',
      root.path,
    );
  }
  return native;
}

Future<int> recoverSystemTemporaryFiles({bool delete = true}) => Isolate.run(
  () =>
      _nativeCleanup(Directory.systemTemp, 4 | (delete ? 1 : 0)) +
      TemporaryDirectory.recover(
        Directory.systemTemp,
        'pdfindex',
        delete: delete,
      ),
);
