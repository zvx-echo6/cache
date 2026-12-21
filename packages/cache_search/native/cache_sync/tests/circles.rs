use std::{
    fs::{self, File, FileTimes},
    path::Path,
    time::{Duration, SystemTime},
};

use cache_sync::{
    circles::{Circle, Folder, GroupPublication, Kind, Manifest, ManifestFile, Origin, Selection, SettingsMode},
    index::{Entry, Ver},
    Config, SyncEngine,
};
use serde_json::{json, Value};

#[path = "support/circle_upgrade.rs"]
mod upgrade;

fn open(dir: &Path) -> SyncEngine {
    open_with_inventory(dir, json!({}))
}

fn open_with_inventory(dir: &Path, roots: Value) -> SyncEngine {
    let cfg: Config = serde_json::from_value(json!({
        "dir": dir, "reticulum": false, "group_inventory_roots": roots
    })).unwrap();
    SyncEngine::open(cfg).unwrap()
}

fn seed_groups(dir: &Path, groups: &[([u8; 16], &str)]) {
    let (owner, _) = cache_sync::identity::load_or_create(dir).unwrap();
    let saved = cache_groups::Saved {
        groups: groups
            .iter()
            .map(|&(id, name)| {
                let roster = cache_groups::Roster::create(id, name, &owner, [5; 64], 10);
                cache_groups::GroupState::new(roster).unwrap()
            })
            .collect(),
        ..Default::default()
    };
    saved.save(&dir.join("groups.json")).unwrap();
}

fn call(e: &SyncEngine, method: &str, args: Value) -> Value {
    e.call(method, &args).unwrap()
}

fn put(path: &Path, contents: &[u8]) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, contents).unwrap();
    File::open(path)
        .unwrap()
        .set_times(FileTimes::new().set_modified(SystemTime::now() - Duration::from_secs(10)))
        .unwrap();
}

fn enable(e: &SyncEngine, circle: Circle) {
    e.circles()
        .set_selection(
            circle,
            Selection {
                enabled: true,
                ..Default::default()
            },
        )
        .unwrap();
}

fn manifest_file(folder: Folder, path: &str, bytes: &[u8]) -> ManifestFile {
    ManifestFile {
        folder,
        path: path.into(),
        entry: Entry {
            hash: blake3::hash(bytes).to_hex().to_string(),
            size: bytes.len() as u64,
            deleted: false,
            ver: Ver {
                at: 1,
                by: "publisher".into(),
            },
            hist: vec![],
            ctr: 0,
        },
    }
}

#[test]
fn upgrade_keeps_the_saved_links_and_starts_each_kind_of_each_group_empty() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("sync");
    let root = tmp.path().join("libraries");
    let original = upgrade::seed(&dir, &root);
    let groups = [[1; 16], [2; 16]];
    seed_groups(&dir, &[(groups[0], "Family"), (groups[1], "Trip")]);
    let engine = open(&dir);
    call(&engine, "test_round", json!({}));
    assert_eq!(fs::read(dir.join("sync.json")).unwrap(), original);
    let linked = call(&engine, "test_view", json!({"peer": "legacy-peer"}));
    assert!(linked["shares"][0]["index"]["files"]["archive/content.zim"].is_object());
    assert_eq!(linked["link"]["v"]["mode"], "send");
    assert_eq!(engine.circles().view(Circle::linked(Kind::Library)).changes.len(), 1);
    assert_linked_wire(&engine);
    engine.close();

    let engine = open(&dir);
    let stored_groups = cache_groups::Saved::load(&dir.join("groups.json")).unwrap();
    assert_eq!(stored_groups.groups.len(), 2);
    for id in groups {
        for kind in [
            Kind::Library,
            Kind::Maps,
            Kind::Models,
            Kind::Videos,
            Kind::Notebooks,
            Kind::Settings,
            Kind::ApiKeys,
        ] {
            let circle = Circle::group(id, kind);
            assert_eq!(engine.circles().selection(circle), Selection::default());
            assert_eq!(engine.circles().view(circle), Default::default());
        }
    }
    assert_eq!(fs::read(dir.join("sync.json")).unwrap(), original);
    assert_eq!(
        call(&engine, "test_view", json!({"peer": "legacy-peer"}))["shares"],
        linked["shares"]
    );
    assert_linked_wire(&engine);
    engine.close();
}

fn assert_linked_wire(engine: &SyncEngine) {
    let expected = [
        include_bytes!("fixtures/e1-legacy/linked-list.json").as_slice(),
        include_bytes!("fixtures/e1-legacy/linked-summary.json").as_slice(),
        include_bytes!("fixtures/e1-legacy/linked-delta.json").as_slice(),
    ];
    for ((name, actual), golden) in upgrade::wire(engine).into_iter().zip(expected) {
        assert_eq!(actual.as_bytes(), golden, "{name}");
    }
}

#[test]
fn two_groups_and_linked_point_at_the_same_item_and_version_on_disk() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("sync");
    let zims = tmp.path().join("zims");
    let root = tmp.path().join("libraries");
    put(&zims.join("Guide.ZIM"), b"zim");
    put(&zims.join("Guide.ZIM.icon.png"), b"picture");
    put(&zims.join("Guide.ZIM.illustration.png"), b"local illustration");
    put(&root.join("my-books/pack.dat"), b"pack");
    put(&root.join("my-books/shard.sqlite"), b"local shard");
    seed_groups(&dir, &[([1; 16], "Family"), ([2; 16], "Trip")]);
    let inventory = json!({"library": zims, "libraries": root});
    let engine = open_with_inventory(&dir, inventory.clone());
    engine.register_circle_root(Folder::Library, &zims).unwrap();
    call(&engine, "share_add", json!({"id":"library","path":zims}));
    call(&engine, "share_add", json!({"id":"libraries","path":root}));
    call(&engine, "test_round", json!({}));
    let linked = Circle::linked(Kind::Library);
    let first = Circle::group([1; 16], Kind::Library);
    let second = Circle::group([2; 16], Kind::Library);
    enable(&engine, first);
    enable(&engine, second);
    let before = engine.circles().view(linked);
    assert_eq!(before.changes.len(), 2);
    let item = before
        .changes
        .iter()
        .find(|c| c.manifest.as_ref().unwrap().files.len() == 2)
        .unwrap();
    let id = item.item.clone();
    assert_eq!(engine.circles().items(Kind::Library).len(), 2);
    assert_eq!(
        engine.circles().file_path(&id, Folder::Library, "Guide.ZIM"),
        Some(zims.join("Guide.ZIM"))
    );
    assert!(!dir.join(".circle-items/items").exists());
    for circle in [first, second] {
        assert!(engine
            .circles()
            .view(circle)
            .changes
            .iter()
            .any(|item| item.item == id && item.version == 1));
    }
    let counters = [linked, first, second].map(|circle| engine.circles().view(circle).counter);
    put(&zims.join("Guide.ZIM"), b"updated zim");
    call(&engine, "test_round", json!({}));
    for (circle, counter) in [linked, first, second].into_iter().zip(counters) {
        let delta = engine.circles().changes_since(circle, counter);
        assert_eq!(delta.counter, counter + 1);
        assert_eq!(delta.changes.len(), 1);
        assert_eq!(delta.changes[0].item, id);
        assert_eq!(delta.changes[0].version, 2);
    }
    engine.close();
    let engine = open_with_inventory(&dir, inventory);
    call(&engine, "test_round", json!({}));
    assert_eq!(engine.circles().items(Kind::Library)[&id].manifest.version, 2);
    let group_counter = engine.circles().view(first).counter;
    call(&engine, "share_remove", json!({"id":"library", "keep_history":true}));
    put(&zims.join("Guide.ZIM"), b"edit while linked is off");
    engine.rescan_circle_items().unwrap();
    let update = engine.circles().changes_since(first, group_counter);
    assert_eq!(update.changes.len(), 1);
    assert_eq!(update.changes[0].item, id);
    assert_eq!(update.changes[0].version, 3);
    call(&engine, "share_add", json!({"id":"library","path":zims}));
    call(&engine, "test_round", json!({}));
    assert_eq!(engine.circles().view(first).counter, update.counter);
    assert_eq!(engine.circles().items(Kind::Library)[&id].manifest.version, 3);
    engine.close();
}

#[test]
fn same_path_imports_have_separate_ids_and_are_confined_through_restart_and_rescan() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("sync");
    let linked_root = tmp.path().join("notebook-share");
    put(&linked_root.join("Camp/linked.md"), b"own");
    let engine = open(&dir);
    call(&engine, "share_add", json!({"id":"notebooks","path":linked_root}));
    let first = Circle::group([1; 16], Kind::Notebooks);
    let second = Circle::group([2; 16], Kind::Notebooks);
    let linked = Circle::linked(Kind::Notebooks);
    enable(&engine, first);
    enable(&engine, second);
    let mut imports = Vec::new();
    for (circle, data) in [(first, b"first".as_slice()), (second, b"second".as_slice())] {
        let source = GroupPublication {
            circle,
            publisher: "a-peer".into(),
            item: "Camp".into(),
        };
        let manifest = Manifest {
            files: vec![
                manifest_file(Folder::Notebooks, "Camp/group.md", data),
                manifest_file(Folder::Notebooks, "photos/group.jpg", b"photo"),
            ],
            ..Default::default()
        };
        let mut ids = Vec::new();
        for _ in 0..2 {
            let stage = engine.circles().begin_import().unwrap();
            put(&stage.path().join("notebooks/Camp/group.md"), data);
            put(&stage.path().join("notebooks/photos/group.jpg"), b"photo");
            ids.push(
                engine
                    .circles()
                    .admit_group_item(stage, source.clone(), manifest.clone())
                    .unwrap(),
            );
        }
        assert_eq!(ids[0], ids[1]);
        imports.push(ids.remove(0));
    }
    assert_ne!(imports[0], imports[1]);
    call(&engine, "test_round", json!({}));
    engine.close();

    let engine = open(&dir);
    call(&engine, "test_round", json!({}));
    for (circle, id) in [first, second].into_iter().zip(&imports) {
        let view = engine.circles().view(circle);
        assert_eq!(view.changes.len(), 1);
        assert_eq!(&view.changes[0].item, id);
        assert!(
            matches!(&engine.circles().items(Kind::Notebooks)[id].origin, Origin::Group(source) if source.circle == circle)
        );
        assert!(engine
            .circles()
            .file_path(id, Folder::Notebooks, "Camp/group.md")
            .unwrap()
            .is_file());
    }
    assert_eq!(fs::read_dir(dir.join(".circle-items/items")).unwrap().count(), 2);
    assert_eq!(fs::read_dir(linked_root.join("Camp")).unwrap().count(), 1);
    assert_eq!(engine.circles().view(linked).changes.len(), 1);
    let path = engine
        .circles()
        .file_path(&imports[0], Folder::Notebooks, "Camp/group.md")
        .unwrap();
    let b_counter = engine.circles().view(second).counter;
    let a_counter = engine.circles().view(first).counter;
    put(&path, b"first edited");
    engine.rescan_circle_items().unwrap();
    assert_eq!(engine.circles().changes_since(first, a_counter).changes[0].version, 2);
    assert_eq!(engine.circles().view(second).counter, b_counter);
    assert!(engine
        .call("share_add", &json!({"id":"wrong","path":path.parent().unwrap()}))
        .is_err());
    engine.circles().select_private_for_linked(&imports[0], true).unwrap();
    assert_eq!(engine.circles().view(linked).changes.len(), 2);
    let mut selection = engine.circles().selection(second);
    selection.items.insert(imports[0].clone(), true);
    engine.circles().set_selection(second, selection).unwrap();
    assert_eq!(engine.circles().view(second).changes.len(), 2);
    assert_eq!(
        engine
            .circles()
            .file_path(&imports[0], Folder::Notebooks, "Camp/group.md"),
        Some(path)
    );
    engine.close();
}

#[test]
fn scans_without_links_use_the_map_region_video_and_model_item_units() {
    let tmp = tempfile::tempdir().unwrap();
    let engine = open(&tmp.path().join("sync"));
    let cases = [
        (
            Folder::Maps,
            Kind::Maps,
            "store-share/roads/peer.sqlite",
            "store/roads.sqlite",
        ),
        (Folder::Regions, Kind::Maps, "tiles/build/1/000/123.gph", "other/tile.gph"),
        (
            Folder::Videos,
            Kind::Videos,
            "downloads/site/id/captions.vtt",
            "weather/latest.json",
        ),
        (Folder::Models, Kind::Models, "chat/weights.gguf", "another.gguf.part"),
    ];
    for (folder, kind, supported, excluded) in cases {
        let root = tmp.path().join(folder.name());
        put(&root.join(supported), b"included");
        put(&root.join(excluded), b"excluded");
        engine.register_circle_root(folder, &root).unwrap();
        enable(&engine, Circle::group([1; 16], kind));
    }
    let regions = tmp.path().join("regions/regions.sqlite");
    rusqlite::Connection::open(regions).unwrap().execute_batch(
        "CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL); INSERT INTO meta VALUES ('build', 'build');"
    ).unwrap();
    let video = tmp.path().join("videos/downloads/site/id");
    put(&video.join("manifest.json"), br#"{"title":"Offline video","instance":"site","uuid":"id","file":"video.mp4","captions":[{"file":"captions.vtt"}]}"#);
    put(&video.join("video.mp4"), b"video");
    engine.rescan_circle_items().unwrap();
    for (kind, count, files) in [(Kind::Maps, 2, 1), (Kind::Videos, 1, 3), (Kind::Models, 1, 1)] {
        let scope = Circle::group([1; 16], kind);
        let view = engine.circles().view(scope);
        assert_eq!(view.changes.len(), count);
        assert!(view
            .changes
            .iter()
            .all(|item| item.manifest.as_ref().unwrap().files.len() == files));
        assert!(engine.circles().view(Circle::linked(kind)).changes.is_empty());
    }
    engine.close();
}

#[test]
fn settings_and_key_names_are_persisted_per_circle() {
    let tmp = tempfile::tempdir().unwrap();
    let settings = Circle::group([1; 16], Kind::Settings);
    let keys = Circle::group([1; 16], Kind::ApiKeys);
    let engine = open(tmp.path());
    let settings_choice = Selection {
        enabled: true,
        settings_mode: SettingsMode::Match,
        settings: ["theme".to_owned()].into(),
        ..Default::default()
    };
    let key_choice = Selection {
        enabled: true,
        key_names: ["example".to_owned()].into(),
        ..Default::default()
    };
    engine
        .circles()
        .set_selection(settings, settings_choice.clone())
        .unwrap();
    engine.circles().set_selection(keys, key_choice.clone()).unwrap();
    engine.close();
    let engine = open(tmp.path());
    assert_eq!(engine.circles().selection(settings), settings_choice);
    assert_eq!(engine.circles().selection(keys), key_choice);
    assert_eq!(
        engine.circles().selection(Circle::group([2; 16], Kind::ApiKeys)),
        Selection::default()
    );
    assert!(engine.circles().items(Kind::Settings).is_empty());
    assert!(engine.circles().items(Kind::ApiKeys).is_empty());
    engine.close();
}

fn assert_linked_scan_works(engine: &SyncEngine) {
    call(engine, "test_round", json!({}));
    let view = call(engine, "test_view", json!({"peer":"legacy-peer"}));
    assert!(view["shares"][0]["index"]["files"]["archive/content.zim"].is_object());
}

fn activity(engine: &SyncEngine) -> Vec<String> {
    call(engine, "status", json!({}))["log"]
        .as_array()
        .unwrap()
        .iter()
        .map(|note| note["text"].as_str().unwrap().to_owned())
        .collect()
}

#[test]
fn a_bad_catalogue_is_kept_and_the_last_good_copy_is_restored() {
    for bytes in [b"".as_slice(), b"{\"items\":", b"not catalogue JSON"] {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("sync");
        upgrade::seed(&dir, &tmp.path().join("libraries"));
        seed_groups(&dir, &[([1; 16], "Family"), ([2; 16], "Trip")]);
        let engine = open(&dir);
        call(&engine, "test_round", json!({}));
        let first = Circle::group([1; 16], Kind::Models);
        let second = Circle::group([2; 16], Kind::Models);
        enable(&engine, first);
        let path = dir.join(".circle-items/catalogue.json");
        let good = fs::read(&path).unwrap();
        enable(&engine, second);
        engine.close();
        fs::write(&path, bytes).unwrap();

        let engine = open(&dir);
        assert!(engine.circles().selection(first).enabled);
        assert!(!engine.circles().selection(second).enabled);
        let restored_bytes = fs::read(&path).unwrap();
        assert_eq!(fs::read(path.with_extension("json.bak")).unwrap(), restored_bytes);
        let mut restored: Value = serde_json::from_slice(&restored_bytes).unwrap();
        let mut expected: Value = serde_json::from_slice(&good).unwrap();
        let old_bridge = expected.as_object_mut().unwrap().remove("bridge").unwrap();
        let new_bridge = restored.as_object_mut().unwrap().remove("bridge").unwrap();
        assert!(new_bridge["cursor"].as_u64().unwrap() > old_bridge["cursor"].as_u64().unwrap());
        for (recovered, old) in restored["circles"]
            .as_array_mut()
            .unwrap()
            .iter_mut()
            .zip(expected["circles"].as_array_mut().unwrap())
        {
            if old["circle"]["audience"].get("Group").is_none() {
                continue;
            }
            let old_generation = old.as_object_mut().unwrap().remove("selection_generation");
            let new_generation = recovered.as_object_mut().unwrap().remove("selection_generation");
            assert!(new_generation.is_some());
            assert_ne!(new_generation, old_generation);
        }
        assert_eq!(restored, expected);
        assert!(activity(&engine)
            .iter()
            .any(|n| n.contains("restored from the last good copy")));
        assert_linked_scan_works(&engine);
        engine.close();
        let kept = fs::read_dir(path.parent().unwrap())
            .unwrap()
            .filter_map(Result::ok)
            .any(|entry| {
                entry
                    .file_name()
                    .to_string_lossy()
                    .starts_with("catalogue.json.damaged")
                    && fs::read(entry.path()).is_ok_and(|original| original == bytes)
            });
        assert!(kept, "the original damaged bytes must be retained");
    }
}

#[test]
fn a_bad_catalogue_without_a_good_backup_starts_empty_and_keeps_both_files() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("sync");
    upgrade::seed(&dir, &tmp.path().join("libraries"));
    let path = dir.join(".circle-items/catalogue.json");
    put(&path, b"truncated main");
    put(&path.with_extension("json.bak"), b"truncated backup");
    let engine = open(&dir);
    assert_eq!(
        engine.circles().selection(Circle::group([6; 16], Kind::Library)),
        Selection::default()
    );
    assert!(activity(&engine).iter().any(|n| n.contains("no good copy")));
    assert_eq!(fs::read(path.with_extension("json.bak")).unwrap(), b"truncated backup");
    assert!(fs::read_dir(path.parent().unwrap())
        .unwrap()
        .filter_map(Result::ok)
        .any(|entry| {
            entry
                .file_name()
                .to_string_lossy()
                .starts_with("catalogue.json.damaged")
                && fs::read(entry.path()).is_ok_and(|bytes| bytes == b"truncated main")
        }));
    assert_linked_scan_works(&engine);
    engine.close();
}

#[cfg(unix)]
#[test]
fn linked_sync_opens_with_a_file_or_symlink_at_the_catalogue_root() {
    for symlink in [false, true] {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("sync");
        let library = tmp.path().join("libraries");
        upgrade::seed(&dir, &library);
        let private = dir.join(".circle-items");
        if symlink {
            // Even a bad alias pointing at an ordinary linked share must
            // leave the linked share available.
            std::os::unix::fs::symlink(&library, &private).unwrap();
        } else {
            fs::write(&private, b"keep this file").unwrap();
        }
        let engine = open(&dir);
        assert!(engine
            .circles()
            .set_selection(
                Circle::group([6; 16], Kind::Library),
                Selection {
                    enabled: true,
                    ..Default::default()
                }
            )
            .is_err());
        assert!(activity(&engine).iter().any(|n| n.contains("catalogue unavailable")));
        assert_linked_scan_works(&engine);
        engine.close();
        if symlink {
            assert!(!library.join("catalogue.json").exists());
            assert!(fs::symlink_metadata(&private).unwrap().is_symlink());
        } else {
            assert_eq!(fs::read(&private).unwrap(), b"keep this file");
        }
    }
}

#[test]
fn a_recreated_unit_is_live_under_a_fresh_id_and_the_old_delete_remains() {
    use cache_sync::circles::Operation;

    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("sync");
    let root = tmp.path().join("models");
    let file = root.join("model.gguf");
    put(&file, b"first version");
    let engine = open(&dir);
    let group = Circle::group([5; 16], Kind::Models);
    let linked = Circle::linked(Kind::Models);
    call(&engine, "share_add", json!({"id":"models","path":root}));
    enable(&engine, group);
    call(&engine, "test_round", json!({}));
    let before = engine.circles().view(linked);
    let old = before.changes[0].item.clone();

    fs::remove_file(&file).unwrap();
    engine.circles().record_delete(&old).unwrap();
    assert!(engine.circles().view(linked).changes.is_empty());
    let path = dir.join(".circle-items/catalogue.json");
    let mut state: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    let old_key = serde_json::to_value(&old).unwrap();
    let old_key = old_key.as_str().unwrap();
    assert_eq!(state["items"][old_key]["linked"], json!([]));
    engine.close();

    // E1 persisted the membership even when it had already recorded the delete.
    state["items"][old_key]["linked"] = json!(["model.gguf"]);
    fs::write(&path, serde_json::to_vec(&state).unwrap()).unwrap();
    put(&file, b"recreated version");
    let engine = open(&dir);
    call(&engine, "test_round", json!({}));
    let live = engine.circles().view(linked);
    assert_eq!(live.changes.len(), 1);
    assert_ne!(live.changes[0].item, old);
    assert_eq!(engine.circles().view(group).changes[0].item, live.changes[0].item);
    assert!(engine
        .circles()
        .changes_since(linked, before.counter)
        .changes
        .iter()
        .any(|c| c.item == old && c.operation == Operation::Delete));
    let state: Value = serde_json::from_slice(&fs::read(path).unwrap()).unwrap();
    assert_eq!(state["items"][old_key]["linked"], json!([]));
    assert_eq!(
        engine
            .circles()
            .file_path(&live.changes[0].item, Folder::Models, "model.gguf"),
        Some(file)
    );
    engine.close();
}

#[test]
fn foreign_current_and_historical_authors_make_local_items_stick_to_linked() {
    use cache_sync::circles::Operation;

    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("sync");
    let root = tmp.path().join("models");
    for name in ["current.gguf", "historical.gguf", "retained.gguf"] {
        put(&root.join(name), b"locally indexed");
    }
    seed_groups(&dir, &[([9; 16], "Family")]);
    let inventory = json!({"models": root});
    let engine = open_with_inventory(&dir, inventory.clone());
    engine.register_circle_root(Folder::Models, &root).unwrap();
    let group = Circle::group([9; 16], Kind::Models);
    call(&engine, "share_add", json!({"id":"models","path":root}));
    enable(&engine, group);
    call(&engine, "test_round", json!({}));
    let before = engine.circles().view(group);
    assert_eq!(before.changes.len(), 3);
    assert!(engine
        .circles()
        .items(Kind::Models)
        .values()
        .all(|item| item.origin == Origin::Local));
    let index_path = dir.join("index/models.json");
    let old = fs::read(&index_path).unwrap();
    engine.close();
    let mut index: Value = serde_json::from_slice(&old).unwrap();
    index["files"]["current.gguf"]["ver"]["by"] = json!("linked-writer");
    index["files"]["historical.gguf"]["hist"] = json!([{"at": 1, "by":"linked-writer"}]);
    fs::write(&index_path, serde_json::to_vec(&index).unwrap()).unwrap();
    let engine = open_with_inventory(&dir, inventory.clone());
    call(&engine, "test_round", json!({}));
    assert_eq!(engine.circles().view(group).changes.len(), 1);
    let withdrawals = engine.circles().changes_since(group, before.counter);
    assert_eq!(withdrawals.changes.len(), 2);
    assert!(withdrawals
        .changes
        .iter()
        .all(|change| change.operation == Operation::Withdraw));
    assert_eq!(
        engine
            .circles()
            .items(Kind::Models)
            .values()
            .filter(|item| item.origin == Origin::Linked)
            .count(),
        2
    );
    call(&engine, "share_remove", json!({"id":"models", "keep_history":true}));
    engine.close();

    // The first two paths no longer have foreign authors in the legacy index.
    // The third path's retained linked index gained a foreign author after
    // its cached manifest was last observed.
    let mut retained: Value = serde_json::from_slice(&old).unwrap();
    retained["files"]["retained.gguf"]["ver"]["by"] = json!("linked-writer");
    fs::write(&index_path, serde_json::to_vec(&retained).unwrap()).unwrap();
    let engine = open_with_inventory(&dir, inventory);
    engine.rescan_circle_items().unwrap();
    assert_eq!(engine.circles().view(group).counter, withdrawals.counter + 1);
    assert!(engine.circles().view(group).changes.is_empty());
    assert!(engine
        .circles()
        .items(Kind::Models)
        .values()
        .all(|item| item.origin == Origin::Linked));
    engine.close();
}

#[cfg(unix)]
#[test]
fn two_bad_roots_are_reported_together_without_skipping_a_good_root_or_private_item() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("sync");
    let engine = open(&dir);
    for folder in [Folder::Libraries, Folder::Models, Folder::Videos] {
        let root = tmp.path().join(folder.name());
        fs::create_dir_all(&root).unwrap();
        engine.register_circle_root(folder, &root).unwrap();
    }
    let circle = Circle::group([4; 16], Kind::Models);
    enable(&engine, circle);
    let stage = engine.circles().begin_import().unwrap();
    let file = "received.gguf";
    put(&stage.path().join("models").join(file), b"before");
    let id = engine
        .circles()
        .admit_group_item(
            stage,
            GroupPublication {
                circle,
                publisher: "member".into(),
                item: "model".into(),
            },
            Manifest {
                files: vec![manifest_file(Folder::Models, file, b"before")],
                ..Default::default()
            },
        )
        .unwrap();
    let private = engine.circles().file_path(&id, Folder::Models, file).unwrap();

    for folder in [Folder::Libraries, Folder::Models] {
        let root = tmp.path().join(folder.name());
        let moved = root.with_extension("moved");
        fs::rename(&root, &moved).unwrap();
        std::os::unix::fs::symlink(&moved, &root).unwrap();
    }
    put(&tmp.path().join("videos/downloads/site/one/video.mp4"), b"healthy root");
    let bad_file = tmp.path().join("videos/downloads/site/two/video.mp4");
    put(&bad_file, b"unreadable file");
    use std::os::unix::fs::PermissionsExt as _;
    fs::set_permissions(&bad_file, fs::Permissions::from_mode(0o000)).unwrap();
    // A privileged test runner can still open the fixture. Sherman runs as
    // the unprivileged build user, where this also exercises per-file errors.
    let unreadable = File::open(&bad_file).is_err();
    put(&private, b"edited privately");
    let error = format!("{:#}", engine.rescan_circle_items().unwrap_err());
    assert!(error.contains("libraries") && error.contains("models"), "{error}");
    if unreadable {
        assert!(error.contains("downloads/site/two/video.mp4"), "{error}");
    }
    assert_eq!(
        engine.circles().items(Kind::Videos).len(),
        if unreadable { 1 } else { 2 }
    );
    assert_eq!(engine.circles().items(Kind::Models)[&id].manifest.version, 2);
    call(&engine, "test_round", json!({}));
    assert!(activity(&engine)
        .iter()
        .any(|n| n.contains("Could not rescan circle items") && n.contains("libraries") && n.contains("models")));
    engine.close();
}

#[test]
fn group_exchange_defaults_to_on_with_no_startup_setting() {
    let tmp = tempfile::tempdir().unwrap();
    let config = serde_json::from_value(json!({"dir": tmp.path(), "reticulum": false})).unwrap();
    let engine = SyncEngine::open(config).unwrap();
    assert_eq!(call(&engine, "test_group_exchange", json!({})), true);
    assert_eq!(call(&engine, "group_snapshot", json!({}))["enabled"], true);
    engine.close();
}
