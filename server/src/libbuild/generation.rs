//! A publication owns one whole library directory. A durable record beside it
//! lets recovery identify the selected directory without rebuilding its files.

use super::{write_bytes_atomic, write_json, BuildService, LibMeta};
use super::publication::{check_publication_documents, published_headers, sync_dir};
use crate::library::dir_bytes;
use cache_builder::{incremental, library::{DOCUMENTS_FILE, SETTINGS_FILE}, pack::{pack_file_name, Header}};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs;
use std::io::{self, ErrorKind};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

const GENERATION: &str = ".local/publish-sequence";
const PACK_CHECKSUMS: &str = ".local/publish-pack-checksums.json";

#[derive(Debug, Deserialize, Serialize)]
#[serde(untagged)]
enum PackSeal {
    Legacy(String),
    Checked { hash: String, stamp: Option<FileStamp> },
}

impl PackSeal {
    fn hash(&self) -> &str {
        match self {
            Self::Legacy(hash) | Self::Checked { hash, .. } => hash,
        }
    }
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq, Serialize)]
struct FileStamp {
    device: u64,
    inode: u64,
    bytes: u64,
    seconds: i64,
    nanos: i64,
}

#[derive(Default)]
struct PackSealTiming {
    reused: usize,
    validation: Duration,
    hashing: Duration,
    syncing: Duration,
}

fn file_stamp(metadata: &fs::Metadata) -> Option<FileStamp> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        Some(FileStamp {
            device: metadata.dev(),
            inode: metadata.ino(),
            bytes: metadata.len(),
            seconds: metadata.mtime(),
            nanos: metadata.mtime_nsec(),
        })
    }
    #[cfg(not(unix))]
    {
        let _ = metadata;
        None
    }
}

#[derive(Debug, Deserialize, Serialize)]
pub(super) struct Commit {
    pub seq: u32,
    pub published_at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    rejection: Option<String>,
}

pub(super) struct Bundle {
    pub live: PathBuf,
    pub stage: PathBuf,
    pub previous: PathBuf,
    record: PathBuf,
    rejected: PathBuf,
}

fn absent<T>(result: io::Result<T>) -> io::Result<Option<T>> {
    match result {
        Ok(value) => Ok(Some(value)),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

/// Neither name can disappear, even if a sync scan runs across the switch.
fn exchange_directories(a: &Path, b: &Path) -> io::Result<()> {
    #[cfg(target_os = "linux")]
    {
        use std::{ffi::CString, os::unix::ffi::OsStrExt};
        let name = |p: &Path| CString::new(p.as_os_str().as_bytes()).map_err(io::Error::other);
        let (a, b) = (name(a)?, name(b)?);
        // SAFETY: both names are NUL-terminated and kept alive for the call.
        let result = unsafe { libc::renameat2(libc::AT_FDCWD, a.as_ptr(), libc::AT_FDCWD, b.as_ptr(), libc::RENAME_EXCHANGE) };
        if result != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }
    #[cfg(target_os = "macos")]
    {
        use std::{ffi::CString, os::unix::ffi::OsStrExt};
        let name = |p: &Path| CString::new(p.as_os_str().as_bytes()).map_err(io::Error::other);
        let (a, b) = (name(a)?, name(b)?);
        // SAFETY: both names are NUL-terminated and kept alive for the call.
        let result = unsafe { libc::renamex_np(a.as_ptr(), b.as_ptr(), libc::RENAME_SWAP) };
        if result != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        let _ = (a, b);
        Err(io::Error::new(ErrorKind::Unsupported, "this filesystem needs an atomic library exchange"))
    }
}

fn available(path: &Path) -> Result<u64, String> {
    incremental::available_bytes(path).map_err(|e| format!("checking space for library publication: {e}"))
}

fn require_space(phase: &str, path: &Path, bytes: u64, measure: &dyn Fn(&Path) -> Result<u64, String>) -> Result<(), String> {
    let free = measure(path)?;
    let reserve = incremental::margin_for(bytes);
    if free < bytes.saturating_add(reserve) {
        return Err(format!("Not enough space to publish this library: {phase} needs {bytes} bytes plus a {reserve}-byte reserve, and {free} bytes are free."));
    }
    Ok(())
}

fn same_volume(a: &Path, b: &Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        fs::metadata(a).ok().zip(fs::metadata(b).ok()).is_some_and(|(a, b)| a.dev() == b.dev())
    }
    #[cfg(not(unix))]
    {
        let _ = (a, b);
        false
    }
}

impl Bundle {
    pub(super) fn new(live: PathBuf) -> Self {
        let id = live.file_name().expect("library directory has a name").to_string_lossy();
        let stage = live.with_file_name(format!(".{id}.publish-new"));
        let previous = live.with_file_name(format!(".{id}.publish-old"));
        let record = live.with_file_name(format!(".{id}.publish-pending.json"));
        let rejected = live.with_file_name(format!(".{id}.publish-rejected"));
        Self { live, stage, previous, record, rejected }
    }

    fn parent(&self) -> &Path {
        self.live.parent().expect("library directory has a parent")
    }

    pub(super) fn has_pending(&self) -> bool {
        self.record.try_exists().unwrap_or(true)
    }

    pub(super) fn record(&self) -> io::Result<Option<Commit>> {
        absent(fs::read(&self.record))?.map(|bytes| serde_json::from_slice(&bytes).map_err(io::Error::other)).transpose()
    }

    fn write_record(&self, commit: &Commit) -> io::Result<()> {
        write_json(&self.record, commit)?;
        sync_dir(self.parent())
    }

    fn clear_record(&self) -> io::Result<()> {
        absent(fs::remove_file(&self.record))?;
        sync_dir(self.parent())
    }

    pub(super) fn installed(&self, commit: &Commit) -> io::Result<bool> {
        Ok(absent(fs::read_to_string(self.live.join(GENERATION)))?
            .is_some_and(|text| text.trim().parse::<u32>() == Ok(commit.seq)))
    }

    fn clear_stage(&self) -> io::Result<()> {
        absent(fs::remove_dir_all(&self.stage))?;
        Ok(())
    }

    fn clear_previous(&self) -> io::Result<()> {
        absent(fs::remove_dir_all(&self.previous))?;
        sync_dir(self.parent())
    }

    fn retain_exchanged_generation(&self) -> io::Result<()> {
        if self.stage.try_exists()? {
            fs::rename(&self.stage, &self.previous)?;
            sync_dir(self.parent())?;
        }
        Ok(())
    }

    fn switch(&self) -> io::Result<()> {
        if self.live.try_exists()? {
            exchange_directories(&self.stage, &self.live)?;
            sync_dir(self.parent())?;
            return self.retain_exchanged_generation();
        }
        fs::rename(&self.stage, &self.live)?;
        sync_dir(self.parent())
    }

    /// Bring back the old directory before touching the staged copy. A crash
    /// during cleanup is safe because the same record can be read again.
    fn restore_previous(&self) -> io::Result<()> {
        if self.previous.try_exists()? {
            if self.live.try_exists()? {
                return Err(io::Error::other("both old publication directories are present"));
            }
            fs::rename(&self.previous, &self.live)?;
            sync_dir(self.parent())?;
        }
        Ok(())
    }

    fn restore(&self) -> io::Result<()> {
        self.restore_previous()?;
        self.clear_stage()?;
        self.clear_record()
    }

    /// Run before opening search. Only a complete installed generation may
    /// need finalization; every earlier cut restores the previous directory.
    pub(super) fn recover(&self, rejected: impl FnOnce(u32, &str) -> io::Result<()>) -> io::Result<()> {
        if let Some(mut commit) = self.record()? {
            if commit.rejection.is_none() && self.rejected.try_exists()? {
                commit.rejection = Some("the installed publication did not pass recovery validation".to_string());
                self.write_record(&commit)?;
            }
            let installed = self.installed(&commit)?;
            if commit.rejection.is_none() {
                if !installed {
                    return self.restore();
                }
                // If the process died immediately after the exchange, the
                // old directory still has the staging name.
                self.retain_exchanged_generation()?;
                let Err(error) = verify_generation(&self.live) else { return Ok(()) };
                commit.rejection = Some(error);
                self.write_record(&commit)?;
            }
            if installed {
                if self.previous.try_exists()? && verify_generation(&self.previous).is_ok() {
                    exchange_directories(&self.live, &self.previous)?;
                } else {
                    self.clear_previous()?;
                    // Keep the public directory present even if no usable
                    // generation can be restored.
                    fs::create_dir_all(self.rejected.join(".local"))?;
                    write_bytes_atomic(&self.rejected.join(".local/publish-unavailable"), b"recovery")?;
                    sync_dir(&self.rejected.join(".local"))?;
                    sync_dir(&self.rejected)?;
                    exchange_directories(&self.live, &self.rejected)?;
                }
                sync_dir(self.parent())?;
            }
            // Older recovery protocols parked the old generation directly.
            if !self.live.try_exists()? {
                if self.previous.try_exists()? && verify_generation(&self.previous).is_err() {
                    self.clear_previous()?;
                }
                self.restore_previous()?;
            }
            let error = commit.rejection.expect("rejected generation has a reason");
            rejected(commit.seq, &error)?;
            self.clear_previous()?;
            self.clear_stage()?;
            absent(fs::remove_dir_all(&self.rejected))?;
            self.clear_record()?;
            return Err(io::Error::other(error));
        }
        if self.previous.try_exists()? {
            return Err(io::Error::other("a previous publication exists without its record"));
        }
        absent(fs::remove_dir_all(&self.rejected))?;
        self.clear_stage()
    }

    fn prepare(
        &self, meta: &LibMeta, source_packs: &Path, shard_bytes: u64,
        stage_shard: impl FnOnce(&Path) -> Result<usize, String>, cancelled: &dyn Fn() -> bool,
        measure: &dyn Fn(&Path) -> Result<u64, String>,
    ) -> Result<Commit, String> {
        let id = &meta.id;
        let old_settings = fs::read(self.live.join(SETTINGS_FILE)).ok().and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok());
        let old_seq = old_settings.as_ref().and_then(|v| v["version"].as_str()?.parse::<u32>().ok()).unwrap_or(0);
        let seq = meta.publish_seq.max(old_seq).checked_add(1).ok_or("library publication sequence exhausted")?;
        let version = seq.to_string();
        let commit = Commit { seq, published_at: crate::library::now_rfc3339(), rejection: None };
        let io = |error: io::Error| format!("staging publication of {id}: {error}");
        if !meta.books.is_empty() {
            self.require_stage_space(shard_bytes, source_packs, measure)?;
        }
        fs::create_dir(&self.stage).map_err(io)?;
        let staging = (|| -> Result<(), String> {
            let linking = Instant::now();
            self.copy_library_files().map_err(io)?;
            absent(fs::remove_file(self.stage.join(".local/publish-unavailable"))).map_err(io)?;
            let packs = self.stage.join("packs");
            fs::create_dir(&packs).map_err(io)?;
            for book in &meta.books {
                let name = pack_file_name(&book.doc_id, book.doc_version);
                let from = source_packs.join(&name);
                let to = packs.join(name);
                if fs::hard_link(&from, &to).is_err() {
                    require_space("copying a pack", &packs, fs::metadata(&from).map_err(io)?.len(), measure)?;
                    fs::copy(&from, &to).map_err(io)?;
                }
            }
            eprintln!("cache: publication {id} staged pack links and library files in {:.3} s", linking.elapsed().as_secs_f64());
            let headers = if meta.books.is_empty() {
                BTreeMap::new()
            } else {
                let shard = self.stage.join("shard");
                let points = stage_shard(&shard)?;
                let reconciling = Instant::now();
                let headers = check_publication_documents(&shard, &packs, meta)?;
                eprintln!("cache: publication {id} reconciled catalogue IDs and versions in {:.3} s", reconciling.elapsed().as_secs_f64());
                let settings = incremental::library_settings_json(id, &meta.title, &version);
                write_bytes_atomic(&self.stage.join(SETTINGS_FILE), settings.as_bytes()).map_err(io)?;
                let value = serde_json::from_str(&settings).map_err(|e| e.to_string())?;
                require_space("keyword staging", &self.stage, self.keyword_bytes(dir_bytes(&shard)), measure)?;
                incremental::stage_publication_keywords(&self.stage, &value, id, &version, points, cancelled)
                    .map_err(|e| e.to_string())?;
                headers
            };
            let cataloguing = Instant::now();
            BuildService::write_catalogue_from_headers(&self.stage, &headers)?;
            BuildService::stage_copies(&self.stage, &headers)?;
            eprintln!("cache: publication {id} wrote the catalogue and copy list in {:.3} s", cataloguing.elapsed().as_secs_f64());
            let previous = fs::read(self.live.join(PACK_CHECKSUMS)).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or_default();
            let sealing = Instant::now();
            let (seals, timing) = seal_packs(&packs, &headers, &previous)?;
            write_json(&self.stage.join(PACK_CHECKSUMS), &seals).map_err(io)?;
            eprintln!("cache: publication {id} sealed {} new or changed packs and reused {} seals in {:.3} s (reading and validating {:.3} s, hashing {:.3} s, syncing {:.3} s)",
                seals.len() - timing.reused, timing.reused, sealing.elapsed().as_secs_f64(),
                timing.validation.as_secs_f64(), timing.hashing.as_secs_f64(), timing.syncing.as_secs_f64());
            write_bytes_atomic(&self.stage.join(GENERATION), version.as_bytes()).map_err(io)?;
            let syncing = Instant::now();
            sync_tree(&self.stage, &packs).map_err(io)?;
            eprintln!("cache: publication {id} synced the remaining staged files in {:.3} s", syncing.elapsed().as_secs_f64());
            Ok(())
        })();
        if let Err(error) = staging {
            self.clear_stage().map_err(|e| format!("{error}; discarding the staged library: {e}"))?;
            return Err(error);
        }
        Ok(commit)
    }

    fn keyword_bytes(&self, shard_bytes: u64) -> u64 {
        // Sealing moves the Tantivy files. The prior snapshot is the best
        // estimate of a whole index; allow for a first build or large growth.
        let previous = dir_bytes(&self.live.join(incremental::PUBLISHED_KEYWORDS));
        (shard_bytes / 8).max(previous)
    }

    fn require_stage_space(&self, shard_bytes: u64, source_packs: &Path, measure: &dyn Fn(&Path) -> Result<u64, String>) -> Result<(), String> {
        let ancillary = self.preserved_files().map_err(|e| e.to_string())?.into_iter()
            .filter(|e| e.file_type().is_ok_and(|kind| kind.is_dir()))
            .map(|entry| dir_bytes(&entry.path()))
            .sum::<u64>();
        let pack_bytes = if same_volume(source_packs, self.parent()) { 0 } else { dir_bytes(source_packs) };
        let bytes = shard_bytes.saturating_add(self.keyword_bytes(shard_bytes)).saturating_add(ancillary)
            .saturating_add(pack_bytes);
        require_space("staging", self.parent(), bytes, measure)
    }

    fn preserved_files(&self) -> io::Result<Vec<fs::DirEntry>> {
        let Some(entries) = absent(fs::read_dir(&self.live))? else { return Ok(Vec::new()) };
        let mut preserved = Vec::new();
        for entry in entries {
            let entry = entry?;
            let name = entry.file_name();
            let name_str = name.to_string_lossy();
            if name_str.starts_with(".shard.") || matches!(name_str.as_ref(),
                "shard" | "packs" | "index" | "index-snapshots" | incremental::PUBLISHED_KEYWORDS | SETTINGS_FILE |
                "documents.tsv" | "copies.jsonl" | "SHA256SUMS" | ".index.old" | ".publish.pending.json"
            ) {
                continue;
            }
            preserved.push(entry);
        }
        Ok(preserved)
    }

    fn copy_library_files(&self) -> io::Result<()> {
        for entry in self.preserved_files()? {
            let to = self.stage.join(entry.file_name());
            let kind = entry.file_type()?;
            if kind.is_dir() {
                incremental::copy_dir_synced(&entry.path(), &to).map_err(io::Error::other)?;
            } else if kind.is_file() {
                write_pack_link(&entry.path(), &to)?;
            }
        }
        Ok(())
    }

    /// An unjournaled old installation cannot lend its settings or index to a
    /// different shard. Recover forward under a new, fully checked bundle.
    pub(super) fn recover_legacy_forward(&self, meta: &LibMeta, shard: &Path) -> Result<(), String> {
        let packs = self.live.join("packs");
        let io = |e: io::Error| format!("installing the recovered publication: {e}");
        let record = self.prepare(meta, &packs, dir_bytes(shard), |dest| {
            link_tree(shard, dest).map_err(io)?;
            Ok(meta.books.iter().map(|book| book.pieces as usize).sum())
        }, &|| false, &available)?;
        self.write_record(&record).map_err(io)?;
        self.switch().map_err(io)
    }
}

pub(super) fn checked_pack_bytes(path: &Path, header: &Header) -> Result<Vec<u8>, String> {
    let name = path.display();
    let bytes = fs::read(path).map_err(|e| format!("reading pack {name}: {e}"))?;
    let pack = cache_builder::pack::read_pack_bytes(&bytes).map_err(|e| format!("checking pack {name}: {e}"))?;
    if &pack.header != header {
        return Err(format!("pack {name} has a different header than the published passages"));
    }
    Ok(bytes)
}

fn seal_packs(
    packs: &Path, headers: &BTreeMap<String, Header>, previous: &BTreeMap<String, PackSeal>,
) -> Result<(BTreeMap<String, PackSeal>, PackSealTiming), String> {
    let mut seals = BTreeMap::new();
    let mut timing = PackSealTiming::default();
    for header in headers.values() {
        let name = pack_file_name(&header.doc_id, header.doc_version);
        let path = packs.join(&name);
        let io = |e: io::Error| format!("sealing pack {name}: {e}");
        let stamp = file_stamp(&fs::metadata(&path).map_err(io)?);
        // The builder replaces packs by rename. Hard linking the same checked
        // inode preserves its bytes and modification time.
        let hash = match previous.get(&name) {
            Some(PackSeal::Checked { hash, stamp: Some(old) }) if stamp == Some(*old) => {
                timing.reused += 1;
                hash.clone()
            }
            _ => {
                let reading = Instant::now();
                let bytes = checked_pack_bytes(&path, header)?;
                timing.validation += reading.elapsed();
                let hashing = Instant::now();
                let hash = blake3::hash(&bytes).to_hex().to_string();
                timing.hashing += hashing.elapsed();
                let syncing = Instant::now();
                fs::File::open(&path).and_then(|f| f.sync_all()).map_err(io)?;
                timing.syncing += syncing.elapsed();
                if stamp != file_stamp(&fs::metadata(&path).map_err(io)?) {
                    return Err(format!("pack {name} changed while being sealed"));
                }
                hash
            }
        };
        seals.insert(name, PackSeal::Checked { hash, stamp });
    }
    let syncing = Instant::now();
    sync_dir(packs).map_err(|e| format!("syncing the staged packs directory: {e}"))?;
    timing.syncing += syncing.elapsed();
    Ok((seals, timing))
}

fn pack_checksum(path: &Path) -> Result<blake3::Hash, String> {
    let name = path.display();
    let file = fs::File::open(path).map_err(|e| format!("opening pack {name}: {e}"))?;
    let mut hasher = blake3::Hasher::new();
    hasher.update_reader(file).map_err(|e| format!("checking pack {name}: {e}"))?;
    Ok(hasher.finalize())
}

fn verify_generation(library: &Path) -> Result<(), String> {
    let packs = library.join("packs");
    let headers = published_headers(library, &packs)?;
    let catalogue = fs::read_to_string(library.join(DOCUMENTS_FILE)).map_err(|e| format!("reading the installed catalogue: {e}"))?;
    if catalogue != BuildService::catalogue_text(&headers) {
        return Err("the installed catalogue disagrees with its passages and packs".into());
    }
    if let Some(seq) = absent(fs::read_to_string(library.join(GENERATION))).map_err(|e| e.to_string())? {
        if !library.join("copies.jsonl").is_file() {
            return Err("the installed copy list is missing".into());
        }
        if !headers.is_empty() {
            let text = fs::read(library.join(SETTINGS_FILE)).map_err(|e| e.to_string())?;
            let settings: serde_json::Value = serde_json::from_slice(&text).map_err(|e| e.to_string())?;
            let id = settings["library_id"].as_str().ok_or("the installed library ID is missing")?;
            if settings["version"].as_str() != Some(seq.trim()) {
                return Err("the installed settings disagree with their publication sequence".into());
            }
            incremental::check_published_keywords(library, id, seq.trim()).map_err(|e| e.to_string())?;
        }
    }
    if let Some(bytes) = absent(fs::read(library.join(PACK_CHECKSUMS))).map_err(|e| e.to_string())? {
        let expected: BTreeMap<String, PackSeal> = serde_json::from_slice(&bytes).map_err(|e| e.to_string())?;
        if headers.len() != expected.len() {
            return Err("the installed pack seal disagrees with the number of published books".into());
        }
        for header in headers.values() {
            let name = pack_file_name(&header.doc_id, header.doc_version);
            let seal = expected.get(&name).ok_or_else(|| format!("the installed pack seal is missing {name}"))?;
            let path = packs.join(&name);
            let actual = match seal {
                // The previous checksum format could seal an unreadable payload.
                PackSeal::Legacy(_) => blake3::hash(&checked_pack_bytes(&path, header)?),
                PackSeal::Checked { .. } => pack_checksum(&path)?,
            };
            if actual.to_hex().as_str() != seal.hash() {
                return Err(format!("a pack in the installed library changed: {name}"));
            }
        }
    } else {
        // Older copies did not have a seal. Read their payload and CRC as well as their headers.
        for header in headers.values() {
            let name = pack_file_name(&header.doc_id, header.doc_version);
            checked_pack_bytes(&packs.join(&name), header)?;
        }
    }
    Ok(())
}

fn write_pack_link(source: &Path, dest: &Path) -> io::Result<()> {
    if fs::hard_link(source, dest).is_err() {
        fs::copy(source, dest)?;
        fs::File::open(dest)?.sync_all()?;
    }
    Ok(())
}

fn link_tree(source: &Path, dest: &Path) -> io::Result<()> {
    fs::create_dir(dest)?;
    for entry in fs::read_dir(source)? {
        let entry = entry?;
        let target = dest.join(entry.file_name());
        let kind = entry.file_type()?;
        if kind.is_dir() {
            link_tree(&entry.path(), &target)?;
        } else if kind.is_file() {
            write_pack_link(&entry.path(), &target)?;
        } else {
            return Err(io::Error::other("unexpected file in the legacy shard"));
        }
    }
    Ok(())
}

impl BuildService {
    pub(super) fn reserve_book_version(&self, id: &str, doc: &str, current: u32) -> Result<u32, String> {
        let io = |e: io::Error| format!("reserving a version for {doc}: {e}");
        let mut latest = current;
        for entry in fs::read_dir(self.packs_dir(id)).map_err(io)? {
            let name = entry.map_err(io)?.file_name();
            if let Some((book, version)) = pack_identity(&name.to_string_lossy()) {
                if book == doc {
                    latest = latest.max(version);
                }
            }
        }
        let path = self.book_version_path(id, doc)?;
        latest = latest.max(reserved_version(&path)?);
        let next = latest.checked_add(1).ok_or("book version exhausted")?;
        self.persist_book_version(&path, next)?;
        Ok(next)
    }

    fn book_version_path(&self, id: &str, doc: &str) -> Result<PathBuf, String> {
        if !cache_builder::pack::valid_doc_id(doc) {
            return Err(format!("invalid document ID: {doc}"));
        }
        Ok(self.work_root(id).join("book-versions").join(doc))
    }

    fn persist_book_version(&self, path: &Path, version: u32) -> Result<(), String> {
        let io = |e: io::Error| format!("persisting book version at {}: {e}", path.display());
        let dir = path.parent().expect("version record has a directory");
        if !dir.is_dir() {
            fs::create_dir(dir).map_err(io)?;
        }
        write_bytes_atomic(path, version.to_string().as_bytes()).map_err(io)?;
        sync_dir(dir).map_err(io)?;
        sync_dir(dir.parent().expect("version directory has a parent")).map_err(io)
    }

    /// Before this layout, the builder wrote directly into the shared packs
    /// directory. Seed the private directory from the committed book versions.
    pub(super) fn ensure_work_packs(&self, id: &str) -> Result<(), String> {
        let packs = self.packs_dir(id);
        if packs.is_dir() {
            return Ok(());
        }
        let books = super::lock(&self.st).libs.iter().find(|lib| lib.id == id).map(|lib| lib.books.clone()).unwrap_or_default();
        let root = self.work_root(id);
        let stage = root.join("packs-migrate");
        let public = self.live_dir(id).join("packs");
        let io = |e: io::Error| format!("preparing private packs for {id}: {e}");
        absent(fs::remove_dir_all(&stage)).map_err(io)?;
        fs::create_dir_all(&stage).map_err(io)?;
        for book in books {
            let name = pack_file_name(&book.doc_id, book.doc_version);
            write_pack_link(&public.join(&name), &stage.join(name)).map_err(io)?;
        }
        sync_dir(&stage).map_err(io)?;
        fs::rename(stage, packs).map_err(io)?;
        sync_dir(&root).map_err(io)?;
        sync_dir(root.parent().expect("work library has a parent")).map_err(io)
    }

    pub(super) fn prepare_bundle(&self, meta: &LibMeta, bundle: &Bundle) -> Result<Commit, String> {
        let id = &meta.id;
        let work = self.work_dir(id);
        let packs = self.packs_dir(id);
        let measure = |path: &Path| {
            #[cfg(test)]
            if let Some(bytes) = *super::lock(&self.publish_available) {
                return Ok(bytes);
            }
            available(path)
        };
        let work_bytes = if meta.books.is_empty() { 0 } else if work.join("segments").is_dir() {
            dir_bytes(&work)
        } else {
            dir_bytes(&bundle.live.join("shard")).max(dir_bytes(&packs).saturating_mul(2))
        };
        if !meta.books.is_empty() {
            require_space("work-shard optimization", &self.work_root(id), work_bytes, &measure)?;
        }
        self.discard_uncommitted_packs(meta, &packs)?;
        bundle.prepare(meta, &packs, work_bytes, |shard| {
            {
                let work = self.open_work(id)?;
                work.optimize().and_then(|()| work.flush()).map_err(|e| e.to_string())?;
            }
            let optimized = dir_bytes(&work);
            require_space("staging search", bundle.parent(), optimized.saturating_add(bundle.keyword_bytes(optimized)), &measure)?;
            incremental::publish_copy(&work, shard).map_err(|e| e.to_string())
        }, &|| self.is_stopping(), &measure)
    }

    fn discard_uncommitted_packs(&self, meta: &LibMeta, packs: &Path) -> Result<(), String> {
        let committed: std::collections::BTreeSet<_> = meta.books.iter()
            .map(|book| pack_file_name(&book.doc_id, book.doc_version))
            .collect();
        let io = |e: io::Error| format!("recovering uncommitted packs of {}: {e}", meta.id);
        let mut abandoned = Vec::new();
        for entry in fs::read_dir(packs).map_err(io)? {
            let entry = entry.map_err(io)?;
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if name.ends_with(".cdoc") && !committed.contains(name.as_ref()) {
                abandoned.push(entry.path());
            }
        }
        if abandoned.is_empty() {
            return Ok(());
        }
        let versions = meta.books.iter().map(|book| (book.doc_id.as_str(), book.doc_version)).collect();
        if !meta.books.is_empty() {
            let work = self.open_work(&meta.id)?;
            work.retain_document_versions(&versions).map_err(|e| e.to_string())?;
        }
        self.refresh_working_copies(&meta.id)?;
        for path in abandoned {
            // Old publishers left no reservation record. Preserve the version
            // before removing its remaining evidence from the working packs.
            if let Some((doc, version)) = path.file_name().and_then(|name| name.to_str()).and_then(pack_identity) {
                let record = self.book_version_path(&meta.id, doc)?;
                if reserved_version(&record)? < version {
                    self.persist_book_version(&record, version)?;
                }
            }
            fs::remove_file(path).map_err(io)?;
        }
        sync_dir(packs).map_err(io)
    }

    pub(super) fn install_bundle(&self, bundle: &Bundle, commit: &Commit) -> Result<(), String> {
        let io = |error: io::Error| format!("switching the published library: {error}");
        bundle.write_record(commit).map_err(io)?;
        let install = self.rescan_after_switch(|| {
            bundle.switch().map_err(io)?;
            self.lib.set_library_unavailable(bundle.live.file_name().expect("library has a name").to_string_lossy().as_ref(), false);
            Ok(())
        });
        if let Err(error) = install {
            if bundle.installed(commit).map_err(io)? {
                return Err(error);
            }
            return match bundle.restore().map_err(io).and_then(|()| self.rescan_checked()) {
                Ok(()) => Err(error),
                Err(rollback) => Err(format!("{error}; restoring the previous publication: {rollback}")),
            };
        }
        Ok(())
    }

    pub(super) fn finish_bundle(&self, id: &str, bundle: &Bundle, commit: &Commit) -> Result<(), String> {
        bundle.clear_previous().map_err(|e| format!("cleaning up the previous publication of {id}: {e}"))?;
        self.catch_up_bookshelves(id).map_err(|e| format!("refreshing Bookshelves for {id}: {e}"))?;
        self.finish_publication_metadata(id, commit.seq, &commit.published_at)?;
        bundle.clear_record().map_err(|e| format!("clearing the pending publication of {id}: {e}"))
    }
}

fn pack_identity(filename: &str) -> Option<(&str, u32)> {
    let (doc, version) = filename.strip_suffix(".cdoc")?.rsplit_once('@')?;
    cache_builder::pack::valid_doc_id(doc).then_some((doc, version.parse().ok()?))
}

fn reserved_version(path: &Path) -> Result<u32, String> {
    let error = |e: &dyn std::fmt::Display| format!("reading version reservation {}: {e}", path.display());
    match absent(fs::read_to_string(path)).map_err(|e| error(&e))? {
        Some(version) => version.trim().parse().map_err(|e| error(&e)),
        None => Ok(0),
    }
}

/// Sync the staged tree apart from packs, whose files and directory were synced during sealing.
fn sync_tree(root: &Path, packs: &Path) -> io::Result<()> {
    for entry in fs::read_dir(root)? {
        let entry = entry?;
        let path = entry.path();
        if path == packs {
            continue;
        }
        if entry.file_type()?.is_dir() {
            sync_tree(&path, packs)?;
        } else {
            fs::File::open(path)?.sync_all()?;
        }
    }
    sync_dir(root)
}

#[cfg(test)]
mod tests {
    use super::super::testpdf::book;
    use super::super::tests::{add, live_docs, new_lib, rig_with, FakeEmbed};
    use super::*;
    use crate::{library::Library, TempDir};
    use std::process::Command;
    use std::sync::Arc;

    fn open(data: PathBuf) -> Arc<BuildService> {
        BuildService::new(data.clone(), Library::new(data, None), FakeEmbed::new(true), Default::default()).unwrap()
    }

    #[test]
    fn bundle_crash_child() {
        let Some(path) = std::env::var_os("CACHE_BUNDLE_TEST_DATA") else { return };
        let svc = open(path.into());
        let meta = super::super::lock(&svc.st).libs[0].clone();
        let bundle = Bundle::new(svc.live_dir(&meta.id));
        let cut = std::env::var("CACHE_BUNDLE_TEST_CUT").unwrap();
        if cut == "partial" {
            fs::create_dir(&bundle.stage).unwrap();
            fs::write(bundle.stage.join("documents.tsv"), b"unfinished").unwrap();
            std::process::exit(92);
        }
        let record = svc.prepare_bundle(&meta, &bundle).unwrap();
        if cut == "checked" {
            std::process::exit(92);
        }
        bundle.write_record(&record).unwrap();
        if cut == "record" {
            std::process::exit(92);
        }
        if cut == "exchanged" {
            exchange_directories(&bundle.stage, &bundle.live).unwrap();
            sync_dir(bundle.parent()).unwrap();
            std::process::exit(92);
        }
        fs::rename(&bundle.live, &bundle.previous).unwrap();
        if cut == "old-moved" {
            std::process::exit(92);
        }
        fs::rename(&bundle.stage, &bundle.live).unwrap();
        if cut == "switched" {
            std::process::exit(92);
        }
        if matches!(cut.as_str(), "switched-missing" | "switched-damaged" | "switched-unsealed-damaged" | "switched-legacy-sealed-damaged" | "old-cleaned-damaged") {
            if cut == "old-cleaned-damaged" {
                bundle.clear_previous().unwrap();
            }
            let book = meta.books.iter().find(|book| book.title == "New").unwrap();
            let packs = bundle.live.join("packs");
            let path = packs.join(pack_file_name(&book.doc_id, book.doc_version));
            if cut == "switched-missing" {
                fs::remove_file(path).unwrap();
            } else if matches!(cut.as_str(), "switched-unsealed-damaged" | "switched-legacy-sealed-damaged") {
                fs::remove_file(bundle.live.join(PACK_CHECKSUMS)).unwrap();
                let bytes = fs::read(&path).unwrap();
                write_bytes_atomic(&path, &bytes[..bytes.len() - 9]).unwrap();
                if cut == "switched-legacy-sealed-damaged" {
                    // The old publisher wrote digests without reading the payload.
                    let headers = published_headers(&bundle.live, &packs).unwrap();
                    let checksums: BTreeMap<_, _> = headers.values().map(|header| {
                        let name = pack_file_name(&header.doc_id, header.doc_version);
                        let hash = pack_checksum(&packs.join(&name)).unwrap().to_hex().to_string();
                        (name, hash)
                    }).collect();
                    write_json(&bundle.live.join(PACK_CHECKSUMS), &checksums).unwrap();
                }
            } else {
                let mut pack = cache_builder::read_pack(&path).unwrap();
                pack.pieces[0].text = "The pack still parses, with the original header.".into();
                cache_builder::write_pack(&pack, &packs).unwrap();
            }
            std::process::exit(92);
        }
        bundle.clear_previous().unwrap();
        if cut == "old-cleaned" {
            std::process::exit(92);
        }
        svc.catch_up_bookshelves(&meta.id).unwrap();
        if cut == "shelves-refreshed" {
            std::process::exit(92);
        }
        svc.finish_publication_metadata(&meta.id, record.seq, &record.published_at).unwrap();
        if cut == "metadata-saved" {
            std::process::exit(92);
        }
        assert_eq!(cut, "record-cleared");
        bundle.clear_record().unwrap();
        std::process::exit(92);
    }

    #[test]
    fn bundle_crash_cuts_never_pair_different_generations() {
        for cut in ["partial", "checked", "record", "old-moved", "exchanged", "switched", "old-cleaned", "shelves-refreshed", "metadata-saved", "record-cleared"] {
            let d = TempDir::new(cut);
            let (svc, _) = rig_with(&d, Default::default());
            let id = new_lib(&svc, "Bundle");
            add(&svc, &id, "old.pdf", &book("old bearings", 2, Some("Old")));
            svc.run_one();
            let old_points = live_docs(&svc, &id);
            add(&svc, &id, "new.pdf", &book("new altitudes", 3, Some("New")));
            add(&svc, &id, "waiting.pdf", &book("waiting", 2, None));
            svc.run_one();
            let new_points: usize = super::super::lock(&svc.st).libs[0].books.iter().map(|book| book.pieces as usize).sum();
            let bundle = Bundle::new(svc.live_dir(&id));
            let old_catalogue = fs::read(bundle.live.join("documents.tsv")).unwrap();
            drop(svc);
            let status = Command::new(std::env::current_exe().unwrap())
                .args(["--exact", "libbuild::generation::tests::bundle_crash_child"])
                .env("CACHE_BUNDLE_TEST_DATA", &d.0)
                .env("CACHE_BUNDLE_TEST_CUT", cut)
                .status().unwrap();
            assert_eq!(status.code(), Some(92), "{cut}");

            let new = !matches!(cut, "partial" | "checked" | "record" | "old-moved");
            for _ in 0..2 {
                let svc = open(d.0.clone());
                let version = if new { 2 } else { 1 };
                let settings: serde_json::Value = serde_json::from_slice(&fs::read(bundle.live.join(SETTINGS_FILE)).unwrap()).unwrap();
                assert_eq!(settings["version"], version.to_string(), "{cut}");
                assert_eq!(live_docs(&svc, &id), if new { new_points } else { old_points }, "{cut}");
                let catalogue = fs::read(bundle.live.join("documents.tsv")).unwrap();
                assert_eq!(catalogue != old_catalogue, new, "{cut}");
                let keywords = bundle.live.join(incremental::PUBLISHED_KEYWORDS).join("library");
                assert_eq!(fs::read_dir(keywords).unwrap().count(), 1, "{cut}");
                let meta = &super::super::lock(&svc.st).libs[0];
                assert_eq!(meta.publish_seq, version, "{cut}");
                assert_eq!(meta.dirty, !new, "{cut}");
                assert!(!bundle.has_pending() && !bundle.stage.exists() && !bundle.previous.exists(), "{cut}");
            }
        }
    }

    #[test]
    fn deleted_pack_remains_in_the_rolled_back_generation() {
        let d = TempDir::new("deleted-pack-rollback");
        let (svc, _) = rig_with(&d, Default::default());
        let id = new_lib(&svc, "Deleted pack");
        add(&svc, &id, "old.pdf", &book("old bearings", 2, Some("Old")));
        add(&svc, &id, "other.pdf", &book("other altitudes", 3, Some("Other")));
        svc.run_one();
        svc.run_one();
        let meta = super::super::lock(&svc.st).libs[0].clone();
        let doc = &meta.books[0].doc_id;
        let name = pack_file_name(doc, meta.books[0].doc_version);
        let bundle = Bundle::new(svc.live_dir(&id));
        let public = bundle.live.join("packs").join(&name);
        let old = fs::read(&public).unwrap();
        svc.delete_book(&id, doc).unwrap();
        assert!(!svc.packs_dir(&id).join(&name).exists());
        assert_eq!(fs::read(&public).unwrap(), old);

        // Restart with the durable deletion, then cut after the old bundle moves.
        drop(svc);
        let status = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "libbuild::generation::tests::bundle_crash_child"])
            .env("CACHE_BUNDLE_TEST_DATA", &d.0)
            .env("CACHE_BUNDLE_TEST_CUT", "old-moved")
            .status().unwrap();
        assert_eq!(status.code(), Some(92));
        let svc = open(d.0.clone());
        assert_eq!(fs::read(&public).unwrap(), old);
        assert!(fs::read_to_string(bundle.live.join("documents.tsv")).unwrap().contains(doc));
        assert!(svc.book_of(&id, doc).is_none());
        svc.publish(&id).unwrap();
        assert!(!public.exists());
        assert!(!fs::read_to_string(bundle.live.join("documents.tsv")).unwrap().contains(doc));
    }

    #[test]
    #[cfg(debug_assertions)]
    fn final_review_startup_and_sync_exclude_a_generation_if_quarantine_cannot_move_it() {
        let d = TempDir::new("quarantine-move-failed");
        let (svc, _) = rig_with(&d, Default::default());
        let bad = new_lib(&svc, "Unavailable");
        let healthy = new_lib(&svc, "Healthy");
        for id in [&bad, &healthy] {
            add(&svc, id, "old.pdf", &book("old bearings", 2, Some("Old")));
            svc.run_one();
        }
        let root = svc.libs_dir();
        let engine = cache_sync::SyncEngine::open(serde_json::from_value(serde_json::json!({
            "dir": d.0.join("test-sync"), "name": "Offline fixture", "reticulum": false
        })).unwrap()).unwrap();
        std::thread::sleep(std::time::Duration::from_secs(6));
        let before = engine.test_scan_share("libraries", &root).unwrap();
        let catalogue = format!("{bad}/documents.tsv");
        assert!(before["files"][&catalogue]["hash"].is_string());
        add(&svc, &bad, "new.pdf", &book("new altitudes", 3, Some("New")));
        add(&svc, &bad, "waiting.pdf", &book("waiting", 2, None));
        svc.run_one();
        let meta = super::super::lock(&svc.st).libs.iter().find(|m| m.id == bad).unwrap().clone();
        let bundle = Bundle::new(svc.live_dir(&bad));
        let record = svc.prepare_bundle(&meta, &bundle).unwrap();
        svc.install_bundle(&bundle, &record).unwrap();
        bundle.clear_previous().unwrap();
        let new = meta.books.iter().find(|b| b.title == "New").unwrap();
        fs::remove_file(bundle.live.join("packs").join(pack_file_name(&new.doc_id, new.doc_version))).unwrap();
        let old = meta.books.iter().find(|b| b.title == "Old").unwrap();
        let old_pack = pack_file_name(&old.doc_id, old.doc_version);
        fs::remove_file(bundle.live.join("packs").join(&old_pack)).unwrap();
        fs::write(&bundle.rejected, b"block quarantine").unwrap();
        drop(svc);
        let recovery = BuildService::recover_shards(&d.0).unwrap();
        assert!(bundle.live.join("shard").is_dir());
        assert!(recovery.errors.contains_key(&bad));
        std::thread::sleep(std::time::Duration::from_secs(6));
        let after = engine.test_scan_share("libraries", &root).unwrap();
        assert_eq!(after["files"][&catalogue], before["files"][&catalogue]);
        let key = format!("{bad}/packs/{old_pack}");
        assert_eq!(after["files"][&key], before["files"][&key]);
        assert_eq!(recovery.unavailable, std::collections::BTreeSet::from([bad]));
        assert!(!recovery.errors.contains_key(&healthy));
    }

    #[test]
    fn space_admission_preserves_the_old_generation_and_a_restart_can_retry() {
        let d = TempDir::new("publish-space-full");
        let (svc, _) = rig_with(&d, Default::default());
        let id = new_lib(&svc, "Publication budget");
        add(&svc, &id, "old.pdf", &book("old bearings", 2, Some("Old")));
        svc.run_one();
        let old = live_docs(&svc, &id);
        add(&svc, &id, "new.pdf", &book("new altitudes", 3, Some("New")));
        add(&svc, &id, "waiting.pdf", &book("waiting", 2, None));
        svc.run_one();
        *super::super::lock(&svc.publish_available) = Some(1);
        let bundle = Bundle::new(svc.live_dir(&id));
        let error = svc.publish(&id).unwrap_err();
        assert!(error.contains("Not enough space") && error.contains("reserve"), "{error}");
        assert_eq!(live_docs(&svc, &id), old);
        assert!(!bundle.stage.exists() && !bundle.has_pending());
        drop(svc);

        let svc = open(d.0.clone());
        assert_eq!(live_docs(&svc, &id), old);
        svc.publish(&id).unwrap();
        assert!(live_docs(&svc, &id) > old);
    }

    #[test]
    fn deleting_the_last_book_publishes_even_below_the_build_reserve() {
        let d = TempDir::new("empty-publication-low-space");
        let (svc, _) = rig_with(&d, Default::default());
        let id = new_lib(&svc, "Remove final book");
        add(&svc, &id, "only.pdf", &book("alpine bearings", 3, Some("Old")));
        svc.run_one();
        let doc = super::super::lock(&svc.st).libs[0].books[0].doc_id.clone();
        *super::super::lock(&svc.publish_available) = Some(1);
        svc.delete_book(&id, &doc).unwrap();
        svc.publish(&id).unwrap();
        let live = svc.live_dir(&id);
        assert!(live.is_dir());
        assert!(!live.join("shard").exists());
        assert_eq!(fs::read_dir(live.join("packs")).unwrap().count(), 0);
    }

    #[cfg(unix)]
    #[test]
    fn staging_budgets_linked_packs_and_a_moved_keyword_snapshot_once() {
        const MIB: u64 = 1024 * 1024;
        let d = TempDir::new("estimate-linked-packs");
        let live = d.0.join("library");
        let snapshot = live.join(incremental::PUBLISHED_KEYWORDS);
        fs::create_dir_all(&snapshot).unwrap();
        fs::File::create(snapshot.join("index")).unwrap().set_len(96 * MIB).unwrap();
        let packs = d.0.join("work-packs");
        fs::create_dir(&packs).unwrap();
        fs::File::create(packs.join("book@1.cdoc")).unwrap().set_len(2048 * MIB).unwrap();
        let bundle = Bundle::new(live);
        // 256 MiB of vectors, 96 MiB of keywords and the 256 MiB reserve.
        bundle.require_stage_space(256 * MIB, &packs, &|_| Ok(608 * MIB)).unwrap();
        assert!(bundle.require_stage_space(256 * MIB, &packs, &|_| Ok(608 * MIB - 1)).is_err());
    }

    #[test]
    fn a_pack_with_a_valid_header_and_truncated_payload_cannot_be_sealed() {
        let d = TempDir::new("truncated-payload-before-seal");
        let (svc, _) = rig_with(&d, Default::default());
        let id = new_lib(&svc, "Packed books");
        add(&svc, &id, "old.pdf", &book("old bearings", 3, Some("Old")));
        svc.run_one();
        let old = live_docs(&svc, &id);
        add(&svc, &id, "new.pdf", &book("new altitudes", 9, Some("New")));
        add(&svc, &id, "waiting.pdf", &book("waiting", 2, None));
        svc.run_one();
        let meta = super::super::lock(&svc.st).libs[0].clone();
        let new = meta.books.iter().find(|b| b.title == "New").unwrap();
        let path = svc.packs_dir(&id).join(pack_file_name(&new.doc_id, new.doc_version));
        let bytes = fs::read(&path).unwrap();
        fs::write(&path, &bytes[..bytes.len() - 9]).unwrap();
        assert!(cache_builder::pack::read_header(&path).is_ok());
        assert!(cache_builder::read_pack(&path).is_err());
        let error = svc.publish(&id).unwrap_err();
        assert!(error.contains("pack"), "{error}");
        assert_eq!(live_docs(&svc, &id), old);
        drop(svc);
        fs::write(&path, bytes).unwrap();
        let svc = open(d.0.clone());
        svc.publish(&id).unwrap();
        assert!(live_docs(&svc, &id) > old);
    }

    #[test]
    #[cfg(unix)]
    fn unchanged_packs_get_a_reusable_seal_and_changed_packs_do_not() {
        let d = TempDir::new("pack-seal-reuse");
        let (svc, _) = rig_with(&d, Default::default());
        let id = new_lib(&svc, "Packed books");
        add(&svc, &id, "old.pdf", &book("old bearings", 3, Some("Old")));
        svc.run_one();
        let bundle = Bundle::new(svc.live_dir(&id));
        let read_seal = |root: &Path| -> serde_json::Value {
            serde_json::from_slice(&fs::read(root.join(PACK_CHECKSUMS)).unwrap()).unwrap()
        };
        let meta = super::super::lock(&svc.st).libs[0].clone();
        let book = &meta.books[0];
        let name = pack_file_name(&book.doc_id, book.doc_version);
        let first = read_seal(&bundle.live);
        assert!(first[&name]["stamp"].is_object(), "the seal cannot recognize an unchanged file");
        let previous = serde_json::from_value(first.clone()).unwrap();
        svc.prepare_bundle(&meta, &bundle).unwrap();
        assert_eq!(first, read_seal(&bundle.stage));
        let packs = bundle.stage.join("packs");
        let headers = published_headers(&bundle.stage, &packs).unwrap();
        assert_eq!(seal_packs(&packs, &headers, &previous).unwrap().1.reused, 1);
        bundle.clear_stage().unwrap();

        let work_pack = svc.packs_dir(&id).join(&name);
        let mut changed = cache_builder::read_pack(&work_pack).unwrap();
        changed.pieces[0].text.push_str(" Revised text.");
        cache_builder::write_pack(&changed, &svc.packs_dir(&id)).unwrap();
        svc.prepare_bundle(&meta, &bundle).unwrap();
        assert_ne!(first[&name]["hash"], read_seal(&bundle.stage)[&name]["hash"]);
        assert_eq!(seal_packs(&packs, &headers, &previous).unwrap().1.reused, 0);
        assert_eq!(first, read_seal(&bundle.live));
    }

    #[test]
    fn corrupt_installed_pack_recovers_without_exposing_its_shard() {
        for cut in ["switched-missing", "switched-damaged", "switched-unsealed-damaged", "switched-legacy-sealed-damaged", "old-cleaned-damaged"] {
            let d = TempDir::new(cut);
            let (svc, _) = rig_with(&d, Default::default());
            let id = new_lib(&svc, "Bundle");
            add(&svc, &id, "old.pdf", &book("old bearings", 2, Some("Old")));
            svc.run_one();
            let old = live_docs(&svc, &id);
            add(&svc, &id, "new.pdf", &book("new altitudes", 3, Some("New")));
            add(&svc, &id, "waiting.pdf", &book("waiting", 2, None));
            svc.run_one();
            drop(svc);
            let status = Command::new(std::env::current_exe().unwrap())
                .args(["--exact", "libbuild::generation::tests::bundle_crash_child"])
                .env("CACHE_BUNDLE_TEST_DATA", &d.0)
                .env("CACHE_BUNDLE_TEST_CUT", cut)
                .status().unwrap();
            assert_eq!(status.code(), Some(92), "{cut}");

            let svc = open(d.0.clone());
            assert!(super::super::lock(&svc.st).libs[0].publish_error.is_some(), "{cut}");
            if cut == "old-cleaned-damaged" {
                assert!(!svc.live_dir(&id).join("shard").exists());
            } else {
                assert_eq!(live_docs(&svc, &id), old, "{cut}");
            }
            drop(svc);
            let svc = open(d.0.clone());
            assert!(super::super::lock(&svc.st).libs[0].publish_error.is_some(), "{cut}");
            assert!(!Bundle::new(svc.live_dir(&id)).has_pending(), "{cut}");
            svc.publish(&id).unwrap();
            assert!(live_docs(&svc, &id) > old, "{cut}");
            let state = super::super::lock(&svc.st);
            assert!(state.libs[0].publish_error.is_none(), "{cut}");
            assert_eq!(state.libs[0].publish_seq, 3, "{cut}");
        }
    }
}
