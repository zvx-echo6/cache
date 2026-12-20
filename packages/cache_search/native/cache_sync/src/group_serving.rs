//! Version 1 group data requests and the manual client. Roster control messages
//! use their original paths. This module never schedules or installs a transfer.

use std::{fs::File, io::Read, sync::Arc};

use anyhow::{anyhow, bail, ensure, Result};
use cache_rns::{blobs, GroupReply, GroupRoute};
use cache_store::{keys::PublicKey, ChunkNum, ChunkRanges, Hash, ImportMode, Store};
use data_encoding::{BASE64, HEXLOWER};
use serde::{Deserialize, Serialize};

use crate::{
    circles::{Audience, Circle, Folder, Kind, ServingStamp},
    delta::INLINE_MAX,
    group_sync::{Asker, Operation, Refused, Request, Resource, RosterHead, ScopeGeneration},
    transport::Serve,
    Inner, SyncEngine,
};

pub const SUMMARY: &str = "/cache/group/sync/v1/summary";
pub const LIST: &str = "/cache/group/sync/v1/list";
pub const CHANGES: &str = "/cache/group/sync/v1/changes";
pub const NOTICE: &str = "/cache/group/sync/v1/notice";
pub const WINDOW: &str = "/cache/group/sync/v1/window";
pub(crate) const PATHS: &[&str] = &[SUMMARY, LIST, CHANGES, NOTICE, WINDOW];
const MAX_REQUEST: usize = 16 * 1024;
const MAX_WINDOW_HEADER: usize = 2048;
pub(crate) const VIEW_CHANGED: &str = "group sync view changed";

pub(crate) fn serves_kind(kind: Kind) -> bool {
    matches!(kind, Kind::Library | Kind::Maps | Kind::Models | Kind::Videos | Kind::Notebooks)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Component {
    Library,
    Libraries,
    Maps,
    Regions,
    Models,
    Videos,
    Notebooks,
    Indexes,
}

impl From<Folder> for Component {
    fn from(folder: Folder) -> Self {
        match folder {
            Folder::Library => Self::Library,
            Folder::Libraries => Self::Libraries,
            Folder::Maps => Self::Maps,
            Folder::Regions => Self::Regions,
            Folder::Models => Self::Models,
            Folder::Videos => Self::Videos,
            Folder::Notebooks => Self::Notebooks,
            Folder::Indexes => Self::Indexes,
        }
    }
}

impl Component {
    pub(crate) fn folder(self) -> Folder {
        match self {
            Self::Library => Folder::Library,
            Self::Libraries => Folder::Libraries,
            Self::Maps => Folder::Maps,
            Self::Regions => Folder::Regions,
            Self::Models => Folder::Models,
            Self::Videos => Folder::Videos,
            Self::Notebooks => Folder::Notebooks,
            Self::Indexes => Folder::Indexes,
        }
    }

    fn serves(self, kind: Kind) -> bool {
        self.folder().permits(kind)
    }

    fn last(self, path: &str) -> bool {
        crate::circles::packages::published_last(self.folder(), path)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub struct Publication {
    pub publisher: String,
    pub item_id: String,
}

impl Publication {
    pub(crate) fn key(&self) -> String {
        format!("{}:{}", self.publisher, self.item_id)
    }
}

/// The member asserting the change is independent of the publication's original ID.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub struct ChangeStamp {
    pub at: u64,
    pub author: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Deletion {
    pub id: String,
    pub circle: Circle,
    pub expires_at: u64,
    pub target: Publication,
}

impl Deletion {
    pub(crate) fn fits(&self, record: &Record, sender: &str, circle: Circle) -> bool {
        let Some(change) = &record.change else { return false; };
        // Validate the legacy authored interval. Recovery retention is local
        // to the receiver and never participates in wire admission.
        let elapsed = self.expires_at.checked_sub(change.at);
        change.author == sender && record.publication.publisher == sender
            && record.publication.item_id == self.id && self.circle == circle
            && data_encoding::BASE32_NOPAD.decode(self.id.as_bytes()).is_ok_and(|id| id.len() == 16)
            && !self.target.item_id.is_empty() && self.target.item_id.len() <= 256
            && self.target.publisher.parse::<PublicKey>().is_ok()
            && [7, 30, 90].into_iter().any(|days| elapsed == Some(days * 86_400_000))
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScopedFile {
    pub component: Component,
    pub relative_path: String,
    pub hash: Hash,
    pub size: u64,
}

impl ScopedFile {
    /// New index components use the connection policy of their parent.
    pub(crate) fn bulk_share(&self) -> &'static str {
        if self.component != Component::Indexes {
            return self.component.folder().name();
        }
        match self.relative_path.split('/').next() {
            Some("library") => "libraries",
            Some("captions") => "videos",
            Some("region-index" | "places-index") => "regions",
            _ => "library",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RecordOperation {
    Upsert,
    Delete,
    Withdraw,
}

/// A publisher's item clock, independent of its page and roster epochs.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub struct PublicationVersion {
    pub generation: u64,
    pub version: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Record {
    #[serde(flatten)]
    pub publication: Publication,
    pub revision: u64,
    pub operation: RecordOperation,
    #[serde(default, skip_serializing_if = "PublicationVersion::is_legacy")]
    pub publication_version: PublicationVersion,
    #[serde(default, skip_serializing_if = "zero")]
    pub item_revision: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub change: Option<ChangeStamp>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deletion: Option<Deletion>,
    #[serde(flatten, skip_serializing_if = "Option::is_none")]
    pub file: Option<ScopedFile>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub dependencies: Vec<Publication>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub inline: Option<String>,
}

impl Record {
    pub(crate) fn upsert(publication: Publication, revision: u64, file: ScopedFile, mut dependencies: Vec<Publication>) -> Self {
        dependencies.sort();
        Self { publication, revision, operation: RecordOperation::Upsert, publication_version: PublicationVersion::default(), item_revision: 0, change: None, deletion: None, file: Some(file), dependencies, inline: None }
    }

    pub(crate) fn delete(publication: Publication, revision: u64) -> Self {
        Self::marker(publication, revision, RecordOperation::Delete)
    }

    pub(crate) fn marker(publication: Publication, revision: u64, operation: RecordOperation) -> Self {
        Self { publication, revision, operation, publication_version: PublicationVersion::default(), item_revision: 0, change: None, deletion: None, file: None, dependencies: Vec::new(), inline: None }
    }

    pub(crate) fn stamp(&self) -> ChangeStamp {
        self.change.clone().unwrap_or_else(|| ChangeStamp { at: self.item_revision, author: self.publication.publisher.clone() })
    }

    fn order(&self) -> (u64, &Publication, bool, Option<Component>, Option<&str>) {
        let file = self.file.as_ref();
        (self.revision, &self.publication, file.is_some_and(|f| f.component.last(&f.relative_path)),
            file.map(|f| f.component), file.map(|f| f.relative_path.as_str()))
    }

    fn cursor(&self, epoch: Hash) -> Cursor {
        Cursor {
            epoch: Some(epoch),
            c: self.revision,
            p: Some(Position {
                publication: self.publication.clone(),
                component: self.file.as_ref().map(|f| f.component),
                relative_path: self.file.as_ref().map(|f| f.relative_path.clone()),
            }),
        }
    }

    pub fn inline_bytes(&self) -> Result<Option<Vec<u8>>> {
        let Some(encoded) = &self.inline else { return Ok(None) };
        let file = self.file.as_ref().ok_or(Refused)?;
        ensure!(file.size <= INLINE_MAX && encoded.len() as u64 <= INLINE_MAX.div_ceil(3) * 4, Refused);
        let bytes = BASE64.decode(encoded.as_bytes()).map_err(|_| Refused)?;
        ensure!(valid_bytes(file, &bytes), Refused);
        Ok(Some(bytes))
    }
}

fn zero(value: &u64) -> bool {
    *value == 0
}

impl PublicationVersion {
    pub(crate) fn is_legacy(&self) -> bool {
        self.generation == 0 && self.version == 0
    }
}

fn valid_bytes(file: &ScopedFile, bytes: &[u8]) -> bool {
    file.size == bytes.len() as u64 && file.hash == Hash::from(blake3::hash(bytes))
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Position {
    #[serde(flatten)]
    pub publication: Publication,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub component: Option<Component>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub relative_path: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Cursor {
    /// The history that issued this cursor. Only the initial cursor has no epoch.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub epoch: Option<Hash>,
    pub c: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub p: Option<Position>,
}

impl Cursor {
    fn matches(&self, view: ViewRevision) -> bool {
        self.c <= view.revision && match self.epoch {
            Some(epoch) => epoch == view.epoch,
            None => self.c == 0 && self.p.is_none(),
        }
    }

    fn precedes(&self, record: &Record) -> bool {
        let (_, source, last, component, path) = record.order();
        record.revision > self.c || (record.revision == self.c && self.p.as_ref().is_some_and(|p| {
            let prior_last = p.component.zip(p.relative_path.as_deref()).is_some_and(|(component, path)| component.last(path));
            (&p.publication, prior_last, p.component, p.relative_path.as_deref()) < (source, last, component, path)
        }))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ViewRevision {
    pub epoch: Hash,
    pub fp: Hash,
    #[serde(rename = "view_revision")]
    pub revision: u64,
}

impl ViewRevision {
    /// Continue changes after consuming this entire view.
    pub fn cursor(self) -> Cursor {
        Cursor { epoch: Some(self.epoch), c: self.revision, p: None }
    }

    fn new(generation: ScopeGeneration, stamp: ServingStamp) -> Self {
        let binding = serde_json::to_vec(&generation).expect("serializable group generation");
        let fp = Hash::from(blake3::derive_key("Cache group sync v1 scope", &binding));
        let mut epoch = blake3::Hasher::new_derive_key("Cache group sync v1 view epoch");
        epoch.update(fp.as_bytes());
        epoch.update(&stamp.incarnation);
        Self { epoch: epoch.finalize().into(), fp, revision: stamp.revision }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PageOptions {
    pub cursor: Cursor,
    pub max: Option<usize>,
    pub inline: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WindowRequest {
    #[serde(flatten)]
    pub publication: Publication,
    pub revision: u64,
    #[serde(flatten)]
    pub file: ScopedFile,
    pub start_chunk: u64,
    pub end_chunk: u64,
}

impl WindowRequest {
    pub(crate) fn ranges(&self) -> Result<ChunkRanges, Refused> {
        if self.end_chunk <= self.start_chunk
            || self.end_chunk > self.file.size.div_ceil(blobs::CHUNK).max(1)
            || self.end_chunk - self.start_chunk > blobs::WINDOW_CHUNKS
        {
            return Err(Refused);
        }
        Ok(ChunkRanges::from(ChunkNum(self.start_chunk)..ChunkNum(self.end_chunk)))
    }
}

#[derive(Debug, Clone)]
pub enum Query {
    Summary,
    List { view: Option<ViewRevision>, page: PageOptions },
    Changes { view: ViewRevision, page: PageOptions },
    Notice { view: ViewRevision },
    Window { view: ViewRevision, file: WindowRequest },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Page {
    pub records: Vec<Record>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub next: Option<Cursor>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Reply {
    Summary(ViewRevision),
    List(ViewRevision, Page),
    Changes(ViewRevision, Page),
    Notice,
    /// Store wire bytes, including the size prefix, verified without installing them.
    Window(Vec<u8>),
}

#[derive(Serialize, Deserialize)]
struct WireRequest {
    version: u16,
    group_id: String,
    kind: Kind,
    roster_version: u64,
    roster_hash: Hash,
    key_epoch: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    epoch: Option<Hash>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    fp: Option<Hash>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    view_revision: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    cursor_epoch: Option<Hash>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    c: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    p: Option<Position>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    max: Option<usize>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    inl: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    window: Option<WindowRequest>,
}

impl WireRequest {
    fn encode(request: Request, query: &Query) -> Result<(&'static str, Vec<u8>)> {
        let Audience::Group(id) = request.circle.audience else { return Err(Refused.into()) };
        let mut wire = Self {
            version: request.version, group_id: HEXLOWER.encode(&id), kind: request.circle.kind,
            roster_version: request.head.version, roster_hash: Hash::from_bytes(request.head.hash), key_epoch: request.head.key_epoch,
            epoch: None, fp: None, view_revision: None, cursor_epoch: None, c: None, p: None, max: None, inl: false, window: None,
        };
        let (path, view, page) = match query {
            Query::Summary => (SUMMARY, None, None),
            Query::List { view, page } => (LIST, *view, Some(page)),
            Query::Changes { view, page } => (CHANGES, Some(*view), Some(page)),
            Query::Notice { view } => (NOTICE, Some(*view), None),
            Query::Window { view, file } => {
                ensure!(file.file.component.serves(request.circle.kind), Refused);
                file.ranges()?;
                wire.window = Some(file.clone());
                (WINDOW, Some(*view), None)
            }
        };
        if let Some(view) = view {
            wire.epoch = Some(view.epoch);
            wire.fp = Some(view.fp);
            wire.view_revision = Some(view.revision);
        }
        if let Some(page) = page {
            wire.cursor_epoch = page.cursor.epoch;
            wire.c = Some(page.cursor.c);
            wire.p = page.cursor.p.clone();
            wire.max = page.max;
            wire.inl = page.inline;
        }
        Ok((path, serde_json::to_vec(&wire)?))
    }

    fn scope(&self) -> Result<Request, Refused> {
        let id = HEXLOWER.decode(self.group_id.as_bytes()).ok().and_then(|bytes| bytes.try_into().ok()).ok_or(Refused)?;
        Ok(Request {
            circle: Circle::group(id, self.kind),
            head: RosterHead { version: self.roster_version, hash: *self.roster_hash.as_bytes(), key_epoch: self.key_epoch },
            version: self.version,
        })
    }

    fn query(self, path: &str) -> Result<Query, Refused> {
        let view = match (self.epoch, self.fp, self.view_revision) {
            (Some(epoch), Some(fp), Some(revision)) => Some(ViewRevision { epoch, fp, revision }),
            (None, None, None) => None,
            _ => return Err(Refused),
        };
        if matches!(path, LIST | CHANGES) {
            let c = self.c.ok_or(Refused)?;
            if self.window.is_some() || self.p.as_ref().is_some_and(|p| p.component.is_some() != p.relative_path.is_some())
                || (view.is_none() && (self.cursor_epoch.is_some() || self.p.is_some() || c != 0))
            {
                return Err(Refused);
            }
            let page = PageOptions { cursor: Cursor { epoch: self.cursor_epoch, c, p: self.p }, max: self.max, inline: self.inl };
            return if path == LIST { Ok(Query::List { view, page }) } else { Ok(Query::Changes { view: view.ok_or(Refused)?, page }) };
        }
        if self.cursor_epoch.is_some() || self.c.is_some() || self.p.is_some() || self.max.is_some() || self.inl {
            return Err(Refused);
        }
        match (path, view, self.window) {
            (SUMMARY, None, None) => Ok(Query::Summary),
            (NOTICE, Some(view), None) => Ok(Query::Notice { view }),
            (WINDOW, Some(view), Some(file)) => Ok(Query::Window { view, file }),
            _ => Err(Refused),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Binding {
    request_hash: Hash,
    requester: PublicKey,
    provider: PublicKey,
}

impl Binding {
    pub(crate) fn new(path: &str, request: &[u8], requester: PublicKey, provider: PublicKey) -> Self {
        let mut hash = blake3::Hasher::new_derive_key("Cache group sync v1 request");
        hash.update(path.as_bytes());
        hash.update(&[0]);
        hash.update(request);
        Self { request_hash: hash.finalize().into(), requester, provider }
    }
}

#[derive(Serialize, Deserialize)]
struct Envelope {
    binding: Binding,
    view: ViewRevision,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    windows: Option<WindowLimits>,
    #[serde(flatten)]
    response: Answer,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub(crate) struct WindowLimits {
    pub chunks: u64,
    pub byte_cap: Option<u64>,
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "type", content = "page", rename_all = "snake_case")]
enum Answer {
    Summary,
    List(Page),
    Changes(Page),
    Notice,
    Window,
}

#[derive(Clone)]
struct Admission {
    engine: Arc<Inner>,
    asker: Asker,
    request: Request,
    generation: ScopeGeneration,
}

impl Admission {
    fn check(&self, operation: Operation<'_>) -> Result<(), Refused> {
        self.engine.authorize_group_sync(self.asker, self.request, operation, Some(self.generation)).map(|_| ())
    }
}

#[derive(Clone)]
struct ServingView {
    admission: Admission,
    stamp: ServingStamp,
    view: ViewRevision,
    route: GroupRoute,
}

impl ServingView {
    fn open(admission: Admission, route: GroupRoute) -> Result<Self, Refused> {
        let stamp = admission.engine.circles.serving_stamp(admission.request.circle)?;
        let view = ViewRevision::new(admission.generation, stamp);
        Ok(Self { admission, stamp, view, route })
    }

    fn check(&self, resource: Resource<'_>) -> Result<(), Refused> {
        self.admission.check(Operation::Send(resource))?;
        let stamp = self.admission.engine.circles.serving_stamp(self.admission.request.circle)?;
        (stamp == self.stamp).then_some(()).ok_or(Refused)
    }

    fn file(&self, publication: &Publication, revision: u64, file: &ScopedFile) -> Result<std::path::PathBuf, Refused> {
        self.check(Resource::History)?;
        let (item, path) = self.admission.engine.circles.serving_file(self.admission.request.circle, publication, revision, file)?;
        self.check(Resource::Item(&item))?;
        Ok(path)
    }

    fn expect(&self, expected: Option<ViewRevision>) -> Result<()> {
        ensure!(expected.is_none_or(|view| view == self.view), VIEW_CHANGED);
        Ok(())
    }

    fn inline(&self, record: &Record, file: &ScopedFile) -> Option<String> {
        if file.component.last(&file.relative_path) || !self.admission.engine.group_inline_allowed(self.route, file) {
            return None;
        }
        let path = self.file(&record.publication, record.revision, file).ok()?;
        let mut bytes = Vec::new();
        File::open(path).ok()?.take(INLINE_MAX + 1).read_to_end(&mut bytes).ok()?;
        valid_bytes(file, &bytes).then(|| BASE64.encode(&bytes))
    }

    fn window_limits(&self) -> WindowLimits {
        let route = self.route;
        let ceiling = if route.bluetooth { cache_rns::speed::BLE_WINDOW_CHUNKS } else { blobs::WINDOW_CHUNKS };
        WindowLimits {
            chunks: route.speed.window_chunks().map_or(0, |count| count.min(ceiling)),
            byte_cap: route.byte_cap,
        }
    }

    fn page(&self, list: bool, options: PageOptions) -> Result<Page> {
        self.check(Resource::History)?;
        ensure!(options.cursor.matches(self.view), VIEW_CHANGED);
        let engine = &self.admission.engine;
        let mut records = engine.circles.serving_records(self.admission.request.circle, list, options.cursor.c, self.stamp)?;
        records.retain(|(_, record)| options.cursor.precedes(record));
        records.sort_by(|(_, a), (_, b)| a.order().cmp(&b.order()));
        let cap = engine.page_cap(crate::rns_transport::speed_of(self.route.speed));
        let cap = cap.min(options.max.unwrap_or(cap).max(1));
        let mut page = Page { records: Vec::new(), next: None };
        let mut bytes: usize = 0;
        for (item, mut record) in records {
            self.check(match record.operation {
                RecordOperation::Upsert => Resource::Item(&item),
                RecordOperation::Delete | RecordOperation::Withdraw if !record.publication_version.is_legacy() => Resource::History,
                RecordOperation::Delete => Resource::Tombstone(&item),
                RecordOperation::Withdraw => return Err(Refused.into()),
            })?;
            if options.inline {
                record.inline = record.file.as_ref().and_then(|file| self.inline(&record, file));
            }
            let len = serde_json::to_vec(&record)?.len() + 1;
            if bytes.saturating_add(len) > cap && !page.records.is_empty() {
                page.next = page.records.last().map(|record| record.cursor(self.view.epoch));
                break;
            }
            bytes += len;
            page.records.push(record);
        }
        Ok(page)
    }

    async fn window(&self, want: WindowRequest) -> Result<Vec<u8>> {
        let ranges = want.ranges()?;
        self.file(&want.publication, want.revision, &want.file)?;
        let route = self.route;
        let speed = crate::rns_transport::speed_of(route.speed);
        let limits = self.window_limits();
        ensure!(
            want.end_chunk - want.start_chunk <= limits.chunks
                && crate::class_carries(speed, &self.admission.engine.bulk, want.file.bulk_share(), want.file.size)
                && route.byte_cap.is_none_or(|cap| want.file.size <= cap),
            Refused
        );
        let bound = self.clone();
        tokio::task::spawn_blocking(move || {
            let path = bound.file(&want.publication, want.revision, &want.file)?;
            let store = bound.admission.engine.store.raw();
            let hash = want.file.hash;
            let encode = || {
                let size = want.file.size.to_le_bytes();
                store.encode_ranges_to_vec(&hash, &ranges).ok().filter(|piece| piece.starts_with(&size))
            };
            if let Some(bytes) = encode() {
                return Ok(bytes);
            }
            bound.file(&want.publication, want.revision, &want.file)?;
            let held = store.add_path(&path, ImportMode::Reference).map_err(|_| Refused)?;
            ensure!(held.hash == hash, Refused);
            bound.file(&want.publication, want.revision, &want.file)?;
            encode().ok_or_else(|| Refused.into())
        }).await.map_err(|_| Refused)?
    }
}

impl Inner {
    pub(crate) async fn serve_group_data(self: Arc<Self>, asker: Asker, route: GroupRoute, path: &str, body: &[u8]) -> Result<GroupReply> {
        if !self.group_exchange {
            bail!("unknown path");
        }
        if crate::groups::preferences::PATHS.contains(&path) {
            return self.serve_group_preferences(asker, route, path, body);
        }
        if !PATHS.contains(&path) {
            bail!("unknown path");
        }
        ensure!(body.len() <= MAX_REQUEST, Refused);
        let wire: WireRequest = serde_json::from_slice(body).map_err(|_| Refused)?;
        let request = wire.scope()?;
        let operation = match path {
            NOTICE => Operation::Receive(Resource::View),
            WINDOW => Operation::Send(Resource::View),
            _ => Operation::Send(Resource::History),
        };
        let generation = self.authorize_group_sync(asker, request, operation, None)?;
        ensure!(serves_kind(request.circle.kind), Refused);
        let (Asker::Linked(peer) | Asker::Member(peer)) = asker else { return Err(Refused.into()) };
        let binding = Binding::new(path, body, peer, self.device.public());
        let admission = Admission { engine: self, asker, request, generation };
        let query = wire.query(path)?;
        if let Query::Notice { view } = query {
            admission.engine.circles.notice_group_view(request.circle, peer, view);
            let body = serde_json::to_vec(&Envelope { binding, view, windows: None, response: Answer::Notice })?;
            return Ok(GroupReply { body, still_allowed: Box::new(move || admission.check(operation).is_ok()) });
        }

        if matches!(query, Query::Summary | Query::List { .. } | Query::Changes { .. }) {
            let engine = admission.engine.clone();
            tokio::task::spawn_blocking(move || engine.circles.refresh_package_rejections()).await??;
        }
        let scope = ServingView::open(admission, route)?;
        match query {
            Query::Summary => {
                let body = serde_json::to_vec(&Envelope {
                    binding, view: scope.view, windows: Some(scope.window_limits()), response: Answer::Summary,
                })?;
                Ok(GroupReply { body, still_allowed: Box::new(move || scope.check(Resource::History).is_ok()) })
            }
            Query::List { view, page } => serve_page(scope, binding, view, page, true).await,
            Query::Changes { view, page } => serve_page(scope, binding, Some(view), page, false).await,
            Query::Window { view, file } => {
                scope.expect(Some(view))?;
                let piece = scope.window(file.clone()).await?;
                #[cfg(feature = "test-hooks")]
                wait_before_sending_window(&scope.admission.engine.dir).await?;
                let header = serde_json::to_vec(&Envelope { binding, view, windows: None, response: Answer::Window })?;
                let mut body = Vec::with_capacity(4 + header.len() + piece.len());
                body.extend_from_slice(&(header.len() as u32).to_be_bytes());
                body.extend_from_slice(&header);
                body.extend_from_slice(&piece);
                Ok(GroupReply {
                    body,
                    still_allowed: Box::new(move || scope.file(&file.publication, file.revision, &file.file).is_ok()),
                })
            }
            Query::Notice { .. } => unreachable!("handled before opening a sending view"),
        }
    }
}

impl Inner {
    pub(crate) fn group_inline_allowed(&self, route: GroupRoute, file: &ScopedFile) -> bool {
        file.size <= INLINE_MAX && route.byte_cap.is_none_or(|cap| file.size <= cap)
            && (route.speed == cache_rns::Speed::Fast || !self.bulk.contains(file.bulk_share()))
    }

    pub(crate) fn sending_view(&self, peer: PublicKey, request: Request) -> Result<(ViewRevision, ScopeGeneration)> {
        let generation = self.authorize_group_sync(Asker::Member(peer), request, Operation::Send(Resource::History), None)?;
        let view = ViewRevision::new(generation, self.circles.serving_stamp(request.circle)?);
        Ok((view, generation))
    }

    pub(crate) async fn request_group_data(&self, peer: PublicKey, request: Request, generation: ScopeGeneration, query: Query) -> Result<(Reply, GroupRoute, Option<WindowLimits>)> {
        let (path, body) = WireRequest::encode(request, &query)?;
        ensure!(body.len() <= MAX_REQUEST && serves_kind(request.circle.kind), Refused);
        let operation = if path == NOTICE { Operation::Send(Resource::History) } else { Operation::Receive(Resource::View) };
        let present = || self.may_use_network()
            && self.authorize_group_sync(Asker::Member(peer), request, operation, Some(generation)).is_ok();
        ensure!(present(), Refused);
        let carries = |route: GroupRoute| match &query {
            Query::Window { file, .. } => {
                let speed = crate::rns_transport::speed_of(route.speed);
                let chunks = file.end_chunk - file.start_chunk;
                route.speed.window_chunks().is_some_and(|max| chunks <= max)
                    && (!route.bluetooth || chunks <= cache_rns::speed::BLE_WINDOW_CHUNKS)
                    && self.class_allows(speed, file.file.bulk_share(), file.file.size)
                    && route.byte_cap.is_none_or(|cap| file.file.size <= cap)
            }
            _ => true,
        };
        let binding = Binding::new(path, &body, self.device.public(), peer);
        let policy = cache_rns::GroupRequestPolicy {
            current: &present,
            carries: &carries,
            pace: matches!(&query, Query::Window { .. } | Query::List { page: PageOptions { inline: true, .. }, .. }
                | Query::Changes { page: PageOptions { inline: true, .. }, .. }),
        };
        let start = std::time::Instant::now();
        let (bytes, route) = self.net.group_data_request(peer, path, body, policy).await?;
        ensure!(present() && carries(route), Refused);
        let (reply, limits) = decode_reply(&query, request.circle.kind, binding, bytes)?;
        ensure!(present(), Refused);
        if let Reply::Window(bytes) = &reply {
            self.net.verified_group_window(peer, bytes.len() as u64, start.elapsed());
        }
        Ok((reply, route, limits))
    }
}

#[cfg(feature = "test-hooks")]
async fn wait_before_sending_window(dir: &std::path::Path) -> Result<()> {
    let hold = dir.join("hold-group-window");
    if hold.exists() {
        std::fs::write(dir.join("group-window-waiting"), b"waiting")?;
        tokio::time::timeout(std::time::Duration::from_secs(30), async {
            while hold.exists() {
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
        }).await.map_err(|_| Refused)?;
    }
    Ok(())
}

async fn serve_page(scope: ServingView, binding: Binding, view: Option<ViewRevision>, options: PageOptions, list: bool) -> Result<GroupReply> {
    scope.expect(view)?;
    tokio::task::spawn_blocking(move || {
        let page = scope.page(list, options)?;
        let inline: Vec<_> = page.records.iter().filter_map(|row| {
            row.inline.as_ref()?;
            Some((row.publication.clone(), row.revision, row.file.clone()?))
        }).collect();
        let response = if list { Answer::List(page) } else { Answer::Changes(page) };
        let body = serde_json::to_vec(&Envelope { binding, view: scope.view, windows: None, response })?;
        Ok(GroupReply {
            body,
            still_allowed: Box::new(move || {
                scope.check(Resource::History).is_ok() && inline.iter().all(|(source, revision, file)| scope.file(source, *revision, file).is_ok())
            }),
        })
    }).await.map_err(|_| Refused)?
}

fn decode_reply(query: &Query, kind: Kind, binding: Binding, mut bytes: Vec<u8>) -> Result<(Reply, Option<WindowLimits>)> {
    let (envelope, piece_offset) = match query {
        Query::Window { .. } => {
            let size = bytes.get(..4).ok_or(Refused)?;
            let size = u32::from_be_bytes(size.try_into().expect("4 bytes")) as usize;
            ensure!(size <= MAX_WINDOW_HEADER, Refused);
            let end = 4 + size;
            (serde_json::from_slice::<Envelope>(bytes.get(4..end).ok_or(Refused)?).map_err(|_| Refused)?, end)
        }
        _ => (serde_json::from_slice(&bytes).map_err(|_| Refused)?, 0),
    };
    ensure!(envelope.binding == binding, Refused);
    let view = envelope.view;
    let reply: Result<Reply> = match (query, envelope.response) {
        (Query::Summary, Answer::Summary) => Ok(Reply::Summary(view)),
        (Query::Notice { view: expected }, Answer::Notice) if *expected == view => Ok(Reply::Notice),
        (Query::Window { view: expected, file }, Answer::Window) if *expected == view => {
            Store::verify_ranges(&file.file.hash, file.file.size, &file.ranges()?, &bytes[piece_offset..]).map_err(|_| Refused)?;
            let len = bytes.len() - piece_offset;
            bytes.copy_within(piece_offset.., 0);
            bytes.truncate(len);
            Ok(Reply::Window(bytes))
        }
        (Query::List { view: expected, page }, Answer::List(rows)) if expected.is_none_or(|v| v == view) => {
            validate_page(page, view, &rows, kind, true)?;
            Ok(Reply::List(view, rows))
        }
        (Query::Changes { view: expected, page }, Answer::Changes(rows)) if *expected == view => {
            validate_page(page, view, &rows, kind, false)?;
            Ok(Reply::Changes(view, rows))
        }
        _ => Err(Refused.into()),
    };
    Ok((reply?, envelope.windows))
}

fn validate_page(options: &PageOptions, view: ViewRevision, page: &Page, kind: Kind, list: bool) -> Result<()> {
    ensure!(options.cursor.matches(view), VIEW_CHANGED);
    let mut cursor = options.cursor.clone();
    for record in &page.records {
        ensure!(record.revision <= view.revision && cursor.precedes(record), Refused);
        match record.operation {
            RecordOperation::Upsert => {
                let file = record.file.as_ref().ok_or(Refused)?;
                ensure!(file.component.serves(kind) && (options.inline || record.inline.is_none()), Refused);
                record.inline_bytes()?;
            }
            RecordOperation::Delete | RecordOperation::Withdraw => {
                ensure!(!list && record.file.is_none() && record.dependencies.is_empty() && record.inline.is_none(), Refused);
            }
        }
        cursor = record.cursor(view.epoch);
    }
    ensure!(page.next.as_ref().is_none_or(|next| !page.records.is_empty() && next == &cursor), Refused);
    Ok(())
}

impl SyncEngine {
    /// Ask an authenticated group peer. This call verifies the response and
    /// leaves all installation and scheduling to the caller.
    pub fn group_data_request(&self, peer: PublicKey, request: Request, query: Query) -> Result<Reply> {
        let (path, body) = WireRequest::encode(request, &query)?;
        ensure!(body.len() <= MAX_REQUEST && serves_kind(request.circle.kind), Refused);
        let operation = if path == NOTICE { Operation::Send(Resource::View) } else { Operation::Receive(Resource::View) };
        let asker = Asker::Member(peer);
        let generation = self.inner.authorize_group_sync(asker, request, operation, None)?;
        let admission = Admission { engine: self.inner.clone(), asker, request, generation };
        let binding = Binding::new(path, &body, self.inner.device.public(), peer);
        let destination = peer.to_string();
        let linked = self.inner.contact_allowed(&destination);
        let before_send = admission.clone();
        let bytes = self.rt.block_on(self.inner.net.group_request_checked(
            &destination, linked, path, body, Arc::new(move || before_send.check(operation).is_ok()),
        ))?;
        admission.check(operation)?;
        let (reply, _) = decode_reply(&query, request.circle.kind, binding, bytes)?;
        admission.check(operation)?;
        Ok(reply)
    }

    /// Rebuild a scoped list if a continuation discovers a changed view.
    pub fn group_data_list(&self, peer: PublicKey, request: Request, max: Option<usize>, inline: bool) -> Result<(ViewRevision, Vec<Record>)> {
        for _ in 0..3 {
            let mut view = None;
            let mut cursor = Cursor::default();
            let mut records = Vec::new();
            loop {
                let query = Query::List { view, page: PageOptions { cursor, max, inline } };
                match self.group_data_request(peer, request, query) {
                    Ok(Reply::List(revision, page)) => {
                        records.extend(page.records);
                        let Some(next) = page.next else { return Ok((revision, records)) };
                        view = Some(revision);
                        cursor = next;
                    }
                    Ok(_) => return Err(Refused.into()),
                    Err(err) if err.to_string() == VIEW_CHANGED => break,
                    Err(err) => return Err(err),
                }
            }
        }
        Err(anyhow!(VIEW_CHANGED))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use cache_store::keys::SecretKey;

    #[test]
    fn response_must_match_both_peer_keys_and_every_request_byte() {
        let asker = SecretKey::generate().public();
        let provider = SecretKey::generate().public();
        let other = SecretKey::generate().public();
        let view = ViewRevision { epoch: Hash::EMPTY, fp: Hash::EMPTY, revision: 3 };
        let ask = b"{\"group_id\":\"same\"}";
        let expected = Binding::new(SUMMARY, ask, asker, provider);
        let encode = |binding| serde_json::to_vec(&Envelope { view, binding, windows: None, response: Answer::Summary }).unwrap();
        assert_eq!(decode_reply(&Query::Summary, Kind::Models, expected, encode(expected)).unwrap().0, Reply::Summary(view));
        for other in [
            Binding::new(SUMMARY, ask, other, provider),
            Binding::new(SUMMARY, ask, asker, other),
            Binding::new(LIST, ask, asker, provider),
            Binding::new(SUMMARY, b"{\"group_id\":\"other\"}", asker, provider),
        ] {
            assert!(decode_reply(&Query::Summary, Kind::Models, expected, encode(other)).is_err());
        }
    }

    #[test]
    fn window_proof_is_verified_without_populating_a_receiving_store() {
        let temp = tempfile::tempdir().unwrap();
        let store = Store::open(temp.path(), cache_store::Options::default()).unwrap();
        let data = vec![9u8; 20_000];
        let held = store.add_bytes(&data).unwrap();
        let request = WindowRequest {
            publication: Publication { publisher: "provider".into(), item_id: "item".into() },
            revision: 7,
            file: ScopedFile { component: Component::Models, relative_path: "model".into(), hash: held.hash, size: data.len() as u64 },
            start_chunk: 2,
            end_chunk: 4,
        };
        let view = ViewRevision { epoch: Hash::EMPTY, fp: Hash::EMPTY, revision: 7 };
        let provider = SecretKey::generate().public();
        let asker = SecretKey::generate().public();
        let binding = Binding::new(WINDOW, b"the exact window request", asker, provider);
        let piece = store.encode_ranges_to_vec(&held.hash, &request.ranges().unwrap()).unwrap();
        let header = serde_json::to_vec(&Envelope { view, binding, windows: None, response: Answer::Window }).unwrap();
        let response = [(header.len() as u32).to_be_bytes().as_slice(), &header, &piece].concat();
        let query = Query::Window { view, file: request };
        assert_eq!(decode_reply(&query, Kind::Models, binding, response.clone()).unwrap().0, Reply::Window(piece));
        let mut corrupted = response;
        *corrupted.last_mut().unwrap() ^= 1;
        assert!(decode_reply(&query, Kind::Models, binding, corrupted).is_err());
    }
}
