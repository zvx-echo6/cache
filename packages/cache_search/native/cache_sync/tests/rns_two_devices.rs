//! Two engines with Reticulum on over loopback TCP, linked with a short code over Reticulum: a file syncs, then a 150 MB file is cut off
//! half way and resumes from the windows
//! already verified.
#![cfg(any(target_os = "linux", target_os = "android"))]

mod common;
#[path = "support/group_serving.rs"]
mod scoped;

use common::*;
use serde_json::json;
use std::sync::Mutex;
use std::time::{Duration, Instant};

// Each case runs live Reticulum nodes. Keep the 150 MiB transfer from competing
// with the scoped request timings on the same loopback and Rust test process.
static RETICULUM_FIXTURES: Mutex<()> = Mutex::new(());

#[test]
fn link_sync_cut_and_resume_over_reticulum() {
    let _fixture = RETICULUM_FIXTURES.lock().unwrap_or_else(|p| p.into_inner());
    let tmp = tempfile::tempdir().unwrap();
    let (da, db) = (tmp.path().join("a"), tmp.path().join("b"));
    let (fa, fb) = (tmp.path().join("folder-a"), tmp.path().join("folder-b"));
    std::fs::create_dir_all(&fa).unwrap();
    std::fs::write(fa.join("notes.txt"), "first").unwrap();

    let port = free_port();
    let a = engine(&da, "Desk", Some(port), None);
    let b = engine(&db, "Phone", None, Some(port));

    let code = call(&a, "link_code", json!({}))["code"].as_str().unwrap().to_string();
    let linked = call(&b, "link", json!({"code": code}));
    assert_eq!(linked["name"], "Desk");
    // Both saved the other's Reticulum address from the pairing.
    wait("both sides to hold the address", 20, || saved_peer(&da)["rns"]["dest"].is_string() && saved_peer(&db)["rns"]["dest"].is_string());

    let id = call(&a, "share_add", json!({"path": fa, "name": "Family"}))["id"].as_str().unwrap().to_string();
    call(&b, "sync_now", json!({}));
    wait("the offer on B", 90, || call(&b, "status", json!({}))["offers"].as_array().map(|o| !o.is_empty()).unwrap_or(false));
    call(&b, "share_join", json!({"id": id, "path": fb}));
    call(&b, "sync_now", json!({}));
    wait("the file on B", 90, || fb.join("notes.txt").exists());
    assert_eq!(via(&b, "Desk").as_deref(), Some("reticulum"), "Reticulum answered");

    // 150 MB: cut off part way, then resumed.
    let big = random(150 * 1024 * 1024, 9);
    let want = blake3::hash(&big);
    std::fs::write(fa.join("big.bin"), &big).unwrap();
    drop(big);
    call(&a, "sync_now", json!({}));
    call(&b, "sync_now", json!({}));
    let done_of = |e: &cache_sync::SyncEngine| call(e, "status", json!({}))["transfer"]["done"].as_u64();
    let t = Instant::now();
    wait("a third of the file", 240, || done_of(&b).unwrap_or(0) >= 50 * 1024 * 1024);
    println!("RESULT t2_first_third secs={:.1}", t.elapsed().as_secs_f64());
    assert!(!fb.join("big.bin").exists(), "the file is not whole yet");

    // The cut: the provider stops (its TCP link goes), and this device stops waiting on the dead link.
    a.close();
    call(&b, "set_policy", json!({"network": false}));
    wait("the transfer to stop", 60, || call(&b, "status", json!({}))["transfer"].is_null());
    assert!(!fb.join("big.bin").exists());

    let a = engine(&da, "Desk", Some(port), None);
    call(&b, "set_policy", json!({"network": true}));
    let mut first_after = None;
    let start = Instant::now();
    wait("the file on B", 300, || {
        if first_after.is_none() {
            first_after = done_of(&b).filter(|d| *d > 0);
        }
        fb.join("big.bin").exists() && call(&b, "status", json!({}))["transfer"].is_null()
    });
    println!("RESULT t2_resume secs={:.1}", start.elapsed().as_secs_f64());
    let first = first_after.expect("progress was seen after the restart");
    assert!(first >= 48 * 1024 * 1024, "the resumed transfer starts from the verified windows ({first} bytes), not from zero");
    let got = std::fs::read(fb.join("big.bin")).unwrap();
    assert_eq!(blake3::hash(&got), want, "the file is byte for byte the original");
    a.close();
    b.close();
    let _ = Duration::from_secs(0);
}

#[test]
fn group_partial_file_resumes_after_receiver_restart_without_a_partial_install() {
    use cache_store::{Hash, Options, Status, Store};
    use cache_sync::circles::{Folder, Kind};

    let _fixture = RETICULUM_FIXTURES.lock().unwrap_or_else(|p| p.into_inner());
    let tmp = tempfile::tempdir().unwrap();
    let provider_dir = tmp.path().join("provider");
    let client_dir = tmp.path().join("client");
    let root = tmp.path().join("models");
    let bytes = random(96 * 1024 * 1024, 6120);
    let hash = Hash::from(blake3::hash(&bytes));
    scoped::put(&root.join("large.gguf"), &bytes);

    let hub = common::hub();
    let provider = scoped::configured_engine(&provider_dir, "Provider", json!({
        "rns_interfaces":{"tcp_connect":hub,"ingress_control":false},
        "group_inventory_roots":{"models":root},
    }));
    let client = scoped::auto_engine(&client_dir, "Client", &hub);
    let group = scoped::group(&provider, "Partial package");
    scoped::join(&provider, &client, group, false);
    let request = scoped::scope(&provider, group, Kind::Models);
    provider.register_circle_root(Folder::Models, &root).unwrap();
    scoped::enable(&provider, request);
    scoped::enable(&client, request);
    scoped::negotiate(&provider, &client, group);

    let store = Store::open(&client_dir.join("store"), Options::default()).unwrap();
    wait("the receiver has verified only part of the group file", 180, || {
        matches!(store.status(&hash), Ok(Status::Partial { .. }))
    });
    assert!(scoped::installed(&client, Kind::Models, Folder::Models, "large.gguf").is_empty(),
        "verified chunks must not appear as an installed item");
    drop(store);
    client.close();

    let store = Store::open(&client_dir.join("store"), Options::default()).unwrap();
    assert!(matches!(store.status(&hash), Ok(Status::Partial { .. })), "the verified ranges survive engine close");
    drop(store);
    let client = scoped::auto_engine(&client_dir, "Client", &hub);
    scoped::negotiate(&provider, &client, group);
    assert!(scoped::installed(&client, Kind::Models, Folder::Models, "large.gguf").is_empty(),
        "restart does not expose the incomplete package");
    wait("the automatic group resume installs the complete file", 240, || {
        scoped::installed(&client, Kind::Models, Folder::Models, "large.gguf").len() == 1
    });
    assert_eq!(scoped::installed(&client, Kind::Models, Folder::Models, "large.gguf")[0].1, bytes);
    provider.close();
    client.close();
}

#[test]
fn overlapping_family_boys_and_friends_keep_lists_and_items_inside_each_circle() {
    use cache_sync::circles::{Circle, Folder, Kind, Selection};
    use cache_sync::group_serving::SUMMARY;

    let _fixture = RETICULUM_FIXTURES.lock().unwrap_or_else(|p| p.into_inner());
    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let a_dir = tmp.path().join("a-family-and-boys");
    let b_dir = tmp.path().join("b-boys-and-friends");
    let c_dir = tmp.path().join("c-family-only");
    let d_dir = tmp.path().join("d-friends-only");
    let a = scoped::auto_engine(&a_dir, "A", &hub);
    let b = scoped::auto_engine(&b_dir, "B", &hub);
    let c = scoped::auto_engine(&c_dir, "C", &hub);
    let d = scoped::auto_engine(&d_dir, "D", &hub);

    let family = scoped::group(&a, "Family");
    scoped::join(&a, &b, family, false);
    scoped::join(&a, &c, family, false);
    let boys = scoped::group(&a, "The Boys");
    scoped::join(&a, &b, boys, false);
    let friends = scoped::group(&d, "Friend's family");
    scoped::join(&d, &b, friends, false);

    let a_root = tmp.path().join("a-models");
    let b_root = tmp.path().join("b-models");
    let d_root = tmp.path().join("d-models");
    scoped::put(&a_root.join("family.gguf"), b"Family only item");
    scoped::put(&b_root.join("boys.gguf"), b"The Boys only item");
    scoped::put(&d_root.join("friends.gguf"), b"Friend's family only item");
    a.register_circle_root(Folder::Models, &a_root).unwrap();
    b.register_circle_root(Folder::Models, &b_root).unwrap();
    d.register_circle_root(Folder::Models, &d_root).unwrap();
    for engine in [&a, &b, &c, &d] {
        engine.rescan_circle_items().unwrap();
    }
    let item = |engine: &cache_sync::SyncEngine, file: &str| {
        engine.circles().items(Kind::Models).into_iter().find(|(_, row)| {
            row.manifest.files.iter().any(|entry| entry.path == file)
        }).unwrap().0
    };
    let family_item = item(&a, "family.gguf");
    let boys_item = item(&b, "boys.gguf");
    let friends_item = item(&d, "friends.gguf");
    let selected = |id| Selection {
        enabled: true,
        items: [(id, true)].into(),
        ..Default::default()
    };
    let family_scope = Circle::group(family, Kind::Models);
    let boys_scope = Circle::group(boys, Kind::Models);
    let friends_scope = Circle::group(friends, Kind::Models);
    a.circles().set_selection(family_scope, selected(family_item.clone())).unwrap();
    b.circles().set_selection(family_scope, Selection { enabled: true, items: [(boys_item.clone(), false)].into(), ..Default::default() }).unwrap();
    c.circles().set_selection(family_scope, Selection { enabled: true, ..Default::default() }).unwrap();
    a.circles().set_selection(boys_scope, Selection { enabled: true, items: [(family_item.clone(), false)].into(), ..Default::default() }).unwrap();
    b.circles().set_selection(boys_scope, selected(boys_item)).unwrap();
    b.circles().set_selection(friends_scope, Selection { enabled: true, ..Default::default() }).unwrap();
    d.circles().set_selection(friends_scope, selected(friends_item)).unwrap();

    let family_from_a = scoped::scope(&a, family, Kind::Models);
    let boys_from_b = scoped::scope(&b, boys, Kind::Models);
    let friends_from_d = scoped::scope(&d, friends, Kind::Models);
    scoped::negotiate(&a, &b, family);
    scoped::negotiate(&a, &c, family);
    scoped::negotiate(&a, &b, boys);
    scoped::negotiate(&d, &b, friends);

    let paths = |client: &cache_sync::SyncEngine, provider: &cache_sync::SyncEngine, request| {
        scoped::list(client, scoped::key(provider), request, None, false).unwrap().1.into_iter()
            .filter_map(|row| row.file.map(|file| file.relative_path))
            .collect::<Vec<_>>()
    };
    wait("Family and The Boys items do not appear in Friend's family", 30, || {
        paths(&b, &a, family_from_a).contains(&"family.gguf".to_owned())
            && paths(&c, &a, family_from_a).contains(&"family.gguf".to_owned())
            && paths(&a, &b, boys_from_b).contains(&"boys.gguf".to_owned())
            && paths(&b, &d, friends_from_d).contains(&"friends.gguf".to_owned())
    });
    assert_eq!(paths(&b, &a, family_from_a), vec!["family.gguf"]);
    assert_eq!(paths(&c, &a, family_from_a), vec!["family.gguf"]);
    assert_eq!(paths(&a, &b, boys_from_b), vec!["boys.gguf"], "B does not relay Family's item into The Boys");
    assert_eq!(paths(&b, &d, friends_from_d), vec!["friends.gguf"]);
    assert_eq!(scoped::raw(&c, scoped::key(&b), SUMMARY, scoped::raw_scope(boys_from_b))["error"], "group sync refused", "C cannot read The Boys");
    assert_eq!(scoped::raw(&a, scoped::key(&d), SUMMARY, scoped::raw_scope(friends_from_d))["error"], "not a group member", "A cannot read Friend's family");
    assert_eq!(scoped::raw(&d, scoped::key(&a), SUMMARY, scoped::raw_scope(family_from_a))["error"], "not a group member", "D cannot read Family");
    assert!(a.group_sync_status(friends).is_none());
    assert!(c.group_sync_status(boys).is_none());
    assert!(d.group_sync_status(family).is_none());

    for engine in [a, b, c, d] { engine.close(); }
}

#[test]
fn linked_windows_require_a_current_offer_on_fast_and_medium() {
    use cache_store::{Hash, Options, Store};

    let _fixture = RETICULUM_FIXTURES.lock().unwrap_or_else(|p| p.into_inner());
    let tmp = tempfile::tempdir().unwrap();
    let provider_dir = tmp.path().join("provider");
    let root = tmp.path().join("files");
    let offered = b"offered linked file";
    let hidden = b"cached linked file switched off";
    let unlisted = b"complete blob with no share";
    std::fs::create_dir_all(&root).unwrap();
    for (name, contents) in [
        ("offered.txt", offered.as_slice()),
        ("alias.txt", offered.as_slice()),
        ("hidden.txt", hidden.as_slice()),
    ] {
        let path = root.join(name);
        std::fs::write(&path, contents).unwrap();
        std::fs::File::open(path).unwrap().set_modified(std::time::SystemTime::now() - Duration::from_secs(60)).unwrap();
    }
    let store = Store::open(&provider_dir.join("store"), Options::default()).unwrap();
    let added = store.add_bytes(unlisted).unwrap();
    store.set_tag(b"unlisted-fixture", &added.hash).unwrap();
    drop(added);
    store.shutdown().unwrap();
    drop(store);

    let port = free_port();
    let provider = engine(&provider_dir, "Provider", Some(port), None);
    let client = engine(&tmp.path().join("client"), "Client", None, Some(port));
    let code = call(&provider, "link_code", json!({}));
    call(&client, "link", json!({"code":code["code"]}));
    let peer = call(&provider, "status", json!({}))["id"].clone();
    call(&provider, "share_add", json!({"id":"files","path":root}));
    call(&provider, "test_round", json!({}));
    let window = |contents: &[u8]| {
        let hash = Hash::from(blake3::hash(contents));
        let result = call(&client, "test_group_raw", json!({
            "peer":peer,"path":cache_rns::blobs::BLOB_PATH,"bytes":cache_rns::blobs::encode_want(&hash,0,1)
        }));
        assert_eq!(result["ok"], true, "{result}");
        result["reply"].as_str().unwrap().to_owned()
    };
    let expected = window(offered);
    assert_eq!(expected.as_bytes()[0], 0);
    assert_eq!(window(hidden).as_bytes()[0], 0, "the source is readable and cached");
    call(&provider, "set_off", json!({"id":"files","off":["alias.txt","hidden.txt"]}));
    for speed in ["fast", "medium"] {
        std::fs::write(provider_dir.join("serve-speed"), speed).unwrap();
        assert_eq!(window(offered), expected, "{speed}");
        assert_eq!(window(hidden).as_bytes(), [1], "{speed}");
        assert_eq!(window(unlisted).as_bytes(), [1], "{speed}");
    }
    std::fs::write(provider_dir.join("serve-speed"), "slow").unwrap();
    assert_eq!(window(unlisted).as_bytes(), [cache_rns::blobs::TOO_SLOW]);
    let client_key = scoped::key(&client).to_string();
    let summary = call(&provider, "test_summary", json!({"peer":client_key}));
    let share = &summary["shares"][0];
    let page = call(&client, "test_group_raw", json!({"peer":peer, "path":"/cache/diff", "body":{
        "share":"files", "epoch":share["index"]["epoch"], "fp":share["fp"], "c":0, "inl":true
    }}));
    assert_eq!(page["ok"], true, "{page}");
    let page: cache_sync::delta::Page = serde_json::from_str(page["reply"].as_str().unwrap()).unwrap();
    assert_eq!(page.changes.len(), 1);
    assert_eq!(page.changes[0].p, "offered.txt");
    assert_eq!(cache_sync::delta::inline_bytes(&page.changes[0]).as_deref(), Some(offered.as_slice()));
    assert_ne!(page.changes[0].e.as_ref().unwrap().hash, Hash::from(blake3::hash(unlisted)).to_hex());
    provider.close();
    client.close();
}

#[test]
fn scoped_views_and_windows_omit_excluded_items_and_require_the_exact_circle() {
    use cache_store::{Hash, Options, Store};
    use cache_sync::{
        circles::{Folder, Kind, Selection}, group_serving::{PageOptions, Query, Reply, SUMMARY},
    };

    let _fixture = RETICULUM_FIXTURES.lock().unwrap_or_else(|p| p.into_inner());
    let tmp = tempfile::tempdir().unwrap();
    let provider_dir = tmp.path().join("provider");
    let client_dir = tmp.path().join("client");
    let root = tmp.path().join("models");
    let bytes = b"scoped cached bytes";
    let hidden = b"group-secret-marker";
    scoped::put(&root.join("alpha.gguf"), bytes);
    scoped::put(&root.join("second.gguf"), b"second visible model");
    scoped::put(&root.join("hidden-alias.gguf"), bytes);
    scoped::put(&root.join("hidden-unique.gguf"), hidden);
    let store = Store::open(&provider_dir.join("store"), Options::default()).unwrap();
    for (tag, data) in [(b"shared-hash".as_slice(), bytes.as_slice()), (b"hidden-hash".as_slice(), hidden.as_slice())] {
        let held = store.add_bytes(data).unwrap();
        store.set_tag(tag, &held.hash).unwrap();
    }
    store.shutdown().unwrap();
    drop(store);

    let port = free_port();
    let provider = scoped::engine(&provider_dir, "Provider", port, true, true);
    let client = scoped::engine(&client_dir, "Member", port, false, true);
    let other = scoped::engine(&tmp.path().join("other"), "Other group", port, false, true);
    let outsider = scoped::engine(&tmp.path().join("outsider"), "Linked outsider", port, false, true);
    scoped::link(&provider, &outsider);
    let group = scoped::group(&provider, "Library circle");
    let other_group = scoped::group(&provider, "Other circle");
    scoped::join(&provider, &client, group, false);
    scoped::join(&provider, &other, other_group, false);
    assert!(call(&client, "status", json!({}))["peers"].as_array().unwrap().is_empty());
    let peer = scoped::key(&provider);
    let request = scoped::scope(&provider, group, Kind::Models);
    let other_scope = scoped::scope(&provider, other_group, Kind::Models);
    scoped::enable(&client, request);
    scoped::enable(&provider, other_scope);
    scoped::enable(&other, other_scope);
    scoped::negotiate(&provider, &client, group);
    scoped::negotiate(&provider, &other, other_group);
    provider.register_circle_root(Folder::Models, &root).unwrap();
    call(&provider, "test_round", json!({}));
    let items = provider.circles().items(Kind::Models);
    let item_id = |path: &str| {
        items.iter().find(|(_, item)| item.manifest.files.iter().any(|f| f.path == path)).unwrap().0.clone()
    };
    let alias = item_id("hidden-alias.gguf");
    let unique = item_id("hidden-unique.gguf");
    provider.circles().set_selection(request.circle, Selection {
        enabled: true, items: [(alias.clone(), false), (unique, false)].into(), ..Default::default()
    }).unwrap();

    for (asker, scope) in [(&client, other_scope), (&other, request), (&outsider, request)] {
        let refusal = scoped::raw(asker, peer, SUMMARY, scoped::raw_scope(scope));
        assert_eq!(refusal, json!({"ok":false,"error":"group sync refused"}));
    }
    for field in ["roster_version", "key_epoch", "version", "group_id"] {
        let mut scope = scoped::raw_scope(request);
        scope[field] = if field == "group_id" { json!("00000000000000000000000000000000") } else { json!(99) };
        assert_eq!(scoped::raw(&client, peer, SUMMARY, scope)["error"], "group sync refused");
    }
    let view = scoped::summary(&client, peer, request);
    let list = scoped::list(&client, peer, request, Some(1), true).unwrap();
    assert_eq!(list.0, view);
    assert_eq!(view.revision, 1, "the absent or excluded records do not advance the counter");
    assert_eq!(list.1.len(), 2);
    let changes_query = Query::Changes { view, page: PageOptions { inline: true, ..Default::default() } };
    let changes = scoped::ask(&client, peer, request, changes_query.clone()).unwrap();
    let Reply::Changes(_, page) = &changes else { panic!("expected changes") };
    assert_eq!(page.records, list.1);
    let visible = list.1.iter().find(|row| row.file.as_ref().unwrap().relative_path == "alpha.gguf").unwrap();
    let offered = scoped::window(visible);
    assert_eq!(visible.inline_bytes().unwrap().as_deref(), Some(bytes.as_slice()));
    assert_eq!(offered.file.hash, Hash::from(blake3::hash(bytes)));
    std::fs::write(provider_dir.join("serve-speed"), "fast").unwrap();
    scoped::admit_model(&provider, other_scope.circle, scoped::key(&other), "other-only.gguf", b"other circle data");
    let other_list = scoped::list(&other, peer, other_scope, None, false).unwrap();
    let other_only = other_list.1.iter().find(|row| row.file.as_ref().unwrap().relative_path == "other-only.gguf").unwrap();
    assert!(matches!(scoped::ask(&other, peer, other_scope, Query::Window {
        view: other_list.0, file: scoped::window(other_only),
    }).unwrap(), Reply::Window(_)));
    assert_eq!(scoped::raw_window(&client, peer, request, view, &scoped::window(other_only))["error"], "group sync refused");
    assert_eq!(scoped::raw_window(&outsider, peer, request, view, &offered)["error"], "group sync refused");
    let Reply::Window(group_only_piece) = scoped::ask(&client, peer, request, Query::Window { view, file: offered.clone() }).unwrap() else {
        panic!("expected a window on the group-only link");
    };
    assert_eq!(&group_only_piece[8..], bytes);
    scoped::link(&provider, &client);
    let mut excluded = offered.clone();
    excluded.publication.item_id = serde_json::to_value(alias).unwrap().as_str().unwrap().to_owned();
    excluded.file.relative_path = "hidden-alias.gguf".into();
    let mut wrong_range = offered.clone();
    wrong_range.end_chunk = 2;
    assert_eq!(scoped::raw_window(&client, peer, request, view, &wrong_range)["error"], "group sync refused");
    let mut wrong_hash = offered.clone();
    wrong_hash.file.hash = Hash::from(blake3::hash(hidden));
    let mut wrong_version = offered.clone();
    wrong_version.revision += 1;
    let mut wrong_path = offered.clone();
    wrong_path.file.relative_path = excluded.file.relative_path.clone();
    for speed in ["fast", "medium", "slow"] {
        std::fs::write(provider_dir.join("serve-speed"), speed).unwrap();
        let result = scoped::ask(&client, peer, request, Query::Window { view, file: offered.clone() });
        if speed == "slow" {
            assert_eq!(result.unwrap_err().to_string(), "group sync refused");
            assert_eq!(scoped::ask(&client, peer, request, changes_query.clone()).unwrap(), changes);
        } else {
            let Reply::Window(piece) = result.unwrap() else { panic!("expected a verified window") };
            assert_eq!(&piece[8..], bytes);
        }
        for file in [&excluded, &wrong_range, &wrong_hash, &wrong_version, &wrong_path] {
            assert_eq!(
                scoped::ask(&client, peer, request, Query::Window { view, file: file.clone() }).unwrap_err().to_string(),
                "group sync refused", "{speed} {file:?}"
            );
        }
        let unlisted = call(&outsider, "test_group_raw", json!({
            "peer":peer,"path":cache_rns::blobs::BLOB_PATH,"bytes":cache_rns::blobs::encode_want(&offered.file.hash,0,1)
        }));
        let expected = if speed == "slow" { [4] } else { [1] };
        assert_eq!(unlisted["reply"].as_str().unwrap().as_bytes(), expected, "linked outsider on {speed}");
    }

    for name in ["hidden-alias.gguf", "hidden-unique.gguf"] {
        std::fs::remove_file(root.join(name)).unwrap();
    }
    call(&provider, "test_round", json!({}));
    assert_eq!(scoped::summary(&client, peer, request), view);
    assert_eq!(scoped::list(&client, peer, request, Some(1), true).unwrap(), list);
    assert_eq!(scoped::ask(&client, peer, request, changes_query).unwrap(), changes);

    let Reply::List(_, first) = scoped::ask(&client, peer, request, Query::List { view: Some(view), page: scoped::first_page() }).unwrap() else {
        panic!("expected the first list page");
    };
    let next = first.next.unwrap();
    let mut choice = provider.circles().selection(request.circle);
    choice.items.insert(item_id("second.gguf"), false);
    provider.circles().set_selection(request.circle, choice).unwrap();
    let stale = Query::List { view: Some(view), page: PageOptions { cursor: next, ..Default::default() } };
    assert_eq!(scoped::ask(&client, peer, request, stale).unwrap_err().to_string(), "group sync view changed");
    let (replacement, list) = scoped::list(&client, peer, request, Some(1), true).unwrap();
    assert_ne!(replacement.fp, view.fp);
    assert_eq!(list.len(), 1);
    assert_eq!(list[0].file.as_ref().unwrap().relative_path, "alpha.gguf");
    assert!(scoped::ask(&client, peer, request, Query::Changes {
        view, page: PageOptions { cursor: view.cursor(), ..Default::default() },
    }).is_err());

    let edited = b"new bytes in the visible model";
    scoped::put(&root.join("alpha.gguf"), edited);
    call(&provider, "test_round", json!({}));
    let changed = scoped::summary(&client, peer, request);
    assert_eq!((changed.epoch, changed.fp), (replacement.epoch, replacement.fp));
    assert_eq!(changed.revision, replacement.revision + 1);
    let Reply::Changes(_, page) = scoped::ask(&client, peer, request, Query::Changes {
        view: changed, page: PageOptions { cursor: replacement.cursor(), inline: true, ..Default::default() },
    }).unwrap() else {
        panic!("expected the scoped edit");
    };
    assert_eq!(page.records.len(), 1);
    assert_eq!(page.records[0].inline_bytes().unwrap().as_deref(), Some(edited.as_slice()));

    provider.circles().record_delete(&item_id("alpha.gguf")).unwrap();
    let deleted = scoped::summary(&client, peer, request);
    let Reply::Changes(_, page) = scoped::ask(&client, peer, request, Query::Changes {
        view: deleted, page: PageOptions { cursor: changed.cursor(), ..Default::default() },
    }).unwrap() else {
        panic!("expected the scoped deletion");
    };
    assert_eq!(page.records.len(), 1);
    assert_eq!(page.records[0].operation, cache_sync::group_serving::RecordOperation::Delete);
    assert_eq!(page.records[0].publication.publisher, scoped::key(&provider).to_string());
    assert_eq!(page.records[0].deletion.as_ref().unwrap().target, offered.publication);
    assert!(page.records[0].file.is_none());
    let mut request_body = scoped::raw_scope(request);
    request_body["epoch"] = json!(deleted.epoch);
    request_body["fp"] = json!(deleted.fp);
    request_body["view_revision"] = json!(deleted.revision);
    let refused = scoped::raw(&outsider, peer, cache_sync::group_serving::CHANGES, request_body);
    assert_eq!(refused["error"], "group sync refused");

    provider.close();
    let provider = scoped::engine(&provider_dir, "Provider", port, true, false);
    wait("the linked path answers after restart", 40, || {
        scoped::raw(&outsider, peer, "/cache/summary", json!({}))["ok"] == true
    });
    std::thread::scope(|threads| {
        let unknown = threads.spawn(|| scoped::raw(&outsider, peer, "/cache/group/sync/v1/unknown", scoped::raw_scope(request)));
        let disabled = scoped::raw(&outsider, peer, SUMMARY, scoped::raw_scope(request));
        assert_eq!(disabled, unknown.join().unwrap());
        assert_eq!(disabled["ok"], false);
    });

    for engine in [provider, client, other, outsider] {
        engine.close();
    }
}

#[test]
fn a_changes_cursor_cannot_skip_records_after_the_history_resets() {
    use cache_sync::{circles::{Folder, Kind}, group_serving::CHANGES};

    let _fixture = RETICULUM_FIXTURES.lock().unwrap_or_else(|p| p.into_inner());
    let tmp = tempfile::tempdir().unwrap();
    let port = free_port();
    let provider = scoped::engine(&tmp.path().join("provider"), "Provider", port, true, true);
    let client = scoped::engine(&tmp.path().join("client"), "Member", port, false, true);
    let group = scoped::group(&provider, "Reset history");
    scoped::join(&provider, &client, group, false);
    let request = scoped::scope(&provider, group, Kind::Models);
    scoped::enable(&provider, request);
    scoped::enable(&client, request);
    scoped::negotiate(&provider, &client, group);
    let peer = scoped::key(&provider);
    let publisher = scoped::key(&client);
    let kept = scoped::admit_model(&provider, request.circle, publisher, "kept.gguf", b"before");
    let lost = scoped::admit_model(&provider, request.circle, publisher, "lost.gguf", b"lost");
    let (old, rows) = scoped::list(&client, peer, request, None, false).unwrap();
    assert_eq!(rows.len(), 2);
    assert_eq!(old.revision, 2);

    let path = provider.circles().file_path(&lost, Folder::Models, "lost.gguf").unwrap();
    std::fs::remove_file(path).unwrap();
    provider.rescan_circle_items().unwrap();
    let reset = scoped::summary(&client, peer, request);
    assert_eq!(reset.revision, 1);
    assert_eq!(reset.fp, old.fp, "the selection and roster did not change");
    assert_ne!(reset.epoch, old.epoch);
    let path = provider.circles().file_path(&kept, Folder::Models, "kept.gguf").unwrap();
    scoped::put(&path, b"edited since the reset");
    provider.rescan_circle_items().unwrap();
    let (current, rows) = scoped::list(&client, peer, request, None, true).unwrap();
    assert_eq!(current.revision, old.revision, "the old counter is numerically valid again");
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].inline_bytes().unwrap().as_deref(), Some(b"edited since the reset".as_slice()));
    let mut body = scoped::raw_scope(request);
    body["epoch"] = json!(current.epoch);
    body["fp"] = json!(current.fp);
    body["view_revision"] = json!(current.revision);
    body["c"] = json!(old.revision);
    body["cursor_epoch"] = json!(old.epoch);
    assert_eq!(scoped::raw(&client, peer, CHANGES, body)["error"], "group sync view changed");
    provider.close();
    client.close();
}

#[test]
fn a_group_replica_window_requires_the_published_identity() {
    use cache_sync::{circles::Kind, group_serving::Reply};

    let _fixture = RETICULUM_FIXTURES.lock().unwrap_or_else(|p| p.into_inner());
    let tmp = tempfile::tempdir().unwrap();
    let port = free_port();
    let dir = tmp.path().join("provider");
    let provider = scoped::engine(&dir, "Provider", port, true, true);
    let client = scoped::engine(&tmp.path().join("client"), "Member", port, false, true);
    let group = scoped::group(&provider, "Replicas");
    scoped::join(&provider, &client, group, false);
    let request = scoped::scope(&provider, group, Kind::Models);
    scoped::enable(&provider, request);
    scoped::enable(&client, request);
    scoped::negotiate(&provider, &client, group);
    let peer = scoped::key(&provider);
    let bytes = b"group replica";
    let local = scoped::admit_model(&provider, request.circle, scoped::key(&client), "replica.gguf", bytes);
    let (view, records) = scoped::list(&client, peer, request, None, false).unwrap();
    let mut file = scoped::window(&records[0]);
    std::fs::write(dir.join("serve-speed"), "fast").unwrap();
    let Reply::Window(piece) = scoped::ask(&client, peer, request, cache_sync::group_serving::Query::Window {
        view, file: file.clone(),
    }).unwrap() else { panic!("the published identity must resolve") };
    assert_eq!(&piece[8..], bytes);
    file.publication.publisher = peer.to_string();
    file.publication.item_id = serde_json::to_value(local).unwrap().as_str().unwrap().to_owned();
    assert_eq!(scoped::raw_window(&client, peer, request, view, &file)["error"], "group sync refused");
    provider.close();
    client.close();
}

#[test]
fn notebook_packages_are_complete_signed_and_checked_against_current_group_policy() {
    use cache_sync::{circles::Kind, group_serving::SUMMARY};
    use serde_json::Value;

    let _fixture = RETICULUM_FIXTURES.lock().unwrap_or_else(|p| p.into_inner());
    let tmp = tempfile::tempdir().unwrap();
    let addr = format!("127.0.0.1:{}", free_port());
    let provider = scoped::configured_engine(&tmp.path().join("provider"), "Provider", json!({
        "rns_interfaces":{"tcp_listen":addr,"ingress_control":false},
    }));
    let client = scoped::configured_engine(&tmp.path().join("client"), "Member", json!({
        "rns_interfaces":{"tcp_connect":addr,"ingress_control":false},
    }));
    let outsider = scoped::configured_engine(&tmp.path().join("outsider"), "Outsider", json!({
        "rns_interfaces":{"tcp_connect":addr,"ingress_control":false},
    }));
    scoped::link(&provider, &outsider);
    let group = scoped::group(&provider, "Notebook group");
    let group_id = data_encoding::HEXLOWER.encode(&group);
    scoped::join(&provider, &client, group, false);
    scoped::negotiate(&provider, &client, group);

    let visible = "a9649521-2286-4695-a40d-76aea555d4fb";
    let private = "732ce9f5-84e3-4c6d-a544-52593aa80ed4";
    let photo = tmp.path().join("synthetic-photo.jpg");
    let bytes = random(25 * 1024, 59);
    scoped::put(&photo, &bytes);
    let media = json!({"5259587dde4069a7b0d6376aa803aac020601fde573e6134424d87b1a0b1be5d":photo});
    let select = |engine: &cache_sync::SyncEngine, choices| {
        call(engine, "group_notebook_select", json!({"group":group_id,"enabled":true,"choices":choices}));
    };
    let scope = |engine: &cache_sync::SyncEngine| call(engine, "group_notebook_status", json!({}))["circles"][0].clone();
    let publish = |uuid: &str, secret: bool| {
        let mut params = scope(&provider);
        params["uuid"] = json!(uuid);
        params["private"] = json!(secret);
        params["body"] = json!(format!("signed content for {uuid}"));
        params["media"] = media.clone();
        call(&provider, "group_notebook_publish", params);
    };
    select(&provider, json!({(private):true}));
    select(&client, json!({}));
    let peer = scoped::key(&provider);
    let mut change = json!({
        "author": peer.to_string(), "origin": visible, "restricted": false, "at": 100,
        "data": {"title": "Signed entry"}, "fields": [],
    });
    let mut sign = scope(&provider);
    sign["uuid"] = json!(visible);
    sign["private"] = json!(false);
    sign["entries"] = json!({"note": change});
    let proof = call(&provider, "group_notebook_sign_entries", sign);
    change["signed_roster"] = proof["signed_roster"].clone();
    change["signature"] = proof["signatures"]["note"].clone();
    let mut verify = scope(&client);
    verify["entries"] = json!({"note": change});
    assert_eq!(call(&client, "group_notebook_verify_entries", verify.clone())["verified"], json!(["note"]));
    verify["entries"]["note"]["at"] = json!(101);
    assert_eq!(call(&client, "group_notebook_verify_entries", verify)["verified"], json!([]));
    publish(visible, false);
    publish(private, true);
    let mut completed = scope(&provider);
    completed["keep"] = json!([visible, format!("{private}/private")]);
    completed["complete"] = json!(true);
    call(&provider, "group_notebook_restrict", completed);
    let request = scoped::scope(&provider, group, Kind::Notebooks);
    let denied = scoped::raw(&outsider, peer, SUMMARY, scoped::raw_scope(request));
    assert_eq!(denied["ok"], false);
    let inbox = || client.call("group_notebook_inbox", &scope(&client)).unwrap_or_else(|_| json!({"packages":[]}));
    wait("the whole notebook and its media", 90, || {
        inbox()["packages"].as_array().is_some_and(|packages| packages.iter().any(|p| p["uuid"] == visible))
    });
    let arrived = inbox();
    assert_eq!(arrived["packages"].as_array().unwrap().len(), 1);
    let record = &arrived["packages"][0];
    assert_eq!(record["author"], peer.to_string());
    assert_eq!(record["body"], format!("signed content for {visible}"));
    let public_photo = record["media"].as_object().unwrap().values().next().and_then(Value::as_str).unwrap();
    assert_eq!(std::fs::read(public_photo).unwrap(), bytes);
    let mut check = scope(&client);
    check["id"] = record["id"].clone();
    check["revision"] = record["revision"].clone();
    check["hash"] = record["hash"].clone();
    assert_eq!(call(&client, "group_notebook_check", check.clone())["allowed"], true);
    let mut relayed_delete = check.clone();
    relayed_delete["entry_author"] = json!(peer.to_string());
    let attributed = call(&client, "group_notebook_check", relayed_delete);
    assert_eq!(attributed["allowed"], true);
    assert!(attributed["member_name"].as_str().is_some_and(|name| !name.is_empty()));

    select(&client, json!({(visible):false,(private):true}));
    assert_eq!(call(&client, "group_notebook_check", check)["allowed"], false);
    wait("only the explicitly selected private notebook", 90, || {
        inbox()["packages"].as_array().is_some_and(|packages| packages.len() == 1 && packages[0]["uuid"] == private)
    });
    let selected = inbox();
    let file = selected["packages"][0]["media"].as_object().unwrap().values().next().and_then(Value::as_str).unwrap();
    assert_eq!(std::fs::read(file).unwrap(), bytes);
    use std::os::unix::fs::MetadataExt;
    assert_eq!(std::fs::metadata(public_photo).unwrap().ino(), std::fs::metadata(file).unwrap().ino());
    let member = scoped::key(&client);
    call(&provider, "test_group_remove_now", json!({"group":group_id,"dev":member}));
    wait("the removed member loses its notebook circle", 60, || {
        call(&client, "group_notebook_status", json!({}))["circles"].as_array().unwrap().is_empty()
    });
    for engine in [provider, client, outsider] {
        engine.close();
    }
}

#[test]
fn notebook_relay_proves_membership_before_the_receivers_join_anchor() {
    use cache_groups::Saved;
    use cache_store::keys::SecretKey;

    let _fixture = RETICULUM_FIXTURES.lock().unwrap_or_else(|p| p.into_inner());
    let tmp = tempfile::tempdir().unwrap();
    let relay_dir = tmp.path().join("relay");
    let author_dir = tmp.path().join("author");
    let receiver_dir = tmp.path().join("receiver");
    let addr = format!("127.0.0.1:{}", free_port());
    let relay = scoped::configured_engine(&relay_dir, "Relay", json!({
        "rns_interfaces":{"tcp_listen":addr,"ingress_control":false},
    }));
    let author = scoped::configured_engine(&author_dir, "Author", json!({
        "rns_interfaces":{"tcp_connect":addr,"ingress_control":false},
    }));
    let group = scoped::group(&relay, "Notebook history");
    let group_id = data_encoding::HEXLOWER.encode(&group);
    scoped::join(&relay, &author, group, false);
    let author_key = SecretKey::from_bytes(&std::fs::read(author_dir.join("identity.key")).unwrap().try_into().unwrap());
    assert_eq!(author_key.public(), scoped::key(&author));
    let roster = || Saved::load(&relay_dir.join("groups.json")).unwrap().get(&group).unwrap().chain.head().clone();
    let before = roster();
    call(&relay, "test_group_remove_now", json!({"group":group_id,"dev":author_key.public()}));
    let after = roster();
    assert!(after.member(&author_key.public()).is_none());

    let receiver = scoped::configured_engine(&receiver_dir, "Receiver", json!({
        "rns_interfaces":{"tcp_connect":addr,"ingress_control":false},
    }));
    scoped::join(&relay, &receiver, group, false);
    scoped::negotiate(&relay, &receiver, group);
    let receiver_state = Saved::load(&receiver_dir.join("groups.json")).unwrap();
    assert!(receiver_state.get(&group).unwrap().chain.by_hash(&before.hash()).is_none());

    let uuid = "a9649521-2286-4695-a40d-76aea555d4fb";
    let sign = |id: &str, key: &SecretKey, head: &cache_groups::Roster, deleted: bool| {
        let mut row = json!({
            "origin": uuid, "author": key.public().to_string(), "at": 100, "deleted": deleted,
            "restricted": false, "signed_roster": data_encoding::HEXLOWER.encode(&head.hash()),
        });
        row.sort_all_objects();
        let mut hash = blake3::Hasher::new();
        hash.update(b"Cache notebook entry v2\0");
        hash.update(&group);
        hash.update(id.as_bytes());
        hash.update(b"\0");
        hash.update(&serde_json::to_vec(&row).unwrap());
        row["signature"] = json!(data_encoding::HEXLOWER.encode(&key.sign(hash.finalize().as_bytes()).to_bytes()));
        row
    };
    let rows = json!({
        "valid-edit": sign("valid-edit", &author_key, &before, false),
        "valid-delete": sign("valid-delete", &author_key, &before, true),
        "after-removal": sign("after-removal", &author_key, &after, true),
        "never-member": sign("never-member", &SecretKey::generate(), &after, false),
    });
    let scope = |engine: &cache_sync::SyncEngine| call(engine, "group_notebook_status", json!({}))["circles"][0].clone();
    for device in [&relay, &receiver] {
        call(device, "group_notebook_select", json!({"group":group_id,"enabled":true,"choices":{}}));
    }
    let mut publish = scope(&relay);
    publish["uuid"] = json!(uuid);
    publish["body"] = json!(json!({"version":2, "entries":rows}).to_string());
    publish["media"] = json!({});
    call(&relay, "group_notebook_publish", publish);
    let mut keep = scope(&relay);
    keep["keep"] = json!([uuid]);
    keep["complete"] = json!(true);
    call(&relay, "group_notebook_restrict", keep);

    let inbox = || receiver.call("group_notebook_inbox", &scope(&receiver)).unwrap_or_else(|_| json!({"packages":[]}));
    wait("the current member forwards the past author's changes", 90, || {
        inbox()["packages"].as_array().is_some_and(|p| p.iter().any(|row| row["uuid"] == uuid))
    });
    let received = inbox();
    let package = &received["packages"][0];
    assert_eq!(package["author"], scoped::key(&relay).to_string());
    let body: serde_json::Value = serde_json::from_str(package["body"].as_str().unwrap()).unwrap();
    let mut verify = scope(&receiver);
    verify["entries"] = body["entries"].clone();
    if let Some(history) = package.get("history") {
        verify["history"] = history.clone();
    }
    let checked = call(&receiver, "group_notebook_verify_entries", verify);
    let verified: std::collections::BTreeSet<_> = checked["verified"].as_array().unwrap()
        .iter().map(|id| id.as_str().unwrap()).collect();
    assert_eq!(verified, std::collections::BTreeSet::from(["valid-delete", "valid-edit"]));
}

#[test]
fn scoped_windows_recheck_after_waits_and_reject_stale_resume_after_restart() {
    use cache_sync::{circles::{Folder, Kind}, group_serving::{Query, Reply}};

    let _fixture = RETICULUM_FIXTURES.lock().unwrap_or_else(|p| p.into_inner());
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("provider");
    let root = tmp.path().join("models");
    let blob = random(4096, 51);
    scoped::put(&root.join("model.gguf"), &blob);
    let port = free_port();
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("no-group-auto"), b"").unwrap();
    let open_provider = || scoped::configured_engine(&dir, "Provider", json!({
        "rns_interfaces":{"tcp_listen":format!("127.0.0.1:{port}"),"ingress_control":false},
        "interval_secs":3600, "group_inventory_roots":{"models":root},
    }));
    let provider = open_provider();
    let client = scoped::engine(&tmp.path().join("client"), "Client", port, false, true);
    std::fs::write(dir.join("serve-speed"), "fast").unwrap();
    scoped::link(&provider, &client);
    let group = scoped::group(&provider, "Group");
    scoped::join(&provider, &client, group, true);
    let peer = scoped::key(&provider);
    let request = scoped::scope(&provider, group, Kind::Models);
    scoped::enable(&provider, request);
    scoped::enable(&client, request);
    scoped::negotiate(&provider, &client, group);
    provider.register_circle_root(Folder::Models, &root).unwrap();
    call(&provider, "test_round", json!({}));
    let current = || {
        let request = scoped::scope(&provider, group, Kind::Models);
        let (view, rows) = scoped::list(&client, peer, request, None, false).unwrap();
        (request, Query::Window { view, file: scoped::window(&rows[0]) })
    };
    let hold = dir.join("hold-group-window");
    let waiting = dir.join("group-window-waiting");
    let during_wait = |action: &dyn Fn()| {
        let (request, window) = current();
        let Query::Window { view, file } = window else { panic!("expected a window request") };
        std::fs::write(&hold, b"hold").unwrap();
        std::thread::scope(|threads| {
            let in_flight = threads.spawn(|| scoped::raw_window(&client, peer, request, view, &file));
            wait("the provider encoded the window and paused before releasing it", 20, || waiting.exists());
            action();
            std::fs::remove_file(&hold).unwrap();
            assert_eq!(in_flight.join().unwrap(), json!({"ok":false,"error":"group sync refused"}));
        });
        std::fs::remove_file(&waiting).unwrap();
    };
    let selection = provider.circles().selection(request.circle);
    let mut withdrawn = selection.clone();
    withdrawn.items.insert(provider.circles().items(Kind::Models).into_keys().next().unwrap(), false);
    during_wait(&|| provider.circles().set_selection(request.circle, withdrawn.clone()).unwrap());
    provider.circles().set_selection(request.circle, selection.clone()).unwrap();
    let group_hex = data_encoding::HEXLOWER.encode(&group);
    during_wait(&|| {
        call(&provider, "test_group_rename_now", json!({"group":group_hex,"name":"Renamed during wait"}));
    });
    scoped::negotiate(&provider, &client, group);
    let (resume_scope, old_window) = current();
    assert!(matches!(scoped::ask(&client, peer, resume_scope, old_window.clone()).unwrap(), Reply::Window(_)));
    provider.circles().set_selection(request.circle, withdrawn).unwrap();
    provider.circles().set_selection(request.circle, selection).unwrap();
    provider.close();

    let provider = open_provider();
    scoped::negotiate(&provider, &client, group);
    let recovered = scoped::summary(&client, peer, resume_scope);
    assert!(matches!(&old_window, Query::Window { view, .. } if view.fp != recovered.fp));
    assert_eq!(scoped::ask(&client, peer, resume_scope, old_window).unwrap_err().to_string(), "group sync view changed");
    let (view, list) = scoped::list(&client, peer, resume_scope, None, false).unwrap();
    let request = Query::Window { view, file: scoped::window(&list[0]) };
    assert!(matches!(scoped::ask(&client, peer, resume_scope, request).unwrap(), Reply::Window(_)));
    client.close();
    provider.close();
}
