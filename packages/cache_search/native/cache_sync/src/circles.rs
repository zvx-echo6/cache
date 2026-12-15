//! Local item catalogue and circle histories. Linked files are indexed by the legacy
//! scanner and referenced in place. Group imports live in private, item-ID directories.
//! This module has no transport or blob-serving entry point.

use crate::{
    delta::Mirror,
    hash_file,
    index::{Entry, Index, Ver},
    mtime_ms, now_ms, safe_join_with, token, walk, write_json, Seen, ViewInputs, SETTLE,
};
use anyhow::{ensure, Context, Result};
use cache_groups::GroupId;
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::ErrorKind,
    path::{Path, PathBuf},
    sync::Mutex,
};

pub(crate) const PRIVATE_ITEMS: &str = ".circle-items";

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub enum Audience {
    Linked,
    Group(GroupId),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub enum Kind {
    Library,
    Maps,
    Models,
    Videos,
    Notebooks,
    Settings,
    ApiKeys,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub struct Circle {
    pub audience: Audience,
    pub kind: Kind,
}

impl Circle {
    pub const fn linked(kind: Kind) -> Self {
        Self {
            audience: Audience::Linked,
            kind,
        }
    }

    pub const fn group(id: GroupId, kind: Kind) -> Self {
        Self {
            audience: Audience::Group(id),
            kind,
        }
    }

    fn is_group(self) -> bool {
        matches!(self.audience, Audience::Group(_))
    }
}

/// A physical root. The two library roots and two map roots each share one kind.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Folder {
    Library,
    Libraries,
    Maps,
    Regions,
    Models,
    Videos,
    Notebooks,
    Indexes,
}

impl Folder {
    pub fn name(self) -> &'static str {
        match self {
            Self::Library => "library",
            Self::Libraries => "libraries",
            Self::Maps => "maps",
            Self::Regions => "regions",
            Self::Models => "models",
            Self::Videos => "videos",
            Self::Notebooks => "notebooks",
            Self::Indexes => "indexes",
        }
    }

    pub(crate) fn from_share(share: &str) -> Option<Self> {
        match share {
            "library" => Some(Self::Library),
            "libraries" => Some(Self::Libraries),
            "maps" => Some(Self::Maps),
            "regions" => Some(Self::Regions),
            "models" => Some(Self::Models),
            "videos" => Some(Self::Videos),
            "notebooks" => Some(Self::Notebooks),
            "indexes" => Some(Self::Indexes),
            _ => None,
        }
    }

    fn permits(self, kind: Kind) -> bool {
        self.kind() == Some(kind)
            || (self == Self::Indexes && matches!(kind, Kind::Library | Kind::Maps | Kind::Videos))
    }

    fn kind(self) -> Option<Kind> {
        Some(match self {
            Self::Library | Self::Libraries => Kind::Library,
            Self::Maps | Self::Regions => Kind::Maps,
            Self::Models => Kind::Models,
            Self::Videos => Kind::Videos,
            Self::Notebooks => Kind::Notebooks,
            // Indexes are components of their sources. E7 will bind local snapshots to those sources.
            Self::Indexes => return None,
        })
    }

    fn unit(self, path: &str) -> Option<&str> {
        let head = path.split('/').next()?;
        match self {
            Self::Library => {
                let name = path.strip_suffix(".icon.png").unwrap_or(path);
                (!name.contains('/') && name.to_ascii_lowercase().ends_with(".zim")).then_some(name)
            }
            Self::Libraries | Self::Models => Some(head),
            Self::Maps => {
                let rest = path.strip_prefix("store-share/")?;
                let (layer, _) = rest.split_once('/')?;
                Some(&path[.."store-share/".len() + layer.len()])
            }
            Self::Regions => Some("**"),
            Self::Videos => {
                let mut parts = path.split('/');
                (parts.next()? == "downloads").then_some(())?;
                let site = parts.next()?;
                let video = parts.next()?;
                parts.next()?;
                Some(&path[.."downloads/".len() + site.len() + 1 + video.len()])
            }
            Self::Notebooks => {
                (path.contains('/') && !matches!(head, "photos" | "_deleted" | ".cache")).then_some(head)
            }
            Self::Indexes => None,
        }
    }

    // Protect native-only callers that have no linked exclusion table. Mixed map
    // catalogues and notebook-wide metadata are deliberately excluded by unit().
    fn skip(self) -> &'static [&'static str] {
        match self {
            Self::Library => &["*.illustration.png"],
            Self::Libraries => &[
                "*/index",
                "*/index-snapshots",
                "my-books*/shard*",
                "my-books*/copies.jsonl",
                "my-books*/documents.tsv",
                "my-books*/SHA256SUMS",
            ],
            Self::Maps => &[
                "tilejson",
                "tiles.sqlite*",
                "store",
                "**/*-shm",
                "**/*-journal",
                "**/* (conflict, *",
            ],
            Self::Regions => &[
                "index",
                "places/index",
                "**/*-shm",
                "**/*-journal",
                "regions.sqlite*",
                "places/*.sqlite*",
                "places/*/common.sqlite*",
                "places/CURRENT",
                "**/* (conflict, *",
            ],
            Self::Models => &["**/*.part"],
            Self::Indexes => &["*/*/.build", ".local", "**/*-shm", "**/*-wal", "**/*-journal"],
            _ => &[],
        }
    }

    fn valid(self, path: &str) -> bool {
        !crate::matches_exclusion(self.skip().iter().copied(), path)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub struct ItemId(String);

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ManifestFile {
    pub folder: Folder,
    pub path: String,
    pub entry: Entry,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct Manifest {
    pub version: u64,
    pub files: Vec<ManifestFile>,
    pub dependencies: BTreeSet<ItemId>,
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub struct GroupPublication {
    pub circle: Circle,
    pub publisher: String,
    /// Identity supplied by that publication, scoped to its circle and publisher.
    pub item: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum Origin {
    Local,
    Linked,
    Group(GroupPublication),
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
enum Location {
    Root { folder: Folder, unit: String },
    Private,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Item {
    pub kind: Kind,
    pub origin: Origin,
    pub manifest: Manifest,
    location: Location,
    available: bool,
    deleted: bool,
    /// Legacy scans cannot establish that a notebook is non-private.
    automatic: bool,
    /// A subset of the manifest in today's linked view.
    linked: BTreeSet<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    seen: BTreeMap<Folder, Seen>,
}

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum SettingsMode {
    #[default]
    Off,
    Match,
    SendMine,
    TakeTheirs,
}

/// Group preferences stored locally. Settings and keys store choice names only.
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Selection {
    pub enabled: bool,
    pub items: BTreeMap<ItemId, bool>,
    pub settings_mode: SettingsMode,
    pub settings: BTreeSet<String>,
    pub key_names: BTreeSet<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Operation {
    Publish,
    Withdraw,
    Delete,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum PublicationSource {
    Local,
    GroupReplica(GroupPublication),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Revision {
    counter: u64,
    operation: Operation,
    version: u64,
    source: PublicationSource,
    /// Only populated for the legacy subset of an item in a linked root.
    linked: BTreeSet<String>,
    /// A linked item can change outside the offered subset without moving this counter.
    linked_digest: Option<String>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Change {
    pub item: ItemId,
    pub counter: u64,
    pub operation: Operation,
    pub version: u64,
    pub source: PublicationSource,
    pub manifest: Option<Manifest>,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct View {
    pub counter: u64,
    pub changes: Vec<Change>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct CircleState {
    circle: Circle,
    selection: Selection,
    counter: u64,
    revisions: BTreeMap<ItemId, Revision>,
    mirrors: BTreeMap<String, BTreeMap<Folder, Mirror>>,
}

impl CircleState {
    fn new(circle: Circle) -> Self {
        Self {
            circle,
            selection: Selection::default(),
            counter: 0,
            revisions: BTreeMap::new(),
            mirrors: BTreeMap::new(),
        }
    }

    fn selected(&self, id: &ItemId, item: &Item) -> bool {
        let explicit = self.selection.items.get(id).copied();
        match self.circle.audience {
            Audience::Linked => match item.location {
                Location::Root { .. } => !item.linked.is_empty(),
                Location::Private => explicit == Some(true),
            },
            Audience::Group(_) => {
                self.selection.enabled
                    && explicit.unwrap_or_else(|| match &item.origin {
                        Origin::Local => item.automatic,
                        Origin::Linked => false,
                        Origin::Group(source) => source.circle == self.circle,
                    })
            }
        }
    }

    fn refresh(&mut self, items: &BTreeMap<ItemId, Item>, policy_changed: bool) {
        let next = self.counter + 1;
        let mut changed = policy_changed;
        for (id, item) in items.iter().filter(|(_, item)| item.kind == self.circle.kind) {
            let old = self.revisions.get(id);
            let linked = if self.circle.audience == Audience::Linked {
                item.linked.clone()
            } else {
                BTreeSet::new()
            };
            let (operation, source) = if self.selected(id, item) && item.available {
                let source = match &item.origin {
                    Origin::Group(source) if source.circle == self.circle => {
                        PublicationSource::GroupReplica(source.clone())
                    }
                    _ => PublicationSource::Local,
                };
                (Operation::Publish, source)
            } else if let Some(old) = old.filter(|old| old.operation == Operation::Publish) {
                (
                    if item.deleted {
                        Operation::Delete
                    } else {
                        Operation::Withdraw
                    },
                    old.source.clone(),
                )
            } else {
                continue;
            };
            let linked_digest =
                (operation == Operation::Publish && !linked.is_empty()).then(|| linked_digest(&item.manifest, &linked));
            if old.is_some_and(|r| {
                r.operation == operation
                    && r.source == source
                    && match &linked_digest {
                        Some(digest) => r.linked_digest.as_ref() == Some(digest),
                        None => r.version == item.manifest.version && r.linked_digest.is_none(),
                    }
            }) {
                continue;
            }
            self.revisions.insert(
                id.clone(),
                Revision {
                    counter: next,
                    operation,
                    version: item.manifest.version,
                    source,
                    linked,
                    linked_digest,
                },
            );
            changed = true;
        }
        if changed {
            self.counter = next;
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct Root {
    path: PathBuf,
    /// Standalone inventory may be registered even when the linked kind is off.
    standalone: bool,
}

#[derive(Debug, Default, Clone, PartialEq, Serialize, Deserialize)]
struct State {
    items: BTreeMap<ItemId, Item>,
    roots: BTreeMap<Folder, Root>,
    circles: Vec<CircleState>,
}

impl State {
    fn get(&self, circle: Circle) -> Option<&CircleState> {
        self.circles.iter().find(|state| state.circle == circle)
    }

    fn get_or_insert(&mut self, circle: Circle) -> &mut CircleState {
        if let Some(i) = self.circles.iter().position(|state| state.circle == circle) {
            return &mut self.circles[i];
        }
        self.circles.push(CircleState::new(circle));
        self.circles.last_mut().unwrap()
    }

    fn refresh(&mut self, policy_changed: Option<Circle>) {
        for state in &mut self.circles {
            state.refresh(&self.items, policy_changed == Some(state.circle));
        }
    }

    fn clear_linked(&mut self, folder: Folder) {
        for item in self.items.values_mut() {
            if matches!(item.location, Location::Root { folder: f, .. } if f == folder) {
                item.linked.clear();
            }
        }
    }
}

/// A pending local install. Only successful admission makes this directory part
/// of the catalogue. Its name is distinct even for identical paths from two groups.
pub struct StagedItem {
    id: ItemId,
    path: PathBuf,
    admitted: bool,
}

impl StagedItem {
    pub fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for StagedItem {
    fn drop(&mut self) {
        if !self.admitted {
            let _ = fs::remove_dir_all(&self.path);
        }
    }
}

pub struct Catalogue {
    state_path: PathBuf,
    private: PathBuf,
    me: String,
    state: Mutex<State>,
}

impl Catalogue {
    pub(crate) fn open(dir: &Path, me: String) -> Result<Self> {
        let private = dir.join(PRIVATE_ITEMS);
        match fs::symlink_metadata(&private) {
            Ok(meta) => ensure!(meta.is_dir(), "private item root must be a real directory"),
            Err(e) if e.kind() == ErrorKind::NotFound => {}
            Err(e) => return Err(e.into()),
        }
        let state_path = private.join("catalogue.json");
        let state = match fs::read(&state_path) {
            Ok(bytes) => serde_json::from_slice(&bytes).context("could not read the item catalogue")?,
            Err(e) if e.kind() == ErrorKind::NotFound => State::default(),
            Err(e) => return Err(e).context("could not open the item catalogue"),
        };
        Ok(Self {
            state_path,
            private,
            me,
            state: Mutex::new(state),
        })
    }

    /// Stage and publish the state together. Readers see either complete version.
    fn change<T>(&self, apply: impl FnOnce(&mut State) -> Result<T>) -> Result<T> {
        let mut current = self.state.lock().unwrap();
        let mut next = current.clone();
        let result = apply(&mut next)?;
        if next != *current {
            write_json(&self.state_path, &next)?;
            *current = next;
        }
        Ok(result)
    }

    pub fn items(&self, kind: Kind) -> BTreeMap<ItemId, Item> {
        self.state
            .lock()
            .unwrap()
            .items
            .iter()
            .filter(|(_, i)| i.kind == kind)
            .map(|(id, i)| (id.clone(), i.clone()))
            .collect()
    }

    pub fn selection(&self, circle: Circle) -> Selection {
        self.state
            .lock()
            .unwrap()
            .get(circle)
            .map(|s| s.selection.clone())
            .unwrap_or_default()
    }

    pub fn set_selection(&self, circle: Circle, selection: Selection) -> Result<()> {
        ensure!(
            circle.is_group(),
            "legacy linked selections use the linked share settings"
        );
        ensure!(
            circle.kind == Kind::ApiKeys || selection.key_names.is_empty(),
            "key names need an API keys circle"
        );
        ensure!(
            circle.kind == Kind::Settings
                || (selection.settings_mode == SettingsMode::Off && selection.settings.is_empty()),
            "settings choices need a Settings circle"
        );
        self.change(|state| {
            ensure!(
                selection
                    .items
                    .keys()
                    .all(|id| state.items.get(id).is_some_and(|i| i.kind == circle.kind)),
                "selection contains an unknown item or a different kind"
            );
            let choices = &mut state.get_or_insert(circle).selection;
            if *choices != selection {
                *choices = selection;
                state.refresh(Some(circle));
            }
            Ok(())
        })
    }

    /// Admit a notebook to the automatic default when the inventory can establish
    /// its privacy. This choice is independent of the linked off patterns.
    pub fn set_automatic(&self, id: &ItemId, on: bool) -> Result<()> {
        self.change(|state| {
            let item = state.items.get_mut(id).context("unknown item")?;
            item.automatic = on;
            state.refresh(None);
            Ok(())
        })
    }

    /// Select a group import for the local Linked circle explicitly. The legacy
    /// exporter still reads its own roots. Projecting a managed copy into the
    /// linked protocol is a separate operation requiring a path/version binding.
    pub fn select_private_for_linked(&self, id: &ItemId, on: bool) -> Result<()> {
        self.change(|state| {
            let item = state.items.get(id).context("unknown item")?;
            ensure!(
                item.location == Location::Private,
                "linked root items use existing linked settings"
            );
            state
                .get_or_insert(Circle::linked(item.kind))
                .selection
                .items
                .insert(id.clone(), on);
            state.refresh(None);
            Ok(())
        })
    }

    pub fn view(&self, circle: Circle) -> View {
        self.read_view(circle, None)
    }

    pub fn changes_since(&self, circle: Circle, counter: u64) -> View {
        self.read_view(circle, Some(counter))
    }

    fn read_view(&self, circle: Circle, since: Option<u64>) -> View {
        let state = self.state.lock().unwrap();
        let Some(scope) = state.get(circle) else {
            return View::default();
        };
        let mut changes = Vec::new();
        for (id, rev) in &scope.revisions {
            if !since.map_or(rev.operation == Operation::Publish, |since| rev.counter > since) {
                continue;
            }
            let manifest = (rev.operation == Operation::Publish).then(|| {
                let mut manifest = state.items[id].manifest.clone();
                if !rev.linked.is_empty() {
                    manifest.files.retain(|file| rev.linked.contains(&file.path));
                }
                manifest.version = rev.version;
                manifest
            });
            changes.push(Change {
                item: id.clone(),
                counter: rev.counter,
                operation: rev.operation,
                version: rev.version,
                source: rev.source.clone(),
                manifest,
            });
        }
        changes.sort_by_key(|change| change.counter);
        View {
            counter: scope.counter,
            changes,
        }
    }

    pub fn save_group_mirror(&self, circle: Circle, peer: &str, folder: Folder, mirror: Mirror) -> Result<()> {
        ensure!(
            circle.is_group() && folder.permits(circle.kind),
            "mirror scope does not match the folder"
        );
        self.change(|state| {
            state
                .get_or_insert(circle)
                .mirrors
                .entry(peer.to_owned())
                .or_default()
                .insert(folder, mirror);
            Ok(())
        })
    }

    pub fn group_mirror(&self, circle: Circle, peer: &str, folder: Folder) -> Option<Mirror> {
        self.state
            .lock()
            .unwrap()
            .get(circle)?
            .mirrors
            .get(peer)?
            .get(&folder)
            .cloned()
    }

    pub fn group_providers(&self, circle: Circle, folder: Folder, hash: &str) -> Vec<String> {
        let state = self.state.lock().unwrap();
        let Some(scope) = state.get(circle).filter(|s| s.selection.enabled) else {
            return Vec::new();
        };
        scope
            .mirrors
            .iter()
            .filter(|(peer, folders)| {
                **peer != self.me
                    && folders
                        .get(&folder)
                        .is_some_and(|m| m.files.values().any(|entry| !entry.deleted && entry.hash == hash))
            })
            .map(|(peer, _)| peer.clone())
            .collect()
    }

    /// The legacy scans (including indexes and notebooks) must never root in a
    /// private managed directory, even if the caller uses a symlink to one.
    pub(crate) fn protect_root(&self, path: &Path) -> Result<()> {
        let private = fs::canonicalize(&self.private).unwrap_or_else(|_| {
            let dir = self.private.parent().unwrap();
            fs::canonicalize(dir)
                .unwrap_or_else(|_| dir.to_owned())
                .join(PRIVATE_ITEMS)
        });
        ensure!(
            !path.components().any(|part| part.as_os_str() == PRIVATE_ITEMS),
            "the private circle item store cannot be a share root"
        );
        let mut ancestor = path;
        loop {
            match fs::canonicalize(ancestor) {
                Ok(absolute) => {
                    ensure!(
                        !absolute.starts_with(&private),
                        "the private circle item store cannot be a share root"
                    );
                    return Ok(());
                }
                Err(e) if e.kind() == ErrorKind::NotFound => {
                    ancestor = ancestor.parent().ok_or(e)?;
                    if ancestor.as_os_str().is_empty() {
                        ancestor = Path::new(".");
                    }
                }
                // Keep the legacy behaviour for roots that cannot currently
                // be read, for example a volume with changed permissions.
                Err(_) => return Ok(()),
            }
        }
    }

    pub fn begin_import(&self) -> Result<StagedItem> {
        fs::create_dir_all(&self.private)?;
        ensure!(
            fs::symlink_metadata(&self.private)?.is_dir(),
            "private item root must be a real directory"
        );
        let items = self.private.join("items");
        fs::create_dir_all(&items)?;
        ensure!(
            fs::symlink_metadata(&items)?.is_dir(),
            "item directory must be a real directory"
        );
        loop {
            let id = ItemId(token());
            let path = items.join(&id.0);
            match fs::create_dir(&path) {
                Ok(()) => {
                    return Ok(StagedItem {
                        id,
                        path,
                        admitted: false,
                    })
                }
                Err(e) if e.kind() == ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(e.into()),
            }
        }
    }

    /// Register a complete, locally prepared group item after verifying every
    /// manifest file. No wire handler calls this method. A replay of the same
    /// publication returns its existing ID and drops the redundant staging copy.
    pub fn admit_group_item(
        &self,
        mut stage: StagedItem,
        source: GroupPublication,
        mut manifest: Manifest,
    ) -> Result<ItemId> {
        ensure!(
            stage.path.parent() == Some(self.private.join("items").as_path()),
            "staging belongs to another engine"
        );
        ensure!(source.circle.is_group(), "a group publication needs a group circle");
        ensure!(
            !source.publisher.is_empty() && !source.item.is_empty(),
            "publication identity is required"
        );
        ensure!(
            !matches!(source.circle.kind, Kind::Settings | Kind::ApiKeys),
            "settings and key values cannot be stored as files"
        );
        ensure!(!manifest.files.is_empty(), "missing files");
        manifest
            .files
            .sort_by(|a, b| (a.folder, &a.path).cmp(&(b.folder, &b.path)));
        ensure!(
            manifest
                .files
                .windows(2)
                .all(|p| p[0].folder != p[1].folder || p[0].path != p[1].path),
            "duplicate manifest path"
        );
        let kind = source.circle.kind;
        check_item_unit(kind, &manifest.files)?;
        let mut seen: BTreeMap<Folder, Seen> = BTreeMap::new();
        for file in &mut manifest.files {
            ensure!(
                !file.entry.deleted && file.folder.valid(&file.path),
                "invalid manifest file"
            );
            let path = managed_path(&stage.path, file.folder, &file.path)?;
            let key = file_key(&path)?;
            ensure!(
                key.0 == file.entry.size && hash_file(&path)? == file.entry.hash && file_key(&path)? == key,
                "file does not match manifest"
            );
            file.entry.ctr = 0;
            seen.entry(file.folder).or_default().insert(file.path.clone(), key);
        }
        let mut installed = Vec::new();
        enumerate_files(&stage.path, &stage.path, &mut installed)?;
        let declared: BTreeSet<_> = manifest
            .files
            .iter()
            .map(|f| Path::new(f.folder.name()).join(&f.path))
            .collect();
        ensure!(
            installed.into_iter().collect::<BTreeSet<_>>() == declared,
            "staging contains files outside the manifest"
        );
        let id = self.change(|state| {
            ensure!(
                state.get(source.circle).is_some_and(|s| s.selection.enabled),
                "circle is off"
            );
            ensure!(
                manifest.dependencies.iter().all(|id| state.items.contains_key(id)),
                "unknown dependency"
            );
            let origin = Origin::Group(source);
            if let Some((id, old)) = state.items.iter().find(|(_, item)| item.origin == origin) {
                ensure!(
                    old.available && same_content(&old.manifest, &manifest),
                    "this publication already has an installed version"
                );
                return Ok(id.clone());
            }
            manifest.version = 1;
            let item = Item {
                kind,
                origin,
                manifest,
                location: Location::Private,
                available: true,
                deleted: false,
                automatic: false,
                linked: BTreeSet::new(),
                seen,
            };
            state.items.insert(stage.id.clone(), item);
            state.refresh(None);
            Ok(stage.id.clone())
        })?;
        stage.admitted = id == stage.id;
        Ok(id)
    }

    /// Mark an explicit deletion in the circles where the item was active.
    /// Filesystem absence alone does not call this method.
    pub fn record_delete(&self, id: &ItemId) -> Result<()> {
        self.change(|state| {
            let item = state.items.get_mut(id).context("unknown item")?;
            if !item.deleted {
                item.deleted = true;
                item.available = false;
                item.manifest.version += 1;
                state.refresh(None);
            }
            Ok(())
        })
    }

    pub fn file_path(&self, id: &ItemId, folder: Folder, relative: &str) -> Option<PathBuf> {
        let state = self.state.lock().unwrap();
        let item = state.items.get(id)?;
        if !item.available
            || !item
                .manifest
                .files
                .iter()
                .any(|f| f.folder == folder && f.path == relative)
        {
            return None;
        }
        match item.location {
            Location::Root { .. } => safe_join_with(&state.roots.get(&folder)?.path, relative, &[]),
            Location::Private => managed_path(&self.private.join("items").join(&id.0), folder, relative).ok(),
        }
    }

    pub(crate) fn detach_linked(&self, folder: Folder) -> Result<()> {
        self.change(|state| {
            state.clear_linked(folder);
            state.refresh(None);
            Ok(())
        })
    }

    pub(crate) fn retain_linked(&self, active: &BTreeSet<Folder>) -> Result<()> {
        self.change(|state| {
            for folder in state.roots.keys().copied().collect::<Vec<_>>() {
                if !active.contains(&folder) {
                    state.clear_linked(folder);
                }
            }
            state.refresh(None);
            Ok(())
        })
    }

    pub(crate) fn observe_linked(&self, folder: Folder, root: &Path, index: &Index, view: &ViewInputs) -> Result<()> {
        self.observe_root(folder, root, &index.files, Some(view), None)
    }

    fn observe_root(
        &self,
        folder: Folder,
        path: &Path,
        index: &BTreeMap<String, Entry>,
        view: Option<&ViewInputs>,
        seen: Option<&Seen>,
    ) -> Result<()> {
        let Some(kind) = folder.kind() else { return Ok(()) };
        let path = fs::canonicalize(path)?;
        self.change(|state| {
            let root = state.roots.entry(folder).or_insert_with(|| Root {
                path: path.clone(),
                standalone: false,
            });
            ensure!(
                !root.standalone || path == root.path,
                "registered inventory and linked share use different paths"
            );
            root.path = path;
            state.get_or_insert(Circle::linked(kind));
            let known: BTreeMap<String, ItemId> = state
                .items
                .iter()
                .filter_map(|(id, item)| match &item.location {
                    Location::Root { folder: f, unit } if *f == folder => Some((unit.clone(), id.clone())),
                    _ => None,
                })
                .collect();
            let mut candidates: BTreeMap<&str, Vec<ManifestFile>> = BTreeMap::new();
            for (rel, entry) in index {
                if !entry.deleted && folder.valid(rel) {
                    if let Some(unit) = folder.unit(rel) {
                        let mut entry = entry.clone();
                        entry.ctr = 0;
                        candidates.entry(unit).or_default().push(ManifestFile {
                            folder,
                            path: rel.clone(),
                            entry,
                        });
                    }
                }
            }
            // A ZIM's saved icon is only a component of a ZIM that is still present.
            if folder == Folder::Library {
                candidates.retain(|unit, files| files.iter().any(|file| file.path == *unit));
            }
            for (unit, id) in &known {
                if !candidates.contains_key(unit.as_str()) {
                    let item = state.items.get_mut(id).unwrap();
                    item.available = false;
                    item.linked.clear();
                }
            }
            for (unit, files) in candidates {
                let linked = files
                    .iter()
                    .filter(|file| view.is_some_and(|view| view.admits(&file.path, &file.entry)))
                    .map(|file| file.path.clone())
                    .collect();
                let id = known.get(unit).cloned().unwrap_or_else(|| ItemId(token()));
                let item = state.items.entry(id).or_insert_with(|| Item {
                    kind,
                    origin: if files
                        .iter()
                        .any(|f| f.entry.ver.by != self.me || f.entry.hist.iter().any(|v| v.by != self.me))
                    {
                        Origin::Linked
                    } else {
                        Origin::Local
                    },
                    manifest: Manifest::default(),
                    location: Location::Root {
                        folder,
                        unit: unit.to_owned(),
                    },
                    available: true,
                    deleted: false,
                    automatic: kind != Kind::Notebooks,
                    linked: BTreeSet::new(),
                    seen: BTreeMap::new(),
                });
                if item.deleted {
                    continue;
                }
                item.available = true;
                item.linked = linked;
                if let Some(seen) = seen {
                    let keys = files
                        .iter()
                        .filter_map(|f| seen.get(&f.path).map(|key| (f.path.clone(), *key)))
                        .collect();
                    item.seen.insert(folder, keys);
                }
                item.update_files(files);
            }
            state.refresh(None);
            Ok(())
        })
    }

    /// Register an inventory root independently of linked sharing. It is scanned
    /// only when the legacy scanner does not own that root.
    pub(crate) fn register_root(&self, folder: Folder, path: &Path) -> Result<()> {
        ensure!(folder.kind().is_some(), "indexes need a parent item");
        self.protect_root(path)?;
        let path = fs::canonicalize(path)?;
        ensure!(path.is_dir(), "inventory root is not a directory");
        self.change(|state| {
            ensure!(
                !state
                    .roots
                    .iter()
                    .any(|(f, root)| *f != folder && (path.starts_with(&root.path) || root.path.starts_with(&path))),
                "inventory roots overlap"
            );
            let root = state.roots.entry(folder).or_insert_with(|| Root {
                path: path.clone(),
                standalone: true,
            });
            ensure!(
                root.path == path,
                "inventory already has a different root for this folder"
            );
            root.standalone = true;
            Ok(())
        })
    }

    pub(crate) fn rescan(
        &self,
        active_linked: &BTreeSet<Folder>,
        exclude: &BTreeMap<String, Vec<String>>,
        legacy_index: impl Fn(Folder) -> Index,
    ) -> Result<()> {
        let (roots, active_kinds) = {
            let state = self.state.lock().unwrap();
            let kinds: BTreeSet<_> = state
                .circles
                .iter()
                .filter(|scope| scope.circle.is_group() && scope.selection.enabled)
                .map(|scope| scope.circle.kind)
                .collect();
            (state.roots.clone(), kinds)
        };
        for (folder, root) in roots {
            let in_use = root.standalone || folder.kind().is_some_and(|kind| active_kinds.contains(&kind));
            if in_use && !active_linked.contains(&folder) {
                let extra = exclude.get(folder.name()).map_or(&[][..], Vec::as_slice);
                self.scan_root(folder, &root.path, extra, legacy_index(folder))?;
            }
        }
        self.rescan_private()
    }

    fn scan_root(&self, folder: Folder, root: &Path, extra: &[String], history: Index) -> Result<()> {
        let mut files = Vec::new();
        let mut complete = true;
        let mut skip: Vec<_> = folder.skip().iter().map(|s| s.to_string()).collect();
        skip.extend_from_slice(extra);
        walk(root, root, &skip, &[], &mut files, &mut complete);
        if !complete {
            return Ok(());
        }
        // An upgraded root can keep its linked history after its linked switch
        // was turned off. Use that history when classifying its first scan.
        let mut old = history.files;
        old.retain(|_, entry| !entry.deleted);
        let mut seen = Seen::new();
        {
            let state = self.state.lock().unwrap();
            for item in state
                .items
                .values()
                .filter(|item| matches!(item.location, Location::Root { folder: f, .. } if f == folder))
            {
                old.extend(
                    item.manifest
                        .files
                        .iter()
                        .map(|file| (file.path.clone(), file.entry.clone())),
                );
                seen.extend(
                    item.seen
                        .values()
                        .flat_map(|paths| paths.iter().map(|(p, key)| (p.clone(), *key))),
                );
            }
        }
        let mut index = BTreeMap::new();
        for (rel, path, metadata) in files {
            if folder.unit(&rel).is_none() {
                continue;
            }
            let key = (metadata.len(), mtime_ms(&metadata));
            if seen.get(&rel) != Some(&key) && (now_ms() as i64).saturating_sub(key.1) < SETTLE.as_millis() as i64 {
                // Keep the last whole inventory while a package is changing.
                return Ok(());
            }
            let entry = scan_entry(&self.me, &path, key, old.get(&rel), seen.get(&rel).copied())?;
            seen.insert(rel.clone(), key);
            index.insert(rel, entry);
        }
        self.observe_root(folder, root, &index, None, Some(&seen))
    }

    fn rescan_private(&self) -> Result<()> {
        self.change(|state| {
            for (id, item) in &mut state.items {
                if item.location != Location::Private || item.deleted {
                    continue;
                }
                let base = self.private.join("items").join(&id.0);
                let mut files = item.manifest.files.clone();
                let mut seen = item.seen.clone();
                let mut available = true;
                let mut settled = true;
                for file in &mut files {
                    let Ok(path) = managed_path(&base, file.folder, &file.path) else {
                        available = false;
                        break;
                    };
                    let key = file_key(&path)?;
                    let old_key = item.seen.get(&file.folder).and_then(|s| s.get(&file.path)).copied();
                    if old_key != Some(key) && (now_ms() as i64).saturating_sub(key.1) < SETTLE.as_millis() as i64 {
                        settled = false;
                        continue;
                    }
                    file.entry = scan_entry(&self.me, &path, key, Some(&file.entry), old_key)?;
                    seen.entry(file.folder).or_default().insert(file.path.clone(), key);
                }
                item.available = available && (item.available || settled);
                if available && settled {
                    item.update_files(files);
                    item.seen = seen;
                }
            }
            state.refresh(None);
            Ok(())
        })
    }
}

impl Item {
    fn update_files(&mut self, files: Vec<ManifestFile>) {
        // A legacy rescan can stamp bytes that this catalogue already saw
        // while the linked kind was off. Only a content change updates the item.
        if !same_files(&self.manifest.files, &files) {
            self.manifest.version += 1;
            self.manifest.files = files;
        }
    }
}

fn same_content(a: &Manifest, b: &Manifest) -> bool {
    a.dependencies == b.dependencies && same_files(&a.files, &b.files)
}

fn same_files(a: &[ManifestFile], b: &[ManifestFile]) -> bool {
    a.len() == b.len()
        && a.iter().zip(b).all(|(a, b)| {
            a.folder == b.folder && a.path == b.path && a.entry.hash == b.entry.hash && a.entry.size == b.entry.size
        })
}

fn linked_digest(manifest: &Manifest, paths: &BTreeSet<String>) -> String {
    let mut hash = blake3::Hasher::new();
    for file in manifest.files.iter().filter(|f| paths.contains(&f.path)) {
        let bytes = serde_json::to_vec(file).expect("manifest files serialize");
        hash.update(&(bytes.len() as u64).to_le_bytes());
        hash.update(&bytes);
    }
    hash.finalize().to_hex().to_string()
}

fn enumerate_files(base: &Path, dir: &Path, files: &mut Vec<PathBuf>) -> Result<()> {
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let path = entry.path();
        let kind = entry.file_type()?;
        if kind.is_dir() {
            enumerate_files(base, &path, files)?;
        } else {
            ensure!(kind.is_file(), "staging contains something other than a regular file");
            files.push(path.strip_prefix(base)?.to_owned());
        }
    }
    Ok(())
}

fn file_key(path: &Path) -> Result<(u64, i64)> {
    let meta = fs::symlink_metadata(path)?;
    ensure!(meta.is_file(), "manifest path is not a regular file");
    Ok((meta.len(), mtime_ms(&meta)))
}

fn scan_entry(
    me: &str,
    path: &Path,
    key: (u64, i64),
    old: Option<&Entry>,
    old_key: Option<(u64, i64)>,
) -> Result<Entry> {
    if let Some(old) = old.filter(|_| old_key == Some(key)) {
        return Ok(old.clone());
    }
    let hash = hash_file(path)?;
    ensure!(file_key(path)? == key, "file changed during inventory");
    Ok(match old {
        Some(old) if old.hash == hash && old.size == key.0 => old.clone(),
        Some(old) => old.next(me, now_ms(), hash, key.0, false),
        None => Entry {
            hash,
            size: key.0,
            deleted: false,
            ver: Ver {
                at: now_ms(),
                by: me.to_owned(),
            },
            hist: vec![],
            ctr: 0,
        },
    })
}

fn managed_path(base: &Path, folder: Folder, relative: &str) -> Result<PathBuf> {
    let hidden = if folder == Folder::Indexes {
        vec![
            "*/*/snap/*/.managed.json".to_string(),
            "*/*/snap/*/.tantivy-meta.lock".to_string(),
        ]
    } else {
        Vec::new()
    };
    let root = base.join(folder.name());
    let path = safe_join_with(&root, relative, &hidden).context("invalid manifest path")?;
    // Reject intermediate symlinks too. A manifest cannot point back at
    // the legacy exporter or at a different item's files.
    for parent in path.ancestors().skip(1).take_while(|p| *p != base.parent().unwrap()) {
        ensure!(
            fs::symlink_metadata(parent)?.is_dir(),
            "manifest has a non-directory parent"
        );
    }
    file_key(&path)?;
    Ok(path)
}

fn check_item_unit(kind: Kind, files: &[ManifestFile]) -> Result<()> {
    let mut unit = None;
    for file in files {
        ensure!(file.folder.permits(kind), "file does not belong to this kind");
        let component =
            file.folder == Folder::Indexes || (file.folder == Folder::Notebooks && file.path.starts_with("photos/"));
        if component {
            continue;
        }
        let name = file.folder.unit(&file.path).context("file has no item unit")?;
        let key = (file.folder, name);
        ensure!(unit.is_none_or(|item| item == key), "manifest has more than one item");
        unit = Some(key);
    }
    let (folder, unit) = unit.context("manifest has no parent item")?;
    ensure!(
        folder != Folder::Library || files.iter().any(|file| file.folder == folder && file.path == unit),
        "manifest has no ZIM"
    );
    Ok(())
}
