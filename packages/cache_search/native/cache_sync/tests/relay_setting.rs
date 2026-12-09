//! "Relay for others": on by default, `set_relay` changes it, the status reports it, and the app's saved setting
//! (`relay_for_others` in the config, as with the other Ways to connect switches) starts the engine with it.

use cache_sync::{Config, SyncEngine};
use serde_json::json;

fn cfg(dir: &std::path::Path, extra: serde_json::Value) -> Config {
    let mut v = json!({"dir": dir, "name": "Phone", "relay": false, "dht": false, "mdns": false, "lookup": false, "interval_secs": 5, "reserve_bytes": 0});
    v.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
    serde_json::from_value(v).unwrap()
}

fn relay(e: &SyncEngine) -> bool {
    e.call("status", &json!({})).unwrap()["relay"].as_bool().unwrap()
}

#[test]
fn relay_for_others_is_on_by_default_round_trips_and_starts_from_the_saved_setting() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("a");
    let e = SyncEngine::open(cfg(&dir, json!({}))).unwrap();
    assert!(relay(&e), "on by default");
    e.call("set_relay", &json!({"on": false})).unwrap();
    assert!(!relay(&e));
    assert!(e.call("set_relay", &json!({})).is_err(), "on is required");
    e.close();
    // The app keeps the switch and gives it back at the next start.
    let e = SyncEngine::open(cfg(&dir, json!({"relay_for_others": false}))).unwrap();
    assert!(!relay(&e), "started off from the saved setting");
    e.call("set_relay", &json!({"on": true})).unwrap();
    assert!(relay(&e));
    e.close();
}
