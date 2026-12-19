#![cfg(all(debug_assertions, any(target_os = "linux", target_os = "android")))]

use cache_notebook::{Notebook, NotebookCfg};
use cache_sync::{circles::Folder, Config, SyncEngine};
use serde_json::{json, Value};
use std::{
    fs,
    path::Path,
    sync::mpsc,
    thread,
    time::{Duration, Instant, SystemTime},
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
    let mut args = json!({"group":group,"kind":kind,"draft":draft});
    if draft["enabled"] == true {
        let before = state(engine, group);
        if let Some(row) = before["kinds"]
            .as_array()
            .and_then(|rows| rows.iter().find(|row| row["kind"] == kind))
        {
            args["selection_generation"] = row["selection_generation"].clone();
        }
    }
    call(engine, "group_share_narrow", args)
}

#[test]
fn a3_enabled_narrow_requires_the_displayed_generation() {
    let tmp = tempfile::tempdir().unwrap();
    let engine = engine(tmp.path(), true, json!({}));
    let family = group(&engine, "Family");
    let draft = json!({"enabled":true,"settings_mode":"Match","settings":["units"]});
    let shown = preview(&engine, &family, "settings", &draft);
    let applied = commit(&engine, &family, "settings", &draft, &shown["preview"], true);
    let before = kind(&applied, "settings");
    let narrowing = json!({"enabled":true,"settings_mode":"SendMine"});
    let args = json!({"group":family,"kind":"settings","draft":narrowing});
    assert_eq!(
        call(&engine, "group_share_narrow", args.clone())["kind"],
        "stale"
    );
    for generation in [Value::Null, json!("wrong")] {
        let mut stale = args.clone();
        stale["selection_generation"] = generation;
        assert_eq!(call(&engine, "group_share_narrow", stale)["kind"], "stale");
    }
    assert_eq!(kind(&state(&engine, &family), "settings"), before);
    let saved = narrow(&engine, &family, "settings", &narrowing);
    assert_eq!(kind(&saved, "settings")["settings_mode"], "SendMine");
    engine.close();
}

#[test]
fn a3_off_ignores_expired_file_ids() {
    let tmp = tempfile::tempdir().unwrap();
    let engine = engine(tmp.path(), true, json!({}));
    let family = group(&engine, "Family");
    let on = json!({"enabled":true});
    let shown = preview(&engine, &family, "models", &on);
    let saved = commit(&engine, &family, "models", &on, &shown["preview"], true);
    assert_eq!(kind(&saved, "models")["enabled"], true);
    let off = narrow(
        &engine,
        &family,
        "models",
        &json!({"enabled":false, "items":{"expired": false}}),
    );
    assert!(off.get("error").is_none(), "{off}");
    assert_eq!(kind(&off, "models")["enabled"], false);
    engine.close();
}

#[test]
fn a3_removing_the_last_key_turns_the_kind_off_and_forgets_that_key() {
    let tmp = tempfile::tempdir().unwrap();
    let engine = engine(tmp.path(), true, json!({}));
    let family = group(&engine, "Family");
    let on = json!({"enabled":true, "key_names":["Weather"]});
    let shown = preview(&engine, &family, "api_keys", &on);
    let saved = commit(&engine, &family, "api_keys", &on, &shown["preview"], true);
    assert_eq!(kind(&saved, "api_keys")["enabled"], true);
    let off = narrow(&engine, &family, "api_keys", &json!({"enabled":false}));
    assert_eq!(kind(&off, "api_keys")["key_names"], json!(["Weather"]));
    let off = narrow(
        &engine,
        &family,
        "api_keys",
        &json!({"enabled":false,"remove_key":"Weather"}),
    );
    assert!(off.get("error").is_none(), "{off}");
    assert_eq!(kind(&off, "api_keys")["enabled"], false);
    assert_eq!(kind(&off, "api_keys")["key_names"], json!([]));
    engine.close();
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
    let stale_narrow = call(
        &engine,
        "group_share_narrow",
        json!({
            "group": group, "kind": "models", "draft": fewer,
            "selection_generation": kind(&initial, "models")["selection_generation"],
        }),
    );
    assert_eq!(stale_narrow["kind"], "stale");
    assert_eq!(state(&engine, &group), live);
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

fn notebook_store(path: &Path) -> Notebook {
    Notebook::new(NotebookCfg {
        db_path: path.to_string_lossy().into_owned(),
        media_dir: path.parent().unwrap().to_string_lossy().into_owned(),
    })
}

fn notebook_call(store: &Notebook, operation: &str, args: Value) -> Value {
    serde_json::from_str(&store.call(operation, Some(&args.to_string())).unwrap()).unwrap()
}

fn assert_refused(engine: &SyncEngine, group: &str, kind: &str, code: &str) {
    let draft = json!({"enabled":false});
    assert_eq!(preview(engine, group, kind, &draft)["kind"], code);
    assert_eq!(
        commit(engine, group, kind, &draft, &Value::Null, true)["kind"],
        code
    );
    assert_eq!(narrow(engine, group, kind, &draft)["kind"], code);
}

#[test]
fn a3_unset_or_missing_notebook_path_is_distinct_from_a_read_failure() {
    let tmp = tempfile::tempdir().unwrap();
    for (name, db) in [
        ("unset", None),
        ("missing", Some(tmp.path().join("absent.sqlite"))),
    ] {
        let engine = engine(&tmp.path().join(name), true, json!({})).with_group_notebook_db(db);
        let family = group(&engine, "Family");
        let on = json!({"enabled":true});
        assert_eq!(
            preview(&engine, &family, "notebooks", &on)["kind"],
            "notebooks_unconfigured"
        );
        assert_eq!(
            commit(&engine, &family, "notebooks", &on, &Value::Null, true)["kind"],
            "unavailable"
        );
        assert_eq!(
            narrow(&engine, &family, "notebooks", &on)["kind"],
            "unavailable"
        );
        assert_eq!(
            kind(&state(&engine, &family), "notebooks")["inventory_available"],
            false
        );
        engine.close();
    }
}

#[test]
fn ep_res_read_failure_refuses_on_and_allows_a_previously_previewed_off() {
    let tmp = tempfile::tempdir().unwrap();
    let db = tmp.path().join("notebook.sqlite");
    notebook_call(&notebook_store(&db), "notebooks", json!({}));
    let engine =
        engine(&tmp.path().join("sync"), true, json!({})).with_group_notebook_db(Some(db.clone()));
    let family = group(&engine, "Family");
    enable_notebooks(&engine, &family);
    let on = json!({"enabled":true});
    let off = json!({"enabled":false});
    let shown_on = preview(&engine, &family, "notebooks", &on);
    let shown_off = preview(&engine, &family, "notebooks", &off);
    fs::write(&db, b"not a notebook database").unwrap();

    assert_eq!(
        preview(&engine, &family, "notebooks", &on)["kind"],
        "unavailable"
    );
    assert_eq!(
        commit(
            &engine,
            &family,
            "notebooks",
            &on,
            &shown_on["preview"],
            true
        )["kind"],
        "unavailable"
    );
    assert_eq!(
        narrow(&engine, &family, "notebooks", &on)["kind"],
        "unavailable"
    );
    assert_eq!(kind(&state(&engine, &family), "notebooks")["enabled"], true);
    let result = commit(
        &engine,
        &family,
        "notebooks",
        &off,
        &shown_off["preview"],
        false,
    );
    assert!(result.get("error").is_none(), "{result}");
    assert_notebooks_disabled(&engine, &family);
    engine.close();
}

fn enable_notebooks(engine: &SyncEngine, group: &str) {
    let on = json!({"enabled":true});
    let shown = preview(engine, group, "notebooks", &on);
    let result = commit(engine, group, "notebooks", &on, &shown["preview"], true);
    assert_eq!(kind(&result, "notebooks")["enabled"], true);
    assert!(call(engine, "group_notebook_status", json!({}))["circles"][0].is_object());
}

fn assert_notebooks_disabled(engine: &SyncEngine, group: &str) {
    assert_eq!(kind(&state(engine, group), "notebooks")["enabled"], false);
    assert_eq!(
        call(engine, "group_notebook_status", json!({}))["circles"],
        json!([])
    );
}

#[test]
fn ep_res_narrow_off_with_an_unreadable_notebook_database() {
    let tmp = tempfile::tempdir().unwrap();
    let db = tmp.path().join("notebook.sqlite");
    notebook_call(&notebook_store(&db), "notebooks", json!({}));
    let engine =
        engine(&tmp.path().join("sync"), true, json!({})).with_group_notebook_db(Some(db.clone()));
    let family = group(&engine, "Family");
    enable_notebooks(&engine, &family);
    fs::write(&db, b"not a notebook database").unwrap();

    let draft = json!({"enabled":false,"items":{"obsolete-notebook":false}});
    let result = narrow(&engine, &family, "notebooks", &draft);
    assert!(result.get("error").is_none(), "{result}");
    assert_notebooks_disabled(&engine, &family);
    engine.close();
}

#[test]
fn ep_res_preview_and_commit_off_with_an_unreadable_notebook_database() {
    let tmp = tempfile::tempdir().unwrap();
    let db = tmp.path().join("notebook.sqlite");
    notebook_call(&notebook_store(&db), "notebooks", json!({}));
    let engine =
        engine(&tmp.path().join("sync"), true, json!({})).with_group_notebook_db(Some(db.clone()));
    let family = group(&engine, "Family");
    enable_notebooks(&engine, &family);
    fs::write(&db, b"not a notebook database").unwrap();

    let draft = json!({"enabled":false,"include_private":["obsolete-notebook"]});
    let shown = preview(&engine, &family, "notebooks", &draft);
    assert!(shown.get("error").is_none(), "{shown}");
    assert_eq!(shown["items"], json!([]));
    assert_eq!(shown["total_bytes"], 0);
    assert_eq!(shown["widening"], false);
    assert_eq!(kind(&state(&engine, &family), "notebooks")["enabled"], true);
    let changed = json!({"enabled":false});
    assert_eq!(
        commit(
            &engine,
            &family,
            "notebooks",
            &changed,
            &shown["preview"],
            false
        )["kind"],
        "stale"
    );
    let result = commit(
        &engine,
        &family,
        "notebooks",
        &draft,
        &shown["preview"],
        false,
    );
    assert!(result.get("error").is_none(), "{result}");
    assert_notebooks_disabled(&engine, &family);
    assert_eq!(
        commit(
            &engine,
            &family,
            "notebooks",
            &draft,
            &shown["preview"],
            false
        )["kind"],
        "stale"
    );
    engine.close();
}

#[test]
fn ep_res_narrow_off_with_an_unset_or_missing_notebook_path() {
    let tmp = tempfile::tempdir().unwrap();
    let db = tmp.path().join("notebook.sqlite");
    notebook_call(&notebook_store(&db), "notebooks", json!({}));
    for (name, path) in [
        ("unset", None),
        ("missing", Some(tmp.path().join("absent.sqlite"))),
    ] {
        let sync = tmp.path().join(name);
        let device = engine(&sync, true, json!({})).with_group_notebook_db(Some(db.clone()));
        let family = group(&device, "Family");
        enable_notebooks(&device, &family);
        device.close();
        let device = engine(&sync, true, json!({})).with_group_notebook_db(path);
        assert_eq!(kind(&state(&device, &family), "notebooks")["enabled"], true);
        let result = narrow(&device, &family, "notebooks", &json!({"enabled":false}));
        assert!(result.get("error").is_none(), "{name}: {result}");
        assert_notebooks_disabled(&device, &family);
        device.close();
    }
}

#[cfg(target_os = "linux")]
#[test]
fn ep_fix_busy_notebook_commit_leaves_another_groups_choices_available() {
    let tmp = tempfile::tempdir().unwrap();
    let db = tmp.path().join("notebook.sqlite");
    notebook_call(&notebook_store(&db), "notebooks", json!({}));
    let writer = rusqlite::Connection::open(&db).unwrap();
    writer
        .execute_batch("PRAGMA journal_mode = DELETE;")
        .unwrap();
    let engine =
        engine(&tmp.path().join("sync"), true, json!({})).with_group_notebook_db(Some(db.clone()));
    let family = group(&engine, "Family");
    let friends = group(&engine, "Friends");
    let on = json!({"enabled":true});
    let shown = preview(&engine, &family, "notebooks", &on);
    let other = preview(&engine, &friends, "models", &on);
    writer.execute_batch("BEGIN EXCLUSIVE;").unwrap();

    let open_db_handles = || {
        fs::read_dir("/proc/self/fd")
            .unwrap()
            .flatten()
            .filter(|entry| fs::read_link(entry.path()).is_ok_and(|path| path == db))
            .count()
    };
    let before = open_db_handles();
    let (send, reply) = mpsc::channel();
    let (other_reply, notebooks_reply) = thread::scope(|scope| {
        let notebook_commit =
            scope.spawn(|| commit(&engine, &family, "notebooks", &on, &shown["preview"], true));
        let start = Instant::now();
        while open_db_handles() <= before && start.elapsed() < Duration::from_millis(600) {
            thread::sleep(Duration::from_millis(5));
        }
        let reader_started = open_db_handles() > before;
        let other_commit = scope.spawn(|| {
            let result = commit(&engine, &friends, "models", &on, &other["preview"], true);
            send.send(result).unwrap();
        });
        let reply = reply.recv_timeout(Duration::from_millis(300));
        writer.execute_batch("ROLLBACK;").unwrap();
        let notebook_commit = notebook_commit.join().unwrap();
        other_commit.join().unwrap();
        assert!(
            reader_started,
            "the notebook connection must be open before probing the other group"
        );
        (reply, notebook_commit)
    });
    let response = other_reply
        .expect("the other group must commit while the notebook database is still locked");
    assert_eq!(kind(&response, "models")["enabled"], true);
    assert_eq!(kind(&response, "notebooks")["inventory_available"], false);
    assert_eq!(kind(&notebooks_reply, "notebooks")["enabled"], true);
    engine.close();
}

#[test]
fn ep_fix_a_person_removed_from_a_still_saved_group_cannot_use_choices() {
    use cache_groups::{apply, roster::Roster, GroupState, Member, Op, PendingOp, Saved};
    use cache_store::keys::SecretKey;

    let tmp = tempfile::tempdir().unwrap();
    let local_identity = cache_sync::identity::load_or_create(tmp.path()).unwrap().0;
    let admin = SecretKey::generate();
    let id = cache_groups::new_group_id();
    let mut group = GroupState::new(Roster::create(id, "Family", &admin, [1; 64], 1)).unwrap();
    let added = Member::new(&local_identity, [2; 64], false, 2, 1);
    let advance = |group: &mut GroupState, t, op| {
        let pending = PendingOp {
            by: admin.public(),
            t,
            op,
        };
        let next = apply(group.chain.head(), &[pending], &[], &admin, t)
            .unwrap()
            .unwrap();
        group.push_roster(next.roster).unwrap();
    };
    advance(&mut group, 2, Op::Add(added));
    assert!(group
        .chain
        .head()
        .member(&local_identity.public())
        .is_some());
    let file = tmp.path().join("groups.json");
    let mut saved = Saved {
        groups: vec![group],
        ..Default::default()
    };
    saved.save(&file).unwrap();
    let group = data_encoding::HEXLOWER.encode(&id);
    let device = engine(tmp.path(), true, json!({}));
    let draft = json!({"enabled":true});
    let previously = preview(&device, &group, "models", &draft);
    assert!(previously["preview"].is_string());
    device.close();
    advance(
        saved.get_mut(&id).unwrap(),
        3,
        Op::Remove(local_identity.public()),
    );
    saved.save(&file).unwrap();
    assert!(saved
        .get(&id)
        .unwrap()
        .chain
        .head()
        .member(&local_identity.public())
        .is_none());
    let device = engine(tmp.path(), true, json!({}));
    assert!(Saved::load(&file).unwrap().get(&id).is_some());
    assert_eq!(state(&device, &group)["kind"], "not_member");
    assert_refused(&device, &group, "models", "not_member");
    assert_eq!(
        commit(
            &device,
            &group,
            "models",
            &draft,
            &previously["preview"],
            true
        )["kind"],
        "not_member"
    );
    device.close();
}

fn assert_needs_proof(engine: &SyncEngine, group: &str, kind: &str, draft: &Value) -> Value {
    let shown = preview(engine, group, kind, draft);
    assert_eq!(shown["widening"], true);
    assert_eq!(narrow(engine, group, kind, draft)["kind"], "widening");
    assert_eq!(
        commit(engine, group, kind, draft, &shown["preview"], false)["kind"],
        "proof_required"
    );
    shown
}

#[test]
fn ep_fix_adding_a_settings_direction_on_an_enabled_kind_requires_proof() {
    let tmp = tempfile::tempdir().unwrap();
    let engine = engine(tmp.path(), true, json!({}));
    let family = group(&engine, "Family");
    let off = json!({"enabled":true,"settings_mode":"Off","settings":["units"]});
    let off_preview = preview(&engine, &family, "settings", &off);
    assert_eq!(
        kind(
            &commit(
                &engine,
                &family,
                "settings",
                &off,
                &off_preview["preview"],
                true
            ),
            "settings"
        )["enabled"],
        true
    );
    let take = json!({"enabled":true,"settings_mode":"TakeTheirs","settings":["units"]});
    let take_preview = assert_needs_proof(&engine, &family, "settings", &take);
    commit(
        &engine,
        &family,
        "settings",
        &take,
        &take_preview["preview"],
        true,
    );
    let both = json!({"enabled":true,"settings_mode":"Match","settings":["units"]});
    assert_needs_proof(&engine, &family, "settings", &both);
    engine.close();
}

#[test]
fn ep_fix_notebook_restoration_private_entries_and_cross_group_ticks_need_proof() {
    let tmp = tempfile::tempdir().unwrap();
    let db = tmp.path().join("notebook.sqlite");
    let store = notebook_store(&db);
    let public = notebook_call(
        &store,
        "notebook_save",
        json!({"template":"log","def":{"name":"Public","fields":[]}}),
    );
    notebook_call(
        &store,
        "entry_save",
        json!({
            "notebook_id":public["id"],"occurred_at":"2026-12-18T18:00:00-07:00","private":true,"title":"Private entry",
        }),
    );
    let engine = engine(&tmp.path().join("sync"), true, json!({})).with_group_notebook_db(Some(db));
    let family = group(&engine, "Family");
    let friends = group(&engine, "Friends");
    let imported = "d7d014f2-b63e-4d4d-a35e-925c58ae8fa1";
    notebook_call(
        &store,
        "group_sync_save_notebook",
        json!({
            "sync_id":imported,"origin_group":friends,"display_name":"From friends","expected_rev":null,
            "book":{"id":"from-friends","template":"log","def":{"name":"From friends","fields":[]}},
        }),
    );
    let row = |reply: &Value, name: &str| {
        reply["items"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["name"] == name)
            .unwrap()
            .clone()
    };
    let on = json!({"enabled":true});
    let initial = preview(&engine, &family, "notebooks", &on);
    assert_eq!(row(&initial, "From friends")["would_send"], false);
    let public_row = row(&initial, "Public");
    let public_id = public_row["id"].as_str().unwrap();
    commit(
        &engine,
        &family,
        "notebooks",
        &on,
        &initial["preview"],
        true,
    );

    let restricted = json!({"enabled":true,"include_private":[public_id]});
    let shown = assert_needs_proof(&engine, &family, "notebooks", &restricted);
    let included = row(&shown, "Public");
    assert_eq!(included["private"], false);
    assert_eq!(included["private_included"], true);
    assert!(included["size"].as_u64().unwrap() > public_row["size"].as_u64().unwrap());
    commit(
        &engine,
        &family,
        "notebooks",
        &restricted,
        &shown["preview"],
        true,
    );
    let policy = call(&engine, "group_notebook_status", json!({}));
    assert_eq!(policy["circles"][0]["choices"][public_id], true);

    let fewer = json!({"enabled":true,"items":{(public_id):false}});
    assert_eq!(
        kind(&narrow(&engine, &family, "notebooks", &fewer), "notebooks")["item_choices"]
            [public_id],
        false
    );
    assert_needs_proof(&engine, &family, "notebooks", &on);
    let cross_group = json!({"enabled":true,"items":{(public_id):false,(imported):true}});
    let shown = assert_needs_proof(&engine, &family, "notebooks", &cross_group);
    let shared = row(&shown, "From friends");
    assert_eq!(shared["would_send"], true);
    assert_eq!(shared["private_included"], false);
    let applied = commit(
        &engine,
        &family,
        "notebooks",
        &cross_group,
        &shown["preview"],
        true,
    );
    assert_eq!(kind(&applied, "notebooks")["item_choices"][imported], true);
    let policy = call(&engine, "group_notebook_status", json!({}));
    assert_eq!(policy["circles"][0]["public_choices"], json!([imported]));
    assert!(policy["circles"][0]["choices"][imported].is_null());
    engine.close();
}

#[test]
fn ep_fix_an_item_removed_after_preview_makes_commit_stale() {
    let tmp = tempfile::tempdir().unwrap();
    let db = tmp.path().join("notebook.sqlite");
    let store = notebook_store(&db);
    let book = notebook_call(
        &store,
        "notebook_save",
        json!({"template":"log","def":{"name":"Trip","fields":[]}}),
    );
    let engine = engine(&tmp.path().join("sync"), true, json!({})).with_group_notebook_db(Some(db));
    let family = group(&engine, "Family");
    let inventory = preview(&engine, &family, "notebooks", &json!({"enabled":true}));
    let id = inventory["items"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["name"] == "Trip")
        .unwrap()["id"]
        .as_str()
        .unwrap();
    let draft = json!({"enabled":true,"items":{(id):false}});
    let shown = preview(&engine, &family, "notebooks", &draft);
    notebook_call(
        &store,
        "notebook_delete_permanent",
        json!({"id":book["id"]}),
    );
    assert_eq!(
        preview(&engine, &family, "notebooks", &draft)["kind"],
        "unknown_item"
    );
    assert_eq!(
        commit(
            &engine,
            &family,
            "notebooks",
            &draft,
            &shown["preview"],
            true
        )["kind"],
        "stale"
    );
    assert_eq!(
        kind(&state(&engine, &family), "notebooks")["enabled"],
        false
    );
    engine.close();
}

#[test]
fn ep_fix_enabled_notebook_preview_describes_the_public_default() {
    let tmp = tempfile::tempdir().unwrap();
    let db = tmp.path().join("notebook.sqlite");
    notebook_call(&notebook_store(&db), "notebooks", json!({}));
    let engine = engine(&tmp.path().join("sync"), true, json!({})).with_group_notebook_db(Some(db));
    let family = group(&engine, "Family");
    let on = json!({"enabled":true});
    let shown = preview(&engine, &family, "notebooks", &on);
    assert_eq!(shown["new_items_included"], true);
    assert_eq!(shown["new_items_note"], "public_notebooks");
    assert!(preview(&engine, &family, "models", &on)["new_items_note"].is_null());
    assert!(
        preview(&engine, &family, "notebooks", &json!({"enabled":false}))["new_items_note"]
            .is_null()
    );
    engine.close();
}
