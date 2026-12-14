import 'dart:ffi';
import 'dart:io';
import 'package:ffi/ffi.dart';

final _libc = DynamicLibrary.process();
final _open = _libc
    .lookupFunction<
      Int32 Function(Pointer<Utf8>, Int32),
      int Function(Pointer<Utf8>, int)
    >('open');
final _close = _libc.lookupFunction<Int32 Function(Int32), int Function(int)>(
  'close',
);
final _flock = _libc
    .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
      'flock',
    );
final _kill = _libc
    .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
      'kill',
    );
final _errno = _libc
    .lookupFunction<Pointer<Int32> Function(), Pointer<Int32> Function()>(
      Platform.isAndroid
          ? '__errno'
          : Platform.isLinux
          ? '__errno_location'
          : '__error',
    );

final _geteuid = _libc.lookupFunction<Uint32 Function(), int Function()>(
  'geteuid',
);
int userId() => _geteuid();

/// flock is associated with this open file description, unlike POSIX record
/// locks: two isolates in one process must also exclude one another.
int? tryLock(String path, {bool shared = false}) {
  final native = path.toNativeUtf8();
  final int fd;
  final flags =
      2 |
      (Platform.isLinux || Platform.isAndroid
          ? 0x20000 | 0x80000
          : 0x100 | 0x1000000); // O_RDWR | O_NOFOLLOW | O_CLOEXEC
  try {
    fd = _open(native, flags);
  } finally {
    malloc.free(native);
  }
  if (fd < 0)
    throw FileSystemException('Could not open temporary-write lock', path);
  if (_flock(fd, (shared ? 1 : 2) | 4) == 0)
    return fd; // LOCK_SH/LOCK_EX | LOCK_NB
  final error = _errno().value;
  _close(fd);
  if (error == 11 || error == 35) return null; // EAGAIN / EWOULDBLOCK
  throw FileSystemException(
    'Could not lock temporary output',
    path,
    OSError('', error),
  );
}

void unlock(int fd) {
  _flock(fd, 8);
  _close(fd);
} // LOCK_UN, including transient forked copies

bool processGone(int pid) =>
    pid > 0 && _kill(pid, 0) != 0 && _errno().value == 3; // ESRCH, never EPERM
