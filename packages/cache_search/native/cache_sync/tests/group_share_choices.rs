#![cfg(all(debug_assertions, any(target_os = "linux", target_os = "android")))]

use cache_notebook::{Notebook, NotebookCfg};
use cache_sync::{circles::Folder, Config, SyncEngine};
use serde_json::{json, Value};
use std::{
    fs,
    path::Path,
    thread,
    time::{Duration, SystemTime},
};

fn engine(dir: &Path, exchange: bool, roots: Value) -> SyncEngine {
    let config: Config = serde_json::from_value(json!({
        "dir": dir, "reticulum": true, "network": false, "rns_interfaces": {},
        "group_exchange": exchange, "group_inventory_roots": roots,
        "interval_secs": 3600,
    }))
    .unwrap();
    SyncEngine::open(config).unwrap()
}

fn call(engine: &SyncEngine, method: &str, args: Value) -> Value {
    engine
        .call(method, &args)
        .unwrap_or_else(|error| panic!("{method}: {error:#}"))
}

fn group(engine: &SyncEngine, name: &str) -> String {
    call(engine, "group_create", json!({"name":name}))["group"]
        .as_str()
        .unwrap()
        .to_owned()
}

fn state(engine: &SyncEngine, group: &str) -> Value {
    call(engine, "group_share_state", json!({"group":group}))
}

fn kind<'a>(state: &'a Value, name: &str) -> &'a Value {
    state["kinds"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["kind"] == name)
        .unwrap()
}

fn preview(engine: &SyncEngine, group: &str, kind: &str, draft: &Value) -> Value {
    call(
        engine,
        "group_share_preview",
        json!({"group":group,"kind":kind,"draft":draft}),
    )
}

fn commit(
    engine: &SyncEngine,
    group: &str,
    kind: &str,
    draft: &Value,
    confirmation: &Value,
    owner: bool,
) -> Value {
    call(
        engine,
        "group_share_commit",
        json!({
            "group":group,"kind":kind,"draft":draft,"preview":confirmation,"owner_checked":owner,
        }),
    )
}

fn narrow(engine: &SyncEngine, group: &str, kind: &str, draft: &Value) -> Value {
    call(
        engine,
        "group_share_narrow",
        json!({"group":group,"kind":kind,"draft":draft}),
    )
}

fn put(path: &Path, bytes: &[u8]) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, bytes).unwrap();
    fs::File::open(path)
        .unwrap()
        .set_modified(SystemTime::now() - Duration::from_secs(10))
        .unwrap();
}

#[test]
fn preview_totals_commit_proof_narrowing_and_automatic_future_models() {
    let tmp = tempfile::tempdir().unwrap();
    let models = tmp.path().join("models");
    put(&models.join("Valley.gguf"), b"weights");
    put(&models.join("Ridge.gguf"), b"model");
    let engine = engine(&tmp.path().join("sync"), true, json!({"models":models}));
    engine
        .register_circle_root(Folder::Models, &models)
        .unwrap();
    engine.rescan_circle_items().unwrap();
    let group = group(&engine, "Family");
    let initial = state(&engine, &group);
    assert!(initial["kinds"]
        .as_array()
        .unwrap()
        .iter()
        .all(|row| row["enabled"] == false));
    assert_eq!(initial["roster_version"], 1);

    let on = json!({"enabled":true});
    let shown = preview(&engine, &group, "models", &on);
    let confirmation = &shown["preview"];
    assert_eq!(shown["total_bytes"], 12);
    assert_eq!(shown["new_items_included"], true);
    assert_eq!(shown["places_warning"], false);
    assert_eq!(shown["widening"], true);
    let rows = shown["items"].as_array().unwrap();
    assert_eq!(rows.len(), 2);
    assert!(rows
        .iter()
        .all(|item| item["would_send"] == true && item["private"] == false));
    let valley = rows
        .iter()
        .find(|item| item["name"] == "Valley.gguf")
        .unwrap();
    assert_eq!(valley["size"], 7);
    assert!(!shown
        .to_string()
        .contains(&tmp.path().display().to_string()));
    assert_eq!(state(&engine, &group), initial);
    assert_eq!(
        commit(&engine, &group, "models", &on, confirmation, false)["kind"],
        "proof_required"
    );
    assert_eq!(narrow(&engine, &group, "models", &on)["kind"], "widening");
    assert_eq!(state(&engine, &group), initial);

    let committed = commit(&engine, &group, "models", &on, confirmation, true);
    assert_eq!(kind(&committed, "models")["enabled"], true);
    assert_eq!(kind(&committed, "models")["items"], shown["items"]);
    assert_ne!(
        kind(&committed, "models")["selection_generation"],
        kind(&initial, "models")["selection_generation"]
    );
    assert_eq!(
        commit(&engine, &group, "models", &on, confirmation, true)["kind"],
        "stale"
    );

    put(&models.join("River.gguf"), b"new");
    engine.rescan_circle_items().unwrap();
    let live = state(&engine, &group);
    assert!(kind(&live, "models")["items"]
        .as_array()
        .unwrap()
        .iter()
        .any(|row| row["name"] == "River.gguf"));
    let id = valley["id"].as_str().unwrap();
    let fewer = json!({"enabled":true,"items":{(id):false}});
    let proposed = preview(&engine, &group, "models", &fewer);
    assert_eq!(proposed["total_bytes"], 8);
    assert_eq!(proposed["widening"], false);
    let result = commit(
        &engine,
        &group,
        "models",
        &fewer,
        &proposed["preview"],
        false,
    );
    assert_eq!(
        kind(&result, "models")["items"].as_array().unwrap().len(),
        2
    );
    assert_eq!(preview(&engine, &group, "models", &on)["widening"], true);
    assert_eq!(narrow(&engine, &group, "models", &on)["kind"], "widening");

    let off = narrow(&engine, &group, "models", &json!({"enabled":false}));
    assert_eq!(kind(&off, "models")["enabled"], false);
    assert_eq!(kind(&off, "models")["item_choices"], json!({(id):false}));
    assert_eq!(fs::read(models.join("Valley.gguf")).unwrap(), b"weights");
    engine.close();
}

#[test]
fn preview_is_scoped_and_fenced_by_roster_commits_and_inventory() {
    let tmp = tempfile::tempdir().unwrap();
    let models = tmp.path().join("models");
    put(&models.join("Existing.gguf"), b"old");
    let engine = engine(&tmp.path().join("sync"), true, json!({"models":models}));
    engine
        .register_circle_root(Folder::Models, &models)
        .unwrap();
    engine.rescan_circle_items().unwrap();
    let family = group(&engine, "Family");
    let friends = group(&engine, "Friends");
    let on = json!({"enabled":true});
    let show = || preview(&engine, &family, "models", &on);
    let first = show();
    assert_ne!(first["preview"], show()["preview"]);
    assert_eq!(
        commit(&engine, &friends, "models", &on, &first["preview"], true)["kind"],
        "stale"
    );
    assert_eq!(
        commit(&engine, &family, "videos", &on, &first["preview"], true)["kind"],
        "stale"
    );
    assert_eq!(
        commit(
            &engine,
            &family,
            "models",
            &json!({"enabled":false}),
            &first["preview"],
            true
        )["kind"],
        "stale"
    );
    assert_eq!(
        commit(&engine, &family, "models", &on, &Value::Null, true)["kind"],
        "stale"
    );
    call(
        &engine,
        "test_group_rename_now",
        json!({"group":family,"name":"Family trip"}),
    );
    assert_eq!(
        commit(&engine, &family, "models", &on, &first["preview"], true)["kind"],
        "stale"
    );
    assert!(show()["roster_version"].as_u64().unwrap() > first["roster_version"].as_u64().unwrap());

    let before_inventory = show();
    put(&models.join("New.gguf"), b"new");
    engine.rescan_circle_items().unwrap();
    assert_eq!(
        commit(
            &engine,
            &family,
            "models",
            &on,
            &before_inventory["preview"],
            true
        )["kind"],
        "stale"
    );
    assert_eq!(kind(&state(&engine, &family), "models")["enabled"], false);
    let before_edit = show();
    put(&models.join("Existing.gguf"), b"new");
    engine.rescan_circle_items().unwrap();
    assert_eq!(
        commit(
            &engine,
            &family,
            "models",
            &on,
            &before_edit["preview"],
            true
        )["kind"],
        "stale"
    );

    let before_settings = show();
    let settings = preview(&engine, &family, "settings", &on);
    commit(
        &engine,
        &family,
        "settings",
        &on,
        &settings["preview"],
        true,
    );
    assert_eq!(
        commit(
            &engine,
            &family,
            "models",
            &on,
            &before_settings["preview"],
            true
        )["kind"],
        "stale"
    );
    let preview = show();
    let confirm = || commit(&engine, &family, "models", &on, &preview["preview"], true);
    let (one, two) = thread::scope(|scope| {
        let one = scope.spawn(confirm);
        let two = scope.spawn(confirm);
        (one.join().unwrap(), two.join().unwrap())
    });
    assert_eq!(
        [one, two]
            .iter()
            .filter(|row| row["kind"] == "stale")
            .count(),
        1
    );
    assert_eq!(kind(&state(&engine, &family), "models")["enabled"], true);
    assert_eq!(kind(&state(&engine, &friends), "models")["enabled"], false);
    engine.close();
}

#[test]
fn choices_refuse_disabled_groups_a_nonmember_and_unknown_items() {
    let tmp = tempfile::tempdir().unwrap();
    let inactive = engine(&tmp.path().join("flag-off"), false, json!({}));
    let off_group = group(&inactive, "Norway");
    let check = |device: &SyncEngine, group: &str, expected| {
        let args =
            json!({"group":group,"kind":"models","draft":{"enabled":true},"owner_checked":true});
        for method in [
            "group_share_state",
            "group_share_preview",
            "group_share_commit",
            "group_share_narrow",
        ] {
            assert_eq!(call(device, method, args.clone())["kind"], expected);
        }
    };
    check(&inactive, &off_group, "exchange_off");
    inactive.close();
    let active = engine(&tmp.path().join("active"), true, json!({}));
    let local = group(&active, "Household");
    check(&active, &off_group, "not_member");
    check(&active, "not a group id", "not_member");
    let on = json!({"enabled":true});
    let before_off = preview(&active, &local, "models", &on);
    call(&active, "groups_set_enabled", json!({"on":false}));
    check(&active, &local, "groups_off");
    call(&active, "groups_set_enabled", json!({"on":true}));
    assert_eq!(
        commit(&active, &local, "models", &on, &before_off["preview"], true)["kind"],
        "stale"
    );
    let unknown = json!({"enabled":true,"items":{"wrong-model":false}});
    assert_eq!(
        preview(&active, &local, "models", &unknown)["kind"],
        "unknown_item"
    );
    assert_eq!(
        narrow(&active, &local, "models", &unknown)["kind"],
        "unknown_item"
    );
    active.close();
}

#[test]
fn notebook_preview_uses_the_store_and_private_choice_is_scoped() {
    let tmp = tempfile::tempdir().unwrap();
    let db = tmp.path().join("notebook.sqlite");
    let notebooks = Notebook::new(NotebookCfg {
        db_path: db.to_string_lossy().into_owned(),
        media_dir: tmp.path().to_string_lossy().into_owned(),
    });
    let save = |name, private| {
        let args = json!({"template":"log","private":private,"def":{"name":name,"fields":[]}});
        notebooks
            .call("notebook_save", Some(&args.to_string()))
            .unwrap()
    };
    let secret = save("Private notebook", true);
    save("Places", false);
    notebooks.saved_places_id().unwrap();
    let engine = engine(&tmp.path().join("sync"), true, json!({})).with_group_notebook_db(Some(db));
    let family = group(&engine, "Family");
    let friends = group(&engine, "Friends");
    let on = json!({"enabled":true});
    let shown = preview(&engine, &family, "notebooks", &on);
    assert_eq!(shown["places_warning"], true);
    let find = |value: &Value, name| {
        value["items"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["name"] == name)
            .unwrap()
            .clone()
    };
    let private = find(&shown, "Private notebook");
    assert_eq!(private["private"], true);
    assert_eq!(private["would_send"], false);
    assert_eq!(find(&shown, "Places")["saved_places"], false);
    let places = find(&shown, "Saved places");
    let places_id = places["id"].as_str().unwrap();
    assert_eq!(places["saved_places"], true);
    assert_eq!(places_id, cache_notebook::group_places_uuid(&family));
    let exclude_places = json!({"enabled":true,"items":{(places_id):false}});
    assert_eq!(
        preview(&engine, &family, "notebooks", &exclude_places)["places_warning"],
        false
    );
    let tick_only = json!({"enabled":true,"items":{(private["id"].as_str().unwrap()):true}});
    assert_eq!(
        find(
            &preview(&engine, &family, "notebooks", &tick_only),
            "Private notebook"
        )["would_send"],
        false
    );
    commit(&engine, &family, "notebooks", &on, &shown["preview"], true);

    let with_private = json!({"enabled":true,"include_private":[private["id"]]});
    let shown = preview(&engine, &family, "notebooks", &with_private);
    assert_eq!(shown["widening"], true);
    assert_eq!(find(&shown, "Private notebook")["would_send"], true);
    assert_eq!(
        commit(
            &engine,
            &family,
            "notebooks",
            &with_private,
            &shown["preview"],
            false
        )["kind"],
        "proof_required"
    );
    let reply = commit(
        &engine,
        &family,
        "notebooks",
        &with_private,
        &shown["preview"],
        true,
    );
    assert_eq!(
        kind(&reply, "notebooks")["include_private"],
        with_private["include_private"]
    );
    assert_eq!(
        find(
            &preview(&engine, &friends, "notebooks", &on),
            "Private notebook"
        )["would_send"],
        false
    );
    let policy = call(&engine, "group_notebook_status", json!({}));
    assert_eq!(
        policy["circles"][0]["choices"][private["id"].as_str().unwrap()],
        true
    );

    // The portable choice ID already works before E6 assigns its first identity.
    let secret: Value = serde_json::from_str(&secret).unwrap();
    let identities: Value =
        serde_json::from_str(&notebooks.call("group_sync_identities", None).unwrap()).unwrap();
    assert!(identities["identities"]
        .as_array()
        .unwrap()
        .iter()
        .any(|row| { row["local_id"] == secret["id"] && row["sync_id"] == private["id"] }));
    let before_new = preview(&engine, &family, "notebooks", &with_private);
    save("Unprojected new notebook", false);
    assert_eq!(
        commit(
            &engine,
            &family,
            "notebooks",
            &with_private,
            &before_new["preview"],
            true
        )["kind"],
        "stale"
    );
    let reply = narrow(&engine, &family, "notebooks", &on);
    assert_eq!(kind(&reply, "notebooks")["include_private"], json!([]));
    assert!(kind(&reply, "notebooks")["items"]
        .as_array()
        .unwrap()
        .iter()
        .all(|row| row["private"] == false));
    engine.close();
}

#[test]
fn settings_and_keys_choices_follow_the_widening_rules() {
    let tmp = tempfile::tempdir().unwrap();
    let engine = engine(&tmp.path().join("sync"), true, json!({}));
    let family = group(&engine, "Family");
    let settings = json!({"enabled":true,"settings_mode":"SendMine","settings":["units"]});
    let shown = preview(&engine, &family, "settings", &settings);
    let applied = commit(
        &engine,
        &family,
        "settings",
        &settings,
        &shown["preview"],
        true,
    );
    assert_eq!(kind(&applied, "settings")["settings_mode"], "SendMine");
    assert_eq!(kind(&applied, "settings")["settings"], json!(["units"]));
    for (mode, names) in [
        ("Match", vec!["units"]),
        ("TakeTheirs", vec!["units"]),
        ("SendMine", vec!["units", "theme"]),
    ] {
        let draft = json!({"enabled":true,"settings_mode":mode,"settings":names});
        assert_eq!(
            preview(&engine, &family, "settings", &draft)["widening"],
            true
        );
        assert_eq!(
            narrow(&engine, &family, "settings", &draft)["kind"],
            "widening"
        );
    }
    let none = json!({"enabled":true,"settings_mode":"Off"});
    let applied = narrow(&engine, &family, "settings", &none);
    assert_eq!(kind(&applied, "settings")["settings"], json!([]));

    let keys = json!({"enabled":true,"key_names":["Weather"]});
    let shown = preview(&engine, &family, "api_keys", &keys);
    let applied = commit(&engine, &family, "api_keys", &keys, &shown["preview"], true);
    assert_eq!(kind(&applied, "api_keys")["key_names"], json!(["Weather"]));
    let more = json!({"enabled":true,"key_names":["Weather","Ask"]});
    let shown = preview(&engine, &family, "api_keys", &more);
    assert_eq!(shown["widening"], true);
    assert_eq!(
        commit(
            &engine,
            &family,
            "api_keys",
            &more,
            &shown["preview"],
            false
        )["kind"],
        "proof_required"
    );
    let none = narrow(&engine, &family, "api_keys", &json!({"enabled":true}));
    assert_eq!(kind(&none, "api_keys")["key_names"], json!([]));
    let bad = json!({"enabled":true,"key_names":{"Weather":"a value"}});
    assert_eq!(
        preview(&engine, &family, "api_keys", &bad)["kind"],
        "invalid_draft"
    );
    engine.close();
}
