//! Software-only mobile bridge lifecycle through the public sync API. No native adapter, radio, relay or discovery service.
#![cfg(all(feature = "bluetooth", any(all(target_os = "linux", not(feature = "linux-bluetooth")), target_os = "android")))]

use cache_sync::{Config, SyncEngine};
use serde_json::json;

fn engine(dir: &std::path::Path, reticulum: bool) -> SyncEngine {
    SyncEngine::open(serde_json::from_value::<Config>(json!({
        "dir": dir, "relay": false, "dht": false, "mdns": false, "lookup": false,
        "interval_secs": 600, "reticulum": if reticulum { json!("entries") } else { json!(false) },
    })).unwrap()).unwrap()
}

#[test]
fn mobile_callbacks_are_revoked_on_stop_and_engine_close() {
    let dir = tempfile::tempdir().unwrap();
    let e = engine(dir.path(), true);
    assert!(e.call("bluetooth_status", &json!({})).unwrap()["handle"].is_null());
    let first = e.call("bluetooth_start", &json!({})).unwrap()["handle"].as_u64().unwrap();
    assert_eq!(e.call("bluetooth_start", &json!({})).unwrap()["handle"], first, "start is idempotent");
    assert!(cache_rns::bluetooth::android_bridge(first).is_some());
    e.call("bluetooth_stop", &json!({})).unwrap();
    e.call("bluetooth_stop", &json!({})).unwrap();
    assert!(cache_rns::bluetooth::android_bridge(first).is_none());
    let second = e.call("bluetooth_start", &json!({})).unwrap()["handle"].as_u64().unwrap();
    assert_ne!(first, second);
    assert!(cache_rns::bluetooth::android_bridge(second).is_some());
    e.close();
    assert!(cache_rns::bluetooth::android_bridge(second).is_none(), "closing the engine also closes its platform callbacks");
}

#[test]
fn an_engine_without_reticulum_does_not_create_a_bluetooth_session() {
    let dir = tempfile::tempdir().unwrap();
    let e = engine(dir.path(), false);
    assert!(e.call("bluetooth_start", &json!({})).is_err());
    assert!(e.call("bluetooth_status", &json!({})).unwrap()["handle"].is_null());
    e.close();
}

#[test]
fn ip_permission_is_independent_of_the_local_sync_session() {
    let dir = tempfile::tempdir().unwrap();
    let e = engine(dir.path(), true);
    e.call("set_policy", &json!({"network": true, "ip_network": false})).unwrap();
    let first = e.call("bluetooth_start", &json!({})).unwrap()["handle"].as_u64().unwrap();
    let status = e.call("status", &json!({})).unwrap();
    assert_eq!(status["network"], true, "local sync can run without IP permission");
    assert_eq!(status["ip_network"], false);
    e.call("set_policy", &json!({"network": true, "ip_network": false})).unwrap();
    assert_eq!(e.call("bluetooth_status", &json!({})).unwrap()["handle"], first, "reapplying policy does not restart the carrier");
    e.call("network_changed", &json!({})).unwrap();
    e.call("set_policy", &json!({"network": true, "ip_network": true})).unwrap();
    let restored = e.call("bluetooth_status", &json!({})).unwrap()["handle"].as_u64().unwrap();
    assert_eq!(first, restored, "restoring IP preserves the existing Bluetooth carrier");
    assert!(cache_rns::bluetooth::android_bridge(first).is_some(), "the original platform callbacks remain usable");
    let status = e.call("status", &json!({})).unwrap();
    assert_eq!(status["network"], true);
    assert_eq!(status["ip_network"], true);
    e.close();
    assert!(cache_rns::bluetooth::android_bridge(first).is_none());
}

// cache: group-only-links. Two fresh phones (no shared circle) pair over a virtual Bluetooth link through the Nearby invite exception:
// with both Nearby pages open each advertises the Nearby UUID and a marker, the lower marker dials, and the greeting skips the circle
// proof. When the pairing ends the stranger link is dropped; the two devices, now linked, meet again by their new circle's codes and
// sync Markdown with IP denied.
#[test]
fn linked_engines_sync_markdown_over_virtual_gatt_with_ip_denied() {
    use std::time::{Duration, Instant};
    use cache_rns::bluetooth::{android_bridge, see_advert, AndroidBleIngressAdmission};
    fn wait_for(what: &str, secs: u64, mut ready: impl FnMut() -> bool) {
        let start = Instant::now();
        while !ready() {
            assert!(start.elapsed() < Duration::from_secs(secs), "timed out: {what}");
            std::thread::sleep(Duration::from_millis(50));
        }
    }
    let tmp = tempfile::tempdir().unwrap();
    let (fa, fb) = (tmp.path().join("notes-a"), tmp.path().join("notes-b"));
    std::fs::create_dir_all(&fa).unwrap();
    std::fs::create_dir_all(&fb).unwrap();
    let note = b"# BLE-only note\nThis Markdown must sync while IP permission is denied.\n";
    let mut file = std::fs::File::create(fa.join("proof.md")).unwrap();
    std::io::Write::write_all(&mut file, note).unwrap();
    file.set_modified(std::time::SystemTime::now() - Duration::from_secs(60)).unwrap();
    drop(file);
    let a = engine(&tmp.path().join("a"), true);
    let b = engine(&tmp.path().join("b"), true);
    for e in [&a, &b] {
        // No GPS must still permit discovery and transfer over a newly usable local member.
        e.call("set_announce_location", &json!({"fix": null})).unwrap();
        e.call("set_policy", &json!({"network": true, "ip_network": false})).unwrap();
    }
    let ah = a.call("bluetooth_start", &json!({})).unwrap()["handle"].as_u64().unwrap();
    let bh = b.call("bluetooth_start", &json!({})).unwrap()["handle"].as_u64().unwrap();
    let ab = android_bridge(ah).unwrap();
    let bb = android_bridge(bh).unwrap();
    let start = Instant::now();
    while ab.radio_state() == 0 || bb.radio_state() == 0 {
        assert!(start.elapsed() < Duration::from_secs(10), "both virtual adapters are requested");
        std::thread::sleep(Duration::from_millis(10));
    }
    ab.set_psm(0);
    bb.set_psm(0);
    // Two strangers with no circles advertise nothing, and dial no one, until a Nearby page is open.
    let mut blob = [0u8; 64];
    assert_eq!((ab.advertisement(&mut blob), bb.advertisement(&mut blob)), (0, 0));
    let runtime = tokio::runtime::Runtime::new().unwrap();
    let pump = {
        let (ab, bb) = (ab.clone(), bb.clone());
        runtime.spawn(async move {
            let mut bytes = vec![0; 4096];
            loop {
                for id in [1, 2] {
                    for (from, to) in [(&ab, &bb), (&bb, &ab)] {
                        let n = from.control_out(id, &mut bytes);
                        if n > 0 && to.control_in(id, &bytes[..n]) == AndroidBleIngressAdmission::Accepted {
                            assert!(from.commit_control_out(id));
                        }
                        let n = from.data_out(id, &mut bytes);
                        if n > 0 && to.data_in(id, &bytes[..n]) == AndroidBleIngressAdmission::Accepted {
                            assert!(from.commit_data_out(id));
                        }
                    }
                }
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        })
    };
    // Both Nearby pages open: each advertises the Nearby UUID and its own marker (with no circles, the main advert is the Nearby
    // advert: uuid (16) | main_len | version 5, marker (4) | scan_len 0).
    a.call("pairing_open", &json!({"name": "BLE Desk", "kind": "computer"})).unwrap();
    b.call("pairing_open", &json!({"name": "BLE Phone", "kind": "phone"})).unwrap();
    let marker = |bridge: &cache_rns::bluetooth::AndroidBleBridge| -> Option<[u8; 4]> {
        let mut blob = [0u8; 64];
        let n = bridge.advertisement(&mut blob);
        (n == 16 + 1 + 5 + 1 && blob[16] == 5 && blob[17] == 5 && blob[22] == 0).then(|| blob[18..22].try_into().unwrap())
    };
    wait_for("both Nearby adverts", 10, || marker(&ab).is_some() && marker(&bb).is_some());
    let (ma, mb) = (marker(&ab).unwrap(), marker(&bb).unwrap());
    assert_ne!(ma, mb, "two sessions have different markers");
    // The lower marker dials; the address tie-break plays no part.
    let (dialer, listener) = if ma < mb { (&ab, &bb) } else { (&bb, &ab) };
    assert!(see_advert(dialer, listener, [2, 0, 0, 0, 0, 2]), "the lower marker sees the other's Nearby advert and dials");
    assert!(!see_advert(listener, dialer, [2, 0, 0, 0, 0, 1]), "the higher marker does not dial");
    assert!(dialer.link_up(1, [2, 0, 0, 0, 0, 2], None, true));
    assert!(listener.link_up(1, [2, 0, 0, 0, 0, 1], None, false));
    wait_for("native BLE negotiation creates both data interfaces", 10, || {
        [&a, &b].iter().all(|e| e.call("bluetooth_status", &json!({})).unwrap()["peers"].as_u64().unwrap() > 0)
    });
    // The Nearby pages see each other over the stranger link, and the people confirm the same three words.
    let mut seen = Vec::new();
    for e in [&a, &b] {
        wait_for("Nearby discovers the Bluetooth peer without IP", 15, || {
            let nearby = e.call("nearby_list", &json!({})).unwrap();
            let devices = nearby["devices"].as_array().unwrap();
            if devices.is_empty() {
                return false;
            }
            assert!(devices.iter().all(|d| d["via"] == "bluetooth"));
            seen.push(devices[0]["id"].as_str().unwrap().to_string());
            true
        });
    }
    let state = |e: &cache_sync::SyncEngine| e.call("nearby_state", &json!({})).unwrap()["state"].as_str().unwrap_or_default().to_string();
    a.call("nearby_link", &json!({"id": seen[0]})).unwrap();
    wait_for("words on both", 45, || state(&a) == "words" && state(&b) == "words");
    a.call("nearby_answer", &json!({"ok": true})).unwrap();
    b.call("nearby_answer", &json!({"ok": true})).unwrap();
    wait_for("both linked", 30, || state(&a) == "linked" && state(&b) == "linked");
    // The pairing ended, so both pages are closed: the stranger link is dropped (the platform is told to close connection 1), and
    // neither advertises the Nearby UUID any more.
    let (mut closed_a, mut closed_b) = (false, false);
    wait_for("the stranger link is dropped when the pairing ends", 15, || {
        closed_a |= ab.next_close() == Some(1);
        closed_b |= bb.next_close() == Some(1);
        closed_a && closed_b
    });
    ab.disconnected(1);
    bb.disconnected(1);
    // Now linked, the devices have a circle of their own: they advertise its codes and meet again by them.
    let mut prefix = [0u8; 12];
    assert_eq!(ab.circle_uuid_prefix(&mut prefix), 12);
    wait_for("both advertise circle codes", 15, || {
        let mut blob = [0u8; 64];
        [&ab, &bb].iter().all(|b| b.advertisement(&mut blob) > 0 && blob[..12] == prefix)
    });
    assert!(ab.link_up(2, [2, 0, 0, 0, 0, 2], None, false));
    assert!(see_advert(&bb, &ab, [2, 0, 0, 0, 0, 1]), "the dialer sees a code of its new circle");
    assert!(bb.link_up(2, [2, 0, 0, 0, 0, 1], None, true));
    wait_for("both circle links are up", 15, || {
        [&a, &b].iter().all(|e| e.call("bluetooth_status", &json!({})).unwrap()["peers"].as_u64().unwrap() > 0)
    });
    a.call("share_add", &json!({"id": "notebooks", "name": "Notebooks", "path": fa})).unwrap();
    b.call("share_add", &json!({"id": "notebooks", "name": "Notebooks", "path": fb})).unwrap();
    let start = Instant::now();
    while std::fs::read(fb.join("proof.md")).ok().as_deref() != Some(note.as_slice()) {
        assert!(start.elapsed() < Duration::from_secs(30), "Markdown crosses the BLE-only engine path");
        a.call("sync_now", &json!({})).unwrap();
        b.call("sync_now", &json!({})).unwrap();
        std::thread::sleep(Duration::from_millis(200));
    }
    for e in [&a, &b] {
        let status = e.call("status", &json!({})).unwrap();
        assert_eq!(status["ip_network"], false);
        assert_eq!(status["network"], true);
        let live = |s: &serde_json::Value| s["peers"].as_array().unwrap().iter().any(|p| p["via"] == "bluetooth" && p["live"] == true);
        let mut status = status;
        let wait = Instant::now();
        while !live(&status) && wait.elapsed() < Duration::from_secs(5) {
            std::thread::sleep(Duration::from_millis(200));
            status = e.call("status", &json!({})).unwrap();
        }
        assert!(live(&status), "no live Bluetooth peer within 5 s; peers: {}", status["peers"]);
    }
    pump.abort();
    let _ = runtime.block_on(pump);
    a.close();
    b.close();
    assert!(android_bridge(ah).is_none() && android_bridge(bh).is_none());
}

#[test]
fn announcement_location_is_local_optional_and_strictly_qualified() {
    let dir = tempfile::tempdir().unwrap();
    let e = engine(dir.path(), true);
    let before = e.call("status", &json!({})).unwrap();
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as u64;
    let good = json!({"lat": 0.0, "lon": 0.0, "accuracy_m": 5.0, "at_ms": now});
    e.call("set_announce_location", &json!({"fix": good})).unwrap();
    for bad in [json!({}), json!({"fix": {}}), json!({"fix": {"lat": 91.0, "lon": 0.0, "accuracy_m": 5.0, "at_ms": now}}),
        json!({"fix": {"lat": 0.0, "lon": 0.0, "accuracy_m": 51.0, "at_ms": now}}),
        json!({"fix": {"lat": 0.0, "lon": 0.0, "accuracy_m": 5.0, "at_ms": now - 121_000}}),
        json!({"fix": {"lat": 0.0, "lon": 0.0, "accuracy_m": 5.0, "at_ms": now + 60_000}})] {
        assert!(e.call("set_announce_location", &bad).is_err());
    }
    e.call("set_announce_location", &json!({"fix": null})).unwrap();
    e.call("set_policy", &json!({"network": true, "ip_network": false})).unwrap();
    let after = e.call("status", &json!({})).unwrap();
    assert_eq!(before["id"], after["id"]);
    assert_eq!(before["peers"], after["peers"]);
    assert_eq!(after["ip_network"], false);
    assert!(after.get("location").is_none(), "coordinates never enter status");
    e.close();
}
