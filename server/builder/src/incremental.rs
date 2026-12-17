//! Changing a built library one document at a time. The library keeps its own read-write copy of the shard (the "work shard"),
//! which the core never opens; a document's pieces are upserted into it, or deleted from it by their point ids
//! (`UUIDv5(doc_id:doc_version:index)`, so a delete needs no filter and repeating either operation changes nothing).
//! [`publish_copy`] then makes a finished copy of the work shard for the caller to swap into the library the core reads.
//!
//! Nothing here touches a shard the core has open: the caller owns the swap (see the server's `build` module).

use crate::embed::DIMS;
use crate::error::{Error, Result};
use crate::library::{payload_of, point_uuid};
use crate::pack::Pack;
use edge::{Distance, EdgeConfig, EdgeShard, EdgeShardRead, EdgeVectorParamsBuilder, PointId, PointInsertOperations, PointOperations, PointStruct, ScrollRequest, UpdateOperation, WithPayloadInterface, WithVector};
use std::collections::BTreeMap;
use std::path::Path;
pub use cache_search::idxsnap::PUBLISHED_KEYWORDS;
pub use cache_search::libupdate::{available_bytes, margin_for};

/// The text of a library's `cache-library.json` (pretty JSON and a final newline).
pub fn library_settings_json(id: &str, title: &str, version: &str) -> String {
    serde_json::to_string_pretty(&crate::library::library_settings(id, title, version)).unwrap_or_default() + "\n"
}

/// A read-write shard for upserting and deleting pieces.
pub struct WorkShard {
    shard: EdgeShard,
}

impl WorkShard {
    /// Open the shard in `dir`, or make an empty one (one unnamed 1024-dimension Cosine vector, no write-ahead log) when there is
    /// none yet.
    pub fn open(dir: &Path) -> Result<WorkShard> {
        cache_search::library::ensure_init();
        let shard = if dir.join("segments").is_dir() {
            EdgeShard::load(dir, None).map_err(|e| Error::ctx("opening the work shard", e))?
        } else {
            std::fs::create_dir_all(dir).map_err(|e| Error::ctx(&format!("creating {}", dir.display()), e))?;
            let cfg = EdgeConfig::builder().vector("", EdgeVectorParamsBuilder::new(DIMS, Distance::Cosine).build()).wal_enabled(false).build();
            EdgeShard::new(dir, cfg).map_err(|e| Error::ctx("making the work shard", e))?
        };
        Ok(WorkShard { shard })
    }

    fn update(&self, op: PointOperations, what: &str) -> Result<()> {
        self.shard.update(UpdateOperation::PointOperation(op)).map_err(|e| Error::ctx(what, e))
    }

    /// Add (or overwrite) every piece of a pack.
    pub fn upsert_pack(&self, pack: &Pack) -> Result<usize> {
        let mut batch = Vec::new();
        let mut total = 0usize;
        for (i, p) in pack.pieces.iter().enumerate() {
            let id = PointId::Uuid(point_uuid(&pack.header.doc_id, pack.header.doc_version, p.index));
            batch.push(PointStruct::new(id, p.vector.clone(), payload_of(pack, i)).0);
            total += 1;
            if batch.len() >= 256 {
                self.update(PointOperations::UpsertPoints(PointInsertOperations::PointsList(std::mem::take(&mut batch))), "adding points")?;
            }
        }
        if !batch.is_empty() {
            self.update(PointOperations::UpsertPoints(PointInsertOperations::PointsList(batch)), "adding points")?;
        }
        Ok(total)
    }

    /// Delete the pieces `0..pieces` of one version of a document.
    pub fn delete_doc(&self, doc_id: &str, doc_version: u32, pieces: usize) -> Result<()> {
        let ids: Vec<PointId> = (0..pieces as u32).map(|i| PointId::Uuid(point_uuid(doc_id, doc_version, i))).collect();
        self.delete_points(&ids)
    }

    fn delete_points(&self, ids: &[PointId]) -> Result<()> {
        for chunk in ids.chunks(1024) {
            self.update(PointOperations::DeletePoints { ids: chunk.to_vec() }, "deleting points")?;
        }
        Ok(())
    }

    /// A process can stop after flushing a new pack's points but before the
    /// book metadata commits it. Keep the metadata's version of each book.
    pub fn retain_document_versions(&self, committed: &BTreeMap<&str, u32>) -> Result<()> {
        let fields = WithPayloadInterface::Fields(vec!["doc_id".parse().expect("doc_id field"), "doc_version".parse().expect("doc_version field")]);
        let mut offset = None;
        let mut discard = Vec::new();
        loop {
            let mut request = ScrollRequest::new();
            request.limit = Some(1024);
            request.offset = offset;
            request.with_payload = Some(fields.clone());
            request.with_vector = WithVector::Bool(false);
            let (points, next) = EdgeShardRead::scroll(&self.shard, request).map_err(|e| Error::ctx("checking work-shard versions", e))?;
            for point in points {
                let Some(payload) = point.payload else { return Err(Error::new("a working passage has no document identity")) };
                let id = payload.0.get("doc_id").and_then(serde_json::Value::as_str).ok_or_else(|| Error::new("a working passage has no document ID"))?;
                let version = payload.0.get("doc_version").and_then(serde_json::Value::as_u64).and_then(|n| u32::try_from(n).ok())
                    .ok_or_else(|| Error::new("a working passage has no document version"))?;
                if committed.get(id) != Some(&version) {
                    discard.push(point.id);
                }
            }
            let Some(next) = next else { break };
            offset = Some(next);
        }
        self.delete_points(&discard)?;
        self.flush()
    }

    /// A working shard is usable after a crash only if it contains every
    /// committed point identity and no point from an incomplete write.
    pub fn matches_documents(&self, expected: &BTreeMap<&str, (u32, u32, &str)>) -> Result<bool> {
        let fields = ["doc_id", "doc_version", "piece", "source_blake3"]
            .into_iter().map(|field| field.parse().expect("point payload field")).collect();
        let fields = WithPayloadInterface::Fields(fields);
        let mut offset = None;
        let mut total = 0u64;
        loop {
            let mut request = ScrollRequest::new();
            request.limit = Some(1024);
            request.offset = offset;
            request.with_payload = Some(fields.clone());
            request.with_vector = WithVector::Bool(false);
            let (points, next) = EdgeShardRead::scroll(&self.shard, request)
                .map_err(|e| Error::ctx("checking the working passages", e))?;
            total += points.len() as u64;
            for point in points {
                let Some(payload) = point.payload else { return Ok(false) };
                let payload = payload.0;
                let (Some(doc), Some(piece)) = (
                    payload.get("doc_id").and_then(serde_json::Value::as_str),
                    payload.get("piece").and_then(serde_json::Value::as_u64).and_then(|n| u32::try_from(n).ok()),
                ) else { return Ok(false) };
                let Some(&(version, pieces, hash)) = expected.get(doc) else { return Ok(false) };
                if piece >= pieces
                    || payload.get("doc_version").and_then(serde_json::Value::as_u64) != Some(u64::from(version))
                    || payload.get("source_blake3").and_then(serde_json::Value::as_str) != Some(hash)
                    || point.id != PointId::Uuid(point_uuid(doc, version, piece))
                {
                    return Ok(false);
                }
            }
            let Some(next) = next else { break };
            offset = Some(next);
        }
        Ok(total == expected.values().map(|(_, pieces, _)| u64::from(*pieces)).sum::<u64>())
    }

    pub fn flush(&self) -> Result<()> {
        self.shard.flush().map_err(|e| Error::ctx("flushing the work shard", e))
    }

    /// Build the vector index (HNSW) of every segment big enough to need one, and vacuum deleted points. Qdrant Edge never does
    /// it by itself, and without it a meaning search reads every vector. Already indexed segments are left as they are.
    pub fn optimize(&self) -> Result<()> {
        let t = std::time::Instant::now();
        let changed = self.shard.optimize().map_err(|e| Error::ctx("indexing the work shard's vectors (HNSW)", e))?;
        eprintln!("work shard: vectors indexed (optimize) in {:.1} s, changed {changed}", t.elapsed().as_secs_f64());
        Ok(())
    }
}

/// Copy the (closed) work shard `src` to `dst` (which must not exist) and finish it as a library shard: every file is synced and
/// `segments_manifest.json` is written. Returns the number of points in it. On any error `dst` is removed again.
pub fn publish_copy(src: &Path, dst: &Path) -> Result<usize> {
    let r = (|| {
        let copying = std::time::Instant::now();
        copy_dir_synced(src, dst)?;
        let checking = std::time::Instant::now();
        cache_search::library::write_segments_manifest(dst).map_err(|e| Error::ctx("writing the segments manifest", e.message))?;
        std::fs::File::open(dst.join(cache_search::library::MANIFEST_FILE)).and_then(|f| f.sync_all())
            .map_err(|e| Error::ctx("syncing the segments manifest", e))?;
        sync_dir(dst).map_err(|e| Error::ctx("syncing the publication directory", e))?;
        let c = cache_search::libadd::check_library(dst, None).map_err(|e| Error::ctx("checking the copy", e.message))?;
        cache_search::libadd::require_vectors_indexed(dst).map_err(|e| Error::ctx("checking the copy", e.message))?;
        eprintln!(
            "work shard: copied and synced in {:.3} s, checked in {:.3} s, {} unindexed KiB",
            checking.duration_since(copying).as_secs_f64(),
            checking.elapsed().as_secs_f64(),
            c["unindexed_vectors_kb"],
        );
        Ok(c["docs"].as_u64().unwrap_or(0) as usize)
    })();
    if r.is_err() {
        let _ = std::fs::remove_dir_all(dst);
    }
    r
}

/// The document versions actually present in a published shard and their passage counts.
/// A managed library contains at most one version of each document.
pub fn published_documents(dir: &Path) -> Result<BTreeMap<String, (u32, usize)>> {
    let mut documents = BTreeMap::new();
    if !dir.try_exists().map_err(|e| Error::ctx("locating the published shard", e))? {
        return Ok(documents);
    }
    let shard = cache_search::library::open_shard_for_scroll(dir).map_err(|e| Error::ctx("opening the published shard", e.message))?;
    let fields = WithPayloadInterface::Fields(vec!["doc_id".parse().expect("doc_id field"), "doc_version".parse().expect("doc_version field")]);
    let mut offset = None;
    loop {
        let mut request = ScrollRequest::new();
        request.limit = Some(1024);
        request.offset = offset;
        request.with_payload = Some(fields.clone());
        request.with_vector = WithVector::Bool(false);
        let (points, next) = EdgeShardRead::scroll(&shard, request).map_err(|e| Error::ctx("reading published documents", e))?;
        for point in points {
            let payload = point.payload.ok_or_else(|| Error::new("published passage is missing its document payload"))?.0;
            let id = payload.get("doc_id").and_then(serde_json::Value::as_str).filter(|id| !id.is_empty())
                .ok_or_else(|| Error::new("published passage is missing its document ID"))?;
            let version = payload.get("doc_version").and_then(serde_json::Value::as_u64).and_then(|n| u32::try_from(n).ok())
                .ok_or_else(|| Error::new(format!("published passage of {id} is missing its document version")))?;
            if let Some((current, count)) = documents.get_mut(id) {
                if *current != version {
                    return Err(Error::new(format!("published shard contains more than one version of {id}")));
                }
                *count += 1;
            } else {
                documents.insert(id.to_string(), (version, 1));
            }
        }
        if next.is_none() {
            return Ok(documents);
        }
        offset = next;
    }
}

/// Prepare the same versioned keyword snapshot the search core opens, then check
/// that its stored point IDs match the checked vector shard in both directions.
pub fn stage_publication_keywords(library: &Path, settings: &serde_json::Value, id: &str, version: &str, points: usize, cancelled: &dyn Fn() -> bool) -> Result<()> {
    use cache_search::{idxsnap, index, libindex, snapshot};
    let started = std::time::Instant::now();
    let shard = library.join("shard");
    let source_id = idxsnap::library_source_id(id, Some(version));
    let source = idxsnap::dir_for(&library.join(PUBLISHED_KEYWORDS), idxsnap::KIND_LIBRARY, &source_id);
    let hooks = idxsnap::Hooks {
        progress: Box::new(|_, _| {}),
        phase: Box::new(|_, _, _| {}),
        cancelled: Box::new(cancelled),
        pace: Box::new(|| {}),
        threads: None,
        set_result: Box::new(|_| {}),
    };
    {
        let _lock = index::Lock::acquire(&snapshot::build_dir(&source)).map_err(|e| Error::ctx("locking the staged keywords", e.message))?;
        let params = libindex::LibBuildParams {
            library_path: &shard,
            index_dir: &source,
            settings: Some(settings),
            heap_mb: 200,
            checkpoint_docs: libindex::DEFAULT_CHECKPOINT_DOCS,
            threads: None,
            pace: None,
        };
        let outcome = idxsnap::run_library(&params, &source, &source_id, id, Some(version), &hooks)
            .map_err(|e| Error::ctx("building the staged keywords", e.message))?;
        if outcome != index::Outcome::Done {
            return Err(Error::new("keyword publication was cancelled"));
        }
    }
    let checking = std::time::Instant::now();
    let picked = snapshot::pick(&source, idxsnap::KIND_LIBRARY, &source_id, idxsnap::compat_library)
        .ok_or_else(|| Error::new("the staged keyword snapshot did not verify"))?;
    let keywords = libindex::LibOpenIndex::open(&picked.dir, libindex::TOKENIZER)
        .map_err(|e| Error::ctx("opening the staged keywords", e.message))?;
    let delta = libindex::missing_documents(&shard, Some(settings), &keywords, 0, &|_, _| {}, cancelled, &|| {})
        .map_err(|e| Error::ctx("checking published keyword IDs", e.message))?;
    if keywords.docs != points as u64 || !matches!(delta, Some(Ok(d)) if d.total == points as u64 && d.missing.is_empty() && d.stale.is_empty()) {
        return Err(Error::new("the staged keyword snapshot disagrees with the vector passage IDs"));
    }
    // The snapshot is immutable. The resumable job's build directory is private.
    if snapshot::build_dir(&source).exists() {
        std::fs::remove_dir_all(snapshot::build_dir(&source)).map_err(|e| Error::ctx("retiring the keyword build directory", e))?;
    }
    eprintln!("cache: publication {id} keyword staging: built and sealed in {:.3} s, reconciled passage IDs in {:.3} s",
        checking.duration_since(started).as_secs_f64(), checking.elapsed().as_secs_f64());
    Ok(())
}

/// Verify the sealed keyword files selected by a recovered generation.
pub fn check_published_keywords(library: &Path, id: &str, version: &str) -> Result<()> {
    use cache_search::{idxsnap, snapshot};
    let source_id = idxsnap::library_source_id(id, Some(version));
    let source = idxsnap::dir_for(&library.join(PUBLISHED_KEYWORDS), idxsnap::KIND_LIBRARY, &source_id);
    snapshot::pick(&source, idxsnap::KIND_LIBRARY, &source_id, idxsnap::compat_library)
        .map(|_| ())
        .ok_or_else(|| Error::new("the installed keyword snapshot did not verify"))
}

/// A folder copied with every file synced to disk.
pub fn copy_dir_synced(src: &Path, dst: &Path) -> Result<()> {
    let io = |what: &str, p: &Path, e: std::io::Error| Error::ctx(&format!("{what} {}", p.display()), e);
    std::fs::create_dir_all(dst).map_err(|e| io("creating", dst, e))?;
    for ent in std::fs::read_dir(src).map_err(|e| io("reading", src, e))? {
        let ent = ent.map_err(|e| io("reading", src, e))?;
        let to = dst.join(ent.file_name());
        let ty = ent.file_type().map_err(|e| io("reading", &ent.path(), e))?;
        if ty.is_dir() {
            copy_dir_synced(&ent.path(), &to)?;
        } else if ty.is_file() {
            std::fs::copy(ent.path(), &to).map_err(|e| io("copying", &ent.path(), e))?;
            std::fs::File::open(&to).and_then(|f| f.sync_all()).map_err(|e| io("syncing", &to, e))?;
        }
    }
    sync_dir(dst).map_err(|e| io("syncing", dst, e))?;
    Ok(())
}

fn sync_dir(dir: &Path) -> std::io::Result<()> {
    #[cfg(unix)]
    std::fs::File::open(dir)?.sync_all()?;
    #[cfg(not(unix))]
    let _ = dir;
    Ok(())
}

/// Make the work shard again from a folder's live packs (used when the work shard has been lost).
pub fn rebuild_from_packs(packs_dir: &Path, work: &Path) -> Result<usize> {
    let _ = std::fs::remove_dir_all(work);
    let packs = if packs_dir.is_dir() { crate::library::live_packs(packs_dir)? } else { vec![] };
    let w = WorkShard::open(work)?;
    let mut n = 0;
    for p in &packs {
        n += w.upsert_pack(p)?;
    }
    w.flush()?;
    Ok(n)
}
