use super::*;
use crate::{
    group_serving::{ChangeStamp, Deletion, Publication, PublicationVersion, Record, RecordOperation, ViewRevision},
    group_sync::ScopeGeneration,
};
use cache_store::{keys::PublicKey, ExportMode, Hash, Store};

const TRANSFER_DIRECTORY: &str = "transfer-";

#[cfg(all(test, any(target_os = "linux", target_os = "android", target_vendor = "apple")))]
mod root_tests;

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
        let stamp = first.stamp();
        let files = self.rows.iter().map(|record| {
            let file = record.file.as_ref().ok_or(Refused)?;
            let folder = file.component.folder();
            ensure!(
                record.publication == first.publication && record.revision == first.revision
                    && record.publication_version == first.publication_version
                    && record.item_revision == first.item_revision
                    && record.change == first.change
                    && record.dependencies == first.dependencies
                    && record.operation == RecordOperation::Upsert
                    && folder.permits(kind) && folder.valid(&file.relative_path)
                    && !file.relative_path.contains('\0') && file.size <= i64::MAX as u64
                    && packages::join(Path::new(""), folder, &file.relative_path).is_some(),
                Refused
            );
            Ok(ManifestFile {
                folder,
                path: file.relative_path.clone(),
                entry: Entry {
                    hash: file.hash.to_hex(), size: file.size, deleted: false,
                    ver: Ver { at: stamp.at, by: stamp.author.clone() },
                    hist: Vec::new(), ctr: 0,
                },
            })
        }).collect::<Result<Vec<_>>>()?;
        for pair in files.windows(2) {
            let key = |file: &ManifestFile| (packages::published_last(file.folder, &file.path), file.folder);
            ensure!((key(&pair[0]), &pair[0].path) < (key(&pair[1]), &pair[1].path), Refused);
        }
        check_item_unit(kind, &files)?;
        ensure!(packages::wire_shape(&files), Refused);
        if kind == Kind::Notebooks {
            ensure!(notebooks::unit(&files).is_some() && first.dependencies.is_empty(), Refused);
        }
        let mut files = files;
        files.sort_by(|a, b| (a.folder, &a.path).cmp(&(b.folder, &b.path)));
        let mut manifest = Manifest { version: first.item_revision, files, dependencies: BTreeSet::new() };
        manifest.project_dependencies();
        Ok(manifest)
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
}

impl Received {
    fn active(&self) -> bool {
        self.operation == RecordOperation::Upsert && !self.retired
    }

    fn offered(&self, state: &State, scope: &CircleState) -> bool {
        self.offer.as_ref().is_none_or(|offer| {
            let row = offer.first();
            let stamp = row.stamp();
            scope.deletes.get(&row.publication.key()).is_none_or(|deleted| *deleted < stamp)
                && state.item_deletes.get(&self.id).is_none_or(|deleted| *deleted < stamp)
        })
    }

    fn needs_download(&self, item: Option<&Item>, linked: &BTreeSet<Folder>, wanted: &Manifest, rooted_group: bool) -> bool {
        self.offer.as_ref().is_some_and(|offer| {
            item.is_none_or(|item| (rooted_group || !item.has_link(linked)) && !item.already_has(offer, wanted))
        })
    }
}

pub(super) struct BridgeOffer<'a> {
    pub id: &'a ItemId,
    pub operation: RecordOperation,
    pub active: bool,
    pub manifest: Option<Manifest>,
    pub needs_download: bool,
}

impl CircleState {
    pub(super) fn bridge_offers<'a>(&'a self, state: &'a State) -> impl Iterator<Item = BridgeOffer<'a>> {
        self.incoming.values().flat_map(|peer| &peer.publications).map(move |(key, row)| {
            let deleted = self.deletes.get(key).is_some_and(|deleted| {
                row.offer.as_ref().is_none_or(|offer| *deleted >= offer.first().stamp())
            });
            let active = self.selection.enabled && !self.retired && row.active()
                && !deleted && row.offered(state, self) && self.selection.items.get(&row.id) != Some(&false);
            let manifest = row.offer.as_ref().and_then(|offer| offer.manifest(self.circle.kind).ok());
            let needs_download = active && manifest.as_ref().is_some_and(|wanted| {
                state.released_group_items.contains_key(&row.id)
                    || row.needs_download(state.items.get(&row.id), &state.bridge_linked, wanted, state.rooted_group_items.contains(&row.id))
            });
            let operation = if deleted { RecordOperation::Delete } else { row.operation };
            BridgeOffer { id: &row.id, operation, active, manifest, needs_download }
        })
    }
}

impl Item {
    fn has_link(&self, linked: &BTreeSet<Folder>) -> bool {
        self.manifest.files.iter().any(|file| linked.contains(&file.folder) && self.linked.contains(&file.path))
    }

    fn already_has(&self, offer: &GroupOffer, manifest: &Manifest) -> bool {
        if !self.available { return false; }
        if self.kind == Kind::Notebooks {
            // Each member owns a different notebook package. The current
            // scoped manifest, including replacements stamped in the same
            // millisecond, is authoritative for this transport copy.
            return same_content(self.group_manifest(), manifest);
        }
        let row = offer.first();
        let incoming = row.stamp();
        same_content(self.group_manifest(), manifest) || if row.change.is_some() {
            let newer_version = self.incoming && self.group_version.is_some_and(|version| version < manifest.version);
            self.manifest.files.iter().any(|file| {
                let old = (file.entry.ver.at, file.entry.ver.by.as_str());
                let new = (incoming.at, incoming.author.as_str());
                old > new || (old == new && !newer_version)
            })
        } else {
            self.group_version.is_some_and(|version| version >= manifest.version)
        }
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
    pub(crate) follow_linked: bool,
    #[serde(default)]
    pub(crate) standalone_circle: Option<Circle>,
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
    pub(super) fn release_root_origins(&mut self, released: impl Fn(&State, &ItemId, &GroupPublication) -> bool) {
        let items: Vec<_> = self.rooted_group_items.iter().filter_map(|id| {
            let item = self.items.get(id)?;
            let Origin::Group(source) = &item.origin else { return None };
            if item.deleted || !released(self, id, source) { return None; }
            let Location::Root { folder, .. } = item.location else { return None };
            let root = self.roots.get(&folder)?.path.clone();
            Some((id.clone(), root_install::ReleasedRoot { source: source.clone(), root, keys: item.seen.clone() }))
        }).collect();
        for (id, released) in items {
            self.items.get_mut(&id).expect("known rooted item").origin = Origin::Local;
            self.rooted_group_items.remove(&id);
            self.root_issues.remove(&id);
            self.released_group_items.insert(id, released);
        }
    }

    fn released_item_for(&self, circle: Circle, source: &Publication) -> Option<ItemId> {
        self.released_group_items.iter().find(|(_, item)| item.source.circle == circle
            && item.source.publisher == source.publisher && item.source.item == source.item_id)
            .map(|(id, _)| id.clone())
    }

    pub(super) fn prune_group_waiting(&mut self) {
        for index in 0..self.circles.len() {
            let scope = &self.circles[index];
            if scope.waiting_space.is_empty() {
                continue;
            }
            let waiting = scope.bridge_offers(self).filter(|offer| {
                offer.needs_download && scope.waiting_space.contains(offer.id)
            }).map(|offer| offer.id.clone()).collect();
            self.circles[index].waiting_space = waiting;
        }
    }

    pub(super) fn active_group_routes(&self, id: &ItemId) -> BTreeSet<Circle> {
        self.circles.iter().filter(|scope| {
            scope.circle.is_group() && scope.selection.enabled && !scope.retired
                && scope.selection.items.get(id) != Some(&false)
                && (scope.incoming.values().any(|peer| peer.publications.values().any(|p| {
                    p.id == *id && p.active()
                })) || self.items.get(id).is_some_and(|item| {
                    item.kind == scope.circle.kind && item.available && scope.selected(id, item)
                        && (!item.incoming || matches!(&item.origin, Origin::Group(source) if source.circle != scope.circle))
                }))
        }).map(|scope| scope.circle).collect()
    }

    /// Whether any group this device is in uses [id]: it is an active route there, or the group has a live publication of it. This is
    /// decided from routes and publications, not from whether a delete record can be built, so an item a group uses but whose record
    /// cannot be built yet still counts as used.
    pub(super) fn used_by_current_groups(&self, id: &ItemId, current_groups: &BTreeMap<GroupId, String>) -> bool {
        let Some(item) = self.items.get(id) else { return false };
        let active = self.active_group_routes(id);
        self.circles.iter().any(|scope| {
            let Audience::Group(group) = scope.circle.audience else { return false };
            current_groups.contains_key(&group) && crate::group_serving::serves_kind(scope.circle.kind)
                && (active.contains(&scope.circle)
                    || (scope.selection.enabled && !scope.retired && scope.selected(id, item) && scope.serving.has_live_publication(id)))
        })
    }

    pub(super) fn group_delete_records(
        &self, id: &ItemId, me: &str, at: u64, expires_at: u64, current_groups: Option<&BTreeMap<GroupId, String>>,
        operation_id: impl Fn(Circle) -> String,
    ) -> Vec<Record> {
        // Notebook deletes travel as signed entries inside the notebook package.
        let Some(item) = self.items.get(id).filter(|item| !item.deleted && item.kind != Kind::Notebooks) else { return Vec::new() };
        let active = self.active_group_routes(id);
        let mut records = Vec::new();
        let stamp = ChangeStamp { at, author: me.to_owned() };
        for scope in &self.circles {
            let Audience::Group(group) = scope.circle.audience else { continue };
            let published = scope.selection.enabled && !scope.retired && scope.selected(id, item)
                && scope.serving.has_live_publication(id);
            if current_groups.is_some_and(|groups| !groups.contains_key(&group))
                || !crate::group_serving::serves_kind(scope.circle.kind)
                || (!active.contains(&scope.circle) && !published)
            {
                continue;
            }
            let offer = scope.incoming.values().flat_map(|view| view.publications.values()).filter(|row| row.id == *id && row.active())
                .filter_map(|row| row.offer.as_ref().map(GroupOffer::first)).max_by_key(|record| record.stamp());
            let (source, clock, version) = if let Some(offer) = offer {
                (offer.publication.clone(), offer.publication_version, offer.item_revision)
            } else {
                let Some((clock, version, _)) = scope.serving.publication_clock(id) else { continue };
                (serving::publication(id, item, scope.circle, me), clock, version)
            };
            let operation = operation_id(scope.circle);
            let mut record = Record::delete(Publication { publisher: me.to_owned(), item_id: operation.clone() }, 0);
            record.publication_version = clock;
            record.item_revision = version;
            record.change = Some(stamp.clone());
            record.deletion = Some(Deletion { id: operation, circle: scope.circle, expires_at, target: source });
            records.push(record);
        }
        records
    }

    pub(super) fn record_group_deletes(&mut self, id: &ItemId, records: Vec<Record>) {
        for record in records {
            let deletion = record.deletion.as_ref().expect("planned deletion");
            let change = record.change.clone().expect("planned deletion stamp");
            let scope = self.get_or_insert(deletion.circle);
            scope.deletes.insert(deletion.target.key(), change.clone());
            scope.serving.record_delete(id, record);
            self.item_deletes.insert(id.clone(), change);
        }
    }

    pub(super) fn mark_item_deleted(&mut self, id: &ItemId) {
        let item = self.items.get_mut(id).expect("known item");
        item.deleted = true;
        item.available = false;
        item.linked.clear();
        item.manifest.version += 1;
        self.refresh(None);
    }

    fn id_for_publication(&self, circle: Circle, source: &Publication) -> Option<ItemId> {
        self.circles.iter().filter(|scope| scope.circle.kind == circle.kind)
            .filter_map(|scope| scope.incoming.get(&source.publisher)?.publications.get(&source.key())
                .or_else(|| scope.incoming.get(&source.publisher)?.publications.get(&source.item_id)))
            .filter(|row| !self.released_group_items.contains_key(&row.id))
            .filter(|row| !self.rooted_group_items.contains(&row.id) || self.items.get(&row.id).is_some_and(|item| {
                matches!(&item.origin, Origin::Group(original) if original.publisher == source.publisher)
            }))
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
                && same_content(item.group_manifest(), manifest)
                && !self.circles.iter().any(|scope| scope.incoming.values().any(|peer|
                    peer.publications.values().any(|row| row.id == **id)))
        });
        let (id, _) = candidates.next()?;
        candidates.next().is_none().then(|| id.clone())
    }

    fn rooted_writer_item(&self, publisher: &str, manifest: &Manifest) -> Option<ItemId> {
        let file = manifest.files.iter().find(|file| root_install::is_writer_file(file.folder, &file.path))?;
        self.rooted_group_items.iter().find(|id| self.items.get(*id).is_some_and(|item| {
            matches!(&item.origin, Origin::Group(source) if !item.deleted && source.publisher == publisher)
                && item.manifest.files.iter().any(|old| {
                    old.folder == file.folder && self.component_source_path(id, old.folder, &old.path) == file.path
                })
        })).cloned()
    }

    fn root_retirement(&self, id: &ItemId, attached: &BTreeMap<Folder, PathBuf>, standalone_circle: Option<Circle>) -> Option<RootRetirement> {
        let item = self.items.get(id)?;
        let Location::Root { folder, unit } = &item.location else { return None };
        let root = self.roots.get(folder)?;
        let standalone_circle = standalone_circle.filter(|circle| root.standalone && self.get(*circle).is_some_and(|scope| scope.selected(id, item)));
        if attached.get(folder) != Some(&root.path) && standalone_circle.is_none() { return None; }
        Some(RootRetirement { folder: *folder, unit: unit.clone(), root: root.path.clone(),
            files: item.manifest.files.clone(), follow_linked: true, standalone_circle })
    }

    fn check_transfer(&self, transfer: &GroupTransfer) -> Result<&Received, Refused> {
        if self.installing.contains_key(&transfer.id) {
            return Err(Refused);
        }
        let scope = self.get(transfer.circle).ok_or(Refused)?;
        let peer = scope.incoming.get(&transfer.peer.to_string()).ok_or(Refused)?;
        let record = transfer.offer.first();
        let key = record.publication.key();
        let publication = peer.publications.get(&key).or_else(|| peer.publications.get(&record.publication.item_id)).ok_or(Refused)?;
        if scope.retired || !scope.selection.enabled || scope.selection.items.get(&transfer.id) == Some(&false)
            || (transfer.circle.kind == Kind::Notebooks
                && !scope.admits_notebook_manifest(&transfer.manifest.files))
            || peer.generation != transfer.generation || peer.view != transfer.view
            || scope.selection_generation != transfer.generation.selection()
            || publication.id != transfer.id || publication.retired
            || scope.deletes.get(&key).is_some_and(|deleted| *deleted >= record.stamp())
            || self.item_deletes.get(&transfer.id).is_some_and(|deleted| *deleted >= record.stamp())
            || scope.newest_offer(&record.publication).is_some_and(|newest| newest > record.stamp())
            || publication.offer.as_ref() != Some(&transfer.offer)
            || transfer.manifest.files.iter().any(|file| packages::rejected_index(self.package_indexes.as_ref(), file))
        {
            return Err(Refused);
        }
        Ok(publication)
    }
}

impl CircleState {
    fn local_publication(&self, source: &Publication, me: &str) -> Option<ItemId> {
        (source.publisher == me).then(|| ItemId(source.item_id.clone()))
            .filter(|id| self.serving.publication_clock(id).is_some())
    }

    fn publication_item(&self, source: &Publication, me: &str) -> Option<ItemId> {
        self.local_publication(source, me).or_else(|| {
            self.incoming.values().find_map(|view| view.publications.get(&source.key()).map(|row| row.id.clone()))
        }).or_else(|| self.incoming.get(&source.publisher)?.publications.get(&source.item_id).map(|row| row.id.clone()))
    }

    pub(super) fn newest_offer(&self, source: &Publication) -> Option<ChangeStamp> {
        self.incoming.values().filter_map(|view| view.publications.get(&source.key())
            .or_else(|| view.publications.get(&source.item_id).filter(|row| {
                row.offer.as_ref().is_some_and(|offer| offer.first().publication == *source)
            })))
            .filter_map(|row| row.offer.as_ref().map(|offer| offer.first().stamp())).max()
    }

    pub(super) fn restrict_received(&mut self, selection: &Selection) {
        for peer in self.incoming.values_mut() {
            for row in peer.publications.values_mut() {
                let now_allowed = selection.enabled && selection.items.get(&row.id) != Some(&false);
                if !now_allowed {
                    row.retired = true;
                    row.offer = None;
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

    pub(crate) fn root_retirement_is_pending(&self, id: &ItemId, retirement: &RootRetirement) -> bool {
        self.state.lock().unwrap().retiring_roots.get(id) == Some(retirement)
    }

    pub(crate) fn standalone_retirement_allowed(&self, id: &ItemId, retirement: &RootRetirement) -> bool {
        let state = self.state.lock().unwrap();
        retirement.standalone_circle.is_some_and(|circle| state.get(circle).is_some_and(|scope| {
            scope.selection.enabled && !scope.retired && scope.selection.items.get(id) != Some(&false)
        })) && state.roots.get(&retirement.folder).is_some_and(|root| root.standalone && root.path == retirement.root)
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

    pub(crate) fn reconcile_group_members(&self, members: &CurrentMembers, linked: BTreeSet<Folder>) -> Result<()> {
        if !self.available {
            return Ok(());
        }
        self.group_hints.lock().unwrap().retain(|(circle, peer), _| match circle.audience {
            Audience::Group(group) => members.get(&group).is_some_and(|roster| roster.contains_key(&peer.to_string())),
            Audience::Linked => false,
        });
        self.change(|state| {
            state.bridge_linked = linked;
            for scope in &mut state.circles {
                let Audience::Group(group) = scope.circle.audience else { continue };
                let roster = members.get(&group);
                scope.retired = roster.is_none();
                if scope.retired && self.bridge_enabled {
                    // A rooted item released to local ownership must not be
                    // rediscovered from the retired route if the member rejoins.
                    scope.incoming.retain(|_, mirror| !mirror.publications.values()
                        .any(|row| state.rooted_group_items.contains(&row.id)));
                }
                for (peer, mirror) in &mut scope.incoming {
                    if roster.and_then(|m| m.get(peer)) != Some(&mirror.member) {
                        for publication in mirror.publications.values_mut() {
                            publication.retired = true;
                            publication.offer = None;
                        }
                    }
                }
            }
            if self.bridge_enabled {
                state.release_root_origins(|_, _, source| {
                    let Audience::Group(group) = source.circle.audience else { return false };
                    members.get(&group).is_none_or(|roster| {
                        source.publisher != self.me && !roster.contains_key(&source.publisher)
                    })
                });
                state.refresh(None);
            }
            self.abandon_revoked_deletes(state, members);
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
        self.change(|state| {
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
            for (source, mut rows) in snapshot.publications {
                let revision = rows.iter().map(|row| row.revision).max().ok_or(Refused)?;
                rows.retain(|row| row.revision == revision);
                let row = rows.first().ok_or(Refused)?;
                if row.publication_version.generation == 0 || row.publication_version.version == 0
                    || source.item_id.is_empty() || source.item_id.len() > 256
                    || source.publisher.parse::<PublicKey>().is_err()
                {
                    continue;
                }
                let key = source.key();
                let scope = state.get(circle).ok_or(Refused)?;
                let stamp = row.stamp();
                if circle.kind == Kind::Notebooks
                    && (source.publisher != sender || row.operation == RecordOperation::Delete)
                {
                    // Notebook deletions are signed records in the notebook
                    // projection and are never applied by file recovery.
                    continue;
                }
                if row.operation == RecordOperation::Delete {
                    let Some(deletion) = row.deletion.as_ref().filter(|deletion| deletion.fits(row, &sender, circle)) else { continue };
                    let target = &deletion.target;
                    let key = target.key();
                    let known = scope.publication_item(target, &self.me);
                    if known.as_ref().is_some_and(|id| scope.selection.items.get(id) == Some(&false))
                        || scope.deletes.get(&key).is_some_and(|old| old > &stamp)
                        || scope.newest_offer(target).is_some_and(|offer| offer > stamp)
                        || scope.local_publication(target, &self.me).and_then(|id| scope.serving.publication_clock(&id))
                            .is_some_and(|(_, _, at)| (at, self.me.as_str()) > (stamp.at, stamp.author.as_str()))
                        || known.as_ref().and_then(|id| state.items.get(id)).is_some_and(|item| {
                            item.manifest.files.iter().any(|file| (file.entry.ver.at, file.entry.ver.by.as_str())
                                > (stamp.at, stamp.author.as_str()))
                        })
                    {
                        continue;
                    }
                    state.get_or_insert(circle).deletes.insert(key, stamp.clone());
                    if let Some(id) = known {
                        self.queue_recovery(state, &id, row, snapshot.actor.clone(), snapshot.generation, snapshot.member);
                    }
                    continue;
                }
                if stamp.author != sender {
                    continue;
                }
                let known = scope.publication_item(&source, &self.me);
                let old = publications.get(&key).or_else(|| publications.get(&source.item_id));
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
                let (mut offer, local_item) = if operation == RecordOperation::Upsert
                    && !scope.deletes.get(&key).is_some_and(|deleted| *deleted >= stamp)
                {
                    let offer = GroupOffer { rows, inline_cap: snapshot.inline_cap };
                    let manifest = match offer.manifest(circle.kind) {
                        Ok(manifest) => manifest,
                        Err(_) => continue,
                    };
                    if circle.kind == Kind::Notebooks {
                        let bound = notebooks::unit(&manifest.files)
                            .is_some_and(|uuid| notebooks::publication_id(circle, uuid, notebooks::private(&manifest.files)).0 == source.item_id);
                        if !bound || !scope.admits_notebook_manifest(&manifest.files) {
                            continue;
                        }
                    }
                    if manifest.files.iter().any(|file| packages::rejected_index(state.package_indexes.as_ref(), file)) {
                        publications.remove(&key);
                        continue;
                    }
                    let linked_item = (snapshot.linked && circle.kind != Kind::Notebooks)
                        .then(|| state.linked_item_for_offer(circle.kind, &sender, &manifest)).flatten();
                    (Some(offer), linked_item.or_else(|| state.rooted_writer_item(&source.publisher, &manifest)))
                } else {
                    (None, None)
                };
                let id = old.map(|old| old.id.clone()).or(known).or_else(|| state.id_for_publication(circle, &source))
                    .or_else(|| state.released_item_for(circle, &source)).or(local_item).unwrap_or_else(|| ItemId(token()));
                let retired = state.get(circle).is_some_and(|scope| scope.selection.items.get(&id) == Some(&false));
                if retired {
                    offer = None;
                } else if let Some(item) = state.items.get_mut(&id).filter(|item| item.location != Location::Private) {
                    if let Some(ref current) = offer {
                        if same_content(item.group_manifest(), &current.manifest(circle.kind)?) {
                            item.group_version = Some(item_revision);
                        }
                    }
                }
                let publication = Received { clock, item_revision, operation, id, offer, retired };
                if source.publisher == sender { publications.remove(&source.item_id); }
                publications.insert(key, publication);
            }
            state.get_or_insert(circle).incoming.insert(sender, PeerView {
                generation: snapshot.generation, view: snapshot.view, member: snapshot.member, publications,
            });
            state.refresh(None);
            Ok(())
        })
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
                manifest.dependencies.insert(Dependency::Item(id));
            }
            let transfer = GroupTransfer { circle, peer, generation, view, id: publication.id.clone(), offer, manifest };
            state.check_transfer(&transfer).ok()?;
            if !state.released_group_items.contains_key(&transfer.id) && state.items.get(&transfer.id).is_some_and(|item| item.available
                && (item.has_link(linked) && !state.rooted_group_items.contains(&transfer.id)
                    || item.already_has(&transfer.offer, &transfer.manifest)))
            {
                return None;
            }
            Some(transfer)
        }).collect()
    }

    pub(crate) fn validate_group_transfer(&self, transfer: &GroupTransfer) -> Result<(), Refused> {
        self.state.lock().unwrap().check_transfer(transfer).map(|_| ())
    }

    pub(crate) fn set_group_waiting(&self, transfer: &GroupTransfer, waiting: bool) -> Result<()> {
        let was_waiting = self.state.lock().unwrap().get(transfer.circle)
            .is_some_and(|scope| scope.waiting_space.contains(&transfer.id));
        if was_waiting == waiting {
            return Ok(());
        }
        self.change(|state| {
            if state.check_transfer(transfer).is_ok() {
                let items = &mut state.get_or_insert(transfer.circle).waiting_space;
                if waiting {
                    items.insert(transfer.id.clone());
                } else {
                    items.remove(&transfer.id);
                }
            }
            Ok(())
        })
    }

    pub(crate) fn notebook_receipts(&self, circle: Circle) -> Vec<notebooks::NotebookReceipt> {
        let state = self.state.lock().unwrap();
        let Some(scope) = state.get(circle).filter(|scope| scope.selection.enabled && !scope.retired) else {
            return Vec::new();
        };
        let mut out = Vec::new();
        for (peer, mirror) in &scope.incoming {
            for row in mirror.publications.values() {
                let Some(offer) = row.offer.as_ref().filter(|_| row.active()) else { continue };
                let Some(item) = state.items.get(&row.id).filter(|item| item.available && item.incoming) else { continue };
                let Ok(manifest) = offer.manifest(Kind::Notebooks) else { continue };
                let Some(uuid) = notebooks::unit(&manifest.files).filter(|_| scope.admits_notebook_manifest(&manifest.files)) else { continue };
                if offer.first().publication.publisher != *peer || !same_content(&item.manifest, &manifest)
                    || scope.selection.items.get(&row.id) == Some(&false)
                {
                    continue;
                }
                let base = self.item_directory(&row.id, item);
                let Some(definition) = manifest.files.iter().find(|file| file.path.ends_with("/book.json")) else { continue };
                let Ok(file) = managed_path(&base, Folder::Notebooks, &definition.path) else { continue };
                let media = manifest.files.iter().filter_map(|part| {
                    let (_, name) = part.path.split_once("/media/")?;
                    let path = managed_path(&base, Folder::Notebooks, &part.path).ok()?;
                    Some((name.strip_suffix(".jpg")?.to_owned(), path))
                }).collect();
                out.push(notebooks::NotebookReceipt {
                    id: row.id.0.clone(), author: peer.clone(), uuid: uuid.into(),
                    generation: mirror.generation, revision: row.item_revision, hash: definition.entry.hash.clone(),
                    restricted: notebooks::private(&manifest.files), file, media,
                });
            }
        }
        out
    }

    pub(crate) fn begin_group_install(&self) -> Result<StagedItem> {
        self.begin_staging(TRANSFER_DIRECTORY)
    }

    pub(crate) fn stage_group_file(&self, stage: &StagedItem, file: &ManifestFile, hash: Hash, store: &Store) -> Result<()> {
        let path = managed_location(&stage.path, file.folder, &file.path).ok_or(Refused)?;
        ensure!(file.folder.valid(&file.path) && hash == file.entry.hash.parse::<Hash>()?, Refused);
        if file.folder == Folder::Notebooks && file.path.contains("/media/") {
            fs::create_dir_all(path.parent().ok_or(Refused)?)?;
        }
        if file.folder != Folder::Notebooks || !file.path.contains("/media/")
            || !self.link_notebook_media(&file.entry.hash, &path)
        {
            let mode = if stage.root.is_some() { ExportMode::Copy } else { ExportMode::Move };
            store.export(&hash, &path, mode)?;
        }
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
        self.verify_package_on_disk(&transfer.manifest, &stage.path)?;
        root_install::flush_stage(&stage, &transfer.manifest)?;
        Ok(SealedGroupInstall { stage, seen })
    }

    fn has_local_group_edit(&self, id: &ItemId, item: &Item) -> bool {
        item.manifest.files.iter().any(|file| {
            if item.location != Location::Private {
                return false;
            }
            // A write can have landed since the last inventory scan. Only
            // let it settle and receive its own version before replacing it.
            let base = self.item_directory(id, item);
            let Ok(path) = managed_path(&base, file.folder, &file.path) else { return false };
            let old = item.seen.get(&file.folder).and_then(|keys| keys.get(&file.path)).copied();
            if file_key(&path).ok() == old {
                return false;
            }
            hash_file(&path).is_ok_and(|hash| hash != file.entry.hash)
        })
    }

    pub(crate) fn commit_group_install(&self, transfer: &GroupTransfer, sealed: SealedGroupInstall, linked: &BTreeSet<Folder>, attached: &BTreeMap<Folder, PathBuf>) -> Result<()> {
        let SealedGroupInstall { mut stage, seen } = sealed;
        for file in &transfer.manifest.files {
            let path = managed_path(&stage.path, file.folder, &file.path)?;
            ensure!(seen.get(&file.folder).and_then(|keys| keys.get(&file.path)) == Some(&file_key(&path)?), Refused);
        }
        let source = &transfer.offer.first().publication;
        let incoming = Item {
            kind: transfer.circle.kind,
            origin: Origin::Group(GroupPublication {
                circle: transfer.circle, publisher: source.publisher.clone(), item: source.item_id.clone(),
            }),
            manifest: transfer.manifest.clone(), projection: None, index_rejected: false,
            location: Location::Private, available: true,
            deleted: false, automatic: false, restored_locally: false, released_restore_circles: BTreeSet::new(), restored_linked_files: BTreeMap::new(),
            linked: BTreeSet::new(), incoming: true,
            directory: Some(stage.id.clone()), group_version: Some(transfer.manifest.version), seen,
        };
        // Once a catalogue replacement has started, an I/O failure can
        // leave either complete catalogue on disk. Startup prunes orphans.
        if stage.root.is_some() {
            let result = self.change(|state| {
                state.check_transfer(transfer)?;
                state.get_or_insert(transfer.circle).waiting_space.remove(&transfer.id);
                if self.readmit_released_root(state, &transfer.id, &incoming, &stage) {
                    return Ok(None);
                }
                if let Some(old) = state.items.get(&transfer.id) {
                    if !state.released_group_items.contains_key(&transfer.id) && old.already_has(&transfer.offer, &transfer.manifest) {
                        return Ok(None);
                    }
                    ensure!(!old.has_link(linked) || state.rooted_group_items.contains(&transfer.id), Refused);
                    ensure!(!old.available || !self.has_local_group_edit(&transfer.id, old), Refused);
                }
                let mut incoming = incoming;
                if let Some(previous) = state.items.get(&transfer.id).filter(|item| matches!(item.origin, Origin::Group(_))) {
                    incoming.origin = previous.origin.clone();
                }
                let install = self.prepare_root_install(state, &transfer.id, &mut stage, incoming)?;
                stage.admitted = true;
                Ok(Some(install))
            });
            if result.as_ref().is_err_and(|error| error.is::<root_install::WriterConflict>()) {
                self.change(|state| {
                    if state.items.get(&transfer.id).is_none_or(|item| {
                        state.rooted_group_items.contains(&transfer.id) && matches!(item.origin, Origin::Group(_))
                    }) {
                        state.root_issues.insert(transfer.id.clone(), root_install::RootIssue::WriterConflict);
                        if let Some(item) = state.items.get_mut(&transfer.id) {
                            item.available = false;
                        }
                        state.refresh(None);
                    }
                    Ok(())
                })?;
            }
            if let Some(install) = result? {
                return self.activate_root_install(&transfer.id, &install);
            }
            return Ok(());
        }
        let mut incoming = incoming;
        let (used, old_dir) = self.change(|state| {
            state.check_transfer(transfer)?;
            state.get_or_insert(transfer.circle).waiting_space.remove(&transfer.id);
            let mut old_dir = None;
            if let Some(item) = state.items.get(&transfer.id) {
                incoming.restored_locally = item.restored_locally;
                incoming.released_restore_circles.clone_from(&item.released_restore_circles);
                if item.already_has(&transfer.offer, &transfer.manifest) {
                    return Ok((false, None));
                }
                let root = match item.location {
                    Location::Root { folder, .. } => Some(folder),
                    Location::Private => None,
                };
                // A hold has already removed this version from its root. A
                // peer's restore can use private storage if that root isn't
                // an approved destination, without retiring anything there.
                ensure!(root.is_none() || item.deleted || !state.rooted_group_items.contains(&transfer.id),
                    "the installed group item's root is unavailable for this update");
                ensure!(!item.has_link(linked), Refused);
                ensure!(!item.available || !self.has_local_group_edit(&transfer.id, item), Refused);
                if item.deleted && root.is_some() {
                    state.rooted_group_items.remove(&transfer.id);
                    state.group_borrowed_files.remove(&transfer.id);
                    state.root_component_paths.remove(&transfer.id);
                } else if root.is_some() {
                    let owned = (source.publisher == self.me).then_some(transfer.circle);
                    if let Some(retirement) = state.root_retirement(&transfer.id, attached, owned) {
                        state.retiring_roots.insert(transfer.id.clone(), retirement);
                    }
                } else {
                    old_dir = Some(self.item_directory(&transfer.id, item));
                }
            }
            if let Some(previous) = state.items.get(&transfer.id).filter(|item| matches!(item.origin, Origin::Group(_))) {
                incoming.origin = previous.origin.clone();
            }
            stage.admitted = true;
            state.items.insert(transfer.id.clone(), incoming);
            state.root_issues.remove(&transfer.id);
            state.released_group_items.remove(&transfer.id);
            state.migration_retries.remove(&transfer.id);
            state.refresh(None);
            Ok((true, old_dir))
        })?;
        stage.admitted = used;
        if used && transfer.circle.kind == Kind::Notebooks {
            self.notebook_revision.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        }
        if let Some(path) = old_dir {
            self.remove_transfer_directory(&path);
        }
        Ok(())
    }

    pub(super) fn remove_transfer_directory(&self, path: &Path) {
        let items = self.private.join("items");
        if path.parent() == Some(items.as_path()) && fs::symlink_metadata(items).is_ok_and(|meta| meta.is_dir())
            && path.file_name().is_some_and(|name| {
                let name = name.to_string_lossy();
                name.starts_with(TRANSFER_DIRECTORY) || name.starts_with(recovery::RESTORE_DIRECTORY)
            })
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
        let items = self.private.join("items");
        let keep: BTreeSet<_> = state.items.iter().filter(|(_, item)| !item.deleted && item.directory.is_some())
            .map(|(id, item)| self.item_directory(id, item))
            .chain(state.held.values().filter_map(recovery::HeldItem::private_restore_directory).map(|id| items.join(id)))
            .chain(state.abandoned_restore_dirs.iter().map(|id| items.join(&id.0)))
            .collect();
        if fs::symlink_metadata(&items).is_ok_and(|meta| meta.is_dir()) {
            let Ok(dirs) = fs::read_dir(items) else { return };
            for dir in dirs.flatten() {
                if !keep.contains(&dir.path()) {
                    self.remove_transfer_directory(&dir.path());
                }
            }
        }
    }

    pub(crate) fn group_item_status(&self) -> serde_json::Value {
        let state = self.state.lock().unwrap();
        let mut known = BTreeSet::new();
        let mut active = BTreeSet::new();
        let mut downloading = BTreeSet::new();
        let mut waiting = BTreeSet::new();
        for scope in &state.circles {
            if scope.circle.kind == Kind::Notebooks {
                // The catalogue holds transport copies. Notebooks in the
                // app store remain ordinary notebooks when a route ends.
                continue;
            }
            let enabled = scope.selection.enabled && !scope.retired;
            for id in scope.serving.published_items() {
                known.insert(id.clone());
                if enabled && state.items.get(id).is_some_and(|item| item.available && scope.selected(id, item))
                {
                    active.insert(id.clone());
                }
            }
            for offer in scope.bridge_offers(&state) {
                let id = offer.id;
                known.insert(id.clone());
                if offer.active {
                    active.insert(id.clone());
                    if offer.needs_download {
                        downloading.insert(id.clone());
                        if scope.waiting_space.contains(id) {
                            waiting.insert(id.clone());
                        }
                    }
                }
            }
        }
        let mut rows = BTreeMap::new();
        for id in known {
            if downloading.contains(&id) {
                let label = if waiting.contains(&id) { "Waiting for space" } else { "Downloading" };
                rows.insert(id, label);
            } else if state.items.get(&id).is_some_and(|item| item.available && !item.deleted
                && (active.contains(&id) || item.has_link(&state.bridge_linked))) {
                rows.insert(id, "Up to date");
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
    fn a_notebook_package_can_change_within_the_same_millisecond() {
        let author = SecretKey::generate().public().to_string();
        let source = Publication { publisher: author.clone(), item_id: "notebook".into() };
        let offer = |bytes: &[u8]| {
            let file = ScopedFile {
                component: Component::Notebooks,
                relative_path: "a9649521-2286-4695-a40d-76aea555d4fb/book.json".into(),
                hash: Hash::new(bytes),
                size: bytes.len() as u64,
            };
            let mut row = Record::upsert(source.clone(), 1, file, Vec::new());
            row.change = Some(ChangeStamp { at: 100, author: author.clone() });
            GroupOffer { rows: vec![row], inline_cap: None }
        };
        let prior = offer(b"previous version");
        let current = offer(b"current version");
        let installed = Item {
            kind: Kind::Notebooks, origin: Origin::Local, manifest: prior.manifest(Kind::Notebooks).unwrap(),
            projection: None,
            index_rejected: false,
            location: Location::Private, available: true, deleted: false, automatic: false, restored_locally: false, released_restore_circles: BTreeSet::new(),
            restored_linked_files: BTreeMap::new(), linked: BTreeSet::new(), incoming: true,
            directory: None, group_version: None, seen: BTreeMap::new(),
        };
        assert!(installed.already_has(&prior, &prior.manifest(Kind::Notebooks).unwrap()));
        assert!(!installed.already_has(&current, &current.manifest(Kind::Notebooks).unwrap()));
    }

    #[test]
    fn an_item_with_an_active_incoming_publication_but_no_offer_is_used_by_the_group_not_unused() {
        let temp = tempfile::tempdir().unwrap();
        let local = SecretKey::generate().public();
        let peer = SecretKey::generate().public();
        let group = [5; 16];
        let circle = Circle::group(group, Kind::Library);
        let catalogue = Catalogue::open(temp.path(), local.to_string(), false).0;
        let root = temp.path().join("models");
        fs::create_dir(&root).unwrap();
        fs::write(root.join("model.gguf"), b"model").unwrap();
        let mut index = Index::default();
        index.files.insert("model.gguf".into(), Entry {
            hash: Hash::new(b"model").to_hex(), size: 5, deleted: false,
            ver: Ver { at: 1, by: local.to_string() }, hist: Vec::new(), ctr: 0,
        });
        catalogue.observe_linked(Folder::Models, &root, &index, &ViewInputs::default()).unwrap();
        let id = catalogue.items(Kind::Models).into_keys().next().unwrap();
        let members = BTreeMap::from([(group, "Group".to_owned())]);
        // no group uses it yet: an ordinary local item
        assert!(catalogue.is_unused_by_groups(&id, &members));
        catalogue.set_selection(circle, Selection { enabled: true, ..Default::default() }).unwrap();
        let selection = catalogue.state.lock().unwrap().get(circle).unwrap().selection_generation;
        let head = RosterHead { version: 1, hash: [8; 32], key_epoch: 2 };
        let roster_generation = [1u8; 16];
        let generation = serde_json::from_value(serde_json::json!({
            "local":local, "peer":peer, "circle":circle, "version":1,
            "roster":{"head":head,"generation":roster_generation}, "selection":selection
        })).unwrap();
        // a peer's active publication of the item that carries no offer, and nothing of ours serves it: no delete record can be built
        catalogue.change(|state| {
            let received = Received {
                clock: PublicationVersion::default(), item_revision: 1, operation: RecordOperation::Upsert,
                id: id.clone(), offer: None, retired: false,
            };
            state.get_or_insert(circle).incoming.insert(peer.to_string(), PeerView {
                generation, view: ViewRevision { epoch: Hash::new(b"epoch"), fp: Hash::new(b"circle"), revision: 1 },
                member: (1, 1), publications: BTreeMap::from([("peer-key".to_owned(), received)]),
            });
            Ok(())
        }).unwrap();
        let state = catalogue.state.lock().unwrap();
        assert!(state.group_delete_records(&id, &local.to_string(), 1, 2, Some(&members), |_| token()).is_empty());
        drop(state);
        assert!(!catalogue.is_unused_by_groups(&id, &members), "used by the group, so the hold keeps refusing it");
        assert!(catalogue.is_unused_by_groups(&id, &BTreeMap::new()), "a group this device is not in does not count");
    }

    #[test]
    fn a_delete_needs_the_authenticated_author_and_current_circle_binding() {
        let temp = tempfile::tempdir().unwrap();
        let local = SecretKey::generate().public();
        let member = SecretKey::generate().public();
        let circle = Circle::group([5; 16], Kind::Models);
        let catalogue = Catalogue::open(temp.path(), local.to_string(), false).0;
        let enabled = Selection { enabled: true, ..Default::default() };
        catalogue.set_selection(circle, enabled.clone()).unwrap();
        let root = temp.path().join("models");
        fs::create_dir(&root).unwrap();
        fs::write(root.join("model.gguf"), b"model").unwrap();
        let mut index = Index::default();
        index.files.insert("model.gguf".into(), Entry {
            hash: Hash::new(b"model").to_hex(), size: 5, deleted: false,
            ver: Ver { at: 1, by: local.to_string() }, hist: Vec::new(), ctr: 0,
        });
        catalogue.observe_linked(Folder::Models, &root, &index, &ViewInputs::default()).unwrap();
        let stamp = catalogue.serving_stamp(circle).unwrap();
        let (local_id, offered) = catalogue.serving_records(circle, true, 0, stamp).unwrap().pop().unwrap();
        let head = RosterHead { version: 1, hash: [8; 32], key_epoch: 2 };
        let roster_generation = [1u8; 16];
        let view = |record: Record| {
            let selection = catalogue.state.lock().unwrap().get(circle).unwrap().selection_generation;
            crate::group_transfer::ReceivedView {
                peer: member, request: Request { circle, head, version: 1 },
                generation: serde_json::from_value(serde_json::json!({
                    "local":local, "peer":member, "circle":circle, "version":1,
                    "roster":{"head":head,"generation":roster_generation}, "selection":selection
                })).unwrap(),
                member: (1, 1), view: ViewRevision { epoch: Hash::new(b"epoch"), fp: Hash::new(b"circle"), revision: 2 },
                fresh: false, linked: false, actor: crate::circles::DeleteActor { member: "Member".into(), group: "Models".into() },
                inline_cap: None, publications: [(record.publication.clone(), vec![record])].into(),
            }
        };
        let op = token();
        let at = crate::now_ms() + 1;
        let mut record = Record::delete(Publication { publisher: member.to_string(), item_id: op.clone() }, 2);
        record.change = Some(ChangeStamp { at, author: member.to_string() });
        record.publication_version = offered.publication_version;
        record.item_revision = offered.item_revision;
        record.deletion = Some(Deletion { id: op, circle, expires_at: at + 30 * 86_400_000, target: offered.publication });

        let mut forged = record.clone();
        forged.change.as_mut().unwrap().author = local.to_string();
        catalogue.accept_group_view(view(forged)).unwrap();
        let mut wrong_circle = record.clone();
        wrong_circle.deletion.as_mut().unwrap().circle = Circle::group([9; 16], Kind::Models);
        catalogue.accept_group_view(view(wrong_circle)).unwrap();
        assert!(catalogue.pending_recovery().is_empty());
        assert!(root.join("model.gguf").is_file());

        let old_generation = view(record.clone());
        let mut off = enabled.clone();
        off.items.insert(local_id, false);
        catalogue.set_selection(circle, off).unwrap();
        assert!(catalogue.accept_group_view(old_generation).is_err());
        catalogue.accept_group_view(view(record.clone())).unwrap();
        assert!(catalogue.pending_recovery().is_empty());
        catalogue.set_selection(circle, enabled).unwrap();
        let fresh = view(record);
        let generation = fresh.generation;
        catalogue.accept_group_view(fresh).unwrap();
        assert_eq!(catalogue.pending_recovery().len(), 1);
        let (op, _, _) = catalogue.pending_recovery().pop().unwrap();
        let models = [(Folder::Models, root.clone())].into();
        fs::write(root.join("model.gguf"), b"newer local bytes").unwrap();
        assert!(catalogue.finish_held_delete(&op, generation, &models, std::slice::from_ref(&root)).is_err());
        assert_eq!(fs::read(root.join("model.gguf")).unwrap(), b"newer local bytes");
        index.files.get_mut("model.gguf").unwrap().hash = Hash::new(b"newer local bytes").to_hex();
        index.files.get_mut("model.gguf").unwrap().size = b"newer local bytes".len() as u64;
        catalogue.observe_linked(Folder::Models, &root, &index, &ViewInputs::default()).unwrap();
        catalogue.finish_held_delete(&op, generation, &models, std::slice::from_ref(&root)).unwrap();
        assert!(catalogue.pending_recovery().is_empty());
    }

    #[test]
    fn peer_publication_install_withdrawal_and_delete_each_advance_the_bridge() {
        let temp = tempfile::tempdir().unwrap();
        let local = SecretKey::generate().public();
        let publisher = SecretKey::generate().public();
        let group = [5; 16];
        let circle = Circle::group(group, Kind::Models);
        let catalogue = Catalogue::open(temp.path(), local.to_string(), true).0;
        catalogue.set_selection(circle, Selection { enabled: true, ..Default::default() }).unwrap();
        let selection = catalogue.state.lock().unwrap().get(circle).unwrap().selection_generation;
        let head = RosterHead { version: 1, hash: [8; 32], key_epoch: 2 };
        let roster_generation = [1u8; 16];
        let generation = serde_json::from_value(serde_json::json!({
            "local":local,"peer":publisher,"circle":circle,"version":1,
            "roster":{"head":head,"generation":roster_generation},"selection":selection
        })).unwrap();
        let groups = [bridge::Group { id: group, name: "Models".into(), on: true, update_required: false }];
        let snapshot = || catalogue.group_snapshot(&groups);
        let models = |value: &serde_json::Value| value["groups"][0]["kinds"].as_array().unwrap()
            .iter().find(|row| row["kind"] == "models").unwrap().clone();
        let first = snapshot();
        let mut cursor = first["cursor"].as_u64().unwrap();
        let epoch = first["epoch"].as_str().unwrap();
        let mut check = |status, publication| {
            let current = snapshot();
            let row = models(&current);
            assert_eq!(row["status"], status);
            assert_eq!(row["publication"], publication);
            let delta = catalogue.group_changes_since(epoch, cursor);
            let next = delta["cursor"].as_u64().unwrap();
            assert!(next > cursor, "{status} {publication}: {delta}");
            assert_eq!(Some(next), current["cursor"].as_u64());
            let changes = delta["changes"].as_array().unwrap();
            assert_eq!(changes.iter().filter(|row| {
                row["kind"] == "models" && row["type"] == "publication"
                    && row["group"] == data_encoding::HEXLOWER.encode(&group)
            }).count(), 1, "{delta}");
            cursor = next;
        };
        let source = Publication { publisher: publisher.to_string(), item_id: "stable-item".into() };
        let accept = |record: Record| {
            let view = ViewRevision { epoch: Hash::new(b"epoch"), fp: Hash::new(b"scope"), revision: record.revision };
            catalogue.accept_group_view(crate::group_transfer::ReceivedView {
                peer: publisher, request: Request { circle, head, version: 1 }, generation, member: (1, 1),
                view, fresh: false, linked: false, actor: DeleteActor { member: "fixture".into(), group: "Models".into() },
                inline_cap: None, publications: [(record.publication.clone(), vec![record])].into(),
            }).unwrap();
            view
        };
        let bytes = b"weights";
        let mut file = Record::upsert(source.clone(), 1, ScopedFile {
            component: Component::Models, relative_path: "model.gguf".into(),
            hash: Hash::new(bytes), size: bytes.len() as u64,
        }, Vec::new());
        file.publication_version = PublicationVersion { generation: 1, version: 1 };
        file.item_revision = 1;
        let view = accept(file);
        check("downloading", "received");

        let transfer = catalogue.group_transfers(circle, publisher, generation, view, &BTreeSet::new()).pop().unwrap();
        catalogue.set_group_waiting(&transfer, true).unwrap();
        check("waiting_for_space", "received");
        assert_eq!(catalogue.group_item_status()["items"][transfer.id.as_str()], "Waiting for space");
        catalogue.set_group_waiting(&transfer, false).unwrap();
        check("downloading", "received");
        assert_eq!(catalogue.group_item_status()["items"][transfer.id.as_str()], "Downloading");
        let stage = catalogue.begin_group_install().unwrap();
        fs::create_dir(stage.path().join("models")).unwrap();
        fs::write(stage.path().join("models/model.gguf"), bytes).unwrap();
        let sealed = catalogue.seal_group_install(&transfer, stage).unwrap();
        catalogue.commit_group_install(&transfer, sealed, &BTreeSet::new(), &BTreeMap::new()).unwrap();
        check("up_to_date", "received");
        assert_eq!(catalogue.group_item_status()["items"][transfer.id.as_str()], "Up to date");

        let mut withdraw = Record::marker(source.clone(), 2, RecordOperation::Withdraw);
        withdraw.publication_version = PublicationVersion { generation: 1, version: 2 };
        withdraw.item_revision = 2;
        accept(withdraw);
        check("unavailable", "withdrawn");

        let id = token();
        let mut delete = Record::delete(Publication { publisher: publisher.to_string(), item_id: id.clone() }, 3);
        delete.publication_version = PublicationVersion { generation: 1, version: 2 };
        delete.item_revision = 2;
        let at = now_ms();
        delete.change = Some(ChangeStamp { at, author: publisher.to_string() });
        delete.deletion = Some(Deletion { id, circle, expires_at: at + 30 * 86_400_000, target: source });
        accept(delete);
        check("unavailable", "deleted");
    }

    #[test]
    fn an_older_withdrawal_and_another_members_withdrawal_cannot_retire_a_new_offer() {
        let temp = tempfile::tempdir().unwrap();
        let local = SecretKey::generate().public();
        let publisher = SecretKey::generate().public();
        let other_member = SecretKey::generate().public();
        let catalogue = Catalogue::open(temp.path(), local.to_string(), false).0;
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
                fresh: false, linked: false, actor: crate::circles::DeleteActor { member: "fixture".into(), group: "Models".into() }, inline_cap: None,
                publications: [(source.clone(), vec![record])].into(),
            }
        };
        let mut upsert = Record::upsert(source.clone(), 1, ScopedFile {
            component: Component::Models, relative_path: "file.gguf".into(), hash: Hash::new(b"model"), size: 5,
        }, Vec::new());
        upsert.publication_version = PublicationVersion { generation: 2, version: 1 };
        upsert.item_revision = 7;
        catalogue.accept_group_view(make_view(publisher, 1, upsert.clone())).unwrap();
        let groups = [bridge::Group { id: [5; 16], name: "Models".into(), on: true, update_required: false }];
        let snapshot = || catalogue.group_snapshot(&groups);
        let status = |value: &serde_json::Value| value["groups"][0]["kinds"].as_array().unwrap()
            .iter().find(|row| row["kind"] == "models").unwrap().clone();
        let downloading = status(&snapshot());
        assert_eq!(downloading["status"], "downloading");
        let mut stale = Record::marker(source.clone(), 2, RecordOperation::Withdraw);
        stale.publication_version = PublicationVersion { generation: 1, version: 100 };
        catalogue.accept_group_view(make_view(publisher, 2, stale.clone())).unwrap();
        stale.publication_version = PublicationVersion { generation: 3, version: 99 };
        catalogue.accept_group_view(make_view(other_member, 3, stale)).unwrap();
        let (id, generation, revision) = {
            let state = catalogue.state.lock().unwrap();
            let provider = &state.get(circle).unwrap().incoming[&publisher.to_string()];
            let row = &provider.publications[&source.key()];
            assert!(row.active());
            assert!(row.offer.is_some());
            assert_eq!(row.clock, PublicationVersion { generation: 2, version: 1 });
            (row.id.clone(), provider.generation, provider.view)
        };
        // The same installed item may also have been deleted through another
        // active circle. An older offer cannot restore it through this route.
        catalogue.change(|state| {
            state.item_deletes.insert(id, ChangeStamp { at: 8, author: other_member.to_string() });
            Ok(())
        }).unwrap();
        assert!(catalogue.group_transfers(circle, publisher, generation, revision, &BTreeSet::new()).is_empty());
        upsert.revision = 4;
        upsert.publication_version.version = 2;
        upsert.item_revision = 9;
        let latest = make_view(publisher, 4, upsert);
        let view = latest.view;
        catalogue.accept_group_view(latest).unwrap();
        assert_eq!(catalogue.group_transfers(circle, publisher, generation, view, &BTreeSet::new()).len(), 1);
    }
}
