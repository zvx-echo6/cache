//! Library sources: a Qdrant collection's shard opened read-only with Qdrant Edge.
//!
//! Settings, unpacking, the segment manifest, opening, dense (vector) search with the leave-out post-filter,
//! keyword lists (the library's own scored text index, or the device Tantivy index built by `index_library`)
//! and reading a point.

use crate::conv::Cite;
use crate::error::{Error, ErrorCode, Result};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;
use crate::html;
use crate::idxsnap::{self, SnapSlot};
use crate::index::{self, IndexState};
use crate::libindex::{self, LibOpenIndex};
use crate::libreg::{self, LibEntry, ShardCell};
use common::universal_io::{MmapFile, MmapFs};
use edge::{
    Condition, CountRequest, EdgeShard, EdgeShardRead, FieldCondition, Filter, JsonPath, LoadProfile, Match, NamedQuery, PayloadSchemaParams, PointId, QueryEnum,
    QueryRequest, QueryRequestBuilder, ReadOnlyEdgeShard, ReadOnlyEdgeShardPools, RetrieveRequest, ScoringQuery, ScrollRequest, SearchParams,
    TextIndexParams, TextQueryBuilder, VectorInternal, WithPayloadInterface, WithVector,
};
use serde_json::{json, Map, Value};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, Once, OnceLock};

pub type Shard = ReadOnlyEdgeShard<MmapFile>;

/// `hnsw_ef` for every dense search. Set here, not exposed to the app. It matters only for a library whose vectors are in an
/// HNSW graph (past Edge's indexing threshold; a small library is searched exactly). Measured on the 1.7 million-point Field
/// library (2026-11-14, 238 real queries, top 10 against exact search): 64 found 0.72 of the exact results in 2 ms, 512 found
/// 0.92 in 9 ms (exact search takes 1.7 s). A graph built with larger m / ef_construct would reach more; logged for after 1.1.
pub const HNSW_EF: usize = 512;
/// How many payloads are sampled to guess settings.
const GUESS_SAMPLE: usize = 20;
/// The most full-coverage passages whose text is read to measure how close the query words sit (best body BM25 first).
const PROXIMITY_CANDIDATES: usize = 60;
/// The bytes of a passage's text scanned for the words' nearness.
const PROXIMITY_SCAN_BYTES: usize = 16 * 1024;
/// The size past which Qdrant Edge gives a segment's vectors an HNSW graph when the shard is optimized, in KB (Edge's default
/// `indexing_threshold`, which the library builders use). A segment below it is searched by reading its vectors, which is fast.
pub const INDEXING_THRESHOLD_KB: u64 = 10_000;

/// How many KB of the library shard's vectors at `dir` are in no HNSW graph: (points - indexed vectors) x the vector's size (its
/// dimensions times the bytes of its datatype, from the segments' config), from the read-only shard's own counts. Past
/// [`INDEXING_THRESHOLD_KB`] a meaning search reads all of them: a shard built without `EdgeShard::optimize()` has every vector
/// there. 0 for a shard with no vectors.
pub fn unindexed_vectors_kb(dir: &Path) -> Result<u64> {
    let shard = open_shard_for_scroll(dir)?;
    let info = EdgeShardRead::info(&shard).map_err(|e| op_internal("reading the shard's counts", e))?;
    let unindexed = info.points_count.saturating_sub(info.indexed_vectors_count) as u64;
    if unindexed == 0 {
        return Ok(0);
    }
    // the vector's size from any segment's config (every segment of a library shard has the same vector)
    let mut bytes_per_vector = 0u64;
    if let Ok(rd) = std::fs::read_dir(dir.join("segments")) {
        for e in rd.flatten() {
            let Ok(text) = std::fs::read_to_string(e.path().join("segment.json")) else { continue };
            let Ok(j) = serde_json::from_str::<Value>(&text) else { continue };
            let Some(v) = j["config"]["vector_data"].as_object().and_then(|m| m.values().next()) else { continue };
            let dims = v["size"].as_u64().unwrap_or(0);
            let width = match v["datatype"].as_str() {
                Some("float16") => 2,
                Some("uint8") => 1,
                _ => 4,
            };
            bytes_per_vector = dims * width;
            break;
        }
    }
    Ok(unindexed * bytes_per_vector / 1024)
}

/// The segment manifest file Qdrant Edge's read-only open requires, at the shard root.
pub const MANIFEST_FILE: &str = "segments_manifest.json";

static INIT: Once = Once::new();

/// Qdrant's global feature flags must be initialised once, with the defaults, before any Edge use.
pub fn ensure_init() {
    INIT.call_once(|| common::flags::init_feature_flags(common::flags::FeatureFlags::default()));
}

fn op_io(what: &str, e: impl std::fmt::Display) -> Error {
    Error::io(format!("{what}: {e}"))
}

/// Runs `f` with a stop flag that is set once `limit` has passed (never with `None`; at once with a zero limit). A timer thread
/// waits on a channel and is told to end as soon as `f` returns, so a search that finishes in time costs no wait.
pub fn with_time_limit<T>(limit: Option<Duration>, f: impl FnOnce(&Arc<AtomicBool>) -> T) -> T {
    let stop = Arc::new(AtomicBool::new(false));
    let Some(limit) = limit else { return f(&stop) };
    if limit.is_zero() {
        stop.store(true, Ordering::Relaxed);
        return f(&stop);
    }
    let (done, wait) = std::sync::mpsc::channel::<()>();
    let flag = stop.clone();
    let timer = std::thread::spawn(move || {
        if let Err(std::sync::mpsc::RecvTimeoutError::Timeout) = wait.recv_timeout(limit) {
            flag.store(true, Ordering::Relaxed);
        }
    });
    let out = f(&stop);
    let _ = done.send(());
    let _ = timer.join();
    out
}

fn op_internal(what: &str, e: impl std::fmt::Display) -> Error {
    Error::internal(format!("{what}: {e}"))
}

// ---------------------------------------------------------------------------------------------------------
// Settings

#[derive(Debug, Clone, Default, PartialEq)]
pub struct Fields {
    pub title: Option<String>,
    pub title_fallback: Option<String>,
    /// Required in a settings object; empty only while guessing found nothing.
    pub text: String,
    pub summary: Option<String>,
    pub page: Option<String>,
    pub source_type: Option<String>,
    pub author: Option<String>,
    pub link: Option<String>,
    /// Where in the source the entry starts, in seconds (a video or audio transcript point). With `link`, a citation of
    /// the entry opens the recording at that moment. Kept beside the conversation's numbering, never in the model's text.
    pub time: Option<String>,
    pub document: Option<String>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Rule {
    Equals(String, Value),
    IsSet(String, bool),
}

impl Rule {
    pub fn field(&self) -> &str {
        match self {
            Rule::Equals(f, _) | Rule::IsSet(f, _) => f,
        }
    }

    /// Whether this rule matches the payload (and so leaves the point out).
    pub fn matches(&self, payload: &Map<String, Value>) -> bool {
        let v = get_path(payload, self.field());
        match self {
            Rule::IsSet(_, want) => is_set(v) == *want,
            Rule::Equals(_, expected) => match v {
                None => false,
                Some(Value::Array(a)) if !expected.is_array() => a.iter().any(|x| json_eq(x, expected)),
                Some(x) => json_eq(x, expected),
            },
        }
    }
}

fn json_eq(a: &Value, b: &Value) -> bool {
    match (a, b) {
        (Value::Number(x), Value::Number(y)) => x.as_f64() == y.as_f64(),
        _ => a == b,
    }
}

/// A field counts as set when it exists and is not null, an empty array or an empty string (what Qdrant's
/// "is empty" condition treats as empty, which is what the leave-out rule was measured against).
fn is_set(v: Option<&Value>) -> bool {
    match v {
        None | Some(Value::Null) => false,
        Some(Value::Array(a)) => !a.is_empty(),
        Some(Value::String(s)) => !s.is_empty(),
        Some(_) => true,
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Embedding {
    /// The dense vector's name; "" is the default vector.
    pub vector: String,
    pub model: String,
    pub sha256: String,
    pub dims: Option<usize>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct LibrarySettings {
    pub library_id: String,
    /// The builder's label for this copy of the library (optional). Two copies with the same `library_id` are
    /// versions of one library; the app shows this when one replaces the other.
    pub version: Option<String>,
    pub title: String,
    pub fields: Fields,
    pub leave_out: Vec<Rule>,
    pub embedding: Embedding,
    /// The settings key: "auto" | "on" | "off".
    pub keyword_index: String,
    /// The lowest best-match cosine at which this library counts as having a strong match for a query (`strong_match_min`).
    /// None: no gate (every result is shown, as before). Valid only for this library's embedding model.
    pub strong_match_min: Option<f32>,
    /// True when the settings were guessed from the payload (no settings object was given).
    pub guessed: bool,
}

impl LibrarySettings {
    /// The settings in the v1 layout, plus `"guessed"`. Shown by `cs_status`.
    pub fn to_json(&self) -> Value {
        let f = &self.fields;
        let mut v = json!({
            "format": 1,
            "library_id": self.library_id,
            "version": self.version,
            "title": self.title,
            "fields": {
                "title": f.title, "title_fallback": f.title_fallback, "text": f.text, "summary": f.summary,
                "page": f.page, "source_type": f.source_type, "author": f.author, "link": f.link,
                "time": f.time, "document": f.document,
            },
            "leave_out": self.leave_out.iter().map(|r| match r {
                Rule::Equals(field, v) => json!({"field": field, "equals": v}),
                Rule::IsSet(field, b) => json!({"field": field, "is_set": b}),
            }).collect::<Vec<_>>(),
            "embedding": {
                "vector": self.embedding.vector, "model": self.embedding.model,
                "sha256": self.embedding.sha256, "dims": self.embedding.dims,
            },
            "keyword_index": self.keyword_index,
            "guessed": self.guessed,
        });
        if let Some(m) = self.strong_match_min {
            v["strong_match_min"] = json!((m as f64 * 1e4).round() / 1e4);
        }
        v
    }

    /// The payload fields the core reads: text, title(s), summary, page, source_type, author, link, time, document and
    /// the fields the leave-out rules look at.
    pub fn payload_fields(&self) -> Vec<String> {
        let f = &self.fields;
        let mut v: Vec<String> = vec![f.text.clone()];
        for n in [&f.title, &f.title_fallback, &f.summary, &f.page, &f.source_type, &f.author, &f.link, &f.time, &f.document].into_iter().flatten() {
            v.push(n.clone());
        }
        for r in &self.leave_out {
            v.push(r.field().to_string());
        }
        if f.page.as_deref() == Some("page") {
            v.push("page_end".to_string());
        }
        v.push(PIECE_FIELD.to_string());
        v.sort();
        v.dedup();
        v
    }

    pub fn payload_selector(&self) -> WithPayloadInterface {
        let parsed: std::result::Result<Vec<JsonPath>, ()> =
            self.payload_fields().iter().map(|s| s.parse::<JsonPath>().map_err(|_| ())).collect();
        match parsed {
            Ok(p) => WithPayloadInterface::Fields(p),
            Err(()) => WithPayloadInterface::Bool(true),
        }
    }

    /// Whether any leave-out rule matches the payload.
    pub fn left_out(&self, p: &Map<String, Value>) -> bool {
        self.leave_out.iter().any(|r| r.matches(p))
    }

    /// A mapped text field of the payload as text (None when unmapped, missing or blank).
    pub fn field_text(&self, p: &Map<String, Value>, name: &Option<String>) -> Option<String> {
        name.as_ref().and_then(|n| get_path(p, n)).and_then(scalar_text)
    }

    /// The point's title: the mapped title, else the fallback.
    pub fn base_title(&self, p: &Map<String, Value>) -> String {
        let f = &self.fields;
        self.field_text(p, &f.title).or_else(|| self.field_text(p, &f.title_fallback)).unwrap_or_default()
    }

    /// The mapped main text of the payload.
    pub fn main_text(&self, p: &Map<String, Value>) -> Option<String> {
        get_path(p, &self.fields.text).and_then(scalar_text)
    }

    /// Parse the v1 settings object. Unknown keys are ignored.
    pub fn parse(v: &Value) -> Result<LibrarySettings> {
        let o = v.as_object().ok_or_else(|| Error::bad_json("library settings must be an object"))?;
        if let Some(fv) = o.get("format") {
            if fv.as_u64() != Some(1) {
                return Err(Error::unsupported(format!("library settings format {fv} is not supported")));
            }
        }
        let library_id = req_str(o, "library_id", "settings")?;
        // a label, written as a string or a whole number (both kept as text)
        let version = match o.get("version") {
            None | Some(Value::Null) => None,
            Some(Value::String(s)) if s.trim().is_empty() => None,
            Some(Value::String(s)) => Some(s.trim().to_string()),
            Some(Value::Number(n)) if n.is_u64() => Some(n.to_string()),
            Some(_) => return Err(Error::bad_json("settings.version must be a string or a whole number")),
        };
        let title = opt_str(o, "title", "settings")?.unwrap_or_else(|| library_id.clone());
        let fo = match o.get("fields") {
            Some(Value::Object(f)) => f,
            _ => return Err(Error::bad_json("library settings need a \"fields\" object")),
        };
        let fields = Fields {
            title: opt_str(fo, "title", "fields")?,
            title_fallback: opt_str(fo, "title_fallback", "fields")?,
            text: opt_str(fo, "text", "fields")?
                .ok_or_else(|| Error::bad_json("library settings need fields.text"))?,
            summary: opt_str(fo, "summary", "fields")?,
            page: opt_str(fo, "page", "fields")?,
            source_type: opt_str(fo, "source_type", "fields")?,
            author: opt_str(fo, "author", "fields")?,
            link: opt_str(fo, "link", "fields")?,
            time: opt_str(fo, "time", "fields")?,
            document: opt_str(fo, "document", "fields")?,
        };
        let mut leave_out = Vec::new();
        match o.get("leave_out") {
            None | Some(Value::Null) => {}
            Some(Value::Array(a)) => {
                for r in a {
                    let ro = r.as_object().ok_or_else(|| Error::bad_json("leave_out rules must be objects"))?;
                    let field = req_str(ro, "field", "leave_out rule")?;
                    if let Some(eq) = ro.get("equals") {
                        leave_out.push(Rule::Equals(field, eq.clone()));
                    } else if let Some(s) = ro.get("is_set") {
                        let b = s.as_bool().ok_or_else(|| Error::bad_json("leave_out is_set must be true or false"))?;
                        leave_out.push(Rule::IsSet(field, b));
                    } else {
                        return Err(Error::bad_json("a leave_out rule needs \"equals\" or \"is_set\""));
                    }
                }
            }
            Some(_) => return Err(Error::bad_json("leave_out must be an array")),
        }
        let embedding = match o.get("embedding") {
            None | Some(Value::Null) => Embedding { vector: String::new(), model: String::new(), sha256: String::new(), dims: None },
            Some(Value::Object(e)) => Embedding {
                vector: match e.get("vector") {
                    None | Some(Value::Null) => String::new(),
                    Some(Value::String(s)) => s.clone(),
                    Some(_) => return Err(Error::bad_json("embedding.vector must be a string")),
                },
                model: opt_str(e, "model", "embedding")?.unwrap_or_default(),
                sha256: opt_str(e, "sha256", "embedding")?.unwrap_or_default(),
                dims: match e.get("dims") {
                    None | Some(Value::Null) => None,
                    Some(d) => Some(d.as_u64().ok_or_else(|| Error::bad_json("embedding.dims must be a number"))? as usize),
                },
            },
            Some(_) => return Err(Error::bad_json("embedding must be an object")),
        };
        let keyword_index = match o.get("keyword_index") {
            None | Some(Value::Null) => "auto".to_string(),
            Some(Value::String(s)) if matches!(s.as_str(), "auto" | "on" | "off") => s.clone(),
            Some(_) => return Err(Error::bad_json("keyword_index must be \"auto\", \"on\" or \"off\"")),
        };
        let strong_match_min = match o.get("strong_match_min") {
            None | Some(Value::Null) => None,
            Some(Value::Number(n)) if n.as_f64().is_some_and(|x| (0.0..=1.0).contains(&x)) => n.as_f64().map(|x| x as f32),
            Some(_) => return Err(Error::bad_json("strong_match_min must be a number from 0 to 1")),
        };
        Ok(LibrarySettings { library_id, version, title, fields, leave_out, embedding, keyword_index, strong_match_min, guessed: false })
    }
}

fn opt_str(o: &Map<String, Value>, k: &str, ctx: &str) -> Result<Option<String>> {
    match o.get(k) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) if s.is_empty() => Ok(None),
        Some(Value::String(s)) => Ok(Some(s.clone())),
        Some(_) => Err(Error::bad_json(format!("{ctx}.{k} must be a string or null"))),
    }
}

fn req_str(o: &Map<String, Value>, k: &str, ctx: &str) -> Result<String> {
    opt_str(o, k, ctx)?.ok_or_else(|| Error::bad_json(format!("{ctx} needs \"{k}\"")))
}

fn get_path<'a>(m: &'a Map<String, Value>, path: &str) -> Option<&'a Value> {
    if let Some(v) = m.get(path) {
        return Some(v);
    }
    let mut it = path.split('.');
    let mut cur = m.get(it.next()?)?;
    for p in it {
        cur = cur.as_object()?.get(p)?;
    }
    Some(cur)
}

fn scalar_text(v: &Value) -> Option<String> {
    match v {
        Value::String(s) if !s.trim().is_empty() => Some(s.clone()),
        Value::Number(n) => Some(num_text(n)),
        _ => None,
    }
}

fn num_text(n: &serde_json::Number) -> String {
    match n.as_f64() {
        Some(f) if f.fract() == 0.0 && f.abs() < 1e15 => format!("{}", f as i64),
        _ => n.to_string(),
    }
}

// ---------------------------------------------------------------------------------------------------------
// Unpacking and the segment manifest

fn looks_like_uuid(s: &str) -> bool {
    s.len() == 36
        && s.char_indices().all(|(i, c)| if matches!(i, 8 | 13 | 18 | 23) { c == '-' } else { c.is_ascii_hexdigit() })
}

/// Write `segments_manifest.json` at the shard root: every `segments/<uuid>` directory listed as "active".
/// Returns the number of segments listed. Replaces an existing file (atomically, by rename).
pub fn write_segments_manifest(shard_dir: &Path) -> Result<usize> {
    let segs = shard_dir.join("segments");
    let rd = std::fs::read_dir(&segs).map_err(|e| {
        if e.kind() == std::io::ErrorKind::NotFound {
            Error::not_found(format!("{} has no segments directory", shard_dir.display()))
        } else {
            op_io(&format!("reading {}", segs.display()), e)
        }
    })?;
    let mut names: Vec<String> = Vec::new();
    for ent in rd {
        let ent = ent.map_err(|e| op_io("reading segments", e))?;
        let name = ent.file_name().to_string_lossy().into_owned();
        if ent.path().is_dir() && looks_like_uuid(&name) {
            names.push(name.to_ascii_lowercase());
        }
    }
    if names.is_empty() {
        return Err(Error::unsupported(format!("{} has no segments", shard_dir.display())));
    }
    names.sort();
    let mut m = Map::new();
    for n in &names {
        m.insert(n.clone(), Value::String("active".into()));
    }
    // A shard's files are checksummed into exported libraries. Keep mutable
    // lock bookkeeping outside that immutable data tree.
    let writer = cache_temp::Writer::external(&shard_dir.join(MANIFEST_FILE)).map_err(|e| op_io("locking manifest", e))?;
    writer.legacy(&format!("{MANIFEST_FILE}."), ".tmp", true).map_err(|e| op_io("recovering manifest", e))?;
    let tmp = writer.path().to_path_buf();
    std::fs::write(&tmp, serde_json::to_vec(&Value::Object(m)).expect("json")).map_err(|e| op_io("writing manifest", e))?;
    std::fs::rename(&tmp, shard_dir.join(MANIFEST_FILE)).map_err(|e| op_io("writing manifest", e))?;
    Ok(names.len())
}

/// Write the manifest only when it is missing. Returns whether it wrote one.
pub fn ensure_segments_manifest(shard_dir: &Path) -> Result<bool> {
    if shard_dir.join(MANIFEST_FILE).exists() {
        return Ok(false);
    }
    write_segments_manifest(shard_dir)?;
    Ok(true)
}

/// What `segments_manifest.json` lists, checked against the folders: `count` segments listed, `present` of them
/// are folders under `segments/`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Listed {
    pub count: usize,
    pub present: usize,
}

/// Read `segments_manifest.json` without writing anything. `None` when the file is missing, unreadable or not a
/// JSON object (a library with no manifest cannot be checked for missing segments).
pub fn manifest_listed(shard_dir: &Path) -> Option<Listed> {
    let text = std::fs::read(shard_dir.join(MANIFEST_FILE)).ok()?;
    let Value::Object(m) = serde_json::from_slice::<Value>(&text).ok()? else { return None };
    let present = m.keys().filter(|id| shard_dir.join("segments").join(id).is_dir()).count();
    Some(Listed { count: m.len(), present })
}

/// The `damaged` error: the manifest lists `listed` segments and only `found` are there (or opened).
pub fn damaged_error(shard_dir: &Path, listed: usize, found: usize) -> Error {
    Error::damaged(format!(
        "the library is incomplete: segments_manifest.json lists {listed} segments and {found} were found in {}; nothing was changed",
        shard_dir.display()
    ))
}

/// The cheap check before a library is touched: `damaged` when the manifest lists a segment whose folder is
/// missing. With `open`, also opens the library read-only once (the cheap scroll profile, uncounted, nothing
/// kept) and compares the segments the open found (it drops a segment whose files are gone without an error).
/// No manifest, no check. Writes nothing.
pub fn check_not_damaged(shard_dir: &Path, open: bool) -> Result<()> {
    let Some(l) = manifest_listed(shard_dir) else { return Ok(()) };
    if l.present < l.count {
        return Err(damaged_error(shard_dir, l.count, l.present));
    }
    if open && l.count > 0 {
        let n = opens_read_only(shard_dir)?;
        if n < l.count {
            return Err(damaged_error(shard_dir, l.count, n));
        }
    }
    Ok(())
}

/// Unpack a Qdrant shard snapshot into `dir` (created if missing) and write its manifest.
/// Returns the number of segments. For jobs and the CLI.
pub fn unpack_library(snapshot_file: &Path, dir: &Path) -> Result<usize> {
    ensure_init();
    std::fs::create_dir_all(dir).map_err(|e| op_io(&format!("creating {}", dir.display()), e))?;
    EdgeShard::unpack_snapshot(snapshot_file, dir).map_err(|e| op_io("unpacking snapshot", e))?;
    write_segments_manifest(dir)
}

// ---------------------------------------------------------------------------------------------------------
// Opening

/// An open library.
pub struct LibSlot {
    pub path: PathBuf,
    pub index_dir: Option<PathBuf>,
    pub settings: LibrarySettings,
    /// The read-only shard. An `update_library` job takes it out of the cell (see `libreg`); use `shard.get()`.
    pub shard: Arc<ShardCell>,
    /// This library's entry in the process-wide registry, and the generation it was opened at: a handle that sees
    /// a newer generation reopens the library (an update changed its files).
    pub entry: Arc<LibEntry>,
    pub seen_gen: u64,
    /// The settings object as the handle was given it (`None` when guessed); set by the handle.
    pub given: Option<Value>,
    pub docs: usize,
    /// The opened device keyword index in `index_dir` (reopened when it changes on disk).
    pub kw: Option<LibOpenIndex>,
    /// The `indexes_dir` of the sources config (set by the handle): where this library's snapshot lives.
    pub indexes_dir: Option<PathBuf>,
    /// The library's device index snapshot (kind `library`), once one is published and verified.
    pub snap: SnapSlot<LibOpenIndex>,
    /// The collection has a BM25-scored text index on the mapped text field.
    pub own_scoring: bool,
    /// The library's points lack `doc_id`/`doc_version` (see [`whole_library_only`]).
    pub whole_library_only: bool,
}

fn new_snap_slot() -> SnapSlot<LibOpenIndex> {
    SnapSlot::new(idxsnap::KIND_LIBRARY, |dir, m| {
        LibOpenIndex::open(dir, m.tokenizer.as_ref().map(|t| t.name.as_str()).unwrap_or(libindex::TOKENIZER))
    })
}

/// The library's folder name, used as its id and title when settings are guessed.
pub(crate) fn dir_name(path: &Path) -> String {
    path.file_name().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default()
}

/// Settings for a library: parsed from `given` or, without it, guessed from a payload sample and the shard.
pub fn resolve_settings(shard: &Shard, path: &Path, given: Option<&Value>) -> Result<LibrarySettings> {
    match given {
        Some(v) => {
            let mut s = LibrarySettings::parse(v)?;
            if s.embedding.dims.is_none() {
                s.embedding.dims = vector_dims(shard, &s.embedding.vector);
            }
            Ok(s)
        }
        None => guess_settings(shard, path),
    }
}

fn vector_dims(shard: &Shard, vector: &str) -> Option<usize> {
    EdgeShardRead::config_snapshot(shard).vectors.get(vector).map(|p| p.size)
}

fn guess_settings(shard: &Shard, path: &Path) -> Result<LibrarySettings> {
    let mut sr = ScrollRequest::new();
    sr.limit = Some(GUESS_SAMPLE);
    sr.with_payload = Some(WithPayloadInterface::Bool(true));
    sr.with_vector = WithVector::Bool(false);
    let (recs, _) = EdgeShardRead::scroll(shard, sr).map_err(|e| op_internal("sampling payloads", e))?;
    let present = |name: &str| -> bool {
        recs.iter().any(|r| r.payload.as_ref().map(|p| is_set(get_path(&p.0, name))).unwrap_or(false))
    };
    let first = |names: &[&str]| -> Option<String> { names.iter().find(|n| present(n)).map(|n| n.to_string()) };
    let only = |name: &str| -> Option<String> { present(name).then(|| name.to_string()) };
    let text = first(&["content", "text", "body"]).ok_or_else(|| {
        Error::unsupported("cannot guess the library settings: no content, text or body field in the payload sample")
    })?;
    let id = dir_name(path);
    Ok(LibrarySettings {
        library_id: id.clone(),
        version: None,
        title: id,
        fields: Fields {
            title: first(&["title", "name"]),
            title_fallback: only("book_title"),
            text,
            summary: only("summary"),
            page: only("_start_page"),
            source_type: only("source_type"),
            author: only("book_author"),
            link: None,
            time: None,
            document: only("doc_hash"),
        },
        leave_out: Vec::new(),
        embedding: Embedding { vector: String::new(), model: String::new(), sha256: String::new(), dims: vector_dims(shard, "") },
        keyword_index: "auto".into(),
        strong_match_min: None,
        guessed: true,
    })
}

/// The payload field every point of a Cache library carries: the stable id of its source document (a non-empty
/// string, the same across versions of the document). See docs/LIBRARY-FORMAT.md.
pub const DOC_ID_FIELD: &str = "doc_id";
/// The optional payload field with the passage's position in its document: a whole number from 0 (the `index` in the
/// point id formula). Read by `read_document` to put a document's passages in order. See docs/LIBRARY-FORMAT.md.
pub const PIECE_FIELD: &str = "piece";
/// Most points `read_document` collects for one document.
pub const DOC_MAX_POINTS: usize = 5000;
/// The payload field with the document's version: a whole number, 1 for the first.
pub const DOC_VERSION_FIELD: &str = "doc_version";

/// Whether a point's payload carries its document's identity (`doc_id` and `doc_version`, fixed names).
pub fn has_document_identity(p: &Map<String, Value>) -> bool {
    let id = matches!(p.get(DOC_ID_FIELD), Some(Value::String(s)) if !s.is_empty());
    let version = p.get(DOC_VERSION_FIELD).and_then(Value::as_u64).is_some_and(|v| v >= 1);
    id && version
}

/// True when the library can only be updated as a whole: a sample of its first points (the same sample size as
/// the settings guess) has one without `doc_id` and `doc_version`. An empty library is not (nothing lacks them).
/// Any failure to read the sample counts as true.
pub fn whole_library_only(shard: &Shard) -> bool {
    let mut sr = ScrollRequest::new();
    sr.limit = Some(GUESS_SAMPLE);
    sr.with_payload = Some(match [DOC_ID_FIELD, DOC_VERSION_FIELD].iter().map(|f| f.parse::<JsonPath>()).collect::<std::result::Result<Vec<_>, _>>() {
        Ok(p) => WithPayloadInterface::Fields(p),
        Err(_) => WithPayloadInterface::Bool(true),
    });
    sr.with_vector = WithVector::Bool(false);
    let Ok((recs, _)) = EdgeShardRead::scroll(shard, sr) else { return true };
    let empty = Map::new();
    !recs.iter().all(|r| has_document_identity(r.payload.as_ref().map(|p| &p.0).unwrap_or(&empty)))
}

/// Whether the collection has a text index with BM25 scoring on the mapped text field. Any failure to find out
/// counts as "no".
pub fn detect_own_scoring(shard: &Shard, settings: &LibrarySettings) -> bool {
    let Ok(field) = settings.fields.text.parse::<JsonPath>() else { return false };
    let Ok(info) = EdgeShardRead::info(shard) else { return false };
    matches!(
        info.payload_schema.get(&field).and_then(|i| i.params.as_ref()),
        Some(PayloadSchemaParams::Text(TextIndexParams { scoring: Some(_), .. }))
    )
}

/// Opens of library shards per (canonical) folder, since the process started. A test hook (not in the header):
/// the update jobs promise to open the library exactly once.
fn open_counts() -> &'static Mutex<std::collections::HashMap<PathBuf, u64>> {
    static C: std::sync::OnceLock<Mutex<std::collections::HashMap<PathBuf, u64>>> = std::sync::OnceLock::new();
    C.get_or_init(|| Mutex::new(std::collections::HashMap::new()))
}

/// How many times the library at `path` has been opened read-only in this process.
#[doc(hidden)]
pub fn shard_open_count(path: &Path) -> u64 {
    let key = std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    open_counts().lock().ok().and_then(|m| m.get(&key).copied()).unwrap_or(0)
}

/// The two thread pools every library shard uses, made once and shared. A read-only shard that is not given pools makes its own:
/// `edge-search-N` and `edge-load-N`, four threads per CPU each. Every library opened (and every check that one opens) cost
/// that, so the five libraries of a start were hundreds of threads, each with its stack, for pools that are idle nearly all
/// the time. One pool of each kind, sized to the cores, is made at the first open and serves all the shards: a shard's reads
/// are a few segments at a time, and the load pool only runs while a library opens or reloads.
fn shard_pools() -> ReadOnlyEdgeShardPools {
    static POOLS: OnceLock<ReadOnlyEdgeShardPools> = OnceLock::new();
    POOLS
        .get_or_init(|| {
            let threads = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(2).clamp(2, 8);
            let pool = |name: &'static str| {
                rayon::ThreadPoolBuilder::new().num_threads(threads).thread_name(move |i| format!("{name}-{i}")).build().ok().map(Arc::new)
            };
            // a pool that cannot be made is left to the shard, which makes its own as before
            ReadOnlyEdgeShardPools { search: pool("edge-search"), load: pool("edge-load") }
        })
        .clone()
}

/// The one place that opens a library shard.
fn open_counted(path: &Path, profile: LoadProfile) -> Result<Shard> {
    let key = std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    if let Ok(mut m) = open_counts().lock() {
        *m.entry(key).or_insert(0) += 1;
    }
    Shard::open_with_pools(MmapFs, path, None, Some(profile), shard_pools(), Arc::new(AtomicBool::new(false)))
        .map_err(|e| op_io(&format!("opening {}", path.display()), e))
}

/// Open a library's shard read-only with the scroll load profile (for `index_library`). Like `open_library`, it
/// writes nothing except a missing `segments_manifest.json`.
pub fn open_shard_for_scroll(path: &Path) -> Result<Shard> {
    ensure_init();
    if !path.is_dir() {
        return Err(Error::not_found(format!("library folder {} not found", path.display())));
    }
    ensure_segments_manifest(path)?;
    open_counted(path, LoadProfile::for_scroll(None, None, true))
}

/// The read-only open that ends an update job: it checks that the library opens, and its shard is what the
/// handles get (see `libreg`). Warmed for the vectors the handles search with (the profiles merged); with no
/// handle to hand it to, the cheap scroll profile.
pub fn open_shard_for_handoff(path: &Path, vectors: &std::collections::BTreeSet<String>) -> Result<Arc<Shard>> {
    ensure_init();
    if !path.is_dir() {
        return Err(Error::not_found(format!("library folder {} not found", path.display())));
    }
    ensure_segments_manifest(path)?;
    let profile = vectors
        .iter()
        .map(|v| LoadProfile::for_search(v, None, true))
        .reduce(|mut a, b| {
            a.merge(b);
            a
        })
        .unwrap_or_else(|| LoadProfile::for_scroll(None, None, true));
    Ok(Arc::new(open_counted(path, profile)?))
}

/// Whether the library at `path` opens read-only (the cheap scroll profile); returns the number of segments the
/// open found (a segment whose files are gone is dropped by the open, not an error); the shard is dropped at once. Not
/// counted by `shard_open_count`. Used by the crash-leftover check (`libupdate::library_is_complete`).
pub fn opens_read_only(path: &Path) -> Result<usize> {
    ensure_init();
    Shard::open_with_pools(MmapFs, path, None, Some(LoadProfile::for_scroll(None, None, true)), shard_pools(), Arc::new(AtomicBool::new(false)))
        .map(|s| s.segments_count())
        .map_err(|e| op_io(&format!("opening {}", path.display()), e))
}

/// Open a library read-only. A library whose existing manifest lists more segments than are there (a folder
/// missing, or an open that drops a segment) is not used: `damaged`, nothing changed or kept open. Writes nothing to the shard except `segments_manifest.json` when it is missing,
/// and except that it first puts right what a crashed update left beside the library (`.cs-stage`, `.cs-old`;
/// see `libupdate::recover_leftovers`), which only happens when such a folder exists.
pub fn open_library(path: &Path, index_dir: Option<PathBuf>, settings: Option<&Value>) -> Result<LibSlot> {
    ensure_init();
    // A bad settings object is reported first, before the folder check and the (slow) open.
    let pre = settings.map(LibrarySettings::parse).transpose()?;
    crate::libupdate::recover_if_leftovers(path)?;
    if !path.is_dir() {
        return Err(Error::not_found(format!("library folder {} not found", path.display())));
    }
    let entry = libreg::entry_for(path);
    let seen_gen = entry.generation();
    // Read before `ensure_segments_manifest` can write one: a manifest that exists says what must be there.
    let listed = manifest_listed(path);
    if let Some(l) = listed {
        if l.present < l.count {
            return Err(damaged_error(path, l.count, l.present));
        }
    }
    ensure_segments_manifest(path)?;
    let vector = pre.as_ref().map(|s| s.embedding.vector.clone()).unwrap_or_default();
    let profile = LoadProfile::for_search(&vector, None, true);
    let shard = open_counted(path, profile)?;
    if let Some(l) = listed {
        let n = shard.segments_count();
        if n < l.count {
            return Err(damaged_error(path, l.count, n));
        }
    }
    let settings = resolve_settings(&shard, path, settings)?;
    let docs = EdgeShardRead::count(&shard, CountRequest::new()).map_err(|e| op_internal("counting points", e))?;
    let own_scoring = detect_own_scoring(&shard, &settings);
    let whole = whole_library_only(&shard);
    let mut snap = new_snap_slot();
    let indexes_dir = path.parent().map(|parent| parent.join(idxsnap::PUBLISHED_KEYWORDS)).filter(|dir| dir.is_dir());
    if let Some(root) = &indexes_dir {
        let sid = idxsnap::library_source_id(&settings.library_id, settings.version.as_deref());
        // A device can receive the shard before all of its keyword files.
        // Retain vector access while the existing snapshot refresh retries.
        let _ = snap.open_bundled(root, &sid);
    }
    let shard = Arc::new(ShardCell::new(Arc::new(shard), vector));
    entry.register(&shard);
    Ok(LibSlot {
        path: path.to_path_buf(), index_dir, settings, shard, entry, seen_gen, given: None, docs, kw: None, indexes_dir, snap, own_scoring,
        whole_library_only: whole,
    })
}

/// A slot for a cell that an update job filled again (see `libreg`): no open, only the numbers that an update
/// can change are worked out again. `None` when the cell is empty or the library no longer gives settings (the
/// caller then opens the library from disk).
pub fn slot_from_cell(
    path: &Path,
    index_dir: Option<PathBuf>,
    given: Option<Value>,
    cell: Arc<ShardCell>,
    entry: Arc<LibEntry>,
) -> Option<LibSlot> {
    let seen_gen = entry.generation();
    let (settings, docs, own_scoring, whole) = {
        let g = cell.get().ok()?;
        let settings = resolve_settings(&g, path, given.as_ref()).ok()?;
        let docs = EdgeShardRead::count(&*g, CountRequest::new()).ok()?;
        let own = detect_own_scoring(&g, &settings);
        (settings, docs, own, whole_library_only(&g))
    };
    Some(LibSlot {
        path: path.to_path_buf(), index_dir, settings, shard: cell, entry, seen_gen, given, docs, kw: None, indexes_dir: None, snap: new_snap_slot(), own_scoring,
        whole_library_only: whole,
    })
}

impl LibSlot {
    /// After an update that handed this slot's cell a new shard: work the numbers out again and take the
    /// current generation. `false` when that fails (the caller then opens the library from disk).
    pub fn refresh_after_update(&mut self) -> bool {
        let Ok(g) = self.shard.get() else { return false };
        let Ok(settings) = resolve_settings(&g, &self.path, self.given.as_ref()) else { return false };
        let Ok(docs) = EdgeShardRead::count(&*g, CountRequest::new()) else { return false };
        self.own_scoring = detect_own_scoring(&g, &settings);
        self.whole_library_only = whole_library_only(&g);
        drop(g);
        self.settings = settings;
        self.docs = docs;
        self.seen_gen = self.entry.generation();
        true
    }
}

// ---------------------------------------------------------------------------------------------------------
// Opening in the background

/// Where a background open leaves its result. The handle takes it (once) when it next looks.
pub struct OpenCell(Mutex<Option<Result<LibSlot>>>);

impl OpenCell {
    /// The result, if the open has finished; `None` while it is running or after it was taken.
    pub fn take(&self) -> Option<Result<LibSlot>> {
        self.0.lock().ok().and_then(|mut g| g.take())
    }
}

/// Open a library on its own thread and return at once. The thread owns everything it needs; if the handle is
/// closed first, the result is simply dropped with the cell. `delay_ms` is a test hook (sleep before opening).
///
/// `None` when an `update_library` job owns the library: nothing may open it then (the handle lists it as
/// updating and opens it again when the update has ended).
pub fn open_in_background(
    path: PathBuf,
    index_dir: Option<PathBuf>,
    settings: Option<Value>,
    delay_ms: u64,
) -> Option<Arc<OpenCell>> {
    let token = libreg::entry_for(&path).begin_open()?;
    let cell = Arc::new(OpenCell(Mutex::new(None)));
    let c = cell.clone();
    let spawned = std::thread::Builder::new().name("cs-open-library".into()).spawn(move || {
        if delay_ms > 0 {
            std::thread::sleep(std::time::Duration::from_millis(delay_ms));
        }
        let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| open_library(&path, index_dir, settings.as_ref())))
            .unwrap_or_else(|_| Err(Error::internal("panic while opening the library")));
        if let Ok(mut g) = c.0.lock() {
            *g = Some(r);
        }
        // after the result is posted: the update job waits for this
        drop(token);
    });
    if let Err(e) = spawned {
        if let Ok(mut g) = cell.0.lock() {
            *g = Some(Err(Error::internal(format!("cannot start thread: {e}"))));
        }
    }
    Some(cell)
}

// ---------------------------------------------------------------------------------------------------------
// Search and read

/// A library hit, ready to merge.
#[derive(Debug, Clone)]
pub struct LibHit {
    pub address: String,
    pub score: f32,
    pub title: String,
    pub snippet: String,
    pub page: Value,
    /// The key duplicates collapse on: document value + title when a document field is mapped and set,
    /// else title + snippet.
    pub key: String,
    /// Where a citation of the point opens (the mapped `link` and `time`); kept beside the numbering, never in results.
    pub cite: Cite,
    /// The strong-match gate (`strong_match_min`) never hides a hit with this set. Always false today; the hook for a
    /// later exact-title hit.
    pub exempt_from_strong_match: bool,
}

/// A keyword hit of a library before its fields are built. `hit` is set when the source already returned the
/// payload (the library's own scored index); a device-index hit is resolved from the shard when it is shown.
#[derive(Debug, Clone)]
pub struct LibKwHit {
    pub address: String,
    pub point_id: String,
    pub raw: f32,
    /// Coverage measured by the device index. The shard's own BM25 index does not provide it.
    pub coverage: Option<f32>,
    pub(crate) body_match: libindex::PassageMatch,
    pub hit: Option<LibHit>,
}

/// One page of a whole-document read.
pub struct DocPage {
    pub page: Value,
    pub text: String,
    pub addresses: Vec<String>,
}

/// A window of a library document: its pages in order, the page holding the opened passage, and whether the document goes on
/// before and after the window.
pub struct DocumentOut {
    pub title: String,
    pub pages: Vec<DocPage>,
    pub at_page: usize,
    /// Whether the document has passages before / after the window that is shown (too long to show whole).
    pub more_before: bool,
    pub more_after: bool,
}

pub struct ReadOut {
    pub title: String,
    pub text: String,
    pub author: Value,
    pub page: Value,
    pub source_type: Value,
}

impl LibSlot {
    pub fn id(&self) -> &str {
        &self.settings.library_id
    }

    /// Whether a query vector of this model and length can be used on this library.
    pub fn accepts_vector(&self, model: &str, len: usize) -> bool {
        let e = &self.settings.embedding;
        !model.is_empty() && e.model == model && e.dims.map(|d| d == len).unwrap_or(true)
    }

    fn payload_selector(&self) -> WithPayloadInterface {
        self.settings.payload_selector()
    }

    fn left_out(&self, p: &Map<String, Value>) -> bool {
        self.settings.left_out(p)
    }

    fn text_field(&self, p: &Map<String, Value>, name: &Option<String>) -> Option<String> {
        self.settings.field_text(p, name)
    }

    fn page_value(&self, p: &Map<String, Value>) -> Value {
        match self.settings.fields.page.as_ref().and_then(|n| get_path(p, n)) {
            Some(v @ Value::Number(_)) => v.clone(),
            Some(Value::String(s)) if !s.trim().is_empty() => Value::String(s.clone()),
            _ => Value::Null,
        }
    }

    fn page_text(&self, p: &Map<String, Value>) -> Option<String> {
        match self.page_value(p) {
            Value::Number(n) => Some(num_text(&n)),
            Value::String(s) => Some(s),
            _ => None,
        }
    }

    fn base_title(&self, p: &Map<String, Value>) -> String {
        self.settings.base_title(p)
    }

    /// Show the page of the passage, or the stored page range of a legacy Cache pack.
    fn hit_title(&self, p: &Map<String, Value>) -> String {
        let t = self.base_title(p);
        let Some(start) = self.page_text(p) else { return t };
        let end = p.get("page_end").and_then(scalar_text)
            .filter(|end| self.settings.fields.page.as_deref() == Some("page") && *end != start);
        let label = match end {
            Some(end) => format!("pp. {start}–{end}"),
            None => format!("p. {start}"),
        };
        if t.is_empty() {
            label
        } else {
            format!("{t}, {label}")
        }
    }

    fn snippet(&self, p: &Map<String, Value>, max: usize) -> String {
        let f = &self.settings.fields;
        let src = self.text_field(p, &f.summary).or_else(|| get_path(p, &f.text).and_then(scalar_text)).unwrap_or_default();
        html::snippet_from_text(&src, max)
    }

    /// The point's mapped link and time (seconds: a number, or text that is one; not negative).
    fn cite(&self, p: &Map<String, Value>) -> Cite {
        let f = &self.settings.fields;
        let time = f.time.as_ref().and_then(|n| get_path(p, n)).and_then(|v| match v {
            Value::Number(n) => Some(n.clone()),
            Value::String(s) => s.trim().parse::<serde_json::Number>().ok(),
            _ => None,
        });
        let time = time.filter(|n| n.as_f64().is_some_and(|t| t.is_finite() && t >= 0.0));
        Cite { link: self.text_field(p, &f.link), time, ..Default::default() }
    }

    fn address(&self, id: &PointId) -> String {
        format!("lib:{}/{}", self.settings.library_id, id)
    }

    /// A hit for the point `id` with payload `p`: title, snippet, page and the duplicate-collapse key.
    pub fn make_hit(&self, id: &PointId, score: f32, p: &Map<String, Value>, snippet_chars: usize) -> LibHit {
        let title = self.hit_title(p);
        let snippet = self.snippet(p, snippet_chars);
        let key = match self.text_field(p, &self.settings.fields.document) {
            Some(d) => format!("d\u{1}{d}\u{1}{title}"),
            None => format!("t\u{1}{title}\u{1}{snippet}"),
        };
        LibHit { address: self.address(id), score, title, snippet, page: self.page_value(p), key, cite: self.cite(p), exempt_from_strong_match: false }
    }

    /// The hit for a point found by the keyword index, read from the shard payload. `None` when the point is
    /// gone from the library or is now left out.
    pub fn hit_for_point(&self, point_id: &str, score: f32, snippet_chars: usize) -> Result<Option<LibHit>> {
        let Ok(id) = point_id.parse::<PointId>() else { return Ok(None) };
        let mut req = RetrieveRequest::new(vec![id]);
        req.with_payload = Some(self.payload_selector());
        req.with_vector = Some(WithVector::Bool(false));
        let recs = EdgeShardRead::retrieve(&*self.shard.get()?, req).map_err(|e| op_internal("reading point", e))?;
        let Some(rec) = recs.into_iter().next() else { return Ok(None) };
        let empty = Map::new();
        let p = rec.payload.as_ref().map(|p| &p.0).unwrap_or(&empty);
        if self.left_out(p) {
            return Ok(None);
        }
        Ok(Some(self.make_hit(&rec.id, score, p, snippet_chars)))
    }

    /// Run a query at widths `base`, 2x, 4x (stopping early), drop left-out points, and return the survivors in
    /// rank order (score descending, ties by address). Stops widening once `need` distinct hits survive or the
    /// shard returned fewer than asked.
    /// `stop`: set by the caller's time limit ([`with_time_limit`]); once the engine sees it, the query ends with an error of code
    /// `cancelled` and no partial list.
    fn ranked(
        &self,
        make: &dyn Fn(usize) -> QueryRequest,
        what: &str,
        need: usize,
        base: usize,
        snippet_chars: usize,
        stop: &Arc<AtomicBool>,
    ) -> Result<Vec<LibHit>> {
        let base = base.max(need).max(1);
        let mut hits: Vec<LibHit> = Vec::new();
        for width in [base, base * 2, base * 4] {
            let res = <Shard as edge::EdgeShardReadWithCancellation>::query(&*self.shard.get()?, make(width), stop.clone());
            // an error once the flag is set is the engine seeing it (it ends a stopped query with an error, never a partial list)
            let mut res = res.map_err(|e| {
                if stop.load(Ordering::Relaxed) {
                    Error::new(ErrorCode::Cancelled, format!("{what}: stopped at its time limit"))
                } else {
                    op_internal(what, e)
                }
            })?;
            let returned = res.len();
            // equal scores: the smaller address (string compare) first
            res.sort_by(|a, b| b.score.total_cmp(&a.score).then_with(|| a.id.to_string().cmp(&b.id.to_string())));
            hits.clear();
            let mut keys: Vec<String> = Vec::new();
            for sp in res {
                let empty = Map::new();
                let p = sp.payload.as_ref().map(|p| &p.0).unwrap_or(&empty);
                if self.left_out(p) {
                    continue;
                }
                let hit = self.make_hit(&sp.id, sp.score, p, snippet_chars);
                if !keys.contains(&hit.key) {
                    keys.push(hit.key.clone());
                }
                hits.push(hit);
            }
            if keys.len() >= need || returned < width {
                break;
            }
        }
        Ok(hits)
    }

    /// Dense search with `vector`. Fetches `base` candidates, drops left-out points, and if fewer than `need`
    /// distinct hits survive, widens to 2x then 4x `base` and stops. Hits are in rank order.
    pub fn dense_search(&self, vector: &[f32], need: usize, base: usize, snippet_chars: usize) -> Result<Vec<LibHit>> {
        self.dense_search_within(vector, need, base, snippet_chars, None)
    }

    /// [`Library::dense_search`] that stops at `limit` (no limit with `None`) with an error of code `cancelled`: on a library
    /// whose vectors are one unindexed segment of gigabytes, a search reads all of them, which on a phone or a small box means
    /// seconds from disk. A zero limit stops it before it starts.
    pub fn dense_search_within(
        &self,
        vector: &[f32],
        need: usize,
        base: usize,
        snippet_chars: usize,
        limit: Option<Duration>,
    ) -> Result<Vec<LibHit>> {
        let name = &self.settings.embedding.vector;
        let selector = self.payload_selector();
        let make = |width: usize| {
            let nq = if name.is_empty() {
                NamedQuery::default_dense(vector.to_vec())
            } else {
                NamedQuery::new(VectorInternal::Dense(vector.to_vec()), name.clone())
            };
            let params = SearchParams { hnsw_ef: Some(HNSW_EF), ..Default::default() };
            QueryRequestBuilder::new(width)
                .query(ScoringQuery::Vector(QueryEnum::Nearest(nq)))
                .params(params)
                .with_payload(selector.clone())
                .build()
        };
        with_time_limit(limit, |stop| self.ranked(&make, "dense search", need, base, snippet_chars, stop))
    }

    /// BM25 over the library's own scored text index on the mapped text field (Edge's text scoring query).
    /// Same widening and leave-out post-filter as `dense_search`.
    pub fn own_search(&self, query: &str, need: usize, base: usize, snippet_chars: usize) -> Result<Vec<LibHit>> {
        let field: JsonPath =
            self.settings.fields.text.parse().map_err(|_| Error::internal("the text field is not a valid path"))?;
        let selector = self.payload_selector();
        let make = |width: usize| {
            QueryRequestBuilder::new(width)
                .query(TextQueryBuilder::new(field.clone(), query).build())
                .with_payload(selector.clone())
                .build()
        };
        self.ranked(&make, "text search", need, base, snippet_chars, &Arc::new(AtomicBool::new(false)))
    }

    /// Replace the settings (a later `set_sources` with other settings for the same folder).
    pub fn set_settings(&mut self, settings: LibrarySettings) {
        self.own_scoring = self.shard.get().map(|g| detect_own_scoring(&g, &settings)).unwrap_or(false);
        self.settings = settings;
    }

    /// Whether the keyword index is wanted at all (`keyword_index` "auto" or "on").
    pub fn keyword_wanted(&self) -> bool {
        matches!(self.settings.keyword_index.as_str(), "auto" | "on")
    }

    /// The library's source id for sync and snapshots: `library_id`, with `@version` when the settings give one.
    pub fn source_id(&self) -> String {
        idxsnap::library_source_id(&self.settings.library_id, self.settings.version.as_deref())
    }

    /// Look at the snapshot folder again (a pick runs on a background thread). When a snapshot has just become the one in use,
    /// the old index it was sealed from is removed.
    pub fn refresh_snapshot(&mut self) {
        let sid = self.source_id();
        self.snap.set_rule(idxsnap::pick_rule_for(&self.path));
        if let Some(name) = self.snap.refresh(self.indexes_dir.as_deref(), &sid) {
            self.kw = None;
            if let Some(root) = &self.indexes_dir {
                idxsnap::finish_seal(&idxsnap::dir_for(root, idxsnap::KIND_LIBRARY, &sid), &name);
            }
        }
    }

    /// State of the device keyword index: a snapshot in use is `Done`; else a build in `.build/`; else the index in `index_dir`.
    pub fn device_state(&self) -> IndexState {
        if let Some(s) = self.snap.ready() {
            return IndexState::Done(idxsnap::meta_of(&s.manifest, &libindex::source_key(self.id())));
        }
        if let Some(root) = &self.indexes_dir {
            if idxsnap::build_live(root, idxsnap::KIND_LIBRARY, &self.source_id()) {
                return IndexState::Building;
            }
        }
        self.legacy_state()
    }

    /// For a library that grows (one Add PDF writes to): whether its keyword index is behind the shard, so an extension is due. That
    /// is when the counts differ either way: more points than the index covers (new books whose words are not searchable yet), or
    /// fewer (a removed book whose ids the index still has; the extension deletes them). `None` when it does not grow or has no
    /// keyword index to be behind. Cheap: counts only, so a removal and an addition of the same number of points between two looks
    /// is not seen until the next change.
    pub fn keyword_pending(&self) -> Option<bool> {
        if self.keyword_wanted() && self.waiting_for_bundled_keywords() {
            return Some(true);
        }
        if !idxsnap::appendable_library(&self.path) {
            return None;
        }
        let points = self.docs as u64;
        if let Some(s) = self.snap.ready() {
            let covered = s.manifest.extra.get("points").and_then(|p| p.as_u64()).unwrap_or(s.index.docs);
            return Some(points != covered);
        }
        match self.legacy_state() {
            IndexState::Done(meta) => Some(points != meta.total),
            _ => None,
        }
    }

    /// State of the index in `index_dir` alone.
    pub fn legacy_state(&self) -> IndexState {
        if self.waiting_for_bundled_keywords() {
            return IndexState::Missing;
        }
        index::index_state_for(self.index_dir.as_deref(), &libindex::source_key(self.id()), index::LIB_INDEX_FORMAT)
    }

    fn waiting_for_bundled_keywords(&self) -> bool {
        self.snap.ready().is_none() && self.path.parent().is_some_and(|dir| {
            self.indexes_dir.as_ref().is_some_and(|root| *root == dir.join(idxsnap::PUBLISHED_KEYWORDS))
        })
    }

    /// The opened device index if (and only if) it is `done`: the snapshot when one is in use, else the one in `index_dir`.
    pub fn device_index(&mut self) -> Result<Option<&LibOpenIndex>> {
        self.refresh_snapshot();
        if self.snap.ready().is_some() {
            self.kw = None;
            return Ok(self.snap.ready().map(|s| &s.index));
        }
        let IndexState::Done(meta) = self.legacy_state() else {
            self.kw = None;
            return Ok(None);
        };
        let dir = self.index_dir.clone().expect("done implies index_dir");
        if self.kw.as_ref().map(|o| o.is_outdated(&dir)).unwrap_or(true) {
            self.kw = None;
            self.kw = Some(LibOpenIndex::open(&dir, &meta.tokenizer)?);
        }
        Ok(self.kw.as_ref())
    }

    /// What this library uses for keyword search: "own" (its scored text index; only with keyword_index "auto"),
    /// "device" (the built Tantivy index; "auto" without an own index, or "on") or "none".
    pub fn keyword_source(&mut self) -> &'static str {
        match self.settings.keyword_index.as_str() {
            "off" => "none",
            "auto" if self.own_scoring && !self.waiting_for_bundled_keywords() => "own",
            _ => match self.device_index() {
                Ok(Some(_)) => "device",
                _ => "none",
            },
        }
    }

    /// The library's keyword candidates for `query` and the number of matches. A ready device index can also score
    /// passages returned by vector retrieval. Returns `None` when the library has no ready keyword source.
    pub(crate) fn keyword_list(&mut self, query: &str, candidates: usize, snippet_chars: usize, dense_hits: &[LibHit]) -> Result<Option<(Vec<LibKwHit>, usize)>> {
        let lib_id = self.id().to_string();
        let addr = |pid: &str| format!("lib:{lib_id}/{pid}");
        match self.keyword_source() {
            "own" => {
                let hits = self.own_search(query, candidates, candidates, snippet_chars)?;
                let n = hits.len();
                let out = hits
                    .into_iter()
                    .map(|h| {
                        let point_id = h.address.rsplit('/').next().unwrap_or("").to_string();
                        LibKwHit { address: h.address.clone(), point_id, raw: h.score, coverage: None, body_match: Default::default(), hit: Some(h) }
                    })
                    .collect();
                Ok(Some((out, n)))
            }
            "device" => {
                // A person's own library whose snapshot is behind its shard (a book was just added or arrived, the extension has not
                // run yet) has no complete keyword list: the one it has knows only the older books, and fused with the meaning list
                // it ranks them above a new book's own lines (found on a phone: a book added there was not found by its own text).
                // Until the extension has run, the library is searched by meaning alone, which already holds every point.
                if self.keyword_pending() == Some(true) {
                    return Ok(None);
                }
                let Some(oi) = self.device_index()? else { return Ok(None) };
                let dense_ids: Vec<_> = dense_hits.iter().filter_map(|h| h.address.rsplit_once('/').map(|(_, id)| id)).collect();
                let (hits, count) = libindex::keyword_candidates(oi, query, candidates, &dense_ids)?;
                let proximity = libindex::PassageProximity::new(oi, query);
                let mut measured = proximity.map(|p| self.measure_passage_proximity(p, &hits, snippet_chars))
                    .unwrap_or_default();
                let out = hits
                    .into_iter()
                    .map(|h| {
                        let (body_match, hit) = match measured.remove(&h.point_id) {
                            Some((body_match, hit)) => (body_match, hit),
                            None => (Default::default(), None),
                        };
                        LibKwHit { address: addr(&h.point_id), point_id: h.point_id, raw: h.raw, coverage: Some(h.coverage), body_match, hit }
                    })
                    .collect();
                Ok(Some((out, count)))
            }
            _ => Ok(None),
        }
    }

    fn measure_passage_proximity(
        &self, mut proximity: libindex::PassageProximity, hits: &[libindex::KwHit], snippet_chars: usize,
    ) -> HashMap<String, (libindex::PassageMatch, Option<LibHit>)> {
        let best = hits.iter().filter_map(|h| h.body_raw).fold(0.0, f32::max);
        if best <= 0.0 {
            return HashMap::new();
        }
        // Every passage that holds all the query words is measured, not only those whose BM25 is close to the best one:
        // BM25 divides by passage length, so a long passage (a scanned book is one piece) that holds the words side by side
        // scores a small fraction of a short page that merely mentions both, and a cutoff on that fraction would drop it
        // before its proximity is ever read. The words' nearness decides below how much of the match counts.
        // The cost is bounded: only the PROXIMITY_CANDIDATES best by body BM25 (ties by point id, so the cut never depends on
        // arrival order) are read, and only the first PROXIMITY_SCAN_BYTES of each text are scanned for the words.
        let mut ranked: Vec<_> = hits.iter().filter_map(|h| Some((h.body_raw?, h))).collect();
        ranked.sort_by(|a, b| b.0.total_cmp(&a.0).then_with(|| a.1.point_id.cmp(&b.1.point_id)));
        ranked.truncate(PROXIMITY_CANDIDATES);
        let candidates: HashMap<PointId, (f32, f32)> = ranked.into_iter().filter_map(|(body_raw, h)| {
            Some((h.point_id.parse().ok()?, (h.raw, body_raw / best)))
        }).collect();
        if candidates.is_empty() {
            return HashMap::new();
        }
        let mut req = RetrieveRequest::new(candidates.keys().cloned().collect());
        req.with_payload = Some(self.payload_selector());
        req.with_vector = Some(WithVector::Bool(false));
        let Ok(shard) = self.shard.get() else { return HashMap::new() };
        let Ok(records) = EdgeShardRead::retrieve(&*shard, req) else { return HashMap::new() };
        records.into_iter().filter_map(|rec| {
            let payload = &rec.payload.as_ref()?.0;
            if self.left_out(payload) {
                return None;
            }
            let (raw, rel) = candidates[&rec.id];
            let text = self.settings.main_text(payload)?;
            let proximity = proximity.measure(index::cap_bytes(&text, PROXIMITY_SCAN_BYTES));
            // Words side by side in the query's order (proximity 1) are a full match whatever the passage length does to
            // BM25; each word further apart weighs the match down quickly (squared), and a scattered passage keeps only its
            // BM25 share scaled by that nearness, as before.
            let relevance = (f64::from(rel) * proximity).max(proximity * proximity);
            let body_match = libindex::PassageMatch { relevance, proximity };
            // The hit (title, snippet) is built only for a passage whose words were found in the query's order; any other
            // is read again if it is ever shown.
            let hit = (proximity > 0.0).then(|| self.make_hit(&rec.id, raw, payload, snippet_chars));
            Some((rec.id.to_string(), (body_match, hit)))
        }).collect()
    }

    /// Read a point by its id as given in an address.
    pub fn read_point(&self, point_id: &str, max_chars: usize) -> Result<(ReadOut, bool)> {
        let id: PointId = point_id.parse().map_err(|_| Error::bad_json(format!("bad point id {point_id:?} in library address")))?;
        let mut req = RetrieveRequest::new(vec![id]);
        req.with_payload = Some(self.payload_selector());
        req.with_vector = Some(WithVector::Bool(false));
        let recs = EdgeShardRead::retrieve(&*self.shard.get()?, req).map_err(|e| op_internal("reading point", e))?;
        let rec = recs
            .into_iter()
            .next()
            .ok_or_else(|| Error::not_found(format!("point {point_id} is not in library {}", self.settings.library_id)))?;
        let empty = Map::new();
        let p = rec.payload.as_ref().map(|p| &p.0).unwrap_or(&empty);
        let f = &self.settings.fields;
        let full = get_path(p, &f.text).and_then(scalar_text).unwrap_or_default();
        let (text, truncated) = html::cut_at_paragraph(full.trim(), max_chars);
        let opt = |name: &Option<String>| self.text_field(p, name).map(Value::String).unwrap_or(Value::Null);
        Ok((
            ReadOut {
                title: self.base_title(p),
                text,
                author: opt(&f.author),
                page: self.page_value(p),
                source_type: opt(&f.source_type),
            },
            truncated,
        ))
    }

    /// Read the whole document the point `point_id` belongs to: its passages in order, grouped into pages, cut after
    /// `max_chars` of text. A library without a document field, or a point without a document value, gives one page
    /// holding just that passage.
    pub fn read_document(&self, point_id: &str, max_chars: usize) -> Result<DocumentOut> {
        let id: PointId = point_id.parse().map_err(|_| Error::bad_json(format!("bad point id {point_id:?} in library address")))?;
        let mut req = RetrieveRequest::new(vec![id]);
        req.with_payload = Some(self.payload_selector());
        req.with_vector = Some(WithVector::Bool(false));
        let shard = self.shard.get()?;
        let recs = EdgeShardRead::retrieve(&*shard, req).map_err(|e| op_internal("reading point", e))?;
        let rec = recs
            .into_iter()
            .next()
            .ok_or_else(|| Error::not_found(format!("point {point_id} is not in library {}", self.settings.library_id)))?;
        let empty = Map::new();
        let p0 = rec.payload.as_ref().map(|p| &p.0).unwrap_or(&empty);
        let f = &self.settings.fields;
        let title = self.base_title(p0);
        let main_text = |p: &Map<String, Value>| get_path(p, &f.text).and_then(scalar_text).unwrap_or_default();
        let single = |p: &Map<String, Value>| {
            let (text, truncated) = html::cut_at_paragraph(main_text(p).trim(), max_chars);
            DocumentOut {
                title: title.clone(),
                pages: vec![DocPage { page: self.page_value(p), text, addresses: vec![self.address(&id)] }],
                at_page: 0,
                more_before: false,
                more_after: truncated,
            }
        };
        let Some(doc_field) = f.document.as_ref() else { return Ok(single(p0)) };
        let Some(key) = self.text_field(p0, &f.document) else { return Ok(single(p0)) };
        let value = match get_path(p0, doc_field) {
            Some(Value::Number(n)) if n.is_i64() => Match::from(n.as_i64().unwrap_or_default()),
            _ => Match::from(key),
        };
        let jp: JsonPath = doc_field.parse().map_err(|_| Error::bad_json(format!("bad document field {doc_field:?}")))?;
        let filter = Filter::new_must(Condition::Field(FieldCondition::new_match(jp, value)));

        // every kept point of the document, up to the cap
        let capped;
        let mut points: Vec<(PointId, Map<String, Value>)> = Vec::new();
        let mut offset: Option<PointId> = None;
        loop {
            let mut sr = ScrollRequest::new();
            sr.limit = Some(500.min(DOC_MAX_POINTS - points.len()));
            sr.offset = offset;
            sr.filter = Some(filter.clone());
            sr.with_payload = Some(self.payload_selector());
            sr.with_vector = WithVector::Bool(false);
            let (recs, next) = EdgeShardRead::scroll(&*shard, sr).map_err(|e| op_internal("reading document", e))?;
            for r in recs {
                let p = r.payload.map(|p| p.0).unwrap_or_default();
                if !self.left_out(&p) {
                    points.push((r.id, p));
                }
            }
            offset = next;
            if offset.is_none() || points.len() >= DOC_MAX_POINTS {
                capped = offset.is_some();
                break;
            }
        }
        // the opened passage is always in, even when the capped scroll did not reach it
        if !points.iter().any(|(i, _)| *i == id) {
            points.push((id, p0.clone()));
        }

        let piece_of = |p: &Map<String, Value>| p.get(PIECE_FIELD).and_then(|v| v.as_u64());
        let by_piece = points.iter().all(|(_, p)| piece_of(p).is_some());
        let page_num = |p: &Map<String, Value>| match self.page_value(p) {
            Value::Number(n) => n.as_f64(),
            _ => None,
        };
        let numeric_pages = points.iter().all(|(_, p)| matches!(self.page_value(p), Value::Number(_) | Value::Null));
        let mut keyed: Vec<(String, PointId, Map<String, Value>)> = points.into_iter().map(|(i, p)| (i.to_string(), i, p)).collect();
        keyed.sort_by(|(sa, _, a), (sb, _, b)| {
            use std::cmp::Ordering;
            if by_piece {
                return piece_of(a).cmp(&piece_of(b)).then_with(|| sa.cmp(sb));
            }
            let o = if numeric_pages {
                // a point with no page sorts first
                match (page_num(a), page_num(b)) {
                    (Some(x), Some(y)) => x.partial_cmp(&y).unwrap_or(Ordering::Equal),
                    (None, Some(_)) => Ordering::Less,
                    (Some(_), None) => Ordering::Greater,
                    (None, None) => Ordering::Equal,
                }
            } else {
                self.page_text(a).unwrap_or_default().cmp(&self.page_text(b).unwrap_or_default())
            };
            o.then_with(|| sa.cmp(sb))
        });

        // A window of whole passages around the opened one, grown one at a time, after then before, while it fits.
        let k = keyed.iter().position(|(_, pid, _)| *pid == id).unwrap_or(0);
        let texts: Vec<String> = keyed.iter().map(|(_, _, p)| main_text(p).trim().to_string()).collect();
        let len = |i: usize| texts[i].chars().count();
        let (mut lo, mut hi) = (k, k);
        let mut cut_first: Option<String> = None;
        if len(k) > max_chars {
            cut_first = Some(html::cut_at_paragraph(&texts[k], max_chars).0);
        } else {
            let mut used = len(k);
            loop {
                let mut grew = false;
                if hi + 1 < keyed.len() && used + len(hi + 1) + 2 <= max_chars {
                    hi += 1;
                    used += len(hi) + 2;
                    grew = true;
                }
                if lo > 0 && used + len(lo - 1) + 2 <= max_chars {
                    lo -= 1;
                    used += len(lo) + 2;
                    grew = true;
                }
                if !grew {
                    break;
                }
            }
        }
        let mut pages: Vec<DocPage> = Vec::new();
        let mut at_page = 0;
        for i in lo..=hi {
            let (_, pid, p) = &keyed[i];
            let text = if i == k { cut_first.clone().unwrap_or_else(|| texts[i].clone()) } else { texts[i].clone() };
            let pv = self.page_value(p);
            if pages.last().map(|l| l.page != pv).unwrap_or(true) {
                pages.push(DocPage { page: pv, text: String::new(), addresses: vec![] });
            }
            let last = pages.last_mut().unwrap();
            if !text.is_empty() {
                if !last.text.is_empty() {
                    last.text.push_str("\n\n");
                }
                last.text.push_str(&text);
            }
            last.addresses.push(self.address(pid));
            if i == k {
                at_page = pages.len() - 1;
            }
        }
        // a scroll that stopped at the cap left points unseen, anywhere in the order
        let more_before = lo > 0 || (capped && lo == 0);
        let more_after = hi + 1 < keyed.len() || (capped && hi + 1 == keyed.len());
        Ok(DocumentOut { title, pages, at_page, more_before, more_after })
    }
}

/// Split `lib:<library-id>/<point-id>` at the last slash (a point id never contains one).
pub fn parse_lib_address(address: &str) -> Result<(&str, &str)> {
    let rest = address.strip_prefix("lib:").ok_or_else(|| Error::bad_json(format!("not a library address: {address:?}")))?;
    match rest.rfind('/') {
        Some(i) if i > 0 && i + 1 < rest.len() => Ok((&rest[..i], &rest[i + 1..])),
        _ => Err(Error::bad_json(format!("bad library address {address:?}"))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn address_split() {
        assert_eq!(parse_lib_address("lib:field/42").unwrap(), ("field", "42"));
        assert_eq!(parse_lib_address("lib:a/b/9f1c").unwrap(), ("a/b", "9f1c"));
        for bad in ["lib:", "lib:x", "lib:/1", "lib:x/", "zim:x/1"] {
            assert!(parse_lib_address(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn strong_match_min_parses_round_trips_and_defaults_to_off() {
        let base = json!({"format":1,"library_id":"r","title":"R","fields":{"text":"content"}});
        let s = LibrarySettings::parse(&base).unwrap();
        assert_eq!(s.strong_match_min, None);
        assert!(s.to_json().get("strong_match_min").is_none(), "left out when not set");
        let mut v = base.clone();
        v["strong_match_min"] = json!(0.57);
        let s = LibrarySettings::parse(&v).unwrap();
        assert_eq!(s.strong_match_min, Some(0.57));
        assert_eq!(s.to_json()["strong_match_min"], json!(0.57));
        for bad in [json!("x"), json!(-0.1), json!(1.5)] {
            let mut v = base.clone();
            v["strong_match_min"] = bad;
            assert!(LibrarySettings::parse(&v).is_err());
        }
    }

    #[test]
    fn settings_parse_and_ignore_unknown() {
        let v = json!({"format":1,"library_id":"r","title":"R","extra":1,
            "fields":{"title":"title","title_fallback":null,"text":"content","summary":"summary","page":"_start_page","document":"doc_hash","zzz":1},
            "leave_out":[{"field":"junk","equals":true},{"field":"rep","is_set":true}],
            "embedding":{"vector":"","model":"m","sha256":"x","dims":16},"keyword_index":"off"});
        let s = LibrarySettings::parse(&v).unwrap();
        assert_eq!(s.library_id, "r");
        assert_eq!(s.fields.text, "content");
        assert_eq!(s.fields.title_fallback, None);
        assert_eq!(s.leave_out.len(), 2);
        assert_eq!(s.embedding.dims, Some(16));
        assert_eq!(s.keyword_index, "off");
        assert!(!s.guessed);
        assert_eq!(s.version, None, "version is optional");
        assert!(s.to_json()["version"].is_null());
        for bad in [
            json!({"library_id":"r","fields":{}}),
            json!({"fields":{"text":"c"}}),
            json!({"library_id":"r","fields":{"text":"c"},"keyword_index":"own"}),
            json!({"library_id":"r","fields":{"text":"c"},"leave_out":[{"field":"x"}]}),
            json!({"format":2,"library_id":"r","fields":{"text":"c"}}),
            json!({"library_id":"r","fields":{"text":"c"},"version":1.5}),
            json!({"library_id":"r","fields":{"text":"c"},"version":-2}),
            json!({"library_id":"r","fields":{"text":"c"},"version":["1"]}),
            json!([]),
        ] {
            assert!(LibrarySettings::parse(&bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn settings_version() {
        let with = |v: Value| LibrarySettings::parse(&json!({"library_id":"r","fields":{"text":"c"},"version":v})).unwrap();
        assert_eq!(with(json!("2026-10-28")).version.as_deref(), Some("2026-10-28"));
        assert_eq!(with(json!(" 3 ")).version.as_deref(), Some("3"));
        assert_eq!(with(json!(7)).version.as_deref(), Some("7"), "a whole number is kept as text");
        assert_eq!(with(json!("")).version, None);
        assert_eq!(with(Value::Null).version, None);
        assert_eq!(with(json!("v2")).to_json()["version"], "v2");
    }

    #[test]
    fn document_identity() {
        let p = |v: Value| v.as_object().unwrap().clone();
        assert!(has_document_identity(&p(json!({"doc_id":"manual","doc_version":1}))));
        assert!(has_document_identity(&p(json!({"doc_id":"manual","doc_version":12,"text":"x"}))));
        for bad in [
            json!({"doc_id":"manual"}),
            json!({"doc_version":1}),
            json!({"doc_id":"","doc_version":1}),
            json!({"doc_id":7,"doc_version":1}),
            json!({"doc_id":"manual","doc_version":0}),
            json!({"doc_id":"manual","doc_version":1.5}),
            json!({"doc_id":"manual","doc_version":"1"}),
            json!({"doc_id":"manual","doc_version":"0123456789abcdef0123456789abcdef"}),
        ] {
            assert!(!has_document_identity(&p(bad.clone())), "{bad}");
        }
    }

    #[test]
    fn rules() {
        let p = json!({"junk":true,"n":1,"rep":[],"rep2":["x"],"tags":["a","b"],"nested":{"k":"v"}});
        let p = p.as_object().unwrap();
        assert!(Rule::Equals("junk".into(), json!(true)).matches(p));
        assert!(!Rule::Equals("junk".into(), json!(false)).matches(p));
        assert!(Rule::Equals("n".into(), json!(1.0)).matches(p));
        assert!(Rule::Equals("tags".into(), json!("b")).matches(p));
        assert!(Rule::Equals("nested.k".into(), json!("v")).matches(p));
        assert!(!Rule::Equals("missing".into(), json!(null)).matches(p));
        assert!(!Rule::IsSet("rep".into(), true).matches(p));
        assert!(Rule::IsSet("rep".into(), false).matches(p));
        assert!(Rule::IsSet("rep2".into(), true).matches(p));
        assert!(!Rule::IsSet("missing".into(), true).matches(p));
    }

    #[test]
    fn uuid_shape() {
        assert!(looks_like_uuid("1b4e28ba-2fa1-11d2-883f-0016d3cca427"));
        assert!(!looks_like_uuid("tmp"));
        assert!(!looks_like_uuid("1b4e28ba-2fa1-11d2-883f-0016d3cca42g"));
    }
}
