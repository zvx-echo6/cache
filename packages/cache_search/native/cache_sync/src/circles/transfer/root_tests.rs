use super::*;
use crate::{
    group_serving::{Component, ScopedFile},
    group_sync::{Request, RosterHead},
    space::Ledger,
};
use cache_store::keys::SecretKey;
use serde_json::{json, Value};
use std::time::{Duration, SystemTime};

const VIDEO_MANIFEST_PATH: &str = "downloads/site/video/manifest.json";
const VIDEO_MANIFEST: &[u8] = br#"{"instance":"site","uuid":"video","file":"video.mp4"}"#;
const CAPTIONED_VIDEO_MANIFEST: &[u8] =
    br#"{"instance":"site","uuid":"video","file":"video.mp4","captions":[{"file":"captions.vtt"}]}"#;

struct Fixture {
    temp: tempfile::TempDir,
    sync: PathBuf,
    root: PathBuf,
    folder: Folder,
    circle: Circle,
    local: PublicKey,
    peer: PublicKey,
    space: Ledger,
}

impl Fixture {
    fn new(folder: Folder) -> Self {
        let temp = tempfile::tempdir().unwrap();
        let sync = temp.path().join("sync");
        let root = temp.path().join(folder.name());
        fs::create_dir(&sync).unwrap();
        fs::create_dir(&root).unwrap();
        Self { temp, sync, root, folder, circle: Circle::group([9; 16], folder.kind().unwrap()),
            local: SecretKey::generate().public(), peer: SecretKey::generate().public(), space: Ledger::default() }
    }

    fn open(&self, register: bool) -> Catalogue {
        let (catalogue, note) = Catalogue::open(&self.sync, self.local.to_string(), true);
        assert!(note.is_none(), "{note:?}");
        if register {
            catalogue.register_root(self.folder, &self.root).unwrap();
        }
        catalogue.configure_root_installs(&[(self.folder, self.root.clone())].into(), &self.space).unwrap();
        catalogue
    }

    fn transfer(&self, catalogue: &Catalogue, version: u64, files: &[(&str, &[u8])]) -> GroupTransfer {
        catalogue.set_selection(self.circle, Selection { enabled: true, ..Default::default() }).unwrap();
        let selection = catalogue.state.lock().unwrap().get(self.circle).unwrap().selection_generation;
        let head = RosterHead { version: 1, hash: [8; 32], key_epoch: 2 };
        let roster_generation = [1u8; 16];
        let generation = serde_json::from_value(json!({
            "local":self.local, "peer":self.peer, "circle":self.circle, "version":1,
            "roster":{"head":head,"generation":roster_generation},"selection":selection
        })).unwrap();
        let publication = Publication { publisher: self.peer.to_string(), item_id: "stable-source".into() };
        let rows = files.iter().map(|(path, bytes)| {
            let mut record = Record::upsert(publication.clone(), version, ScopedFile {
                component: Component::from(self.folder), relative_path: (*path).into(),
                hash: Hash::new(bytes), size: bytes.len() as u64,
            }, Vec::new());
            record.publication_version = PublicationVersion { generation: 1, version };
            record.item_revision = version;
            record
        }).collect::<Vec<_>>();
        let view = ViewRevision { epoch: Hash::new(b"epoch"), fp: Hash::new(b"fp"), revision: version };
        catalogue.accept_group_view(crate::group_transfer::ReceivedView {
            peer: self.peer, request: Request { circle: self.circle, head, version: 1 }, generation,
            member: (1, 1), view, fresh: true, linked: false,
            actor: DeleteActor { member: "Fixture peer".into(), group: "Fixture group".into() },
            inline_cap: None, publications: [(publication, rows)].into(),
        }).unwrap();
        catalogue.group_transfers(self.circle, self.peer, generation, view, &BTreeSet::new()).pop().unwrap()
    }

    fn install(&self, catalogue: &Catalogue, transfer: &GroupTransfer, files: &[(&str, &[u8])]) -> Result<()> {
        let stage = match catalogue.group_stage_root(&transfer.manifest) {
            Some(root) => catalogue.begin_group_root_install(&root)?,
            None => catalogue.begin_group_install()?,
        };
        for (relative, contents) in files {
            let path = stage.path().join(self.folder.name()).join(relative);
            fs::create_dir_all(path.parent().unwrap())?;
            fs::write(&path, contents)?;
            fs::File::open(path)?.sync_all()?;
        }
        let sealed = catalogue.seal_group_install(transfer, stage)?;
        catalogue.commit_group_install(transfer, sealed, &BTreeSet::new(), &BTreeMap::new())
    }

    fn snapshot(&self, catalogue: &Catalogue) -> Value {
        let Audience::Group(id) = self.circle.audience else { unreachable!() };
        catalogue.group_snapshot(&[bridge::Group {
            id, name: "Fixture group".into(), on: true, update_required: false,
        }])
    }

    fn installed_path(&self, catalogue: &Catalogue, id: &ItemId) -> PathBuf {
        let item = &catalogue.items(self.circle.kind)[id];
        let file = &item.manifest.files[0];
        catalogue.file_path(id, self.folder, &file.path).unwrap()
    }
}

#[test]
fn normal_units_land_in_the_registered_roots_and_bridge() {
    for (folder, path) in [
        (Folder::Library, "guide.zim"),
        (Folder::Libraries, "guide/book.pdf"),
        (Folder::Maps, "store-share/topographic/member.sqlite"),
        (Folder::Models, "chat.gguf"),
        (Folder::Videos, "downloads/site/video/video.mp4"),
    ] {
        let fixture = Fixture::new(folder);
        let catalogue = fixture.open(true);
        let mut files = vec![(path, &b"complete"[..])];
        if folder == Folder::Videos {
            files.push((VIDEO_MANIFEST_PATH, VIDEO_MANIFEST));
        }
        let transfer = fixture.transfer(&catalogue, 1, &files);
        let before = fixture.snapshot(&catalogue);
        fixture.install(&catalogue, &transfer, &files).unwrap();
        let expected = fixture.root.join(path);
        assert_eq!(fs::read(&expected).unwrap(), b"complete");
        assert_eq!(catalogue.file_path(&transfer.id, folder, path).unwrap(), expected);
        assert_eq!(catalogue.group_item_for_path(&expected).unwrap()["item"]["id"], json!(transfer.id));
        let snapshot = fixture.snapshot(&catalogue);
        assert!(snapshot["inventory"][0]["files"].as_array().unwrap().iter().any(|file| file["path"] == json!(expected)));
        let delta = catalogue.group_changes_since(before["epoch"].as_str().unwrap(), before["cursor"].as_u64().unwrap());
        assert!(delta["changes"].as_array().unwrap().iter().any(|change| {
            change["type"] == "install" && change["id"] == json!(transfer.id)
                && change["files"].as_array().unwrap().iter().any(|file| file["path"] == json!(expected))
        }), "{delta}");
        assert!(catalogue.group_item_for_path(&fixture.root).unwrap_err().is::<bridge::ContainsGroupItems>());
    }
}

#[test]
fn a_clash_keeps_the_local_file_and_the_group_update_keeps_its_name() {
    let fixture = Fixture::new(Folder::Models);
    let original = fixture.root.join("chat.gguf");
    fs::write(&original, b"local").unwrap();
    let catalogue = fixture.open(true);
    let files = [("chat.gguf", &b"first"[..])];
    let transfer = fixture.transfer(&catalogue, 1, &files);
    fixture.install(&catalogue, &transfer, &files).unwrap();
    let destination = fixture.installed_path(&catalogue, &transfer.id);
    assert_ne!(destination, original);
    assert_eq!(destination.extension().unwrap(), "gguf");
    drop(catalogue);
    let catalogue = fixture.open(false);
    let files = [("chat.gguf", &b"second"[..])];
    let update = fixture.transfer(&catalogue, 2, &files);
    assert_eq!(update.id, transfer.id);
    fixture.install(&catalogue, &update, &files).unwrap();
    assert_eq!(fixture.installed_path(&catalogue, &transfer.id), destination);
    assert_eq!(fs::read(destination).unwrap(), b"second");
    assert_eq!(fs::read(original).unwrap(), b"local");
}

#[test]
fn interruption_around_a_directory_exchange_leaves_a_complete_version() {
    for (hook, visible) in [("fail-group-root-before-rename", b"old"), ("fail-group-root-after-rename", b"new")] {
        let fixture = Fixture::new(Folder::Videos);
        let catalogue = fixture.open(true);
        let paths = ["downloads/site/video/captions.vtt", "downloads/site/video/video.mp4"];
        let mut old = paths.map(|path| (path, &b"old"[..])).to_vec();
        old.push((VIDEO_MANIFEST_PATH, CAPTIONED_VIDEO_MANIFEST));
        let transfer = fixture.transfer(&catalogue, 1, &old);
        fixture.install(&catalogue, &transfer, &old).unwrap();
        let mut new = paths.map(|path| (path, &b"new"[..])).to_vec();
        new.push((VIDEO_MANIFEST_PATH, CAPTIONED_VIDEO_MANIFEST));
        let update = fixture.transfer(&catalogue, 2, &new);
        let stop = fixture.sync.join(hook);
        fs::write(&stop, b"").unwrap();
        let error = fixture.install(&catalogue, &update, &new).unwrap_err();
        assert!(error.to_string().starts_with("test:"), "{error:#}");
        for path in paths {
            assert_eq!(fs::read(fixture.root.join(path)).unwrap(), visible);
        }
        drop(catalogue);
        fs::remove_file(stop).unwrap();
        let catalogue = fixture.open(false);
        assert!(catalogue.state.lock().unwrap().installing.is_empty());
        let item = &catalogue.items(Kind::Videos)[&transfer.id];
        assert_eq!(item.manifest.files[0].entry.hash, Hash::new(visible).to_hex());
        for path in paths {
            assert_eq!(fs::read(fixture.root.join(path)).unwrap(), visible);
        }
    }
}

#[test]
fn recovery_restores_a_displaced_unit_if_a_local_writer_changed_it() {
    let fixture = Fixture::new(Folder::Videos);
    let catalogue = fixture.open(true);
    let relative = "downloads/site/video/video.mp4";
    let old = [(relative, &b"old"[..]), (VIDEO_MANIFEST_PATH, VIDEO_MANIFEST)];
    let transfer = fixture.transfer(&catalogue, 1, &old);
    fixture.install(&catalogue, &transfer, &old).unwrap();
    let new = [(relative, &b"new"[..]), (VIDEO_MANIFEST_PATH, VIDEO_MANIFEST)];
    let update = fixture.transfer(&catalogue, 2, &new);
    let stop = fixture.sync.join("fail-group-root-after-rename");
    fs::write(&stop, b"").unwrap();
    assert!(fixture.install(&catalogue, &update, &new).unwrap_err().to_string().starts_with("test:"));
    let stage = fs::read_dir(fixture.root.join(ROOT_STAGING)).unwrap().next().unwrap().unwrap().path();
    fs::write(stage.join("videos/downloads/site/video/local.vtt"), b"local captions").unwrap();
    drop(catalogue);
    fs::remove_file(stop).unwrap();
    let catalogue = Catalogue::open(&fixture.sync, fixture.local.to_string(), true).0;
    catalogue.configure_root_installs(&[(fixture.folder, fixture.root.clone())].into(), &fixture.space).unwrap();
    let notes = catalogue.take_root_notes();
    assert!(notes.iter().any(|note| note.contains("kept the local unit")), "{notes:?}");
    assert_eq!(fs::read(fixture.root.join(relative)).unwrap(), b"old");
    assert_eq!(fs::read(fixture.root.join("downloads/site/video/local.vtt")).unwrap(), b"local captions");
    assert!(catalogue.state.lock().unwrap().installing.is_empty());
}

#[test]
fn a_renamed_video_package_keeps_its_source_when_its_rooted_copy_is_published() {
    let fixture = Fixture::new(Folder::Videos);
    let catalogue = fixture.open(true);
    let occupied = fixture.root.join("downloads/site/video");
    fs::create_dir_all(&occupied).unwrap();
    fs::write(occupied.join("video.mp4"), b"local").unwrap();
    let files = [("downloads/site/video/video.mp4", &b"group video"[..]), (VIDEO_MANIFEST_PATH, VIDEO_MANIFEST)];
    let transfer = fixture.transfer(&catalogue, 1, &files);
    fixture.install(&catalogue, &transfer, &files).unwrap();
    let item = &catalogue.items(Kind::Videos)[&transfer.id];
    assert_ne!(item.location, Location::Root { folder: Folder::Videos, unit: "downloads/site/video".into() });
    packages::verify_package(&item.manifest, fixture.temp.path(), None).unwrap();
    assert_eq!(fs::read(occupied.join("video.mp4")).unwrap(), b"local");
}

#[test]
fn managed_install_survives_a_missing_root_and_resumes_migration_after_rename() {
    let fixture = Fixture::new(Folder::Models);
    let catalogue = fixture.open(false);
    let files = [("chat.gguf", &b"managed"[..])];
    let transfer = fixture.transfer(&catalogue, 1, &files);
    fixture.install(&catalogue, &transfer, &files).unwrap();
    let managed = fixture.installed_path(&catalogue, &transfer.id);
    assert!(managed.starts_with(fixture.sync.join(PRIVATE_ITEMS)));
    catalogue.register_root(Folder::Models, &fixture.root).unwrap();
    let unmounted = fixture.temp.path().join("unmounted");
    fs::rename(&fixture.root, &unmounted).unwrap();
    drop(catalogue);
    let catalogue = fixture.open(false);
    assert_eq!(fixture.installed_path(&catalogue, &transfer.id), managed);
    assert_eq!(fs::read(&managed).unwrap(), b"managed");
    fs::rename(unmounted, &fixture.root).unwrap();
    let stop = fixture.sync.join("fail-group-root-after-rename");
    fs::write(&stop, b"").unwrap();
    catalogue.migrate_root_installs(&fixture.space);
    assert!(catalogue.take_root_notes().iter().any(|note| note.contains("test: group install")));
    let final_path = fixture.root.join("chat.gguf");
    assert_eq!(fs::read(&final_path).unwrap(), b"managed");
    assert_eq!(fs::read(&managed).unwrap(), b"managed");
    drop(catalogue);
    fs::remove_file(stop).unwrap();
    let catalogue = fixture.open(false);
    assert_eq!(fixture.installed_path(&catalogue, &transfer.id), final_path);
    assert!(!managed.exists());
}

#[test]
fn interrupted_regions_install_resumes_linked_path_order() {
    use cache_places::fixture::{fixture_tiles, write_fixture_common, write_fixture_shard, FIXTURE_BUILD};
    use cache_places::{merged, share, Pack};

    let fixture = Fixture::new(Folder::Regions);
    let live = fixture.root.join("regions.sqlite");
    fs::write(&live, b"local live database").unwrap();
    let temp = fixture.temp.path();
    let common = temp.join("common.sqlite");
    let merged_db = temp.join("peer.sqlite");
    let shard = temp.join("shard.sqlite");
    let tile = fixture_tiles()[0];
    write_fixture_common(&common, FIXTURE_BUILD);
    write_fixture_shard(&shard, tile, FIXTURE_BUILD);
    let mut db = merged::create(&merged_db, &common).unwrap();
    merged::merge_tile(&mut db, tile, &shard, "v1", 0).unwrap();
    db.execute_batch("PRAGMA wal_checkpoint(TRUNCATE)").unwrap();
    drop(db);
    let places = format!("places-share/{FIXTURE_BUILD}/member.sqlite");
    let bytes = fs::read(&merged_db).unwrap();
    let files = [
        (places.as_str(), bytes.as_slice()),
        ("regions-share/member.deletes.json", br#"{"deletes":[{"id":"old","at":5}]}"#.as_slice()),
        ("regions-share/member.json", br#"{"v":1,"regions":{"new":{"routing":true,"places":true,"added":6}}}"#.as_slice()),
        ("tiles/build/2/000/047.gph", b"routing tile".as_slice()),
    ];
    let catalogue = fixture.open(true);
    let transfer = fixture.transfer(&catalogue, 1, &files);
    let stop = fixture.sync.join("fail-group-root-after-rename");
    fs::write(&stop, b"regions-share/member.deletes.json").unwrap();
    assert!(fixture.install(&catalogue, &transfer, &files).unwrap_err().to_string().starts_with("test:"));
    assert_eq!(share::peer_files(&fixture.root, FIXTURE_BUILD), vec![fixture.root.join(&places)]);
    assert!(fixture.root.join("regions-share/member.deletes.json").is_file());
    assert!(!fixture.root.join("regions-share/member.json").exists());
    assert!(!fixture.root.join("tiles/build/2/000/047.gph").exists());
    assert!(!catalogue.items(Kind::Maps).contains_key(&transfer.id));
    drop(catalogue);
    fs::remove_file(stop).unwrap();
    let catalogue = fixture.open(false);
    let peers = share::peer_files(&fixture.root, FIXTURE_BUILD);
    assert_eq!(Pack::open(&peers[0]).unwrap().tiles(), [tile].into());
    let peer_list: Value = serde_json::from_slice(&fs::read(fixture.root.join("regions-share/member.json")).unwrap()).unwrap();
    let deletes: Value = serde_json::from_slice(&fs::read(fixture.root.join("regions-share/member.deletes.json")).unwrap()).unwrap();
    assert_eq!(peer_list["regions"]["new"]["added"], 6);
    assert_eq!(deletes["deletes"][0]["id"], "old");
    assert_eq!(fs::read(fixture.root.join("tiles/build/2/000/047.gph")).unwrap(), b"routing tile");
    assert_eq!(fs::read(live).unwrap(), b"local live database");
    assert!(catalogue.items(Kind::Maps)[&transfer.id].available);
    let path = fixture.root.join(&places);
    assert_eq!(catalogue.group_item_for_path(&path).unwrap()["item"]["id"], json!(transfer.id));
}

#[test]
fn zim_activates_after_its_icon_and_index_and_holds_its_archive_first() {
    let fixture = Fixture::new(Folder::Library);
    let indexes = fixture.temp.path().join("indexes");
    fs::create_dir(&indexes).unwrap();
    let roots = [(Folder::Library, fixture.root.clone()), (Folder::Indexes, indexes.clone())].into();
    let catalogue = fixture.open(true);
    catalogue.configure_root_installs(&roots, &fixture.space).unwrap();
    let mut zim = [1u8; 80];
    zim[..4].copy_from_slice(b"ZIM\x04");
    let files = [("guide.zim", zim.as_slice()), ("guide.zim.icon.png", &b"icon"[..])];
    let mut transfer = fixture.transfer(&catalogue, 1, &files);
    let source = "01010101-0101-0101-0101-010101010101";
    let prefix = format!("zim/{source}/snap/build");
    let index = format!("{prefix}/manifest.json");
    let segment = format!("{prefix}/segment");
    let stage = catalogue.begin_group_root_install(&fixture.root).unwrap();
    let staging_indexes = stage.path().join("indexes");
    fs::create_dir_all(staging_indexes.join(&prefix)).unwrap();
    fs::write(staging_indexes.join(&segment), b"index fixture").unwrap();
    let (sha256, size) = cache_snapshot::hash_file(&staging_indexes.join(&segment)).unwrap();
    let data = serde_json::to_vec(&json!({
        "kind":"zim","source_id":source,"format":1,"tantivy":"","core":"fixture","created":"2026-12-18T00:00:00Z",
        "files":[{"path":"segment","sha256":sha256,"size":size}]
    })).unwrap();
    for (path, contents) in [(&index, data.as_slice()), (&segment, b"index fixture".as_slice())] {
        transfer.manifest.files.push(ManifestFile { folder: Folder::Indexes, path: path.clone(), entry: Entry {
            hash: Hash::new(contents).to_hex(), size: contents.len() as u64, deleted: false,
            ver: Ver { at: 1, by: fixture.peer.to_string() }, hist: Vec::new(), ctr: 0,
        }});
    }
    transfer.manifest.project_dependencies();
    for (folder, path, bytes) in [
        (Folder::Library, files[0].0, files[0].1), (Folder::Library, files[1].0, files[1].1),
        (Folder::Indexes, index.as_str(), data.as_slice()),
    ] {
        let path = stage.path().join(folder.name()).join(path);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, bytes).unwrap();
        fs::File::open(path).unwrap().sync_all().unwrap();
    }
    let sealed = catalogue.seal_group_install(&transfer, stage).unwrap();
    let stop = fixture.sync.join("fail-group-root-after-rename");
    fs::write(&stop, b"guide.zim.icon.png").unwrap();
    assert!(catalogue.commit_group_install(&transfer, sealed, &BTreeSet::new(), &BTreeMap::new()).is_err());
    assert!(indexes.join(&index).is_file());
    assert!(fixture.root.join("guide.zim.icon.png").is_file());
    assert!(!fixture.root.join("guide.zim").exists());
    drop(catalogue);
    fs::remove_file(stop).unwrap();
    let catalogue = Catalogue::open(&fixture.sync, fixture.local.to_string(), true).0;
    catalogue.configure_root_installs(&roots, &fixture.space).unwrap();
    assert_eq!(fs::read(fixture.root.join("guide.zim")).unwrap(), zim);
    assert_eq!(fs::read(fixture.root.join("guide.zim.icon.png")).unwrap(), b"icon");
    assert_eq!(catalogue.group_item_for_path(&indexes.join(&index)).unwrap()["item"]["id"], json!(transfer.id));
    let groups = [([9; 16], "Fixture group".to_owned())].into();
    let delete = catalogue.prepare_local_group_delete(&transfer.id, &groups, "Local".into(), &BTreeMap::new()).unwrap();
    let verified = catalogue.verify_local_group_delete(delete).unwrap();
    let stop = fixture.sync.join("fail-group-hold-after-file");
    fs::write(&stop, b"").unwrap();
    assert!(catalogue.commit_local_group_delete(verified, &groups, &BTreeMap::new()).is_err());
    assert!(!fixture.root.join("guide.zim").exists());
    assert!(fixture.root.join("guide.zim.icon.png").is_file());
    assert!(indexes.join(&index).is_file());
    drop(catalogue);
    fs::remove_file(stop).unwrap();
    let catalogue = Catalogue::open(&fixture.sync, fixture.local.to_string(), true).0;
    catalogue.configure_root_installs(&roots, &fixture.space).unwrap();
    let rows = catalogue.recovery_list(false, now_ms(), None, &BTreeMap::new());
    let key = rows["items"][0]["key"].as_str().unwrap();
    assert_eq!(catalogue.restore_held(key, now_ms(), &BTreeMap::new(), true).unwrap()["ok"], true);
    let delete = catalogue.prepare_local_group_delete(&transfer.id, &groups, "Local".into(), &BTreeMap::new()).unwrap();
    let verified = catalogue.verify_local_group_delete(delete).unwrap();
    let held = catalogue.commit_local_group_delete(verified, &groups, &BTreeMap::new()).unwrap().unwrap();
    assert!(!fixture.root.join("guide.zim").exists());
    assert!(!fixture.root.join("guide.zim.icon.png").exists());
    assert!(!indexes.join(&index).exists());
    assert_eq!(catalogue.restore_held(&held.key(), now_ms(), &BTreeMap::new(), true).unwrap()["ok"], true);
    assert_eq!(fs::read(indexes.join(&index)).unwrap(), data);
    assert!(fixture.root.join("guide.zim").exists());
}

#[test]
fn a_zim_update_retires_its_previous_icon() {
    let fixture = Fixture::new(Folder::Library);
    let catalogue = fixture.open(true);
    let files = [("guide.zim", &b"archive"[..]), ("guide.zim.icon.png", &b"icon"[..])];
    let transfer = fixture.transfer(&catalogue, 1, &files);
    fixture.install(&catalogue, &transfer, &files).unwrap();
    let files = [("guide.zim", &b"updated archive"[..])];
    let update = fixture.transfer(&catalogue, 2, &files);
    assert_eq!(transfer.id, update.id);
    fixture.install(&catalogue, &update, &files).unwrap();
    assert_eq!(fs::read(fixture.root.join("guide.zim")).unwrap(), b"updated archive");
    assert!(!fixture.root.join("guide.zim.icon.png").exists());
}

#[test]
fn a_changed_group_icon_uses_another_zim_name_and_leaves_the_borrowed_icon() {
    let fixture = Fixture::new(Folder::Library);
    let catalogue = fixture.open(true);
    let first = [("guide.zim", b"archive".as_slice())];
    let item = fixture.transfer(&catalogue, 1, &first);
    fixture.install(&catalogue, &item, &first).unwrap();
    let borrowed = fixture.root.join("guide.zim.icon.png");
    fs::write(&borrowed, b"local icon").unwrap();
    let second = [("guide.zim", b"archive".as_slice()), ("guide.zim.icon.png", b"local icon".as_slice())];
    let item = fixture.transfer(&catalogue, 2, &second);
    fixture.install(&catalogue, &item, &second).unwrap();
    let third = [("guide.zim", b"archive".as_slice()), ("guide.zim.icon.png", b"group icon".as_slice())];
    let item = fixture.transfer(&catalogue, 3, &third);
    fixture.install(&catalogue, &item, &third).unwrap();
    let archive = fixture.installed_path(&catalogue, &item.id);
    assert_ne!(archive, fixture.root.join("guide.zim"));
    assert_eq!(fs::read(format!("{}.icon.png", archive.display())).unwrap(), b"group icon");
    assert_eq!(fs::read(borrowed).unwrap(), b"local icon");
}

#[test]
fn a_changed_borrowed_index_seal_installs_as_a_complete_sibling_build() {
    let fixture = Fixture::new(Folder::Library);
    let catalogue = fixture.open(true);
    let indexes = fixture.temp.path().join("indexes");
    fs::create_dir(&indexes).unwrap();
    catalogue.configure_root_installs(&[
        (Folder::Library, fixture.root.clone()), (Folder::Indexes, indexes.clone()),
    ].into(), &fixture.space).unwrap();
    let source = "01010101-0101-0101-0101-010101010101";
    let prefix = format!("zim/{source}/snap/build");
    let mut zim = [1u8; 80];
    zim[..4].copy_from_slice(b"ZIM\x04");
    let mut item_id = None;
    for (version, segment) in [(1, b"local index".as_slice()), (2, b"updated group index".as_slice())] {
        zim[79] = version as u8;
        let mut transfer = fixture.transfer(&catalogue, version, &[("guide.zim", &zim)]);
        let stage = catalogue.begin_group_root_install(&fixture.root).unwrap();
        fs::create_dir(stage.path().join("library")).unwrap();
        fs::write(stage.path().join("library/guide.zim"), zim).unwrap();
        let staged = stage.path().join("indexes").join(&prefix);
        fs::create_dir_all(&staged).unwrap();
        fs::write(staged.join("segment"), segment).unwrap();
        let (sha256, size) = cache_snapshot::hash_file(&staged.join("segment")).unwrap();
        let seal = serde_json::to_vec(&json!({
            "kind":"zim","source_id":source,"format":1,"tantivy":"","core":"fixture","created":"2026-12-18T00:00:00Z",
            "files":[{"path":"segment","sha256":sha256,"size":size}],
        })).unwrap();
        fs::write(staged.join("manifest.json"), &seal).unwrap();
        if version == 1 {
            fs::create_dir_all(indexes.join(&prefix)).unwrap();
            fs::write(indexes.join(&prefix).join("segment"), segment).unwrap();
            fs::write(indexes.join(&prefix).join("manifest.json"), &seal).unwrap();
        }
        for (name, bytes) in [("manifest.json", seal.as_slice()), ("segment", segment)] {
            transfer.manifest.files.push(ManifestFile { folder: Folder::Indexes, path: format!("{prefix}/{name}"), entry: Entry {
                hash: Hash::new(bytes).to_hex(), size: bytes.len() as u64, deleted: false,
                ver: Ver { at: version, by: fixture.peer.to_string() }, hist: Vec::new(), ctr: 0,
            }});
        }
        transfer.manifest.project_dependencies();
        let sealed = catalogue.seal_group_install(&transfer, stage).unwrap();
        catalogue.commit_group_install(&transfer, sealed, &BTreeSet::new(), &BTreeMap::new()).unwrap();
        assert!(item_id.as_ref().is_none_or(|id| id == &transfer.id));
        item_id = Some(transfer.id);
    }
    let item_id = item_id.unwrap();
    let item = &catalogue.items(Kind::Library)[&item_id];
    let segment = item.manifest.files.iter().find(|file| file.path.ends_with("/segment")).unwrap();
    let installed = catalogue.file_path(&item_id, Folder::Indexes, &segment.path).unwrap();
    assert_ne!(installed, indexes.join(&prefix).join("segment"));
    assert_eq!(fs::read(&installed).unwrap(), b"updated group index");
    assert_eq!(fs::read(indexes.join(&prefix).join("segment")).unwrap(), b"local index");
    assert!(installed.with_file_name("manifest.json").is_file());
    catalogue.set_package_indexes(&indexes, BTreeSet::new(), [prefix].into()).unwrap();
    assert!(catalogue.file_path(&item_id, Folder::Indexes, &segment.path).is_none());
}

#[test]
fn recovery_rolls_back_the_icon_when_a_local_archive_takes_the_destination() {
    let fixture = Fixture::new(Folder::Library);
    let catalogue = fixture.open(true);
    let files = [("guide.zim", &b"group archive"[..]), ("guide.zim.icon.png", &b"icon"[..])];
    let transfer = fixture.transfer(&catalogue, 1, &files);
    let stop = fixture.sync.join("fail-group-root-after-rename");
    fs::write(&stop, b"guide.zim.icon.png").unwrap();
    assert!(fixture.install(&catalogue, &transfer, &files).is_err());
    let archive = fixture.root.join("guide.zim");
    let icon = fixture.root.join("guide.zim.icon.png");
    assert!(icon.is_file());
    assert!(!archive.exists());
    fs::write(&archive, b"local archive").unwrap();
    drop(catalogue);
    fs::remove_file(stop).unwrap();
    let catalogue = Catalogue::open(&fixture.sync, fixture.local.to_string(), true).0;
    let roots = [(fixture.folder, fixture.root.clone())].into();
    catalogue.configure_root_installs(&roots, &fixture.space).unwrap();
    assert!(catalogue.take_root_notes().iter().any(|note| note.contains("rolled back")));
    assert!(!icon.exists());
    assert_eq!(fs::read(&archive).unwrap(), b"local archive");
    let retry = fixture.transfer(&catalogue, 2, &files);
    assert_eq!(transfer.id, retry.id);
    fixture.install(&catalogue, &retry, &files).unwrap();
    let installed = fixture.installed_path(&catalogue, &retry.id);
    assert_ne!(installed, archive);
    assert_eq!(fs::read(&installed).unwrap(), b"group archive");
    assert_eq!(fs::read(format!("{}.icon.png", installed.display())).unwrap(), b"icon");
}

#[test]
fn map_writers_share_the_layer_and_a_same_writer_update_keeps_its_path() {
    let mut fixture = Fixture::new(Folder::Maps);
    let relative = "store-share/topographic/member.sqlite";
    let layer = fixture.root.join("store-share/topographic");
    fs::create_dir_all(&layer).unwrap();
    fs::write(fixture.root.join(".share-id"), b"local").unwrap();
    fs::write(layer.join("local.sqlite"), b"local snapshot").unwrap();
    let catalogue = fixture.open(true);
    fs::write(layer.join("foreign.sqlite"), b"linked snapshot").unwrap();
    let foreign_path = "store-share/topographic/foreign.sqlite";
    let mut linked = Index::default();
    linked.files.insert(foreign_path.into(), Entry {
        hash: Hash::new(b"linked snapshot").to_hex(), size: b"linked snapshot".len() as u64,
        deleted: false, ver: Ver { at: 1, by: fixture.peer.to_string() }, hist: Vec::new(), ctr: 0,
    });
    catalogue.observe_linked(Folder::Maps, &fixture.root, &linked, &ViewInputs::default()).unwrap();
    assert!(catalogue.items(Kind::Maps).values().any(|item| item.origin == Origin::Linked));
    let foreign = [(foreign_path, b"other bytes".as_slice())];
    let refused = fixture.transfer(&catalogue, 1, &foreign);
    assert!(fixture.install(&catalogue, &refused, &foreign).is_err());
    assert_eq!(fs::read(layer.join("foreign.sqlite")).unwrap(), b"linked snapshot");
    let snapshot = fixture.snapshot(&catalogue);
    let maps = snapshot["groups"][0]["kinds"].as_array().unwrap().iter()
        .find(|kind| kind["kind"] == "maps").unwrap();
    assert!(maps["selection"].as_array().unwrap().iter().any(|row| {
        row["id"] == json!(refused.id) && row["status"] == "unavailable" && row["reason"] == "writer_conflict"
    }), "{maps}");
    fixture.peer = SecretKey::generate().public();
    let files = [(relative, &b"first snapshot"[..])];
    let first = fixture.transfer(&catalogue, 1, &files);
    fixture.install(&catalogue, &first, &files).unwrap();
    let files = [(relative, &b"writer update"[..])];
    let second = fixture.transfer(&catalogue, 2, &files);
    assert_eq!(first.id, second.id);
    fixture.install(&catalogue, &second, &files).unwrap();
    fixture.peer = SecretKey::generate().public();
    let files = [("store-share/topographic/another.sqlite", &b"another writer"[..])];
    let third = fixture.transfer(&catalogue, 1, &files);
    fixture.install(&catalogue, &third, &files).unwrap();
    assert_ne!(third.id, second.id);
    assert_eq!(catalogue.group_item_for_path(&layer.join("member.sqlite")).unwrap()["item"]["id"], json!(second.id));
    assert_eq!(catalogue.group_item_for_path(&layer.join("another.sqlite")).unwrap()["item"]["id"], json!(third.id));
    assert!(catalogue.group_item_for_path(&layer).unwrap_err().is::<bridge::ContainsGroupItems>());
    assert_eq!(fs::read(layer.join("member.sqlite")).unwrap(), b"writer update");
    assert_eq!(fs::read(layer.join("local.sqlite")).unwrap(), b"local snapshot");
    assert_eq!(fs::read_dir(layer.parent().unwrap()).unwrap().count(), 1);
}

#[test]
fn foreign_map_and_region_deletion_records_are_never_replaced() {
    type Files<'a> = &'a [(&'a str, &'a [u8])];
    let cases: [(Folder, Files<'_>); 2] = [
        (Folder::Maps, &[
            ("store-share/member.deletes.json", br#"{"deletes":[{"layer":"topographic","area":"x","at":9}]}"#),
            ("store-share/topographic/member.sqlite", b"map writer"),
        ]),
        (Folder::Regions, &[
            ("regions-share/member.deletes.json", br#"{"deletes":[{"id":"x","at":9}]}"#),
            ("regions-share/member.json", br#"{"v":1,"regions":{"y":{"places":true,"added":10}}}"#),
        ]),
    ];
    for (folder, files) in cases {
        let fixture = Fixture::new(folder);
        let catalogue = fixture.open(true);
        let existing = fixture.root.join(files[0].0);
        fs::create_dir_all(existing.parent().unwrap()).unwrap();
        fs::write(&existing, b"foreign deletion record").unwrap();
        let offer = fixture.transfer(&catalogue, 1, files);
        let error = fixture.install(&catalogue, &offer, files).unwrap_err();
        assert!(error.is::<root_install::WriterConflict>(), "{error:#}");
        assert_eq!(fs::read(&existing).unwrap(), b"foreign deletion record");
        assert!(!fixture.root.join(files[1].0).exists());
    }
}

#[test]
fn a_writer_conflict_does_not_disable_the_matched_linked_item() {
    let fixture = Fixture::new(Folder::Maps);
    let catalogue = fixture.open(true);
    let relative = "store-share/topographic/member.sqlite";
    let path = fixture.root.join(relative);
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    let linked_bytes = b"Linked snapshot";
    fs::write(&path, linked_bytes).unwrap();
    let mut linked = Index::default();
    linked.files.insert(relative.into(), Entry {
        hash: Hash::new(linked_bytes).to_hex(), size: linked_bytes.len() as u64,
        deleted: false, ver: Ver { at: 1, by: fixture.peer.to_string() }, hist: Vec::new(), ctr: 0,
    });
    catalogue.observe_linked(Folder::Maps, &fixture.root, &linked, &ViewInputs::default()).unwrap();
    let id = catalogue.items(Kind::Maps).into_keys().next().unwrap();
    let offered = [(relative, b"group snapshot".as_slice())];
    let first = fixture.transfer(&catalogue, 1, &offered);
    // A previously matched group mirror can retain the Linked inventory ID.
    catalogue.change(|state| {
        let peer = state.get_or_insert(fixture.circle).incoming.get_mut(&fixture.peer.to_string()).unwrap();
        peer.publications.values_mut().find(|row| row.id == first.id).unwrap().id = id.clone();
        Ok(())
    }).unwrap();
    let update = fixture.transfer(&catalogue, 2, &offered);
    assert_eq!(update.id, id);
    assert!(fixture.install(&catalogue, &update, &offered).unwrap_err().is::<root_install::WriterConflict>());
    let item = &catalogue.items(Kind::Maps)[&id];
    assert_eq!(item.origin, Origin::Linked);
    assert!(item.available && item.linked.contains(relative));
    assert!(!catalogue.state.lock().unwrap().root_issues.contains_key(&id));
    assert_eq!(fs::read(path).unwrap(), linked_bytes);
}

#[test]
fn a_changed_borrowed_video_caption_gets_a_new_unit() {
    let fixture = Fixture::new(Folder::Videos);
    let catalogue = fixture.open(true);
    let caption = "downloads/site/video/captions.vtt";
    let video = "downloads/site/video/video.mp4";
    let before = [(caption, b"original caption".as_slice()), (video, b"video"), (VIDEO_MANIFEST_PATH, CAPTIONED_VIDEO_MANIFEST)];
    let first = fixture.transfer(&catalogue, 1, &before);
    fixture.install(&catalogue, &first, &before).unwrap();
    catalogue.change(|state| {
        state.group_borrowed_files.entry(first.id.clone()).or_default().insert((Folder::Videos, caption.into()));
        Ok(())
    }).unwrap();
    fs::write(fixture.root.join(caption), b"user caption").unwrap();
    let after = [(caption, b"group caption".as_slice()), (video, b"video"), (VIDEO_MANIFEST_PATH, CAPTIONED_VIDEO_MANIFEST)];
    let updated = fixture.transfer(&catalogue, 2, &after);
    fixture.install(&catalogue, &updated, &after).unwrap();
    let item = &catalogue.items(Kind::Videos)[&first.id];
    let installed = item.manifest.files.iter().find(|file| file.path.ends_with("/captions.vtt")).unwrap();
    assert_ne!(installed.path, caption);
    assert_eq!(fs::read(catalogue.file_path(&first.id, Folder::Videos, &installed.path).unwrap()).unwrap(), b"group caption");
    assert_eq!(fs::read(fixture.root.join(caption)).unwrap(), b"user caption");
    assert!(!fixture.root.join(VIDEO_MANIFEST_PATH).exists());
}

#[test]
fn borrowed_map_metadata_and_routing_tiles_use_safe_conflict_paths() {
    type UpdateCase<'a> = (Folder, &'a str, &'a [u8], &'a [u8], &'a str);
    let cases: [UpdateCase<'_>; 2] = [
        (Folder::Maps, "store-share/topographic/catalogue.json", br#"[{"id":"topographic","name":"Old"}]"#,
            br#"[{"id":"topographic","name":"New"}]"#, "store-share/topographic/member.sqlite"),
        (Folder::Regions, "tiles/build/2/000/818/660.gph", b"previous tile", b"updated tile", "tiles/build/2/000/818/661.gph"),
    ];
    for (folder, relative, original, update, companion) in cases {
        let fixture = Fixture::new(folder);
        let catalogue = fixture.open(true);
        let path = fixture.root.join(relative);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, original).unwrap();
        let first = [(relative, original), (companion, b"unchanged companion".as_slice())];
        let transfer = fixture.transfer(&catalogue, 1, &first);
        fixture.install(&catalogue, &transfer, &first).unwrap();
        assert!(catalogue.state.lock().unwrap().group_borrowed_files[&transfer.id].contains(&(folder, relative.into())));
        let second = [(relative, update), (companion, b"unchanged companion".as_slice())];
        let revised = fixture.transfer(&catalogue, 2, &second);
        fixture.install(&catalogue, &revised, &second).unwrap();
        assert_eq!(fs::read(path).unwrap(), original);
        let state = catalogue.state.lock().unwrap();
        let item = &state.items[&transfer.id];
        let actual = item.manifest.files.iter().find(|file| state.component_source_path(&transfer.id, folder, &file.path) == relative).unwrap();
        assert_ne!(actual.path, relative);
        assert_eq!(fs::read(fixture.root.join(&actual.path)).unwrap(), update);
        if folder == Folder::Regions {
            let parent = Path::new(&actual.path).parent().unwrap();
            assert!(fixture.root.join(parent).join("661.gph").is_file());
            assert!(cache_regions::group_package_file(&actual.path).is_some());
        } else {
            assert!(item.manifest.is_dependency(actual));
        }
    }
}

#[test]
fn a_reoffered_identical_rooted_item_reuses_the_released_file() {
    let fixture = Fixture::new(Folder::Models);
    let catalogue = fixture.open(true);
    let files = [("chat.gguf", b"weights".as_slice())];
    let first = fixture.transfer(&catalogue, 1, &files);
    fixture.install(&catalogue, &first, &files).unwrap();
    catalogue.reconcile_group_members(&BTreeMap::new(), BTreeSet::new()).unwrap();
    assert_eq!(catalogue.items(Kind::Models)[&first.id].origin, Origin::Local);
    drop(catalogue);
    let catalogue = fixture.open(true);
    catalogue.reconcile_group_members(&[([9; 16], [(fixture.peer.to_string(), (1, 1))].into())].into(),
        BTreeSet::new()).unwrap();
    let update = fixture.transfer(&catalogue, 2, &files);
    fixture.install(&catalogue, &update, &files).unwrap();
    assert_eq!(fs::read_dir(&fixture.root).unwrap().flatten().filter(|entry| entry.path().is_file()).count(), 1);
    assert!(matches!(catalogue.items(Kind::Models)[&first.id].origin, Origin::Group(_)));
    assert_eq!(catalogue.group_item_for_path(&fixture.root.join("chat.gguf")).unwrap()["item"]["id"], json!(first.id));
}

#[test]
fn borrowed_writer_bytes_are_never_replaced_or_published_as_group_edits() {
    let fixture = Fixture::new(Folder::Maps);
    let path = "store-share/topographic/member.sqlite";
    let local = fixture.root.join(path);
    fs::create_dir_all(local.parent().unwrap()).unwrap();
    fs::write(&local, b"same bytes").unwrap();
    let catalogue = fixture.open(true);
    let first = [(path, b"same bytes".as_slice())];
    let item = fixture.transfer(&catalogue, 1, &first);
    fixture.install(&catalogue, &item, &first).unwrap();
    fs::write(&local, b"user edit before update").unwrap();
    fs::File::open(&local).unwrap().set_modified(SystemTime::now() - Duration::from_secs(60)).unwrap();
    let _ = catalogue.rescan_rooted_groups(&AtomicBool::new(false));
    assert_eq!(catalogue.items(Kind::Maps)[&item.id].manifest.files[0].entry.hash, Hash::new(b"same bytes").to_hex());
    let update = [(path, b"group update".as_slice())];
    let revised = fixture.transfer(&catalogue, 2, &update);
    fixture.install(&catalogue, &revised, &update).unwrap();
    assert_eq!(fs::read(&local).unwrap(), b"user edit before update");
    let placed = fixture.installed_path(&catalogue, &item.id);
    assert_ne!(placed, local);
    assert_eq!(fs::read(&placed).unwrap(), b"group update");
    let linked = catalogue.linked_group_units(Folder::Maps).unwrap();
    assert!(linked.contains(placed.strip_prefix(&fixture.root).unwrap().to_str().unwrap()));
    assert!(!linked.contains(path));
    fs::write(&local, b"user edit after update").unwrap();
    catalogue.rescan_rooted_groups(&AtomicBool::new(false)).unwrap();
    assert_eq!(catalogue.items(Kind::Maps)[&item.id].manifest.files[0].entry.hash, Hash::new(b"group update").to_hex());
}

#[test]
fn writer_names_do_not_merge_publishers_or_take_over_a_copy_kept_after_leaving() {
    let mut fixture = Fixture::new(Folder::Maps);
    let catalogue = fixture.open(true);
    let path = "store-share/topographic/member.sqlite";
    let first = [(path, b"first writer".as_slice())];
    let original = fixture.transfer(&catalogue, 1, &first);
    fixture.install(&catalogue, &original, &first).unwrap();
    let owner = fixture.peer;
    fixture.peer = SecretKey::generate().public();
    let second = [(path, b"second writer".as_slice())];
    let competing = fixture.transfer(&catalogue, 1, &second);
    assert_ne!(original.id, competing.id);
    fixture.install(&catalogue, &competing, &second).unwrap();
    let competing_path = fixture.installed_path(&catalogue, &competing.id);
    assert_ne!(competing_path, fixture.root.join(path));
    assert_eq!(fs::read(fixture.root.join(path)).unwrap(), b"first writer");
    assert_eq!(fs::read(&competing_path).unwrap(), b"second writer");
    let updated = [(path, b"second writer updated".as_slice())];
    let update = fixture.transfer(&catalogue, 2, &updated);
    fixture.install(&catalogue, &update, &updated).unwrap();
    assert_eq!(fixture.installed_path(&catalogue, &update.id), competing_path);
    let other = Circle::group([56; 16], Kind::Maps);
    catalogue.set_selection(other, Selection { enabled: true, items: [(update.id.clone(), true)].into(), ..Default::default() }).unwrap();
    let (_, offer) = catalogue.serving_records(other, true, 0, catalogue.serving_stamp(other).unwrap()).unwrap().remove(0);
    assert_eq!(offer.file.as_ref().unwrap().relative_path, path);
    assert_eq!(catalogue.serving_file(other, &offer.publication, offer.revision, offer.file.as_ref().unwrap()).unwrap().1, competing_path);

    catalogue.reconcile_group_members(&BTreeMap::new(), BTreeSet::new()).unwrap();
    fixture.circle = Circle::group([77; 16], Kind::Maps);
    fixture.peer = owner;
    let rejoined = fixture.transfer(&catalogue, 3, &updated);
    assert_ne!(original.id, rejoined.id);
    fixture.install(&catalogue, &rejoined, &updated).unwrap();
    assert_eq!(fs::read(fixture.root.join(path)).unwrap(), b"first writer");
}

#[test]
fn a_library_update_carries_the_local_search_files_across_the_exchange() {
    let fixture = Fixture::new(Folder::Libraries);
    let catalogue = fixture.open(true);
    let original = [("guide/book.pdf", b"old document".as_slice())];
    let offer = fixture.transfer(&catalogue, 1, &original);
    fixture.install(&catalogue, &offer, &original).unwrap();
    let library = fixture.root.join("guide");
    for name in ["index/segment", "index-snapshots/data", "cache-library.json"] {
        let path = library.join(name);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, name.as_bytes()).unwrap();
    }
    let updated = [("guide/book.pdf", b"new document".as_slice())];
    let offer = fixture.transfer(&catalogue, 2, &updated);
    fixture.install(&catalogue, &offer, &updated).unwrap();
    assert_eq!(fs::read(library.join("book.pdf")).unwrap(), b"new document");
    for name in ["index/segment", "index-snapshots/data", "cache-library.json"] {
        assert_eq!(fs::read(library.join(name)).unwrap(), name.as_bytes());
    }
}

#[test]
fn the_feature_flag_preserves_the_origin_and_keeps_a_pending_install_dormant() {
    let mut fixture = Fixture::new(Folder::Library);
    let catalogue = fixture.open(true);
    let existing = [("ordinary.zim", b"complete".as_slice())];
    let offer = fixture.transfer(&catalogue, 1, &existing);
    fixture.install(&catalogue, &offer, &existing).unwrap();
    let pending = [("pending.zim", b"archive".as_slice()), ("pending.zim.icon.png", b"icon".as_slice())];
    fixture.peer = SecretKey::generate().public();
    let install = fixture.transfer(&catalogue, 2, &pending);
    let marker = fixture.sync.join("fail-group-root-after-rename");
    fs::write(&marker, b"pending.zim.icon.png").unwrap();
    assert!(fixture.install(&catalogue, &install, &pending).is_err());
    drop(catalogue);
    fs::remove_file(marker).unwrap();
    let off = Catalogue::open(&fixture.sync, fixture.local.to_string(), false).0;
    assert!(off.linked_group_units(Folder::Library).unwrap().contains("ordinary.zim"));
    off.configure_root_installs(&[(fixture.folder, fixture.root.clone())].into(), &fixture.space).unwrap();
    assert!(!fixture.root.join("pending.zim").exists());
    assert!(off.state.lock().unwrap().installing.contains_key(&install.id));
    drop(off);
    let _on = fixture.open(false);
    assert!(fixture.root.join("pending.zim").is_file());
}

#[test]
fn a_failed_migration_never_blocks_rescanning_a_healthy_standalone_root() {
    let fixture = Fixture::new(Folder::Models);
    let catalogue = fixture.open(false);
    let files = [("broken.gguf", b"managed bytes".as_slice())];
    let transfer = fixture.transfer(&catalogue, 1, &files);
    fixture.install(&catalogue, &transfer, &files).unwrap();
    let broken = fixture.installed_path(&catalogue, &transfer.id);
    fs::remove_file(&broken).unwrap();
    fs::create_dir(&broken).unwrap();
    catalogue.register_root(Folder::Models, &fixture.root).unwrap();
    catalogue.migrate_root_installs(&fixture.space);
    assert_eq!(catalogue.take_root_notes().len(), 1);
    catalogue.migrate_root_installs(&fixture.space);
    assert!(catalogue.take_root_notes().is_empty(), "an immediate scan must not retry the failed migration");
    drop(catalogue);
    let engine = crate::SyncEngine::open(serde_json::from_value(json!({
        "dir":fixture.sync, "group_exchange":true, "network":false, "reserve_bytes":0,
        "group_inventory_roots":{"models":fixture.root}
    })).unwrap()).unwrap();
    let healthy = fixture.root.join("healthy.gguf");
    fs::write(&healthy, b"untouched linked inventory").unwrap();
    fs::File::open(&healthy).unwrap().set_modified(SystemTime::now() - Duration::from_secs(60)).unwrap();
    let _ = engine.rescan_circle_items();
    assert!(engine.circles().items(Kind::Models).values().any(|item| {
        item.available && item.manifest.files.iter().any(|file| file.path == "healthy.gguf")
    }));
    assert!(engine.test_scan_share("models", &fixture.root).unwrap()["files"]["healthy.gguf"].is_object());
    engine.close();
}

#[test]
fn a_failed_migration_waits_for_its_backoff_after_reopen() {
    let fixture = Fixture::new(Folder::Models);
    let catalogue = fixture.open(false);
    let files = [("broken.gguf", b"managed bytes".as_slice())];
    let transfer = fixture.transfer(&catalogue, 1, &files);
    fixture.install(&catalogue, &transfer, &files).unwrap();
    let broken = fixture.installed_path(&catalogue, &transfer.id);
    fs::remove_file(&broken).unwrap();
    fs::create_dir(&broken).unwrap();
    catalogue.register_root(Folder::Models, &fixture.root).unwrap();
    catalogue.migrate_root_installs(&fixture.space);
    assert_eq!(catalogue.take_root_notes().len(), 1);
    drop(catalogue);
    let catalogue = fixture.open(true);
    assert!(catalogue.take_root_notes().is_empty(), "opening cannot retry a migration before its deadline");
    assert!(!fixture.root.join("broken.gguf").exists());
}

#[test]
fn a_failed_pending_activation_backs_off_without_blocking_inventory() {
    let fixture = Fixture::new(Folder::Library);
    let catalogue = fixture.open(true);
    let files = [("pending.zim", b"archive".as_slice()), ("pending.zim.icon.png", b"icon".as_slice())];
    let pending = fixture.transfer(&catalogue, 1, &files);
    let marker = fixture.sync.join("fail-group-root-after-rename");
    fs::write(&marker, b"pending.zim.icon.png").unwrap();
    assert!(fixture.install(&catalogue, &pending, &files).is_err());
    catalogue.recover_root_installs();
    assert_eq!(catalogue.take_root_notes().len(), 1);
    catalogue.recover_root_installs();
    assert!(catalogue.take_root_notes().is_empty());
    let healthy = fixture.root.join("healthy.zim");
    fs::write(&healthy, b"healthy").unwrap();
    fs::File::open(&healthy).unwrap().set_modified(SystemTime::now() - Duration::from_secs(60)).unwrap();
    catalogue.rescan(&BTreeSet::new(), &BTreeMap::new(), &AtomicBool::new(false), |_| Index::default()).unwrap();
    assert!(catalogue.items(Kind::Library).values().any(|item| {
        item.available && item.manifest.files.iter().any(|file| file.path == "healthy.zim")
    }));
    assert!(catalogue.state.lock().unwrap().installing.contains_key(&pending.id));
}

#[test]
fn restoring_after_a_peer_delete_keeps_the_linked_origin_block() {
    let fixture = Fixture::new(Folder::Models);
    let catalogue = fixture.open(true);
    let files = [("chat.gguf", b"weights".as_slice())];
    let transfer = fixture.transfer(&catalogue, 1, &files);
    fixture.install(&catalogue, &transfer, &files).unwrap();
    let key = token();
    let target = transfer.offer.first().publication.clone();
    let mut delete = Record::delete(Publication { publisher: fixture.peer.to_string(), item_id: key.clone() }, 2);
    let stamp = ChangeStamp { at: now_ms(), author: fixture.peer.to_string() };
    delete.change = Some(stamp.clone());
    delete.deletion = Some(Deletion { id: key.clone(), circle: fixture.circle, expires_at: now_ms() + 1_000_000, target: target.clone() });
    catalogue.change(|state| {
        let scope = state.get_or_insert(fixture.circle);
        scope.deletes.insert(target.key(), stamp);
        scope.incoming.clear();
        catalogue.queue_recovery(state, &transfer.id, &delete, DeleteActor {
            member: "Peer".into(), group: "Fixture".into(),
        }, transfer.generation, (1, 1));
        Ok(())
    }).unwrap();
    let verified = catalogue.verify_group_hold(&key, transfer.generation, &BTreeMap::new(), &[]).unwrap().unwrap();
    catalogue.commit_group_hold(verified, &BTreeMap::new()).unwrap();
    assert_eq!(catalogue.restore_held(&key, now_ms(), &BTreeMap::new(), true).unwrap()["ok"], true);
    assert!(matches!(catalogue.items(Kind::Models)[&transfer.id].origin, Origin::Group(_)));
    assert!(catalogue.linked_group_units(Folder::Models).unwrap().contains("chat.gguf"));
}

#[test]
fn a_group_restore_blocks_linked_before_the_catalogue_commit() {
    let fixture = Fixture::new(Folder::Models);
    let catalogue = fixture.open(true);
    catalogue.set_selection(fixture.circle, Selection { enabled: true, ..Default::default() }).unwrap();
    let path = fixture.root.join("local.gguf");
    fs::write(&path, b"local model").unwrap();
    fs::File::open(&path).unwrap().set_modified(SystemTime::now() - Duration::from_secs(60)).unwrap();
    catalogue.rescan(&BTreeSet::new(), &BTreeMap::new(), &AtomicBool::new(false), |_| Index::default()).unwrap();
    let ids = catalogue.items(Kind::Models);
    let (id, item) = ids.iter().next().unwrap();
    assert_eq!(item.origin, Origin::Local);
    let groups = [([9; 16], "Fixture".to_owned())].into();
    let plan = catalogue.prepare_local_group_delete(id, &groups, "Local".into(), &BTreeMap::new()).unwrap();
    let verified = catalogue.verify_local_group_delete(plan).unwrap();
    let held = catalogue.commit_local_group_delete(verified, &groups, &BTreeMap::new()).unwrap().unwrap();
    let stop = fixture.sync.join("fail-group-root-restore");
    fs::write(&stop, b"").unwrap();
    assert!(catalogue.restore_held(&held.key(), now_ms(), &BTreeMap::new(), true).is_err());
    assert!(path.is_file());
    assert!(catalogue.linked_group_units(Folder::Models).unwrap().contains("local.gguf"));
    fs::remove_file(stop).unwrap();
    assert_eq!(catalogue.restore_held(&held.key(), now_ms(), &BTreeMap::new(), true).unwrap()["ok"], true);
    assert_eq!(catalogue.items(Kind::Models)[id].origin, Origin::Local);
    assert!(!catalogue.state.lock().unwrap().rooted_group_items.contains(id));
    assert!(!catalogue.linked_group_units(Folder::Models).is_some_and(|paths| paths.contains("local.gguf")));
}

#[test]
fn another_circle_can_serve_a_rooted_model_immediately_after_install() {
    let fixture = Fixture::new(Folder::Models);
    let catalogue = fixture.open(true);
    let files = [("chat.gguf", b"weights".as_slice())];
    let transfer = fixture.transfer(&catalogue, 1, &files);
    fixture.install(&catalogue, &transfer, &files).unwrap();
    let other = Circle::group([55; 16], Kind::Models);
    catalogue.set_selection(other, Selection { enabled: true, items: [(transfer.id, true)].into(), ..Default::default() }).unwrap();
    let (_, record) = catalogue.serving_records(other, true, 0, catalogue.serving_stamp(other).unwrap()).unwrap().remove(0);
    let (_, path) = catalogue.serving_file(other, &record.publication, record.revision, record.file.as_ref().unwrap()).unwrap();
    assert_eq!(fs::read(path).unwrap(), b"weights");
}

#[test]
fn retirement_clears_root_origin_without_moving_the_file() {
    for cause in ["leave", "removed publisher", "kind off"] {
        let fixture = Fixture::new(Folder::Models);
        let catalogue = fixture.open(true);
        let files = [("chat.gguf", &b"weights"[..])];
        let transfer = fixture.transfer(&catalogue, 1, &files);
        fixture.install(&catalogue, &transfer, &files).unwrap();
        assert!(matches!(catalogue.items(Kind::Models)[&transfer.id].origin, Origin::Group(_)));
        match cause {
            "leave" => catalogue.reconcile_group_members(&BTreeMap::new(), BTreeSet::new()).unwrap(),
            "removed publisher" => catalogue.reconcile_group_members(&[([9; 16], BTreeMap::new())].into(), BTreeSet::new()).unwrap(),
            _ => catalogue.set_selection(fixture.circle, Selection::default()).unwrap(),
        }
        assert_eq!(catalogue.items(Kind::Models)[&transfer.id].origin, Origin::Local, "{cause}");
        assert_eq!(catalogue.group_item_for_path(&fixture.root.join("chat.gguf")).unwrap()["item"]["active_circles"], json!([]));
        assert_eq!(fs::read(fixture.root.join("chat.gguf")).unwrap(), b"weights");
        assert!(!catalogue.state.lock().unwrap().rooted_group_items.contains(&transfer.id), "{cause}");
        fs::remove_file(fixture.root.join("chat.gguf")).unwrap();
        fs::create_dir(fixture.root.join("chat.gguf")).unwrap();
        catalogue.rescan_rooted_groups(&AtomicBool::new(false)).unwrap();
        assert!(!catalogue.state.lock().unwrap().root_issues.contains_key(&transfer.id), "{cause}");
    }
}

#[test]
fn a_rooted_hold_restores_to_an_unused_stable_name() {
    let fixture = Fixture::new(Folder::Models);
    let catalogue = fixture.open(true);
    let files = [("chat.gguf", &b"weights"[..])];
    let transfer = fixture.transfer(&catalogue, 1, &files);
    fixture.install(&catalogue, &transfer, &files).unwrap();
    let groups = [([9; 16], "Fixture group".to_owned())].into();
    let delete = catalogue.prepare_local_group_delete(&transfer.id, &groups, "Local".into(), &BTreeMap::new()).unwrap();
    let verified = catalogue.verify_local_group_delete(delete).unwrap();
    let hold = catalogue.commit_local_group_delete(verified, &groups, &BTreeMap::new()).unwrap().unwrap();
    let path = fixture.root.join("chat.gguf");
    assert!(!path.exists());
    fs::write(&path, b"other model").unwrap();
    let stop = fixture.sync.join("fail-group-root-restore");
    fs::write(&stop, b"").unwrap();
    assert!(catalogue.restore_held(&hold.key(), now_ms(), &BTreeMap::new(), true).unwrap_err().to_string().starts_with("test:"));
    let protected = catalogue.pending_linked_paths(Folder::Models, &fixture.root);
    let name = protected.iter().next().unwrap();
    assert_eq!(protected.len(), 1);
    assert_ne!(name, "chat.gguf");
    assert!(catalogue.linked_group_units(Folder::Models).unwrap().contains(name));
    assert_eq!(fs::read(fixture.root.join(name)).unwrap(), b"weights");
    drop(catalogue);
    let catalogue = fixture.open(false);
    assert!(catalogue.linked_group_units(Folder::Models).unwrap().contains(name));
    fs::remove_file(stop).unwrap();
    let restored = catalogue.restore_held(&hold.key(), now_ms(), &BTreeMap::new(), true).unwrap();
    assert_eq!(restored["ok"], true, "{restored}");
    let restored_path = fixture.installed_path(&catalogue, &transfer.id);
    assert_ne!(restored_path, path);
    assert_eq!(fs::read(&restored_path).unwrap(), b"weights");
    assert_eq!(fs::read(path).unwrap(), b"other model");
    assert_eq!(catalogue.group_item_for_path(&restored_path).unwrap()["item"]["id"], json!(transfer.id));
}
