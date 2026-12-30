//! Device-local recovery for files deleted by an authenticated sync peer.

use super::*;
use crate::group_serving::{ChangeStamp, Deletion, Publication, Record};
use crate::group_sync::ScopeGeneration;
use crate::read_json;
use cache_store::Hash;
use data_encoding::HEXLOWER;
use serde_json::{json, Value};
use std::io::Read;

const DAY_MS: u64 = 86_400_000;
const RECOVERY_SNAPSHOT_TRIES: usize = 3;
pub(super) const RESTORE_DIRECTORY: &str = "restore-";
const FIRST_RETRY_MS: u64 = 60_000;
const MAX_RETRY_MS: u64 = 7_200_000;

fn utc_stamp(ms: u64) -> String {
    let seconds = (ms / 1000) as i64;
    let (days, rem) = (seconds.div_euclid(86400), seconds.rem_euclid(86400));
    let z = days + 719468;
    let era = z.div_euclid(146097);
    let doe = z - era * 146097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let mut year = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    if month <= 2 { year += 1; }
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}.{:03}Z",
        rem / 3600,
        rem % 3600 / 60,
        rem % 60,
        ms % 1000
    )
}

pub(crate) fn early_expiry_log(key: &str) -> String {
    format!("held expired early: key={key} reason=space")
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct DeleteActor {
    pub member: String,
    pub group: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(super) struct HeldItem {
    pub(super) item_id: ItemId,
    item: Item,
    publication: Publication,
    change: ChangeStamp,
    deletion: Deletion,
    actor: DeleteActor,
    root: Option<PathBuf>,
    /// Root packages also reference sealed or generated files outside their
    /// primary folder. Keep their bytes without moving a linked source's copy.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    dependencies: BTreeMap<Folder, BTreeMap<String, PathBuf>>,
    #[serde(default)]
    linked_share: Option<String>,
    #[serde(default)]
    linked_delete: Option<Entry>,
    pending_move: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    local_delete: bool,
    #[serde(default)]
    binding: Option<ScopeGeneration>,
    #[serde(default)]
    member_since: Option<MemberStamp>,
    #[serde(default)]
    storage: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    other_roots: BTreeMap<Folder, PathBuf>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    other_storage: BTreeMap<Folder, PathBuf>,
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    borrowed: BTreeSet<(Folder, String)>,
    #[serde(default)]
    hold: Option<HoldPeriod>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    interrupted: Option<BTreeSet<(Folder, String)>>,
    #[serde(default)]
    announced: bool,
    #[serde(default)]
    private: bool,
    #[serde(default)]
    ties: LocalTies,
    #[serde(default)]
    retry_at: u64,
    #[serde(default)]
    retry_delay: u64,
    #[serde(default)]
    move_failures: u8,
    #[serde(default)]
    restoring: Option<RestoreTarget>,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
struct HoldPeriod {
    at: u64,
    expires_at: u64,
}

/// E4 recovery metadata for a key. The vault slot with this ID is owned by
/// the app or helper keystore, so the catalogue never reads its contents.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(super) struct HeldKey {
    name: String,
    hold: HoldPeriod,
    ready: bool,
}

const KEY_HOLDS: &str = "key-recovery.json";
const KEY_HOLD_IMPORTS: &str = "key-recovery-imports.json";

#[derive(Clone, Default, PartialEq)]
pub(super) struct KeyHolds {
    entries: BTreeMap<String, HeldKey>,
    // The old catalogue can be recovered from its backup after an import.
    // Keep consumed IDs from recreating a hold already restored or purged.
    imported: BTreeSet<String>,
}

fn read_key_recovery<T: serde::de::DeserializeOwned + Default>(path: &Path) -> Result<T> {
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            ensure!(meta.is_file(), "API key recovery is not a regular file");
            Ok(serde_json::from_slice(&fs::read(path)?)?)
        }
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(T::default()),
        Err(error) => Err(error.into()),
    }
}

pub(super) fn load_key_holds(private: &Path, legacy: &BTreeMap<String, HeldKey>) -> Result<KeyHolds> {
    let path = private.join(KEY_HOLDS);
    let imports = private.join(KEY_HOLD_IMPORTS);
    let mut holds = KeyHolds {
        entries: read_key_recovery(&path)?,
        imported: read_key_recovery(&imports)?,
    };
    let mut changed = false;
    for (id, entry) in legacy {
        if holds.imported.insert(id.clone()) {
            holds.entries.entry(id.clone()).or_insert_with(|| entry.clone());
            changed = true;
        }
    }
    if changed {
        // Save the hold first. Retrying after a stop between these saves
        // preserves the same row and records its import before use.
        super::replace_catalogue(&path, &serde_json::to_vec(&holds.entries)?)?;
        super::replace_catalogue(&imports, &serde_json::to_vec(&holds.imported)?)?;
    }
    Ok(holds)
}

#[derive(Debug, Default, Clone, PartialEq, Serialize, Deserialize)]
struct LocalTies {
    pinned_module: Option<String>,
    home_shortcuts: Vec<Value>,
    indexes: Vec<PathBuf>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct RestoreTarget {
    directory: ItemId,
    root: Option<PathBuf>,
    #[serde(default)]
    in_place: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    unit: Option<String>,
    #[serde(default, skip_serializing_if = "RestoreRollback::is_empty")]
    rollback: RestoreRollback,
}

#[derive(Debug, Default, Clone, PartialEq, Serialize, Deserialize)]
struct RestoreRollback {
    pending: bool,
    moves: Vec<RestoreMove>,
    copies: Vec<RestoreCopy>,
    directories: Vec<PathBuf>,
}

impl RestoreRollback {
    fn is_empty(&self) -> bool {
        !self.pending && self.moves.is_empty() && self.copies.is_empty() && self.directories.is_empty()
    }

    fn remember_move(&mut self, moved: RestoreMove) {
        if !self.moves.iter().any(|prior| prior.from == moved.from) {
            self.moves.push(moved);
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct RestoreMove {
    from: PathBuf,
    to: PathBuf,
    key: RecoveryFileKey,
    folder: Folder,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct RestoreCopy {
    path: PathBuf,
    key: RecoveryFileKey,
}

type RestoreReply<T> = std::result::Result<T, &'static str>;

struct RestoreFiles {
    moves: Vec<RestoreMove>,
    already_moved: Vec<RestoreMove>,
    copies: Vec<(bool, RestoreMove)>,
    preserved: BTreeMap<PathBuf, (RecoveryFileKey, PathBuf)>,
}

enum RestoreCommit {
    Restored,
    RollBack(&'static str),
}

struct RestoreProjection {
    item: Item,
    linked: Option<(ItemId, Item)>,
    circles: BTreeSet<Circle>,
}

enum Rollback {
    Complete,
    Blocked,
}

impl HeldItem {
    pub(super) fn group_hold_committed(&self) -> bool {
        self.deletion.circle.is_group() && !self.pending_move
    }

    pub(super) fn group_restore_id(&self) -> Option<&ItemId> {
        let target = self.restoring.as_ref().filter(|_| self.group_hold_committed())?;
        Some(if self.interrupted.is_some() && !target.in_place { &target.directory } else { &self.item_id })
    }

    pub(super) fn private_restore_directory(&self) -> Option<&str> {
        self.restoring.as_ref().filter(|target| target.root.is_none()).map(|target| target.directory.0.as_str())
    }

    pub(super) fn locks_item(&self, id: &ItemId) -> bool {
        &self.item_id == id && (self.pending_move || self.restoring.is_some())
    }

    pub(super) fn locks_root(&self, folder: Folder, root: &Path) -> bool {
        (self.pending_move || self.restoring.is_some()) && self.root_for(folder) == Some(root)
    }

    fn root_for(&self, folder: Folder) -> Option<&Path> {
        if matches!(self.item.location, Location::Root { folder: primary, .. } if primary == folder) {
            self.root.as_deref()
        } else {
            self.other_roots.get(&folder).map(PathBuf::as_path)
        }
    }

    fn storage_for(&self, folder: Folder) -> Option<&PathBuf> {
        self.other_storage.get(&folder).or(self.storage.as_ref())
    }

    pub(super) fn restoring_group_root(&self) -> bool {
        self.deletion.circle.is_group() && self.restoring.as_ref().is_some_and(|target| target.root.is_some())
    }

    fn live_path(&self, file: &ManifestFile) -> String {
        if let (Some(to), Location::Root { folder, unit }) = (
            self.restoring.as_ref().and_then(|target| target.unit.as_deref()), &self.item.location,
        ) {
            if let Some(remainder) = file.path.strip_prefix(unit).filter(|_| *folder == file.folder) {
                return format!("{to}{remainder}");
            }
        }
        file.path.clone()
    }

    pub(super) fn live_manifest_paths(&self, folder: Folder) -> impl Iterator<Item = String> + '_ {
        self.item.manifest.files.iter().filter(move |file| file.folder == folder).map(|file| self.live_path(file))
    }

    pub(super) fn is_linked_hold(&self) -> bool {
        self.linked_share.is_some()
    }

    pub(super) fn absent_linked_path(&self, folder: Folder, root: &Path) -> Option<&str> {
        let file = self.item.manifest.files.first()?;
        if self.pending_move || file.folder != folder || self.root.as_deref() != Some(root) {
            return None;
        }
        let path = recovery_location(self, root, folder, &file.path)?;
        matches!(fs::symlink_metadata(path), Err(error) if error.kind() == ErrorKind::NotFound)
            .then_some(file.path.as_str())
    }

    pub(super) fn restoring_paths(&self) -> impl Iterator<Item = (Folder, String)> + '_ {
        self.item.manifest.files.iter().filter(|file| !self.borrowed.contains(&(file.folder, file.path.clone())))
            .map(|file| (file.folder, self.live_path(file)))
    }

    fn kind(&self) -> &'static str {
        if self.linked_share.is_some() && self.item.manifest.files.first().is_some_and(|file| file.folder.kind().is_none()) {
            return "File";
        }
        match self.item.kind {
            Kind::Library => "Book",
            Kind::Maps => "Map area",
            Kind::Models => "Model",
            Kind::Videos => "Video",
            Kind::Notebooks if self.linked_share.is_some() => "Notebook file",
            _ => "Item",
        }
    }

    fn title(&self) -> &str {
        if self.linked_share.is_some() {
            return self.item.manifest.files.first().and_then(|file| file.path.rsplit('/').next()).unwrap_or(self.kind());
        }
        self.item.manifest.files.iter().find_map(|file| file.folder.unit(&file.path)).unwrap_or(self.kind())
    }

    fn bytes(&self) -> u64 {
        self.files().filter(|file| self.was_held(file))
            .fold(0u64, |total, file| total.saturating_add(file.entry.size))
    }

    fn extra_path(&self, file: &ManifestFile) -> Option<&Path> {
        self.dependencies.get(&file.folder)?.get(&file.path).map(PathBuf::as_path)
    }

    pub(super) fn pending_dependency_paths(&self) -> impl Iterator<Item = &PathBuf> {
        self.dependencies.values().filter(|_| self.pending_move || self.restoring.is_some()).flat_map(|paths| paths.values())
    }

    fn extra_files(&self) -> impl Iterator<Item = &ManifestFile> {
        self.item.group_files().iter().filter(|file| self.extra_path(file).is_some())
    }

    fn primary_files(&self) -> impl Iterator<Item = &ManifestFile> {
        self.item.group_files().iter().filter(|file| self.extra_path(file).is_none())
    }

    fn files(&self) -> impl Iterator<Item = &ManifestFile> {
        self.item.group_files().iter()
    }

    fn was_held(&self, file: &ManifestFile) -> bool {
        let key = (file.folder, file.path.clone());
        !self.borrowed.contains(&key) && self.interrupted.as_ref().is_none_or(|moved| moved.contains(&key))
    }

    fn purge_due(&self, now: u64) -> bool {
        let deadline = if self.retry_at == 0 { self.expires_at() } else { self.retry_at };
        self.announced && deadline <= now
    }

    fn expires_at(&self) -> u64 {
        self.hold.map_or(self.deletion.expires_at, |hold| hold.expires_at)
    }

    fn held_at(&self) -> u64 {
        self.hold.map_or(self.change.at, |hold| hold.at)
    }

    fn key(&self) -> String {
        format!("{}:{}", self.key_prefix(), self.deletion.id)
    }

    fn key_prefix(&self) -> &'static str {
        if self.deletion.circle.is_group() { "group" } else { "linked" }
    }

    fn matches_key(&self, key: &str) -> bool {
        match key.split_once(':') {
            Some((prefix, id)) => prefix == self.key_prefix() && id == self.deletion.id,
            None => key == self.deletion.id,
        }
    }

    fn row(&self, reshares: bool) -> Value {
        // E4 only holds files admitted to a shared circle. Private items
        // excluded by selection never enter this store.
        let parent = if self.deletion.circle.is_group() {
            format!("Deleted by {} · {}", self.actor.member, self.actor.group)
        } else {
            format!("Deleted by {}", self.actor.member)
        };
        json!({"id":self.deletion.id, "key":self.key(), "kind":self.kind(),
            "title":(!self.private).then(|| self.title()), "private":self.private, "parent":parent,
            "entryCount":null, "deletedAt":self.change.at, "heldAt":self.hold.map(|hold| hold.at),
            "expiresAt":self.expires_at(), "bytes":self.bytes(),
            "device":self.change.author, "member":self.actor.member, "circle":self.deletion.circle, "itemId":self.item_id,
            "announced":self.announced, "reshares":reshares})
    }
}

#[derive(Clone)]
pub(crate) struct AppliedDeletion(HeldItem);

pub(crate) struct VerifiedHold {
    row: HeldItem,
    pieces: Vec<VerifiedPiece>,
}

pub(crate) struct LocalGroupDelete {
    row: HeldItem,
    records: Vec<Record>,
}

impl LocalGroupDelete {
    pub(crate) fn id(&self) -> &str { &self.row.deletion.id }
}

pub(crate) struct VerifiedLocalDelete {
    delete: LocalGroupDelete,
    pieces: Vec<VerifiedPiece>,
    absent: BTreeSet<PathBuf>,
}

struct VerifiedPiece {
    original: PathBuf,
    held: PathBuf,
    key: RecoveryFileKey,
    already_held: bool,
    keep_original: bool,
    folder: Folder,
}

impl AppliedDeletion {
    pub(crate) fn circle(&self) -> Circle { self.0.deletion.circle }
    pub(crate) fn id(&self) -> &str { &self.0.deletion.id }
    pub(crate) fn at(&self) -> u64 { self.0.change.at }
    pub(crate) fn author(&self) -> &str { &self.0.change.author }
    pub(crate) fn name(&self) -> &str { &self.0.actor.member }
    pub(crate) fn key(&self) -> String { self.0.key() }
    pub(crate) fn item(&self) -> String {
        if self.0.private {
            format!("a private {}", self.0.kind().to_ascii_lowercase())
        } else {
            self.0.title().to_owned()
        }
    }

    pub(crate) fn notice(&self) -> String {
        let group = if self.circle().is_group() { format!(" in {}", self.0.actor.group) } else { String::new() };
        format!("{} deleted {}{group} · Restore it from Recently deleted", self.name(), self.item())
    }

    pub(crate) fn log_line(&self) -> String {
        let (member, group) = match self.circle().audience {
            Audience::Group(group) => (self.author(), HEXLOWER.encode(&group)),
            Audience::Linked => ("-", "-".to_owned()),
        };
        format!("delete held: key={} kind={} by={} member={member} group={group} deleted_at={} expires_at={}",
            self.key(), self.0.kind(), self.author(), self.at(), self.0.expires_at())
    }

    pub(crate) fn linked_target(&self) -> Option<(&str, &Path, &str, &Entry)> {
        Some((self.0.linked_share.as_deref()?, self.0.root.as_deref()?,
            &self.0.item.manifest.files.first()?.path, self.0.linked_delete.as_ref()?))
    }
}

impl Catalogue {
    pub(super) fn held_root(&self) -> PathBuf {
        self.private.with_file_name(HELD_ITEMS)
    }

    pub(super) fn held_overlaps(&self, path: &Path) -> bool {
        self.state.lock().unwrap().held.values().any(|row| {
            row.storage.iter().chain(row.other_storage.values()).any(|storage| storage.starts_with(path) || path.starts_with(storage))
        })
    }

    fn recovery_components(state: &State, id: &ItemId, item: &Item) -> (BTreeMap<Folder, PathBuf>, BTreeSet<(Folder, String)>) {
        let Location::Root { folder, .. } = item.location else { return (BTreeMap::new(), BTreeSet::new()) };
        let mut roots = BTreeMap::new();
        let mut borrowed = state.group_borrowed_files.get(id).cloned().unwrap_or_default();
        for file in &item.manifest.files {
            if file.folder != folder {
                if let Some(root) = state.roots.get(&file.folder) {
                    roots.insert(file.folder, root.path.clone());
                }
            }
            if state.rooted_group_items.contains(id) && state.items.iter().any(|(other_id, other)| {
                other_id != id && other.available && !other.deleted && matches!(other.location, Location::Root { .. })
                    && other.manifest.files.iter().any(|other| other.folder == file.folder && other.path == file.path)
            }) {
                borrowed.insert((file.folder, file.path.clone()));
            }
        }
        (roots, borrowed)
    }

    fn assign_held_storage(&self, row: &mut HeldItem, roots: &[PathBuf]) -> Result<()> {
        row.storage = Some(self.storage_for(row.root.as_deref(), roots.iter().cloned())?);
        for (&folder, path) in &row.other_roots {
            row.other_storage.insert(folder, self.storage_for(Some(path), roots.iter().cloned())?);
        }
        Ok(())
    }

    /// Read the receiving device's setting when its file enters recovery.
    /// E5 can add a separate capacity signal when its reserve policy is decided.
    fn delete_deadline(&self, at: u64) -> u64 {
        let prefs = read_json::<Value>(&self.device_support_dir().join("preferences.json"));
        fixed_deadline(at, prefs.as_ref().and_then(|prefs| prefs["deletedItemRetentionDays"].as_u64()))
    }

    fn hold_period(&self) -> HoldPeriod {
        let at = now_ms();
        HoldPeriod { at, expires_at: self.delete_deadline(at) }
    }

    fn device_support_dir(&self) -> &Path {
        let dir = self.private.parent().expect("device sync directory");
        if dir.file_name().is_some_and(|name| name == "sync") { dir.parent().unwrap_or(dir) } else { dir }
    }

    pub(super) fn queue_recovery(
        &self, state: &mut State, id: &ItemId, record: &Record, actor: DeleteActor, binding: ScopeGeneration, member_since: MemberStamp,
    ) {
        let Some(item) = state.items.get(id).filter(|item| item.available && !item.deleted) else { return };
        let (Some(change), Some(deletion)) = (&record.change, &record.deletion) else { return };
        let root = match item.location {
            Location::Root { folder, .. } => state.roots.get(&folder).map(|root| root.path.clone()),
            Location::Private => None,
        };
        let dependencies = self.hold_dependencies(state, item);
        let (other_roots, borrowed) = Self::recovery_components(state, id, item);
        let held = state.held.entry(deletion.id.clone()).or_insert_with(|| HeldItem {
            item_id: id.clone(), item: item.clone(), publication: deletion.target.clone(), change: change.clone(), deletion: deletion.clone(), actor,
            root, dependencies, linked_share: None, linked_delete: None, pending_move: true, local_delete: false, binding: Some(binding), member_since: Some(member_since), storage: None, hold: None,
            other_roots, other_storage: BTreeMap::new(), borrowed,
            interrupted: None, announced: false, private: false,
            ties: LocalTies::default(), retry_at: 0, retry_delay: 0, move_failures: 0, restoring: None,
        });
        if held.pending_move && held.change == *change && held.deletion == *deletion && held.member_since == Some(member_since) {
            held.binding = Some(binding);
        }
    }

    pub(super) fn abandon_revoked_deletes(&self, state: &mut State, members: &CurrentMembers) {
        let revoked: Vec<_> = state.held.iter().filter(|(_, row)| {
            let Audience::Group(group) = row.deletion.circle.audience else { return false };
            row.pending_move && !row.local_delete
                && members.get(&group).and_then(|roster| roster.get(&row.change.author)).copied() != row.member_since
        }).map(|(id, _)| id.clone()).collect();
        for id in revoked {
            if let Some(row) = state.held.get(&id).cloned() {
                self.settle_interrupted_hold(state, &row);
                let scope = state.get_or_insert(row.deletion.circle);
                let key = row.publication.key();
                if scope.deletes.get(&key) == Some(&row.change) { scope.deletes.remove(&key); }
            }
        }
    }

    fn hold_dependencies(&self, state: &State, item: &Item) -> BTreeMap<Folder, BTreeMap<String, PathBuf>> {
        let mut out = BTreeMap::<_, BTreeMap<_, _>>::new();
        if item.location != Location::Private && item.projection.is_some() {
            for file in item.group_files().iter().filter(|file| packages::detached_dependency(file.folder, &file.path)) {
                if let Some(path) = self.projection_location(state, item, file) {
                    out.entry(file.folder).or_default().insert(file.path.clone(), path);
                }
            }
        }
        out
    }

    fn settle_interrupted_hold(&self, state: &mut State, row: &HeldItem) {
        let mut moved: BTreeSet<_> = row.primary_files().filter(|file| {
            self.held_file(row, file).is_ok_and(|path| {
                check_file_parents(self.held_anchor(row, file.folder), &path).is_ok() && file_key(&path).is_ok()
            })
        }).map(|file| (file.folder, file.path.clone())).collect();
        if moved.is_empty() {
            state.held.remove(&row.deletion.id);
            if !row.dependencies.is_empty() {
                let _ = fs::remove_dir_all(self.held_directory(row));
            }
            return;
        }
        moved.extend(row.extra_files().filter(|file| {
            self.held_file(row, file).is_ok_and(|path| {
                check_file_parents(self.held_anchor(row, file.folder), &path).is_ok() && file_key(&path).is_ok()
            })
        }).map(|file| (file.folder, file.path.clone())));
        let saved = state.held.get_mut(&row.deletion.id).expect("queued hold");
        saved.pending_move = false;
        saved.binding = None;
        saved.hold.get_or_insert_with(|| self.hold_period());
        saved.interrupted = Some(moved);
        if let Some(item) = state.items.get_mut(&row.item_id).filter(|item| Self::same_installation(item, row)) {
            item.available = false;
            item.linked.clear();
        }
        state.refresh(None);
    }

    fn same_installation(item: &Item, row: &HeldItem) -> bool {
        !item.deleted && item.location == row.item.location && item.directory == row.item.directory
            && same_content(&item.manifest, &row.item.manifest)
            && same_files(item.group_files(), row.item.group_files())
    }

    fn same_interrupted_installation(item: &Item, row: &HeldItem) -> bool {
        row.interrupted.is_some() && item.location == row.item.location && item.directory == row.item.directory
            && item.manifest.files.iter().all(|live| row.item.manifest.files.iter().any(|saved| {
                live.folder == saved.folder && live.path == saved.path
                    && (!row.was_held(saved) || live.entry.hash == saved.entry.hash && live.entry.size == saved.entry.size)
            }))
    }

    fn admits_pending_hold(&self, state: &State, row: &HeldItem, attached: &BTreeMap<Folder, PathBuf>) -> bool {
        let circle = row.deletion.circle;
        let allowed = state.get(circle).is_some_and(|scope| {
            scope.selection.enabled && !scope.retired && scope.selection.items.get(&row.item_id) != Some(&false)
                && scope.deletes.get(&row.publication.key()) == Some(&row.change)
                && scope.newest_offer(&row.publication).is_none_or(|offer| offer <= row.change)
        });
        let attached_root = match (&row.root, &row.item.location) {
            (Some(path), Location::Root { folder, .. }) => attached.get(folder) == Some(path)
                || state.rooted_group_items.contains(&row.item_id) && self.approved_root(state, *folder).as_ref() == Some(path)
                || row.publication.publisher == self.me
                    && state.roots.get(folder).is_some_and(|root| root.path == *path && root.standalone && !root.inventory_disabled),
            (None, Location::Private) => true,
            _ => false,
        };
        let components_attached = row.other_roots.iter().all(|(folder, root)| {
            attached.get(folder) == Some(root) || self.approved_root(state, *folder).as_ref() == Some(root)
        });
        allowed && attached_root && components_attached && !state.installing.contains_key(&row.item_id)
            && state.items.get(&row.item_id).is_some_and(|item| item.available && Self::same_installation(item, row))
    }

    pub(crate) fn settle_disallowed_hold(
        &self, id: &str, binding: ScopeGeneration, attached: &BTreeMap<Folder, PathBuf>, stale: bool,
    ) -> Result<()> {
        self.change(|state| {
            if let Some(row) = state.held.get(id).filter(|row| {
                row.pending_move && row.binding == Some(binding) && (stale || !self.admits_pending_hold(state, row, attached))
            }).cloned() {
                self.settle_interrupted_hold(state, &row);
            }
            Ok(())
        })
    }

    pub(crate) fn settle_failed_group_hold(&self, id: &str, binding: ScopeGeneration, error: &anyhow::Error) -> Result<()> {
        let transient = error.chain().find_map(|cause| cause.downcast_ref::<std::io::Error>()).is_some_and(|io| {
            matches!(io.kind(), ErrorKind::Interrupted | ErrorKind::WouldBlock | ErrorKind::TimedOut
                | ErrorKind::ResourceBusy | ErrorKind::StorageFull)
        });
        self.change(|state| {
            let Some(row) = state.held.get(id).filter(|row| row.pending_move && row.binding == Some(binding)
                && self.recovery_in_progress(row)) else { return Ok(()) };
            if transient && row.move_failures < 2 {
                state.held.get_mut(id).expect("pending hold").move_failures += 1;
            } else {
                let row = row.clone();
                self.settle_interrupted_hold(state, &row);
            }
            Ok(())
        })
    }

    pub(crate) fn pending_recovery(&self) -> Vec<(String, String, ScopeGeneration)> {
        self.state.lock().unwrap().held.iter().filter(|(_, row)| row.pending_move)
            .filter_map(|(id, row)| Some((id.clone(), row.change.author.clone(), row.binding?))).collect()
    }

    pub(crate) fn recovered_deletions_to_announce(&self, group: bool) -> Vec<AppliedDeletion> {
        self.state.lock().unwrap().held.values().filter(|row| !row.pending_move && !row.announced && row.deletion.circle.is_group() == group)
            .cloned().map(AppliedDeletion).collect()
    }

    pub(crate) fn recovery_announced(&self, id: &str) -> Result<()> {
        self.change(|state| {
            if let Some(row) = state.held.get_mut(id) { row.announced = true; }
            Ok(())
        })
    }

    pub(crate) fn has_recovery(&self) -> bool {
        !self.state.lock().unwrap().held.is_empty()
    }

    pub(crate) fn pending_linked_paths(&self, folder: Folder, root: &Path) -> BTreeSet<String> {
        let Ok(root) = fs::canonicalize(root) else { return BTreeSet::new() };
        self.state.lock().unwrap().held.values().filter(|row| row.locks_root(folder, &root) && self.recovery_in_progress(row))
            .flat_map(|row| row.live_manifest_paths(folder)).collect()
    }

    pub(super) fn recovery_in_progress(&self, row: &HeldItem) -> bool {
        row.restoring.is_some() || row.pending_move && (row.local_delete || row.primary_files().any(|file| {
            self.held_file(row, file).is_ok_and(|path| path.is_file())
        }))
    }

    /// Whether [id] is a live item that no group this device is in publishes or serves (a model only this phone has). Such an item is
    /// an ordinary local file: deleting it has nothing to tell a group. An unknown or deleted item, and a notebook (its deletes travel
    /// inside its package), are not this and keep being refused by the hold.
    pub(crate) fn is_unused_by_groups(&self, id: &ItemId, current_groups: &BTreeMap<GroupId, String>) -> bool {
        let state = self.state.lock().unwrap();
        // Decided from routes and publications, never from whether a delete record can be built. An install in progress or a
        // recovery row that locks the item is not "unused": the hold keeps refusing it.
        state.items.get(id).is_some_and(|item| !item.deleted && item.kind != Kind::Notebooks)
            && !state.installing.contains_key(id)
            && !state.held.values().any(|row| row.locks_item(id))
            && !state.used_by_current_groups(id, current_groups)
    }

    pub(crate) fn prepare_local_group_delete(
        &self, id: &ItemId, current_groups: &BTreeMap<GroupId, String>, member: String, shares: &BTreeMap<String, PathBuf>,
    ) -> Result<LocalGroupDelete> {
        let at = now_ms();
        let expires_at = fixed_deadline(at, None);
        self.change(|state| {
            ensure!(!state.installing.contains_key(id), Refused);
            let records = state.group_delete_records(id, &self.me, at, expires_at, Some(current_groups), |_| token());
            let record = records.first().ok_or(Refused)?;
            let item = state.items.get(id).ok_or(Refused)?;
            ensure!(!state.held.values().any(|row| row.locks_item(id)), Refused);
            let deletion = record.deletion.as_ref().expect("planned deletion").clone();
            let Audience::Group(group) = deletion.circle.audience else { return Err(Refused.into()) };
            let root = match item.location {
                Location::Root { folder, .. } => Some(state.roots.get(&folder).ok_or(Refused)?.path.clone()),
                Location::Private => None,
            };
            let (other_roots, borrowed) = Self::recovery_components(state, id, item);
            let mut row = HeldItem {
                item_id: id.clone(), item: item.clone(), publication: deletion.target.clone(),
                change: record.change.clone().expect("planned deletion stamp"), deletion,
                actor: DeleteActor { member, group: current_groups[&group].clone() },
                root, dependencies: self.hold_dependencies(state, item), linked_share: None, linked_delete: None, pending_move: true, local_delete: true,
                binding: None, member_since: None, storage: None, hold: None, interrupted: None, announced: false, private: false,
                other_roots, other_storage: BTreeMap::new(), borrowed,
                ties: LocalTies::default(), retry_at: 0, retry_delay: 0, move_failures: 0, restoring: None,
            };
            ensure!(Self::local_delete_root_attached(state, &row, shares), Refused);
            let mut has_files = false;
            for file in row.files().filter(|file| row.was_held(file)) {
                if path_exists(&self.original_path(&row, file)?)? {
                    has_files = true;
                    break;
                }
            }
            if has_files {
                let roots: Vec<_> = state.roots.values().map(|root| root.path.clone()).chain(shares.values().cloned()).collect();
                self.assign_held_storage(&mut row, &roots)?;
            }
            row.ties = self.capture_local_ties(&row, shares.get("indexes").map(PathBuf::as_path));
            state.held.insert(row.deletion.id.clone(), row.clone());
            Ok(LocalGroupDelete { row, records })
        })
    }

    fn local_delete_root_attached(state: &State, row: &HeldItem, shares: &BTreeMap<String, PathBuf>) -> bool {
        match (&row.item.location, &row.root) {
            (Location::Root { folder, .. }, Some(path)) => state.roots.get(folder).is_some_and(|root| {
                root.path == *path && (root.standalone && !root.inventory_disabled || shares.get(folder.name()) == Some(path))
            }) && row.other_roots.iter().all(|(folder, path)| state.roots.get(folder).is_some_and(|root| {
                root.path == *path && (root.standalone && !root.inventory_disabled || shares.get(folder.name()) == Some(path))
            })),
            (Location::Private, None) => true,
            _ => false,
        }
    }

    pub(crate) fn verify_local_group_delete(&self, delete: LocalGroupDelete) -> Result<VerifiedLocalDelete> {
        let mut absent = BTreeSet::new();
        let pieces = self.verify_hold_files(&delete.row, &mut absent)?;
        Ok(VerifiedLocalDelete { delete, pieces, absent })
    }

    pub(crate) fn commit_local_group_delete(
        &self, verified: VerifiedLocalDelete, current_groups: &BTreeMap<GroupId, String>, shares: &BTreeMap<String, PathBuf>,
    ) -> Result<Option<AppliedDeletion>> {
        let VerifiedLocalDelete { delete: LocalGroupDelete { mut row, records }, pieces, absent } = verified;
        let operation = row.deletion.id.clone();
        // Keep the actual hold time if interrupted after a rename and before the catalogue commit.
        let hold = self.hold_period();
        self.change(|state| {
            let saved = state.held.get_mut(&operation).ok_or(Refused)?;
            ensure!(saved == &row, Refused);
            saved.hold = Some(hold);
            row.hold = Some(hold);
            Ok(())
        })?;
        self.change(|state| {
            ensure!(state.held.get(&operation) == Some(&row)
                && state.items.get(&row.item_id).is_some_and(|item| Self::same_installation(item, &row))
                && Self::local_delete_root_attached(state, &row, shares), Refused);
            let current = state.group_delete_records(&row.item_id, &self.me, row.change.at, row.deletion.expires_at,
                Some(current_groups), |circle| {
                    records.iter().filter_map(|record| record.deletion.as_ref()).find(|delete| delete.circle == circle)
                        .map_or_else(String::new, |delete| delete.id.clone())
                });
            ensure!(current == records, Refused);
            for path in &absent {
                ensure!(!path_exists(path)?, "a recovery source appeared during the delete");
            }
            ensure!(pieces.is_empty() || row.storage.is_some(), "a recovery source appeared during the delete");
            self.move_verified_hold(&row, &pieces)?;
            let held = if pieces.is_empty() {
                state.held.remove(&operation);
                None
            } else {
                row.pending_move = false;
                if !absent.is_empty() {
                    row.interrupted = Some(row.files().filter(|file| {
                        self.original_path(&row, file).is_ok_and(|path| !absent.contains(&path))
                    }).map(|file| (file.folder, file.path.clone())).collect());
                }
                state.held.insert(operation, row.clone());
                Some(AppliedDeletion(row.clone()))
            };
            state.record_group_deletes(&row.item_id, records);
            state.mark_item_deleted(&row.item_id);
            Ok(held)
        })
    }

    pub(crate) fn cancel_local_group_delete(&self, id: &str) -> Result<()> {
        self.change(|state| {
            if let Some(row) = state.held.get(id).filter(|row| row.pending_move && row.local_delete).cloned() {
                self.settle_interrupted_hold(state, &row);
            }
            Ok(())
        })
    }

    fn original_path(&self, row: &HeldItem, file: &ManifestFile) -> Result<PathBuf> {
        if let Some(path) = row.extra_path(file) {
            return Ok(path.to_owned());
        }
        if row.root.is_some() {
            let root = row.root_for(file.folder).context("the component has no recovery root")?;
            return recovery_location(row, root, file.folder, &file.path).context("invalid recovery source");
        }
        let root = self.item_directory(&row.item_id, &row.item).join(file.folder.name());
        recovery_location(row, &root, file.folder, &file.path).context("invalid recovery source")
    }

    fn device_dir(&self) -> &Path {
        self.private.parent().expect("device directory")
    }

    fn original_anchor<'a>(&'a self, row: &'a HeldItem, folder: Folder) -> &'a Path {
        row.root_for(folder).unwrap_or_else(|| self.device_dir())
    }

    fn held_anchor<'a>(&'a self, row: &'a HeldItem, folder: Folder) -> &'a Path {
        if let Some(storage) = row.storage_for(folder).filter(|storage| **storage != self.held_root()) {
            // The same-volume fallback is <shared root's parent>/.group-recently-deleted/<device>.
            return storage.parent().and_then(Path::parent).unwrap_or_else(|| self.device_dir());
        }
        self.device_dir()
    }

    fn held_file(&self, row: &HeldItem, file: &ManifestFile) -> Result<PathBuf> {
        let base = row.storage_for(file.folder).cloned().unwrap_or_else(|| self.held_root());
        let root = base.join(&row.deletion.id).join(file.folder.name());
        recovery_location(row, &root, file.folder, &file.path).context("invalid held path")
    }

    fn restore_destination(&self, row: &HeldItem, file: &ManifestFile, target: &RestoreTarget) -> Option<PathBuf> {
        let root = if target.root.is_some() {
            row.root_for(file.folder)?.to_owned()
        } else {
            self.private.join("items").join(&target.directory.0).join(file.folder.name())
        };
        if let (Some(to), Location::Root { folder, unit }) = (&target.unit, &row.item.location) {
            if *folder == file.folder {
                return recovery_location(row, &root, file.folder, &format!("{to}{}", file.path.strip_prefix(unit)?));
            }
        }
        recovery_location(row, &root, file.folder, &file.path)
    }

    fn held_directory(&self, row: &HeldItem) -> PathBuf {
        row.storage.clone().unwrap_or_else(|| self.held_root()).join(&row.deletion.id)
    }

    fn held_directories(&self, row: &HeldItem) -> BTreeSet<PathBuf> {
        std::iter::once(self.held_directory(row)).chain(row.other_storage.values().map(|base| base.join(&row.deletion.id))).collect()
    }

    fn storage_for(&self, root: Option<&Path>, mut roots: impl Iterator<Item = PathBuf>) -> Result<PathBuf> {
        let default = self.held_root();
        let Some(root) = root else { return Ok(default) };
        if same_volume(root, default.parent().expect("device directory"))? { return Ok(default); }
        let parent = root.parent().context("shared root is the whole volume")?;
        ensure!(same_volume(root, parent)?, "no same-volume holding area outside this shared root");
        let storage = parent.join(HELD_ITEMS).join(&self.me);
        ensure!(!roots.any(|root| storage.starts_with(&root) || root.starts_with(&storage)),
            "no same-volume holding area outside the configured shares");
        Ok(storage)
    }

    pub(crate) fn verify_group_hold(&self, id: &str, bound: ScopeGeneration, attached: &BTreeMap<Folder, PathBuf>, shares: &[PathBuf]) -> Result<Option<VerifiedHold>> {
        let row = self.change(|state| {
            let Some(mut row) = state.held.get(id).filter(|row| row.pending_move && row.binding == Some(bound)).cloned() else { return Ok(None) };
            if !self.admits_pending_hold(state, &row, attached) {
                self.settle_interrupted_hold(state, &row);
                return Ok(None);
            }
            if row.storage.is_none() {
                let roots: Vec<_> = state.roots.values().map(|root| root.path.clone()).chain(shares.iter().cloned()).collect();
                self.assign_held_storage(&mut row, &roots)?;
                row.ties = self.capture_local_ties(&row, attached.get(&Folder::Indexes).map(PathBuf::as_path));
                state.held.insert(id.to_owned(), row.clone());
            }
            Ok(Some(row))
        })?;
        let Some(row) = row else { return Ok(None) };
        let pieces = self.verify_hold(&row)?;
        Ok(Some(VerifiedHold { row, pieces }))
    }

    pub(crate) fn commit_group_hold(&self, verified: VerifiedHold, attached: &BTreeMap<Folder, PathBuf>) -> Result<()> {
        let VerifiedHold { row, pieces } = verified;
        let id = &row.deletion.id;
        let hold = self.hold_period();
        // Keep the first hold timestamp across a restart after a rename.
        let ready = self.change(|state| {
            if state.held.get(id) != Some(&row) { return Ok(false); }
            if !self.admits_pending_hold(state, &row, attached) {
                self.settle_interrupted_hold(state, &row);
                return Ok(false);
            }
            self.check_verified_pieces(&row, &pieces)?;
            let saved = state.held.get_mut(id).expect("queued hold");
            saved.hold = Some(if pieces.iter().any(|piece| piece.already_held) { row.hold.unwrap_or(hold) } else { hold });
            Ok(true)
        })?;
        if !ready { return Ok(()); }
        self.change(|state| {
            let Some(current) = state.held.get(id).filter(|current| current.binding == row.binding && current.pending_move).cloned() else { return Ok(()) };
            if !self.admits_pending_hold(state, &current, attached) {
                self.settle_interrupted_hold(state, &current);
                return Ok(());
            }
            self.move_verified_hold(&current, &pieces)?;
            let saved = state.held.get_mut(id).expect("queued delete");
            saved.pending_move = false;
            let item = state.items.get_mut(&row.item_id).expect("admitted item");
            item.available = false;
            item.deleted = true;
            item.linked.clear();
            let latest = state.item_deletes.entry(row.item_id.clone()).or_insert_with(|| row.change.clone());
            if row.change > *latest { *latest = row.change.clone(); }
            state.refresh(None);
            Ok(())
        })
    }

    #[cfg(test)]
    pub(crate) fn finish_held_delete(&self, id: &str, bound: ScopeGeneration, attached: &BTreeMap<Folder, PathBuf>, shares: &[PathBuf]) -> Result<()> {
        if let Some(verified) = self.verify_group_hold(id, bound, attached, shares)? {
            self.commit_group_hold(verified, attached)?;
        }
        Ok(())
    }

    fn verify_hold(&self, row: &HeldItem) -> Result<Vec<VerifiedPiece>> {
        self.verify_hold_files(row, &mut BTreeSet::new())
    }

    fn verify_hold_files(&self, row: &HeldItem, absent: &mut BTreeSet<PathBuf>) -> Result<Vec<VerifiedPiece>> {
        #[cfg(feature = "test-hooks")]
        if row.deletion.circle.is_group() {
            let marker = self.device_dir().join("hold-group-recovery-hash");
            if marker.exists() {
                fs::write(self.device_dir().join("group-recovery-hash-waiting"), b"")?;
                let until = std::time::Instant::now() + std::time::Duration::from_secs(10);
                while marker.exists() {
                    ensure!(std::time::Instant::now() < until, "test recovery hash was not released");
                    std::thread::sleep(std::time::Duration::from_millis(10));
                }
            }
        }
        let mut pieces = Vec::new();
        let mut files: Vec<_> = row.files().filter(|file| row.was_held(file)).collect();
        if row.deletion.circle.is_group() {
            files.sort_by_key(|file| root_install::hold_order(row.item.group_manifest(), file));
        }
        for file in files {
            let keep_original = row.extra_path(file).is_some();
            let original = self.original_path(row, file)?;
            let held = self.held_file(row, file)?;
            let already_held = path_exists(&held)?;
            let key = if already_held {
                ensure!(keep_original || !path_exists(&original)?, "both the original and held file exist");
                verify_file(self.held_anchor(row, file.folder), &held, file)?
            } else if row.local_delete && !keep_original && !path_exists(&original)? {
                absent.insert(original);
                continue;
            } else {
                verify_file(self.piece_anchor(row, file.folder, &original, keep_original), &original, file)?
            };
            pieces.push(VerifiedPiece { original, held, key, already_held, keep_original, folder: file.folder });
        }
        Ok(pieces)
    }

    fn check_verified_pieces(&self, row: &HeldItem, pieces: &[VerifiedPiece]) -> Result<()> {
        for piece in pieces {
            let (anchor, path, unchanged) = if piece.already_held {
                (self.held_anchor(row, piece.folder), &piece.held, piece.keep_original || !path_exists(&piece.original)?)
            } else {
                (self.piece_anchor(row, piece.folder, &piece.original, piece.keep_original), &piece.original, !path_exists(&piece.held)?)
            };
            ensure!(recovery_file_key(anchor, path)? == piece.key && unchanged,
                "recovery file changed during the delete");
        }
        Ok(())
    }

    fn piece_anchor<'a>(&'a self, row: &'a HeldItem, folder: Folder, source: &'a Path, extra: bool) -> &'a Path {
        if extra { source.ancestors().last().expect("absolute dependency path") } else { self.original_anchor(row, folder) }
    }

    fn move_verified_hold(&self, row: &HeldItem, pieces: &[VerifiedPiece]) -> Result<()> {
        self.check_verified_pieces(row, pieces)?;
        for piece in pieces.iter().filter(|piece| !piece.already_held && piece.keep_original)
            .chain(pieces.iter().filter(|piece| !piece.already_held && !piece.keep_original))
        {
            create_path(self.held_anchor(row, piece.folder), piece.held.parent().expect("held parent"))?;
            let anchor = self.piece_anchor(row, piece.folder, &piece.original, piece.keep_original);
            ensure!(recovery_file_key(anchor, &piece.original)? == piece.key && !path_exists(&piece.held)?,
                "recovery file changed during the delete");
            if piece.keep_original {
                retain_dependency(&piece.original, &piece.held)?;
            } else {
                move_durable(&piece.original, &piece.held).context("could not move synced deletion into held storage on this volume")?;
                #[cfg(feature = "test-hooks")]
                if row.deletion.circle.is_group() && self.device_dir().join("fail-group-hold-after-file").exists() {
                    bail!("test: group hold stopped after moving a file");
                }
            }
        }
        Ok(())
    }

    fn restore_root(&self, state: &State, row: &HeldItem, attached: &BTreeMap<String, PathBuf>) -> Option<PathBuf> {
        row.root.clone().filter(|path| {
            let Location::Root { folder, .. } = row.item.location else { return false };
            let link = row.linked_share.as_deref().unwrap_or(folder.name());
            attached.get(link) == Some(path)
                || state.rooted_group_items.contains(&row.item_id) && self.approved_root(state, folder).as_ref() == Some(path)
                || row.deletion.circle.is_group()
                && state.roots.get(&folder).is_some_and(|root| root.standalone && !root.inventory_disabled && &root.path == path)
                && (row.interrupted.is_some()
                    || state.get(row.deletion.circle).is_some_and(|scope| !scope.retired && scope.selected(&row.item_id, &row.item)))
        })
    }

    fn restore_in_place(row: &HeldItem, root: Option<&Path>) -> bool {
        row.interrupted.is_some() && (root.is_some() || row.item.location == Location::Private)
    }

    fn restore_circles(&self, state: &State, restored_id: &ItemId, item: &Item) -> BTreeSet<Circle> {
        if !self.bridge_enabled || !crate::group_serving::serves_kind(item.kind) { return BTreeSet::new(); }
        state.circles.iter().filter(|scope| {
            scope.circle.is_group() && !scope.retired && serving::serves_item(scope, restored_id, item)
        }).map(|scope| scope.circle).collect()
    }

    /// Start with the catalogue item the next scan will update, including its
    /// original selection ID and origin. A new unit gets the scanner's defaults.
    fn linked_scan_item(&self, state: &State, row: &HeldItem, root: &Path, now: u64) -> Option<(ItemId, Item)> {
        let Location::Root { folder, unit } = &row.item.location else { return None };
        let kind = folder.kind()?;
        let mut file = row.item.manifest.files.first()?.clone();
        if !folder.valid(&file.path) || folder.unit(&file.path) != Some(unit)
            || state.roots.get(folder).is_some_and(|r| r.standalone && !r.inventory_disabled && r.path != root)
            || state.retiring_roots.values().any(|old| old.folder == *folder && old.unit == *unit && old.root == root)
            || state.rooted_group_items.iter().any(|id| {
                state.items.get(id).is_some_and(|item| !item.deleted && item.manifest.files.iter().any(|owned|
                    owned.folder == *folder && owned.path == file.path))
                    && !state.group_borrowed_files.get(id).is_some_and(|files| files.contains(&(*folder, file.path.clone())))
            })
            || state.installing.values().any(|install| install.item.manifest.files.iter().any(|f| f.folder == *folder && f.path == file.path))
        {
            return None;
        }
        let (id, mut item) = state.root_scan_items(*folder).rfind(|(known, _, _)| *known == unit)
            .map_or_else(|| (row.item_id.clone(), Item::new_root(kind, *folder, unit)), |(_, id, item)| (id.clone(), item.clone()));
        let mut files: Vec<_> = item.manifest.files.iter().filter(|f| f.folder == *folder && f.path != file.path
            && !f.entry.deleted && root_install::inventory_file(root, f.folder, &f.path)
                .is_ok_and(|path| path.is_file())).cloned().collect();
        file.entry = file.entry.next(&self.me, now.max(row.change.at.saturating_add(1)), file.entry.hash.clone(), file.entry.size, false);
        files.push(file);
        files.sort_by(|a, b| a.path.cmp(&b.path));
        item.available = *folder != Folder::Library || files.iter().any(|f| f.path == *unit);
        item.update_files(files);
        Some((id, item))
    }

    fn linked_restore_circles(&self, state: &State, row: &HeldItem, root: &Path, id: &ItemId, item: &Item) -> BTreeSet<Circle> {
        if !self.bridge_enabled || !state.circles.iter().any(|scope| {
            scope.circle.is_group() && !scope.retired && scope.circle.kind == item.kind && scope.selection.enabled
        }) { return BTreeSet::new(); }
        let file = &row.item.manifest.files[0];
        let Ok(held) = self.held_file(row, file) else { return BTreeSet::new() };
        let mut projected = item.clone();
        projected.restored_locally = false;
        let location = if held.is_file() { held } else { root.join(&file.path) };
        if !fs::symlink_metadata(&location).is_ok_and(|meta| meta.is_file()) { return BTreeSet::new(); }
        self.project_root_item(&mut projected, root, state.package_indexes.as_ref(),
            &packages::package_rejections(state), Some((&file.path, &location)));
        self.restore_circles(state, id, &projected)
    }

    fn restore_projection(&self, state: &State, row: &HeldItem, target: &RestoreTarget, id: &ItemId, item: &Item, now: u64) -> RestoreReply<RestoreProjection> {
        let mut item = item.clone();
        let mut linked = None;
        let circles = if row.deletion.circle.is_group() {
            Self::project_restored_item(state, id, &mut item, &packages::package_rejections(state));
            self.restore_circles(state, id, &item)
        } else if row.linked_share.as_deref().is_some_and(|share| Folder::from_share(share).is_none())
            || row.item.manifest.files.first().is_some_and(|file| {
                file.folder == Folder::Notebooks && file.folder.unit(&file.path).is_none()
            })
        {
            // A custom share or loose legacy notebook file has no Group unit.
            BTreeSet::new()
        } else {
            let root = target.root.as_deref().ok_or("conflict")?;
            let (id, rebuilt) = self.linked_scan_item(state, row, root, now).ok_or("conflict")?;
            let circles = self.linked_restore_circles(state, row, root, &id, &rebuilt);
            linked = Some((id, rebuilt));
            circles
        };
        Ok(RestoreProjection { item, linked, circles })
    }

    fn row_reshares(&self, state: &State, row: &HeldItem, attached: &BTreeMap<String, PathBuf>, rejected: &BTreeSet<String>) -> bool {
        if !self.bridge_enabled { return false; }
        let root = self.restore_root(state, row, attached);
        if !row.deletion.circle.is_group() {
            return root.as_deref().is_some_and(|root| {
                self.linked_scan_item(state, row, root, row.change.at).is_some_and(|(id, item)| {
                    !self.linked_restore_circles(state, row, root, &id, &item).is_empty()
                })
            });
        }
        let in_place = Self::restore_in_place(row, root.as_deref());
        // A detached partial hold is restored under a fresh ID as local inventory.
        if row.interrupted.is_some() && !in_place && row.restoring.is_none() { return false; }
        let target = row.restoring.clone().unwrap_or_else(|| RestoreTarget {
            directory: row.item.directory.clone().unwrap_or_else(|| row.item_id.clone()),
            root, in_place, unit: None, rollback: RestoreRollback::default(),
        });
        let (restored_id, mut item) = Self::restored_item(row, &target);
        Self::project_restored_item(state, &restored_id, &mut item, rejected);
        !self.restore_circles(state, &restored_id, &item).is_empty()
    }

    // Prefer expensive work outside the lock. A busy catalogue gets one
    // locked attempt after a bounded number of invalidated snapshots.
    fn change_recovery<P, T>(
        &self, _phase: &str, mut project: impl FnMut(&State) -> P,
        mut apply: impl FnMut(&mut State, P) -> Result<T>,
    ) -> Result<T> {
        for _ in 0..RECOVERY_SNAPSHOT_TRIES {
            let snapshot = self.state.lock().unwrap().clone();
            let projected = project(&snapshot);
            #[cfg(test)]
            self.disturb_recovery_snapshot(_phase);
            if let Some(outcome) = self.change(|state| {
                if state.generation != snapshot.generation { return Ok(None); }
                apply(state, projected).map(Some)
            })? {
                return Ok(outcome);
            }
        }
        self.change(|state| {
            let projected = project(state);
            apply(state, projected)
        })
    }

    pub(crate) fn recovery_list(&self, include_expired: bool, now: u64, key: Option<&str>, attached: &BTreeMap<String, PathBuf>) -> Value {
        let project = |state: &State| {
            let rejected = packages::package_rejections(state);
            let rows: Vec<_> = state.held.values().filter(|row| {
                !row.pending_move && (include_expired || row.expires_at() > now) && key.is_none_or(|key| row.matches_key(key))
            }).map(|row| (row.change.at, row.row(self.row_reshares(state, row, attached, &rejected)))).collect();
            let held_bytes = state.held.values().map(|row| self.reclaimable_bytes(row, None)).fold(0u64, u64::saturating_add);
            let failed = state.held.values().any(|row| row.retry_at != 0);
            (rows, held_bytes, failed || state.held.values().any(|row| row.pending_move), failed)
        };
        let (mut rows, held_bytes, files_pending, files_failed) = (0..RECOVERY_SNAPSHOT_TRIES).find_map(|_| {
            let state = self.state.lock().unwrap().clone();
            let result = project(&state);
            #[cfg(test)]
            self.disturb_recovery_snapshot("list");
            (self.state.lock().unwrap().generation == state.generation).then_some(result)
        }).unwrap_or_else(|| project(&self.state.lock().unwrap()));
        let key_holds = self.held_keys.lock().unwrap();
        rows.extend(key_holds.iter().flat_map(|holds| &holds.entries).filter_map(|(id, row)| {
            let recovery_key = format!("api_key:{id}");
            (row.ready && (include_expired || row.hold.expires_at > now)
                && key.is_none_or(|key| key == recovery_key || key == id)).then(|| (row.hold.at, json!({
                    "id": id, "key": recovery_key, "kind": "API key", "title": row.name, "private": false,
                    "parent": null, "entryCount": null, "deletedAt": row.hold.at, "heldAt": row.hold.at,
                    "expiresAt": row.hold.expires_at, "bytes": 0, "announced": row.ready, "reshares": false,
                })))
        }));
        rows.sort_by_key(|(at, _)| std::cmp::Reverse(*at));
        json!({"items":rows.into_iter().map(|(_, row)| row).collect::<Vec<_>>(), "held_bytes":held_bytes,
            "files_pending":files_pending, "files_failed":files_failed})
    }

    pub(crate) fn prepare_key_hold(&self, id: &str, name: &str, at: u64, days: u64) -> Result<()> {
        ensure!([7, 30, 90].contains(&days), "invalid recovery retention");
        self.change_key_holds(|keys| {
            keys.entry(id.to_owned()).or_insert_with(|| HeldKey {
                name: name.to_owned(), hold: HoldPeriod { at, expires_at: at + days * DAY_MS }, ready: false,
            });
        })
    }

    pub(crate) fn commit_key_hold(&self, id: &str) -> Result<Option<(String, bool)>> {
        self.change_key_holds(|keys| keys.get_mut(id).map(|row| {
            let announce = !row.ready;
            row.ready = true;
            (row.name.clone(), announce)
        }))
    }

    pub(crate) fn remove_key_hold(&self, id: &str) -> Result<bool> {
        self.change_key_holds(|keys| keys.remove(id).is_some())
    }

    pub(crate) fn key_hold_ids(&self) -> Result<Vec<String>> {
        let keys = self.held_keys.lock().unwrap();
        Ok(keys.as_ref().context("API key recovery unavailable")?.entries.keys().cloned().collect())
    }

    fn change_key_holds<T>(&self, change: impl FnOnce(&mut BTreeMap<String, HeldKey>) -> T) -> Result<T> {
        let mut keys = self.held_keys.lock().unwrap();
        let current = keys.as_mut().context("API key recovery unavailable")?;
        let mut next = current.clone();
        let result = change(&mut next.entries);
        if *current != next {
            super::create_catalogue_dir(&self.private)?;
            super::replace_catalogue(&self.private.join(KEY_HOLDS), &serde_json::to_vec(&next.entries)?)?;
            *current = next;
        }
        Ok(result)
    }

    fn reclaimable_bytes(&self, row: &HeldItem, volume: Option<&Path>) -> u64 {
        row.files().filter(|file| row.was_held(file)).filter_map(|file| {
            let path = self.held_file(row, file).ok()?;
            if volume.is_some_and(|volume| !crate::space::same_volume(&path, volume)) { return None; }
            check_file_parents(self.held_anchor(row, file.folder), &path).ok()?;
            let metadata = fs::symlink_metadata(path).ok()?;
            if !metadata.is_file() { return None; }
            #[cfg(unix)]
            {
                use std::os::unix::fs::MetadataExt;
                if metadata.nlink() != 1 { return None; }
            }
            #[cfg(not(unix))]
            if row.extra_path(file).is_some_and(|original| original.exists()) { return None; }
            Some(metadata.len())
        }).fold(0u64, u64::saturating_add)
    }

    pub(crate) fn held_expiry_due(&self, now: u64) -> bool {
        self.state.lock().unwrap().held.values().any(|row| {
            !row.pending_move && row.purge_due(now)
        })
    }

    pub(super) fn finish_interrupted_holds(&self) -> Result<()> {
        self.change(|state| {
            let local: Vec<_> = state.held.values().filter(|row| row.pending_move && row.local_delete).cloned().collect();
            for row in local {
                self.settle_interrupted_hold(state, &row);
            }
            state.held.retain(|_, row| {
                if !row.pending_move || row.deletion.circle.is_group() { return true; }
                let Some(file) = row.item.manifest.files.first() else { return false; };
                if self.held_file(row, file).is_ok_and(|path| recovery_file_key(self.held_anchor(row, file.folder), &path).is_ok()) {
                    row.pending_move = false;
                    return true;
                }
                self.held_directory(row).exists()
                    && self.held_file(row, file).is_ok_and(|path| path.exists())
            });
            Ok(())
        })
    }

    pub(crate) fn hold_linked_file(&self, share: (&str, &Path), file: ManifestFile, delete: &Entry, actor: DeleteActor, shares: &BTreeMap<String, PathBuf>, private: bool) -> Result<AppliedDeletion> {
        let (share_id, root) = share;
        let folder = file.folder;
        let kind = folder.kind().unwrap_or(Kind::Library);
        let unit = folder.unit(&file.path).unwrap_or(&file.path).to_owned();
        let change = ChangeStamp { at: delete.ver.at, author: delete.ver.by.clone() };
        let id = format!("linked-{}", Hash::new(serde_json::to_vec(&(share_id, &file.path, &delete.ver))?).to_hex());
        let item_id = ItemId(id.clone());
        let publication = Publication { publisher: change.author.clone(), item_id: item_id.0.clone() };
        let mut row = HeldItem {
            item_id: item_id.clone(), item: Item {
                kind, origin: Origin::Linked,
                manifest: Manifest { version: 1, files: vec![file], dependencies: BTreeSet::new() }, projection: None, index_rejected: false,
                location: Location::Root { folder, unit },
                available: true, deleted: false, automatic: false, restored_locally: false, released_restore_circles: BTreeSet::new(),
                restored_linked_files: BTreeMap::new(),
                linked: BTreeSet::new(), incoming: false,
                directory: None, group_version: None, seen: BTreeMap::new(),
            },
            publication: publication.clone(),
            // The legacy linked record carries its original time but no retention setting.
            deletion: Deletion { id: id.clone(), circle: Circle::linked(kind), expires_at: fixed_deadline(change.at, None), target: publication },
            change, actor, root: Some(root.to_owned()), dependencies: BTreeMap::new(),
            linked_share: Some(share_id.to_owned()), linked_delete: Some(delete.clone()),
            pending_move: true, local_delete: false, binding: None, member_since: None, storage: None, hold: None,
            other_roots: BTreeMap::new(), other_storage: BTreeMap::new(), borrowed: BTreeSet::new(),
            interrupted: None, announced: false,
            private, ties: LocalTies::default(),
            retry_at: 0, retry_delay: 0, move_failures: 0, restoring: None,
        };
        self.change(|state| {
            if let Some(saved) = state.held.get(&id) {
                row = saved.clone();
                ensure!(row.root.as_deref() == Some(root), "linked deletion belongs to a different shared root");
                return Ok(());
            }
            row.storage = Some(self.storage_for(Some(root), state.roots.values().map(|root| root.path.clone()).chain(shares.values().cloned()))?);
            if folder.kind().is_some() {
                row.ties = self.capture_local_ties(&row, shares.get("indexes").map(PathBuf::as_path));
            }
            state.held.insert(id.clone(), row.clone());
            Ok(())
        })?;
        if !row.pending_move { return Ok(AppliedDeletion(row)); }
        let pieces = self.verify_hold(&row)?;
        let hold = self.hold_period();
        if row.hold.is_none() || pieces.iter().all(|piece| !piece.already_held) {
            row.hold = Some(hold);
            self.change(|state| {
                state.held.get_mut(&id).expect("saved linked hold").hold = Some(hold);
                Ok(())
            })?;
        }
        self.move_verified_hold(&row, &pieces)?;
        self.change(|state| {
            state.held.get_mut(&id).expect("saved linked hold").pending_move = false;
            let held = &row.item.manifest.files[0];
            let known = state.root_scan_items(folder)
                .rfind(|(unit, _, item)| state.roots.get(&folder).is_some_and(|known_root| known_root.path == root)
                    && folder.unit(&held.path) == Some(*unit) && item.manifest.files.iter().any(|file| file.path == held.path))
                .map(|(_, id, _)| id.clone());
            if let Some(id) = known {
                let item = state.items.get_mut(&id).expect("known linked item");
                item.available = false;
                item.linked.clear();
                state.refresh(None);
            }
            Ok(())
        })?;
        row.pending_move = false;
        Ok(AppliedDeletion(row))
    }

    fn restored_item(row: &HeldItem, target: &RestoreTarget) -> (ItemId, Item) {
        let mut item = row.item.clone();
        let circle = row.deletion.circle;
        let detached_partial = row.interrupted.is_some() && !target.in_place;
        let restored_id = if detached_partial { target.directory.clone() } else { row.item_id.clone() };
        item.manifest.files = row.primary_files().cloned().collect();
        if target.root.is_none() {
            item.location = Location::Private;
            item.directory = Some(target.directory.clone());
            item.projection = None;
            item.manifest.files.retain(|file| !row.borrowed.contains(&(file.folder, file.path.clone())));
            item.manifest.files.extend(row.extra_files().filter(|file| row.was_held(file)).cloned());
            item.manifest.files.sort_by(|a, b| (a.folder, &a.path).cmp(&(b.folder, &b.path)));
        }
        item.available = true;
        item.deleted = false;
        item.incoming = false;
        item.restored_locally = false;
        item.released_restore_circles.clear();
        item.linked.clear();
        item.group_version = None;
        if detached_partial {
            // The other pieces still belong to the detached folder. Recover the
            // held files as local inventory without publishing an incomplete revision.
            item.manifest.files.retain(|file| row.was_held(file));
            item.origin = Origin::Local;
            item.automatic = false;
        } else if circle.is_group() && !row.local_delete {
            item.automatic &= !matches!(row.item.origin, Origin::Linked);
            item.origin = Origin::Group(GroupPublication { circle, publisher: row.publication.publisher.clone(), item: row.publication.item_id.clone() });
        }
        if circle.is_group() {
            item.manifest.project_dependencies();
        }
        item.manifest.version = item.manifest.version.saturating_add(1);
        if let Some(projection) = &mut item.projection {
            projection.version = projection.version.saturating_add(1);
        }
        (restored_id, item)
    }

    fn project_restored_item(state: &State, id: &ItemId, item: &mut Item, rejected: &BTreeSet<String>) {
        let paths = state.root_component_paths.get(id);
        item.manifest.project_dependencies_at(paths);
        item.index_rejected = packages::manifest_rejected_at(item.group_manifest(), rejected, paths);
    }

    fn restore_anchor<'a>(&'a self, row: &'a HeldItem, target: &RestoreTarget, folder: Folder) -> &'a Path {
        target.root.as_ref().and_then(|_| row.root_for(folder)).unwrap_or_else(|| self.device_dir())
    }

    fn restore_file_plan(&self, row: &HeldItem, target: &RestoreTarget, item: &mut Item) -> Result<RestoreReply<RestoreFiles>> {
        let mut plan = RestoreFiles {
            moves: Vec::new(), already_moved: Vec::new(), copies: Vec::new(), preserved: BTreeMap::new(),
        };
        if target.root.is_some() {
            for file in row.extra_files().filter(|file| row.was_held(file)) {
                let path = row.extra_path(file).expect("recorded dependency");
                let anchor = path.ancestors().last().expect("absolute dependency path");
                if !restore_parents_usable(anchor, path) { return Ok(Err("conflict")); }
                if path_exists(path)? {
                    let Ok(key) = verify_file(anchor, path, file) else { return Ok(Err("conflict")) };
                    plan.preserved.insert(path.to_owned(), (key, anchor.to_owned()));
                } else {
                    let held = self.held_file(row, file)?;
                    let Ok(key) = verify_file(self.held_anchor(row, file.folder), &held, file) else { return Ok(Err("missing_files")) };
                    plan.copies.push((packages::published_last(file.folder, &file.path),
                        RestoreMove { from: held, to: path.to_owned(), key, folder: file.folder }));
                }
            }
        }
        let mut files = std::mem::take(&mut item.manifest.files);
        if row.deletion.circle.is_group() {
            files.sort_by_key(|file| root_install::recovery_order(&row.item.manifest, file));
        }
        for mut file in files {
            let anchor = self.restore_anchor(row, target, file.folder);
            let from = self.held_file(row, &file)?;
            let Some(to) = self.restore_destination(row, &file, target) else { return Ok(Err("missing_files")) };
            let folder = file.folder;
            if !restore_parents_usable(anchor, &to) { return Ok(Err("conflict")); }
            if row.borrowed.contains(&(folder, file.path.clone())) {
                if target.root.is_none() { continue; }
                let Ok(key) = verify_file(anchor, &to, &file) else { return Ok(Err("conflict")) };
                plan.preserved.insert(to, (key, anchor.to_owned()));
            } else if !row.was_held(&file) {
                // The interrupted hold owns only the moved pieces.
                if !path_exists(&to)? { continue; }
                let key = recovery_file_key(anchor, &to)?;
                file.entry.hash = hash_file(&to)?;
                file.entry.size = key.size;
                plan.preserved.insert(to, (key, anchor.to_owned()));
            } else if path_exists(&from)? {
                if path_exists(&to)? { return Ok(Err("conflict")); }
                let Ok(key) = verify_file(self.held_anchor(row, folder), &from, &file) else { return Ok(Err("missing_files")) };
                plan.moves.push(RestoreMove { from, to, key, folder });
            } else {
                if row.restoring.is_none() { return Ok(Err("missing_files")); }
                let Ok(key) = verify_file(anchor, &to, &file) else { return Ok(Err("missing_files")) };
                plan.already_moved.push(RestoreMove { from, to, key, folder });
            }
            item.manifest.files.push(file);
        }
        plan.copies.sort_by_key(|(last, _)| *last);
        Ok(Ok(plan))
    }

    fn save_restore_target(&self, row: &HeldItem, target: &RestoreTarget) -> Result<()> {
        self.change(|state| {
            state.held.get_mut(&row.deletion.id).context("missing restore hold")?.restoring = Some(target.clone());
            Ok(())
        })
    }

    fn create_restore_parents(&self, row: &HeldItem, target: &mut RestoreTarget, anchor: &Path, path: &Path) -> Result<()> {
        create_path_recording(anchor, path.parent().expect("restore parent"), &mut |dir, planned| {
            if planned {
                if !target.rollback.directories.iter().any(|known| known == dir) {
                    target.rollback.directories.push(dir.to_owned());
                }
            } else {
                target.rollback.directories.retain(|known| known != dir);
            }
            self.save_restore_target(row, target)
        })
    }

    fn apply_restore_files(&self, row: &HeldItem, target: &mut RestoreTarget, plan: RestoreFiles) -> Result<RestoreReply<()>> {
        for (path, (key, anchor)) in &plan.preserved {
            ensure!(recovery_file_key(anchor, path)? == *key, "an unmoved file changed during restore");
        }
        for (_, RestoreMove { from, to, key, folder }) in plan.copies {
            let anchor = to.ancestors().last().expect("absolute dependency path");
            ensure!(recovery_file_key(self.held_anchor(row, folder), &from)? == key,
                "held dependency changed during restore");
            self.create_restore_parents(row, target, anchor, &to)?;
            retain_dependency_recording(&from, &to, |source| {
                let root = if source == from { self.held_anchor(row, folder) } else { anchor };
                let key = recovery_file_key(root, source)?;
                target.rollback.copies.retain(|copy| copy.path != to);
                target.rollback.copies.push(RestoreCopy { path: to.clone(), key });
                self.save_restore_target(row, target)
            })?;
            #[cfg(test)]
            ensure!(!self.device_dir().join("fail-after-restore-copy").exists(), "test: restore stopped after copying a dependency");
        }
        for RestoreMove { from, to, key, folder } in plan.moves {
            let anchor = self.restore_anchor(row, target, folder);
            self.create_restore_parents(row, target, anchor, &to)?;
            if path_exists(&to)? { return Ok(Err("conflict")); }
            ensure!(recovery_file_key(self.held_anchor(row, folder), &from)? == key, "held file changed during restore");
            move_durable(&from, &to).context("could not restore held file on this volume")?;
        }
        Ok(Ok(()))
    }

    fn catalogued_dependency_paths(&self, state: &State) -> BTreeSet<PathBuf> {
        state.items.iter().flat_map(|(id, item)| {
            item.manifest.files.iter().filter_map(|file| self.catalogued_file_path(state, id, item, file.folder, &file.path))
                .chain(item.projection.iter().flat_map(|manifest| &manifest.files)
                    .filter_map(|file| self.projection_location(state, item, file)))
        }).collect()
    }

    fn resume_restore_rollback(&self, id: &str, now: u64, purging: bool) -> Result<Option<Value>> {
        let rollback = self.change(|state| {
            let Some(row) = state.held.get(id) else { return Ok(Rollback::Complete) };
            let Some(target) = row.restoring.as_ref().filter(|t| t.rollback.pending) else { return Ok(Rollback::Complete) };
            let catalogued = if target.rollback.copies.is_empty() { BTreeSet::new() } else {
                self.catalogued_dependency_paths(state)
            };
            let move_pending = |RestoreMove { from, to, key, folder }: &RestoreMove| {
                let held_anchor = self.held_anchor(row, *folder);
                let live_anchor = self.restore_anchor(row, target, *folder);
                Ok::<_, anyhow::Error>(if path_exists(from)? {
                    (!path_exists(to)? && recovery_file_key(held_anchor, from).is_ok_and(|found| found == *key)).then_some(false)
                } else {
                    (check_file_parents(held_anchor, from).is_ok()
                        && recovery_file_key(live_anchor, to).is_ok_and(|found| found == *key)).then_some(true)
                })
            };
            // Check every destination before undoing anything. A mismatch
            // leaves the restored files in place for local recovery.
            for moved in &target.rollback.moves {
                if move_pending(moved)?.is_none() { return Ok(Rollback::Blocked); }
            }
            for RestoreCopy { path, key } in &target.rollback.copies {
                if catalogued.contains(path) || !path_exists(path)? { continue; }
                let anchor = path.ancestors().last().expect("absolute dependency path");
                if !recovery_file_key(anchor, path).is_ok_and(|found| found == *key) {
                    return Ok(Rollback::Blocked);
                }
            }
            for moved in target.rollback.moves.iter().rev() {
                match move_pending(moved)? {
                    Some(false) => continue,
                    Some(true) => {}
                    None => return Ok(Rollback::Blocked),
                }
                #[cfg(test)]
                if self.device_dir().join("fail-restore-rollback-second-file").exists() && moved.to.ends_with("first.gguf") {
                    bail!("test: restore rollback stopped after its first file");
                }
                match root_install::rename_unit(&moved.to, &moved.from, false) {
                    Ok(()) => {}
                    Err(error) if matches!(error.kind(), ErrorKind::AlreadyExists | ErrorKind::Unsupported) => return Ok(Rollback::Blocked),
                    Err(error) => return Err(error).context("could not put restored file back on hold"),
                }
                sync_directory(moved.to.parent().context("no restore source directory")?)?;
                sync_directory(moved.from.parent().context("no held destination directory")?)?;
            }
            for RestoreCopy { path, key } in target.rollback.copies.iter().rev() {
                if catalogued.contains(path) || !path_exists(path)? { continue; }
                let anchor = path.ancestors().last().expect("absolute dependency path");
                if !recovery_file_key(anchor, path).is_ok_and(|found| found == *key) {
                    return Ok(Rollback::Blocked);
                }
                fs::remove_file(path)?;
                sync_directory(path.parent().expect("dependency parent"))?;
            }
            for dir in target.rollback.directories.iter().rev() {
                if !path_exists(dir)? { continue; }
                check_file_parents(dir.ancestors().last().expect("absolute restore directory"), dir)?;
                match fs::remove_dir(dir) {
                    Ok(()) => sync_directory(dir.parent().expect("restore parent"))?,
                    Err(error) if matches!(error.kind(), ErrorKind::NotFound | ErrorKind::DirectoryNotEmpty) => {}
                    Err(error) => return Err(error.into()),
                }
            }
            state.held.get_mut(id).expect("known hold").restoring = None;
            Ok(Rollback::Complete)
        });
        match rollback {
            Ok(Rollback::Complete) => Ok(None),
            Ok(Rollback::Blocked) => self.abandon_restore_rollback(id, now),
            Err(_) if purging => self.abandon_restore_rollback(id, now),
            Err(error) => Err(error),
        }
    }

    fn abandon_restore_rollback(&self, id: &str, now: u64) -> Result<Option<Value>> {
        let outcome = self.change_recovery("abandon", |snapshot| -> Result<_> {
            let Some(row) = snapshot.held.get(id) else { return Ok(None) };
            let Some(target) = row.restoring.as_ref().filter(|target| target.rollback.pending) else { return Ok(None) };
            #[cfg(test)]
            ensure!(!self.device_dir().join("fail-abandon-restore").exists(), "test: abandonment failed");
            let linked = (!row.deletion.circle.is_group()).then(|| target.root.as_deref()
                .and_then(|root| self.linked_scan_item(snapshot, row, root, now))).flatten();
            let rebuilt_linked = linked.is_some();
            let (restored_id, mut item) = linked.unwrap_or_else(|| Self::restored_item(row, target));
            let restored_at = now.max(row.change.at.saturating_add(1));
            item.seen.clear();
            item.manifest.files.retain_mut(|file| {
                let Some(path) = self.restore_destination(row, file, target) else { return false };
                let anchor = self.restore_anchor(row, target, file.folder);
                let Ok(key) = recovery_file_key(anchor, &path) else { return false };
                let Ok(hash) = hash_file(&path) else { return false };
                if !recovery_file_key(anchor, &path).is_ok_and(|found| found == key) { return false; }
                file.entry = file.entry.next(&self.me, restored_at, hash, key.size, false);
                true
            });
            item.available = !item.manifest.files.is_empty();
            item.restored_locally = true;
            item.released_restore_circles.clear();
            item.projection = None;
            if let (Some(to), Location::Root { unit, .. }) = (&target.unit, &mut item.location) {
                root_install::rebase_manifest(&mut item.manifest, &mut item.seen, unit, to)?;
                unit.clone_from(to);
            }
            Self::project_restored_item(snapshot, &restored_id, &mut item, &packages::package_rejections(snapshot));
            let remaining: BTreeSet<_> = row.files().filter(|file| row.was_held(file)).filter_map(|file| {
                let held = self.held_file(row, file).ok()?;
                (!matches!(fs::symlink_metadata(held), Err(error) if error.kind() == ErrorKind::NotFound))
                    .then(|| (file.folder, file.path.clone()))
            }).collect();
            // Known held bytes remain eligible for ordinary purge. An
            // unexpected occupant keeps the directory out of automatic cleanup.
            let occupied = target.rollback.moves.iter().any(|moved| {
                path_exists(&moved.from).unwrap_or(true) && (path_exists(&moved.to).unwrap_or(true)
                    || !recovery_file_key(self.held_anchor(row, moved.folder), &moved.from)
                        .is_ok_and(|key| key == moved.key))
            });
            Ok(Some((row.clone(), restored_id, item, rebuilt_linked, remaining, occupied)))
        }, |state, prepared| {
            let Some((row, restored_id, item, rebuilt_linked, remaining, occupied)) = prepared? else { return Ok(None) };
            let target = row.restoring.as_ref().expect("rollback target");
            if row.deletion.circle.is_group() {
                let rooted = target.root.is_some() && matches!(item.origin, Origin::Group(_));
                Self::commit_restored_group(state, &row, &restored_id, item, rooted, row.interrupted.is_some() && !target.in_place);
            } else if rebuilt_linked {
                Self::commit_restored_linked(state, &row, restored_id.clone(), item, BTreeSet::new());
            }
            let clean = remaining.is_empty() && !occupied;
            if !remaining.is_empty() && !occupied {
                let held = state.held.get_mut(id).expect("known hold");
                held.interrupted = Some(remaining);
                held.restoring = None;
                held.retry_at = 0;
                held.retry_delay = 0;
            } else {
                state.held.remove(id);
            }
            state.refresh(None);
            let mut reply = json!({"ok":true,"itemId":restored_id,"ties":row.ties,
                "restored_locally":true,"rollback_abandoned":true});
            if occupied { reply["files_retained"] = json!(true); }
            Ok(Some((reply, clean.then_some(row))))
        })?;
        let Some((reply, clean)) = outcome else { return Ok(None) };
        if let Some(row) = clean {
            for directory in self.held_directories(&row) {
                let _ = fs::remove_dir_all(directory);
            }
        }
        Ok(Some(reply))
    }

    fn drop_failed_rollback_hold(&self, id: &str) -> Result<()> {
        self.change(|state| {
            if !state.held.get(id).and_then(|row| row.restoring.as_ref()).is_some_and(|target| target.rollback.pending) {
                return Ok(());
            }
            let row = state.held.remove(id).expect("pending rollback hold");
            let target = row.restoring.expect("pending rollback target");
            if target.root.is_none() {
                // Startup prunes untracked private restore directories.
                state.abandoned_restore_dirs.insert(target.directory.clone());
            } else if let Location::Root { folder, unit } = &row.item.location {
                if let Some(kind) = folder.kind() {
                    let unit = target.unit.as_ref().unwrap_or(unit);
                    let known = state.root_scan_items(*folder).rfind(|(name, _, _)| *name == unit)
                        .map(|(_, id, _)| id.clone());
                    let id = known.unwrap_or_else(|| {
                        let mut item = Item::new_root(kind, *folder, unit);
                        item.available = false;
                        state.items.insert(row.item_id.clone(), item);
                        state.rooted_group_items.remove(&row.item_id);
                        row.item_id
                    });
                    let item = state.items.get_mut(&id).expect("local restore item");
                    item.restored_locally = true;
                    item.released_restore_circles.clear();
                }
            }
            state.refresh(None);
            Ok(())
        })
    }

    pub(crate) fn restore_held(&self, key: &str, now: u64, attached: &BTreeMap<String, PathBuf>, reshare: bool) -> Result<Value> {
        self.restore_held_before_commit(key, now, attached, reshare, || {})
    }

    pub(crate) fn held_recovery_key(&self, key: &str) -> Option<String> {
        self.state.lock().unwrap().held.get(bare_recovery_id(key)).filter(|row| row.matches_key(key)).map(HeldItem::key)
    }

    fn restore_target(
        &self, state: &State, row: &HeldItem, now: u64, attached: &BTreeMap<String, PathBuf>, directory: &ItemId,
    ) -> Result<RestoreReply<RestoreTarget>> {
        if row.restoring.is_none() && row.expires_at() <= now { return Ok(Err("expired")); }
        if row.pending_move { return Ok(Err("pending")); }
        if state.installing.contains_key(&row.item_id) {
            return Ok(Err(if row.deletion.circle.is_group() { "pending" } else { "conflict" }));
        }
        let projected = state.rooted_group_items.contains(&row.item_id);
        let occupied = row.restoring.is_none() && row.root.is_some() && row.primary_files().filter(|file| row.was_held(file)).any(|file| {
            self.original_path(row, file).is_ok_and(|p| fs::symlink_metadata(p).is_ok())
        });
        if state.items.get(&row.item_id).is_some_and(|item| (item.available || !item.deleted)
            && !Self::same_interrupted_installation(item, row)) || occupied && (!projected || row.interrupted.is_some())
        {
            return Ok(Err("conflict"));
        }
        let root = self.restore_root(state, row, attached);
        if root.is_none() && (projected && row.root.is_some() || !row.deletion.circle.is_group()) {
            return Ok(Err("conflict"));
        }
        if root.is_some() && row.other_roots.iter().any(|(folder, path)| {
            attached.get(folder.name()) != Some(path) && self.approved_root(state, *folder).as_ref() != Some(path)
        }) {
            return Ok(Err("conflict"));
        }
        if let Some(target) = &row.restoring {
            return Ok(if target.root.is_some() && target.root != root { Err("conflict") } else { Ok(target.clone()) });
        }
        let in_place = Self::restore_in_place(row, root.as_deref());
        if root.is_none() && !in_place && self.held_directories(row).iter().any(|dir| !crate::space::same_volume(dir, self.device_dir())) {
            return Ok(Err("conflict"));
        }
        let directory = if root.is_none() && in_place {
            row.item.directory.clone().unwrap_or_else(|| row.item_id.clone())
        } else {
            directory.clone()
        };
        let unit = if let (true, Some(root), Location::Root { folder, unit }) = (projected && !in_place, &root, &row.item.location) {
            if matches!(folder, Folder::Maps | Folder::Regions) {
                if occupied { return Ok(Err("conflict")); }
                None
            } else {
                let empty = !occupied && !root_install::unit_occupied(root, unit)?;
                let candidate = root_install::unused_unit(state, &row.item_id, *folder, root, unit, empty)?;
                (candidate != *unit).then_some(candidate)
            }
        } else {
            None
        };
        Ok(Ok(RestoreTarget { directory, root, in_place, unit, rollback: RestoreRollback::default() }))
    }

    fn restore_held_before_commit(&self, key: &str, now: u64, attached: &BTreeMap<String, PathBuf>, reshare: bool, before_commit: impl FnOnce()) -> Result<Value> {
        let id = bare_recovery_id(key);
        let proof_required = || json!({"ok":false,"error":"proof_required","reshares":true});
        let rollback_failed = || json!({"ok":false,"error":"rollback_failed"});
        let roll_back = |reason| {
            match self.resume_restore_rollback(id, now, false) {
                Ok(Some(reply)) => reply,
                Ok(None) if reason == "proof_required" => proof_required(),
                Ok(None) => json!({"ok":false,"reason":reason}),
                Err(_) => rollback_failed(),
            }
        };
        let rollback_pending = self.state.lock().unwrap().held.get(id).is_some_and(|row|
            row.matches_key(key) && row.restoring.as_ref().is_some_and(|target| target.rollback.pending));
        if rollback_pending {
            match self.resume_restore_rollback(id, now, false) {
                Ok(Some(reply)) => return Ok(reply),
                Ok(None) => {}
                Err(_) => return Ok(rollback_failed()),
            }
        }
        let directory = ItemId(format!("{RESTORE_DIRECTORY}{}", token()));
        let (row, mut target) = {
            let state = self.state.lock().unwrap();
            let Some(row) = state.held.get(id).filter(|row| row.matches_key(key)) else {
                return Ok(json!({"ok":false,"reason":"missing"}));
            };
            match self.restore_target(&state, row, now, attached, &directory)? {
                Ok(target) => (row.clone(), target),
                Err(reason) => return Ok(json!({"ok":false,"reason":reason})),
            }
        };
        let (restored_id, mut item) = Self::restored_item(&row, &target);
        // Hashing can take a while. Check the held row and destination plan
        // again after the file checks, under the lock that reserves the target.
        let files = match self.restore_file_plan(&row, &target, &mut item)? {
            Ok(files) => files,
            Err(reason) => return Ok(json!({"ok":false,"reason":reason})),
        };
        let planned_target = target.clone();
        let plan = self.change_recovery(
            "plan",
            |state| self.restore_projection(state, &row, &planned_target, &restored_id, &item, now),
            |state, projection| {
                if state.held.get(id) != Some(&row) || self.restore_target(state, &row, now, attached, &directory)? != Ok(planned_target.clone()) {
                    return Ok(Err("conflict"));
                }
                let projection = match projection {
                    Ok(projection) => projection,
                    Err(reason) => return Ok(Err(reason)),
                };
                if !reshare && !projection.circles.is_empty() {
                    if row.restoring.is_some() && (!target.rollback.is_empty() || !files.already_moved.is_empty()) {
                        for moved in &files.already_moved { target.rollback.remember_move(moved.clone()); }
                        target.rollback.pending = true;
                        state.held.get_mut(id).expect("known hold").restoring = Some(target.clone());
                        return Ok(Err("rollback"));
                    }
                    return Ok(Err("proof_required"));
                }
                for moved in files.moves.iter().chain(&files.already_moved) {
                    target.rollback.remember_move(moved.clone());
                }
                state.held.get_mut(id).expect("known hold").restoring = Some(target.clone());
                Ok(Ok(()))
            },
        )?;
        match plan {
            Ok(()) => {},
            Err("proof_required") => return Ok(proof_required()),
            Err("rollback") => return Ok(roll_back("proof_required")),
            Err(reason) => return Ok(json!({"ok":false,"reason":reason})),
        }
        let circle = row.deletion.circle;
        let detached_partial = row.interrupted.is_some() && !target.in_place;
        let rooted_group = circle.is_group() && target.root.is_some() && matches!(item.origin, Origin::Group(_));
        let at = now.max(row.change.at.saturating_add(1));
        if let Err(reason) = self.apply_restore_files(&row, &mut target, files)? {
            return Ok(json!({"ok":false,"reason":reason}));
        }
        for file in &mut item.manifest.files {
            let path = self.restore_destination(&row, file, &target).context("invalid restore destination")?;
            let key = if rooted_group {
                rooted_file_key(&regular_file(&path)?)
            } else {
                file_key(&path)?
            };
            item.seen.entry(file.folder).or_default().insert(file.path.clone(), key);
            file.entry = file.entry.next(&self.me, at, file.entry.hash.clone(), file.entry.size, false);
        }
        if let (Some(to), Location::Root { unit, .. }) = (&target.unit, &mut item.location) {
            root_install::rebase_manifest(&mut item.manifest, &mut item.seen, unit, to)?;
            unit.clone_from(to);
        }
        item.manifest.files.sort_by(|a, b| (a.folder, &a.path).cmp(&(b.folder, &b.path)));
        #[cfg(feature = "test-hooks")]
        if self.device_dir().join("fail-group-root-restore").exists() {
            bail!("test: group restore stopped after moving files");
        }
        before_commit();
        let restored_locally = !reshare || !self.bridge_enabled;
        let committed = self.change_recovery(
            "commit",
            |state| self.restore_projection(state, &row, &target, &restored_id, &item, now),
            |state, projection| {
                ensure!(state.held.get(id).and_then(|held| held.restoring.as_ref()) == Some(&target),
                    "restore target changed before commit");
                // Persist the decision before touching any of the files. A
                // retry can finish it even if selection or the process changes.
                let mut rollback = |reason| {
                    state.held.get_mut(id).expect("known hold").restoring.as_mut()
                        .expect("restore target").rollback.pending = true;
                    Ok(RestoreCommit::RollBack(reason))
                };
                let RestoreProjection { mut item, linked, circles } = match projection {
                    Ok(projection) => projection,
                    Err(reason) => return rollback(reason),
                };
                if !reshare && !circles.is_empty() { return rollback("proof_required"); }
                if circle.is_group() {
                    item.restored_locally = true;
                    item.released_restore_circles = circles;
                    Self::commit_restored_group(state, &row, &restored_id, item, rooted_group, detached_partial);
                } else if let Some((id, item)) = linked {
                    Self::commit_restored_linked(state, &row, id, item, circles);
                }
                state.refresh(None);
                state.held.remove(id);
                Ok(RestoreCommit::Restored)
            },
        )?;
        if let RestoreCommit::RollBack(reason) = committed {
            return Ok(roll_back(reason));
        }
        for directory in self.held_directories(&row) {
            let _ = fs::remove_dir_all(directory);
        }
        let mut reply = json!({"ok":true,"itemId":restored_id,"ties":row.ties});
        if restored_locally { reply["restored_locally"] = json!(true); }
        Ok(reply)
    }

    #[cfg(test)]
    fn disturb_recovery_snapshot(&self, phase: &str) {
        let marker = self.device_dir().join(format!("stale-recovery-{phase}"));
        let tries = fs::read_to_string(&marker).ok().and_then(|s| s.parse::<u8>().ok()).unwrap_or(0);
        if tries != 0 {
            fs::write(marker, (tries - 1).to_string()).unwrap();
            self.state.lock().unwrap().generation += 1;
        }
    }

    fn commit_restored_group(state: &mut State, row: &HeldItem, id: &ItemId, item: Item, rooted: bool, detached_partial: bool) {
        state.items.insert(id.clone(), item);
        state.root_issues.remove(id);
        if rooted {
            state.rooted_group_items.insert(id.clone());
        } else {
            state.rooted_group_items.remove(id);
        }
        if !detached_partial {
            for scope in &mut state.circles {
                if row.local_delete {
                    scope.serving.clear_delete(&row.item_id, Some(&row.change));
                } else if scope.circle == row.deletion.circle {
                    scope.serving.clear_delete(&row.item_id, None);
                }
            }
        }
    }

    fn commit_restored_linked(state: &mut State, row: &HeldItem, id: ItemId, mut item: Item, circles: BTreeSet<Circle>) {
        // Preserve the ID and local-only flag. The next scan supplies the
        // final manifest before this unit can serve anything.
        item.restored_locally = true;
        item.released_restore_circles = circles;
        item.available = false;
        let file = &row.item.manifest.files[0];
        if let Some(live) = item.manifest.files.iter().find(|live| live.path == file.path) {
            item.restored_linked_files.insert(file.path.clone(), live.entry.hash.clone());
        }
        state.items.insert(id, item);
    }

    pub(crate) fn purge_held(&self, key: Option<&str>, now: u64, expired_only: bool) -> Result<Value> {
        self.purge_held_policy(key, now, expired_only, None)
    }

    pub(crate) fn expire_held_for_space(
        &self,
        need: u64,
        volume: &Path,
        now: u64,
    ) -> Result<Value> {
        if need == 0 {
            return Ok(json!({"count":0}));
        }
        self.purge_held_policy(None, now, true, Some((need, volume)))
    }

    fn purge_held_policy(
        &self,
        key: Option<&str>,
        now: u64,
        expired_only: bool,
        pressure: Option<(u64, &Path)>,
    ) -> Result<Value> {
        let pending: Vec<_> = self.state.lock().unwrap().held.iter().filter(|(_, row)| {
            row.restoring.as_ref().is_some_and(|target| target.rollback.pending)
                && key.is_none_or(|key| row.matches_key(key)) && (!expired_only || row.purge_due(now))
        }).map(|(id, row)| (id.clone(), row.key())).collect();
        let mut abandoned = BTreeMap::new();
        for (id, key) in pending {
            match self.resume_restore_rollback(&id, now, true) {
                Ok(Some(_)) => { abandoned.insert(id, key); }
                Ok(None) => {}
                Err(_) => {
                    self.drop_failed_rollback_hold(&id)?;
                    abandoned.insert(id, key);
                }
            }
        }
        let report_abandoned = |reply: &mut Value| {
            if !abandoned.is_empty() {
                reply["rollback_abandoned"] = json!(abandoned.len());
                reply["rollback_abandoned_keys"] = json!(abandoned.values().collect::<Vec<_>>());
            }
        };
        self.change(|state| {
            let id = key.map(bare_recovery_id);
            let mut early_keys = BTreeSet::new();
            if let Some((need, volume)) = pressure {
                let mut candidates: Vec<_> = state
                    .held
                    .iter()
                    .filter_map(|(key, row)| {
                        if abandoned.contains_key(key) || row.pending_move
                            || row.retry_at != 0
                            || row.purge_due(now)
                        {
                            return None;
                        }
                        let bytes = self.reclaimable_bytes(row, Some(volume));
                        (bytes > 0).then_some((row.held_at(), key.clone(), bytes))
                    })
                    .collect();
                candidates.sort_by_key(|(at, key, _)| (*at, key.clone()));
                let mut reclaimed = 0u64;
                for (_, key, bytes) in candidates {
                    if reclaimed >= need { break; }
                    reclaimed = reclaimed.saturating_add(bytes);
                    early_keys.insert(key);
                }
            }
            let files_gone = if let Some(key) = key {
                let Some(row) = state.held.get(bare_recovery_id(key)).filter(|row| row.matches_key(key)) else {
                    let mut reply = json!({"count":0,
                        "files_pending":state.held.values().any(|row| row.retry_at != 0 || row.pending_move),
                        "files_failed":state.held.values().any(|row| row.retry_at != 0)});
                    if abandoned.is_empty() {
                        reply["ok"] = json!(false);
                        reply["reason"] = json!("missing");
                    }
                    report_abandoned(&mut reply);
                    return Ok(reply);
                };
                !row.pending_move && row.files().filter(|file| row.was_held(file)).any(|file| {
                    self.held_file(row, file).is_ok_and(|path| path_exists(&path).is_ok_and(|present| !present))
                        && row.restoring.as_ref().and_then(|target| self.restore_destination(row, file, target))
                            .is_none_or(|path| path_exists(&path).is_ok_and(|present| !present))
                })
            } else { false };
            let mut purged = 0;
            let mut early_removed = Vec::new();
            state.held.retain(|key, row| {
                if abandoned.contains_key(key) || row.pending_move || id.is_some_and(|id| id != key)
                    || expired_only && !row.purge_due(now) && !early_keys.contains(key)
                {
                    return true;
                }
                let drop_files = |path: PathBuf| fs::remove_dir_all(path).or_else(|error| {
                    if error.kind() == ErrorKind::NotFound { Ok(()) } else { Err(error) }
                });
                let removed = row.restoring.as_ref().map_or(Ok(()), |target| {
                    if target.rollback.pending {
                        return Err(std::io::Error::other("restore rollback is in progress"));
                    }
                    if target.root.is_some() || target.in_place {
                        let moved = row.primary_files().filter(|file| row.was_held(file)).any(|file| {
                            self.held_file(row, file).is_ok_and(|held| !held.exists())
                                && self.restore_destination(row, file, target).is_some_and(|path| path.exists())
                        });
                        return if moved {
                            Err(std::io::Error::other("restore to the shared folder is in progress"))
                        } else { Ok(()) };
                    }
                    drop_files(self.private.join("items").join(&target.directory.0))
                }).and_then(|()| self.held_directories(row).into_iter().try_for_each(drop_files));
                if removed.is_err() {
                    row.retry_delay = (row.retry_delay.saturating_mul(2)).clamp(FIRST_RETRY_MS, MAX_RETRY_MS);
                    row.retry_at = now.saturating_add(row.retry_delay);
                    return true;
                }
                purged += 1;
                if early_keys.contains(key) {
                    early_removed.push(row.key());
                }
                false
            });
            state.early_expired_total = state.early_expired_total.saturating_add(early_removed.len() as u64);
            if !early_removed.is_empty() {
                state.early_expired_latest_at = Some(utc_stamp(now));
            }
            let mut result = json!({"count":purged,"files_pending":state.held.values().any(|row| row.retry_at != 0 || row.pending_move),
                "files_failed":state.held.values().any(|row| row.retry_at != 0)});
            report_abandoned(&mut result);
            if !early_removed.is_empty() {
                result["early_removed_keys"] = json!(early_removed);
            }
            if files_gone && purged != 0 {
                result["ok"] = json!(false);
                result["reason"] = json!("missing_files");
            }
            Ok(result)
        })
    }

    pub(crate) fn early_expiry_status(&self) -> Value {
        let state = self.state.lock().unwrap();
        json!({"count":state.early_expired_total.saturating_sub(state.early_expired_seen),
            "latestAt":state.early_expired_latest_at})
    }

    pub(crate) fn mark_early_expiry_seen(&self) -> Result<Value> {
        self.change(|state| {
            state.early_expired_seen = state.early_expired_total;
            Ok(json!({"ok":true}))
        })
    }

    fn capture_local_ties(&self, row: &HeldItem, indexes: Option<&Path>) -> LocalTies {
        let layout = read_json::<Value>(&self.device_support_dir().join("layout.json")).unwrap_or_default();
        let module = match row.item.kind {
            Kind::Library => "library",
            Kind::Maps => "maps",
            Kind::Models => "ask",
            Kind::Videos => "videos",
            _ => return LocalTies::default(),
        };
        let mut addresses = Vec::new();
        let mut index_keys = Vec::new();
        for file in &row.item.manifest.files {
            let Ok(path) = self.original_path(row, file) else { continue };
            if file.folder == Folder::Library && file.path.to_ascii_lowercase().ends_with(".zim") {
                if let Some(id) = zim_id(&path) {
                    addresses.push(format!("zim:{id}/"));
                    for category in ["zim", "zim-pdf", "zim-captions", "zim-epub"] {
                        index_keys.push((category, id.clone()));
                    }
                }
            }
            if file.folder == Folder::Libraries && path.file_name().is_some_and(|name| name == "cache-library.json") {
                let Some(settings) = read_json::<Value>(&path) else { continue };
                let Some(id) = settings["library_id"].as_str() else { continue };
                let source = settings["version"].as_str().map_or_else(|| id.to_owned(), |version| format!("{id}@{version}"));
                addresses.push(format!("lib:{source}/"));
                index_keys.push(("library", source));
            }
        }
        LocalTies {
            pinned_module: layout["pinned"].as_array().is_some_and(|pins| pins.iter().any(|pin| pin == module)).then(|| module.to_owned()),
            home_shortcuts: layout["shortcuts"].as_array().into_iter().flatten().filter(|shortcut| {
                (shortcut["kind"] == "module" && shortcut["data"]["module"] == module)
                    || shortcut["kind"] == "page" && shortcut["data"]["address"].as_str()
                        .is_some_and(|address| addresses.iter().any(|prefix| address.starts_with(prefix)))
            }).cloned().collect(),
            indexes: indexes.into_iter().flat_map(|root| index_keys.iter().filter_map(|(category, id)| {
                let path = safe_join_with(&root.join(category), id, &[])?;
                fs::symlink_metadata(&path).is_ok_and(|meta| meta.is_dir()).then_some(path)
            })).collect(),
        }
    }
}

fn bare_recovery_id(key: &str) -> &str {
    key.split_once(':').map_or(key, |(_, id)| id)
}

fn zim_id(path: &Path) -> Option<String> {
    let mut header = [0u8; 24];
    fs::File::open(path).ok()?.read_exact(&mut header).ok()?;
    if header[..4] != 0x044D495Au32.to_le_bytes() { return None; }
    let id = data_encoding::HEXLOWER.encode(&header[8..24]);
    Some(format!("{}-{}-{}-{}-{}", &id[..8], &id[8..12], &id[12..16], &id[16..20], &id[20..]))
}

pub(super) fn check_file_parents(root: &Path, path: &Path) -> Result<()> {
    let relative = path.strip_prefix(root)?.parent().context("recovery path is its own root")?;
    ensure!(fs::symlink_metadata(root)?.is_dir(), "recovery root is unavailable");
    let mut parent = root.to_path_buf();
    for component in relative.components() {
        ensure!(matches!(component, std::path::Component::Normal(_)), "invalid recovery parent");
        parent.push(component);
        ensure!(fs::symlink_metadata(&parent)?.is_dir(), "recovery path has a non-directory parent");
    }
    Ok(())
}

fn restore_parents_usable(root: &Path, path: &Path) -> bool {
    let Some(parent) = path.strip_prefix(root).ok().and_then(Path::parent) else { return false };
    let mut current = root.to_owned();
    if !fs::symlink_metadata(root).is_ok_and(|meta| meta.is_dir()) { return false; }
    for component in parent.components() {
        let std::path::Component::Normal(name) = component else { return false };
        current.push(name);
        match fs::symlink_metadata(&current) {
            Ok(meta) if meta.is_dir() => {}
            Err(error) if error.kind() == ErrorKind::NotFound => return true,
            _ => return false,
        }
    }
    true
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct RecoveryFileKey {
    size: u64,
    modified: std::time::SystemTime,
    #[cfg(unix)]
    identity: (u64, u64),
}

fn recovery_file_key(root: &Path, path: &Path) -> Result<RecoveryFileKey> {
    check_file_parents(root, path)?;
    let metadata = fs::symlink_metadata(path)?;
    ensure!(metadata.is_file(), "recovery path is not a regular file");
    #[cfg(unix)]
    use std::os::unix::fs::MetadataExt;
    Ok(RecoveryFileKey {
        size: metadata.len(),
        modified: metadata.modified()?,
        #[cfg(unix)]
        identity: (metadata.dev(), metadata.ino()),
    })
}

fn verify_file(root: &Path, path: &Path, file: &ManifestFile) -> Result<RecoveryFileKey> {
    let key = recovery_file_key(root, path)?;
    ensure!(key.size == file.entry.size && hash_file(path)? == file.entry.hash && recovery_file_key(root, path)? == key,
        "recovery file changed before the delete");
    Ok(key)
}

fn path_exists(path: &Path) -> Result<bool> {
    match fs::symlink_metadata(path) {
        Ok(_) => Ok(true),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(false),
        Err(error) => Err(error.into()),
    }
}

fn recovery_location(row: &HeldItem, base: &Path, folder: Folder, path: &str) -> Option<PathBuf> {
    if row.linked_share.is_some() {
        // A linked path has already passed that share's hidden-file policy.
        safe_join_with(base, path, &[path.to_owned()])
    } else {
        packages::join(base, folder, path)
    }
}

pub(super) fn fixed_deadline(at: u64, preference: Option<u64>) -> u64 {
    let days = preference.filter(|days| matches!(days, 7 | 30 | 90)).unwrap_or(30);
    at.saturating_add(days * DAY_MS)
}

fn move_durable(from: &Path, to: &Path) -> Result<()> {
    fs::rename(from, to)?;
    sync_directory(from.parent().context("no source directory")?)?;
    sync_directory(to.parent().context("no destination directory")?)?;
    Ok(())
}

/// Published snapshots are immutable. Link on the same volume and make an
/// atomic copy when the filesystem cannot link the original.
fn retain_dependency(from: &Path, to: &Path) -> Result<()> {
    retain_dependency_recording(from, to, |_| Ok(()))
}

fn retain_dependency_recording(from: &Path, to: &Path, mut record: impl FnMut(&Path) -> Result<()>) -> Result<()> {
    ensure!(!path_exists(to)?, "a dependency appeared during recovery");
    record(from)?;
    if fs::hard_link(from, to).is_ok() {
        return Ok(sync_directory(to.parent().expect("dependency parent"))?);
    }
    let writer = cache_temp::Writer::external(to)?;
    ensure!(!path_exists(to)?, "a dependency appeared during recovery");
    fs::copy(from, writer.path())?;
    fs::File::open(writer.path())?.sync_all()?;
    record(writer.path())?;
    ensure!(!path_exists(to)?, "a dependency appeared during recovery");
    move_durable(writer.path(), to)
}

pub(super) fn create_path(root: &Path, path: &Path) -> Result<()> {
    create_path_recording(root, path, &mut |_, _| Ok(()))
}

fn create_path_recording(root: &Path, path: &Path, record: &mut impl FnMut(&Path, bool) -> Result<()>) -> Result<()> {
    ensure!(path.starts_with(root), "recovery directory is outside its root");
    if path == root {
        ensure!(fs::symlink_metadata(root)?.is_dir(), "recovery root is unavailable");
        return Ok(());
    }
    let parent = path.parent().context("no recovery directory parent")?;
    create_path_recording(root, parent, record)?;
    match fs::symlink_metadata(path) {
        Ok(meta) => ensure!(meta.is_dir(), "recovery directory contains a symlink"),
        Err(error) if error.kind() == ErrorKind::NotFound => {
            record(path, true)?;
            match fs::create_dir(path) {
                Ok(()) => {
                    sync_directory(parent)?;
                }
                Err(error) if error.kind() == ErrorKind::AlreadyExists => {
                    record(path, false)?;
                    ensure!(fs::symlink_metadata(path)?.is_dir(), "recovery directory contains a symlink");
                }
                Err(error) => return Err(error.into()),
            }
        }
        Err(error) => return Err(error.into()),
    }
    Ok(())
}

fn same_volume(first: &Path, second: &Path) -> Result<bool> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        Ok(fs::metadata(first)?.dev() == fs::metadata(second)?.dev())
    }
    #[cfg(not(unix))]
    {
        let _ = (first, second);
        Ok(true) // The rename itself refuses a cross-volume move.
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::group_sync::RosterHead;
    use cache_store::keys::SecretKey;
    use cache_store::Hash;

    #[test]
    fn e8_residual_imports_a_legacy_hold_after_migration() {
        let temp = tempfile::tempdir().unwrap();
        let private = temp.path();
        let first = HeldKey { name: "live.key.first".into(), hold: HoldPeriod { at: 1, expires_at: 9 }, ready: true };
        let later = HeldKey { name: "live.key.later".into(), hold: HoldPeriod { at: 2, expires_at: 9 }, ready: true };
        load_key_holds(private, &BTreeMap::from([("first".into(), first)])).unwrap();
        let legacy = BTreeMap::from([("later".into(), later)]);
        let all = load_key_holds(private, &legacy).unwrap();
        assert!(all.entries.contains_key("first"));
        assert!(all.entries.contains_key("later"));
        assert!(load_key_holds(private, &BTreeMap::new()).unwrap().entries.contains_key("later"));
        let mut removed = all;
        removed.entries.remove("later");
        super::super::replace_catalogue(&private.join(KEY_HOLDS), &serde_json::to_vec(&removed.entries).unwrap()).unwrap();
        assert!(!load_key_holds(private, &legacy).unwrap().entries.contains_key("later"));
    }

    #[test]
    fn e8_fix_older_catalogue_writer_keeps_key_recovery() {
        let temp = tempfile::tempdir().unwrap();
        let id = "00112233445566778899aabbccddeeff";
        let catalogue = Catalogue::open(temp.path(), "device".into(), true).0;
        catalogue.prepare_key_hold(id, "search.kagi.key", 123, 30).unwrap();
        catalogue.commit_key_hold(id).unwrap();
        let path = catalogue.state_path.clone();
        drop(catalogue);
        let mut older: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        older.as_object_mut().unwrap().remove("held_keys");
        fs::write(path, serde_json::to_vec(&older).unwrap()).unwrap();
        let catalogue = Catalogue::open(temp.path(), "device".into(), true).0;
        let rows = catalogue.recovery_list(false, 124, None, &BTreeMap::new());
        assert_eq!(rows["items"][0]["id"], id);
        assert!(catalogue.commit_key_hold("absent").unwrap().is_none());
    }

    #[test]
    fn deadlines_use_the_current_device_preference_and_default_to_thirty_days() {
        let temp = tempfile::tempdir().unwrap();
        let catalogue = Catalogue::open(temp.path(), "device".into(), false).0;
        let prefs = temp.path().join("preferences.json");
        let at = 123;
        assert_eq!(catalogue.delete_deadline(at), at + 30 * DAY_MS);
        for (value, days) in [(json!(7), 7), (json!(90), 90), (json!(30), 30), (json!(10), 30), (json!("7"), 30)] {
            fs::write(&prefs, json!({"deletedItemRetentionDays":value}).to_string()).unwrap();
            assert_eq!(catalogue.delete_deadline(at), at + days * DAY_MS);
        }
    }

    #[test]
    fn space_pressure_expires_oldest_only_and_persists_unseen_notice() {
        let temp = tempfile::tempdir().unwrap();
        let device = temp.path().join("device");
        let root = temp.path().join("models");
        fs::create_dir_all(&device).unwrap();
        fs::create_dir_all(&root).unwrap();
        let (catalogue, _, first, binding) = pending_group_package(&device, &root);
        let roots = BTreeMap::from([(Folder::Models, root.clone())]);
        catalogue.finish_held_delete(&first, binding, &roots, std::slice::from_ref(&root)).unwrap();

        let original = catalogue.state.lock().unwrap().held[&first].clone();
        let second = "later-delete".to_owned();
        let mut later = original.clone();
        later.deletion.id = second.clone();
        let hold = later.hold.unwrap();
        later.hold = Some(HoldPeriod { at: hold.at.saturating_add(1), expires_at: hold.expires_at });
        let from = catalogue.held_directory(&original);
        for file in &later.item.manifest.files {
            let source = catalogue.held_file(&original, file).unwrap();
            let target = catalogue.held_file(&later, file).unwrap();
            fs::create_dir_all(target.parent().unwrap()).unwrap();
            fs::copy(source, target).unwrap();
        }
        assert!(from.exists());
        catalogue.change(|state| { state.held.insert(second.clone(), later); Ok(()) }).unwrap();

        let removed = catalogue.expire_held_for_space(10, &root, now_ms()).unwrap();
        assert_eq!(removed["early_removed_keys"], json!([format!("group:{first}")]));
        let state = catalogue.state.lock().unwrap();
        assert!(!state.held.contains_key(&first));
        assert!(state.held.contains_key(&second));
        drop(state);
        let notice = catalogue.early_expiry_status();
        assert_eq!(notice["count"], 1);
        assert!(notice["latestAt"].as_str().unwrap().ends_with('Z'));
        assert_eq!(early_expiry_log(removed["early_removed_keys"][0].as_str().unwrap()), format!("held expired early: key=group:{first} reason=space"));
        let reopened = Catalogue::open(&device, catalogue.me.clone(), false).0;
        assert_eq!(reopened.early_expiry_status()["count"], 1);
        assert_eq!(reopened.mark_early_expiry_seen().unwrap(), json!({"ok":true}));
        assert_eq!(reopened.early_expiry_status()["count"], 0);

        let restarted = Catalogue::open(&device, reopened.me.clone(), false).0;
        assert_eq!(restarted.early_expiry_status()["count"], 0);
    }

    #[test]
    fn space_pressure_counts_only_unlinked_bytes_and_leaves_the_later_hold() {
        let temp = tempfile::tempdir().unwrap();
        let device = temp.path().join("device");
        let root = temp.path().join("models");
        fs::create_dir_all(&device).unwrap();
        fs::create_dir_all(&root).unwrap();
        let (catalogue, _, first, binding) = pending_group_package(&device, &root);
        let roots = BTreeMap::from([(Folder::Models, root.clone())]);
        catalogue.finish_held_delete(&first, binding, &roots, std::slice::from_ref(&root)).unwrap();
        let mut held = catalogue.state.lock().unwrap().held[&first].clone();
        let dependency = held.item.manifest.files[0].clone();
        let outside = temp.path().join("shared-dependency");
        fs::hard_link(catalogue.held_file(&held, &dependency).unwrap(), &outside).unwrap();
        held.dependencies.entry(dependency.folder).or_default().insert(dependency.path.clone(), outside.clone());
        let mut all_shared = held.clone();
        all_shared.deletion.id = "all-shared".into();
        all_shared.hold.as_mut().unwrap().at -= 1;
        let mut later = held.clone();
        later.deletion.id = "later".into();
        later.hold.as_mut().unwrap().at += 1;
        later.dependencies.clear();
        for file in &held.item.manifest.files {
            let shared = catalogue.held_file(&all_shared, file).unwrap();
            let later_path = catalogue.held_file(&later, file).unwrap();
            let original = catalogue.held_file(&held, file).unwrap();
            fs::create_dir_all(shared.parent().unwrap()).unwrap();
            fs::create_dir_all(later_path.parent().unwrap()).unwrap();
            fs::hard_link(&outside, shared).unwrap();
            fs::copy(original, later_path).unwrap();
            all_shared.dependencies.entry(file.folder).or_default().insert(file.path.clone(), outside.clone());
        }
        catalogue.change(|state| {
            for row in [held, all_shared, later] { state.held.insert(row.deletion.id.clone(), row); }
            Ok(())
        }).unwrap();

        let before = catalogue.recovery_list(true, now_ms(), None, &BTreeMap::new())["held_bytes"].as_u64().unwrap();
        drop(catalogue);
        let config = serde_json::from_value(json!({"dir":device,"reticulum":false})).unwrap();
        fs::write(device.join("group-test-free-bytes"), crate::space::GROUP_RESERVE.to_string()).unwrap();
        let engine = crate::SyncEngine::open(config).unwrap();
        assert!(engine.inner.reserve_group_stage(&root, 5).is_none());
        let after = engine.circles().recovery_list(true, now_ms(), None, &BTreeMap::new());
        assert_eq!(before, 15);
        assert_eq!(after["held_bytes"], 10);
        let held = after["items"].as_array().unwrap();
        assert_eq!(held.len(), 2);
        assert!(held.iter().all(|row| row["id"] != first));
        assert!(outside.is_file());
        engine.close();
    }

    fn pending_group_package(device: &Path, root: &Path) -> (Catalogue, ItemId, String, ScopeGeneration) {
        let local = SecretKey::generate().public();
        let peer = SecretKey::generate().public();
        let circle = Circle::group([9; 16], Kind::Models);
        let catalogue = Catalogue::open(device, local.to_string(), true).0;
        catalogue.register_root(Folder::Models, root).unwrap();
        catalogue.set_selection(circle, Selection { enabled: true, ..Default::default() }).unwrap();
        let sent = now_ms() - 91 * DAY_MS;
        let mut index = Index::default();
        for (relative, bytes) in [("bundle/first.gguf", b"first"), ("bundle/other.gguf", b"other")] {
            let path = root.join(relative);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, bytes).unwrap();
            index.files.insert(relative.into(), Entry {
                hash: Hash::new(bytes).to_hex(), size: bytes.len() as u64, deleted: false,
                ver: Ver { at: sent - 1, by: local.to_string() }, hist: Vec::new(), ctr: 0,
            });
        }
        catalogue.observe_linked(Folder::Models, root, &index, &ViewInputs::default()).unwrap();
        let stamp = catalogue.serving_stamp(circle).unwrap();
        let (id, offer) = catalogue.serving_records(circle, true, 0, stamp).unwrap().remove(0);
        let operation = token();
        let mut record = Record::delete(Publication { publisher: peer.to_string(), item_id: operation.clone() }, 1);
        let change = ChangeStamp { at: sent, author: peer.to_string() };
        record.change = Some(change.clone());
        record.deletion = Some(Deletion { id: operation.clone(), circle, expires_at: sent + 7 * DAY_MS, target: offer.publication.clone() });
        let binding = catalogue.change(|state| {
            let scope = state.get_or_insert(circle);
            scope.deletes.insert(offer.publication.key(), change);
            let head = RosterHead { version: 1, hash: [8; 32], key_epoch: 1 };
            let roster_generation = [2; 16];
            let binding = serde_json::from_value(json!({
                "local":local, "peer":peer, "circle":circle, "version":1,
                "roster":{"head":head,"generation":roster_generation}, "selection":scope.selection_generation
            }))?;
            catalogue.queue_recovery(state, &id, &record, DeleteActor {member:"Peer".into(), group:"Group".into()}, binding, (1, 1));
            Ok(binding)
        }).unwrap();
        (catalogue, id, operation, binding)
    }

    fn completed_group_hold(device: &Path, root: &Path) -> (Catalogue, ItemId, String, BTreeMap<String, PathBuf>) {
        let (catalogue, id, operation, binding) = pending_group_package(device, root);
        let roots = BTreeMap::from([(Folder::Models, root.to_path_buf())]);
        let attached = [root.to_path_buf()];
        catalogue.finish_held_delete(&operation, binding, &roots, &attached).unwrap();
        (catalogue, id, operation, BTreeMap::from([("models".into(), root.to_path_buf())]))
    }

    fn serving_snapshot(catalogue: &Catalogue, circle: Circle) -> Value {
        let stamp = catalogue.serving_stamp(circle).unwrap();
        let records = catalogue.serving_records(circle, false, 0, stamp).unwrap();
        json!(records)
    }

    fn held_snapshot(catalogue: &Catalogue, operation: &str) -> (HeldItem, BTreeMap<PathBuf, Vec<u8>>) {
        let row = catalogue.state.lock().unwrap().held[operation].clone();
        let mut files = BTreeMap::new();
        fn collect(path: &Path, files: &mut BTreeMap<PathBuf, Vec<u8>>) {
            for entry in fs::read_dir(path).unwrap() {
                let entry = entry.unwrap();
                let path = entry.path();
                if entry.file_type().unwrap().is_dir() {
                    files.insert(path.clone(), Vec::new());
                    collect(&path, files);
                } else {
                    files.insert(path.clone(), fs::read(path).unwrap());
                }
            }
        }
        for directory in catalogue.held_directories(&row) {
            collect(&directory, &mut files);
        }
        (row, files)
    }

    fn linked_model_hold(device: &Path, root: &Path, groups: bool, known: bool) -> (Catalogue, String, Index, BTreeMap<String, PathBuf>) {
        fs::create_dir_all(device).unwrap();
        fs::create_dir_all(root).unwrap();
        fs::write(root.join("model.gguf"), b"model").unwrap();
        let catalogue = Catalogue::open(device, "owner".into(), groups).0;
        catalogue.register_root(Folder::Models, root).unwrap();
        let file = ManifestFile { folder: Folder::Models, path: "model.gguf".into(), entry: Entry {
            hash: Hash::new(b"model").to_hex(), size: 5, deleted: false,
            ver: Ver { at: 1, by: "owner".into() }, hist: Vec::new(), ctr: 0,
        } };
        let index = Index { files: [(file.path.clone(), file.entry.clone())].into(), ..Index::default() };
        if known {
            catalogue.observe_linked(Folder::Models, root, &index, &ViewInputs::default()).unwrap();
        }
        let delete = file.entry.next("sender", now_ms(), String::new(), 0, true);
        let restored = delete.next("owner", now_ms(), file.entry.hash.clone(), file.entry.size, false);
        let shares = BTreeMap::from([("models".into(), root.to_owned())]);
        let held = catalogue.hold_linked_file(("models", root), file, &delete,
            DeleteActor { member: "Sender".into(), group: "Models".into() }, &shares, false).unwrap();
        let scan = Index { files: [("model.gguf".to_owned(), restored)].into(), ..Index::default() };
        (catalogue, held.id().to_owned(), scan, shares)
    }

    fn publishes(catalogue: &Catalogue, circle: Circle) -> bool {
        let stamp = catalogue.serving_stamp(circle).unwrap();
        !catalogue.serving_records(circle, true, 0, stamp).unwrap().is_empty()
    }

    #[test]
    fn residual_linked_restore_requires_proof_when_a_group_would_serve_it() {
        for known in [false, true] {
            let temp = tempfile::tempdir().unwrap();
            let root = temp.path().join("models");
            let (catalogue, id, index, shares) = linked_model_hold(temp.path(), &root, true, known);
            let circle = Circle::group([9; 16], Kind::Models);
            catalogue.set_selection(circle, Selection { enabled: true, ..Default::default() }).unwrap();
            let row = &catalogue.recovery_list(true, now_ms(), Some(&id), &shares)["items"][0];
            assert_eq!(row["reshares"], true, "known={known}");
            let held = held_snapshot(&catalogue, &id);
            let serving = serving_snapshot(&catalogue, circle);
            assert_eq!(catalogue.restore_held(&id, now_ms(), &shares, false).unwrap(),
                json!({"ok":false,"error":"proof_required","reshares":true}));
            assert_eq!(held_snapshot(&catalogue, &id), held);
            assert_eq!(serving_snapshot(&catalogue, circle), serving);
            assert!(!root.join("model.gguf").exists());
            assert_eq!(catalogue.restore_held(&id, now_ms(), &shares, true).unwrap()["ok"], true);
            catalogue.observe_linked(Folder::Models, &root, &index, &ViewInputs::default()).unwrap();
            assert!(publishes(&catalogue, circle));
        }
    }

    #[test]
    fn residual_linked_restore_checks_selection_again_after_the_move() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        let (catalogue, id, _, shares) = linked_model_hold(temp.path(), &root, true, true);
        let held = held_snapshot(&catalogue, &id);
        let circle = Circle::group([9; 16], Kind::Models);
        let reply = catalogue.restore_held_before_commit(&id, now_ms(), &shares, false, || {
            assert!(root.join("model.gguf").is_file());
            catalogue.set_selection(circle, Selection { enabled: true, ..Default::default() }).unwrap();
            assert!(!publishes(&catalogue, circle));
        }).unwrap();
        assert_eq!(reply, json!({"ok":false,"error":"proof_required","reshares":true}));
        assert_eq!(held_snapshot(&catalogue, &id), held);
        assert!(!root.join("model.gguf").exists());
        assert!(!publishes(&catalogue, circle));
    }

    #[test]
    fn residual_linked_local_restore_stays_local_after_selection_widens_and_scan_runs() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        let (catalogue, id, index, shares) = linked_model_hold(temp.path(), &root, true, true);
        let circle = Circle::group([9; 16], Kind::Models);
        catalogue.set_selection(circle, Selection { enabled: true, ..Default::default() }).unwrap();
        let item_id = catalogue.items(Kind::Models).into_keys().next().unwrap();
        catalogue.set_selection(circle, Selection { items: [(item_id.clone(), true)].into(), ..Default::default() }).unwrap();
        assert_eq!(catalogue.recovery_list(true, now_ms(), Some(&id), &shares)["items"][0]["reshares"], false);
        assert_eq!(catalogue.restore_held(&id, now_ms(), &shares, false).unwrap()["ok"], true);
        assert_eq!(fs::read(root.join("model.gguf")).unwrap(), b"model");
        assert!(!publishes(&catalogue, circle));
        drop(catalogue);
        let catalogue = Catalogue::open(temp.path(), "owner".into(), true).0;
        let mut wider = catalogue.selection(circle);
        wider.enabled = true;
        catalogue.set_selection(circle, wider).unwrap();
        catalogue.observe_linked(Folder::Models, &root, &index, &ViewInputs::default()).unwrap();
        assert!(!publishes(&catalogue, circle));
        catalogue.set_selection(circle, Selection {
            enabled: true, items: [(item_id.clone(), true)].into(), ..Default::default()
        }).unwrap();
        assert!(!publishes(&catalogue, circle));
        tick_restored_model(&catalogue, &item_id);
        assert!(publishes(&catalogue, circle));
    }

    #[test]
    fn residual_linked_restore_with_groups_off_stays_local() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        let (catalogue, id, index, shares) = linked_model_hold(temp.path(), &root, false, true);
        let circle = Circle::group([9; 16], Kind::Models);
        catalogue.set_selection(circle, Selection { enabled: true, ..Default::default() }).unwrap();
        assert_eq!(catalogue.recovery_list(true, now_ms(), Some(&id), &shares)["items"][0]["reshares"], false);
        assert_eq!(catalogue.restore_held(&id, now_ms(), &shares, false).unwrap()["ok"], true);
        assert_eq!(fs::read(root.join("model.gguf")).unwrap(), b"model");
        catalogue.observe_linked(Folder::Models, &root, &index, &ViewInputs::default()).unwrap();
        assert!(!publishes(&catalogue, circle));
    }

    fn tick_restored_model(catalogue: &Catalogue, item: &ItemId) {
        let circle = Circle::group([9; 16], Kind::Models);
        let mut selection = catalogue.selection(circle);
        selection.items.insert(item.clone(), false);
        catalogue.set_selection(circle, selection).unwrap();
        let group = cache_groups::GroupState::new(cache_groups::Roster::create(
            [9; 16], "Group", &SecretKey::generate(), [9; 64], now_ms(),
        )).unwrap();
        let mut args = json!({"kind":"models","draft":{"enabled":true,"items":{(&item.0):true}}});
        let preview = super::super::choices::call(catalogue, &group, "group_share_preview", &args, None).unwrap().json();
        args["preview"] = preview["preview"].clone();
        assert!(matches!(
            super::super::choices::call(catalogue, &group, "group_share_commit", &args, None),
            Err(super::super::choices::ChoiceError::ProofRequired)
        ));
        args["owner_checked"] = json!(true);
        super::super::choices::call(catalogue, &group, "group_share_commit", &args, None).unwrap();
    }

    #[test]
    fn final_pass_linked_restore_keeps_choices_until_the_owner_ticks() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        let (catalogue, key, index, shares) = linked_model_hold(temp.path(), &root, true, true);
        let circle = Circle::group([9; 16], Kind::Models);
        let later = Circle::group([8; 16], Kind::Models);
        let id = catalogue.items(Kind::Models).into_keys().next().unwrap();
        let ticked = Selection { enabled: true, items: [(id.clone(), true)].into(), ..Default::default() };
        catalogue.set_selection(circle, ticked.clone()).unwrap();
        let held = held_snapshot(&catalogue, &key);
        assert_eq!(catalogue.recovery_list(true, now_ms(), Some(&key), &shares)["items"][0]["reshares"], true);
        assert_eq!(catalogue.restore_held(&key, now_ms(), &shares, false).unwrap()["error"], "proof_required");
        assert_eq!(held_snapshot(&catalogue, &key), held);
        catalogue.set_selection(circle, Selection { enabled: false, ..ticked.clone() }).unwrap();
        assert_eq!(catalogue.restore_held(&key, now_ms(), &shares, false).unwrap()["ok"], true);
        assert_eq!(catalogue.selection(circle).items.get(&id), Some(&true));
        catalogue.set_selection(circle, ticked).unwrap();
        catalogue.set_selection(later, Selection { enabled: true, ..Default::default() }).unwrap();
        catalogue.observe_linked(Folder::Models, &root, &index, &ViewInputs::default()).unwrap();
        assert!(catalogue.items(Kind::Models)[&id].restored_locally);
        assert!(!publishes(&catalogue, circle));
        assert!(!publishes(&catalogue, later));
        tick_restored_model(&catalogue, &id);
        assert!(publishes(&catalogue, circle));
    }

    fn model_preview(catalogue: &Catalogue, enabled: bool, items: &BTreeMap<ItemId, bool>, proof: bool) -> (Value, bool) {
        let group = cache_groups::GroupState::new(cache_groups::Roster::create(
            [9; 16], "Group", &SecretKey::generate(), [9; 64], now_ms(),
        )).unwrap();
        let mut args = json!({"kind":"models","draft":{"enabled":enabled,"items":items}});
        let preview = super::super::choices::call(catalogue, &group, "group_share_preview", &args, None).unwrap().json();
        args["preview"] = preview["preview"].clone();
        args["owner_checked"] = json!(proof);
        let committed = super::super::choices::call(catalogue, &group, "group_share_commit", &args, None).is_ok();
        (preview, committed)
    }

    fn assert_restore_tick_policy(operation: &str) {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        let (catalogue, key, scan, shares) = linked_model_hold(temp.path(), &root, true, true);
        let g = Circle::group([9; 16], Kind::Models);
        let a = catalogue.items(Kind::Models).into_keys().next().unwrap();
        catalogue.set_selection(g, Selection { items: [(a.clone(), operation != "remove_exclusion")].into(), ..Default::default() }).unwrap();
        assert_eq!(catalogue.restore_held(&key, now_ms(), &shares, false).unwrap()["ok"], true);
        catalogue.observe_linked(Folder::Models, &root, &scan, &ViewInputs::default()).unwrap();
        let b = ItemId("another-model".into());
        fs::write(root.join("another.gguf"), b"model").unwrap();
        catalogue.change(|state| {
            let mut model = state.items[&a].clone();
            model.restored_locally = false;
            model.automatic = false;
            model.location = Location::Root { folder: Folder::Models, unit: "another.gguf".into() };
            model.manifest.files[0].path = "another.gguf".into();
            state.items.insert(b.clone(), model);
            Ok(())
        }).unwrap();
        let mut prior = catalogue.selection(g);
        prior.enabled = true;
        if operation == "narrow" { prior.items.insert(b.clone(), true); }
        catalogue.set_selection(g, prior.clone()).unwrap();
        let mut ticks = prior.items;
        match operation {
            "add" => { ticks.insert(b.clone(), true); }
            "narrow" => { ticks.remove(&b); }
            "remove_exclusion" => { ticks.remove(&a); }
            _ => {}
        }
        let (preview, ok) = model_preview(&catalogue, operation != "off", &ticks, matches!(operation, "add" | "carried"));
        assert!(ok, "{operation}: {preview}");
        assert_eq!(preview["widening"], operation == "add", "{operation}");
        let row = preview["items"].as_array().unwrap().iter().find(|row| row["id"] == json!(a)).unwrap();
        assert_eq!(row["would_send"], false, "{operation}");
        let stamp = catalogue.serving_stamp(g).unwrap();
        let records = catalogue.serving_records(g, true, 0, stamp).unwrap();
        assert!(records.iter().all(|(id, _)| id != &a), "{operation}");
        assert_eq!(records.iter().any(|(id, _)| id == &b), operation == "add");
    }

    #[test] fn last_pass_other_item_add_leaves_carried_tick_held() { assert_restore_tick_policy("add"); }
    #[test] fn last_pass_carried_tick_never_releases() { assert_restore_tick_policy("carried"); }
    #[test] fn last_pass_narrow_with_carried_tick_needs_no_proof() { assert_restore_tick_policy("narrow"); }
    #[test] fn last_pass_off_with_carried_tick_needs_no_proof() { assert_restore_tick_policy("off"); }
    #[test] fn last_pass_removing_exclusion_from_held_item_needs_no_proof() { assert_restore_tick_policy("remove_exclusion"); }

    #[test]
    fn last_pass_new_tick_releases_one_circle_across_restart() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        let (catalogue, key, scan, shares) = linked_model_hold(temp.path(), &root, true, true);
        let g = Circle::group([9; 16], Kind::Models);
        let h = Circle::group([8; 16], Kind::Models);
        let later = Circle::group([7; 16], Kind::Models);
        let id = catalogue.items(Kind::Models).into_keys().next().unwrap();
        let ticked = Selection { enabled: true, items: [(id.clone(), true)].into(), ..Default::default() };
        catalogue.set_selection(h, Selection { enabled: false, ..ticked.clone() }).unwrap();
        assert_eq!(catalogue.restore_held(&key, now_ms(), &shares, false).unwrap()["ok"], true);
        catalogue.observe_linked(Folder::Models, &root, &scan, &ViewInputs::default()).unwrap();
        catalogue.set_selection(h, ticked).unwrap();
        catalogue.set_selection(g, Selection { enabled: true, ..Default::default() }).unwrap();
        let ticks = BTreeMap::from([(id.clone(), true)]);
        assert!(!model_preview(&catalogue, true, &ticks, false).1);
        assert!(model_preview(&catalogue, true, &ticks, true).1);
        assert!(publishes(&catalogue, g));
        assert!(!publishes(&catalogue, h));
        drop(catalogue);
        let catalogue = Catalogue::open(temp.path(), "owner".into(), true).0;
        assert_eq!(catalogue.items(Kind::Models)[&id].released_restore_circles, BTreeSet::from([g]));
        assert!(publishes(&catalogue, g));
        assert!(!publishes(&catalogue, h));
        catalogue.set_selection(later, Selection { enabled: true, ..Default::default() }).unwrap();
        assert!(!publishes(&catalogue, later));
    }

    #[test]
    fn last_pass_reshare_releases_only_current_serving_circles() {
        for linked in [true, false] {
            let temp = tempfile::tempdir().unwrap();
            let root = temp.path().join("models");
            fs::create_dir(&root).unwrap();
            let (catalogue, key, scan, shares) = if linked {
                let (catalogue, key, scan, shares) = linked_model_hold(temp.path(), &root, true, true);
                (catalogue, key, Some(scan), shares)
            } else {
                let (catalogue, _, key, shares) = completed_group_hold(temp.path(), &root);
                (catalogue, key, None, shares)
            };
            let g = Circle::group([9; 16], Kind::Models);
            let h = Circle::group([8; 16], Kind::Models);
            let enabled = Selection { enabled: true, ..Default::default() };
            catalogue.set_selection(g, enabled.clone()).unwrap();
            catalogue.set_selection(h, Selection::default()).unwrap();
            assert_eq!(catalogue.restore_held(&key, now_ms(), &shares, true).unwrap()["ok"], true);
            if let Some(scan) = scan { catalogue.observe_linked(Folder::Models, &root, &scan, &ViewInputs::default()).unwrap(); }
            assert!(publishes(&catalogue, g), "linked={linked}");
            catalogue.set_selection(h, enabled).unwrap();
            assert!(!publishes(&catalogue, h), "linked={linked}");
        }
    }

    fn assert_linked_restore_conflict(cause: &str) {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        let (catalogue, key, _, shares) = linked_model_hold(temp.path(), &root, true, true);
        let other = ItemId("other-item".into());
        catalogue.change(|state| {
            let item = state.held[&key].item.clone();
            match cause {
                "root" => { state.roots.get_mut(&Folder::Models).unwrap().path = temp.path().join("other-models"); }
                "retiring" => {
                    let Location::Root { unit, .. } = item.location else { unreachable!() };
                    state.retiring_roots.insert(other, RootRetirement {
                        folder: Folder::Models, unit, root: root.clone(), files: item.manifest.files,
                        follow_linked: false, standalone_circle: None,
                    });
                }
                "installing" => {
                    let identity = json!({"device":0,"inode":0});
                    state.installing.insert(other, serde_json::from_value(json!({
                        "item":item,"root":root,"root_identity":identity,"stage":"stage",
                        "source_unit":"model.gguf","staged":identity,"previous":null,
                    }))?);
                }
                "owned" => {
                    state.items.insert(other.clone(), item);
                    state.rooted_group_items.insert(other);
                }
                _ => unreachable!(),
            }
            Ok(())
        }).unwrap();
        let before = catalogue.state.lock().unwrap().clone();
        let held = held_snapshot(&catalogue, &key);
        assert_eq!(catalogue.restore_held(&key, now_ms(), &shares, true).unwrap(), json!({"ok":false,"reason":"conflict"}), "{cause}");
        assert_eq!(*catalogue.state.lock().unwrap(), before);
        assert_eq!(held_snapshot(&catalogue, &key), held);
        assert!(!root.join("model.gguf").exists());
    }

    #[test] fn last_pass_linked_refuses_a_root_mismatch() { assert_linked_restore_conflict("root"); }
    #[test] fn last_pass_linked_refuses_a_retiring_root() { assert_linked_restore_conflict("retiring"); }
    #[test] fn last_pass_linked_refuses_an_active_install() { assert_linked_restore_conflict("installing"); }
    #[test] fn last_pass_linked_refuses_a_group_owned_path() { assert_linked_restore_conflict("owned"); }

    #[test]
    fn last_pass_linked_ownership_race_rolls_back_as_conflict() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        let (catalogue, key, _, shares) = linked_model_hold(temp.path(), &root, true, true);
        let before = held_snapshot(&catalogue, &key);
        let result = catalogue.restore_held_before_commit(&key, now_ms(), &shares, true, || {
            catalogue.change(|state| {
                let id = ItemId("other-item".into());
                state.items.insert(id.clone(), before.0.item.clone());
                state.rooted_group_items.insert(id);
                Ok(())
            }).unwrap();
        }).unwrap();
        assert_eq!(result, json!({"ok":false,"reason":"conflict"}));
        assert!(!root.join("model.gguf").exists());
        assert_eq!(held_snapshot(&catalogue, &key), before);
    }

    #[test]
    fn last_pass_abandon_records_unavailable_linked_copy() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        let (catalogue, key, scan, shares) = linked_model_hold(temp.path(), &root, true, true);
        let circle = Circle::group([9; 16], Kind::Models);
        let id = catalogue.items(Kind::Models).into_keys().next().unwrap();
        let row = catalogue.state.lock().unwrap().held[&key].clone();
        let from = catalogue.held_file(&row, &row.item.manifest.files[0]).unwrap();
        let to = root.join("model.gguf");
        let stamp = recovery_file_key(catalogue.held_anchor(&row, Folder::Models), &from).unwrap();
        catalogue.change(|state| {
            state.held.get_mut(&key).unwrap().restoring = Some(RestoreTarget {
                directory: row.item_id, root: Some(root.clone()), in_place: false, unit: None,
                rollback: RestoreRollback { pending: true, moves: vec![RestoreMove { from: from.clone(), to: to.clone(), key: stamp, folder: Folder::Models }], ..Default::default() },
            });
            Ok(())
        }).unwrap();
        fs::remove_file(from).unwrap();
        assert_eq!(catalogue.restore_held(&key, now_ms(), &shares, false).unwrap()["rollback_abandoned"], true);
        let rebuilt = &catalogue.items(Kind::Models)[&id];
        assert!(!rebuilt.available);
        assert!(rebuilt.restored_locally);
        fs::write(to, b"model").unwrap();
        catalogue.observe_linked(Folder::Models, &root, &scan, &ViewInputs::default()).unwrap();
        catalogue.set_selection(circle, Selection { enabled: true, ..Default::default() }).unwrap();
        assert!(!publishes(&catalogue, circle));
    }

    #[test]
    fn last_pass_abandon_keeps_held_extras_without_primary_files() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        fs::create_dir(&root).unwrap();
        let (catalogue, _, key, shares) = completed_group_hold(temp.path(), &root);
        let circle = Circle::group([9; 16], Kind::Models);
        catalogue.set_selection(circle, Selection::default()).unwrap();
        let dep = root.join("extra.gguf");
        add_held_dependency(&catalogue, &key, &dep);
        let row = catalogue.state.lock().unwrap().held[&key].clone();
        let extra = catalogue.held_file(&row, row.extra_files().next().unwrap()).unwrap();
        let result = catalogue.restore_held_before_commit(&key, now_ms(), &shares, false, || {
            fs::write(root.join("bundle/first.gguf"), b"changed on disk").unwrap();
            catalogue.set_selection(circle, Selection { enabled: true, ..Default::default() }).unwrap();
        }).unwrap();
        assert_eq!(result["rollback_abandoned"], true);
        assert_eq!(fs::read(extra).unwrap(), b"dependency");
        assert!(catalogue.state.lock().unwrap().held[&key].restoring.is_none());
    }

    #[test]
    fn last_pass_purge_and_expiry_drop_a_failed_abandonment_without_deleting_files() {
        for expired in [false, true] {
            let temp = tempfile::tempdir().unwrap();
            let device = temp.path().join("device");
            let root = temp.path().join("models");
            fs::create_dir(&device).unwrap();
            fs::create_dir(&root).unwrap();
            let (catalogue, _, key, shares) = completed_group_hold(&device, &root);
            let circle = Circle::group([9; 16], Kind::Models);
            catalogue.set_selection(circle, Selection::default()).unwrap();
            fs::write(device.join("fail-restore-rollback-second-file"), b"").unwrap();
            let result = catalogue.restore_held_before_commit(&key, now_ms(), &shares, false, || {
                catalogue.set_selection(circle, Selection { enabled: true, ..Default::default() }).unwrap();
            }).unwrap();
            assert_eq!(result["error"], "rollback_failed");
            let (row, held) = held_snapshot(&catalogue, &key);
            let recovery_key = row.key();
            catalogue.recovery_announced(&key).unwrap();
            fs::write(device.join("fail-abandon-restore"), b"").unwrap();
            drop(catalogue);
            let config = serde_json::from_value(json!({"dir":device,"reticulum":false,"group_exchange":false})).unwrap();
            let engine = crate::SyncEngine::open(config).unwrap();
            let result = if expired {
                engine.call("group_recovery_purge_expired", &json!({"now":now_ms()+100*DAY_MS}))
            } else {
                engine.call("group_recovery_purge", &json!({"key":recovery_key}))
            }.unwrap();
            assert_eq!(result["count"], 0);
            assert_eq!(result["rollback_abandoned"], 1);
            assert!(!engine.circles().state.lock().unwrap().held.contains_key(&key));
            assert_eq!(fs::read(root.join("bundle/first.gguf")).unwrap(), b"first");
            for (path, bytes) in held { if path.is_file() || !bytes.is_empty() { assert_eq!(fs::read(path).unwrap(), bytes); } }
            let activity = engine.call("status", &json!({})).unwrap();
            assert!(activity["log"].as_array().unwrap().iter().any(|event| event["recoveryKey"] == recovery_key));
            engine.close();
        }
    }

    #[test]
    fn last_pass_failed_private_abandonment_keeps_files_on_restart() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        fs::create_dir(&root).unwrap();
        let (catalogue, _, key, _) = completed_group_hold(temp.path(), &root);
        let circle = Circle::group([9; 16], Kind::Models);
        catalogue.set_selection(circle, Selection::default()).unwrap();
        fs::write(temp.path().join("fail-restore-rollback-second-file"), b"").unwrap();
        let result = catalogue.restore_held_before_commit(&key, now_ms(), &BTreeMap::new(), false, || {
            catalogue.set_selection(circle, Selection { enabled: true, ..Default::default() }).unwrap();
        }).unwrap();
        assert_eq!(result["error"], "rollback_failed");
        let row = catalogue.state.lock().unwrap().held[&key].clone();
        let file = row.primary_files().find(|file| file.path.ends_with("first.gguf")).unwrap();
        let path = catalogue.restore_destination(&row, file, row.restoring.as_ref().unwrap()).unwrap();
        assert_eq!(fs::read(&path).unwrap(), b"first");
        fs::write(temp.path().join("fail-abandon-restore"), b"").unwrap();
        assert_eq!(catalogue.purge_held(Some(&key), now_ms(), false).unwrap()["rollback_abandoned"], 1);
        assert!(!catalogue.state.lock().unwrap().held.contains_key(&key));
        let local = catalogue.me.clone();
        drop(catalogue);
        let _restarted = Catalogue::open(temp.path(), local, true).0;
        assert_eq!(fs::read(path).unwrap(), b"first");
    }

    #[test]
    fn last_pass_bounds_snapshot_retries_and_finishes_under_the_lock() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        let (catalogue, key, _, shares) = linked_model_hold(temp.path(), &root, true, true);
        for phase in ["list", "plan", "commit"] {
            fs::write(temp.path().join(format!("stale-recovery-{phase}")), b"9").unwrap();
        }
        assert_eq!(catalogue.recovery_list(true, now_ms(), Some(&key), &shares)["items"].as_array().unwrap().len(), 1);
        assert_eq!(catalogue.restore_held(&key, now_ms(), &shares, false).unwrap()["ok"], true);
        let counts: Vec<_> = ["list", "plan", "commit"].into_iter().map(|phase|
            fs::read_to_string(temp.path().join(format!("stale-recovery-{phase}"))).unwrap()
        ).collect();
        assert_eq!(counts, ["6", "6", "6"]);
    }

    #[test]
    fn final_pass_groups_off_restores_locally_and_reports_activity() {
        let temp = tempfile::tempdir().unwrap();
        let device = temp.path().join("device");
        let root = temp.path().join("models");
        fs::create_dir(&device).unwrap();
        fs::create_dir(&root).unwrap();
        let (catalogue, id, operation, shares) = completed_group_hold(&device, &root);
        let key = catalogue.state.lock().unwrap().held[&operation].key();
        let local = catalogue.me.clone();
        let circle = Circle::group([9; 16], Kind::Models);
        drop(catalogue);
        let catalogue = Catalogue::open(&device, local.clone(), false).0;
        assert_eq!(catalogue.recovery_list(true, now_ms(), Some(&key), &shares)["items"][0]["reshares"], false);
        drop(catalogue);
        let config = serde_json::from_value(json!({"dir":device,"reticulum":false,"group_exchange":false})).unwrap();
        let engine = crate::SyncEngine::open(config).unwrap();
        let restore = engine.call("group_recovery_restore", &json!({"key":key})).unwrap();
        assert_eq!(restore["ok"], true, "{restore}");
        assert_eq!(restore["restored_locally"], true);
        let status = engine.call("status", &json!({})).unwrap();
        assert!(status["log"].as_array().unwrap().iter().any(|event|
            event["recoveryKey"] == key && event["restored_locally"] == true));
        assert!(!publishes(engine.circles(), circle));
        engine.close();

        let catalogue = Catalogue::open(&device, local, true).0;
        assert!(catalogue.items(Kind::Models)[&id].restored_locally);
        assert!(!publishes(&catalogue, circle));
        tick_restored_model(&catalogue, &id);
        assert!(publishes(&catalogue, circle));
    }

    #[test]
    fn last_pass_rollback_respects_held_files_and_reports_abandonment() {
        for obstruction in ["changed", "occupied", "expiry"] {
            let temp = tempfile::tempdir().unwrap();
            let root = temp.path().join("models");
            fs::create_dir(&root).unwrap();
            let (catalogue, id, operation, shares) = completed_group_hold(temp.path(), &root);
            let local = catalogue.me.clone();
            drop(catalogue);
            let catalogue = Catalogue::open(temp.path(), local, true).0;
            let circle = Circle::group([9; 16], Kind::Models);
            catalogue.set_selection(circle, Selection::default()).unwrap();
            let changed = root.join("bundle/first.gguf");
            let marker = temp.path().join("fail-restore-rollback-second-file");
            let reply = catalogue.restore_held_before_commit(&operation, now_ms(), &shares, false, || {
                fs::write(&marker, b"").unwrap();
                catalogue.set_selection(circle, Selection { enabled: true, ..Default::default() }).unwrap();
            }).unwrap();
            assert_eq!(reply["error"], "rollback_failed");
            let mut occupant = None;
            let live = if obstruction == "occupied" {
                let row = catalogue.state.lock().unwrap().held[&operation].clone();
                let first = row.primary_files().find(|file| file.path.ends_with("first.gguf")).unwrap();
                let held_path = catalogue.held_file(&row, first).unwrap();
                fs::write(&held_path, b"unexpected held occupant").unwrap();
                occupant = Some(held_path);
                &b"first"[..]
            } else {
                fs::write(&changed, b"replaced contents").unwrap();
                &b"replaced contents"[..]
            };
            fs::remove_file(marker).unwrap();
            if obstruction == "expiry" {
                catalogue.change(|state| {
                    state.held.get_mut(&operation).unwrap().announced = true;
                    Ok(())
                }).unwrap();
                let now = now_ms() + 100 * DAY_MS;
                let purge = catalogue.purge_held(None, now, true).unwrap();
                assert_eq!(purge["rollback_abandoned"], 1);
                assert_eq!(purge["count"], 0);
                assert_eq!(catalogue.purge_held(None, now, true).unwrap()["count"], 1);
            } else {
                let result = catalogue.restore_held(&operation, now_ms(), &shares, false).unwrap();
                assert_eq!(result["ok"], true, "{result}");
                assert_eq!(result["restored_locally"], true);
                assert_eq!(result["rollback_abandoned"], true);
                let purge = catalogue.purge_held(Some(&operation), now_ms(), false).unwrap();
                if let Some(occupant) = occupant {
                    assert_eq!(result["files_retained"], true);
                    assert_eq!(purge["count"], 0);
                    assert_eq!(fs::read(occupant).unwrap(), b"unexpected held occupant");
                } else {
                    assert_eq!(purge["count"], 1);
                    assert_ne!(purge["ok"], false);
                }
            }
            assert!(!catalogue.state.lock().unwrap().held.contains_key(&operation));
            assert_eq!(fs::read(&changed).unwrap(), live);
            assert!(catalogue.items(Kind::Models)[&id].restored_locally);
            assert!(!publishes(&catalogue, circle));
        }
    }

    fn hold_root_file(catalogue: &Catalogue, folder: Folder, root: &Path, path: &str, bytes: &[u8]) -> String {
        let file = ManifestFile { folder, path: path.into(), entry: Entry {
            hash: Hash::new(bytes).to_hex(), size: bytes.len() as u64, deleted: false,
            ver: Ver { at: 1, by: "owner".into() }, hist: Vec::new(), ctr: 0,
        } };
        let delete = file.entry.next("sender", now_ms(), String::new(), 0, true);
        catalogue.hold_linked_file((folder.name(), root), file, &delete,
            DeleteActor { member: "Sender".into(), group: "Group".into() }, &BTreeMap::new(), false)
            .unwrap().key()
    }

    #[test]
    fn final_pass_linked_map_projects_before_selection() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("maps");
        let path = "store-share/layer/local.sqlite";
        fs::create_dir_all(root.join("store-share/layer")).unwrap();
        fs::write(root.join(path), b"local map").unwrap();
        let catalogue = Catalogue::open(temp.path(), "owner".into(), true).0;
        catalogue.register_root(Folder::Maps, &root).unwrap();
        let key = hold_root_file(&catalogue, Folder::Maps, &root, path, b"local map");
        let circle = Circle::group([9; 16], Kind::Maps);
        catalogue.change(|state| {
            let id = ItemId("known-linked-map".into());
            let mut item = Item::new_root(Kind::Maps, Folder::Maps, "store-share/layer");
            item.origin = Origin::Linked;
            item.projection = Some(Manifest::default());
            item.available = false;
            state.items.insert(id, item);
            Ok(())
        }).unwrap();
        catalogue.set_selection(circle, Selection { enabled: true, ..Default::default() }).unwrap();
        let shares = BTreeMap::from([("maps".into(), root)]);
        assert_eq!(catalogue.recovery_list(true, now_ms(), Some(&key), &shares)["items"][0]["reshares"], true);
        assert_eq!(catalogue.restore_held(&key, now_ms(), &shares, false).unwrap()["error"], "proof_required");
    }

    #[test]
    fn final_pass_listing_linked_holds_does_not_lock_state_during_hashing() {
        use std::{sync::mpsc, time::{Duration, Instant}};
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("libraries");
        let seal = root.join("lib/published-keywords/library/lib/snap/build");
        fs::create_dir_all(&seal).unwrap();
        fs::write(seal.join("segment"), b"library index").unwrap();
        let (sha256, size) = cache_snapshot::hash_file(&seal.join("segment")).unwrap();
        fs::write(seal.join("manifest.json"), json!({
            "kind":"library","source_id":"lib","format":1,"tantivy":"","core":"fixture",
            "created":"2026-12-19T00:00:00Z","tile_schema":cache_places::schema::TILE_SCHEMA,
            "files":[{"path":"segment","sha256":sha256,"size":size}]
        }).to_string()).unwrap();
        fs::write(root.join("lib/book.pdf"), b"book").unwrap();
        fs::write(root.join("lib/other.pdf"), b"other").unwrap();
        let catalogue = Catalogue::open(temp.path(), "owner".into(), true).0;
        catalogue.register_root(Folder::Libraries, &root).unwrap();
        let key = hold_root_file(&catalogue, Folder::Libraries, &root, "lib/book.pdf", b"book");
        let other = hold_root_file(&catalogue, Folder::Libraries, &root, "lib/other.pdf", b"other");
        let circle = Circle::group([9; 16], Kind::Library);
        catalogue.set_selection(circle, Selection { enabled: true, ..Default::default() }).unwrap();
        let shares = BTreeMap::from([("libraries".into(), root)]);
        let marker = temp.path().join("hold-linked-recovery-hash");
        fs::write(&marker, b"").unwrap();
        let (listed, result) = mpsc::channel();
        std::thread::scope(|scope| {
            let hashing = scope.spawn(|| catalogue.recovery_list(true, now_ms(), Some(&key), &shares));
            let deadline = Instant::now() + Duration::from_secs(5);
            let waiting = temp.path().join("linked-recovery-hash-waiting");
            while !waiting.exists() && Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(10));
            }
            let reached_hash = waiting.exists();
            scope.spawn(|| {
                let list = catalogue.recovery_list(true, now_ms(), Some(&other), &BTreeMap::new());
                catalogue.set_selection(circle, Selection::default()).unwrap();
                listed.send(list).unwrap();
            });
            let alongside_hash = result.recv_timeout(Duration::from_secs(2));
            fs::remove_file(marker).unwrap();
            assert!(reached_hash, "fixture did not reach snapshot hashing");
            assert_eq!(alongside_hash.expect("another recovery list waited for hashing")["items"][0]["key"], other);
            assert_eq!(hashing.join().unwrap()["items"][0]["reshares"], false);
        });
    }

    #[test]
    fn final_pass_dependency_copy_is_journalled_before_a_later_failure() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        fs::create_dir(&root).unwrap();
        let (catalogue, _, operation, shares) = completed_group_hold(temp.path(), &root);
        catalogue.set_selection(Circle::group([9; 16], Kind::Models), Selection::default()).unwrap();
        let copy = root.join("new/nested/keep.gguf");
        add_held_dependency(&catalogue, &operation, &copy);
        fs::write(temp.path().join("fail-after-restore-copy"), b"").unwrap();
        assert!(catalogue.restore_held(&operation, now_ms(), &shares, false).is_err());
        assert!(copy.is_file());
        let persisted: State = serde_json::from_slice(&fs::read(&catalogue.state_path).unwrap()).unwrap();
        let rollback = &persisted.held[&operation].restoring.as_ref().unwrap().rollback;
        assert!(rollback.copies.iter().any(|file| file.path == copy));
        assert!(rollback.directories.contains(&root.join("new/nested")));
    }

    fn add_held_dependency(catalogue: &Catalogue, operation: &str, path: &Path) {
        let file = ManifestFile { folder: Folder::Models, path: "dependency/keep.gguf".into(), entry: Entry {
            hash: Hash::new(b"dependency").to_hex(), size: 10, deleted: false,
            ver: Ver { at: 1, by: "owner".into() }, hist: Vec::new(), ctr: 0,
        } };
        let held = catalogue.change(|state| {
            let row = state.held.get_mut(operation).unwrap();
            row.dependencies.entry(file.folder).or_default().insert(file.path.clone(), path.to_owned());
            row.item.manifest.files.push(file.clone());
            catalogue.held_file(row, &file)
        }).unwrap();
        fs::create_dir_all(held.parent().unwrap()).unwrap();
        fs::write(held, b"dependency").unwrap();
    }

    #[test]
    fn residual_file_conflicts_and_missing_files_take_precedence_over_proof() {
        for problem in ["dependency", "destination", "missing"] {
            let temp = tempfile::tempdir().unwrap();
            let root = temp.path().join("models");
            fs::create_dir(&root).unwrap();
            let (catalogue, _, operation, shares) = completed_group_hold(temp.path(), &root);
            let reason = match problem {
                "dependency" => {
                    let dep = root.join("wrong.gguf");
                    add_held_dependency(&catalogue, &operation, &dep);
                    fs::write(dep, b"wrong").unwrap();
                    "conflict"
                }
                "destination" => {
                    let row = catalogue.state.lock().unwrap().held[&operation].clone();
                    // A previously interrupted attempt can have a destination recorded.
                    catalogue.change(|state| {
                        state.held.get_mut(&operation).unwrap().restoring = Some(RestoreTarget {
                            directory: row.item_id, root: Some(root.clone()), in_place: false, unit: None,
                            rollback: RestoreRollback::default(),
                        });
                        Ok(())
                    }).unwrap();
                    fs::write(root.join("bundle/first.gguf"), b"occupied").unwrap();
                    "conflict"
                }
                _ => {
                    let row = catalogue.state.lock().unwrap().held[&operation].clone();
                    fs::remove_file(catalogue.held_file(&row, &row.item.manifest.files[0]).unwrap()).unwrap();
                    "missing_files"
                }
            };
            let before = held_snapshot(&catalogue, &operation);
            assert_eq!(catalogue.restore_held(&operation, now_ms(), &shares, false).unwrap(),
                json!({"ok":false,"reason":reason}), "{problem}");
            assert_eq!(held_snapshot(&catalogue, &operation), before);
        }
    }

    #[test]
    fn residual_rollback_cleans_copies_but_keeps_referenced_files_and_existing_directories() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        fs::create_dir(&root).unwrap();
        let (catalogue, _, operation, shares) = completed_group_hold(temp.path(), &root);
        let circle = Circle::group([9; 16], Kind::Models);
        let copied = root.join("dependency/keep.gguf");
        fs::create_dir(copied.parent().unwrap()).unwrap();
        assert!(root.join("bundle").is_dir());
        add_held_dependency(&catalogue, &operation, &copied);
        for referenced in [true, false] {
            catalogue.set_selection(circle, Selection::default()).unwrap();
            let reply = catalogue.restore_held_before_commit(&operation, now_ms(), &shares, false, || {
                assert_eq!(fs::read(&copied).unwrap(), b"dependency");
                if referenced {
                    catalogue.change(|state| {
                        let file = state.held[&operation].extra_files().next().unwrap().clone();
                        let mut item = Item::new_root(Kind::Models, Folder::Models, "dependency");
                        item.update_files(vec![file]);
                        state.items.insert(ItemId("other-user-of-dependency".into()), item);
                        Ok(())
                    }).unwrap();
                }
                catalogue.set_selection(circle, Selection { enabled: true, ..Default::default() }).unwrap();
            }).unwrap();
            assert_eq!(reply, json!({"ok":false,"error":"proof_required","reshares":true}));
            assert_eq!(copied.exists(), referenced);
            assert!(copied.parent().unwrap().is_dir());
            assert!(root.join("bundle").is_dir());
            if referenced {
                fs::remove_file(&copied).unwrap();
                catalogue.change(|state| {
                    state.items.retain(|_, item| !matches!(&item.location, Location::Root { unit, .. } if unit == "dependency"));
                    Ok(())
                }).unwrap();
            }
        }
    }

    #[test]
    fn residual_a_partial_rollback_is_reported_and_resumes_on_the_next_restore() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        fs::create_dir(&root).unwrap();
        let (catalogue, _, operation, shares) = completed_group_hold(temp.path(), &root);
        let circle = Circle::group([9; 16], Kind::Models);
        catalogue.set_selection(circle, Selection::default()).unwrap();
        let before = held_snapshot(&catalogue, &operation);
        let marker = temp.path().join("fail-restore-rollback-second-file");
        let reply = catalogue.restore_held_before_commit(&operation, now_ms(), &shares, false, || {
            fs::write(&marker, b"").unwrap();
            catalogue.set_selection(circle, Selection { enabled: true, ..Default::default() }).unwrap();
        }).unwrap();
        assert_eq!(reply, json!({"ok":false,"error":"rollback_failed"}));
        assert!(root.join("bundle/first.gguf").exists());
        assert!(!root.join("bundle/other.gguf").exists());
        assert!(!publishes(&catalogue, circle));
        assert_eq!(catalogue.restore_held(&operation, now_ms(), &shares, false).unwrap(),
            json!({"ok":false,"error":"rollback_failed"}));
        fs::remove_file(marker).unwrap();
        drop(catalogue);
        let catalogue = Catalogue::open(temp.path(), "owner".into(), true).0;
        assert_eq!(catalogue.restore_held(&operation, now_ms(), &shares, false).unwrap(),
            json!({"ok":false,"error":"proof_required","reshares":true}));
        assert_eq!(held_snapshot(&catalogue, &operation), before);
        assert!(!root.join("bundle/first.gguf").exists());
        assert_eq!(catalogue.restore_held(&operation, now_ms(), &shares, true).unwrap()["ok"], true);
    }

    #[test]
    fn restore_needs_proof_for_another_selected_circle_after_the_origin_is_off_or_gone() {
        for origin in ["off", "retired", "deleted"] {
            let temp = tempfile::tempdir().unwrap();
            let root = temp.path().join("models");
            fs::create_dir(&root).unwrap();
            let (catalogue, id, operation, shares) = completed_group_hold(temp.path(), &root);
            let circle = Circle::group([9; 16], Kind::Models);
            let other = Circle::group([10; 16], Kind::Models);
            catalogue.set_selection(other, Selection { enabled: true, ..Default::default() }).unwrap();
            catalogue.set_selection(circle, Selection::default()).unwrap();
            catalogue.change(|state| {
                match origin {
                    "retired" => state.get_or_insert(circle).retired = true,
                    "deleted" => state.circles.retain(|scope| scope.circle != circle),
                    _ => {}
                }
                Ok(())
            }).unwrap();
            let item = &catalogue.recovery_list(true, now_ms(), Some(&operation), &shares)["items"][0];
            assert_eq!(item["reshares"], true, "{origin}");
            let before = held_snapshot(&catalogue, &operation);
            let records = serving_snapshot(&catalogue, other);
            assert!(!root.join("bundle/first.gguf").exists());
            let reply = catalogue.restore_held(&operation, now_ms(), &shares, false).unwrap();
            assert_eq!(reply, json!({"ok":false,"error":"proof_required","reshares":true}), "{origin}");
            assert_eq!(held_snapshot(&catalogue, &operation), before);
            assert!(!root.join("bundle/first.gguf").exists());
            assert_eq!(serving_snapshot(&catalogue, other), records);
            assert_eq!(catalogue.restore_held(&operation, now_ms(), &shares, true).unwrap()["ok"], true);
            let stamp = catalogue.serving_stamp(other).unwrap();
            assert!(catalogue.serving_records(other, true, 0, stamp).unwrap().iter()
                .any(|(published, record)| published == &id && record.operation == crate::group_serving::RecordOperation::Upsert));
        }
    }

    #[test]
    fn restore_rolls_back_if_selection_widens_after_the_files_move() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        fs::create_dir(&root).unwrap();
        let (catalogue, id, operation, shares) = completed_group_hold(temp.path(), &root);
        let circle = Circle::group([9; 16], Kind::Models);
        catalogue.set_selection(circle, Selection::default()).unwrap();
        assert_eq!(catalogue.recovery_list(true, now_ms(), None, &BTreeMap::new())["items"][0]["reshares"], false);
        let before = held_snapshot(&catalogue, &operation);
        assert!(before.0.restoring.is_none());
        let path = root.join("bundle/first.gguf");
        let other_path = root.join("bundle/other.gguf");
        fs::remove_dir(path.parent().unwrap()).unwrap();
        assert!(!path.exists());
        let mut records = Value::Null;
        let reply = catalogue.restore_held_before_commit(&operation, now_ms(), &shares, false, || {
            assert!(path.is_file());
            assert!(other_path.is_file());
            catalogue.set_selection(circle, Selection { enabled: true, ..Default::default() }).unwrap();
            records = serving_snapshot(&catalogue, circle);
        }).unwrap();
        assert_eq!(reply, json!({"ok":false,"error":"proof_required","reshares":true}));
        assert_eq!(held_snapshot(&catalogue, &operation), before);
        assert!(!path.parent().unwrap().exists());
        assert_eq!(serving_snapshot(&catalogue, circle), records);
        assert!(!catalogue.items(Kind::Models).get(&id).is_some_and(|item| item.available));
        assert_eq!(catalogue.restore_held(&operation, now_ms(), &shares, true).unwrap()["ok"], true);
    }

    #[test]
    fn restore_reports_a_conflict_before_requesting_proof() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        fs::create_dir(&root).unwrap();
        let (catalogue, _, operation, shares) = completed_group_hold(temp.path(), &root);
        let original = root.join("bundle/first.gguf");
        fs::write(&original, b"replacement").unwrap();
        let before = held_snapshot(&catalogue, &operation);
        assert_eq!(catalogue.restore_held(&operation, now_ms(), &shares, false).unwrap(),
            json!({"ok":false,"reason":"conflict"}));
        assert_eq!(held_snapshot(&catalogue, &operation), before);
        assert_eq!(fs::read(original).unwrap(), b"replacement");
    }

    #[test]
    fn restore_rejects_non_boolean_reshare_arguments() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        fs::create_dir(&root).unwrap();
        let (catalogue, _, operation, _) = completed_group_hold(temp.path(), &root);
        catalogue.set_selection(Circle::group([9; 16], Kind::Models), Selection::default()).unwrap();
        // The startup worker announces unannounced holds independently of the restore call.
        catalogue.recovery_announced(&operation).unwrap();
        drop(catalogue);
        let config = serde_json::from_value(json!({"dir":temp.path(),"reticulum":false})).unwrap();
        let engine = crate::SyncEngine::open(config).unwrap();
        let before = held_snapshot(engine.circles(), &operation);
        for value in [json!("true"), json!(1), Value::Null] {
            let reply = engine.call("group_recovery_restore", &json!({"id":operation,"reshare":value})).unwrap();
            assert_eq!(reply, json!({"ok":false,"error":"bad_args"}));
            assert_eq!(held_snapshot(engine.circles(), &operation), before);
            assert!(!root.join("bundle/first.gguf").exists());
        }
        engine.close();
    }

    #[test]
    fn an_interrupted_hold_restored_outside_its_original_root_does_not_reshare() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        fs::create_dir(&root).unwrap();
        let (catalogue, _, operation, binding) = pending_group_package(temp.path(), &root);
        let row = catalogue.state.lock().unwrap().held[&operation].clone();
        let staged = catalogue.held_file(&row, &row.item.manifest.files[0]).unwrap();
        fs::create_dir_all(staged.parent().unwrap()).unwrap();
        fs::rename(root.join("bundle/first.gguf"), staged).unwrap();
        let circle = binding.request().circle;
        catalogue.set_selection(circle, Selection::default()).unwrap();
        catalogue.finish_held_delete(&operation, binding, &BTreeMap::new(), &[]).unwrap();
        catalogue.set_selection(circle, Selection { enabled: true, ..Default::default() }).unwrap();
        catalogue.change(|state| {
            state.roots.remove(&Folder::Models);
            Ok(())
        }).unwrap();
        assert_eq!(catalogue.recovery_list(true, now_ms(), None, &BTreeMap::new())["items"][0]["reshares"], false);
        let reply = catalogue.restore_held(&operation, now_ms(), &BTreeMap::new(), false).unwrap();
        assert_eq!(reply["ok"], true, "{reply}");
        let id = serde_json::from_value(reply["itemId"].clone()).unwrap();
        let items = catalogue.items(Kind::Models);
        assert_eq!(items[&id].origin, Origin::Local);
        assert!(!items[&id].automatic);
    }

    #[test]
    fn recovery_list_marks_a_selected_group_row_as_resharing() {
        let temp = tempfile::tempdir().unwrap();
        let device = temp.path().join("device");
        let root = temp.path().join("models");
        fs::create_dir(&device).unwrap();
        fs::create_dir(&root).unwrap();
        let (catalogue, id, _, _) = completed_group_hold(&device, &root);
        let row = catalogue.recovery_list(true, now_ms(), None, &BTreeMap::new())["items"].as_array().unwrap().iter()
            .find(|row| row["itemId"] == json!(id)).unwrap().clone();
        assert_eq!(row["reshares"], true);
    }

    #[test]
    fn recovery_list_does_not_mark_a_linked_row_as_resharing() {
        let temp = tempfile::tempdir().unwrap();
        let device = temp.path().join("device");
        let root = temp.path().join("models");
        fs::create_dir(&device).unwrap();
        fs::create_dir(&root).unwrap();
        fs::write(root.join("model.gguf"), b"model").unwrap();
        let catalogue = Catalogue::open(&device, "device".into(), false).0;
        let entry = Entry {
            hash: Hash::new(b"model").to_hex(), size: 5, deleted: false,
            ver: Ver { at: 1, by: "sender".into() }, hist: Vec::new(), ctr: 0,
        };
        let file = ManifestFile { folder: Folder::Models, path: "model.gguf".into(), entry };
        let delete = file.entry.next("sender", now_ms(), String::new(), 0, true);
        let shares = BTreeMap::from([("models".into(), root.clone())]);
        catalogue.hold_linked_file(("models", &root), file, &delete,
            DeleteActor { member: "Sender".into(), group: "Models".into() }, &shares, false).unwrap();
        let row = catalogue.recovery_list(true, now_ms(), None, &BTreeMap::new())["items"][0].clone();
        assert!(row["key"].as_str().unwrap().starts_with("linked:"));
        assert_eq!(row["reshares"], false);
    }

    #[test]
    fn recovery_list_clears_resharing_when_the_kind_is_turned_off() {
        let temp = tempfile::tempdir().unwrap();
        let device = temp.path().join("device");
        let root = temp.path().join("models");
        fs::create_dir(&device).unwrap();
        fs::create_dir(&root).unwrap();
        let (catalogue, id, operation, shares) = completed_group_hold(&device, &root);
        let circle = Circle::group([9; 16], Kind::Models);
        let mut selection = catalogue.selection(circle);
        selection.items.insert(id.clone(), false);
        catalogue.set_selection(circle, selection).unwrap();
        let row = catalogue.recovery_list(true, now_ms(), None, &BTreeMap::new())["items"].as_array().unwrap().iter()
            .find(|row| row["itemId"] == json!(id)).unwrap().clone();
        assert_eq!(row["reshares"], false);
        assert_eq!(catalogue.restore_held(&operation, now_ms(), &shares, false).unwrap()["ok"], true);
        let stamp = catalogue.serving_stamp(circle).unwrap();
        let records = catalogue.serving_records(circle, false, 0, stamp).unwrap();
        assert!(records.iter().all(|(_, record)| record.operation != crate::group_serving::RecordOperation::Upsert));
    }

    #[test]
    fn restore_requires_reshare_ack_for_a_selected_group_and_leaves_it_held() {
        let temp = tempfile::tempdir().unwrap();
        let device = temp.path().join("device");
        let root = temp.path().join("models");
        fs::create_dir(&device).unwrap();
        fs::create_dir(&root).unwrap();
        let (catalogue, id, operation, shares) = completed_group_hold(&device, &root);
        let before = catalogue.recovery_list(true, now_ms(), None, &BTreeMap::new());
        let held = held_snapshot(&catalogue, &operation);
        assert!(held.0.restoring.is_none());
        let circle = Circle::group([9; 16], Kind::Models);
        let records = serving_snapshot(&catalogue, circle);
        let path = root.join("bundle/first.gguf");
        assert!(!path.exists());
        let reply = catalogue.restore_held(&operation, now_ms(), &shares, false).unwrap();
        assert_eq!(reply, json!({"ok":false,"error":"proof_required","reshares":true}));
        assert_eq!(catalogue.recovery_list(true, now_ms(), None, &BTreeMap::new())["items"], before["items"]);
        assert_eq!(held_snapshot(&catalogue, &operation), held);
        assert!(!path.exists());
        assert_eq!(serving_snapshot(&catalogue, circle), records);
        assert!(!catalogue.items(Kind::Models).get(&id).is_some_and(|item| item.available));
        let restored = catalogue.restore_held(&operation, now_ms(), &shares, true).unwrap();
        assert_eq!(restored["ok"], true);
        assert_eq!(catalogue.recovery_list(true, now_ms(), None, &BTreeMap::new())["items"], json!([]));
        let stamp = catalogue.serving_stamp(circle).unwrap();
        let records = catalogue.serving_records(circle, false, 0, stamp).unwrap();
        assert!(records.iter().any(|(published, record)| {
            published == &id && record.operation == crate::group_serving::RecordOperation::Upsert
        }));
    }

    #[test]
    fn a_linked_recovery_restore_does_not_need_reshare_ack() {
        let temp = tempfile::tempdir().unwrap();
        let device = temp.path().join("device");
        let root = temp.path().join("models");
        fs::create_dir(&device).unwrap();
        fs::create_dir(&root).unwrap();
        fs::write(root.join("model.gguf"), b"model").unwrap();
        let catalogue = Catalogue::open(&device, "device".into(), false).0;
        let entry = Entry {
            hash: Hash::new(b"model").to_hex(), size: 5, deleted: false,
            ver: Ver { at: 1, by: "sender".into() }, hist: Vec::new(), ctr: 0,
        };
        let file = ManifestFile { folder: Folder::Models, path: "model.gguf".into(), entry };
        let delete = file.entry.next("sender", now_ms(), String::new(), 0, true);
        let shares = BTreeMap::from([("models".into(), root.clone())]);
        let held = catalogue.hold_linked_file(("models", &root), file, &delete,
            DeleteActor { member: "Sender".into(), group: "Models".into() }, &shares, false).unwrap();
        assert_eq!(catalogue.restore_held(held.id(), now_ms(), &shares, false).unwrap()["ok"], true);
        assert_eq!(fs::read(root.join("model.gguf")).unwrap(), b"model");
    }

    #[test]
    fn a_scan_midway_through_a_local_group_delete_cannot_republish_the_root() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        fs::create_dir(&root).unwrap();
        let (catalogue, id, op, binding) = pending_group_package(temp.path(), &root);
        let circle = binding.request().circle;
        let Audience::Group(group) = circle.audience else { unreachable!() };
        let other = Circle::group([10; 16], Kind::Models);
        catalogue.set_selection(other, Selection { enabled: true, ..Default::default() }).unwrap();
        let shares = BTreeMap::from([("models".into(), root.clone())]);
        let groups = BTreeMap::from([(group, "Group".to_owned()), ([10; 16], "Other group".to_owned())]);
        // Keep an inventory snapshot that was made before the delete.
        let index = catalogue.change(|state| {
            state.held.remove(&op);
            let files = state.items[&id].manifest.files.iter().map(|file| {
                (file.path.clone(), file.entry.clone())
            }).collect();
            Ok(Index { files, ..Index::default() })
        }).unwrap();
        let scan = || catalogue.observe_linked(Folder::Models, &root, &index, &ViewInputs::default()).unwrap();
        let initial = catalogue.view(circle);
        let delete = catalogue.prepare_local_group_delete(&id, &groups, "Local".into(), &shares).unwrap();
        assert_eq!(catalogue.pending_linked_paths(Folder::Models, &root).len(), 2);
        scan();
        assert_eq!(catalogue.view(circle), initial);
        let verified = catalogue.verify_local_group_delete(delete).unwrap();
        let held = catalogue.commit_local_group_delete(verified, &groups, &shares).unwrap().unwrap();
        // A scan that took the old snapshot may reach the catalogue after the delete committed.
        scan();
        assert_eq!(catalogue.items(Kind::Models).keys().collect::<Vec<_>>(), vec![&id]);
        assert!(catalogue.view(circle).changes.is_empty());
        let latest = catalogue.changes_since(circle, initial.counter);
        assert_eq!(latest.changes.len(), 1);
        assert_eq!(latest.changes[0].operation, super::super::Operation::Delete);
        assert_eq!(catalogue.recovery_list(false, now_ms(), None, &BTreeMap::new())["items"][0]["itemId"], json!(id));
        let stamp = catalogue.serving_stamp(circle).unwrap();
        assert!(catalogue.serving_records(circle, true, 0, stamp).unwrap().is_empty());
        let changes = catalogue.serving_records(circle, false, 0, stamp).unwrap();
        assert_eq!(changes.len(), 1);
        assert_eq!(changes[0].1.operation, crate::group_serving::RecordOperation::Delete);
        assert!(catalogue.view(other).changes.is_empty());
        assert!(catalogue.state.lock().unwrap().held[held.id()].local_delete);
        let selected = catalogue.selection(circle);
        catalogue.set_selection(circle, Selection::default()).unwrap();
        assert_eq!(catalogue.recovery_list(false, now_ms(), None, &BTreeMap::new())["items"][0]["reshares"], true);
        assert_eq!(catalogue.restore_held(&held.key(), now_ms(), &shares, false).unwrap(),
            json!({"ok":false,"error":"proof_required","reshares":true}));
        catalogue.set_selection(circle, selected).unwrap();
        assert_eq!(catalogue.restore_held(&held.key(), now_ms(), &shares, true).unwrap()["ok"], true);
        for circle in [circle, other] {
            let stamp = catalogue.serving_stamp(circle).unwrap();
            let records = catalogue.serving_records(circle, false, 0, stamp).unwrap();
            assert_eq!(records.len(), 2, "the restored two-file model is shared again in {circle:?}");
            assert!(records.iter().all(|(published, record)| {
                *published == id && record.operation == crate::group_serving::RecordOperation::Upsert
            }));
        }
    }

    #[test]
    fn an_item_no_group_uses_has_no_group_delete_records() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        fs::create_dir(&root).unwrap();
        let (catalogue, id, op, binding) = pending_group_package(temp.path(), &root);
        catalogue.change(|state| {
            state.held.remove(&op);
            Ok(())
        }).unwrap();
        let Audience::Group(group) = binding.request().circle.audience else { unreachable!() };
        let member = BTreeMap::from([(group, "Group".to_owned())]);
        assert!(!catalogue.is_unused_by_groups(&id, &member));
        // the device is in no group that uses the model
        assert!(catalogue.is_unused_by_groups(&id, &BTreeMap::new()));
        // the group's selection no longer takes the model
        let circle = binding.request().circle;
        catalogue.set_selection(circle, Selection::default()).unwrap();
        assert!(catalogue.is_unused_by_groups(&id, &member));
        // an item the catalogue does not know stays refused
        let unknown: ItemId = serde_json::from_value(json!("missing-item")).unwrap();
        assert!(!catalogue.is_unused_by_groups(&unknown, &BTreeMap::new()));
    }

    #[test]
    fn a_partial_hold_is_unlocked_on_its_third_transient_failure() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        fs::create_dir(&root).unwrap();
        let (catalogue, _, op, binding) = pending_group_package(temp.path(), &root);
        let row = catalogue.state.lock().unwrap().held[&op].clone();
        let staged = catalogue.held_file(&row, &row.item.manifest.files[0]).unwrap();
        fs::create_dir_all(staged.parent().unwrap()).unwrap();
        fs::rename(root.join("bundle/first.gguf"), staged).unwrap();
        let busy = anyhow::Error::from(std::io::Error::from(ErrorKind::ResourceBusy));

        for _ in 0..2 {
            catalogue.settle_failed_group_hold(&op, binding, &busy).unwrap();
            assert_eq!(catalogue.pending_linked_paths(Folder::Models, &root).len(), 2);
        }
        // The attempt counter survives reopening the catalogue.
        let catalogue = Catalogue::open(temp.path(), catalogue.me.clone(), false).0;
        catalogue.settle_failed_group_hold(&op, binding, &busy).unwrap();
        assert!(catalogue.pending_recovery().is_empty());
        assert!(catalogue.pending_linked_paths(Folder::Models, &root).is_empty());
        assert_eq!(catalogue.recovery_list(false, now_ms(), None, &BTreeMap::new())["items"][0]["bytes"], 5);
    }

    #[test]
    fn a_partly_moved_group_hold_is_listed_and_restored_after_switch_off() {
        let temp = tempfile::tempdir().unwrap();
        let device = temp.path().join("device");
        let root = temp.path().join("models");
        fs::create_dir(&device).unwrap();
        fs::create_dir(&root).unwrap();
        fs::write(device.join("preferences.json"), br#"{"deletedItemRetentionDays":90}"#).unwrap();
        let (catalogue, id, op, binding) = pending_group_package(&device, &root);
        // The process stopped just after its first same-volume rename.
        let row = catalogue.state.lock().unwrap().held[&op].clone();
        let staged = catalogue.held_file(&row, &row.item.manifest.files[0]).unwrap();
        fs::create_dir_all(staged.parent().unwrap()).unwrap();
        fs::rename(root.join("bundle/first.gguf"), staged).unwrap();
        let local = catalogue.me.clone();
        drop(catalogue);

        let catalogue = Catalogue::open(&device, local, false).0;
        let mut selection = catalogue.selection(binding.request().circle);
        selection.items.insert(id.clone(), false);
        catalogue.set_selection(binding.request().circle, selection).unwrap();
        assert_eq!(catalogue.pending_linked_paths(Folder::Models, &root).len(), 2);
        let roots = BTreeMap::from([(Folder::Models, root.clone())]);
        catalogue.finish_held_delete(&op, binding, &roots, std::slice::from_ref(&root)).unwrap();
        let row = catalogue.recovery_list(false, now_ms(), None, &BTreeMap::new())["items"][0].clone();
        assert_eq!(row["id"], op);
        assert_eq!(row["bytes"], 5);
        assert_eq!(row["expiresAt"].as_u64().unwrap() - row["heldAt"].as_u64().unwrap(), 90 * DAY_MS);
        assert!(catalogue.pending_recovery().is_empty());
        assert!(catalogue.pending_linked_paths(Folder::Models, &root).is_empty());
        let other = root.join("bundle/other.gguf");
        assert_eq!(fs::read(&other).unwrap(), b"other");
        let shares = BTreeMap::from([("models".into(), root.clone())]);
        assert_eq!(catalogue.restore_held(&op, now_ms(), &shares, false).unwrap()["ok"], true);
        assert_eq!(fs::read(root.join("bundle/first.gguf")).unwrap(), b"first");
        assert_eq!(fs::read(other).unwrap(), b"other");
    }

    #[cfg(feature = "test-hooks")]
    #[test]
    fn listing_recovery_does_not_wait_for_a_groups_hash() {
        use std::sync::mpsc;
        use std::time::{Duration, Instant};

        let temp = tempfile::tempdir().unwrap();
        let device = temp.path().join("device");
        let root = temp.path().join("models");
        fs::create_dir(&device).unwrap();
        fs::create_dir(&root).unwrap();
        let (catalogue, _, op, binding) = pending_group_package(&device, &root);
        let marker = device.join("hold-group-recovery-hash");
        fs::write(&marker, b"").unwrap();
        let roots = BTreeMap::from([(Folder::Models, root.clone())]);
        let (listed, list_result) = mpsc::channel();
        std::thread::scope(|scope| {
            let holding = scope.spawn(|| catalogue.finish_held_delete(&op, binding, &roots, std::slice::from_ref(&root)));
            let wait_until = Instant::now() + Duration::from_secs(5);
            while !device.join("group-recovery-hash-waiting").exists() && Instant::now() < wait_until {
                std::thread::sleep(Duration::from_millis(10));
            }
            let hashing = device.join("group-recovery-hash-waiting").is_file();
            scope.spawn(|| listed.send(catalogue.recovery_list(false, now_ms(), None, &BTreeMap::new())).unwrap());
            let during_hash = list_result.recv_timeout(Duration::from_secs(2));
            fs::remove_file(marker).unwrap();
            holding.join().unwrap().unwrap();
            assert!(hashing, "the fixture did not reach hashing");
            let reply = during_hash.expect("listing waited for the hash");
            assert_eq!(reply["files_pending"], true);
            assert_eq!(reply["files_failed"], false);
        });
        assert_eq!(catalogue.recovery_list(false, now_ms(), None, &BTreeMap::new())["items"].as_array().unwrap().len(), 1);
    }

    #[cfg(unix)]
    #[test]
    fn a_replaced_inode_cannot_be_moved_using_an_old_hash() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("models");
        fs::create_dir(&root).unwrap();
        let (catalogue, _, op, binding) = pending_group_package(temp.path(), &root);
        let roots = BTreeMap::from([(Folder::Models, root.clone())]);
        let plan = catalogue.verify_group_hold(&op, binding, &roots, std::slice::from_ref(&root)).unwrap().unwrap();
        let file = root.join("bundle/first.gguf");
        let replacement = root.join("bundle/new.gguf");
        fs::write(&replacement, b"first").unwrap();
        fs::File::open(&replacement).unwrap().set_modified(fs::metadata(&file).unwrap().modified().unwrap()).unwrap();
        fs::rename(replacement, &file).unwrap();
        assert!(catalogue.commit_group_hold(plan, &roots).is_err());
        assert_eq!(fs::read(file).unwrap(), b"first");
        assert_eq!(fs::read(root.join("bundle/other.gguf")).unwrap(), b"other");
    }

    #[test]
    fn expiry_retries_failed_unlinks_with_increasing_delay_and_preserves_the_deadline() {
        let temp = tempfile::tempdir().unwrap();
        let device = temp.path().join("device");
        let root = temp.path().join("models");
        fs::create_dir(&device).unwrap();
        fs::create_dir(&root).unwrap();
        fs::write(root.join("model.gguf"), b"model").unwrap();
        let catalogue = Catalogue::open(&device, "device".into(), false).0;
        let at = 123;
        let entry = Entry {
            hash: Hash::new(b"model").to_hex(), size: 5, deleted: false,
            ver: Ver { at: 1, by: "sender".into() }, hist: Vec::new(), ctr: 0,
        };
        let file = ManifestFile { folder: Folder::Models, path: "model.gguf".into(), entry };
        let delete = file.entry.next("sender", at, String::new(), 0, true);
        let shares = BTreeMap::from([("models".into(), root.clone())]);
        let held = catalogue.hold_linked_file(("models", &root), file.clone(), &delete,
            DeleteActor { member: "Sender".into(), group: "Models".into() }, &shares, false).unwrap();
        let restarted = Catalogue::open(&device, "device".into(), false).0;
        let replay = restarted.hold_linked_file(("models", &root), file, &delete,
            DeleteActor { member: "Sender".into(), group: "Models".into() }, &shares, false).unwrap();
        assert_eq!(held.key(), replay.key());
        assert_eq!(restarted.recovery_list(true, at, None, &BTreeMap::new())["items"].as_array().unwrap().len(), 1);
        assert_eq!(restarted.recovered_deletions_to_announce(false).len(), 1);
        assert!(held.log_line().contains("kind=Model by=sender member=- group=-"));
        assert!(!held.log_line().contains("model.gguf"));
        drop(restarted);
        catalogue.recovery_announced(held.id()).unwrap();
        let row = catalogue.recovery_list(true, at, None, &BTreeMap::new())["items"][0].clone();
        let id = row["id"].as_str().unwrap();
        let deadline = row["heldAt"].as_u64().unwrap() + 30 * DAY_MS;
        assert_eq!(row["expiresAt"], deadline);
        assert_eq!(catalogue.restore_held(id, deadline, &BTreeMap::new(), false).unwrap()["reason"], "expired");
        let directory = catalogue.held_root().join(id);
        let saved = catalogue.held_root().join("test-held-aside");
        fs::rename(&directory, &saved).unwrap();
        fs::write(&directory, b"unlink blocker").unwrap();
        let cleanup = deadline - DAY_MS;
        let failed = catalogue.purge_held(None, cleanup, false).unwrap();
        assert_eq!(failed["count"], 0);
        assert_eq!(failed["files_pending"], true);
        assert_eq!(failed["files_failed"], true);
        assert_eq!(catalogue.state.lock().unwrap().held[id].retry_at, cleanup + FIRST_RETRY_MS);
        assert_eq!(catalogue.recovery_list(true, cleanup, None, &BTreeMap::new())["items"][0]["expiresAt"], deadline);
        assert!(!catalogue.held_expiry_due(cleanup + 1));
        assert_eq!(catalogue.purge_held(None, cleanup + 1, true).unwrap()["count"], 0);
        assert_eq!(catalogue.state.lock().unwrap().held[id].retry_delay, FIRST_RETRY_MS);
        let retry = cleanup + FIRST_RETRY_MS;
        assert!(catalogue.held_expiry_due(retry), "a failed manual purge retries before the expiry date");
        assert_eq!(catalogue.purge_held(None, retry, true).unwrap()["count"], 0);
        assert_eq!(catalogue.state.lock().unwrap().held[id].retry_at, retry + FIRST_RETRY_MS * 2);
        fs::remove_file(&directory).unwrap();
        fs::rename(&saved, &directory).unwrap();
        let completed = catalogue.purge_held(None, retry + FIRST_RETRY_MS * 2, true).unwrap();
        assert_eq!(completed, json!({"count":1,"files_pending":false,"files_failed":false}));
        assert_eq!(catalogue.recovery_list(true, deadline, None, &BTreeMap::new())["held_bytes"], 0);
    }

    #[test]
    fn recovery_list_reports_whether_a_linked_file_hold_was_announced() {
        let temp = tempfile::tempdir().unwrap();
        let device = temp.path().join("device");
        let root = temp.path().join("models");
        fs::create_dir(&device).unwrap();
        fs::create_dir(&root).unwrap();
        fs::write(root.join("model.gguf"), b"model").unwrap();
        let catalogue = Catalogue::open(&device, "device".into(), false).0;
        let entry = Entry {
            hash: Hash::new(b"model").to_hex(), size: 5, deleted: false,
            ver: Ver { at: 1, by: "sender".into() }, hist: Vec::new(), ctr: 0,
        };
        let file = ManifestFile { folder: Folder::Models, path: "model.gguf".into(), entry };
        let delete = file.entry.next("sender", 123, String::new(), 0, true);
        let shares = BTreeMap::from([("models".into(), root.clone())]);
        let held = catalogue.hold_linked_file(("models", &root), file, &delete,
            DeleteActor { member: "Sender".into(), group: "Models".into() }, &shares, false).unwrap();

        assert_eq!(catalogue.recovery_list(true, 123, None, &BTreeMap::new())["items"][0]["announced"], false);
        catalogue.recovery_announced(held.id()).unwrap();
        assert_eq!(catalogue.recovery_list(true, 123, None, &BTreeMap::new())["items"][0]["announced"], true);
    }

    #[test]
    fn a_late_linked_delete_can_be_restored_for_the_receivers_full_retention() {
        let temp = tempfile::tempdir().unwrap();
        let device = temp.path().join("device");
        let root = temp.path().join("models");
        fs::create_dir(&device).unwrap();
        fs::create_dir(&root).unwrap();
        fs::write(device.join("preferences.json"), br#"{"deletedItemRetentionDays":7}"#).unwrap();
        fs::write(root.join("late.gguf"), b"model").unwrap();
        let catalogue = Catalogue::open(&device, "receiver".into(), false).0;
        let sent = now_ms() - 91 * DAY_MS;
        let file = ManifestFile { folder: Folder::Models, path: "late.gguf".into(), entry: Entry {
            hash: Hash::new(b"model").to_hex(), size: 5, deleted: false,
            ver: Ver { at: sent - 1, by: "sender".into() }, hist: Vec::new(), ctr: 0,
        } };
        let delete = file.entry.next("sender", sent, String::new(), 0, true);
        let shares = BTreeMap::from([("models".into(), root.clone())]);
        let before = now_ms();
        let held = catalogue.hold_linked_file(("models", &root), file, &delete,
            DeleteActor { member: "Sender".into(), group: "Models".into() }, &shares, false).unwrap();
        catalogue.recovery_announced(held.id()).unwrap();
        let row = catalogue.recovery_list(false, now_ms(), None, &BTreeMap::new())["items"][0].clone();
        let at = row["heldAt"].as_u64().unwrap();
        assert!((before..=now_ms()).contains(&at));
        assert_eq!(row["deletedAt"], sent);
        assert_eq!(row["expiresAt"], at + 7 * DAY_MS);
        assert!(!catalogue.held_expiry_due(at + 7 * DAY_MS - 1));
        assert!(catalogue.held_expiry_due(at + 7 * DAY_MS));
        assert_eq!(catalogue.restore_held(held.id(), at + 7 * DAY_MS - 1, &shares, false).unwrap()["ok"], true);
        assert_eq!(fs::read(root.join("late.gguf")).unwrap(), b"model");
    }
}
