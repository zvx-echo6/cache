use super::*;
use crate::group_serving::{ChangeStamp, Component, Deletion, Publication, PublicationVersion, Record, RecordOperation, ScopedFile, VIEW_CHANGED};

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct ServingStamp {
    selection: [u8; 16],
    pub incarnation: [u8; 16],
    pub revision: u64,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub(super) struct History {
    selection: [u8; 16],
    incarnation: [u8; 16],
    revision: u64,
    records: BTreeMap<ItemId, ServingRevision>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    publications: BTreeMap<ItemId, Published>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    received_deletes: BTreeMap<ItemId, ReceivedDelete>,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
struct ServingRevision {
    revision: u64,
    // A missing digest is a retained retirement marker.
    digest: Option<[u8; 32]>,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
struct Published {
    clock: PublicationVersion,
    operation: RecordOperation,
    digest: Option<[u8; 32]>,
    #[serde(default)]
    item_revision: u64,
    #[serde(default)]
    changed_at: u64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct ReceivedDelete {
    source: Publication,
    clock: PublicationVersion,
    item_revision: u64,
    revision: u64,
    #[serde(default)]
    change: Option<ChangeStamp>,
    #[serde(default)]
    deletion: Option<Deletion>,
}

impl History {
    pub(super) fn is_empty(&self) -> bool {
        self.selection == [0; 16] && self.incarnation == [0; 16] && self.revision == 0
            && self.publications.is_empty() && self.received_deletes.is_empty()
    }

    pub(super) fn stamp(&self) -> ServingStamp {
        ServingStamp { selection: self.selection, incarnation: self.incarnation, revision: self.revision }
    }

    pub(super) fn record_delete(&mut self, id: &ItemId, record: Record) {
        self.revision += 1;
        self.received_deletes.insert(id.clone(), ReceivedDelete {
            source: record.publication, clock: record.publication_version, item_revision: record.item_revision,
            revision: self.revision, change: record.change, deletion: record.deletion,
        });
    }

    pub(super) fn clear_delete(&mut self, id: &ItemId, stamp: Option<&ChangeStamp>) {
        if self.received_deletes.get(id).is_some_and(|record| stamp.is_none_or(|stamp| record.change.as_ref() == Some(stamp))) {
            self.received_deletes.remove(id);
            self.revision += 1;
        }
    }

    pub(super) fn publication_clock(&self, id: &ItemId) -> Option<(PublicationVersion, u64, u64)> {
        self.publications.get(id).map(|p| (p.clock, p.item_revision, p.changed_at))
    }

    pub(super) fn has_live_publication(&self, id: &ItemId) -> bool {
        self.publications.get(id).is_some_and(|published| published.operation == RecordOperation::Upsert)
    }

    pub(super) fn publication_operation(&self, id: &ItemId) -> Option<RecordOperation> {
        self.publications.get(id).map(|published| published.operation)
    }

    pub(super) fn has_delete(&self, id: &ItemId) -> bool {
        self.received_deletes.contains_key(id)
    }

    pub(super) fn published_items(&self) -> impl Iterator<Item = &ItemId> {
        self.publications.keys()
    }
}

pub(super) fn files(item: &Item) -> impl Iterator<Item = (&ManifestFile, Component)> {
    item.group_files().iter().filter_map(|file| {
        let component = Component::from(file.folder);
        (!file.entry.deleted && file.folder.permits(item.kind) && file.folder.valid(&file.path)
            && (file.folder != Folder::Indexes || item.projection.is_some() || item.directory.is_some()
                || matches!(item.location, Location::Root { .. }) && item.manifest.declares_dependency(file)))
            .then_some((file, component))
    })
}

fn visible_in_scope(scope: &CircleState, id: &ItemId, item: &Item) -> bool {
    scope.selected(id, item) && (scope.circle.kind != Kind::Notebooks || scope.notebook_visible(item))
}

pub(super) fn serves_item(scope: &CircleState, id: &ItemId, item: &Item) -> bool {
    item.kind == scope.circle.kind && item.group_available() && visible_in_scope(scope, id, item)
        && !(item.incoming && matches!(&item.origin, Origin::Group(source) if source.circle == scope.circle))
        && files(item).next().is_some()
}

pub(super) fn publication(id: &ItemId, item: &Item, circle: Circle, me: &str) -> Publication {
    match &item.origin {
        Origin::Group(source) if source.circle == circle => Publication {
            publisher: source.publisher.clone(),
            item_id: source.item.clone(),
        },
        _ => Publication { publisher: me.to_owned(), item_id: id.0.clone() },
    }
}

impl CircleState {
    pub(super) fn has_markers(&self) -> bool {
        self.serving.publications.values().any(|p| p.operation != RecordOperation::Upsert) || !self.serving.received_deletes.is_empty()
    }

    pub(super) fn refresh_serving(&mut self, items: &BTreeMap<ItemId, Item>) {
        if !self.circle.is_group() || !crate::group_serving::serves_kind(self.circle.kind) {
            return;
        }
        let visible: BTreeMap<_, _> = items.iter().filter(|(id, item)| serves_item(self, id, item)).collect();
        let same_selection = self.serving.selection == self.selection_generation;
        let mut projected: BTreeMap<_, _> = visible.iter().map(|(&id, &item)| {
            let mut hash = blake3::Hasher::new();
            // The wire history follows only the projected components and dependencies.
            // The legacy Entry may contain clocks, authors and history from other circles.
            for (file, component) in files(item) {
                hash.update(&[component as u8]);
                hash.update(&(file.path.len() as u64).to_le_bytes());
                hash.update(file.path.as_bytes());
                hash.update(file.entry.hash.as_bytes());
                hash.update(&file.entry.size.to_le_bytes());
            }
            for dependency in item.group_manifest().item_dependencies().filter(|id| visible.contains_key(id)) {
                hash.update(&(dependency.0.len() as u64).to_le_bytes());
                hash.update(dependency.0.as_bytes());
            }
            (id.clone(), Some(*hash.finalize().as_bytes()))
        }).collect();
        // Only the originator can retire its own publication. A missing file
        // changes the view, but preserves the clock and its last operation.
        let mut changed = BTreeSet::new();
        for (id, item) in items.iter().filter(|(_, item)| item.kind == self.circle.kind) {
            if item.incoming && matches!(&item.origin, Origin::Group(source) if source.circle == self.circle) {
                continue;
            }
            let digest = projected.get(id).copied().flatten();
            let old = self.serving.publications.get(id).copied();
            let operation = match (old, digest) {
                (_, Some(_)) => RecordOperation::Upsert,
                (Some(old), None) if old.operation == RecordOperation::Upsert && !visible_in_scope(self, id, item) => RecordOperation::Withdraw,
                (Some(old), None) if old.operation == RecordOperation::Upsert && item.deleted => {
                    if self.serving.received_deletes.contains_key(id) { RecordOperation::Delete } else { RecordOperation::Withdraw }
                }
                _ => continue,
            };
            if old.is_some_and(|old| old.operation == operation && old.digest == digest) {
                continue;
            }
            let mut clock = old.map_or(PublicationVersion { generation: 1, version: 0 }, |old| old.clock);
            if operation == RecordOperation::Upsert && old.is_some_and(|old| old.operation != RecordOperation::Upsert) {
                clock.generation += 1;
                clock.version = 0;
            }
            clock.version += 1;
            let file_time = item.group_files().iter().map(|file| file.entry.ver.at).max().unwrap_or(0);
            let changed_at = match old {
                Some(old) if digest.is_none() || old.digest == digest => old.changed_at.max(file_time),
                _ => crate::now_ms().max(file_time),
            };
            let digest = digest.or_else(|| old.and_then(|old| old.digest));
            self.serving.publications.insert(id.clone(), Published { clock, operation, digest, item_revision: item.group_manifest().version, changed_at });
            changed.insert(id.clone());
        }
        if same_selection {
            for id in self.serving.records.keys() {
                if items.get(id).is_some_and(|item| item.deleted && self.selected(id, item)) {
                    projected.insert(id.clone(), None);
                }
            }
        }
        let lost_record = self.serving.records.keys().any(|id| !projected.contains_key(id)
            && self.serving.publications.get(id).is_none_or(|published| published.operation == RecordOperation::Upsert));
        if !same_selection || lost_record {
            self.serving.selection = self.selection_generation;
            self.serving.incarnation = rand::random();
            self.serving.revision = 0;
            self.serving.records.clear();
            projected.retain(|_, digest| digest.is_some());
            if !self.serving.received_deletes.is_empty() {
                self.serving.revision = 1;
                for marker in self.serving.received_deletes.values_mut() {
                    marker.revision = 1;
                }
            }
        }
        for (id, published) in &self.serving.publications {
            if published.operation != RecordOperation::Upsert {
                projected.insert(id.clone(), None);
            }
        }
        let revision = self.serving.revision + 1;
        for (id, digest) in projected {
            if !changed.contains(&id) && self.serving.records.get(&id).is_some_and(|old| old.digest == digest) {
                continue;
            }
            self.serving.records.insert(id, ServingRevision { revision, digest });
            self.serving.revision = revision;
        }
    }
}

impl Catalogue {
    pub(crate) fn serving_stamp(&self, circle: Circle) -> Result<ServingStamp, Refused> {
        let state = self.state.lock().unwrap();
        Ok(state.get(circle).ok_or(Refused)?.serving.stamp())
    }

    pub(crate) fn serving_records(
        &self, circle: Circle, list: bool, since: u64, stamp: ServingStamp,
    ) -> Result<Vec<(ItemId, Record)>> {
        let state = self.state.lock().unwrap();
        let scope = state.get(circle).ok_or(Refused)?;
        ensure!(scope.serving.stamp() == stamp, VIEW_CHANGED);
        let rejected = packages::package_rejections(&state);
        if !rejected.is_empty() && scope.serving.records.iter().any(|(id, rev)| {
            rev.digest.is_some() && state.items.get(id).is_some_and(|item| {
                packages::manifest_rejected_at(item.group_manifest(), &rejected, state.root_component_paths.get(id))
            })
        }) {
            // The disk list changed after the view opened. A page from this
            // revision could advance a peer past the temporarily hidden item.
            drop(state);
            self.refresh_package_indexes()?;
            bail!(VIEW_CHANGED);
        }
        let mut out = Vec::new();
        for (id, rev) in scope.serving.records.iter().filter(|(_, rev)| rev.revision >= since) {
            let item = state.items.get(id).ok_or(Refused)?;
            let source = publication(id, item, circle, &self.me);
            let published = scope.serving.publications.get(id);
            if rev.digest.is_none() {
                if !list && !scope.serving.received_deletes.contains_key(id) {
                    let mut marker = Record::delete(source, rev.revision);
                    if let Some(published) = published {
                        marker.operation = published.operation;
                        marker.publication_version = published.clock;
                        marker.item_revision = published.item_revision;
                        marker.change = Some(ChangeStamp { at: published.changed_at, author: self.me.clone() });
                    }
                    out.push((id.clone(), marker));
                }
                continue;
            }
            if !item.group_available() {
                continue;
            }
            let dependencies: Vec<_> = item.group_manifest().item_dependencies().filter_map(|id| {
                scope.serving.records.get(id)?.digest?;
                let item = state.items.get(id)?;
                item.group_available().then(|| publication(id, item, circle, &self.me))
            }).collect();
            for (file, component) in files(item) {
                let file = ScopedFile {
                    component,
                    relative_path: state.component_source_path(id, file.folder, &file.path).to_owned(),
                    hash: file.entry.hash.parse().map_err(|_| Refused)?,
                    size: file.entry.size,
                };
                let mut record = Record::upsert(source.clone(), rev.revision, file, dependencies.clone());
                if let Some(published) = published {
                    record.publication_version = published.clock;
                    record.item_revision = published.item_revision;
                    record.change = Some(ChangeStamp { at: published.changed_at, author: self.me.clone() });
                }
                out.push((id.clone(), record));
            }
        }
        if !list {
            out.extend(scope.serving.received_deletes.iter().filter(|(_, marker)| marker.revision >= since && marker.deletion.is_some()).map(|(id, marker)| {
                let mut record = Record::delete(marker.source.clone(), marker.revision);
                record.publication_version = marker.clock;
                record.item_revision = marker.item_revision;
                record.change = marker.change.clone();
                record.deletion = marker.deletion.clone();
                (id.clone(), record)
            }));
        }
        Ok(out)
    }

    pub(crate) fn serving_file(
        &self, circle: Circle, source: &Publication, revision: u64, want: &ScopedFile,
    ) -> Result<(ItemId, PathBuf), Refused> {
        let state = self.state.lock().unwrap();
        let scope = state.get(circle).ok_or(Refused)?;
        let (id, item) = if source.publisher == self.me {
            state.items.get_key_value(&ItemId(source.item_id.clone()))
                .filter(|(id, item)| publication(id, item, circle, &self.me) == *source)
        } else {
            state.items.iter().find(|(id, item)| {
                scope.serving.records.contains_key(*id) && publication(id, item, circle, &self.me) == *source
            })
        }.ok_or(Refused)?;
        let rev = scope.serving.records.get(id).ok_or(Refused)?;
        if !item.group_available() || !visible_in_scope(scope, id, item) || rev.digest.is_none() || rev.revision != revision
            || packages::manifest_rejected_at(item.group_manifest(), &packages::package_rejections(&state), state.root_component_paths.get(id))
        {
            return Err(Refused);
        }
        let (file, _) = files(item).find(|(file, component)| {
            *component == want.component && state.component_source_path(id, file.folder, &file.path) == want.relative_path
                && file.entry.size == want.size && file.entry.hash == want.hash.to_hex()
        }).ok_or(Refused)?;
        let path = match item.location {
            Location::Root { .. } if item.projection.is_some() => self.projection_path(&state, item, file).ok_or(Refused)?,
            Location::Root { .. } => {
                let root = &state.roots.get(&file.folder).ok_or(Refused)?.path;
                let path = root_install::inventory_file(root, file.folder, &file.path).map_err(|_| Refused)?;
                // A path in an admitted manifest can have been replaced since the scan.
                if !path.ancestors().skip(1).take_while(|p| *p != root)
                    .all(|p| fs::symlink_metadata(p).is_ok_and(|meta| meta.is_dir()))
                    || !fs::symlink_metadata(root).is_ok_and(|meta| meta.is_dir())
                {
                    return Err(Refused);
                }
                path
            }
            Location::Private => managed_path(&self.item_directory(id, item), file.folder, &file.path).map_err(|_| Refused)?,
        };
        let key = if state.rooted_group_items.contains(id) && matches!(item.location, Location::Root { .. }) {
            rooted_file_key(&regular_file(&path).map_err(|_| Refused)?)
        } else {
            file_key(&path).map_err(|_| Refused)?
        };
        let generated = item.projection.is_some() && packages::generated_projection(file.folder, &file.path);
        if key.0 != want.size || (!generated && item.seen.get(&file.folder).and_then(|seen| seen.get(&file.path)).is_some_and(|seen| *seen != key)) {
            return Err(Refused);
        }
        Ok((id.clone(), path))
    }
}
