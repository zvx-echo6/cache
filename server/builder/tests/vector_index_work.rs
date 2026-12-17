//! The work shard a server's ingest publishes is saved with its vector index (HNSW) once it is past Qdrant's threshold (see
//! vector_index.rs).

use cache_builder::embed::{fake_vector, DIMS};
use cache_builder::incremental::{publish_copy, WorkShard};
use cache_builder::pack::{Chunker, EmbeddingInfo, Header, Pack, PackPiece, Source, Tool, PACK_FORMAT};
use serde_json::Value;
use std::path::Path;

fn piece(index: u32, text: &str) -> PackPiece {
    PackPiece {
        index,
        text: text.into(),
        page: (index + 1).to_string(),
        pdf_page: Some(index + 1),
        page_end: None,
        pdf_page_end: None,
        heading_path: vec![],
        vector: fake_vector(text),
    }
}

fn pieces(doc: &str, n: u32) -> Vec<PackPiece> {
    (0..n).map(|i| piece(i, &format!("{doc} passage {i} about water, shelter and fire"))).collect()
}

/// Each segment's vector index type and point count, from its segment.json.
fn segment_indexes(shard: &Path) -> Vec<String> {
    let mut out = vec![];
    for e in std::fs::read_dir(shard.join("segments")).unwrap() {
        let seg = e.unwrap().path();
        let Ok(text) = std::fs::read_to_string(seg.join("segment.json")) else { continue };
        let v: Value = serde_json::from_str(&text).unwrap();
        out.push(v["config"]["vector_data"][""]["index"]["type"].as_str().unwrap_or("?").to_string());
    }
    out.sort();
    out
}

fn pack(id: &str, n: u32) -> Pack {
    let pieces = pieces(id, n);
    Pack {
        header: Header {
            cdoc: PACK_FORMAT,
            doc_id: id.into(),
            doc_version: 1,
            title: format!("Pack {id}"),
            source: Source { blake3: "cd".repeat(32), size: 1, file_name: "x.pdf".into(), https: None },
            extractor: Tool { name: "mupdf".into(), version: "0".into(), layout_version: None },
            chunker: Chunker { version: 1, target_words: 200, max_words: 300 },
            embedding: EmbeddingInfo { embedder: "fake-hash-v1".into(), dims: DIMS },
            created_at: "2026-11-01T00:00:00Z".into(),
            page_count: n as usize,
            ocr_pages: vec![],
            text_source_ocr_pages: vec![],
            pieces: pieces.len(),
            division: None,
            book: None,
            samebook: None,
        },
        pieces,
    }
}

#[test]
fn a_work_shard_optimized_before_publishing_has_its_vector_index() {
    let tmp = tempfile::tempdir().unwrap();
    let work = tmp.path().join("work");
    {
        let w = WorkShard::open(&work).unwrap();
        for d in 0..30 {
            w.upsert_pack(&pack(&format!("w{d:04}"), 100)).unwrap();
        }
        w.flush().unwrap();
        // the way a server's ingest has always left it: one plain segment
        assert!(!segment_indexes(&work).iter().any(|k| k == "hnsw"));
        w.optimize().unwrap();
        w.flush().unwrap();
    }
    let published = tmp.path().join("published");
    assert_eq!(publish_copy(&work, &published).unwrap(), 3000, "points");
    let kinds = segment_indexes(&published);
    assert!(kinds.iter().any(|k| k == "hnsw"), "the published copy has the vector index: {kinds:?}");
    // more books after it go on in the same work shard
    {
        let w = WorkShard::open(&work).unwrap();
        w.upsert_pack(&pack("w9999", 3)).unwrap();
        w.optimize().unwrap();
        w.flush().unwrap();
    }
    let next = tmp.path().join("published-next");
    assert_eq!(publish_copy(&work, &next).unwrap(), 3003);
    assert!(segment_indexes(&next).iter().any(|k| k == "hnsw"));
    assert_eq!(cache_search::libadd::check_library(&published, None).unwrap()["docs"], 3000);
}

#[test]
fn publication_work_child() {
    let Some(work) = std::env::var_os("CACHE_TEST_WORK_SHARD") else { return };
    let work = std::path::PathBuf::from(work);
    if let Some(copy) = std::env::var_os("CACHE_TEST_PUBLICATION_COPY") {
        publish_copy(&work, Path::new(&copy)).unwrap();
    } else {
        let w = WorkShard::open(&work).unwrap();
        w.optimize().unwrap();
        w.flush().unwrap();
    }
}

#[cfg(target_os = "linux")]
fn interrupt_when(mut child: std::process::Child, ready: impl Fn() -> bool) {
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(20);
    loop {
        if let Some(status) = child.try_wait().unwrap() {
            panic!("publication child exited before the cut: {status}");
        }
        if ready() {
            break;
        }
        if std::time::Instant::now() >= deadline {
            child.kill().unwrap();
            child.wait().unwrap();
            panic!("publication child did not reach the cut");
        }
        std::thread::sleep(std::time::Duration::from_millis(1));
    }
    child.kill().unwrap();
    let status = child.wait().unwrap();
    use std::os::unix::process::ExitStatusExt;
    assert_eq!(status.signal(), Some(9));
}

#[cfg(target_os = "linux")]
#[test]
fn killing_optimization_and_a_partial_copy_leaves_the_previous_shard_readable() {
    let tmp = tempfile::tempdir().unwrap();
    let work = tmp.path().join("work");
    let old = tmp.path().join("published");
    let partial = tmp.path().join("partial");
    {
        let w = WorkShard::open(&work).unwrap();
        w.upsert_pack(&pack("w0000", 100)).unwrap();
        w.flush().unwrap();
    }
    assert_eq!(publish_copy(&work, &old).unwrap(), 100);
    {
        let w = WorkShard::open(&work).unwrap();
        for d in 1..40 {
            w.upsert_pack(&pack(&format!("w{d:04}"), 100)).unwrap();
        }
        w.flush().unwrap();
    }
    let child = || {
        let mut cmd = std::process::Command::new(std::env::current_exe().unwrap());
        cmd.args(["--exact", "publication_work_child", "--nocapture"]).env("CACHE_TEST_WORK_SHARD", &work);
        cmd
    };
    interrupt_when(child().spawn().unwrap(), || {
        // Edge builds the new segment here while the current segment remains open.
        std::fs::read_dir(work.join("temp_segments")).is_ok_and(|mut files| files.next().is_some())
    });
    assert_eq!(cache_search::libadd::check_library(&old, None).unwrap()["docs"], 100);
    {
        let w = WorkShard::open(&work).unwrap();
        w.optimize().unwrap();
        w.flush().unwrap();
    }
    interrupt_when(child().env("CACHE_TEST_PUBLICATION_COPY", &partial).spawn().unwrap(), || partial.is_dir());
    assert_eq!(cache_search::libadd::check_library(&old, None).unwrap()["docs"], 100);
    assert_eq!(publish_copy(&work, &tmp.path().join("retry")).unwrap(), 4000);
}
