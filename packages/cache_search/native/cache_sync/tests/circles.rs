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

fn open(dir: &Path) -> SyncEngine {
    let cfg: Config = serde_json::from_value(json!({"dir": dir, "reticulum": false})).unwrap();
    SyncEngine::open(cfg).unwrap()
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
    let old = br#"{"name":"Legacy owner","peers":[{"id":"legacy-peer","name":"Phone","linked":10,"link":{"v":{"mode":"send"},"t":4}}],"shares":["#;
    fs::create_dir_all(&dir).unwrap();
    let share = serde_json::to_vec(&json!({"id": "libraries", "name": "Libraries", "path": root})).unwrap();
    let original = [old.as_slice(), &share, br#"],"links_migrated":true}"#].concat();
    fs::write(dir.join("sync.json"), &original).unwrap();
    put(&root.join("archive/content.zim"), b"previously linked");
    let (owner, _) = cache_sync::identity::load_or_create(&dir).unwrap();
    let groups = [[1; 16], [2; 16]];
    let saved_groups = cache_groups::Saved {
        groups: groups
            .into_iter()
            .zip(["Family", "Trip"])
            .map(|(id, name)| {
                let roster = cache_groups::Roster::create(id, name, &owner, [5; 64], 10);
                cache_groups::GroupState::new(roster).unwrap()
            })
            .collect(),
        ..Default::default()
    };
    saved_groups.save(&dir.join("groups.json")).unwrap();
    let engine = open(&dir);
    call(&engine, "test_round", json!({}));
    assert_eq!(fs::read(dir.join("sync.json")).unwrap(), original);
    let linked = call(&engine, "test_view", json!({"peer": "legacy-peer"}));
    assert!(linked["shares"][0]["index"]["files"]["archive/content.zim"].is_object());
    assert_eq!(linked["link"]["v"]["mode"], "send");
    assert_eq!(engine.circles().view(Circle::linked(Kind::Library)).changes.len(), 1);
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
    engine.close();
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
    let engine = open(&dir);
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
    let engine = open(&dir);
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
        (Folder::Regions, Kind::Maps, "tiles/build/42.tile", "regions.sqlite"),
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
    engine.rescan_circle_items().unwrap();
    for (kind, count) in [(Kind::Maps, 2), (Kind::Videos, 1), (Kind::Models, 1)] {
        let scope = Circle::group([1; 16], kind);
        let view = engine.circles().view(scope);
        assert_eq!(view.changes.len(), count);
        assert!(view
            .changes
            .iter()
            .all(|item| item.manifest.as_ref().unwrap().files.len() == 1));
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
