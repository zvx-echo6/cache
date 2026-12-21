use super::*;
use cache_rns::blobs::Access;

fn engine(dir: &Path) -> SyncEngine {
    SyncEngine::open(serde_json::from_value(json!({
        "dir":dir, "reticulum":false, "interval_secs":3600, "reserve_bytes":0
    })).unwrap()).unwrap()
}

fn file(contents: &[u8]) -> Entry {
    Entry {
        hash: Hash::from(blake3::hash(contents)).to_hex(),
        size: contents.len() as u64,
        deleted: false,
        ver: Ver { at: 1, by: "fixture".into() },
        hist: Vec::new(),
        ctr: 0,
    }
}

#[test]
fn stopping_a_linked_scan_keeps_the_previous_index() {
    let tmp = tempfile::tempdir().unwrap();
    let engine = engine(&tmp.path().join("sync"));
    let root = tmp.path().join("models");
    std::fs::create_dir(&root).unwrap();
    let path = root.join("model.gguf");
    std::fs::write(&path, b"indexed data").unwrap();
    std::fs::File::open(&path).unwrap().set_modified(std::time::SystemTime::now() - Duration::from_secs(30)).unwrap();
    assert!(engine.test_scan_share("models", &root).unwrap()["files"]["model.gguf"].is_object());
    let before = engine.inner.load_index("models").files;
    let one = engine.rt.block_on(engine.inner.round.lock());
    let share = engine.inner.saved.lock().unwrap().shares[0].clone();
    std::fs::remove_file(&path).unwrap();
    engine.inner.stop.store(true, Ordering::Relaxed);
    assert!(!engine.rt.block_on(engine.inner.rescan(&share)).unwrap());
    assert_eq!(engine.inner.load_index("models").files, before);
    drop(one);
    engine.close();
}

#[test]
fn library_publication_journal_hides_the_library_in_every_scan_without_deleting_it() {
    use circles::{Circle, Folder, Kind, Operation, Selection};
    use group_serving::RecordOperation;

    let tmp = tempfile::tempdir().unwrap();
    let engine = engine(&tmp.path().join("sync"));
    let root = tmp.path().join("libraries");
    let file = root.join("books/pack.dat");
    let journal = root.join(".books.publish-pending.json");
    std::fs::create_dir_all(file.parent().unwrap()).unwrap();
    std::fs::write(&file, b"book data").unwrap();
    std::fs::File::open(&file).unwrap().set_modified(std::time::SystemTime::now() - Duration::from_secs(30)).unwrap();
    engine.register_circle_root(Folder::Libraries, &root).unwrap();
    let group = Circle::group([7; 16], Kind::Library);
    engine.circles().set_selection(group, Selection { enabled: true, ..Default::default() }).unwrap();
    let records = || {
        let stamp = engine.circles().serving_stamp(group).unwrap();
        engine.circles().serving_records(group, false, 0, stamp).unwrap()
    };
    engine.rescan_circle_items().unwrap();
    let id = records()[0].0.clone();
    assert_eq!(records()[0].1.operation, RecordOperation::Upsert);
    std::fs::write(&journal, b"{}").unwrap();
    engine.rescan_circle_items().unwrap();
    assert!(records().is_empty());
    assert!(engine.circles().file_path(&id, Folder::Libraries, "books/pack.dat").is_none());
    assert!(engine.circles().changes_since(group, 0).changes.iter().all(|change| change.operation != Operation::Delete));
    std::fs::remove_file(&journal).unwrap();
    engine.rescan_circle_items().unwrap();
    assert_eq!(records()[0].0, id);

    let linked = Circle::linked(Kind::Library);
    engine.call("share_add", &json!({"id":"libraries","path":root})).unwrap();
    let scan = || {
        let round = engine.rt.block_on(engine.inner.round.lock());
        let share = engine.inner.saved.lock().unwrap().shares[0].clone();
        engine.rt.block_on(engine.inner.rescan(&share)).unwrap();
        drop(round);
    };
    scan();
    let (before, fp_before) = engine.inner.offered_with("libraries");
    let previous = before.files["books/pack.dat"].clone();
    std::fs::write(&journal, b"{}").unwrap();
    scan();
    assert!(records().is_empty());
    assert!(engine.circles().changes_since(linked, 0).changes.iter().all(|change| change.operation != Operation::Delete));
    let (during, fp_during) = engine.inner.offered_with("libraries");
    assert!(during.files.is_empty());
    assert_ne!(fp_during, fp_before);
    assert_eq!(engine.inner.load_index("libraries").files["books/pack.dat"], previous);
    std::fs::remove_file(&journal).unwrap();
    scan();
    assert_eq!(engine.inner.offered_with("libraries").0.files["books/pack.dat"], previous);
    assert_eq!(records()[0].0, id);
    engine.close();
}

#[test]
fn recovery_bridge_accepts_activity_keys_and_reports_absent_rows_separately() {
    use circles::{DeleteActor, Folder, ManifestFile};

    let tmp = tempfile::tempdir().unwrap();
    let device = tmp.path().join("device");
    let root = tmp.path().join("models");
    std::fs::create_dir(&root).unwrap();
    let engine = engine(&device);
    engine.call("share_add", &json!({"id":"models","path":root})).unwrap();
    let hold = |path: &str| {
        let one = engine.rt.block_on(engine.inner.round.lock());
        let data = b"held bytes";
        let entry = file(data);
        std::fs::write(root.join(path), data).unwrap();
        let delete = entry.next("sender", now_ms(), entry.hash.clone(), entry.size, true);
        let shares = BTreeMap::from([("models".into(), root.clone())]);
        let held = engine.circles().hold_linked_file(("models", &root), ManifestFile {
            folder: Folder::Models, path: path.into(), entry,
        }, &delete, DeleteActor { member: "Sender".into(), group: "Models".into() }, &shares, false).unwrap();
        engine.circles().recovery_announced(held.id()).unwrap();
        drop(one);
        held
    };
    let call = |method: &str, args: Value| engine.call(method, &args).unwrap();
    let restore_key = hold("restore-key.gguf");
    let restore_id = hold("restore-id.gguf");
    let purge_key = hold("purge-key.gguf");
    let purge_id = hold("purge-id.gguf");
    for selector in [restore_key.key(), restore_key.id().to_owned()] {
        let items = call("group_recovery_list", json!({"id":selector}))["items"].clone();
        assert_eq!(items.as_array().unwrap().len(), 1);
        assert_eq!(items[0]["key"], restore_key.key());
    }
    assert_eq!(call("group_recovery_restore", json!({"key":restore_key.key()}))["ok"], true);
    assert_eq!(call("group_recovery_restore", json!({"id":restore_id.id()}))["ok"], true);
    assert_eq!(call("group_recovery_purge", json!({"key":purge_key.key()}))["count"], 1);
    assert_eq!(call("group_recovery_purge", json!({"id":purge_id.id()}))["count"], 1);

    let gone = hold("gone.gguf");
    for selector in ["linked:unknown".to_owned(), format!("group:{}", gone.id()), "unknown".to_owned()] {
        assert_eq!(call("group_recovery_list", json!({"id":selector}))["items"], json!([]));
        assert_eq!(call("group_recovery_restore", json!({"id":selector}))["reason"], "missing");
        assert_eq!(call("group_recovery_purge", json!({"id":selector}))["reason"], "missing");
    }
    std::fs::remove_file(device.join(circles::HELD_ITEMS).join(gone.id()).join("models/gone.gguf")).unwrap();
    assert_eq!(call("group_recovery_restore", json!({"id":gone.key()}))["reason"], "missing_files");
    assert_eq!(call("group_recovery_purge", json!({"id":gone.key()}))["reason"], "missing_files");
    engine.close();
}

#[test]
fn linked_windows_use_the_stored_offer_snapshot_and_live_link_modes() {
    let tmp = tempfile::tempdir().unwrap();
    let engine = engine(tmp.path());
    let inner = &engine.inner;
    let round = engine.rt.block_on(inner.round.lock());
    let root = tmp.path().join("files");
    std::fs::create_dir(&root).unwrap();
    engine.call("share_add", &json!({"id":"files", "path":root})).unwrap();
    let share = inner.saved.lock().unwrap().shares[0].clone();
    let peer = SecretKey::generate().public().to_string();
    add_peer(inner, &peer, "Peer", false);
    let entry = file(b"linked bytes");
    let hash = &entry.hash;
    let mut idx = Index::default();
    idx.files.insert("dir/a.txt".into(), entry.clone());
    inner.store_index(&share, &idx, &Seen::default()).unwrap();

    let index = inner.index_path("files");
    let hidden = index.with_extension("hidden");
    std::fs::rename(&index, &hidden).unwrap();
    for speed in [Speed::Fast, Speed::Medium] {
        assert_eq!(inner.blob_access(&peer, hash, speed), Access::Offered);
    }
    inner.served(&peer, hash, entry.size);
    assert_eq!(inner.serving.lock().unwrap().get(&peer).unwrap().size, entry.size);
    std::fs::rename(&hidden, &index).unwrap();

    engine.call("set_gate", &json!({"id":"files","dir":"dir","allow":[]})).unwrap();
    assert_eq!(inner.blob_access(&peer, hash, Speed::Fast), Access::Missing);
    engine.call("set_gate", &json!({"id":"files","dir":"dir","allow":["dir/a.txt"]})).unwrap();
    engine.call("set_share_with", &json!({"id":"files","with":["match"]})).unwrap();
    engine.call("set_link", &json!({"peer":peer,"link":{"mode":"match"}})).unwrap();
    assert_eq!(inner.blob_access(&peer, hash, Speed::Fast), Access::Offered);
    let status = engine.call("status", &json!({})).unwrap();
    let before = &status["peers"][0];
    engine.call("set_link", &json!({
        "peer":peer, "link":{"mode":"off"},
        "if_link":{"linked":before["linked"],"link_t":before["link_t"],"link":before["link"]},
    })).unwrap();
    assert!(engine.call("set_link", &json!({
        "peer":peer, "link":{"mode":"match"},
        "if_link":{"linked":before["linked"],"link_t":before["link_t"],"link":before["link"]},
    })).is_err());
    engine.call("set_link", &json!({"peer":peer,"link":{"mode":"match"}})).unwrap();
    let status = engine.call("status", &json!({})).unwrap();
    let before = &status["peers"][0];
    let t = before["link_t"].as_u64().unwrap();
    inner.adopt_link(&peer, Link { v: json!({"mode":"off","by":peer,"at":1}), t });
    assert_eq!(engine.call("status", &json!({})).unwrap()["peers"][0]["link"]["mode"], "off");
    assert!(engine.call("set_link", &json!({
        "peer":peer, "link":{"mode":"match"},
        "if_link":{"linked":before["linked"],"link_t":before["link_t"],"link":before["link"]},
    })).is_err(), "a peer can replace the link record without advancing its timestamp");
    assert_eq!(inner.blob_access(&peer, hash, Speed::Fast), Access::Missing);
    engine.call("set_share_with", &json!({"id":"files","with":["off"]})).unwrap();
    assert_eq!(inner.blob_access(&peer, hash, Speed::Medium), Access::Offered);

    idx.files.get_mut("dir/a.txt").unwrap().deleted = true;
    inner.store_index(&share, &idx, &Seen::default()).unwrap();
    assert_eq!(inner.blob_access(&peer, hash, Speed::Medium), Access::Missing);
    drop(round);
    engine.close();
}

#[test]
fn a_delete_waiting_to_be_refetched_rebuilds_a_linked_mirror_without_naming_the_path() {
    let tmp = tempfile::tempdir().unwrap();
    let engine = engine(tmp.path());
    let inner = &engine.inner;
    let round = engine.rt.block_on(inner.round.lock());
    let root = tmp.path().join("files");
    std::fs::create_dir(&root).unwrap();
    engine.call("share_add", &json!({"id":"files", "path":root})).unwrap();
    let share = inner.saved.lock().unwrap().shares[0].clone();
    let path = "waiting-delete.txt";
    let mut idx = Index::default();
    idx.files.insert(path.into(), file(b"an offered row"));
    inner.refetch.lock().unwrap().insert("files".into(), vec![path.into()]);
    inner.store_index(&share, &idx, &Seen::default()).unwrap();
    let (prior, fp) = inner.offered_with("files");
    assert!(prior.files.contains_key(path), "the older peer's mirror has a live row");

    idx.files.get_mut(path).unwrap().deleted = true;
    inner.store_index(&share, &idx, &Seen::default()).unwrap();
    let (fresh, new_fp) = inner.offered_with("files");
    assert_eq!(fp, new_fp);
    assert_eq!(prior.epoch, fresh.epoch);
    let ask = delta::DiffAsk {
        share: "files".into(), epoch: prior.epoch, fp, c: prior.counter, p: None, max: None, inl: true,
    };
    let reply = inner.diff_answer("fixture", &serde_json::to_vec(&ask).unwrap());
    let page: delta::Page = serde_json::from_slice(&reply).unwrap();
    assert!(page.full, "the peer must rebuild its mirror to discard the old live row");
    assert!(page.changes.is_empty());
    assert!(!fresh.files.contains_key(path));
    drop(round);
    engine.close();
}
