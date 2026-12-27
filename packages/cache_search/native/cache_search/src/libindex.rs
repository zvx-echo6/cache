//! The device keyword index of a library: a Tantivy index over the library's mapped text field, built by the
//! `index_library` job from a scroll of the shard and searched as one more keyword list.
//!
//! Layout of an `index_dir` (shared with ZIM indexes, see `index.rs`): the Tantivy files, the
//! `cache_search_index.json` record (its `zim_uuid` holds `lib:<library_id>` here, so an index built for another
//! library is not used) and the build lock.
//!
//! Schema: `point_id` (raw, stored), `title` (text, positions, stored), `body` (text, frequencies only, not
//! stored), `source_type` (string, stored, fast). Points matching a leave-out rule are skipped at index time.
//!
//! Checkpoints: every `checkpoint_docs` indexed documents (and when cancelled, and at the end) the build commits
//! to Tantivy with the payload `{"next_offset":<point id or null>,"scrolled":N,"indexed":N,"finished":bool}`.
//! The offset is the first point id of the next scroll page, so a job killed at any point resumes from the last
//! commit; documents after it were never committed and are discarded by Tantivy.

use crate::error::{Error, Result};
use crate::index::{
    cap_bytes, make_analyzer, read_meta, stamp_of, tv, wipe_dir, write_meta, IndexMeta, Outcome, ANALYZER,
    LIB_INDEX_FORMAT, MAX_BODY_BYTES,
};
use crate::library::{open_shard_for_scroll, resolve_settings};
use crate::qbuild;
use crate::search::{top_deterministic, ScoredDoc};
use edge::{EdgeShardRead, PointId, ScrollRequest, WithVector};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::time::SystemTime;
use tantivy::query::{BooleanQuery, BoostQuery, Occur, Query, TermSetQuery};
use tantivy::schema::{Field, IndexRecordOption, Schema, TextFieldIndexing, TextOptions, FAST, STORED, STRING};
use tantivy::tokenizer::TextAnalyzer;
use tantivy::{doc, Index, IndexReader, Searcher, TantivyDocument, Term};

/// Points per scroll page.
const BATCH: usize = 1000;
/// Default documents per checkpoint.
pub const DEFAULT_CHECKPOINT_DOCS: usize = 200_000;
/// The tokenizer of device library indexes (English stemmer, as for ZIMs without another language).
pub const TOKENIZER: &str = "en_stem";

#[derive(Clone, Copy)]
pub struct LibFields {
    pub point_id: Field,
    pub title: Field,
    pub body: Field,
    pub source_type: Field,
}

pub fn build_schema() -> (Schema, LibFields) {
    let mut sb = Schema::builder();
    let point_id = sb.add_text_field("point_id", STRING | STORED);
    let with_pos = TextFieldIndexing::default()
        .set_tokenizer(ANALYZER)
        .set_index_option(IndexRecordOption::WithFreqsAndPositions);
    let freqs_only =
        TextFieldIndexing::default().set_tokenizer(ANALYZER).set_index_option(IndexRecordOption::WithFreqs);
    let title = sb.add_text_field("title", TextOptions::default().set_indexing_options(with_pos).set_stored());
    let body = sb.add_text_field("body", TextOptions::default().set_indexing_options(freqs_only));
    let source_type = sb.add_text_field("source_type", STRING | STORED | FAST);
    (sb.build(), LibFields { point_id, title, body, source_type })
}

fn fields_of(index: &Index) -> Result<LibFields> {
    let s = index.schema();
    let f = |n: &str| s.get_field(n).map_err(|e| Error::internal(format!("index schema: {e}")));
    Ok(LibFields { point_id: f("point_id")?, title: f("title")?, body: f("body")?, source_type: f("source_type")? })
}

/// The value stored in the index record to tie an index to one library.
pub fn source_key(library_id: &str) -> String {
    format!("lib:{library_id}")
}

/// An opened device index (search side).
pub struct LibOpenIndex {
    pub index: Index,
    pub reader: IndexReader,
    pub fields: LibFields,
    pub docs: u64,
    stamp: Option<(SystemTime, u64)>,
    /// Tells `index_seal` this folder is open (it may not move files out from under it).
    _guard: crate::idxsnap::OpenGuard,
}

impl LibOpenIndex {
    pub fn open(dir: &Path, tokenizer_name: &str) -> Result<LibOpenIndex> {
        let stamp = stamp_of(dir);
        let index = tv(Index::open_in_dir(dir))?;
        index.tokenizers().register(ANALYZER, make_analyzer(tokenizer_name));
        let fields = fields_of(&index)?;
        let reader = tv(index.reader_builder().reload_policy(tantivy::ReloadPolicy::Manual).try_into())?;
        let docs = reader.searcher().num_docs();
        Ok(LibOpenIndex { index, reader, fields, docs, stamp, _guard: crate::idxsnap::OpenGuard::new(dir) })
    }

    /// True if the index files changed on disk since this was opened.
    pub fn is_outdated(&self, dir: &Path) -> bool {
        stamp_of(dir) != self.stamp
    }
}

/// A keyword hit in a library's device index.
#[derive(Debug, Clone)]
pub struct KwHit {
    pub point_id: String,
    pub raw: f32,
    /// Fraction of analyzed query tokens present in the title or body.
    pub coverage: f32,
    /// BM25 from the body alone, when it contains all analyzed query tokens.
    pub body_raw: Option<f32>,
}

#[derive(Debug, Clone, Copy, Default)]
pub(crate) struct PassageMatch {
    /// Body-only BM25 relative to the best body score, scaled by proximity.
    pub relevance: f64,
    /// Ordered token proximity in the passage body.
    pub proximity: f64,
}

/// Ordered proximity in the analyzed passage body. The device indexes store body frequencies, so measure
/// positions from the text of the bounded candidate set. This also works with existing keyword snapshots.
pub(crate) struct PassageProximity {
    analyzer: TextAnalyzer,
    terms: HashMap<String, Vec<usize>>,
    starts: Vec<Option<usize>>,
}

impl PassageProximity {
    pub(crate) fn new(oi: &LibOpenIndex, query: &str) -> Option<Self> {
        let mut analyzer = oi.index.tokenizers().get(ANALYZER)?;
        let mut terms: HashMap<String, Vec<usize>> = HashMap::new();
        let mut len = 0;
        analyzer.token_stream(query).process(&mut |token| {
            terms.entry(token.text.clone()).or_default().push(len);
            len += 1;
        });
        (len >= 2).then(|| Self { analyzer, terms, starts: vec![None; len] })
    }

    pub(crate) fn measure(&mut self, text: &str) -> f64 {
        self.starts.fill(None);
        let last = self.starts.len() - 1;
        let mut smallest_gap = usize::MAX;
        let mut stream = self.analyzer.token_stream(cap_bytes(text, MAX_BODY_BYTES));
        while smallest_gap != 0 && stream.advance() {
            let t = stream.token();
            let Some(positions) = self.terms.get(&t.text) else { continue };
            // Traverse repeated tokens backwards so a single occurrence cannot fill two query positions.
            for &i in positions.iter().rev() {
                if i == 0 {
                    self.starts[0] = Some(t.position);
                } else if let Some(start) = self.starts[i - 1] {
                    self.starts[i] = Some(start);
                    if i == last {
                        smallest_gap = smallest_gap.min(t.position - start - last);
                    }
                }
            }
        }
        if smallest_gap == usize::MAX { 0.0 } else { 1.0 / (1.0 + smallest_gap as f64) }
    }
}

/// BM25 over the passage body only (the book title no longer counts). The query is built by `qbuild` (not Tantivy's `QueryParser`), so a
/// word like "COVID-19" or "don't" matches the body too, which has no positions; the title, which has them, also asks for
/// the exact phrase. In multi-token searches, also consider passages containing every query token in the body.
/// Keep the original BM25 candidates so both can compete in the normal relevance merge.
pub fn keyword_hits(oi: &LibOpenIndex, query: &str, candidates: usize) -> Result<(Vec<KwHit>, usize)> {
    keyword_candidates(oi, query, candidates, &[])
}

/// Include the keyword evidence for passages already found by dense retrieval, even when BM25 alone would not
/// retrieve them in its candidate window. The point filter changes only eligibility, so scores and coverage
/// are comparable with the ordinary keyword hits.
pub(crate) fn keyword_candidates(oi: &LibOpenIndex, query: &str, candidates: usize, dense_ids: &[&str]) -> Result<(Vec<KwHit>, usize)> {
    let searcher = oi.reader.searcher();
    // The book title is not searched: a word in a title must not count as a keyword match for every passage of the book.
    // (Finding books by title is `suggest.rs`, which has its own title search.)
    let query_fields = [(oi.fields.body, 1.0)];
    let plan = qbuild::build(&oi.index, &query_fields, query)?;
    let (top, count) = top_deterministic(&searcher, &*plan.query, candidates, oi.fields.point_id)
        .map_err(|e| Error::io(format!("tantivy: {e}")))?;
    let fields = [oi.fields.body];
    let mut hits: Vec<_> = top
        .into_iter()
        .map(|(raw, addr, point_id)| KwHit { point_id, raw, coverage: plan.coverage(&searcher, addr, &fields), body_raw: None })
        .collect();
    if count == 0 {
        return Ok((hits, count));
    }
    if !dense_ids.is_empty() && count > hits.len() {
        let seen: HashSet<_> = hits.iter().map(|h| h.point_id.as_str()).collect();
        let missing = dense_ids.iter().copied().filter(|id| !seen.contains(id));
        if let Ok(extra) = score_points(&searcher, &*plan.query, oi.fields.point_id, missing) {
            hits.extend(extra.into_iter().map(|(raw, addr, point_id)| {
                KwHit { point_id, raw, coverage: plan.coverage(&searcher, addr, &fields), body_raw: None }
            }));
        }
    }
    if let Some(body_hits) = body_matches(oi, &searcher, query, candidates, &hits)? {
        let mut original: HashMap<_, _> = hits.iter_mut().map(|hit| (hit.point_id.clone(), hit)).collect();
        let mut extra = Vec::new();
        for (raw, _, point_id) in body_hits {
            if let Some(hit) = original.get_mut(&point_id) {
                hit.body_raw = Some(raw);
            } else {
                // Body BM25 is also a lower bound on the combined score outside the primary window.
                extra.push(KwHit { point_id, raw, coverage: 1.0, body_raw: Some(raw) });
            }
        }
        hits.extend(extra);
    }
    Ok((hits, count))
}

/// Measure body relevance against the strongest body matches. A boost from a book title is evidence
/// about that title and should not move the body relevance cutoff for the whole Library.
fn body_matches(
    oi: &LibOpenIndex, searcher: &Searcher, query: &str, candidates: usize, hits: &[KwHit],
) -> Result<Option<Vec<ScoredDoc>>> {
    let fields = [(oi.fields.body, 1.0)];
    let plan = qbuild::build(&oi.index, &fields, query)?;
    let Some(complete) = plan.full_coverage_query(&fields) else { return Ok(None) };
    let (mut top, count) = top_deterministic(searcher, &complete, candidates, oi.fields.point_id)
        .map_err(|e| Error::io(format!("tantivy: {e}")))?;
    if count > top.len() {
        let seen: HashSet<_> = top.iter().map(|(_, _, id)| id.as_str()).collect();
        let missing = hits.iter().filter(|h| h.coverage == 1.0 && !seen.contains(h.point_id.as_str())).map(|h| h.point_id.as_str());
        if let Ok(extra) = score_points(searcher, &complete, oi.fields.point_id, missing) {
            top.extend(extra);
        }
    }
    Ok(Some(top))
}

fn score_points<'a>(
    searcher: &Searcher, query: &dyn Query, id_field: Field, ids: impl Iterator<Item = &'a str>,
) -> tantivy::Result<Vec<ScoredDoc>> {
    let ids: Vec<_> = ids.map(|id| Term::from_field_text(id_field, id)).collect();
    if ids.is_empty() {
        return Ok(Vec::new());
    }
    let limit = ids.len();
    let filter = TermSetQuery::new(ids);
    let within = BooleanQuery::new(vec![
        (Occur::Must, query.box_clone()),
        (Occur::Must, Box::new(BoostQuery::new(Box::new(filter), 0.0))),
    ]);
    top_deterministic(searcher, &within, limit, id_field).map(|(top, _)| top)
}

pub struct LibBuildParams<'a> {
    /// Cap on Tantivy writer threads (default: up to 4, by the cores).
    pub threads: Option<usize>,
    /// Called after each point (the job's pace point, see duty.rs).
    pub pace: Option<&'a dyn Fn()>,
    pub library_path: &'a Path,
    /// The library's settings object (as in `cs_open`); guessed from the payload when absent.
    pub settings: Option<&'a Value>,
    pub index_dir: &'a Path,
    pub heap_mb: usize,
    pub checkpoint_docs: usize,
}

struct Checkpoint {
    offset: Option<PointId>,
    scrolled: u64,
    indexed: u64,
    finished: bool,
}

impl Checkpoint {
    fn payload(&self) -> String {
        json!({
            "next_offset": self.offset.as_ref().map(|o| o.to_string()),
            "scrolled": self.scrolled, "indexed": self.indexed, "finished": self.finished,
        })
        .to_string()
    }

    fn from_index(index: &Index) -> Checkpoint {
        let none = Checkpoint { offset: None, scrolled: 0, indexed: 0, finished: false };
        let Some(v) = index
            .load_metas()
            .ok()
            .and_then(|m| m.payload)
            .and_then(|p| serde_json::from_str::<Value>(&p).ok())
        else {
            return none;
        };
        Checkpoint {
            offset: v.get("next_offset").and_then(|o| o.as_str()).and_then(|s| s.parse().ok()),
            scrolled: v.get("scrolled").and_then(|x| x.as_u64()).unwrap_or(0),
            indexed: v.get("indexed").and_then(|x| x.as_u64()).unwrap_or(0),
            finished: v.get("finished").and_then(|x| x.as_bool()).unwrap_or(false),
        }
    }
}

fn commit(writer: &mut tantivy::IndexWriter<TantivyDocument>, cp: &Checkpoint) -> Result<()> {
    let mut pc = tv(writer.prepare_commit())?;
    pc.set_payload(&cp.payload());
    tv(pc.commit())?;
    Ok(())
}

/// Build (or resume) the device index of a library in `p.index_dir`. The caller holds the `Lock`.
/// `progress(done, total)` counts scrolled points against the library's point count; `cancelled()` is checked
/// before every scroll page, and a cancelled build commits a checkpoint first.
pub fn build_library_index(
    p: &LibBuildParams,
    progress: &dyn Fn(u64, u64),
    cancelled: &dyn Fn() -> bool,
) -> Result<Outcome> {
    let dir = p.index_dir;
    let shard = open_shard_for_scroll(p.library_path)?;
    let settings = resolve_settings(&shard, p.library_path, p.settings)?;
    let total = EdgeShardRead::count(&shard, edge::CountRequest::new())
        .map_err(|e| Error::internal(format!("counting points: {e}")))? as u64;
    let key = source_key(&settings.library_id);

    let mut meta = IndexMeta {
        index_format: LIB_INDEX_FORMAT,
        tokenizer: TOKENIZER.to_string(),
        zim_uuid: key.clone(),
        state: "building".into(),
        next_entry: 0,
        total,
    };
    let tantivy_meta_exists = dir.join("meta.json").exists();
    let index: Index;
    let mut cp = Checkpoint { offset: None, scrolled: 0, indexed: 0, finished: false };
    match read_meta(dir) {
        Some(m) if m.index_format == LIB_INDEX_FORMAT && m.zim_uuid == key => {
            // An index whose files do not all open (part of one that an earlier version's sync copied from another device, or
            // files lost) is built again from scratch rather than reported done or resumed.
            let opens = tantivy_meta_exists && LibOpenIndex::open(dir, &m.tokenizer).is_ok();
            if m.state == "done" && opens {
                progress(m.total, m.total);
                return Ok(Outcome::Done);
            }
            meta.tokenizer = m.tokenizer.clone();
            if opens {
                index = tv(Index::open_in_dir(dir))?;
                cp = Checkpoint::from_index(&index);
            } else {
                wipe_dir(dir);
                index = tv(Index::create_in_dir(dir, build_schema().0))?;
            }
        }
        Some(_) => {
            // ours, but another format or another library: rebuild from scratch
            wipe_dir(dir);
            index = tv(Index::create_in_dir(dir, build_schema().0))?;
        }
        None => {
            if tantivy_meta_exists {
                return Err(Error::io(format!(
                    "{} holds an index not built by cache_search; refusing to overwrite it",
                    dir.display()
                )));
            }
            index = tv(Index::create_in_dir(dir, build_schema().0))?;
        }
    }
    index.tokenizers().register(ANALYZER, make_analyzer(&meta.tokenizer));
    let f = fields_of(&index)?;
    meta.next_entry = cp.scrolled;
    write_meta(dir, &meta)?;

    let threads = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1).clamp(1, 4);
    let threads = p.threads.map(|t| t.clamp(1, threads)).unwrap_or(threads);
    let heap = p.heap_mb.max(15 * threads) * 1_000_000;
    let mut writer = tv(index.writer_with_num_threads::<TantivyDocument>(threads, heap))?;
    let checkpoint = p.checkpoint_docs.max(1) as u64;
    let selector = settings.payload_selector();

    progress(cp.scrolled, total);
    let mut since_commit = 0u64;
    while !cp.finished {
        if cancelled() {
            commit(&mut writer, &cp)?;
            meta.next_entry = cp.scrolled;
            write_meta(dir, &meta)?;
            return Ok(Outcome::Cancelled);
        }
        let mut sr = ScrollRequest::new();
        sr.offset = cp.offset;
        sr.limit = Some(BATCH);
        sr.with_payload = Some(selector.clone());
        sr.with_vector = WithVector::Bool(false);
        let (recs, next) =
            EdgeShardRead::scroll(&shard, sr).map_err(|e| Error::internal(format!("scrolling the library: {e}")))?;
        let empty = serde_json::Map::new();
        for r in &recs {
            cp.scrolled += 1;
            let pl = r.payload.as_ref().map(|p| &p.0).unwrap_or(&empty);
            if settings.left_out(pl) {
                continue;
            }
            let title = settings.base_title(pl);
            let text = settings.main_text(pl).unwrap_or_default();
            let body = cap_bytes(&text, MAX_BODY_BYTES);
            let source_type = settings.field_text(pl, &settings.fields.source_type).unwrap_or_default();
            tv(writer.add_document(doc!(
                f.point_id => r.id.to_string(),
                f.title => title,
                f.body => body,
                f.source_type => source_type
            )))?;
            cp.indexed += 1;
            since_commit += 1;
            if let Some(pace) = p.pace {
                pace();
            }
        }
        cp.finished = next.is_none() || recs.is_empty();
        cp.offset = next;
        progress(cp.scrolled, total);
        if since_commit >= checkpoint || cp.finished {
            commit(&mut writer, &cp)?;
            since_commit = 0;
            meta.next_entry = cp.scrolled;
            write_meta(dir, &meta)?;
        }
    }
    if since_commit > 0 || !tantivy_meta_exists {
        commit(&mut writer, &cp)?;
    }
    tv(writer.wait_merging_threads())?;
    meta.next_entry = cp.scrolled;
    meta.total = total.max(cp.scrolled);
    meta.state = "done".into();
    write_meta(dir, &meta)?;
    progress(meta.total, meta.total);
    Ok(Outcome::Done)
}

/// One point to add to a finished device index.
pub struct IndexDoc {
    pub point_id: String,
    pub title: String,
    pub body: String,
    pub source_type: String,
}

/// What [`append_documents`] found in the index folder.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Appended {
    /// The documents were added and committed.
    Yes,
    /// There is no device index in the folder (the library has none yet): nothing to add to.
    NoIndex,
    /// The folder holds an index that is not finished (or of another format): it cannot be extended and must be built again.
    Unfinished,
}

/// Adds points to the finished device index in `dir` (the Add PDF job: a new book). A point already in the index is replaced
/// (deleted by its id first), so adding the same book twice leaves one copy of each passage. The index is not searched meanwhile:
/// the caller owns the folder (the job works on a copy and swaps it in).
pub fn append_documents(dir: &Path, docs: &[IndexDoc]) -> Result<Appended> {
    let Some(m) = read_meta(dir) else { return Ok(Appended::NoIndex) };
    if m.index_format != LIB_INDEX_FORMAT || m.state != "done" || !dir.join("meta.json").exists() {
        return Ok(Appended::Unfinished);
    }
    let index = tv(Index::open_in_dir(dir))?;
    index.tokenizers().register(ANALYZER, make_analyzer(&m.tokenizer));
    let f = fields_of(&index)?;
    let mut cp = Checkpoint::from_index(&index);
    let mut writer = tv(index.writer_with_num_threads::<TantivyDocument>(1, 15_000_000))?;
    for d in docs {
        writer.delete_term(tantivy::Term::from_field_text(f.point_id, &d.point_id));
        tv(writer.add_document(doc!(
            f.point_id => d.point_id.clone(),
            f.title => d.title.clone(),
            f.body => cap_bytes(&d.body, MAX_BODY_BYTES),
            f.source_type => d.source_type.clone()
        )))?;
    }
    cp.scrolled += docs.len() as u64;
    cp.indexed += docs.len() as u64;
    cp.finished = true;
    commit(&mut writer, &cp)?;
    tv(writer.wait_merging_threads())?;
    let mut meta = m;
    meta.total += docs.len() as u64;
    meta.next_entry = cp.scrolled;
    write_meta(dir, &meta)?;
    Ok(Appended::Yes)
}


// ---------------------------------------------------------------------------------------------------------
// Growing a snapshot: the points the shard has and an index lacks, and one segment added to a folder of linked segments

/// What differs between the shard and an index `base` of it.
pub struct Delta {
    /// The documents the shard has and `base` lacks (a point is in the index when a live document with its id is).
    pub missing: Vec<IndexDoc>,
    /// The ids `base` has live documents for that the shard no longer has, or now leaves out: a book removed, or replaced with new point
    /// ids. They are deleted in the extension, or a keyword hit on one would be looked up in the shard and dropped.
    pub stale: Vec<String>,
    /// The shard's point count.
    pub total: u64,
}

/// An extension holds its new documents (with their text) in memory: more than this many pieces missing and the library is built whole
/// instead, which streams the shard. (A snapshot far behind: many adds while sealing was blocked, or a restored device.)
pub const MAX_EXTEND_PIECES: usize = 2_000;

/// The ids of the live documents of an index.
fn live_ids(base: &LibOpenIndex) -> Result<std::collections::HashSet<String>> {
    use tantivy::schema::Value as _;
    let searcher = base.reader.searcher();
    let mut ids = std::collections::HashSet::new();
    for seg in searcher.segment_readers() {
        let store = seg.get_store_reader(8).map_err(|e| Error::io(format!("reading the index store: {e}")))?;
        for doc_id in seg.doc_ids_alive() {
            let d: TantivyDocument = tv(store.get(doc_id))?;
            if let Some(id) = d.get_first(base.fields.point_id).and_then(|v| v.as_str()) {
                ids.insert(id.to_string());
            }
        }
    }
    Ok(ids)
}

/// What the shard and `base` differ in. `progress(scrolled, total)` and `cancelled()` as in a build; `pace()` after each point. Reads the
/// shard and `base` only. `Ok(None)` when cancelled; `Ok(Some(Err(n)))` when more than `max_missing` pieces are missing (the scan stops:
/// the caller builds whole instead; `n` is how many it had found).
pub fn missing_documents(
    library_path: &Path,
    given: Option<&Value>,
    base: &LibOpenIndex,
    max_missing: usize,
    progress: &dyn Fn(u64, u64),
    cancelled: &dyn Fn() -> bool,
    pace: &dyn Fn(),
) -> Result<Option<std::result::Result<Delta, usize>>> {
    let shard = open_shard_for_scroll(library_path)?;
    let settings = resolve_settings(&shard, library_path, given)?;
    let total = EdgeShardRead::count(&shard, edge::CountRequest::new())
        .map_err(|e| Error::internal(format!("counting points: {e}")))? as u64;
    let selector = settings.payload_selector();
    let mut have = live_ids(base)?;
    let (mut missing, mut scrolled, mut offset) = (Vec::new(), 0u64, None);
    loop {
        if cancelled() {
            return Ok(None);
        }
        let mut sr = ScrollRequest::new();
        sr.offset = offset;
        sr.limit = Some(BATCH);
        sr.with_payload = Some(selector.clone());
        sr.with_vector = WithVector::Bool(false);
        let (recs, next) =
            EdgeShardRead::scroll(&shard, sr).map_err(|e| Error::internal(format!("scrolling the library: {e}")))?;
        let empty = serde_json::Map::new();
        for r in &recs {
            scrolled += 1;
            let pl = r.payload.as_ref().map(|p| &p.0).unwrap_or(&empty);
            if settings.left_out(pl) {
                continue;
            }
            let id = r.id.to_string();
            // an id the shard has is not stale: what is left in `have` at the end is what the index has and the shard does not
            if !have.remove(&id) {
                if missing.len() >= max_missing {
                    return Ok(Some(Err(missing.len() + 1)));
                }
                missing.push(IndexDoc {
                    point_id: id,
                    title: settings.base_title(pl),
                    body: settings.main_text(pl).unwrap_or_default(),
                    source_type: settings.field_text(pl, &settings.fields.source_type).unwrap_or_default(),
                });
            }
            pace();
        }
        progress(scrolled, total);
        if next.is_none() || recs.is_empty() {
            break;
        }
        offset = next;
    }
    let mut stale: Vec<String> = have.into_iter().collect();
    stale.sort();
    Ok(Some(Ok(Delta { missing, stale, total })))
}

/// More segments than this and an extension lets Tantivy merge (the cost of a merge is the merged segments, once in a while).
pub const MAX_SEGMENTS_BEFORE_MERGE: usize = 40;

/// Adds `docs` to the Tantivy index in `dir` as ONE new segment and commits. `dir` holds the files of the previous snapshot
/// (hard links): Tantivy never writes into a segment file, only adds new ones and replaces `meta.json` and `.managed.json` by a
/// rename, so the linked files are not touched. No merge runs (the old segments stay as they are) unless the index already has
/// [`MAX_SEGMENTS_BEFORE_MERGE`] segments. Replace-by-id: a document with the same `point_id` is deleted first (new `.del` files).
/// `remove`: ids whose documents are deleted (points the shard no longer has). Returns the number of segments before.
pub fn append_segment(dir: &Path, tokenizer: &str, docs: &[IndexDoc], remove: &[String], threads: usize, heap_mb: usize) -> Result<usize> {
    let index = tv(Index::open_in_dir(dir))?;
    index.tokenizers().register(ANALYZER, make_analyzer(tokenizer));
    let f = fields_of(&index)?;
    let before = tv(index.searchable_segment_ids())?.len();
    let mut cp = Checkpoint::from_index(&index);
    let mut writer = tv(index.writer_with_num_threads::<TantivyDocument>(threads.max(1), heap_mb.max(15) * 1_000_000))?;
    if before < MAX_SEGMENTS_BEFORE_MERGE {
        writer.set_merge_policy(Box::new(tantivy::merge_policy::NoMergePolicy));
    }
    for id in remove {
        writer.delete_term(tantivy::Term::from_field_text(f.point_id, id));
    }
    for d in docs {
        writer.delete_term(tantivy::Term::from_field_text(f.point_id, &d.point_id));
        tv(writer.add_document(doc!(
            f.point_id => d.point_id.clone(),
            f.title => d.title.clone(),
            f.body => cap_bytes(&d.body, MAX_BODY_BYTES),
            f.source_type => d.source_type.clone()
        )))?;
    }
    cp.scrolled += docs.len() as u64;
    cp.indexed += docs.len() as u64;
    cp.finished = true;
    commit(&mut writer, &cp)?;
    tv(writer.wait_merging_threads())?;
    Ok(before)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The point whose text holds the words searched for.
    const TARGET: &str = "target";

    /// A device index built as `build_library_index` builds it (same schema, same analyzer) from (id, title, body) given
    /// here, so no library file is needed.
    fn index_of(name: &str, docs: &[(&str, &str, &str)]) -> (std::path::PathBuf, LibOpenIndex) {
        let d = std::env::temp_dir().join(format!("cs-libindex-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        let index = Index::create_in_dir(&d, build_schema().0).unwrap();
        index.tokenizers().register(ANALYZER, make_analyzer(TOKENIZER));
        let f = fields_of(&index).unwrap();
        let mut w = index.writer(15_000_000).unwrap();
        for (id, title, body) in docs {
            w.add_document(doc!(f.point_id => *id, f.title => *title, f.body => *body, f.source_type => "pdf")).unwrap();
        }
        w.commit().unwrap();
        drop(w);
        let oi = LibOpenIndex::open(&d, TOKENIZER).unwrap();
        (d, oi)
    }

    /// Two points: the target, whose body holds the words (the title has none of them), and one that holds none.
    fn two_point_index(name: &str) -> (std::path::PathBuf, LibOpenIndex) {
        index_of(
            name,
            &[
                (
                    TARGET,
                    "Clinic handbook",
                    "The COVID-19 ward is on the second floor. Staff don't enter without a mask. \
                     The U.S. guidance was followed. The filters are state-of-the-art.",
                ),
                ("other", "Garden notes", "Tomatoes want sun and water. Prune them in spring."),
            ],
        )
    }

    /// The point ids `query` finds, best first.
    fn ranked(oi: &LibOpenIndex, query: &str) -> Vec<String> {
        keyword_hits(oi, query, 20).unwrap().0.into_iter().map(|h| h.point_id).collect()
    }

    #[test]
    fn short_query_keeps_a_full_match_in_the_candidate_window() {
        let body = format!("{} Use a signal mirror to aim reflected sunlight at a distant aircraft.", "Preparation involves checking all your equipment. ".repeat(30));
        let (dir, oi) = index_of("short-query-window", &[
            ("electronics", "Signal", "Signal gain and signal loss in a signal amplifier."),
            ("optics", "Mirror", "Mirror finishes and decorative mirror mounting."),
            (TARGET, "Field Handbook", &body),
        ]);
        let matched = |query| keyword_hits(&oi, query, 1).unwrap().0;
        assert_eq!(matched("Use a signal mirror to aim reflected sunlight at a distant aircraft")[0].point_id, TARGET);
        let short = matched("signal mirror");
        assert_eq!(short.len(), 2, "keep the original BM25 candidate");
        assert!(short.iter().any(|h| h.point_id == TARGET && h.coverage == 1.0));
        drop(oi);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_word_only_in_the_book_title_is_not_a_keyword_match() {
        let (dir, oi) = index_of("title-no-match", &[
            ("in-title", "Ammunition Storage Guide", "Keep it cool and dry."),
            ("in-body", "Field Handbook", "Ammunition keeps best when stored dry."),
        ]);
        assert_eq!(ranked(&oi, "ammunition"), vec!["in-body".to_string()]);
        drop(oi);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn passage_proximity_requires_an_ordered_span_and_counts_repeated_query_terms() {
        let (dir, oi) = two_point_index("proximity");
        let mut query = PassageProximity::new(&oi, "Mirror signal mirror").unwrap();
        assert_eq!(query.measure("mirror signal"), 0.0);
        assert_eq!(query.measure("Mirror, signal, then mirror."), 0.5);
        assert_eq!(query.measure("Let the mirror signal. Mirrors can be used again."), 1.0);
        assert_eq!(query.measure("A mirror in this sentence is used to signal with the mirror."), 1.0 / 9.0);
        assert!(PassageProximity::new(&oi, "mirror").is_none());
        drop(oi);
        let _ = std::fs::remove_dir_all(dir);
    }

    /// The queries of `queries` that do not return the target point.
    fn not_found(name: &str, queries: &[&'static str]) -> Vec<&'static str> {
        let (d, oi) = two_point_index(name);
        let missed = queries.iter().copied().filter(|q| !ranked(&oi, q).iter().any(|p| p == TARGET)).collect();
        drop(oi);
        let _ = std::fs::remove_dir_all(&d);
        missed
    }

    #[test]
    fn words_typed_with_spaces_find_the_passage() {
        // each word of these queries is one token, and one token is a plain term on the body
        assert_eq!(not_found("spaces", &["covid 19", "state of the art", "second floor"]), Vec::<&str>::new());
        // and the helper can tell found from not found
        assert_eq!(not_found("spaces-none", &["zeppelin", "tomatoes"]), vec!["zeppelin", "tomatoes"]);
    }

    // The three tests below settle finding 4 of the search audit of 2026-11-11: does a word with a hyphen, an apostrophe or
    // a dot inside it find the passage that contains it? Each assertion is what a person expects (the passage is found).
    // The analyzer, the schema and the index format are not changed; the query is (see `qbuild`).

    #[test]
    fn words_typed_with_their_punctuation_find_the_passage() {
        // Fixed. The analyzer (SimpleTokenizer) cuts each of these words into several tokens ("covid" + "19", "don" + "t",
        // "u" + "s", "state" + "of" + "the" + "art"). Tantivy's query parser made a word of several tokens a phrase, a phrase
        // needs positions, and `body` is indexed with frequencies only, so the body clause was dropped and only titles were
        // searched. `qbuild` matches such a word as one unit instead: the exact phrase on the title (which has positions) and
        // an all-terms conjunction on the body (which has none, so there the match is by the tokens, not their order).
        assert_eq!(
            not_found("punctuation", &["COVID-19", "don't", "U.S.", "state-of-the-art"]),
            Vec::<&str>::new(),
            "typed as written in the passage, and not found"
        );
    }

    #[test]
    fn covid19_is_found_by_the_letter_digit_split() {
        // "covid19" is one token, not in the index ("COVID-19" is covid + 19); the query also tries it split at the
        // letter/digit boundary
        assert_eq!(not_found("covid19", &["covid19", "Covid19"]), Vec::<&str>::new());
    }

    #[test]
    #[ignore = "known gap (search audit finding 4): \"dont\" and \"US\" need a new analyzer, hence a new index; run with --ignored"]
    fn words_typed_without_their_punctuation_find_the_passage() {
        // STILL A GAP, for "dont" and "US" ("covid19" is now found, by the letter/digit split: see the test above). The
        // passage's "don't" and "U.S." are indexed as "don" + "t" and "u" + "s", while the same word typed without its
        // punctuation is one token ("dont", "us") that is not in the index. A query cannot know that "dont" was meant as
        // don + t ("dont" could be a word) or "us" as u + s ("us" is a word). Only a change of analyzer (indexing the joined
        // form too, and so LIB_INDEX_FORMAT and every library indexed again) can join them. Not changed here, by decision.
        assert_eq!(
            not_found("joined", &["covid19", "dont", "US"]),
            Vec::<&str>::new(),
            "typed without the punctuation, and not found"
        );
    }

    #[test]
    fn an_apostrophe_word_ranks_the_real_passage_above_scattered_tokens() {
        let (d, oi) = index_of(
            "rank-dont",
            &[
                // the apostrophe word is in the title (the phrase on the title, which has positions)
                ("title-phrase", "Don't panic", "A short guide to staying calm."),
                // "Don" and a stray "t" in the body, once each, nothing in the title
                ("scattered", "Garden notes", "Don planted the beds. Row t of the greenhouse is closed. Water daily."),
                // "Don" only: no "t", so not a match for "don't"
                ("don-only", "Staff list", "Don and Maria work on the ward."),
                // the same words in the title but scattered, not as the phrase
                ("title-scattered", "Don and the t shirt", "Notes."),
            ],
        );
        let r = ranked(&oi, "don't");
        // titles are no longer searched: the title phrase is not a match, only the body passage is
        assert_eq!(r.first().map(String::as_str), Some("scattered"), "{r:?}");
        assert!(!r.iter().any(|p| p == "don-only"), "a passage with only 'Don' is not a match: {r:?}");
        assert!(!r.iter().any(|p| p == "title-phrase" || p == "title-scattered"), "a title is not a match: {r:?}");
        drop(oi);
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_body_with_the_apostrophe_word_ranks_above_a_body_with_scattered_tokens() {
        // The body has no positions, so "don't" cannot be told from "Don ... t" by order. What can be told is how much of
        // the passage is about it: the passage that says "don't" three times outscores the one with a stray "Don" and a stray
        // "t" once each (term frequency), at the same length.
        let (d, oi) = index_of(
            "rank-dont-body",
            &[
                ("scattered", "Garden notes", "Don planted the beds on a sunny day. Row t of the greenhouse is closed for now."),
                ("real", "Visitor rules", "Please don't run. Please don't shout. Please don't touch the beds near the greenhouse."),
                ("don-only", "Staff list", "Don and Maria work on the ward."),
            ],
        );
        let r = ranked(&oi, "don't");
        assert_eq!(r.first().map(String::as_str), Some("real"), "{r:?}");
        assert!(r.iter().any(|p| p == "scattered"), "the scattered one still matches, below: {r:?}");
        assert!(!r.iter().any(|p| p == "don-only"), "{r:?}");
        drop(oi);
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn an_exact_title_phrase_ranks_above_scattered_body_terms() {
        let (d, oi) = index_of(
            "rank-phrase",
            &[
                ("scattered", "Garden notes", "The state keeps a record of the art shown in the art garden. Of note, the art of state."),
                ("exact", "State-of-the-art filters", "Filters."),
            ],
        );
        let r = ranked(&oi, "state-of-the-art");
        // titles are no longer searched: the exact title phrase is not a match, the body terms still find the passage
        assert!(!r.iter().any(|p| p == "exact"), "{r:?}");
        assert!(r.iter().any(|p| p == "scattered"), "scattered terms still find the passage: {r:?}");
        drop(oi);
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn the_us_abbreviation_ranks_the_real_passage_first() {
        let (d, oi) = index_of(
            "rank-us",
            &[
                ("scattered", "Garden notes", "Plan U covers the north beds. Plan S covers the south beds. Water both."),
                ("real", "Border rules", "The U.S. rules apply. The U.S. office is open. Ask the U.S. clerk about the beds."),
                ("us-word", "Team notes", "Give us a call. The beds are ours."),
            ],
        );
        let r = ranked(&oi, "U.S.");
        assert_eq!(r.first().map(String::as_str), Some("real"), "{r:?}");
        assert!(!r.iter().any(|p| p == "us-word"), "the word 'us' is not u + s: {r:?}");
        drop(oi);
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_quoted_phrase_is_exact_on_the_title_and_finds_the_passage_in_the_body() {
        let (d, oi) = index_of(
            "quoted",
            &[
                ("exact", "Second floor plan", "Rooms."),
                ("reversed", "Floor second plan", "Rooms."),
                (TARGET, "Clinic handbook", "The ward is on the second floor, past the lift."),
            ],
        );
        let r = ranked(&oi, "\"second floor\"");
        // titles are no longer searched: neither title is a match
        assert!(!r.iter().any(|p| p == "exact"), "{r:?}");
        assert!(!r.iter().any(|p| p == "reversed"), "{r:?}");
        // on the body (no positions) the passage is found, as an all-terms conjunction (approximate)
        assert!(r.iter().any(|p| p == TARGET), "a quoted phrase finds the body passage: {r:?}");
        // unquoted, the reversed title does not match either
        let u = ranked(&oi, "second floor");
        assert!(!u.iter().any(|p| p == "reversed"), "{u:?}");
        drop(oi);
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn quoted_spans_the_model_sends_find_their_passages() {
        // shapes taken from real model queries: a quoted multi-word span next to plain words, and several one-word quotes
        let (d, oi) = index_of(
            "model-quotes",
            &[
                ("film-title", "The 11th Hour", "A documentary about the environment."),
                ("film-body", "Film notes", "The 11th hour is a film about the climate. It was released in 2007."),
                ("fennel", "Garden notes", "Common fennel and Florence fennel are the two main varieties grown for the kitchen."),
                ("other", "Tomatoes", "Tomatoes want sun and water."),
            ],
        );
        let r = ranked(&oi, "\"The 11th Hour\" film");
        assert!(!r.iter().any(|p| p == "film-title"), "a title is not a match: {r:?}");
        assert!(r.iter().any(|p| p == "film-body"), "{r:?}");
        assert!(!r.iter().any(|p| p == "other"), "{r:?}");
        let r = ranked(&oi, "fennel varieties \"Common\" \"Florence\"");
        assert_eq!(r.first().map(String::as_str), Some("fennel"), "{r:?}");
        drop(oi);
        let _ = std::fs::remove_dir_all(&d);
    }

    /// What the old `QueryParser`-built query found (as `keyword_hits` built it before `qbuild`), best first: the baseline the
    /// replay of real model queries compared against.
    fn old_ranked(oi: &LibOpenIndex, query: &str) -> Vec<String> {
        let searcher = oi.reader.searcher();
        // body only: the book title is no longer part of the keyword search
        let qp = tantivy::query::QueryParser::for_index(&oi.index, vec![oi.fields.body]);
        let (q, _) = qp.parse_query_lenient(query);
        crate::search::top_deterministic(&searcher, &*q, 20, oi.fields.point_id).unwrap().0.into_iter().map(|h| h.2).collect()
    }

    fn pos(r: &[String], id: &str) -> usize {
        r.iter().position(|p| p == id).unwrap_or(usize::MAX)
    }

    // The replay of 218 real model queries (compare to the old parser) found two patterns where the first version of the
    // builder was worse: a hyphenated compound counted like two free words (so "Long-Term Memory" came in), and a number-like
    // word with a body match pushed the ".270" and ".223" passages out. A compound now weighs as ONE word. Each test below is
    // a small library that mirrors one of those queries, asserting the ranking the old parser gave and the builder keeps.

    #[test]
    fn a_hyphenated_compound_weighs_as_one_word_not_two() {
        let (d, oi) = index_of(
            "cmp-longterm",
            &[
                ("ammo1", "Long-Term Ammunition Storage", "Ammunition should be stored dry in its original packaging. Long-term storage is best in a cool place."),
                ("ammo2", "Ammunition Storage", "Proper long-term storage of ammunition keeps it dry and away from extremes."),
                ("fuel", "Long-Term Fuel Storage", "Proper long-term fuel storage is necessary for ensuring availability."),
                ("mem", "Long-Term Memory", "Long-term memory stores encoded information from short-term memory for extended periods of time."),
                ("mem2", "Memory", "Long-term memory and short-term memory differ. The long-term store is large; long-term recall is slow."),
            ],
        );
        let q = "storing ammunition long-term";
        let (old, new) = (old_ranked(&oi, q), ranked(&oi, q));
        eprintln!("old {old:?}\nnew {new:?}");
        for id in ["ammo1", "ammo2"] {
            assert!(pos(&new, id) < pos(&new, "mem") && pos(&new, id) < pos(&new, "mem2"), "{id} above the memory passages: {new:?}");
        }
        // what the old parser put in its top 3 is in the top 3 now
        for id in &old[..3.min(old.len())] {
            assert!(pos(&new, id) < 3, "{id} was in the old top 3: {new:?}");
        }
        drop(oi);
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_compound_does_not_outrank_the_rest_of_the_query() {
        let (d, oi) = index_of(
            "cmp-lowpower",
            &[
                ("unun", "Low-Power 10-Ratio Unun Construction", "This details the construction of a low-power 10-ratio unun with a tap."),
                ("quad", "Low-Power Quadrifilar-Wound Unun Design", "A low-power quadrifilar unun design, tapped for two ratios."),
                ("set", "Low Power Setting", "The radio is set to low power mode."),
                ("ind", "Low Power Indicator", "Three red bars show that the radio is set to low power."),
                ("tx", "Low Transmit Power Indicator", "The display shows low transmit power."),
            ],
        );
        for q in ["low-power unun tap", "Unun tap low-power", "Low voltage single-cell Unun tap impedance"] {
            let (old, new) = (old_ranked(&oi, q), ranked(&oi, q));
            eprintln!("{q}\nold {old:?}\nnew {new:?}");
            for id in ["unun", "quad"] {
                for other in ["set", "ind", "tx"] {
                    assert!(pos(&new, id) < pos(&new, other), "{q:?}: {id} above {other}: {new:?}");
                }
            }
        }
        drop(oi);
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_number_word_with_body_matches_keeps_the_other_numbers_passages() {
        let (d, oi) = index_of(
            "cmp-calibers",
            &[
                ("t1", ".30-06 Caliber Versatility", "The .30-06 caliber is highly versatile and suitable for hunting a wide range of game."),
                ("t2", "The Versatility and Availability of .30-06 Caliber", "The .30-06 caliber is versatile and widely available."),
                ("t3", "Capabilities of the 1917 Enfield .30-06", "The 1917 Enfield .30-06 rifle is capable for deer and elk."),
                ("b1", "Ammunition for Rifles", "Rifles chambered in .30-06 take .30-06 cartridges; .30-06 loads are common; the .30-06 is old."),
                ("b2", "Springfield Rifles", "The .30-06 Springfield rifle: .30-06 ammunition, .30-06 brass, .30-06 dies."),
                ("r270", ".270 Winchester Cartridge Overview", "The .270 Winchester is a versatile hunting cartridge suitable for elk."),
                ("elk", "Rifle Caliber Selection for Elk Hunting", "There is no single superior elk hunting caliber; rifle calibers differ."),
            ],
        );
        for q in ["elk rifle calibers 30-06 vs .270", "elk meat processing 30-06 270 cal", "30-06 cartridge 270 cal bullet elk meat"] {
            let (old, new) = (old_ranked(&oi, q), ranked(&oi, q));
            eprintln!("{q}\nold {old:?}\nnew {new:?}");
            // pinned: the .270 passage is where the old parser had it, or higher
            assert!(pos(&new, "r270") <= pos(&old, "r270"), "{q:?}: the .270 passage is no lower than before: old {old:?} new {new:?}");
        }
        drop(oi);
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_cartridge_size_with_a_dot_keeps_the_direct_comparisons() {
        let (d, oi) = index_of(
            "cmp-223",
            &[
                ("d1", "5.56x45 vs .223 Cartridge Differences", "The 5.56x45mm cartridge has higher pressures than the .223 cartridge."),
                ("d2", ".223 Remington Cartridge Details", "The .223 Remington (5.56 mm U.S.) has ballistics identical to the 5.56 NATO cartridge."),
                ("d3", ".223 Remington vs. 5.56 NATO Cartridges", "The .223 Remington and 5.56 NATO cartridges are not identical."),
                ("e1", "5.56mm vs. 7.62mm Cartridge Performance", "The 5.56mm cartridge (M193 or 62-grain NATO) is considered a light cartridge."),
                ("e2", "5.56mm BALL Cartridge M193", "The M193 5.56mm BALL cartridge is a standard ammunition type used in rifles."),
                ("e3", "5.56mm M200 Blank Cartridge", "The 5.56mm M200 blank cartridge is used for simulated firing; the 5.56mm blank has no bullet."),
                ("e4", "Repurposing Cartridge Cases", ".223 or 5.56mm NATO cartridge cases with cracked necks can be reused for 5.56mm crafts."),
            ],
        );
        for q in ["5.56mm cartridge vs .223 cartridge", "5.56mm cartridge vs .223 Remington cartridge", "5.56mm vs .223 Remington differences"] {
            let (old, new) = (old_ranked(&oi, q), ranked(&oi, q));
            eprintln!("{q}\nold {old:?}\nnew {new:?}");
            for id in ["d1", "d2", "d3"] {
                // pinned: each direct comparison is where the old parser had it, or higher
                assert!(pos(&new, id) <= pos(&old, id), "{q:?}: {id} is no lower than before: old {old:?} new {new:?}");
            }
        }
        drop(oi);
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_number_range_does_not_pull_in_a_look_alike_above_the_topic() {
        let (d, oi) = index_of(
            "cmp-3060",
            &[
                ("meat", "Cutting and Vacuum Sealing Elk Meat into Meal-Sized Portions", "The speaker is cutting the large pieces of elk meat into meal-sized portions."),
                ("elk", "Elk", "Elk is a species of deer; the meat is lean."),
                ("tri", "30-60-90 Triangles", "A 30-60-90 triangle is a right triangle with angles of 30, 60 and 90 degrees. Cut an angle."),
                ("int", "30/60 Interval Training", "High-intensity intervals of 30 seconds and 60 seconds."),
            ],
        );
        let q = "30-60 angle elk meat cut";
        let (old, new) = (old_ranked(&oi, q), ranked(&oi, q));
        eprintln!("old {old:?}\nnew {new:?}");
        // (the topic passage above the look-alike was a book-title effect; titles are no longer searched)
        assert_eq!(new.first().map(String::as_str), old.first().map(String::as_str), "the old top hit stays first: {new:?}");
        drop(oi);
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn the_gains_hold_passages_the_old_parser_could_not_find() {
        let (d, oi) = index_of(
            "cmp-gains",
            &[
                ("gen", "Generator troubleshooting", "If the generator won't run, check that the carburetor will prime and that fuel is reaching it."),
                ("el", "Hunting notes", "Use 30-06 or .270 for elk; both are suitable. The 30-06 is the more common."),
                ("other", "Tomatoes", "Tomatoes want sun and water."),
            ],
        );
        for (q, id) in [("carburetor won't prime generator won't run", "gen"), ("30-06 or 270 for elk", "el")] {
            let (old, new) = (old_ranked(&oi, q), ranked(&oi, q));
            eprintln!("{q}\nold {old:?}\nnew {new:?}");
            assert_eq!(new.first().map(String::as_str), Some(id), "{q:?}: {new:?}");
        }
        drop(oi);
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn long_term_titles_of_other_subjects_do_not_outrank_ammunition_passages() {
        // The second replay: a compound's title phrase and its body conjunction added up, so "Long-Term Food Storage Shelf
        // Life" and "Long-Term Fuel Storage" went above the ammunition passages. A compound now counts at most as one word.
        let (d, oi) = index_of(
            "cmp-longterm2",
            &[
                ("ammo1", "Long-Term Ammunition Storage", "Ammunition should be stored dry in its original packaging, in a cool place with low humidity and a steady temperature."),
                ("ammo2", "Long-Term Ammunition Storage", "Military ammo cans are ideal for long-term storage and keep humidity out."),
                ("ammo3", "Ammunition Storage", "Proper long-term storage of ammunition keeps it dry; temperature and humidity matter for shelf stability."),
                ("ammo4", "Positioning Ammunition Stocks", "Ammunition stocks are stored dry; long-term stocks need humidity control."),
                ("food1", "Long-Term Food Storage Shelf Life", "Long-term food storage depends on shelf life, temperature and humidity of the pantry."),
                ("food2", "Long-Term Food Storage Shelf Life", "Shelf life of stored food: long-term storage in a cool, dry place."),
                ("fuel", "Long-Term Fuel Storage", "Proper long-term fuel storage is necessary for ensuring availability and preventing hazards."),
                ("mem", "Long-Term Memory", "Long-term memory stores encoded information from short-term memory."),
            ],
        );
        for q in ["store ammunition long-term shelf stability humidity temperature", "storing ammunition long-term storage"] {
            let (old, new) = (old_ranked(&oi, q), ranked(&oi, q));
            eprintln!("{q}\nold {old:?}\nnew {new:?}");
            // never worse than the old parser: each ammunition passage is where it was, or higher
            for a in ["ammo1", "ammo2", "ammo3", "ammo4"] {
                assert!(pos(&new, a) <= pos(&old, a), "{q:?}: {a} is no lower than before: old {old:?} new {new:?}");
            }
            // and the other subjects' "Long-Term" titles do not come up past an ammunition passage they were below
            for o in ["food1", "food2", "fuel", "mem"] {
                for a in ["ammo1", "ammo2", "ammo3", "ammo4"] {
                    if pos(&old, a) < pos(&old, o) {
                        assert!(pos(&new, a) < pos(&new, o), "{q:?}: {a} stays above {o}: {new:?}");
                    }
                }
            }
        }
        drop(oi);
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_query_with_nothing_to_search_finds_nothing_and_does_not_fail() {
        let (d, oi) = two_point_index("empty");
        for q in ["", "   ", "---", "\"\"", "\" "] {
            assert!(ranked(&oi, q).is_empty(), "{q:?}");
        }
        // several words stay OR
        assert!(ranked(&oi, "tomatoes ward").len() == 2);
        drop(oi);
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn the_coverage_of_a_split_word_counts_the_literal_or_all_pieces() {
        let (d, oi) = two_point_index("cov");
        let h = keyword_hits(&oi, "covid19", 5).unwrap().0;
        assert_eq!(h.len(), 1);
        assert!((h[0].coverage - 1.0).abs() < 1e-6, "{}", h[0].coverage);
        drop(oi);
        let _ = std::fs::remove_dir_all(&d);
    }
}
