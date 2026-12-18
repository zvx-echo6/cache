//! Reader fixtures produced by the same catalogue migration used for old group installs.

use cache_sync::{
    circles::{Circle, Folder, GroupPublication, Kind, Manifest, ManifestFile, Selection},
    index::{Entry, Ver},
    SyncEngine,
};
use serde_json::json;
use std::{fs, path::Path};

pub(crate) fn migrate_group_fixture(data: &Path, root: &Path, folder: Folder, files: &[(&str, &[u8])]) {
    fs::create_dir_all(root).unwrap();
    let cfg = serde_json::from_value(json!({
        "dir":data.join("sync"), "group_exchange":true, "rns_interfaces":{},
        "group_inventory_roots":{(folder.name()):root}, "interval_secs":3600,
    })).unwrap();
    let engine = SyncEngine::open(cfg).unwrap();
    let catalogue = engine.circles();
    let kind = match folder {
        Folder::Models => Kind::Models,
        Folder::Videos => Kind::Videos,
        _ => panic!("unsupported server reader fixture"),
    };
    let circle = Circle::group([33; 16], kind);
    catalogue.set_selection(circle, Selection { enabled: true, ..Default::default() }).unwrap();
    let stage = catalogue.begin_import().unwrap();
    let files = files.iter().map(|(relative, bytes)| {
        let path = stage.path().join(folder.name()).join(relative);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, bytes).unwrap();
        ManifestFile { folder, path: (*relative).into(), entry: Entry {
            hash: blake3::hash(bytes).to_hex().to_string(), size: bytes.len() as u64,
            deleted: false, ver: Ver { at: 1, by: "fixture".into() }, hist: Vec::new(), ctr: 0,
        }}
    }).collect();
    let id = catalogue.admit_group_item(stage, GroupPublication {
        circle, publisher: "fixture".into(), item: "reader-fixture".into(),
    }, Manifest { files, ..Default::default() }).unwrap();
    engine.register_circle_root(folder, root).unwrap();
    engine.rescan_circle_items().unwrap();
    for file in &catalogue.items(circle.kind)[&id].manifest.files {
        assert_eq!(catalogue.file_path(&id, folder, &file.path).unwrap(), root.join(&file.path));
    }
    engine.close();
}
