//! The pending record bridges the shard swap and the managed library metadata.

use super::{lock, write_bytes_atomic, write_json, BuildService, LibMeta};
use super::generation::Bundle;
#[cfg(test)]
use crate::library::{dir_bytes, now_rfc3339};
use cache_builder::{incremental, library::SETTINGS_FILE};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs;
use std::io::{self, ErrorKind};
use std::path::{Path, PathBuf};
use std::time::Instant;

const RECORD: &str = ".publish.pending.json";
const READY: &str = ".shard.new";
const COPYING: &str = ".shard.new.tmp";
const PREVIOUS: &str = ".shard.old";
const PREVIOUS_INDEX: &str = ".index.old";
const UNVERIFIED: &str = ".shard.unverified";
const LEGACY_CATALOGUE_CHECKED: &str = ".local/legacy-catalogue-checked";
const UNAVAILABLE_MARKER: &str = ".local/publish-unavailable";

#[derive(Deserialize, Serialize)]
struct Pending {
    seq: u32,
    had_shard: bool,
    old_settings: Option<String>,
    new_settings: Option<String>,
    published_at: String,
}

pub(super) struct Swap {
    live: PathBuf,
}

#[derive(Default)]
pub struct RecoveryStatus {
    pub errors: HashMap<String, String>,
    pub unavailable: BTreeSet<String>,
}

pub(super) fn if_missing<T>(result: io::Result<T>) -> io::Result<Option<T>> {
    match result {
        Ok(value) => Ok(Some(value)),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e),
    }
}

pub(super) fn sync_dir(path: &Path) -> io::Result<()> {
    #[cfg(unix)]
    fs::File::open(path)?.sync_all()?;
    #[cfg(not(unix))]
    let _ = path;
    Ok(())
}

fn checked_pack(packs: &Path, doc: &str, version: u32, pieces: usize) -> Result<cache_builder::pack::Header, String> {
    if !cache_builder::pack::valid_doc_id(doc) {
        return Err(format!("invalid document ID in the published shard: {doc}"));
    }
    let path = packs.join(cache_builder::pack::pack_file_name(doc, version));
    let header = cache_builder::pack::read_header(&path).map_err(|e| format!("reading pack for {doc}@{version}: {e}"))?;
    if header.doc_id != doc || header.doc_version != version || header.pieces != pieces {
        return Err(format!("pack for {doc}@{version} disagrees with its published passages"));
    }
    Ok(header)
}

fn checked_rollback_pack(packs: &Path, doc: &str, version: u32, pieces: usize) -> Result<(), String> {
    let header = checked_pack(packs, doc, version, pieces)?;
    let path = packs.join(cache_builder::pack::pack_file_name(doc, version));
    super::generation::checked_pack_bytes(&path, &header).map(drop)
}

pub(super) fn published_headers(live: &Path, packs: &Path) -> Result<BTreeMap<String, cache_builder::pack::Header>, String> {
    incremental::published_documents(&live.join("shard")).map_err(|e| e.to_string())?.into_iter()
        .map(|(doc, (version, pieces))| checked_pack(packs, &doc, version, pieces).map(|header| (doc, header)))
        .collect()
}

pub(super) fn check_publication_documents(shard: &Path, packs: &Path, meta: &LibMeta) -> Result<BTreeMap<String, cache_builder::pack::Header>, String> {
    let documents = incremental::published_documents(shard).map_err(|e| e.to_string())?;
    let mut headers = BTreeMap::new();
    for book in &meta.books {
        let (doc, version, pieces) = (&book.doc_id, book.doc_version, book.pieces as usize);
        if documents.get(doc) != Some(&(version, pieces)) {
            return Err(format!("staged shard disagrees with managed book {doc}@{version} ({pieces} passages)"));
        }
        let header = checked_pack(packs, doc, version, pieces)?;
        if header.source.blake3 != book.blake3 || header.page_count != book.pages as usize {
            return Err(format!("pack for {doc}@{version} disagrees with its managed source or page count"));
        }
        headers.insert(doc.clone(), header);
    }
    if documents.len() != headers.len() || headers.len() != meta.books.len() {
        return Err(format!("staged shard has {} document IDs, expected {}", documents.len(), meta.books.len()));
    }
    Ok(headers)
}

fn mark_rejected(meta: &mut LibMeta, seq: u32, error: &str) {
    // The invalid generation may already have been seen by a peer.
    // Keep its sequence reserved when another generation is prepared.
    meta.publish_seq = meta.publish_seq.max(seq);
    meta.dirty = true;
    meta.first_unpublished_addition = None;
    meta.publish_error = Some(error.to_string());
}

impl Swap {
    pub(super) fn new(live: PathBuf) -> Self {
        Self { live }
    }

    pub(super) fn has_pending(&self) -> bool {
        self.live.join(RECORD).try_exists().unwrap_or(true) || Bundle::new(self.live.clone()).has_pending()
    }

    fn pending(&self) -> io::Result<Option<Pending>> {
        if_missing(fs::read(self.live.join(RECORD)))?.map(|bytes| serde_json::from_slice(&bytes).map_err(io::Error::other)).transpose()
    }

    fn settings(&self) -> io::Result<Option<String>> {
        if_missing(fs::read_to_string(self.live.join(SETTINGS_FILE)))
    }

    fn set_settings(&self, settings: Option<&str>) -> io::Result<()> {
        if self.settings()?.as_deref() == settings {
            return Ok(());
        }
        let path = self.live.join(SETTINGS_FILE);
        match settings {
            Some(json) => write_bytes_atomic(&path, json.as_bytes())?,
            None => { if_missing(fs::remove_file(path))?; }
        }
        sync_dir(&self.live)
    }

    fn rename(&self, from: &str, to: &str) -> io::Result<()> {
        fs::rename(self.live.join(from), self.live.join(to)).map_err(|e| io::Error::new(e.kind(), format!("{from} to {to}: {e}")))
    }

    #[cfg(test)]
    fn install_record(&self, pending: &Pending) -> io::Result<()> {
        write_json(&self.live.join(RECORD), pending)?;
        sync_dir(&self.live)
    }

    fn clear_record(&self) -> io::Result<()> {
        if_missing(fs::remove_file(self.live.join(RECORD)))?;
        sync_dir(&self.live)
    }

    fn clean_staging(&self) -> io::Result<()> {
        for name in [COPYING, READY, PREVIOUS, PREVIOUS_INDEX] {
            if_missing(fs::remove_dir_all(self.live.join(name)))?;
        }
        Ok(())
    }

    /// Settings are durable before the promotion rename. A missing ready copy
    /// alone proves nothing: preparation also starts without a ready copy.
    fn installed(&self, pending: &Pending) -> io::Result<bool> {
        let shard = if_missing(fs::metadata(self.live.join("shard")))?;
        if shard.as_ref().is_some_and(|m| !m.is_dir()) {
            return Err(io::Error::other("the live shard is not a directory"));
        }
        Ok(!self.live.join(READY).try_exists()?
            && shard.is_some() == pending.new_settings.is_some()
            && self.settings()? == pending.new_settings)
    }

    #[cfg(test)]
    fn take_old_out(&self, pending: &Pending) -> io::Result<()> {
        if pending.had_shard {
            self.rename("shard", PREVIOUS)?;
            if self.live.join("index").try_exists()? {
                self.rename("index", PREVIOUS_INDEX)?;
            }
            sync_dir(&self.live)?;
        }
        Ok(())
    }

    fn restore(&self, pending: &Pending) -> io::Result<()> {
        let old = self.live.join(PREVIOUS).is_dir();
        let live = self.live.join("shard").is_dir();
        if pending.had_shard != (old || live) || (old && live) {
            return Err(io::Error::other("cannot identify the previous shard"));
        }
        // Restore its settings before making the previous shard visible again.
        self.set_settings(pending.old_settings.as_deref())?;
        if self.live.join(PREVIOUS_INDEX).is_dir() {
            self.rename(PREVIOUS_INDEX, "index")?;
        }
        if old {
            self.rename(PREVIOUS, "shard")?;
        }
        self.clean_staging()?;
        self.clear_record()
    }

    fn recover(&self, meta: &LibMeta) -> io::Result<()> {
        if let Some(pending) = self.pending()? {
            let shard = self.live.join("shard");
            let unverified = self.live.join(UNVERIFIED);
            if !self.installed(&pending)? && !unverified.is_dir() {
                let old = self.live.join(PREVIOUS);
                let previous = if old.is_dir() { &old } else { &shard };
                if !pending.had_shard || self.check_rollback_packs(previous).is_ok() {
                    return self.restore(&pending);
                }
                let ready = self.live.join(READY);
                // This journal was written after checking COPYING, before promoting its name.
                let ready = if ready.try_exists()? { ready } else { self.live.join(COPYING) };
                return Bundle::new(self.live.clone()).recover_legacy_forward(meta, &ready)
                    .map_err(|error| io::Error::other(format!("the old publication is missing a usable pack; recovering its replacement: {error}")));
            }
            let candidate = if unverified.is_dir() { &unverified } else { &shard };
            let bundle = Bundle::new(self.live.clone());
            return match bundle.recover_legacy_forward(meta, candidate) {
                Ok(()) => Ok(()),
                Err(error) => {
                    if !bundle.has_pending() {
                        let previous = self.live.join(PREVIOUS);
                        if previous.is_dir() && self.matches_catalogue(&previous) {
                            if shard.is_dir() {
                                self.rename("shard", READY)?;
                            }
                            self.restore(&pending)?;
                        } else if shard.is_dir() && !unverified.exists() {
                            self.quarantine_shard()?;
                        }
                    }
                    Err(io::Error::other(error))
                }
            };
        }
        let settings = self.settings()?;
        let version = settings.as_ref().and_then(|text| serde_json::from_str::<serde_json::Value>(text).ok())
            .and_then(|value| value["version"].as_str()?.parse::<u32>().ok());
        let old = self.live.join(PREVIOUS);
        let ready = self.live.join(READY);
        let shard = self.live.join("shard");
        let unverified = self.live.join(UNVERIFIED);
        if !old.try_exists()? && !ready.try_exists()? && !unverified.try_exists()?
            && !version.is_some_and(|v| v > meta.publish_seq)
        {
            return self.clean_staging();
        }

        // An old swap had no record. The last catalogue identifies which
        // shard still belongs with its published document versions.
        if old.is_dir() && self.matches_catalogue(&old) {
            if shard.try_exists()? {
                if_missing(fs::remove_dir_all(&ready))?;
                self.rename("shard", READY)?;
                if_missing(fs::remove_dir_all(self.live.join("index")))?;
            }
            self.restore_legacy_settings(meta, settings.as_deref(), version)?;
            if self.live.join(PREVIOUS_INDEX).is_dir() {
                self.rename(PREVIOUS_INDEX, "index")?;
            }
            self.rename(PREVIOUS, "shard")?;
            sync_dir(&self.live)?;
            return self.clean_staging();
        }
        if ready.is_dir() && shard.is_dir() && self.matches_catalogue(&shard) {
            // A ready copy can have been left before the old shard even moved,
            // or after a failed promotion moved the old shard back.
            self.restore_legacy_settings(meta, settings.as_deref(), version)?;
            return self.clean_staging();
        }

        // If rollback is unavailable, a new shard can only be installed with
        // freshly generated settings, lists, packs and keywords. Never reuse an
        // index selected by a version left over from the unjournaled swap.
        let candidate = [&ready, &shard, &unverified].into_iter().find(|dir| dir.is_dir());
        let bundle = Bundle::new(self.live.clone());
        let result = match candidate {
            Some(candidate) => bundle.recover_legacy_forward(meta, candidate),
            None if meta.books.is_empty() => bundle.recover_legacy_forward(meta, &shard),
            None => Err("no checked shard remains from the interrupted legacy publication".into()),
        };
        if let Err(error) = result {
            if !bundle.has_pending() && shard.is_dir() && !unverified.exists() {
                self.quarantine_shard()?;
            }
            return Err(io::Error::other(error));
        }
        Ok(())
    }

    fn quarantine_shard(&self) -> io::Result<()> {
        let path = self.live.join(UNAVAILABLE_MARKER);
        let parent = path.parent().expect("quarantine marker has a parent");
        fs::create_dir_all(parent)?;
        write_bytes_atomic(&path, b"recovery")?;
        sync_dir(parent)?;
        sync_dir(&self.live)?;
        self.rename("shard", UNVERIFIED)?;
        sync_dir(&self.live)
    }

    fn check_rollback_packs(&self, shard: &Path) -> Result<(), String> {
        if !shard.is_dir() {
            return Err("the previous shard is missing".into());
        }
        let packs = self.live.join("packs");
        let documents = incremental::published_documents(shard).map_err(|e| e.to_string())?;
        for (doc, (version, pieces)) in documents {
            checked_rollback_pack(&packs, &doc, version, pieces)?;
        }
        Ok(())
    }

    fn reconcile_legacy_catalogue(&self) -> io::Result<()> {
        let quarantined = self.live.join(UNAVAILABLE_MARKER);
        if !self.live.join("shard").is_dir() || (!quarantined.try_exists()?
            && (self.live.join(".local/publish-sequence").try_exists()? || self.live.join(LEGACY_CATALOGUE_CHECKED).try_exists()?))
        {
            return Ok(());
        }
        let headers = published_headers(&self.live, &self.live.join("packs")).map_err(io::Error::other)?;
        let catalogue = self.live.join("documents.tsv");
        let copies = self.live.join("copies.jsonl");
        if if_missing(fs::read_to_string(&catalogue))?.as_deref() != Some(BuildService::catalogue_text(&headers).as_str()) {
            BuildService::write_catalogue_from_headers(&self.live, &headers).map_err(io::Error::other)?;
        }
        let list = BuildService::copy_list_text(&headers).map_err(io::Error::other)?;
        if if_missing(fs::read_to_string(&copies))?.as_deref() != Some(list.as_str()) {
            write_bytes_atomic(&copies, list.as_bytes())?;
        }
        let marker = self.live.join(LEGACY_CATALOGUE_CHECKED);
        let local = marker.parent().expect("catalogue check has a parent");
        fs::create_dir_all(local)?;
        // The marker can survive a restart only after the repaired lists.
        sync_dir(&self.live)?;
        write_bytes_atomic(&marker, b"checked")?;
        if_missing(fs::remove_file(quarantined))?;
        sync_dir(local)
    }

    fn restore_legacy_settings(&self, meta: &LibMeta, settings: Option<&str>, version: Option<u32>) -> io::Result<()> {
        if settings.is_some() && !version.is_some_and(|v| v > meta.publish_seq) {
            return Ok(());
        }
        let old_version = if meta.publish_seq == 0 {
            // The previous imported version was overwritten and did not
            // have a numeric build sequence. Do not guess its snapshot ID.
            format!("recovered-{}", super::random_hex())
        } else {
            meta.publish_seq.to_string()
        };
        let restored = incremental::library_settings_json(&meta.id, &meta.title, &old_version);
        self.set_settings(Some(&restored))
    }

    fn matches_catalogue(&self, shard: &Path) -> bool {
        let Ok(rows) = fs::read_to_string(self.live.join("documents.tsv")) else { return false };
        let Some(catalogue) = rows.lines().skip(1).filter(|line| !line.is_empty()).map(|line| {
            let mut fields = line.split('\t');
            let id = fields.next()?;
            let version = fields.next()?.parse::<u32>().ok()?;
            let pieces = fields.nth(2)?.parse::<usize>().ok()?;
            Some((id.to_string(), (version, pieces)))
        }).collect::<Option<BTreeMap<_, _>>>() else { return false };
        let Ok(actual) = incremental::published_documents(shard) else { return false };
        actual == catalogue && actual.into_iter().all(|(id, (version, pieces))| {
            checked_rollback_pack(&self.live.join("packs"), &id, version, pieces).is_ok()
        })
    }
}

impl BuildService {
    /// Recover the on-disk selection before search opens it. A failed library
    /// keeps its record, and healthy libraries can still start.
    pub fn recover_shards(data: &Path) -> Result<RecoveryStatus, String> {
        let Some(entries) = if_missing(fs::read_dir(data.join("build/libs"))).map_err(|e| format!("reading library metadata: {e}"))? else {
            return Ok(RecoveryStatus::default());
        };
        let mut status = RecoveryStatus::default();
        for entry in entries {
            let path = match entry {
                Ok(entry) => entry.path(),
                Err(e) => {
                    eprintln!("cache: reading library metadata: {e}");
                    continue;
                }
            };
            if !path.extension().is_some_and(|ext| ext == "json") {
                continue;
            }
            let id = path.file_stem().expect("metadata file has a stem").to_string_lossy();
            let live = data.join("app/docs/libraries").join(id.as_ref());
            let swap = Swap::new(live.clone());
            let bundle = Bundle::new(live);
            let had_pending = swap.has_pending();
            let mut safely_restored = false;
            let result = (|| -> io::Result<()> {
                let mut meta: LibMeta = serde_json::from_slice(&fs::read(&path)?).map_err(io::Error::other)?;
                if meta.id != id {
                    return Err(io::Error::other("invalid metadata ID for publication recovery"));
                }
                let restored = bundle.recover(|seq, reason| {
                    mark_rejected(&mut meta, seq, reason);
                    write_json(&path, &meta)?;
                    sync_dir(path.parent().expect("metadata file has a parent"))
                });
                if restored.is_err() {
                    safely_restored = had_pending && !swap.has_pending();
                }
                restored?;
                if !bundle.has_pending() {
                    let restored = swap.recover(&meta);
                    if restored.is_err() {
                        safely_restored = had_pending && !swap.has_pending();
                    }
                    restored?;
                    swap.reconcile_legacy_catalogue()?;
                }
                Ok(())
            })();
            if let Err(e) = result {
                let error = format!("recovering library {id}: {e}");
                eprintln!("cache: {error}");
                // A handled rejection can report an error after the old
                // verified generation is back and its record is cleared.
                if !safely_restored {
                    status.unavailable.insert(id.to_string());
                }
                status.errors.insert(id.into_owned(), error);
            }
        }
        Ok(status)
    }

    pub(super) fn finish_recovered_publications(&self, recovery_errors: &HashMap<String, String>) {
        let ids: Vec<_> = lock(&self.st).libs.iter().map(|l| l.id.clone()).collect();
        for id in ids {
            if recovery_errors.contains_key(&id) {
                continue;
            }
            let result = (|| -> Result<(), String> {
                let bundle = Bundle::new(self.live_dir(&id));
                if let Some(commit) = bundle.record().map_err(|e| format!("reading pending publication of {id}: {e}"))? {
                    return self.finish_bundle(&id, &bundle, &commit);
                }
                Ok(())
            })();
            if let Err(e) = result {
                eprintln!("cache: finalizing the publication of {id}: {e}");
                let mut state = lock(&self.st);
                state.retry_after.insert(id.clone(), Instant::now() + self.cfg.publish_every);
                if let Some(meta) = state.libs.iter_mut().find(|m| m.id == id) {
                    meta.publish_error = Some(e);
                }
            }
        }
    }

    pub(super) fn require_no_pending_publication(&self, id: &str) -> Result<(), String> {
        if lock(&self.st).libs.iter().any(|l| l.id == id) && Swap::new(self.live_dir(id)).has_pending() {
            return Err("The library is still recovering a publication.".into());
        }
        self.repair_work_if_needed(id)
    }

    /// Make the core's copy of a library match the work shard, under the writer lock.
    pub fn publish(&self, id: &str) -> Result<(), String> {
        let live = self.live_dir(id);
        // Linked-folder controls take this lock before going through the
        // writer. Hold it across the bundle switch to preserve its sidecar.
        let linked = super::linked_api::op_lock(&live);
        let _linked = lock(&linked);
        let _ops = lock(&self.ops);
        let started = Instant::now();
        let swap = Swap::new(live.clone());
        let bundle = Bundle::new(live);
        let io = |e: io::Error| format!("publication files for {id}: {e}");
        // Validate an interrupted installation before reopening it, and free
        // abandoned staging before preparing another bundle.
        let had_pending = bundle.has_pending();
        let recover = || {
            let result = bundle.recover(|seq, reason| {
                let mut st = lock(&self.st);
                let meta = st.libs.iter_mut().find(|m| m.id == id).ok_or_else(|| io::Error::other("no such library"))?;
                let mut updated = meta.clone();
                mark_rejected(&mut updated, seq, reason);
                self.save_meta(&updated)?;
                *meta = updated;
                Ok(())
            }).map_err(io);
            if had_pending {
                self.lib.set_library_unavailable(id, result.is_err() && bundle.has_pending());
            }
            result
        };
        if had_pending {
            self.rescan_after_switch(recover)?;
        } else {
            recover()?;
        }
        if let Some(commit) = bundle.record().map_err(io)? {
            return self.finish_bundle(id, &bundle, &commit);
        }
        if swap.pending().map_err(io)?.is_some() {
            let meta = lock(&self.st).libs.iter().find(|l| l.id == id).cloned().ok_or("no such library")?;
            self.rescan_after_switch(|| {
                let result = swap.recover(&meta).and_then(|()| swap.reconcile_legacy_catalogue()).map_err(io);
                self.lib.set_library_unavailable(id, result.is_err());
                result
            })?;
            if let Some(commit) = bundle.record().map_err(io)? {
                return self.finish_bundle(id, &bundle, &commit);
            }
        }
        self.repair_work_if_needed(id)?;
        self.ensure_work_packs(id)?;
        self.apply_pending_deletes(id)?;
        let meta = lock(&self.st).libs.iter().find(|l| l.id == id).cloned().ok_or("no such library")?;
        // Discard interrupted preparations before spending space on a new copy.
        swap.clean_staging().map_err(io)?;
        let commit = self.prepare_bundle(&meta, &bundle)?;
        self.install_bundle(&bundle, &commit)?;
        self.finish_bundle(id, &bundle, &commit)?;
        eprintln!("cache: finished publication {id} {} in {:.3} s", commit.seq, started.elapsed().as_secs_f64());
        Ok(())
    }

    #[cfg(test)]
    fn prepare_publication(&self, meta: &LibMeta, swap: &Swap) -> Result<Pending, String> {
        let id = &meta.id;
        let old_settings = swap.settings().map_err(|e| format!("reading settings of {id}: {e}"))?;
        // Legacy recovery may have left metadata behind the visible version.
        let old_seq = old_settings.as_ref().and_then(|s| serde_json::from_str::<serde_json::Value>(s).ok())
            .and_then(|s| s["version"].as_str().and_then(|s| s.parse::<u32>().ok())).unwrap_or(0);
        let seq = meta.publish_seq.max(old_seq).checked_add(1).ok_or("library publication sequence exhausted")?;
        let new_settings = if meta.books.is_empty() {
            None
        } else {
            {
                let w = self.open_work(id)?;
                w.optimize().map_err(|e| e.to_string())?;
                w.flush().map_err(|e| e.to_string())?;
            }
            let copy = Instant::now();
            let dst = swap.live.join(COPYING);
            let points = incremental::publish_copy(&self.work_dir(id), &dst).map_err(|e| e.to_string())?;
            if let Err(error) = check_publication_documents(&dst, &self.packs_dir(id), meta) {
                fs::remove_dir_all(&dst).map_err(|e| format!("{error}; discarding invalid staged shard: {e}"))?;
                return Err(error);
            }
            // Reproduce the old publisher, which had already put the new
            // packs in the shared folder before it prepared the shard.
            let public = swap.live.join("packs");
            fs::create_dir_all(&public).map_err(|e| e.to_string())?;
            for book in &meta.books {
                let name = cache_builder::pack::pack_file_name(&book.doc_id, book.doc_version);
                if !public.join(&name).exists() {
                    fs::copy(self.packs_dir(id).join(&name), public.join(&name)).map_err(|e| e.to_string())?;
                }
            }
            eprintln!("cache: checked publication copy {id}: {points} points, {} bytes in {:.3} s", dir_bytes(&dst), copy.elapsed().as_secs_f64());
            Some(incremental::library_settings_json(id, &meta.title, &seq.to_string()))
        };
        Ok(Pending { seq, had_shard: swap.live.join("shard").is_dir(), old_settings, new_settings, published_at: now_rfc3339() })
    }

    pub(super) fn finish_publication_metadata(&self, id: &str, seq: u32, published_at: &str) -> Result<(), String> {
        let mut st = lock(&self.st);
        let m = st.libs.iter_mut().find(|l| l.id == id).ok_or("no such library")?;
        let mut updated = m.clone();
        updated.dirty = false;
        updated.first_unpublished_addition = None;
        updated.published_at = Some(published_at.to_string());
        updated.publish_seq = seq;
        updated.publish_error = None;
        self.save_meta(&updated).map_err(|e| format!("saving publication metadata of {id}: {e}"))?;
        *m = updated;
        st.last_publish.insert(id.to_string(), Instant::now());
        st.retry_after.remove(id);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::super::testpdf::book;
    use super::super::tests::{add, live_docs, new_lib, rig_with, FakeEmbed};
    use super::super::{BuildConfig, Run};
    use super::*;
    use crate::{library::Library, TempDir};
    use std::process::Command;
    use std::sync::Arc;

    fn open(data: PathBuf) -> Arc<BuildService> {
        let lib = Library::new(data.clone(), None);
        BuildService::new(data, lib, FakeEmbed::new(true), BuildConfig::default()).unwrap()
    }

    fn generations(svc: &Arc<BuildService>) -> (String, usize, usize) {
        let id = new_lib(svc, "Generations");
        add(svc, &id, "old.pdf", &book("old compass bearings", 3, None));
        assert!(matches!(svc.run_one(), Run::Ran));
        let old = live_docs(svc, &id);
        add(svc, &id, "new.pdf", &book("new mountain weather", 4, None));
        add(svc, &id, "waiting.pdf", &book("waiting", 2, None));
        assert!(matches!(svc.run_one(), Run::Ran));
        let new = lock(&svc.st).libs[0].books.iter().map(|b| b.pieces as usize).sum();
        assert!(old < new);
        assert_eq!(live_docs(svc, &id), old);
        (id, old, new)
    }

    // Run in a child so exiting at a cut does not run any Rust destructors.
    #[test]
    fn publication_crash_child() {
        let Some(data) = std::env::var_os("CACHE_PUBLISH_TEST_DATA") else { return };
        let svc = open(data.into());
        let meta = lock(&svc.st).libs[0].clone();
        let swap = Swap::new(svc.live_dir(&meta.id));
        let cut = std::env::var("CACHE_PUBLISH_TEST_CUT").unwrap();
        match cut.as_str() {
            "work-open" => {
                let _work = svc.open_work(&meta.id).unwrap();
                std::process::exit(91);
            }
            "partial-copy" => {
                fs::create_dir(swap.live.join(COPYING)).unwrap();
                fs::write(swap.live.join(COPYING).join("incomplete"), b"partial copy").unwrap();
                std::process::exit(91);
            }
            _ => {}
        }
        let pending = svc.prepare_publication(&meta, &swap).unwrap();
        if cut == "checked-copy" {
            std::process::exit(91);
        }
        swap.install_record(&pending).unwrap();
        swap.rename(COPYING, READY).unwrap();
        if cut == "ready" {
            std::process::exit(91);
        }
        if cut == "old-rename" {
            swap.rename("shard", PREVIOUS).unwrap();
            std::process::exit(91);
        }
        swap.take_old_out(&pending).unwrap();
        swap.set_settings(pending.new_settings.as_deref()).unwrap();
        if cut == "settings" {
            std::process::exit(91);
        }
        assert_eq!(cut, "promotion");
        swap.rename(READY, "shard").unwrap();
        std::process::exit(91);
    }

    #[test]
    fn distinct_generations_recover_to_a_matching_pair_on_two_starts() {
        for cut in ["work-open", "partial-copy", "checked-copy", "ready", "old-rename", "settings", "promotion"] {
            let d = TempDir::new(cut);
            let (svc, _) = rig_with(&d, BuildConfig::default());
            let (id, old, new) = generations(&svc);
            let live = svc.live_dir(&id);
            let index = live.join("index");
            fs::create_dir(&index).unwrap();
            fs::write(index.join("generation-1"), b"old index").unwrap();
            let old_catalogue = fs::read(live.join("documents.tsv")).unwrap();
            drop(svc);
            let status = Command::new(std::env::current_exe().unwrap())
                .args(["--exact", "libbuild::publication::tests::publication_crash_child", "--nocapture"])
                .env("CACHE_PUBLISH_TEST_DATA", &d.0)
                .env("CACHE_PUBLISH_TEST_CUT", cut)
                .status().unwrap();
            assert_eq!(status.code(), Some(91), "{cut}: {status}");

            let installed = cut == "promotion";
            for _ in 0..2 {
                let svc = open(d.0.clone());
                let swap = Swap::new(live.clone());
                let settings: serde_json::Value = serde_json::from_str(&swap.settings().unwrap().unwrap()).unwrap();
                assert_eq!(settings["version"], if installed { "3" } else { "1" }, "{cut}");
                assert_eq!(live_docs(&svc, &id), if installed { new } else { old }, "{cut}");
                let m = &lock(&svc.st).libs[0];
                assert_eq!(m.publish_seq, if installed { 3 } else { 1 }, "{cut}");
                assert_eq!(m.dirty, !installed, "{cut}");
                assert_eq!(m.first_unpublished_addition.is_some(), !installed, "{cut}");
                assert_eq!(index.join("generation-1").exists(), !installed, "{cut}");
                let catalogue = fs::read(live.join("documents.tsv")).unwrap();
                if installed {
                    assert_eq!(catalogue.split(|b| *b == b'\n').filter(|row| !row.is_empty()).count(), 3, "{cut}");
                    assert_eq!(fs::read_dir(live.join(incremental::PUBLISHED_KEYWORDS).join("library")).unwrap().count(), 1, "{cut}");
                } else {
                    assert_eq!(catalogue, old_catalogue, "{cut}");
                }
                assert!(!swap.has_pending(), "{cut}");
                for name in [COPYING, READY, PREVIOUS, PREVIOUS_INDEX] {
                    assert!(!live.join(name).exists(), "{cut}: {name}");
                }
            }
        }
    }

    #[test]
    fn an_unjournaled_swap_with_a_ready_copy_restores_the_previous_generation() {
        for settings_already_changed in [false, true] {
            let d = TempDir::new("legacy-ready-copy");
            let (svc, _) = rig_with(&d, BuildConfig::default());
            let (id, old, _) = generations(&svc);
            let swap = Swap::new(svc.live_dir(&id));
            let meta = lock(&svc.st).libs[0].clone();
            let old_catalogue = fs::read(swap.live.join("documents.tsv")).unwrap();
            let old_settings = swap.settings().unwrap();
            fs::remove_dir_all(swap.live.join(incremental::PUBLISHED_KEYWORDS)).unwrap();
            fs::create_dir(swap.live.join("index")).unwrap();
            fs::write(swap.live.join("index/old-terms"), b"previous version").unwrap();
            let pending = svc.prepare_publication(&meta, &swap).unwrap();
            swap.rename(COPYING, READY).unwrap();
            swap.take_old_out(&pending).unwrap();
            if settings_already_changed {
                swap.set_settings(pending.new_settings.as_deref()).unwrap();
            }
            drop(svc);

            for _ in 0..2 {
                let svc = open(d.0.clone());
                assert_eq!(live_docs(&svc, &id), old);
                assert_eq!(swap.settings().unwrap(), old_settings);
                assert_eq!(fs::read(swap.live.join("documents.tsv")).unwrap(), old_catalogue);
                assert!(swap.live.join("index/old-terms").is_file());
                assert!(!swap.live.join(READY).exists());
                assert!(lock(&svc.st).libs[0].dirty);
            }
        }
    }

    #[test]
    fn upgrade_reconciles_a_clean_legacy_library_with_no_swap_leftovers() {
        let d = TempDir::new("clean-legacy-stale-catalogue");
        let (svc, _) = rig_with(&d, BuildConfig::default());
        let id = new_lib(&svc, "Legacy catalogue");
        add(&svc, &id, "keep.pdf", &book("old compass bearings", 3, Some("Keep")));
        assert!(matches!(svc.run_one(), Run::Ran));
        let live = svc.live_dir(&id);
        let expected = fs::read(live.join("documents.tsv")).unwrap();
        fs::remove_file(live.join(".local/publish-sequence")).unwrap();
        fs::remove_dir_all(live.join(incremental::PUBLISHED_KEYWORDS)).unwrap();
        fs::write(live.join("documents.tsv"), b"doc_id\tversion\ttitle\tsource_blake3\tpieces\tpages\n").unwrap();
        assert!(!lock(&svc.st).libs[0].dirty);
        drop(svc);
        let svc = open(d.0.clone());
        assert_eq!(fs::read(live.join("documents.tsv")).unwrap(), expected);
        assert!(live.join(LEGACY_CATALOGUE_CHECKED).is_file());
        assert_eq!(live_docs(&svc, &id), lock(&svc.st).libs[0].books[0].pieces as usize);
    }

    #[test]
    fn final_review_legacy_journal_recovers_the_checked_temporary_shard_if_the_old_pack_is_gone() {
        for promoted_to_ready in [false, true] {
            legacy_journal_recovers_without_the_old_pack(promoted_to_ready);
        }
    }

    fn legacy_journal_recovers_without_the_old_pack(promoted_to_ready: bool) {
        let d = TempDir::new("legacy-rollback-pack-missing");
        let (svc, _) = rig_with(&d, BuildConfig::default());
        let id = new_lib(&svc, "Old publisher");
        add(&svc, &id, "old.pdf", &book("old compass bearings", 3, Some("Original")));
        assert!(matches!(svc.run_one(), Run::Ran));
        let old = lock(&svc.st).libs[0].books[0].clone();
        svc.rename_book(&id, &old.doc_id, br#"{"title":"Updated"}"#).unwrap();
        let meta = lock(&svc.st).libs[0].clone();
        let swap = Swap::new(svc.live_dir(&id));
        let pending = svc.prepare_publication(&meta, &swap).unwrap();
        swap.install_record(&pending).unwrap();
        if promoted_to_ready {
            swap.rename(COPYING, READY).unwrap();
            swap.take_old_out(&pending).unwrap();
        }
        fs::remove_file(swap.live.join("packs").join(cache_builder::pack::pack_file_name(&old.doc_id, 1))).unwrap();
        drop(svc);
        for _ in 0..2 {
            let svc = open(d.0.clone());
            let rows = fs::read_to_string(swap.live.join("documents.tsv")).unwrap();
            assert!(rows.contains("\t2\tUpdated\t"), "{rows}");
            assert_eq!(live_docs(&svc, &id), old.pieces as usize);
            assert!(!swap.has_pending());
        }
    }

    #[test]
    fn interrupted_legacy_swaps_do_not_restore_a_pack_with_a_truncated_payload() {
        for journaled in [true, false] {
            let d = TempDir::new("legacy-rollback-truncated-pack");
            let (svc, _) = rig_with(&d, BuildConfig::default());
            let (id, _, _) = generations(&svc);
            let meta = lock(&svc.st).libs[0].clone();
            let swap = Swap::new(svc.live_dir(&id));
            let pending = svc.prepare_publication(&meta, &swap).unwrap();
            if journaled {
                swap.install_record(&pending).unwrap();
            }
            swap.rename(COPYING, READY).unwrap();
            swap.take_old_out(&pending).unwrap();
            swap.set_settings(pending.new_settings.as_deref()).unwrap();
            swap.rename(READY, "shard").unwrap();
            let packs = swap.live.join("packs");
            for book in &meta.books {
                let path = packs.join(cache_builder::pack::pack_file_name(&book.doc_id, book.doc_version));
                let bytes = fs::read(&path).unwrap();
                write_bytes_atomic(&path, &bytes[..bytes.len() - 9]).unwrap();
                assert!(cache_builder::pack::read_header(&path).is_ok());
                assert!(cache_builder::read_pack(&path).is_err());
            }
            drop(svc);
            for _ in 0..2 {
                let recovered = BuildService::recover_shards(&d.0).unwrap();
                assert!(recovered.unavailable.contains(&id), "{journaled}");
                assert!(!swap.live.join("shard").exists(), "{journaled}");
                assert!(swap.live.join(UNAVAILABLE_MARKER).is_file(), "{journaled}");
            }
        }
    }

    #[test]
    fn an_unjournaled_first_publication_builds_matching_keywords_before_open() {
        for cut in ["ready", "settings", "promotion"] {
            let d = TempDir::new(cut);
            let (svc, _) = rig_with(&d, BuildConfig::default());
            let id = new_lib(&svc, "First publication");
            add(&svc, &id, "first.pdf", &book("targeted first-generation words", 3, None));
            add(&svc, &id, "waiting.pdf", &book("waiting", 2, None));
            assert!(matches!(svc.run_one(), Run::Ran));
            let meta = lock(&svc.st).libs[0].clone();
            let swap = Swap::new(svc.live_dir(&id));
            let pending = svc.prepare_publication(&meta, &swap).unwrap();
            swap.rename(COPYING, READY).unwrap();
            if cut != "ready" {
                swap.set_settings(pending.new_settings.as_deref()).unwrap();
            }
            if cut == "promotion" {
                swap.rename(READY, "shard").unwrap();
            }
            drop(svc);

            for _ in 0..2 {
                let svc = open(d.0.clone());
                assert_eq!(live_docs(&svc, &id), meta.books[0].pieces as usize, "{cut}");
                let published = lock(&svc.st).libs[0].clone();
                let version = published.publish_seq.to_string();
                assert_eq!(version, if cut == "ready" { "1" } else { "2" });
                assert!(!published.dirty, "{cut}");
                assert!(fs::read_to_string(swap.live.join("documents.tsv")).unwrap().contains(&meta.books[0].doc_id));
                let snapshots = swap.live.join(incremental::PUBLISHED_KEYWORDS).join("library");
                assert_eq!(fs::read_dir(snapshots).unwrap().count(), 1, "{cut}");
            }
        }
    }

    #[test]
    fn failed_promotion_restores_the_byte_identical_settings_and_index() {
        let d = TempDir::new("failed-promotion");
        let (svc, _) = rig_with(&d, BuildConfig::default());
        let (id, old, _) = generations(&svc);
        let swap = Swap::new(svc.live_dir(&id));
        let settings = swap.settings().unwrap();
        let index = swap.live.join("index");
        fs::create_dir(&index).unwrap();
        fs::write(index.join("previous"), b"keyword snapshot").unwrap();
        let bundle = Bundle::new(swap.live.clone());
        let meta = lock(&svc.st).libs[0].clone();
        let commit = svc.prepare_bundle(&meta, &bundle).unwrap();
        fs::remove_dir_all(&bundle.stage).unwrap();
        let error = svc.install_bundle(&bundle, &commit).unwrap_err();
        assert!(error.contains("switching the published library"), "{error}");
        assert_eq!(live_docs(&svc, &id), old);
        assert_eq!(swap.settings().unwrap(), settings);
        assert!(index.join("previous").is_file());
        assert!(!swap.has_pending());
        assert!(lock(&svc.st).libs[0].dirty);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn disk_full_saving_clean_metadata_keeps_the_pending_generation_and_dirty_state() {
        let d = TempDir::new("publication-disk-full");
        let (svc, _) = rig_with(&d, BuildConfig::default());
        let (id, _, new) = generations(&svc);
        let swap = Swap::new(svc.live_dir(&id));
        let tmp = svc.meta_path(&id).with_extension("tmp");
        std::os::unix::fs::symlink("/dev/full", &tmp).unwrap();
        let error = svc.publish(&id).unwrap_err();
        assert!(error.contains("No space left"), "{error}");
        assert!(swap.has_pending());
        assert!(lock(&svc.st).libs[0].dirty);
        assert_eq!(live_docs(&svc, &id), new);
        fs::remove_file(tmp).unwrap();
        drop(svc);
        for _ in 0..2 {
            let svc = open(d.0.clone());
            let m = &lock(&svc.st).libs[0];
            assert_eq!(m.publish_seq, 2);
            assert!(!m.dirty && !swap.has_pending());
            assert_eq!(live_docs(&svc, &id), new);
        }
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn a_failed_pending_delete_save_blocks_the_swap_until_a_retry() {
        let d = TempDir::new("pending-delete-disk-full");
        // Use a real ENOSPC below, after recording the pending deletion.
        let (svc, _) = rig_with(&d, BuildConfig::default());
        let (id, old, _) = generations(&svc);
        let deleted = {
            let mut st = lock(&svc.st);
            let m = &mut st.libs[0];
            let book = m.books.remove(0);
            m.first_unpublished_addition = None;
            m.pending_deletes.push(super::super::PendingDelete { doc_id: book.doc_id, doc_version: book.doc_version, pieces: book.pieces });
            svc.save_meta(m).unwrap();
            m.pending_deletes[0].doc_id.clone()
        };
        fs::remove_file(svc.packs_dir(&id).join(format!("{deleted}@1.cdoc"))).unwrap();
        let tmp = svc.meta_path(&id).with_extension("tmp");
        std::os::unix::fs::symlink("/dev/full", &tmp).unwrap();
        let error = svc.publish(&id).unwrap_err();
        assert!(error.contains("saving completed deletes") && error.contains("No space left"), "{error}");
        assert_eq!(live_docs(&svc, &id), old);
        assert_eq!(lock(&svc.st).libs[0].pending_deletes.len(), 1);
        assert!(!Swap::new(svc.live_dir(&id)).has_pending());
        fs::remove_file(tmp).unwrap();
        svc.publish(&id).unwrap();
        let m = &lock(&svc.st).libs[0];
        assert!(m.pending_deletes.is_empty() && !m.dirty);
        assert_eq!(live_docs(&svc, &id), m.books[0].pieces as usize);
    }
}
