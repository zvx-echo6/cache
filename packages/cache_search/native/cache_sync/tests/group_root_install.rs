//! The real group receiver writes app inventory and the linked scan shares only eligible files.
#![cfg(all(debug_assertions, any(target_os = "linux", target_os = "android")))]

mod common;
#[path = "support/group_serving.rs"]
mod group;

use cache_layers::{store::{Store, Table}, Inner, LayersCfg};
use cache_sync::circles::{Folder, Kind};
use serde_json::json;
use std::{fs, path::Path, time::{Duration, SystemTime}};

fn settled(path: &Path) {
    fs::File::open(path).unwrap().set_modified(SystemTime::now() - Duration::from_secs(60)).unwrap();
}

#[test]
fn received_group_files_use_the_app_roots_and_linked_origin_policy() {
    let tmp = tempfile::tempdir().unwrap();
    let folders = [Folder::Library, Folder::Libraries, Folder::Maps, Folder::Models, Folder::Videos];
    let provider_root = tmp.path().join("provider");
    let app_root = tmp.path().join("app");
    let roots: std::collections::BTreeMap<_, _> = folders.iter().map(|folder| {
        let path = app_root.join(folder.name());
        fs::create_dir_all(&path).unwrap();
        fs::create_dir_all(provider_root.join(folder.name())).unwrap();
        (folder.name(), path)
    }).collect();
    let hub = common::hub();
    let publisher_roots: std::collections::BTreeMap<_, _> = folders.iter()
        .map(|folder| (folder.name(), provider_root.join(folder.name()))).collect();
    let publisher = group::configured_engine(&tmp.path().join("publisher-sync"), "Sender", json!({
        "group_inventory_roots":publisher_roots, "rns_interfaces":{"tcp_connect":hub,"ingress_control":false},
    }));
    let app_sync = tmp.path().join("app-sync");
    let receiver = group::configured_engine(&app_sync, "Receiver", json!({
        "group_inventory_roots":roots, "rns_interfaces":{"tcp_connect":hub,"ingress_control":false},
    }));
    let layer_path = "store-share/topographic/member.sqlite";
    let source = tmp.path().join("writer.sqlite");
    let store = Store::open(&source, true).unwrap();
    store.put_batch(Table::Tiles, &[(1, 0, 0, b"group tile".to_vec())], "v1").unwrap();
    let snapshot = provider_root.join("maps").join(layer_path);
    fs::create_dir_all(snapshot.parent().unwrap()).unwrap();
    Store::export_to(&source, &snapshot, "publisher snapshot").unwrap();
    settled(&snapshot);
    drop(store);
    let files = [
        (Folder::Library, "guide.zim", b"archive".as_slice()),
        (Folder::Libraries, "guides/document.pdf", b"document"),
        (Folder::Models, "model.gguf", b"weights"),
        (Folder::Videos, "downloads/site/video/video.mp4", b"media"),
        (Folder::Videos, "downloads/site/video/manifest.json", br#"{"title":"Video","instance":"site","uuid":"video","file":"video.mp4"}"#),
    ];
    for (folder, relative, bytes) in files {
        let path = provider_root.join(folder.name()).join(relative);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, bytes).unwrap();
        settled(&path);
    }
    for folder in folders {
        publisher.register_circle_root(folder, &provider_root.join(folder.name())).unwrap();
        common::call(&receiver, "register_circle_root", json!({"folder":folder, "path":roots[folder.name()]}));
    }
    let group = group::group(&publisher, "Family fixture");
    group::join(&publisher, &receiver, group, false);
    group::negotiate(&publisher, &receiver, group);
    publisher.rescan_circle_items().unwrap();
    for kind in [Kind::Library, Kind::Maps, Kind::Models, Kind::Videos] {
        group::enable(&receiver, group::scope(&receiver, group, kind));
        group::enable(&publisher, group::scope(&publisher, group, kind));
    }
    common::wait_dbg("all group packages are available in the receiver's app folders", 100, || {
        files.iter().all(|(folder, relative, bytes)| {
            fs::read(roots[folder.name()].join(relative)).is_ok_and(|found| found == *bytes)
        }) && roots["maps"].join(layer_path).is_file()
    }, || fs::read_to_string(app_sync.join("cache.log")).unwrap_or_default());
    let layers = Inner::open(LayersCfg {
        dir: roots["maps"].to_string_lossy().into_owned(), defs_dirs: Vec::new(),
        catalogue_urls: Vec::new(), cache_max_bytes: 1 << 20, online: false,
    }).unwrap();
    let stores = layers.peer_stores("topographic");
    assert_eq!(stores.len(), 1);
    assert_eq!(stores[0].store.get(1, 0, 0).unwrap().unwrap(), b"group tile");

    let model = roots["models"].join("model.gguf");
    let item = common::call(&receiver, "group_item_for_path", json!({"path": model}))["item"].clone();
    assert_eq!(item["kind"], "models");
    assert_eq!(item["active_circles"].as_array().unwrap().len(), 1);
    let local = roots["models"].join("ordinary.gguf");
    fs::write(&local, b"ordinary model").unwrap();
    settled(&local);
    settled(&model);
    let offered = receiver.test_scan_share("models", &roots["models"]).unwrap();
    assert!(offered["files"]["ordinary.gguf"].is_object(), "{offered}");
    let expect_group = std::env::var_os("CACHE_EC_EXPECT_LINKED_GROUPS").is_some();
    assert_eq!(offered["files"]["model.gguf"].is_object(), expect_group, "{offered}");

    // A received copy keeps the publication's identity while its edits carry
    // the editing member's clock and travel to other members.
    let published_model = provider_root.join("models/model.gguf");
    receiver.rescan_circle_items().unwrap();
    let original = fs::metadata(&model).unwrap();
    fs::write(&model, b"edit-A!").unwrap();
    fs::File::open(&model).unwrap().set_modified(original.modified().unwrap()).unwrap();
    let edited = fs::metadata(&model).unwrap();
    assert_eq!(edited.len(), original.len());
    assert_eq!(edited.modified().unwrap(), original.modified().unwrap());
    receiver.rescan_circle_items().unwrap();
    common::wait("the first edit replaces the original on the publisher", 90, || {
        fs::read(&published_model).is_ok_and(|bytes| bytes == b"edit-A!")
    });
    let by = |engine: &cache_sync::SyncEngine| {
        engine.circles().items(Kind::Models).values().find_map(|item| {
            item.manifest.files.iter().find(|file| file.path == "model.gguf").map(|file| file.entry.ver.by.clone())
        })
    };
    assert_eq!(by(&publisher), Some(group::key(&receiver).to_string()));
    fs::write(&published_model, b"later edit on publisher").unwrap();
    settled(&published_model);
    publisher.rescan_circle_items().unwrap();
    common::wait("the later edit replaces the receiver's version", 90, || {
        fs::read(&model).is_ok_and(|bytes| bytes == b"later edit on publisher")
    });
    assert_eq!(by(&receiver), Some(group::key(&publisher).to_string()));
    let linked = receiver.test_scan_share("models", &roots["models"]).unwrap();
    assert_eq!(linked["files"]["model.gguf"].is_object(), expect_group, "{linked}");
    let damaged = roots["library"].join("guide.zim");
    let damaged_id = common::call(&receiver, "group_item_for_path", json!({"path":damaged}))["item"]["id"].clone();
    fs::remove_file(&damaged).unwrap();
    fs::create_dir(&damaged).unwrap();
    let newer = provider_root.join("models/another.gguf");
    group::put(&newer, b"an unaffected group model");
    publisher.rescan_circle_items().unwrap();
    common::wait("another package arrives while a rooted file is a directory", 90, || roots["models"].join("another.gguf").is_file());
    let status = common::call(&receiver, "group_snapshot", json!({}));
    let library = status["groups"][0]["kinds"].as_array().unwrap().iter().find(|kind| kind["kind"] == "library").unwrap();
    assert!(library["selection"].as_array().unwrap().iter().any(|row| {
        row["id"] == damaged_id && row["status"] == "unavailable" && row["reason"] == "root_file_unavailable"
    }), "{library}");
    common::call(&receiver, "groups_set_enabled", json!({"on":false}));
    settled(&model);
    let frozen = receiver.test_scan_share("models", &roots["models"]).unwrap();
    assert!(frozen["files"]["model.gguf"].is_object(), "{frozen}");
    assert_eq!(fs::read(&model).unwrap(), b"later edit on publisher");
    assert_eq!(common::call(&receiver, "group_item_for_path", json!({"path":model})), json!({"enabled":true,"item":null}));
    assert_eq!(common::call(&receiver, "group_item_for_path", json!({"unit":{"folder":"models","name":"model.gguf"}}))["item"], json!(null));
    assert!(receiver.call("group_delete_item", &json!({"id":item["id"]})).is_err());
    fs::remove_file(&model).unwrap();
    receiver.rescan_circle_items().unwrap();
    assert_eq!(fs::read(&published_model).unwrap(), b"later edit on publisher");
    assert_eq!(common::call(&receiver, "group_recovery_list", json!({}))["items"], json!([]));
    common::call(&receiver, "groups_set_enabled", json!({"on":true}));
    common::wait("the group offers the model again without replaying the local delete", 90, || {
        // EC retains the former item's path claim and may install at a suffix.
        fs::read_dir(&roots["models"]).unwrap().flatten().any(|entry| {
            fs::read(entry.path()).is_ok_and(|bytes| bytes == b"later edit on publisher")
                && receiver.call("group_item_for_path", &json!({"path":entry.path()})).is_ok_and(|row| {
                    row["item"]["active_circles"].as_array().is_some_and(|circles| !circles.is_empty())
                })
        })
    });
    assert_eq!(fs::read(&published_model).unwrap(), b"later edit on publisher");
    assert_eq!(common::call(&publisher, "group_recovery_list", json!({}))["items"], json!([]));
    let live = fs::read_dir(&roots["models"]).unwrap().flatten().map(|entry| entry.path())
        .find(|path| {
            fs::read(path).is_ok_and(|bytes| bytes == b"later edit on publisher")
                && common::call(&receiver, "group_item_for_path", json!({"path":path}))["item"]["active_circles"]
                    .as_array().is_some_and(|circles| !circles.is_empty())
        }).unwrap();
    let group = data_encoding::HEXLOWER.encode(&group);
    let narrowed = common::call(&receiver, "group_share_narrow", json!({"group":group,"kind":"models","draft":{"enabled":false}}));
    assert!(narrowed.get("error").is_none(), "{narrowed}");
    assert_eq!(fs::read(&live).unwrap(), b"later edit on publisher");
    let catalogue = receiver.circles().items(Kind::Models);
    let relative = live.file_name().unwrap().to_str().unwrap();
    assert!(catalogue.values().any(|item| {
        item.origin == cache_sync::circles::Origin::Local && item.manifest.files.iter().any(|file| file.path == relative)
    }));
    settled(&live);
    let offered = receiver.test_scan_share("models", &roots["models"]).unwrap();
    assert!(offered["files"][relative].is_object(), "{offered}");
    receiver.close();
    publisher.close();
}

#[test]
fn group_only_runs_group_transfers_without_linked_rounds() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let sender_dir = tmp.path().join("sender-sync");
    let receiver_dir = tmp.path().join("receiver-sync");
    let sender_models = tmp.path().join("sender-models");
    let receiver_models = tmp.path().join("receiver-models");
    let sender_files = tmp.path().join("sender-files");
    let receiver_files = tmp.path().join("receiver-files");
    for path in [&sender_models, &receiver_models, &sender_files, &receiver_files] {
        fs::create_dir(path).unwrap();
    }
    let sender = group::configured_engine(&sender_dir, "Sender", json!({
        "group_inventory_roots":{"models":sender_models},
        "rns_interfaces":{"tcp_connect":hub,"ingress_control":false},
    }));
    let open_receiver = |group_only| group::configured_engine(&receiver_dir, "Receiver", json!({
        "group_only":group_only,
        "group_inventory_roots":{"models":receiver_models},
        "rns_interfaces":{"tcp_connect":hub,"ingress_control":false},
    }));
    let receiver = open_receiver(false);
    group::link(&sender, &receiver);
    let group = group::group(&sender, "Family fixture");
    group::join(&sender, &receiver, group, true);
    receiver.close();

    let receiver = open_receiver(true);
    assert_eq!(common::call(&receiver, "status", json!({}))["peers"][0]["id"], group::key(&sender).to_string());
    receiver.register_circle_root(Folder::Models, &receiver_models).unwrap();
    sender.register_circle_root(Folder::Models, &sender_models).unwrap();
    group::put(&sender_files.join("from-sender.txt"), b"sender's Linked file");
    group::put(&receiver_files.join("from-receiver.txt"), b"receiver's Linked file");
    common::call(&sender, "share_add", json!({"id":"files","path":sender_files}));
    common::call(&receiver, "share_add", json!({"id":"files","path":receiver_files}));
    common::call(&receiver, "share_add", json!({"id":"models","path":receiver_models}));
    group::put(&sender_models.join("from-sender.gguf"), b"sender's group model");
    group::put(&receiver_models.join("from-receiver.gguf"), b"receiver's group model");
    group::enable(&sender, group::scope(&sender, group, Kind::Models));
    group::enable(&receiver, group::scope(&receiver, group, Kind::Models));
    group::negotiate(&sender, &receiver, group);
    common::wait_dbg("group models arrive in both directions", 90, || {
        fs::read(receiver_models.join("from-sender.gguf")).is_ok_and(|bytes| bytes == b"sender's group model")
            && fs::read(sender_models.join("from-receiver.gguf")).is_ok_and(|bytes| bytes == b"receiver's group model")
    }, || format!("sender: {}\nreceiver: {}\nsender group: {}\nreceiver group: {}",
        common::brief(&sender), common::brief(&receiver),
        common::call(&sender, "group_snapshot", json!({})), common::call(&receiver, "group_snapshot", json!({}))));
    assert_eq!(common::call(&receiver, "group_snapshot", json!({}))["enabled"], true);
    assert!(common::call(&receiver, "group_item_for_path", json!({"path":receiver_models.join("from-sender.gguf")}))["item"].is_object());

    common::call(&receiver, "network_changed", json!({}));
    let sync = common::call(&receiver, "sync_now", json!({"peer":group::key(&sender)}));
    assert_eq!(sync["round"]["blocked"], "group_only", "{sync}");
    let remote = common::call(&sender, "test_group_raw", json!({
        "peer":group::key(&receiver),"path":"/cache/summary"
    }));
    assert_eq!(remote["ok"], false, "{remote}");
    assert_eq!(remote["error"], "Linked sync is disabled for this run", "{remote}");
    let asked = common::call(&receiver, "test_asked", json!({}));
    for field in ["summary", "diff", "full", "entries", "notice_sent", "notice_got"] {
        assert_eq!(asked[field], 0, "{asked}");
    }
    assert_eq!(common::call(&receiver, "status", json!({}))["rounds"], 0);
    assert!(!receiver_dir.join("index/files.json").exists());
    assert!(!receiver_dir.join("index/models.json").exists());
    assert!(!receiver_files.join("from-sender.txt").exists());
    assert!(!sender_files.join("from-receiver.txt").exists());
    receiver.close();

    let receiver = open_receiver(false);
    common::wait("Linked exchanges the files after reopening with group_only false", 90, || {
        fs::read(receiver_files.join("from-sender.txt")).is_ok_and(|bytes| bytes == b"sender's Linked file")
            && fs::read(sender_files.join("from-receiver.txt")).is_ok_and(|bytes| bytes == b"receiver's Linked file")
    });
    assert!(receiver_dir.join("index/files.json").is_file());
    receiver.close();
    sender.close();
}

#[test]
fn restoring_a_locally_deleted_linked_copy_offers_it_to_its_peer_again() {
    use cache_sync::circles::{Origin, Selection};
    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let author = group::auto_engine(&tmp.path().join("author-sync"), "Author", &hub);
    let replica = group::auto_engine(&tmp.path().join("replica-sync"), "Replica", &hub);
    group::link(&author, &replica);
    let a = tmp.path().join("author");
    let b = tmp.path().join("replica");
    let name = "linked.gguf";
    let bytes = b"weights from Linked";
    fs::create_dir(&b).unwrap();
    group::put(&a.join(name), bytes);
    common::call(&author, "share_add", json!({"id":"models","path":a}));
    common::call(&replica, "share_add", json!({"id":"models","path":b}));
    common::wait("the Linked model to be catalogued on the replica", 90, || {
        fs::read(b.join(name)).is_ok_and(|found| found == bytes)
            && replica.circles().items(Kind::Models).values().any(|item| item.origin == Origin::Linked)
    });
    let id = group::installed(&replica, Kind::Models, Folder::Models, name).remove(0).0;
    let group_id = group::group(&replica, "Restore fixture");
    let circle = group::scope(&replica, group_id, Kind::Models).circle;
    replica.circles().set_selection(circle, Selection {
        enabled: true, items: [(id.clone(), true)].into(), ..Default::default()
    }).unwrap();
    for engine in [&author, &replica] {
        common::call(engine, "set_policy", json!({"network":false}));
    }
    assert_eq!(common::call(&replica, "group_delete_item", json!({"id":id}))["ok"], true);
    assert!(!b.join(name).exists());
    let held = common::call(&replica, "group_recovery_list", json!({}));
    assert_eq!(common::call(&replica, "group_recovery_restore", json!({"key":held["items"][0]["key"],"reshare":true}))["ok"], true);
    assert_eq!(replica.circles().items(Kind::Models)[&id].origin, Origin::Linked);
    settled(&b.join(name));
    common::call(&replica, "test_round", json!({}));
    let view = common::call(&replica, "test_view", json!({"peer":group::key(&author)}));
    let file = view["shares"].as_array().unwrap().iter().find(|share| share["id"] == "models")
        .expect("the Linked models share")["index"]["files"][name].clone();
    assert!(file.is_object() && file["d"] != true, "{view}");
    assert_eq!(fs::read(a.join(name)).unwrap(), bytes);
    assert_eq!(fs::read(b.join(name)).unwrap(), bytes);
    let updated = b"edit after restoring the Linked model";
    group::put(&b.join(name), updated);
    for engine in [&author, &replica] {
        common::call(engine, "set_policy", json!({"network":true}));
    }
    common::wait("a restored model's edit to reach its Linked peer", 90, || {
        fs::read(a.join(name)).is_ok_and(|found| found == updated)
    });
    replica.close();
    author.close();
}

#[test]
fn device_groups_off_then_on_reuses_an_identical_rooted_model() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let a = tmp.path().join("a-models");
    let b = tmp.path().join("b-models");
    let path = b.join("same.gguf");
    group::put(&a.join("same.gguf"), b"one group model");
    fs::create_dir(&b).unwrap();
    let source = group::auto_engine(&tmp.path().join("source"), "Source", &hub);
    let receiver = group::configured_engine(&tmp.path().join("receiver"), "Receiver", json!({
        "group_inventory_roots":{"models":b},
        "rns_interfaces":{"tcp_connect":hub,"ingress_control":false},
    }));
    source.register_circle_root(Folder::Models, &a).unwrap();
    receiver.register_circle_root(Folder::Models, &b).unwrap();
    let id = group::group(&source, "Reuse fixture");
    group::join(&source, &receiver, id, false);
    group::enable(&source, group::scope(&source, id, Kind::Models));
    group::enable(&receiver, group::scope(&receiver, id, Kind::Models));
    group::negotiate(&source, &receiver, id);
    common::wait("the first group installation", 90, || {
        receiver.call("group_item_for_path", &json!({"path":path})).is_ok_and(|row| row["item"]["id"].is_string())
    });
    let item = common::call(&receiver, "group_item_for_path", json!({"path":path}))["item"]["id"].clone();
    common::call(&receiver, "groups_set_enabled", json!({"on":false}));
    assert_eq!(common::call(&receiver, "group_item_for_path", json!({"path":path}))["item"], json!(null));
    receiver.rescan_circle_items().unwrap();
    common::call(&receiver, "groups_set_enabled", json!({"on":true}));
    let model_count = || fs::read_dir(&b).unwrap().flatten().filter(|entry| entry.path().extension().is_some_and(|ext| ext == "gguf")).count();
    common::wait("re-enable settles on an active item or creates a second copy", 60, || {
        model_count() > 1 || receiver.circles().items(Kind::Models).iter().any(|(id, found)| {
            json!(id) == item && matches!(found.origin, cache_sync::circles::Origin::Group(_))
        })
    });
    assert_eq!(model_count(), 1);
    assert_eq!(common::call(&receiver, "group_item_for_path", json!({"path":path}))["item"]["id"], item);
    receiver.close();
    source.close();
}
