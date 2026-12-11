//! A device that says "not found" for a file is not asked for it again until its list of files changes.
//!
//! The other device answers "not found" when it lists a file it cannot read (the file a reference points at moved, changed or is out
//! of reach). Asking every round (30 to 40 a minute in the field) changes nothing. These tests cover the memory and its back-off
//! ([`cache_sync::missing`], with explicit clocks), a device with two providers where only one says "not found", the log line and the
//! failure fields, and the serving side: a device that cannot read a file it lists stops listing it, and lists it again when it can.
//!
//! The engine tests run in one test function because the log buffer is process-wide (the devices are told apart by name). The
//! unreadable file is a file whose mode is 000 (the store checks the size and time, which still say it is there, then cannot open it).
#![cfg(any(target_os = "linux", target_os = "android"))]

mod common;
use cache_sync::missing::{self, Memo};
use cache_sync::{take_log, Config, SyncEngine};
use common::*;
use serde_json::{json, Value};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

// ---------------------------------------------------------------------------------------------------- the memory and its back-off

#[test]
fn a_device_that_said_not_found_is_not_asked_again_until_its_list_changes() {
    let mut m = Memo::default();
    let t0 = Instant::now();
    assert!(m.may_ask("desk", "h1", "list-1", t0), "nothing is held against a device that has not said it");
    assert!(m.note("desk", "h1", "list-1".into(), t0), "the first answer is the one that is logged");
    // The list has not changed: never asked again, however long it has been.
    for secs in [0, 1, 59, 60, 3600, 5 * 3600] {
        assert!(!m.may_ask("desk", "h1", "list-1", t0 + Duration::from_secs(secs)), "unchanged list, {secs} s later");
    }
    // The list changed, but inside the back-off: still not asked (the safety net).
    assert!(!m.may_ask("desk", "h1", "list-2", t0 + Duration::from_secs(30)));
    // The list changed and the back-off is over: asked again.
    assert!(m.may_ask("desk", "h1", "list-2", t0 + Duration::from_secs(60)));
}

#[test]
fn the_back_off_doubles_from_a_minute_to_an_hour() {
    let secs: Vec<u64> = (1..=9).map(|n| missing::wait(n).as_secs()).collect();
    assert_eq!(secs, vec![60, 120, 240, 480, 960, 1920, 3600, 3600, 3600]);
    assert_eq!(missing::wait(u32::MAX).as_secs(), 3600, "never overflows");
    // Each further answer after the list changed doubles the wait.
    let mut m = Memo::default();
    let mut now = Instant::now();
    let mut waited = Vec::new();
    for n in 0..4u32 {
        let sig = format!("list-{n}");
        m.note("desk", "h1", sig.clone(), now);
        let next = format!("list-{}", n + 1);
        let mut s = 0;
        while !m.may_ask("desk", "h1", &next, now + Duration::from_secs(s)) {
            s += 1;
        }
        waited.push(s);
        now += Duration::from_secs(s);
    }
    assert_eq!(waited, vec![60, 120, 240, 480]);
}

#[test]
fn another_device_with_the_file_is_still_asked() {
    let mut m = Memo::default();
    let t0 = Instant::now();
    m.note("desk", "h1", "list-1".into(), t0);
    assert!(!m.may_ask("desk", "h1", "list-1", t0));
    assert!(m.may_ask("tablet", "h1", "list-9", t0), "another device is asked as usual");
    assert!(m.may_ask("desk", "h2", "list-1", t0), "the same device is asked for another file");
    // The file arrived from somewhere: nothing is held against anyone for it.
    m.forget_hash("h1");
    assert!(m.may_ask("desk", "h1", "list-1", t0) && m.is_empty());
}

#[test]
fn a_remembered_answer_is_forgotten_after_hours() {
    let mut m = Memo::default();
    let t0 = Instant::now();
    m.note("desk", "h1", "list-1".into(), t0);
    // Noting something else much later drops what is old, so the memory stays small; the device is asked again and logged again.
    assert!(m.note("tablet", "h2", "l".into(), t0 + missing::FORGET_AFTER + Duration::from_secs(1)));
    assert_eq!(m.len(), 1);
    assert!(m.note("desk", "h1", "list-1".into(), t0 + missing::FORGET_AFTER + Duration::from_secs(2)), "logged again");
}

// -------------------------------------------------------------------------------------------------------------- real devices

fn engine_hub(dir: &Path, name: &str) -> SyncEngine {
    let cfg: Config = serde_json::from_value(json!({
        "dir": dir, "name": name, "reticulum": true, "rns_interfaces": { "tcp_connect": hub(), "ingress_control": false },
        "interval_secs": 5, "reserve_bytes": 0,
    }))
    .unwrap();
    SyncEngine::open(cfg).unwrap()
}

fn peers(e: &SyncEngine) -> Vec<Value> {
    call(e, "status", json!({}))["peers"].as_array().cloned().unwrap_or_default()
}

fn tick(e: &SyncEngine) {
    call(e, "sync_now", json!({}));
    std::thread::sleep(Duration::from_millis(300));
}

fn link(shower: &SyncEngine, reader: &SyncEngine) {
    let code = call(shower, "link_code", json!({}))["code"].as_str().unwrap().to_string();
    call(reader, "link", json!({"code": code}));
    wait("the link confirmed", 60, || {
        tick(reader);
        peers(shower).iter().all(|p| p["unconfirmed"] == false) && !peers(shower).is_empty()
    });
}

fn id_of(e: &SyncEngine, name: &str) -> String {
    peers(e).iter().find(|p| p["name"] == name).unwrap_or_else(|| panic!("no {name} linked"))["id"].as_str().unwrap().to_string()
}

fn put(path: &Path, bytes: &[u8]) {
    let f = std::fs::File::create(path).unwrap();
    std::io::Write::write_all(&mut &f, bytes).unwrap();
    f.set_modified(std::time::SystemTime::now() - Duration::from_secs(60)).unwrap();
}

fn taken(e: &SyncEngine) -> u64 {
    call(e, "test_not_found", json!({}))["taken"].as_u64().unwrap()
}

fn index_lists(dir: &Path, share: &str, name: &str) -> bool {
    std::fs::read_to_string(dir.join("index").join(format!("{share}.json"))).map(|s| s.contains(name)).unwrap_or(false)
}

/// Whether `peer` is offered `name` in `e`'s file list (what a linked device gets).
fn offered(e: &SyncEngine, peer: &str, name: &str) -> bool {
    call(e, "test_view", json!({"peer": peer}))["shares"].as_array().unwrap().iter().any(|s| s["index"]["files"].get(name).is_some_and(|f| f["deleted"] != true))
}

struct Devs {
    _tmp: tempfile::TempDir,
    da: PathBuf,
    fa: PathBuf,
    fb: PathBuf,
    fx: PathBuf,
    a: SyncEngine,
    b: SyncEngine,
    x: SyncEngine,
}

fn devices() -> Devs {
    let tmp = tempfile::tempdir().unwrap();
    let dirs: Vec<PathBuf> = ["a", "b", "x", "fa", "fb", "fx"].iter().map(|n| tmp.path().join(n)).collect();
    for d in &dirs {
        std::fs::create_dir_all(d).unwrap();
    }
    let (a, b, x) = (engine_hub(&dirs[0], "Desk"), engine_hub(&dirs[1], "Phone"), engine_hub(&dirs[2], "Tablet"));
    link(&a, &b);
    link(&a, &x);
    link(&b, &x);
    Devs { da: dirs[0].clone(), fa: dirs[3].clone(), fb: dirs[4].clone(), fx: dirs[5].clone(), a, b, x, _tmp: tmp }
}

impl Devs {
    fn close(self) {
        self.a.close();
        self.b.close();
        self.x.close();
    }
}

#[test]
fn engines_do_not_ask_again_and_the_serving_side_stops_listing_what_it_cannot_read() {
    let d = devices();
    let (a_id_in_b, a_id_in_x) = (id_of(&d.b, "Desk"), id_of(&d.x, "Desk"));
    let _ = a_id_in_x;
    let big = random(3 * 1024 * 1024, 5);
    let unreadable = |p: &Path| std::fs::set_permissions(p, std::fs::Permissions::from_mode(0o000)).unwrap();
    let readable = |p: &Path| std::fs::set_permissions(p, std::fs::Permissions::from_mode(0o644)).unwrap();

    // ---- Serving side, first: Desk lists a file, then cannot read it; Phone asks, Desk re-checks and stops listing it.
    // Desk shares the folder alone for now, so nothing else interferes; Phone joins once the file is listed and unreadable.
    call(&d.a, "share_add", json!({"id": "fam", "name": "Family", "path": d.fa}));
    put(&d.fa.join("lost.bin"), &big);
    call(&d.a, "sync_now", json!({}));
    wait("Desk to list lost.bin", 30, || index_lists(&d.da, "fam", "lost.bin"));
    let desk_to_phone = id_of(&d.a, "Phone");
    assert!(offered(&d.a, &desk_to_phone, "lost.bin"), "Desk offers the file while it can read it");
    unreadable(&d.fa.join("lost.bin"));
    take_log();
    call(&d.b, "share_add", json!({"id": "fam", "name": "Family", "path": d.fb}));
    let mut lines: Vec<String> = Vec::new();
    wait("Desk to stop offering lost.bin", 60, || {
        tick(&d.b);
        lines.extend(take_log());
        !offered(&d.a, &desk_to_phone, "lost.bin")
    });
    assert_eq!(call(&d.a, "test_not_found", json!({}))["unreadable"], 1, "Desk remembers it cannot read the file");
    assert!(std::fs::metadata(d.fa.join("lost.bin")).is_ok(), "nothing is deleted on Desk");
    assert!(!d.fb.join("lost.bin").exists());
    // Once it can be read again, it is offered again (the next scan notices).
    readable(&d.fa.join("lost.bin"));
    wait("Desk to offer lost.bin again", 60, || {
        tick(&d.a);
        offered(&d.a, &desk_to_phone, "lost.bin")
    });
    assert_eq!(call(&d.a, "test_not_found", json!({}))["unreadable"], 0);

    // ---- Fetching side: Desk's serving check is off (hook), so Phone's memory shows alone.
    std::fs::write(d.da.join("no-unreadable-check"), b"").unwrap();
    let file2 = random(2 * 1024 * 1024, 7);
    put(&d.fa.join("gone.bin"), &file2);
    call(&d.a, "sync_now", json!({}));
    wait("Desk to list gone.bin", 30, || index_lists(&d.da, "fam", "gone.bin"));
    unreadable(&d.fa.join("gone.bin"));
    take_log();
    lines.clear();
    let before = taken(&d.b);
    for _ in 0..3 {
        tick(&d.b);
    }
    wait("Phone to be told not found", 60, || {
        tick(&d.b);
        taken(&d.b) > before
    });
    assert_eq!(taken(&d.b), before + 1);
    // Many rounds later: not asked again.
    for _ in 0..8 {
        call(&d.b, "test_round", json!({}));
        std::thread::sleep(Duration::from_millis(200));
    }
    assert_eq!(taken(&d.b), before + 1, "Desk was asked once, not every round");
    // lost.bin (Desk said so in the first part) and gone.bin.
    assert_eq!(call(&d.b, "test_not_found", json!({}))["remembered"], 2);
    lines.extend(take_log());
    for l in &lines {
        println!("{l}");
    }
    // The line: library name, a short hash prefix, the device, and why; once.
    let ours: Vec<&String> = lines.iter().filter(|l| l.contains("Family file ")).collect();
    assert_eq!(ours.len(), 1, "logged once per device and file: {lines:?}");
    let l = ours[0];
    assert!(l.starts_with("fetch from Desk skipped: Family file "), "{l}");
    assert!(l.contains("the other device's copy can't be read"), "{l}");
    let hash8 = l.split("Family file ").nth(1).unwrap().split(':').next().unwrap();
    assert_eq!(hash8.len(), 8, "a short hash prefix: {l}");
    assert!(!l.contains("gone.bin"), "no file name in the line: {l}");
    assert!(!lines.iter().any(|l| l.contains("stopped at 0/0 MB")), "the old line is not repeated: {lines:?}");
    // The failure fields are filled: reason 11 (not found), and the window that was asked.
    let fail = lines.iter().find(|l| l.starts_with("rns_file_failure reason=11 ")).unwrap_or_else(|| panic!("no failure record: {lines:?}"));
    assert!(!fail.contains("end_chunk=0 "), "the window asked is recorded: {fail}");

    // ---- Desk's list changes: still not asked inside the back-off.
    put(&d.fa.join("other.bin"), &random(64 * 1024, 11));
    call(&d.a, "sync_now", json!({}));
    wait("Desk to list other.bin", 30, || index_lists(&d.da, "fam", "other.bin"));
    wait("Phone to get other.bin", 60, || {
        tick(&d.b);
        d.fb.join("other.bin").exists()
    });
    for _ in 0..4 {
        call(&d.b, "test_round", json!({}));
    }
    assert_eq!(taken(&d.b), before + 1, "a changed list inside the back-off does not bring the ask back");

    // ---- Another device with the file is still used.
    call(&d.x, "share_add", json!({"id": "fam", "name": "Family", "path": d.fx}));
    put(&d.fx.join("gone.bin"), &file2);
    call(&d.x, "sync_now", json!({}));
    wait("Phone to get gone.bin from Tablet", 90, || {
        tick(&d.x);
        tick(&d.b);
        d.fb.join("gone.bin").exists()
    });
    assert!(std::fs::read(d.fb.join("gone.bin")).unwrap() == file2);
    assert_eq!(taken(&d.b), before + 1, "Desk was not asked again while Tablet supplied it");
    let _ = a_id_in_b;
    d.close();
}
