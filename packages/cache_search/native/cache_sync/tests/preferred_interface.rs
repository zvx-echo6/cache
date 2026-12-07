//! Links follow the best interface, at the level of two whole engines: two linked devices each have an entry for two stand-in rnsds
//! (not joined); the device that fetches ranks the first the better (a test-only rank: real Wi-Fi cannot be on loopback). With only
//! the worse one on, the link is over it; when the better one is switched on the link moves to it within 30 s; a file is then
//! syncing through it when that rnsd stops, and the link is made again over the other within 30 s and the file arrives whole.
#![cfg(any(target_os = "linux", target_os = "android"))]

mod common;
use cache_sync::{Config, SyncEngine};
use common::*;
use serde_json::json;
use std::path::Path;
use std::time::{Duration, Instant};

const ID1: &str = "a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1";
const ID2: &str = "b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2";
const NAME1: &str = "cache-test-one";
const PASS1: &str = "pass-one-test-value-7f3a";
const NAME2: &str = "cache-test-two";
const PASS2: &str = "pass-two-test-value-9c1d";
const BOUND: Duration = Duration::from_secs(30);

fn engine_entries(dir: &Path, name: &str) -> SyncEngine {
    let cfg: Config = serde_json::from_value(json!({
        "dir": dir, "name": name,
        "interval_secs": 5, "reserve_bytes": 0, "reticulum": "entries",
    }))
    .unwrap();
    SyncEngine::open(cfg).unwrap()
}

fn sha256(p: &Path) -> String {
    let o = std::process::Command::new("sha256sum").arg(p).output().unwrap();
    String::from_utf8(o.stdout).unwrap().split_whitespace().next().unwrap().to_string()
}

#[test]
fn a_link_moves_to_the_better_entry_and_a_file_carries_on_over_the_other_when_it_stops() {
    let tmp = tempfile::tempdir().unwrap();
    let (da, db) = (tmp.path().join("a"), tmp.path().join("b"));
    let (fa, fb) = (tmp.path().join("folder-a"), tmp.path().join("folder-b"));
    std::fs::create_dir_all(&fa).unwrap();
    let (p1, p2) = (free_port(), free_port());
    let s1 = rnsd::server(p1, Some((NAME1, PASS1)));
    let s2 = rnsd::server(p2, Some((NAME2, PASS2)));
    let rec = |id: &str, port: u16, name: &str, pass: &str, on: bool| {
        json!({"id": id, "host": "127.0.0.1", "port": port, "private": true, "network_name": name, "passphrase": pass, "on": on,
               "cap_bytes": 50 * 1024 * 1024, "t": 1_790_000_000_000u64, "dev": "dev-x"})
    };
    // The better entry (ID1) starts switched off on both devices.
    let records = json!([rec(ID1, p1, NAME1, PASS1, false), rec(ID2, p2, NAME2, PASS2, true)]).to_string();
    for d in [&da, &db] {
        std::fs::create_dir_all(d).unwrap();
        std::fs::write(d.join("entry_points.json"), &records).unwrap();
    }
    let a = engine_entries(&da, "Desk");
    let b = engine_entries(&db, "Phone");
    call(&b, "test_set_rank", json!({"entry": ID1, "rank": 3}));
    let connected = |e: &SyncEngine, id: &str| {
        call(e, "entry_points", json!({}))["entries"].as_array().unwrap().iter().any(|v| v["id"] == id && v["status"] == "connected")
    };
    wait("both engines connected to the worse entry", 60, || connected(&a, ID2) && connected(&b, ID2));
    let code = call(&a, "link_code", json!({}))["code"].as_str().unwrap().to_string();
    assert_eq!(call(&b, "link", json!({"code": code}))["name"], "Desk");

    let big = random(12 * 1024 * 1024, 91);
    std::fs::write(fa.join("big.bin"), &big).unwrap();
    drop(big);
    let want = sha256(&fa.join("big.bin"));
    let id = call(&a, "share_add", json!({"path": fa, "name": "Family"}))["id"].as_str().unwrap().to_string();
    call(&b, "sync_now", json!({}));
    wait("the offer on B", 90, || call(&b, "status", json!({}))["offers"].as_array().map(|o| !o.is_empty()).unwrap_or(false));
    wait("B's link to Desk is over the worse entry", 60, || {
        call(&b, "sync_now", json!({}));
        via(&b, "Desk") == Some(format!("entry:{ID2}"))
    });

    // Failback: the better entry comes (switched on at both devices); the link moves to it within 30 s.
    let t = Instant::now();
    for e in [&a, &b] {
        call(e, "entry_point_on", json!({"id": ID1, "on": true}));
    }
    let end = Instant::now() + BOUND;
    while via(&b, "Desk") != Some(format!("entry:{ID1}")) {
        call(&b, "sync_now", json!({}));
        assert!(Instant::now() < end, "the link did not move to the better entry within 30 s (via {:?})", via(&b, "Desk"));
        std::thread::sleep(Duration::from_millis(250));
    }
    println!("ENGINE FAILBACK the link moved to the better entry {:.1} s after it was switched on", t.elapsed().as_secs_f64());

    // A file through it; the better rnsd stops mid-transfer.
    call(&b, "share_join", json!({"id": id, "path": fb}));
    call(&b, "sync_now", json!({}));
    let done_of = |e: &SyncEngine| call(e, "status", json!({}))["transfer"]["done"].as_u64().unwrap_or(0);
    let mut s1 = Some(s1);
    let mut stopped: Option<(Instant, u64)> = None;
    let mut relinked: Option<Duration> = None;
    let mut resumed: Option<Duration> = None;
    let end = Instant::now() + Duration::from_secs(300);
    loop {
        assert!(Instant::now() < end, "the file did not arrive whole in 300 s (via {:?})", via(&b, "Desk"));
        if let Some((t, at)) = stopped {
            if relinked.is_none() && via(&b, "Desk") == Some(format!("entry:{ID2}")) {
                relinked = Some(t.elapsed());
            }
            if resumed.is_none() && done_of(&b) > at {
                resumed = Some(t.elapsed());
            }
            assert!(t.elapsed() < Duration::from_secs(150), "the file did not arrive whole within 150 s of the stop");
        } else if done_of(&b) >= 4 * 1024 * 1024 {
            assert!(!fb.join("big.bin").exists(), "the file was already whole before the stop");
            stopped = Some((Instant::now(), done_of(&b)));
            s1.take().unwrap().send(()).ok();
        }
        if fb.join("big.bin").exists() && call(&b, "status", json!({}))["transfer"].is_null() {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    let (t, _) = stopped.expect("the stop happened mid-transfer");
    let whole = t.elapsed();
    println!(
        "ENGINE FAILOVER re-linked over the other entry {:?} s after the stop; the transfer made progress again {:?} s after it; whole {:.1} s after it",
        relinked.map(|d| d.as_secs_f64()),
        resumed.map(|d| d.as_secs_f64()),
        whole.as_secs_f64()
    );
    assert_eq!(sha256(&fb.join("big.bin")), want, "the file is byte for byte the original");
    assert!(relinked.is_some_and(|d| d < BOUND), "re-linked over the other entry within 30 s");
    assert!(resumed.is_some_and(|d| d < BOUND), "the transfer made progress again within 30 s");
    assert_eq!(via(&b, "Desk"), Some(format!("entry:{ID2}")));
    drop(s2);
    a.close();
    b.close();
}
