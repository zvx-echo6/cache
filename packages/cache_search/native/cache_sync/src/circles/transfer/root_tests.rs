use super::*;
use crate::{
    group_serving::{Component, ScopedFile},
    group_sync::{Request, RosterHead},
    space::Ledger,
};
use cache_store::keys::SecretKey;
use serde_json::{json, Value};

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
                component: Component::try_from(self.folder).unwrap(), relative_path: (*path).into(),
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
        let files = [(path, &b"complete"[..])];
        let transfer = fixture.transfer(&catalogue, 1, &files);
        let before = fixture.snapshot(&catalogue);
        fixture.install(&catalogue, &transfer, &files).unwrap();
        let expected = fixture.root.join(path);
        assert_eq!(fs::read(&expected).unwrap(), b"complete");
        assert_eq!(fixture.installed_path(&catalogue, &transfer.id), expected);
        assert_eq!(catalogue.group_item_for_path(&expected).unwrap()["item"]["id"], json!(transfer.id));
        let snapshot = fixture.snapshot(&catalogue);
        assert_eq!(snapshot["inventory"][0]["files"][0]["path"], json!(expected));
        let delta = catalogue.group_changes_since(before["epoch"].as_str().unwrap(), before["cursor"].as_u64().unwrap());
        assert!(delta["changes"].as_array().unwrap().iter().any(|change| {
            change["type"] == "install" && change["id"] == json!(transfer.id) && change["files"][0]["path"] == json!(expected)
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
        let old = paths.map(|path| (path, &b"old"[..]));
        let transfer = fixture.transfer(&catalogue, 1, &old);
        fixture.install(&catalogue, &transfer, &old).unwrap();
        let new = paths.map(|path| (path, &b"new"[..]));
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
    let old = [(relative, &b"old"[..])];
    let transfer = fixture.transfer(&catalogue, 1, &old);
    fixture.install(&catalogue, &transfer, &old).unwrap();
    let new = [(relative, &b"new"[..])];
    let update = fixture.transfer(&catalogue, 2, &new);
    let stop = fixture.sync.join("fail-group-root-after-rename");
    fs::write(&stop, b"").unwrap();
    assert!(fixture.install(&catalogue, &update, &new).unwrap_err().to_string().starts_with("test:"));
    let stage = fs::read_dir(fixture.root.join(ROOT_STAGING)).unwrap().next().unwrap().unwrap().path();
    fs::write(stage.join("videos/downloads/site/video/local.vtt"), b"local captions").unwrap();
    drop(catalogue);
    fs::remove_file(stop).unwrap();
    let catalogue = Catalogue::open(&fixture.sync, fixture.local.to_string(), true).0;
    let error = catalogue.configure_root_installs(&[(fixture.folder, fixture.root.clone())].into(), &fixture.space).unwrap_err();
    assert!(error.to_string().contains("kept the local unit"), "{error:#}");
    assert_eq!(fs::read(fixture.root.join(relative)).unwrap(), b"old");
    assert_eq!(fs::read(fixture.root.join("downloads/site/video/local.vtt")).unwrap(), b"local captions");
    assert!(catalogue.state.lock().unwrap().installing.is_empty());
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
    assert!(catalogue.migrate_root_installs(&fixture.space).unwrap_err().to_string().starts_with("test:"));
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
fn packages_that_cross_a_rename_boundary_keep_one_complete_managed_copy() {
    for (folder, files) in [
        (Folder::Library, [("guide.zim", &b"archive"[..]), ("guide.zim.icon.png", &b"icon"[..])]),
        (Folder::Regions, [("regions-share/member.json", &b"region"[..]), ("tiles/build/tile", &b"tile"[..])]),
    ] {
        let fixture = Fixture::new(folder);
        let catalogue = fixture.open(true);
        let transfer = fixture.transfer(&catalogue, 1, &files);
        fixture.install(&catalogue, &transfer, &files).unwrap();
        catalogue.migrate_root_installs(&fixture.space).unwrap();
        for (path, bytes) in files {
            let managed = catalogue.file_path(&transfer.id, folder, path).unwrap();
            assert!(managed.starts_with(fixture.sync.join(PRIVATE_ITEMS)));
            assert_eq!(fs::read(managed).unwrap(), bytes);
            assert!(!fixture.root.join(path).exists());
        }
    }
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
    assert!(catalogue.restore_held(&hold.key(), now_ms(), &BTreeMap::new()).unwrap_err().to_string().starts_with("test:"));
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
    let restored = catalogue.restore_held(&hold.key(), now_ms(), &BTreeMap::new()).unwrap();
    assert_eq!(restored["ok"], true, "{restored}");
    let restored_path = fixture.installed_path(&catalogue, &transfer.id);
    assert_ne!(restored_path, path);
    assert_eq!(fs::read(&restored_path).unwrap(), b"weights");
    assert_eq!(fs::read(path).unwrap(), b"other model");
    assert_eq!(catalogue.group_item_for_path(&restored_path).unwrap()["item"]["id"], json!(transfer.id));
}
