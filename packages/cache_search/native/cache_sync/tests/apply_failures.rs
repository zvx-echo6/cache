//! One file that cannot be fetched does not hold up the rest of its share, and a file that says the rest has come (`last`)
//! never comes while anything before it is missing.

#![cfg(any(target_os = "linux", target_os = "android"))]

mod common;
#[path = "support/group_serving.rs"]
mod scoped;
use cache_sync::{Config, SyncEngine};
use serde_json::{json, Value};
use std::{path::Path, time::Duration};

fn engine(dir: &Path, name: &str, last: Value) -> SyncEngine {
    let cfg: Config = serde_json::from_value(json!({
        "dir": dir, "name": name, "reticulum": true, "rns_interfaces": { "tcp_connect": common::hub() },
        "interval_secs": 5, "reserve_bytes": 0, "last": last,
    }))
    .unwrap();
    SyncEngine::open(cfg).unwrap()
}

fn call(e: &SyncEngine, m: &str, a: Value) -> Value {
    e.call(m, &a).unwrap_or_else(|err| panic!("{m}: {err:#}"))
}

fn log(e: &SyncEngine) -> String {
    call(e, "status", json!({}))["log"].to_string()
}

/// Waits for `ok`, asking both devices to sync again every second.
fn until(what: &str, secs: u64, a: &SyncEngine, b: &SyncEngine, mut ok: impl FnMut() -> bool) {
    for i in 0..secs * 2 {
        if ok() {
            return;
        }
        if i % 2 == 0 {
            call(a, "sync_now", json!({}));
            call(b, "sync_now", json!({}));
        }
        std::thread::sleep(Duration::from_millis(500));
    }
    panic!("timed out waiting for {what}\nA: {}\nB: {}", log(a), log(b));
}

/// Two linked devices keeping the share `fam` in `fa` and `fb`; B cannot fetch `failing`.
fn pair(tmp: &Path, last: Value, failing: &str) -> (SyncEngine, SyncEngine) {
    let (da, db) = (tmp.join("a"), tmp.join("b"));
    std::fs::create_dir_all(tmp.join("fb")).unwrap();
    let a = engine(&da, "Desk", json!({}));
    let b = engine(&db, "Phone", last);
    std::fs::write(db.join("fail-fetch"), failing).unwrap();
    let code = call(&a, "link_code", json!({}))["code"].as_str().unwrap().to_string();
    call(&b, "link", json!({"code": code}));
    call(&a, "share_add", json!({"id": "fam", "name": "Family", "path": tmp.join("fa")}));
    call(&b, "share_add", json!({"id": "fam", "name": "Family", "path": tmp.join("fb")}));
    (a, b)
}

#[test]
fn a_file_that_cannot_be_fetched_does_not_hold_up_the_others() {
    let tmp = tempfile::tempdir().unwrap();
    let (fa, fb) = (tmp.path().join("fa"), tmp.path().join("fb"));
    std::fs::create_dir_all(&fa).unwrap();
    for f in ["a.txt", "m.txt", "z.txt"] {
        std::fs::write(fa.join(f), f).unwrap();
    }
    let (a, b) = pair(tmp.path(), json!({}), "m.txt");
    // The file before the failing one and the file after it both come.
    until("the two other files on B", 90, &a, &b, || fb.join("a.txt").exists() && fb.join("z.txt").exists());
    assert!(!fb.join("m.txt").exists(), "the failing file has not come");
    assert!(log(&b).contains("Family from Desk: test: could not fetch m.txt"), "{}", log(&b));
    // Once it can be fetched it comes too.
    std::fs::remove_file(tmp.path().join("b").join("fail-fetch")).unwrap();
    until("the third file on B", 90, &a, &b, || fb.join("m.txt").exists());
    a.close();
    b.close();
}

#[test]
fn what_says_the_rest_has_come_waits_for_a_failing_file() {
    let tmp = tempfile::tempdir().unwrap();
    let (fa, fb) = (tmp.path().join("fa"), tmp.path().join("fb"));
    std::fs::create_dir_all(&fa).unwrap();
    for f in ["manifest.json", "seg-1", "seg-2"] {
        std::fs::write(fa.join(f), f).unwrap();
    }
    let (a, b) = pair(tmp.path(), json!({"fam": ["manifest.json"]}), "seg-2");
    // Several rounds have tried and failed the one file, and the other has come: the manifest still has not.
    let failures = |e: &SyncEngine| log(e).matches("test: could not fetch seg-2").count();
    until("seg-1 on B and seg-2 failing more than once", 90, &a, &b, || fb.join("seg-1").exists() && failures(&b) >= 3);
    assert!(!fb.join("manifest.json").exists(), "the manifest came before the rest: {}", log(&b));
    assert!(!fb.join("seg-2").exists());
    // The failure is cleared: the rest comes, and then the manifest.
    std::fs::remove_file(tmp.path().join("b").join("fail-fetch")).unwrap();
    until("seg-2 and the manifest on B", 90, &a, &b, || fb.join("seg-2").exists() && fb.join("manifest.json").exists());
    a.close();
    b.close();
}

#[test]
fn a_group_package_restarts_with_the_last_complete_version_visible() {
    use cache_sync::circles::{Folder, Kind};
    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let client_dir = tmp.path().join("client");
    let root = tmp.path().join("models");
    let provider = scoped::auto_engine(&tmp.path().join("provider"), "Publisher", &hub);
    let client = scoped::auto_engine(&client_dir, "Receiver", &hub);
    let group = scoped::group(&provider, "Models");
    scoped::join(&provider, &client, group, false);
    let request = scoped::scope(&provider, group, Kind::Models);
    let first = common::random(18 * 1024, 101);
    let second = common::random(19 * 1024, 102);
    scoped::put(&root.join("package/model.gguf"), &first);
    scoped::put(&root.join("package/settings.json"), b"first settings");
    provider.register_circle_root(Folder::Models, &root).unwrap();
    scoped::enable(&provider, request);
    scoped::enable(&client, request);
    scoped::negotiate(&provider, &client, group);
    let models = |engine: &SyncEngine| scoped::installed(engine, Kind::Models, Folder::Models, "package/model.gguf");
    let settings = |engine: &SyncEngine| scoped::installed(engine, Kind::Models, Folder::Models, "package/settings.json");
    common::wait("the first complete version", 90, || models(&client).len() == 1);
    let (id, bytes) = models(&client).remove(0);
    assert_eq!(bytes, first);
    assert_eq!(settings(&client), vec![(id.clone(), b"first settings".to_vec())]);

    std::fs::write(client_dir.join("fail-group-install"), b"").unwrap();
    scoped::put(&root.join("package/model.gguf"), &second);
    scoped::put(&root.join("package/settings.json"), b"second settings");
    common::wait("an interrupted group install", 90, || client_dir.join("group-install-interrupted").exists());
    assert_eq!(models(&client), vec![(id.clone(), first)]);
    assert_eq!(settings(&client), vec![(id.clone(), b"first settings".to_vec())]);
    client.close();
    std::fs::remove_file(client_dir.join("fail-group-install")).unwrap();
    let client = scoped::auto_engine(&client_dir, "Receiver", &hub);
    scoped::negotiate(&provider, &client, group);
    common::wait("a complete restart of the package install", 90, || models(&client) == vec![(id.clone(), second.clone())]);
    assert_eq!(settings(&client), vec![(id.clone(), b"second settings".to_vec())]);
    assert_eq!(std::fs::read_dir(client_dir.join(".circle-items/items")).unwrap().count(), 1);
    let local_file = client.circles().file_path(&id, Folder::Models, "package/model.gguf").unwrap();
    let local_edit = common::random(20 * 1024, 103);
    scoped::put(&local_file, &local_edit);
    client.rescan_circle_items().unwrap();
    let group_edit = common::random(21 * 1024, 104);
    scoped::put(&root.join("package/model.gguf"), &group_edit);
    common::wait("a new publication and a preserved local edit", 90, || {
        let copies = models(&client);
        copies.contains(&(id.clone(), group_edit.clone())) && copies.iter().any(|(id, bytes)| {
            bytes == &local_edit && scoped::item_status(&client, id) == "No longer updating"
        })
    });
    client.close();
    provider.close();
}

#[test]
fn offline_members_catch_up_on_withdrawals_and_deliberate_deletes() {
    use cache_sync::{circles::{Folder, Kind}, group_serving::{PageOptions, Query, Reply}};
    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let dir = tmp.path().join("client");
    let root = tmp.path().join("root");
    let provider = scoped::auto_engine(&tmp.path().join("provider"), "Publisher", &hub);
    let client = scoped::auto_engine(&dir, "Receiver", &hub);
    let group = scoped::group(&provider, "Models");
    scoped::join(&provider, &client, group, false);
    let request = scoped::scope(&provider, group, Kind::Models);
    let local = b"withdrawn file";
    scoped::put(&root.join("keep.gguf"), local);
    scoped::put(&root.join("delete.gguf"), b"deleted file");
    provider.register_circle_root(Folder::Models, &root).unwrap();
    scoped::enable(&provider, request);
    scoped::enable(&client, request);
    scoped::negotiate(&provider, &client, group);
    let keep = |engine: &SyncEngine| scoped::installed(engine, Kind::Models, Folder::Models, "keep.gguf");
    let delete = |engine: &SyncEngine| scoped::installed(engine, Kind::Models, Folder::Models, "delete.gguf");
    common::wait("both initial publications", 90, || keep(&client).len() == 1 && delete(&client).len() == 1);
    let client_id = keep(&client).remove(0).0;
    let keep_source = keep(&provider).remove(0).0;
    let delete_source = delete(&provider).remove(0).0;
    let peer = scoped::key(&provider);
    let (_, published) = scoped::list(&client, peer, request, None, false).unwrap();
    let old = published.iter().find(|r| r.file.as_ref().unwrap().relative_path == "keep.gguf").unwrap();
    let old = serde_json::to_value(old).unwrap()["publication_version"]["generation"].as_u64().unwrap();
    client.close();

    let mut selection = provider.circles().selection(request.circle);
    selection.items.insert(keep_source, false);
    provider.circles().set_selection(request.circle, selection).unwrap();
    // This is the native explicit delete, distinct from a path going missing.
    std::fs::remove_file(root.join("delete.gguf")).unwrap();
    provider.circles().record_delete(&delete_source).unwrap();
    let client = scoped::auto_engine(&dir, "Receiver", &hub);
    scoped::negotiate(&provider, &client, group);
    common::wait("offline withdrawal and tombstone", 90, || {
        scoped::item_status(&client, &client_id) == "No longer updating" && delete(&client).is_empty()
    });
    assert_eq!(keep(&client), vec![(client_id.clone(), local.to_vec())]);
    let view = scoped::summary(&client, peer, request);
    let Reply::Changes(_, page) = scoped::ask(&client, peer, request, Query::Changes { view, page: PageOptions::default() }).unwrap() else {
        panic!("expected change markers");
    };
    let markers = serde_json::to_value(page.records).unwrap();
    let rows = markers.as_array().unwrap();
    let withdrawal = rows.iter().find(|r| r["operation"] == "withdraw").unwrap();
    assert_eq!(withdrawal["publication_version"]["generation"], old);
    assert!(withdrawal["relative_path"].is_null());
    assert!(rows.iter().any(|r| r["operation"] == "delete"));

    let client_view = scoped::summary(&provider, scoped::key(&client), request);
    client.circles().record_delete(&client_id).unwrap();
    assert_eq!(scoped::summary(&provider, scoped::key(&client), request), client_view, "a frozen delete emits no marker");
    std::thread::sleep(Duration::from_secs(6));
    assert!(keep(&client).is_empty(), "a frozen local delete cannot refetch");
    scoped::enable(&provider, request);
    let (_, published) = scoped::list(&client, peer, request, None, false).unwrap();
    assert_eq!(published.len(), 1);
    assert!(serde_json::to_value(&published[0]).unwrap()["publication_version"]["generation"].as_u64().unwrap() > old);
    common::wait("the new generation", 90, || keep(&client) == vec![(client_id.clone(), local.to_vec())]);
    assert!(delete(&client).is_empty(), "the retired deletion survives a view rebuild");
    client.close();
    provider.close();
}

#[test]
fn removal_stops_a_group_window_and_a_link_needs_its_own_request() {
    use cache_sync::circles::{Folder, Kind};
    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let provider_dir = tmp.path().join("provider");
    let receiver_dir = tmp.path().join("receiver");
    let root = tmp.path().join("models");
    let linked_root = tmp.path().join("linked");
    let a = scoped::auto_engine(&provider_dir, "Publisher", &hub);
    let b = scoped::auto_engine(&receiver_dir, "Receiver", &hub);
    scoped::link(&a, &b);
    let group = scoped::group(&a, "Remove during the window");
    scoped::join(&a, &b, group, true);
    let request = scoped::scope(&a, group, Kind::Models);
    let bytes = common::random(40 * 1024, 664);
    scoped::put(&root.join("model.gguf"), &bytes);
    call(&a, "share_add", json!({"id":"models","name":"Models","path":root}));
    let waiting = provider_dir.join("group-window-waiting");
    let hold = provider_dir.join("hold-group-window");
    std::fs::write(&hold, b"").unwrap();
    scoped::enable(&a, request);
    scoped::enable(&b, request);
    scoped::negotiate(&a, &b, group);
    common::wait("an automatic scoped window", 90, || waiting.exists());
    call(&a, "test_group_remove_now", json!({
        "group":data_encoding::HEXLOWER.encode(&group), "dev":scoped::key(&b)
    }));
    std::fs::remove_file(&hold).unwrap();
    common::wait("the receiver to learn the removal", 90, || b.group_sync_status(group).is_none());
    assert!(scoped::installed(&b, Kind::Models, Folder::Models, "model.gguf").is_empty());
    assert_eq!(call(&b, "status", json!({}))["peers"].as_array().unwrap().len(), 1);
    assert!(call(&a, "status", json!({}))["peers"][0]["fetching"].is_null(), "no linked window was served for the refused group request");
    assert!(!receiver_dir.join(".circle-items/items").exists(), "the refused group transfer cannot install using its link");

    call(&b, "share_join", json!({"id":"models","name":"Models","path":linked_root}));
    common::wait("an independent linked request to install the offered file", 90, || {
        std::fs::read(linked_root.join("model.gguf")).is_ok_and(|found| found == bytes)
    });
    a.close();
    b.close();
}

#[test]
fn withdrawing_the_group_does_not_freeze_a_copy_with_a_surviving_link() {
    use cache_sync::circles::{Folder, Kind, Selection};
    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let a = scoped::auto_engine(&tmp.path().join("a"), "Linked publisher", &hub);
    let b = scoped::auto_engine(&tmp.path().join("b"), "Linked receiver", &hub);
    scoped::link(&a, &b);
    let root = tmp.path().join("models");
    let linked_root = tmp.path().join("linked");
    let first = common::random(36 * 1024, 790);
    scoped::put(&root.join("model.gguf"), &first);
    call(&a, "share_add", json!({"id":"models","name":"Models","path":root}));
    call(&b, "share_join", json!({"id":"models","name":"Models","path":linked_root}));
    let local = || scoped::installed(&b, Kind::Models, Folder::Models, "model.gguf");
    common::wait("the linked copy and its provenance", 90, || local().len() == 1);
    let id = local().remove(0).0;
    let group = scoped::group(&a, "Overlapping group");
    scoped::join(&a, &b, group, true);
    let request = scoped::scope(&a, group, Kind::Models);
    scoped::enable(&a, request);
    scoped::enable(&b, request);
    scoped::negotiate(&a, &b, group);
    common::wait("the scoped offer to attach to the linked copy", 90, || scoped::item_status(&b, &id) == "Up to date");
    assert_eq!(local(), vec![(id.clone(), first)]);

    a.circles().set_selection(request.circle, Selection::default()).unwrap();
    let edited = common::random(38 * 1024, 791);
    scoped::put(&root.join("model.gguf"), &edited);
    common::wait("a fresh linked request gets the new version", 90, || local() == vec![(id.clone(), edited.clone())]);
    assert_eq!(scoped::item_status(&b, &id), "Up to date");
    call(&b, "share_remove", json!({"id":"models"}));
    common::wait("the item to freeze after the linked route also goes away", 90, || scoped::item_status(&b, &id) == "No longer updating");
    assert_eq!(local(), vec![(id.clone(), edited)]);

    let group_edit = common::random(39 * 1024, 792);
    scoped::put(&root.join("model.gguf"), &group_edit);
    scoped::enable(&a, request);
    common::wait("a fresh group request replaces the frozen linked copy", 90, || {
        local() == vec![(id.clone(), group_edit.clone())] && !linked_root.join("model.gguf").exists()
    });
    assert_eq!(scoped::item_status(&b, &id), "Up to date");
    b.close();
    a.close();
}

#[test]
fn an_active_replica_can_delete_the_version_it_received() {
    use cache_sync::circles::{Folder, Kind};
    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let a = scoped::auto_engine(&tmp.path().join("a"), "Publisher", &hub);
    let b = scoped::auto_engine(&tmp.path().join("b"), "Receiver", &hub);
    let group = scoped::group(&a, "Shared deletion");
    scoped::join(&a, &b, group, false);
    let request = scoped::scope(&a, group, Kind::Models);
    let root = tmp.path().join("models");
    let file = root.join("shared.gguf");
    scoped::put(&file, b"active group version");
    a.register_circle_root(Folder::Models, &root).unwrap();
    scoped::enable(&a, request);
    scoped::enable(&b, request);
    scoped::negotiate(&a, &b, group);
    let copies = || scoped::installed(&b, Kind::Models, Folder::Models, "shared.gguf");
    common::wait("an active group replica", 90, || copies().len() == 1);
    let id = copies().remove(0).0;
    b.circles().record_delete(&id).unwrap();
    common::wait("the publisher to apply the scoped deletion", 90, || !file.exists());
    assert!(copies().is_empty());
    assert!(scoped::installed(&a, Kind::Models, Folder::Models, "shared.gguf").is_empty());
    b.close();
    a.close();
}
