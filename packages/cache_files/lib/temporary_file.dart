import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'src/temp_lock_stub.dart'
    if (dart.library.ffi) 'src/temp_lock_ffi.dart'
    as native;

/// An output's stable temporary name is protected until close, including across
/// isolates/processes. Lock files stay permanently: removing them splits locks.
class TemporaryFile {
  TemporaryFile._(
    this.target,
    this.file,
    this._fd,
    this._windows,
    this._manageTemporary,
  );
  final File target;
  final File file;
  final int? _fd;
  final RandomAccessFile? _windows;
  final bool _manageTemporary;
  bool _closed = false;

  /// Independent atomic writes may overlap, including synchronous saves on an
  /// isolate with async IO outstanding. Their distinct temps need no shared
  /// writer lock. Recover only dead PID owners, or aged pre-PID names.
  static int recoverAtomicTemps(File target, {bool delete = true}) {
    if (!target.parent.existsSync()) return 0;
    var bytes = 0;
    final prefix = '.${target.uri.pathSegments.last}.';
    for (final entry in target.parent.listSync(followLinks: false)) {
      if (entry is! File) continue;
      final name = entry.uri.pathSegments.last;
      if (!name.startsWith(prefix) || !name.endsWith('.tmp')) continue;
      final token = name.substring(prefix.length, name.length - 4);
      if (token.startsWith('pid-')) {
        final match = RegExp(r'^pid-([0-9]+)-[0-9]+-[0-9]+$').firstMatch(token);
        if (match == null) continue;
        final owner = int.tryParse(match.group(1)!);
        if (owner == null) continue;
        if (!Platform.isWindows) {
          if (!native.processGone(owner)) continue;
        } else if (DateTime.now().difference(entry.lastModifiedSync()) <
            const Duration(minutes: 10)) {
          continue;
        }
      } else {
        if (!RegExp(r'^[0-9]+-[0-9]+$').hasMatch(token) ||
            DateTime.now().difference(entry.lastModifiedSync()) <
                const Duration(minutes: 10))
          continue;
      }
      try {
        bytes += entry.lengthSync();
        if (delete) entry.deleteSync();
      } on FileSystemException {
        if (entry.existsSync()) rethrow;
      }
    }
    return bytes;
  }

  static TemporaryFile? tryAcquire(
    File target, {
    File? lockFile,
    File? temporary,
    bool manageTemporary = true,
    bool createParent = true,
    bool shared = false,
  }) {
    final name = target.uri.pathSegments.last;
    if (createParent) {
      target.parent.createSync(recursive: true);
    } else if (!target.parent.existsSync()) {
      return null;
    }
    var hash = 0x811c9dc5;
    for (final byte in utf8.encode(name)) {
      hash = ((hash ^ byte) * 0x01000193) & 0xffffffff;
    }
    final lock =
        lockFile ??
        File(
          '${target.parent.path}/.cache-lock-${(hash & 63).toRadixString(16).padLeft(2, '0')}.cache-write-lock',
        );
    if (createParent) lock.parent.createSync(recursive: true);
    try {
      lock.createSync();
    } on FileSystemException {
      if (!createParent && !lock.parent.existsSync()) return null;
      rethrow;
    }
    int? fd;
    RandomAccessFile? windows;
    if (Platform.isWindows) {
      windows = lock.openSync(mode: FileMode.append);
      try {
        windows.lockSync(shared ? FileLock.shared : FileLock.exclusive);
      } on FileSystemException {
        windows.closeSync();
        return null;
      }
    } else {
      fd = native.tryLock(lock.path, shared: shared);
      if (fd == null) return null;
    }
    final writer = TemporaryFile._(
      target,
      temporary ?? File('${target.parent.path}/.$name.cache-pending'),
      fd,
      windows,
      manageTemporary,
    );
    try {
      if (manageTemporary) writer._clear();
    } catch (_) {
      writer.close();
      rethrow;
    }
    return writer;
  }

  static TemporaryFile acquireSync(File target, {File? lockFile}) =>
      tryAcquire(target, lockFile: lockFile) ??
      (throw FileSystemException(
        'Another writer owns this output',
        target.path,
      ));

  static Future<TemporaryFile> acquire(
    File target, {
    File? lockFile,
    File? temporary,
    bool manageTemporary = true,
  }) async {
    for (;;) {
      final writer = tryAcquire(
        target,
        lockFile: lockFile,
        temporary: temporary,
        manageTemporary: manageTemporary,
      );
      if (writer != null) return writer;
      // File ownership follows real process IO, including when a caller uses a
      // fake-clock zone. Schedule the retry in the root zone so it neither waits
      // for that clock nor spins on immediately completed filesystem wrappers.
      await Zone.root.run(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
    }
  }

  void _clear() {
    final type = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (type == FileSystemEntityType.link) {
      Link(file.path).deleteSync();
    } else if (type == FileSystemEntityType.file) {
      file.deleteSync();
    } else if (type != FileSystemEntityType.notFound) {
      throw FileSystemException('Temporary output is not a file', file.path);
    }
  }

  /// Older formats without a PID have a ten-minute grace period. A PID format
  /// is removed only after the kernel confirms its writer is gone. Unknown or
  /// inaccessible owners, recent files and links are left untouched.
  int recoverLegacy(
    String prefix,
    String suffix, {
    bool pidToken = false,
    DateTime? now,
    bool delete = true,
    bool Function(String token)? acceptToken,
  }) => recoverLegacyIn(
    target.parent,
    prefix,
    suffix,
    pidToken: pidToken,
    now: now,
    delete: delete,
    acceptToken: acceptToken,
  );

  static int recoverLegacyIn(
    Directory parent,
    String prefix,
    String suffix, {
    bool pidToken = false,
    DateTime? now,
    bool delete = true,
    bool Function(String token)? acceptToken,
  }) {
    var bytes = 0;
    for (final entry in parent.listSync(followLinks: false)) {
      if (entry is! File) continue;
      final name = entry.uri.pathSegments.last;
      if (!name.startsWith(prefix) ||
          !name.endsWith(suffix) ||
          name.length <= prefix.length + suffix.length)
        continue;
      final token = name.substring(prefix.length, name.length - suffix.length);
      if (acceptToken != null && !acceptToken(token)) continue;
      if (pidToken) {
        final pid = int.tryParse(token.split(RegExp(r'[.\-]')).first);
        if (pid == null || Platform.isWindows || !native.processGone(pid))
          continue;
      } else if ((now ?? DateTime.now()).difference(entry.lastModifiedSync()) <
          const Duration(minutes: 10)) {
        continue;
      }
      try {
        bytes += entry.lengthSync();
        if (delete) entry.deleteSync();
      } on FileSystemException {
        if (entry.existsSync()) rethrow;
      }
    }
    return bytes;
  }

  void close() {
    if (_closed) return;
    _closed = true;
    try {
      if (_manageTemporary) _clear();
    } finally {
      if (_fd != null) native.unlock(_fd);
      _windows?.closeSync();
    }
  }

  /// A strict schema-owned folder must not gain lock bookkeeping. Hashing its
  /// absolute output path gives processes a shared lock outside that folder.
  /// A hash collision merely serializes unrelated writes; it cannot mix data.
  static File externalLockFor(File target) {
    var hash = 0x811c9dc5;
    final parent = Directory(target.parent.resolveSymbolicLinksSync());
    final absolute = parent.uri
        .resolveUri(Uri(path: target.uri.pathSegments.last))
        .toFilePath();
    for (final unit in absolute.codeUnits) {
      hash = ((hash ^ unit) * 0x01000193) & 0xffffffff;
    }
    return File(
      '${Directory.systemTemp.path}/cache-checkpoint-locks-${Platform.isWindows ? 0 : native.userId()}/${(hash & 63).toRadixString(16).padLeft(2, '0')}.lock',
    );
  }
}

/// Scratch folders have unique names, so their lease can be removed with the
/// folder. A live owner retains the kernel lock until its final reader closes.
class TemporaryDirectory {
  TemporaryDirectory._(this.directory, this._lease);
  final Directory directory;
  final TemporaryFile _lease;

  /// Storage and creation use the same coordinator, grace and reader leases.
  static int recover(Directory root, String prefix, {bool delete = true}) {
    if (!root.existsSync()) return 0;
    if (!root
        .listSync(followLinks: false)
        .any(
          (e) =>
              e is Directory &&
              e.uri.pathSegments
                  .where((s) => s.isNotEmpty)
                  .last
                  .startsWith(prefix),
        ))
      return 0;
    final target = File('${root.path}/.$prefix-scratch');
    final coordinator = TemporaryFile.tryAcquire(
      target,
      lockFile: TemporaryFile.externalLockFor(target),
      manageTemporary: false,
    );
    if (coordinator == null) return 0;
    try {
      return _recoverLocked(root, prefix, delete: delete);
    } finally {
      coordinator.close();
    }
  }

  static int _recoverLocked(
    Directory root,
    String prefix, {
    bool delete = true,
  }) {
    var bytes = 0;
    for (final entry in root.listSync(followLinks: false)) {
      if (entry is! Directory ||
          !entry.uri.pathSegments
              .where((s) => s.isNotEmpty)
              .last
              .startsWith(prefix))
        continue;
      final lock = File('${entry.path}/.lease.cache-write-lock');
      if (!lock.existsSync() &&
          DateTime.now().difference(entry.statSync().modified) <
              const Duration(days: 1))
        continue;
      final lease = TemporaryFile.tryAcquire(
        File('${entry.path}/lease'),
        lockFile: lock,
        createParent: false,
        manageTemporary: false,
      );
      if (lease == null) continue;
      try {
        for (final child in entry.listSync(
          recursive: true,
          followLinks: false,
        )) {
          if (child is File) bytes += child.lengthSync();
        }
        if (delete) entry.deleteSync(recursive: true);
      } finally {
        lease.close();
      }
    }
    return bytes;
  }

  static Future<TemporaryDirectory> create(
    Directory root,
    String prefix,
  ) async {
    root.createSync(recursive: true);
    // Exclude another creator until its new directory owns its lease. Deleting
    // a closed directory must also never recreate it during recovery.
    final coordinatorTarget = File('${root.path}/.$prefix-scratch');
    final coordinator = await TemporaryFile.acquire(
      coordinatorTarget,
      lockFile: TemporaryFile.externalLockFor(coordinatorTarget),
    );
    try {
      _recoverLocked(root, prefix);
      final dir = root.createTempSync(prefix);
      final lease = TemporaryFile.tryAcquire(
        File('${dir.path}/lease'),
        lockFile: File('${dir.path}/.lease.cache-write-lock'),
        shared: true,
      )!;
      return TemporaryDirectory._(dir, lease);
    } finally {
      coordinator.close();
    }
  }

  Future<void> close() async {
    _lease.close();
    final exclusive = TemporaryFile.tryAcquire(
      File('${directory.path}/lease'),
      lockFile: File('${directory.path}/.lease.cache-write-lock'),
      createParent: false,
      manageTemporary: false,
    );
    // A child may still own a shared lease after its parent is cancelled. Its
    // final reader releases that lease; the next creation then reclaims it.
    if (exclusive == null) return;
    try {
      if (directory.existsSync()) directory.deleteSync(recursive: true);
    } finally {
      exclusive.close();
    }
  }
}
