//! A durable sequence of renames for packages with separately named files.

use super::*;
use anyhow::anyhow;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct Placement {
    folder: Folder,
    root: PathBuf,
    volume: Identity,
    source: PathBuf,
    relative: String,
    staged: Identity,
    previous: Option<Identity>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    directory: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    replaced_hash: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct Retired {
    folder: Folder,
    root: PathBuf,
    volume: Identity,
    file: ManifestFile,
    inode: Identity,
    holding: PathBuf,
}

impl Placement {
    fn target(&self) -> Result<PathBuf> {
        inventory_file(&self.root, self.folder, &self.relative)
    }

    fn complete(&self) -> Result<bool> {
        Ok(identity(&self.target()?)? == Some(self.staged))
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(super) struct Plan {
    placements: Vec<Placement>,
    extra_stages: BTreeSet<PathBuf>,
    borrowed: BTreeSet<(Folder, String)>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    retired: Vec<Retired>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub(super) rolling_back: bool,
}

impl Plan {
    pub(super) fn keeps_stage(&self, id: &ItemId, path: &Path) -> bool {
        self.extra_stages.iter().any(|root| root.join(ROOT_STAGING).join(&id.0) == path)
    }

    pub(super) fn clean_stages(&self, id: &ItemId) {
        for root in &self.extra_stages {
            let stage = root.join(ROOT_STAGING).join(&id.0);
            if rooted_path(&stage) {
                let _ = fs::remove_dir_all(stage);
            }
        }
    }

    pub(super) fn borrowed(&self) -> &BTreeSet<(Folder, String)> {
        &self.borrowed
    }

    pub(super) fn roots_available(&self, catalogue: &Catalogue) -> bool {
        let state = catalogue.state.lock().unwrap();
        let mut checked = BTreeSet::new();
        self.placements.iter().map(|file| (file.folder, &file.root, file.volume))
            .chain(self.retired.iter().map(|file| (file.folder, &file.root, file.volume)))
            .all(|(folder, root, volume)| {
                !checked.insert((folder, root))
                    || ((!catalogue.bridge_enabled || catalogue.approved_root(&state, folder).as_ref() == Some(root))
                        && rooted_path(root) && identity(root).is_ok_and(|id| id == Some(volume)))
            })
    }

    pub(super) fn started(&self, install: &Install) -> Result<bool> {
        if self.rolling_back || self.placements.is_empty() {
            // A package whose bytes were already present still has new scope
            // and catalogue state to commit.
            return Ok(true);
        }
        for file in &self.placements {
            if file.complete()? {
                return Ok(true);
            }
        }
        for file in &self.retired {
            if identity(&file.holding)? == Some(file.inode) {
                return Ok(true);
            }
        }
        ensure!(rooted_path(&install.root), "group staging root is unavailable");
        Ok(false)
    }

    pub(super) fn activate(&self, catalogue: &Catalogue, id: &ItemId, install: &Install) -> Result<()> {
        ensure!(self.roots_available(catalogue), "a group dependency root is unavailable");
        let primary_stage = install.stage_dir()?;
        // Check every remaining destination before exposing any part of a
        // package. A restart can recognize each successful rename by inode.
        for file in &self.placements {
            let target = file.target()?;
            recovery::check_file_parents(&file.root, &target)?;
            if file.complete()? {
                continue;
            }
            let local_stage = file.root.join(ROOT_STAGING).join(&install.stage.0);
            let source_stage = if file.source.starts_with(&primary_stage) { &primary_stage } else { &local_stage };
            recovery::check_file_parents(source_stage, &file.source)?;
            ensure!(identity(&file.source)? == Some(file.staged), "a staged group file changed before activation");
            if identity(&target)? != file.previous {
                return self.abort(catalogue, id, install, anyhow!("a group package path changed before activation"));
            }
        }
        for file in &self.retired {
            let path = inventory_file(&file.root, file.folder, &file.file.path)?;
            recovery::check_file_parents(&file.root, &path)?;
            recovery::check_file_parents(&file.root.join(ROOT_STAGING).join(&install.stage.0), &file.holding)?;
            let current = identity(&path)?;
            if identity(&file.holding)? != Some(file.inode) && current.is_some()
                && (current != Some(file.inode) || !unchanged(&path, &file.file)?)
            {
                return self.abort(catalogue, id, install, anyhow!("an old group component changed before retirement"));
            }
        }
        #[cfg(feature = "test-hooks")]
        if catalogue.private.parent().unwrap().join("fail-group-root-before-rename").exists() {
            bail!("test: group install stopped before rename");
        }
        for file in &self.placements {
            let target = file.target()?;
            if !file.complete()? {
                if identity(&target)? != file.previous {
                    return self.abort(catalogue, id, install, anyhow!("a group package path changed during activation"));
                }
                if let Err(error) = rename_unit(&file.source, &target, file.previous.is_some()) {
                    return self.abort(catalogue, id, install, error.into());
                }
                sync_directory(file.source.parent().unwrap())?;
                sync_directory(target.parent().unwrap())?;
                #[cfg(feature = "test-hooks")]
                if fs::read_to_string(catalogue.private.parent().unwrap().join("fail-group-root-after-rename"))
                    .is_ok_and(|path| path.is_empty() || path == file.relative)
                {
                    bail!("test: group install stopped after rename");
                }
            }
            if let Err(error) = Self::verify_displaced(catalogue, id, file) {
                return self.abort(catalogue, id, install, error);
            }
        }
        for file in &self.retired {
            if identity(&file.holding)? == Some(file.inode) {
                continue;
            }
            let path = inventory_file(&file.root, file.folder, &file.file.path)?;
            if identity(&path)?.is_none() {
                continue;
            }
            if identity(&path)? != Some(file.inode) || !unchanged(&path, &file.file)? {
                return self.abort(catalogue, id, install, anyhow!("an old group component changed during retirement"));
            }
            if let Err(error) = rename_unit(&path, &file.holding, false) {
                return self.abort(catalogue, id, install, error.into());
            }
            sync_directory(path.parent().unwrap())?;
            sync_directory(file.holding.parent().unwrap())?;
        }
        Ok(())
    }

    fn abort(&self, catalogue: &Catalogue, id: &ItemId, install: &Install, error: anyhow::Error) -> Result<()> {
        let mut rollback = install.clone();
        rollback.files.as_mut().expect("file plan").rolling_back = true;
        catalogue.change(|state| {
            ensure!(state.installing.get(id) == Some(install), "group install intent changed");
            state.installing.insert(id.clone(), rollback.clone());
            Ok(())
        })?;
        catalogue.activate_root_install(id, &rollback)?;
        Err(error).context("group installation rolled back")
    }

    fn verify_displaced(catalogue: &Catalogue, id: &ItemId, file: &Placement) -> Result<()> {
        let Some(previous) = file.previous else { return Ok(()) };
        let Some(displaced) = identity(&file.source)? else { return Ok(()) };
        let state = catalogue.state.lock().unwrap();
        let matches = if let Some(hash) = &file.replaced_hash {
            hash_file(&file.source)? == *hash
        } else {
            match state.items.get(id) {
                Some(old) if file.directory => exact_old_unit(&file.source, old).is_ok(),
                Some(old) => old.manifest.files.iter().find(|old| old.folder == file.folder && old.path == file.relative)
                    .map_or(Ok(true), |old| unchanged(&file.source, old))?,
                _ => true,
            }
        };
        ensure!(displaced == previous && matches, "a local writer changed a displaced group file");
        Ok(())
    }

    pub(super) fn rollback(&self, catalogue: &Catalogue, install: &Install) -> Result<()> {
        ensure!(self.roots_available(catalogue), "a group dependency root is unavailable during rollback");
        let primary_stage = install.stage_dir()?;
        for file in self.retired.iter().rev() {
            let local_stage = file.root.join(ROOT_STAGING).join(&install.stage.0);
            recovery::check_file_parents(&local_stage, &file.holding)?;
            if identity(&file.holding)? != Some(file.inode) {
                continue;
            }
            let path = inventory_file(&file.root, file.folder, &file.file.path)?;
            recovery::check_file_parents(&file.root, &path)?;
            rename_unit(&file.holding, &path, false)?;
            sync_directory(file.holding.parent().unwrap())?;
            sync_directory(path.parent().unwrap())?;
        }
        // Displaced local inodes stay in their staging paths until the
        // catalogue commits. A stopped rollback can repeat these checks.
        for file in self.placements.iter().rev() {
            let path = file.target()?;
            if !file.complete()? {
                ensure!(identity(&file.source)? == Some(file.staged), "a group rollback would discard displaced local bytes");
                continue;
            }
            let local_stage = file.root.join(ROOT_STAGING).join(&install.stage.0);
            let source_stage = if file.source.starts_with(&primary_stage) { &primary_stage } else { &local_stage };
            recovery::check_file_parents(source_stage, &file.source)?;
            recovery::check_file_parents(&file.root, &path)?;
            if file.directory {
                exact_old_unit(&path, &install.item)?;
            } else {
                let expected = install.item.manifest.files.iter()
                    .find(|part| part.folder == file.folder && part.path == file.relative).context("missing installed group file")?;
                ensure!(unchanged(&path, expected)?, "a group rollback would discard a local edit");
            }
            rename_unit(&path, &file.source, file.previous.is_some())?;
            sync_directory(path.parent().unwrap())?;
            sync_directory(file.source.parent().unwrap())?;
        }
        Ok(())
    }
}

fn unchanged(path: &Path, file: &ManifestFile) -> Result<bool> {
    let before = file_key(path)?;
    Ok(before.0 == file.entry.size && hash_file(path)? == file.entry.hash && file_key(path)? == before)
}

fn stage_on_root(plan: &mut Plan, stage: &mut StagedItem, root: &Path) -> Result<PathBuf> {
    if stage.root.as_deref() == Some(root) {
        return Ok(stage.path.clone());
    }
    let volume_stage = root.join(ROOT_STAGING).join(&stage.id.0);
    if plan.extra_stages.insert(root.to_owned()) {
        create_catalogue_dir(&root.join(ROOT_STAGING))?;
        fs::create_dir(&volume_stage)?;
        stage.extra.insert(volume_stage.clone());
        sync_directory(volume_stage.parent().unwrap())?;
    }
    Ok(volume_stage)
}

fn writer(path: &str, folder: Folder) -> Option<&str> {
    let name = path.rsplit('/').next()?;
    let candidate = match folder {
        Folder::Maps => name.strip_suffix(".sqlite").or_else(|| name.strip_suffix(".deletes.json"))?,
        Folder::Regions if path.starts_with("places-share/") => name.strip_suffix(".sqlite")?,
        Folder::Regions if path.starts_with("regions-share/") => name.strip_suffix(".deletes.json").or_else(|| name.strip_suffix(".json"))?,
        _ => return None,
    };
    (!candidate.is_empty() && candidate.len() <= 64
        && candidate.bytes().all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))).then_some(candidate)
}

fn region_path(path: &str) -> bool {
    path.starts_with("tiles/") || path.starts_with("offroad/") || writer(path, Folder::Regions).is_some()
}

/// Linked applies data before deletion records. Index readers use their seal
/// last, and the caption and ZIM index readers require a saved parent.
pub(super) fn activation_order(manifest: &Manifest, parent: Folder, unit: &str, file: &ManifestFile) -> u8 {
    if parent == Folder::Regions && file.folder == Folder::Regions {
        // Linked fetches Regions files in path order, including deletion
        // records. A file removal comes after the incoming files.
        return 1;
    }
    if file.folder == Folder::Indexes {
        let gated = file.path.split('/').next().is_some_and(|kind| {
            matches!(kind, "zim" | "zim-pdf" | "zim-captions" | "zim-epub" | "captions" | "library")
        });
        return if gated { u8::from(file.path.ends_with("/manifest.json")) } else { 4 };
    }
    if parent == Folder::Maps {
        return if file.path.ends_with(".sqlite") { 3 } else { 4 };
    }
    if file.folder == parent && (file.path == unit || !manifest.is_dependency(file)) {
        return 3;
    }
    if file.folder == Folder::Library && file.path.ends_with(".icon.png") {
        return 2;
    }
    // Group metadata without a source-aware reader stays under its hidden
    // staging name until after the parent's rename.
    4
}

impl Catalogue {
    #[allow(clippy::too_many_arguments)]
    pub(super) fn prepare_file_install(
        &self, state: &State, id: &ItemId, stage: &mut StagedItem, mut item: Item, folder: Folder,
        source_unit: &str, root: PathBuf, root_identity: Identity,
    ) -> Result<Install> {
        let old = state.items.get(id).filter(|item| !item.deleted);
        let destination = match folder {
            Folder::Maps | Folder::Regions => source_unit.to_owned(),
            _ => {
                if let Some(Location::Root { folder: old_folder, unit }) = old.map(|item| &item.location).filter(|location| {
                    matches!(location, Location::Root { folder: old_folder, .. } if *old_folder == folder)
                }) {
                    debug_assert_eq!(*old_folder, folder);
                    unit.clone()
                } else {
                    unused_unit(state, id, folder, &root, source_unit, false)?
                }
            }
        };
        let directory = matches!(folder, Folder::Libraries | Folder::Videos);
        let in_directory = |file: &ManifestFile| directory && file.folder == folder
            && file.path.strip_prefix(source_unit).is_some_and(|tail| tail.starts_with('/'));
        let order = |file: &ManifestFile| {
            (activation_order(&item.manifest, folder, source_unit, file),
                file.folder != Folder::Regions && file.path.ends_with("/manifest.json"))
        };
        let mut ordered: Vec<_> = item.manifest.files.iter().filter(|file| !in_directory(file))
            .map(|file| (order(file), file.clone())).collect();
        if directory {
            let file = item.manifest.files.iter().find(|file| in_directory(file)).context("missing group parent directory")?;
            ordered.push(((3, false), ManifestFile { folder, path: source_unit.to_owned(), entry: file.entry.clone() }));
        }
        ordered.sort_by_key(|(order, _)| *order);
        let mut plan = Plan {
            placements: Vec::new(), extra_stages: BTreeSet::new(), borrowed: BTreeSet::new(), retired: Vec::new(), rolling_back: false,
        };
        for (_, file) in ordered {
            let is_directory = directory && file.folder == folder && file.path == source_unit;
            let file_root = self.approved_root(state, file.folder).context("group dependency root is unavailable")?;
            let relative = if file.folder == folder && source_unit != destination {
                format!("{destination}{}", file.path.strip_prefix(source_unit).context("invalid group source unit")?)
            } else {
                file.path.clone()
            };
            ensure!(file.folder != Folder::Regions || region_path(&relative), "file is outside the linked Regions layout");
            let target = inventory_file(&file_root, file.folder, &relative)?;
            recovery::create_path(&file_root, target.parent().context("invalid group destination parent")?)?;
            let before = identity(&target)?;
            let old_file = old.and_then(|old| old.manifest.files.iter().find(|old| old.folder == file.folder && old.path == relative));
            let writer = writer(&relative, file.folder);
            let own = writer.and_then(|_| fs::read_to_string(file_root.join(".share-id")).ok());
            let own_writer = writer.is_some_and(|writer| own.as_deref().map(str::trim) == Some(writer));
            let mut replaced_hash = None;
            if before.is_some() {
                if is_directory {
                    exact_old_unit(&target, old.context("a local library or video occupies the group destination")?)?;
                } else if old_file.is_none() && unchanged(&target, &file)? {
                    item.seen.entry(file.folder).or_default().insert(file.path.clone(), file_key(&target)?);
                    plan.borrowed.insert((file.folder, relative));
                    continue;
                } else if let Some(old) = old_file {
                    ensure!(!own_writer, "group package names this device's own writer file");
                    ensure!(unchanged(&target, old)?, "the installed group file has a local edit");
                } else if writer.is_some() && !own_writer {
                    replaced_hash = Some(hash_file(&target)?);
                } else {
                    bail!("group dependency conflicts with a different local file");
                }
            }
            ensure!(!own_writer, "group package names this device's own writer file");
            let mut source = if is_directory {
                inventory_file(&stage.path.join(folder.name()), folder, source_unit)?
            } else {
                managed_path(&stage.path, file.folder, &file.path)?
            };
            if !space::same_volume(&source, target.parent().unwrap()) {
                ensure!(!is_directory, "the group parent directory is on another volume");
                let volume_stage = stage_on_root(&mut plan, stage, &file_root)?;
                let copy = inventory_file(&volume_stage.join(file.folder.name()), file.folder, &file.path)?;
                recovery::create_path(&volume_stage, copy.parent().unwrap())?;
                fs::copy(&source, &copy)?;
                fs::File::open(&copy)?.sync_all()?;
                sync_directory(copy.parent().unwrap())?;
                ensure!(unchanged(&copy, &file)? && space::same_volume(&copy, target.parent().unwrap()),
                    "could not stage a group file on its destination volume");
                source = copy;
            }
            if !is_directory {
                let key = file_key(&source)?;
                item.seen.entry(file.folder).or_default().insert(file.path.clone(), key);
            }
            plan.placements.push(Placement {
                folder: file.folder, volume: identity(&file_root)?.context("group dependency root disappeared")?,
                root: file_root, source: source.clone(), relative, previous: before,
                staged: identity(&source)?.context("staged group file disappeared")?,
                directory: is_directory,
                replaced_hash,
            });
        }
        if let Some(old_borrowed) = state.group_borrowed_files.get(id) {
            plan.borrowed.extend(old_borrowed.iter().filter(|(folder, path)| {
                item.manifest.files.iter().any(|file| file.folder == *folder && &file.path == path)
            }).cloned());
        }
        rebase_manifest(&mut item.manifest, &mut item.seen, source_unit, &destination)?;
        item.location = Location::Root { folder, unit: destination };
        item.directory = None;
        if let Some(old) = old.filter(|old| matches!(old.location, Location::Root { .. })) {
            self.plan_component_retirement(state, id, stage, old, &item, &mut plan)?;
        }
        Ok(Install {
            item, root, root_identity, stage: stage.id.clone(), source_unit: source_unit.to_owned(),
            staged: identity(&stage.path)?.context("group stage disappeared")?, previous: None, files: Some(plan),
        })
    }

    fn plan_component_retirement(
        &self, state: &State, id: &ItemId, stage: &mut StagedItem, old: &Item, item: &Item, plan: &mut Plan,
    ) -> Result<()> {
        for file in &old.manifest.files {
            let comparison = (file.folder, file.path.clone());
            if item.manifest.files.iter().any(|file| (file.folder, file.path.as_str()) == (comparison.0, comparison.1.as_str()))
                || state.group_borrowed_files.get(id).is_some_and(|files| files.contains(&comparison))
                || plan.placements.iter().any(|step| step.directory && step.folder == file.folder
                    && file.path.strip_prefix(&step.relative).is_some_and(|tail| tail.starts_with('/')))
                || state.items.iter().any(|(other, item)| other != id && item.available && !item.deleted
                    && matches!(item.location, Location::Root { .. })
                    && item.manifest.files.iter().any(|part| part.folder == file.folder && part.path == file.path))
            {
                continue;
            }
            let root = self.approved_root(state, file.folder).context("the previous component root is unavailable")?;
            let path = inventory_file(&root, file.folder, &file.path)?;
            let Some(inode) = identity(&path)? else { continue };
            recovery::check_file_parents(&root, &path)?;
            ensure!(unchanged(&path, file)?, "an old group component has a local edit");
            let holding_root = stage_on_root(plan, stage, &root)?;
            let holding = inventory_file(&holding_root.join("retired").join(file.folder.name()), file.folder, &file.path)?;
            recovery::create_path(&holding_root, holding.parent().unwrap())?;
            ensure!(space::same_volume(&path, holding.parent().unwrap()), "old group component spans volumes");
            plan.retired.push(Retired {
                folder: file.folder, volume: identity(&root)?.context("the previous component root disappeared")?,
                root, file: file.clone(), inode, holding,
            });
        }
        plan.retired.sort_by_key(|retired| hold_order(&old.manifest, &retired.file));
        Ok(())
    }
}
