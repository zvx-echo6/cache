use anyhow::{Context, Result};
use std::fs::{self, File, OpenOptions, TryLockError};
use std::path::{Path, PathBuf};

#[derive(Debug)]
pub(crate) struct Busy;

impl std::fmt::Display for Busy {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("another engine of this app already runs on this folder")
    }
}

impl std::error::Error for Busy {}

/// The one owner of a sync folder across isolates and process lifetimes.
pub struct SyncFolderLease {
    folder: PathBuf,
    _file: File,
}

fn folder_path(dir: &Path) -> Result<PathBuf> {
    match dir.canonicalize() {
        Ok(path) => Ok(path),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            let name = dir.file_name().context("sync folder name is required")?;
            let parent = dir.parent().filter(|p| !p.as_os_str().is_empty()).unwrap_or(Path::new("."));
            fs::create_dir_all(parent)?;
            Ok(parent.canonicalize()?.join(name))
        }
        Err(e) => Err(e.into()),
    }
}

impl SyncFolderLease {
    pub fn acquire(dir: &Path) -> Result<Self> {
        let folder = folder_path(dir)?;
        let mut options = OpenOptions::new();
        options.read(true).write(true).create(true).truncate(false);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600).custom_flags(libc::O_NOFOLLOW);
        }
        // Keep the lock beside the store. It survives install recovery moving
        // the store aside, and its inode must never be removed on release.
        let lock = if let Some(name) = folder.file_name() {
            let mut lock_name = std::ffi::OsString::from(".");
            lock_name.push(name);
            lock_name.push(".engine-lock");
            folder.with_file_name(lock_name)
        } else {
            folder.join(".sync.engine-lock")
        };
        let file = options.open(lock).context("could not open sync ownership lock")?;
        match file.try_lock() {
            Ok(()) => Ok(Self { folder, _file: file }),
            Err(TryLockError::WouldBlock) => Err(Busy.into()),
            Err(TryLockError::Error(e)) => Err(e).context("could not lock the sync folder"),
        }
    }

    pub(crate) fn check(&self, dir: &Path) -> Result<()> {
        anyhow::ensure!(self.folder == folder_path(dir)?, "sync ownership lock is for a different folder");
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lease_probe() {
        let Some(dir) = std::env::var_os("CACHE_SYNC_LEASE_PROBE_DIR") else { return };
        let result = SyncFolderLease::acquire(Path::new(&dir));
        assert_eq!(result.as_ref().err().and_then(crate::error_kind), Some("sync_busy"));
    }

    #[test]
    fn reservation_survives_folder_replacement_and_engine_open() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("sync");
        let lease = SyncFolderLease::acquire(&dir).unwrap();
        assert!(!dir.exists(), "reservation must leave install initialization to the caller");
        fs::create_dir(&dir).unwrap();
        fs::write(dir.join("saved-data"), b"kept").unwrap();
        fs::rename(&dir, tmp.path().join("restored")).unwrap();
        let other_process = || {
            let out = std::process::Command::new(std::env::current_exe().unwrap())
                .args(["--exact", "folder_lease::tests::lease_probe"])
                .env("CACHE_SYNC_LEASE_PROBE_DIR", &dir)
                .output().unwrap();
            assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stdout));
            assert!(String::from_utf8_lossy(&out.stdout).contains("1 passed"));
        };
        other_process();
        let cfg = || serde_json::from_value(serde_json::json!({
            "dir": dir, "network": false, "reticulum": false, "defer_group_inventory": true
        })).unwrap();
        let engine = crate::SyncEngine::open_with_lease(cfg(), Some(lease)).unwrap();
        let duplicate = crate::SyncEngine::open(cfg());
        assert_eq!(duplicate.as_ref().err().and_then(crate::error_kind), Some("sync_busy"));
        other_process();
        assert_eq!(fs::read(tmp.path().join("restored/saved-data")).unwrap(), b"kept");
        engine.close();
        crate::SyncEngine::open(cfg()).unwrap().close();
    }
}
