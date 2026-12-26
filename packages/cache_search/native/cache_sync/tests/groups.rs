//! G5: groups in the engine. Three engines over the hub: a group is made, linked devices are added at once, the roster is kept the
//! same on all of them, and what must be refused is.

#![cfg(any(target_os = "linux", target_os = "android"))]

mod common;
use cache_sync::{Config, SyncEngine, NO_RETICULUM};
use common::{call, wait, wait_dbg};
use serde_json::{json, Value};
use std::path::Path;

/// Most tests change groups with the test hooks that do it at once, with no other member's approval: their engines adopt rosters without
/// the approval proofs (`group-approvals-lax`, a test build only). The tests of the approvals turn it off with [`strict`].
fn lax(dir: &Path) {
    std::fs::create_dir_all(dir).unwrap();
    std::fs::write(dir.join("group-approvals-lax"), "").unwrap();
}

fn engine(dir: &Path, name: &str) -> SyncEngine {
    engine_on(dir, name, common::hub())
}

/// An engine on the stand-in rnsd at `hub`.
fn engine_on(dir: &Path, name: &str, hub: String) -> SyncEngine {
    engine_with_exchange(dir, name, hub, false)
}

fn engine_with_exchange(dir: &Path, name: &str, hub: String, group_exchange: bool) -> SyncEngine {
    lax(dir);
    let cfg: Config = serde_json::from_value(json!({
        "dir": dir, "name": name, "reticulum": true, "rns_interfaces": { "tcp_connect": hub, "ingress_control": false },
        "interval_secs": 5, "reserve_bytes": 0, "group_exchange": group_exchange,
    }))
    .unwrap();
    SyncEngine::open(cfg).unwrap()
}

#[path = "support/groups_sync.rs"]
mod groups_sync;

#[test]
fn conditional_resume_preserves_a_stop_written_after_listing() {
    let tmp = tempfile::tempdir().unwrap();
    let a = engine(tmp.path(), "Phone");
    let g = call(&a, "group_create", json!({"name": "Family"}))["group"].clone();
    let pause = json!({"group": g, "on": true, "paused_until": u64::MAX});
    let resume = json!({"group": g, "on": true, "paused_until": null, "only_if_paused": true});
    assert_eq!(call(&a, "group_set_location", pause.clone())["location"]["state"], "paused");
    assert_eq!(call(&a, "group_set_location", resume.clone())["location"]["state"], "sharing");
    call(&a, "group_set_location", pause);
    assert_eq!(call(&a, "groups", json!({}))["groups"][0]["location"]["state"], "paused");
    call(&a, "group_set_location", json!({"group": g, "on": false, "paused_until": null}));
    assert_eq!(call(&a, "group_set_location", resume)["location"]["state"], "off");
    assert_eq!(call(&a, "groups", json!({}))["groups"][0]["location"]["state"], "off");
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
        match a.call("test_group_add_linked_now", &json!({"group": group, "peer": peer})) {
            Ok(v) => return v,
            Err(e) => last = format!("{e:#}"),
        }
        std::thread::sleep(std::time::Duration::from_secs(2));
    }
    panic!("test_group_add_linked_now: {last}");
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
    family_on(tmp, common::hub())
}

/// [`family`] on the stand-in rnsd at `hub`.
fn family_on(tmp: &Path, hub: String) -> (SyncEngine, SyncEngine, SyncEngine, String, [String; 3]) {
    let (a, b, c) = (engine_on(&tmp.join("a"), "Desk", hub.clone()), engine_on(&tmp.join("b"), "Phone", hub.clone()), engine_on(&tmp.join("c"), "Tablet", hub));
    let (a_id, b_id) = link(&a, &b, "Desk", "Phone");
    let (_, c_id) = link(&a, &c, "Desk", "Tablet");
    let g = call(&a, "group_create", json!({"name": "Family"}))["group"].as_str().unwrap().to_string();
    add(&a, &g, &b_id);
    add(&a, &g, &c_id);
    (a, b, c, g, [a_id, b_id, c_id])
}

/// Like [`add`], but the device is added as a plain member (not an admin), as groups were before every member was equal.
fn add_plain(a: &SyncEngine, group: &str, peer: &str) -> Value {
    let mut last = String::new();
    for _ in 0..30 {
        match a.call("test_group_add_plain", &json!({"group": group, "peer": peer})) {
            Ok(v) => return v,
            Err(e) => last = format!("{e:#}"),
        }
        std::thread::sleep(std::time::Duration::from_secs(2));
    }
    panic!("test_group_add_plain: {last}");
}

/// [`family`] as an older group had it: A the only admin, B and C plain members.
fn legacy_family(tmp: &Path) -> (SyncEngine, SyncEngine, SyncEngine, String, [String; 3]) {
    legacy_family_on(tmp, common::hub())
}

fn legacy_family_on(tmp: &Path, hub: String) -> (SyncEngine, SyncEngine, SyncEngine, String, [String; 3]) {
    let (a, b, c) = (engine_on(&tmp.join("a"), "Desk", hub.clone()), engine_on(&tmp.join("b"), "Phone", hub.clone()), engine_on(&tmp.join("c"), "Tablet", hub));
    let (a_id, b_id) = link(&a, &b, "Desk", "Phone");
    let (_, c_id) = link(&a, &c, "Desk", "Tablet");
    let g = call(&a, "group_create", json!({"name": "Family"}))["group"].as_str().unwrap().to_string();
    add_plain(&a, &g, &b_id);
    add_plain(&a, &g, &c_id);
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
    assert_eq!(ga["location"], json!({"state": "off", "precision": "approx", "paused_until": null, "background": false}));
    // The same roster on all three, down to the signature.
    let (ha, hb, hc) = (head(&a, &g), head(&b, &g), head(&c, &g));
    assert_eq!(ha, hb);
    assert_eq!(ha, hc);
    assert_eq!(ha["members"].as_array().unwrap().len(), 3);
    // The members as each device lists them: every member is equal (an admin underneath).
    for (e, me) in [(&a, &a_id), (&b, &b_id), (&c, &c_id)] {
        let m = call(e, "group_members", json!({"group": g}))["members"].as_array().unwrap().clone();
        assert_eq!(m.len(), 3);
        for row in &m {
            assert_eq!(row["admin"], true, "{row}");
            assert_eq!(row["this_device"], row["dev"] == me.as_str(), "{row}");
        }
        assert!(m.iter().all(|r| r["added_at"].as_u64().unwrap() > 0));
    }
    // B names A (linked) by its link, and C (not linked to B) by the name C joined with, kept with the group.
    let name_at_b = |id: &str| call(&b, "group_members", json!({"group": g}))["members"].as_array().unwrap().iter().find(|r| r["dev"] == id).unwrap()["name"].clone();
    assert_eq!(name_at_b(&a_id), "Desk");
    wait("B names C", 30, || name_at_b(&c_id) == "Tablet");
    // B asks C, which it is not linked to, for the roster: answered as a group member.
    let r = call(&b, "test_group_fetch", json!({"group": g, "from": c_id}));
    assert_eq!(r["ok"], true);
    a.close();
    b.close();
    c.close();
}

#[test]
fn a_rename_reaches_the_other_members_and_any_member_may_make_one() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, [_, b_id, c_id]) = family(tmp.path());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|e| group_of(e, &g).is_some_and(|x| x["version"] == 3)));
    call(&a, "test_group_rename_now", json!({"group": g, "name": "Family trip"}));
    for e in [&b, &c] {
        wait("the new name", 60, || group_of(e, &g).is_some_and(|x| x["name"] == "Family trip" && x["version"] == 4));
    }
    assert_eq!(head(&a, &g), head(&b, &g));
    assert_eq!(head(&a, &g), head(&c, &g));
    // A name that is too long or empty is refused.
    assert!(a.call("test_group_rename_now", &json!({"group": g, "name": "x".repeat(65)})).is_err());
    assert!(a.call("test_group_rename_now", &json!({"group": g, "name": "  "})).is_err());

    // Every member is equal: B (not the creator) renames the group, and adding a device that is a member already changes nothing.
    call(&b, "test_group_rename_now", json!({"group": g, "name": "Family trip 2"}));
    for e in [&a, &c] {
        wait("B's new name", 60, || group_of(e, &g).is_some_and(|x| x["name"] == "Family trip 2" && x["version"] == 5));
    }
    assert_eq!(head(&a, &g), head(&b, &g));
    // The log: B's rename is a line on every member's phone, with who did it (and this device's own is marked).
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C")] {
        wait(&format!("{who} logged the rename"), 60, || kinds_of(x, &g).iter().any(|k| k == "renamed"));
        let line = log_of(x, &g).into_iter().rfind(|l| l["kind"] == "renamed").unwrap();
        assert_eq!((line["data"]["name"].as_str(), line["data"]["by"].as_str(), line["data"]["self"].as_bool()), (Some("Family trip 2"), Some(b_id.as_str()), Some(who == "B")), "{who}: {line}");
    }
    let done = call(&b, "group_add_linked", json!({"group": g, "peer": c_id}));
    assert_eq!(done["version"], 5, "C is a member already");
    a.close();
    b.close();
    c.close();
}

#[test]
fn without_reticulum_group_actions_are_unavailable_but_membership_is_readable() {
    let tmp = tempfile::tempdir().unwrap();
    let cfg: Config = serde_json::from_value(json!({"dir": tmp.path(), "name": "Offline", "reticulum": false, "interval_secs": 5, "reserve_bytes": 0})).unwrap();
    let e = SyncEngine::open(cfg).unwrap();
    let g = "00".repeat(16);
    for (m, a) in [
        ("group_create", json!({"name": "Family"})),
        ("group_members", json!({"group": g})),
        ("test_group_rename_now", json!({"group": g, "name": "x"})),
        ("group_add_linked", json!({"group": g, "peer": "nobody"})),
    ] {
        let err = e.call(m, &a).unwrap_err().to_string();
        assert!(err.contains(NO_RETICULUM), "{m}: {err}");
    }
    assert_eq!(call(&e, "groups", json!({}))["groups"], json!([]));
    e.close();
}

#[test]
fn unread_groups_are_not_a_verified_empty_list() {
    let tmp = tempfile::tempdir().unwrap();
    let roster = tmp.path().join("groups.json");
    std::fs::write(&roster, b"{").unwrap();
    for _ in 0..2 {
        let cfg = serde_json::from_value(json!({
            "dir": tmp.path(), "network": false, "reticulum": false, "groups_off": true,
        })).unwrap();
        let e = SyncEngine::open(cfg).unwrap();
        let error = e.call("groups", &json!({})).unwrap_err();
        assert!(error.to_string().contains("The saved groups could not be read"));
        assert!(!roster.exists());
        assert_eq!(std::fs::read(roster.with_extension("json.damaged")).unwrap(), b"{");
        e.close();
    }
}

#[test]
fn a_layout_hold_keeps_the_roster_visible_without_reticulum_or_saving_off() {
    let tmp = tempfile::tempdir().unwrap();
    let e = engine(tmp.path(), "Phone");
    let group = call(&e, "group_create", json!({"name": "Family"}))["group"].clone();
    call(&e, "group_set_location", json!({"group": group, "on": true}));
    e.close();
    let roster = tmp.path().join("groups.json");
    let saved = std::fs::read(&roster).unwrap();
    let cfg = serde_json::from_value(json!({
        "dir": tmp.path(), "network": false, "reticulum": false, "groups_hold": true,
    })).unwrap();
    let e = SyncEngine::open(cfg).unwrap();
    let row = || call(&e, "groups", json!({}))["groups"][0].clone();
    assert_eq!(row()["group"], group);
    assert_eq!(row()["location"]["state"], "off");
    assert_eq!(call(&e, "status", json!({}))["groups_off"], true);
    call(&e, "groups_set_hold", json!({"hold": false}));
    assert_eq!(row()["location"]["state"], "sharing");
    assert_eq!(call(&e, "status", json!({}))["groups_off"], false);
    assert_eq!(std::fs::read(&roster).unwrap(), saved);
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
    wait("A to have asked B and been refused", 90, || match a.call("test_group_add_linked_now", &json!({"group": g, "peer": b_id})) {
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

const DAY: u64 = 24 * 60 * 60 * 1000;

/// A device uses an invite code. The device that made the code (`host`) asks the group's members; `host` says yes and the device is in:
/// gives what a plain join once did (`group`).
fn join_by(d: &SyncEngine, host: &SyncEngine, code: &str) -> Value {
    let r = call(d, "group_join_code", json!({"code": code}));
    assert_eq!(r["pending"], true, "a code asks the members first: {r}");
    let req = r["request"].as_str().unwrap().to_string();
    wait("the host holds the request", 30, || call(host, "group_join_requests", json!({}))["requests"].as_array().unwrap().iter().any(|x| x["request"] == req.as_str() && x["state"] == "pending"));
    call(host, "group_join_answer", json!({"request": req, "approve": true}));
    let mut out = json!(null);
    wait("the joiner is in", 60, || {
        let s = call(d, "group_join_status", json!({"request": req}));
        if s["state"] == "joined" {
            out = json!({"ok": true, "group": s["group"]});
            true
        } else {
            false
        }
    });
    out
}

fn id_of(e: &SyncEngine) -> String {
    call(e, "status", json!({}))["id"].as_str().unwrap().to_string()
}

/// A group code with its secret changed (still well formed).
fn wrong_code(code: &str) -> String {
    let body: String = code.strip_prefix("CACHE-").unwrap().chars().filter(|c| *c != '-').collect();
    let mut raw = data_encoding::BASE32_NOPAD.decode(&body.as_bytes()[..16]).unwrap();
    assert_eq!(raw.len(), 10);
    raw[9] ^= 0x5a;
    let b = data_encoding::BASE32_NOPAD.encode(&raw);
    // The tag (a fifth group, from a Cache that adds it) as it was.
    let tag = if body.len() > 16 { format!("-{}", &body[16..]) } else { String::new() };
    format!("CACHE-{}-{}-{}-{}{tag}", &b[0..4], &b[4..8], &b[8..12], &b[12..])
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
    // `CACHE-` and 20 base32 characters in groups of 4-4-4-4-4 (the fifth: the tag of the group and its roster).
    let groups: Vec<&str> = code.strip_prefix("CACHE-").unwrap().split('-').collect();
    assert_eq!(groups.iter().map(|g| g.len()).collect::<Vec<_>>(), vec![4, 4, 4, 4, 4], "{code}");
    assert!(groups.concat().chars().all(|c| c.is_ascii_uppercase() || ('2'..='7').contains(&c)), "{code}");
    assert_eq!(shown["valid_secs"], 24 * 60 * 60);
    // Case, spaces and dashes do not matter.
    let loose = format!("  {}\n", code.to_lowercase().replace('-', " "));
    call(&a, "test_skew_code_clock", json!({"ms": DAY - 60_000}));
    let joined = join_by(&d, &a, &loose);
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
    join_by(&d, &a, &code);
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C"), (&d, "D")] {
        wait(&format!("{who} holds four members"), 60, || group_of(x, &g).is_some_and(|y| y["members"] == 4 && y["version"] == 4));
    }
    assert_eq!(head(&a, &g), head(&b, &g));
    assert_eq!(head(&a, &g), head(&c, &g));
    assert_eq!(head(&a, &g), head(&d, &g));
    assert!(head(&a, &g)["members"].as_array().unwrap().iter().all(|m| m["admin"] == true), "a device that joins is an admin: every member is equal");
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
    // A second device uses the same code inside its lifetime.
    join_by(&e, &a, &code);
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
    join_by(&d, &a, &code);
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
fn a_code_is_refused_at_the_day_boundary() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, d, g, _hub) = admin_and_stranger(tmp.path());
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    call(&a, "test_skew_code_clock", json!({"ms": DAY}));
    let e = d.call("group_join_code", &json!({"code": code})).expect_err("an old code is refused");
    assert!(format!("{e:#}").contains("not being shown any more"), "{e:#}");
    assert!(group_of(&d, &g).is_none());
    assert_eq!(group_of(&a, &g).unwrap()["members"], 1);
    a.close();
    d.close();
}

#[test]
fn three_wrong_secrets_shut_that_device_out_even_for_the_right_one_after() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, d, g, _hub) = admin_and_stranger(tmp.path());
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let bad = wrong_code(&code);
    for _ in 0..3 {
        let e = d.call("group_join_code", &json!({"code": bad})).expect_err("a wrong secret is refused");
        assert!(format!("{e:#}").contains("not being shown any more"), "{e:#}");
    }
    assert_eq!(call(&a, "test_group_state", json!({}))["code"], true, "the code stays live for other devices");
    let e = d.call("group_join_code", &json!({"code": code})).expect_err("the right secret is too late");
    assert!(format!("{e:#}").contains("not being shown any more"), "{e:#}");
    assert!(group_of(&d, &g).is_none());
    assert_eq!(group_of(&a, &g).unwrap()["members"], 1);
    a.close();
    d.close();
}

#[test]
fn unsigned_junk_requests_cost_no_strike() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, d, g, _hub) = admin_and_stranger(tmp.path());
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let bad = wrong_code(&code);
    // An older Cache's unsigned request, with a wrong proof, again and again: refused before any code is looked at.
    std::fs::write(tmp.path().join("d/group-join-unsigned"), "").unwrap();
    for _ in 0..4 {
        let e = d.call("group_join_code", &json!({"code": bad})).expect_err("an unsigned request is refused");
        assert!(format!("{e:#}").contains("Update Cache on this device to join this group"), "{e:#}");
    }
    assert_eq!(call(&a, "test_group_state", json!({}))["code"], true, "the code is still live");
    std::fs::remove_file(tmp.path().join("d/group-join-unsigned")).unwrap();
    join_by(&d, &a, &code);
    assert_eq!(group_of(&d, &g).unwrap()["members"], 2);
    a.close();
    d.close();
}

#[test]
fn three_wrong_proofs_from_one_stranger_leave_the_code_for_another_device() {
    let tmp = tempfile::tempdir().unwrap();
    let port = common::free_port();
    let _hub = common::rnsd::server(port, None);
    let at = |name: &str| engine_on(&tmp.path().join(name), name, format!("127.0.0.1:{port}"));
    let (a, stranger, friend) = (at("Desk"), at("Stranger"), at("Friend"));
    let g = call(&a, "group_create", json!({"name": "Family"}))["group"].as_str().unwrap().to_string();
    std::thread::sleep(std::time::Duration::from_secs(3));
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let bad = wrong_code(&code);
    let mut said = Vec::new();
    for _ in 0..3 {
        let e = stranger.call("group_join_code", &json!({"code": bad})).expect_err("a wrong secret is refused");
        said.push(format!("{e:#}"));
    }
    // Once the stranger is out, even the right secret from it is refused, in the same words.
    let e = stranger.call("group_join_code", &json!({"code": code})).expect_err("the stranger is out");
    said.push(format!("{e:#}"));
    assert!(said.iter().all(|s| s == &said[0]), "{said:?}");
    assert_eq!(call(&a, "test_group_state", json!({}))["code"], true, "the code is still live");
    // The friend, a different device, joins with the right code.
    join_by(&friend, &a, &code);
    assert_eq!(group_of(&friend, &g).unwrap()["members"], 2);
    assert!(group_of(&stranger, &g).is_none());
    for x in [a, stranger, friend] {
        x.close();
    }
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
    join_by(&d, &a, &code);
    assert_eq!(group_of(&d, &g).unwrap()["members"], 2);
    a.close();
    d.close();
}

#[test]
fn a_name_in_the_join_request_does_not_rename_the_device() {
    let tmp = tempfile::tempdir().unwrap();
    let (host, joiner, group, _hub) = admin_and_stranger(tmp.path());
    let invite = call(&host, "group_invite_code", json!({"group": group}));
    let bad = wrong_code(invite["code"].as_str().unwrap());
    let args = json!({"code": bad, "anchor": invite["anchor"], "name": "Edited Name"});
    assert!(joiner.call("group_join_code", &args).is_err());
    assert_eq!(call(&joiner, "status", json!({}))["name"], "Dancer");

    let r = call(&joiner, "group_join_code", json!({"code": invite["code"], "anchor": invite["anchor"], "name": "  Edited Name  "}));
    assert_eq!(r["pending"], true);
    let id = r["request"].as_str().unwrap();
    wait("the selected name is visible in the host's request", 30, || {
        request_in(&host, id).is_some_and(|r| r["name"] == "Edited Name")
    });
    assert_eq!(call(&joiner, "status", json!({}))["name"], "Dancer");
    host.close();
    joiner.close();
}

#[test]
fn live_codes_restart_and_replacing_one_group_keeps_the_other() {
    let tmp = tempfile::tempdir().unwrap();
    let port = common::free_port();
    let _hub = common::rnsd::server(port, None);
    let at = |name: &str| engine_on(&tmp.path().join(name), name, format!("127.0.0.1:{port}"));
    let host = at("Host");
    let family = create(&host, "Family");
    let club = create(&host, "Club");
    let old = call(&host, "group_invite_code", json!({"group": family}));
    let club_code = call(&host, "group_invite_code", json!({"group": club}));
    let family_code = call(&host, "group_invite_code", json!({"group": family}));
    assert_ne!(old["code"], family_code["code"]);
    assert_eq!(family_code["per_group"], true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let file = tmp.path().join("Host/group-codes.json");
        assert_eq!(std::fs::metadata(file).unwrap().permissions().mode() & 0o777, 0o600);
    }
    host.close();

    // Restart the inviter, then bring up devices that never heard the original announcements.
    let host = at("Host");
    let joiner = at("Joiner");
    let other = at("Other");
    let err = joiner.call("group_join_code", &json!({"code": old["code"], "anchor": old["anchor"]})).unwrap_err();
    assert!(format!("{err:#}").contains("not being shown any more"), "{err:#}");
    assert_eq!(join_by(&joiner, &host, family_code["code"].as_str().unwrap())["group"], family);
    assert_eq!(join_by(&other, &host, club_code["code"].as_str().unwrap())["group"], club);
    host.close();
    joiner.close();
    other.close();
}

#[test]
fn strikes_survive_restart_and_retire_only_the_invite_they_target() {
    let tmp = tempfile::tempdir().unwrap();
    let port = common::free_port();
    let _hub = common::rnsd::server(port, None);
    let at = |name: &str| engine_on(&tmp.path().join(name), name, format!("127.0.0.1:{port}"));
    let (host, joiner) = (at("Host"), at("Joiner"));
    let family = create(&host, "Family");
    let club = create(&host, "Club");
    let family_code = call(&host, "group_invite_code", json!({"group": family}));
    let club_code = call(&host, "group_invite_code", json!({"group": club}));
    let bad = wrong_code(family_code["code"].as_str().unwrap());
    let wrong = json!({"code": bad, "anchor": family_code["anchor"]});
    for _ in 0..2 {
        let err = joiner.call("group_join_code", &wrong).unwrap_err();
        assert!(format!("{err:#}").contains("not being shown any more"), "{err:#}");
    }
    host.close();
    let host = at("Host");
    let err = joiner.call("group_join_code", &wrong).unwrap_err();
    assert!(format!("{err:#}").contains("not being shown any more"), "{err:#}");
    let err = joiner.call("group_join_code", &json!({"code": family_code["code"], "anchor": family_code["anchor"]})).unwrap_err();
    assert!(format!("{err:#}").contains("not being shown any more"), "{err:#}");
    assert_eq!(join_by(&joiner, &host, club_code["code"].as_str().unwrap())["group"], club);
    host.close();
    joiner.close();
}

fn code_announcement_count(e: &SyncEngine) -> usize {
    call(e, "status", json!({}))["log"].as_array().unwrap().iter()
        .filter(|row| row["text"].as_str().is_some_and(|text| text.starts_with("Announced for a group code")))
        .count()
}

#[test]
fn deferred_open_resumes_live_invite_announcements_only_after_admission() {
    let tmp = tempfile::tempdir().unwrap();
    let open = |deferred: bool| {
        let cfg: Config = serde_json::from_value(json!({
            "dir": tmp.path(), "reticulum": true, "rns_interfaces": {},
            "network": !deferred, "defer_network_start": deferred, "group_exchange": false,
        })).unwrap();
        SyncEngine::open(cfg).unwrap()
    };
    let host = open(false);
    let group = create(&host, "Family");
    call(&host, "group_invite_code", json!({"group": group}));
    host.close();

    let host = open(true);
    assert!(group_of(&host, &group).is_some());
    std::thread::sleep(std::time::Duration::from_millis(500));
    assert_eq!(code_announcement_count(&host), 0);
    call(&host, "set_policy", json!({"network": true}));
    wait("the saved invite announces once admitted", 5, || code_announcement_count(&host) > 0);
    host.close();
}

#[test]
fn groups_off_retires_codes_and_restart_cannot_restore_them() {
    let tmp = tempfile::tempdir().unwrap();
    let port = common::free_port();
    let _hub = common::rnsd::server(port, None);
    let at = |name: &str| engine_on(&tmp.path().join(name), name, format!("127.0.0.1:{port}"));
    let (host, joiner) = (at("Host"), at("Joiner"));
    let group = create(&host, "Family");
    let invite = call(&host, "group_invite_code", json!({"group": group}));
    let file = tmp.path().join("Host/group-codes.json");
    let stale = std::fs::read(&file).unwrap();
    let wrong = wrong_code(invite["code"].as_str().unwrap());
    let error = joiner.call("group_join_code", &json!({"code": wrong, "wait_secs": 15})).unwrap_err();
    assert!(format!("{error:#}").contains("not being shown any more"), "{error:#}");
    call(&host, "groups_set_enabled", json!({"on": false}));
    let announcements = code_announcement_count(&host);
    assert!(announcements > 0);
    let ask = json!({"code": invite["code"], "anchor": invite["anchor"], "wait_secs": 4});
    let error = joiner.call("group_join_code", &ask).unwrap_err();
    assert!(format!("{error:#}").contains("not being shown any more"), "{error:#}");
    assert_eq!(code_announcement_count(&host), announcements);
    assert_eq!(std::fs::read_to_string(&file).unwrap(), "[]");
    host.close();

    // Simulate upgrading a device that had stored codes while Groups was already off.
    std::fs::write(&file, stale).unwrap();
    let host = at("Host");
    assert_eq!(call(&host, "status", json!({}))["groups_off"], true);
    assert!(joiner.call("group_join_code", &ask).is_err());
    assert_eq!(code_announcement_count(&host), 0);
    assert_eq!(std::fs::read_to_string(&file).unwrap(), "[]");
    call(&host, "groups_set_enabled", json!({"on": true}));
    assert!(joiner.call("group_join_code", &ask).is_err());
    assert_eq!(code_announcement_count(&host), 0);
    assert!(requests_of(&host).is_empty());
    host.close();
    joiner.close();
}

#[test]
fn a_new_roster_without_inviter_admin_retires_its_saved_code() {
    let tmp = tempfile::tempdir().unwrap();
    let port = common::free_port();
    let _hub = common::rnsd::server(port, None);
    let at = |name: &str| engine_on(&tmp.path().join(name), name, format!("127.0.0.1:{port}"));
    let (host, joiner) = (at("Host"), at("Joiner"));
    let group = create(&host, "Family");
    let invite = call(&host, "group_invite_code", json!({"group": group}));
    let wrong = wrong_code(invite["code"].as_str().unwrap());
    let error = joiner.call("group_join_code", &json!({"code": wrong, "wait_secs": 15})).unwrap_err();
    assert!(format!("{error:#}").contains("not being shown any more"), "{error:#}");
    host.close();

    // Install a signed successor roster, as if another branch had won. There is no demotion button.
    let dir = tmp.path().join("Host");
    let (signer, _) = cache_sync::identity::load_or_create(&dir).unwrap();
    let other = cache_store::keys::SecretKey::generate();
    let file = dir.join("groups.json");
    let mut saved = cache_groups::Saved::load(&file).unwrap();
    let state = &mut saved.groups[0];
    let head = state.chain.head();
    let mut members = head.members.clone();
    members[0].admin = false;
    members.push(cache_groups::Member::new(&other, cache_rns::rid_for(&other), true, head.t + 1, 1));
    let next = head.next(&head.name, head.epoch, members, &signer, head.t + 1);
    state.push_roster(next).unwrap();
    saved.save(&file).unwrap();

    let host = at("Host");
    assert!(group_of(&host, &group).is_some());
    assert!(host.call("group_invite_code", &json!({"group": group})).is_err());
    let ask = json!({"code": invite["code"], "anchor": invite["anchor"], "wait_secs": 4});
    assert!(joiner.call("group_join_code", &ask).is_err());
    assert!(requests_of(&host).is_empty());
    assert_eq!(code_announcement_count(&host), 0);
    assert_eq!(std::fs::read_to_string(dir.join("group-codes.json")).unwrap(), "[]");
    host.close();
    joiner.close();
}

#[test]
fn an_unanchored_code_cannot_spend_the_budget_of_multiple_invites() {
    let tmp = tempfile::tempdir().unwrap();
    let (host, joiner, family, _hub) = admin_and_stranger(tmp.path());
    let club = create(&host, "Club");
    let first = call(&host, "group_invite_code", json!({"group": family}));
    let second = call(&host, "group_invite_code", json!({"group": club}));
    let old = wrong_code(first["code"].as_str().unwrap());
    let (old, _) = old.rsplit_once('-').unwrap();
    for _ in 0..3 {
        let error = joiner.call("group_join_code", &json!({"code":old,"wait_secs": 4})).unwrap_err();
        assert!(format!("{error:#}").contains("use the full invite link"), "{error:#}");
    }
    assert_eq!(join_by(&joiner, &host, first["code"].as_str().unwrap())["group"], family);
    assert_eq!(join_by(&joiner, &host, second["code"].as_str().unwrap())["group"], club);
    host.close();
    joiner.close();
}

#[test]
fn a_code_nobody_announces_fails_cleanly_and_a_bad_code_is_not_a_code() {
    let tmp = tempfile::tempdir().unwrap();
    let d = engine(&tmp.path().join("d"), "Dancer");
    let started = std::time::Instant::now();
    let e = d.call("group_join_code", &json!({"code": "CACHE-QQQQ-WWWW-EEEE-RRRR", "wait_secs": 4})).expect_err("nothing matches");
    let msg = format!("{e:#}");
    assert!(msg.contains("No device announcing that code was heard"), "{msg}");
    assert!(started.elapsed().as_secs() >= 3 && started.elapsed().as_secs() < 20);
    assert!(group_of(&d, &"00".repeat(16)).is_none());
    for bad in ["", "hello", "CACHE-AAAA", "CACHE-7K2M-Q9XD", "CACHE-7K2M-Q9XD-1111-222", "CACHE-QQQQ-WWWW-EEEE-RRR", "CACHE-QQQQ-WWWW-EEEE-RRRRA"] {
        let e = d.call("group_join_code", &json!({"code": bad})).unwrap_err();
        assert!(format!("{e:#}").contains("not a group code"), "{bad}: {e:#}");
    }
    // A link code (34 characters) is told apart.
    let e = d.call("group_join_code", &json!({"code": "CACHE-AAAA-BBBB-CCCC-DDDD-EEEE-FFFF-GGGG-HHHH-II"})).unwrap_err();
    assert!(format!("{e:#}").contains("link code"), "{e:#}");
    d.close();
}

#[test]
fn every_member_makes_a_code_and_invites() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, _) = family(tmp.path());
    wait("B holds the group", 60, || group_of(&b, &g).is_some_and(|x| x["version"] == 3));
    // B, not the creator, makes a code; an invite to a device that is not there fails for that reason, not for lack of standing.
    let code = call(&b, "group_invite_code", json!({"group": g}));
    assert!(code["code"].as_str().unwrap().starts_with("CACHE-"), "{code}");
    let e = b.call("group_invite_nearby", &json!({"group": g, "nearby_id": "00".repeat(16)})).unwrap_err().to_string();
    assert!(!e.contains("admin"), "{e}");
    // A group this device is not in is refused.
    let e = b.call("group_invite_code", &json!({"group": "00".repeat(16)})).unwrap_err().to_string();
    assert!(e.contains("no such group"), "{e}");
    a.close();
    b.close();
    c.close();
}

/// Two engines that find each other over Nearby (loopback TCP counts as local) and keep their Reticulum link over it.
fn nearby_pair(tmp: &Path) -> (SyncEngine, SyncEngine) {
    let port = common::free_port();
    let mk = |dir: std::path::PathBuf, name: &str, kind: &str, listen: Option<u16>, connect: Option<u16>| {
        lax(&dir);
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
    assert_eq!(sent["valid_secs"], 15 * 60);
    let words: Vec<String> = sent["words"].as_array().unwrap().iter().map(|w| w.as_str().unwrap().to_string()).collect();
    assert_eq!(words.len(), 3);
    let invite = sent["invite"].as_str().unwrap().to_string();
    wait("D lists the invite", 30, || !invites_of(&d).is_empty());
    let got = invites_of(&d);
    assert_eq!(got.len(), 1);
    let i = &got[0];
    assert_eq!(i["words"], json!(words), "both phones show the same three words");
    // Before the inviter taps on the words the invited device knows only who invites (the name the Nearby exchange gave) and the words:
    // not the group, its name or its size.
    assert_eq!((i["name"].as_str(), i["members"].as_u64(), i["group"].as_str(), i["from"].as_str(), i["invite"].as_str()), (Some(""), Some(0), Some(""), Some("Desk"), Some(invite.as_str())));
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
        assert_eq!(done["already_member"], false);
    });
    assert_eq!(group_of(&d, &g).unwrap()["members"], 2);
    wait("A holds both", 30, || group_of(&a, &g).is_some_and(|x| x["members"] == 2));
    assert_eq!(head(&a, &g), head(&d, &g));
    assert!(joined_named(&a, &g, "Phone"));
    assert!(invites_of(&d).is_empty(), "the invite is used up");
    assert_eq!(call(&a, "test_group_state", json!({}))["invites_out"], 0);
    // The inviting member's own tap is the yes: nobody is asked, and the log says the device joined.
    assert!(requests_of(&a).is_empty());
    assert!(kinds_of(&a, &g).iter().all(|k| k != "join_requested"), "{:?}", kinds_of(&a, &g));
    assert!(kinds_of(&a, &g).iter().any(|k| k == "joined"));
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



// ---- G7: leave, remove, new key ----

/// A, B and C as in `family`, and D (linked to no one) joined by a code: four members at version 4, all epoch 0.
fn family_and_dancer(tmp: &Path) -> (SyncEngine, SyncEngine, SyncEngine, SyncEngine, String) {
    family_and_dancer_on(tmp, common::hub())
}

/// [`family_and_dancer`] on the stand-in rnsd at `hub`.
fn family_and_dancer_on(tmp: &Path, hub: String) -> (SyncEngine, SyncEngine, SyncEngine, SyncEngine, String) {
    let (a, b, c, g, _) = family_on(tmp, hub.clone());
    let d = engine_on(&tmp.join("d"), "Dancer", hub);
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    std::thread::sleep(std::time::Duration::from_secs(3));
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    join_by(&d, &a, &code);
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C"), (&d, "D")] {
        wait(&format!("{who} holds four members"), 60, || group_of(x, &g).is_some_and(|y| y["members"] == 4 && y["version"] == 4));
    }
    (a, b, c, d, g)
}

/// The keys a device holds for a group, oldest first (none when it holds no such group).
fn keys_of(e: &SyncEngine, g: &str) -> Vec<cache_groups::GroupKey> {
    match e.call("test_group_chain", &json!({"group": g})) {
        Ok(v) => serde_json::from_value(v["keys"].clone()).unwrap(),
        Err(_) => Vec::new(),
    }
}

fn key_at(e: &SyncEngine, g: &str, epoch: u32) -> Option<cache_groups::GroupKey> {
    keys_of(e, g).into_iter().find(|k| k.epoch == epoch)
}

/// A stand-in seal for an item (the real one comes with swarming items): the item key from the group key at `epoch`, a keystream
/// from it, and a keyed tag. It opens only with the same key.
fn seal(k: &cache_groups::GroupKey, item: &[u8], msg: &[u8]) -> Vec<u8> {
    let ik = k.item_key(item);
    let mut ks = vec![0u8; msg.len()];
    blake3::Hasher::new_keyed(&ik).update(b"stream").finalize_xof().fill(&mut ks);
    let ct: Vec<u8> = msg.iter().zip(&ks).map(|(m, s)| m ^ s).collect();
    let tag = blake3::keyed_hash(&ik, &ct);
    [ct, tag.as_bytes().to_vec()].concat()
}

fn open(k: &cache_groups::GroupKey, item: &[u8], sealed: &[u8]) -> Option<Vec<u8>> {
    let ik = k.item_key(item);
    let (ct, tag) = sealed.split_at(sealed.len().checked_sub(32)?);
    if !tag.eq(blake3::keyed_hash(&ik, ct).as_bytes()) {
        return None;
    }
    let mut ks = vec![0u8; ct.len()];
    blake3::Hasher::new_keyed(&ik).update(b"stream").finalize_xof().fill(&mut ks);
    Some(ct.iter().zip(&ks).map(|(m, s)| m ^ s).collect())
}

fn left_event(e: &SyncEngine, g: &str, dev: &str) -> bool {
    events_of(e, g).iter().any(|v| v["kind"] == "left" && v["dev"] == dev)
}

/// All of `who` hold the group at `version` with `members` members and the same head roster as the first.
fn converged(who: &[(&SyncEngine, &str)], g: &str, version: u64, members: u64) {
    for (x, name) in who {
        wait(&format!("{name} holds version {version} with {members} members"), 120, || group_of(x, g).is_some_and(|y| y["version"] == version && y["members"] == members));
    }
    for (x, name) in &who[1..] {
        assert_eq!(head(who[0].0, g), head(x, g), "{name} holds the same roster");
    }
}

#[test]
fn a_member_leaves_and_the_others_converge_on_a_new_epoch_and_key() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, d, g) = family_and_dancer(tmp.path());
    let d_id = id_of(&d);
    assert_eq!(keys_of(&a, &g).len(), 1);
    call(&d, "group_leave", json!({"group": g}));
    // The leaver's local state is gone at once: the group, its keys, its rosters, its saved file entry and its positions folder.
    assert!(group_of(&d, &g).is_none());
    assert!(d.call("test_group_chain", &json!({"group": g})).is_err());
    assert!(!std::fs::read_to_string(tmp.path().join("d/groups.json")).unwrap_or_default().contains(&g), "nothing of the group is saved on D");
    assert!(!tmp.path().join("d/groups").join(&g).exists());
    assert!(d.call("group_members", &json!({"group": g})).is_err());
    // The others reach version 5 (D out) on epoch 1, with the same roster, and are told D left.
    converged(&[(&a, "A"), (&b, "B"), (&c, "C")], &g, 5, 3);
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C")] {
        assert_eq!(head(x, &g)["epoch"], 1, "{who}");
        assert!(head(x, &g)["members"].as_array().unwrap().iter().all(|m| m["dev"] != d_id.as_str()));
        wait(&format!("{who} told D left"), 60, || left_event(x, &g, &d_id));
        assert_eq!(events_of(x, &g).iter().filter(|v| v["kind"] == "left").count(), 1, "{who}: told once");
    }
    // The new key reached every remaining member, and is the same one.
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C")] {
        wait(&format!("{who} holds the epoch 1 key"), 120, || key_at(x, &g, 1).is_some());
    }
    let k1 = key_at(&a, &g, 1).unwrap();
    assert_eq!(key_at(&b, &g, 1).unwrap(), k1);
    assert_eq!(key_at(&c, &g, 1).unwrap(), k1);
    assert!(k1.bound_in(&cache_groups::Chain::load(serde_json::from_value(call(&a, "test_group_chain", json!({"group": g}))["rosters"].clone()).unwrap()).unwrap()));
    // The old key is kept so older items still open.
    assert!(key_at(&a, &g, 0).is_some());
    // D asks a member for the roster: it holds no such group, so there is nothing to ask with.
    assert!(d.call("test_group_fetch", &json!({"group": g, "from": id_of(&a)})).is_err());
    for x in [a, b, c, d] {
        x.close();
    }
}

#[test]
fn a_member_removes_a_device_which_drops_the_group_and_is_refused_after() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, d, g) = family_and_dancer(tmp.path());
    let (d_id, b_id) = (id_of(&d), id_of(&b));
    let dfile = tmp.path().join("d/groups.json");
    let before_removal = std::fs::read(&dfile).unwrap();
    let old = key_at(&d, &g, 0).unwrap();
    // A device cannot remove itself that way, nor a device that is not in the group.
    let e = a.call("test_group_remove_now", &json!({"group": g, "dev": id_of(&a)})).unwrap_err().to_string();
    assert!(e.contains("leave"), "{e}");
    assert!(a.call("test_group_remove_now", &json!({"group": g, "dev": "00".repeat(32)})).is_err());
    // B, not the member that made the group, removes D: every member can.
    let done = call(&b, "test_group_remove_now", json!({"group": g, "dev": d_id}));
    assert_eq!((done["version"].as_u64(), done["epoch"].as_u64()), (Some(5), Some(1)));
    // D is told and drops the group, though it is linked to no one.
    wait("D drops the group", 120, || group_of(&d, &g).is_none());
    assert!(!std::fs::read_to_string(&dfile).unwrap_or_default().contains(&g));
    assert!(!tmp.path().join("d/groups").join(&g).exists());
    converged(&[(&a, "A"), (&b, "B"), (&c, "C")], &g, 5, 3);
    // The log: D was removed by B (not left), on every member's phone; B's own line is marked as its own.
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C")] {
        wait(&format!("{who} logged the removal"), 60, || kinds_of(x, &g).iter().any(|k| k == "removed"));
        let line = log_of(x, &g).into_iter().find(|l| l["kind"] == "removed").unwrap();
        assert_eq!((line["data"]["dev"].as_str(), line["data"]["by"].as_str(), line["data"]["self"].as_bool()), (Some(d_id.as_str()), Some(b_id.as_str()), Some(who == "B")), "{who}: {line}");
        assert!(!kinds_of(x, &g).iter().any(|k| k == "left"), "{who}: removed is not left");
    }
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C")] {
        assert_eq!(head(x, &g)["epoch"], 1, "{who}");
        wait(&format!("{who} told D left"), 60, || left_event(x, &g, &d_id));
        wait(&format!("{who} holds the epoch 1 key"), 120, || key_at(x, &g, 1).is_some());
    }
    let k1 = key_at(&a, &g, 1).unwrap();
    assert_eq!(key_at(&b, &g, 1).unwrap(), k1);
    assert_eq!(key_at(&c, &g, 1).unwrap(), k1);

    // Restore D's pre-removal state. Its authenticated roster recovery must revoke that
    // stale membership without giving D the rotated key or access to later content.
    d.close();
    std::fs::write(&dfile, before_removal).unwrap();
    let d = engine(&tmp.path().join("d"), "Dancer");
    let r = call(&d, "test_group_raw", json!({"peer": b_id, "path": "/cache/group/key", "body": {"group": g, "epoch": 1}}));
    assert_eq!(r["ok"], false, "a former member got a key reply");
    wait("the restored unlinked device learns that its membership ended", 120, || group_of(&d, &g).is_none());
    let sealed = seal(&k1, b"item-1", b"meet at the lake");
    assert_eq!(open(&key_at(&b, &g, 1).unwrap(), b"item-1", &sealed).as_deref(), Some(&b"meet at the lake"[..]));
    assert_eq!(open(&key_at(&c, &g, 1).unwrap(), b"item-1", &sealed).as_deref(), Some(&b"meet at the lake"[..]));
    assert!(key_at(&d, &g, 1).is_none(), "D never got the new key");
    assert!(open(&old, b"item-1", &sealed).is_none(), "the old key does not open what was sealed after the removal");
    assert_ne!(old.key, k1.key);
    // Items sealed before the removal still open for the others with the old key they kept.
    let earlier = seal(&old, b"item-0", b"before");
    assert_eq!(open(&key_at(&a, &g, 0).unwrap(), b"item-0", &earlier).as_deref(), Some(&b"before"[..]));
    for x in [a, b, c, d] {
        x.close();
    }
}

#[test]
fn a_removed_linked_device_is_told_only_its_farewell_and_refused_the_rest() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, [a_id, b_id, _]) = family(tmp.path());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    let bfile = tmp.path().join("b/groups.json");
    let before = std::fs::read(&bfile).unwrap();
    call(&a, "test_group_remove_now", json!({"group": g, "dev": b_id}));
    wait("B drops the group", 120, || group_of(&b, &g).is_none());
    converged(&[(&a, "A"), (&c, "C")], &g, 4, 2);
    b.close();
    std::fs::write(&bfile, before).unwrap();
    let b = engine(&tmp.path().join("b"), "Phone");
    // B comes back holding the group as it was; asking for the rosters at start, it is told it is out, and drops the group again.
    wait("B drops the group again", 120, || group_of(&b, &g).is_none());
    // B is still linked to A (removing from a group unlinks nothing). Asking for the rosters, it is given only the farewell: the
    // rosters up to the one without it, and nothing else (no key, no removals, no names). The key path refuses it.
    let r = call(&b, "test_group_raw", json!({"peer": a_id, "path": "/cache/group/roster", "body": {"group": g}}));
    assert_eq!(r["ok"], true, "{r}");
    let reply: Value = serde_json::from_str(r["reply"].as_str().unwrap()).unwrap();
    let rosters = reply["rosters"].as_array().unwrap();
    assert_eq!(rosters.last().unwrap()["version"], 4, "{reply}");
    assert!(rosters.last().unwrap()["members"].as_array().unwrap().iter().all(|m| m["dev"] != b_id.as_str()));
    assert!(reply.get("key").is_none() && reply["removed"].as_object().unwrap().is_empty() && reply.get("names").is_none(), "{reply}");
    let r = call(&b, "test_group_raw", json!({"peer": a_id, "path": "/cache/group/key", "body": {"group": g, "epoch": 1}}));
    assert!(r["error"].as_str().unwrap().contains("not a member"), "{r}");
    for x in [a, b, c] {
        x.close();
    }
}

#[test]
fn any_member_leaves_and_an_older_groups_only_admin_makes_the_others_equal_first() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, [a_id, b_id, c_id]) = legacy_family(tmp.path());
    // A group made before every member was equal: A is its only admin (B and C are plain members).
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    assert_eq!(group_of(&b, &g).unwrap()["admin"], false);
    assert_eq!(keys_of(&a, &g).len(), 1);
    // A promotes B and C at version 4. Whichever admin accepts the leave signs version 5 and rotates the key.
    call(&a, "group_leave", json!({"group": g}));
    assert!(group_of(&a, &g).is_none());
    converged(&[(&b, "B"), (&c, "C")], &g, 5, 2);
    for (x, who) in [(&b, "B"), (&c, "C")] {
        assert!(head(x, &g)["members"].as_array().unwrap().iter().all(|m| m["admin"] == true && m["dev"] != a_id.as_str()), "{who}: all admins, A gone");
    }
    assert_eq!(head(&b, &g)["epoch"], 1);
    wait("both remaining admins hold the epoch 1 key", 120, || [&b, &c].iter().all(|x| key_at(x, &g, 1).is_some()));
    assert_eq!(key_at(&b, &g, 1).unwrap(), key_at(&c, &g, 1).unwrap());
    wait("C told A left", 60, || left_event(&c, &g, &a_id));
    assert!(kinds_of(&c, &g).iter().any(|k| k == "left") && !kinds_of(&c, &g).iter().any(|k| k == "removed"), "a leave is not a removal: {:?}", kinds_of(&c, &g));
    // B and C are equal: C leaves, B is alone, and B may leave, which just deletes the group.
    call(&c, "group_leave", json!({"group": g}));
    wait("B holds just itself", 120, || group_of(&b, &g).is_some_and(|y| y["members"] == 1));
    call(&b, "group_leave", json!({"group": g}));
    assert!(group_of(&b, &g).is_none());
    let _ = (b_id, c_id);
    for x in [a, b, c] {
        x.close();
    }
}

#[test]
fn a_removal_and_a_rename_made_at_the_same_time_converge_and_the_removal_stays() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, [_, _, c_id]) = family(tmp.path());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    // B goes off the network (a rnsd of its own nobody else is on) and removes C; A, still with C, renames the group, both from version 3.
    b.close();
    let iso_port = common::free_port();
    let _iso = common::rnsd::server(iso_port, None);
    let b = engine_on(&tmp.path().join("b"), "Phone", format!("127.0.0.1:{iso_port}"));
    call(&b, "test_group_remove_now", json!({"group": g, "dev": c_id}));
    assert_eq!(group_of(&b, &g).unwrap()["version"], 4);
    call(&a, "test_group_rename_now", json!({"group": g, "name": "Renamed"}));
    wait("C holds A's rename", 60, || group_of(&c, &g).is_some_and(|y| y["name"] == "Renamed" && y["version"] == 4));
    // B comes back: A's roster wins (A is the more senior), B re-applies its removal on it, and both end on one roster.
    b.close();
    let b = engine(&tmp.path().join("b"), "Phone");
    converged(&[(&a, "A"), (&b, "B")], &g, 5, 2);
    for (x, who) in [(&a, "A"), (&b, "B")] {
        assert_eq!(group_of(x, &g).unwrap()["name"], "Renamed", "{who}");
        assert_eq!(head(x, &g)["epoch"], 1, "{who}");
        assert!(head(x, &g)["members"].as_array().unwrap().iter().all(|m| m["dev"] != c_id.as_str()), "{who}: C stays removed");
    }
    // The key of the roster that lost is gone, and A and B hold the same new key.
    wait("A holds the epoch 1 key", 120, || key_at(&a, &g, 1).is_some() && key_at(&b, &g, 1).is_some());
    assert_eq!(key_at(&a, &g, 1), key_at(&b, &g, 1));
    assert_eq!(call(&b, "test_group_chain", json!({"group": g}))["pending"], 0);
    // C is told and drops the group.
    wait("C drops the group", 120, || group_of(&c, &g).is_none());
    for x in [a, b, c] {
        x.close();
    }
}

// ---- G8: live positions ----

/// Five members: A (the admin) with B, C, D and E added as linked devices. Every engine runs a 2 second beat (a test hook), so
/// the tests take seconds, not minutes.
const R_MS: u64 = 2000;

/// A stand-in rnsd of the test's own (kept for the life of the process), so the beats of these tests do not crowd what other tests
/// wait to hear announced on the shared one.
fn private_hub() -> String {
    let port = common::free_port();
    std::mem::forget(common::rnsd::server(port, None));
    format!("127.0.0.1:{port}")
}

fn five(tmp: &Path) -> (Vec<SyncEngine>, String, Vec<String>) {
    let hub = private_hub();
    let es: Vec<SyncEngine> = ["Desk", "Phone", "Tablet", "Watch", "Radio"].iter().zip("abcde".chars()).map(|(n, d)| engine_on(&tmp.join(d.to_string()), n, hub.clone())).collect();
    let g = call(&es[0], "group_create", json!({"name": "Trip"}))["group"].as_str().unwrap().to_string();
    let mut ids = vec![id_of(&es[0])];
    for (i, n) in ["Phone", "Tablet", "Watch", "Radio"].iter().enumerate() {
        let (_, id) = link(&es[0], &es[i + 1], "Desk", n);
        add(&es[0], &g, &id);
        ids.push(id);
    }
    for (i, e) in es.iter().enumerate() {
        wait(&format!("engine {i} holds five members"), 90, || group_of(e, &g).is_some_and(|x| x["members"] == 5 && x["version"] == 5));
    }
    for e in &es {
        call(e, "test_group_beat", json!({"ms": R_MS, "fanout": 4}));
    }
    (es, g, ids)
}

fn rows(e: &SyncEngine, g: &str) -> Vec<Value> {
    call(e, "group_positions", json!({"group": g}))["positions"].as_array().unwrap().clone()
}

fn row_of(e: &SyncEngine, g: &str, dev: &str) -> Option<Value> {
    rows(e, g).into_iter().find(|r| r["dev"] == dev)
}

/// Everyone shares with the group at `precision`.
fn share_all(es: &[SyncEngine], g: &str, precision: &str) {
    for e in es {
        call(e, "group_set_location", json!({"group": g, "on": true, "precision": precision}));
    }
}

/// Device `i` is at a place of its own: a degree-twentieth apart in latitude (5.5 km, several grid cells), `shift` moves them all.
fn place(i: usize, shift: f64) -> (f64, f64) {
    (43.0 + i as f64 * 0.05 + shift, -116.2)
}

fn report(e: &SyncEngine, lat: f64, lon: f64) {
    call(e, "group_report_position", json!({"lat": lat, "lon": lon, "acc": 6.0}));
}

/// Whether every engine lists every other as live at the place `shift` gives (checked to 1e-4 degrees).
fn all_see_all(es: &[SyncEngine], g: &str, ids: &[String], shift: f64) -> bool {
    es.iter().enumerate().all(|(i, e)| {
        let rs = rows(e, g);
        ids.iter().enumerate().filter(|(j, _)| *j != i).all(|(j, id)| rs.iter().any(|r| r["dev"] == id.as_str() && r["state"] == "live" && (r["lat"].as_f64().unwrap_or(0.0) - place(j, shift).0).abs() < 1e-4))
    })
}

/// What each engine has sent, taken and lists, for a failure message.
fn diag(es: &[SyncEngine], g: &str) -> String {
    es.iter().map(|e| format!("{} rows={}", stats(e), rows(e, g).iter().map(|r| format!("{}:{}", &r["dev"].as_str().unwrap()[..4], r["state"])).collect::<Vec<_>>().join(","))).collect::<Vec<_>>().join("\n")
}

fn stats(e: &SyncEngine) -> Value {
    call(e, "test_group_positions_stats", json!({}))
}

fn close_all(es: Vec<SyncEngine>) {
    for e in es {
        e.close();
    }
}

#[test]
fn stationary_heartbeat_keeps_the_location_reading_time() {
    let tmp = tempfile::tempdir().unwrap();
    let (es, g, ids) = five(tmp.path());
    share_all(&es[..1], &g, "exact");
    let sender = &es[0];
    let reader = &es[1];
    let sec = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs() + 20;
    for e in &es {
        skew(e, 20_000);
    }
    let report_at = |t: u64| {
        call(sender, "group_report_position", json!({"lat": 43.6, "lon": -116.2, "acc": 8.0, "t": t * 1000}));
    };
    report_at(sec - 5);
    wait("first fix on the receiver", 30, || row_of(reader, &g, &ids[0]).is_some_and(|r| r["t"] == sec - 5));

    for e in &es {
        skew(e, (20 + 16 * 60) * 1000);
    }
    report_at(sec - 5);
    let beats = stats(sender)["beats"].as_u64().unwrap();
    wait("a beat with only the cached fix", 30, || stats(sender)["beats"].as_u64().unwrap() > beats + 1);
    assert_eq!(row_of(reader, &g, &ids[0]).unwrap()["t"], sec - 5);

    // The one-shot request can return a fix taken before the beat and after the previous fix.
    let taken = sec + 16 * 60 - 5;
    report_at(taken);
    wait("stationary heartbeat on the receiver", 30, || row_of(reader, &g, &ids[0]).is_some_and(|r| r["state"] == "live" && r["t"] == taken));
    close_all(es);
}

#[test]
fn a_background_wake_sends_without_waiting_for_the_next_slot() {
    let tmp = tempfile::tempdir().unwrap();
    let (es, g, ids) = five(tmp.path());
    let sender = &es[0];
    let reader = &es[1];
    call(sender, "group_set_location", json!({"group": g, "on": true, "precision": "exact", "background": true}));
    let (lat, lon) = place(0, 0.0);
    report(sender, lat, lon);
    wait("initial stationary position", 30, || row_of(reader, &g, &ids[0]).is_some_and(|r| r["state"] == "live"));
    let first = row_of(reader, &g, &ids[0]).unwrap()["t"].as_u64().unwrap();
    // The alarm was armed before the first location reached the transport.
    skew(sender, (14 * 60 + 30) * 1000);
    skew(reader, (14 * 60 + 30) * 1000);
    call(sender, "test_group_beat", json!({"ms": 900_000, "fanout": 4}));
    std::thread::sleep(std::time::Duration::from_millis(600));
    call(sender, "group_report_position", json!({"lat": lat, "lon": lon, "background": true, "send_now": true}));
    wait("new position in the short wake window", 5, || row_of(reader, &g, &ids[0]).is_some_and(|r| r["t"].as_u64().is_some_and(|t| t > first)));
    close_all(es);
}

#[test]
fn five_engines_see_each_others_positions_within_two_beats() {
    let tmp = tempfile::tempdir().unwrap();
    let (es, g, ids) = five(tmp.path());
    // The real fan-out of three (the other tests send to all four to take chance out of who hears what).
    for e in &es {
        call(e, "test_group_beat", json!({"fanout": 3}));
    }
    // Off to begin with: every engine lists itself as off (others may already list each other as off: that is what an off record says).
    for e in &es {
        let r = rows(e, &g);
        let me = r.iter().find(|r| r["this_device"] == json!(true)).unwrap();
        assert_eq!(me["state"], json!("off"));
        assert!(r.iter().all(|r| r["state"] == "off"), "{r:?}");
    }
    share_all(&es, &g, "exact");
    let t0 = std::time::Instant::now();
    for (i, e) in es.iter().enumerate() {
        let (la, lo) = place(i, 0.0);
        report(e, la, lo);
    }
    common::wait_dbg("every member sees every other, live", 30, || all_see_all(&es, &g, &ids, 0.0), || diag(&es, &g));
    let took = t0.elapsed();
    // One beat to send, a second for what the first three targets pass on, and the first send's path asked for.
    assert!(took.as_millis() <= (2 * R_MS + 4000) as u128, "took {took:?}");
    // What a row says.
    let r = row_of(&es[1], &g, &ids[0]).unwrap();
    assert_eq!((r["state"].as_str(), r["precision"].as_str(), r["name"].as_str(), r["this_device"].as_bool()), (Some("live"), Some("exact"), Some("Desk"), Some(false)));
    assert!((r["lon"].as_f64().unwrap() + 116.2).abs() < 1e-6);
    assert_eq!(r["acc"].as_f64(), Some(10.0), "6 m is class 2, which stands for up to 10 m");
    let age = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs().saturating_sub(r["t"].as_u64().unwrap());
    assert!(age < 30, "t is a recent Unix time in seconds: {age}");
    // This device lists itself, as it shares.
    let me = row_of(&es[1], &g, &ids[1]).unwrap();
    assert_eq!((me["state"].as_str(), me["this_device"].as_bool()), (Some("live"), Some(true)));
    // The status carries a revision the app polls.
    assert!(call(&es[1], "status", json!({}))["positions_rev"].as_u64().unwrap() > 0);
    assert_eq!(stats(&es[1])["dropped"], 0);
    close_all(es);
}

#[test]
fn with_fan_out_forced_to_one_positions_still_reach_everyone_through_others() {
    let tmp = tempfile::tempdir().unwrap();
    let (es, g, ids) = five(tmp.path());
    for e in &es {
        call(e, "test_group_beat", json!({"fanout": 1}));
    }
    share_all(&es, &g, "exact");
    let mut shift = 0.0;
    let mut round = 0;
    // Each device sends its own place once and then only passes on what is news for three beats, so a round can miss a pair by chance;
    // a moved fix (the clocks go on 40 s, so the 30 s rule allows it) makes each device send again.
    loop {
        for (i, e) in es.iter().enumerate() {
            let (la, lo) = place(i, shift);
            report(e, la, lo);
        }
        let t = std::time::Instant::now();
        let mut done = false;
        while !done && t.elapsed().as_millis() < u128::from(12 * R_MS) {
            done = all_see_all(&es, &g, &ids, shift);
            std::thread::sleep(std::time::Duration::from_millis(200));
        }
        if done {
            break;
        }
        round += 1;
        assert!(round <= 4, "five members did not all hear each other with a fan-out of one");
        shift += 0.01;
        for e in &es {
            call(e, "test_skew_code_clock", json!({"ms": 40_000 * round}));
        }
    }
    // Some record came through an intermediary: with one target a beat, nobody reaches all four others directly in one beat.
    let relayed = es.iter().flat_map(|e| rows(e, &g)).any(|r| r["hops"].as_u64().unwrap_or(0) >= 1);
    assert!(relayed, "no record travelled through another member");
    close_all(es);
}

#[test]
fn approximate_positions_never_carry_more_than_the_grid() {
    let tmp = tempfile::tempdir().unwrap();
    let (es, g, ids) = five(tmp.path());
    // The default is approximate.
    assert_eq!(group_of(&es[0], &g).unwrap()["location"]["precision"], "approx");
    for e in &es {
        call(e, "group_set_location", json!({"group": g, "on": true}));
    }
    let (lat, lon) = (43.6123456, -116.2123456);
    report(&es[0], lat, lon);
    wait("B sees A", 30, || row_of(&es[1], &g, &ids[0]).is_some_and(|r| r["state"] == "live"));
    let r = row_of(&es[1], &g, &ids[0]).unwrap();
    let (e7lat, e7lon) = ((lat * 1e7) as i32, (lon * 1e7) as i32);
    let (clat, clon) = cache_groups::position::snap(e7lat, e7lon);
    let (la, lo) = (r["lat"].as_f64().unwrap(), r["lon"].as_f64().unwrap());
    assert_eq!(((la * 1e7).round() as i32, (lo * 1e7).round() as i32), (clat, clon), "the centre of the grid cell, nothing finer");
    assert_ne!((la, lo), (lat, lon));
    assert_eq!(r["precision"], "approx");
    assert!(r["acc"].as_f64().unwrap() >= 1600.0, "no better than the cell: {r}");
    // The other side of it: any two points of one cell read the same, and they are all within a cell of the truth.
    assert!(cache_groups::position::distance_m((e7lat, e7lon), (clat, clon)) < 1600.0);
    // C shares but has no fix, so there is nothing of it to list.
    assert!(row_of(&es[1], &g, &ids[2]).is_none_or(|r| r["state"] == "off" && r["lat"].is_null()));
    // Switching A to exact (the clocks go on 35 s so the 30 s rule allows a send) gives the exact place.
    call(&es[0], "group_set_location", json!({"group": g, "precision": "exact"}));
    for e in &es {
        call(e, "test_skew_code_clock", json!({"ms": 35_000}));
    }
    report(&es[0], lat, lon);
    common::wait_dbg("B sees A exactly", 30, || row_of(&es[1], &g, &ids[0]).is_some_and(|r| r["precision"] == "exact" && (r["lat"].as_f64().unwrap() - lat).abs() < 1e-6), || diag(&es, &g));
    close_all(es);
}

#[test]
fn with_sharing_off_a_member_says_so_once_and_the_others_show_it_as_off() {
    let tmp = tempfile::tempdir().unwrap();
    let (es, g, ids) = five(tmp.path());
    // Never turned on: fixes are fed in and beats go by. Each device says once that it is not sharing (the off record, no place in it),
    // so every member lists every other as off, and nobody lists a place.
    for (i, e) in es.iter().enumerate() {
        let (la, lo) = place(i, 0.0);
        report(e, la, lo);
    }
    common::wait_dbg("every member lists every other as off", 30, || es.iter().enumerate().all(|(i, e)| ids.iter().enumerate().filter(|(j, _)| *j != i).all(|(_, id)| row_of(e, &g, id).is_some_and(|r| r["state"] == "off"))), || diag(&es, &g));
    for (i, e) in es.iter().enumerate() {
        for r in rows(e, &g) {
            assert_eq!(r["state"], "off", "{r}");
            assert!(r["lat"].is_null() && r["lon"].is_null(), "an off record carries no place: {r}");
            assert_eq!(r["this_device"].as_bool(), Some(r["dev"] == ids[i].as_str()));
        }
        assert_eq!(rows(e, &g).len(), 5);
    }
    // Said once: nothing more is sent while it stays off.
    std::thread::sleep(std::time::Duration::from_millis(2 * R_MS));
    let after: Vec<u64> = es.iter().map(|e| stats(e)["sent"].as_u64().unwrap()).collect();
    std::thread::sleep(std::time::Duration::from_millis(4 * R_MS));
    for (e, a) in es.iter().zip(after) {
        assert_eq!(stats(e)["sent"].as_u64().unwrap(), a, "nothing more once it said so");
    }
    // A turns sharing on: B's row of A is replaced by the live one. Then off again: B is told it is off, once.
    call(&es[0], "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    wait("B sees A live", 30, || row_of(&es[1], &g, &ids[0]).is_some_and(|r| r["state"] == "live"));
    call(&es[0], "group_set_location", json!({"group": g, "on": false}));
    common::wait_dbg("B is told A is off", 30, || row_of(&es[1], &g, &ids[0]).is_some_and(|r| r["state"] == "off"), || diag(&es, &g));
    let r = row_of(&es[1], &g, &ids[0]).unwrap();
    assert!(r["lat"].is_null() && r["lon"].is_null(), "an off notice carries no place: {r}");
    assert_eq!(row_of(&es[0], &g, &ids[0]).unwrap()["state"], "off");
    std::thread::sleep(std::time::Duration::from_millis(2 * R_MS));
    let after = stats(&es[0])["sent"].as_u64().unwrap();
    std::thread::sleep(std::time::Duration::from_millis(4 * R_MS));
    assert_eq!(stats(&es[0])["sent"].as_u64().unwrap(), after, "nothing more once it said so");
    close_all(es);
}

#[test]
fn a_device_that_joins_with_sharing_off_is_listed_as_off_by_the_members_it_joined() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let es: Vec<SyncEngine> = ["Desk", "Phone"].iter().zip("ab".chars()).map(|(n, d)| engine_on(&tmp.path().join(d.to_string()), n, hub.clone())).collect();
    let g = call(&es[0], "group_create", json!({"name": "Trip"}))["group"].as_str().unwrap().to_string();
    let (_, b_id) = link(&es[0], &es[1], "Desk", "Phone");
    let a_id = id_of(&es[0]);
    for e in &es {
        call(e, "test_group_beat", json!({"ms": R_MS, "fanout": 4}));
    }
    // A shares; B is added with sharing off (the default) and never turns it on.
    call(&es[0], "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    add(&es[0], &g, &b_id);
    wait("both hold two members", 90, || es.iter().all(|e| group_of(e, &g).is_some_and(|x| x["members"] == 2)));
    let (la, lo) = place(0, 0.0);
    report(&es[0], la, lo);
    // A lists B as off (not nothing, which the app would call "waiting"); B lists A live.
    common::wait_dbg("A lists B as off", 30, || row_of(&es[0], &g, &b_id).is_some_and(|r| r["state"] == "off" && r["lat"].is_null()), || diag(&es, &g));
    wait("B lists A live", 30, || row_of(&es[1], &g, &a_id).is_some_and(|r| r["state"] == "live"));
    // B turns sharing on: the live row replaces the off one at A. Then off again: A lists it off again.
    call(&es[1], "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    let (lb, lob) = place(1, 0.0);
    report(&es[1], lb, lob);
    wait("A lists B live", 30, || row_of(&es[0], &g, &b_id).is_some_and(|r| r["state"] == "live"));
    call(&es[1], "group_set_location", json!({"group": g, "on": false}));
    wait("A lists B off again", 30, || row_of(&es[0], &g, &b_id).is_some_and(|r| r["state"] == "off"));
    close_all(es);
}

#[test]
fn a_pause_shows_with_its_end_and_sharing_resumes_after_it() {
    let tmp = tempfile::tempdir().unwrap();
    let (es, g, ids) = five(tmp.path());
    share_all(&es[..3], &g, "exact");
    let (la, lo) = place(0, 0.0);
    report(&es[0], la, lo);
    wait("B sees A live", 30, || row_of(&es[1], &g, &ids[0]).is_some_and(|r| r["state"] == "live"));
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs();
    let until = now + 40;
    let l = call(&es[0], "group_set_location", json!({"group": g, "paused_until": until}));
    assert_eq!((l["location"]["state"].as_str(), l["location"]["paused_until"].as_u64()), (Some("paused"), Some(until)));
    wait("B sees A paused", 30, || row_of(&es[1], &g, &ids[0]).is_some_and(|r| r["state"] == "paused"));
    let r = row_of(&es[1], &g, &ids[0]).unwrap();
    assert_eq!(r["until"].as_u64(), Some(until));
    assert!(r["lat"].is_null(), "a pause carries no place");
    // C hears of it too (through A or through B).
    wait("C sees A paused", 30, || row_of(&es[2], &g, &ids[0]).is_some_and(|r| r["state"] == "paused" && r["until"].as_u64() == Some(until)));
    // The end passes (the clocks go on 45 s): sharing resumes and the new place reaches B.
    for e in &es {
        call(e, "test_skew_code_clock", json!({"ms": 45_000}));
    }
    assert_eq!(group_of(&es[0], &g).unwrap()["location"]["state"], "sharing");
    report(&es[0], la + 0.01, lo);
    wait("B sees A live again", 30, || row_of(&es[1], &g, &ids[0]).is_some_and(|r| r["state"] == "live" && (r["lat"].as_f64().unwrap() - (la + 0.01)).abs() < 1e-4));
    // Pausing all groups at once, until turned back on.
    call(&es[0], "group_pause_all", json!({"paused_until": u64::MAX}));
    assert_eq!(group_of(&es[0], &g).unwrap()["location"]["state"], "paused");
    common::wait_dbg("B sees A paused for good", 30, || row_of(&es[1], &g, &ids[0]).is_some_and(|r| r["state"] == "paused" && r["until"].is_null()), || format!("{}\nB row of A: {:?}", diag(&es, &g), row_of(&es[1], &g, &ids[0])));
    call(&es[0], "group_pause_all", json!({"paused_until": null}));
    assert_eq!(group_of(&es[0], &g).unwrap()["location"]["state"], "sharing");
    assert!(es[0].call("group_pause_all", &json!({})).is_err());
    assert!(es[0].call("group_set_location", &json!({"group": g, "precision": "fine"})).is_err());
    close_all(es);
}

#[test]
fn a_member_not_heard_from_for_thirty_minutes_shows_as_last_known() {
    let tmp = tempfile::tempdir().unwrap();
    let (es, g, ids) = five(tmp.path());
    share_all(&es[..2], &g, "exact");
    let (la, lo) = place(0, 0.0);
    report(&es[0], la, lo);
    wait("B sees A live", 30, || row_of(&es[1], &g, &ids[0]).is_some_and(|r| r["state"] == "live"));
    // B's clock goes on 31 minutes: A is where it was, as last known.
    call(&es[1], "test_skew_code_clock", json!({"ms": 31 * 60 * 1000}));
    let r = row_of(&es[1], &g, &ids[0]).unwrap();
    assert_eq!(r["state"], "last_known");
    assert!((r["lat"].as_f64().unwrap() - la).abs() < 1e-6, "the place it was at: {r}");
    // And at 29 minutes it is still live.
    call(&es[1], "test_skew_code_clock", json!({"ms": 29 * 60 * 1000}));
    assert_eq!(row_of(&es[1], &g, &ids[0]).unwrap()["state"], "live");
    close_all(es);
}

#[test]
fn a_removed_member_loses_its_place_at_once_and_hears_nothing_more() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, d, g) = family_and_dancer_on(tmp.path(), private_hub());
    let es = [a, b, c, d];
    let ids: Vec<String> = es.iter().map(id_of).collect();
    for e in &es {
        call(e, "test_group_beat", json!({"ms": R_MS}));
        call(e, "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    }
    for (i, e) in es.iter().enumerate() {
        let (la, lo) = place(i, 0.0);
        report(e, la, lo);
    }
    wait("everyone lists D and D lists everyone", 60, || es[..3].iter().all(|e| row_of(e, &g, &ids[3]).is_some_and(|r| r["state"] == "live")) && rows(&es[3], &g).len() == 4);
    call(&es[0], "test_group_remove_now", json!({"group": g, "dev": ids[3]}));
    // At the device that removed it, at once.
    assert!(row_of(&es[0], &g, &ids[3]).is_none());
    for (i, e) in es[1..3].iter().enumerate() {
        wait(&format!("{} no longer lists D", i + 1), 60, || row_of(e, &g, &ids[3]).is_none());
    }
    // D drops the group; it asks nothing and is told nothing.
    wait("D has dropped the group", 60, || group_of(&es[3], &g).is_none());
    assert!(es[3].call("group_positions", &json!({"group": g})).is_err());
    let before = stats(&es[3]);
    // The others carry on (moved fixes, clocks on 40 s); nothing reaches D.
    for e in &es[..3] {
        call(e, "test_skew_code_clock", json!({"ms": 40_000}));
    }
    for (i, e) in es[..3].iter().enumerate() {
        let (la, lo) = place(i, 0.02);
        report(e, la, lo);
    }
    wait("B sees A at the new place", 30, || row_of(&es[1], &g, &ids[0]).is_some_and(|r| r["lat"].as_f64().is_some_and(|la| (la - place(0, 0.02).0).abs() < 1e-4)));
    std::thread::sleep(std::time::Duration::from_millis(3 * R_MS));
    assert_eq!(stats(&es[3])["received"], before["received"], "D received nothing new");
    assert!(row_of(&es[1], &g, &ids[3]).is_none());
    for e in es {
        e.close();
    }
}

#[test]
fn a_bundle_from_a_stranger_or_for_another_group_or_malformed_is_dropped_without_a_word() {
    use cache_groups::bundle::{encode, member_tag, Header, Record};
    use cache_groups::position::{rel_time, Position};
    let tmp = tempfile::tempdir().unwrap();
    let (es, g, ids) = five(tmp.path());
    let sender: cache_store::keys::PublicKey = ids[0].parse().unwrap();
    let gid: [u8; 16] = data_encoding::HEXLOWER.decode(g.as_bytes()).unwrap().try_into().unwrap();
    // Keep the real stored roster and Reticulum identity, with no interfaces
    // for other peers' announcements to race the injected frames or counters.
    close_all(es);
    let b = SyncEngine::open(serde_json::from_value(json!({
        "dir": tmp.path().join("b"), "reticulum": true, "rns_interfaces": {}, "group_exchange": false,
    })).unwrap()).unwrap();
    assert_eq!(group_of(&b, &g).unwrap()["members"], 5);
    let take = |payload: &[u8], from: &str| call(&b, "test_group_take", json!({"from": from, "payload": data_encoding::HEXLOWER.encode(payload)}));
    let header = Header { flags: 0, group: cache_groups::tag(&gid), roster_version: 5, epoch: 0 };
    skew(&b, 10_000);
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs() + 10;
    let off = Record { tag: member_tag(&sender), pos: Position::off(rel_time(now - 1).unwrap()) };
    take(&encode(&header, &[off]).unwrap(), &ids[0]);
    assert_eq!(row_of(&b, &g, &ids[0]).unwrap()["state"], "off");
    let base = stats(&b);
    let rec = Record { tag: member_tag(&sender), pos: Position::sharing(436_000_000, -1_162_000_000, rel_time(now).unwrap(), 3, cache_groups::Precision::Exact) };
    let plain = encode(&header, &[rec]).unwrap();
    // A bundle with a stray byte, cut short, from a device that is no member, and for a group this device is not in.
    let mut long = plain.clone();
    long.push(0);
    take(&long, &ids[0]);
    take(&plain[..plain.len() - 5], &ids[0]);
    let stranger = cache_store::keys::SecretKey::generate().public().to_string();
    take(&plain, &stranger);
    let elsewhere = encode(&Header { flags: 0, group: cache_groups::tag(&[7u8; 16]), roster_version: 5, epoch: 0 }, &[rec]).unwrap();
    take(&elsewhere, &ids[0]);
    let s = stats(&b);
    assert_eq!((s["dropped"].as_u64().unwrap() - base["dropped"].as_u64().unwrap(), s["received"].as_u64()), (4, base["received"].as_u64()), "{s}");
    assert_eq!(row_of(&b, &g, &ids[0]).unwrap()["state"], "off", "nothing of the bad bundles was merged");
    // The good bundle from a member merges (the control).
    take(&plain, &ids[0]);
    assert_eq!(stats(&b)["received"].as_u64().unwrap(), base["received"].as_u64().unwrap() + 1);
    let r = row_of(&b, &g, &ids[0]).unwrap();
    assert_eq!(r["state"], "live");
    b.close();
}

#[test]
fn status_gives_groups_rev_that_moves_when_the_groups_change() {
    let tmp = tempfile::tempdir().unwrap();
    let a = engine(&tmp.path().join("a"), "Desk");
    let rev = |e: &SyncEngine| call(e, "status", json!({}))["groups_rev"].as_u64().expect("status has groups_rev");
    let r0 = rev(&a);
    assert_eq!(rev(&a), r0, "reading changes nothing");
    let g = call(&a, "group_create", json!({"name": "Family"}))["group"].as_str().unwrap().to_string();
    let r1 = rev(&a);
    assert!(r1 > r0, "a new group moves it");
    call(&a, "test_group_rename_now", json!({"group": g, "name": "Family trip"}));
    let r2 = rev(&a);
    assert!(r2 > r1, "a rename moves it");
    call(&a, "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    let r3 = rev(&a);
    assert!(r3 > r2, "a location setting moves it");
    // A position report is positions_rev's business, not groups_rev's.
    call(&a, "group_report_position", json!({"lat": 43.6, "lon": -116.2, "acc": 10.0}));
    assert_eq!(rev(&a), r3);
    call(&a, "group_leave", json!({"group": g}));
    assert!(rev(&a) > r3, "leaving moves it");
    a.close();
}

// ---- gaps: notices that last, a stale removed device, make admin, positions across a restart ----

const HOUR_MS: u64 = 3600 * 1000;

/// What `e` still owes other devices (the notice queue), as `{kind, group, to, tries, ...}` rows.
fn owed(e: &SyncEngine) -> Vec<Value> {
    call(e, "test_group_notices", json!({}))["notices"].as_array().unwrap().clone()
}

fn owes(e: &SyncEngine, kind: &str, to: &str) -> Option<Value> {
    owed(e).into_iter().find(|n| n["kind"] == kind && n["to"].as_array().is_some_and(|t| t.iter().any(|d| d == to)))
}

/// Moves the clock the group notices run on (a test hook) to `ms` ahead of now.
fn skew(e: &SyncEngine, ms: u64) {
    call(e, "test_skew_code_clock", json!({"ms": ms}));
}

#[test]
fn a_removal_notice_survives_a_restart_and_reaches_a_device_that_comes_back_hours_later() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, d, g) = family_and_dancer_on(tmp.path(), hub.clone());
    let d_id = id_of(&d);
    // D goes off before it is removed, and stays off for the whole window the old retry had (about 4 minutes) and for hours more.
    d.close();
    call(&a, "test_group_remove_now", json!({"group": g, "dev": d_id}));
    converged(&[(&a, "A"), (&b, "B"), (&c, "C")], &g, 5, 3);
    let n = owes(&a, "gone", &d_id).expect("A owes D the farewell");
    assert_eq!(n["group"], g.as_str());
    // It is on disk, not only in memory.
    let on_disk = std::fs::read_to_string(tmp.path().join("a/group-notices.json")).unwrap();
    assert!(on_disk.contains("\"gone\"") && on_disk.contains(&d_id), "{on_disk}");
    // A restarts: the notice is still owed, with the same age.
    a.close();
    let a = engine_on(&tmp.path().join("a"), "Desk", hub.clone());
    let n2 = owes(&a, "gone", &d_id).expect("A still owes D the farewell after a restart");
    assert_eq!(n2["created_ms"], n["created_ms"]);
    // Three hours on: the try is due, and fails (D is off): it is tried again later, not given up.
    skew(&a, 3 * HOUR_MS);
    wait("A tried and failed", 120, || owes(&a, "gone", &d_id).is_some_and(|x| x["tries"].as_u64() > n2["tries"].as_u64()));
    assert!(group_of(&a, &g).is_some());
    // Only A can deliver the farewell here. A separate test covers D recovering by pulling its roster.
    b.close();
    c.close();
    std::fs::write(tmp.path().join("d/group-roster-pull-unavailable"), b"").unwrap();
    // D comes back with its stale group, and A retries the persisted notice.
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    assert!(group_of(&d, &g).is_some_and(|x| x["version"] == 4), "D is stale");
    skew(&a, 9 * HOUR_MS);
    wait("D drops the group", 120, || group_of(&d, &g).is_none());
    wait("A's notice is done", 60, || owes(&a, "gone", &d_id).is_none());
    assert!(d.call("group_positions", &json!({"group": g})).is_err());
    assert!(!std::fs::read_to_string(tmp.path().join("d/groups.json")).unwrap_or_default().contains(&g));
    for x in [a, d] {
        x.close();
    }
}

#[test]
fn a_notice_nobody_takes_is_dropped_after_seven_days_and_not_before() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, d, g) = family_and_dancer_on(tmp.path(), private_hub());
    let d_id = id_of(&d);
    d.close();
    call(&a, "test_group_remove_now", json!({"group": g, "dev": d_id}));
    converged(&[(&a, "A"), (&b, "B"), (&c, "C")], &g, 5, 3);
    assert!(owes(&a, "gone", &d_id).is_some());
    // Six days and twenty hours on: still owed.
    skew(&a, 6 * 24 * HOUR_MS + 20 * HOUR_MS);
    std::thread::sleep(std::time::Duration::from_secs(2));
    assert!(owes(&a, "gone", &d_id).is_some(), "not dropped before its week is up");
    // Past the week: dropped, and the notice file says so.
    skew(&a, 7 * 24 * HOUR_MS + HOUR_MS);
    wait("A drops the notice", 30, || owes(&a, "gone", &d_id).is_none());
    wait("the file no longer holds it", 10, || !std::fs::read_to_string(tmp.path().join("a/group-notices.json")).unwrap_or_default().contains(&d_id));
    for x in [a, b, c] {
        x.close();
    }
}

#[test]
fn a_stale_removed_device_learns_of_it_from_any_member_it_meets_not_only_the_admin() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, d, g) = family_and_dancer_on(tmp.path(), hub.clone());
    let d_id = id_of(&d);
    d.close();
    call(&a, "test_group_remove_now", json!({"group": g, "dev": d_id}));
    converged(&[(&a, "A"), (&b, "B"), (&c, "C")], &g, 5, 3);
    // B (not the admin that signed it) learned of the removal and owes D the farewell too, after a wait of its own.
    let n = owes(&b, "gone", &d_id).expect("B owes D the farewell");
    assert!(n["next_ms"].as_u64().unwrap() > n["created_ms"].as_u64().unwrap() + 4 * 60 * 1000, "{n}");
    assert!(owes(&c, "gone", &d_id).is_some());
    // The admin that signed it is gone for good (its notice never gets there).
    a.close();
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    assert!(group_of(&d, &g).is_some_and(|x| x["version"] == 4), "D holds the group as it was");
    // Half an hour on at B (and C): the wait is over; D is on; B tells it.
    skew(&b, HOUR_MS / 2);
    skew(&c, HOUR_MS / 2);
    wait("D drops the group", 120, || group_of(&d, &g).is_none());
    wait_dbg("B's notice is done", 300, || owes(&b, "gone", &d_id).is_none(), || format!("B owes {:?}\nC owes {:?}\nB: {}", owed(&b), owed(&c), common::brief(&b)));
    // D keeps what it had of its own (its identity, links) and no longer lists or hears anyone in the group.
    assert!(d.call("group_positions", &json!({"group": g})).is_err());
    assert!(d.call("group_members", &json!({"group": g})).is_err());
    assert!(!tmp.path().join("d/groups").join(&g).exists());
    // The others still hold their roster without D.
    assert_eq!(group_of(&b, &g).unwrap()["members"], 3);
    for x in [b, c, d] {
        x.close();
    }
}

#[test]
fn a_leave_note_survives_a_restart_and_reaches_an_admin_that_was_off_for_hours() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, d, g) = family_and_dancer_on(tmp.path(), hub.clone());
    let a_id = id_of(&a);
    a.close();
    call(&d, "group_leave", json!({"group": g}));
    assert!(group_of(&d, &g).is_none());
    let n = owes(&d, "leave", &a_id).expect("D owes A its leave note");
    // D restarts with no group at all: the note is still owed.
    d.close();
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub.clone());
    assert!(group_of(&d, &g).is_none());
    let n2 = owes(&d, "leave", &a_id).expect("still owed after a restart");
    assert_eq!(n2["created_ms"], n["created_ms"]);
    // A is back hours later; D's next try reaches it, and A signs the roster without D.
    let a = engine_on(&tmp.path().join("a"), "Desk", hub);
    skew(&d, 5 * HOUR_MS);
    wait("A holds the roster without D", 180, || group_of(&a, &g).is_some_and(|x| x["members"] == 3 && x["version"] == 5));
    wait("D's note is done", 60, || owes(&d, "leave", &a_id).is_none());
    for x in [a, b, c, d] {
        x.close();
    }
}

#[test]
fn make_admin_has_its_rules_and_the_members_of_an_older_group_become_equal() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, [a_id, b_id, c_id]) = legacy_family_on(tmp.path(), private_hub());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    // Only an admin; only a member; not one that already is.
    let e = b.call("group_make_admin", &json!({"group": g, "dev": c_id})).unwrap_err().to_string();
    assert!(e.contains("only an admin"), "{e}");
    let e = a.call("group_make_admin", &json!({"group": g, "dev": "00".repeat(32)})).unwrap_err().to_string();
    assert!(e.contains("not in the group"), "{e}");
    let e = a.call("group_make_admin", &json!({"group": g, "dev": a_id})).unwrap_err().to_string();
    assert!(e.contains("already an admin"), "{e}");
    assert!(a.call("group_make_admin", &json!({"group": g, "dev": "zz"})).is_err());
    assert_eq!(group_of(&a, &g).unwrap()["version"], 3, "nothing changed");
    // A makes B an admin (version 4). B, an admin now, makes C one too as soon as it learns of it (version 5): every member of an
    // older group ends up an admin, without anyone being asked.
    let done = call(&a, "group_make_admin", json!({"group": g, "dev": b_id}));
    assert_eq!(done["version"], 4);
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C")] {
        wait(&format!("{who} holds version 5 with every member an admin"), 90, || group_of(x, &g).is_some_and(|y| y["version"] == 5 && y["admin"] == true));
    }
    assert!(head(&a, &g)["members"].as_array().unwrap().iter().all(|m| m["admin"] == true));
    assert_eq!(head(&a, &g)["epoch"], 0, "making an admin keeps the key");
    // Nothing more to do: it stays at version 5.
    std::thread::sleep(std::time::Duration::from_secs(5));
    assert_eq!(group_of(&a, &g).unwrap()["version"], 5);
    call(&a, "group_leave", json!({"group": g}));
    assert!(group_of(&a, &g).is_none());
    converged(&[(&b, "B"), (&c, "C")], &g, 6, 2);
    assert_eq!(head(&b, &g)["epoch"], 1);
    for x in [a, b, c] {
        x.close();
    }
}

#[test]
fn an_older_group_is_made_equal_when_its_admin_starts() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = legacy_family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    assert_eq!(group_of(&b, &g).unwrap()["admin"], false);
    // A restarts: it signs one roster making B and C admins.
    a.close();
    let a = engine_on(&tmp.path().join("a"), "Desk", hub.clone());
    converged(&[(&a, "A"), (&b, "B"), (&c, "C")], &g, 4, 3);
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C")] {
        assert_eq!(group_of(x, &g).unwrap()["admin"], true, "{who}");
        assert_eq!(head(x, &g)["epoch"], 0, "{who}: the key did not change");
    }
    // Once only: another start changes nothing.
    a.close();
    let a = engine_on(&tmp.path().join("a"), "Desk", hub);
    std::thread::sleep(std::time::Duration::from_secs(6));
    assert_eq!(group_of(&a, &g).unwrap()["version"], 4);
    for x in [a, b, c] {
        x.close();
    }
}

#[test]
fn two_members_add_different_devices_at_once_and_the_roster_converges() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    let (e, f) = (engine_on(&tmp.path().join("e"), "Engine", hub.clone()), engine_on(&tmp.path().join("f"), "Fin", hub.clone()));
    let (_, e_id) = link(&b, &e, "Phone", "Engine");
    let (_, f_id) = link(&a, &f, "Desk", "Fin");
    // B and E go off the network (a rnsd of their own); B adds E while A, still with C and F, adds F, both from version 3.
    b.close();
    e.close();
    let iso_port = common::free_port();
    let _iso = common::rnsd::server(iso_port, None);
    let iso = format!("127.0.0.1:{iso_port}");
    let b = engine_on(&tmp.path().join("b"), "Phone", iso.clone());
    let e = engine_on(&tmp.path().join("e"), "Engine", iso);
    add(&b, &g, &e_id);
    add(&a, &g, &f_id);
    assert_eq!(group_of(&a, &g).unwrap()["version"], 4);
    assert_eq!(group_of(&b, &g).unwrap()["version"], 4);
    wait("C holds A's version 4", 60, || group_of(&c, &g).is_some_and(|y| y["version"] == 4 && y["members"] == 4));
    // B and E come back: A's roster wins (A is the more senior), B re-applies its add on it, and all five end on one roster, all admins.
    b.close();
    e.close();
    let b = engine_on(&tmp.path().join("b"), "Phone", hub.clone());
    let e = engine_on(&tmp.path().join("e"), "Engine", hub);
    converged(&[(&a, "A"), (&b, "B"), (&c, "C"), (&e, "E"), (&f, "F")], &g, 5, 5);
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C"), (&e, "E"), (&f, "F")] {
        assert_eq!(group_of(x, &g).unwrap()["admin"], true, "{who} is an admin");
        assert_eq!(call(x, "test_group_chain", json!({"group": g}))["pending"], 0, "{who}: nothing left pending");
        assert_eq!(head(x, &g)["epoch"], 0, "{who}: the key did not change");
    }
    for x in [a, b, c, e, f] {
        x.close();
    }
}

#[test]
fn positions_and_sharing_state_survive_a_restart_and_the_thirty_minute_rule_holds() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, [_, b_id, c_id]) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    let es = [a, b, c];
    for e in &es {
        call(e, "test_group_beat", json!({"ms": R_MS, "fanout": 2}));
        call(e, "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    }
    for (i, e) in es.iter().enumerate() {
        let (la, lo) = place(i, 0.0);
        report(e, la, lo);
    }
    wait("A lists B and C live", 60, || [&b_id, &c_id].iter().all(|id| row_of(&es[0], &g, id).is_some_and(|r| r["state"] == "live")));
    // A pauses this group for two hours and every group for three; the other two close, so nothing new can arrive.
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs();
    call(&es[0], "group_set_location", json!({"group": g, "paused_until": now + 2 * 3600}));
    call(&es[0], "group_pause_all", json!({"paused_until": now + 3 * 3600}));
    let before = group_of(&es[0], &g).unwrap()["location"].clone();
    assert_eq!(before["state"], "paused");
    assert_eq!(before["precision"], "exact");
    let seen: Vec<Value> = [&b_id, &c_id].iter().map(|id| row_of(&es[0], &g, id).unwrap()).collect();
    let [a, b, c] = es;
    b.close();
    c.close();
    a.close();
    assert!(tmp.path().join("a/groups").join(&g).join("positions.json").exists(), "the positions were saved when A closed");
    // A starts again: the same sharing state, and the last known places of B and C, still live (not 30 minutes old).
    let a = engine_on(&tmp.path().join("a"), "Desk", hub);
    assert_eq!(group_of(&a, &g).unwrap()["location"], before);
    for (id, was) in [&b_id, &c_id].iter().zip(&seen) {
        let r = row_of(&a, &g, id).expect("the member's place came back");
        assert_eq!((r["state"].as_str(), r["lat"].clone(), r["lon"].clone(), r["t"].clone()), (Some("live"), was["lat"].clone(), was["lon"].clone(), was["t"].clone()), "{id}");
    }
    // Thirty-one minutes on, with nothing heard: last known, the place still given.
    skew(&a, 31 * 60 * 1000);
    for (id, was) in [&b_id, &c_id].iter().zip(&seen) {
        let r = row_of(&a, &g, id).unwrap();
        assert_eq!((r["state"].as_str(), r["lat"].clone()), (Some("last_known"), was["lat"].clone()), "{id}");
    }
    assert_eq!(group_of(&a, &g).unwrap()["location"]["state"], "paused");
    // Two and a half hours on, the group's own pause has run out but the all-groups pause (three hours) has not; at three and a bit, neither.
    skew(&a, 150 * 60 * 1000);
    assert_eq!(group_of(&a, &g).unwrap()["location"]["state"], "paused");
    skew(&a, 181 * 60 * 1000);
    assert_eq!(group_of(&a, &g).unwrap()["location"]["state"], "sharing");
    a.close();
}

// ---- join approval, and the activity log ----

/// The activity log of a group on `e`, oldest first.
fn log_of(e: &SyncEngine, g: &str) -> Vec<Value> {
    let mut v = call(e, "group_activity", json!({"group": g}))["activity"].as_array().cloned().unwrap_or_default();
    v.reverse();
    v
}

fn kinds_of(e: &SyncEngine, g: &str) -> Vec<String> {
    log_of(e, g).iter().map(|a| a["kind"].as_str().unwrap().to_string()).collect()
}

/// The join requests `e` lists for `g`.
fn requests_of(e: &SyncEngine) -> Vec<Value> {
    call(e, "group_join_requests", json!({}))["requests"].as_array().cloned().unwrap_or_default()
}

fn request_in(e: &SyncEngine, req: &str) -> Option<Value> {
    requests_of(e).into_iter().find(|r| r["request"] == req)
}

/// A, B and C in "Family" (A linked to B and C; B and C not to each other) with D, linked to no one, on the same hub. A makes a code and
/// D uses it: D waits. Returns the engines, the group and D's request id.
fn family_and_asker(tmp: &Path) -> (SyncEngine, SyncEngine, SyncEngine, SyncEngine, String, String) {
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp, hub.clone());
    let d = engine_on(&tmp.join("d"), "Dancer", hub);
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    std::thread::sleep(std::time::Duration::from_secs(3));
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let r = call(&d, "group_join_code", json!({"code": code}));
    assert_eq!(r["pending"], true, "{r}");
    assert_eq!(r["group_name"], "Family");
    let req = r["request"].as_str().unwrap().to_string();
    (a, b, c, d, g, req)
}

#[test]
fn a_code_asks_every_member_and_any_member_can_say_yes() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, d, g, req) = family_and_asker(tmp.path());
    // D is not in; its screen says it waits; nobody has added it.
    assert_eq!(call(&d, "group_join_status", json!({"request": req}))["state"], "waiting");
    assert!(group_of(&d, &g).is_none());
    assert_eq!(group_of(&a, &g).unwrap()["members"], 3);
    // The host and every other member hold the request, with the name D gave.
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C")] {
        wait(&format!("{who} lists the request"), 60, || request_in(x, &req).is_some_and(|r| r["state"] == "pending"));
        let r = request_in(x, &req).unwrap();
        assert_eq!((r["name"].as_str(), r["group_name"].as_str(), r["host_is_me"].as_bool()), (Some("Dancer"), Some("Family"), Some(who == "A")), "{who}: {r}");
        assert!(r["expires"].as_u64().unwrap() > r["created"].as_u64().unwrap() + 59 * 60 * 1000, "{who}: open for an hour: {r}");
    }
    // C (not the host) says yes. The host adds D as an equal member; D takes the group.
    let answered = call(&c, "group_join_answer", json!({"request": req, "approve": true}));
    assert_eq!(answered["state"], "sent");
    wait("D is in", 90, || call(&d, "group_join_status", json!({"request": req}))["state"] == "joined");
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C"), (&d, "D")] {
        wait(&format!("{who} holds four members"), 60, || group_of(x, &g).is_some_and(|y| y["members"] == 4 && y["version"] == 4));
    }
    assert!(head(&a, &g)["members"].as_array().unwrap().iter().all(|m| m["admin"] == true), "D came in as an equal member");
    assert_eq!(group_of(&d, &g).unwrap()["admin"], true);
    // Everyone's card now says who let D in.
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C")] {
        wait(&format!("{who}'s card shows the answer"), 60, || request_in(x, &req).is_some_and(|r| r["state"] == "approved"));
        let r = request_in(x, &req).unwrap();
        assert_eq!(r["by"], id_of(&c).as_str(), "{who}: {r}");
        assert_eq!(r["by_name"], "Tablet", "{who}: {r}");
        assert_eq!(r["by_me"], who == "C", "{who}: {r}");
    }
    // The log of each member: the question, who answered, and D joining.
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C")] {
        wait(&format!("{who} logged the join"), 60, || joined_count(x, &g, "Dancer") > 0);
        let k = kinds_of(x, &g);
        assert_eq!(k.iter().filter(|k| *k == "join_requested").count(), 1, "{who}: {k:?}");
        assert_eq!(k.iter().filter(|k| *k == "join_approved").count(), 1, "{who}: {k:?}");
        assert_eq!(joined_count(x, &g, "Dancer"), 1, "{who}: {k:?}");
        let ap = log_of(x, &g).into_iter().find(|a| a["kind"] == "join_approved").unwrap();
        assert_eq!((ap["data"]["name"].as_str(), ap["data"]["by_name"].as_str()), (Some("Dancer"), Some("Tablet")), "{who}: {ap}");
        assert!(log_of(x, &g).windows(2).all(|w| w[0]["n"].as_u64() < w[1]["n"].as_u64()), "{who}: numbered in order");
    }
    // D's own log tells what happened to D: it asked, Tablet let it in, it joined (and the group was made by A: "created", first).
    let dk = kinds_of(&d, &g);
    assert_eq!(dk, ["join_requested", "join_approved", "joined"], "{dk:?}");
    let dl = log_of(&d, &g);
    assert_eq!((dl[1]["data"]["by_name"].as_str(), dl[1]["data"]["you"].as_bool(), dl[2]["data"]["name"].as_str(), dl[2]["data"]["self"].as_bool()), (Some("Tablet"), Some(true), Some("Dancer"), Some(true)), "{dl:?}");
    assert!(dl.windows(2).all(|w| w[0]["t"].as_u64() < w[1]["t"].as_u64()), "{dl:?}");
    let ak = kinds_of(&a, &g);
    assert_eq!(ak.first().map(String::as_str), Some("created"), "{ak:?}");
    assert_eq!(log_of(&a, &g)[0]["data"]["name"], "Desk");
    // Asking again with the same code after being let in changes nothing.
    assert_eq!(group_of(&a, &g).unwrap()["version"], 4);
    for x in [a, b, c, d] {
        x.close();
    }
}

#[test]
fn a_no_tells_the_asker_and_every_card_says_who_said_no() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, d, g, req) = family_and_asker(tmp.path());
    wait("B lists the request", 60, || request_in(&b, &req).is_some());
    // B (not the host) says no.
    call(&b, "group_join_answer", json!({"request": req, "approve": false}));
    wait("D is told", 90, || call(&d, "group_join_status", json!({"request": req}))["state"] == "rejected");
    assert!(group_of(&d, &g).is_none());
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C")] {
        wait(&format!("{who}'s card shows the no"), 60, || request_in(x, &req).is_some_and(|r| r["state"] == "rejected"));
        assert_eq!(request_in(x, &req).unwrap()["by_name"], "Phone", "{who}");
        assert!(kinds_of(x, &g).iter().any(|k| k == "join_rejected"), "{who}: {:?}", kinds_of(x, &g));
        assert_eq!(joined_count(x, &g, "Dancer"), 0);
        assert_eq!(group_of(x, &g).unwrap()["members"], 3, "{who}: nobody was added");
    }
    // A later answer from another member changes nothing: it was answered.
    let late = call(&c, "group_join_answer", json!({"request": req, "approve": true}));
    assert_eq!(late["state"], "rejected");
    assert_eq!(group_of(&a, &g).unwrap()["version"], 3);
    for x in [a, b, c, d] {
        x.close();
    }
}

#[test]
fn two_members_answering_at_once_end_on_one_answer_and_one_roster() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, d, g, req) = family_and_asker(tmp.path());
    for (x, who) in [(&b, "B"), (&c, "C")] {
        wait(&format!("{who} lists the request"), 60, || request_in(x, &req).is_some());
    }
    // B says yes and C says no, one straight after the other: the host takes the first it gets, and only that.
    std::thread::scope(|s| {
        s.spawn(|| call(&b, "group_join_answer", json!({"request": req, "approve": true})));
        s.spawn(|| call(&c, "group_join_answer", json!({"request": req, "approve": false})));
    });
    let mut state = String::new();
    wait("the host decided", 90, || {
        state = request_in(&a, &req).map(|r| r["state"].as_str().unwrap().to_string()).unwrap_or_default();
        state == "approved" || state == "rejected"
    });
    for (x, who) in [(&b, "B"), (&c, "C")] {
        wait(&format!("{who} shows the host's answer"), 90, || request_in(x, &req).is_some_and(|r| r["state"] == state.as_str()));
    }
    let by_a = request_in(&a, &req).unwrap()["by"].clone();
    for (x, who) in [(&b, "B"), (&c, "C")] {
        assert_eq!(request_in(x, &req).unwrap()["by"], by_a, "{who} names the same member as the host does");
    }
    if state == "approved" {
        wait("D is in", 90, || call(&d, "group_join_status", json!({"request": req}))["state"] == "joined");
        converged(&[(&a, "A"), (&b, "B"), (&c, "C"), (&d, "D")], &g, 4, 4);
    } else {
        wait("D is told", 90, || call(&d, "group_join_status", json!({"request": req}))["state"] == "rejected");
        converged(&[(&a, "A"), (&b, "B"), (&c, "C")], &g, 3, 3);
    }
    // One answer in each log, whichever it was.
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C")] {
        let k = kinds_of(x, &g);
        assert_eq!(k.iter().filter(|k| k.starts_with("join_approved") || k.starts_with("join_rejected")).count(), 1, "{who}: {k:?}");
    }
    for x in [a, b, c, d] {
        x.close();
    }
}

#[test]
fn a_request_that_nobody_answers_expires_after_an_hour_everywhere_and_the_asker_is_told() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, d, g, req) = family_and_asker(tmp.path());
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C")] {
        wait(&format!("{who} lists the request"), 60, || request_in(x, &req).is_some());
    }
    // Just under the hour: still open.
    for x in [&a, &b, &c] {
        skew(x, HOUR_MS - 5 * 60 * 1000);
    }
    std::thread::sleep(std::time::Duration::from_secs(2));
    assert_eq!(request_in(&a, &req).unwrap()["state"], "pending");
    assert_eq!(call(&d, "group_join_status", json!({"request": req}))["state"], "waiting");
    // Past it: gone from every list, in every log, and D is told.
    for x in [&a, &b, &c] {
        skew(x, HOUR_MS + 60 * 1000);
    }
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C")] {
        wait(&format!("{who} expired it"), 30, || request_in(x, &req).is_none() && kinds_of(x, &g).iter().any(|k| k == "join_expired"));
    }
    wait("D is told", 60, || call(&d, "group_join_status", json!({"request": req}))["state"] == "expired");
    // An answer after that changes nothing, and says so.
    let late = call(&b, "group_join_answer", json!({"request": req, "approve": true}));
    assert_eq!(late["state"], "expired");
    assert!(group_of(&d, &g).is_none());
    assert_eq!(group_of(&a, &g).unwrap()["members"], 3);
    for x in [a, b, c, d] {
        x.close();
    }
}

#[test]
fn a_request_survives_the_hosts_restart_and_a_nearby_invite_asks_nobody() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp.path(), hub.clone());
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    std::thread::sleep(std::time::Duration::from_secs(3));
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let req = call(&d, "group_join_code", json!({"code": code}))["request"].as_str().unwrap().to_string();
    wait("B lists the request", 60, || request_in(&b, &req).is_some());
    // The host restarts: it still holds the request, and a member's yes still gets D in.
    a.close();
    let a = engine_on(&tmp.path().join("a"), "Desk", hub);
    assert_eq!(request_in(&a, &req).unwrap()["state"], "pending");
    call(&b, "group_join_answer", json!({"request": req, "approve": true}));
    wait("D is in", 120, || call(&d, "group_join_status", json!({"request": req}))["state"] == "joined");
    assert_eq!(group_of(&d, &g).unwrap()["members"], 4);
    for x in [a, b, c, d] {
        x.close();
    }
}

/// How many times the log of `e` says that the device called `name` joined.
fn joined_count(e: &SyncEngine, g: &str, name: &str) -> usize {
    log_of(e, g).iter().filter(|a| a["kind"] == "joined" && a["data"]["name"] == name).count()
}

// ---- one rule for every group change: the starter never answers, the target never answers, the first answer wins ----

/// Waits until `x` holds the request `req` as `state` (and the request is listed at all).
fn request_state(x: &SyncEngine, req: &str, state: &str) -> bool {
    request_in(x, req).is_some_and(|r| r["state"] == state)
}

/// Family on a private hub with every member holding all three; none of the three is waiting on anything.
fn settled_family(tmp: &Path) -> (SyncEngine, SyncEngine, SyncEngine, String, [String; 3]) {
    let (a, b, c, g, ids) = family_on(tmp, private_hub());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    std::thread::sleep(std::time::Duration::from_secs(3));
    (a, b, c, g, ids)
}

#[test]
fn the_rule_the_starter_never_answers_two_members_answering_at_once_end_on_one_answer() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, _) = settled_family(tmp.path());
    // A asks to rename the group: B and C are asked; A is not (it started it).
    let asked = call(&a, "group_rename", json!({"group": g, "name": "Trip"}));
    assert_eq!(asked["pending"], true, "{asked}");
    let req = asked["request"].as_str().unwrap().to_string();
    assert_eq!(group_of(&a, &g).unwrap()["name"], "Family", "nothing changed yet");
    for (x, who) in [(&b, "B"), (&c, "C")] {
        wait(&format!("{who} lists it"), 60, || request_state(x, &req, "pending"));
        let r = request_in(x, &req).unwrap();
        assert_eq!((r["kind"].as_str(), r["old"].as_str(), r["name"].as_str(), r["host_name"].as_str(), r["host_is_me"].as_bool()), (Some("rename"), Some("Family"), Some("Trip"), Some("Desk"), Some(false)), "{who}: {r}");
    }
    assert_eq!(request_in(&a, &req).unwrap()["host_is_me"], true);
    // The starter cannot answer its own request.
    let e = a.call("group_join_answer", &json!({"request": req, "approve": true})).unwrap_err().to_string();
    assert!(e.contains("does not answer"), "{e}");
    assert_eq!(group_of(&a, &g).unwrap()["name"], "Family");
    // B says yes and C says no at once: the starter takes the first it gets, and only that.
    std::thread::scope(|s| {
        s.spawn(|| call(&b, "group_join_answer", json!({"request": req, "approve": true})));
        s.spawn(|| call(&c, "group_join_answer", json!({"request": req, "approve": false})));
    });
    let mut state = String::new();
    wait("the starter decided", 90, || {
        state = request_in(&a, &req).map(|r| r["state"].as_str().unwrap().to_string()).unwrap_or_default();
        state == "approved" || state == "rejected"
    });
    for (x, who) in [(&b, "B"), (&c, "C")] {
        wait(&format!("{who} shows the answer"), 90, || request_state(x, &req, &state));
        assert_eq!(request_in(x, &req).unwrap()["by"], request_in(&a, &req).unwrap()["by"], "{who} names who the starter does");
    }
    let name = if state == "approved" { "Trip" } else { "Family" };
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C")] {
        wait(&format!("{who} holds the name {name}"), 90, || group_of(x, &g).is_some_and(|y| y["name"] == name));
        let k = kinds_of(x, &g);
        assert_eq!(k.iter().filter(|k| *k == "rename_requested").count(), 1, "{who}: {k:?}");
        assert_eq!(k.iter().filter(|k| k.starts_with("rename_approved") || k.starts_with("rename_rejected")).count(), 1, "{who}: {k:?}");
    }
    assert_eq!(head(&a, &g), head(&b, &g));
    for x in [a, b, c] {
        x.close();
    }
}

#[test]
fn a_removal_is_asked_of_the_others_not_of_the_device_and_is_done_when_one_of_them_says_yes() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, [_, _, c_id]) = settled_family(tmp.path());
    let asked = call(&a, "group_remove", json!({"group": g, "dev": c_id}));
    assert_eq!(asked["pending"], true, "{asked}");
    let req = asked["request"].as_str().unwrap().to_string();
    assert_eq!(group_of(&a, &g).unwrap()["members"], 3, "nobody is removed by asking");
    wait("B lists it", 60, || request_state(&b, &req, "pending"));
    let r = request_in(&b, &req).unwrap();
    assert_eq!((r["kind"].as_str(), r["name"].as_str(), r["host_name"].as_str()), (Some("remove"), Some("Tablet"), Some("Desk")), "{r}");
    // The device it is about is never shown it and cannot answer it.
    std::thread::sleep(std::time::Duration::from_secs(3));
    assert!(requests_of(&c).is_empty(), "{:?}", requests_of(&c));
    assert!(c.call("group_join_answer", &json!({"request": req, "approve": true})).is_err());
    assert!(!kinds_of(&c, &g).iter().any(|k| k.starts_with("remove_")), "{:?}", kinds_of(&c, &g));
    // The starter cannot answer; a no changes nothing; a second request then a yes does it.
    assert!(a.call("group_join_answer", &json!({"request": req, "approve": true})).is_err());
    call(&b, "group_join_answer", json!({"request": req, "approve": false}));
    wait("A shows the no", 60, || request_state(&a, &req, "rejected"));
    assert_eq!(group_of(&a, &g).unwrap()["members"], 3);
    let again = call(&a, "group_remove", json!({"group": g, "dev": c_id}));
    let req2 = again["request"].as_str().unwrap().to_string();
    assert_ne!(req, req2);
    wait("B lists the second", 60, || request_state(&b, &req2, "pending"));
    call(&b, "group_join_answer", json!({"request": req2, "approve": true}));
    wait("C drops the group", 120, || group_of(&c, &g).is_none());
    converged(&[(&a, "A"), (&b, "B")], &g, 4, 2);
    // Every remaining member's log: asked, approved by B, removed; and the removed device was told by whom.
    for (x, who) in [(&a, "A"), (&b, "B")] {
        wait(&format!("{who} logged the removal"), 60, || kinds_of(x, &g).iter().any(|k| k == "removed") && kinds_of(x, &g).iter().any(|k| k == "remove_approved"));
        let k = kinds_of(x, &g);
        assert!(k.iter().any(|k| k == "remove_requested") && k.iter().any(|k| k == "remove_approved") && k.iter().any(|k| k == "remove_rejected"), "{who}: {k:?}");
    }
    let gone = call(&c, "group_activity", json!({}))["activity"].as_array().unwrap().iter().find(|a| a["kind"] == "you_removed").cloned().expect("C is told it was removed");
    assert_eq!((gone["group_name"].as_str(), gone["data"]["by_name"].as_str()), (Some("Family"), Some("Desk")), "{gone}");
    for x in [a, b, c] {
        x.close();
    }
}

#[test]
fn a_removal_nobody_answers_expires_after_a_day_and_the_starter_is_told() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, [_, _, c_id]) = settled_family(tmp.path());
    let req = call(&a, "group_remove", json!({"group": g, "dev": c_id}))["request"].as_str().unwrap().to_string();
    wait("B lists it", 60, || request_state(&b, &req, "pending"));
    for x in [&a, &b] {
        skew(x, 23 * HOUR_MS);
    }
    std::thread::sleep(std::time::Duration::from_secs(2));
    assert!(request_state(&a, &req, "pending"), "still open after 23 hours");
    for x in [&a, &b] {
        skew(x, 24 * HOUR_MS + 60_000);
    }
    for (x, who) in [(&a, "A"), (&b, "B")] {
        wait(&format!("{who} expired it"), 30, || request_in(x, &req).is_none() && kinds_of(x, &g).iter().any(|k| k == "remove_expired"));
    }
    let late = call(&b, "group_join_answer", json!({"request": req, "approve": true}));
    assert_eq!(late["state"], "expired");
    assert_eq!(group_of(&a, &g).unwrap()["members"], 3);
    for x in [a, b, c] {
        x.close();
    }
}

#[test]
fn a_removal_with_nobody_else_to_ask_goes_through_at_once_and_everyone_is_told() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b) = (engine_on(&tmp.path().join("a"), "Desk", hub.clone()), engine_on(&tmp.path().join("b"), "Phone", hub));
    let (_, b_id) = link(&a, &b, "Desk", "Phone");
    let g = call(&a, "group_create", json!({"name": "Pair"}))["group"].as_str().unwrap().to_string();
    add(&a, &g, &b_id);
    wait("B holds the group", 60, || group_of(&b, &g).is_some_and(|y| y["members"] == 2));
    // Two members: nobody but the one removed could answer, so the removal is done now (the screen lock was the app's confirm).
    let done = call(&a, "group_remove", json!({"group": g, "dev": b_id}));
    assert_eq!(done["direct"], true, "{done}");
    assert_eq!(group_of(&a, &g).unwrap()["members"], 1);
    assert!(requests_of(&a).is_empty());
    // The group keeps its name and its log, which says who was removed.
    assert_eq!(group_of(&a, &g).unwrap()["name"], "Pair");
    let ka = kinds_of(&a, &g);
    assert!(ka.iter().any(|k| k == "removed") && !ka.iter().any(|k| k == "remove_requested"), "{ka:?}");
    // The removed device drops it and is told, with who did it.
    wait("B drops the group", 120, || group_of(&b, &g).is_none());
    wait("B is told", 30, || call(&b, "group_activity", json!({}))["activity"].as_array().unwrap().iter().any(|a| a["kind"] == "you_removed"));
    let gone = call(&b, "group_activity", json!({}))["activity"].as_array().unwrap().iter().find(|a| a["kind"] == "you_removed").cloned().unwrap();
    assert_eq!((gone["group_name"].as_str(), gone["data"]["by_name"].as_str()), (Some("Pair"), Some("Desk")), "{gone}");
    a.close();
    b.close();
}

#[test]
fn a_rename_in_a_group_of_two_waits_for_the_other_and_alone_it_goes_through() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b) = (engine_on(&tmp.path().join("a"), "Desk", hub.clone()), engine_on(&tmp.path().join("b"), "Phone", hub));
    let (_, b_id) = link(&a, &b, "Desk", "Phone");
    let g = call(&a, "group_create", json!({"name": "Pair"}))["group"].as_str().unwrap().to_string();
    // Alone: at once, and the log says so.
    let at_once = call(&a, "group_rename", json!({"group": g, "name": "Duo"}));
    assert_eq!(at_once["direct"], true, "{}", at_once);
    assert_eq!(group_of(&a, &g).unwrap()["name"], "Duo");
    assert!(kinds_of(&a, &g).iter().any(|k| k == "renamed"));
    add(&a, &g, &b_id);
    wait("B holds the group", 60, || group_of(&b, &g).is_some_and(|y| y["members"] == 2));
    // Two members: the other one is asked.
    let asked = call(&a, "group_rename", json!({"group": g, "name": "Pair again"}));
    assert_eq!(asked["pending"], true);
    let req = asked["request"].as_str().unwrap().to_string();
    assert_eq!(group_of(&a, &g).unwrap()["name"], "Duo");
    wait("B lists it", 60, || request_state(&b, &req, "pending"));
    call(&b, "group_join_answer", json!({"request": req, "approve": true}));
    for (x, who) in [(&a, "A"), (&b, "B")] {
        wait(&format!("{who} holds the new name"), 90, || group_of(x, &g).is_some_and(|y| y["name"] == "Pair again"));
    }
    // The same name asked again is no change.
    assert!(call(&a, "group_rename", json!({"group": g, "name": "Pair again"}))["pending"].is_null());
    a.close();
    b.close();
}

/// Three engines on a loopback Nearby link: A listens, B and D connect.
fn nearby_trio(tmp: &Path) -> (SyncEngine, SyncEngine, SyncEngine) {
    let port = common::free_port();
    let mk = |dir: std::path::PathBuf, name: &str, kind: &str, listen: Option<u16>, connect: Option<u16>| {
        lax(&dir);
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
    let b = mk(tmp.join("b"), "Phone", "phone", None, Some(port));
    let d = mk(tmp.join("d"), "Watch", "phone", None, Some(port));
    for e in [&a, &b, &d] {
        call(e, "pairing_open", json!({}));
    }
    (a, b, d)
}

/// A invites the Nearby device `who` to `g` and `joiner` taps Join; returns what `joiner`'s answer was.
fn invite_nearby_and_join(a: &SyncEngine, joiner: &SyncEngine, g: &str, who: &str) -> Value {
    let sent = call(a, "group_invite_nearby", json!({"group": g, "nearby_id": nearby_id(a, who)}));
    let invite = sent["invite"].as_str().unwrap().to_string();
    wait("the invite is listed", 30, || !invites_of(joiner).is_empty());
    std::thread::scope(|s| {
        let join = s.spawn(|| call(joiner, "group_answer", json!({"invite": invite, "join": true})));
        std::thread::sleep(std::time::Duration::from_secs(3));
        call(a, "group_invite_confirm", json!({"invite": invite}));
        join.join().unwrap()
    })
}

#[test]
fn a_nearby_add_is_asked_of_another_member_and_goes_in_alone() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, d) = nearby_trio(tmp.path());
    let g = call(&a, "group_create", json!({"name": "Family"}))["group"].as_str().unwrap().to_string();
    // Alone, A's tap puts B in.
    let first = invite_nearby_and_join(&a, &b, &g, "Phone");
    assert_eq!(first["group"], g.as_str(), "{first}");
    wait("A holds two", 30, || group_of(&a, &g).is_some_and(|x| x["members"] == 2));
    // With two members, adding D is asked of B (A started it and cannot answer).
    let second = invite_nearby_and_join(&a, &d, &g, "Watch");
    assert_eq!(second["pending"], true, "{second}");
    let req = second["request"].as_str().unwrap().to_string();
    assert_eq!(call(&d, "group_join_status", json!({"request": req}))["state"], "waiting");
    assert_eq!(group_of(&a, &g).unwrap()["members"], 2);
    wait("B lists it", 60, || request_state(&b, &req, "pending"));
    let r = request_in(&b, &req).unwrap();
    assert_eq!((r["kind"].as_str(), r["name"].as_str(), r["host_name"].as_str()), (Some("add"), Some("Watch"), Some("Desk")), "{r}");
    assert!(a.call("group_join_answer", &json!({"request": req, "approve": true})).is_err(), "the member that picked the device cannot approve it");
    call(&b, "group_join_answer", json!({"request": req, "approve": true}));
    wait("D is in", 120, || call(&d, "group_join_status", json!({"request": req}))["state"] == "joined");
    for (x, who) in [(&a, "A"), (&b, "B"), (&d, "D")] {
        wait(&format!("{who} holds three"), 60, || group_of(x, &g).is_some_and(|y| y["members"] == 3));
    }
    for (x, who) in [(&a, "A"), (&b, "B")] {
        wait(&format!("{who} logged it"), 30, || kinds_of(x, &g).iter().any(|k| k == "add_approved"));
        assert!(kinds_of(x, &g).iter().any(|k| k == "add_requested"), "{who}");
    }
    for x in [a, b, d] {
        x.close();
    }
}

// ---- location events: arrived, landed, stops ----

/// Two towns and one street address, for the detector.
/// The place lookup the tests use. It is one for the whole test run (the engine has one), so a test installs it and never takes it
/// away: the tests run at once, and one that took it away would leave another without its towns.
struct FakePlaces;

impl cache_sync::group_places::PlaceLookup for FakePlaces {
    fn town(&self, lat: f64, _lon: f64) -> Option<cache_sync::group_places::TownHit> {
        let (name, region) = if lat < 43.0 { ("Twin Falls", "ID") } else { ("Sioux Falls", "SD") };
        Some(cache_sync::group_places::TownHit { name: name.into(), region: Some(region.into()), km: 1.0, covered: true })
    }

    fn address(&self, lat: f64, _lon: f64, _max_m: f64) -> Option<String> {
        (lat > 43.0).then(|| "350 North Main Avenue, Sioux Falls".to_string())
    }
}

fn place_events(e: &SyncEngine, g: &str) -> Vec<Value> {
    call(e, "group_place_events", json!({"group": g}))["events"].as_array().unwrap().clone()
}

#[test]
fn a_member_that_shares_tells_the_others_it_arrived_and_where_it_stopped_and_one_that_does_not_share_tells_nothing() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, [a_id, b_id, _c_id]) = family(tmp.path());
    cache_sync::group_places::set_lookup(Some(std::sync::Arc::new(FakePlaces)));
    // A shares exactly with the group; B does not share at all (its detector never runs).
    call(&a, "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    let (home, far) = ((42.56, -114.46), (43.55, -96.73));
    let at = |e: &SyncEngine, ms: u64, p: (f64, f64)| {
        skew(e, ms);
        call(e, "group_report_position", json!({"lat": p.0, "lon": p.1, "acc": 8.0}));
    };
    let min = 60 * 1000;
    // At home for 20 minutes (settled; the first town says nothing), then 17 hours later in another town.
    at(&a, 0, home);
    at(&a, 20 * min, home);
    at(&b, 0, home);
    at(&b, 20 * min, home);
    let there = 20 * min + 17 * 3600 * 1000;
    at(&a, there, far);
    assert!(place_events(&a, &g).is_empty(), "nothing yet: it has not been 15 minutes");
    at(&a, there + 16 * min, far);
    // A keeps it, and B and C are told over the group path.
    for (e, who) in [(&a, "A"), (&b, "B"), (&c, "C")] {
        wait(&format!("{who} has the arrival"), 60, || place_events(e, &g).iter().any(|ev| ev["kind"] == "arrived"));
    }
    let arrived = place_events(&b, &g).into_iter().find(|ev| ev["kind"] == "arrived").unwrap();
    assert_eq!((arrived["town"].as_str(), arrived["region"].as_str(), arrived["dev"].as_str(), arrived["name"].as_str(), arrived["mine"].as_bool()), (Some("Sioux Falls"), Some("SD"), Some(a_id.as_str()), Some("Desk"), Some(false)));
    assert_eq!(place_events(&a, &g).iter().find(|ev| ev["kind"] == "arrived").unwrap()["mine"], true);
    // A stays on: one stop entry (an exact sharer: the nearest address), updated in place, never a second one.
    // (the app reports at least every 15 minutes while it shares; a longer silence starts the dwell again)
    for m in (31..=76).step_by(15) {
        at(&a, there + m * min, far);
    }
    wait("B has the stop", 60, || place_events(&b, &g).iter().any(|ev| ev["kind"] == "stop"));
    let stop = place_events(&b, &g).into_iter().find(|ev| ev["kind"] == "stop").unwrap();
    assert_eq!((stop["place"].as_str(), stop["closed"].as_bool(), stop["precision"].as_str()), (Some("350 North Main Avenue, Sioux Falls"), Some(false), Some("exact")));
    for m in (91..=121).step_by(15) {
        at(&a, there + m * min, far);
    }
    wait("the stop is updated in place on B", 60, || place_events(&b, &g).iter().any(|ev| ev["kind"] == "stop" && ev["id"] == stop["id"] && ev["until"] != stop["until"]));
    assert_eq!(place_events(&b, &g).iter().filter(|ev| ev["kind"] == "stop").count(), 1);
    // The switch is per group and per phone: on until turned off, kept.
    assert_eq!(call(&b, "group_place_settings", json!({"group": g}))["arrival_notices"], true);
    assert_eq!(call(&b, "group_place_settings", json!({"group": g, "arrival_notices": false}))["arrival_notices"], false);
    assert_eq!(call(&c, "group_place_settings", json!({"group": g}))["arrival_notices"], true);
    // What B would tell (it is not sharing): nothing, however long it stays, and "since" gives only what changed later.
    at(&b, there, far);
    at(&b, there + 3 * 3600 * 1000, far);
    assert!(place_events(&b, &g).iter().all(|ev| ev["dev"] != b_id.as_str()), "a phone that is not sharing makes no events");
    let seq = call(&b, "group_place_events", json!({"baseline": true}))["seq"].as_u64().unwrap();
    assert!(call(&b, "group_place_events", json!({"since": seq}))["events"].as_array().unwrap().is_empty());
    // A's own switch off: nothing new is worked out for the group.
    let before = place_events(&a, &g).len();
    call(&a, "group_set_location", json!({"group": g, "on": false}));
    at(&a, there + 6 * 3600 * 1000, home);
    at(&a, there + 8 * 3600 * 1000, home);
    assert_eq!(place_events(&a, &g).len(), before);
    a.close();
    b.close();
    c.close();
}

fn place_rows(e: &SyncEngine, g: &str) -> Vec<Value> {
    log_of(e, g).into_iter().filter(|a| a["kind"] == "place").collect()
}

#[test]
fn location_events_are_rows_of_the_activity_list_and_a_member_that_stops_sharing_closes_its_open_stop_for_everyone() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, _ids) = family(tmp.path());
    cache_sync::group_places::set_lookup(Some(std::sync::Arc::new(FakePlaces)));
    call(&a, "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    let far = (43.55, -96.73);
    let min = 60 * 1000;
    let at = |ms: u64| {
        skew(&a, ms);
        call(&a, "group_report_position", json!({"lat": far.0, "lon": far.1, "acc": 8.0}));
    };
    // A stays 100 minutes in one place, reporting every 15 minutes: an arrival and one stop.
    for m in (0..=100).step_by(15) {
        at(m * min);
    }
    wait("B has the stop", 60, || place_events(&b, &g).iter().any(|ev| ev["kind"] == "stop"));
    // The activity list of A, B and C has one row for the stop, whatever the number of updates.
    for (e, who) in [(&a, "A"), (&b, "B"), (&c, "C")] {
        wait(&format!("{who} lists the stop"), 60, || place_rows(e, &g).iter().any(|r| r["data"]["kind"] == "stop"));
        let rows = place_rows(e, &g);
        assert_eq!(rows.iter().filter(|r| r["data"]["kind"] == "stop").count(), 1, "{who}: {rows:?}");
        let stop = rows.iter().find(|r| r["data"]["kind"] == "stop").unwrap();
        assert_eq!((stop["data"]["closed"].as_bool(), stop["data"]["self"].as_bool()), (Some(false), Some(who == "A")), "{who}");
    }
    // A turns sharing off while the stop is open: B and C close it as "stopped sharing"; the rows stay one each.
    call(&a, "group_set_location", json!({"group": g, "on": false}));
    for (e, who) in [(&a, "A"), (&b, "B"), (&c, "C")] {
        wait(&format!("{who} sees the stop closed"), 60, || place_rows(e, &g).iter().any(|r| r["data"]["kind"] == "stop" && r["data"]["closed"] == true));
        let rows = place_rows(e, &g);
        assert_eq!(rows.iter().filter(|r| r["data"]["kind"] == "stop").count(), 1, "{who}: {rows:?}");
        let stop = rows.iter().find(|r| r["data"]["kind"] == "stop").unwrap();
        assert_eq!(stop["data"]["stopped"], true, "{who}: {stop}");
        assert!(place_events(e, &g).iter().any(|ev| ev["kind"] == "stop" && ev["closed"] == true && ev["stopped"] == true), "{who}");
    }
    // Pausing does the same: a new stop after sharing is on again, then paused for everyone.
    call(&a, "group_set_location", json!({"group": g, "on": true}));
    let later = 10 * 3600 * 1000;
    for m in (0..=100).step_by(15) {
        at(later + m * min);
    }
    wait("B has the second stop", 60, || place_events(&b, &g).iter().filter(|ev| ev["kind"] == "stop").count() == 2);
    call(&a, "group_pause_all", json!({"paused_until": u64::MAX}));
    wait("B sees the second stop closed", 60, || place_events(&b, &g).iter().filter(|ev| ev["kind"] == "stop" && ev["closed"] == true && ev["stopped"] == true).count() == 2);
    a.close();
    b.close();
    c.close();
}

#[test]
fn a_member_that_joins_later_hears_where_the_others_are_without_waiting_for_a_heartbeat() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, [a_id, b_id, c_id]) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    let es = [a, b, c];
    for e in es.iter().chain([&d]) {
        call(e, "test_group_beat", json!({"ms": R_MS, "fanout": 4}));
    }
    for e in &es {
        call(e, "group_set_location", json!({"group": g, "on": true, "precision": "approx"}));
    }
    for (i, e) in es.iter().enumerate() {
        let (la, lo) = place(i, 0.0);
        report(e, la, lo);
    }
    wait("the three list each other live", 60, || es.iter().enumerate().all(|(i, e)| [&a_id, &b_id, &c_id].iter().enumerate().filter(|(j, _)| *j != i).all(|(_, id)| row_of(e, &g, id).is_some_and(|r| r["state"] == "live"))));
    // Everything settles: nobody sends again until a place moves (or the fifteen-minute heartbeat).
    std::thread::sleep(std::time::Duration::from_secs(4 * R_MS / 1000));
    // D joins, and does not share. It is shown where all three are, long before any heartbeat.
    let code = call(&es[0], "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    join_by(&d, &es[0], &code);
    wait_dbg(
        "D lists A, B and C live",
        40,
        || [&a_id, &b_id, &c_id].iter().all(|id| row_of(&d, &g, id).is_some_and(|r| r["state"] == "live")),
        || format!("{:?}", rows(&d, &g)),
    );
    d.close();
    for e in es {
        e.close();
    }
}

// ---- what a device keeps across a restart, removed or left, and changes during a removal ----

#[test]
fn a_device_that_waits_for_a_yes_goes_on_waiting_after_a_restart_and_is_let_in() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub.clone());
    std::thread::sleep(std::time::Duration::from_secs(3));
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let r = call(&d, "group_join_code", json!({"code": code}));
    assert_eq!(r["pending"], true, "{r}");
    let req = r["request"].as_str().unwrap().to_string();
    // D is closed while it waits, and started again.
    d.close();
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub.clone());
    let listed = call(&d, "group_joining", json!({}))["joining"].as_array().unwrap().clone();
    assert_eq!(listed.len(), 1, "{listed:?}");
    assert_eq!((listed[0]["request"].as_str(), listed[0]["state"].as_str(), listed[0]["group_name"].as_str()), (Some(req.as_str()), Some("waiting"), Some("Family")), "{listed:?}");
    assert_eq!(call(&d, "group_join_status", json!({"request": req}))["state"], "waiting");
    // A member says yes: the restarted device is let in, and its own log starts with what happened.
    wait("the host lists the request", 60, || request_state(&a, &req, "pending"));
    call(&b, "group_join_answer", json!({"request": req, "approve": true}));
    wait("D is in", 90, || call(&d, "group_join_status", json!({"request": req}))["state"] == "joined");
    wait("D holds the group", 60, || group_of(&d, &g).is_some_and(|y| y["members"] == 4));
    assert_eq!(kinds_of(&d, &g), ["join_requested", "join_approved", "joined"]);
    // The request that let D in is listed as joined, with its group, even to a screen that never saw it waiting: after a restart too.
    let joined = |d: &SyncEngine| call(d, "group_joining", json!({}))["joining"].as_array().unwrap().clone();
    let listed = joined(&d);
    assert_eq!(listed.len(), 1, "{listed:?}");
    assert_eq!((listed[0]["request"].as_str(), listed[0]["state"].as_str(), listed[0]["group"].as_str()), (Some(req.as_str()), Some("joined"), Some(g.as_str())), "{listed:?}");
    d.close();
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    let listed = joined(&d);
    assert_eq!((listed.len(), listed[0]["state"].as_str(), listed[0]["group"].as_str()), (1, Some("joined"), Some(g.as_str())), "{listed:?}");
    assert_eq!(call(&d, "group_join_status", json!({"request": req}))["state"], "joined");
    call(&d, "group_join_dismiss", json!({"request": req}));
    assert!(joined(&d).is_empty(), "dismissed");
    assert!(group_of(&d, &g).is_some(), "and the group is kept");
    for x in [a, b, c, d] {
        x.close();
    }
}

#[test]
fn a_no_and_a_time_out_are_still_there_after_a_restart_until_dismissed() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub.clone());
    std::thread::sleep(std::time::Duration::from_secs(3));
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let req = call(&d, "group_join_code", json!({"code": code}))["request"].as_str().unwrap().to_string();
    wait("the host lists the request", 60, || request_state(&a, &req, "pending"));
    call(&a, "group_join_answer", json!({"request": req, "approve": false}));
    wait("D is told no", 60, || call(&d, "group_join_status", json!({"request": req}))["state"] == "rejected");
    d.close();
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    let listed = call(&d, "group_joining", json!({}))["joining"].as_array().unwrap().clone();
    assert_eq!((listed.len(), listed[0]["state"].as_str()), (1, Some("rejected")), "{listed:?}");
    assert_eq!(call(&d, "group_join_status", json!({"request": req}))["state"], "rejected");
    call(&d, "group_join_dismiss", json!({"request": req}));
    assert!(call(&d, "group_joining", json!({}))["joining"].as_array().unwrap().is_empty());
    for x in [a, b, c, d] {
        x.close();
    }
}


#[test]
fn a_request_that_was_yes_leaves_no_card_after_the_device_leaves_also_after_a_restart() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub.clone());
    std::thread::sleep(std::time::Duration::from_secs(3));
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let req = call(&d, "group_join_code", json!({"code": code}))["request"].as_str().unwrap().to_string();
    wait("the host lists the request", 60, || request_state(&a, &req, "pending"));
    wait("B lists the request", 60, || request_state(&b, &req, "pending"));
    call(&b, "group_join_answer", json!({"request": req, "approve": true}));
    wait("D is in", 90, || call(&d, "group_join_status", json!({"request": req}))["state"] == "joined");
    wait("D holds the group", 60, || group_of(&d, &g).is_some_and(|y| y["members"] == 4));
    let listed = |e: &SyncEngine| call(e, "group_joining", json!({}))["joining"].as_array().unwrap().clone();
    // Listed as joined while D holds the group (see `group_joining`), and gone with the group.
    let held = listed(&d);
    assert_eq!((held.len(), held[0]["state"].as_str(), held[0]["group"].as_str()), (1, Some("joined"), Some(g.as_str())), "{held:?}");
    call(&d, "group_leave", json!({"group": g}));
    assert!(group_of(&d, &g).is_none());
    assert!(listed(&d).is_empty(), "{:?}", listed(&d));
    // The other members go on: the card does not come back while another member leaves, either.
    call(&c, "group_leave", json!({"group": g}));
    std::thread::sleep(std::time::Duration::from_secs(3));
    assert!(listed(&d).is_empty());
    d.close();
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    std::thread::sleep(std::time::Duration::from_secs(3));
    assert!(listed(&d).is_empty(), "{:?}", listed(&d));
    for x in [a, b, c, d] {
        x.close();
    }
}

#[test]
fn a_waiting_request_can_be_cancelled_and_is_not_asked_again_also_after_a_restart() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub.clone());
    std::thread::sleep(std::time::Duration::from_secs(3));
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let req = call(&d, "group_join_code", json!({"code": code}))["request"].as_str().unwrap().to_string();
    wait("the host lists the request", 60, || request_state(&a, &req, "pending"));
    assert_eq!(call(&d, "group_joining", json!({}))["joining"].as_array().unwrap().len(), 1);
    call(&d, "group_join_dismiss", json!({"request": req}));
    assert!(call(&d, "group_joining", json!({}))["joining"].as_array().unwrap().is_empty());
    d.close();
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    assert!(call(&d, "group_joining", json!({}))["joining"].as_array().unwrap().is_empty());
    // A yes that comes after the cancel does not make the device ask again: it stays out of the group.
    wait("B lists the request", 60, || request_state(&b, &req, "pending"));
    call(&b, "group_join_answer", json!({"request": req, "approve": true}));
    std::thread::sleep(std::time::Duration::from_secs(8));
    assert!(group_of(&d, &g).is_none());
    assert!(call(&d, "group_joining", json!({}))["joining"].as_array().unwrap().is_empty());
    for x in [a, b, c, d] {
        x.close();
    }
}
#[test]
fn the_removed_notice_is_kept_across_a_restart_and_listed_once() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, d, g) = family_and_dancer_on(tmp.path(), hub.clone());
    call(&b, "test_group_remove_now", json!({"group": g, "dev": id_of(&d)}));
    let gone = |e: &SyncEngine| call(e, "group_activity", json!({}))["activity"].as_array().unwrap().iter().filter(|a| a["kind"] == "you_removed").cloned().collect::<Vec<_>>();
    wait("D drops the group and records its removal", 120, || group_of(&d, &g).is_none() && !gone(&d).is_empty());
    assert_eq!(gone(&d).len(), 1);
    d.close();
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    let after = gone(&d);
    assert_eq!(after.len(), 1, "{after:?}");
    assert_eq!((after[0]["group_name"].as_str(), after[0]["data"]["by"].as_str()), (Some("Family"), Some(id_of(&b).as_str())), "{after:?}");
    for x in [a, b, c, d] {
        x.close();
    }
}

#[test]
fn a_member_that_only_learns_of_a_removal_from_its_roster_still_logs_removed() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, [a_id, _, c_id]) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    let bfile = tmp.path().join("b/groups.json");
    let before = std::fs::read(&bfile).unwrap();
    call(&a, "test_group_remove_now", json!({"group": g, "dev": c_id}));
    wait("C drops the group", 120, || group_of(&c, &g).is_none());
    wait("B logged the removal", 60, || kinds_of(&b, &g).iter().any(|k| k == "removed"));
    // B is put back to what it knew before and started again: it learns of the removal only from A's roster (nobody told it, and it
    // has no hint in memory).
    b.close();
    std::fs::write(&bfile, before).unwrap();
    let b = engine_on(&tmp.path().join("b"), "Phone", hub);
    assert_eq!(group_of(&b, &g).unwrap()["members"], 3);
    wait("B learns of the removal", 120, || group_of(&b, &g).is_some_and(|y| y["members"] == 2));
    wait("B logged C going", 60, || kinds_of(&b, &g).iter().any(|k| k == "removed" || k == "left"));
    let k = kinds_of(&b, &g);
    assert!(k.iter().any(|k| k == "removed") && !k.iter().any(|k| k == "left"), "{k:?}");
    let line = log_of(&b, &g).into_iter().find(|l| l["kind"] == "removed").unwrap();
    assert_eq!((line["data"]["dev"].as_str(), line["data"]["by"].as_str()), (Some(c_id.as_str()), Some(a_id.as_str())), "{line}");
    for x in [a, b, c] {
        x.close();
    }
}

#[test]
fn a_rename_and_a_join_request_arriving_while_a_removal_is_open_end_on_one_roster() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, [a_id, b_id, c_id]) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    std::thread::sleep(std::time::Duration::from_secs(3));
    // A asks to remove C; B asks to rename; D asks to join; all three are open together.
    let rm = call(&a, "group_remove", json!({"group": g, "dev": c_id}))["request"].as_str().unwrap().to_string();
    let rn = call(&b, "group_rename", json!({"group": g, "name": "Trip"}))["request"].as_str().unwrap().to_string();
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let jn = call(&d, "group_join_code", json!({"code": code}))["request"].as_str().unwrap().to_string();
    wait("B lists the removal", 60, || request_state(&b, &rm, "pending"));
    wait("A lists the rename", 60, || request_state(&a, &rn, "pending"));
    wait("A lists the join", 60, || request_state(&a, &jn, "pending"));
    // The answers go at once.
    std::thread::scope(|s| {
        s.spawn(|| call(&b, "group_join_answer", json!({"request": rm, "approve": true})));
        s.spawn(|| call(&a, "group_join_answer", json!({"request": rn, "approve": true})));
        s.spawn(|| call(&a, "group_join_answer", json!({"request": jn, "approve": true})));
    });
    wait("C drops the group", 120, || group_of(&c, &g).is_none());
    wait("D is in", 120, || call(&d, "group_join_status", json!({"request": jn}))["state"] == "joined");
    // One roster on A, B and D: C is out, D is in, and the name that was approved stands.
    wait("one roster", 180, || {
        let heads: Vec<Value> = [&a, &b, &d].iter().filter_map(|e| call(e, "test_group_chain", json!({"group": g}))["rosters"].as_array().and_then(|r| r.last().cloned())).collect();
        heads.len() == 3 && heads[0] == heads[1] && heads[1] == heads[2]
    });
    let mut names: Vec<String> = Vec::new();
    for (x, who) in [(&a, "A"), (&b, "B"), (&d, "D")] {
        let h = head(x, &g);
        let devs: Vec<&str> = h["members"].as_array().unwrap().iter().map(|m| m["dev"].as_str().unwrap()).collect();
        assert!(devs.contains(&a_id.as_str()) && devs.contains(&b_id.as_str()) && devs.contains(&id_of(&d).as_str()) && !devs.contains(&c_id.as_str()), "{who}: {devs:?}");
        names.push(h["name"].as_str().unwrap().to_string());
    }
    // The name is one name on all three (an approved rename that met the removal at the same moment may be the one that was dropped).
    assert!(names.iter().all(|n| *n == names[0]) && (names[0] == "Trip" || names[0] == "Family"), "{names:?}");
    for x in [a, b, c, d] {
        x.close();
    }
}

// ---- Security fixes (independent review, 2026-12-12) ----

/// The engines in `tmp` named `who` (their folders) check every roster change for its approvals again (see [`lax`]).
fn strict(tmp: &Path, who: &[&str]) {
    for w in who {
        let _ = std::fs::remove_file(tmp.join(w).join("group-approvals-lax"));
    }
}

fn dest_of(e: &SyncEngine) -> String {
    call(e, "test_group_dest", json!({}))["dest"].as_str().expect("a group destination").to_string()
}

/// A joined device that is removed cannot take the group back by asking again with its old (approved) request, and no other device
/// can use that request either: the poll only reads, and gives the group only to the device it was made for while that membership
/// stands.
#[test]
fn a_removed_device_cannot_come_back_with_its_old_approved_request_and_nobody_else_can_use_it() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp.path(), hub.clone());
    let e = engine_on(&tmp.path().join("e"), "Stranger", hub.clone());
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    std::thread::sleep(std::time::Duration::from_secs(3));
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let req = call(&d, "group_join_code", json!({"code": code}))["request"].as_str().unwrap().to_string();
    wait("C lists the request", 60, || request_state(&c, &req, "pending"));
    call(&c, "group_join_answer", json!({"request": req, "approve": true}));
    wait("D is in", 90, || group_of(&d, &g).is_some_and(|x| x["members"] == 4));
    let host = dest_of(&a);
    // Another device asks with D's request id (every member saw it): it is given nothing, and nothing changes.
    let other = call(&e, "test_group_join_poll", json!({"dest": host, "request": req}));
    assert!(other.get("key").is_none() && other.get("rosters").is_none(), "{other}");
    // A removes D.
    call(&a, "test_group_remove_now", json!({"group": g, "dev": id_of(&d)}));
    wait("D dropped the group", 90, || group_of(&d, &g).is_none());
    // D asks again with its old request: it is told the request is over, and is not let back in.
    let again = call(&d, "test_group_join_poll", json!({"dest": host, "request": req}));
    assert_eq!(again["expired"], true, "{again}");
    assert!(again.get("key").is_none(), "{again}");
    std::thread::sleep(std::time::Duration::from_secs(5));
    assert_eq!(group_of(&a, &g).unwrap()["members"], 3, "D is not let back in");
    assert!(group_of(&d, &g).is_none());
    for x in [a, b, c, d, e] {
        x.close();
    }
}

/// A Cache from before join requests were signed is told to update: an unsigned request could be sent by anyone that knows the device's
/// public id (it is in every roster).
#[test]
fn an_unsigned_join_request_is_told_to_update_cache() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, d, g, _hub) = admin_and_stranger(tmp.path());
    std::fs::write(tmp.path().join("d/group-join-unsigned"), "").unwrap();
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let err = d.call("group_join_code", &json!({"code": code})).unwrap_err().to_string();
    assert!(err.contains("Update Cache on this device to join this group"), "{err}");
    assert!(requests_of(&a).is_empty(), "nothing was asked");
    // The same device, signing its request, asks as usual.
    std::fs::remove_file(tmp.path().join("d/group-join-unsigned")).unwrap();
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    assert_eq!(call(&d, "group_join_code", json!({"code": code}))["pending"], true);
    a.close();
    d.close();
}

/// An answer to a request is used only for the group the request is in: a member of another group cannot answer it by naming its own.
#[test]
fn an_answer_that_names_another_group_is_not_used() {
    let tmp = tempfile::tempdir().unwrap();
    let port = common::free_port();
    let _hub = common::rnsd::server(port, None);
    let at = format!("127.0.0.1:{port}");
    let (a, d, x) = (engine_on(&tmp.path().join("a"), "Desk", at.clone()), engine_on(&tmp.path().join("d"), "Dancer", at.clone()), engine_on(&tmp.path().join("x"), "Other", at));
    let (a_id, x_id) = link(&a, &x, "Desk", "Other");
    let g1 = call(&a, "group_create", json!({"name": "Family"}))["group"].as_str().unwrap().to_string();
    let g2 = call(&a, "group_create", json!({"name": "Work"}))["group"].as_str().unwrap().to_string();
    add(&a, &g2, &x_id);
    wait("X holds Work", 60, || group_of(&x, &g2).is_some());
    std::thread::sleep(std::time::Duration::from_secs(3));
    let code = call(&a, "group_invite_code", json!({"group": g1}))["code"].as_str().unwrap().to_string();
    let req = call(&d, "group_join_code", json!({"code": code}))["request"].as_str().unwrap().to_string();
    // X (in Work, not in Family) says yes to D's Family request, naming Work.
    let sent = call(&x, "test_group_raw", json!({"peer": a_id, "path": "/cache/group/req", "body": {"group": g2, "req": req, "op": "answer", "approve": true}}));
    assert_eq!(sent["ok"], true, "{sent}");
    std::thread::sleep(std::time::Duration::from_secs(5));
    assert!(request_state(&a, &req, "pending"), "{:?}", request_in(&a, &req));
    assert_eq!(group_of(&a, &g1).unwrap()["members"], 1, "D was not let in");
    assert_eq!(call(&d, "group_join_status", json!({"request": req}))["state"], "waiting");
    for e in [a, d, x] {
        e.close();
    }
}

/// Adding a linked device asks it first: it gets an invite it says yes to on its own screen (no words to compare: the devices are
/// linked), and then another member approves, as for any add. Nothing is added before both.
#[test]
fn a_linked_device_is_invited_says_yes_itself_and_another_member_approves() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp.path(), hub.clone());
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    let (_, d_id) = link(&a, &d, "Desk", "Dancer");
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    let mut sent = Value::Null;
    wait("the invite reached D", 60, || match a.call("group_add_linked", &json!({"group": g, "peer": d_id})) {
        Ok(v) => {
            sent = v;
            true
        }
        Err(_) => false,
    });
    assert_eq!(sent["pending"], true, "{sent}");
    let invite = sent["invite"].as_str().unwrap().to_string();
    wait("D lists the invite", 30, || !invites_of(&d).is_empty());
    let i = invites_of(&d).remove(0);
    assert_eq!((i["linked"].as_bool(), i["invite"].as_str(), i["name"].as_str()), (Some(true), Some(invite.as_str()), Some("Family")), "{i}");
    assert_eq!(i["words"], json!([]));
    assert!(group_of(&d, &g).is_none(), "nothing is added before D says yes");
    assert_eq!(group_of(&a, &g).unwrap()["members"], 3);
    // D says yes: an add request, asked of the members other than A.
    let asked = call(&d, "group_answer", json!({"invite": invite, "join": true}));
    assert_eq!(asked["pending"], true, "{asked}");
    let req = asked["request"].as_str().unwrap().to_string();
    wait("B lists the add", 60, || request_state(&b, &req, "pending"));
    assert_eq!(request_in(&b, &req).unwrap()["kind"], "add");
    assert!(group_of(&d, &g).is_none());
    call(&b, "group_join_answer", json!({"request": req, "approve": true}));
    wait("D is in", 90, || group_of(&d, &g).is_some_and(|x| x["members"] == 4));
    for x in [a, b, c, d] {
        x.close();
    }
}

/// Every member checks that a change it is given was approved by another member: a change one member signed alone (as an older Cache,
/// or a member that skips the asking, could) is not adopted, while a rename, a join and a removal that were approved are.
#[test]
fn a_change_one_member_signed_alone_is_not_adopted_and_approved_changes_are() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, [_, _, c_id]) = family_on(tmp.path(), hub.clone());
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    strict(tmp.path(), &["a", "b", "c", "d"]);
    // A rename asked by A and approved by B reaches C, which checks B's approval.
    let req = call(&a, "group_rename", json!({"group": g, "name": "Trip"}))["request"].as_str().unwrap().to_string();
    wait("B lists the rename", 60, || request_state(&b, &req, "pending"));
    call(&b, "group_join_answer", json!({"request": req, "approve": true}));
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C")] {
        wait(&format!("{who} holds Trip"), 90, || group_of(x, &g).is_some_and(|y| y["name"] == "Trip"));
    }
    // A code's joiner let in by the member that gave the code: the others take it in.
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let jr = call(&d, "group_join_code", json!({"code": code}))["request"].as_str().unwrap().to_string();
    wait("A lists the join", 60, || request_state(&a, &jr, "pending"));
    call(&a, "group_join_answer", json!({"request": jr, "approve": true}));
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C"), (&d, "D")] {
        wait(&format!("{who} holds four"), 90, || group_of(x, &g).is_some_and(|y| y["members"] == 4));
    }
    // A removal asked by A and approved by D reaches B and C.
    let rr = call(&a, "group_remove", json!({"group": g, "dev": c_id}))["request"].as_str().unwrap().to_string();
    wait("D lists the removal", 60, || request_state(&d, &rr, "pending"));
    call(&d, "group_join_answer", json!({"request": rr, "approve": true}));
    for (x, who) in [(&a, "A"), (&b, "B"), (&d, "D")] {
        wait(&format!("{who} holds three"), 90, || group_of(x, &g).is_some_and(|y| y["members"] == 3));
    }
    wait("C dropped the group", 90, || group_of(&c, &g).is_none());
    // A renames the group on its own: B and D do not take it.
    let v = group_of(&a, &g).unwrap()["version"].as_u64().unwrap();
    call(&a, "test_group_rename_now", json!({"group": g, "name": "Mine"}));
    assert_eq!(group_of(&a, &g).unwrap()["version"], v + 1);
    std::thread::sleep(std::time::Duration::from_secs(20));
    for (x, who) in [(&b, "B"), (&d, "D")] {
        let y = group_of(x, &g).unwrap();
        assert_eq!((y["name"].as_str(), y["version"].as_u64()), (Some("Trip"), Some(v)), "{who}: {y}");
    }
    for x in [a, b, c, d] {
        x.close();
    }
}

/// A, B and C in "Family" on a hub of their own, beating fast.
fn beating_family(tmp: &Path) -> (SyncEngine, SyncEngine, SyncEngine, String, [String; 3]) {
    let (a, b, c, g, ids) = family_on(tmp, private_hub());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    for e in [&a, &b, &c] {
        call(e, "test_group_beat", json!({"ms": R_MS, "fanout": 4}));
    }
    (a, b, c, g, ids)
}

/// Sharing while Cache is closed is the person's choice for each group: a fix taken in the background reaches only a group given it.
#[test]
fn a_fix_taken_while_cache_is_closed_reaches_only_a_group_given_sharing_in_the_background() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, [a_id, _, _]) = beating_family(tmp.path());
    call(&a, "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    assert_eq!(group_of(&a, &g).unwrap()["location"]["background"], false, "off until chosen");
    let near = |r: &Value, p: (f64, f64)| (r["lat"].as_f64().unwrap_or(0.0) - p.0).abs() < 1e-4 && (r["lon"].as_f64().unwrap_or(0.0) - p.1).abs() < 1e-4;
    let (open, closed) = ((43.61, -116.20), (43.71, -116.30));
    report(&a, open.0, open.1);
    wait("B sees A where Cache was open", 30, || row_of(&b, &g, &a_id).is_some_and(|r| r["state"] == "live" && near(&r, open)));
    // Cache is closed: the background fix is not told to the group, and A's own row says what the group is shown.
    // Use a later reading so the two locations have distinct timestamps on the seconds-resolution wire.
    for e in [&a, &b, &c] {
        skew(e, 40_000);
    }
    call(&a, "group_report_position", json!({"lat": closed.0, "lon": closed.1, "acc": 6.0, "background": true}));
    std::thread::sleep(std::time::Duration::from_millis(5 * R_MS));
    assert!(row_of(&b, &g, &a_id).is_some_and(|r| near(&r, open)), "{:?}", row_of(&b, &g, &a_id));
    assert!(row_of(&a, &g, &a_id).is_some_and(|r| near(&r, open)));
    // The person gives this group sharing while Cache is closed: the latest fix is told.
    let set = call(&a, "group_set_location", json!({"group": g, "background": true}));
    assert_eq!(set["location"]["background"], true, "{set}");
    wait("B sees A where Cache was closed", 30, || row_of(&b, &g, &a_id).is_some_and(|r| near(&r, closed)));
    assert_eq!(group_of(&a, &g).unwrap()["location"]["background"], true);
    for x in [a, b, c] {
        x.close();
    }
}

/// Groups turned off on a device: nothing is shared with any group, fixes are not taken, the members see it as off, and it stays off
/// across a restart (each group's own choice is kept for when it is on again).
#[test]
fn turning_groups_off_stops_all_sharing_and_lasts_a_restart() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, [a_id, _, _]) = beating_family(tmp.path());
    call(&a, "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    report(&a, 43.61, -116.20);
    wait("B sees A live", 30, || row_of(&b, &g, &a_id).is_some_and(|r| r["state"] == "live"));
    assert_eq!(call(&a, "status", json!({}))["groups_off"], false);
    assert_eq!(call(&a, "groups_set_enabled", json!({"on": false})), json!({"ok": true, "off": true}));
    assert_eq!(call(&a, "status", json!({}))["groups_off"], true);
    assert_eq!(group_of(&a, &g).unwrap()["location"]["state"], "off");
    assert_eq!(call(&a, "groups", json!({}))["off"], true);
    assert_eq!(call(&a, "group_report_position", json!({"lat": 43.7, "lon": -116.3, "acc": 6.0})), json!({"ok": true, "ignored": "groups_off"}));
    wait("B sees A off", 30, || row_of(&b, &g, &a_id).is_some_and(|r| r["state"] == "off"));
    a.close();
    // After a restart (here without Reticulum, where it can still be turned on and off) it is still off.
    let cfg: Config = serde_json::from_value(json!({"dir": tmp.path().join("a"), "name": "Desk", "reticulum": false, "interval_secs": 5, "reserve_bytes": 0})).unwrap();
    let a = SyncEngine::open(cfg).unwrap();
    assert_eq!(call(&a, "status", json!({}))["groups_off"], true, "still off after a restart");
    assert_eq!(call(&a, "groups_set_enabled", json!({"on": true})), json!({"ok": true, "off": false}));
    assert_eq!(call(&a, "status", json!({}))["groups_off"], false);
    a.close();
    for x in [b, c] {
        x.close();
    }
}

#[test]
fn joining_enables_groups_with_previous_location_paused_atomically_and_across_restart() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("a");
    let hub = private_hub();
    let (a, b, c, g, [a_id, _, _]) = family_on(tmp.path(), hub.clone());
    for e in [&a, &b] {
        call(e, "test_group_beat", json!({"ms": R_MS, "fanout": 4}));
    }
    call(&a, "group_set_location", json!({"group": g, "on": true, "precision": "exact", "background": true}));
    report(&a, 43.61, -116.20);
    wait("B sees A live", 30, || row_of(&b, &g, &a_id).is_some_and(|r| r["state"] == "live"));
    call(&a, "groups_set_enabled", json!({"on": false}));
    wait("B sees A off", 30, || row_of(&b, &g, &a_id).is_some_and(|r| r["state"] == "off"));
    let global = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs() + 3600;
    call(&a, "group_pause_all", json!({"paused_until": global}));
    call(&a, "groups_set_hold", json!({"hold": true}));
    assert!(a.call("groups_enable_for_join", &json!({})).is_err());
    call(&a, "groups_set_hold", json!({"hold": false}));
    std::fs::create_dir(dir.join("groups.tmp")).unwrap();
    assert!(a.call("groups_enable_for_join", &json!({})).is_err());
    assert_eq!(call(&a, "status", json!({}))["groups_off"], true);
    std::fs::remove_dir(dir.join("groups.tmp")).unwrap();
    assert_eq!(call(&a, "groups_enable_for_join", json!({})), json!({"ok": true, "off": false}));
    let disk = cache_groups::store::Saved::load(&dir.join("groups.json")).unwrap();
    assert_eq!(disk.paused_until, Some(global));
    assert!(disk.groups[0].location.on && disk.groups[0].location.background);
    assert_eq!(disk.groups[0].location.precision, cache_groups::store::Precision::Exact);
    assert_eq!(disk.groups[0].location.paused_until, Some(u64::MAX));
    assert!(!disk.off);
    report(&a, 43.7, -116.3);
    wait("B sees A paused without coordinates", 30, || row_of(&b, &g, &a_id).is_some_and(|r| r["state"] == "paused" && r["lat"].is_null()));
    a.close();
    let a = engine_on(&dir, "Desk", hub);
    call(&a, "test_group_beat", json!({"ms": R_MS, "fanout": 4}));
    assert_eq!(call(&a, "status", json!({}))["groups_off"], false);
    // Clearing only the global pause still cannot resume this feed after restart.
    call(&a, "group_pause_all", json!({"paused_until": null}));
    call(&a, "group_report_position", json!({"lat": 43.8, "lon": -116.4, "acc": 6.0, "background": true}));
    assert_eq!(group_of(&a, &g).unwrap()["location"]["state"], "paused");
    std::thread::sleep(std::time::Duration::from_millis(5 * R_MS));
    assert!(row_of(&b, &g, &a_id).is_some_and(|r| r["state"] == "paused" && r["lat"].is_null()));
    for e in [a, b, c] {
        e.close();
    }
}


/// A location event waiting for a member that was away is told as the sharer shares now: no finer than the grid after a switch to
/// Approximate, and not at all after sharing was turned off (an ended stop is still closed, by its id, without its place).
#[test]
fn a_location_event_waiting_for_a_member_follows_what_the_sharer_shares_now() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, _) = family(tmp.path());
    wait("C holds the group", 60, || group_of(&c, &g).is_some_and(|y| y["version"] == 3));
    c.close();
    cache_sync::group_places::set_lookup(Some(std::sync::Arc::new(FakePlaces)));
    call(&a, "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    let (home, far) = ((42.56, -114.46), (43.55, -96.73));
    let min = 60 * 1000;
    let at = |ms: u64, p: (f64, f64)| {
        skew(&a, ms);
        call(&a, "group_report_position", json!({"lat": p.0, "lon": p.1, "acc": 8.0}));
    };
    at(0, home);
    at(20 * min, home);
    let there = 20 * min + 17 * 3600 * 1000;
    for m in (0..=76).step_by(15) {
        at(there + m * min, far);
    }
    at(there + 77 * min, far);
    // B was there: the exact stop.
    wait("B has the stop", 60, || place_events(&b, &g).iter().any(|ev| ev["kind"] == "stop"));
    assert_eq!(place_events(&b, &g).into_iter().find(|ev| ev["kind"] == "stop").unwrap()["precision"], "exact");
    // A shares Approximately now; C comes back and is told the stop and the arrival as an Approximate sharer tells them.
    call(&a, "group_set_location", json!({"group": g, "precision": "approx"}));
    let c = engine(&tmp.path().join("c"), "Tablet");
    skew(&a, there + 3 * 3600 * 1000);
    wait("C has the stop", 120, || place_events(&c, &g).iter().any(|ev| ev["kind"] == "stop"));
    let stop = place_events(&c, &g).into_iter().find(|ev| ev["kind"] == "stop").unwrap();
    assert_eq!((stop["precision"].as_str(), stop["place"].as_str()), (Some("approx"), Some("a stop in Sioux Falls")), "{stop}");
    assert!((stop["lat"].as_f64().unwrap() - far.0).abs() > 1e-5 || (stop["lon"].as_f64().unwrap() - far.1).abs() > 1e-5, "{stop}");
    wait("C has the arrival", 60, || place_events(&c, &g).iter().any(|ev| ev["kind"] == "arrived"));
    assert_eq!(place_events(&c, &g).into_iter().find(|ev| ev["kind"] == "arrived").unwrap()["precision"], "approx");
    // C is away again; A goes home (the stop ends, an arrival in Twin Falls), then turns sharing off before C is back.
    c.close();
    let back = there + 20 * 3600 * 1000;
    at(back, home);
    at(back + 16 * min, home);
    wait("B has the arrival home", 60, || place_events(&b, &g).iter().any(|ev| ev["kind"] == "arrived" && ev["town"] == "Twin Falls"));
    call(&a, "group_set_location", json!({"group": g, "on": false}));
    let c = engine(&tmp.path().join("c"), "Tablet");
    skew(&a, back + 3 * 3600 * 1000);
    wait("C sees the stop closed", 120, || place_events(&c, &g).iter().any(|ev| ev["kind"] == "stop" && ev["closed"] == true));
    let stop = place_events(&c, &g).into_iter().find(|ev| ev["kind"] == "stop").unwrap();
    assert_eq!(stop["place"], "a stop in Sioux Falls", "the close keeps the place C was told: {stop}");
    std::thread::sleep(std::time::Duration::from_secs(5));
    assert!(place_events(&c, &g).iter().all(|ev| ev["town"] != "Twin Falls"), "nothing new is told after sharing was turned off");
    for x in [a, b, c] {
        x.close();
    }
}

/// A member's place can be passed on by another member only with the signature of the member it is about: a record passed on with it
/// is shown; one passed on without it (as an older Cache passes them), with a forged one, or changed after it was signed (an off record
/// made to say more) is not.
#[test]
fn a_place_passed_on_by_another_member_is_taken_only_with_its_members_signature() {
    use cache_groups::bundle::{encode, encode_signed, member_tag, sign_record, Header, Record};
    use cache_groups::position::{rel_time, Position};
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, [a_id, _, c_id]) = beating_family(tmp.path());
    let about: cache_store::keys::PublicKey = a_id.parse().unwrap();
    let gid: [u8; 16] = data_encoding::HEXLOWER.decode(g.as_bytes()).unwrap().try_into().unwrap();
    wait("B lists A as off", 30, || row_of(&b, &g, &a_id).is_some_and(|r| r["state"] == "off"));
    std::thread::sleep(std::time::Duration::from_millis(2 * R_MS));
    let take = |payload: &[u8]| call(&b, "test_group_take", json!({"from": c_id, "payload": data_encoding::HEXLOWER.encode(payload)}));
    let live = || row_of(&b, &g, &a_id).is_some_and(|r| r["state"] == "live");
    let header = Header { flags: 0, group: cache_groups::tag(&gid), roster_version: 3, epoch: 0 };
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs();
    let rec = Record { tag: member_tag(&about), pos: Position::sharing(436_000_000, -1_162_000_000, rel_time(now).unwrap(), 3, cache_groups::Precision::Exact) };
    // C passes on a record about A without a signature, and with one C made up: neither is taken.
    take(&encode(&header, &[rec]).unwrap());
    let forger = cache_store::keys::SecretKey::generate();
    take(&encode_signed(&header, &[(rec, sign_record(&forger, &gid, &rec))]).unwrap());
    std::thread::sleep(std::time::Duration::from_millis(500));
    assert!(!live(), "{:?}", row_of(&b, &g, &a_id));
    // A's own signed record, passed on by C: taken, and shown where A is.
    let signed = call(&a, "test_group_signed_record", json!({"group": g, "lat": 43.61, "lon": -116.2}))["payload"].as_str().unwrap().to_string();
    take(&data_encoding::HEXLOWER.decode(signed.as_bytes()).unwrap());
    assert!(live(), "{:?}", row_of(&b, &g, &a_id));
    assert!((row_of(&b, &g, &a_id).unwrap()["lat"].as_f64().unwrap() - 43.61).abs() < 1e-6);
    // A's off record, a little later, changed by C to say A shares (the state bits): refused; as A signed it: taken.
    skew(&a, 20_000);
    let off = call(&a, "test_group_signed_record", json!({"group": g, "state": "off"}))["payload"].as_str().unwrap().to_string();
    let off = data_encoding::HEXLOWER.decode(off.as_bytes()).unwrap();
    let mut tampered = off.clone();
    tampered[15 + 4 + 12] ^= 0x40;
    take(&tampered);
    std::thread::sleep(std::time::Duration::from_millis(500));
    assert!((row_of(&b, &g, &a_id).unwrap()["lat"].as_f64().unwrap() - 43.61).abs() < 1e-6, "the changed record was not taken");
    take(&off);
    assert_eq!(row_of(&b, &g, &a_id).unwrap()["state"], "off");
    for x in [a, b, c] {
        x.close();
    }
}

/// A device removed while it was away, and away longer than its farewell is owed (7 days), learns of it when it comes back and asks a
/// member for the rosters; and what it is told (then, or in a farewell) goes only up to its removal: never a later name or member.
#[test]
fn a_device_removed_while_away_for_weeks_learns_it_on_return_and_is_told_nothing_that_came_later() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, d, g) = family_and_dancer_on(tmp.path(), hub.clone());
    let d_id = id_of(&d);
    d.close();
    call(&a, "test_group_remove_now", json!({"group": g, "dev": d_id}));
    converged(&[(&a, "A"), (&b, "B"), (&c, "C")], &g, 5, 3);
    // After the removal, the group gets a new name.
    call(&a, "test_group_rename_now", json!({"group": g, "name": "Later name"}));
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C")] {
        wait(&format!("{who} holds version 6"), 60, || group_of(x, &g).is_some_and(|y| y["version"] == 6));
    }
    // What D would be told: the rosters up to version 5 (the one without it), none with the later name, and no proof about it.
    for x in [&a, &b] {
        let f = call(x, "test_group_farewell", json!({"group": g, "dev": d_id}));
        let rosters = f["rosters"].as_array().unwrap();
        assert_eq!(rosters.last().unwrap()["version"], 5, "{f}");
        let text = f.to_string();
        assert!(!text.contains("Later name"), "{text}");
    }
    // A week and more on, nobody owes D the farewell any more.
    for x in [&a, &b, &c] {
        skew(x, 8 * 24 * HOUR_MS);
    }
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C")] {
        wait(&format!("{who} drops the farewell"), 60, || owes(x, "gone", &d_id).is_none());
    }
    // D comes back still holding the group as it was; asking the members for the rosters at start, it is told, and drops it.
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    wait("D drops the group", 120, || group_of(&d, &g).is_none());
    assert!(!std::fs::read_to_string(tmp.path().join("d/groups.json")).unwrap_or_default().contains("Later name"));
    assert_eq!(group_of(&b, &g).unwrap()["members"], 3);
    for x in [a, b, c, d] {
        x.close();
    }
}

/// Who removed whom, given with the rosters of a group, names only devices that were in that group: a device removed from another
/// group the same member is in is not told to this group's members.
#[test]
fn the_removals_given_with_a_groups_rosters_are_only_that_groups() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, _c, g, [a_id, b_id, _]) = family_on(tmp.path(), hub.clone());
    let e = engine_on(&tmp.path().join("e"), "Laptop", hub);
    let (_, e_id) = link(&a, &e, "Desk", "Laptop");
    let work = call(&a, "group_create", json!({"name": "Work"}))["group"].as_str().unwrap().to_string();
    add(&a, &work, &b_id);
    add(&a, &work, &e_id);
    wait("E holds Work", 60, || group_of(&e, &work).is_some());
    call(&a, "test_group_remove_now", json!({"group": work, "dev": e_id}));
    wait("B holds Work without E", 60, || group_of(&b, &work).is_some_and(|y| y["members"] == 2));
    let removed = |group: &str| {
        // (Retried: under load a request can time out.)
        let mut r = Value::Null;
        for _ in 0..5 {
            r = call(&b, "test_group_raw", json!({"peer": a_id, "path": "/cache/group/roster", "body": {"group": group}}));
            if r["ok"] == true {
                break;
            }
        }
        assert_eq!(r["ok"], true, "{r}");
        serde_json::from_str::<Value>(r["reply"].as_str().unwrap()).unwrap()["removed"].clone()
    };
    assert_eq!(removed(&work)[&e_id], a_id.as_str(), "Work's own removal is given");
    assert!(removed(&g).get(&e_id).is_none(), "Family is not told of a removal from Work");
    for x in [a, b, e] {
        x.close();
    }
}

/// A member this device is not linked to is shown by the name it gave when it joined, after a restart too; and a device that joins
/// learns the names of members it is not linked to.
#[test]
fn members_not_linked_to_this_device_are_shown_by_the_name_they_joined_with() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, d, g) = family_and_dancer_on(tmp.path(), hub.clone());
    let name_at = |e: &SyncEngine, dev: &str| -> Option<Value> {
        call(e, "group_members", json!({"group": g}))["members"].as_array().unwrap().iter().find(|m| m["dev"] == dev).cloned()
    };
    let d_id = id_of(&d);
    // B and C are not linked to D: they name it as it named itself on joining.
    for (x, who) in [(&b, "B"), (&c, "C")] {
        wait(&format!("{who} names D"), 60, || name_at(x, &d_id).is_some_and(|m| m["name"] == "Dancer"));
    }
    // D is linked to nobody: it names every member.
    for (x, name) in [(&a, "Desk"), (&b, "Phone"), (&c, "Tablet")] {
        let row = name_at(&d, &id_of(x)).unwrap();
        assert_eq!(row["name"], name, "{row}");
        assert_eq!(row["same_name"], false);
    }
    // After a restart, B still names D.
    b.close();
    let b = engine_on(&tmp.path().join("b"), "Phone", hub);
    assert_eq!(name_at(&b, &d_id).unwrap()["name"], "Dancer");
    for x in [a, b, c, d] {
        x.close();
    }
}

/// Whether `e` lists the request `req` as still open.
fn pending_at(e: &SyncEngine, req: &str) -> bool {
    call(e, "group_join_requests", json!({}))["requests"].as_array().unwrap().iter().any(|x| x["request"] == req && x["state"] == "pending")
}

fn members_of(e: &SyncEngine, g: &str) -> u64 {
    group_of(e, g).and_then(|x| x["members"].as_u64()).unwrap_or(0)
}

/// An approved change that cannot be made is not announced: the request is open again, the log of the device that holds it says the
/// change was not made, and no other member hears that it was approved.
#[test]
fn an_approved_change_that_cannot_be_made_is_not_announced_and_the_request_stays_open() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, d, g) = family_and_dancer_on(tmp.path(), hub.clone());
    let d_id = id_of(&d);
    let r = call(&b, "group_remove", json!({"group": g, "dev": d_id}));
    let req = r["request"].as_str().unwrap_or_else(|| panic!("{r}")).to_string();
    wait("C holds the request", 60, || pending_at(&c, &req));
    // B, which holds the request, is off when C says yes: the answer waits at C. Meanwhile D leaves.
    b.close();
    call(&c, "group_join_answer", json!({"request": req, "approve": true}));
    call(&d, "group_leave", json!({"group": g}));
    for (x, who) in [(&a, "A"), (&c, "C")] {
        wait(&format!("{who} lists three"), 60, || members_of(x, &g) == 3);
    }
    // B comes back and learns D left (from A; C, which owes B the answer, is off meanwhile so the answer cannot come first); then C is
    // back and its answer reaches B (its next try is due): B can no longer remove D.
    c.close();
    let b = engine_on(&tmp.path().join("b"), "Phone", hub.clone());
    wait("B lists three", 60, || members_of(&b, &g) == 3);
    let c = engine_on(&tmp.path().join("c"), "Tablet", hub);
    skew(&c, HOUR_MS);
    wait("B logs that the removal was not made", 60, || kinds_of(&b, &g).iter().any(|k| k == "remove_failed"));
    assert!(pending_at(&b, &req), "the request is open again at B");
    std::thread::sleep(std::time::Duration::from_secs(5));
    assert!(!kinds_of(&a, &g).iter().any(|k| k == "remove_approved"), "A is not told it was approved: {:?}", kinds_of(&a, &g));
    for x in [a, b, c, d] {
        x.close();
    }
}

/// A device that cancels while it waits withdraws its request: the host closes it, the members' cards go, and a member that says yes
/// afterwards lets nobody in.
#[test]
fn a_device_that_cancels_while_waiting_withdraws_its_request_and_nobody_can_let_it_in_after() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    std::thread::sleep(std::time::Duration::from_secs(3));
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let r = call(&d, "group_join_code", json!({"code": code}));
    let req = r["request"].as_str().unwrap_or_else(|| panic!("{r}")).to_string();
    wait("B holds the request", 60, || pending_at(&b, &req));
    call(&d, "group_join_dismiss", json!({"request": req}));
    assert!(call(&d, "group_joining", json!({}))["joining"].as_array().unwrap().is_empty(), "D no longer lists it");
    wait("A closes the request", 60, || kinds_of(&a, &g).iter().any(|k| k == "join_withdrawn"));
    wait("B's card goes", 60, || !pending_at(&b, &req));
    let ans = call(&b, "group_join_answer", json!({"request": req, "approve": true}));
    assert_eq!(ans["state"], "expired", "{ans}");
    std::thread::sleep(std::time::Duration::from_secs(5));
    assert_eq!(members_of(&a, &g), 3);
    assert!(group_of(&d, &g).is_none());
    wait("D forgets the request", 30, || !std::fs::read_to_string(tmp.path().join("d/group-local.json")).unwrap_or_default().contains(&req));
    for x in [a, b, c, d] {
        x.close();
    }
}

/// A yes that came before the device cancelled (it was off, so it had not heard): on cancelling, the device takes the group and leaves
/// it at once, so it is not left listed in a group it does not want.
#[test]
fn a_device_that_cancels_after_a_yes_it_had_not_heard_leaves_the_group_at_once() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    std::thread::sleep(std::time::Duration::from_secs(3));
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub.clone());
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let r = call(&d, "group_join_code", json!({"code": code}));
    let req = r["request"].as_str().unwrap_or_else(|| panic!("{r}")).to_string();
    wait("B holds the request", 60, || pending_at(&b, &req));
    // D is off when B says yes: A adds it. (A yes from A itself would wait for D's consent, which comes with its next poll.)
    d.close();
    call(&b, "group_join_answer", json!({"request": req, "approve": true}));
    wait("B lists four", 60, || members_of(&b, &g) == 4);
    // D comes back and cancels before it asks again (its first poll waits a few seconds).
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    call(&d, "group_join_dismiss", json!({"request": req}));
    for (x, who) in [(&a, "A"), (&b, "B"), (&c, "C")] {
        wait(&format!("{who} lists three again"), 120, || members_of(x, &g) == 3);
    }
    wait("D holds no group", 60, || group_of(&d, &g).is_none());
    assert!(call(&d, "group_joining", json!({}))["joining"].as_array().unwrap().is_empty());
    for x in [a, b, c, d] {
        x.close();
    }
}

/// Two waiting requests for two groups with the same name: when one lets the device in, the other still waits (a request is settled by
/// its own id, never by the group's name), and later lets it in too.
#[test]
fn two_requests_for_groups_with_the_same_name_are_settled_each_by_its_own_answer() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    let e = engine_on(&tmp.path().join("e"), "Laptop", hub.clone());
    let g2 = call(&e, "group_create", json!({"name": "Family"}))["group"].as_str().unwrap().to_string();
    std::thread::sleep(std::time::Duration::from_secs(3));
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    let ask = |host: &SyncEngine, group: &str| {
        let code = call(host, "group_invite_code", json!({"group": group}))["code"].as_str().unwrap().to_string();
        let r = call(&d, "group_join_code", json!({"code": code}));
        let req = r["request"].as_str().unwrap_or_else(|| panic!("{r}")).to_string();
        wait("the host holds the request", 60, || pending_at(host, &req));
        req
    };
    let (r1, r2) = (ask(&a, &g), ask(&e, &g2));
    let state = |req: &str| call(&d, "group_join_status", json!({"request": req}))["state"].as_str().unwrap_or("").to_string();
    call(&a, "group_join_answer", json!({"request": r1, "approve": true}));
    wait("D joins A's Family", 60, || state(&r1) == "joined");
    std::thread::sleep(std::time::Duration::from_secs(4));
    assert_eq!(state(&r2), "waiting", "the other Family still waits");
    call(&e, "group_join_answer", json!({"request": r2, "approve": true}));
    wait("D joins E's Family", 60, || state(&r2) == "joined");
    assert!(group_of(&d, &g).is_some() && group_of(&d, &g2).is_some());
    for x in [a, b, c, d, e] {
        x.close();
    }
}

/// A phone with no newer fix keeps resending its last one (the heartbeat), with the time that fix was taken: the stay is measured by
/// when fixes were taken, and a fix too old to show makes no event, so two hours of resending one old fix make no stop.
#[test]
fn a_heartbeat_that_resends_an_old_fix_makes_no_stop() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, _) = family(tmp.path());
    cache_sync::group_places::set_lookup(Some(std::sync::Arc::new(FakePlaces)));
    call(&a, "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    let far = (43.55, -96.73);
    let min = 60 * 1000;
    let taken = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as u64;
    for m in (0..=120).step_by(15) {
        skew(&a, m * min);
        call(&a, "group_report_position", json!({"lat": far.0, "lon": far.1, "acc": 8.0, "t": taken}));
    }
    std::thread::sleep(std::time::Duration::from_secs(3));
    assert!(!place_events(&a, &g).iter().any(|ev| ev["kind"] == "stop"), "{:?}", place_events(&a, &g));
    assert!(!place_events(&b, &g).iter().any(|ev| ev["kind"] == "stop"));
    for x in [a, b, c] {
        x.close();
    }
}

/// The location is cleared (the Linux helper does it when the fixed place is removed): the engine drops the fix at once (its own row
/// has no place, nothing more is sent from it) and an open stop is closed at the members without its place.
#[test]
fn clearing_the_location_drops_the_fix_at_once_and_closes_a_stop_without_its_place() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, [a_id, b_id, _]) = family_on(tmp.path(), private_hub());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|e| group_of(e, &g).is_some_and(|row| row["version"] == 3)));
    let sender = tmp.path().join("a");
    let hold = sender.join(format!("group-told-hold-{b_id}"));
    std::fs::write(&hold, "").unwrap();
    cache_sync::group_places::set_lookup(Some(std::sync::Arc::new(FakePlaces)));
    call(&a, "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    let far = (43.55, -96.73);
    let min = 60 * 1000;
    for m in (0..=75).step_by(15) {
        skew(&a, m * min);
        call(&a, "group_report_position", json!({"lat": far.0, "lon": far.1, "acc": 8.0}));
    }
    wait("B has the stop and A is holding its receipt", 60, || {
        sender.join("group-told-held").exists()
            && place_events(&b, &g).iter().any(|ev| ev["kind"] == "stop" && ev["closed"] == false)
    });
    let open = place_events(&b, &g).into_iter().find(|ev| ev["kind"] == "stop" && ev["closed"] == false).unwrap();
    let own = |e: &SyncEngine| call(e, "group_positions", json!({"group": g}))["positions"].as_array().unwrap().iter().find(|r| r["dev"] == a_id.as_str()).cloned().unwrap();
    assert!(own(&a)["lat"].is_number());
    call(&a, "group_clear_position", json!({}));
    assert!(own(&a)["lat"].is_null(), "{}", own(&a));
    // Let the outbox see the close while B's receipt for the open stop is still held.
    std::thread::sleep(std::time::Duration::from_secs(3));
    std::fs::remove_file(hold).unwrap();
    let closed = || place_events(&b, &g).into_iter().find(|ev| ev["id"] == open["id"] && ev["closed"] == true);
    wait_dbg("B has the same stop closed", 60, || closed().is_some(), || format!("A: {:?}\nB: {:?}", place_events(&a, &g), place_events(&b, &g)));
    let closed = closed().unwrap();
    assert_eq!(closed["stopped"], true, "{closed}");
    assert!(open["place"].as_str().is_some());
    assert_eq!(closed["place"], open["place"], "B keeps the place it was told: {closed}");
    for x in [a, b, c] {
        x.close();
    }
}

/// A member that asks to join again (it is one already) is given the group as it is; if it is removed between the host's look and
/// its answer, it is not added back: it asks like any other device.
#[test]
fn a_member_removed_while_it_asks_again_is_not_added_back() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, d, g) = family_and_dancer_on(tmp.path(), private_hub());
    let d_id = id_of(&d);
    let hook = tmp.path().join("a/group-remove-during-ask");
    std::fs::write(&hook, &d_id).unwrap();
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let r = call(&d, "group_join_code", json!({"code": code}));
    std::fs::remove_file(&hook).unwrap();
    assert_eq!(r["pending"], true, "D asks like any other device: {r}");
    wait("A lists three", 60, || members_of(&a, &g) == 3);
    std::thread::sleep(std::time::Duration::from_secs(5));
    assert_eq!(members_of(&a, &g), 3, "D is not added back");
    for x in [a, b, c, d] {
        x.close();
    }
}

/// A request to join made before the device was removed no longer stands: a yes to it afterwards lets nobody in.
#[test]
fn a_yes_to_a_request_made_before_the_device_was_removed_lets_nobody_in() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    std::thread::sleep(std::time::Duration::from_secs(3));
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    let (_, d_id) = link(&b, &d, "Phone", "Dancer");
    // D asks A (with A's code) and waits; meanwhile B adds D (linked to it), and A removes D.
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let req = call(&d, "group_join_code", json!({"code": code}))["request"].as_str().unwrap().to_string();
    wait("C holds the request", 60, || pending_at(&c, &req));
    add(&b, &g, &d_id);
    wait("A lists four", 60, || members_of(&a, &g) == 4);
    call(&a, "test_group_remove_now", json!({"group": g, "dev": d_id}));
    wait("A lists three", 60, || members_of(&a, &g) == 3);
    // C says yes to the old request: A does not add D back.
    call(&c, "group_join_answer", json!({"request": req, "approve": true}));
    wait("A closes the request", 60, || !pending_at(&a, &req));
    std::thread::sleep(std::time::Duration::from_secs(5));
    assert_eq!(members_of(&a, &g), 3);
    for x in [a, b, c, d] {
        x.close();
    }
}

/// The device that holds a removal checks it as every member will before it makes it: an approval too far from the roster (which the
/// others would refuse) is not used, the key is not changed, and the request stays open.
#[test]
fn a_removal_with_an_approval_the_others_would_refuse_is_not_made_and_the_key_stays() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, d, g) = family_and_dancer_on(tmp.path(), private_hub());
    strict(tmp.path(), &["a", "b", "c", "d"]);
    let d_id = id_of(&d);
    let epoch = head(&a, &g)["epoch"].clone();
    let req = call(&a, "group_remove", json!({"group": g, "dev": d_id}))["request"].as_str().unwrap().to_string();
    wait("C holds the request", 60, || pending_at(&c, &req));
    std::fs::write(tmp.path().join("c/group-approval-base-off"), "").unwrap();
    call(&c, "group_join_answer", json!({"request": req, "approve": true}));
    wait("A logs that the removal was not made", 60, || kinds_of(&a, &g).iter().any(|k| k == "remove_failed"));
    assert_eq!(members_of(&a, &g), 4);
    assert_eq!(head(&a, &g)["epoch"], epoch, "the key did not change");
    assert!(pending_at(&a, &req));
    for x in [a, b, c, d] {
        x.close();
    }
}

/// Turning Groups off is kept only once it is saved: when the save fails the call fails and nothing changes, and a retry saves it (it
/// is not told "already off" without writing).
#[test]
fn turning_groups_off_when_it_cannot_be_saved_changes_nothing_and_a_retry_saves_it() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("a");
    let open = || {
        let cfg: Config = serde_json::from_value(json!({"dir": dir, "name": "Desk", "reticulum": false, "interval_secs": 5, "reserve_bytes": 0})).unwrap();
        SyncEngine::open(cfg).unwrap()
    };
    let a = open();
    // A folder where the save writes its temporary file: the save fails.
    std::fs::create_dir_all(dir.join("groups.tmp")).unwrap();
    assert!(a.call("groups_set_enabled", &json!({"on": false})).is_err());
    assert_eq!(call(&a, "status", json!({}))["groups_off"], false, "not off when it was not saved");
    std::fs::remove_dir(dir.join("groups.tmp")).unwrap();
    assert_eq!(call(&a, "groups_set_enabled", json!({"on": false})), json!({"ok": true, "off": true}));
    a.close();
    let a = open();
    assert_eq!(call(&a, "status", json!({}))["groups_off"], true, "the retry was saved");
    a.close();
}

/// The events a member was told, as they came (the test hook `group-place-raw`).
fn place_raw(dir: &Path) -> Vec<Value> {
    std::fs::read_to_string(dir.join("group-place-raw.jsonl")).unwrap_or_default().lines().filter_map(|l| serde_json::from_str(l).ok()).collect()
}

/// A stop that ends because sharing stopped is closed for each member with the place that member was told of it: never 0,0 (which an
/// older Cache would show as a pin) and never a place it was not told. A member that was never told the stop is not told its close.
#[test]
fn a_stop_ended_by_sharing_stopping_is_closed_with_the_place_each_member_was_told_and_never_0_0() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, _) = family(tmp.path());
    wait("C holds the group", 60, || group_of(&c, &g).is_some_and(|y| y["version"] == 3));
    c.close();
    for w in ["b", "c"] {
        std::fs::write(tmp.path().join(w).join("group-place-raw"), "").unwrap();
    }
    cache_sync::group_places::set_lookup(Some(std::sync::Arc::new(FakePlaces)));
    call(&a, "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    let (home, far) = ((42.56, -114.46), (43.55, -96.73));
    let min = 60 * 1000;
    let at = |ms: u64, p: (f64, f64)| {
        skew(&a, ms);
        call(&a, "group_report_position", json!({"lat": p.0, "lon": p.1, "acc": 8.0}));
    };
    at(0, home);
    at(20 * min, home);
    let there = 20 * min + 17 * 3600 * 1000;
    for m in (0..=76).step_by(15) {
        at(there + m * min, far);
    }
    wait("B has the stop, open", 60, || place_events(&b, &g).iter().any(|ev| ev["kind"] == "stop" && ev["closed"] == false));
    let open = place_raw(&tmp.path().join("b")).into_iter().rfind(|ev| ev["kind"] == "stop").unwrap();
    // Sharing stops while A is there: the stop ends.
    call(&a, "group_set_location", json!({"group": g, "on": false}));
    let closed = |ev: &Value| ev["kind"] == "stop" && ev["closed"] == true && ev["id"] == open["id"];
    wait("B is told the stop closed", 60, || place_raw(&tmp.path().join("b")).iter().any(closed));
    let close = place_raw(&tmp.path().join("b")).into_iter().find(closed).unwrap();
    assert_eq!((&close["lat"], &close["lon"], &close["place"]), (&open["lat"], &open["lon"], &open["place"]), "{close}");
    assert_ne!(close["lat"], 0.0);
    let held = place_events(&b, &g).into_iter().find(|ev| ev["kind"] == "stop").unwrap();
    assert_eq!((held["closed"].as_bool(), held["place"].as_str()), (Some(true), open["place"].as_str()), "{held}");
    // C, which was away all along, comes back: told nothing of the stop.
    let c = engine(&tmp.path().join("c"), "Tablet");
    skew(&a, there + 3 * 3600 * 1000);
    wait("C answers", 60, || group_of(&c, &g).is_some());
    std::thread::sleep(std::time::Duration::from_secs(15));
    assert!(place_raw(&tmp.path().join("c")).iter().all(|ev| ev["kind"] != "stop"), "{:?}", place_raw(&tmp.path().join("c")));
    for x in [a, b, c] {
        x.close();
    }
}

/// A family whose C is away, with A sharing Exactly (and while Cache is closed when `background`), and a stop A made far from home
/// that B was told and C is owed. Gives the engines, the group and the fake clock's time there.
fn a_stop_owed_to_c(tmp: &Path, background: bool) -> (SyncEngine, SyncEngine, String, u64) {
    let (a, b, c, g, _) = family(tmp);
    wait("C holds the group", 60, || group_of(&c, &g).is_some_and(|y| y["version"] == 3));
    c.close();
    cache_sync::group_places::set_lookup(Some(std::sync::Arc::new(FakePlaces)));
    call(&a, "group_set_location", json!({"group": g, "on": true, "precision": "exact", "background": background}));
    let (home, far) = ((42.56, -114.46), (43.55, -96.73));
    let min = 60 * 1000;
    let at = |ms: u64, p: (f64, f64)| {
        skew(&a, ms);
        call(&a, "group_report_position", json!({"lat": p.0, "lon": p.1, "acc": 8.0, "background": background}));
    };
    at(0, home);
    at(20 * min, home);
    let there = 20 * min + 17 * 3600 * 1000;
    for m in (0..=76).step_by(15) {
        at(there + m * min, far);
    }
    wait("B has the stop", 60, || place_events(&b, &g).iter().any(|ev| ev["kind"] == "stop" && ev["precision"] == "exact"));
    (a, b, g, there)
}

/// What is owed to a member follows the sharer's choice for good: a stop owed while A shared Exactly is told Approximately after A
/// switched to Approximate, even when A has switched back to Exact before the member is back.
#[test]
fn switching_back_to_exact_does_not_release_exact_history_owed_while_approximate() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, g, there) = a_stop_owed_to_c(tmp.path(), false);
    call(&a, "group_set_location", json!({"group": g, "precision": "approx"}));
    call(&a, "group_set_location", json!({"group": g, "precision": "exact"}));
    let c = engine(&tmp.path().join("c"), "Tablet");
    skew(&a, there + 3 * 3600 * 1000);
    wait("C has the stop", 120, || place_events(&c, &g).iter().any(|ev| ev["kind"] == "stop"));
    let stop = place_events(&c, &g).into_iter().find(|ev| ev["kind"] == "stop").unwrap();
    assert_eq!((stop["precision"].as_str(), stop["place"].as_str()), (Some("approx"), Some("a stop in Sioux Falls")), "{stop}");
    for x in [a, b, c] {
        x.close();
    }
}

/// An event made from fixes taken while Cache was closed is told only while the group is given sharing while Cache is closed: once A
/// takes that back, what was owed of it is not told.
#[test]
fn events_made_while_cache_was_closed_are_not_told_once_the_group_is_no_longer_given_that() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, g, there) = a_stop_owed_to_c(tmp.path(), true);
    call(&a, "group_set_location", json!({"group": g, "background": false}));
    let c = engine(&tmp.path().join("c"), "Tablet");
    skew(&a, there + 3 * 3600 * 1000);
    wait("C holds the group", 60, || group_of(&c, &g).is_some());
    std::thread::sleep(std::time::Duration::from_secs(15));
    assert!(place_events(&c, &g).iter().all(|ev| ev["kind"] != "stop"), "{:?}", place_events(&c, &g));
    for x in [a, b, c] {
        x.close();
    }
}

/// After a restart a member's place comes back only with its member's signature: saved with it, it is shown (and passed on) as before;
/// saved without it (as an older Cache saved places, some passed on unsigned), it is not shown from what was saved.
#[test]
fn after_a_restart_a_place_comes_back_only_with_its_members_signature() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, [a_id, _, _]) = beating_family(tmp.path());
    call(&a, "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    report(&a, 43.61, -116.20);
    wait("B sees A live", 30, || row_of(&b, &g, &a_id).is_some_and(|r| r["state"] == "live"));
    for x in [a, c] {
        x.close();
    }
    b.close();
    let file = tmp.path().join("b/groups").join(&g).join("positions.json");
    let saved: Value = serde_json::from_slice(&std::fs::read(&file).unwrap()).unwrap();
    let entries: Vec<String> = saved["records"].as_array().unwrap().iter().map(|v| v.as_str().unwrap().to_string()).collect();
    // The 8-byte order sits between the position and the signature only when it is not 0, so both lengths are valid.
    assert!(!entries.is_empty() && entries.iter().all(|e| e.len() == 2 * (4 + 14 + 64) || e.len() == 2 * (4 + 14 + 8 + 64)), "saved with the signature: {entries:?}");
    // B alone (A and C are closed: nothing new is heard).
    let open = || engine_on(&tmp.path().join("b"), "Phone", private_hub());
    let b = open();
    wait("B shows A again", 30, || row_of(&b, &g, &a_id).is_some_and(|r| r["state"] == "live"));
    b.close();
    // As an older Cache saved it: no signature.
    let old: Vec<String> = entries.iter().map(|e| e[..2 * (4 + 14)].to_string()).collect();
    std::fs::write(&file, serde_json::to_vec(&json!({"records": old})).unwrap()).unwrap();
    let b = open();
    std::thread::sleep(std::time::Duration::from_secs(3));
    assert!(row_of(&b, &g, &a_id).is_none(), "{:?}", row_of(&b, &g, &a_id));
    b.close();
}

/// An older host could save both signatures in separate writes without carrying out the approval.
#[test]
fn held_yes_retries_already_saved_consent_after_restart() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let host_dir = tmp.path().join("host");
    let guest_dir = tmp.path().join("guest");
    let open_host = || engine_on(&host_dir, "Host", hub.clone());
    let open_guest = || engine_on(&guest_dir, "Guest", hub.clone());
    let host = open_host();
    let guest = open_guest();
    let group = call(&host, "group_create", json!({"name": "Family"}))["group"].as_str().unwrap().to_string();
    let code = call(&host, "group_invite_code", json!({"group": group}))["code"].clone();
    let req = call(&guest, "group_join_code", json!({"code": code}))["request"].clone();
    let file = host_dir.join("group-requests.json");
    let read = || serde_json::from_slice::<Vec<Value>>(&std::fs::read(&file).unwrap()).unwrap();
    wait("host saved the applicant's signed consent", 45, || read()[0]["consent"].is_string());
    guest.close();
    host.close();

    // Recreate the old on-disk state using signatures obtained through the ordinary join and approval calls.
    let mut requests = read();
    let consent = requests[0].as_object_mut().unwrap().remove("consent").unwrap();
    std::fs::write(&file, serde_json::to_vec(&requests).unwrap()).unwrap();
    let host = open_host();
    call(&host, "group_join_answer", json!({"request": req, "approve": true}));
    assert_eq!(members_of(&host, &group), 1);
    host.close();
    let mut requests = read();
    assert!(requests[0]["held"].is_object());
    requests[0]["consent"] = consent;
    std::fs::write(&file, serde_json::to_vec(&requests).unwrap()).unwrap();

    let host = open_host();
    let guest = open_guest();
    wait("the next poll completes the saved approval", 60, || group_of(&guest, &group).is_some());
    assert_eq!(members_of(&host, &group), 2);
    guest.close();
    host.close();
}

#[test]
fn held_yes_can_be_withdrawn_before_consent() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let host = engine_on(&tmp.path().join("host"), "Host", hub.clone());
    let guest_dir = tmp.path().join("guest");
    let guest = engine_on(&guest_dir, "Guest", hub);
    std::fs::write(guest_dir.join("group-join-no-consent"), "").unwrap();
    let group = call(&host, "group_create", json!({"name": "Family"}))["group"].as_str().unwrap().to_string();
    let code = call(&host, "group_invite_code", json!({"group": group}))["code"].clone();
    let req = call(&guest, "group_join_code", json!({"code": code}))["request"].clone();
    call(&host, "group_join_answer", json!({"request": req, "approve": true}));
    call(&guest, "group_join_dismiss", json!({"request": req}));
    wait("host closed the held approval", 45, || kinds_of(&host, &group).iter().any(|k| k == "join_withdrawn"));
    std::fs::remove_file(guest_dir.join("group-join-no-consent")).unwrap();
    let reply = call(&guest, "test_group_join_poll", json!({"dest": dest_of(&host), "request": req}));
    assert_eq!(reply["expired"], true);
    assert_eq!(members_of(&host, &group), 1);
    assert!(group_of(&guest, &group).is_none());
    guest.close();
    host.close();
}

/// The member that made a code may let the joiner in itself only with the joiner's own signed consent to that request (every member
/// checks it): a yes given before the consent came is held, and the device is let in when its next poll brings it. The joiner, new to
/// the group, checks the roster that added it too.
#[test]
fn a_code_holder_lets_a_joiner_in_itself_only_with_the_joiners_consent() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    std::thread::sleep(std::time::Duration::from_secs(3));
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    strict(tmp.path(), &["a", "b", "c", "d"]);
    let no_consent = tmp.path().join("d/group-join-no-consent");
    std::fs::write(&no_consent, "").unwrap();
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let r = call(&d, "group_join_code", json!({"code": code}));
    let req = r["request"].as_str().unwrap_or_else(|| panic!("{r}")).to_string();
    call(&a, "group_join_answer", json!({"request": req, "approve": true}));
    std::thread::sleep(std::time::Duration::from_secs(8));
    assert_eq!(members_of(&a, &g), 3, "held until D consents");
    std::fs::remove_file(&no_consent).unwrap();
    wait("A lets D in", 60, || members_of(&a, &g) == 4);
    for (x, who) in [(&b, "B"), (&c, "C")] {
        wait(&format!("{who} lists four"), 60, || members_of(x, &g) == 4);
    }
    wait("D holds the group", 60, || group_of(&d, &g).is_some());
    for x in [a, b, c, d] {
        x.close();
    }
}

/// A yes carried out by an older Cache left no admission mark: the device, which is in the group with the identity it asked with, is
/// given the group when it polls (it is not left waiting).
#[test]
fn a_join_approved_before_admissions_were_marked_is_given_to_the_device_in_the_group() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    std::thread::sleep(std::time::Duration::from_secs(3));
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    std::fs::write(tmp.path().join("a/group-no-admission-mark"), "").unwrap();
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let req = call(&d, "group_join_code", json!({"code": code}))["request"].as_str().unwrap().to_string();
    wait("B holds the request", 60, || pending_at(&b, &req));
    call(&b, "group_join_answer", json!({"request": req, "approve": true}));
    wait("A lets D in", 60, || members_of(&a, &g) == 4);
    wait("D holds the group", 60, || group_of(&d, &g).is_some());
    for x in [a, b, c, d] {
        x.close();
    }
}

#[test]
fn a_declined_linked_invite_stays_gone_and_a_concurrent_offer_survives_restart() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let host_dir = tmp.path().join("host");
    let guest_dir = tmp.path().join("guest");
    let host = engine_on(&host_dir, "Host", hub.clone());
    let guest = engine_on(&guest_dir, "Guest", hub.clone());
    let (_, guest_id) = link(&host, &guest, "Host", "Guest");
    let group = |name| call(&host, "group_create", json!({"name": name}))["group"].clone();
    let (first, second) = (group("Family"), group("Friends"));
    let send = |group: Value| {
        let mut invite = Value::Null;
        wait("linked invite reached the guest", 60, || {
            if let Ok(reply) = host.call("group_add_linked", &json!({"group": group, "peer": guest_id})) {
                invite = reply["invite"].clone();
            }
            invite.is_string()
        });
        invite
    };
    // An old shared temporary name can remain after an interrupted save. A new save uses its own name.
    let stale_tmp = host_dir.join("group-invites.tmp");
    std::fs::write(&stale_tmp, b"older incomplete save").unwrap();
    let stranded = host_dir.join("group-invites.0123456789abcdef0123456789abcdef.tmp");
    std::fs::write(&stranded, b"interrupted random-name save").unwrap();
    std::fs::File::options().write(true).open(&stranded).unwrap().set_times(
        std::fs::FileTimes::new().set_modified(std::time::SystemTime::now() - std::time::Duration::from_secs(3600))
    ).unwrap();
    let (decline, keep) = std::thread::scope(|s| {
        let a = s.spawn(|| send(first));
        let b = s.spawn(|| send(second));
        (a.join().unwrap(), b.join().unwrap())
    });
    call(&guest, "group_answer", json!({"invite": decline, "join": false}));
    wait("host received the decline", 30, || call(&host, "test_group_state", json!({}))["invites_out"] == 1);
    guest.close();
    host.close();

    let host = engine_on(&host_dir, "Host", hub.clone());
    let guest = engine_on(&guest_dir, "Guest", hub);
    assert_eq!(call(&host, "test_group_state", json!({}))["invites_out"], 1);
    let saved: Value = serde_json::from_slice(&std::fs::read(host_dir.join("group-invites.json")).unwrap()).unwrap();
    assert_eq!(saved["out"][0]["id"], keep);
    let incoming = invites_of(&guest);
    assert_eq!(incoming.len(), 1);
    assert_eq!(incoming[0]["invite"], keep);
    assert_eq!(std::fs::read(stale_tmp).unwrap(), b"older incomplete save");
    assert!(!stranded.exists(), "a later save reclaims old random-name temps");
    guest.close();
    host.close();
}

/// An invite to a linked device is good for a day, so it lasts a restart of both devices: the device says yes after both restarted,
/// and another member approves as for any add.
#[test]
fn an_invite_to_a_linked_device_lasts_a_restart_of_both() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp.path(), hub.clone());
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub.clone());
    let (_, d_id) = link(&a, &d, "Desk", "Dancer");
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    let mut sent = Value::Null;
    wait("the invite reached D", 60, || match a.call("group_add_linked", &json!({"group": g, "peer": d_id})) {
        Ok(v) => {
            sent = v;
            true
        }
        Err(_) => false,
    });
    let invite = sent["invite"].as_str().unwrap_or_else(|| panic!("{sent}")).to_string();
    wait("D lists the invite", 30, || !invites_of(&d).is_empty());
    a.close();
    d.close();
    let a = engine_on(&tmp.path().join("a"), "Desk", hub.clone());
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    assert_eq!(invites_of(&d).first().and_then(|i| i["invite"].as_str()), Some(invite.as_str()), "D still lists it");
    let mut asked = Value::Null;
    wait("A takes D's yes", 90, || match d.call("group_answer", &json!({"invite": invite, "join": true})) {
        Ok(v) => {
            asked = v;
            true
        }
        Err(_) => false,
    });
    let req = asked["request"].as_str().unwrap_or_else(|| panic!("{asked}")).to_string();
    wait("B lists the add", 60, || request_state(&b, &req, "pending"));
    call(&b, "group_join_answer", json!({"request": req, "approve": true}));
    wait("D is in", 90, || group_of(&d, &g).is_some_and(|x| x["members"] == 4));
    for x in [a, b, c, d] {
        x.close();
    }
}

/// A member that was away when sharing went off is told when it is heard from again: the device owes its own state to a member back
/// after 30 minutes or more of silence (the Off notice is not repeated otherwise, and the others no longer pass on one that old), so it
/// does not keep showing the old place.
#[test]
fn a_member_away_when_sharing_went_off_is_told_off_when_it_is_back() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, [a_id, _, _]) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    for e in [&a, &b, &c] {
        call(e, "test_group_beat", json!({"ms": R_MS, "fanout": 4}));
        call(e, "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    }
    report(&a, 43.61, -116.20);
    report(&b, 43.62, -116.21);
    wait("B sees A live", 30, || row_of(&b, &g, &a_id).is_some_and(|r| r["state"] == "live"));
    b.close();
    call(&a, "group_set_location", json!({"group": g, "on": false}));
    wait("C sees A off", 30, || row_of(&c, &g, &a_id).is_some_and(|r| r["state"] == "off"));
    // Forty minutes later B is back (every clock moved on) and shares again.
    let later = 40 * 60 * 1000;
    for e in [&a, &c] {
        skew(e, later);
    }
    let b = engine_on(&tmp.path().join("b"), "Phone", hub);
    skew(&b, later);
    call(&b, "test_group_beat", json!({"ms": R_MS, "fanout": 4}));
    wait("B holds A's last place", 30, || row_of(&b, &g, &a_id).is_some());
    report(&b, 43.62, -116.21);
    wait("B is told A is off", 60, || row_of(&b, &g, &a_id).is_some_and(|r| r["state"] == "off"));
    for x in [a, b, c] {
        x.close();
    }
}

/// Time passing alone changes what the positions say (a member not heard from for 30 minutes is last known, not live): the positions
/// count in `status` moves then too, so an app that reads them when it moves sees it without any new message.
#[test]
fn the_positions_count_moves_when_a_member_becomes_last_known_without_a_message() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, [a_id, _, _]) = beating_family(tmp.path());
    call(&a, "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    report(&a, 43.61, -116.20);
    wait("B sees A live", 30, || row_of(&b, &g, &a_id).is_some_and(|r| r["state"] == "live"));
    a.close();
    std::thread::sleep(std::time::Duration::from_secs(2));
    let rev = call(&b, "status", json!({}))["positions_rev"].as_u64().unwrap();
    skew(&b, 31 * 60 * 1000);
    wait("the count moves", 10, || call(&b, "status", json!({}))["positions_rev"].as_u64().unwrap() != rev);
    assert_eq!(row_of(&b, &g, &a_id).unwrap()["state"], "last_known");
    for x in [b, c] {
        x.close();
    }
}

/// Cancelling a request that was approved while the device was away never takes away a group the device already holds through another
/// admission: D asked through A's code and through B's, was let in through A's, and cancels B's after it too was approved.
#[test]
fn cancelling_a_second_approved_request_keeps_the_group_held_through_the_first() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    std::thread::sleep(std::time::Duration::from_secs(3));
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub.clone());
    let ask = |host: &SyncEngine| {
        let code = call(host, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
        let r = call(&d, "group_join_code", json!({"code": code}));
        r["request"].as_str().unwrap_or_else(|| panic!("{r}")).to_string()
    };
    let (r1, r2) = (ask(&a), ask(&b));
    wait("C holds both requests", 60, || pending_at(&c, &r1) && pending_at(&c, &r2));
    call(&c, "group_join_answer", json!({"request": r1, "approve": true}));
    wait("D holds the group", 60, || group_of(&d, &g).is_some());
    // D is away when C says yes to the second request too; back, it cancels that one before its next poll.
    d.close();
    call(&c, "group_join_answer", json!({"request": r2, "approve": true}));
    std::thread::sleep(std::time::Duration::from_secs(3));
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    call(&d, "group_join_dismiss", json!({"request": r2}));
    // Several polls (3 s apart): the withdrawal reaches B, which answers with the group (it was approved).
    std::thread::sleep(std::time::Duration::from_secs(15));
    assert!(group_of(&d, &g).is_some(), "D still holds the group");
    assert_eq!(members_of(&a, &g), 4, "and is still a member");
    for x in [a, b, c, d] {
        x.close();
    }
}

#[test]
fn cached_fix_follows_privacy_changes_without_a_new_report() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, [a_id, _, _]) = beating_family(tmp.path());
    call(&a, "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    report(&a, 43.6123, -116.207);
    wait("B sees A exactly", 30, || row_of(&b, &g, &a_id).is_some_and(|r| r["state"] == "live" && r["precision"] == "exact"));
    let original = row_of(&b, &g, &a_id).unwrap();
    call(&a, "group_set_location", json!({"group": g, "precision": "approx"}));
    wait("B sees only A's approximate cell", 30, || row_of(&b, &g, &a_id).is_some_and(|r|
        r["state"] == "live" && r["precision"] == "approx" && r["t"] == original["t"] && r["lat"] != original["lat"]));
    call(&a, "group_set_location", json!({"group": g, "on": false}));
    wait("B sees sharing is off", 30, || row_of(&b, &g, &a_id).is_some_and(|r| r["state"] == "off" && r["lat"].is_null()));
    call(&a, "group_set_location", json!({"group": g, "on": true}));
    wait("B sees the original fix time after resuming", 30, || row_of(&b, &g, &a_id).is_some_and(|r|
        r["state"] == "live" && r["precision"] == "approx" && r["t"] == original["t"]));
    let until = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs() + 90;
    call(&a, "test_group_beat", json!({"ms": 900_000}));
    call(&a, "group_set_location", json!({"group": g, "paused_until": until}));
    wait("B sees A pause on a long beat", 30, || row_of(&b, &g, &a_id).is_some_and(|r| r["state"] == "paused"));
    for e in [&b, &c, &a] {
        skew(e, 91_000);
    }
    wait("B sees the cached fix as soon as the pause expires", 30, || row_of(&b, &g, &a_id).is_some_and(|r|
        r["state"] == "live" && r["precision"] == "approx" && r["t"] == original["t"]));
    for x in [a, b, c] {
        x.close();
    }
}

/// A send already waiting (here for a slow route lookup) when A switches to Approximate goes as A shares now: B is never given the
/// exact place the waiting beat was made with.
#[test]
fn a_beat_waiting_when_precision_drops_sends_only_the_approximate_place() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, [a_id, _, _]) = beating_family(tmp.path());
    call(&a, "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    report(&a, 43.61, -116.20);
    wait("B sees A exactly", 30, || row_of(&b, &g, &a_id).is_some_and(|r| r["state"] == "live" && r["precision"] == "exact"));
    let dir = tmp.path().join("a");
    std::fs::write(dir.join("group-beat-delay"), "6000").unwrap();
    let _ = std::fs::remove_file(dir.join("group-beat-waiting"));
    let lat = 43.7123;
    report(&a, lat, -116.20);
    wait("a beat of A waits", 30, || dir.join("group-beat-waiting").exists());
    call(&a, "group_set_location", json!({"group": g, "precision": "approx"}));
    let exact_new = |r: &Value| r["precision"] == "exact" && (r["lat"].as_f64().unwrap_or(0.0) - lat).abs() < 1e-6;
    wait("B sees A approximately", 60, || {
        let r = row_of(&b, &g, &a_id);
        assert!(!r.as_ref().is_some_and(exact_new), "B was given the exact place: {r:?}");
        r.is_some_and(|r| r["state"] == "live" && r["precision"] == "approx")
    });
    std::thread::sleep(std::time::Duration::from_secs(8));
    assert!(!row_of(&b, &g, &a_id).is_some_and(|r| exact_new(&r)));
    for x in [a, b, c] {
        x.close();
    }
}

/// An Activity send already waiting (for a slot or a path) when A coarsens what C is owed sends the coarsened entry, never the exact
/// copy it was handed, even when A switched back to Exact while it waited.
#[test]
fn an_activity_send_waiting_when_precision_drops_sends_the_coarsened_entry() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, g, there) = a_stop_owed_to_c(tmp.path(), false);
    let dir = tmp.path().join("a");
    std::fs::write(dir.join("group-place-delay"), "8000").unwrap();
    let c = engine(&tmp.path().join("c"), "Tablet");
    skew(&a, there + 3 * 3600 * 1000);
    wait("C holds the group", 60, || group_of(&c, &g).is_some());
    let _ = std::fs::remove_file(dir.join("group-place-waiting"));
    wait("a send of A waits", 60, || dir.join("group-place-waiting").exists());
    call(&a, "group_set_location", json!({"group": g, "precision": "approx"}));
    call(&a, "group_set_location", json!({"group": g, "precision": "exact"}));
    wait("C has the stop", 120, || place_events(&c, &g).iter().any(|ev| ev["kind"] == "stop"));
    let stop = place_events(&c, &g).into_iter().find(|ev| ev["kind"] == "stop").unwrap();
    assert_eq!((stop["precision"].as_str(), stop["place"].as_str()), (Some("approx"), Some("a stop in Sioux Falls")), "{stop}");
    for x in [a, b, c] {
        x.close();
    }
}

/// A code's link or QR carries the group and its roster when the invite was made (`anchor`). A join through it takes that group only,
/// and only while the rosters the group keeps still reach back to that roster; otherwise the request ends (the person asks for a fresh
/// invite). The anchor is kept with the request across a restart.
#[test]
fn a_join_through_an_invite_link_takes_only_the_group_and_history_the_link_names() {
    let tmp = tempfile::tempdir().unwrap();
    let port = common::free_port();
    let _hub = common::rnsd::server(port, None);
    let at = |name: &str| engine_on(&tmp.path().join(name), name, format!("127.0.0.1:{port}"));
    let (a, d) = (at("Desk"), at("Dancer"));
    let g = create(&a, "Family");
    std::thread::sleep(std::time::Duration::from_secs(3));
    let invite = |g: &str| {
        let v = call(&a, "group_invite_code", json!({"group": g}));
        (v["code"].as_str().unwrap().to_string(), v["anchor"].as_str().unwrap().to_string())
    };
    let ask = |x: &SyncEngine, code: &str, anchor: &str| x.call("group_join_code", &json!({"code": code, "anchor": anchor}));
    let approve = |req: &str| {
        wait("A holds the request", 30, || pending_at(&a, req));
        call(&a, "group_join_answer", json!({"request": req, "approve": true}));
    };
    // The group the link names: in.
    let (code, anchor) = invite(&g);
    assert!(anchor.len() == 96 && anchor.starts_with(&g), "{anchor}");
    let r = ask(&d, &code, &anchor).unwrap();
    approve(r["request"].as_str().unwrap());
    wait("D holds the group", 60, || group_of(&d, &g).is_some());

    // A code for one group with the link of another: refused, and nothing is held.
    let (work, club) = (create(&a, "Work"), create(&a, "Club"));
    let (_, club_anchor) = invite(&club);
    let (work_code, _) = invite(&work);
    let e = at("Easel");
    std::thread::sleep(std::time::Duration::from_secs(3));
    let err = ask(&e, &work_code, &club_anchor).expect_err("another group than the link names");
    assert!(format!("{err:#}").contains("not being shown any more"), "{err:#}");
    assert!(group_of(&e, &work).is_none() && group_of(&e, &club).is_none());

    // The original anchor survives later changes. F also remembers it across a restart while A approves.
    let old = create(&a, "Old");
    let (_, old_anchor) = invite(&old);
    for i in 0..18 {
        assert_eq!(call(&a, "group_rename", json!({"group": old, "name": format!("Old {i}")}))["direct"], true);
    }
    let (old_code, _) = invite(&old);
    let f = at("Fern");
    std::thread::sleep(std::time::Duration::from_secs(3));
    let req = ask(&f, &old_code, &old_anchor).unwrap()["request"].as_str().unwrap().to_string();
    wait("A holds the request", 30, || pending_at(&a, &req));
    f.close();
    call(&a, "group_join_answer", json!({"request": req, "approve": true}));
    let f = at("Fern");
    wait("F joins through its retained anchor", 90, || group_of(&f, &old).is_some());

    // A typed code can likewise still resolve its original roster tag.
    let older = create(&a, "Older");
    let (typed, _) = invite(&older);
    for i in 0..18 {
        assert_eq!(call(&a, "group_rename", json!({"group": older, "name": format!("Older {i}")}))["direct"], true);
    }
    let h = at("Hazel");
    std::thread::sleep(std::time::Duration::from_secs(3));
    let req = h.call("group_join_code", &json!({"code": typed})).unwrap()["request"].as_str().unwrap().to_string();
    approve(&req);
    wait("H joins through its original tag", 90, || group_of(&h, &older).is_some());
    for x in [a, d, e, f, h] {
        x.close();
    }
}

fn create(e: &SyncEngine, name: &str) -> String {
    call(e, "group_create", json!({"name": name}))["group"].as_str().unwrap().to_string()
}

/// What each member was told of A's stops (kept to close a stop with the place it was told) goes when A leaves the group: no address
/// of it is left on A's disk.
#[test]
fn leaving_a_group_takes_what_its_members_were_told_of_stops_off_the_disk() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, g, _) = a_stop_owed_to_c(tmp.path(), false);
    let file = tmp.path().join("a/group-place-told.json");
    let told = || String::from_utf8(std::fs::read(&file).unwrap_or_default()).unwrap();
    wait("A keeps what B was told", 30, || told().contains("North Main Avenue"));
    call(&a, "group_leave", json!({"group": g}));
    wait("A holds no group", 30, || group_of(&a, &g).is_none());
    assert!(!told().contains("North Main Avenue") && !told().contains(&g), "{}", told());
    for x in [a, b] {
        x.close();
    }
}

/// A stop made from fixes taken while Cache was closed stays that when a fix taken with Cache open ends it: once A no longer gives the
/// group sharing while Cache is closed, the close is not told to C (never told the stop) with the place the closed-Cache fixes gave.
#[test]
fn a_stop_made_while_cache_was_closed_is_not_told_through_the_open_fix_that_ends_it() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, g, there) = a_stop_owed_to_c(tmp.path(), true);
    call(&a, "group_set_location", json!({"group": g, "background": false}));
    skew(&a, there + 90 * 60 * 1000);
    call(&a, "group_report_position", json!({"lat": 42.56, "lon": -114.46, "acc": 8.0, "background": false}));
    common::wait_dbg("A closed the stop", 30, || place_events(&a, &g).iter().any(|ev| ev["kind"] == "stop" && ev["closed"] == true), || format!("{:?}", place_events(&a, &g)));
    let c = engine(&tmp.path().join("c"), "Tablet");
    skew(&a, there + 3 * 3600 * 1000);
    wait("C holds the group", 60, || group_of(&c, &g).is_some());
    std::thread::sleep(std::time::Duration::from_secs(30));
    assert!(place_events(&c, &g).iter().all(|ev| ev["kind"] != "stop"), "{:?}", place_events(&c, &g));
    for x in [a, b, c] {
        x.close();
    }
}

/// An event queued by an older Cache, which did not say whether it was made while Cache was closed, is taken as made then: it is not
/// told to a group that is not given sharing while Cache is closed.
#[test]
fn an_event_queued_without_saying_how_it_was_made_is_taken_as_made_while_cache_was_closed() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, g, there) = a_stop_owed_to_c(tmp.path(), false);
    a.close();
    let file = tmp.path().join("a/group-place-outbox.json");
    let mut rows: Value = serde_json::from_slice(&std::fs::read(&file).unwrap()).unwrap();
    let rows_a = rows.as_array_mut().unwrap();
    assert!(!rows_a.is_empty());
    for r in rows_a.iter_mut() {
        r.as_object_mut().unwrap().remove("background");
    }
    std::fs::write(&file, serde_json::to_vec(&rows).unwrap()).unwrap();
    let a = engine(&tmp.path().join("a"), "Desk");
    let c = engine(&tmp.path().join("c"), "Tablet");
    skew(&a, there + 3 * 3600 * 1000);
    wait("C holds the group", 60, || group_of(&c, &g).is_some());
    std::thread::sleep(std::time::Duration::from_secs(30));
    assert!(place_events(&c, &g).iter().all(|ev| ev["kind"] != "stop"), "{:?}", place_events(&c, &g));
    for x in [a, b, c] {
        x.close();
    }
}

/// The Off notice stays owed to each member until the network takes it for that member: while no beat for B goes out (test hook
/// `group-beat-drop`, at A and at C, so C does not pass it on) A turns sharing off; C is told, and once A's beats for B go out again B is
/// told too, long before the 30 minute rule for a member back from silence.
#[test]
fn an_off_notice_the_network_did_not_take_is_given_once_it_does() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, [a_id, _, _]) = family_on(tmp.path(), hub);
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    for e in [&a, &b, &c] {
        call(e, "test_group_beat", json!({"ms": R_MS, "fanout": 4}));
        call(e, "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    }
    report(&a, 43.61, -116.20);
    wait("B and C see A live", 30, || [&b, &c].iter().all(|x| row_of(x, &g, &a_id).is_some_and(|r| r["state"] == "live")));
    let b_id = call(&b, "status", json!({}))["id"].as_str().unwrap().to_string();
    let drop = tmp.path().join("a/group-beat-drop");
    for w in ["a", "c"] {
        std::fs::write(tmp.path().join(w).join("group-beat-drop"), &b_id).unwrap();
    }
    call(&a, "group_set_location", json!({"group": g, "on": false}));
    // Several beats of A, none taken.
    std::thread::sleep(std::time::Duration::from_secs(8));
    assert!(row_of(&c, &g, &a_id).is_some_and(|r| r["state"] == "off"));
    assert!(row_of(&b, &g, &a_id).is_some_and(|r| r["state"] == "live"));
    std::fs::remove_file(&drop).unwrap();
    wait("B and C are told A is off", 30, || [&b, &c].iter().all(|x| row_of(x, &g, &a_id).is_some_and(|r| r["state"] == "off")));
    for x in [a, b, c] {
        x.close();
    }
}

/// The Groups switch the app holds is in effect from the start (`groups_off` in the engine's settings): Groups was turned off while the
/// engine was not running, and nothing queued from before (a stop owed to C) goes out when it starts.
#[test]
fn groups_turned_off_while_the_engine_was_not_running_shares_nothing_when_it_starts() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, g, there) = a_stop_owed_to_c(tmp.path(), false);
    a.close();
    let dir = tmp.path().join("a");
    let cfg: Config = serde_json::from_value(json!({
        "dir": dir, "name": "Desk", "reticulum": true, "rns_interfaces": { "tcp_connect": common::hub(), "ingress_control": false },
        "interval_secs": 5, "reserve_bytes": 0, "groups_off": true,
    }))
    .unwrap();
    let a = SyncEngine::open(cfg).unwrap();
    assert_eq!(call(&a, "groups", json!({}))["off"], true, "{}", call(&a, "groups", json!({})));
    let c = engine(&tmp.path().join("c"), "Tablet");
    skew(&a, there + 3 * 3600 * 1000);
    wait("C holds the group", 60, || group_of(&c, &g).is_some());
    std::thread::sleep(std::time::Duration::from_secs(30));
    assert!(place_events(&c, &g).iter().all(|ev| ev["kind"] != "stop" || ev["stopped"] == true), "{:?}", place_events(&c, &g));
    for x in [a, b, c] {
        x.close();
    }
}

/// A removal is about the membership it was asked about: D, whose removal A asked for, leaves and comes back, and B's yes to the old
/// card afterwards does not take the new D out.
#[test]
fn a_yes_to_an_old_removal_does_not_remove_a_member_that_left_and_came_back() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    std::thread::sleep(std::time::Duration::from_secs(3));
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    let d_id = id_of(&d);
    let join = || {
        let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
        let r = call(&d, "group_join_code", json!({"code": code}));
        let req = r["request"].as_str().unwrap_or_else(|| panic!("{r}")).to_string();
        wait("C holds the join", 60, || pending_at(&c, &req));
        call(&c, "group_join_answer", json!({"request": req, "approve": true}));
        wait("D is in", 60, || group_of(&d, &g).is_some() && members_of(&a, &g) == 4 && members_of(&b, &g) == 4);
    };
    join();
    let req = call(&a, "group_remove", json!({"group": g, "dev": d_id}))["request"].as_str().unwrap().to_string();
    wait("B holds the removal", 60, || pending_at(&b, &req));
    call(&d, "group_leave", json!({"group": g}));
    wait("D is out", 60, || members_of(&a, &g) == 3 && members_of(&b, &g) == 3);
    join();
    // B's card is about the membership D left: B cannot say yes to it for the new one.
    let err = b.call("group_join_answer", &json!({"request": req, "approve": true})).expect_err("a yes for a membership that ended");
    assert!(format!("{err:#}").contains("left and came back"), "{err:#}");
    std::thread::sleep(std::time::Duration::from_secs(15));
    assert!(group_of(&d, &g).is_some(), "D still holds the group");
    assert_eq!((members_of(&a, &g), members_of(&b, &g)), (4, 4), "and is still a member");
    for x in [a, b, c, d] {
        x.close();
    }
}

#[test]
fn a_position_packed_before_groups_off_is_not_sent_after_groups_on() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, [a_id, _, _]) = beating_family(tmp.path());
    let lat = 43.7123;
    let has_position = |e: &SyncEngine| row_of(e, &g, &a_id).is_some_and(|r| r["lat"].as_f64() == Some(lat));
    let dir = tmp.path().join("a");
    // Hold the first position between packing and the transport's final permission check.
    std::fs::write(dir.join("group-send-delay"), "5000").unwrap();
    call(&a, "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    report(&a, lat, -116.2);
    wait("the sender packed its position", 30, || dir.join("group-send-waiting").exists());
    call(&a, "groups_set_enabled", json!({"on": false}));
    call(&a, "groups_set_enabled", json!({"on": true}));
    std::fs::remove_file(dir.join("group-send-delay")).unwrap();
    std::thread::sleep(std::time::Duration::from_secs(8));
    assert!(!has_position(&b) && !has_position(&c), "a pre-Off position was delivered");

    report(&a, lat, -116.2);
    wait("a fresh fix may be delivered", 60, || has_position(&b) || has_position(&c));
    for e in [a, b, c] {
        e.close();
    }
}

/// A beat checked and on its way (held as while a link or a route comes up, test hook `group-send-delay`) when A switches to Approximate
/// is checked again at the moment it goes: B is never given the exact place.
#[test]
fn a_beat_already_on_its_way_when_precision_drops_is_not_sent() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, [a_id, _, _]) = beating_family(tmp.path());
    call(&a, "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    report(&a, 43.61, -116.20);
    wait("B sees A exactly", 30, || row_of(&b, &g, &a_id).is_some_and(|r| r["state"] == "live" && r["precision"] == "exact"));
    let dir = tmp.path().join("a");
    std::fs::write(dir.join("group-send-delay"), "6000").unwrap();
    let _ = std::fs::remove_file(dir.join("group-send-waiting"));
    let lat = 43.7123;
    // Reported again while it waits: a beat busy under load still has the new place to send.
    wait("a send of A is on its way", 90, || {
        report(&a, lat, -116.20);
        dir.join("group-send-waiting").exists()
    });
    call(&a, "group_set_location", json!({"group": g, "precision": "approx"}));
    let exact_new = |r: &Value| r["precision"] == "exact" && (r["lat"].as_f64().unwrap_or(0.0) - lat).abs() < 1e-6;
    wait("B sees A approximately", 60, || {
        let r = row_of(&b, &g, &a_id);
        assert!(!r.as_ref().is_some_and(exact_new), "B was given the exact place: {r:?}");
        r.is_some_and(|r| r["precision"] == "approx")
    });
    std::thread::sleep(std::time::Duration::from_secs(8));
    assert!(!row_of(&b, &g, &a_id).is_some_and(|r| exact_new(&r)));
    for x in [a, b, c] {
        x.close();
    }
}

/// An Activity send checked and on its way when A coarsens what C is owed is checked again at the moment it goes: C is given the
/// coarsened stop, never the exact one it was made with.
#[test]
fn an_activity_send_already_on_its_way_when_precision_drops_is_not_sent_exact() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, g, there) = a_stop_owed_to_c(tmp.path(), false);
    let dir = tmp.path().join("a");
    std::fs::write(dir.join("group-send-delay"), "8000").unwrap();
    let c = engine(&tmp.path().join("c"), "Tablet");
    skew(&a, there + 3 * 3600 * 1000);
    wait("C holds the group", 60, || group_of(&c, &g).is_some());
    let _ = std::fs::remove_file(dir.join("group-send-waiting"));
    wait("a send of A is on its way", 60, || dir.join("group-send-waiting").exists());
    call(&a, "group_set_location", json!({"group": g, "precision": "approx"}));
    wait("C has the stop", 120, || place_events(&c, &g).iter().any(|ev| ev["kind"] == "stop"));
    let stop = place_events(&c, &g).into_iter().find(|ev| ev["kind"] == "stop").unwrap();
    assert_eq!((stop["precision"].as_str(), stop["place"].as_str()), (Some("approx"), Some("a stop in Sioux Falls")), "{stop}");
    for x in [a, b, c] {
        x.close();
    }
}

/// Groups turned off while the engine was not running, then back on: what was owed from before (an exact stop owed to C) went with the
/// Off and is not released by turning Groups on again.
#[test]
fn an_off_given_at_start_drops_what_was_owed_and_turning_groups_on_again_does_not_release_it() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, g, there) = a_stop_owed_to_c(tmp.path(), false);
    a.close();
    let dir = tmp.path().join("a");
    let cfg: Config = serde_json::from_value(json!({
        "dir": dir, "name": "Desk", "reticulum": true, "rns_interfaces": { "tcp_connect": common::hub(), "ingress_control": false },
        "interval_secs": 5, "reserve_bytes": 0, "groups_off": true,
    }))
    .unwrap();
    let a = SyncEngine::open(cfg).unwrap();
    let queue: Vec<Value> = serde_json::from_slice(&std::fs::read(dir.join("group-place-outbox.json")).unwrap()).unwrap();
    assert!(queue.iter().all(|row| row["event"]["stopped"] == true && row["event"]["place"].is_null()),
        "startup must scrub retries before returning");
    assert!(!dir.join("groups").join(&g).join("place-tracker.json").exists(), "startup must end the old stop");
    call(&a, "groups_set_enabled", json!({"on": true}));
    skew(&a, there + 2 * 3600 * 1000);
    report(&a, 42.56, -114.46);
    let c = engine(&tmp.path().join("c"), "Tablet");
    skew(&a, there + 3 * 3600 * 1000);
    wait("C holds the group", 60, || group_of(&c, &g).is_some());
    std::thread::sleep(std::time::Duration::from_secs(30));
    assert!(place_events(&c, &g).iter().all(|ev| ev["kind"] != "stop" || ev["stopped"] == true), "{:?}", place_events(&c, &g));
    for x in [a, b, c] {
        x.close();
    }
}

/// The cleanup that runs when the members change keeps what is owed to the members listed: D joins while a stop is owed to C (away),
/// and C, back, is still told it.
#[test]
fn a_member_joining_does_not_take_away_what_is_owed_to_the_others() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, g, there) = a_stop_owed_to_c(tmp.path(), false);
    let d = engine(&tmp.path().join("d"), "Dancer");
    std::thread::sleep(std::time::Duration::from_secs(3));
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let req = call(&d, "group_join_code", json!({"code": code}))["request"].as_str().unwrap().to_string();
    wait("B holds the join", 60, || pending_at(&b, &req));
    call(&b, "group_join_answer", json!({"request": req, "approve": true}));
    wait("D is in", 60, || group_of(&d, &g).is_some() && members_of(&a, &g) == 4);
    let c = engine(&tmp.path().join("c"), "Tablet");
    skew(&a, there + 3 * 3600 * 1000);
    wait("C has the stop", 120, || place_events(&c, &g).iter().any(|ev| ev["kind"] == "stop"));
    for x in [a, b, c, d] {
        x.close();
    }
}

#[test]
fn leaving_and_rejoining_invalidates_a_pending_stop_receipt() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, g, there) = a_stop_owed_to_c(tmp.path(), false);
    let dir = tmp.path().join("a");
    let hold = dir.join(format!("group-told-hold-{}", peer_id(&a, "Tablet")));
    std::fs::write(&hold, "").unwrap();
    let c = engine(&tmp.path().join("c"), "Tablet");
    skew(&a, there + 3 * 3600 * 1000);
    wait("receipt is pending", 120, || dir.join("group-told-held").exists());

    let sender = id_of(&a);
    call(&a, "group_leave", json!({"group": g}));
    wait("B knows A left", 60, || members_of(&b, &g) == 2);
    add(&b, &g, &sender);
    wait("A has rejoined", 60, || members_of(&a, &g) == 3);
    let file = dir.join("group-place-told.json");
    let told = || -> Vec<Value> { serde_json::from_slice(&std::fs::read(&file).unwrap()).unwrap() };
    assert!(told().is_empty());

    std::fs::remove_file(hold).unwrap();
    wait("receipt was handled", 30, || dir.join("group-told-finished").exists());
    assert!(told().is_empty(), "a receipt from the previous membership repopulated the stop history");
    for x in [a, b, c] {
        x.close();
    }
}

/// A member's answer that comes after this device left the group writes nothing back: what C was told of A's stop is not on A's disk
/// once A left, even when C took the stop just before (test hook `group-told-delay` holds the note after the answer).
#[test]
fn an_answer_that_comes_after_leaving_writes_no_address_back() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, g, there) = a_stop_owed_to_c(tmp.path(), false);
    let dir = tmp.path().join("a");
    std::fs::write(dir.join("group-told-delay"), "10000").unwrap();
    let c = engine(&tmp.path().join("c"), "Tablet");
    skew(&a, there + 3 * 3600 * 1000);
    wait("C took the stop", 120, || dir.join("group-told-waiting").exists() && place_events(&c, &g).iter().any(|ev| ev["kind"] == "stop"));
    call(&a, "group_leave", json!({"group": g}));
    wait("A holds no group", 30, || group_of(&a, &g).is_none());
    std::thread::sleep(std::time::Duration::from_secs(12));
    let told = String::from_utf8(std::fs::read(dir.join("group-place-told.json")).unwrap_or_default()).unwrap();
    assert!(!told.contains("North Main Avenue") && !told.contains(&g), "{told}");
    for x in [a, b, c] {
        x.close();
    }
}

/// A member added between the moment a beat reads the members and the moment it makes its bundles is still owed the Off notice: A has
/// sharing off, D joins while A's beat waits there (test hook `group-beat-assemble-delay`), and D is told A is off.
#[test]
fn a_member_added_while_a_beat_is_made_is_still_told_off() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, [a_id, _, _]) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    for e in [&a, &b, &c] {
        call(e, "test_group_beat", json!({"ms": R_MS, "fanout": 4}));
    }
    call(&a, "group_set_location", json!({"group": g, "on": true, "precision": "exact"}));
    report(&a, 43.61, -116.20);
    wait("B sees A live", 30, || row_of(&b, &g, &a_id).is_some_and(|r| r["state"] == "live"));
    call(&a, "group_set_location", json!({"group": g, "on": false}));
    wait("B and C see A off", 30, || [&b, &c].iter().all(|x| row_of(x, &g, &a_id).is_some_and(|r| r["state"] == "off")));
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    call(&d, "test_group_beat", json!({"ms": R_MS, "fanout": 4}));
    // B and C pass nothing on to D (test hook `group-beat-drop`): only A's own notice can tell it.
    let d_id = id_of(&d);
    for w in ["b", "c"] {
        std::fs::write(tmp.path().join(w).join("group-beat-drop"), &d_id).unwrap();
    }
    std::thread::sleep(std::time::Duration::from_secs(3));
    let dir = tmp.path().join("a");
    std::fs::write(dir.join("group-beat-assemble-delay"), "30000").unwrap();
    let _ = std::fs::remove_file(dir.join("group-beat-assemble-waiting"));
    wait("A's beat waits", 30, || dir.join("group-beat-assemble-waiting").exists());
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let req = call(&d, "group_join_code", json!({"code": code}))["request"].as_str().unwrap().to_string();
    wait("B holds the join", 30, || pending_at(&b, &req));
    call(&b, "group_join_answer", json!({"request": req, "approve": true}));
    wait("D is in", 30, || group_of(&d, &g).is_some() && members_of(&a, &g) == 4);
    std::fs::remove_file(dir.join("group-beat-assemble-delay")).unwrap();
    wait("D is told A is off", 90, || row_of(&d, &g, &a_id).is_some_and(|r| r["state"] == "off"));
    for x in [a, b, c, d] {
        x.close();
    }
}

/// A removal card saved by a Cache from before removals said which membership they are about is not answered with a yes after the
/// update: it ends as expired, so it can never remove a member that left and came back.
#[test]
fn a_removal_card_from_before_it_named_the_membership_ends_as_expired() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    std::thread::sleep(std::time::Duration::from_secs(3));
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub.clone());
    let code = call(&a, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
    let join = call(&d, "group_join_code", json!({"code": code}))["request"].as_str().unwrap().to_string();
    wait("C holds the join", 60, || pending_at(&c, &join));
    call(&c, "group_join_answer", json!({"request": join, "approve": true}));
    wait("D is in", 60, || group_of(&d, &g).is_some() && members_of(&b, &g) == 4);
    let d_id = id_of(&d);
    let req = call(&a, "group_remove", json!({"group": g, "dev": d_id}))["request"].as_str().unwrap().to_string();
    wait("B holds the removal", 60, || pending_at(&b, &req));
    // B's card as an older Cache saved it: no membership named.
    b.close();
    let file = tmp.path().join("b/group-requests.json");
    let mut rows: Value = serde_json::from_slice(&std::fs::read(&file).unwrap()).unwrap();
    let mut found = false;
    for r in rows.as_array_mut().unwrap() {
        if r["id"] == req.as_str() {
            found = r.as_object_mut().unwrap().remove("member_since").is_some();
        }
    }
    assert!(found, "B kept the membership the removal is about");
    std::fs::write(&file, serde_json::to_vec(&rows).unwrap()).unwrap();
    let b = engine_on(&tmp.path().join("b"), "Phone", hub);
    assert!(!pending_at(&b, &req), "the card ends as expired");
    let r = call(&b, "group_join_answer", json!({"request": req, "approve": true}));
    assert_eq!(r["state"], "expired", "{r}");
    std::thread::sleep(std::time::Duration::from_secs(10));
    assert_eq!((members_of(&a, &g), members_of(&b, &g)), (4, 4), "D is still a member");
    for x in [a, b, c, d] {
        x.close();
    }
}

/// A yes to another request that comes while a cancelled request's group is being left keeps the group: D cancels B's request (approved
/// while D was away); while D holds the group only to leave it (test hook `group-cancel-leave-delay`), C says yes to D's request through
/// A, and D keeps the group.
#[test]
fn a_yes_to_another_request_while_a_cancelled_one_is_left_keeps_the_group() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    std::thread::sleep(std::time::Duration::from_secs(3));
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub.clone());
    let ask = |host: &SyncEngine| {
        let code = call(host, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
        let r = call(&d, "group_join_code", json!({"code": code}));
        r["request"].as_str().unwrap_or_else(|| panic!("{r}")).to_string()
    };
    let (r1, r2) = (ask(&a), ask(&b));
    wait("C holds both requests", 60, || pending_at(&c, &r1) && pending_at(&c, &r2));
    d.close();
    call(&c, "group_join_answer", json!({"request": r2, "approve": true}));
    std::thread::sleep(std::time::Duration::from_secs(3));
    let dir = tmp.path().join("d");
    std::fs::write(dir.join("group-cancel-leave-delay"), "20000").unwrap();
    let d = engine_on(&dir, "Dancer", hub);
    call(&d, "group_join_dismiss", json!({"request": r2}));
    wait("D took the group in to leave it", 60, || dir.join("group-cancel-leave-waiting").exists());
    call(&c, "group_join_answer", json!({"request": r1, "approve": true}));
    std::thread::sleep(std::time::Duration::from_secs(30));
    assert!(group_of(&d, &g).is_some(), "D still holds the group");
    assert_eq!(members_of(&a, &g), 4, "and is still a member");
    for x in [a, b, c, d] {
        x.close();
    }
}

/// A code for a group this device holds already says so (`already_member`), so a screen never undoes the join by leaving: by link (the
/// group is known, nothing is asked) and typed (the member gives the group as it is).
#[test]
fn a_code_for_a_group_held_already_says_so() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, g, _) = family(tmp.path());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    std::thread::sleep(std::time::Duration::from_secs(3));
    let v = call(&a, "group_invite_code", json!({"group": g}));
    let (code, anchor) = (v["code"].as_str().unwrap().to_string(), v["anchor"].as_str().unwrap().to_string());
    let r = call(&b, "group_join_code", json!({"code": code, "anchor": anchor}));
    assert_eq!((r["group"].as_str(), r["already_member"].as_bool(), r.get("pending")), (Some(g.as_str()), Some(true), None), "{r}");
    let r = call(&c, "group_join_code", json!({"code": code}));
    assert_eq!((r["group"].as_str(), r["already_member"].as_bool(), r.get("pending")), (Some(g.as_str()), Some(true), None), "{r}");
    assert_eq!((members_of(&a, &g), members_of(&b, &g), members_of(&c, &g)), (3, 3, 3));
    for x in [a, b, c] {
        x.close();
    }
}

/// A linked device's invite whose roster hash does not read is refused, never taken without the check of the group it names.
#[test]
fn a_linked_invite_with_an_unreadable_roster_is_refused() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp.path(), hub.clone());
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub.clone());
    let (_, d_id) = link(&a, &d, "Desk", "Dancer");
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    let mut sent = Value::Null;
    wait("the invite reached D", 60, || match a.call("group_add_linked", &json!({"group": g, "peer": d_id})) {
        Ok(v) => {
            sent = v;
            true
        }
        Err(_) => false,
    });
    let invite = sent["invite"].as_str().unwrap().to_string();
    wait("D lists the invite", 30, || !invites_of(&d).is_empty());
    d.close();
    let file = tmp.path().join("d/group-invites.json");
    let mut saved: Value = serde_json::from_slice(&std::fs::read(&file).unwrap()).unwrap();
    let ins = saved["in"].as_array_mut().unwrap();
    assert_eq!(ins.len(), 1, "{ins:?}");
    assert_eq!(ins[0]["roster"].as_str().map(str::len), Some(64), "{ins:?}");
    ins[0]["roster"] = json!("not a roster hash");
    std::fs::write(&file, serde_json::to_vec(&saved).unwrap()).unwrap();
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    let r = d.call("group_answer", &json!({"invite": invite, "join": true}));
    assert!(r.as_ref().is_err_and(|e| e.to_string().contains("does not check out")), "{r:?}");
    std::thread::sleep(std::time::Duration::from_secs(5));
    assert!(group_of(&d, &g).is_none());
    assert_eq!(members_of(&a, &g), 3);
    for x in [a, b, c, d] {
        x.close();
    }
}

/// A linked device's invite whose roster hash is the wrong length (a truncated hash that still reads as hex) is refused too: only an
/// invite with no roster hash at all is from an older inviter and is checked against the group alone.
#[test]
fn a_linked_invite_with_a_truncated_roster_hash_is_refused() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let a = engine_on(&tmp.path().join("a"), "Desk", hub.clone());
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub);
    let (_, d_id) = link(&a, &d, "Desk", "Dancer");
    let mut body = json!({
        "id": "01".repeat(16), "group": "02".repeat(16), "name": "Family", "members": 1,
        "from": "Desk", "dest": "03".repeat(16), "key": "04".repeat(32), "expires": u64::MAX,
    });
    let send = |body: &Value| call(&a, "test_group_raw", json!({"peer": d_id, "path": "/cache/group/invite", "body": body}));
    // The same receiver must accept a legacy invite that omits the hash.
    wait("D received the legacy invite", 30, || send(&body)["ok"] == true);
    assert_eq!(invites_of(&d).len(), 1);
    body["id"] = json!("05".repeat(16));
    body["roster"] = json!("06".repeat(31));
    let result = send(&body);
    assert_eq!(result["ok"], false, "{result}");
    assert!(result["error"].as_str().unwrap().contains("does not check out"), "{result}");
    assert_eq!(invites_of(&d).len(), 1, "only the legacy invite was stored");
    a.close();
    d.close();
}

/// Both requests were approved while D was away. Neither withdrawal is a reason for D to keep the group.
#[test]
fn two_cancelled_requests_for_one_group_leave_it() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    std::thread::sleep(std::time::Duration::from_secs(3));
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub.clone());
    let ask = |host: &SyncEngine| {
        let code = call(host, "group_invite_code", json!({"group": g}))["code"].as_str().unwrap().to_string();
        let r = call(&d, "group_join_code", json!({"code": code}));
        r["request"].as_str().unwrap_or_else(|| panic!("{r}")).to_string()
    };
    let (r1, r2) = (ask(&a), ask(&b));
    wait("C holds both requests", 60, || pending_at(&c, &r1) && pending_at(&c, &r2));
    d.close();
    call(&c, "group_join_answer", json!({"request": r1, "approve": true}));
    wait("both hosts list the approved member", 60, || members_of(&a, &g) == 4 && members_of(&b, &g) == 4);
    call(&c, "group_join_answer", json!({"request": r2, "approve": true}));
    wait("the second host approved its request", 60, || requests_of(&b).iter().any(|r| r["request"] == r2.as_str() && r["state"] == "approved"));
    let dir = tmp.path().join("d");
    std::fs::write(dir.join("group-cancel-leave-delay"), "8000").unwrap();
    let d = engine_on(&dir, "Dancer", hub);
    call(&d, "group_join_dismiss", json!({"request": r1}));
    call(&d, "group_join_dismiss", json!({"request": r2}));
    wait("D installed the group for a withdrawal", 60, || dir.join("group-cancel-leave-waiting").exists());
    wait("A lists three again", 90, || members_of(&a, &g) == 3);
    assert!(group_of(&d, &g).is_none());
    for x in [a, b, c, d] {
        x.close();
    }
}

/// While D holds a group only to leave it for a cancelled request, D uses an anchored code for that same group: the reply says
/// already_member, and counts as an admission, so D keeps the group.
#[test]
fn an_already_member_reply_keeps_a_group_a_cancelled_request_was_leaving() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, g, _) = family_on(tmp.path(), hub.clone());
    wait("B and C hold the group", 60, || [&b, &c].iter().all(|x| group_of(x, &g).is_some_and(|y| y["version"] == 3)));
    std::thread::sleep(std::time::Duration::from_secs(3));
    let d = engine_on(&tmp.path().join("d"), "Dancer", hub.clone());
    let code = call(&a, "group_invite_code", json!({"group": g}));
    let (code, anchor) = (code["code"].as_str().unwrap().to_string(), code["anchor"].as_str().unwrap().to_string());
    let r1 = call(&d, "group_join_code", json!({"code": code}))["request"].as_str().unwrap().to_string();
    wait("C holds the request", 60, || pending_at(&c, &r1));
    d.close();
    call(&c, "group_join_answer", json!({"request": r1, "approve": true}));
    std::thread::sleep(std::time::Duration::from_secs(3));
    let dir = tmp.path().join("d");
    std::fs::write(dir.join("group-cancel-leave-delay"), "20000").unwrap();
    let d = engine_on(&dir, "Dancer", hub);
    call(&d, "group_join_dismiss", json!({"request": r1}));
    wait("D took the group in to leave it", 60, || dir.join("group-cancel-leave-waiting").exists());
    let r = call(&d, "group_join_code", json!({"code": code, "anchor": anchor}));
    assert_eq!((r["group"].as_str(), r["already_member"].as_bool()), (Some(g.as_str()), Some(true)), "{r}");
    wait("the withdrawal finished", 60, || d.call("group_join_status", &json!({"request": r1})).is_err_and(|e| e.to_string().contains("no such request")));
    assert!(group_of(&d, &g).is_some(), "D still holds the group");
    assert_eq!(members_of(&a, &g), 4, "and is still a member");
    for x in [a, b, c, d] {
        x.close();
    }
}

/// A leave that names the admission it undoes (`group_leave{group, admission}`) leaves only while that is still the group's latest
/// admission: B joins by a Nearby invite (admission n), a second admission follows (a code for the group B holds), and the leave naming
/// n keeps the group; the one naming the second leaves it.
#[test]
fn a_leave_naming_an_older_admission_keeps_the_group() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, _d) = nearby_trio(tmp.path());
    let g = call(&a, "group_create", json!({"name": "Family"}))["group"].as_str().unwrap().to_string();
    let first = invite_nearby_and_join(&a, &b, &g, "Phone");
    assert_eq!((first["group"].as_str(), first["already_member"].as_bool()), (Some(g.as_str()), Some(false)), "{first}");
    let n = first["admission"].as_u64().unwrap_or_else(|| panic!("{first}"));
    wait("A holds two", 30, || group_of(&a, &g).is_some_and(|x| x["members"] == 2));
    let code = call(&a, "group_invite_code", json!({"group": g}));
    let r = call(&b, "group_join_code", json!({"code": code["code"], "anchor": code["anchor"]}));
    let n2 = r["admission"].as_u64().unwrap_or_else(|| panic!("{r}"));
    assert!(n2 > n, "{n} {n2}");
    assert!(b.call("group_leave", &json!({"group": g, "admission": "invalid"})).is_err());
    let r = call(&b, "group_leave", json!({"group": g, "admission": n}));
    assert_eq!(r["kept"], true, "{r}");
    assert!(group_of(&b, &g).is_some(), "B still holds the group");
    let r = call(&b, "group_leave", json!({"group": g, "admission": n2}));
    assert_eq!(r["ok"], true, "{r}");
    assert!(r.get("kept").is_none(), "{r}");
    assert!(group_of(&b, &g).is_none(), "the latest admission is undone");
    for x in [a, b, _d] {
        x.close();
    }
}

/// Saved groups that do not read at start do not erase what is owed for them: A's stop owed to C stays in the outbox file across a
/// restart in which A's `groups.json` is unreadable.
#[test]
fn an_unreadable_saved_groups_file_keeps_the_events_owed_for_its_groups() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, g, there) = a_stop_owed_to_c(tmp.path(), false);
    a.close();
    let dir = tmp.path().join("a");
    let file = dir.join("group-place-outbox.json");
    let queued = || -> Vec<Value> { serde_json::from_slice(&std::fs::read(&file).unwrap()).unwrap() };
    let before = queued();
    assert!(before.iter().any(|o| o["group"] == g.as_str() && o["event"]["kind"] == "stop"));
    let roster = dir.join("groups.json");
    let healthy = std::fs::read(&roster).unwrap();
    std::fs::write(&roster, b"{").unwrap();
    for _ in 0..2 {
        let a = engine(&dir, "Desk");
        let error = a.call("groups", &json!({})).unwrap_err();
        assert!(error.to_string().contains("The saved groups could not be read"));
        std::thread::sleep(std::time::Duration::from_secs(2));
        a.close();
        assert_eq!(queued(), before, "future deliveries must survive until the roster is restored");
    }
    std::fs::write(&roster, healthy).unwrap();
    let a = engine(&dir, "Desk");
    let c = engine(&tmp.path().join("c"), "Tablet");
    skew(&a, there + 3 * 3600 * 1000);
    wait("C receives its queued stop after roster recovery", 120, || place_events(&c, &g).iter().any(|ev| ev["kind"] == "stop"));
    for x in [a, b, c] {
        x.close();
    }
}

include!("support/groups_removal_attribution.rs");

#[test]
fn groups_module_off_keeps_private_items_and_choices_out_of_peer_traffic() {
    use cache_sync::{
        circles::{Circle, Folder, GroupPublication, Kind, Manifest, ManifestFile, Selection},
        index::{Entry, Ver},
    };

    fn put(path: &Path, bytes: &[u8]) {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, bytes).unwrap();
        std::fs::File::open(path)
            .unwrap()
            .set_times(
                std::fs::FileTimes::new()
                    .set_modified(std::time::UNIX_EPOCH + std::time::Duration::from_secs(1_600_000_000)),
            )
            .unwrap();
    }

    let tmp = tempfile::tempdir().unwrap();
    // All traffic is direct TCP loopback. The quieter timers keep this probe
    // separate from the periodic full-sync integration fixtures.
    let address = format!("127.0.0.1:{}", common::free_port());
    let open = |name: &str, interfaces: Value| {
        let dir = tmp.path().join(name);
        lax(&dir);
        let config = serde_json::from_value(json!({
            "dir":dir, "name":name, "reticulum":true, "rns_interfaces":interfaces,
            "interval_secs":3600, "safety_secs":3600, "reserve_bytes":0,
        }))
        .unwrap();
        SyncEngine::open(config).unwrap()
    };
    let b = open("Provider", json!({"tcp_listen": address}));
    let a = open("Linked", json!({"tcp_connect": address, "ingress_control":false}));
    let c = open("Group only", json!({"tcp_connect": address, "ingress_control":false}));
    let (provider, linked_id) = link(&b, &a, "Provider", "Linked");
    let group = call(&b, "group_create", json!({"name":"Family"}))["group"]
        .as_str()
        .unwrap()
        .to_owned();
    add(&b, &group, &linked_id);
    let invite = call(&b, "group_invite_code", json!({"group": group}));
    join_by(&c, &b, invite["code"].as_str().unwrap());
    for peer in [&a, &b, &c] {
        wait("the three peers hold the roster", 60, || {
            group_of(peer, &group).is_some_and(|row| row["members"] == 3)
        });
    }
    let gid: [u8; 16] = data_encoding::HEXLOWER
        .decode(group.as_bytes())
        .unwrap()
        .try_into()
        .unwrap();
    let library = Circle::group(gid, Kind::Library);
    let models = Circle::group(gid, Kind::Models);
    assert_eq!(call(&b, "groups_set_enabled", json!({"on":false}))["off"], true);
    for circle in [library, models] {
        b.circles()
            .set_selection(
                circle,
                Selection {
                    enabled: true,
                    ..Default::default()
                },
            )
            .unwrap();
    }
    b.circles()
        .set_selection(
            Circle::group(gid, Kind::ApiKeys),
            Selection {
                enabled: true,
                key_names: ["private-key-choice-marker".to_owned()].into(),
                ..Default::default()
            },
        )
        .unwrap();
    let linked_root = tmp.path().join("linked");
    let public = b"linked-control-bytes";
    put(&linked_root.join("visible.txt"), public);
    call(&b, "share_add", json!({"id":"visible","path":linked_root}));
    // An ordinary locally owned, group-only item with its own registered root.
    let private_root = tmp.path().join("own-libraries");
    let local = b"group-only-local-contents";
    put(&private_root.join("local-group-only.zim"), local);
    b.register_circle_root(Folder::Library, &private_root).unwrap();
    let stage = b.circles().begin_import().unwrap();
    let imported = b"group-only-received-contents";
    put(&stage.path().join("models/received-group-only.gguf"), imported);
    b.circles()
        .admit_group_item(
            stage,
            GroupPublication {
                circle: models,
                publisher: "private-publication-marker".into(),
                item: "private-item-marker".into(),
            },
            Manifest {
                files: vec![ManifestFile {
                    folder: Folder::Models,
                    path: "received-group-only.gguf".into(),
                    entry: Entry {
                        hash: blake3::hash(imported).to_hex().to_string(),
                        size: imported.len() as u64,
                        deleted: false,
                        ver: Ver {
                            at: 1,
                            by: "private-publication-marker".into(),
                        },
                        hist: vec![],
                        ctr: 0,
                    },
                }],
                ..Default::default()
            },
        )
        .unwrap();
    call(&b, "test_round", json!({}));
    assert_eq!(b.circles().items(Kind::Library).len(), 1);
    assert_eq!(b.circles().items(Kind::Models).len(), 1);

    let mut forbidden = vec![
        "local-group-only.zim".to_owned(),
        "received-group-only.gguf".to_owned(),
        "private-key-choice-marker".to_owned(),
        "private-publication-marker".to_owned(),
        "private-item-marker".to_owned(),
    ];
    for bytes in [local.as_slice(), imported.as_slice()] {
        forbidden.extend([
            String::from_utf8(bytes.to_vec()).unwrap(),
            blake3::hash(bytes).to_hex().to_string(),
            data_encoding::BASE64.encode(bytes),
        ]);
    }
    let safe = |path: &str, reply: Value| {
        let text = reply.to_string();
        for marker in &forbidden {
            assert!(!text.contains(marker), "{path} exposed {marker}: {reply}");
        }
        reply
    };
    let request = |peer: &SyncEngine, path: &str, body: Value| {
        safe(
            path,
            call(peer, "test_group_raw", json!({"peer":provider,"path":path,"body":body})),
        )
    };
    let payload = |path: &str, reply: Value| {
        assert_eq!(reply["ok"], true, "{path}: {reply}");
        serde_json::from_str::<Value>(reply["reply"].as_str().unwrap()).unwrap()
    };
    let list = payload("/cache/index", request(&a, "/cache/index", json!({})));
    assert!(list["shares"][0]["index"]["files"]["visible.txt"].is_object());
    let summary = payload("/cache/summary", request(&a, "/cache/summary", json!({})));
    let share = &summary["shares"][0];
    assert_eq!(share["id"], "visible");
    let diff = payload(
        "/cache/diff",
        request(
            &a,
            "/cache/diff",
            json!({
                "share":"visible","epoch":share["index"]["epoch"],"fp":share["fp"],"c":0,"inl":true
            }),
        ),
    );
    assert_eq!(diff["changes"][0]["p"], "visible.txt");
    let unknown = payload(
        "unknown folder /cache/diff",
        request(
            &a,
            "/cache/diff",
            json!({
                "share":"library","epoch":"unavailable","fp":"unavailable","c":0,"inl":true
            }),
        ),
    );
    assert_eq!(unknown["full"], true);
    let window = |bytes: &[u8]| {
        let hash = cache_store::Hash::from(blake3::hash(bytes));
        let path = cache_rns::blobs::BLOB_PATH;
        let reply = safe(
            path,
            call(
                &a,
                "test_group_raw",
                json!({
                    "peer":provider, "path":path, "bytes":cache_rns::blobs::encode_want(&hash,0,1)
                }),
            ),
        );
        assert_eq!(reply["ok"], true, "{reply}");
        reply["reply"].as_str().unwrap().to_owned()
    };
    assert!(window(public).starts_with('\0'));
    for content in [local.as_slice(), imported.as_slice()] {
        assert_eq!(
            window(content).as_bytes(),
            [1],
            "group hash must be missing from the serving store"
        );
    }
    let notice = request(&a, "/cache/notice", json!({"s":"visible","e":"fixture","c":0}));
    assert_eq!(notice["reply"], "ok");
    for peer in [&a, &c] {
        let roster = payload(
            "/cache/group/roster",
            request(peer, "/cache/group/roster", json!({"group":group})),
        );
        assert!(roster["rosters"].is_array(), "{roster}");
        let notice = request(peer, "/cache/group/notice", json!({"group":group,"version":0}));
        assert_eq!(notice["reply"], "ok");
    }
    for path in [
        "/cache/group/identity",
        "/cache/group/key",
        "/cache/group/place",
        "/cache/group/snapshot",
        "/cache/group/req",
        "/cache/group/add",
        "/cache/group/invite",
        "/cache/group/join",
        "/cache/group/gone",
        "/cache/group/leave",
        "/cache/pair",
        "/cache/entries",
        "/cache/secrets",
    ] {
        request(&a, path, json!({"group":group,"epoch":0}));
    }
    call(
        &b,
        "test_group_rename_now",
        json!({"group":group,"name":"Normal roster traffic"}),
    );
    for peer in [&a, &c] {
        wait("peer receives the roster notice", 30, || {
            group_of(peer, &group).is_some_and(|row| row["name"] == "Normal roster traffic")
        });
        assert!(peer.circles().items(Kind::Models).is_empty());
        assert!(peer.circles().items(Kind::Library).is_empty());
        safe("roster notice and sync follow-up", call(peer, "status", json!({})));
    }
    assert_eq!(request(&c, "/cache/index", json!({}))["ok"], false);
    assert_eq!(
        request(&a, "/cache/file/received-group-only.gguf", json!({}))["ok"],
        false
    );
    assert_eq!(call(&b, "test_group_exchange", json!({})), true);
    assert_eq!(call(&b, "status", json!({}))["groups_off"], true);
    for engine in [a, b, c] {
        engine.close();
    }
}
