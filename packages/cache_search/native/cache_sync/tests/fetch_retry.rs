//! A quiet device that has not finished a fetch keeps retrying it on the timer round, and cache.log says why the fetch stopped and
//! when it finished after a retry. Two summary-capable devices over Reticulum (loopback TCP), quiet to each other, timer 5 s, safety
//! 600 s. B's fetch is dropped after its first window (hook `drop-fetch-mid`: while `<dir>/drop-fetch-mid` exists a fetch fails after
//! its first window); when the hook goes B must finish well before the safety round. One test only: the log buffer is process-wide
//! (the devices are told apart by name).
#![cfg(any(target_os = "linux", target_os = "android"))]

mod common;
#[path = "support/group_serving.rs"]
mod scoped;
use cache_sync::{take_log, Config, SyncEngine};
use common::*;
use serde_json::json;
use std::path::Path;
use std::time::{Duration, Instant};

const BIG: usize = 24 * 1024 * 1024;

fn eng(dir: &Path, name: &str, listen: Option<u16>, connect: Option<u16>) -> SyncEngine {
    let cfg = json!({
        "dir": dir, "name": name, "relay": false, "dht": false, "mdns": false, "lookup": false,
        "interval_secs": 5, "safety_secs": 600, "reserve_bytes": 0, "reticulum": true,
        "rns_interfaces": {
            "tcp_listen": listen.map(|p| format!("127.0.0.1:{p}")),
            "tcp_connect": connect.map(|p| format!("127.0.0.1:{p}")),
        },
    });
    SyncEngine::open(serde_json::from_value::<Config>(cfg).unwrap()).unwrap()
}

fn round(e: &SyncEngine) {
    call(e, "test_round", json!({}));
}

fn quiet(e: &SyncEngine, peer: &str) -> bool {
    call(e, "test_quiet", json!({"peer": peer}))["quiet"].as_bool().unwrap()
}

fn put(path: &Path, bytes: &[u8]) {
    let f = std::fs::File::create(path).unwrap();
    std::io::Write::write_all(&mut &f, bytes).unwrap();
    f.set_modified(std::time::SystemTime::now() - Duration::from_secs(60)).unwrap();
}

#[test]
fn a_quiet_device_retries_an_unfinished_fetch_on_the_timer_and_the_log_says_why_it_stopped() {
    let tmp = tempfile::tempdir().unwrap();
    let (da, db) = (tmp.path().join("a"), tmp.path().join("b"));
    let (fa, fb) = (tmp.path().join("folder-a"), tmp.path().join("folder-b"));
    std::fs::create_dir_all(&fa).unwrap();
    std::fs::create_dir_all(&fb).unwrap();
    let port = free_port();
    let a = eng(&da, "Desk", Some(port), None);
    let b = eng(&db, "Phone", None, Some(port));
    let code = call(&a, "link_code", json!({}))["code"].as_str().unwrap().to_string();
    call(&b, "link", json!({"code": code}));
    wait("both sides to hold the address", 20, || saved_peer(&da)["rns"]["dest"].is_string() && saved_peer(&db)["rns"]["dest"].is_string());
    call(&a, "share_add", json!({"id": "fam", "name": "Family", "path": fa}));
    call(&b, "share_add", json!({"id": "fam", "name": "Family", "path": fb}));
    let (b_id, a_id) = (saved_peer(&da)["id"].as_str().unwrap().to_string(), saved_peer(&db)["id"].as_str().unwrap().to_string());
    for _ in 0..40 {
        round(&a);
        round(&b);
        if quiet(&a, &b_id) && quiet(&b, &a_id) {
            break;
        }
        std::thread::sleep(Duration::from_millis(500));
    }
    assert!(quiet(&a, &b_id) && quiet(&b, &a_id), "the devices never became quiet");
    // A new big file on A; B's fetches are dropped after the first window.
    std::fs::write(db.join("drop-fetch-mid"), b"").unwrap();
    take_log();
    let big = random(BIG, 9);
    put(&fa.join("video.bin"), &big);
    call(&a, "sync_now", json!({}));
    let mut lines: Vec<String> = Vec::new();
    wait("B's fetch to stop", 120, || {
        lines.extend(take_log());
        lines.iter().any(|l| l.starts_with("fetch from Desk stopped at "))
    });
    assert!(!fb.join("video.bin").exists());
    // The link is back: from here B has to carry on by itself, on its timer round, not by the 600 s safety round.
    std::fs::remove_file(db.join("drop-fetch-mid")).unwrap();
    let back = Instant::now();
    wait_dbg("B to finish the file", 30, || fb.join("video.bin").exists(), || format!("log: {:?}\ntransfer: {}\nB: {}", take_log(), call(&b, "status", json!({}))["transfer"], brief(&b)));
    eprintln!("TIMING finished {:?} after the interruption ended", back.elapsed());
    assert!(std::fs::read(fb.join("video.bin")).unwrap() == big, "the file is whole and equal");
    std::thread::sleep(Duration::from_secs(1));
    lines.extend(take_log());
    for l in &lines {
        println!("{l}");
    }
    let stopped = lines.iter().find(|l| l.starts_with("fetch from Desk stopped at ")).unwrap();
    assert!(stopped.ends_with("(will retry)") && stopped.contains(" MB: "), "{stopped}");
    assert!(!stopped.contains("video"), "no file name in the line: {stopped}");
    assert!(lines.iter().any(|l| l == "fetch from Desk resumed and finished (24 MB)"), "B says it finished: {lines:?}");
    // With nothing held it is quiet again.
    wait("B to hold A as quiet again", 30, || {
        round(&b);
        quiet(&b, &a_id)
    });
    a.close();
    b.close();
}

#[test]
fn group_only_rounds_use_circle_offers_and_never_merge_on_a_hash() {
    use cache_sync::circles::{Folder, Kind, Selection};
    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let a = scoped::auto_engine(&tmp.path().join("a"), "First publisher", &hub);
    let b = scoped::auto_engine(&tmp.path().join("b"), "Receiver", &hub);
    let c = scoped::auto_engine(&tmp.path().join("c"), "Second publisher", &hub);
    let first = scoped::group(&a, "First group");
    let second = scoped::group(&c, "Second group");
    scoped::join(&a, &b, first, false);
    scoped::join(&c, &b, second, false);
    let first_scope = scoped::scope(&a, first, Kind::Models);
    let second_scope = scoped::scope(&c, second, Kind::Models);
    let (a_root, c_root) = (tmp.path().join("models-a"), tmp.path().join("models-c"));
    let same = random(24 * 1024, 12);
    scoped::put(&a_root.join("same.gguf"), &same);
    scoped::put(&c_root.join("same.gguf"), &same);
    scoped::put(&c_root.join("different-item.gguf"), &same);
    a.register_circle_root(Folder::Models, &a_root).unwrap();
    c.register_circle_root(Folder::Models, &c_root).unwrap();
    for (provider, group, scope) in [(&a, first, first_scope), (&c, second, second_scope)] {
        scoped::enable(provider, scope);
        scoped::enable(&b, scope);
        scoped::negotiate(provider, &b, group);
    }
    let both = || scoped::installed(&b, Kind::Models, Folder::Models, "same.gguf");
    wait_dbg("the two group-only publications", 90, || both().len() == 2
        && scoped::installed(&b, Kind::Models, Folder::Models, "different-item.gguf").len() == 1,
        || format!("receiver: {}", call(&b, "status", json!({}))["log"]));
    assert!(call(&b, "status", json!({}))["peers"].as_array().unwrap().is_empty());
    let copies = both();
    assert!(copies.iter().all(|(_, bytes)| bytes == &same));
    assert_ne!(copies[0].0, copies[1].0);
    let other = scoped::installed(&b, Kind::Models, Folder::Models, "different-item.gguf").remove(0);
    assert!(copies.iter().all(|(id, _)| *id != other.0));

    let changed = random(25 * 1024, 52);
    scoped::put(&c_root.join("same.gguf"), &changed);
    wait("a new version through the second circle", 90, || both().iter().any(|(_, data)| *data == changed));
    let after = both();
    assert_eq!(after.iter().filter(|(_, data)| *data == same).count(), 1);
    assert!(copies.iter().zip(&after).all(|((id, _), (after_id, _))| id == after_id));
    a.circles().set_selection(first_scope.circle, Selection::default()).unwrap();
    wait("the first publisher's copy to become an ordinary local item", 90, || {
        after.iter().any(|(id, data)| *data == same && scoped::item_status(&b, id).is_null())
    });
    assert_eq!(both(), after);
    let winner = after.iter().find(|(_, data)| *data == changed).unwrap();
    assert_eq!(scoped::item_status(&b, &winner.0), "Up to date");
    for engine in [a, b, c] {
        engine.close();
    }
}

#[test]
fn the_same_publication_in_two_circles_has_one_installed_copy() {
    use cache_sync::circles::{Audience, Folder, Kind, Selection};
    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let dir = tmp.path().join("b");
    let publisher_dir = tmp.path().join("a");
    let root = tmp.path().join("models");
    let content = random(30 * 1024, 33);
    scoped::put(&root.join("model.gguf"), &content);
    let config = json!({
        "rns_interfaces":{"tcp_connect":hub,"ingress_control":false}, "group_inventory_roots":{"models":root},
    });
    let a = scoped::configured_engine(&publisher_dir, "Publisher", config.clone());
    let b = scoped::auto_engine(&dir, "Receiver", &hub);
    a.register_circle_root(Folder::Models, &root).unwrap();
    let mut circles = Vec::new();
    for name in ["First circle", "Second circle"] {
        let group = scoped::group(&a, name);
        scoped::join(&a, &b, group, false);
        let request = scoped::scope(&a, group, Kind::Models);
        scoped::enable(&a, request);
        scoped::enable(&b, request);
        scoped::negotiate(&a, &b, group);
        circles.push(request.circle);
    }
    let item = || scoped::installed(&b, Kind::Models, Folder::Models, "model.gguf");
    wait("both circle offers to reconcile", 90, || {
        let path = dir.join(".circle-items/catalogue.json");
        let Some(catalogue) = std::fs::read(path).ok().and_then(|b| serde_json::from_slice::<serde_json::Value>(&b).ok()) else {
            return false;
        };
        let reconciled = catalogue["circles"].as_array().unwrap().iter().filter(|circle| {
            circle["incoming"].as_object().is_some_and(|peers| peers.values().any(|view| {
                view["publications"].as_object().is_some_and(|rows| rows.values().any(|row| row["offer"].is_object()))
            }))
        }).count();
        reconciled == 2 && item().len() == 1
    });
    let id = item()[0].0.clone();
    a.circles().set_selection(circles[0], Selection::default()).unwrap();
    wait("the first route to be withdrawn", 90, || {
        std::fs::read_to_string(dir.join(".circle-items/catalogue.json")).unwrap().contains("\"operation\":\"withdraw\"")
    });
    assert_eq!(scoped::item_status(&b, &id), "Up to date");
    a.close();
    std::thread::sleep(Duration::from_secs(6));
    assert_eq!(scoped::item_status(&b, &id), "Up to date", "ordinary offline time keeps the remaining route");
    let a = scoped::configured_engine(&publisher_dir, "Publisher", config);
    let Audience::Group(group) = circles[1].audience else { unreachable!() };
    scoped::negotiate(&a, &b, group);
    a.circles().set_selection(circles[1], Selection::default()).unwrap();
    wait("the final route to retire", 90, || scoped::item_status(&b, &id).is_null());
    assert_eq!(item(), vec![(id, content)]);
    assert_eq!(std::fs::read_dir(dir.join(".circle-items/items")).unwrap().count(), 1);
    b.close();
    a.close();
}
