use cache_sync::{
    circles::{Circle, Kind, Selection, SettingsMode},
    Config, SyncEngine,
};
use serde_json::{json, Value};
use std::{
    fs::{self, File, FileTimes},
    path::Path,
    time::{Duration, SystemTime},
};

fn engine(dir: &Path, exchange: bool) -> SyncEngine {
    let config: Config = serde_json::from_value(json!({
        "dir": dir,
        "reticulum": true,
        "rns_interfaces": {},
        "interval_secs": 3600,
        "group_exchange": exchange,
    })).unwrap();
    SyncEngine::open(config).unwrap()
}

fn call(engine: &SyncEngine, method: &str, args: Value) -> Value {
    engine.call(method, &args).unwrap_or_else(|err| panic!("{method}: {err:#}"))
}

fn snapshot(engine: &SyncEngine) -> Value {
    call(engine, "group_snapshot", json!({}))
}

fn changes(engine: &SyncEngine, cursor: &Value) -> Value {
    call(engine, "group_changes_since", json!({"cursor": cursor}))
}

fn kind<'a>(snapshot: &'a Value, group: &str, kind: &str) -> &'a Value {
    snapshot["groups"].as_array().unwrap().iter().find(|row| row["group"] == group).unwrap()["kinds"]
        .as_array().unwrap().iter().find(|row| row["kind"] == kind).unwrap()
}

fn group(engine: &SyncEngine, name: &str) -> (String, [u8; 16]) {
    let id = call(engine, "group_create", json!({"name": name}))["group"].as_str().unwrap().to_owned();
    let bytes = data_encoding::HEXLOWER.decode(id.as_bytes()).unwrap().try_into().unwrap();
    (id, bytes)
}

fn enable(engine: &SyncEngine, circle: Circle) {
    engine.circles().set_selection(circle, Selection { enabled: true, ..Default::default() }).unwrap();
}

fn register(engine: &SyncEngine, folder: &str, path: &Path) {
    assert_eq!(call(engine, "register_circle_root", json!({"folder": folder, "path": path})), json!({
        "enabled": true, "ok": true, "folder": folder, "path": path.canonicalize().unwrap(),
    }));
}

fn put(path: &Path, contents: &[u8]) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, contents).unwrap();
    File::open(path).unwrap().set_times(FileTimes::new().set_modified(SystemTime::now() - Duration::from_secs(10))).unwrap();
}

fn lookup(engine: &SyncEngine, path: &Path) -> Value {
    call(engine, "group_item_for_path", json!({"path": path}))["item"].clone()
}

#[test]
fn group_empty_projection_has_an_unavailable_reason() {
    let tmp = tempfile::tempdir().unwrap();
    let engine = engine(&tmp.path().join("sync"), true);
    let (group_key, group_id) = group(&engine, "Saved videos");
    enable(&engine, Circle::group(group_id, Kind::Videos));
    let videos = tmp.path().join("videos");
    put(&videos.join("downloads/site/unfinished/video.mp4"), b"no sealed download manifest");
    register(&engine, "videos", &videos);
    engine.rescan_circle_items().unwrap();
    let item = lookup(&engine, &videos.join("downloads/site/unfinished/video.mp4"));
    let circle = Circle::group(group_id, Kind::Videos);
    let mut selection = engine.circles().selection(circle);
    selection.items.insert(serde_json::from_value(item["id"].clone()).unwrap(), true);
    engine.circles().set_selection(circle, selection).unwrap();
    let snapshot = snapshot(&engine);
    let videos = kind(&snapshot, &group_key, "videos");
    assert_eq!(videos["status"], "unavailable", "{videos}");
    assert_eq!(videos["selection"][0]["status"], "unavailable", "{videos}");
    assert_eq!(videos["selection"][0]["reason"], "empty_projection", "{videos}");
    engine.close();
}

#[test]
fn unfinished_video_is_absent_from_unselected_group_rows() {
    let tmp = tempfile::tempdir().unwrap();
    let engine = engine(&tmp.path().join("sync"), true);
    let (group_key, group_id) = group(&engine, "Saved videos");
    enable(&engine, Circle::group(group_id, Kind::Videos));
    let videos = tmp.path().join("videos");
    put(&videos.join("downloads/site/unfinished/video.mp4"), b"no sealed download manifest");
    register(&engine, "videos", &videos);
    engine.rescan_circle_items().unwrap();
    let snapshot = snapshot(&engine);
    let videos = kind(&snapshot, &group_key, "videos");
    assert_eq!(videos["selection"], json!([]));
    engine.close();
}

#[test]
fn snapshot_resolves_all_kinds_and_paths_without_linked_shares() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    let engine = engine(&root.join("sync"), true);
    let (group_key, group_id) = group(&engine, "Weekend");
    let (other_key, other_id) = group(&engine, "Maps");
    for kind in [Kind::Library, Kind::Maps, Kind::Models, Kind::Videos, Kind::Settings, Kind::ApiKeys] {
        enable(&engine, Circle::group(group_id, kind));
    }
    enable(&engine, Circle::group(other_id, Kind::Maps));

    let zim = root.join("zims/guide.ZIM");
    let origin = root.join("zims/guide.ZIM.origin.json");
    let icon = root.join("zims/guide.ZIM.icon.png");
    let illustration = root.join("zims/guide.ZIM.illustration.png");
    let package = root.join("libraries/imported");
    let built = root.join("libraries/my-books-2");
    let layer = root.join("layers/store-share/topographic");
    let layer_snapshot = layer.join("writer.sqlite");
    let live_layer = root.join("layers/store/topographic.sqlite");
    let regions = root.join("regions");
    let model = root.join("models/model.gguf");
    let video = root.join("videos/downloads/site/video-id");
    for (path, bytes) in [
        (&zim, &b"zim"[..]), (&origin, br#"{"title":"Trail guide"}"#), (&icon, b"icon"),
        (&illustration, b"local illustration"), (&package.join("cache-library.json"), br#"{"title":"Imported book"}"#),
        (&built.join("policies.pdf"), b"built book"), (&layer_snapshot, b"map snapshot"), (&live_layer, b"local map database"),
        (&regions.join("tiles/build/1/000/123.gph"), b"region"), (&model, b"weights"),
        (&video.join("video.mp4"), b"video"),
        (&video.join("manifest.json"), br#"{"title":"Offline video","instance":"site","uuid":"video-id","file":"video.mp4"}"#),
    ] {
        put(path, bytes);
    }
    rusqlite::Connection::open(regions.join("regions.sqlite")).unwrap().execute_batch(
        "CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL); INSERT INTO meta VALUES ('build', 'build');"
    ).unwrap();

    #[cfg(unix)]
    let zim_registration = {
        let alias = root.join("zim-alias");
        std::os::unix::fs::symlink(zim.parent().unwrap(), &alias).unwrap();
        alias
    };
    #[cfg(not(unix))]
    let zim_registration = zim.parent().unwrap().to_path_buf();

    for (folder, path) in [
        ("library", zim_registration.as_path()), ("libraries", package.parent().unwrap()),
        ("maps", root.join("layers").as_path()), ("regions", regions.as_path()),
        ("models", model.parent().unwrap()), ("videos", root.join("videos").as_path()),
    ] {
        register(&engine, folder, path);
    }
    assert!(engine.call("register_circle_root", &json!({"folder":"notebooks","path":root})).is_err());
    assert!(engine.call("register_circle_root", &json!({"folder":"indexes","path":root})).is_err());
    assert!(engine.call("register_circle_root", &json!({"folder":"models","path":model})).is_err());
    assert!(engine.call("register_circle_root", &json!({"folder":"models","path":root.join("sync")})).is_err());
    assert!(engine.call("register_circle_root", &json!({"folder":"models","path":root.join("layers")})).is_err());
    assert!(engine.call("register_circle_root", &json!({"folder":"models","path":"relative"})).is_err());
    for _ in 0..100 {
        if snapshot(&engine)["inventory"].as_array().is_some_and(|rows| rows.len() == 7) {
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    assert_eq!(snapshot(&engine)["inventory"].as_array().unwrap().len(), 7);

    let private = "a9649521-2286-4695-a40d-76aea555d4fb";
    let public = "a9649521-2286-4695-a40d-76aea555d4fc";
    call(&engine, "group_notebook_select", json!({"group":group_key, "enabled":true, "choices":{(private):true}}));
    let scope = call(&engine, "group_notebook_status", json!({}))["circles"][0].clone();
    for (uuid, restricted) in [(public, false), (private, true)] {
        let mut publish = scope.clone();
        publish["uuid"] = json!(uuid);
        publish["private"] = json!(restricted);
        publish["body"] = json!(json!({
            "version":2,"entries":{},"definition":{"data":{"def":{"name":"Trail notes"}}}
        }).to_string());
        publish["media"] = json!({});
        call(&engine, "group_notebook_publish", publish);
    }
    let mut restrict = scope;
    restrict["keep"] = json!([public, format!("{private}/private")]);
    restrict["complete"] = json!(true);
    call(&engine, "group_notebook_restrict", restrict);

    let value = snapshot(&engine);
    assert_eq!(value["state"], "ok");
    assert_eq!(value["groups"].as_array().unwrap().len(), 2);
    assert_eq!(value["inventory"].as_array().unwrap().len(), 9);
    for (name, count) in [("library", 3), ("maps", 2), ("models", 1), ("videos", 1), ("notebooks", 2)] {
        let kind = kind(&value, &group_key, name);
        assert_eq!(kind["on"], true, "{kind}");
        assert_eq!(kind["status"], "up_to_date", "{kind}");
        assert_eq!(kind["publication"], "published", "{kind}");
        let selection = kind["selection"].as_array().unwrap();
        assert_eq!(selection.len(), count, "{kind}");
        assert!(selection.iter().all(|row| row["selected"] == true && row["kind"] == name
            && row["status"] == "up_to_date" && row["publication"] == "published"), "{selection:?}");
    }
    let notebooks = kind(&value, &group_key, "notebooks")["selection"].as_array().unwrap();
    let hidden = notebooks.iter().find(|row| row["private"] == true).unwrap();
    assert!(hidden["title"].is_null());
    let public_notebook = notebooks.iter().find(|row| row["private"] == false).unwrap();
    assert_eq!(public_notebook["title"], "Trail notes");
    assert!(!value.to_string().contains(private));
    for name in ["settings", "api_keys"] {
        let row = kind(&value, &group_key, name);
        assert_eq!(row, &json!({"kind":name,"on":true,"selection":[],"publication":"unpublished","status":"unavailable"}));
        assert_eq!(kind(&value, &other_key, name)["on"], false);
    }
    assert_eq!(kind(&value, &other_key, "models")["on"], false);

    let zim_item = lookup(&engine, &zim);
    for sidecar in [&icon, &origin, &illustration] {
        assert_eq!(lookup(&engine, sidecar), zim_item);
    }
    assert_eq!(lookup(&engine, &zim_registration.join("guide.ZIM")), zim_item);
    let zim_row = value["inventory"].as_array().unwrap().iter().find(|row| row["id"] == zim_item["id"]).unwrap();
    assert_eq!(zim_row["title"], "Trail guide");
    assert_eq!(zim_row["files"].as_array().unwrap().len(), 3);
    assert_eq!(lookup(&engine, &package.join("cache-library.json")), lookup(&engine, &package));
    assert_eq!(lookup(&engine, &built.join("policies.pdf")), lookup(&engine, &built));
    assert_ne!(lookup(&engine, &package)["id"], lookup(&engine, &built)["id"]);
    let map_item = lookup(&engine, &layer);
    assert_eq!(map_item, lookup(&engine, &layer_snapshot));
    assert_eq!(map_item, lookup(&engine, &live_layer));
    assert_eq!(map_item, call(&engine, "group_item_for_path", json!({"unit":{"folder":"maps","name":"topographic"}}))["item"]);
    assert_eq!(map_item["active_circles"].as_array().unwrap().len(), 2);
    assert_eq!(lookup(&engine, &regions), lookup(&engine, &regions.join("tiles/build/1/000/123.gph")));
    assert_eq!(lookup(&engine, &model)["kind"], "models");
    assert_eq!(lookup(&engine, &video)["kind"], "videos");
    assert_eq!(lookup(&engine, &video), lookup(&engine, &video.join("video.mp4")));
    for path in [&zim, &package, &built, &layer, &regions, &model, &video] {
        let item = lookup(&engine, path);
        assert!(item["id"].is_string(), "{path:?}: {item}");
        assert!(!item["active_circles"].as_array().unwrap().is_empty(), "{item}");
    }

    put(&root.join("ordinary.txt"), b"outside inventory");
    assert!(lookup(&engine, &root.join("ordinary.txt")).is_null());
    assert!(engine.call("group_item_for_path", &json!({"path":root.join("missing")})).is_err());
    #[cfg(unix)]
    {
        let escape = built.join("alias.pdf");
        std::os::unix::fs::symlink(root.join("ordinary.txt"), &escape).unwrap();
        assert!(engine.call("group_item_for_path", &json!({"path":escape})).is_err());
    }
    let status = call(&engine, "status", json!({}));
    assert_eq!(status["shares"], json!([]));
    assert_eq!(status["peers"], json!([]));
    assert_eq!(engine.circles().view(Circle::linked(Kind::Library)).changes, vec![]);
    assert_eq!(call(&engine, "group_sync_status", json!({"group":group_key}))["members"], json!([]));
    engine.close();
}

#[test]
fn cursor_tracks_same_status_updates_holds_restores_and_selection_across_restart() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().join("models");
    let dir = tmp.path().join("sync");
    let path = root.join("model.gguf");
    put(&path, b"first");
    let first_engine = engine(&dir, true);
    let (group, group_id) = group(&first_engine, "Models");
    let circle = Circle::group(group_id, Kind::Models);
    enable(&first_engine, circle);
    register(&first_engine, "models", &root);
    first_engine.rescan_circle_items().unwrap();
    let before = snapshot(&first_engine);
    let id = lookup(&first_engine, &path)["id"].clone();
    let before_cursor = &before["cursor"];

    put(&path, b"second version");
    first_engine.rescan_circle_items().unwrap();
    let after = snapshot(&first_engine);
    assert_eq!(kind(&before, &group, "models")["status"], "up_to_date");
    assert_eq!(kind(&before, &group, "models"), kind(&after, &group, "models"));
    assert!(after["cursor"].as_u64() > before_cursor.as_u64());
    let delta = changes(&first_engine, before_cursor);
    assert_eq!(delta["changes"].as_array().unwrap().len(), 1);
    assert_eq!(delta["changes"][0], json!({
        "cursor":after["cursor"], "kind":"models", "id":id, "type":"update", "group":null,
        "files":[{"folder":"models","relative_path":"model.gguf","path":path}], "previous_files":[],
    }));

    assert_eq!(call(&first_engine, "group_delete_item", json!({"id":id})), json!({"ok":true}));
    assert!(!path.exists());
    let held = changes(&first_engine, &after["cursor"]);
    let hold = &held["changes"][0];
    assert_eq!(hold["type"], "hold");
    assert_eq!(hold["id"], id);
    assert_eq!(hold["files"], json!([]));
    assert_eq!(hold["previous_files"][0]["path"], json!(path));
    assert_eq!(snapshot(&first_engine)["inventory"], json!([]));
    let recovery = call(&first_engine, "group_recovery_list", json!({}));
    assert_eq!(recovery["items"][0]["itemId"], id);
    let key = &recovery["items"][0]["key"];
    assert_eq!(call(&first_engine, "group_recovery_restore", json!({"id":key}))["ok"], true);
    assert_eq!(fs::read(&path).unwrap(), b"second version");
    let restored = changes(&first_engine, &held["cursor"]);
    assert_eq!(restored["changes"][0]["type"], "restore");
    assert_eq!(restored["changes"][0]["id"], id);
    assert_eq!(restored["changes"][0]["files"][0]["path"], json!(path));

    first_engine.circles().set_selection(circle, Selection::default()).unwrap();
    let off = snapshot(&first_engine);
    let selection = changes(&first_engine, &restored["cursor"]);
    assert_eq!(selection["changes"][0], json!({
        "cursor":off["cursor"], "kind":"models", "id":group, "type":"selection", "group":group,
        "files":[], "previous_files":[],
    }));
    assert_eq!(lookup(&first_engine, &path)["active_circles"], json!([]));
    assert_eq!(off["inventory"][0]["id"], id);
    let committed = changes(&first_engine, before_cursor);
    first_engine.close();

    let engine = engine(&dir, true);
    assert_eq!(snapshot(&engine)["cursor"], off["cursor"]);
    assert_eq!(changes(&engine, before_cursor), committed);
    assert_eq!(changes(&engine, &off["cursor"])["changes"], json!([]));
    assert!(changes(&engine, &json!(u64::MAX))["reset"] == true);
    engine.close();
}

#[test]
fn old_cursors_reset_and_backup_recovery_fences_the_previous_history() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path();
    let first = engine(dir, true);
    let (_, group_id) = group(&first, "Policy");
    let circle = Circle::group(group_id, Kind::Settings);
    let start = snapshot(&first)["cursor"].clone();
    for i in 0..132 {
        first.circles().set_selection(circle, Selection {
            enabled: true, settings_mode: if i % 2 == 0 { SettingsMode::Match } else { SettingsMode::SendMine },
            ..Default::default()
        }).unwrap();
    }
    let latest = snapshot(&first)["cursor"].clone();
    assert_eq!(changes(&first, &start)["reset"], true);
    assert_eq!(changes(&first, &start)["changes"], json!([]));
    let last = json!(latest.as_u64().unwrap() - 1);
    assert_eq!(changes(&first, &last)["changes"].as_array().unwrap().len(), 1);
    first.close();

    let catalogue = dir.join(".circle-items/catalogue.json");
    let mut last_good = latest;
    for _ in 0..2 {
        fs::write(&catalogue, b"bad primary").unwrap();
        let recovered = engine(dir, true);
        let value = snapshot(&recovered);
        assert_eq!(value["state"], "ok");
        assert!(value["cursor"].as_u64() > last_good.as_u64());
        assert_eq!(changes(&recovered, &last_good)["reset"], true);
        last_good = value["cursor"].clone();
        recovered.close();
    }
}

#[test]
fn unreadable_catalogue_never_returns_an_inventory_or_a_negative_lookup() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().join("models");
    let file = root.join("model.gguf");
    put(&file, b"weights");
    let dir = tmp.path().join("sync");
    let first = engine(&dir, true);
    let healthy = snapshot(&first);
    assert_eq!(healthy["state"], "ok");
    assert_eq!(healthy["inventory"], json!([]));
    register(&first, "models", &root);
    first.rescan_circle_items().unwrap();
    assert_eq!(snapshot(&first)["inventory"].as_array().unwrap().len(), 1);

    let primary = dir.join(".circle-items/catalogue.json");
    fs::write(&primary, b"bad primary").unwrap();
    fs::write(primary.with_extension("json.bak"), b"bad backup").unwrap();
    let unavailable = |engine: &SyncEngine| {
        let shape = json!({"enabled":true,"state":"unavailable","cursor":null});
        assert_eq!(snapshot(engine), shape);
        assert_eq!(changes(engine, &json!(0)), shape);
        assert_eq!(call(engine, "group_item_status", json!({})), shape);
        assert!(engine.call("group_item_for_path", &json!({"path":file})).is_err());
        assert!(engine.call("register_circle_root", &json!({"folder":"models","path":root})).is_err());
        assert!(engine.call("group_set_package_indexes", &json!({"path":root,"sources":[],"rejected":[]})).is_err());
        assert!(file.is_file());
    };
    unavailable(&first);
    first.close();
    for _ in 0..2 {
        let engine = engine(&dir, true);
        unavailable(&engine);
        engine.close();
    }
    for entry in fs::read_dir(primary.parent().unwrap()).unwrap() {
        let entry = entry.unwrap();
        if entry.file_type().unwrap().is_file() {
            fs::remove_file(entry.path()).unwrap();
        }
    }
    let engine = engine(&dir, true);
    unavailable(&engine);
    engine.close();
}

#[test]
fn flag_off_dispatches_before_validation_and_has_no_inventory_side_effects() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().join("models");
    put(&root.join("model.gguf"), b"weights");
    let dir = tmp.path().join("sync");
    let engine = engine(&dir, false);
    assert_eq!(snapshot(&engine), json!({"enabled":false,"state":"ok","cursor":null,"groups":[],"inventory":[]}));
    assert_eq!(call(&engine, "group_changes_since", Value::Null), json!({
        "enabled":false,"state":"ok","cursor":null,"reset":false,"changes":[]
    }));
    assert_eq!(call(&engine, "group_item_for_path", Value::Null), json!({"enabled":false,"item":null}));
    assert_eq!(call(&engine, "register_circle_root", json!({"folder":"models","path":root})),
        json!({"enabled":false,"ok":false}));
    assert_eq!(call(&engine, "register_circle_root", Value::Null), json!({"enabled":false,"ok":false}));
    assert_eq!(call(&engine, "group_item_status", json!({})), json!({"items":{}}));
    assert!(engine.call("group_delete_item", &json!({"id":"unavailable"})).is_err());
    engine.rescan_circle_items().unwrap();
    assert!(!dir.join(".circle-items/catalogue.json").exists());
    assert_eq!(call(&engine, "status", json!({}))["shares"], json!([]));
    assert!(root.join("model.gguf").is_file());
    engine.close();
}
