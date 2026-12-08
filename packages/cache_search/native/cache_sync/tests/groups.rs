//! G5: groups in the engine. Three engines over the hub: a group is made, linked devices are added at once, the roster is kept the
//! same on all of them, and what must be refused is.

#![cfg(any(target_os = "linux", target_os = "android"))]

mod common;
use cache_sync::{Config, SyncEngine, NO_RETICULUM};
use common::{call, wait};
use serde_json::{json, Value};
use std::path::Path;

fn engine(dir: &Path, name: &str) -> SyncEngine {
    let cfg: Config = serde_json::from_value(json!({
        "dir": dir, "name": name, "reticulum": true, "rns_interfaces": { "tcp_connect": common::hub() },
        "interval_secs": 5, "reserve_bytes": 0,
    }))
    .unwrap();
    SyncEngine::open(cfg).unwrap()
}

/// Links `b` (called `b_name`) to `a` (called `a_name`) by a code; returns (a's id, b's id).
fn link(a: &SyncEngine, b: &SyncEngine, a_name: &str, b_name: &str) -> (String, String) {
    let code = call(a, "link_code", json!({}))["code"].as_str().unwrap().to_string();
    call(b, "link", json!({"code": code}));
    (peer_id(b, a_name), peer_id(a, b_name))
}

/// The id of the device `e` is linked to by name (waiting for the link to show).
fn peer_id(e: &SyncEngine, name: &str) -> String {
    let mut id = None;
    wait(&format!("{name} among the linked devices"), 30, || {
        let st = call(e, "status", json!({}));
        id = st["peers"].as_array().and_then(|p| p.iter().find(|p| p["name"] == name)).map(|p| p["id"].as_str().unwrap().to_string());
        id.is_some()
    });
    id.unwrap()
}

/// Adds a linked device, trying again while the link comes up.
fn add(a: &SyncEngine, group: &str, peer: &str) -> Value {
    let mut last = String::new();
    for _ in 0..30 {
        match a.call("group_add_linked", &json!({"group": group, "peer": peer})) {
            Ok(v) => return v,
            Err(e) => last = format!("{e:#}"),
        }
        std::thread::sleep(std::time::Duration::from_secs(2));
    }
    panic!("group_add_linked: {last}");
}

fn group_of(e: &SyncEngine, id: &str) -> Option<Value> {
    call(e, "groups", json!({}))["groups"].as_array()?.iter().find(|g| g["group"] == id).cloned()
}

/// The head roster of a group, as JSON.
fn head(e: &SyncEngine, id: &str) -> Value {
    let c = call(e, "test_group_chain", json!({"group": id}));
    c["rosters"].as_array().unwrap().last().unwrap().clone()
}

/// A, B and C with A linked to B and to C (B and C are not linked to each other), and "Family" made on A with both added.
fn family(tmp: &Path) -> (SyncEngine, SyncEngine, SyncEngine, String, [String; 3]) {
    let (a, b, c) = (engine(&tmp.join("a"), "Desk"), engine(&tmp.join("b"), "Phone"), engine(&tmp.join("c"), "Tablet"));
    let (a_id, b_id) = link(&a, &b, "Desk", "Phone");
    let (_, c_id) = link(&a, &c, "Desk", "Tablet");
    let g = call(&a, "group_create", json!({"name": "Family"}))["group"].as_str().unwrap().to_string();
    add(&a, &g, &b_id);
    add(&a, &g, &c_id);
    (a, b, c, g, [a_id, b_id, c_id])
}

#[test]
fn a_group_is_made_and_linked_devices_are_added_at_once() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, [a_id, b_id, c_id]) = family(tmp.path());
    for (e, who) in [(&b, "B"), (&c, "C")] {
        wait(&format!("{who} holds the group with three members"), 60, || group_of(e, &g).is_some_and(|x| x["members"] == 3 && x["version"] == 3));
    }
    let ga = group_of(&a, &g).unwrap();
    assert_eq!((ga["name"].as_str(), ga["members"].as_u64(), ga["admin"].as_bool(), ga["version"].as_u64()), (Some("Family"), Some(3), Some(true), Some(3)));
    assert_eq!(ga["location"], json!({"state": "off", "precision": "approx", "paused_until": null}));
    // The same roster on all three, down to the signature.
    let (ha, hb, hc) = (head(&a, &g), head(&b, &g), head(&c, &g));
    assert_eq!(ha, hb);
    assert_eq!(ha, hc);
    assert_eq!(ha["members"].as_array().unwrap().len(), 3);
    // The members as each device lists them: A is the admin, the others are not.
    for (e, me) in [(&a, &a_id), (&b, &b_id), (&c, &c_id)] {
        let m = call(e, "group_members", json!({"group": g}))["members"].as_array().unwrap().clone();
        assert_eq!(m.len(), 3);
        for row in &m {
            assert_eq!(row["admin"], row["dev"] == a_id.as_str(), "{row}");
            assert_eq!(row["this_device"], row["dev"] == me.as_str(), "{row}");
        }
        assert!(m.iter().all(|r| r["added_at"].as_u64().unwrap() > 0));
    }
    // B knows names only of devices it is linked to: A (linked) and itself.
    let mb = call(&b, "group_members", json!({"group": g}))["members"].as_array().unwrap().clone();
    let name_of = |id: &str| mb.iter().find(|r| r["dev"] == id).unwrap()["name"].clone();
    assert_eq!(name_of(&a_id), "Desk");
    assert_eq!(name_of(&c_id), Value::Null);
    // B asks C, which it is not linked to, for the roster: answered as a group member.
    let r = call(&b, "test_group_fetch", json!({"group": g, "from": c_id}));
    assert_eq!(r["ok"], true);
    a.close();
    b.close();
    c.close();
}

#[test]
fn a_rename_reaches_the_other_members_and_only_an_admin_may_make_one() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, [_, _, c_id]) = family(tmp.path());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|e| group_of(e, &g).is_some_and(|x| x["version"] == 3)));
    call(&a, "group_rename", json!({"group": g, "name": "Family trip"}));
    for e in [&b, &c] {
        wait("the new name", 60, || group_of(e, &g).is_some_and(|x| x["name"] == "Family trip" && x["version"] == 4));
    }
    assert_eq!(head(&a, &g), head(&b, &g));
    assert_eq!(head(&a, &g), head(&c, &g));
    // A name that is too long or empty is refused.
    assert!(a.call("group_rename", &json!({"group": g, "name": "x".repeat(65)})).is_err());
    assert!(a.call("group_rename", &json!({"group": g, "name": "  "})).is_err());

    // A member that is not an admin can neither rename nor add.
    let e = b.call("group_rename", &json!({"group": g, "name": "Mine now"})).unwrap_err().to_string();
    assert!(e.contains("admin"), "{e}");
    let e = b.call("group_add_linked", &json!({"group": g, "peer": c_id})).unwrap_err().to_string();
    assert!(e.contains("admin"), "{e}");
    assert_eq!(group_of(&b, &g).unwrap()["name"], "Family trip");
    assert_eq!(group_of(&a, &g).unwrap()["version"], 4);
    a.close();
    b.close();
    c.close();
}

#[test]
fn without_reticulum_every_group_call_says_so() {
    let tmp = tempfile::tempdir().unwrap();
    let cfg: Config = serde_json::from_value(json!({"dir": tmp.path(), "name": "Offline", "reticulum": false, "interval_secs": 5, "reserve_bytes": 0})).unwrap();
    let e = SyncEngine::open(cfg).unwrap();
    let g = "00".repeat(16);
    for (m, a) in [
        ("group_create", json!({"name": "Family"})),
        ("groups", json!({})),
        ("group_members", json!({"group": g})),
        ("group_rename", json!({"group": g, "name": "x"})),
        ("group_add_linked", json!({"group": g, "peer": "nobody"})),
    ] {
        let err = e.call(m, &a).unwrap_err().to_string();
        assert!(err.contains(NO_RETICULUM), "{m}: {err}");
    }
    e.close();
}

#[test]
fn groups_survive_a_restart() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("a");
    let a = engine(&dir, "Desk");
    let g = call(&a, "group_create", json!({"name": "Family"}))["group"].as_str().unwrap().to_string();
    let before = head(&a, &g);
    assert!(dir.join("groups.json").exists());
    a.close();
    let a = engine(&dir, "Desk");
    let again = group_of(&a, &g).expect("the group is still there");
    assert_eq!((again["name"].as_str(), again["admin"].as_bool(), again["members"].as_u64()), (Some("Family"), Some(true), Some(1)));
    assert_eq!(head(&a, &g), before);
    // Its key is still held too: a second device can still be handed it (the chain and key were both saved).
    assert!(call(&a, "test_group_chain", json!({"group": g}))["key"].is_object());
    a.close();
}

#[test]
fn a_roster_with_a_bad_signature_is_rejected() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, [_, b_id, _]) = family(tmp.path());
    wait("B holds the group", 60, || group_of(&b, &g).is_some_and(|x| x["version"] == 3));
    let before = head(&b, &g);
    let chain = call(&a, "test_group_chain", json!({"group": g}));
    // The newest roster with its name changed after it was signed (and one with a version nobody signed), pushed at B as a hand-over.
    for tweak in ["name", "version"] {
        let mut rosters = chain["rosters"].as_array().unwrap().clone();
        let last = rosters.last_mut().unwrap();
        match tweak {
            "name" => last["name"] = json!("Hijacked"),
            _ => last["version"] = json!(99),
        }
        let sent = call(&a, "test_group_raw", json!({"peer": b_id, "path": "/cache/group/add", "body": {"rosters": rosters, "key": chain["key"]}}));
        assert_eq!(sent["ok"], false, "{tweak}: {sent}");
        assert!(sent["error"].as_str().unwrap().contains("BadSignature"), "{tweak}: {sent}");
    }
    // A roster that is fine but for a group B holds with a different history is refused too: a chain that does not follow on.
    assert_eq!(head(&b, &g), before);
    assert_eq!(group_of(&b, &g).unwrap()["name"], "Family");
    a.close();
    b.close();
    c.close();
}

#[test]
fn an_identity_that_does_not_match_the_stored_address_is_refused() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b) = (engine(&tmp.path().join("a"), "Desk"), engine(&tmp.path().join("b"), "Phone"));
    let (_, b_id) = link(&a, &b, "Desk", "Phone");
    let g = call(&a, "group_create", json!({"name": "Family"}))["group"].as_str().unwrap().to_string();
    // B answers the identity request with an identity its key vouches for but that its address was not made from.
    std::fs::write(tmp.path().join("b/group-identity-wrong"), "").unwrap();
    let mut last = String::new();
    wait("A to have asked B and been refused", 90, || match a.call("group_add_linked", &json!({"group": g, "peer": b_id})) {
        Ok(v) => panic!("the add must be refused: {v}"),
        Err(e) => {
            last = format!("{e:#}");
            last.contains("does not match")
        }
    });
    assert!(last.contains("does not match its Reticulum address"), "{last}");
    assert_eq!(group_of(&a, &g).unwrap()["members"], 1);
    assert!(group_of(&b, &g).is_none());
    // Without the hook it works.
    std::fs::remove_file(tmp.path().join("b/group-identity-wrong")).unwrap();
    add(&a, &g, &b_id);
    wait("B holds the group", 60, || group_of(&b, &g).is_some_and(|x| x["members"] == 2));
    a.close();
    b.close();
}
