//! Temporary output belongs to a destination, not to a process. The permanent
//! lock inode serializes writers and recovery, including across processes.
//! Never unlink a lock file: a second inode would allow two exclusive owners.

use std::fs::{self, File, OpenOptions};
use std::io;
use std::path::{Path, PathBuf};
use std::time::Duration;

const PENDING: &str = ".cache-pending";
pub mod cleanup;

/// A subprocess that still reads/writes a scratch folder shares its parent's
/// lease. Recovery needs an exclusive lock, so parent death cannot reap a live
/// child's input or output. The existing lease file must already be present.
pub struct Lease(File);

impl Lease {
    pub fn shared(path: &Path) -> io::Result<Self> {
        let file = OpenOptions::new().read(true).write(true).open(path)?;
        file.lock_shared()?;
        Ok(Self(file))
    }
}

impl Drop for Lease {
    fn drop(&mut self) { let _ = self.0.unlock(); }
}

pub struct Writer {
    _lock: File,
    path: PathBuf,
    clear_on_drop: bool,
}

/// Permanent writer inode names, shared by publication and inspection.
pub fn writer_lock_path(target: &Path, external: bool) -> io::Result<PathBuf> {
    let parent = target.parent().filter(|p| !p.as_os_str().is_empty()).unwrap_or(Path::new("."));
    let name = target.file_name().ok_or_else(|| io::Error::other("no destination name"))?.to_string_lossy();
    if !external {
        let bucket = name.as_bytes().iter().fold(0x811c9dc5u32, |h, b| (h ^ u32::from(*b)).wrapping_mul(0x01000193)) & 63;
        return Ok(parent.join(format!(".cache-lock-{bucket:02x}.cache-write-lock")));
    }
    let canonical = fs::canonicalize(parent)?.join(target.file_name().unwrap());
    let hash = canonical.to_string_lossy().as_bytes().iter().fold(0xcbf29ce484222325u64, |h, b| (h ^ u64::from(*b)).wrapping_mul(0x100000001b3));
    #[cfg(unix)]
    // SAFETY: geteuid has no arguments or side effects.
    let user = unsafe { libc::geteuid() };
    #[cfg(not(unix))]
    let user = 0;
    Ok(std::env::temp_dir().join(format!("cache-write-locks-{user}/{:02x}.lock", hash & 63)))
}

impl Writer {
    fn open(target: &Path, wait: bool, external: bool, create_parent: bool, clear: bool) -> io::Result<Option<Self>> {
        let parent = target.parent().filter(|p| !p.as_os_str().is_empty()).unwrap_or(Path::new("."));
        if create_parent { fs::create_dir_all(parent)?; }
        let name = target.file_name().ok_or_else(|| io::Error::other("no destination name"))?.to_string_lossy();
        let mut options = OpenOptions::new();
        options.read(true).write(true).create(true).truncate(false);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600).custom_flags(libc::O_NOFOLLOW);
        }
        let lock_path = writer_lock_path(target, external)?;
        if external { fs::create_dir_all(lock_path.parent().unwrap())?; }
        let lock = options.open(lock_path)?;
        if wait {
            lock.lock()?;
        } else {
            match lock.try_lock() {
                Ok(()) => (),
                Err(std::fs::TryLockError::WouldBlock) => return Ok(None),
                Err(std::fs::TryLockError::Error(e)) => return Err(e),
            }
        }
        let writer = Self { _lock: lock, path: parent.join(format!(".{name}{PENDING}")), clear_on_drop: clear };
        if clear { writer.clear()?; }
        Ok(Some(writer))
    }

    pub fn new(target: &Path) -> io::Result<Self> {
        Self::open(target, true, false, true, true)?.ok_or_else(|| io::Error::other("writer lock unavailable"))
    }

    /// Publication to an installed item must fail if that item was removed;
    /// acquiring its writer must never recreate the deleted parent directory.
    pub fn existing(target: &Path) -> io::Result<Self> {
        Self::open(target, true, true, false, true)?.ok_or_else(|| io::Error::other("writer lock unavailable"))
    }

    /// Recovery/export skips a destination owned by any live writer. Kernel
    /// locks are released on process death, including SIGKILL. A suspended iOS
    /// writer retains its lock and therefore remains protected.
    pub fn try_new(target: &Path) -> io::Result<Option<Self>> {
        Self::open(target, false, false, true, true)
    }

    /// Tile trees must become empty when their last tile is removed. Keep their
    /// permanent lock in the process user's temporary lock directory instead.
    pub fn external(target: &Path) -> io::Result<Self> {
        Self::open(target, true, true, true, true)?.ok_or_else(|| io::Error::other("writer lock unavailable"))
    }

    pub fn try_external(target: &Path) -> io::Result<Option<Self>> {
        // A coordinator probe must never clear payload during a dry run.
        Self::open(target, false, true, false, false)
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// A second scratch directory/file protected by the same destination lock.
    pub fn work(&self) -> PathBuf {
        self.path.with_extension("cache-work")
    }

    fn clear(&self) -> io::Result<()> {
        for suffix in ["", "-journal", "-wal", "-shm"] {
            remove(&PathBuf::from(format!("{}{suffix}", self.path.display())))?;
        }
        remove(&self.work())
    }

    /// Recover an older PID/sequence-named family while holding this target's
    /// lock. Only regular files/directories are removed; symlinks are unlinked.
    /// On Unix a live (or inaccessible) PID is always left alone, irrespective
    /// of age. Formats without a PID use a conservative ten-minute grace period.
    pub fn legacy(&self, prefix: &str, suffix: &str, has_pid: bool) -> io::Result<()> {
        let parent = self.path.parent().expect("temporary output has a parent");
        self.legacy_in(parent, prefix, suffix, has_pid)
    }

    pub fn legacy_in(&self, parent: &Path, prefix: &str, suffix: &str, has_pid: bool) -> io::Result<()> {
        recover_legacy(parent, prefix, suffix, has_pid)
    }
}

/// PID-named legacy files can be recovered without creating a lock per tile:
/// a live PID is never touched. New writers use `Writer` instead.
pub fn recover_legacy(parent: &Path, prefix: &str, suffix: &str, has_pid: bool) -> io::Result<()> {
    legacy_bytes(parent, prefix, suffix, has_pid, true).map(|_| ())
}

/// The same eligibility check serves startup recovery and Storage's dry run.
pub fn legacy_bytes(parent: &Path, prefix: &str, suffix: &str, has_pid: bool, delete: bool) -> io::Result<u64> {
        let mut bytes = 0;
        let entries = match fs::read_dir(parent) {
            Ok(entries) => entries,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(0),
            Err(e) => return Err(e),
        };
        for entry in entries {
            let entry = entry?;
            let name = entry.file_name();
            let Some(name) = name.to_str() else { continue };
            let Some(middle) = name.strip_prefix(prefix).and_then(|n| n.strip_suffix(suffix)) else { continue };
            // A family must have a per-run token, never the real destination.
            if middle.is_empty() { continue; }
            if !legacy_reclaimable(&entry.path(), middle, has_pid) { continue; }
            bytes += reclaim(&entry.path(), delete)?;
        }
        Ok(bytes)
}

pub fn legacy_reclaimable(path: &Path, token: &str, has_pid: bool) -> bool {
    if token.is_empty() { return false; }
    let pid = has_pid.then(|| token.split(['.', '-']).next().and_then(|s| s.parse::<u32>().ok())).flatten();
    if has_pid && pid.is_none() { return false; }
    !legacy_in_use(path, pid)
}

/// Links contribute no bytes and are never followed, including inside scratch.
pub fn path_bytes(path: &Path) -> io::Result<u64> {
    let m = match fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(0),
        Err(e) => return Err(e),
    };
    if m.is_file() { return Ok(m.len()); }
    if !m.is_dir() { return Ok(0); }
    fs::read_dir(path)?.try_fold(0, |n, e| Ok(n + path_bytes(&e?.path())?))
}

pub fn reclaim(path: &Path, delete: bool) -> io::Result<u64> {
    let bytes = path_bytes(path)?;
    if delete { remove(path)?; }
    Ok(bytes)
}

impl Drop for Writer {
    fn drop(&mut self) {
        if self.clear_on_drop { let _ = self.clear(); }
        let _ = self._lock.unlock();
    }
}

fn remove(path: &Path) -> io::Result<()> {
    match fs::symlink_metadata(path) {
        Ok(m) if m.is_dir() => fs::remove_dir_all(path),
        Ok(_) => fs::remove_file(path),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(e),
    }
}

/// True only when the kernel confirms the process no longer exists. Unknown
/// owners, permission failures and unsupported platforms are never dead owners.
pub fn process_gone(pid: u32) -> bool {
    #[cfg(unix)]
    {
        let Ok(pid) = i32::try_from(pid) else { return false };
        if pid <= 0 { return false; }
        // SAFETY: signal 0 only checks whether a process exists; it sends no signal.
        (unsafe { libc::kill(pid, 0) }) != 0 && io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH)
    }
    #[cfg(not(unix))]
    { let _ = pid; false }
}

fn legacy_in_use(path: &Path, pid: Option<u32>) -> bool {
    #[cfg(unix)]
    if let Some(pid) = pid { return !process_gone(pid); }
    let _ = pid;
    fs::symlink_metadata(path).and_then(|m| m.modified()).ok().and_then(|t| t.elapsed().ok()).is_none_or(|age| age < Duration::from_secs(600))
}

/// Recover our new temporary outputs in an explicitly owned directory, including
/// orphaned SQLite companions and work folders. No recursive traversal/symlinks.
pub fn recover(dir: &Path) -> io::Result<()> {
    recover_using(dir, false)
}

pub fn recover_external(dir: &Path) -> io::Result<()> {
    recover_using(dir, true)
}

fn recover_using(dir: &Path, external: bool) -> io::Result<()> {
    let entries = match fs::read_dir(dir) {
        Ok(entries) => entries,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(e),
    };
    for entry in entries {
        let entry = entry?;
        let name = entry.file_name();
        let Some(name) = name.to_str() else { continue };
        let target = cleanup::pending_target(name);
        if let Some(target) = target.filter(|s| !s.is_empty()) {
            drop(Writer::open(&dir.join(target), false, external, false, true)?);
        }
    }
    Ok(())
}
