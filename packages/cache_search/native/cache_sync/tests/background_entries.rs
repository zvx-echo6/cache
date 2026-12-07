//! The background round's engine: Reticulum "entries" (the entry points from the file, no Wi-Fi auto, no test block), as
//! app/lib/background/sync_background.dart opens it. It reaches a device that is only behind a transport node (a stand-in for the
//! rnsd an entry point names) and syncs a file from it.
#![cfg(any(target_os = "linux", target_os = "android"))]

mod common;
use cache_sync::{Config, SyncEngine};
use common::*;
use serde_json::json;

#[test]
fn a_background_style_engine_reaches_a_peer_through_its_stored_entry_point() {
    let tmp = tempfile::tempdir().unwrap();
    let (db, da) = (tmp.path().join("b"), tmp.path().join("a"));
    let (fb, fa) = (tmp.path().join("folder-b"), tmp.path().join("folder-a"));
    std::fs::create_dir_all(&fb).unwrap();
    std::fs::create_dir_all(&da).unwrap();
    std::fs::write(fb.join("background.txt"), "through a stored entry point").unwrap();

    // B listens; the transport node listens for A's entry point and connects to B.
    let (port_b, port_mid) = (free_port(), free_port());
    let b = engine(&db, "Desk", Some(port_b), None);
    let _mid = node::transport(port_mid, port_b);
    std::fs::write(
        da.join("entry_points.json"),
        json!([{"id": "11111111111111111111111111111111", "host": "127.0.0.1", "port": port_mid, "private": false, "on": true,
                "cap_bytes": 52428800, "t": 1_790_000_000_000u64, "dev": "dev-x"}])
        .to_string(),
    )
    .unwrap();
    // The configuration the background round gives the engine: "entries", no interfaces of the test block.
    let cfg: Config = serde_json::from_value(json!({
        "dir": da, "name": "Phone", "interval_secs": 3600, "reserve_bytes": 0, "reticulum": "entries", "lifetime_secs": 300,
        "relay": false, "dht": false, "mdns": false, "lookup": false,
    }))
    .unwrap();
    let a = SyncEngine::open(cfg).unwrap();
    call(&a, "set_policy", json!({"network": true}));

    std::thread::sleep(std::time::Duration::from_secs(3));
    call(&b, "network_changed", json!({}));
    call(&a, "network_changed", json!({}));
    std::thread::sleep(std::time::Duration::from_secs(3));

    let code = call(&b, "link_code", json!({}))["code"].as_str().unwrap().to_string();
    assert_eq!(call(&a, "link", json!({"code": code}))["name"], "Desk");
    let id = call(&b, "share_add", json!({"path": fb, "name": "Family"}))["id"].as_str().unwrap().to_string();
    call(&a, "sync_now", json!({}));
    wait("the offer on A", 90, || call(&a, "status", json!({}))["offers"].as_array().map(|o| !o.is_empty()).unwrap_or(false));
    call(&a, "share_join", json!({"id": id, "path": fa}));
    call(&a, "sync_now", json!({}));
    wait("the file on A", 90, || fa.join("background.txt").exists());
    assert_eq!(std::fs::read_to_string(fa.join("background.txt")).unwrap(), "through a stored entry point");
    assert_eq!(via(&a, "Desk").as_deref(), Some("entry:11111111111111111111111111111111"), "carried through the entry point");
    a.close();
    b.close();
}
