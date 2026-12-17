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
pub(super) const RESTORE_DIRECTORY: &str = "restore-";
const FIRST_RETRY_MS: u64 = 60_000;
const MAX_RETRY_MS: u64 = 7_200_000;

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
    #[serde(default)]
    linked_share: Option<String>,
    #[serde(default)]
    linked_delete: Option<Entry>,
    pending_move: bool,
    #[serde(default)]
    binding: Option<ScopeGeneration>,
    #[serde(default)]
    member_since: Option<MemberStamp>,
    #[serde(default)]
    storage: Option<PathBuf>,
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
    restoring: Option<RestoreTarget>,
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
}

impl HeldItem {
    pub(super) fn private_restore_directory(&self) -> Option<&str> {
        self.restoring.as_ref().filter(|target| target.root.is_none()).map(|target| target.directory.0.as_str())
    }

    pub(super) fn locks_item(&self, id: &ItemId) -> bool {
        &self.item_id == id && (self.pending_move || self.restoring.is_some())
    }

    pub(super) fn locks_root(&self, folder: Folder, root: &Path) -> bool {
        (self.pending_move || self.restoring.is_some()) && self.root.as_deref() == Some(root)
            && matches!(self.item.location, Location::Root { folder: location, .. } if location == folder)
    }

    pub(super) fn manifest_paths(&self) -> impl Iterator<Item = &str> {
        self.item.manifest.files.iter().map(|file| file.path.as_str())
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
        self.item.manifest.files.iter().fold(0u64, |total, file| total.saturating_add(file.entry.size))
    }

    fn purge_due(&self, now: u64) -> bool {
        let deadline = if self.retry_at == 0 { self.deletion.expires_at } else { self.retry_at };
        self.announced && deadline <= now
    }

    fn key(&self) -> String {
        let prefix = if self.deletion.circle.is_group() { "group" } else { "linked" };
        format!("{prefix}:{}", self.deletion.id)
    }

    fn row(&self) -> Value {
        // E4 only holds files admitted to a shared circle. Private items
        // excluded by selection never enter this store.
        let parent = if self.deletion.circle.is_group() {
            format!("Deleted by {} · {}", self.actor.member, self.actor.group)
        } else {
            format!("Deleted by {}", self.actor.member)
        };
        json!({"id":self.deletion.id, "key":self.key(), "kind":self.kind(),
            "title":(!self.private).then(|| self.title()), "private":self.private, "parent":parent,
            "entryCount":null, "deletedAt":self.change.at, "expiresAt":self.deletion.expires_at, "bytes":self.bytes(),
            "device":self.change.author, "member":self.actor.member, "circle":self.deletion.circle, "itemId":self.item_id})
    }
}

#[derive(Clone)]
pub(crate) struct AppliedDeletion(HeldItem);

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
            self.key(), self.0.kind(), self.author(), self.at(), self.0.deletion.expires_at)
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
            row.storage.as_ref().is_some_and(|storage| storage.starts_with(path) || path.starts_with(storage))
        })
    }

    /// Read the owning device's current setting once, when creating a delete.
    /// The deadline travels with the authored change. E5 can add a separate
    /// capacity signal here when its reserve policy is decided.
    pub(crate) fn delete_deadline(&self, at: u64) -> u64 {
        let prefs = read_json::<Value>(&self.device_support_dir().join("preferences.json"));
        fixed_deadline(at, prefs.as_ref().and_then(|prefs| prefs["deletedItemRetentionDays"].as_u64()))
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
        let held = state.held.entry(deletion.id.clone()).or_insert_with(|| HeldItem {
            item_id: id.clone(), item: item.clone(), publication: deletion.target.clone(), change: change.clone(), deletion: deletion.clone(), actor,
            root, linked_share: None, linked_delete: None, pending_move: true, binding: Some(binding), member_since: Some(member_since), storage: None, announced: false, private: false,
            ties: LocalTies::default(), retry_at: 0, retry_delay: 0, restoring: None,
        });
        if held.pending_move && held.change == *change && held.deletion == *deletion && held.member_since == Some(member_since) {
            held.binding = Some(binding);
        }
    }

    pub(super) fn abandon_revoked_deletes(&self, state: &mut State, members: &CurrentMembers) {
        let revoked: Vec<_> = state.held.iter().filter(|(_, row)| {
            let Audience::Group(group) = row.deletion.circle.audience else { return false };
            row.pending_move && members.get(&group).and_then(|roster| roster.get(&row.change.author)).copied() != row.member_since
                && !row.item.manifest.files.iter().any(|file| self.held_file(row, file).is_ok_and(|path| path.is_file()))
        }).map(|(id, _)| id.clone()).collect();
        for id in revoked {
            if let Some(row) = state.held.remove(&id) {
                let scope = state.get_or_insert(row.deletion.circle);
                let key = row.publication.key();
                if scope.deletes.get(&key) == Some(&row.change) { scope.deletes.remove(&key); }
            }
        }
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
        self.state.lock().unwrap().held.values().filter(|row| row.locks_root(folder, root) && self.recovery_in_progress(row))
            .flat_map(HeldItem::manifest_paths).map(str::to_owned).collect()
    }

    pub(super) fn recovery_in_progress(&self, row: &HeldItem) -> bool {
        row.restoring.is_some() || row.pending_move && row.item.manifest.files.iter().any(|file| {
            self.held_file(row, file).is_ok_and(|path| path.is_file())
        })
    }

    fn original_path(&self, row: &HeldItem, file: &ManifestFile) -> Result<PathBuf> {
        let root = row.root.clone().unwrap_or_else(|| self.item_directory(&row.item_id, &row.item).join(file.folder.name()));
        recovery_path(row, &root, &file.path).context("invalid recovery source")
    }

    fn held_file(&self, row: &HeldItem, file: &ManifestFile) -> Result<PathBuf> {
        let root = self.held_directory(row).join(file.folder.name());
        recovery_path(row, &root, &file.path).context("invalid held path")
    }

    fn held_directory(&self, row: &HeldItem) -> PathBuf {
        row.storage.clone().unwrap_or_else(|| self.held_root()).join(&row.deletion.id)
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

    pub(crate) fn finish_held_delete(&self, id: &str, bound: ScopeGeneration, attached: &BTreeMap<Folder, PathBuf>, shares: &[PathBuf]) -> Result<()> {
        self.change(|state| {
            let Some(row) = state.held.get(id).filter(|row| row.pending_move && row.binding == Some(bound) && row.storage.is_none()) else {
                return Ok(());
            };
            let roots = state.roots.values().map(|root| root.path.clone()).chain(shares.iter().cloned());
            let storage = self.storage_for(row.root.as_deref(), roots)?;
            let ties = self.capture_local_ties(row, attached.get(&Folder::Indexes).map(PathBuf::as_path));
            let row = state.held.get_mut(id).expect("queued hold");
            row.storage = Some(storage);
            row.ties = ties;
            Ok(())
        })?;
        self.change(|state| {
            let Some(row) = state.held.get(id).filter(|row| row.pending_move && row.binding == Some(bound)).cloned() else { return Ok(()) };
            let circle = row.deletion.circle;
            let moved = row.item.manifest.files.iter().any(|file| self.held_file(&row, file).is_ok_and(|path| path.is_file()));
            let allowed = !circle.is_group() || state.get(circle).is_some_and(|scope| {
                scope.selection.enabled && !scope.retired && scope.selection.items.get(&row.item_id) != Some(&false)
                    && (moved || scope.deletes.get(&row.publication.key()) == Some(&row.change)
                        && scope.newest_offer(&row.publication).is_none_or(|offer| offer <= row.change))
            });
            let attached_root = match (&row.root, &row.item.location) {
                (Some(path), Location::Root { folder, .. }) => attached.get(folder) == Some(path)
                    || circle.is_group() && row.publication.publisher == self.me
                        && state.roots.get(folder).is_some_and(|root| root.path == *path && root.standalone),
                (None, Location::Private) => true,
                _ => false,
            };
            let still_current = state.items.get(&row.item_id).is_some_and(|item| item.available && !item.deleted
                && item.location == row.item.location && same_content(&item.manifest, &row.item.manifest));
            if !allowed || !attached_root || !still_current {
                // A queued or recovered job cannot write a folder after its share is removed.
                // Keep a partially moved recovery entry so its bytes remain recoverable.
                if !moved {
                    state.held.remove(id);
                }
                return Ok(());
            }
            self.move_to_hold(&row)?;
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

    fn move_to_hold(&self, row: &HeldItem) -> Result<()> {
        let mut moves = Vec::new();
        for file in &row.item.manifest.files {
            let from = self.original_path(row, file)?;
            let to = self.held_file(row, file)?;
            if !from.exists() && to.exists() {
                verify_file(&to, file)?;
                continue;
            }
            let key = verify_file(&from, file)?;
            ensure!(!to.exists(), "held file already exists");
            moves.push((from, to, key));
        }
        for (from, to, key) in moves {
            create_path(to.parent().expect("held parent"))?;
            ensure!(file_key(&from)? == key, "recovery file changed during the delete");
            move_durable(&from, &to).context("could not move synced deletion into held storage on this volume")?;
        }
        Ok(())
    }

    pub(crate) fn recovery_list(&self, include_expired: bool, now: u64) -> Value {
        let state = self.state.lock().unwrap();
        let mut rows: Vec<_> = state.held.values().filter(|row| !row.pending_move && (include_expired || row.deletion.expires_at > now)).collect();
        rows.sort_by_key(|row| std::cmp::Reverse(row.change.at));
        let held_bytes = state.held.values().fold(0u64, |total, row| {
            if row.pending_move || row.restoring.is_some() || row.retry_at != 0 {
                row.item.manifest.files.iter().fold(total, |total, file| {
                    total.saturating_add(self.held_file(row, file).ok().and_then(|path| file_key(&path).ok()).map_or(0, |key| key.0))
                })
            } else {
                total.saturating_add(row.bytes())
            }
        });
        json!({"items":rows.iter().map(|row| row.row()).collect::<Vec<_>>(), "held_bytes":held_bytes,
            "files_pending":state.held.values().any(|row| row.retry_at != 0 || row.pending_move)})
    }

    pub(crate) fn held_expiry_due(&self, now: u64) -> bool {
        self.state.lock().unwrap().held.values().any(|row| {
            !row.pending_move && row.purge_due(now)
        })
    }

    pub(super) fn finish_interrupted_linked_holds(&self) -> Result<()> {
        self.change(|state| {
            state.held.retain(|_, row| {
                if !row.pending_move || row.deletion.circle.is_group() { return true; }
                let Some(file) = row.item.manifest.files.first() else { return false; };
                if self.held_file(row, file).is_ok_and(|path| verify_file(&path, file).is_ok()) {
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
                manifest: Manifest { version: 1, files: vec![file], dependencies: BTreeSet::new() },
                location: Location::Root { folder, unit },
                available: true, deleted: false, automatic: false, linked: BTreeSet::new(), incoming: false,
                directory: None, group_version: None, seen: BTreeMap::new(),
            },
            publication: publication.clone(),
            // The legacy linked record carries its original time but no retention setting.
            deletion: Deletion { id: id.clone(), circle: Circle::linked(kind), expires_at: fixed_deadline(change.at, None), target: publication },
            change, actor, root: Some(root.to_owned()), linked_share: Some(share_id.to_owned()), linked_delete: Some(delete.clone()),
            pending_move: true, binding: None, member_since: None, storage: None, announced: false,
            private, ties: LocalTies::default(),
            retry_at: 0, retry_delay: 0, restoring: None,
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
        self.move_to_hold(&row)?;
        self.change(|state| {
            state.held.get_mut(&id).expect("saved linked hold").pending_move = false;
            Ok(())
        })?;
        row.pending_move = false;
        Ok(AppliedDeletion(row))
    }

    pub(crate) fn restore_held(&self, id: &str, now: u64, attached: &BTreeMap<String, PathBuf>) -> Result<Value> {
        let plan = self.change(|state| {
            let Some(row) = state.held.get(id) else { return Ok(Err("missing_files")) };
            if row.restoring.is_none() && row.deletion.expires_at <= now { return Ok(Err("expired")); }
            if row.pending_move { return Ok(Err("missing_files")); }
            if state.items.get(&row.item_id).is_some_and(|item| item.available || !item.deleted)
                || row.restoring.is_none() && row.root.is_some() && row.item.manifest.files.iter().any(|file| {
                    self.original_path(row, file).is_ok_and(|p| fs::symlink_metadata(p).is_ok())
                })
            {
                return Ok(Err("conflict"));
            }
            let root = row.root.clone().filter(|path| {
                let Location::Root { folder, .. } = row.item.location else { return false };
                let link = row.linked_share.as_deref().unwrap_or(folder.name());
                attached.get(link) == Some(path) || row.deletion.circle.is_group()
                    && state.roots.get(&folder).is_some_and(|root| root.standalone && &root.path == path)
                    && state.get(row.deletion.circle).is_some_and(|scope| !scope.retired && scope.selected(&row.item_id, &row.item))
            });
            if !row.deletion.circle.is_group() && root.is_none() { return Ok(Err("conflict")); }
            if row.restoring.as_ref().is_some_and(|target| target.root.is_some() && target.root != root) {
                return Ok(Err("conflict"));
            }
            let row = state.held.get_mut(id).expect("known hold");
            let target = row.restoring.get_or_insert_with(|| RestoreTarget { directory: ItemId(format!("{RESTORE_DIRECTORY}{}", token())), root }).clone();
            Ok(Ok((row.clone(), target)))
        })?;
        let (row, target) = match plan {
            Ok(plan) => plan,
            Err(reason) => return Ok(json!({"ok":false,"reason":reason})),
        };
        let base = self.private.join("items").join(&target.directory.0);
        let mut item = row.item.clone();
        let circle = row.deletion.circle;
        if target.root.is_none() {
            item.location = Location::Private;
            item.directory = Some(target.directory);
        }
        item.available = true;
        item.deleted = false;
        item.incoming = false;
        item.linked.clear();
        item.group_version = None;
        if circle.is_group() {
            item.origin = Origin::Group(GroupPublication { circle, publisher: row.publication.publisher.clone(), item: row.publication.item_id.clone() });
        }
        item.manifest.version = item.manifest.version.saturating_add(1);
        let at = now.max(row.change.at.saturating_add(1));
        let mut moves = Vec::new();
        for file in &item.manifest.files {
            let from = self.held_file(&row, file)?;
            let root = target.root.clone().unwrap_or_else(|| base.join(file.folder.name()));
            let Some(to) = recovery_path(&row, &root, &file.path) else { return Ok(json!({"ok":false,"reason":"missing_files"})) };
            if from.exists() {
                if to.exists() { return Ok(json!({"ok":false,"reason":"conflict"})); }
                if verify_file(&from, file).is_err() { return Ok(json!({"ok":false,"reason":"missing_files"})); }
                moves.push((from, to));
            } else if verify_file(&to, file).is_err() {
                return Ok(json!({"ok":false,"reason":"missing_files"}));
            }
        }
        for (from, to) in moves {
            create_path(to.parent().expect("restore parent"))?;
            move_durable(&from, &to).context("could not restore held file on this volume")?;
        }
        for file in &mut item.manifest.files {
            let path = if target.root.is_some() { self.original_path(&row, file)? } else { managed_path(&base, file.folder, &file.path)? };
            item.seen.entry(file.folder).or_default().insert(file.path.clone(), file_key(&path)?);
            file.entry = file.entry.next(&self.me, at, file.entry.hash.clone(), file.entry.size, false);
        }
        self.change(|state| {
            if circle.is_group() {
                state.items.insert(row.item_id.clone(), item);
                if let Some(scope) = state.circles.iter_mut().find(|scope| scope.circle == circle) {
                    scope.serving.clear_delete(&row.item_id);
                }
                state.refresh(None);
            }
            state.held.remove(id);
            Ok(())
        })?;
        let _ = fs::remove_dir_all(self.held_directory(&row));
        Ok(json!({"ok":true,"itemId":row.item_id,"ties":row.ties}))
    }

    pub(crate) fn purge_held(&self, id: Option<&str>, now: u64, expired_only: bool) -> Result<Value> {
        self.change(|state| {
            let mut purged = 0;
            state.held.retain(|key, row| {
                if row.pending_move || id.is_some_and(|id| id != key)
                    || expired_only && !row.purge_due(now)
                {
                    return true;
                }
                let drop_files = |path: PathBuf| fs::remove_dir_all(path).or_else(|error| {
                    if error.kind() == ErrorKind::NotFound { Ok(()) } else { Err(error) }
                });
                let removed = row.restoring.as_ref().map_or(Ok(()), |target| {
                    if target.root.is_some() {
                        let moved = row.item.manifest.files.iter().any(|file| {
                            self.held_file(row, file).is_ok_and(|held| !held.exists())
                                && self.original_path(row, file).is_ok_and(|path| path.exists())
                        });
                        return if moved {
                            Err(std::io::Error::other("restore to the shared folder is in progress"))
                        } else { Ok(()) };
                    }
                    drop_files(self.private.join("items").join(&target.directory.0))
                }).and_then(|()| drop_files(self.held_directory(row)));
                if removed.is_err() {
                    row.retry_delay = (row.retry_delay.saturating_mul(2)).clamp(FIRST_RETRY_MS, MAX_RETRY_MS);
                    row.retry_at = now.saturating_add(row.retry_delay);
                    return true;
                }
                purged += 1;
                false
            });
            Ok(json!({"count":purged,"files_pending":state.held.values().any(|row| row.retry_at != 0 || row.pending_move)}))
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

fn zim_id(path: &Path) -> Option<String> {
    let mut header = [0u8; 24];
    fs::File::open(path).ok()?.read_exact(&mut header).ok()?;
    if header[..4] != 0x044D495Au32.to_le_bytes() { return None; }
    let id = data_encoding::HEXLOWER.encode(&header[8..24]);
    Some(format!("{}-{}-{}-{}-{}", &id[..8], &id[8..12], &id[12..16], &id[16..20], &id[20..]))
}

fn verify_file(path: &Path, file: &ManifestFile) -> Result<(u64, i64)> {
    let canonical = fs::canonicalize(path)?;
    ensure!(canonical == path, "recovery path contains a symlink");
    let key = file_key(path)?;
    ensure!(key.0 == file.entry.size && hash_file(path)? == file.entry.hash && file_key(path)? == key,
        "recovery file changed before the delete");
    Ok(key)
}

fn recovery_path(row: &HeldItem, base: &Path, path: &str) -> Option<PathBuf> {
    if row.linked_share.is_some() {
        // A linked path has already passed that share's hidden-file policy.
        safe_join_with(base, path, &[path.to_owned()])
    } else {
        safe_join_with(base, path, &[])
    }
}

fn fixed_deadline(at: u64, preference: Option<u64>) -> u64 {
    let days = preference.filter(|days| matches!(days, 7 | 30 | 90)).unwrap_or(30);
    at.saturating_add(days * DAY_MS)
}

fn move_durable(from: &Path, to: &Path) -> Result<()> {
    fs::rename(from, to)?;
    sync_directory(from.parent().context("no source directory")?)?;
    sync_directory(to.parent().context("no destination directory")?)?;
    Ok(())
}

fn create_path(path: &Path) -> Result<()> {
    match fs::symlink_metadata(path) {
        Ok(meta) => ensure!(meta.is_dir() && fs::canonicalize(path)? == path, "recovery directory contains a symlink"),
        Err(error) if error.kind() == ErrorKind::NotFound => {
            create_path(path.parent().context("no recovery directory parent")?)?;
            create_catalogue_dir(path)?;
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
    use cache_store::Hash;

    #[test]
    fn deadlines_use_the_current_device_preference_and_default_to_thirty_days() {
        let temp = tempfile::tempdir().unwrap();
        let catalogue = Catalogue::open(temp.path(), "device".into()).0;
        let prefs = temp.path().join("preferences.json");
        let at = 123;
        assert_eq!(catalogue.delete_deadline(at), at + 30 * DAY_MS);
        for (value, days) in [(json!(7), 7), (json!(90), 90), (json!(30), 30), (json!(10), 30), (json!("7"), 30)] {
            fs::write(&prefs, json!({"deletedItemRetentionDays":value}).to_string()).unwrap();
            assert_eq!(catalogue.delete_deadline(at), at + days * DAY_MS);
        }
    }

    #[test]
    fn expiry_retries_failed_unlinks_with_increasing_delay_and_preserves_the_deadline() {
        let temp = tempfile::tempdir().unwrap();
        let device = temp.path().join("device");
        let root = temp.path().join("models");
        fs::create_dir(&device).unwrap();
        fs::create_dir(&root).unwrap();
        fs::write(root.join("model.gguf"), b"model").unwrap();
        let catalogue = Catalogue::open(&device, "device".into()).0;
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
        let restarted = Catalogue::open(&device, "device".into()).0;
        let replay = restarted.hold_linked_file(("models", &root), file, &delete,
            DeleteActor { member: "Sender".into(), group: "Models".into() }, &shares, false).unwrap();
        assert_eq!(held.key(), replay.key());
        assert_eq!(restarted.recovery_list(true, at)["items"].as_array().unwrap().len(), 1);
        assert_eq!(restarted.recovered_deletions_to_announce(false).len(), 1);
        assert!(held.log_line().contains("kind=Model by=sender member=- group=-"));
        assert!(!held.log_line().contains("model.gguf"));
        drop(restarted);
        catalogue.recovery_announced(held.id()).unwrap();
        let row = catalogue.recovery_list(true, at)["items"][0].clone();
        let id = row["id"].as_str().unwrap();
        let deadline = at + 30 * DAY_MS;
        assert_eq!(catalogue.restore_held(id, deadline, &BTreeMap::new()).unwrap()["reason"], "expired");
        let directory = catalogue.held_root().join(id);
        let saved = catalogue.held_root().join("test-held-aside");
        fs::rename(&directory, &saved).unwrap();
        fs::write(&directory, b"unlink blocker").unwrap();
        let cleanup = deadline - DAY_MS;
        assert_eq!(catalogue.purge_held(None, cleanup, false).unwrap(), json!({"count":0,"files_pending":true}));
        assert_eq!(catalogue.state.lock().unwrap().held[id].retry_at, cleanup + FIRST_RETRY_MS);
        assert_eq!(catalogue.recovery_list(true, cleanup)["items"][0]["expiresAt"], deadline);
        assert!(!catalogue.held_expiry_due(cleanup + 1));
        assert_eq!(catalogue.purge_held(None, cleanup + 1, true).unwrap()["count"], 0);
        assert_eq!(catalogue.state.lock().unwrap().held[id].retry_delay, FIRST_RETRY_MS);
        let retry = cleanup + FIRST_RETRY_MS;
        assert!(catalogue.held_expiry_due(retry), "a failed manual purge retries before the expiry date");
        assert_eq!(catalogue.purge_held(None, retry, true).unwrap()["count"], 0);
        assert_eq!(catalogue.state.lock().unwrap().held[id].retry_at, retry + FIRST_RETRY_MS * 2);
        fs::remove_file(&directory).unwrap();
        fs::rename(&saved, &directory).unwrap();
        assert_eq!(catalogue.purge_held(None, retry + FIRST_RETRY_MS * 2, true).unwrap(), json!({"count":1,"files_pending":false}));
        assert_eq!(catalogue.recovery_list(true, deadline)["held_bytes"], 0);
    }
}
