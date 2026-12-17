//! Linux capability checks are radio-free. The ignored startup probe accesses the actual host adapter explicitly.
#![cfg(all(target_os = "linux", feature = "linux-bluetooth"))]

use cache_sync::{Config, SyncEngine};
use serde_json::json;

fn engine(dir: &std::path::Path, reticulum: bool) -> SyncEngine {
    SyncEngine::open(serde_json::from_value::<Config>(json!({
        "dir": dir, "relay": false, "dht": false, "mdns": false, "lookup": false,
        "interval_secs": 600, "reticulum": if reticulum { json!("entries") } else { json!(false) },
    })).unwrap()).unwrap()
}

#[test]
fn linux_capability_reports_bluez_without_opening_a_radio() {
    let dir = tempfile::tempdir().unwrap();
    let e = engine(dir.path(), true);
    let status = e.call("bluetooth_status", &json!({})).unwrap();
    assert_eq!(status["supported"], true);
    assert_eq!(status["backend"], "bluez");
    assert!(status["handle"].is_null());
    assert!(status["ready"].is_null());
    assert_eq!(status["peers"], 0);
    assert!(status.get("error").is_none());
    e.close();
}

#[test]
fn an_engine_without_reticulum_does_not_claim_a_linux_bluetooth_adapter() {
    let dir = tempfile::tempdir().unwrap();
    let e = engine(dir.path(), false);
    let status = e.call("bluetooth_status", &json!({})).unwrap();
    assert_eq!(status["supported"], false);
    assert!(status["backend"].is_null());
    assert!(e.call("bluetooth_start", &json!({})).is_err());
    e.close();
}

#[test]
#[ignore = "accesses the host BlueZ adapter; run explicitly in Linux device acceptance"]
fn linux_adapter_startup_is_bounded_and_does_not_disable_ip() {
    use std::time::{Duration, Instant};
    let dir = tempfile::tempdir().unwrap();
    let e = engine(dir.path(), true);
    e.call("set_policy", &json!({"network": true, "ip_network": true})).unwrap();
    let handle = e.call("bluetooth_start", &json!({})).unwrap()["handle"].as_u64().unwrap();
    assert!(cache_rns::bluetooth::android_bridge(handle).is_none());
    let began = Instant::now();
    loop {
        let status = e.call("bluetooth_status", &json!({})).unwrap();
        assert!(status.get("error").is_none());
        if status["ready"] == true || status["terminal"] == true { break; }
        assert!(began.elapsed() < Duration::from_secs(30), "startup must report ready or unavailable");
        std::thread::sleep(Duration::from_millis(20));
    }
    let status = e.call("status", &json!({})).unwrap();
    assert_eq!(status["network"], true);
    assert_eq!(status["ip_network"], true);
    e.call("bluetooth_stop", &json!({})).unwrap();
    assert!(e.call("bluetooth_status", &json!({})).unwrap()["handle"].is_null());
    e.close();
}
