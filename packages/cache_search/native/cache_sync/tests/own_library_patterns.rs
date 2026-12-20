//! The libraries share's not-shared patterns for a person's own library (app/lib/sharing/share_rules.dart kLibraryNotShared):
//! what My books keeps to each device (its shard and lists, made from its packs) and what still syncs (packs, PDFs, settings).
//! The app's list is copied here; app/test/sharing_items_test.dart checks the app's side is this list.

use cache_sync::excluded;

#[cfg(any(target_os = "linux", target_os = "android"))]
mod common;
#[cfg(any(target_os = "linux", target_os = "android"))]
#[path = "support/group_serving.rs"]
mod scoped;

fn patterns() -> Vec<String> {
    ["*/index", "*/index-snapshots", "my-books*/shard*", "my-books*/copies.jsonl", "my-books*/documents.tsv", "my-books*/SHA256SUMS"].iter().map(|s| s.to_string()).collect()
}

#[test]
fn an_own_librarys_shard_and_lists_stay_on_each_device() {
    let p = patterns();
    for rel in [
        "my-books/shard",
        "my-books/shard/segments/f43b/payload_storage/page_0.dat",
        "my-books/shard.cs-stage/edge_config.json",
        "my-books/copies.jsonl",
        "my-books/documents.tsv",
        "my-books/SHA256SUMS",
        "my-books-2/shard/edge_config.json",
        "my-books-mhz3k1/copies.jsonl",
        "my-books/index/meta.json",
    ] {
        assert!(excluded(&p, rel), "{rel} stays on each device");
    }
}

#[test]
fn its_packs_pdfs_and_settings_still_sync_and_other_libraries_are_as_before() {
    let p = patterns();
    for rel in [
        "my-books/packs/f425a9ef@1.cdoc",
        "my-books/bookshelf/f425a9ef.pdf",
        "my-books/cache-library.json",
        "my-books/copies (conflict, A, 2026-11-14 1929 UTC).jsonl",
        "first-aid/shard/segments/a/vector_storage/vectors/chunk_0.mmap",
        "first-aid/copies.jsonl",
        "first-aid/documents.tsv",
        "first-aid/SHA256SUMS",
        "library-my-books-a1b2c3/shard/edge_config.json",
    ] {
        assert!(!excluded(&p, rel), "{rel} syncs");
    }
}

#[cfg(any(target_os = "linux", target_os = "android"))]
#[test]
fn group_own_library_preserves_local_derivatives_and_groups_icons_models_and_captions() {
    use cache_sync::circles::{Folder, Kind};
    use serde_json::json;
    let tmp = tempfile::tempdir().unwrap();
    let hub = common::hub();
    let a = scoped::auto_engine(&tmp.path().join("a"), "Content A", &hub);
    let b = scoped::auto_engine(&tmp.path().join("b"), "Content B", &hub);
    let group = scoped::group(&a, "Content");
    scoped::join(&a, &b, group, false);
    let libraries = tmp.path().join("libraries");
    let videos = tmp.path().join("videos");
    let models = tmp.path().join("models");
    let indexes = tmp.path().join("indexes");
    for path in ["shard/data", "shard-stage/data", "index/work", "copies.jsonl", "documents.tsv", "SHA256SUMS"] {
        scoped::put(&libraries.join("my-books").join(path), b"local derivative");
    }
    for path in ["bookshelf/book.pdf", "packs/book.cdoc", "icon.png"] {
        scoped::put(&libraries.join("my-books").join(path), b"portable");
    }
    scoped::put(&libraries.join("my-books/cache-library.json"), br#"{"library_id":"own","version":"v5","own":true}"#);
    let embedded = scoped::seal_index(&libraries.join("my-books/published-keywords"), "library", "own@v5", "b1", b"sealed index");
    let video = "downloads/video.example/u1";
    scoped::put(&videos.join(video).join("manifest.json"), br#"{"instance":"video.example","uuid":"u1","file":"video.mp4","captions":[{"file":"captions-en.vtt"}]}"#);
    scoped::put(&videos.join(video).join("video.mp4"), b"video");
    scoped::put(&videos.join(video).join("captions-en.vtt"), b"captions");
    scoped::put(&videos.join(video).join("captions-fr.vtt.part"), b"partial");
    let captions = scoped::seal_index(&indexes, "captions", "video.example/u1", "b1", b"captions index");
    scoped::put(&models.join("chat.gguf"), b"chat model");
    scoped::put(&models.join("search.gguf"), b"search model");
    for (folder, kind, root) in [
        (Folder::Libraries, Kind::Library, &libraries),
        (Folder::Videos, Kind::Videos, &videos),
        (Folder::Models, Kind::Models, &models),
    ] {
        a.register_circle_root(folder, root).unwrap();
        let request = scoped::scope(&a, group, kind);
        scoped::enable(&a, request);
        scoped::enable(&b, request);
    }
    common::call(&a, "group_set_package_indexes", json!({"path":indexes,"sources":[
        {"folder":"videos","unit":video,"kind":"captions","source_id":"video.example/u1","build_id":"b1"}
    ],"rejected":[]}));
    scoped::negotiate(&a, &b, group);
    let installed = |kind, folder, path: &str| scoped::installed(&b, kind, folder, path);
    let embedded = format!("my-books/published-keywords/{embedded}/manifest.json");
    common::wait("the library, models, and video with its captions", 90, || {
        installed(Kind::Library, Folder::Libraries, &embedded).len() == 1
            && installed(Kind::Models, Folder::Models, "search.gguf").len() == 1
            && installed(Kind::Videos, Folder::Indexes, &format!("{captions}/manifest.json")).len() == 1
    });
    for path in ["shard/data", "shard-stage/data", "index/work", "copies.jsonl", "documents.tsv", "SHA256SUMS"] {
        assert!(installed(Kind::Library, Folder::Libraries, &format!("my-books/{path}")).is_empty(), "{path}");
    }
    for path in ["bookshelf/book.pdf", "packs/book.cdoc", "icon.png", "cache-library.json"] {
        assert_eq!(installed(Kind::Library, Folder::Libraries, &format!("my-books/{path}")).len(), 1, "{path}");
    }
    assert_eq!(installed(Kind::Models, Folder::Models, "chat.gguf").len(), 1);
    assert!(b.circles().items(Kind::Models).values().all(|item| item.manifest.package_dependencies().next().is_none()));
    assert_eq!(installed(Kind::Videos, Folder::Videos, &format!("{video}/captions-en.vtt")).len(), 1);
    assert!(installed(Kind::Videos, Folder::Videos, &format!("{video}/captions-fr.vtt.part")).is_empty());
    a.close();
    b.close();
}
