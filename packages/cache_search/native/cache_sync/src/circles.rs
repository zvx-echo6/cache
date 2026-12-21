//! Local item catalogue and circle histories. Linked files are indexed by the legacy
//! scanner and referenced in place. Group imports use the app's inventory when available.
//! This module has no transport or blob-serving entry point.

use crate::{
    delta::Mirror,
    group_sync::{Operation as GroupOperation, Refused, Resource},
    hash_file,
    index::{Entry, Index, Ver},
    mtime_ms, now_ms, safe_join_with, token, walk, Seen, ViewInputs, SETTLE,
};
use anyhow::{bail, ensure, Context, Result};
use cache_groups::GroupId;
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::{ErrorKind, Write},
    path::{Path, PathBuf},
    sync::{atomic::{AtomicBool, AtomicU64, Ordering}, Arc, Mutex, OnceLock, RwLock},
};

pub(crate) const PRIVATE_ITEMS: &str = ".circle-items";
pub(crate) const HELD_ITEMS: &str = ".group-recently-deleted";
pub(crate) const ROOT_STAGING: &str = ".circle-install";

pub(crate) mod bridge;
pub(crate) mod choices;
mod recovery;
mod root_install;
pub(crate) mod notebooks;
pub(crate) mod packages;
mod serving;
mod transfer;
pub(crate) use recovery::{early_expiry_log, AppliedDeletion, DeleteActor};
pub(crate) use serving::ServingStamp;
pub(crate) use transfer::{CurrentMembers, GroupTransfer, MemberStamp, PeerView, RootRetirement};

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

    pub(crate) fn permits(self, kind: Kind) -> bool {
        self.kind() == Some(kind)
            || (self == Self::Indexes && matches!(kind, Kind::Library | Kind::Maps | Kind::Videos))
    }

    pub(crate) fn kind(self) -> Option<Kind> {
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

    pub(crate) fn unit(self, path: &str) -> Option<&str> {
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

impl ItemId {
    pub(crate) fn as_str(&self) -> &str {
        &self.0
    }
}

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
    pub dependencies: BTreeSet<Dependency>,
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(untagged)]
pub enum Dependency {
    /// The original catalogue reference format, still readable from disk.
    Item(ItemId),
    /// A component of this same publication and install.
    File { folder: Folder, path: String },
}

impl Manifest {
    /// Files that travel as part of this package rather than as separate items.
    pub fn package_dependencies(&self) -> impl Iterator<Item = &ManifestFile> {
        self.files.iter().filter(|file| self.is_dependency(file))
    }

    fn item_dependencies(&self) -> impl Iterator<Item = &ItemId> {
        self.dependencies.iter().filter_map(|dependency| match dependency {
            Dependency::Item(id) => Some(id),
            Dependency::File { .. } => None,
        })
    }

    fn project_dependencies(&mut self) {
        self.project_dependencies_at(None);
    }

    fn project_dependencies_at(&mut self, paths: Option<&ComponentPaths>) {
        self.dependencies.retain(|dependency| matches!(dependency, Dependency::Item(_)));
        self.dependencies.extend(self.files.iter().filter(|file| {
            packages::dependency(file.folder, component_source_path(paths, file.folder, &file.path))
        })
            .map(|file| Dependency::File { folder: file.folder, path: file.path.clone() }));
    }

    fn is_dependency(&self, file: &ManifestFile) -> bool {
        // The catalogue can still hold a pre-typed ZIM manifest.
        packages::dependency(file.folder, &file.path) || self.declares_dependency(file)
    }

    fn declares_dependency(&self, file: &ManifestFile) -> bool {
        self.dependencies.iter().any(|dependency| matches!(
            dependency, Dependency::File { folder, path } if *folder == file.folder && *path == file.path
        ))
    }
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

fn linked_may_publish(origin: &Origin) -> bool {
    !matches!(origin, Origin::Group(_))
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
    /// The package offered to groups from a root that also has a linked view.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    projection: Option<Manifest>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    index_rejected: bool,
    location: Location,
    available: bool,
    deleted: bool,
    /// Legacy scans cannot establish that a notebook is non-private.
    automatic: bool,
    /// A restored file stays local in each circle until that circle is released.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    restored_locally: bool,
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    released_restore_circles: BTreeSet<Circle>,
    /// The local restore becomes a new linked version with the peer's
    /// tombstone in its history. That history does not change its origin.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    restored_linked_files: BTreeMap<String, String>,
    /// A subset of the manifest in today's linked view.
    linked: BTreeSet<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    incoming: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    directory: Option<ItemId>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    group_version: Option<u64>,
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

impl SettingsMode {
    pub(crate) fn sends(self) -> bool {
        matches!(self, Self::Match | Self::SendMine)
    }

    pub(crate) fn takes(self) -> bool {
        matches!(self, Self::Match | Self::TakeTheirs)
    }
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
    #[serde(default, skip_serializing_if = "no_generation")]
    selection_generation: [u8; 16],
    counter: u64,
    revisions: BTreeMap<ItemId, Revision>,
    mirrors: BTreeMap<String, BTreeMap<Folder, Mirror>>,
    #[serde(default, skip_serializing_if = "serving::History::is_empty")]
    serving: serving::History,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    incoming: BTreeMap<String, PeerView>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    deletes: BTreeMap<String, crate::group_serving::ChangeStamp>,
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    waiting_space: BTreeSet<ItemId>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    retired: bool,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    notebook_choices: BTreeMap<String, bool>,
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    notebook_public_choices: BTreeSet<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    notebook_aliases: BTreeMap<String, BTreeSet<String>>,
}

impl CircleState {
    fn new(circle: Circle) -> Self {
        Self {
            circle,
            selection: Selection::default(),
            selection_generation: [0; 16],
            counter: 0,
            revisions: BTreeMap::new(),
            mirrors: BTreeMap::new(),
            serving: serving::History::default(),
            incoming: BTreeMap::new(),
            deletes: BTreeMap::new(),
            waiting_space: BTreeSet::new(),
            retired: false,
            notebook_choices: BTreeMap::new(),
            notebook_public_choices: BTreeSet::new(),
            notebook_aliases: BTreeMap::new(),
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
                    && !item.restore_held_in(self.circle)
                    && explicit.unwrap_or_else(|| item.selected_by_default(self.circle))
            }
        }
    }

    fn refresh(&mut self, items: &BTreeMap<ItemId, Item>, policy_changed: bool) {
        let next = self.counter + 1;
        let mut changed = policy_changed;
        for (id, item) in items.iter().filter(|(_, item)| item.kind == self.circle.kind) {
            if item.incoming && matches!(&item.origin, Origin::Group(source) if source.circle == self.circle) {
                continue;
            }
            let old = self.revisions.get(id);
            let version = if self.circle.is_group() { item.group_manifest().version } else { item.manifest.version };
            let linked = if self.circle.audience == Audience::Linked {
                item.linked.clone()
            } else {
                BTreeSet::new()
            };
            let available = if self.circle.is_group() { item.group_available() } else { item.available };
            let (operation, source) = if self.selected(id, item) && available {
                let source = match &item.origin {
                    Origin::Group(source) if source.circle == self.circle => {
                        PublicationSource::GroupReplica(source.clone())
                    }
                    _ => PublicationSource::Local,
                };
                (Operation::Publish, source)
            } else if let Some(old) = old.filter(|old| old.operation == Operation::Publish
                || item.deleted && old.operation == Operation::Withdraw && self.serving.has_delete(id))
            {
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
                        None => r.version == version && r.linked_digest.is_none(),
                    }
            }) {
                continue;
            }
            self.revisions.insert(
                id.clone(),
                Revision {
                    counter: next,
                    operation,
                    version,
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
        self.refresh_serving(items);
    }
}

fn no_generation(generation: &[u8; 16]) -> bool {
    *generation == [0; 16]
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct Root {
    path: PathBuf,
    /// Standalone inventory may be registered even when the linked kind is off.
    standalone: bool,
    /// This process did not authorize the saved path for standalone scans.
    #[serde(skip)]
    inventory_disabled: bool,
}

struct RootScan<'a> {
    files: &'a BTreeMap<String, Entry>,
    linked_view: Option<&'a ViewInputs>,
    seen: Option<&'a Seen>,
    held: &'a BTreeSet<String>,
    retained: Option<&'a Index>,
}

#[derive(Debug, Default, Clone, PartialEq, Serialize, Deserialize)]
struct State {
    #[serde(skip)]
    generation: u64,
    items: BTreeMap<ItemId, Item>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    package_indexes: Option<packages::Indexes>,
    roots: BTreeMap<Folder, Root>,
    circles: Vec<CircleState>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    retiring_roots: BTreeMap<ItemId, RootRetirement>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    item_deletes: BTreeMap<ItemId, crate::group_serving::ChangeStamp>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    held: BTreeMap<String, recovery::HeldItem>,
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    abandoned_restore_dirs: BTreeSet<ItemId>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty", rename = "held_keys")]
    legacy_held_keys: BTreeMap<String, recovery::HeldKey>,
    #[serde(default)]
    early_expired_total: u64,
    #[serde(default)]
    early_expired_seen: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    early_expired_latest_at: Option<String>,
    #[serde(default, skip_serializing_if = "bridge::History::is_empty")]
    bridge: bridge::History,
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    bridge_linked: BTreeSet<Folder>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    installing: BTreeMap<ItemId, root_install::Install>,
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    rooted_group_items: BTreeSet<ItemId>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    released_group_items: BTreeMap<ItemId, root_install::ReleasedRoot>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    migration_retries: BTreeMap<ItemId, root_install::MigrationRetry>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    group_borrowed_files: BTreeMap<ItemId, BTreeSet<(Folder, String)>>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    root_component_paths: BTreeMap<ItemId, ComponentPaths>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    root_issues: BTreeMap<ItemId, root_install::RootIssue>,
}

type ComponentPaths = BTreeMap<Folder, BTreeMap<String, String>>;

fn component_source_path<'a>(paths: Option<&'a ComponentPaths>, folder: Folder, path: &'a str) -> &'a str {
    paths.and_then(|folders| folders.get(&folder)).and_then(|paths| paths.get(path)).map_or(path, String::as_str)
}

impl State {
    fn root_scan_items(&self, folder: Folder) -> impl DoubleEndedIterator<Item = (&str, &ItemId, &Item)> {
        self.items.iter().filter_map(move |(id, item)| match &item.location {
            Location::Root { folder: f, unit } if *f == folder && !item.deleted && !self.rooted_group_items.contains(id) => {
                Some((unit.as_str(), id, item))
            }
            _ => None,
        })
    }

    fn component_source_path<'a>(&'a self, id: &ItemId, folder: Folder, path: &'a str) -> &'a str {
        component_source_path(self.root_component_paths.get(id), folder, path)
    }

    fn root_blocks_linked(&self, id: &ItemId, item: &Item) -> bool {
        // A linked copy can carry a group publication ID after E4 adoption.
        // Only a group installation in the app inventory carries this mark.
        self.rooted_group_items.contains(id) && !linked_may_publish(&item.origin)
    }

    fn linked_group_units(&self) -> BTreeMap<Folder, Arc<BTreeSet<String>>> {
        let mut units = BTreeMap::<Folder, BTreeSet<String>>::new();
        for (id, item) in &self.items {
            if item.deleted || !self.root_blocks_linked(id, item) {
                continue;
            }
            for file in &item.manifest.files {
                if self.group_borrowed_files.get(id).is_some_and(|paths| paths.contains(&(file.folder, file.path.clone()))) {
                    continue;
                }
                units.entry(file.folder).or_default().insert(file.path.clone());
            }
        }
        for install in self.installing.values().filter(|install| !linked_may_publish(&install.item.origin)) {
            for file in &install.item.manifest.files {
                if install.borrows(file) { continue; }
                units.entry(file.folder).or_default().insert(file.path.clone());
            }
        }
        for held in self.held.values().filter(|held| held.restoring_group_root()) {
            for (folder, path) in held.restoring_paths() {
                units.entry(folder).or_default().insert(path);
            }
        }
        units.into_iter().map(|(folder, units)| (folder, Arc::new(units))).collect()
    }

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

    fn detach_root_items(&mut self, folder: Folder, unavailable: bool) {
        for item in self.items.values_mut() {
            if matches!(item.location, Location::Root { folder: f, .. } if f == folder) {
                item.linked.clear();
                if unavailable {
                    item.available = false;
                }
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
    root: Option<PathBuf>,
    extra: BTreeSet<PathBuf>,
}

pub(crate) struct SealedGroupInstall {
    stage: StagedItem,
    seen: BTreeMap<Folder, Seen>,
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
            for path in &self.extra {
                let _ = fs::remove_dir_all(path);
            }
        }
    }
}

fn read_catalogue(path: &Path) -> Result<Option<(State, Vec<u8>)>> {
    match fs::symlink_metadata(path) {
        Ok(meta) => ensure!(meta.is_file(), "catalogue is not a regular file"),
        Err(error) if error.kind() == ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
    }
    let bytes = fs::read(path)?;
    Ok(Some((serde_json::from_slice(&bytes)?, bytes)))
}

fn load_catalogue(private: &Path, path: &Path, bridge_enabled: bool) -> Result<(State, Option<String>)> {
    match fs::symlink_metadata(private) {
        Ok(meta) => ensure!(meta.is_dir(), "the private item root is not a real directory"),
        Err(error) if error.kind() == ErrorKind::NotFound => return Ok((State::default(), None)),
        Err(error) => return Err(error.into()),
    }
    let damaged = match read_catalogue(path) {
        Ok(Some((state, _))) => return Ok((state, None)),
        Ok(None) => false,
        Err(_) => {
            keep_damaged(path)?;
            true
        }
    };
    match read_catalogue(&path.with_extension("json.bak")) {
        Ok(Some((mut state, _))) => {
            // Restore the primary atomically, including after a stop that
            // happened just after moving a damaged copy aside.
            for circle in state.circles.iter_mut().filter(|s| s.circle.is_group()) {
                circle.selection_generation = rand::random();
            }
            if state.bridge.recover()? {
                replace_catalogue(&path.with_extension("json.bak"), &serde_json::to_vec(&state)?)?;
            }
            replace_catalogue(path, &serde_json::to_vec(&state)?)?;
            Ok((
                state,
                Some("The circle catalogue was restored from the last good copy".into()),
            ))
        }
        backup => {
            if !bridge_enabled {
                let note = (damaged || backup.is_err()).then(|| {
                    "The circle catalogue could not be read and had no good copy. The catalogue starts empty".into()
                });
                return Ok((State::default(), note));
            }
            ensure!(!damaged && backup.is_ok(), "the circle catalogue had no good copy");
            // The first save creates the directory before writing either copy.
            // A stop in that interval can leave only an uncommitted temp file.
            for entry in fs::read_dir(private)? {
                let entry = entry?;
                let name = entry.file_name();
                let name = name.to_string_lossy();
                let token = name.strip_prefix("catalogue.tmp.").or_else(|| name.strip_prefix("catalogue.json.tmp."));
                ensure!(entry.file_type()?.is_file() && token.is_some_and(|token| {
                    data_encoding::BASE32_NOPAD.decode(token.as_bytes()).is_ok_and(|bytes| bytes.len() == 16)
                }), "the circle catalogue had no good copy");
            }
            Ok((State::default(), None))
        }
    }
}

fn keep_damaged(path: &Path) -> Result<()> {
    let aside = path.with_extension(format!("json.damaged.{}", token()));
    fs::rename(path, &aside).with_context(|| format!("could not preserve {}", path.display()))?;
    sync_directory(path.parent().unwrap())?;
    Ok(())
}

fn create_catalogue_dir(dir: &Path) -> Result<()> {
    match fs::create_dir(dir) {
        Ok(()) => sync_directory(dir.parent().unwrap())?,
        Err(error) if error.kind() == ErrorKind::AlreadyExists => {
            ensure!(
                fs::symlink_metadata(dir)?.is_dir(),
                "the private item root is not a real directory"
            );
        }
        Err(error) => return Err(error.into()),
    }
    Ok(())
}

fn save_catalogue(path: &Path, state: &State) -> Result<()> {
    create_catalogue_dir(path.parent().unwrap())?;
    let bytes = serde_json::to_vec(state)?;
    let backup = path.with_extension("json.bak");
    let previous = read_catalogue(path)?;
    let saved_backup = read_catalogue(&backup);
    if saved_backup.is_err() {
        keep_damaged(&backup)?;
    }
    if let Some((mut old, previous)) = previous {
        // The backup contains the previous inventory. Fence its history at the
        // cursor about to be committed so recovery cannot reuse an issued cursor.
        if old.bridge.fence_for(&state.bridge) {
            replace_catalogue(&backup, &serde_json::to_vec(&old)?)?;
        } else {
            replace_catalogue(&backup, &previous)?;
        }
    } else if !matches!(saved_backup, Ok(Some(_))) {
        // The first successful write has a backup too.
        replace_catalogue(&backup, &bytes)?;
    }
    replace_catalogue(path, &bytes)
}

fn replace_catalogue(path: &Path, bytes: &[u8]) -> Result<()> {
    let dir = path.parent().unwrap();
    let temporary = path.with_extension(format!("tmp.{}", token()));
    let mut file = fs::File::create_new(&temporary)?;
    let write = file.write_all(bytes).and_then(|_| file.sync_all());
    drop(file);
    let result = write.and_then(|_| {
        sync_directory(dir)?;
        fs::rename(&temporary, path)?;
        sync_directory(dir)
    });
    if result.is_err() {
        let _ = fs::remove_file(&temporary);
    }
    result.with_context(|| format!("could not commit {}", path.display()))
}

fn sync_directory(dir: &Path) -> std::io::Result<()> {
    #[cfg(unix)]
    {
        fs::File::open(dir)?.sync_all()
    }
    #[cfg(not(unix))]
    {
        let _ = dir;
        Ok(())
    }
}

pub struct Catalogue {
    state_path: PathBuf,
    private: PathBuf,
    me: String,
    available: bool,
    bridge_enabled: bool,
    bridge_primary: Mutex<Option<bridge::FileStamp>>,
    state: Mutex<State>,
    held_keys: Mutex<Option<recovery::KeyHolds>>,
    linked_group_units: RwLock<BTreeMap<Folder, Arc<BTreeSet<String>>>>,
    root_install_allowlist: RwLock<BTreeMap<Folder, PathBuf>>,
    root_retries: Mutex<BTreeMap<ItemId, root_install::RootRetry>>,
    root_notes: Mutex<Vec<String>>,
    pub(crate) group_wake: tokio::sync::Notify,
    group_hints: Mutex<GroupHints>,
    pub(crate) notebook_revision: AtomicU64,
    notebook_projected: Mutex<BTreeSet<Circle>>,
    snapshot_cache: Mutex<packages::SnapshotCache>,
    package_index_inputs: Mutex<Option<packages::IndexInputs>>,
    share_preview_key: [u8; 32],
    group_notebook_db: OnceLock<PathBuf>,
}

type GroupHints = BTreeMap<(Circle, cache_store::keys::PublicKey), (u64, crate::group_serving::ViewRevision)>;

impl Catalogue {
    pub(crate) fn open(dir: &Path, me: String, bridge_enabled: bool) -> (Self, Option<String>) {
        let dir = fs::canonicalize(dir).unwrap_or_else(|_| dir.to_path_buf());
        let private = dir.join(PRIVATE_ITEMS);
        let state_path = private.join("catalogue.json");
        let loaded = load_catalogue(&private, &state_path, bridge_enabled).and_then(|(mut state, note)| {
            if bridge_enabled && !state.bridge.has_epoch() {
                // A pre-bridge catalogue gives callers a durable baseline.
                // Its earlier inventory cannot satisfy a future replay.
                state.bridge.start_epoch();
                save_catalogue(&state_path, &state)?;
            }
            Ok((state, note))
        });
        let (mut state, available, note) = match loaded {
            Ok((state, note)) => (state, true, note),
            Err(error) => (
                State::default(),
                false,
                Some(format!("Circle catalogue unavailable: {error:#}")),
            ),
        };
        let mut note = note;
        let held_keys = if available {
            match recovery::load_key_holds(&private, &state.legacy_held_keys) {
                Ok(keys) => {
                    state.legacy_held_keys.clear();
                    Some(keys)
                }
                Err(error) => {
                    note = Some(format!("API key recovery unavailable: {error:#}"));
                    None
                }
            }
        } else {
            None
        };
        // Older catalogues have no wire history. Seed from their current admitted
        // records. The baseline can be reconstructed until the next catalogue save.
        state.rooted_group_items.retain(|id| state.items.get(id).is_some_and(|item| matches!(item.origin, Origin::Group(_))));
        state.root_issues.retain(|id, _| !state.items.contains_key(id) || state.rooted_group_items.contains(id));
        for circle in &mut state.circles {
            circle.refresh_serving(&state.items);
        }
        let bridge_primary = bridge::FileStamp::read(&state_path).ok().flatten().filter(|_| available);
        let catalogue = Self {
                state_path,
                private,
                me,
                available,
                bridge_enabled,
                bridge_primary: Mutex::new(bridge_primary),
                linked_group_units: RwLock::new(state.linked_group_units()),
                root_install_allowlist: RwLock::default(),
                root_retries: Mutex::default(),
                root_notes: Mutex::default(),
                state: Mutex::new(state),
                held_keys: Mutex::new(held_keys),
                group_wake: tokio::sync::Notify::new(),
                group_hints: Mutex::default(),
                notebook_revision: AtomicU64::new(0),
                notebook_projected: Mutex::default(),
                snapshot_cache: Mutex::default(),
                package_index_inputs: Mutex::default(),
                share_preview_key: rand::random(),
                group_notebook_db: OnceLock::new(),
        };
        let note = if available {
            catalogue.finish_interrupted_holds().err().map(|error| format!("Local recovery could not be completed: {error:#}")).or(note)
        } else {
            note
        };
        catalogue.recover_group_installs();
        (catalogue, note)
    }

    /// Stage and publish the state together. Readers see either complete version.
    fn change<T>(&self, apply: impl FnOnce(&mut State) -> Result<T>) -> Result<T> {
        ensure!(self.available, "circle catalogue unavailable");
        let mut current = self.state.lock().unwrap();
        let mut next = current.clone();
        let result = apply(&mut next)?;
        if next != *current {
            next.generation = current.generation.wrapping_add(1);
            if self.bridge_enabled || !current.bridge.is_empty() {
                next.prune_group_waiting();
                self.record_bridge_changes(&current, &mut next)?;
            }
            let serving_changed = next.circles.iter().any(|scope| {
                scope.circle.is_group() && current.get(scope.circle).is_none_or(|old| {
                    old.serving.stamp() != scope.serving.stamp() || old.selection != scope.selection
                })
            });
            save_catalogue(&self.state_path, &next)?;
            if self.bridge_enabled {
                *self.bridge_primary.lock().unwrap() = bridge::FileStamp::read(&self.state_path).ok().flatten();
            }
            let mut linked_units = self.linked_group_units.write().unwrap();
            *linked_units = next.linked_group_units();
            *current = next;
            if serving_changed {
                self.group_wake.notify_one();
            }
        }
        Ok(result)
    }

    pub(crate) fn linked_group_units(&self, folder: Folder) -> Option<Arc<BTreeSet<String>>> {
        self.linked_group_units.read().unwrap().get(&folder).cloned()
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

    pub(crate) fn active_selection(&self, circle: Circle) -> Option<([u8; 16], Selection)> {
        let state = self.state.lock().unwrap();
        let scope = state.get(circle)?;
        (scope.selection.enabled && !scope.retired)
            .then(|| (scope.selection_generation, scope.selection.clone()))
    }

    pub fn set_selection(&self, circle: Circle, selection: Selection) -> Result<()> {
        let changed = self.change(|state| state.set_selection(circle, selection, None, false))?;
        self.selection_committed(circle, changed);
        Ok(())
    }

    /// Evaluate policy and its generation together before any item data is used.
    pub(crate) fn check_group_policy(
        &self,
        circle: Circle,
        operation: GroupOperation<'_>,
        bound: Option<[u8; 16]>,
    ) -> std::result::Result<[u8; 16], Refused> {
        let Audience::Group(group) = circle.audience else {
            return Err(Refused);
        };
        let state = self.state.lock().unwrap();
        // The ticks are a sender's consent. A taker can receive a key it does
        // not have yet, just as on a link. Its Settings selection fences import.
        if let (Kind::ApiKeys, GroupOperation::Receive(Resource::KeyDelivery)) = (circle.kind, operation) {
            let settings = state.get(Circle::group(group, Kind::Settings)).ok_or(Refused)?;
            let generation = settings.selection_generation;
            return (settings.selection.enabled && !settings.retired && settings.selection.settings_mode.takes()
                && bound.is_none_or(|previous| previous == generation)).then_some(generation).ok_or(Refused);
        }
        let scope = state.get(circle).ok_or(Refused)?;
        let selection = &scope.selection;
        if scope.retired || bound.is_some_and(|generation| generation != scope.selection_generation) {
            return Err(Refused);
        }
        if circle.kind == Kind::Notebooks && matches!(operation, GroupOperation::Send(_))
            && !self.notebook_projected.lock().unwrap().contains(&circle) {
            return Err(Refused);
        }
        if !selection.enabled {
            return (matches!(operation, GroupOperation::Send(Resource::History)) && scope.has_markers())
                .then_some(scope.selection_generation).ok_or(Refused);
        }
        let mode = match circle.kind {
            Kind::Settings => selection.settings_mode,
            Kind::ApiKeys => state
                .get(Circle::group(group, Kind::Settings))
                .filter(|settings| settings.selection.enabled)
                .map_or(SettingsMode::Off, |settings| settings.selection.settings_mode),
            _ => SettingsMode::Match,
        };
        let (resource, send) = match operation {
            GroupOperation::Discover if mode != SettingsMode::Off => return Ok(scope.selection_generation),
            GroupOperation::Send(resource) if mode.sends() => {
                (resource, true)
            }
            GroupOperation::Receive(resource) if mode.takes() => {
                (resource, false)
            }
            _ => return Err(Refused),
        };
        let item_kind = !matches!(circle.kind, Kind::Settings | Kind::ApiKeys);
        let permitted = match resource {
            Resource::View | Resource::History => true,
            Resource::Setting(name) => circle.kind == Kind::Settings && selection.settings.contains(name),
            Resource::Key(name) => circle.kind == Kind::ApiKeys && selection.key_names.contains(name),
            Resource::KeyDelivery => false,
            Resource::NewItem => item_kind && !send,
            Resource::Item(id) | Resource::Tombstone(id) => {
                item_kind
                    && state.items.get(id).is_some_and(|item| {
                        item.kind == circle.kind
                            && scope.selected(id, item)
                            && (!send
                                || match resource {
                                    Resource::Tombstone(_) => scope
                                        .revisions
                                        .get(id)
                                        .is_some_and(|r| r.operation == Operation::Delete),
                                    _ => item.available,
                                })
                    })
            }
        };
        permitted.then_some(scope.selection_generation).ok_or(Refused)
    }

    /// Admit a notebook to the automatic default when the inventory can establish
    /// its privacy. This choice is independent of the linked off patterns.
    pub fn set_automatic(&self, id: &ItemId, on: bool) -> Result<()> {
        self.change(|state| {
            let item = state.items.get_mut(id).context("unknown item")?;
            if item.automatic == on {
                return Ok(());
            }
            let before = item.clone();
            item.automatic = on;
            for scope in state
                .circles
                .iter_mut()
                .filter(|s| s.circle.is_group() && s.circle.kind == item.kind)
            {
                if scope.selected(id, &before) != scope.selected(id, item) {
                    scope.selection_generation = rand::random();
                }
            }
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
                let item = &state.items[id];
                let mut manifest = if circle.is_group() { item.group_manifest() } else { &item.manifest }.clone();
                if !rev.linked.is_empty() {
                    manifest.files.retain(|file| rev.linked.contains(&file.path));
                }
                if !circle.is_group() {
                    manifest.dependencies.retain(|dependency| matches!(dependency, Dependency::Item(_)));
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
        let held = self.held_root();
        ensure!(
            !path.components().any(|part| matches!(part.as_os_str().to_str(), Some(PRIVATE_ITEMS | HELD_ITEMS))),
            "private sync storage cannot be a share root"
        );
        // A damaged alias is unavailable as a catalogue. Its unrelated target
        // does not become private storage just because it was pointed to.
        let private = fs::symlink_metadata(&self.private).ok().filter(|meta| meta.is_dir())
            .and_then(|_| fs::canonicalize(&self.private).ok());
        let device = self.private.parent().and_then(|path| fs::canonicalize(path).ok());
        let held = device.as_ref().map_or(held, |device| device.join(HELD_ITEMS));
        let mut ancestor = path;
        loop {
            match fs::canonicalize(ancestor) {
                Ok(absolute) => {
                    let target = absolute.join(path.strip_prefix(ancestor)?);
                    ensure!(
                        private.as_ref().is_none_or(|private| !target.starts_with(private))
                            && !target.starts_with(&held) && !held.starts_with(&target) && !self.held_overlaps(&target),
                        "private sync storage cannot be in a share root"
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
        self.begin_staging("")
    }

    fn begin_staging(&self, prefix: &str) -> Result<StagedItem> {
        ensure!(self.available, "circle catalogue unavailable");
        create_catalogue_dir(&self.private)?;
        let items = self.private.join("items");
        fs::create_dir_all(&items)?;
        ensure!(
            fs::symlink_metadata(&items)?.is_dir(),
            "item directory must be a real directory"
        );
        loop {
            let id = ItemId(format!("{prefix}{}", token()));
            let path = items.join(&id.0);
            match fs::create_dir(&path) {
                Ok(()) => {
                    return Ok(StagedItem {
                        id,
                        path,
                        admitted: false,
                        root: None,
                        extra: BTreeSet::new(),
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
        manifest.project_dependencies();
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
                manifest.item_dependencies().all(|id| state.items.contains_key(id)),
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
            let index_rejected = packages::manifest_rejected(&manifest, &packages::package_rejections(state));
            let item = Item {
                kind,
                origin,
                manifest,
                projection: None,
                index_rejected,
                location: Location::Private,
                available: true,
                deleted: false,
                automatic: false,
                restored_locally: false,
                released_restore_circles: BTreeSet::new(),
                restored_linked_files: BTreeMap::new(),
                linked: BTreeSet::new(),
                incoming: false,
                directory: None,
                group_version: None,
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
        let now = crate::now_ms();
        // The legacy group record still carries an authored wire deadline.
        let expires_at = recovery::fixed_deadline(now, None);
        let garbage = self.change(|state| {
            let item = state.items.get(id).context("unknown item")?;
            if item.deleted { return Ok(None); }
            let garbage = item.directory.as_ref().map(|_| self.item_directory(id, item));
            let records = state.group_delete_records(id, &self.me, now, expires_at, None, |_| token());
            state.record_group_deletes(id, records);
            state.mark_item_deleted(id);
            Ok(garbage)
        })?;
        if let Some(path) = garbage {
            self.remove_transfer_directory(&path);
        }
        Ok(())
    }

    pub fn file_path(&self, id: &ItemId, folder: Folder, relative: &str) -> Option<PathBuf> {
        let state = self.state.lock().unwrap();
        let item = state.items.get(id)?;
        if !item.available { return None; }
        let file = item.group_files().iter().chain(&item.manifest.files)
            .find(|file| file.folder == folder && file.path == relative)?;
        if self.rejected_package_index(&state, file) || packages::rejected_index_path(
            state.package_indexes.as_ref(), file.folder, state.component_source_path(id, file.folder, &file.path),
        ) { return None; }
        match item.location {
            Location::Root { .. } if item.projection.is_some() && item.group_files().contains(file) => {
                self.projection_path(&state, item, file)
            }
            Location::Root { .. } => self.catalogued_file_path(&state, id, item, folder, relative),
            Location::Private => managed_path(&self.item_directory(id, item), folder, relative).ok(),
        }
    }

    fn catalogued_file_path(&self, state: &State, id: &ItemId, item: &Item, folder: Folder, relative: &str) -> Option<PathBuf> {
        match item.location {
            Location::Root { .. } => root_install::inventory_file(&state.roots.get(&folder)?.path, folder, relative).ok(),
            Location::Private => managed_location(&self.item_directory(id, item), folder, relative),
        }
    }

    pub(crate) fn detach_linked(&self, folder: Folder) -> Result<()> {
        if !self.available {
            return Ok(());
        }
        self.change(|state| {
            state.detach_root_items(folder, state.roots.get(&folder).is_some_and(|root| root.inventory_disabled));
            state.retiring_roots.retain(|_, retirement| retirement.folder != folder);
            state.refresh(None);
            Ok(())
        })
    }

    pub(crate) fn restore_roots(&self, linked: &BTreeMap<Folder, PathBuf>, allowed: &BTreeMap<Folder, PathBuf>) -> Result<()> {
        if !self.available {
            return Ok(());
        }
        if self.bridge_enabled {
            // Set the runtime scan guard even if writing the reconciliation fails.
            for (folder, root) in &mut self.state.lock().unwrap().roots {
                root.inventory_disabled = allowed.get(folder) != Some(&root.path);
            }
        }
        self.change(|state| {
            for item in state.items.values_mut().filter(|item| item.deleted) {
                item.linked.clear();
            }
            for (folder, root) in state.roots.clone() {
                let linked_path = linked.get(&folder);
                let detached = root.inventory_disabled && linked_path != Some(&root.path);
                if linked_path.is_none() || detached {
                    state.detach_root_items(folder, detached);
                }
            }
            state.refresh(None);
            Ok(())
        })
    }

    pub(crate) fn observe_linked(&self, folder: Folder, root: &Path, index: &Index, view: &ViewInputs) -> Result<()> {
        if !self.available {
            return Ok(());
        }
        self.observe_root(
            folder,
            root,
            RootScan {
                files: &index.files,
                linked_view: Some(view),
                seen: None,
                held: &BTreeSet::new(),
                retained: None,
            },
        )
    }

    fn observe_root(&self, folder: Folder, path: &Path, scan: RootScan<'_>) -> Result<()> {
        let Some(kind) = folder.kind() else { return Ok(()) };
        let path = fs::canonicalize(path)?;
        let pending = if folder == Folder::Libraries { crate::publishing_libraries(&path, scan.files)? } else { BTreeSet::new() };
        let garbage = self.change(|state| {
            let root = state.roots.entry(folder).or_insert_with(|| Root {
                path: path.clone(),
                standalone: false,
                inventory_disabled: false,
            });
            ensure!(
                !root.standalone || root.inventory_disabled || path == root.path,
                "registered inventory and linked share use different paths"
            );
            if root.inventory_disabled && scan.linked_view.is_none() {
                return Ok(Vec::new());
            }
            root.path = path.clone();
            state.get_or_insert(Circle::linked(kind));
            let protected: BTreeSet<_> = state.held.values().filter(|row| row.locks_root(folder, &path) && self.recovery_in_progress(row))
                .flat_map(|row| row.live_manifest_paths(folder).filter_map(|path| folder.unit(&path).map(str::to_owned)))
                .collect();
            let absent_linked: BTreeSet<_> = state.held.values()
                .filter(|row| row.is_linked_hold())
                .filter_map(|row| row.absent_linked_path(folder, &path)).collect();
            let known: BTreeMap<String, ItemId> = state.root_scan_items(folder)
                .map(|(unit, id, _)| (unit.to_owned(), id.clone())).collect();
            // Group installs track their exact files. More than one writer can
            // share a layer or regions directory with ordinary local content.
            let mut projected = BTreeSet::new();
            for id in &state.rooted_group_items {
                let Some(item) = state.items.get_mut(id).filter(|item| !item.deleted && matches!(item.location, Location::Root { .. })) else { continue };
                for file in item.manifest.files.iter().filter(|file| file.folder == folder) {
                    if !state.group_borrowed_files.get(id).is_some_and(|paths| paths.contains(&(folder, file.path.clone()))) {
                        projected.insert(file.path.clone());
                    }
                    if let Some(view) = scan.linked_view {
                        if scan.files.get(&file.path).is_some_and(|entry| !entry.deleted && view.admits(&file.path, entry)) {
                            item.linked.insert(file.path.clone());
                        } else {
                            item.linked.remove(&file.path);
                        }
                    }
                }
            }
            projected.extend(state.installing.values().flat_map(|install| install.item.manifest.files.iter()
                .filter(|file| file.folder == folder).map(|file| file.path.clone())));
            let deleted: BTreeSet<_> = state.items.values().filter_map(|item| match &item.location {
                Location::Root { folder: f, unit } if *f == folder && item.deleted => Some(unit.clone()),
                _ => None,
            }).collect();
            let mut candidates: BTreeMap<&str, Vec<ManifestFile>> = BTreeMap::new();
            for (rel, entry) in scan.files {
                if !entry.deleted && folder.valid(rel) && !projected.contains(rel) && !absent_linked.contains(rel.as_str()) {
                    if let Some(unit) = folder.unit(rel) {
                        if pending.contains(unit) { continue; }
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
            let delete_units: Vec<_> = if self.bridge_enabled && folder == Folder::Maps {
                packages::map_writer(&path).into_iter()
                    .flat_map(|writer| cache_layers::share::group_deleted_layers(&path, &writer))
                    .filter(|layer| !layer.contains('/'))
                    .map(|layer| format!("store-share/{layer}"))
                    .filter(|unit| safe_join_with(&path, unit, &[]).is_some())
                    .collect()
            } else {
                Vec::new()
            };
            for unit in &delete_units {
                candidates.entry(unit).or_default();
            }
            for (unit, id) in &known {
                if !candidates.contains_key(unit.as_str()) && !scan.held.contains(unit) && !protected.contains(unit) {
                    let item = state.items.get_mut(id).unwrap();
                    item.available = false;
                    item.linked.clear();
                }
            }
            for (unit, files) in candidates {
                if scan.held.contains(unit) || protected.contains(unit) || state.retiring_roots.values().any(|old|
                    old.folder == folder && old.unit == unit && old.root == path)
                {
                    continue;
                }
                // The linked index or an in-flight inventory scan can still name a package just moved to recovery.
                if deleted.contains(unit) && (
                    (self.bridge_enabled && !packages::can_recreate_map_package(folder, &path, &files, &self.me))
                    || files.iter().any(|file| {
                        safe_join_with(&path, &file.path, &[]).is_none_or(|full| {
                            !fs::symlink_metadata(full).is_ok_and(|meta| meta.is_file() && meta.len() == file.entry.size)
                        })
                    })
                ) {
                    continue;
                }
                let linked = files
                    .iter()
                    .filter(|file| {
                        scan.linked_view
                            .is_some_and(|view| view.admits(&file.path, &file.entry))
                    })
                    .map(|file| file.path.clone())
                    .collect();
                let id = known.get(unit).cloned().unwrap_or_else(|| ItemId(token()));
                let item = state.items.entry(id).or_insert_with(|| Item::new_root(kind, folder, unit));
                item.restored_linked_files.retain(|path, hash| files.iter().find(|file| &file.path == path)
                    .is_none_or(|file| &file.entry.hash == hash && file.entry.ver.by == self.me));
                if item.origin == Origin::Local
                    && files.iter().any(|file| {
                        if item.restored_linked_files.contains_key(&file.path) { return false; }
                        let foreign =
                            |entry: &Entry| entry.ver.by != self.me || entry.hist.iter().any(|v| v.by != self.me);
                        foreign(&file.entry)
                            || scan
                                .retained
                                .and_then(|index| index.files.get(&file.path))
                                .is_some_and(|entry| {
                                    !entry.deleted
                                        && entry.hash == file.entry.hash
                                        && entry.size == file.entry.size
                                        && foreign(entry)
                                })
                    })
                {
                    item.origin = Origin::Linked;
                }
                item.available = true;
                item.linked = linked;
                if let Some(seen) = scan.seen {
                    let keys = files
                        .iter()
                        .filter_map(|f| seen.get(&f.path).map(|key| (f.path.clone(), *key)))
                        .collect();
                    item.seen.insert(folder, keys);
                }
                item.update_files(files);
            }
            let garbage = if scan.linked_view.is_some() { self.adopt_linked_installations(state, folder) } else { Vec::new() };
            self.refresh_root_packages(state, Some(folder));
            state.refresh(None);
            Ok(garbage)
        })?;
        self.clean_package_projections();
        for path in garbage {
            self.remove_transfer_directory(&path);
        }
        Ok(())
    }

    pub(crate) fn mark_libraries_publishing(&self, root: &Path, pending: &BTreeSet<String>) -> Result<()> {
        if pending.is_empty() || !self.available { return Ok(()); }
        let root = fs::canonicalize(root)?;
        self.change(|state| {
            if state.roots.get(&Folder::Libraries).is_some_and(|current| current.path == root) {
                for item in state.items.values_mut() {
                    if matches!(&item.location, Location::Root { folder: Folder::Libraries, unit } if pending.contains(unit)) {
                        item.available = false;
                        item.linked.clear();
                    }
                }
                state.refresh(None);
            }
            Ok(())
        })
    }

    /// Register an inventory root independently of linked sharing. It is scanned
    /// only when the legacy scanner does not own that root.
    pub(crate) fn register_root(&self, folder: Folder, path: &Path) -> Result<()> {
        self.protect_root(path)?;
        let path = fs::canonicalize(path)?;
        ensure!(path.is_dir(), "inventory root is not a directory");
        self.change(|state| {
            ensure!(
                !state
                    .roots
                    .iter()
                    .any(|(f, root)| *f != folder && !root.inventory_disabled
                        && (path.starts_with(&root.path) || root.path.starts_with(&path))),
                "inventory roots overlap"
            );
            let root = state.roots.entry(folder).or_insert_with(|| Root {
                path: path.clone(),
                standalone: true,
                inventory_disabled: false,
            });
            ensure!(
                root.path == path || root.inventory_disabled,
                "inventory already has a different root for this folder"
            );
            if root.path != path {
                root.path = path.clone();
                // Paths in the manifest are relative. The next scan must read
                // the new files even if sizes and modification times match.
                for item in state.items.values_mut().filter(|item| {
                    matches!(item.location, Location::Root { folder: f, .. } if f == folder)
                }) {
                    item.seen.clear();
                }
            }
            root.standalone = true;
            root.inventory_disabled = false;
            Ok(())
        })
    }

    pub(crate) fn rescan(
        &self,
        active_linked: &BTreeSet<Folder>,
        exclude: &BTreeMap<String, Vec<String>>,
        stop: &AtomicBool,
        legacy_index: impl Fn(Folder) -> Index,
    ) -> Result<()> {
        if !self.available {
            return Ok(());
        }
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
        let mut errors = Vec::new();
        for (folder, root) in roots {
            if stop.load(Ordering::Relaxed) {
                return scan_result(errors);
            }
            if folder == Folder::Indexes {
                continue;
            }
            let in_use = root.standalone || folder.kind().is_some_and(|kind| active_kinds.contains(&kind));
            if in_use && !root.inventory_disabled && !active_linked.contains(&folder) {
                let extra = exclude.get(folder.name()).map_or(&[][..], Vec::as_slice);
                if let Err(error) = self.scan_root(folder, &root.path, extra, legacy_index(folder), stop) {
                    errors.push(format!("{}: {error:#}", folder.name()));
                }
            }
        }
        if let Err(error) = self.rescan_private(stop) {
            errors.push(format!("private items: {error:#}"));
        }
        if let Err(error) = self.rescan_rooted_groups(stop) {
            errors.push(format!("rooted group items: {error:#}"));
        }
        scan_result(errors)
    }

    pub(crate) fn rescan_rooted_groups(&self, stop: &AtomicBool) -> Result<()> {
        if stop.load(Ordering::Relaxed) || !self.available || !self.bridge_enabled || self.state.lock().unwrap().rooted_group_items.is_empty() {
            return Ok(());
        }
        let errors = self.change(|state| {
            let mut errors = Vec::new();
            for id in &state.rooted_group_items {
                if stop.load(Ordering::Relaxed) {
                    break;
                }
                if state.installing.contains_key(id) || state.held.values().any(|row| row.locks_item(id)) {
                    continue;
                }
                if state.root_issues.get(id) == Some(&root_install::RootIssue::WriterConflict) {
                    continue;
                }
                let Some(item) = state.items.get_mut(id).filter(|item| !item.deleted && matches!(item.location, Location::Root { .. })) else { continue };
                let roots = &state.roots;
                if let Location::Root { folder: Folder::Libraries, unit } = &item.location {
                    if roots.get(&Folder::Libraries).is_some_and(|root| {
                        crate::library_unavailable(&root.path, unit).unwrap_or(true)
                    }) {
                        item.available = false;
                        continue;
                    }
                }
                let borrowed = state.group_borrowed_files.get(id);
                let result = item.rescan_files(&self.me, |file| {
                    let root = &roots.get(&file.folder).filter(|root| !root.inventory_disabled)
                        .context("group inventory root is unavailable")?.path;
                    let path = root_install::inventory_file(root, file.folder, &file.path)?;
                    recovery::check_file_parents(root, &path)?;
                    Ok(path)
                }, |file| borrowed.is_some_and(|paths| paths.contains(&(file.folder, file.path.clone()))));
                if let Err(error) = result {
                    item.available = false;
                    if state.root_issues.insert(id.clone(), root_install::RootIssue::RootFileUnavailable).is_none() {
                        errors.push(format!("Could not scan rooted group item {}: {error:#}", id.0));
                    }
                } else if item.available {
                    state.root_issues.remove(id);
                } else {
                    state.root_issues.insert(id.clone(), root_install::RootIssue::RootFileUnavailable);
                }
            }
            state.refresh(None);
            Ok(errors)
        })?;
        self.root_notes.lock().unwrap().extend(errors);
        Ok(())
    }

    fn scan_root(&self, folder: Folder, root: &Path, extra: &[String], history: Index, stop: &AtomicBool) -> Result<()> {
        if matches!(fs::symlink_metadata(root), Err(error) if error.kind() == ErrorKind::NotFound) {
            // A root may be temporarily unmounted. Keep its inventory.
            return Ok(());
        }
        let mut files = Vec::new();
        let mut complete = true;
        let libraries = (folder == Folder::Libraries).then(|| crate::library_roots(root)).transpose()?;
        let mut skip: Vec<_> = folder.skip().iter().map(|s| s.to_string()).collect();
        let hidden = if self.bridge_enabled { packages::hidden(folder) } else { Vec::new() };
        skip.extend_from_slice(extra);
        if let Some(libraries) = &libraries {
            for unit in libraries.keys() {
                if stop.load(Ordering::Relaxed) {
                    return Ok(());
                }
                if !crate::excluded(&skip, unit) {
                    walk(root, &root.join(unit), &skip, &hidden, stop, &mut files, &mut complete);
                }
            }
        } else {
            walk(root, root, &skip, &hidden, stop, &mut files, &mut complete);
        }
        if stop.load(Ordering::Relaxed) {
            return Ok(());
        }
        ensure!(complete, "could not list the complete inventory at {}", root.display());
        // An upgraded root can keep its linked history after its linked switch
        // was turned off. Use that history when classifying its first scan.
        let mut old = BTreeMap::new();
        let mut seen = Seen::new();
        let mut group_paths = BTreeSet::new();
        {
            let state = self.state.lock().unwrap();
            if state.roots.get(&folder).is_none_or(|saved| saved.path != root || saved.inventory_disabled) {
                return Ok(());
            }
            for (id, item) in state.items.iter().filter(|(_, item)| {
                !item.deleted && matches!(item.location, Location::Root { folder: f, .. } if f == folder)
            }) {
                if state.rooted_group_items.contains(id) {
                    group_paths.extend(item.manifest.files.iter().filter(|file| {
                        file.folder == folder && !state.group_borrowed_files.get(id)
                            .is_some_and(|paths| paths.contains(&(folder, file.path.clone())))
                    }).map(|file| file.path.clone()));
                    continue;
                }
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
        let mut held = BTreeSet::new();
        let mut errors = Vec::new();
        for (rel, path, metadata) in files {
            if stop.load(Ordering::Relaxed) {
                return Ok(());
            }
            if group_paths.contains(&rel) { continue; }
            let Some(unit) = folder.unit(&rel) else { continue };
            if libraries.as_ref().is_some_and(|roots| !roots.contains_key(unit)) { continue; }
            let key = (metadata.len(), mtime_ms(&metadata));
            if seen.get(&rel) != Some(&key) && (now_ms() as i64).saturating_sub(key.1) < SETTLE.as_millis() as i64 {
                held.insert(unit.to_owned());
                continue;
            }
            let previous = old
                .get(&rel)
                .or_else(|| history.files.get(&rel).filter(|entry| !entry.deleted));
            match scan_entry(&self.me, &path, key, previous, seen.get(&rel).copied()) {
                Ok(entry) => {
                    seen.insert(rel.clone(), key);
                    index.insert(rel, entry);
                }
                Err(error) => {
                    held.insert(unit.to_owned());
                    errors.push(format!("{rel}: {error:#}"));
                }
            }
        }
        if let Some(before) = libraries {
            ensure!(before == crate::library_roots(root)?, "library directories changed during the inventory scan");
        }
        if let Err(error) = self.observe_root(
            folder,
            root,
            RootScan {
                files: &index,
                linked_view: None,
                seen: Some(&seen),
                held: &held,
                retained: Some(&history),
            },
        ) {
            errors.push(format!("{error:#}"));
        }
        scan_result(errors)
    }

    fn rescan_private(&self, stop: &AtomicBool) -> Result<()> {
        if stop.load(Ordering::Relaxed) {
            return Ok(());
        }
        let errors = self.change(|state| {
            let mut errors = Vec::new();
            for (id, item) in &mut state.items {
                if stop.load(Ordering::Relaxed) {
                    break;
                }
                if item.location != Location::Private || item.deleted
                    || (item.kind == Kind::Notebooks && notebooks::unit(&item.manifest.files).is_some())
                    || state.held.values().any(|held| held.locks_item(id) && self.recovery_in_progress(held)) {
                    continue;
                }
                let base = self.item_directory(id, item);
                let version = item.manifest.version;
                let available = item.available;
                if let Err(error) = item.rescan_private(&self.me, &base) {
                    errors.push(format!("{}: {error:#}", id.0));
                }
                if self.bridge_enabled && item.available && item.directory.is_some()
                    && (!available || item.manifest.version != version)
                    && item.kind != Kind::Models
                    && packages::verify_package(&item.manifest, &base, None).is_err()
                {
                    item.available = false;
                }
            }
            state.refresh(None);
            Ok(errors)
        })?;
        scan_result(errors)
    }

    fn item_directory(&self, id: &ItemId, item: &Item) -> PathBuf {
        self.private.join("items").join(&item.directory.as_ref().unwrap_or(id).0)
    }
}

impl Item {
    fn new_root(kind: Kind, folder: Folder, unit: &str) -> Self {
        Self {
            kind,
            origin: Origin::Local,
            manifest: Manifest::default(),
            projection: None,
            index_rejected: false,
            location: Location::Root { folder, unit: unit.to_owned() },
            available: true,
            deleted: false,
            automatic: kind != Kind::Notebooks,
            restored_locally: false,
            released_restore_circles: BTreeSet::new(),
            restored_linked_files: BTreeMap::new(),
            linked: BTreeSet::new(),
            incoming: false,
            directory: None,
            group_version: None,
            seen: BTreeMap::new(),
        }
    }

    fn restore_held_in(&self, circle: Circle) -> bool {
        self.restored_locally && !self.released_restore_circles.contains(&circle)
    }

    fn selected_by_default(&self, circle: Circle) -> bool {
        match &self.origin {
            Origin::Local => self.automatic,
            Origin::Linked => self.kind == Kind::Maps && self.automatic
                && self.projection.as_ref().is_some_and(|projection| !projection.files.is_empty()),
            // A restored local original retains its group choices. The
            // origin mark also keeps the restored bytes off Linked.
            Origin::Group(source) => source.circle == circle || self.automatic && !self.incoming,
        }
    }

    fn rescan_private(&mut self, me: &str, base: &Path) -> Result<()> {
        self.rescan_files(me, |file| managed_path(base, file.folder, &file.path), |_| false)
    }

    fn rescan_files(&mut self, me: &str, path_for: impl Fn(&ManifestFile) -> Result<PathBuf>, borrowed: impl Fn(&ManifestFile) -> bool) -> Result<()> {
        let mut files = self.manifest.files.clone();
        let mut seen = self.seen.clone();
        let mut settled = true;
        let rooted = matches!(self.location, Location::Root { .. });
        let next_version_at = if rooted {
            self.manifest.files.iter().map(|file| file.entry.ver.at).max().unwrap_or(0).saturating_add(1)
        } else {
            0
        };
        let key_for: fn(&fs::Metadata) -> (u64, i64) = if rooted {
            rooted_file_key
        } else {
            |metadata| (metadata.len(), mtime_ms(metadata))
        };
        for file in &mut files {
            let (path, metadata) = match path_for(file).and_then(|path| regular_file(&path).map(|metadata| (path, metadata))) {
                Ok(file) => file,
                Err(error) => {
                    self.available = false;
                    if error
                        .downcast_ref::<std::io::Error>()
                        .is_some_and(|e| e.kind() == ErrorKind::NotFound)
                    {
                        return Ok(());
                    }
                    return Err(error).with_context(|| format!("could not inspect {}", file.path));
                }
            };
            let key = key_for(&metadata);
            let old_key = self.seen.get(&file.folder).and_then(|s| s.get(&file.path)).copied();
            if borrowed(file) {
                ensure!(key.0 == file.entry.size && (old_key == Some(key)
                    || hash_file(&path)? == file.entry.hash && key_for(&regular_file(&path)?) == key),
                    "a borrowed file no longer matches its group component");
                seen.entry(file.folder).or_default().insert(file.path.clone(), key);
                continue;
            }
            if old_key != Some(key) && (now_ms() as i64).saturating_sub(mtime_ms(&metadata)) < SETTLE.as_millis() as i64 {
                settled = false;
                continue;
            }
            let mut entry = scan_entry_with(me, &path, key, Some(&file.entry), old_key, |path| {
                regular_file(path).map(|metadata| key_for(&metadata))
            })?;
            if entry.hash != file.entry.hash || entry.size != file.entry.size {
                entry.ver.at = entry.ver.at.max(next_version_at);
            }
            file.entry = entry;
            seen.entry(file.folder).or_default().insert(file.path.clone(), key);
        }
        if settled {
            self.available = true;
            if !same_files(&self.manifest.files, &files) && files.iter().any(|file| file.entry.ver.by == me) {
                // The device that edits a received item becomes its provider.
                // The publication ID still names the same logical item.
                self.incoming = false;
            }
            self.update_files(files);
            self.seen = seen;
        }
        Ok(())
    }

    fn update_files(&mut self, files: Vec<ManifestFile>) {
        // A legacy rescan can stamp bytes that this catalogue already saw
        // while the linked kind was off. Only a content change updates the item.
        if !same_files(&self.manifest.files, &files) {
            self.manifest.version += 1;
            self.manifest.files = files;
        }
    }
}

fn scan_result(errors: Vec<String>) -> Result<()> {
    if !errors.is_empty() {
        bail!("{}", errors.join(" | "));
    }
    Ok(())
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
    let meta = regular_file(path)?;
    Ok((meta.len(), mtime_ms(&meta)))
}

fn regular_file(path: &Path) -> Result<fs::Metadata> {
    let meta = fs::symlink_metadata(path)?;
    ensure!(meta.is_file(), "manifest path is not a regular file");
    Ok(meta)
}

fn rooted_file_key(meta: &fs::Metadata) -> (u64, i64) {
    // Editors can copy over a file and preserve its modification time.
    // The inode and change time still identify the new bytes for the group scan.
    #[cfg(unix)]
    {
        use std::{hash::{DefaultHasher, Hash as _, Hasher}, os::unix::fs::MetadataExt};
        let mut stamp = DefaultHasher::new();
        (meta.dev(), meta.ino(), meta.mtime(), meta.mtime_nsec(), meta.ctime(), meta.ctime_nsec()).hash(&mut stamp);
        (meta.len(), stamp.finish() as i64)
    }
    #[cfg(not(unix))]
    {
        (meta.len(), mtime_ms(meta))
    }
}

fn scan_entry(
    me: &str,
    path: &Path,
    key: (u64, i64),
    old: Option<&Entry>,
    old_key: Option<(u64, i64)>,
) -> Result<Entry> {
    scan_entry_with(me, path, key, old, old_key, file_key)
}

fn scan_entry_with(
    me: &str,
    path: &Path,
    key: (u64, i64),
    old: Option<&Entry>,
    old_key: Option<(u64, i64)>,
    read_key: impl Fn(&Path) -> Result<(u64, i64)>,
) -> Result<Entry> {
    if let Some(old) = old.filter(|_| old_key == Some(key)) {
        return Ok(old.clone());
    }
    ensure!(read_key(path)? == key, "file changed during inventory");
    let hash = hash_file(path)?;
    ensure!(read_key(path)? == key, "file changed during inventory");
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
    let path = managed_location(base, folder, relative).context("invalid manifest path")?;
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

fn managed_location(base: &Path, folder: Folder, relative: &str) -> Option<PathBuf> {
    packages::join(&base.join(folder.name()), folder, relative)
}

fn check_item_unit(kind: Kind, files: &[ManifestFile]) -> Result<()> {
    let mut unit = None;
    for file in files {
        ensure!(file.folder.permits(kind), "file does not belong to this kind");
        let component =
            file.folder == Folder::Indexes || (file.folder == Folder::Notebooks && file.path.starts_with("photos/"))
            || (file.folder == Folder::Maps && file.folder.unit(&file.path).is_none() && file.path.ends_with(".deletes.json"));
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
