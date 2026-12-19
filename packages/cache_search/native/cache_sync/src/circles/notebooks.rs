//! Portable notebook packages in the existing scoped file transfer. The
//! catalogue retains a separate publication for each authenticated writer.

use super::*;
use crate::group_sync::ScopeGeneration;

pub(crate) fn valid_uuid(s: &str) -> bool {
    s.len() == 36 && s.bytes().enumerate().all(|(i, b)| match i {
        8 | 13 | 18 | 23 => b == b'-',
        _ => b.is_ascii_digit() || (b'a'..=b'f').contains(&b),
    })
}

pub(crate) fn valid_digest(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

pub(super) fn unit(files: &[ManifestFile]) -> Option<&str> {
    let (id, _) = files.first()?.path.split_once('/')?;
    if !valid_uuid(id) {
        return None;
    }
    let mut definition = false;
    for file in files {
        let (parent, name) = file.path.split_once('/')?;
        if file.folder != Folder::Notebooks || parent != id {
            return None;
        }
        if matches!(name, "book.json" | "private/book.json") && !definition {
            definition = true;
        } else if !name.strip_prefix("media/").and_then(|n| n.strip_suffix(".jpg")).is_some_and(valid_digest) {
            return None;
        }
    }
    definition.then_some(id)
}

pub(super) fn private(files: &[ManifestFile]) -> bool {
    files.iter().any(|file| file.path.ends_with("/private/book.json"))
}

pub(super) fn publication_id(circle: Circle, notebook: &str, private: bool) -> ItemId {
    let Audience::Group(group) = circle.audience else { unreachable!() };
    let mut hash = blake3::Hasher::new();
    hash.update(b"cache/group/notebook/v1");
    hash.update(&group);
    hash.update(notebook.as_bytes());
    hash.update(&[u8::from(private)]);
    ItemId(hash.finalize().to_hex().to_string())
}

impl CircleState {
    pub(super) fn allows_notebook(&self, uuid: &str) -> bool {
        self.selection.enabled && !self.retired && self.notebook_choice(uuid) != Some(false)
    }

    fn notebook_choice(&self, uuid: &str) -> Option<bool> {
        let aliases = self.notebook_aliases.values().find(|ids| ids.contains(uuid));
        let mut included = false;
        for id in aliases.into_iter().flatten().map(String::as_str).chain(std::iter::once(uuid)) {
            match self.notebook_choices.get(id) {
                Some(false) => return Some(false),
                Some(true) => included = true,
                None => (),
            }
        }
        included.then_some(true)
    }

    pub(super) fn notebook_visible(&self, item: &Item) -> bool {
        matches!(&item.origin, Origin::Group(src) if src.circle == self.circle)
            && self.admits_notebook_manifest(&item.manifest.files)
    }

    pub(super) fn admits_notebook_manifest(&self, files: &[ManifestFile]) -> bool {
        unit(files).is_some_and(|uuid| self.allows_notebook(uuid)
            && (!private(files) || self.notebook_choice(uuid) == Some(true)))
    }
}

pub(crate) struct NotebookReceipt {
    pub id: String,
    pub author: String,
    pub uuid: String,
    pub generation: ScopeGeneration,
    pub revision: u64,
    pub hash: String,
    pub restricted: bool,
    pub file: PathBuf,
    pub media: BTreeMap<String, PathBuf>,
}

impl Catalogue {
    pub(crate) fn shares_group_places(&self, circle: Circle, uuid: &str) -> bool {
        let state = self.state.lock().unwrap();
        let Some(scope) = state.get(circle) else { return false; };
        self.notebook_projected.lock().unwrap().contains(&circle)
            && scope.allows_notebook(uuid) && state.items.get(&publication_id(circle, uuid, false))
            .is_some_and(|item| item.available && !item.deleted)
    }

    pub(crate) fn set_notebook_aliases(
        &self, circle: Circle, bound: [u8; 16], aliases: BTreeMap<String, BTreeSet<String>>,
    ) -> Result<()> {
        let mut used = BTreeSet::new();
        ensure!(aliases.iter().all(|(id, aliases)| {
            aliases.contains(id) && aliases.len() <= 256 && aliases.iter().all(|alias| valid_uuid(alias) && used.insert(alias))
        }), Refused);
        self.change(|state| {
            let scope = state.get_or_insert(circle);
            ensure!(scope.selection.enabled && !scope.retired && scope.selection_generation == bound, Refused);
            if scope.notebook_aliases != aliases {
                scope.notebook_aliases = aliases;
                state.refresh(Some(circle));
                self.group_wake.notify_one();
            }
            Ok(())
        })
    }

    pub(crate) fn notebook_policy(&self, circle: Circle) -> Option<([u8; 16], BTreeMap<String, bool>)> {
        let state = self.state.lock().unwrap();
        let scope = state.get(circle)?;
        (scope.selection.enabled && !scope.retired)
            .then(|| (scope.selection_generation, scope.notebook_choices.clone()))
    }

    pub(crate) fn set_notebook_policy(&self, circle: Circle, enabled: bool, choices: BTreeMap<String, bool>) -> Result<()> {
        ensure!(circle.is_group() && circle.kind == Kind::Notebooks && choices.keys().all(|key| valid_uuid(key)), Refused);
        let changed = self.change(|state| {
            let scope = state.get_or_insert(circle);
            if scope.selection.enabled != enabled || scope.notebook_choices != choices {
                scope.selection.enabled = enabled;
                scope.notebook_choices = choices;
                scope.selection_generation = rand::random();
                // A policy change must not re-offer a stale private projection,
                // even when a previous choice had already published this book.
                for item in state.items.values_mut().filter(|item| {
                    !item.incoming && matches!(&item.origin, Origin::Group(src) if src.circle == circle)
                        && unit(&item.manifest.files).is_some()
                }) {
                    item.available = false;
                }
                state.refresh(Some(circle));
                return Ok(true);
            }
            Ok(false)
        })?;
        if changed {
            self.notebook_projected.lock().unwrap().remove(&circle);
            self.notebook_revision.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            self.group_wake.notify_one();
        }
        Ok(())
    }

    pub(crate) fn publish_notebook(
        &self, circle: Circle, book: &str, bound: [u8; 16], is_private: bool, book_json: &[u8],
        photos: &BTreeMap<String, PathBuf>,
    ) -> Result<()> {
        ensure!(valid_uuid(book) && photos.keys().all(|hash| valid_digest(hash)), Refused);
        let id = publication_id(circle, book, is_private);
        let definition = if is_private { "private/book.json" } else { "book.json" };
        let definition_path = format!("{book}/{definition}");
        let definition_hash = blake3::hash(book_json).to_hex().to_string();
        let reused = self.change(|state| {
            let scope = state.get(circle).ok_or(Refused)?;
            ensure!(scope.selection_generation == bound && scope.allows_notebook(book)
                && (!is_private || scope.notebook_choice(book) == Some(true)), Refused);
            let Some(item) = state.items.get_mut(&id).filter(|item| item.directory.is_some()) else {
                return Ok(false);
            };
            let base = self.item_directory(&id, item);
            let unchanged = item.manifest.files.len() == photos.len() + 1 && item.manifest.files.iter().all(|part| {
                let listed = if part.path == definition_path {
                    part.entry.hash == definition_hash
                } else {
                    part.path.split_once("/media/").and_then(|(_, name)| name.strip_suffix(".jpg"))
                        .is_some_and(|digest| photos.contains_key(digest))
                };
                listed && managed_path(&base, part.folder, &part.path).is_ok_and(|path| {
                    file_key(&path).ok() == item.seen.get(&part.folder).and_then(|keys| keys.get(&part.path).copied())
                })
            });
            if unchanged && !item.available {
                item.available = true;
                state.refresh(None);
            }
            Ok(unchanged)
        })?;
        if reused {
            return Ok(());
        }
        let mut stage = self.begin_group_install()?;
        let root = stage.path.join(Folder::Notebooks.name()).join(book);
        fs::create_dir_all(root.join("media"))?;
        let mut paths = Vec::with_capacity(photos.len() + 1);
        if is_private {
            fs::create_dir(root.join("private"))?;
        }
        fs::write(root.join(definition), book_json)?;
        paths.push(definition_path);
        for (digest, source) in photos {
            ensure!(file_key(source)?.0 > 0, Refused);
            let dest = root.join("media").join(format!("{digest}.jpg"));
            let hash = hash_file(source)?;
            if !self.link_notebook_media(&hash, &dest) {
                fs::copy(source, &dest)?;
            }
            ensure!(hash_file(&dest)? == hash, Refused);
            paths.push(format!("{book}/media/{digest}.jpg"));
        }
        let mut seen = Seen::new();
        let mut files = Vec::with_capacity(paths.len());
        paths.sort();
        for path in paths {
            let file = managed_path(&stage.path, Folder::Notebooks, &path)?;
            fs::File::open(&file)?.sync_all()?;
            let key = file_key(&file)?;
            let entry = scan_entry(&self.me, &file, key, None, None)?;
            seen.insert(path.clone(), key);
            files.push(ManifestFile { folder: Folder::Notebooks, path, entry });
        }
        sync_directory(&root.join("media"))?;
        if is_private {
            sync_directory(&root.join("private"))?;
        }
        sync_directory(&root)?;
        sync_directory(&stage.path.join(Folder::Notebooks.name()))?;
        sync_directory(&stage.path)?;
        sync_directory(stage.path.parent().unwrap())?;
        let mut manifest = Manifest { version: 1, files, dependencies: BTreeSet::new() };
        stage.admitted = true;
        let (used, old) = self.change(|state| {
            let scope = state.get(circle).ok_or(Refused)?;
            ensure!(scope.selection_generation == bound && scope.admits_notebook_manifest(&manifest.files), Refused);
            let mut retired = None;
            if let Some(old) = state.items.get_mut(&id) {
                manifest.version = old.manifest.version + 1;
                retired = Some(self.item_directory(&id, old));
            }
            state.items.insert(id.clone(), Item {
                kind: Kind::Notebooks,
                origin: Origin::Group(GroupPublication { circle, publisher: self.me.clone(), item: id.0.clone() }),
                manifest, projection: None, index_rejected: false, location: Location::Private, available: true, deleted: false, automatic: false,
                linked: BTreeSet::new(), incoming: false, directory: Some(stage.id.clone()), group_version: None,
                seen: BTreeMap::from([(Folder::Notebooks, seen)]),
            });
            state.refresh(None);
            Ok((true, retired))
        })?;
        stage.admitted = used;
        if let Some(old) = old {
            self.remove_transfer_directory(&old);
        }
        Ok(())
    }

    pub(crate) fn restrict_notebook_offers(
        &self, circle: Circle, bound: [u8; 16], keep: &BTreeSet<String>, complete: bool,
    ) -> Result<()> {
        self.change(|state| {
            let scope = state.get(circle).ok_or(Refused)?;
            ensure!(scope.selection_generation == bound && !scope.retired, Refused);
            let retired: Vec<_> = state.items.iter().filter(|(_, item)| {
                !item.incoming && matches!(&item.origin, Origin::Group(source) if source.circle == circle)
                    && unit(&item.manifest.files).is_some_and(|id| {
                        if private(&item.manifest.files) {
                            !keep.contains(&format!("{id}/private"))
                        } else {
                            !keep.contains(id)
                        }
                    })
            }).map(|(id, item)| (id.clone(), self.item_directory(id, item))).collect();
            for (id, _) in &retired {
                let item = state.items.get_mut(id).expect("selected above");
                item.available = false;
                item.directory = None;
            }
            state.refresh(None);
            Ok(retired)
        }).map(|retired| {
            for (_, path) in retired {
                self.remove_transfer_directory(&path);
            }
            if complete && self.notebook_projected.lock().unwrap().insert(circle) {
                self.group_wake.notify_one();
            }
        })
    }

    /// Reuse already installed content only after the parent manifest has
    /// authorized this exact hash. Managed notebook package files are immutable.
    pub(super) fn link_notebook_media(&self, hash: &str, dest: &Path) -> bool {
        let state = self.state.lock().unwrap();
        state.items.iter().filter(|(_, item)| {
            item.kind == Kind::Notebooks && item.available && item.location == Location::Private
                && unit(&item.manifest.files).is_some()
        }).any(|(id, item)| {
            item.manifest.files.iter().any(|file| file.entry.hash == hash && file.path.contains("/media/")
                && managed_path(&self.item_directory(id, item), file.folder, &file.path).is_ok_and(|src| {
                    hash_file(&src).is_ok_and(|actual| actual == hash) && fs::hard_link(src, dest).is_ok()
                }))
        })
    }
}
