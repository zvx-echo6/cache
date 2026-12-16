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
fn linked_windows_use_the_stored_offer_snapshot_and_live_link_modes() {
    let tmp = tempfile::tempdir().unwrap();
    let engine = engine(tmp.path());
    let inner = &engine.inner;
    let round = engine.rt.block_on(inner.round.lock());
    let root = tmp.path().join("files");
    std::fs::create_dir(&root).unwrap();
    engine.call("share_add", &json!({"id":"files", "path":root})).unwrap();
    let peer = SecretKey::generate().public().to_string();
    add_peer(inner, &peer, "Peer", false);
    let entry = file(b"linked bytes");
    let hash = &entry.hash;
    let mut idx = Index::default();
    idx.files.insert("dir/a.txt".into(), entry.clone());
    inner.store_index("files", &idx, &Seen::default()).unwrap();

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
    engine.call("set_link", &json!({"peer":peer,"link":{"mode":"off"}})).unwrap();
    assert_eq!(inner.blob_access(&peer, hash, Speed::Fast), Access::Missing);
    engine.call("set_share_with", &json!({"id":"files","with":["off"]})).unwrap();
    assert_eq!(inner.blob_access(&peer, hash, Speed::Medium), Access::Offered);

    idx.files.get_mut("dir/a.txt").unwrap().deleted = true;
    inner.store_index("files", &idx, &Seen::default()).unwrap();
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
    let path = "waiting-delete.txt";
    let mut idx = Index::default();
    idx.files.insert(path.into(), file(b"an offered row"));
    inner.refetch.lock().unwrap().insert("files".into(), vec![path.into()]);
    inner.store_index("files", &idx, &Seen::default()).unwrap();
    let (prior, fp) = inner.offered_with("files");
    assert!(prior.files.contains_key(path), "the older peer's mirror has a live row");

    idx.files.get_mut(path).unwrap().deleted = true;
    inner.store_index("files", &idx, &Seen::default()).unwrap();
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
