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
fn storage_sweep_measures_and_reclaims_killed_writers_but_keeps_live_owners() {
    let sc = Scratch::new("storage-sweep");
    let target = sc.0.join("snapshot.sqlite");
    fs::write(&target, b"published snapshot").unwrap();
    let mut child = child(&target);
    let dead = child.0.id();
    assert_eq!(cache_temp::cleanup::tree(&sc.0, false).unwrap(), 0);
    assert_eq!(cache_temp::cleanup::tree(&sc.0, true).unwrap(), 0);
    child.0.kill().unwrap(); child.0.wait().unwrap();
    let mut expected = b"partial database".len() + 3 * b"partial log".len() + b"unfinished work".len();
    let share = sc.0.join("layers/store-share/template-trails");
    fs::create_dir_all(&share).unwrap();
    for name in [format!(".phone.sqlite.tmp{dead}"), format!(".phone.sqlite.tmp{dead}-journal"),
        format!(".001.gph.{dead}-1.tmp"), format!("segments_manifest.json.{dead}-1.tmp"),
        format!(".identity.{dead}.staging"), format!(".export.cache-store-{dead}-1")] {
        fs::write(share.join(name), b"stranded").unwrap(); expected += 8;
    }
    let live = share.join(format!(".phone.sqlite.tmp{}", std::process::id()));
    fs::write(&live, b"live").unwrap();
    let regions = sc.0.join("regions"); fs::create_dir_all(&regions).unwrap();
    let live_sequence = regions.join(format!(".places.tsv.{}.99999999.tmp", std::process::id()));
    fs::write(&live_sequence, b"live region writer").unwrap();
    fs::write(regions.join(format!(".places.tsv.{dead}.99999999.tmp")), b"stranded").unwrap(); expected += 8;
    let live_current = regions.join(format!(".CURRENT.{}.99999999.tmp", std::process::id()));
    fs::write(&live_current, b"live current marker").unwrap();
    fs::write(regions.join(format!(".CURRENT.{dead}.99999999.tmp")), b"stranded").unwrap(); expected += 8;
    let ambiguous = sc.0.join(format!(".user.json.99999999.{}.tmp", std::process::id()));
    fs::write(&ambiguous, b"unregistered numeric destination").unwrap();
    fs::write(sc.0.join("notes.tmp"), b"ordinary user file").unwrap();
    fs::create_dir_all(sc.0.join(".build/stage-keep")).unwrap();
    fs::write(sc.0.join(".build/stage-keep/only-moved-source"), b"irreplaceable").unwrap();
    assert_eq!(cache_temp::cleanup::tree(&sc.0, false).unwrap(), expected as u64);
    assert!(share.join(format!(".phone.sqlite.tmp{dead}")).exists());
    assert_eq!(cache_temp::cleanup::tree(&sc.0, true).unwrap(), expected as u64);
    assert_eq!(cache_temp::cleanup::tree(&sc.0, false).unwrap(), 0);
    assert!(live.exists() && live_sequence.exists() && live_current.exists() && ambiguous.exists() && sc.0.join("notes.tmp").exists());
    assert!(sc.0.join(".build/stage-keep/only-moved-source").exists());
    assert_eq!(fs::read(target).unwrap(), b"published snapshot");
}

#[test]
fn storage_sweep_keeps_external_writers_and_leased_scratch_and_does_not_follow_links() {
    let sc = Scratch::new("storage-external");
    let target = sc.0.join("segments_manifest.json");
    let writer = Writer::external(&target).unwrap();
    fs::write(writer.path(), b"live immutable shard metadata").unwrap();
    let scratch = sc.0.join(format!("extract-{}-1-1", std::process::id()));
    fs::create_dir_all(&scratch).unwrap();
    fs::write(scratch.join(".lease.cache-write-lock"), b"").unwrap();
    fs::write(scratch.join("in.pdf"), b"live child input").unwrap();
    let lease = cache_temp::Lease::shared(&scratch.join(".lease.cache-write-lock")).unwrap();
    assert_eq!(cache_temp::cleanup::tree(&sc.0, false).unwrap(), 0);
    assert_eq!(cache_temp::cleanup::tree(&sc.0, true).unwrap(), 0);
    assert!(writer.path().exists() && scratch.join("in.pdf").exists());
    drop(lease);
    assert_eq!(cache_temp::cleanup::tree(&sc.0, false).unwrap(), 16);
    assert_eq!(cache_temp::cleanup::tree(&sc.0, true).unwrap(), 16);
    assert!(!scratch.exists());
    #[cfg(unix)]
    {
        let outside = Scratch::new("outside-sweep");
        let p = outside.0.join(".x.sqlite.tmp99999999");
        fs::write(&p, b"external").unwrap();
        std::os::unix::fs::symlink(&outside.0, sc.0.join("linked")).unwrap();
        assert_eq!(cache_temp::cleanup::tree(&sc.0, true).unwrap(), 0);
        assert!(p.exists());
    }
}

#[test]
fn storage_sweep_uses_startup_grace_for_old_random_outputs() {
    let sc = Scratch::new("storage-grace");
    let names = ["group-invites.old.tmp".to_string(), ".icon-old.tmp".into(), "drop-old.part".into(),
        format!(".{}.i2p.old.tmp", "a".repeat(64))];
    for name in &names {
        let path = sc.0.join(name);
        fs::write(&path, b"old").unwrap();
        fs::File::open(path).unwrap().set_times(fs::FileTimes::new().set_modified(std::time::SystemTime::now() - Duration::from_secs(660))).unwrap();
    }
    fs::write(sc.0.join("group-invites.recent.tmp"), b"active").unwrap();
    fs::write(sc.0.join("download.part"), b"resumable").unwrap();
    assert_eq!(cache_temp::cleanup::tree(&sc.0, false).unwrap(), 12);
    assert!(names.iter().all(|n| sc.0.join(n).exists()));
    assert_eq!(cache_temp::cleanup::tree(&sc.0, true).unwrap(), 12);
    assert!(sc.0.join("group-invites.recent.tmp").exists());
    assert!(sc.0.join("download.part").exists());
}

#[test]
fn storage_measurement_never_clears_a_scratch_coordinators_pending_output() {
    let sc = Scratch::new("storage-dry-coordinator");
    let target = sc.0.join("extract-coordinator");
    let path = { let writer = Writer::external(&target).unwrap(); writer.path().to_path_buf() };
    fs::write(&path, b"old").unwrap();
    let scratch = sc.0.join("extract-99999999-1-1");
    fs::create_dir_all(&scratch).unwrap();
    fs::write(scratch.join(".lease.cache-write-lock"), b"").unwrap();
    fs::write(scratch.join("input"), b"scratch").unwrap();
    assert_eq!(cache_temp::cleanup::tree(&sc.0, false).unwrap(), 10);
    assert!(path.exists() && scratch.exists());
    assert_eq!(cache_temp::cleanup::tree(&sc.0, true).unwrap(), 10);
    assert!(!path.exists() && !scratch.exists());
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
