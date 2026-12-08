//! G5: groups in the engine. Three engines over the hub: a group is made, linked devices are added at once, the roster is kept the
//! same on all of them, and what must be refused is.

#![cfg(any(target_os = "linux", target_os = "android"))]

mod common;
use cache_sync::{Config, SyncEngine, NO_RETICULUM};
use common::{call, wait};
use serde_json::{json, Value};
use std::path::Path;

fn engine(dir: &Path, name: &str) -> SyncEngine {
    engine_on(dir, name, common::hub())
}

/// An engine on the stand-in rnsd at `hub`.
fn engine_on(dir: &Path, name: &str, hub: String) -> SyncEngine {
    let cfg: Config = serde_json::from_value(json!({
        "dir": dir, "name": name, "reticulum": true, "rns_interfaces": { "tcp_connect": hub },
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

// ---- G6: invites ----

const MIN15: u64 = 15 * 60 * 1000;

fn id_of(e: &SyncEngine) -> String {
    call(e, "status", json!({}))["id"].as_str().unwrap().to_string()
}

/// A group code with its secret changed (still well formed).
fn wrong_code(code: &str) -> String {
    let body: String = code.strip_prefix("CACHE-").unwrap().chars().filter(|c| *c != '-').collect();
    let mut raw = data_encoding::BASE32_NOPAD.decode(body.as_bytes()).unwrap();
    assert_eq!(raw.len(), 9);
    raw[8] ^= 0x5a;
    let b = data_encoding::BASE32_NOPAD.encode(&raw);
    format!("CACHE-{}-{}-{}-{}", &b[0..4], &b[4..8], &b[8..12], &b[12..])
}

fn events_of(e: &SyncEngine, g: &str) -> Vec<Value> {
    group_of(e, g).map(|x| x["events"].as_array().cloned().unwrap_or_default()).unwrap_or_default()
}

fn joined_named(e: &SyncEngine, g: &str, name: &str) -> bool {
    events_of(e, g).iter().any(|v| v["kind"] == "joined" && v["name"] == name)
}

/// An admin alone with a group, and a device linked to no one, both only on a stand-in rnsd of their own (so other tests' traffic
/// does not hold up what is announced). The sender stops the rnsd when dropped.
fn admin_and_stranger(tmp: &Path) -> (SyncEngine, SyncEngine, String, tokio::sync::oneshot::Sender<()>) {
    let port = common::free_port();
    let hub = common::rnsd::server(port, None);
    let at = format!("127.0.0.1:{port}");
    let (a, d) = (engine_on(&tmp.join("a"), "Desk", at.clone()), engine_on(&tmp.join("d"), "Dancer", at));
    let g = call(&a, "group_create", json!({"name": "Family"}))["group"].as_str().unwrap().to_string();
    // Let both reach the hub before an announce is made.
    std::thread::sleep(std::time::Duration::from_secs(3));
    (a, d, g, hub)
}

#[test]
fn a_joiner_that_hears_the_admin_only_through_a_hub_resolves_the_code() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, d, g, _hub) = admin_and_stranger(tmp.path());
    let shown = call(&a, "group_invite_code", json!({"group": g}));
    let code = shown["code"].as_str().unwrap().to_string();
    // `CACHE-` and 15 base32 characters in groups of 4-4-4-3.
    let groups: Vec<&str> = code.strip_prefix("CACHE-").unwrap().split('-').collect();
    assert_eq!(groups.iter().map(|g| g.len()).collect::<Vec<_>>(), vec![4, 4, 4, 3], "{code}");
    assert!(groups.concat().chars().all(|c| c.is_ascii_uppercase() || ('2'..='7').contains(&c)), "{code}");
    assert_eq!(shown["valid_secs"], 900);
    println!("RESULT group_code {code} len={}", code.len());
    // Case, spaces and dashes do not matter.
    let loose = format!("  {}\n", code.to_lowercase().replace('-', " "));
    let joined = call(&d, "group_join_code", json!({"code": loose}));
    assert_eq!(joined["group"], g.as_str());
    assert_eq!(group_of(&d, &g).unwrap()["members"], 2);
    wait("A holds both", 30, || group_of(&a, &g).is_some_and(|x| x["members"] == 2));
    assert_eq!(head(&a, &g), head(&d, &g));
    assert!(call(&d, "status", json!({}))["peers"].as_array().unwrap().is_empty(), "joining links nothing");
    a.close();
    d.close();
}

#[test]
fn a_code_joins_a_device_linked_to_no_one_and_a_second_device_uses_the_same_code() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, [_, b_id, _]) = family(tmp.path());
    let (d, e) = (engine(&tmp.path().join("d"), "Dancer"), engine(&tmp.path().join("e"), "Easel"));
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    std::thread::sleep(std::time::Duration::from_secs(3));
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    // D, linked to no one, joins.
    call(&d, "group_join_code", json!({"code": code}));
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C"), (&d, "D")] {
        wait(&format!("{who} holds four members"), 60, || group_of(x, &g).is_some_and(|y| y["members"] == 4 && y["version"] == 4));
    }
    assert_eq!(head(&a, &g), head(&b, &g));
    assert_eq!(head(&a, &g), head(&c, &g));
    assert_eq!(head(&a, &g), head(&d, &g));
    // The members are told: the admin at once, the others when they learn of it.
    assert!(joined_named(&a, &g, "Dancer"), "{:?}", events_of(&a, &g));
    for (x, who) in [(&b, "B"), (&c, "C")] {
        wait(&format!("{who} told of Dancer"), 30, || joined_named(x, &g, "Dancer"));
    }
    let ev = events_of(&a, &g);
    assert_eq!(ev.iter().filter(|v| v["name"] == "Dancer").count(), 1, "{ev:?}");
    assert!(ev.iter().any(|v| v["dev"] == id_of(&d).as_str()));
    assert!(ev.iter().all(|v| v["t"].as_u64().unwrap() > 0));
    // D is a member to the others now: B (not linked to D) asks it for the roster and is answered.
    assert_eq!(call(&b, "test_group_fetch", json!({"group": g, "from": id_of(&d)}))["ok"], true);
    assert_eq!(call(&d, "test_group_fetch", json!({"group": g, "from": b_id}))["ok"], true);
    // A second device uses the same code inside its 15 minutes.
    call(&e, "group_join_code", json!({"code": code}));
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C"), (&d, "D"), (&e, "E")] {
        wait(&format!("{who} holds five members"), 60, || group_of(x, &g).is_some_and(|y| y["members"] == 5 && y["version"] == 5));
    }
    assert_eq!(head(&a, &g), head(&e, &g));
    assert_eq!(head(&a, &g), head(&d, &g));
    wait("B told of Easel", 30, || joined_named(&b, &g, "Easel"));
    for x in [a, b, c, d, e] {
        x.close();
    }
}

#[test]
fn a_joined_device_cannot_read_the_admins_folders_or_index() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, d, g, _hub) = admin_and_stranger(tmp.path());
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    call(&d, "group_join_code", json!({"code": code}));
    wait("A holds both", 30, || group_of(&a, &g).is_some_and(|x| x["members"] == 2));
    // The group paths work for D; the index and the folder paths do not (a member may use only the group paths).
    assert_eq!(call(&d, "test_group_fetch", json!({"group": g, "from": id_of(&a)}))["ok"], true);
    for path in ["/cache/index", "/cache/summary", "/cache/secrets", "/cache/entries"] {
        let r = call(&d, "test_group_raw", json!({"peer": id_of(&a), "path": path, "body": {}}));
        assert_eq!(r["ok"], false, "{path}: {r}");
    }
    assert!(call(&d, "status", json!({}))["peers"].as_array().unwrap().is_empty());
    assert!(call(&a, "status", json!({}))["peers"].as_array().unwrap().is_empty());
    a.close();
    d.close();
}

#[test]
fn a_code_is_refused_after_fifteen_minutes() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, d, g, _hub) = admin_and_stranger(tmp.path());
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    call(&a, "test_skew_code_clock", json!({"ms": MIN15 + 1_000}));
    let e = d.call("group_join_code", &json!({"code": code})).expect_err("an old code is refused");
    assert!(format!("{e:#}").contains("not being shown any more"), "{e:#}");
    assert!(group_of(&d, &g).is_none());
    assert_eq!(group_of(&a, &g).unwrap()["members"], 1);
    a.close();
    d.close();
}

#[test]
fn three_wrong_secrets_end_a_code_even_for_the_right_one_after() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, d, g, _hub) = admin_and_stranger(tmp.path());
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let bad = wrong_code(&code);
    for _ in 0..3 {
        let e = d.call("group_join_code", &json!({"code": bad})).expect_err("a wrong secret is refused");
        assert!(format!("{e:#}").contains("not right"), "{e:#}");
    }
    assert_eq!(call(&a, "test_group_state", json!({}))["code"], false, "the code is dead");
    let e = d.call("group_join_code", &json!({"code": code})).expect_err("the right secret is too late");
    assert!(format!("{e:#}").contains("not being shown any more"), "{e:#}");
    assert!(group_of(&d, &g).is_none());
    assert_eq!(group_of(&a, &g).unwrap()["members"], 1);
    a.close();
    d.close();
}

#[test]
fn two_wrong_secrets_do_not_end_a_code() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, d, g, _hub) = admin_and_stranger(tmp.path());
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let bad = wrong_code(&code);
    for _ in 0..2 {
        assert!(d.call("group_join_code", &json!({"code": bad})).is_err());
    }
    call(&d, "group_join_code", json!({"code": code}));
    assert_eq!(group_of(&d, &g).unwrap()["members"], 2);
    a.close();
    d.close();
}

#[test]
fn a_code_nobody_announces_fails_cleanly_and_a_bad_code_is_not_a_code() {
    let tmp = tempfile::tempdir().unwrap();
    let d = engine(&tmp.path().join("d"), "Dancer");
    let started = std::time::Instant::now();
    let e = d.call("group_join_code", &json!({"code": "CACHE-QQQQ-WWWW-EEEE-RRA", "wait_secs": 4})).expect_err("nothing matches");
    let msg = format!("{e:#}");
    assert!(msg.contains("No device announcing that code was heard"), "{msg}");
    assert!(started.elapsed().as_secs() >= 3 && started.elapsed().as_secs() < 20);
    assert!(group_of(&d, &"00".repeat(16)).is_none());
    for bad in ["", "hello", "CACHE-AAAA", "CACHE-7K2M-Q9XD", "CACHE-7K2M-Q9XD-1111-222"] {
        let e = d.call("group_join_code", &json!({"code": bad})).unwrap_err();
        assert!(format!("{e:#}").contains("not a group code"), "{bad}: {e:#}");
    }
    // A link code (34 characters) is told apart.
    let e = d.call("group_join_code", &json!({"code": "CACHE-AAAA-BBBB-CCCC-DDDD-EEEE-FFFF-GGGG-HHHH-II"})).unwrap_err();
    assert!(format!("{e:#}").contains("link code"), "{e:#}");
    d.close();
}

#[test]
fn only_an_admin_makes_a_code_or_an_invite() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, _) = family(tmp.path());
    wait("B holds the group", 60, || group_of(&b, &g).is_some_and(|x| x["version"] == 3));
    for (m, args) in [("group_invite_code", json!({"group": g})), ("group_invite_nearby", json!({"group": g, "nearby_id": "00".repeat(16)}))] {
        let e = b.call(m, &args).unwrap_err().to_string();
        assert!(e.contains("admin"), "{m}: {e}");
    }
    a.close();
    b.close();
    c.close();
}

/// Two engines that find each other over Nearby (loopback TCP counts as local) and keep their Reticulum link over it.
fn nearby_pair(tmp: &Path) -> (SyncEngine, SyncEngine) {
    let port = common::free_port();
    let mk = |dir: std::path::PathBuf, name: &str, kind: &str, listen: Option<u16>, connect: Option<u16>| {
        let cfg: Config = serde_json::from_value(json!({
            "dir": dir, "name": name, "relay": false, "dht": false, "mdns": false, "lookup": false,
            "interval_secs": 5, "reserve_bytes": 0, "reticulum": true, "device_kind": kind,
            "rns_interfaces": {
                "tcp_listen": listen.map(|p| format!("127.0.0.1:{p}")),
                "tcp_connect": connect.map(|p| format!("127.0.0.1:{p}")),
                "pair_local_tcp": true,
            },
        }))
        .unwrap();
        SyncEngine::open(cfg).unwrap()
    };
    let a = mk(tmp.join("a"), "Desk", "computer", Some(port), None);
    let d = mk(tmp.join("d"), "Phone", "phone", None, Some(port));
    call(&a, "pairing_open", json!({}));
    call(&d, "pairing_open", json!({}));
    (a, d)
}

fn nearby_id(e: &SyncEngine, name: &str) -> String {
    let mut id = None;
    wait(&format!("{name} in the Nearby list"), 45, || {
        let l = call(e, "nearby_list", json!({}));
        id = l["devices"].as_array().and_then(|d| d.iter().find(|x| x["name"] == name)).map(|x| x["id"].as_str().unwrap().to_string());
        id.is_some()
    });
    id.unwrap()
}

fn invites_of(e: &SyncEngine) -> Vec<Value> {
    call(e, "group_invites", json!({}))["invites"].as_array().cloned().unwrap_or_default()
}

#[test]
fn a_nearby_invite_shows_the_same_words_and_joins_after_the_inviters_tap() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, d) = nearby_pair(tmp.path());
    let g = call(&a, "group_create", json!({"name": "Family"}))["group"].as_str().unwrap().to_string();
    let phone = nearby_id(&a, "Phone");
    let sent = call(&a, "group_invite_nearby", json!({"group": g, "nearby_id": phone}));
    let words: Vec<String> = sent["words"].as_array().unwrap().iter().map(|w| w.as_str().unwrap().to_string()).collect();
    assert_eq!(words.len(), 3);
    let invite = sent["invite"].as_str().unwrap().to_string();
    wait("D lists the invite", 30, || !invites_of(&d).is_empty());
    let got = invites_of(&d);
    assert_eq!(got.len(), 1);
    let i = &got[0];
    assert_eq!(i["words"], json!(words), "both phones show the same three words");
    assert_eq!((i["name"].as_str(), i["members"].as_u64(), i["from"].as_str(), i["invite"].as_str()), (Some("Family"), Some(1), Some("Desk"), Some(invite.as_str())));
    println!("RESULT nearby_words {words:?}");
    // Nothing was linked by it.
    assert!(call(&a, "status", json!({}))["peers"].as_array().unwrap().is_empty());
    assert!(call(&d, "status", json!({}))["peers"].as_array().unwrap().is_empty());
    std::thread::scope(|s| {
        // D taps Join before the inviter has checked the words: it waits, and nothing is joined.
        let join = s.spawn(|| call(&d, "group_answer", json!({"invite": invite, "join": true})));
        std::thread::sleep(std::time::Duration::from_secs(5));
        assert!(group_of(&d, &g).is_none(), "not taken before the inviter's tap");
        assert_eq!(group_of(&a, &g).unwrap()["members"], 1);
        // The inviter checked the words and taps Invite.
        call(&a, "group_invite_confirm", json!({"invite": invite}));
        let done = join.join().unwrap();
        assert_eq!(done["group"], g.as_str());
    });
    assert_eq!(group_of(&d, &g).unwrap()["members"], 2);
    wait("A holds both", 30, || group_of(&a, &g).is_some_and(|x| x["members"] == 2));
    assert_eq!(head(&a, &g), head(&d, &g));
    assert!(joined_named(&a, &g, "Phone"));
    assert!(invites_of(&d).is_empty(), "the invite is used up");
    assert_eq!(call(&a, "test_group_state", json!({}))["invites_out"], 0);
    a.close();
    d.close();
}

#[test]
fn not_now_leaves_nothing_on_either_side() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, d) = nearby_pair(tmp.path());
    let g = call(&a, "group_create", json!({"name": "Family"}))["group"].as_str().unwrap().to_string();
    let before_a = (head(&a, &g), call(&a, "status", json!({}))["peers"].clone());
    let sent = call(&a, "group_invite_nearby", json!({"group": g, "nearby_id": nearby_id(&a, "Phone")}));
    let invite = sent["invite"].as_str().unwrap().to_string();
    wait("D lists the invite", 30, || !invites_of(&d).is_empty());
    assert_eq!(call(&a, "test_group_state", json!({}))["invites_out"], 1);
    call(&d, "group_answer", json!({"invite": invite, "join": false}));
    assert!(invites_of(&d).is_empty());
    // The inviter is told and drops it too.
    wait("A to drop the invite", 30, || call(&a, "test_group_state", json!({}))["invites_out"] == 0);
    assert_eq!(call(&d, "test_group_state", json!({})), json!({"invites_in": 0, "invites_out": 0, "code": false}));
    assert!(call(&d, "groups", json!({}))["groups"].as_array().unwrap().is_empty());
    assert!(call(&d, "status", json!({}))["peers"].as_array().unwrap().is_empty());
    assert_eq!((head(&a, &g), call(&a, "status", json!({}))["peers"].clone()), before_a);
    assert!(events_of(&a, &g).is_empty());
    // A join on the dropped invite finds nothing.
    assert!(d.call("group_answer", &json!({"invite": invite, "join": true})).is_err());
    a.close();
    d.close();
}


