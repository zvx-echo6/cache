use std::{
    fs,
    path::Path,
    time::{Duration, UNIX_EPOCH},
};

use cache_sync::SyncEngine;
use serde_json::json;

pub fn seed(dir: &Path, root: &Path) -> Vec<u8> {
    let old = br#"{"name":"Legacy owner","peers":[{"id":"legacy-peer","name":"Phone","linked":10,"link":{"v":{"mode":"send"},"t":4}}],"shares":["#;
    let share = serde_json::to_vec(&json!({"id": "libraries", "name": "Libraries", "path": root})).unwrap();
    let original = [old.as_slice(), &share, br#"],"links_migrated":true}"#].concat();
    fs::create_dir_all(dir.join("index")).unwrap();
    fs::write(dir.join("sync.json"), &original).unwrap();
    fs::create_dir_all(root.join("archive")).unwrap();
    let contents = b"previously linked";
    let path = root.join("archive/content.zim");
    fs::write(&path, contents).unwrap();
    fs::File::open(path)
        .unwrap()
        .set_times(fs::FileTimes::new().set_modified(UNIX_EPOCH + Duration::from_secs(1_600_000_000)))
        .unwrap();
    // A legacy device already indexed this path. Pin the author and cursor so
    // wire bytes do not depend on the engine's new identity or wall clock.
    let index = json!({
        "epoch": "legacy-fixture", "counter": 1,
        "files": {"archive/content.zim": {
            "hash": blake3::hash(contents).to_hex().to_string(), "size": contents.len(),
            "ver": {"at": 10, "by": "legacy-device"}, "ctr": 1
        }}
    });
    fs::write(dir.join("index/libraries.json"), serde_json::to_vec(&index).unwrap()).unwrap();
    original
}

pub fn wire(engine: &SyncEngine) -> [(&'static str, String); 3] {
    let list = engine
        .call("test_linked_wire", &json!({"peer":"legacy-peer","what":"list"}))
        .unwrap();
    let summary = engine
        .call("test_linked_wire", &json!({"peer":"legacy-peer","what":"summary"}))
        .unwrap();
    let meta: serde_json::Value = serde_json::from_str(summary.as_str().unwrap()).unwrap();
    let share = &meta["shares"][0];
    let diff = engine
        .call(
            "test_linked_wire",
            &json!({"peer":"legacy-peer","what":"diff","ask":{
                "share":"libraries","epoch":share["index"]["epoch"],"fp":share["fp"],"c":0
            }}),
        )
        .unwrap();
    [
        ("linked-list.json", list.as_str().unwrap().to_owned()),
        ("linked-summary.json", summary.as_str().unwrap().to_owned()),
        ("linked-delta.json", diff.as_str().unwrap().to_owned()),
    ]
}
