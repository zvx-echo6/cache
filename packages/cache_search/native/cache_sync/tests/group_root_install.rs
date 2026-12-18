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
    let publisher = group::auto_engine(&tmp.path().join("publisher-sync"), "Sender", &hub);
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
        (Folder::Videos, "downloads/site/video/manifest.json", br#"{"title":"Video"}"#),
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
    common::call(&receiver, "groups_set_enabled", json!({"on":false}));
    let frozen = receiver.test_scan_share("models", &roots["models"]).unwrap();
    assert!(frozen["files"]["model.gguf"].is_object(), "{frozen}");
    assert_eq!(fs::read(model).unwrap(), b"weights");
    receiver.close();
    publisher.close();
}
