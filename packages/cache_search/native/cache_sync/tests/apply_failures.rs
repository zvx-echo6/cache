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
fn linked_sync_and_groups_start_without_removable_inventory_storage() {
    let tmp = tempfile::tempdir().unwrap();
    let local_dir = tmp.path().join("a");
    let local_share = tmp.path().join("fa");
    let remote_share = tmp.path().join("fb");
    let missing = tmp.path().join("unmounted/zims");
    let file = tmp.path().join("not-a-directory");
    let video_root = tmp.path().join("videos");
    scoped::put(&file, b"regular file");
    scoped::put(&video_root.join("downloads/site/clip/clip.mp4"), b"video");
    scoped::put(&video_root.join("downloads/site/clip/manifest.json"),
        br#"{"instance":"site","uuid":"clip","file":"clip.mp4"}"#);
    std::fs::create_dir_all(&remote_share).unwrap();
    scoped::put(&local_share.join("before.txt"), b"first linked file");
    let (a, b) = pair(tmp.path(), json!({}), "unused");
    until("the first linked file", 90, &a, &b, || remote_share.join("before.txt").is_file());
    a.close();

    let config: Config = serde_json::from_value(json!({
        "dir": local_dir, "reticulum": true, "rns_interfaces": {"tcp_connect":common::hub()},
        "interval_secs": 5, "reserve_bytes": 0, "group_exchange": true,
        "group_inventory_roots": {"library":missing,"models":file,"libraries":local_dir,"videos":video_root}
    })).unwrap();
    let a = SyncEngine::open(config).unwrap();
    let status = log(&a);
    for (folder, denied) in [("library", &missing), ("models", &file), ("libraries", &local_dir)] {
        assert!(status.contains(&format!("Ignored {folder} group inventory root")), "{status}");
        assert!(a.call("register_circle_root", &json!({"folder":folder,"path":denied})).is_err());
    }
    scoped::put(&local_share.join("after.txt"), b"linked sync after open");
    until("the second linked file", 90, &a, &b, || remote_share.join("after.txt").is_file());
    assert_eq!(std::fs::read(remote_share.join("after.txt")).unwrap(), b"linked sync after open");
    assert_eq!(call(&b, "status", json!({}))["shares"][0]["id"], "fam");

    let group = scoped::group(&a, "Videos");
    scoped::enable(&a, scoped::scope(&a, group, cache_sync::circles::Kind::Videos));
    call(&a, "register_circle_root", json!({"folder":"videos","path":video_root}));
    a.rescan_circle_items().unwrap();
    let inventory = call(&a, "group_snapshot", json!({}));
    assert_eq!(inventory["inventory"][0]["kind"], "videos");
    assert_eq!(inventory["inventory"][0]["active_circles"].as_array().unwrap().len(), 1);
    std::fs::create_dir_all(&missing).unwrap();
    call(&a, "register_circle_root", json!({"folder":"library","path":missing}));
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
    std::fs::create_dir(&root).unwrap();
    let provider = scoped::configured_engine(&tmp.path().join("provider"), "Publisher", json!({
        "rns_interfaces":{"tcp_connect":hub,"ingress_control":false}, "group_inventory_roots":{"models":root},
    }));
    let client = scoped::auto_engine(&client_dir, "Receiver", &hub);
    let initial = call(&client, "group_snapshot", json!({}));
    let group = scoped::group(&provider, "Models");
    scoped::join(&provider, &client, group, false);
    let request = scoped::scope(&provider, group, Kind::Models);
    let first = common::random(18 * 1024, 101);
    let second = common::random(19 * 1024, 102);
    scoped::put(&root.join("package/model.gguf"), &first);
    scoped::put(&root.join("package/settings.json"), b"first settings");
    assert_eq!(call(&provider, "register_circle_root", json!({"folder":"models","path":root}))["ok"], true);
    scoped::enable(&provider, request);
    scoped::enable(&client, request);
    scoped::negotiate(&provider, &client, group);
    let models = |engine: &SyncEngine| scoped::installed(engine, Kind::Models, Folder::Models, "package/model.gguf");
    let settings = |engine: &SyncEngine| scoped::installed(engine, Kind::Models, Folder::Models, "package/settings.json");
    common::wait("the first complete version", 90, || models(&client).len() == 1);
    let (id, bytes) = models(&client).remove(0);
    assert_eq!(bytes, first);
    assert_eq!(settings(&client), vec![(id.clone(), b"first settings".to_vec())]);
    let first_snapshot = call(&client, "group_snapshot", json!({}));
    let model_status = |snapshot: &Value| {
        snapshot["groups"][0]["kinds"].as_array().unwrap()
            .iter().find(|row| row["kind"] == "models").unwrap()["selection"].as_array().unwrap()
            .iter().find(|row| row["id"] == json!(id)).unwrap()["status"].clone()
    };
    assert_eq!(model_status(&first_snapshot), "up_to_date", "{first_snapshot}");
    let old_file = client.circles().file_path(&id, Folder::Models, "package/model.gguf").unwrap();
    assert_eq!(first_snapshot["inventory"][0]["id"], json!(id));
    assert_eq!(first_snapshot["inventory"][0]["managed"], true);
    assert_eq!(call(&client, "group_changes_since", json!({"epoch":initial["epoch"],"cursor":initial["cursor"]}))["changes"].as_array().unwrap()
        .iter().filter(|change| change["type"] == "install").count(), 1);

    std::fs::write(client_dir.join("fail-group-install"), b"").unwrap();
    scoped::put(&root.join("package/model.gguf"), &second);
    scoped::put(&root.join("package/settings.json"), b"second settings");
    common::wait("an interrupted group install", 90, || client_dir.join("group-install-interrupted").exists());
    assert_eq!(models(&client), vec![(id.clone(), first)]);
    assert_eq!(settings(&client), vec![(id.clone(), b"first settings".to_vec())]);
    let after_interruption = call(&client, "group_changes_since", json!({
        "epoch":first_snapshot["epoch"],"cursor":first_snapshot["cursor"]
    }));
    let interrupted = call(&client, "group_snapshot", json!({}));
    assert_eq!(model_status(&interrupted), "downloading", "{interrupted}");
    let rows = after_interruption["changes"].as_array().unwrap();
    assert_eq!(rows.len(), 1, "{after_interruption}");
    assert_eq!(rows[0]["type"], "publication");
    assert_eq!(rows[0]["kind"], "models");
    assert_eq!(rows[0]["group"], first_snapshot["groups"][0]["group"]);
    assert_eq!(rows[0]["cursor"], interrupted["cursor"]);
    client.close();
    std::fs::remove_file(client_dir.join("fail-group-install")).unwrap();
    let client = scoped::auto_engine(&client_dir, "Receiver", &hub);
    scoped::negotiate(&provider, &client, group);
    common::wait("a complete restart of the package install", 90, || models(&client) == vec![(id.clone(), second.clone())]);
    assert_eq!(settings(&client), vec![(id.clone(), b"second settings".to_vec())]);
    assert_eq!(std::fs::read_dir(client_dir.join(".circle-items/items")).unwrap().count(), 1);
    let local_file = client.circles().file_path(&id, Folder::Models, "package/model.gguf").unwrap();
    let changes = call(&client, "group_changes_since", json!({"epoch":first_snapshot["epoch"],"cursor":first_snapshot["cursor"]}));
    let updates: Vec<_> = changes["changes"].as_array().unwrap().iter().filter(|row| row["type"] == "update").collect();
    assert_eq!(updates.len(), 1, "{changes}");
    let update = &updates[0];
    assert_eq!(update["type"], "update");
    assert_eq!(update["id"], json!(id));
    assert_eq!(update["previous_files"][0]["path"], json!(old_file));
    assert_eq!(update["files"][0]["path"], json!(local_file));
    assert_eq!(call(&client, "group_item_for_path", json!({"path":local_file}))["item"]["id"], json!(id));
    let local_edit = common::random(20 * 1024, 103);
    scoped::put(&local_file, &local_edit);
    client.rescan_circle_items().unwrap();
    common::wait("the receiver's edit reaches the publisher as a newer version", 90, || {
        models(&provider).iter().any(|(_, bytes)| bytes == &local_edit)
    });
    let provider_id = models(&provider).remove(0).0;
    let provider_file = provider.circles().file_path(&provider_id, Folder::Models, "package/model.gguf").unwrap();
    let group_edit = common::random(21 * 1024, 104);
    scoped::put(&provider_file, &group_edit);
    common::wait("the later write wins under the same item ID", 90, || models(&client) == vec![(id.clone(), group_edit.clone())]);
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
    scoped::put(&root.join("off.gguf"), b"item off locally");
    provider.register_circle_root(Folder::Models, &root).unwrap();
    scoped::enable(&provider, request);
    scoped::enable(&client, request);
    scoped::negotiate(&provider, &client, group);
    let keep = |engine: &SyncEngine| scoped::installed(engine, Kind::Models, Folder::Models, "keep.gguf");
    let delete = |engine: &SyncEngine| scoped::installed(engine, Kind::Models, Folder::Models, "delete.gguf");
    let off = |engine: &SyncEngine| scoped::installed(engine, Kind::Models, Folder::Models, "off.gguf");
    common::wait("all initial publications", 90, || keep(&client).len() == 1 && delete(&client).len() == 1 && off(&client).len() == 1);
    let client_id = keep(&client).remove(0).0;
    let keep_source = keep(&provider).remove(0).0;
    let delete_source = delete(&provider).remove(0).0;
    let off_source = off(&provider).remove(0).0;
    let off_id = off(&client).remove(0).0;
    let mut receiver_selection = client.circles().selection(request.circle);
    receiver_selection.items.insert(off_id.clone(), false);
    client.circles().set_selection(request.circle, receiver_selection.clone()).unwrap();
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
    provider.rescan_circle_items().unwrap();
    assert!(delete(&provider).is_empty(), "the inventory already observed the absent path");
    provider.circles().record_delete(&delete_source).unwrap();
    std::fs::remove_file(root.join("off.gguf")).unwrap();
    provider.circles().record_delete(&off_source).unwrap();
    let client = scoped::auto_engine(&dir, "Receiver", &hub);
    scoped::negotiate(&provider, &client, group);
    common::wait("offline withdrawal and tombstone", 90, || {
        scoped::item_status(&client, &client_id).is_null() && delete(&client).is_empty()
            && held(&client)["items"].as_array().unwrap().len() == 1
    });
    assert_eq!(keep(&client), vec![(client_id.clone(), local.to_vec())]);
    assert_eq!(off(&client), vec![(off_id.clone(), b"item off locally".to_vec())]);
    let snapshot = call(&client, "group_snapshot", json!({}));
    let id = json!(client_id);
    assert!(snapshot["inventory"].as_array().unwrap().iter().any(|row| row["id"] == id));
    let models = snapshot["groups"][0]["kinds"].as_array().unwrap().iter().find(|row| row["kind"] == "models").unwrap();
    let kept = models["selection"].as_array().unwrap().iter().find(|row| row["id"] == id).unwrap();
    assert_eq!(kept["active_circles"], json!([]));
    assert_eq!(kept["status"], "unavailable");
    receiver_selection.items.insert(off_id, true);
    client.circles().set_selection(request.circle, receiver_selection).unwrap();
    common::wait("turning an item back on reconciles its deletion", 90, || {
        off(&client).is_empty() && held(&client)["items"].as_array().unwrap().len() == 2
    });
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
    assert_eq!(scoped::summary(&provider, scoped::key(&client), request), client_view, "the withdrawn copy is an ordinary local file");
    std::thread::sleep(Duration::from_secs(6));
    assert!(keep(&client).is_empty(), "withdrawn items have no current offer");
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
fn removed_member_cannot_resume_group_data_after_restart_but_linked_item_keeps_updating() {
    use cache_sync::circles::{Folder, Kind, Selection};
    use cache_sync::group_serving::SUMMARY;
    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let provider_dir = tmp.path().join("provider");
    let receiver_dir = tmp.path().join("receiver");
    let root = tmp.path().join("models");
    let linked_root = tmp.path().join("linked");
    let provider = scoped::configured_engine(&provider_dir, "Publisher", json!({
        "rns_interfaces":{"tcp_connect":hub,"ingress_control":false},
        "group_inventory_roots":{"models":root},
    }));
    let receiver = scoped::auto_engine(&receiver_dir, "Receiver", &hub);
    scoped::link(&provider, &receiver);
    let group = scoped::group(&provider, "Remove while downloading");
    scoped::join(&provider, &receiver, group, false);
    let request = scoped::scope(&provider, group, Kind::Models);
    let bytes = common::random(32 * 1024 * 1024, 9942);
    scoped::put(&root.join("model.gguf"), &bytes);
    provider.register_circle_root(Folder::Models, &root).unwrap();
    provider.rescan_circle_items().unwrap();
    common::wait("the group inventory contains the test item", 10, || !provider.circles().items(Kind::Models).is_empty());
    provider.circles().set_selection(request.circle, Selection { enabled:true, ..Default::default() }).unwrap();
    receiver.circles().set_selection(request.circle, Selection { enabled:true, ..Default::default() }).unwrap();
    let waiting = provider_dir.join("group-window-waiting");
    let hold = provider_dir.join("hold-group-window");
    std::fs::write(&hold, b"hold").unwrap();
    scoped::negotiate(&provider, &receiver, group);
    common::wait("the large group transfer is paused", 90, || waiting.exists());
    let (old_view, old_rows) = scoped::list(&receiver, scoped::key(&provider), request, None, false).unwrap();
    let old_window = scoped::window(&old_rows[0]);
    std::thread::scope(|threads| {
        let in_flight = threads.spawn(|| scoped::raw_window(&receiver, scoped::key(&provider), request, old_view, &old_window));
        common::wait("the group file range is held", 20, || waiting.exists());
        call(&provider, "share_add", json!({"id":"models","name":"Models","path":root}));
        call(&receiver, "share_join", json!({"id":"models","name":"Models","path":linked_root}));
        call(&provider, "test_group_remove_now", json!({
            "group":data_encoding::HEXLOWER.encode(&group), "dev":scoped::key(&receiver)
        }));
        std::fs::remove_file(&hold).unwrap();
        assert_eq!(in_flight.join().unwrap(), json!({"ok":false,"error":"group sync refused"}));
    });
    common::wait("the removed member loses its group scope", 90, || receiver.group_sync_status(group).is_none());
    common::wait("the linked route completes the same item", 180, || {
        std::fs::read(linked_root.join("model.gguf")).is_ok_and(|found| found == bytes)
    });
    assert_eq!(
        scoped::raw_window(&receiver, scoped::key(&provider), request, old_view, &old_window),
        json!({"ok":false,"error":"group sync refused"}),
        "a subsequent window from the removed identity is refused at the provider",
    );
    assert_eq!(
        scoped::raw(&receiver, scoped::key(&provider), SUMMARY, scoped::raw_scope(request))["error"],
        "group sync refused",
        "a later resume is refused before linked traffic is considered",
    );

    provider.close();
    let provider = scoped::auto_engine(&provider_dir, "Publisher", &hub);
    common::wait("the restarted provider reconnects while keeping the removal", 90, || {
        scoped::raw(&receiver, scoped::key(&provider), SUMMARY, scoped::raw_scope(request))["error"] == "group sync refused"
    });
    assert_eq!(
        scoped::raw(&receiver, scoped::key(&provider), SUMMARY, scoped::raw_scope(request))["error"],
        "group sync refused",
        "restart cannot restore the removed member's group access",
    );
    assert_eq!(
        scoped::raw_window(&receiver, scoped::key(&provider), request, old_view, &old_window),
        json!({"ok":false,"error":"group sync refused"}),
        "the provider restart does not make a stale window valid again",
    );
    let later = b"the independent linked item keeps receiving edits";
    scoped::put(&root.join("model.gguf"), later);
    provider.rescan_circle_items().unwrap();
    common::wait("a later linked edit still arrives after the group-provider restart", 90, || {
        std::fs::read(linked_root.join("model.gguf")).is_ok_and(|found| found == later)
    });
    assert!(std::fs::read(linked_root.join("model.gguf")).is_ok_and(|found| found == later));
    provider.close();
    receiver.close();
}

#[test]
fn group_updates_leave_the_formerly_shared_folder_intact() {
    use cache_sync::circles::{Folder, Kind, Selection};
    let tmp = tempfile::tempdir().unwrap();
    // Keep the linked setup and the later group transfer on a dedicated carrier.
    let endpoint = format!("127.0.0.1:{}", common::free_port());
    let a = scoped::configured_engine(&tmp.path().join("a"), "Linked publisher", json!({
        "rns_interfaces":{"tcp_listen":endpoint,"ingress_control":false}
    }));
    let b = scoped::configured_engine(&tmp.path().join("b"), "Linked receiver", json!({
        "rns_interfaces":{"tcp_connect":endpoint,"ingress_control":false}
    }));
    scoped::link(&a, &b);
    let root = tmp.path().join("models");
    let linked_root = tmp.path().join("linked");
    let first = common::random(36 * 1024, 790);
    scoped::put(&root.join("model.gguf"), &first);
    call(&a, "share_add", json!({"id":"models","name":"Models","path":root}));
    call(&b, "share_join", json!({"id":"models","name":"Models","path":linked_root}));
    let local = || scoped::installed(&b, Kind::Models, Folder::Models, "model.gguf");
    common::wait_dbg("the linked copy and its provenance", 90, || local().len() == 1,
        || format!("Publisher: {}\nReceiver: {}", common::brief(&a), common::brief(&b)));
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
    common::wait("the surviving file to become ordinary local inventory", 90, || scoped::item_status(&b, &id).is_null());
    assert_eq!(local(), vec![(id.clone(), edited.clone())]);

    let group_edit = common::random(39 * 1024, 792);
    scoped::put(&root.join("model.gguf"), &group_edit);
    scoped::enable(&a, request);
    common::wait("a fresh group request installs privately", 90, || {
        local().contains(&(id.clone(), group_edit.clone()))
    });
    std::thread::sleep(Duration::from_secs(6));
    assert_eq!(std::fs::read(linked_root.join("model.gguf")).unwrap(), edited);
    let group_path = b.circles().file_path(&id, Folder::Models, "model.gguf").unwrap();
    assert!(group_path.starts_with(tmp.path().join("b/.circle-items/items")));
    assert_eq!(scoped::item_status(&b, &id), "Up to date");
    b.close();
    a.close();
}

#[test]
fn an_active_replica_can_delete_the_version_it_received() {
    use cache_sync::circles::{Folder, Kind};
    use std::os::unix::fs::{symlink, MetadataExt};
    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let a_dir = tmp.path().join("a");
    let b_dir = tmp.path().join("b");
    let c_dir = tmp.path().join("c");
    let a = scoped::auto_engine(&a_dir, "Publisher", &hub);
    let b = scoped::auto_engine(&b_dir, "Receiver", &hub);
    let c = scoped::auto_engine(&c_dir, "Third device", &hub);
    let group = scoped::group(&a, "Shared deletion");
    scoped::join(&a, &b, group, false);
    scoped::join(&a, &c, group, false);
    let request = scoped::scope(&a, group, Kind::Models);
    let root = tmp.path().join("models");
    let alias = tmp.path().join("shared-storage");
    let file = root.join("shared.gguf");
    scoped::put(&file, b"active group version");
    symlink(&root, &alias).unwrap();
    let inode = std::fs::metadata(&file).unwrap().ino();
    call(&a, "share_add", json!({"id":"models","path":alias}));
    scoped::enable(&a, request);
    scoped::enable(&b, request);
    scoped::enable(&c, request);
    scoped::negotiate(&a, &b, group);
    scoped::negotiate(&a, &c, group);
    let copies = |engine: &SyncEngine| scoped::installed(engine, Kind::Models, Folder::Models, "shared.gguf");
    common::wait("two active group replicas", 90, || copies(&b).len() == 1 && copies(&c).len() == 1);
    let id = copies(&b).remove(0).0;
    scoped::put(&a_dir.join("preferences.json"), br#"{"deletedItemRetentionDays":7}"#);
    scoped::put(&b_dir.join("preferences.json"), br#"{"deletedItemRetentionDays":30}"#);
    scoped::put(&c_dir.join("preferences.json"), br#"{"deletedItemRetentionDays":90}"#);
    assert_eq!(call(&b, "group_delete_item", json!({"id":id})), json!({"ok":true}));
    common::wait_dbg("the publisher and third member to hold the deletion", 90, || {
        !file.exists() && copies(&a).is_empty() && copies(&c).is_empty()
            && held(&a)["items"].as_array().unwrap().len() == 1
            && held(&c)["items"].as_array().unwrap().len() == 1
    }, || format!("A: {}\nB: {}\nC: {}", common::brief(&a), common::brief(&b), common::brief(&c)));
    assert!(copies(&b).is_empty());
    assert_eq!(held(&b)["items"][0]["parent"], "Deleted by Receiver · Shared deletion");

    let row = held(&a)["items"][0].clone();
    assert_eq!(row["device"], scoped::key(&b).to_string());
    let op = row["id"].as_str().unwrap();
    assert_eq!(held(&c)["items"][0]["id"], op);
    assert_eq!(held(&b)["items"][0]["id"], op);
    assert_eq!(row["kind"], "Model");
    assert_eq!(row["bytes"], b"active group version".len());
    assert_eq!(row["key"], format!("group:{op}"));
    let expires = row["expiresAt"].as_u64().unwrap();
    let third_row = held(&c)["items"][0].clone();
    let third_expiry = third_row["expiresAt"].as_u64().unwrap();
    assert_eq!(expires - row["heldAt"].as_u64().unwrap(), 7 * 86_400_000);
    assert_eq!(third_expiry - third_row["heldAt"].as_u64().unwrap(), 90 * 86_400_000);
    assert!(row["heldAt"].as_u64().unwrap() >= row["deletedAt"].as_u64().unwrap());
    let held_file = a_dir.join(".group-recently-deleted").join(op).join("models/shared.gguf");
    assert_eq!(std::fs::metadata(&held_file).unwrap().ino(), inode);
    assert_eq!(std::fs::read(&held_file).unwrap(), b"active group version");
    std::fs::rename(&held_file, held_file.with_extension("aside")).unwrap();
    assert_eq!(call(&a, "group_recovery_restore", json!({"id":op,"reshare":true}))["reason"], "missing_files");
    std::fs::rename(held_file.with_extension("aside"), &held_file).unwrap();
    let activity = || call(&a, "group_activity", json!({}))["activity"].as_array().unwrap().iter()
        .any(|event| event["kind"] == "item_deleted" && event["data"]["recoveryKey"] == row["key"]
            && event["data"]["message"].as_str().is_some_and(|line| line.contains("deleted shared.gguf in Shared deletion · Restore it from Recently deleted")));
    common::wait("a deletion activity line", 10, activity);
    common::wait("the sync activity also links to recovery", 10, || call(&a, "status", json!({}))["log"].as_array().unwrap().iter().any(|event| {
        event["recoveryKey"] == row["key"]
    }));
    common::wait("a timestamped path-free deletion log", 10, || cache_sync::take_log().iter().any(|line| {
        line.contains(&format!("delete held: key=group:{op} kind=Model by={}", row["device"].as_str().unwrap()))
            && line.contains(&format!("deleted_at={} expires_at={expires}", row["deletedAt"])) && !line.contains("shared.gguf")
    }));
    scoped::put(&a_dir.join("preferences.json"), br#"{"deletedItemRetentionDays":90}"#);
    assert_eq!(held(&a)["items"][0]["expiresAt"], expires);
    assert_eq!(call(&a, "group_recovery_purge_expired", json!({"now":expires - 1}))["count"], 0);
    assert_eq!(call(&a, "group_recovery_list", json!({"key":row["key"]}))["items"][0]["id"], op);
    let activity_before = call(&a, "group_activity", json!({}));
    assert_eq!(call(&a, "group_recovery_restore", json!({"key":row["key"]})),
        json!({"ok":false,"error":"proof_required","reshares":true}));
    assert_eq!(call(&a, "group_activity", json!({})), activity_before);
    assert!(!file.exists());
    assert_eq!(std::fs::metadata(&held_file).unwrap().ino(), inode);
    assert_eq!(call(&a, "group_recovery_restore", json!({"key":row["key"],"reshare":true}))["ok"], true);
    common::wait_dbg("the re-add reaches the deleter and the third member", 90, || {
        [&a, &b, &c].into_iter().all(|engine| copies(engine).iter().any(|(_, data)| data == b"active group version"))
    }, || format!("A: {}\nB: {}\nC: {}", common::brief(&a), common::brief(&b), common::brief(&c)));
    assert_eq!(call(&c, "group_recovery_restore", json!({"id":op,"reshare":true}))["reason"], "conflict");
    assert_eq!(call(&c, "group_recovery_purge_expired", json!({"now":third_expiry})), json!({"count":1,"files_pending":false,"files_failed":false}));
    assert_eq!(held(&c)["held_bytes"], 0);
    let id = copies(&b).remove(0).0;
    assert_eq!(call(&b, "group_delete_item", json!({"id":id})), json!({"ok":true}));
    common::wait("the later version can also be held", 90, || {
        [&a, &c].into_iter().all(|engine| held(engine)["items"].as_array().unwrap().len() == 1)
    });
    let later = held(&c)["items"][0]["id"].clone();
    assert_eq!(call(&c, "group_recovery_restore", json!({"id":later,"reshare":true}))["ok"], true);
    common::wait_dbg("a non-publisher's restore reaches all members", 90, || {
        [&a, &b, &c].into_iter().all(|engine| copies(engine).len() == 1)
    }, || format!("A: {}\nB: {}\nC: {}", common::brief(&a), common::brief(&b), common::brief(&c)));
    assert!(!file.exists(), "a peer restore keeps the replacement private when the old root isn't approved");
    assert_eq!(call(&a, "group_recovery_purge_all", json!({}))["count"], 1);
    assert_eq!(held(&a)["held_bytes"], 0);
    let third_id = copies(&c).remove(0).0;
    call(&c, "group_leave", json!({"group":data_encoding::HEXLOWER.encode(&group)}));
    common::wait("leaving makes the installed copy ordinary local inventory", 90, || scoped::item_status(&c, &third_id).is_null());
    assert_eq!(copies(&c), vec![(third_id.clone(), b"active group version".to_vec())]);
    assert_eq!(held(&c)["items"], json!([]));
    let restored_file = c.circles().file_path(&third_id, Folder::Models, "shared.gguf").unwrap();
    c.circles().record_delete(&third_id).unwrap();
    assert!(!restored_file.exists(), "a later local delete releases the restored private files");
    assert!(held(&c)["items"].as_array().unwrap().is_empty());
    for engine in [a, b, c] { engine.close(); }
}

fn held(engine: &SyncEngine) -> serde_json::Value {
    call(engine, "group_recovery_list", json!({"includeExpired":true}))
}

#[test]
fn local_group_delete_holds_only_with_an_enabled_publication() {
    use cache_sync::circles::{Folder, Kind, Selection};
    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let engine = scoped::auto_engine(&tmp.path().join("engine"), "Publisher", &hub);
    let root = tmp.path().join("models");
    let file = root.join("manual.gguf");
    scoped::put(&file, b"manual deletion");
    engine.register_circle_root(Folder::Models, &root).unwrap();
    engine.rescan_circle_items().unwrap();
    let id = scoped::installed(&engine, Kind::Models, Folder::Models, "manual.gguf").remove(0).0;
    let delete = || engine.call("group_delete_item", &json!({"id":id}));
    // No group publishes the item: nothing is held, and the caller deletes the file itself (held:false).
    let not_held = |result: anyhow::Result<Value>| assert_eq!(result.unwrap(), json!({"ok":true,"held":false}));
    not_held(delete());
    let group = scoped::group(&engine, "Publication");
    let request = scoped::scope(&engine, group, Kind::Models);
    scoped::enable(&engine, request);
    let mut selection = Selection { enabled: true, ..Default::default() };
    selection.items.insert(id.clone(), false);
    engine.circles().set_selection(request.circle, selection).unwrap();
    not_held(delete());
    engine.circles().set_selection(request.circle, Selection::default()).unwrap();
    not_held(delete());
    assert_eq!(std::fs::read(&file).unwrap(), b"manual deletion");
    scoped::enable(&engine, request);
    assert_eq!(delete().unwrap(), json!({"ok":true}));
    engine.rescan_circle_items().unwrap();
    assert!(!file.exists(), "the engine must hold the original before returning");
    assert!(scoped::installed(&engine, Kind::Models, Folder::Models, "manual.gguf").is_empty());
    assert_eq!(engine.circles().items(Kind::Models).keys().collect::<Vec<_>>(), vec![&id]);
    assert_eq!(held(&engine)["items"][0]["parent"], "Deleted by Publisher · Publication");
    engine.close();
}

enum HoldInterruption {
    EditedSecondFile,
    StaleBinding { moved: bool },
}

fn interrupted_group_hold(interruption: HoldInterruption) {
    use cache_sync::circles::{Folder, Kind};

    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let dir = tmp.path().join("receiver");
    let receiver = scoped::auto_engine(&dir, "Publisher", &hub);
    let author = scoped::auto_engine(&tmp.path().join("author"), "Deleter", &hub);
    let group = scoped::group(&receiver, "Before rename");
    scoped::join(&receiver, &author, group, false);
    let request = scoped::scope(&receiver, group, Kind::Models);
    let root = tmp.path().join("models");
    let first = root.join("bundle/first.gguf");
    let second = root.join("bundle/second.gguf");
    scoped::put(&first, b"first");
    scoped::put(&second, b"second");
    call(&receiver, "share_add", json!({"id":"models","path":root}));
    scoped::enable(&receiver, request);
    scoped::enable(&author, request);
    scoped::negotiate(&receiver, &author, group);
    let copies = || scoped::installed(&author, Kind::Models, Folder::Models, "bundle/first.gguf");
    common::wait("the author receives the two-file model", 60, || copies().len() == 1);
    let pause = dir.join("hold-group-recovery-hash");
    std::fs::write(&pause, b"").unwrap();
    let id = copies().remove(0).0;
    call(&author, "group_delete_item", json!({"id":id}));
    let op = held(&author)["items"][0]["id"].as_str().unwrap().to_owned();
    common::wait("the receiver has queued the delete", 30, || dir.join("group-recovery-hash-waiting").exists());
    let moved = !matches!(interruption, HoldInterruption::StaleBinding { moved: false });
    if moved {
        let held_path = dir.join(".group-recently-deleted").join(&op).join("models/bundle/first.gguf");
        std::fs::create_dir_all(held_path.parent().unwrap()).unwrap();
        std::fs::rename(&first, held_path).unwrap();
    }
    let stale = matches!(interruption, HoldInterruption::StaleBinding { .. });
    let mut author = Some(author);
    if stale {
        call(&receiver, "test_group_rename_now", json!({"group":data_encoding::HEXLOWER.encode(&group),"name":"After rename"}));
        author.take().unwrap().close();
    } else {
        std::fs::write(&second, b"edited while the first file is held").unwrap();
    }
    std::fs::remove_file(pause).unwrap();
    common::wait_dbg("the interrupted hold releases its locks", 15, || {
        held(&receiver)["files_pending"] == false && held(&receiver)["items"].as_array().unwrap().len() == usize::from(moved)
    }, || format!("Recovery: {}\nReceiver: {}", held(&receiver), common::brief(&receiver)));
    if moved {
        assert_eq!(held(&receiver)["items"][0]["bytes"], 5);
        assert_eq!(call(&receiver, "group_recovery_restore", json!({"key":format!("group:{op}"),"reshare":true}))["ok"], true);
    }
    assert_eq!(std::fs::read(&first).unwrap(), b"first");
    let expected: &[u8] = if stale { b"second" } else { b"edited while the first file is held" };
    assert_eq!(std::fs::read(&second).unwrap(), expected);
    receiver.close();
    if let Some(author) = author { author.close(); }
}

#[test]
fn a_group_hold_with_an_edited_second_file_is_listed_and_restorable() {
    interrupted_group_hold(HoldInterruption::EditedSecondFile);
}

#[test]
fn a_stale_group_hold_settles_renamed_files_while_the_author_is_offline() {
    interrupted_group_hold(HoldInterruption::StaleBinding { moved: true });
}

#[test]
fn a_stale_group_hold_leaves_untouched_files_while_the_author_is_offline() {
    interrupted_group_hold(HoldInterruption::StaleBinding { moved: false });
}

#[test]
fn local_group_delete_records_a_tombstone_after_the_original_is_missing() {
    use cache_sync::circles::{Folder, Kind, Operation};
    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let engine = scoped::auto_engine(&tmp.path().join("engine"), "Publisher", &hub);
    let root = tmp.path().join("models");
    let file = root.join("manual.gguf");
    scoped::put(&file, b"manual deletion");
    engine.register_circle_root(Folder::Models, &root).unwrap();
    engine.rescan_circle_items().unwrap();
    let id = scoped::installed(&engine, Kind::Models, Folder::Models, "manual.gguf").remove(0).0;
    let group = scoped::group(&engine, "Publication");
    let request = scoped::scope(&engine, group, Kind::Models);
    scoped::enable(&engine, request);
    let before = engine.circles().view(request.circle).counter;
    std::fs::remove_file(&file).unwrap();
    engine.rescan_circle_items().unwrap();
    assert_eq!(call(&engine, "group_delete_item", json!({"id":id})), json!({"ok":true}));
    assert!(engine.circles().changes_since(request.circle, before).changes.iter().any(|change| {
        change.item == id && change.operation == Operation::Delete
    }));
    assert_eq!(held(&engine)["items"], json!([]));
    engine.close();
}

#[test]
fn local_group_delete_is_refused_when_group_exchange_is_disabled() {
    use cache_sync::circles::{Folder, Kind};
    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let dir = tmp.path().join("engine");
    let engine = scoped::auto_engine(&dir, "Publisher", &hub);
    let root = tmp.path().join("models");
    let file = root.join("manual.gguf");
    scoped::put(&file, b"manual deletion");
    engine.register_circle_root(Folder::Models, &root).unwrap();
    engine.rescan_circle_items().unwrap();
    let id = scoped::installed(&engine, Kind::Models, Folder::Models, "manual.gguf").remove(0).0;
    let group = scoped::group(&engine, "Publication");
    scoped::enable(&engine, scoped::scope(&engine, group, Kind::Models));
    engine.close();

    let engine = scoped::configured_engine(&dir, "Publisher", json!({"group_exchange":false}));
    let error = engine.call("group_delete_item", &json!({"id":id})).unwrap_err();
    assert_eq!(error.to_string(), "group sync refused");
    assert!(file.exists());
    assert_eq!(held(&engine)["items"], json!([]));
    engine.close();
}

#[test]
fn group_file_delete_refuses_a_published_notebook_package() {
    use cache_sync::circles::{Circle, Folder, Kind};

    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let engine = scoped::auto_engine(tmp.path(), "Author", &hub);
    let group = scoped::group(&engine, "Notebooks");
    let group_id = data_encoding::HEXLOWER.encode(&group);
    let circle = Circle::group(group, Kind::Notebooks);
    let uuid = "a9649521-2286-4695-a40d-76aea555d4fb";
    call(&engine, "group_notebook_select", json!({"group":group_id,"enabled":true,"choices":{}}));
    let scope = call(&engine, "group_notebook_status", json!({}))["circles"][0].clone();
    let mut publish = scope.clone();
    publish["uuid"] = json!(uuid);
    publish["body"] = json!(json!({"version":2,"entries":{}}).to_string());
    publish["media"] = json!({});
    call(&engine, "group_notebook_publish", publish);
    let mut keep = scope;
    keep["keep"] = json!([uuid]);
    keep["complete"] = json!(true);
    call(&engine, "group_notebook_restrict", keep);

    let id = engine.circles().items(Kind::Notebooks).into_keys().next().unwrap();
    let before = engine.circles().view(circle);
    assert!(before.changes.iter().any(|change| change.item == id));
    let file = engine.circles().file_path(&id, Folder::Notebooks, &format!("{uuid}/book.json")).unwrap();
    let error = engine.call("group_delete_item", &json!({"id":id})).unwrap_err();
    assert_eq!(error.to_string(), "group sync refused");
    assert_eq!(engine.circles().view(circle), before);
    assert!(file.exists());
    assert_eq!(held(&engine)["items"], json!([]));
    engine.close();
}

#[test]
fn linked_delete_defaults_to_the_held_store_and_can_still_use_the_switch() {
    use cache_sync::circles::{Folder, Kind};
    use std::os::unix::fs::symlink;
    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let source = scoped::auto_engine(&tmp.path().join("source"), "Linked sender", &hub);
    let receiver_dir = tmp.path().join("receiver");
    let receiver = scoped::auto_engine(&receiver_dir, "Linked receiver", &hub);
    let root = tmp.path().join("models");
    let copy = tmp.path().join("copy");
    let alias = tmp.path().join("shared-storage");
    scoped::put(&root.join("hard.gguf"), b"old hard delete");
    scoped::put(&root.join("held.gguf"), b"held linked delete");
    std::fs::create_dir(&copy).unwrap();
    symlink(&copy, &alias).unwrap();
    scoped::link(&source, &receiver);
    call(&source, "share_add", json!({"id":"models","path":root}));
    call(&receiver, "share_join", json!({"id":"models","path":alias}));
    common::wait("both linked files", 90, || ["hard.gguf", "held.gguf"].into_iter().all(|name| {
        scoped::installed(&receiver, Kind::Models, Folder::Models, name).len() == 1
    }));
    let hard = receiver_dir.join("test-hard-linked-deletes");
    std::fs::write(&hard, b"").unwrap();
    std::fs::remove_file(root.join("hard.gguf")).unwrap();
    call(&source, "sync_now", json!({}));
    common::wait("the linked delete with holding switched off", 90, || !copy.join("hard.gguf").exists());
    assert_eq!(held(&receiver)["items"], json!([]));
    std::fs::remove_file(hard).unwrap();
    std::fs::remove_file(root.join("held.gguf")).unwrap();
    call(&source, "sync_now", json!({}));
    common::wait("a linked file in the same held store", 90, || {
        !copy.join("held.gguf").exists() && held(&receiver)["items"].as_array().unwrap().len() == 1
    });
    let row = held(&receiver)["items"][0].clone();
    assert_eq!(row["title"], "held.gguf");
    assert_eq!(row["parent"], "Deleted by Linked sender");
    assert_eq!(row["key"], format!("linked:{}", row["id"].as_str().unwrap()));
    common::wait("the linked deletion alert", 15, || call(&receiver, "status", json!({}))["log"].as_array().unwrap().iter().any(|event| {
        event["recoveryKey"] == row["key"] && event["text"] == "Linked sender deleted held.gguf · Restore it from Recently deleted"
    }));
    assert_eq!(call(&receiver, "group_recovery_restore", json!({"id":row["id"]}))["ok"], true);
    common::wait("the restored linked file to sync back", 90, || root.join("held.gguf").exists());
    assert_eq!(std::fs::read(root.join("held.gguf")).unwrap(), b"held linked delete");
    receiver.close();
    source.close();
}
