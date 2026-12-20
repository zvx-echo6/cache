//! The always-on indexes folder: sealed snapshots under `<kind>/<source id>/snap/<build>/`, the build folder `.build/` and SQLite's
//! working files never travel, a device fetches only the sources it holds (`only`, replaced by `set_only`), a snapshot's
//! manifest comes after the rest of it (`last`), and deleting a snapshot stays on the device that did it (`local_deletes`).

#![cfg(any(target_os = "linux", target_os = "android"))]

mod common;
#[path = "support/group_serving.rs"]
mod scoped;
use cache_sync::{Config, SyncEngine};
use serde_json::{json, Value};
use std::{path::Path, time::Duration};

fn engine(dir: &Path, name: &str, only: Option<Value>) -> SyncEngine {
    let mut cfg = json!({
        "dir": dir, "name": name, "reticulum": true, "rns_interfaces": { "tcp_connect": common::hub() },
        "interval_secs": 5, "reserve_bytes": 0,
        "exclude": {"indexes": ["**/.build", "**/*-shm", "**/*-journal", "**/*-wal"]},
        "local_deletes": {"indexes": ["*/*/snap"]},
        "last": {"indexes": ["*/*/snap/*/manifest.json"]},
    });
    if let Some(o) = only {
        cfg["only"] = json!({"indexes": o});
    }
    SyncEngine::open(serde_json::from_value::<Config>(cfg).unwrap()).unwrap()
}

fn call(e: &SyncEngine, m: &str, a: Value) -> Value {
    e.call(m, &a).unwrap_or_else(|err| panic!("{m}: {err:#}"))
}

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
    let log = |e: &SyncEngine| call(e, "status", json!({}))["log"].to_string();
    panic!("timed out waiting for {what}\nA: {}\nB: {}", log(a), log(b));
}

fn rounds(a: &SyncEngine, b: &SyncEngine) {
    std::thread::sleep(Duration::from_secs(6));
    for _ in 0..3 {
        call(a, "sync_now", json!({}));
        call(b, "sync_now", json!({}));
        std::thread::sleep(Duration::from_secs(1));
    }
}

fn write(p: &Path, text: &str) {
    std::fs::create_dir_all(p.parent().unwrap()).unwrap();
    std::fs::write(p, text).unwrap();
}

/// A sealed snapshot: two segment files, then its manifest.
fn snapshot(root: &Path, source: &str, build: &str) {
    let d = root.join(source).join("snap").join(build);
    write(&d.join("seg-1"), &format!("{source} {build} one"));
    write(&d.join("seg-2"), &format!("{source} {build} two"));
    write(&d.join("manifest.json"), &format!("{{\"build\":\"{build}\"}}"));
}

#[test]
fn group_rejected_managed_index_leaves_other_items_serving_and_new_seal_recovers() {
    use cache_sync::{circles::{Folder, Kind}, group_serving::Query};
    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let a = scoped::auto_engine(&tmp.path().join("author"), "Author", &hub);
    let b = scoped::auto_engine(&tmp.path().join("relay"), "Relay", &hub);
    let root = tmp.path().join("libraries");
    let indexes = tmp.path().join("indexes");
    let relay_indexes = tmp.path().join("relay-indexes");
    std::fs::create_dir_all(&relay_indexes).unwrap();
    scoped::put(&root.join("guide/cache-library.json"), br#"{"library_id":"guide","version":2}"#);
    scoped::put(&root.join("guide/book.pdf"), b"trail guide");
    scoped::put(&root.join("atlas/book.pdf"), b"separate atlas");
    let rejected = scoped::seal_index(&indexes, "library", "guide@2", "bad", b"bad index");
    let good = scoped::seal_index(&indexes, "library", "guide@2", "good", b"good index");
    let plan = |build: &str| json!({"path":indexes,"rejected":[],"sources":[
        {"folder":"libraries","unit":"guide","kind":"library","source_id":"guide@2","build_id":build}
    ]});
    a.register_circle_root(Folder::Libraries, &root).unwrap();
    call(&a, "group_set_package_indexes", plan("bad"));
    let source_group = scoped::group(&a, "Source");
    scoped::join(&a, &b, source_group, false);
    let source = scoped::scope(&a, source_group, Kind::Library);
    scoped::enable(&a, source);
    scoped::enable(&b, source);
    scoped::negotiate(&a, &b, source_group);
    common::wait("both libraries are installed by the relay", 90, || {
        scoped::installed(&b, Kind::Library, Folder::Indexes, &format!("{rejected}/manifest.json")).len() == 1
            && scoped::installed(&b, Kind::Library, Folder::Libraries, "atlas/book.pdf").len() == 1
    });
    let guide = scoped::installed(&b, Kind::Library, Folder::Libraries, "guide/book.pdf").remove(0).0;
    let atlas = scoped::installed(&b, Kind::Library, Folder::Libraries, "atlas/book.pdf").remove(0).0;
    let relay_group = scoped::group(&b, "Relay group");
    scoped::join(&b, &a, relay_group, false);
    let relay = scoped::scope(&b, relay_group, Kind::Library);
    scoped::enable(&a, relay);
    let mut selection = b.circles().selection(relay.circle);
    selection.enabled = true;
    selection.items.insert(guide.clone(), true);
    selection.items.insert(atlas, true);
    b.circles().set_selection(relay.circle, selection).unwrap();
    scoped::negotiate(&b, &a, relay_group);
    let b_key = scoped::key(&b);
    let (_, rows) = scoped::list(&a, b_key, relay, None, false).unwrap();
    assert!(rows.iter().any(|row| row.file.as_ref().is_some_and(|f| f.relative_path.starts_with(&rejected))));

    let position = call(&b, "group_snapshot", json!({}));
    call(&b, "group_set_package_indexes", json!({"path":relay_indexes,"sources":[],"rejected":[rejected]}));
    let (view, rows) = scoped::list(&a, b_key, relay, None, false).expect("a rejected seal must not refuse the group list");
    let row = rows.iter().find(|row| row.file.as_ref().is_some_and(|f| f.relative_path == "atlas/book.pdf")).unwrap();
    assert!(scoped::ask(&a, b_key, relay, Query::Window { view, file: scoped::window(row) }).is_ok());
    assert!(rows.iter().all(|row| row.file.as_ref().is_none_or(|f| !f.relative_path.starts_with("guide/"))));
    let snapshot = call(&b, "group_snapshot", json!({}));
    let installed = snapshot["inventory"].as_array().unwrap().iter().find(|row| row["id"] == json!(guide))
        .expect("a local rejection must leave the installed library visible");
    let files = installed["files"].as_array().unwrap();
    let book = files.iter().find(|file| file["relative_path"] == "guide/book.pdf").unwrap();
    assert_eq!(std::fs::read(book["path"].as_str().unwrap()).unwrap(), b"trail guide");
    assert!(files.iter().all(|file| file["folder"] != "indexes"));
    let journal = call(&b, "group_changes_since", json!({"epoch":position["epoch"],"cursor":position["cursor"]}));
    let change = journal["changes"].as_array().unwrap().iter().find(|row| row["id"] == json!(guide)).unwrap();
    assert_eq!(change["type"], "update", "{change}");
    assert_eq!(change["files"], installed["files"]);
    assert!(change["previous_files"].as_array().unwrap().iter().any(|file| file["folder"] == "indexes"));
    let status = |engine: &SyncEngine| {
        let snapshot = call(engine, "group_snapshot", json!({}));
        let group = data_encoding::HEXLOWER.encode(&relay_group);
        let selection = &snapshot["groups"].as_array().unwrap().iter().find(|row| row["group"] == group).unwrap()["kinds"]
            .as_array().unwrap().iter().find(|row| row["kind"] == "library").unwrap()["selection"];
        selection.as_array().unwrap().iter().find(|row| row["id"] == json!(guide)).unwrap().clone()
    };
    assert_eq!(status(&b)["status"], "unavailable");
    assert_eq!(status(&b)["reason"], "index_rejected");

    call(&b, "group_set_package_indexes", json!({"path":relay_indexes,"sources":[],"rejected":[]}));
    assert_eq!(status(&b)["status"], "up_to_date", "a now-allowed valid install can serve again");
    call(&b, "group_set_package_indexes", json!({"path":relay_indexes,"sources":[],"rejected":[rejected]}));
    call(&a, "group_set_package_indexes", plan("good"));
    common::wait("the relay installs the good seal", 90, || {
        scoped::installed(&b, Kind::Library, Folder::Indexes, &format!("{good}/manifest.json")).len() == 1
    });
    let (_, rows) = scoped::list(&a, b_key, relay, None, false).unwrap();
    assert!(rows.iter().any(|row| row.file.as_ref().is_some_and(|f| f.relative_path.starts_with(&good))));
    assert_eq!(status(&b)["status"], "up_to_date");
    a.close();
    b.close();
}

#[test]
fn group_live_rejection_cannot_advance_a_peer_past_the_returning_package() {
    use cache_sync::{circles::{Folder, Kind}, group_serving::{PageOptions, Query, Reply}};
    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let engine = |name: &str| {
        let dir = tmp.path().join(name);
        scoped::put(&dir.join("no-group-auto"), b"");
        scoped::configured_engine(&dir, name, json!({
            "interval_secs":3600, "rns_interfaces":{"tcp_connect":hub,"ingress_control":false}
        }))
    };
    let a = engine("Author");
    let b = engine("Peer");
    let root = tmp.path().join("libraries");
    let indexes = tmp.path().join("indexes");
    std::fs::create_dir_all(&indexes).unwrap();
    scoped::put(&root.join("atlas/book.pdf"), b"old atlas");
    a.register_circle_root(Folder::Libraries, &root).unwrap();
    call(&a, "group_set_package_indexes", json!({"path":indexes,"sources":[
        {"folder":"libraries","unit":"guide","kind":"library","source_id":"guide@2","build_id":"b1"}
    ],"rejected":[]}));
    let group = scoped::group(&a, "Libraries");
    scoped::join(&a, &b, group, false);
    let request = scoped::scope(&a, group, Kind::Library);
    scoped::enable(&a, request);
    scoped::enable(&b, request);
    scoped::negotiate(&a, &b, group);
    a.rescan_circle_items().unwrap();
    let peer = scoped::key(&a);
    let (before, _) = scoped::list(&b, peer, request, None, false).unwrap();

    scoped::put(&root.join("atlas/new.pdf"), b"new atlas material");
    scoped::put(&root.join("guide/cache-library.json"), br#"{"library_id":"guide","version":2}"#);
    scoped::put(&root.join("guide/book.pdf"), b"guide material");
    let seal = scoped::seal_index(&indexes, "library", "guide@2", "b1", b"sealed index");
    a.rescan_circle_items().unwrap();
    let added = scoped::summary(&b, peer, request);
    assert!(added.revision > before.revision);
    // Change the disk policy between the peer's summary and its next page.
    cache_snapshot::record_rejected(&indexes.join("library/guide@2"), "library", "guide@2", &["b1".into()], "test rejection");
    let changes = |view, cursor| scoped::ask(&b, peer, request, Query::Changes {
        view, page: PageOptions { cursor, ..Default::default() },
    });
    let (hidden, rows) = match changes(added, before.cursor()) {
        Ok(Reply::Changes(view, page)) => (view, page.records),
        Err(error) if error.to_string() == "group sync view changed" => scoped::list(&b, peer, request, None, false).unwrap(),
        reply => panic!("unexpected response to the rejected view: {reply:?}"),
    };
    let has = |rows: &[cache_sync::group_serving::Record], path: &str| rows.iter().any(|row| {
        row.file.as_ref().is_some_and(|file| file.relative_path == path)
    });
    assert!(has(&rows, "atlas/new.pdf"));
    assert!(!has(&rows, "guide/book.pdf"));
    std::fs::remove_file(indexes.join(cache_snapshot::LOCAL_DIR).join(cache_snapshot::REJECTED_FILE)).unwrap();
    let next = scoped::summary(&b, peer, request);
    let rows = if next.epoch == hidden.epoch {
        let Reply::Changes(_, page) = changes(next, hidden.cursor()).unwrap() else { panic!("expected changes") };
        page.records
    } else {
        scoped::list(&b, peer, request, None, false).unwrap().1
    };
    assert!(has(&rows, "guide/book.pdf") && has(&rows, &format!("{seal}/manifest.json")),
        "the peer missed a package omitted from the previous view");
    a.close();
    b.close();
}

#[test]
fn group_snapshot_order_uses_instants_and_library_generation() {
    use cache_sync::circles::Folder;
    let tmp = tempfile::tempdir().unwrap();
    let engine = scoped::configured_engine(&tmp.path().join("engine"), "Seals", json!({"reticulum":false}));
    let root = tmp.path().join("libraries");
    let cases = [
        ("fractions", "2026-12-18T00:00:00Z", "2026-12-18T00:00:00.5Z", 0),
        ("offsets", "2026-12-18T00:00:00Z", "2026-12-17T18:30:00-07:00", 0),
        ("generations", "2026-12-18T02:00:00Z", "2026-12-18T00:00:00Z", 1),
    ];
    let chosen: Vec<_> = cases.into_iter().map(|(id, older, preferred, generation)| {
        let library = root.join(id);
        let snapshot_root = library.join("published-keywords");
        scoped::put(&library.join("cache-library.json"), json!({"library_id":id,"version":1}).to_string().as_bytes());
        scoped::put(&library.join("book.pdf"), b"library contents");
        let source = format!("{id}@1");
        scoped::seal_index_at(&snapshot_root, "library", &source, "b1", older, b"first seal");
        let chosen = scoped::seal_index_at(&snapshot_root, "library", &source, "b2", preferred, b"preferred seal");
        let manifest = snapshot_root.join(&chosen).join("manifest.json");
        let mut value: Value = serde_json::from_slice(&std::fs::read(&manifest).unwrap()).unwrap();
        value["generation"] = json!(generation);
        scoped::put(&manifest, &serde_json::to_vec(&value).unwrap());
        format!("{id}/published-keywords/{chosen}/manifest.json")
    }).collect();
    engine.register_circle_root(Folder::Libraries, &root).unwrap();
    engine.rescan_circle_items().unwrap();
    let snapshot = call(&engine, "group_snapshot", json!({}));
    let selected: Vec<_> = snapshot["inventory"].as_array().unwrap().iter()
        .flat_map(|item| item["files"].as_array().unwrap())
        .filter_map(|file| file["relative_path"].as_str().filter(|path| path.ends_with("/manifest.json")))
        .collect();
    let matches: Vec<_> = chosen.iter().map(|path| selected.contains(&path.as_str())).collect();
    assert_eq!(matches, [true, true, true], "fractional seconds, timezone offset, and library generation respectively: {selected:?}");
    assert_eq!(selected.len(), 3);
    engine.close();
}

#[test]
fn group_unpinned_caption_reprojects_when_a_newer_snapshot_seals() {
    use cache_sync::circles::{Folder, Kind};
    let tmp = tempfile::tempdir().unwrap();
    let engine = scoped::configured_engine(&tmp.path().join("engine"), "Captions", json!({"reticulum":false}));
    let videos = tmp.path().join("videos");
    let indexes = tmp.path().join("indexes");
    let unit = "downloads/video.example/u1";
    scoped::put(&videos.join(unit).join("manifest.json"), br#"{"instance":"video.example","uuid":"u1","file":"video.mp4","captions":[{"file":"captions-en.vtt"}]}"#);
    scoped::put(&videos.join(unit).join("video.mp4"), b"video");
    scoped::put(&videos.join(unit).join("captions-en.vtt"), b"captions");
    let first = scoped::seal_index(&indexes, "captions", "video.example/u1", "a-first", b"old captions index");
    engine.register_circle_root(Folder::Videos, &videos).unwrap();
    engine.rescan_circle_items().unwrap();
    let plan = json!({"path":indexes,"sources":[
        {"folder":"videos","unit":unit,"kind":"captions","source_id":"video.example/u1","build_id":null}
    ],"rejected":[]});
    call(&engine, "group_set_package_indexes", plan.clone());
    assert_eq!(scoped::installed(&engine, Kind::Videos, Folder::Indexes, &format!("{first}/segment")).len(), 1);
    let latest = scoped::seal_index_at(&indexes, "captions", "video.example/u1", "z-latest", "2026-12-18T02:00:00Z", b"new captions index");
    common::wait("the newer caption seal is projected without scanning another root", 15, || {
        scoped::installed(&engine, Kind::Videos, Folder::Indexes, &format!("{latest}/segment")).len() == 1
    });
    assert!(scoped::installed(&engine, Kind::Videos, Folder::Indexes, &format!("{first}/segment")).is_empty());
    engine.close();
}

#[test]
fn group_packages_bind_sealed_indexes_to_visible_sources_and_commit_together() {
    use cache_sync::{circles::{Folder, Kind}, group_serving::Query};
    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let a = scoped::auto_engine(&tmp.path().join("sender"), "Index sender", &hub);
    let b_dir = tmp.path().join("receiver");
    let b = scoped::auto_engine(&b_dir, "Index receiver", &hub);
    let root = tmp.path().join("zims");
    let libraries = tmp.path().join("libraries");
    let indexes = tmp.path().join("indexes");
    let b_indexes = tmp.path().join("receiver-indexes");
    std::fs::create_dir_all(&b_indexes).unwrap();
    let group = scoped::group(&a, "Packages");
    scoped::join(&a, &b, group, false);
    let library = scoped::scope(&a, group, Kind::Library);
    let uuid = "01010101-0101-0101-0101-010101010101";
    let mut zim = vec![1; 24 * 1024];
    zim[..4].copy_from_slice(b"ZIM\x04");
    scoped::put(&root.join("atlas.zim"), &zim);
    scoped::put(&root.join("atlas.zim.icon.png"), b"icon");
    scoped::put(&root.join("atlas.zim.illustration.png"), b"local illustration");
    scoped::put(&libraries.join("guide/cache-library.json"), br#"{"library_id":"guide","version":2}"#);
    scoped::put(&libraries.join("guide/shard/data"), b"library payload");
    scoped::put(&libraries.join("guide/icon.png"), b"library icon");
    let include = scoped::seal_index(&indexes, "zim", uuid, "b1", &common::random(29 * 1024, 71));
    let alternate = scoped::seal_index(&indexes, "zim", uuid, "older", b"another build");
    let rejected = scoped::seal_index(&indexes, "zim-pdf", uuid, "bad", b"rejected");
    let corrupt = scoped::seal_index(&indexes, "zim-captions", uuid, "bad", b"before corruption");
    scoped::put(&indexes.join(&corrupt).join("segment"), b"after corruption");
    let unrelated = scoped::seal_index(&indexes, "zim", "different", "b1", b"unrelated");
    let lib_index = scoped::seal_index(&indexes, "library", "guide@2", "b2", b"library index");
    scoped::put(&indexes.join(format!("{include}/work.sqlite-wal")), b"working file");
    scoped::put(&indexes.join(format!("zim/{uuid}/.build/segment")), b"local build");
    let plan = |build: &str| json!({
        "path": indexes,
        "sources": [
            {"folder":"library","unit":"atlas.zim","kind":"zim","source_id":uuid,"build_id":build},
            {"folder":"library","unit":"atlas.zim","kind":"zim-pdf","source_id":uuid,"build_id":"bad"},
            {"folder":"library","unit":"atlas.zim","kind":"zim-captions","source_id":uuid,"build_id":"bad"},
            {"folder":"library","unit":"atlas.zim","kind":"zim","source_id":"different","build_id":"b1"},
            {"folder":"libraries","unit":"guide","kind":"library","source_id":"guide@2","build_id":"b2"}
        ],
        "rejected":[rejected],
    });
    a.register_circle_root(Folder::Library, &root).unwrap();
    a.register_circle_root(Folder::Libraries, &libraries).unwrap();
    call(&a, "group_set_package_indexes", plan("b1"));
    scoped::enable(&a, library);
    // There is room for the ZIM itself, but not its index and staged files.
    scoped::put(&b_dir.join("group-test-free-bytes"), (2u64 * 1024 * 1024 * 1024 + 25 * 1024).to_string().as_bytes());
    scoped::enable(&b, library);
    scoped::negotiate(&a, &b, group);
    a.rescan_circle_items().unwrap();
    let (view, rows) = scoped::list(&b, scoped::key(&a), library, Some(300), true).unwrap();
    let filenames: Vec<_> = rows.iter().filter_map(|row| row.file.as_ref().map(|file| file.relative_path.as_str())).collect();
    let segment = format!("{include}/segment");
    let manifest = format!("{include}/manifest.json");
    assert!(filenames.contains(&"atlas.zim.icon.png") && filenames.contains(&"guide/icon.png"), "{filenames:?}");
    assert!(filenames.contains(&format!("{lib_index}/manifest.json").as_str()));
    assert!(filenames.iter().all(|file| ![&alternate, &rejected, &corrupt, &unrelated].iter().any(|prefix| file.starts_with(prefix.as_str()))));
    assert!(filenames.iter().all(|file| !file.ends_with("-wal") && !file.contains(".build") && !file.ends_with(".illustration.png")));
    let manifest_record = rows.iter().find(|row| row.file.as_ref().is_some_and(|file| file.relative_path == manifest)).unwrap();
    assert!(manifest_record.inline.is_none());
    let names_of_zim: Vec<_> = rows.iter().filter(|row| row.publication == manifest_record.publication)
        .map(|row| row.file.as_ref().unwrap().relative_path.as_str()).collect();
    assert_eq!(names_of_zim.last(), Some(&manifest.as_str()));
    assert!(names_of_zim.contains(&segment.as_str()));
    let want = scoped::window(rows.iter().find(|row| row.file.as_ref().is_some_and(|file| file.relative_path == segment)).unwrap());
    // The requested blob becomes cached on the provider. Losing the parent
    // selection must still block it when queried with the new view.
    assert!(scoped::ask(&b, scoped::key(&a), library, Query::Window { view, file: want.clone() }).is_ok());
    common::wait("the complete group package is waiting for space", 90, || {
        call(&b, "group_item_status", json!({}))["items"].as_object().unwrap().values().any(|state| state == "Waiting for space")
    });
    assert!(scoped::installed(&b, Kind::Library, Folder::Library, "atlas.zim").is_empty());
    assert!(scoped::installed(&b, Kind::Library, Folder::Indexes, &segment).is_empty());
    let position = call(&b, "group_snapshot", json!({}));
    std::fs::remove_file(b_dir.join("group-test-free-bytes")).unwrap();
    common::wait("the ZIM and its verified index install as a package", 90, || {
        scoped::installed(&b, Kind::Library, Folder::Indexes, &manifest).len() == 1
    });
    let (id, _) = scoped::installed(&b, Kind::Library, Folder::Library, "atlas.zim").remove(0);
    let snapshot = call(&b, "group_snapshot", json!({}));
    let row = snapshot["inventory"].as_array().unwrap().iter().find(|row| row["id"] == json!(id)).unwrap();
    assert!(row["files"].as_array().unwrap().iter().any(|part| part["relative_path"] == manifest && part["dependency"] == true));
    let changes = call(&b, "group_changes_since", json!({"epoch":position["epoch"],"cursor":position["cursor"]}));
    assert!(changes["changes"].as_array().unwrap().iter().any(|change| {
        change["id"] == json!(id) && change["type"] == "install" && change["files"].as_array().unwrap()
            .iter().any(|part| part["relative_path"] == "atlas.zim")
            && change["files"].as_array().unwrap().iter().any(|part| part["relative_path"] == manifest)
    }), "{changes}");
    // The group install stays outside the linked index share even after a scan.
    call(&b, "share_add", json!({"id":"indexes","name":"Linked indexes","path":b_indexes}));
    call(&b, "sync_now", json!({}));
    assert!(std::fs::read_dir(b_indexes).unwrap().next().is_none());

    let publisher_id = scoped::installed(&a, Kind::Library, Folder::Library, "atlas.zim").remove(0).0;
    let mut selection = a.circles().selection(library.circle);
    selection.items.insert(publisher_id.clone(), false);
    a.circles().set_selection(library.circle, selection.clone()).unwrap();
    let (new_view, filtered) = scoped::list(&b, scoped::key(&a), library, None, false).unwrap();
    assert!(filtered.iter().all(|row| row.publication != manifest_record.publication));
    assert!(scoped::ask(&b, scoped::key(&a), library, Query::Window { view: new_view, file: want }).is_err());

    selection.items.insert(publisher_id.clone(), true);
    a.circles().set_selection(library.circle, selection).unwrap();
    call(&a, "group_set_package_indexes", plan("older"));
    let new_manifest = format!("{alternate}/manifest.json");
    common::wait("the index rebuild replaces the old complete package", 90, || {
        scoped::installed(&b, Kind::Library, Folder::Indexes, &new_manifest).len() == 1
    });
    assert!(scoped::installed(&b, Kind::Library, Folder::Indexes, &manifest).is_empty());
    assert_eq!(scoped::installed(&b, Kind::Library, Folder::Library, "atlas.zim")[0].0, id);
    call(&a, "group_delete_item", json!({"id":publisher_id}));
    common::wait("the receiver holds the entire package", 90, || {
        call(&b, "group_recovery_list", json!({}))["items"].as_array().unwrap().len() == 1
    });
    assert!(scoped::installed(&b, Kind::Library, Folder::Library, "atlas.zim").is_empty());
    assert!(scoped::installed(&b, Kind::Library, Folder::Indexes, &new_manifest).is_empty());
    let recovery = call(&b, "group_recovery_list", json!({}));
    assert!(recovery["held_bytes"].as_u64().unwrap() > zim.len() as u64);
    b.circles().set_selection(library.circle, Default::default()).unwrap();
    assert_eq!(call(&b, "group_recovery_restore", json!({"id":recovery["items"][0]["key"]}))["ok"], true, "{recovery}");
    assert_eq!(scoped::installed(&b, Kind::Library, Folder::Library, "atlas.zim")[0].1, zim);
    assert_eq!(scoped::installed(&b, Kind::Library, Folder::Indexes, &new_manifest).len(), 1);
    b.close();

    // An attached author keeps a recovery copy of the cross-root index too,
    // while the copy already in the linked root remains available to it.
    let local_hold = call(&a, "group_recovery_list", json!({}));
    assert_eq!(local_hold["held_bytes"].as_u64().unwrap(), (zim.len() + b"icon".len()) as u64);
    assert!(indexes.join(&new_manifest).is_file());
    std::fs::remove_dir_all(indexes.join(&alternate)).unwrap();
    assert_eq!(call(&a, "group_recovery_restore", json!({"id":local_hold["items"][0]["key"],"reshare":true}))["ok"], true, "{local_hold}");
    assert!(indexes.join(&new_manifest).is_file());
    assert!(root.join("atlas.zim").is_file());
    a.close();
}

#[test]
fn indexes_travel_only_for_the_sources_a_device_holds() {
    let tmp = tempfile::tempdir().unwrap();
    let (da, db) = (tmp.path().join("a"), tmp.path().join("b"));
    let (ia, ib) = (tmp.path().join("idx-a"), tmp.path().join("idx-b"));
    // A holds two ZIMs and a library; each has a sealed snapshot, and one ZIM a build in progress and SQLite working files.
    snapshot(&ia, "zim/Z1", "b1");
    snapshot(&ia, "zim/Z2", "b1");
    snapshot(&ia, "library/L1", "b1");
    write(&ia.join("zim/Z1/.build/seg-9"), "half built");
    write(&ia.join("places-index/P1/snap/b1/places.sqlite-shm"), "working file");
    write(&ia.join("places-index/P1/snap/b1/places.sqlite-wal"), "working file");
    std::fs::create_dir_all(&ib).unwrap();

    // B has the same ZIM Z1 (its own copy, the ZIM itself is not synced) and nothing else: until it says so it fetches nothing.
    let a = engine(&da, "Desk", None);
    let b = engine(&db, "Phone", Some(json!([])));
    let code = call(&a, "link_code", json!({}))["code"].as_str().unwrap().to_string();
    call(&b, "link", json!({"code": code}));
    call(&a, "share_add", json!({"id": "indexes", "name": "Search indexes", "path": ia}));
    call(&b, "share_add", json!({"id": "indexes", "name": "Search indexes", "path": ib}));
    rounds(&a, &b);
    assert!(std::fs::read_dir(&ib).unwrap().next().is_none(), "nothing before B says what it holds");
    let pending = |e: &SyncEngine| call(e, "status", json!({}))["shares"][0]["pending_files"].clone();
    assert_eq!(pending(&b), 0, "what B does not fetch is not waiting either");

    // B holds Z1: only Z1's snapshot comes, manifest last.
    call(&b, "set_only", json!({"id": "indexes", "only": ["zim/Z1"]}));
    until("Z1's snapshot on B", 60, &a, &b, || ib.join("zim/Z1/snap/b1/manifest.json").exists());
    rounds(&a, &b);
    for f in ["seg-1", "seg-2", "manifest.json"] {
        assert!(ib.join("zim/Z1/snap/b1").join(f).exists(), "{f}");
    }
    let mtime = |f: &str| std::fs::metadata(ib.join("zim/Z1/snap/b1").join(f)).unwrap().modified().unwrap();
    assert!(mtime("manifest.json") >= mtime("seg-1") && mtime("manifest.json") >= mtime("seg-2"), "the manifest comes last");
    assert!(!ib.join("zim/Z2").exists() && !ib.join("library").exists(), "only the sources B holds");
    assert!(!ib.join("zim/Z1/.build").exists(), "a build in progress never travels");
    assert!(!ib.join("places-index").exists(), "nor SQLite's working files");
    assert_eq!(call(&b, "status", json!({}))["shares"][0]["only"], json!(["zim/Z1"]));
    assert_eq!(pending(&b), 0);

    // A replaces Z1's snapshot: the new one comes; A's delete of the old one stays on A, so B keeps its copy.
    snapshot(&ia, "zim/Z1", "b2");
    std::fs::remove_dir_all(ia.join("zim/Z1/snap/b1")).unwrap();
    until("Z1's new snapshot on B", 60, &a, &b, || ib.join("zim/Z1/snap/b2/manifest.json").exists());
    rounds(&a, &b);
    assert!(ib.join("zim/Z1/snap/b1/manifest.json").exists(), "a delete on A stays on A");

    // B drops b2 (its core moved on): A keeps it, and B does not fetch it back.
    std::fs::remove_dir_all(ib.join("zim/Z1/snap/b2")).unwrap();
    rounds(&a, &b);
    rounds(&a, &b);
    assert!(ia.join("zim/Z1/snap/b2/manifest.json").exists(), "a delete on B stays on B");
    assert!(!ib.join("zim/Z1/snap/b2").exists(), "B does not fetch back what it deleted");

    // B gets Z2 too; and when it lets Z1 go and takes it again, Z1's snapshot can come back.
    call(&b, "set_only", json!({"id": "indexes", "only": ["zim/Z2"]}));
    until("Z2's snapshot on B", 60, &a, &b, || ib.join("zim/Z2/snap/b1/manifest.json").exists());
    let r = call(&b, "set_only", json!({"id": "indexes", "only": ["zim/Z1", "zim/Z2"]}));
    assert!(r["fetchable_again"].as_u64().unwrap() >= 3, "{r}");
    until("Z1's b2 again on B", 60, &a, &b, || ib.join("zim/Z1/snap/b2/manifest.json").exists());
    assert!(!ib.join("library").exists());
    a.close();
    b.close();
}

/// [only] null: fetches everything.
fn engine_at(dir: &Path, name: &str, only: Value) -> SyncEngine {
    let mut cfg = json!({
        "dir": dir, "name": name, "reticulum": true, "rns_interfaces": { "tcp_connect": common::hub() }, "interval_secs": 5,
        "reserve_bytes": 0,
        "exclude": {"indexes": ["*/*/.build", ".local", "**/*-shm", "**/*-wal", "**/*-journal"]},
        "local_deletes": {"indexes": ["*/*/snap"]},
        "last": {"indexes": ["*/*/snap/*/manifest.json"]},
    });
    if !only.is_null() {
        cfg["only"] = json!({"indexes": only});
    }
    SyncEngine::open(serde_json::from_value::<Config>(cfg).unwrap()).unwrap()
}

/// The core removes an unusable snapshot itself, on disk, maybe while sync is not running (the app closed): sync does not fetch
/// it back, from the delete it finds when it looks again; and never_fetch keeps it away even without that record.
#[test]
fn a_snapshot_the_core_removed_is_not_fetched_back() {
    let tmp = tempfile::tempdir().unwrap();
    let (da, db) = (tmp.path().join("a"), tmp.path().join("b"));
    let (ia, ib) = (tmp.path().join("idx-a"), tmp.path().join("idx-b"));
    snapshot(&ia, "zim/Z1", "bad");
    snapshot(&ia, "zim/Z2", "bad");
    write(&ia.join(".local/rejected.json"), "[]");
    std::fs::create_dir_all(&ib).unwrap();
    let a = engine_at(&da, "Desk", json!(null));
    let b = engine_at(&db, "Phone", json!(["zim/Z1"]));
    let code = call(&a, "link_code", json!({}))["code"].as_str().unwrap().to_string();
    call(&b, "link", json!({"code": code}));
    call(&a, "share_add", json!({"id": "indexes", "name": "Search indexes", "path": ia}));
    call(&b, "share_add", json!({"id": "indexes", "name": "Search indexes", "path": ib}));
    std::thread::sleep(Duration::from_secs(6));
    let manifest = ib.join("zim/Z1/snap/bad/manifest.json");
    let writing = db.join("index/indexes.writing.json");
    until("B has committed Z1's snapshot", 60, &a, &b, || manifest.exists() && !writing.exists());
    assert!(!ib.join(".local").exists(), ".local never travels");

    // B's sync stops (the app is closed); its core finds the snapshot unusable and removes it; B starts again.
    b.close();
    std::fs::remove_dir_all(ib.join("zim/Z1/snap/bad")).unwrap();
    let b = engine_at(&db, "Phone", json!(["zim/Z1"]));
    rounds(&a, &b);
    rounds(&a, &b);
    assert!(!ib.join("zim/Z1/snap/bad").exists(), "not fetched back");
    assert!(ia.join("zim/Z1/snap/bad/manifest.json").exists(), "A keeps its own");

    // never_fetch: a snapshot B's core rejected never comes, whatever B fetches.
    call(&b, "set_never_fetch", json!({"id": "indexes", "never_fetch": ["zim/Z2/snap/bad"]}));
    call(&b, "set_only", json!({"id": "indexes", "only": ["zim/Z1", "zim/Z2"]}));
    rounds(&a, &b);
    assert!(!ib.join("zim/Z2").exists());
    assert_eq!(call(&b, "status", json!({}))["shares"][0]["pending_files"], 0);
    assert_eq!(call(&b, "status", json!({}))["shares"][0]["never_fetch"], json!(["zim/Z2/snap/bad"]));
    call(&b, "set_never_fetch", json!({"id": "indexes", "never_fetch": null}));
    until("Z2 once allowed", 60, &a, &b, || ib.join("zim/Z2/snap/bad/manifest.json").exists());
    a.close();
    b.close();
}

/// A name starting with "." never travels, except the hidden files the share lets through (Tantivy's `.managed.json`, which a
/// snapshot's manifest lists, and the empty `.tantivy-meta.lock`).
#[test]
fn the_hidden_files_a_snapshot_needs_travel_and_no_others() {
    let tmp = tempfile::tempdir().unwrap();
    let (ia, ib) = (tmp.path().join("idx-a"), tmp.path().join("idx-b"));
    let d = ia.join("library/t/snap/b1");
    write(&d.join("seg"), "segment");
    write(&d.join(".managed.json"), "[\"seg\"]");
    write(&d.join(".tantivy-meta.lock"), "");
    write(&d.join(".other"), "stays");
    write(&ia.join("library/t/.hidden-dir/x"), "stays");
    std::fs::create_dir_all(&ib).unwrap();
    let open = |dir: &Path, name: &str| {
        SyncEngine::open(
            serde_json::from_value::<Config>(json!({
                "dir": dir, "name": name, "reticulum": true, "rns_interfaces": { "tcp_connect": common::hub() }, "interval_secs": 5,
                "reserve_bytes": 0,
                "hidden": {"indexes": ["*/*/snap/*/.managed.json", "*/*/snap/*/.tantivy-meta.lock"]},
            }))
            .unwrap(),
        )
        .unwrap()
    };
    let a = open(&tmp.path().join("a"), "Desk");
    let b = open(&tmp.path().join("b"), "Phone");
    let code = call(&a, "link_code", json!({}))["code"].as_str().unwrap().to_string();
    call(&b, "link", json!({"code": code}));
    call(&a, "share_add", json!({"id": "indexes", "name": "Search indexes", "path": ia}));
    call(&b, "share_add", json!({"id": "indexes", "name": "Search indexes", "path": ib}));
    std::thread::sleep(Duration::from_secs(6));
    let got = ib.join("library/t/snap/b1");
    until("the snapshot on B", 60, &a, &b, || got.join("seg").exists() && got.join(".managed.json").exists() && got.join(".tantivy-meta.lock").exists());
    assert_eq!(std::fs::read_to_string(got.join(".managed.json")).unwrap(), "[\"seg\"]");
    rounds(&a, &b);
    assert!(!got.join(".other").exists(), "other hidden files stay");
    assert!(!ib.join("library/t/.hidden-dir").exists());
    a.close();
    b.close();
}

/// A generation g2 of an appendable library's snapshot reuses g1's segment files (the same bytes under another folder), and an older
/// build's clean-up on A removes g2 (it takes the earliest as the only one). The delete is A's alone: B keeps g2 and g1, and A does
/// not fetch g2 back. The file shared by both generations (seg-1) is not sent again: B already holds its bytes.
#[test]
fn an_older_builds_removal_of_a_newer_generation_stays_on_that_device() {
    let tmp = tempfile::tempdir().unwrap();
    let (da, db) = (tmp.path().join("a"), tmp.path().join("b"));
    let (ia, ib) = (tmp.path().join("idx-a"), tmp.path().join("idx-b"));
    let generation = |root: &Path, build: &str, delta: &str| {
        let d = root.join("library/mine/snap").join(build);
        write(&d.join("seg-1"), "the first segment, shared by both generations");
        write(&d.join(delta), &format!("segment added in {build}"));
        write(&d.join("manifest.json"), &format!("{{\"build\":\"{build}\"}}"));
    };
    generation(&ia, "g1", "seg-2");
    std::fs::create_dir_all(&ib).unwrap();
    let a = engine(&da, "Desk", None);
    let b = engine(&db, "Phone", None);
    let code = call(&a, "link_code", json!({}))["code"].as_str().unwrap().to_string();
    call(&b, "link", json!({"code": code}));
    call(&a, "share_add", json!({"id": "indexes", "name": "Search indexes", "path": ia}));
    call(&b, "share_add", json!({"id": "indexes", "name": "Search indexes", "path": ib}));
    until("g1 on B", 60, &a, &b, || ib.join("library/mine/snap/g1/manifest.json").exists());

    generation(&ia, "g2", "seg-3");
    until("g2 on B", 60, &a, &b, || ib.join("library/mine/snap/g2/manifest.json").exists());
    assert_eq!(
        std::fs::read_to_string(ib.join("library/mine/snap/g2/seg-1")).unwrap(),
        "the first segment, shared by both generations"
    );

    // the older build's clean-up on A removes g2, the newer generation
    std::fs::remove_dir_all(ia.join("library/mine/snap/g2")).unwrap();
    rounds(&a, &b);
    rounds(&a, &b);
    assert!(ib.join("library/mine/snap/g2/manifest.json").exists(), "A's delete of g2 stays on A: B keeps g2");
    assert!(ib.join("library/mine/snap/g1/manifest.json").exists());
    assert!(!ia.join("library/mine/snap/g2").exists(), "A does not fetch back what it removed");
    assert!(ia.join("library/mine/snap/g1/manifest.json").exists());
    a.close();
    b.close();
}
