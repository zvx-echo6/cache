//! Status must expose settled content changes even when file and byte totals are unchanged.
use cache_sync::{Config, SyncEngine};
use serde_json::{json, Value};
use std::{path::Path, time::{Duration, SystemTime}};

fn call(engine: &SyncEngine, method: &str, args: Value) -> Value {
    engine.call(method, &args).unwrap_or_else(|error| panic!("{method}: {error:#}"))
}

fn share(engine: &SyncEngine) -> Value {
    call(engine, "status", json!({}))["shares"][0].clone()
}

fn revision(status: &Value) -> &str {
    status["revision"].as_str().expect("status carries an opaque string revision")
}

fn write_settled(path: &Path, content: &[u8], age: u64) {
    std::fs::write(path, content).unwrap();
    // The production scan must see a complete, settled write; distinct mtimes also exercise its changed-file path.
    std::fs::File::options().write(true).open(path).unwrap()
        .set_modified(SystemTime::now() - Duration::from_secs(age)).unwrap();
}

#[test]
fn same_size_edits_and_renames_change_status_revision_but_unchanged_scans_do_not() {
    let tmp = tempfile::tempdir().unwrap();
    let folder = tmp.path().join("notes");
    std::fs::create_dir(&folder).unwrap();
    let file = folder.join("entry.md");
    write_settled(&file, b"first note", 30);
    let mut cfg: Config = serde_json::from_value(json!({
        "dir": tmp.path().join("engine"), "name": "Desk", "relay": false,
        "dht": false, "mdns": false, "lookup": false, "interval_secs": 3600, "reserve_bytes": 0,
    })).unwrap();
    let engine = SyncEngine::open(cfg.clone()).unwrap();
    call(&engine, "share_add", json!({"id": "notes", "name": "Notes", "path": folder}));
    call(&engine, "test_round", json!({}));
    let first = share(&engine);
    assert_eq!((first["files"].as_u64(), first["bytes"].as_u64()), (Some(1), Some(10)));

    call(&engine, "test_round", json!({}));
    assert_eq!(revision(&share(&engine)), revision(&first), "reading/scanning unchanged content is not a change");

    // A fresh index has the same counter, but a different epoch. Close the old
    // owner first so its background scanner cannot write across this boundary.
    engine.close();
    cfg.dir = tmp.path().join("replacement-engine");
    let engine = SyncEngine::open(cfg).unwrap();
    call(&engine, "share_add", json!({"id": "notes", "name": "Notes", "path": folder}));
    call(&engine, "test_round", json!({}));
    let recreated = share(&engine);
    assert_eq!(revision(&first).rsplit_once(':').unwrap().1, revision(&recreated).rsplit_once(':').unwrap().1);
    assert_ne!(revision(&first), revision(&recreated), "a new index epoch cannot reuse an old revision");

    write_settled(&file, b"other note", 20);
    call(&engine, "test_round", json!({}));
    let edited = share(&engine);
    assert_eq!((&edited["files"], &edited["bytes"]), (&first["files"], &first["bytes"]));
    assert_ne!(revision(&edited), revision(&recreated), "equal-size content updates must wake host and browser readers");
    assert_eq!(edited["pending_files"], 0);

    std::fs::rename(&file, folder.join("renamed.md")).unwrap();
    call(&engine, "test_round", json!({}));
    let renamed = share(&engine);
    assert_eq!((&renamed["files"], &renamed["bytes"]), (&first["files"], &first["bytes"]));
    assert_ne!(revision(&renamed), revision(&edited), "renames can preserve both totals");
    call(&engine, "test_round", json!({}));
    assert_eq!(revision(&share(&engine)), revision(&renamed));
    engine.close();
}
