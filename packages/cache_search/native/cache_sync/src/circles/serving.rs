use super::*;
use crate::group_serving::{Component, Publication, Record, ScopedFile};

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
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
struct ServingRevision {
    revision: u64,
    // None is a deliberate deletion of a previously published item.
    digest: Option<[u8; 32]>,
}

impl History {
    pub(super) fn is_empty(&self) -> bool {
        self.selection == [0; 16] && self.incarnation == [0; 16] && self.revision == 0
    }

    fn stamp(&self) -> ServingStamp {
        ServingStamp { selection: self.selection, incarnation: self.incarnation, revision: self.revision }
    }
}

fn files(item: &Item) -> impl Iterator<Item = (&ManifestFile, Component)> {
    item.manifest.files.iter().filter_map(|file| {
        let component = Component::try_from(file.folder).ok()?;
        (!file.entry.deleted && file.folder.kind() == Some(item.kind) && file.folder.valid(&file.path))
            .then_some((file, component))
    })
}

fn publication(id: &ItemId, item: &Item, circle: Circle, me: &str) -> Publication {
    match &item.origin {
        Origin::Group(source) if source.circle == circle => Publication {
            publisher: source.publisher.clone(),
            item_id: source.item.clone(),
        },
        _ => Publication { publisher: me.to_owned(), item_id: id.0.clone() },
    }
}

impl CircleState {
    pub(super) fn refresh_serving(&mut self, items: &BTreeMap<ItemId, Item>) {
        if !self.circle.is_group() || !crate::group_serving::serves_kind(self.circle.kind) {
            return;
        }
        let visible: BTreeMap<_, _> = items.iter().filter(|(id, item)| {
            item.kind == self.circle.kind && item.available && self.selected(id, item) && files(item).next().is_some()
        }).collect();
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
            for dependency in item.manifest.dependencies.iter().filter(|id| visible.contains_key(id)) {
                hash.update(&(dependency.0.len() as u64).to_le_bytes());
                hash.update(dependency.0.as_bytes());
            }
            (id.clone(), Some(*hash.finalize().as_bytes()))
        }).collect();
        if same_selection {
            for id in self.serving.records.keys() {
                if items.get(id).is_some_and(|item| item.deleted && self.selected(id, item)) {
                    projected.insert(id.clone(), None);
                }
            }
        }
        let lost_record = self.serving.records.keys().any(|id| !projected.contains_key(id));
        if !same_selection || lost_record {
            self.serving = History {
                selection: self.selection_generation,
                incarnation: if same_selection { rand::random() } else { [0; 16] },
                ..Default::default()
            };
            // A reset leads to a fresh list. That list has no tombstones.
            projected.retain(|_, digest| digest.is_some());
        }
        let revision = self.serving.revision + 1;
        for (id, digest) in projected {
            if self.serving.records.get(&id).is_some_and(|old| old.digest == digest) {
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
    ) -> Result<Vec<(ItemId, Record)>, Refused> {
        let state = self.state.lock().unwrap();
        let scope = state.get(circle).ok_or(Refused)?;
        if scope.serving.stamp() != stamp {
            return Err(Refused);
        }
        let mut out = Vec::new();
        for (id, rev) in scope.serving.records.iter().filter(|(_, rev)| rev.revision >= since) {
            let item = state.items.get(id).ok_or(Refused)?;
            let source = publication(id, item, circle, &self.me);
            if rev.digest.is_none() {
                if !list {
                    out.push((id.clone(), Record::delete(source, rev.revision)));
                }
                continue;
            }
            let dependencies: Vec<_> = item.manifest.dependencies.iter().filter_map(|id| {
                scope.serving.records.get(id)?.digest?;
                Some(publication(id, state.items.get(id)?, circle, &self.me))
            }).collect();
            for (file, component) in files(item) {
                let file = ScopedFile {
                    component,
                    relative_path: file.path.clone(),
                    hash: file.entry.hash.parse().map_err(|_| Refused)?,
                    size: file.entry.size,
                };
                out.push((id.clone(), Record::upsert(source.clone(), rev.revision, file, dependencies.clone())));
            }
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
        if !item.available || !scope.selected(id, item) || rev.digest.is_none() || rev.revision != revision {
            return Err(Refused);
        }
        let (file, _) = files(item).find(|(file, component)| {
            *component == want.component && file.path == want.relative_path
                && file.entry.size == want.size && file.entry.hash == want.hash.to_hex()
        }).ok_or(Refused)?;
        let path = match item.location {
            Location::Root { .. } => {
                let root = &state.roots.get(&file.folder).ok_or(Refused)?.path;
                let path = safe_join_with(root, &file.path, &[]).ok_or(Refused)?;
                // A path in an admitted manifest can have been replaced since the scan.
                if !path.ancestors().skip(1).take_while(|p| *p != root)
                    .all(|p| fs::symlink_metadata(p).is_ok_and(|meta| meta.is_dir()))
                    || !fs::symlink_metadata(root).is_ok_and(|meta| meta.is_dir())
                {
                    return Err(Refused);
                }
                path
            }
            Location::Private => managed_path(&self.private.join("items").join(&id.0), file.folder, &file.path)
                .map_err(|_| Refused)?,
        };
        let key = file_key(&path).map_err(|_| Refused)?;
        if key.0 != want.size || item.seen.get(&file.folder).and_then(|seen| seen.get(&file.path)).is_some_and(|seen| *seen != key) {
            return Err(Refused);
        }
        Ok((id.clone(), path))
    }
}
