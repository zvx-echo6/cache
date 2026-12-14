//! Maps sync with one writer per file: each device shares its own snapshot, reads the union of its own store and the peers'
//! snapshots, deletes travel as records, and conflict copies an older build left are taken back in (share.rs).

mod common;
use cache_layers::store::{Store, Table};
use cache_layers::{Inner, LayersCfg};
use common::Scratch;
use serde_json::json;
use std::path::Path;
use std::time::Duration;

const NOW: Duration = Duration::ZERO;

#[test]
fn killed_export_child() {
    let Some(dir) = std::env::var_os("CACHE_LAYER_CHILD_DIR") else { return };
    let inner = Inner::open(LayersCfg { dir: dir.to_string_lossy().into_owned(), defs_dirs: vec![], catalogue_urls: vec![], cache_max_bytes: 1 << 20, online: false }).unwrap();
    assert!(inner.export_share("basemap", NOW).unwrap());
}

#[test]
fn a_killed_sqlite_export_is_removed_on_the_next_open_and_the_last_good_snapshot_survives() {
    struct ChildOwner(std::process::Child);
    impl Drop for ChildOwner {
        fn drop(&mut self) { let _ = self.0.kill(); let _ = self.0.wait(); }
    }
    let sc = Scratch::new("killed-sqlite-export");
    let a = device(&sc, "a");
    hold(&a, "idaho", 0, 0, 100);
    assert!(a.export_share("basemap", NOW).unwrap());
    let target = a.export_path("basemap");
    let published = std::fs::read(&target).unwrap();
    hold(&a, "utah", 1, 0, 101);
    let marker = sc.path("export-paused");
    let mut child = ChildOwner(std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "killed_export_child", "--nocapture"])
        .env("CACHE_LAYER_CHILD_DIR", &a.dir).env("CACHE_LAYER_EXPORT_PAUSE", &marker).spawn().unwrap());
    let deadline = std::time::Instant::now() + Duration::from_secs(15);
    while !marker.exists() {
        assert!(child.0.try_wait().unwrap().is_none(), "export child exited before pausing in SQLite");
        assert!(std::time::Instant::now() < deadline, "export child did not reach its open transaction");
        std::thread::sleep(Duration::from_millis(5));
    }
    let pending = target.parent().unwrap().join(format!(".{}.sqlite.cache-pending", a.share_id()));
    assert!(pending.is_file());
    assert!(Path::new(&format!("{}-journal", pending.display())).is_file());
    child.0.kill().unwrap();
    child.0.wait().unwrap();
    assert!(pending.exists(), "SIGKILL does not run normal cleanup");
    let b = Inner::open(a.cfg.clone()).unwrap();
    for suffix in ["", "-journal", "-wal", "-shm"] { assert!(!Path::new(&format!("{}{suffix}", pending.display())).exists()); }
    assert_eq!(std::fs::read(&target).unwrap(), published);
    assert!(b.export_share("basemap", NOW).unwrap());
    assert_eq!(Store::open_peer(&target).unwrap().tile_count(), 2);
}

#[test]
fn stranded_other_pid_snapshots_and_orphan_logs_are_recovered_on_open() {
    let sc = Scratch::new("share-stranded-open");
    let a = device(&sc, "a");
    let cfg = a.cfg.clone();
    let root = a.share_root().join("elevation");
    std::fs::create_dir_all(&root).unwrap();
    let prefix = format!(".{}.sqlite.tmp2147483647", a.share_id());
    for suffix in ["", "-journal", "-wal", "-shm"] { std::fs::write(root.join(format!("{prefix}{suffix}")), b"stranded").unwrap(); }
    std::fs::write(root.join(".peer.sqlite.tmp2147483646-journal"), b"orphan").unwrap();
    std::fs::write(root.join("peer.sqlite"), b"published snapshot").unwrap();
    drop(a);
    let _reopened = Inner::open(cfg).unwrap();
    #[cfg(unix)]
    assert!(std::fs::read_dir(&root).unwrap().flatten().all(|e| !e.file_name().to_string_lossy().contains(".tmp")));
    assert_eq!(std::fs::read(root.join("peer.sqlite")).unwrap(), b"published snapshot");
    #[cfg(unix)]
    assert_eq!(std::fs::read_dir(root).unwrap().count(), 1, "legacy recovery allocates no new lock files");
}

#[test]
fn stranded_snapshots_are_reclaimed_before_opening_the_live_sqlite_cache() {
    let sc = Scratch::new("recovery-before-cache");
    let dir = sc.path("a");
    let share = dir.join("store-share/basemap");
    std::fs::create_dir_all(&share).unwrap();
    let old = share.join(".peer.sqlite.tmp2147483647");
    std::fs::write(&old, b"interrupted snapshot").unwrap();
    std::fs::create_dir_all(dir.join("tiles.sqlite")).unwrap();
    std::fs::write(dir.join("tiles.sqlite/occupied"), b"blocked cache path").unwrap();
    let cfg = LayersCfg { dir: dir.to_string_lossy().into_owned(), defs_dirs: vec![], catalogue_urls: vec![], cache_max_bytes: 1 << 20, online: false };
    assert!(Inner::open(cfg).is_err());
    #[cfg(unix)]
    assert!(!old.exists(), "cleanup must precede any SQLite initialization error");
}

#[test]
fn export_recovers_stranded_temps_even_when_snapshot_is_unchanged() {
    let sc = Scratch::new("share-stranded-export");
    let a = device(&sc, "a");
    hold(&a, "idaho", 0, 0, 100);
    assert!(a.export_share("basemap", NOW).unwrap());
    let target = a.export_path("basemap");
    let dead = target.parent().unwrap().join(format!(".{}.sqlite.tmp2147483647", a.share_id()));
    std::fs::write(&dead, b"partial database").unwrap();
    std::fs::write(format!("{}-journal", dead.display()), b"partial journal").unwrap();
    assert!(!a.export_share("basemap", NOW).unwrap());
    #[cfg(unix)]
    assert!(!dead.exists() && !Path::new(&format!("{}-journal", dead.display())).exists());
}

#[test]
fn opening_and_exporting_preserve_an_active_snapshot_writer() {
    let sc = Scratch::new("share-active-export");
    let a = device(&sc, "a");
    hold(&a, "idaho", 0, 0, 100);
    let target = a.export_path("basemap");
    let writer = cache_temp::Writer::new(&target).unwrap();
    std::fs::write(writer.path(), b"active output").unwrap();
    assert!(!a.export_share("basemap", NOW).unwrap());
    let _other = Inner::open(a.cfg.clone()).unwrap();
    assert_eq!(std::fs::read(writer.path()).unwrap(), b"active output");
    drop(writer);
    assert!(a.export_share("basemap", NOW).unwrap());
}

#[test]
fn reopening_an_unchanged_store_does_not_export_it_again() {
    let sc = Scratch::new("share-reopen-churn");
    let a = device(&sc, "a");
    hold(&a, "idaho", 0, 0, 100);
    assert!(a.export_share("basemap", NOW).unwrap());
    let cfg = a.cfg.clone();
    drop(a);
    let b = Inner::open(cfg).unwrap();
    assert!(!b.export_share("basemap", NOW).unwrap(), "launching without edits must not copy the whole store");
}

#[test]
fn atomic_layer_metadata_recovers_a_previous_pid() {
    let sc = Scratch::new("layer-metadata-recovery");
    let target = sc.path("catalogue.json");
    std::fs::create_dir_all(target.parent().unwrap()).unwrap();
    let stranded = target.with_extension("tmp2147483647");
    std::fs::write(&stranded, b"partial metadata").unwrap();
    cache_layers::core::write_atomic(&target, b"[]").unwrap();
    #[cfg(unix)]
    assert!(!stranded.exists());
    assert_eq!(std::fs::read(target).unwrap(), b"[]");
}

#[test]
fn delete_record_write_recovers_a_previous_pid() {
    let sc = Scratch::new("share-delete-record-recovery");
    let a = device(&sc, "a");
    std::fs::create_dir_all(a.share_root()).unwrap();
    let stranded = a.share_root().join(format!(".{}.deletes.json.tmp2147483647", a.share_id()));
    std::fs::write(&stranded, b"partial delete record").unwrap();
    a.record_delete("basemap", "idaho").unwrap();
    #[cfg(unix)]
    assert!(!stranded.exists());
    let record: serde_json::Value = serde_json::from_slice(&std::fs::read(a.share_root().join(format!("{}.deletes.json", a.share_id()))).unwrap()).unwrap();
    assert_eq!(record["deletes"][0]["area"], "idaho");
}

fn device(sc: &Scratch, name: &str) -> Inner {
    let i = Inner::open(LayersCfg { dir: sc.path(name).to_string_lossy().into_owned(), defs_dirs: vec![], catalogue_urls: vec![], cache_max_bytes: 1 << 20, online: false }).unwrap();
    i.save_user_def(r#"{"format":1,"id":"basemap","title":"Base map","kind":"vector","transform":"as_is","source":{"type":"xyz","url":"https://example.org/{z}/{x}/{y}.mvt","tile_format":"mvt"}}"#).unwrap();
    i
}

fn meta(created: i64) -> serde_json::Value {
    json!({"bbox": [-115.0, 42.0, -114.0, 43.0], "minzoom": 1, "maxzoom": 1, "created": created})
}

/// This device holds area `id` with one tile at (1, x, y).
fn hold(i: &Inner, id: &str, x: u32, y: u32, created: i64) {
    let s = i.store_create("basemap").unwrap();
    s.put_area(id, "complete", &meta(created)).unwrap();
    s.put_batch(Table::Tiles, &[(1, x, y, format!("tile-{id}").into_bytes())], "v1").unwrap();
}

/// What the sync does: each device's shared folder arrives in the other's (only the share folder; `store/` never syncs).
fn sync(from: &Inner, to: &Inner) {
    let (a, b) = (from.share_root(), to.share_root());
    copy_dir(&a, &b);
}

fn copy_dir(a: &Path, b: &Path) {
    std::fs::create_dir_all(b).unwrap();
    for e in std::fs::read_dir(a).into_iter().flatten().flatten() {
        let name = e.file_name();
        if name.to_string_lossy().starts_with('.') {
            continue; // hidden files never sync
        }
        if e.path().is_dir() {
            copy_dir(&e.path(), &b.join(&name));
        } else {
            std::fs::copy(e.path(), b.join(&name)).unwrap();
        }
    }
}

fn ids(i: &Inner) -> Vec<String> {
    i.areas("basemap").iter().map(|a| a.id.clone()).collect()
}

fn tile(i: &Inner, x: u32, y: u32) -> Option<Vec<u8>> {
    let base = i.base_of("basemap").unwrap();
    i.downloaded_tile(&base, 1, x, y).unwrap()
}

#[test]
fn two_devices_with_different_areas_each_list_and_read_both_with_no_conflict_files() {
    let sc = Scratch::new("share-union");
    let (a, b) = (device(&sc, "a"), device(&sc, "b"));
    hold(&a, "idaho", 0, 0, 100);
    hold(&b, "anguilla", 1, 1, 200);
    assert!(a.maintain_share(NOW).exported == 1 && b.maintain_share(NOW).exported == 1);
    sync(&a, &b);
    sync(&b, &a);
    // each lists both, its own first
    assert_eq!(ids(&a), ["idaho", "anguilla"]);
    assert_eq!(ids(&b), ["anguilla", "idaho"]);
    // each reads both devices' tiles
    for d in [&a, &b] {
        assert_eq!(tile(d, 0, 0).unwrap(), b"tile-idaho");
        assert_eq!(tile(d, 1, 1).unwrap(), b"tile-anguilla");
        assert_eq!(tile(d, 0, 1), None);
    }
    // the peer's area is marked, this device's own is not
    let from = |i: &Inner, id: &str| i.areas("basemap").iter().find(|x| x.id == id).unwrap().meta["shared_from"].as_str().map(str::to_string);
    assert_eq!(from(&a, "anguilla").as_deref(), Some(b.share_id()));
    assert_eq!(from(&a, "idaho"), None);
    // never merged into the live store: A's own store holds A's data only
    let own = Store::open(&a.store_path("basemap"), false).unwrap();
    assert_eq!(own.areas().unwrap().len(), 1);
    assert_eq!(own.tile_count(), 1);
    // the live stores and their logs are not in the shared folder, and nothing is a conflict copy
    for d in [&a, &b] {
        let mut names = Vec::new();
        walk(&d.share_root(), &mut names);
        assert!(names.iter().all(|n| !n.contains("(conflict")), "{names:?}");
        assert!(names.iter().all(|n| !n.ends_with("-wal") && !n.ends_with("-shm")), "{names:?}");
        assert!(names.iter().any(|n| n.ends_with(".sqlite")), "{names:?}");
    }
}

fn walk(p: &Path, out: &mut Vec<String>) {
    for e in std::fs::read_dir(p).into_iter().flatten().flatten() {
        if e.path().is_dir() {
            walk(&e.path(), out);
        } else {
            out.push(e.file_name().to_string_lossy().into_owned());
        }
    }
}

#[test]
fn a_snapshot_is_written_only_when_the_store_changed_and_has_been_quiet() {
    let sc = Scratch::new("share-quiet");
    let a = device(&sc, "a");
    assert!(!a.export_share("basemap", NOW).unwrap(), "no store, no snapshot");
    hold(&a, "idaho", 0, 0, 100);
    assert!(!a.export_share("basemap", Duration::from_secs(3600)).unwrap(), "just written to: not quiet yet");
    assert!(a.export_share("basemap", NOW).unwrap());
    assert!(!a.export_share("basemap", NOW).unwrap(), "unchanged: nothing to write again");
    hold(&a, "utah", 1, 0, 101);
    assert!(a.export_share("basemap", NOW).unwrap());
    let snap = Store::open_peer(&a.export_path("basemap")).unwrap();
    assert_eq!(snap.areas().unwrap().len(), 2);
    // written whole under a hidden temporary name, never left behind
    let mut names = Vec::new();
    walk(&a.share_root(), &mut names);
    assert!(names.iter().all(|n| !n.contains(".tmp")), "{names:?}");
}

#[test]
fn a_delete_on_one_device_removes_the_area_on_the_other_and_a_later_download_wins() {
    let sc = Scratch::new("share-delete");
    let (a, b) = (device(&sc, "a"), device(&sc, "b"));
    // both hold Idaho (B downloaded it too), A also holds Utah
    hold(&a, "idaho", 0, 0, 100);
    hold(&a, "utah", 1, 0, 100);
    hold(&b, "idaho", 0, 0, 100);
    a.maintain_share(NOW);
    b.maintain_share(NOW);
    sync(&a, &b);
    sync(&b, &a);
    assert_eq!(ids(&b), ["idaho", "utah"]);

    // A deletes Idaho and Utah (Utah only B's copy of A's...): A's store loses it, a record is shared
    a.delete_areas("basemap", Some("idaho")).unwrap();
    a.delete_areas("basemap", Some("utah")).unwrap();
    assert_eq!(ids(&a), Vec::<String>::new());
    a.maintain_share(NOW);
    sync(&a, &b);
    // B no longer shows A's copy of Utah, and its own Idaho is removed from its own store by the record
    assert_eq!(ids(&b), ["idaho"], "before B applies the record, its own Idaho is still its own");
    assert_eq!(b.maintain_share(NOW).deleted, 1);
    assert_eq!(ids(&b), Vec::<String>::new());
    assert_eq!(tile(&b, 0, 0), None, "the tiles of the deleted area are gone from B too");
    b.maintain_share(NOW);
    sync(&b, &a);
    assert_eq!(ids(&a), Vec::<String>::new(), "B's snapshot no longer holds it, and B shares no record of its own for it");

    // a download after the delete is newer than it and wins, on the device that made it and on its peers
    let after = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs() as i64 + 5;
    hold(&a, "idaho", 0, 0, after);
    assert_eq!(ids(&a), ["idaho"]);
    a.maintain_share(NOW);
    sync(&a, &b);
    assert_eq!(ids(&b), ["idaho"]);
    assert_eq!(tile(&b, 0, 0).unwrap(), b"tile-idaho");
    // and B applying the old record leaves the new area alone
    assert_eq!(b.maintain_share(NOW).deleted, 0);
}

#[test]
fn deleting_an_area_only_a_peer_holds_works_and_is_shared() {
    let sc = Scratch::new("share-delete-peer");
    let (a, b) = (device(&sc, "a"), device(&sc, "b"));
    hold(&a, "idaho", 0, 0, 100);
    a.maintain_share(NOW);
    sync(&a, &b);
    assert_eq!(ids(&b), ["idaho"]);
    // B holds nothing of its own, and still deletes: there is no device-only delete
    b.delete_areas("basemap", Some("idaho")).unwrap();
    assert_eq!(ids(&b), Vec::<String>::new());
    b.maintain_share(NOW);
    sync(&b, &a);
    assert_eq!(a.maintain_share(NOW).deleted, 1);
    assert_eq!(ids(&a), Vec::<String>::new());
    assert!(b.delete_areas("basemap", Some("never-existed")).is_err());
}

/// The areas this device's app lists as its own (regions-app.json, beside the layers folder).
fn own_areas(sc: &Scratch, ids: &[&str]) {
    std::fs::write(sc.path("regions-app.json"), json!({"regions": {"r": {"areas": ids}}}).to_string()).unwrap();
}

fn conflict(i: &Inner, name: &str) -> std::path::PathBuf {
    i.store_path("basemap").parent().unwrap().join(name)
}

#[test]
fn conflict_copies_are_taken_into_the_live_store_and_deleted_and_the_peers_live_file_is_dropped() {
    let sc = Scratch::new("share-rescue");
    let p = device(&sc, "p");
    own_areas(&sc, &["anguilla"]);
    // what the old build left on P: the other device's store as the live file, P's own as a conflict copy
    {
        let theirs = Store::open(&p.store_path("basemap"), true).unwrap();
        theirs.put_area("server-area", "complete", &meta(50)).unwrap();
        theirs.put_batch(Table::Tiles, &[(1, 1, 1, b"theirs".to_vec())], "v1").unwrap();
    }
    let own_copy = conflict(&p, "basemap (conflict, Android device, 2026-11-15 2040 UTC).sqlite");
    {
        let own = Store::open(&own_copy, true).unwrap();
        own.put_area("anguilla", "complete", &meta(60)).unwrap();
        own.put_batch(Table::Tiles, &[(1, 0, 1, b"mine".to_vec())], "v1").unwrap();
        own.checkpoint();
    }
    // a log of a database that is gone, and a name that only has brackets in it
    let lone = conflict(&p, "regions (conflict, Android device, 2026-11-15 2040 UTC).sqlite-wal");
    std::fs::write(&lone, b"log").unwrap();
    let bracket = conflict(&p, "notes (conflict) final.sqlite");
    std::fs::write(&bracket, b"x").unwrap();

    assert_eq!(p.rescue_conflicts(), 2);
    assert!(!own_copy.exists() && !lone.exists());
    assert!(bracket.exists(), "a name that is not a conflict copy is left alone");
    assert_eq!(ids(&p), ["anguilla"], "P's own data is back, the other device's live file is not treated as P's");
    assert_eq!(tile(&p, 0, 1).unwrap(), b"mine");
    assert_eq!(tile(&p, 1, 1), None);
    // nothing left to do the next time
    assert_eq!(p.rescue_conflicts(), 0);
}

#[test]
fn several_conflict_copies_are_merged_and_a_broken_one_is_left_and_drops_nothing() {
    let sc = Scratch::new("share-rescue-two");
    let p = device(&sc, "p");
    let one = conflict(&p, "basemap (conflict, A, 2026-11-14 1000 UTC).sqlite");
    let two = conflict(&p, "basemap (conflict, A, 2026-11-15 1000 UTC).sqlite");
    for (path, id, x) in [(&one, "one", 0u32), (&two, "two", 1u32)] {
        let s = Store::open(path, true).unwrap();
        s.put_area(id, "partial", &meta(1)).unwrap();
        s.put_batch(Table::Tiles, &[(1, x, 0, id.as_bytes().to_vec())], "v1").unwrap();
        s.checkpoint();
    }
    // the same area, complete, in the second: complete beats partial
    Store::open(&two, false).unwrap().put_area("one", "complete", &meta(1)).unwrap();
    assert_eq!(p.rescue_conflicts(), 2);
    let areas = p.areas("basemap");
    assert_eq!(areas.iter().map(|a| a.id.as_str()).collect::<Vec<_>>().len(), 2);
    assert_eq!(areas.iter().find(|a| a.id == "one").unwrap().state, "complete");
    assert_eq!(tile(&p, 0, 0).unwrap(), b"one");
    assert_eq!(tile(&p, 1, 0).unwrap(), b"two");

    // a copy that is not a database: kept, and the live store is not dropped for it
    let broken = conflict(&p, "basemap (conflict, A, 2026-11-16 1000 UTC).sqlite");
    std::fs::write(&broken, b"not a database at all, not a database at all").unwrap();
    assert_eq!(p.rescue_conflicts(), 0);
    assert!(broken.exists());
    assert_eq!(ids(&p).len(), 2);
}

#[test]
fn files_an_older_build_synced_and_anything_that_is_not_a_snapshot_are_never_read() {
    let sc = Scratch::new("share-old");
    let a = device(&sc, "a");
    hold(&a, "mine", 0, 0, 1);
    // an older device's live store, its log and a conflict copy of one arrive in the old places: a store/ folder is never read
    // for a peer, and in the share folder only `<device>.sqlite` is
    let share = a.share_root().join("basemap");
    std::fs::create_dir_all(&share).unwrap();
    for name in ["basemap.sqlite-wal", "dev (conflict, X, 2026-11-15 2040 UTC).sqlite", ".hidden.sqlite.tmp1", "x.sqlite.part", "bad name.sqlite"] {
        let s = Store::open(&share.join(name), true).unwrap_or_else(|_| panic!("{name}"));
        s.put_area("poison", "complete", &meta(1)).unwrap();
    }
    // a peer's own snapshot that is not a database yet (still arriving)
    std::fs::write(share.join("abc123.sqlite"), b"half").unwrap();
    // this device's own snapshot name is not read as a peer's
    {
        let own = Store::open(&share.join(format!("{}.sqlite", a.share_id())), true).unwrap();
        own.put_area("stale-own", "complete", &meta(1)).unwrap();
    }
    assert_eq!(ids(&a), ["mine"]);
    // the old build's live store in a peer's store/ path is not where a peer is read from either
    let old = a.store_path("basemap");
    assert!(old.is_file());
}

#[test]
fn the_share_name_is_made_once_and_kept_out_of_the_synced_files() {
    let sc = Scratch::new("share-id");
    let a = device(&sc, "a");
    let again = device(&sc, "a");
    assert_eq!(a.share_id(), again.share_id());
    assert!(sc.path("a").join(".share-id").is_file());
    assert!(a.share_id().bytes().all(|c| c.is_ascii_hexdigit()));
}

#[test]
fn a_rescued_area_that_lost_tiles_with_the_log_the_sync_replaced_becomes_an_unfinished_download() {
    let sc = Scratch::new("share-rescue-partial");
    let p = device(&sc, "p");
    let copy = conflict(&p, "basemap (conflict, A, 2026-11-15 2040 UTC).sqlite");
    {
        let s = Store::open(&copy, true).unwrap();
        // "whole" has its tile; "lost" says complete but its tile was only in the log of the main file
        s.put_area("whole", "complete", &meta(1)).unwrap();
        s.put_batch(Table::Tiles, &[(1, 0, 0, b"t".to_vec())], "v1").unwrap();
        s.put_area("lost", "complete", &json!({"bbox": [10.0, 10.0, 11.0, 11.0], "minzoom": 1, "maxzoom": 1, "created": 1})).unwrap();
        s.checkpoint();
    }
    assert_eq!(p.rescue_conflicts(), 1);
    let state = |id: &str| p.areas("basemap").iter().find(|a| a.id == id).unwrap().state.clone();
    assert_eq!(state("whole"), "complete");
    assert_eq!(state("lost"), "partial", "carry on fetches what is missing");
}

#[test]
fn a_conflict_copy_that_is_another_devices_is_deleted_not_merged_and_the_live_file_that_is_this_devices_stays() {
    let sc = Scratch::new("share-rescue-theirs");
    let p = device(&sc, "p");
    own_areas(&sc, &["mine"]);
    hold(&p, "mine", 0, 0, 5);
    // the conflict copy synced here from the other device (conflict copies synced too): it holds none of P's areas
    let theirs = conflict(&p, "basemap (conflict, B, 2026-11-15 2040 UTC).sqlite");
    {
        let s = Store::open(&theirs, true).unwrap();
        s.put_area("anguilla", "complete", &meta(6)).unwrap();
        s.put_batch(Table::Tiles, &[(1, 1, 1, b"theirs".to_vec())], "v1").unwrap();
        s.checkpoint();
    }
    assert_eq!(p.rescue_conflicts(), 1);
    assert!(!theirs.exists());
    assert_eq!(ids(&p), ["mine"], "the other device's data is not P's own: its snapshot brings it");
    assert_eq!(tile(&p, 0, 0).unwrap(), b"tile-mine");
    assert_eq!(tile(&p, 1, 1), None);
}

#[test]
fn with_no_list_of_its_own_areas_nothing_is_dropped_and_every_copy_is_merged() {
    let sc = Scratch::new("share-rescue-nolist");
    let p = device(&sc, "p");
    hold(&p, "live", 0, 0, 5);
    let copy = conflict(&p, "basemap (conflict, B, 2026-11-15 2040 UTC).sqlite");
    {
        let s = Store::open(&copy, true).unwrap();
        s.put_area("copy", "complete", &meta(6)).unwrap();
        s.put_batch(Table::Tiles, &[(1, 1, 1, b"copy".to_vec())], "v1").unwrap();
        s.checkpoint();
    }
    assert_eq!(p.rescue_conflicts(), 1);
    assert!(!copy.exists());
    let mut got = ids(&p);
    got.sort();
    assert_eq!(got, ["copy", "live"]);
}

#[test]
fn an_area_this_device_holds_only_because_it_arrived_is_removed_once_a_peers_copy_has_it() {
    let sc = Scratch::new("share-repair");
    let (a, b) = (device(&sc, "a"), device(&sc, "b"));
    // A's app lists only "mine" as downloaded here; "theirs" was adopted from a store it did not download (kind "area")
    std::fs::write(sc.path("regions-app.json"), json!({"regions": {"r": {"areas": ["mine"]}, "area-x": {"kind": "area", "areas": ["theirs"]}}}).to_string()).unwrap();
    let east = json!({"bbox": [10.0, 10.0, 11.0, 11.0], "minzoom": 1, "maxzoom": 1, "created": 6});
    hold(&a, "mine", 0, 0, 5);
    for d in [&a, &b] {
        let s = d.store_create("basemap").unwrap();
        s.put_area("theirs", "complete", &east).unwrap();
        s.put_batch(Table::Tiles, &[(1, 1, 0, b"tile-theirs".to_vec())], "v1").unwrap();
    }
    b.maintain_share(NOW);
    // before B's snapshot is here, nothing can be said of "theirs": it stays
    assert_eq!(a.repair_received_areas(), 0);
    sync(&b, &a);
    assert_eq!(a.repair_received_areas(), 1);
    let own = Store::open(&a.store_path("basemap"), false).unwrap();
    let mut got: Vec<String> = own.areas().unwrap().into_iter().map(|x| x.0).collect();
    got.sort();
    assert_eq!(got, ["mine"], "A's own store is A's own again");
    assert_eq!(own.tile_count(), 1);
    // the other device's copy is read as before, and no delete was written
    assert_eq!(ids(&a), ["mine", "theirs"]);
    assert_eq!(tile(&a, 1, 0).unwrap(), b"tile-theirs");
    a.maintain_share(NOW);
    sync(&a, &b);
    assert_eq!(b.maintain_share(NOW).deleted, 0, "nothing of B's was deleted");
    assert_eq!(ids(&b), ["theirs", "mine"]);
}

#[test]
fn an_area_the_app_lists_as_adopted_is_no_evidence_that_the_device_downloaded_it() {
    let sc = Scratch::new("share-rescue-adopted");
    let p = device(&sc, "p");
    // P's app lists Anguilla as downloaded here and Monaco (arrived with the other device's live file) as adopted
    std::fs::write(sc.path("regions-app.json"), json!({"regions": {"r": {"areas": ["anguilla"]}, "area-m": {"kind": "area", "areas": ["monaco"]}}}).to_string()).unwrap();
    {
        let theirs = Store::open(&p.store_path("basemap"), true).unwrap();
        theirs.put_area("monaco", "complete", &meta(50)).unwrap();
        theirs.put_batch(Table::Tiles, &[(1, 1, 1, b"monaco".to_vec())], "v1").unwrap();
    }
    let own_copy = conflict(&p, "basemap (conflict, Android device, 2026-11-16 0522 UTC).sqlite");
    {
        let own = Store::open(&own_copy, true).unwrap();
        own.put_area("anguilla", "complete", &meta(60)).unwrap();
        own.put_batch(Table::Tiles, &[(1, 0, 0, b"anguilla".to_vec())], "v1").unwrap();
        own.checkpoint();
    }
    assert_eq!(p.rescue_conflicts(), 1);
    assert_eq!(ids(&p), ["anguilla"], "the received live file is dropped, not kept because the app adopted its area");
    assert_eq!(tile(&p, 1, 1), None);
}
