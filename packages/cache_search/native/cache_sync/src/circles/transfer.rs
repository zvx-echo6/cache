use super::*;
use crate::{
    group_serving::{Publication, PublicationVersion, Record, RecordOperation, ViewRevision},
    group_sync::ScopeGeneration,
};
use cache_store::{keys::PublicKey, ExportMode, Hash, Store};

const TRANSFER_DIRECTORY: &str = "transfer-";

/// A roster renewal leaves this identity intact. Re-admission after removal
/// creates a different member, even when it uses the same device key.
pub(crate) type MemberStamp = (u64, u32);
pub(crate) type CurrentMembers = BTreeMap<GroupId, BTreeMap<String, MemberStamp>>;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct GroupOffer {
    pub rows: Vec<Record>,
    pub inline_cap: Option<u64>,
}

impl GroupOffer {
    fn first(&self) -> &Record {
        &self.rows[0]
    }

    fn manifest(&self, kind: Kind) -> Result<Manifest> {
        let first = self.rows.first().ok_or(Refused)?;
        let files = self.rows.iter().map(|record| {
            let file = record.file.as_ref().ok_or(Refused)?;
            let folder = file.component.folder();
            ensure!(
                record.publication == first.publication && record.revision == first.revision
                    && record.publication_version == first.publication_version
                    && record.item_revision == first.item_revision
                    && record.dependencies == first.dependencies
                    && record.operation == RecordOperation::Upsert
                    && folder.kind() == Some(kind) && folder.valid(&file.relative_path)
                    && !file.relative_path.contains('\0') && file.size <= i64::MAX as u64
                    && safe_join_with(Path::new(""), &file.relative_path, &[]).is_some(),
                Refused
            );
            Ok(ManifestFile {
                folder,
                path: file.relative_path.clone(),
                entry: Entry {
                    hash: file.hash.to_hex(), size: file.size, deleted: false,
                    ver: Ver { at: first.item_revision, by: first.publication.publisher.clone() },
                    hist: Vec::new(), ctr: 0,
                },
            })
        }).collect::<Result<Vec<_>>>()?;
        for pair in files.windows(2) {
            ensure!((pair[0].folder, &pair[0].path) < (pair[1].folder, &pair[1].path), Refused);
        }
        check_item_unit(kind, &files)?;
        Ok(Manifest { version: first.item_revision, files, dependencies: BTreeSet::new() })
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct Received {
    clock: PublicationVersion,
    item_revision: u64,
    operation: RecordOperation,
    id: ItemId,
    offer: Option<GroupOffer>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    retired: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    deleted_here: bool,
}

impl Received {
    fn active(&self) -> bool {
        self.operation == RecordOperation::Upsert && !self.retired && !self.deleted_here
    }
}

impl Item {
    fn has_link(&self, linked: &BTreeSet<Folder>) -> bool {
        self.manifest.files.iter().any(|file| linked.contains(&file.folder) && self.linked.contains(&file.path))
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct PeerView {
    pub generation: ScopeGeneration,
    pub view: ViewRevision,
    member: MemberStamp,
    publications: BTreeMap<String, Received>,
}

/// A transfer names its actual offer and route. The hash only names bytes.
#[derive(Clone)]
pub(crate) struct GroupTransfer {
    pub circle: Circle,
    pub peer: PublicKey,
    pub generation: ScopeGeneration,
    pub view: ViewRevision,
    pub id: ItemId,
    pub offer: GroupOffer,
    pub manifest: Manifest,
}

/// When a linked root held the previous version, its paths are retired after
/// the catalogue commits the next version. The record survives a stop between
/// the catalogue write and filesystem cleanup.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct RootRetirement {
    pub folder: Folder,
    pub unit: String,
    pub root: PathBuf,
    pub files: Vec<ManifestFile>,
    #[serde(default)]
    follow_linked: bool,
}

impl RootRetirement {
    pub(crate) fn admits_linked_version(&self, old: &Entry, candidate: &Entry) -> bool {
        !candidate.deleted && ((candidate.hash == old.hash && candidate.size == old.size)
            || self.follow_linked && candidate.ver.by == old.ver.by && candidate.saw(&old.ver))
    }

    pub(crate) fn verified_paths(&self, linked: &Index) -> Result<Option<Vec<PathBuf>>> {
        if !fs::symlink_metadata(&self.root).is_ok_and(|meta| meta.is_dir()) {
            return Ok(None);
        }
        let mut paths = Vec::new();
        for file in &self.files {
            let path = safe_join_with(&self.root, &file.path, &[]).ok_or(Refused)?;
            if !path.ancestors().skip(1).take_while(|p| *p != self.root)
                .all(|p| fs::symlink_metadata(p).is_ok_and(|meta| meta.is_dir()))
            {
                // The package directory can have been completely removed.
                ensure!(!path.ancestors().skip(1).take_while(|p| *p != self.root)
                    .any(|p| fs::symlink_metadata(p).is_ok_and(|meta| meta.is_symlink())), Refused);
                if !path.exists() {
                    continue;
                }
                bail!(Refused);
            }
            match file_key(&path) {
                Ok(key) => {
                    let hash = hash_file(&path)?;
                    let matches = |entry: &Entry| key.0 == entry.size && hash == entry.hash;
                    // A linked apply can update its index before the inventory
                    // sees it. A verified successor from the same author is
                    // part of the old installation when it is replaced.
                    let from_link = linked.files.get(&file.path)
                        .is_some_and(|entry| self.admits_linked_version(&file.entry, entry) && matches(entry));
                    if (!matches(&file.entry) && !from_link) || file_key(&path)? != key {
                        return Ok(Some(Vec::new()));
                    }
                    paths.push(path);
                }
                Err(error) if error.downcast_ref::<std::io::Error>().is_some_and(|io| io.kind() == ErrorKind::NotFound) => (),
                Err(error) => return Err(error),
            }
        }
        Ok(Some(paths))
    }
}

impl State {
    pub(super) fn active_group_routes(&self, id: &ItemId) -> BTreeSet<Circle> {
        self.circles.iter().filter(|scope| {
            scope.circle.is_group() && scope.selection.enabled && !scope.retired
                && scope.selection.items.get(id) != Some(&false)
                && (scope.incoming.values().any(|peer| peer.publications.values().any(|p| {
                    p.id == *id && p.active()
                })) || !scope.serving.deleted_by_member(id) && self.items.get(id).is_some_and(|item| {
                    item.available && scope.selected(id, item)
                        && (!item.incoming || matches!(&item.origin, Origin::Group(source) if source.circle != scope.circle))
                }))
        }).map(|scope| scope.circle).collect()
    }

    pub(super) fn suppress_received(&mut self, id: &ItemId, active: &BTreeSet<Circle>) {
        for scope in &mut self.circles {
            for (publisher, peer) in &mut scope.incoming {
                for (item_id, publication) in peer.publications.iter_mut().filter(|(_, row)| row.id == *id) {
                    if active.contains(&scope.circle) && publication.active() {
                        let source = Publication { publisher: publisher.clone(), item_id: item_id.clone() };
                        scope.serving.record_received_delete(id, source, publication.clock, publication.item_revision);
                    }
                    publication.deleted_here = true;
                    publication.offer = None;
                }
            }
        }
    }

    fn accept_received_delete(&mut self, circle: Circle, source: &Publication, clock: PublicationVersion, version: u64, me: &str, deletions: &mut Vec<(ItemId, u64)>) {
        let scope = self.get_or_insert(circle);
        if source.publisher == me {
            let id = ItemId(source.item_id.clone());
            if scope.serving.accept_delete(&id, clock, version) {
                deletions.push((id, version));
            }
            return;
        }
        if let Some(row) = scope.incoming.get_mut(&source.publisher)
            .and_then(|view| view.publications.get_mut(&source.item_id))
            .filter(|row| row.clock == clock && row.item_revision == version && row.active())
        {
            row.deleted_here = true;
            row.offer = None;
            deletions.push((row.id.clone(), version));
        }
    }

    fn id_for_publication(&self, circle: Circle, source: &Publication) -> Option<ItemId> {
        self.circles.iter().filter(|scope| scope.circle.kind == circle.kind)
            .filter_map(|scope| scope.incoming.get(&source.publisher)?.publications.get(&source.item_id))
            .map(|row| row.id.clone()).next()
            .or_else(|| self.items.iter().find(|(_, item)| {
                item.kind == circle.kind && matches!(&item.origin, Origin::Group(source_item)
                    if source_item.publisher == source.publisher && source_item.item == source.item_id)
            }).map(|(id, _)| id.clone()))
    }

    fn linked_item_for_offer(&self, kind: Kind, sender: &str, manifest: &Manifest) -> Option<ItemId> {
        let mut candidates = self.items.iter().filter(|(id, item)| {
            item.kind == kind && item.origin == Origin::Linked && item.available
                && matches!(item.location, Location::Root { .. })
                && !item.linked.is_empty()
                && item.manifest.files.iter().all(|file| item.linked.contains(&file.path) && file.entry.ver.by == sender)
                && same_content(&item.manifest, manifest)
                && !self.circles.iter().any(|scope| scope.incoming.values().any(|peer|
                    peer.publications.values().any(|row| row.id == **id)))
        });
        let (id, _) = candidates.next()?;
        candidates.next().is_none().then(|| id.clone())
    }

    fn root_retirement(&self, id: &ItemId, follow_linked: bool) -> Option<RootRetirement> {
        let item = self.items.get(id)?;
        let Location::Root { folder, unit } = &item.location else { return None };
        Some(RootRetirement { folder: *folder, unit: unit.clone(), root: self.roots.get(folder)?.path.clone(),
            files: item.manifest.files.clone(), follow_linked })
    }

    fn check_transfer(&self, transfer: &GroupTransfer) -> Result<&Received, Refused> {
        let scope = self.get(transfer.circle).ok_or(Refused)?;
        let peer = scope.incoming.get(&transfer.peer.to_string()).ok_or(Refused)?;
        let id = &transfer.offer.first().publication.item_id;
        let publication = peer.publications.get(id).ok_or(Refused)?;
        if scope.retired || !scope.selection.enabled || scope.selection.items.get(&transfer.id) == Some(&false)
            || peer.generation != transfer.generation || peer.view != transfer.view
            || scope.selection_generation != transfer.generation.selection()
            || publication.id != transfer.id || publication.retired || publication.deleted_here
            || publication.offer.as_ref() != Some(&transfer.offer)
        {
            return Err(Refused);
        }
        Ok(publication)
    }
}

impl CircleState {
    pub(super) fn restrict_received(&mut self, selection: &Selection) {
        for peer in self.incoming.values_mut() {
            for row in peer.publications.values_mut() {
                let now_allowed = selection.enabled && selection.items.get(&row.id) != Some(&false);
                let was_allowed = self.selection.enabled && self.selection.items.get(&row.id) != Some(&false);
                if !now_allowed {
                    row.retired = true;
                    row.offer = None;
                } else if !was_allowed {
                    row.deleted_here = false;
                }
            }
        }
    }
}

impl Catalogue {
    pub(crate) fn has_linked_group_items(&self, folder: Folder) -> bool {
        let state = self.state.lock().unwrap();
        state.circles.iter().flat_map(|scope| scope.incoming.values()).any(|view| {
            view.publications.values().any(|row| state.items.get(&row.id).is_some_and(|item| {
                matches!(item.location, Location::Root { folder: root, .. } if root == folder)
            }))
        })
    }

    pub(super) fn adopt_linked_installations(&self, state: &mut State, folder: Folder) -> Vec<PathBuf> {
        let mut changes = Vec::new();
        for (id, item) in state.items.iter().filter(|(_, item)| item.incoming && item.available && item.location == Location::Private) {
            let Origin::Group(source) = &item.origin else { continue };
            if !item.manifest.files.iter().all(|file| file.folder == folder) {
                continue;
            }
            let Some(root_id) = state.linked_item_for_offer(item.kind, &source.publisher, &item.manifest) else { continue };
            if state.circles.iter().any(|scope| scope.circle.is_group() && scope.revisions.contains_key(&root_id)) {
                continue;
            }
            changes.push((id.clone(), root_id, self.item_directory(id, item)));
        }
        let mut garbage = Vec::new();
        for (id, root, path) in changes {
            let Some(mut linked) = state.items.remove(&root) else { continue };
            let previous = state.items.get(&id).expect("known item");
            linked.origin = previous.origin.clone();
            linked.incoming = true;
            linked.manifest.version = previous.manifest.version;
            linked.group_version = previous.group_version;
            state.items.insert(id, linked);
            garbage.push(path);
        }
        garbage
    }

    pub(crate) fn pending_root_retirements(&self) -> BTreeMap<ItemId, RootRetirement> {
        self.state.lock().unwrap().retiring_roots.clone()
    }

    pub(crate) fn finish_root_retirement(&self, id: &ItemId) -> Result<()> {
        self.change(|state| {
            state.retiring_roots.remove(id);
            Ok(())
        })
    }

    pub(crate) fn group_exchange_circles(&self) -> Vec<(Circle, bool)> {
        self.state.lock().unwrap().circles.iter().filter_map(|scope| {
            (scope.circle.is_group() && crate::group_serving::serves_kind(scope.circle.kind)
                && (scope.selection.enabled || scope.has_markers()))
                .then_some((scope.circle, scope.selection.enabled))
        }).collect()
    }

    pub(crate) fn reconcile_group_members(&self, members: &CurrentMembers) -> Result<()> {
        if !self.available {
            return Ok(());
        }
        self.group_hints.lock().unwrap().retain(|(circle, peer), _| match circle.audience {
            Audience::Group(group) => members.get(&group).is_some_and(|roster| roster.contains_key(&peer.to_string())),
            Audience::Linked => false,
        });
        self.change(|state| {
            for scope in &mut state.circles {
                let Audience::Group(group) = scope.circle.audience else { continue };
                let roster = members.get(&group);
                scope.retired = roster.is_none();
                for (peer, mirror) in &mut scope.incoming {
                    if roster.and_then(|m| m.get(peer)) != Some(&mirror.member) {
                        for publication in mirror.publications.values_mut() {
                            publication.retired = true;
                            publication.offer = None;
                        }
                    }
                }
            }
            Ok(())
        })
    }

    pub(crate) fn received_view(&self, circle: Circle, peer: PublicKey, generation: ScopeGeneration) -> Option<ViewRevision> {
        self.state.lock().unwrap().get(circle)?.incoming.get(&peer.to_string())
            .filter(|view| view.generation == generation).map(|view| view.view)
    }

    pub(crate) fn notice_group_view(&self, circle: Circle, peer: PublicKey, view: ViewRevision) {
        let known = self.state.lock().unwrap().get(circle).and_then(|scope| scope.incoming.get(&peer.to_string()))
            .map(|mirror| mirror.view);
        if known.is_some_and(|known| known.epoch == view.epoch && known.revision >= view.revision) {
            return;
        }
        let mut hints = self.group_hints.lock().unwrap();
        let (observed, last) = hints.entry((circle, peer)).or_insert((0, view));
        if *observed == 0 || *last != view {
            *observed += 1;
            *last = view;
            self.group_wake.notify_one();
        }
    }

    pub(crate) fn group_hint(&self, circle: Circle, peer: PublicKey) -> u64 {
        self.group_hints.lock().unwrap().get(&(circle, peer)).map_or(0, |(observed, _)| *observed)
    }

    pub(crate) fn group_view_current(&self, circle: Circle, peer: PublicKey, since: u64, view: ViewRevision) -> bool {
        self.group_hints.lock().unwrap().get(&(circle, peer))
            .is_none_or(|(observed, hint)| *observed <= since || *hint == view)
    }

    /// Commit only a whole remote view. List omission drops a provider's offer
    /// without changing the installed item's membership.
    pub(crate) fn accept_group_view(&self, snapshot: super::super::group_transfer::ReceivedView) -> Result<()> {
        let garbage = self.change(|state| {
            let circle = snapshot.request.circle;
            let sender = snapshot.peer.to_string();
            let scope = state.get(circle).ok_or(Refused)?;
            ensure!(scope.selection.enabled && !scope.retired
                && scope.selection_generation == snapshot.generation.selection(), Refused);
            let mut publications = scope.incoming.get(&sender).map(|mirror| mirror.publications.clone()).unwrap_or_default();
            if snapshot.fresh {
                for publication in publications.values_mut() {
                    publication.offer = None;
                }
            }
            let mut deletions = Vec::new();
            for (source, rows) in snapshot.publications {
                let row = rows.first().ok_or(Refused)?;
                if source.publisher != sender {
                    // Replicas cannot revive another member's offer and
                    // cannot relay a withdrawal. Active members may delete
                    // the specific version they installed.
                    if row.operation == RecordOperation::Delete && !row.publication_version.is_legacy() {
                        state.accept_received_delete(circle, &source, row.publication_version, row.item_revision, &self.me, &mut deletions);
                    }
                    continue;
                }
                if row.publication_version.generation == 0 || row.publication_version.version == 0
                    || source.item_id.is_empty() || source.item_id.len() > 256
                {
                    continue;
                }
                let old = publications.get(&source.item_id);
                if old.is_some_and(|old| row.publication_version < old.clock
                    || (row.publication_version == old.clock && row.operation != old.operation))
                {
                    continue;
                }
                if row.operation != RecordOperation::Upsert && old.is_none() {
                    continue;
                }
                let clock = row.publication_version;
                let item_revision = row.item_revision;
                let operation = row.operation;
                let (mut offer, linked_item) = if operation == RecordOperation::Upsert {
                    let offer = GroupOffer { rows, inline_cap: snapshot.inline_cap };
                    let manifest = offer.manifest(circle.kind)?;
                    let linked_item = snapshot.linked.then(|| state.linked_item_for_offer(circle.kind, &sender, &manifest)).flatten();
                    (Some(offer), linked_item)
                } else {
                    (None, None)
                };
                let id = old.map(|old| old.id.clone()).or_else(|| state.id_for_publication(circle, &source))
                    .or(linked_item).unwrap_or_else(|| ItemId(token()));
                if operation == RecordOperation::Delete {
                    deletions.push((id.clone(), item_revision));
                }
                let deleted_here = old.is_some_and(|old| old.deleted_here && clock <= old.clock);
                let retired = state.get(circle).is_some_and(|scope| scope.selection.items.get(&id) == Some(&false));
                if retired || deleted_here {
                    offer = None;
                } else if let Some(item) = state.items.get_mut(&id).filter(|item| item.location != Location::Private) {
                    if let Some(ref current) = offer {
                        if same_content(&item.manifest, &current.manifest(circle.kind)?) {
                            item.group_version = Some(item_revision);
                        }
                    }
                }
                let publication = Received {
                    clock, item_revision, operation, id, offer, retired, deleted_here,
                };
                publications.insert(source.item_id, publication);
            }
            state.get_or_insert(circle).incoming.insert(sender, PeerView {
                generation: snapshot.generation, view: snapshot.view, member: snapshot.member, publications,
            });
            let mut garbage = Vec::new();
            for (id, version) in deletions {
                if !state.active_group_routes(&id).is_empty() {
                    continue;
                }
                let Some(item) = state.items.get(&id).filter(|item| item.manifest.version <= version
                    && !item.has_link(&snapshot.linked_folders)) else {
                    continue;
                };
                if let Some(retirement) = state.root_retirement(&id, false) {
                    state.retiring_roots.insert(id.clone(), retirement);
                } else if item.incoming {
                    if item.manifest.files.iter().any(|file| file.entry.ver.by == self.me) {
                        continue;
                    }
                    garbage.push(self.item_directory(&id, item));
                }
                let item = state.items.get_mut(&id).expect("known item");
                item.available = false;
                item.deleted = true;
            }
            state.refresh(None);
            Ok(garbage)
        })?;
        for path in garbage {
            self.remove_transfer_directory(&path);
        }
        Ok(())
    }

    pub(crate) fn group_transfers(&self, circle: Circle, peer: PublicKey, generation: ScopeGeneration, view: ViewRevision, linked: &BTreeSet<Folder>) -> Vec<GroupTransfer> {
        let state = self.state.lock().unwrap();
        let Some(mirror) = state.get(circle).and_then(|scope| scope.incoming.get(&peer.to_string())) else { return Vec::new() };
        mirror.publications.values().filter_map(|publication| {
            let offer = publication.offer.clone()?;
            let mut manifest = offer.manifest(circle.kind).ok()?;
            for dependency in &offer.first().dependencies {
                let id = state.id_for_publication(circle, dependency)?;
                if !state.active_group_routes(&id).contains(&circle) || !state.items.get(&id)?.available {
                    return None;
                }
                manifest.dependencies.insert(id);
            }
            let transfer = GroupTransfer { circle, peer, generation, view, id: publication.id.clone(), offer, manifest };
            state.check_transfer(&transfer).ok()?;
            if state.items.get(&transfer.id).is_some_and(|item| item.available
                && (item.has_link(linked)
                    || item.group_version.is_some_and(|version| version >= transfer.manifest.version)
                    || same_content(&item.manifest, &transfer.manifest)))
            {
                return None;
            }
            Some(transfer)
        }).collect()
    }

    pub(crate) fn validate_group_transfer(&self, transfer: &GroupTransfer) -> Result<(), Refused> {
        self.state.lock().unwrap().check_transfer(transfer).map(|_| ())
    }

    pub(crate) fn begin_group_install(&self) -> Result<StagedItem> {
        self.begin_staging(TRANSFER_DIRECTORY)
    }

    pub(crate) fn stage_group_file(&self, stage: &StagedItem, file: &ManifestFile, hash: Hash, store: &Store) -> Result<()> {
        let root = stage.path.join(file.folder.name());
        let path = safe_join_with(&root, &file.path, &[]).ok_or(Refused)?;
        ensure!(file.folder.valid(&file.path) && hash == file.entry.hash.parse::<Hash>()?, Refused);
        store.export(&hash, &path, ExportMode::Move)?;
        let path = managed_path(&stage.path, file.folder, &file.path)?;
        ensure!(file_key(&path)?.0 == file.entry.size && hash_file(&path)? == file.entry.hash, Refused);
        ensure!(store.add_path(&path, cache_store::ImportMode::Reference)?.hash == hash, Refused);
        fs::File::open(&path)?.sync_all()?;
        for dir in path.ancestors().skip(1).take_while(|dir| *dir != stage.path) {
            sync_directory(dir)?;
        }
        Ok(())
    }

    pub(crate) fn seal_group_install(&self, transfer: &GroupTransfer, stage: StagedItem) -> Result<SealedGroupInstall> {
        let mut seen: BTreeMap<Folder, Seen> = BTreeMap::new();
        for file in &transfer.manifest.files {
            let path = managed_path(&stage.path, file.folder, &file.path)?;
            let key = file_key(&path)?;
            ensure!(file.entry.size == key.0 && hash_file(&path)? == file.entry.hash && file_key(&path)? == key, Refused);
            seen.entry(file.folder).or_default().insert(file.path.clone(), key);
        }
        sync_directory(&stage.path)?;
        sync_directory(stage.path.parent().unwrap())?;
        Ok(SealedGroupInstall { stage, seen })
    }

    fn has_local_group_edit(&self, id: &ItemId, item: &Item) -> bool {
        item.manifest.files.iter().any(|file| {
            if file.entry.ver.by == self.me {
                return true;
            }
            if item.location != Location::Private {
                return false;
            }
            // A write can have landed since the last inventory scan. Only
            // preserve it as a separate local copy if its content differs.
            let base = self.item_directory(id, item);
            let Ok(path) = managed_path(&base, file.folder, &file.path) else { return false };
            let old = item.seen.get(&file.folder).and_then(|keys| keys.get(&file.path)).copied();
            if file_key(&path).ok() == old {
                return false;
            }
            hash_file(&path).is_ok_and(|hash| hash != file.entry.hash)
        })
    }

    pub(crate) fn commit_group_install(&self, transfer: &GroupTransfer, sealed: SealedGroupInstall, linked: &BTreeSet<Folder>) -> Result<()> {
        let SealedGroupInstall { mut stage, seen } = sealed;
        for file in &transfer.manifest.files {
            let path = managed_path(&stage.path, file.folder, &file.path)?;
            ensure!(seen.get(&file.folder).and_then(|keys| keys.get(&file.path)) == Some(&file_key(&path)?), Refused);
        }
        let source = &transfer.offer.first().publication;
        // Once a catalogue replacement has started, an I/O failure can
        // leave either complete catalogue on disk. Startup prunes orphans.
        stage.admitted = true;
        let (used, old_dir) = self.change(|state| {
            state.check_transfer(transfer)?;
            let mut old_dir = None;
            if let Some(item) = state.items.get(&transfer.id) {
                if item.available && (item.group_version.is_some_and(|version| version >= transfer.manifest.version)
                    || same_content(&item.manifest, &transfer.manifest))
                {
                    return Ok((false, None));
                }
                let root = match item.location {
                    Location::Root { folder, .. } => Some(folder),
                    Location::Private => None,
                };
                ensure!(!item.has_link(linked), Refused);
                if item.available && self.has_local_group_edit(&transfer.id, item) {
                    // Keep a concurrent local edit, as linked sync does.
                    // The new group version owns the original catalogue ID.
                    let mut local = item.clone();
                    if local.location == Location::Private && local.directory.is_none() {
                        local.directory = Some(transfer.id.clone());
                    }
                    local.origin = Origin::Local;
                    local.incoming = false;
                    local.automatic = false;
                    local.group_version = None;
                    local.kept_local = true;
                    local.linked.clear();
                    state.items.insert(ItemId(token()), local);
                } else if root.is_some() {
                    if let Some(retirement) = state.root_retirement(&transfer.id, true) {
                        state.retiring_roots.insert(transfer.id.clone(), retirement);
                    }
                } else {
                    old_dir = Some(self.item_directory(&transfer.id, item));
                }
            }
            let origin = state.items.get(&transfer.id).filter(|item| matches!(item.origin, Origin::Group(_)))
                .map(|item| item.origin.clone()).unwrap_or_else(|| Origin::Group(GroupPublication {
                circle: transfer.circle, publisher: source.publisher.clone(), item: source.item_id.clone(),
            }));
            state.items.insert(transfer.id.clone(), Item {
                kind: transfer.circle.kind, origin, manifest: transfer.manifest.clone(),
                location: Location::Private, available: true, deleted: false, automatic: false,
                linked: BTreeSet::new(), incoming: true, directory: Some(stage.id.clone()),
                group_version: Some(transfer.manifest.version), kept_local: false, seen,
            });
            state.refresh(None);
            Ok((true, old_dir))
        })?;
        stage.admitted = used;
        if let Some(path) = old_dir {
            self.remove_transfer_directory(&path);
        }
        Ok(())
    }

    pub(super) fn remove_transfer_directory(&self, path: &Path) {
        let items = self.private.join("items");
        if path.parent() == Some(items.as_path()) && fs::symlink_metadata(items).is_ok_and(|meta| meta.is_dir())
            && path.file_name().is_some_and(|name| name.to_string_lossy().starts_with(TRANSFER_DIRECTORY))
            && fs::symlink_metadata(path).is_ok_and(|meta| meta.is_dir())
        {
            let _ = fs::remove_dir_all(path);
        }
    }

    pub(super) fn recover_group_installs(&self) {
        if !self.available {
            return;
        }
        let state = self.state.lock().unwrap();
        let keep: BTreeSet<_> = state.items.iter().filter(|(_, item)| !item.deleted && item.directory.is_some())
            .map(|(id, item)| self.item_directory(id, item)).collect();
        let items = self.private.join("items");
        if fs::symlink_metadata(&items).is_ok_and(|meta| meta.is_dir()) {
            let Ok(dirs) = fs::read_dir(items) else { return };
            for dir in dirs.flatten() {
                if !keep.contains(&dir.path()) {
                    self.remove_transfer_directory(&dir.path());
                }
            }
        }
    }

    pub(crate) fn group_item_status(&self, linked: &BTreeSet<Folder>) -> serde_json::Value {
        let state = self.state.lock().unwrap();
        let mut known: BTreeSet<_> = state.items.iter().filter(|(_, item)| item.kept_local)
            .map(|(id, _)| id.clone()).collect();
        let mut active = BTreeSet::new();
        let mut downloading = BTreeSet::new();
        for scope in &state.circles {
            let enabled = scope.selection.enabled && !scope.retired;
            for id in scope.serving.published_items() {
                known.insert(id.clone());
                if enabled && !scope.serving.deleted_by_member(id)
                    && state.items.get(id).is_some_and(|item| item.available && scope.selected(id, item))
                {
                    active.insert(id.clone());
                }
            }
            for publication in scope.incoming.values().flat_map(|view| view.publications.values()) {
                let id = &publication.id;
                known.insert(id.clone());
                if enabled && publication.active() && scope.selection.items.get(id) != Some(&false) {
                    active.insert(id.clone());
                    if publication.offer.as_ref().is_some_and(|offer| state.items.get(id).is_none_or(|item| {
                        !item.available || item.group_version.unwrap_or(item.manifest.version) < publication.item_revision
                            && offer.manifest(scope.circle.kind).is_ok_and(|wanted| !same_files(&wanted.files, &item.manifest.files))
                    })) {
                        downloading.insert(id.clone());
                    }
                }
            }
        }
        let mut rows = BTreeMap::new();
        for id in known {
            if downloading.contains(&id) {
                rows.insert(id, "Downloading");
            } else if let Some(item) = state.items.get(&id).filter(|item| item.available && !item.deleted) {
                let status = if active.contains(&id) || item.has_link(linked) { "Up to date" } else { "No longer updating" };
                rows.insert(id, status);
            }
        }
        serde_json::json!({ "items": rows })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{group_serving::{Component, ScopedFile}, group_sync::{Request, RosterHead}};
    use cache_store::keys::SecretKey;

    #[test]
    fn an_older_withdrawal_and_another_members_withdrawal_cannot_retire_a_new_offer() {
        let temp = tempfile::tempdir().unwrap();
        let local = SecretKey::generate().public();
        let publisher = SecretKey::generate().public();
        let other_member = SecretKey::generate().public();
        let catalogue = Catalogue::open(temp.path(), local.to_string()).0;
        let circle = Circle::group([5; 16], Kind::Models);
        catalogue.set_selection(circle, Selection { enabled: true, ..Default::default() }).unwrap();
        let selection = catalogue.state.lock().unwrap().get(circle).unwrap().selection_generation;
        let head = RosterHead { version: 1, hash: [8; 32], key_epoch: 2 };
        let request = Request { circle, head, version: 1 };
        let source = Publication { publisher: publisher.to_string(), item_id: "stable-item".into() };
        let roster_generation = [1u8; 16];
        let make_view = |peer: PublicKey, revision, record: Record| {
            let generation = serde_json::from_value(serde_json::json!({
                "local":local, "peer":peer, "circle":circle, "version":1,
                "roster":{"head":head,"generation":roster_generation}, "selection":selection
            })).unwrap();
            crate::group_transfer::ReceivedView {
                peer, request, generation, member: (1, 1),
                view: ViewRevision { epoch: Hash::new(b"epoch"), fp: Hash::new(b"scope"), revision },
                fresh: false, linked: false, linked_folders: BTreeSet::new(), inline_cap: None,
                publications: [(source.clone(), vec![record])].into(),
            }
        };
        let mut upsert = Record::upsert(source.clone(), 1, ScopedFile {
            component: Component::Models, relative_path: "file.gguf".into(), hash: Hash::new(b"model"), size: 5,
        }, Vec::new());
        upsert.publication_version = PublicationVersion { generation: 2, version: 1 };
        upsert.item_revision = 7;
        catalogue.accept_group_view(make_view(publisher, 1, upsert)).unwrap();
        let mut stale = Record::marker(source.clone(), 2, RecordOperation::Withdraw);
        stale.publication_version = PublicationVersion { generation: 1, version: 100 };
        catalogue.accept_group_view(make_view(publisher, 2, stale.clone())).unwrap();
        stale.publication_version = PublicationVersion { generation: 3, version: 99 };
        catalogue.accept_group_view(make_view(other_member, 3, stale)).unwrap();
        let state = catalogue.state.lock().unwrap();
        let provider = &state.get(circle).unwrap().incoming[&publisher.to_string()];
        let row = &provider.publications[&source.item_id];
        assert!(row.active());
        assert!(row.offer.is_some());
        assert_eq!(row.clock, PublicationVersion { generation: 2, version: 1 });
    }
}
