//! The engine starts metered when its config says so (the app and a background round open it on mobile data with downloads off),
//! not unmetered until the first `set_policy`.

use cache_sync::{Config, SyncEngine};
use serde_json::json;

fn cfg(dir: &std::path::Path, extra: serde_json::Value) -> Config {
    let mut v = json!({"dir": dir, "name": "Phone", "relay": false, "dht": false, "mdns": false, "lookup": false, "interval_secs": 5, "reserve_bytes": 0});
    v.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
    serde_json::from_value(v).unwrap()
}

fn metered(e: &SyncEngine) -> bool {
    e.call("status", &json!({})).unwrap()["metered"].as_bool().unwrap()
}

#[test]
fn the_engine_starts_metered_from_its_config_and_set_policy_still_changes_it() {
    let tmp = tempfile::tempdir().unwrap();
    let on = SyncEngine::open(cfg(&tmp.path().join("a"), json!({"metered": true}))).unwrap();
    assert!(metered(&on), "config metered: true starts metered");
    on.call("set_policy", &json!({"metered": false})).unwrap();
    assert!(!metered(&on));
    on.close();
    let off = SyncEngine::open(cfg(&tmp.path().join("b"), json!({}))).unwrap();
    assert!(!metered(&off), "unset: unmetered, as before");
    off.close();
}
