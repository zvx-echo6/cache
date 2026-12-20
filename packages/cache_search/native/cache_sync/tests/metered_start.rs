//! The engine starts metered when its config says so (the app and a background round open it on mobile data with downloads off),
//! not unmetered until the first `set_policy`.

use cache_sync::{Config, SyncEngine};
use serde_json::json;

#[cfg(any(target_os = "linux", target_os = "android"))]
mod common;
#[cfg(any(target_os = "linux", target_os = "android"))]
#[path = "support/group_serving.rs"]
mod scoped;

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

#[cfg(any(target_os = "linux", target_os = "android"))]
#[test]
fn group_bulk_transfer_respects_metered_start_on_the_requesting_entry_route() {
    use cache_sync::circles::{Folder, Kind};
    use common::{call, free_port, random, rnsd, wait_dbg};
    let tmp = tempfile::tempdir().unwrap();
    let port = free_port();
    let _entry = rnsd::server(port, None);
    let a = scoped::entry_engine(&tmp.path().join("a"), "Publisher", port, 128 * 1024, false, &["models"]);
    let b = scoped::entry_engine(&tmp.path().join("b"), "Mobile receiver", port, 128 * 1024, true, &["models"]);
    let group = scoped::group(&a, "Metered group");
    scoped::join(&a, &b, group, false);
    let request = scoped::scope(&a, group, Kind::Models);
    let root = tmp.path().join("models");
    let contents = random(30 * 1024, 98);
    scoped::put(&root.join("model.gguf"), &contents);
    a.register_circle_root(Folder::Models, &root).unwrap();
    scoped::enable(&a, request);
    scoped::enable(&b, request);
    scoped::negotiate(&a, &b, group);
    let logs = || call(&b, "status", json!({}))["log"].to_string();
    let model = || scoped::installed(&b, Kind::Models, Folder::Models, "model.gguf");
    wait_dbg("the metered route to hold the model", 90, || logs().contains("held by the medium route class"), logs);
    assert!(model().is_empty());
    assert!(metered(&b));
    call(&b, "set_policy", json!({"metered":false}));
    wait_dbg("the model to arrive after the route is unmetered", 90, || model().len() == 1, logs);
    assert_eq!(model().remove(0).1, contents);
    b.close();
    a.close();
}
