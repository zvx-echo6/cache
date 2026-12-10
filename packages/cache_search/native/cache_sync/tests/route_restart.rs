//! Two engines with Reticulum on over loopback TCP: the routes one keeps (`<sync dir>/reticulum`) are put back when it starts
//! again on the same folder, and the start says how many (into `take_log`'s buffer). One test only: the buffer is process-wide.
#![cfg(any(target_os = "linux", target_os = "android"))]

mod common;
use cache_sync::take_log;
use common::*;
use serde_json::json;

fn hops(e: &cache_sync::SyncEngine, dest: &str) -> Option<u64> {
    call(e, "test_route_hops", json!({"dest": dest}))["hops"].as_u64()
}

#[test]
fn a_restarted_engine_has_its_routes_back_before_any_announce() {
    let tmp = tempfile::tempdir().unwrap();
    let (da, db) = (tmp.path().join("a"), tmp.path().join("b"));
    let port = free_port();
    let a = engine(&da, "Desk", Some(port), None);
    let b = engine(&db, "Phone", None, Some(port));

    let code = call(&a, "link_code", json!({}))["code"].as_str().unwrap().to_string();
    call(&b, "link", json!({"code": code}));
    wait("B to hold A's address", 20, || saved_peer(&db)["rns"]["dest"].is_string());
    let dest = saved_peer(&db)["rns"]["dest"].as_str().unwrap().to_string();
    wait("B to have a route to A", 30, || hops(&b, &dest).is_some());

    // The app goes to the back: the routes are written now. The folder is inside the sync folder.
    call(&b, "flush_routes", json!({}));
    assert!(db.join("reticulum").is_dir(), "the routes live in <sync dir>/reticulum");
    b.close();

    // The same folder again. The start says how many routes came back, and the route to A is there at once.
    take_log();
    let b = engine(&db, "Phone", None, Some(port));
    let lines = take_log();
    let line = lines.iter().find(|l| l.contains("routes:") && l.contains("restored")).unwrap_or_else(|| panic!("no routes line: {lines:?}"));
    let restored: u32 = line.split("routes: ").nth(1).and_then(|s| s.split_whitespace().next()).and_then(|n| n.parse().ok()).unwrap();
    assert!(restored >= 1, "at least one route was put back: {line}");
    assert!(line.contains(" held (") && line.contains(" expired"), "the line says what is held and what expired: {line}");
    // Read straight after the start: only the restored table can have it (the harness cannot hold A's announce back, so this is the
    // closest it shows to "no fresh announce").
    assert!(hops(&b, &dest).is_some(), "the route to A is in the table right after the start");
    call(&b, "sync_now", json!({}));
    wait("B to reach A over Reticulum", 60, || via(&b, "Desk").as_deref() == Some("reticulum"));
    a.close();
    b.close();
}
