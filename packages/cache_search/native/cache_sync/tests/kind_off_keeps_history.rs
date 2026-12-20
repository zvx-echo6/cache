//! Switching a share off and on again on one device (what a kind's switch does) keeps what each side changed meanwhile:
//! `share_remove` with `keep_history` keeps the index, the seen file and the stored tags, so the share comes back with its
//! history instead of as a stranger (no "(conflict, ...)" copies, no deleted file coming back).

#![cfg(any(target_os = "linux", target_os = "android"))]

mod common;
use cache_sync::{Config, SyncEngine};
use serde_json::{json, Value};
use std::{path::Path, time::Duration};

fn engine(dir: &Path, name: &str) -> SyncEngine {
    let cfg: Config = serde_json::from_value(json!({
        "dir": dir, "name": name, "reticulum": true, "rns_interfaces": { "tcp_connect": common::hub() },
        "interval_secs": 5, "reserve_bytes": 0,
    }))
    .unwrap();
    SyncEngine::open(cfg).unwrap()
}

fn wait(what: &str, secs: u64, mut ok: impl FnMut() -> bool) {
    for _ in 0..secs * 4 {
        if ok() {
            return;
        }
        std::thread::sleep(Duration::from_millis(250));
    }
    panic!("timed out waiting for {what}");
}

fn call(e: &SyncEngine, m: &str, a: Value) -> Value {
    e.call(m, &a).unwrap_or_else(|err| panic!("{m}: {err:#}"))
}

fn names(dir: &Path) -> Vec<String> {
    let mut v: Vec<String> = std::fs::read_dir(dir).unwrap().filter_map(|e| e.ok()).map(|e| e.file_name().to_string_lossy().into_owned()).collect();
    v.sort();
    v
}

fn round(a: &SyncEngine, b: &SyncEngine) {
    call(a, "sync_now", json!({}));
    std::thread::sleep(Duration::from_secs(1));
    call(b, "sync_now", json!({}));
    std::thread::sleep(Duration::from_secs(2));
}

#[test]
fn a_kind_switched_off_and_on_keeps_each_sides_changes() {
    let tmp = tempfile::tempdir().unwrap();
    let (da, db) = (tmp.path().join("a"), tmp.path().join("b"));
    let (fa, fb) = (tmp.path().join("folder-a"), tmp.path().join("folder-b"));
    std::fs::create_dir_all(&fa).unwrap();
    for n in ["x", "y", "z", "w", "v"] {
        std::fs::write(fa.join(n), format!("{n} original")).unwrap();
    }
    let a = engine(&da, "Desk");
    let b = engine(&db, "Phone");
    let code = call(&a, "link_code", json!({}))["code"].as_str().unwrap().to_string();
    call(&b, "link", json!({"code": code}));
    let id = call(&a, "share_add", json!({"path": fa, "name": "Notes"}))["id"].as_str().unwrap().to_string();
    call(&b, "sync_now", json!({}));
    wait("the offer on B", 30, || call(&b, "status", json!({}))["offers"].as_array().map(|o| !o.is_empty()).unwrap_or(false));
    call(&b, "share_join", json!({"id": id, "path": fb}));
    call(&b, "sync_now", json!({}));
    wait("all five files on B", 60, || ["x", "y", "z", "w", "v"].iter().all(|n| fb.join(n).exists()));
    // Let both sides settle so each knows the other has everything.
    std::thread::sleep(Duration::from_secs(6));
    round(&a, &b);

    // B's switch goes off.
    call(&b, "share_remove", json!({"id": id, "keep_history": true}));
    std::thread::sleep(Duration::from_millis(1200));

    // Meanwhile, on A: edit x, add a1, delete y. On B: edit w, add b1, delete v.
    std::fs::write(fa.join("x"), "x edited on A").unwrap();
    std::fs::write(fa.join("a1"), "a1").unwrap();
    std::fs::remove_file(fa.join("y")).unwrap();
    std::fs::write(fb.join("w"), "w edited on B").unwrap();
    std::fs::write(fb.join("b1"), "b1").unwrap();
    std::fs::remove_file(fb.join("v")).unwrap();
    call(&a, "sync_now", json!({}));
    std::thread::sleep(Duration::from_secs(2));

    // Switched back on.
    call(&b, "share_add", json!({"id": id, "name": "Notes", "path": fb}));
    for _ in 0..4 {
        round(&a, &b);
        round(&b, &a);
    }

    for d in [&fa, &fb] {
        let n = names(d);
        assert_eq!(std::fs::read_to_string(d.join("x")).unwrap(), "x edited on A", "{d:?}: {n:?}");
        assert_eq!(std::fs::read_to_string(d.join("w")).unwrap(), "w edited on B", "{d:?}: {n:?}");
        assert!(d.join("a1").exists() && d.join("b1").exists(), "{d:?}: {n:?}");
        assert!(!d.join("y").exists() && !d.join("v").exists(), "a deleted file came back before restore in {d:?}: {n:?}");
        assert!(n.iter().all(|f| !f.contains("conflict")), "a conflict copy in {d:?}: {n:?}");
    }
    common::restore_linked_hold(&b, "y");
    common::restore_linked_hold(&a, "v");
    wait("both controlled restores sync back", 90, || fa.join("y").exists() && fb.join("v").exists());
    a.close();
    b.close();
}

#[test]
fn share_remove_without_keep_history_deletes_index_and_seen() {
    let tmp = tempfile::tempdir().unwrap();
    let (da, fa) = (tmp.path().join("a"), tmp.path().join("folder-a"));
    std::fs::create_dir_all(&fa).unwrap();
    std::fs::write(fa.join("x"), "x").unwrap();
    let a = engine(&da, "Desk");
    let id = call(&a, "share_add", json!({"path": fa, "name": "Notes"}))["id"].as_str().unwrap().to_string();
    let (index, seen) = (da.join("index").join(format!("{id}.json")), da.join("index").join(format!("{id}.seen.json")));
    call(&a, "sync_now", json!({}));
    wait("the index and seen files", 30, || index.exists() && seen.exists());
    let hold = da.join("hold-rescan");
    std::fs::write(&hold, b"").unwrap();
    let new = fa.join("new.txt");
    std::fs::write(&new, "the stale scan would publish a tag for this file").unwrap();
    std::fs::File::open(&new).unwrap().set_modified(std::time::SystemTime::now() - Duration::from_secs(60)).unwrap();
    std::thread::scope(|threads| {
        struct ReleaseScan<'a>(&'a Path);
        impl Drop for ReleaseScan<'_> {
            fn drop(&mut self) {
                let _ = std::fs::remove_file(self.0);
            }
        }
        let release = ReleaseScan(&hold);
        let scan = threads.spawn(|| call(&a, "test_round", json!({})));
        wait("the rescan to reach its index write", 10, || da.join("hold-rescan.held").exists());
        call(&a, "share_remove", json!({"id": id}));
        assert!(!index.exists() && !seen.exists());
        drop(release);
        scan.join().unwrap();
    });
    assert!(!index.exists() && !seen.exists());
    assert_eq!(call(&a, "test_file_tags", json!({"id": id}))["count"], 0,
        "the old scan cannot publish a tag after removal");
    a.close();
}

#[test]
fn switching_off_one_group_keeps_the_file_and_the_other_circle_history() {
    use cache_sync::circles::{Circle, Folder, Kind, Operation, Selection};

    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("sync");
    let root = tmp.path().join("models");
    std::fs::create_dir_all(&root).unwrap();
    let path = root.join("local.gguf");
    std::fs::write(&path, b"one model").unwrap();
    std::fs::File::open(&path)
        .unwrap()
        .set_times(std::fs::FileTimes::new().set_modified(std::time::SystemTime::now() - Duration::from_secs(10)))
        .unwrap();
    let cfg: Config = serde_json::from_value(json!({"dir":dir, "reticulum":false})).unwrap();
    let e = SyncEngine::open(cfg).unwrap();
    e.register_circle_root(Folder::Models, &root).unwrap();
    let a = Circle::group([1; 16], Kind::Models);
    let b = Circle::group([2; 16], Kind::Models);
    let enabled = Selection {
        enabled: true,
        ..Default::default()
    };
    e.circles().set_selection(a, enabled.clone()).unwrap();
    e.circles().set_selection(b, enabled.clone()).unwrap();
    e.rescan_circle_items().unwrap();
    let active_a = e.circles().view(a);
    let active_b = e.circles().view(b);
    let id = active_a.changes[0].item.clone();
    e.circles().set_selection(a, Selection::default()).unwrap();
    let stopped = e.circles().changes_since(a, active_a.counter);
    assert_eq!(stopped.changes[0].operation, Operation::Withdraw);
    assert_eq!(e.circles().view(b), active_b);
    assert!(path.exists());

    // A missing directory is not evidence of deliberate deletion.
    let aside = root.with_extension("aside");
    std::fs::rename(&root, &aside).unwrap();
    e.rescan_circle_items().unwrap();
    assert_eq!(e.circles().view(b), active_b);
    std::fs::rename(&aside, &root).unwrap();

    e.circles().record_delete(&id).unwrap();
    std::fs::remove_file(path).unwrap();
    e.rescan_circle_items().unwrap();
    assert!(e.circles().changes_since(a, stopped.counter).changes.is_empty());
    let deleted = e.circles().changes_since(b, active_b.counter);
    assert_eq!(deleted.changes.len(), 1);
    assert_eq!(deleted.changes[0].operation, Operation::Delete);
    e.close();

    let cfg: Config = serde_json::from_value(json!({"dir":dir, "reticulum":false})).unwrap();
    let e = SyncEngine::open(cfg).unwrap();
    e.circles().set_selection(a, enabled).unwrap();
    assert!(e.circles().changes_since(a, stopped.counter).changes.is_empty());
    assert_eq!(e.circles().changes_since(b, active_b.counter), deleted);
    e.close();
}
