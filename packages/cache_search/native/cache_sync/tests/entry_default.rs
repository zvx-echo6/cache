//! The entry point Cache ships with (owner decision, 2026-12-07): `prns.cached.info` port 4242, open, on. A fresh engine has it on, an
//! existing `entry_points.json` gains it once, and once the person turns it off it stays off across restarts and across a list a
//! peer pushes. No Reticulum runs (`reticulum` false), so nothing connects; the list and the file are what is checked.

mod common;
use cache_sync::entries::{self, merge, Record};
use cache_sync::{Config, SyncEngine};
use common::*;
use serde_json::{json, Value};
use std::path::Path;

fn open(dir: &Path, default_entry: bool) -> SyncEngine {
    let cfg: Config = serde_json::from_value(json!({
        "dir": dir, "name": "dev", "interval_secs": 5, "reserve_bytes": 0, "reticulum": false, "default_entry": default_entry,
    }))
    .unwrap();
    SyncEngine::open(cfg).unwrap()
}

fn list(e: &SyncEngine) -> Vec<Value> {
    call(e, "entry_points", json!({}))["entries"].as_array().expect("an entries list").clone()
}

fn default_of(e: &SyncEngine) -> Option<Value> {
    list(e).into_iter().find(|v| v["id"] == entries::DEFAULT_ID)
}

#[test]
fn a_fresh_engine_has_the_default_entry_on() {
    let tmp = tempfile::tempdir().unwrap();
    let e = open(tmp.path(), true);
    let d = default_of(&e).expect("the default entry is listed");
    assert_eq!(d["host"], "prns.cached.info");
    assert_eq!(d["port"], 4242);
    assert_eq!(d["on"], true);
    assert_eq!(d["private"], false);
    assert_eq!(d["builtin"], true);
    assert_eq!(d["has_passphrase"], false);
    assert!(d["network_name"].is_null());
    assert_eq!(list(&e).len(), 1);
}

#[test]
fn an_engine_that_does_not_ask_has_none() {
    let tmp = tempfile::tempdir().unwrap();
    assert!(list(&open(tmp.path(), false)).is_empty());
}

#[test]
fn an_existing_file_without_it_gains_it_once() {
    let tmp = tempfile::tempdir().unwrap();
    let mine = Record::entry(&entries::new_id(), "mine.example", 4965, 5, "dev");
    entries::save(tmp.path(), std::slice::from_ref(&mine)).unwrap();
    {
        let e = open(tmp.path(), true);
        assert_eq!(list(&e).len(), 2);
        assert!(default_of(&e).is_some());
    }
    // Gone from the file (it was removed some way, or the removal was forgotten): not offered again, the marker says it was.
    let others: Vec<Record> = entries::load(tmp.path()).into_iter().filter(|r| r.id != entries::DEFAULT_ID).collect();
    entries::save(tmp.path(), &others).unwrap();
    let e = open(tmp.path(), true);
    assert!(default_of(&e).is_none(), "offered once, never again");
    assert_eq!(list(&e).len(), 1);
}

#[test]
fn a_person_who_entered_the_same_address_is_not_given_a_second() {
    let tmp = tempfile::tempdir().unwrap();
    entries::save(tmp.path(), &[Record::entry(&entries::new_id(), "PRNS.cached.info", 4242, 5, "dev")]).unwrap();
    let e = open(tmp.path(), true);
    assert!(default_of(&e).is_none());
    assert_eq!(list(&e).len(), 1);
}

#[test]
fn once_off_it_stays_off_across_restarts_and_a_peers_pushed_list() {
    let tmp = tempfile::tempdir().unwrap();
    {
        let e = open(tmp.path(), true);
        call(&e, "entry_point_on", json!({"id": entries::DEFAULT_ID, "on": false}));
        assert_eq!(default_of(&e).unwrap()["on"], false);
        assert_eq!(default_of(&e).unwrap()["status"], "off");
    }
    for _ in 0..2 {
        let e = open(tmp.path(), true);
        assert_eq!(default_of(&e).unwrap()["on"], false, "still off after a restart");
    }
    // A device that only just got it (on, t 0), or holds it on from an older change: this device's later change wins.
    let mine = entries::load(tmp.path());
    let mine_off = mine.iter().find(|r| r.id == entries::DEFAULT_ID).unwrap().clone();
    assert!(!mine_off.on && mine_off.t > 0);
    let now = mine_off.t + 1000;
    let mut older = Record::default_entry();
    older.t = mine_off.t - 1;
    older.dev = "peer".into();
    for theirs in [vec![Record::default_entry()], vec![older]] {
        let merged = merge(&mine, &theirs, now);
        let d: Vec<&Record> = merged.iter().filter(|r| r.id == entries::DEFAULT_ID).collect();
        assert_eq!(d.len(), 1, "never twice");
        assert!(!d[0].on, "a peer's list does not turn it back on");
    }
    // As for any entry: a change made later on another device (turning it off there) reaches a device that has it on.
    let on_here = vec![Record::default_entry()];
    let off_there = vec![mine_off];
    assert!(!merge(&on_here, &off_there, now)[0].on);
    assert_eq!(merge(&on_here, &off_there, now), merge(&off_there, &on_here, now));
}

#[test]
fn it_can_be_turned_off_but_not_removed_or_moved() {
    let tmp = tempfile::tempdir().unwrap();
    let e = open(tmp.path(), true);
    assert!(e.call("entry_point_remove", &json!({"id": entries::DEFAULT_ID})).is_err(), "the Cache relay is not removable");
    assert!(e.call("entry_point_set", &json!({"id": entries::DEFAULT_ID, "host": "other.example", "port": 1})).is_err(), "its address is not editable");
    assert!(default_of(&e).is_some());
}
