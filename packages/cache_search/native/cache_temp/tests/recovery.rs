use cache_temp::{recover, Writer};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::time::{Duration, Instant};

struct Scratch(PathBuf);
impl Scratch {
    fn new(name: &str) -> Self {
        let p = std::env::temp_dir().join(format!("cache-temp-{}-{name}", std::process::id()));
        let _ = fs::remove_dir_all(&p);
        fs::create_dir_all(&p).unwrap();
        Self(p)
    }
}
impl Drop for Scratch { fn drop(&mut self) { let _ = fs::remove_dir_all(&self.0); } }

#[test]
fn child_writer() {
    let Some(path) = std::env::var_os("CACHE_TEMP_TEST_TARGET") else { return };
    let target = PathBuf::from(path);
    let writer = Writer::new(&target).unwrap();
    fs::write(writer.path(), b"partial database").unwrap();
    for suffix in ["-journal", "-wal", "-shm"] {
        fs::write(format!("{}{suffix}", writer.path().display()), b"partial log").unwrap();
    }
    fs::create_dir_all(writer.work()).unwrap();
    fs::write(writer.work().join("large-copy"), b"unfinished work").unwrap();
    fs::write(target.with_extension("ready"), b"ready").unwrap();
    loop { std::thread::sleep(Duration::from_millis(10)); }
}

struct ChildGuard(Child);

#[test]
fn an_existing_item_writer_never_recreates_a_removed_parent() {
    let sc = Scratch::new("removed-parent");
    let parent = sc.0.join("removed-item");
    assert!(Writer::existing(&parent.join("icon.png")).is_err());
    assert!(!parent.exists());
}
impl Drop for ChildGuard {
    fn drop(&mut self) { let _ = self.0.kill(); let _ = self.0.wait(); }
}

fn child(target: &Path) -> ChildGuard {
    let child = Command::new(std::env::current_exe().unwrap()).args(["--exact", "child_writer", "--nocapture"])
        .env("CACHE_TEMP_TEST_TARGET", target).spawn().unwrap();
    let guard = ChildGuard(child);
    let deadline = Instant::now() + Duration::from_secs(10);
    while !target.with_extension("ready").exists() {
        assert!(Instant::now() < deadline, "child did not acquire its writer lock");
        std::thread::sleep(Duration::from_millis(10));
    }
    guard
}

#[test]
fn killed_writer_is_recovered_with_all_sqlite_companions_and_work() {
    let sc = Scratch::new("killed");
    let target = sc.0.join("snapshot.sqlite");
    fs::write(&target, b"last good snapshot").unwrap();
    let mut child = child(&target);
    child.0.kill().unwrap();
    child.0.wait().unwrap();
    recover(&sc.0).unwrap();
    assert_eq!(fs::read(&target).unwrap(), b"last good snapshot");
    assert!(fs::read_dir(&sc.0).unwrap().flatten().all(|e| !e.file_name().to_string_lossy().contains("cache-pending") && !e.file_name().to_string_lossy().contains("cache-work")));
}

#[test]
fn active_writer_is_not_removed_and_recovers_after_death() {
    let sc = Scratch::new("active");
    let target = sc.0.join("snapshot.sqlite");
    let mut child = child(&target);
    assert!(Writer::try_new(&target).unwrap().is_none());
    recover(&sc.0).unwrap();
    assert_eq!(fs::read(sc.0.join(".snapshot.sqlite.cache-pending")).unwrap(), b"partial database");
    child.0.kill().unwrap();
    child.0.wait().unwrap();
    let writer = Writer::new(&target).unwrap();
    assert!(!writer.path().exists());
}

#[test]
fn legacy_dead_pid_is_removed_live_pid_and_unrelated_files_stay() {
    let sc = Scratch::new("legacy");
    let target = sc.0.join("snapshot.sqlite");
    let mut child = child(&sc.0.join("other.sqlite"));
    let dead = child.0.id();
    child.0.kill().unwrap(); child.0.wait().unwrap();
    let prefix = ".snapshot.sqlite.tmp";
    for suffix in ["", "-journal", "-wal", "-shm"] {
        fs::write(sc.0.join(format!("{prefix}{dead}{suffix}")), b"stranded").unwrap();
    }
    let live = sc.0.join(format!("{prefix}{}", std::process::id()));
    fs::write(&live, b"active old writer").unwrap();
    fs::write(sc.0.join("snapshot.sqlite.tmp-user-data"), b"keep").unwrap();
    let writer = Writer::new(&target).unwrap();
    writer.legacy(prefix, "", true).unwrap();
    #[cfg(unix)]
    for suffix in ["", "-journal", "-wal", "-shm"] { assert!(!sc.0.join(format!("{prefix}{dead}{suffix}")).exists()); }
    assert!(live.exists());
    assert!(sc.0.join("snapshot.sqlite.tmp-user-data").exists());
}

#[test]
fn failed_write_cleans_its_output_without_replacing_destination() {
    let sc = Scratch::new("failed");
    let target = sc.0.join("destination");
    fs::write(&target, b"good").unwrap();
    let pending;
    { let writer = Writer::new(&target).unwrap(); pending = writer.path().to_path_buf(); fs::write(&pending, b"incomplete").unwrap(); }
    assert!(!pending.exists());
    assert_eq!(fs::read(target).unwrap(), b"good");
}

#[test]
fn external_lock_preserves_live_output_without_leaving_lock_files_in_a_tile_tree() {
    let sc = Scratch::new("external-lock");
    let target = sc.0.join("464.gph");
    let writer = Writer::external(&target).unwrap();
    fs::write(writer.path(), b"active tile").unwrap();
    cache_temp::recover_external(&sc.0).unwrap();
    assert_eq!(fs::read(writer.path()).unwrap(), b"active tile");
    fs::rename(writer.path(), &target).unwrap();
    drop(writer);
    fs::remove_file(target).unwrap();
    assert_eq!(fs::read_dir(&sc.0).unwrap().count(), 0);
}

#[test]
fn a_shared_child_lease_keeps_scratch_live_after_its_parent_releases() {
    let sc = Scratch::new("shared-child-lease");
    let path = sc.0.join(".lease.cache-write-lock");
    fs::write(&path, b"").unwrap();
    let parent = cache_temp::Lease::shared(&path).unwrap();
    let child = cache_temp::Lease::shared(&path).unwrap();
    drop(parent);
    let recovery = fs::OpenOptions::new().read(true).write(true).open(&path).unwrap();
    assert!(matches!(recovery.try_lock(), Err(std::fs::TryLockError::WouldBlock)));
    drop(child);
    recovery.try_lock().unwrap();
}

#[test]
fn lock_bookkeeping_is_bounded_when_outputs_are_short_lived() {
    let sc = Scratch::new("bounded-locks");
    for n in 0..512 {
        let target = sc.0.join(format!("output-{n}"));
        let writer = Writer::new(&target).unwrap();
        fs::write(writer.path(), b"temporary").unwrap();
        fs::rename(writer.path(), &target).unwrap();
        drop(writer);
        fs::remove_file(target).unwrap();
    }
    assert!(fs::read_dir(&sc.0).unwrap().count() <= 64);
}
