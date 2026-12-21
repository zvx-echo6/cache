//! Activation of verified group units in the app inventory.

use super::*;
use crate::space;
use std::time::{Duration, Instant};

mod files;

pub(super) fn is_writer_file(folder: Folder, path: &str) -> bool {
    files::writer(path, folder).is_some()
}

#[derive(Debug)]
pub(super) struct WriterConflict;

impl std::fmt::Display for WriterConflict {
    fn fmt(&self, out: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        out.write_str("group package conflicts with a writer file owned outside this item")
    }
}

impl std::error::Error for WriterConflict {}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum RootIssue {
    WriterConflict,
    RootFileUnavailable,
}

impl RootIssue {
    pub(super) fn reason(self) -> &'static str {
        match self {
            Self::WriterConflict => "writer_conflict",
            Self::RootFileUnavailable => "root_file_unavailable",
        }
    }
}

pub(super) struct RootRetry {
    next: Instant,
    delay: Duration,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(super) struct ReleasedRoot {
    pub(super) source: GroupPublication,
    pub(super) root: PathBuf,
    pub(super) keys: BTreeMap<Folder, Seen>,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub(super) struct MigrationRetry {
    revision: u64,
    next: u64,
    delay: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
struct Identity {
    device: u64,
    inode: u64,
}

fn identity(path: &Path) -> Result<Option<Identity>> {
    let metadata = match fs::symlink_metadata(path) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.into()),
    };
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        Ok(Some(Identity { device: metadata.dev(), inode: metadata.ino() }))
    }
    #[cfg(not(unix))]
    {
        let _ = metadata;
        bail!("atomic group installation is unavailable on this platform")
    }
}

/// This intent is durable before the rename. Only the staged inode at the
/// destination proves the rename happened. Recovery never repeats an exchange.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(super) struct Install {
    pub(super) item: Item,
    root: PathBuf,
    root_identity: Identity,
    stage: ItemId,
    source_unit: String,
    staged: Identity,
    previous: Option<Identity>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    files: Option<files::Plan>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    carrying_local: bool,
}

impl Install {
    pub(super) fn borrows(&self, file: &ManifestFile) -> bool {
        self.files.as_ref().is_some_and(|plan| plan.borrowed().contains(&(file.folder, file.path.clone())))
    }

    fn target(&self) -> Result<PathBuf> {
        let Location::Root { unit, .. } = &self.item.location else { bail!("missing group destination") };
        safe_join_with(&self.root, unit, &[]).context("invalid group destination")
    }

    fn stage_dir(&self) -> Result<PathBuf> {
        ensure!(data_encoding::BASE32_NOPAD.decode(self.stage.0.as_bytes()).is_ok_and(|bytes| bytes.len() == 16),
            "invalid group stage ID");
        Ok(self.root.join(ROOT_STAGING).join(&self.stage.0))
    }

    fn source(&self) -> Result<PathBuf> {
        let Location::Root { folder, .. } = self.item.location else { bail!("missing group destination folder") };
        safe_join_with(&self.stage_dir()?.join(folder.name()), &self.source_unit, &[]).context("invalid group stage unit")
    }
}

fn unit(manifest: &Manifest) -> Option<(Folder, &str)> {
    manifest.files.iter().find_map(|file| {
        super::bridge::inventory_folder(file.folder).then_some(())?;
        Some((file.folder, file.folder.unit(&file.path)?))
    })
}

fn borrows_unit(state: &State, id: &ItemId, folder: Folder, unit: &str) -> bool {
    state.group_borrowed_files.get(id).is_some_and(|paths| paths.iter().any(|(part, path)| {
        *part == folder && folder.unit(path) == Some(unit)
    }))
}

pub(super) fn recovery_order(manifest: &Manifest, file: &ManifestFile) -> (u8, bool) {
    let rank = unit(manifest).map_or(0, |(folder, unit)| files::activation_order(manifest, folder, unit, file));
    (rank, file.folder != Folder::Regions && file.path.ends_with("/manifest.json"))
}

pub(super) fn hold_order(manifest: &Manifest, file: &ManifestFile) -> (bool, std::cmp::Reverse<(u8, bool)>) {
    let dependency = unit(manifest).is_some_and(|(folder, unit)| {
        match folder {
            Folder::Regions => file.folder != Folder::Regions,
            Folder::Maps => file.folder != Folder::Maps || !file.path.ends_with(".sqlite"),
            _ => file.folder != folder || (file.path != unit && manifest.is_dependency(file)),
        }
    });
    (dependency, std::cmp::Reverse(recovery_order(manifest, file)))
}

fn whole_unit(folder: Folder, unit: &str, manifest: &Manifest) -> bool {
    !matches!(folder, Folder::Maps | Folder::Regions)
        && manifest.files.iter().all(|file| {
            file.folder == folder && (file.path == unit || file.path.strip_prefix(unit).is_some_and(|tail| tail.starts_with('/')))
        })
}

pub(super) fn inventory_file(root: &Path, folder: Folder, relative: &str) -> Result<PathBuf> {
    packages::join(root, folder, relative).context("invalid group inventory path")
}

fn rooted_path(path: &Path) -> bool {
    fs::symlink_metadata(path).is_ok_and(|metadata| metadata.is_dir())
        && path.canonicalize().is_ok_and(|canonical| canonical == path)
}

fn root_stage(root: &Path) -> Result<StagedItem> {
    ensure!(rooted_path(root), "group inventory root is unavailable");
    let staging = root.join(ROOT_STAGING);
    create_catalogue_dir(&staging)?;
    let id = ItemId(token());
    let path = staging.join(&id.0);
    fs::create_dir(&path)?;
    Ok(StagedItem { id, path, admitted: false, root: Some(root.to_owned()), extra: BTreeSet::new() })
}

fn suffix(folder: Folder, path: &str, id: &ItemId, attempt: u32) -> Result<String> {
    let relative = Path::new(path);
    let name = relative.file_name().and_then(|name| name.to_str()).context("invalid group unit name")?;
    let routing_build = folder == Folder::Regions && path.starts_with("tiles/");
    let keep_extension = matches!(folder, Folder::Library | Folder::Models | Folder::Maps | Folder::Regions) && !routing_build;
    let (stem, extension) = if keep_extension {
        name.rsplit_once('.').map_or((name, ""), |(stem, extension)| (stem, &name[name.len() - extension.len() - 1..]))
    } else {
        (name, "")
    };
    let hash = blake3::hash(id.0.as_bytes()).to_hex();
    let tag = format!("--{}-{attempt}", &hash[..12]);
    let max_name = if routing_build { 64usize } else { 255 };
    let mut limit = stem.len().min(max_name.saturating_sub(tag.len() + extension.len()));
    while !stem.is_char_boundary(limit) {
        limit -= 1;
    }
    let name = format!("{}{tag}{extension}", &stem[..limit]);
    Ok(relative.with_file_name(name).to_str().context("invalid group unit name")?.to_owned())
}

/// The local video directory can carry this suffix while its source ID stays stable.
pub(super) fn is_collision_suffix(suffix: &str) -> bool {
    let Some((hash, attempt)) = suffix.strip_prefix("--").and_then(|tag| tag.split_once('-')) else { return false };
    hash.len() == 12 && hash.bytes().all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
        && attempt.parse::<u32>().is_ok_and(|number| number < 1000 && number.to_string() == attempt)
}

pub(super) fn rebase_manifest(manifest: &mut Manifest, seen: &mut BTreeMap<Folder, Seen>, from: &str, to: &str) -> Result<()> {
    if from == to {
        return Ok(());
    }
    let parent = unit(manifest).context("missing manifest parent")?.0;
    for file in &mut manifest.files {
        if file.folder != parent {
            continue;
        }
        let remainder = file.path.strip_prefix(from).context("file is outside its group unit")?;
        let relative = format!("{to}{remainder}");
        ensure!(file.folder.unit(&relative) == Some(to), "invalid group unit suffix");
        if relative != file.path {
            if let Some(keys) = seen.get_mut(&file.folder) {
                if let Some(key) = keys.remove(&file.path) {
                    keys.insert(relative.clone(), key);
                }
            }
            file.path = relative;
        }
    }
    manifest.dependencies = std::mem::take(&mut manifest.dependencies).into_iter().map(|dependency| match dependency {
        Dependency::File { folder, path } if folder == parent => {
            let path = path.strip_prefix(from).map_or(path.clone(), |tail| format!("{to}{tail}"));
            Dependency::File { folder, path }
        }
        dependency => dependency,
    }).collect();
    Ok(())
}

pub(super) fn unused_unit(
    state: &State, id: &ItemId, folder: Folder, root: &Path, original: &str, first_available: bool,
) -> Result<String> {
    let mut destination = original.to_owned();
    for attempt in 0..1000 {
        let path = safe_join_with(root, &destination, &[]).context("invalid group destination")?;
        let icon_occupied = folder == Folder::Library
            && identity(&path.with_file_name(format!("{}.icon.png", path.file_name().unwrap().to_string_lossy())))?.is_some();
        let claimed = state.items.iter().any(|(other, item)| other != id && !item.deleted
            && matches!(&item.location, Location::Root { folder: f, unit } if *f == folder && unit == &destination))
            || state.installing.values().any(|install| {
                matches!(&install.item.location, Location::Root { folder: f, unit } if *f == folder && unit == &destination)
            });
        if !claimed && !icon_occupied && ((attempt == 0 && first_available) || identity(&path)?.is_none()) {
            return Ok(destination);
        }
        destination = suffix(folder, original, id, attempt)?;
    }
    bail!("no free name for group item")
}

pub(super) fn unit_occupied(root: &Path, unit: &str) -> Result<bool> {
    let path = safe_join_with(root, unit, &[]).context("invalid group unit")?;
    let metadata = match fs::symlink_metadata(&path) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == ErrorKind::NotFound => return Ok(false),
        Err(error) => return Err(error.into()),
    };
    if !metadata.is_dir() {
        return Ok(true);
    }
    let mut files = Vec::new();
    enumerate_files(root, &path, &mut files)?;
    Ok(!files.is_empty())
}

fn expected_unit_files<'a>(target: &Path, item: &'a Item) -> Result<BTreeMap<PathBuf, &'a ManifestFile>> {
    let Location::Root { folder, unit } = &item.location else { bail!("previous item was outside the inventory") };
    let mut expected = BTreeMap::new();
    for file in item.manifest.files.iter().filter(|file| file.folder == *folder
        && (file.path == *unit || file.path.strip_prefix(unit).is_some_and(|tail| tail.starts_with('/')))) {
        let relative = inventory_file(Path::new(""), file.folder, &file.path)?;
        let tail = relative.strip_prefix(unit).context("previous file is outside its unit")?;
        let path = if tail.as_os_str().is_empty() { target.to_owned() } else { target.join(tail) };
        expected.insert(path, file);
    }
    Ok(expected)
}

fn local_unit_files(
    target: &Path, directory: &Path, folder: Folder, unit: &str, expected: &BTreeMap<PathBuf, &ManifestFile>,
    local: &mut Vec<PathBuf>,
) -> Result<()> {
    for entry in fs::read_dir(directory)? {
        let entry = entry?;
        let path = entry.path();
        let relative = path.strip_prefix(target)?;
        let text = relative.to_str().context("invalid path in group directory")?;
        let allowed = folder == Folder::Libraries
            && (text == "cache-library.json" || crate::matches_exclusion(folder.skip().iter().copied(), &format!("{unit}/{text}")));
        if allowed && !expected.keys().any(|file| file.starts_with(&path)) {
            local.push(relative.to_owned());
        } else if entry.file_type()?.is_dir() {
            local_unit_files(target, &path, folder, unit, expected, local)?;
        } else {
            ensure!(entry.file_type()?.is_file() && expected.contains_key(&path),
                "the installed unit contains separate local files");
        }
    }
    Ok(())
}

fn exact_old_unit(target: &Path, item: &Item) -> Result<()> {
    let Location::Root { folder, unit } = &item.location else { bail!("previous item was outside the inventory") };
    let metadata = fs::symlink_metadata(target)?;
    ensure!(metadata.is_dir() || metadata.is_file(), "the previous unit is neither a file nor a directory");
    let expected = expected_unit_files(target, item)?;
    if metadata.is_dir() {
        local_unit_files(target, target, *folder, unit, &expected, &mut Vec::new())?;
    }
    for (path, file) in expected {
        let key = match file_key(&path) {
            Ok(key) => key,
            Err(error) if error.downcast_ref::<std::io::Error>().is_some_and(|error| error.kind() == ErrorKind::NotFound) => continue,
            Err(error) => return Err(error),
        };
        ensure!(key.0 == file.entry.size && hash_file(&path)? == file.entry.hash
            && file_key(&path)? == key, "the installed unit has a local edit");
    }
    Ok(())
}

impl Catalogue {
    pub(crate) fn configure_root_installs(&self, roots: &BTreeMap<Folder, PathBuf>, space: &space::Ledger) -> Result<()> {
        self.root_install_allowlist.write().unwrap().clone_from(roots);
        if !self.bridge_enabled { return Ok(()); }
        if let Some(root) = roots.get(&Folder::Indexes).filter(|root| rooted_path(root)) {
            self.register_root(Folder::Indexes, root)?;
            let configured = self.state.lock().unwrap().package_indexes.is_some();
            if !configured {
                self.set_package_indexes(root, BTreeSet::new(), BTreeSet::new())?;
            }
        }
        self.recover_root_installs();
        self.migrate_root_installs(space);
        self.prune_root_stages()?;
        Ok(())
    }

    pub(super) fn approved_root(&self, state: &State, folder: Folder) -> Option<PathBuf> {
        let root = state.roots.get(&folder).filter(|root| root.standalone && !root.inventory_disabled)?;
        (self.root_install_allowlist.read().unwrap().get(&folder) == Some(&root.path)
            && rooted_path(&root.path)).then(|| root.path.clone())
    }

    pub(crate) fn allow_registered_root(&self, folder: Folder, root: &Path) {
        self.root_install_allowlist.write().unwrap().insert(folder, root.to_owned());
    }

    pub(crate) fn group_stage_root(&self, manifest: &Manifest) -> Option<PathBuf> {
        let (folder, _) = unit(manifest)?;
        let state = self.state.lock().unwrap();
        let folders: BTreeSet<_> = manifest.files.iter().map(|file| file.folder).collect();
        if folders.into_iter().any(|folder| self.approved_root(&state, folder).is_none()) {
            return None;
        }
        self.approved_root(&state, folder)
    }

    pub(crate) fn group_stage_sizes(&self, manifest: &Manifest, stage: &Path) -> BTreeMap<PathBuf, u64> {
        let state = self.state.lock().unwrap();
        let mut bytes = BTreeMap::<Folder, u64>::new();
        for file in &manifest.files {
            let total = bytes.entry(file.folder).or_default();
            *total = total.saturating_add(file.entry.size);
        }
        let mut sizes = BTreeMap::new();
        sizes.insert(stage.to_owned(), bytes.values().fold(0u64, |total, bytes| total.saturating_add(*bytes)));
        for (folder, bytes) in bytes {
            if let Some(root) = self.approved_root(&state, folder).filter(|root| !space::same_volume(root, stage)) {
                sizes.insert(root, bytes);
            }
        }
        sizes
    }

    pub(crate) fn begin_group_root_install(&self, root: &Path) -> Result<StagedItem> {
        root_stage(root)
    }

    fn previous_root_item<'a>(&self, state: &'a State, id: &ItemId) -> Option<&'a Item> {
        state.items.get(id).filter(|item| !item.deleted && !state.released_group_items.contains_key(id)
            && (!state.rooted_group_items.contains(id) || matches!(item.origin, Origin::Group(_))))
    }

    pub(super) fn readmit_released_root(&self, state: &mut State, id: &ItemId, incoming: &Item, stage: &StagedItem) -> bool {
        let Some(released) = state.released_group_items.get(id) else { return false };
        let Some(old) = state.items.get(id).filter(|item| !item.deleted && !matches!(item.origin, Origin::Group(_))) else { return false };
        let Location::Root { folder, unit: destination } = &old.location else { return false };
        let Some((source_folder, source_unit)) = unit(&incoming.manifest) else { return false };
        if *folder != source_folder || stage.root.as_ref() != Some(&released.root)
            || incoming.origin != Origin::Group(released.source.clone())
        {
            return false;
        }
        let mut item = incoming.clone();
        item.restored_locally = old.restored_locally;
        item.released_restore_circles.clone_from(&old.released_restore_circles);
        item.location.clone_from(&old.location);
        item.directory = None;
        item.seen.clear();
        if rebase_manifest(&mut item.manifest, &mut item.seen, source_unit, destination).is_err() {
            return false;
        }
        let aliases = state.root_component_paths.get(id);
        let mut borrowed = BTreeSet::new();
        for (file, offered) in item.manifest.files.iter_mut().zip(&incoming.manifest.files) {
            if let Some(path) = aliases.and_then(|aliases| aliases.get(&file.folder)).and_then(|paths|
                paths.iter().find_map(|(path, source)| (source == &offered.path).then_some(path)))
            {
                file.path.clone_from(path);
            }
            let checked = (|| -> Result<_> {
                let root = self.approved_root(state, file.folder).context("released group root disappeared")?;
                let path = inventory_file(&root, file.folder, &file.path)?;
                recovery::check_file_parents(&root, &path)?;
                let key = rooted_file_key(&regular_file(&path)?);
                let same_file = released.keys.get(&file.folder).and_then(|keys| keys.get(&file.path)) == Some(&key);
                let known_hash = same_file && old.manifest.files.iter().any(|part| {
                    part.folder == file.folder && part.path == file.path && part.entry.hash == file.entry.hash
                });
                ensure!(key.0 == file.entry.size && (known_hash || hash_file(&path)? == file.entry.hash)
                    && rooted_file_key(&regular_file(&path)?) == key, "released file changed");
                Ok((key, same_file))
            })();
            let Ok((key, same_file)) = checked else { return false };
            if !same_file || old.linked.contains(&file.path)
                || state.group_borrowed_files.get(id).is_some_and(|paths| paths.contains(&(file.folder, file.path.clone())))
            {
                borrowed.insert((file.folder, file.path.clone()));
            }
            item.seen.entry(file.folder).or_default().insert(file.path.clone(), key);
        }
        item.manifest.project_dependencies_at(aliases);
        item.manifest.files.sort_by(|a, b| (a.folder, &a.path).cmp(&(b.folder, &b.path)));
        if packages::manifest_rejected_at(item.group_manifest(), &packages::package_rejections(state), aliases) {
            return false;
        }
        state.items.insert(id.clone(), item);
        state.released_group_items.remove(id);
        state.rooted_group_items.insert(id.clone());
        state.root_issues.remove(id);
        if borrowed.is_empty() {
            state.group_borrowed_files.remove(id);
        } else {
            state.group_borrowed_files.insert(id.clone(), borrowed);
        }
        state.refresh(None);
        true
    }

    pub(crate) fn take_root_notes(&self) -> Vec<String> {
        std::mem::take(&mut *self.root_notes.lock().unwrap())
    }

    fn root_retry_ready(&self, id: &ItemId) -> bool {
        self.root_retries.lock().unwrap().get(id).is_none_or(|retry| Instant::now() >= retry.next)
    }

    fn root_attempt(&self, id: &ItemId, operation: &str, result: Result<()>) {
        let mut retries = self.root_retries.lock().unwrap();
        if let Err(error) = result {
            let delay = retries.get(id).map_or(Duration::from_secs(30), |retry| {
                retry.delay.saturating_mul(2).min(Duration::from_secs(30 * 60))
            });
            retries.insert(id.clone(), RootRetry { next: Instant::now() + delay, delay });
            self.root_notes.lock().unwrap().push(format!("{operation} for {}: {error:#}", id.0));
        } else {
            retries.remove(id);
        }
    }

    pub(super) fn prepare_root_install(
        &self, state: &mut State, id: &ItemId, stage: &mut StagedItem, mut item: Item,
    ) -> Result<Install> {
        ensure!(!state.installing.contains_key(id), "a group install is still being recovered");
        ensure!(!state.held.values().any(|held| held.locks_item(id)), "item recovery is in progress");
        let (folder, source_unit) = unit(&item.manifest).context("group package needs a managed install")?;
        let source_unit = source_unit.to_owned();
        let root = self.approved_root(state, folder).filter(|root| stage.root.as_ref() == Some(root))
            .context("group inventory root changed while staging")?;
        let root_identity = identity(&root)?.context("group inventory root disappeared")?;
        let previous_has_components = self.previous_root_item(state, id).is_some_and(|old| {
            matches!(&old.location, Location::Root { folder, unit } if !whole_unit(*folder, unit, &old.manifest)
                || borrows_unit(state, id, *folder, unit))
        });
        if previous_has_components || !whole_unit(folder, &source_unit, &item.manifest) {
            let install = self.prepare_file_install(state, id, stage, item, folder, &source_unit, root, root_identity)?;
            state.installing.insert(id.clone(), install.clone());
            return Ok(install);
        }
        let original = safe_join_with(&root, &source_unit, &[]).context("invalid group destination")?;
        recovery::create_path(&root, original.parent().context("invalid group destination")?)?;
        let previous = self.previous_root_item(state, id).and_then(|item| match &item.location {
            Location::Root { folder: old_folder, unit } if *old_folder == folder && !item.deleted => Some((unit, item)),
            _ => None,
        });
        let (destination, previous) = if let Some((unit, previous)) = previous {
            let path = safe_join_with(&root, unit, &[]).context("invalid previous group destination")?;
            recovery::create_path(&root, path.parent().context("invalid previous group destination")?)?;
            let stamp = identity(&path)?;
            if stamp.is_some() {
                exact_old_unit(&path, previous)?;
            }
            (unit.clone(), stamp)
        } else {
            (unused_unit(state, id, folder, &root, &source_unit, false)?, None)
        };
        rebase_manifest(&mut item.manifest, &mut item.seen, &source_unit, &destination)?;
        item.location = Location::Root { folder, unit: destination };
        item.directory = None;
        let source = safe_join_with(&stage.path.join(folder.name()), &source_unit, &[]).context("invalid staged group unit")?;
        let staged = identity(&source)?.context("staged group unit disappeared")?;
        let install = Install { item, root, root_identity, stage: stage.id.clone(), source_unit, staged, previous, files: None, carrying_local: false };
        let target = install.target()?;
        ensure!(space::same_volume(&source, target.parent().unwrap()), "group destination is on another volume");
        state.installing.insert(id.clone(), install.clone());
        Ok(install)
    }

    pub(super) fn activate_root_install(&self, id: &ItemId, install: &Install) -> Result<()> {
        ensure!(self.bridge_enabled, "group exchange is disabled");
        if let Some(files) = &install.files {
            if files.rolling_back {
                files.rollback(self, install)?;
                return self.finish_root_install(id, install, false);
            }
            let rejected = {
                let state = self.state.lock().unwrap();
                packages::manifest_rejected_at(&install.item.manifest, &packages::package_rejections(&state), Some(&files.aliases))
            };
            if rejected {
                return files.abort(self, id, install, anyhow::anyhow!("group index rejected before activation finished"));
            }
            files.activate(self, id, install)?;
            return self.finish_root_install(id, install, true);
        }
        let source = install.source()?;
        let target = install.target()?;
        ensure!(identity(&install.root)? == Some(install.root_identity) && rooted_path(&install.root),
            "group inventory root changed before activation");
        ensure!(source.parent().is_some_and(rooted_path) && target.parent().is_some_and(rooted_path),
            "group installation parent changed before activation");
        ensure!(identity(&source)? == Some(install.staged) && identity(&target)? == install.previous,
            "group installation changed before activation");
        #[cfg(feature = "test-hooks")]
        if self.private.parent().unwrap().join("fail-group-root-before-rename").exists() {
            bail!("test: group install stopped before rename");
        }
        rename_unit(&source, &target, install.previous.is_some())?;
        sync_directory(source.parent().unwrap())?;
        sync_directory(target.parent().unwrap())?;
        #[cfg(feature = "test-hooks")]
        if self.private.parent().unwrap().join("fail-group-root-after-rename").exists() {
            bail!("test: group install stopped after rename");
        }
        self.verify_replaced_unit(id, install)?;
        self.finish_root_install(id, install, true)
    }

    fn verify_replaced_unit(&self, id: &ItemId, install: &Install) -> Result<()> {
        let Some(previous) = install.previous else { return Ok(()) };
        let source = install.source()?;
        let Some(displaced) = identity(&source)? else {
            // The backup catalogue can still contain this intent after the
            // primary committed it and cleaned the stage.
            return Ok(());
        };
        let check = (|| {
            ensure!(displaced == previous, "the group destination was replaced during activation");
            let state = self.state.lock().unwrap();
            if let Location::Root { folder, ref unit } = install.item.location {
                ensure!(!borrows_unit(&state, id, folder, unit), "the displaced group unit contains a borrowed file");
            }
            exact_old_unit(&source, state.items.get(id).context("missing previous group item")?)
        })();
        if let Err(error) = check {
            // Another local writer may have changed the old unit between the
            // preflight and the exchange. Put its exact inode back.
            let target = install.target()?;
            ensure!(identity(&target)? == Some(install.staged) && identity(&source)? == Some(displaced),
                "group activation and local files changed during rollback");
            rename_unit(&source, &target, true)?;
            sync_directory(source.parent().unwrap())?;
            sync_directory(target.parent().unwrap())?;
            self.finish_root_install(id, install, false)?;
            return Err(error).context("kept the local unit after a concurrent change");
        }
        Ok(())
    }

    fn finish_root_install(&self, id: &ItemId, install: &Install, committed: bool) -> Result<()> {
        let mut intent = install.clone();
        if committed && matches!(install.item.location, Location::Root { folder: Folder::Libraries, .. }) {
            self.carry_local_library_files(id, install, &mut intent)?;
        }
        let install = &intent;
        let mut item = install.item.clone();
        if committed {
            item.available = self.read_installed_keys(&mut item);
        }
        let old = self.change(|state| {
            ensure!(state.installing.get(id) == Some(install), "group install intent changed");
            state.installing.remove(id);
            if !committed {
                return Ok(None);
            }
            let available = item.available;
            if let Some(previous) = state.items.get(id) {
                item.restored_locally = previous.restored_locally;
                item.released_restore_circles.clone_from(&previous.released_restore_circles);
            }
            item.index_rejected = packages::manifest_rejected_at(item.group_manifest(), &packages::package_rejections(state),
                install.files.as_ref().map(|plan| &plan.aliases));
            let old = state.items.insert(id.clone(), item);
            state.rooted_group_items.insert(id.clone());
            state.released_group_items.remove(id);
            state.migration_retries.remove(id);
            if !available { state.root_issues.insert(id.clone(), RootIssue::RootFileUnavailable); }
            else { state.root_issues.remove(id); }
            if let Some(plan) = install.files.as_ref().filter(|plan| !plan.aliases.is_empty()) {
                state.root_component_paths.insert(id.clone(), plan.aliases.clone());
            } else {
                state.root_component_paths.remove(id);
            }
            if let Some(borrowed) = install.files.as_ref().map(files::Plan::borrowed).filter(|paths| !paths.is_empty()) {
                state.group_borrowed_files.insert(id.clone(), borrowed.clone());
            } else {
                state.group_borrowed_files.remove(id);
            }
            state.refresh(None);
            Ok(old.filter(|item| item.location == Location::Private).map(|item| self.item_directory(id, &item)))
        })?;
        if let Some(files) = &install.files {
            files.clean_stages(&install.stage);
        }
        let _ = fs::remove_dir_all(install.stage_dir()?);
        if let Some(old) = old {
            // E1 local imports have a bare item token. Managed wire installs
            // and restores have a recognizable directory prefix.
            if old == self.private.join("items").join(&id.0)
                && data_encoding::BASE32_NOPAD.decode(id.0.as_bytes()).is_ok_and(|bytes| bytes.len() == 16)
                && rooted_path(&old)
            {
                let _ = fs::remove_dir_all(old);
            } else {
                self.remove_transfer_directory(&old);
            }
        }
        Ok(())
    }

    fn carry_local_library_files(&self, id: &ItemId, install: &Install, intent: &mut Install) -> Result<()> {
        let source = install.source()?;
        let target = install.target()?;
        if !rooted_path(&source) { return Ok(()); }
        ensure!(rooted_path(&target), "the library destination changed before carrying local files");
        let old = self.state.lock().unwrap().items.get(id).cloned();
        let Some(old) = old else { return Ok(()) };
        let Location::Root { folder: Folder::Libraries, ref unit } = old.location else { return Ok(()) };
        let expected = expected_unit_files(&source, &old)?;
        let mut local = Vec::new();
        local_unit_files(&source, &source, Folder::Libraries, unit, &expected, &mut local)?;
        if local.is_empty() { return Ok(()); }
        // Once a local file has moved to the new directory, recovery must finish
        // the exchange. Rolling it back would put that file in the cleanup tree.
        if !install.carrying_local {
            intent.carrying_local = true;
            self.change(|state| {
                ensure!(state.installing.get(id) == Some(install), "group install intent changed");
                state.installing.insert(id.clone(), intent.clone());
                Ok(())
            })?;
        }
        for relative in local {
            let from = source.join(&relative);
            let to = target.join(relative);
            recovery::check_file_parents(&source, &from)?;
            recovery::create_path(&target, to.parent().context("invalid local library path")?)?;
            rename_unit(&from, &to, false).context("could not carry a local library file across the update")?;
            sync_directory(from.parent().unwrap())?;
            sync_directory(to.parent().unwrap())?;
        }
        Ok(())
    }

    fn read_installed_keys(&self, item: &mut Item) -> bool {
        let roots = self.state.lock().unwrap().roots.clone();
        let mut available = true;
        for file in &item.manifest.files {
            let verified = (|| -> Result<_> {
                let root = &roots.get(&file.folder).context("missing group root")?.path;
                let path = inventory_file(root, file.folder, &file.path)?;
                recovery::check_file_parents(root, &path)?;
                let key = rooted_file_key(&regular_file(&path)?);
                ensure!(key.0 == file.entry.size && hash_file(&path)? == file.entry.hash
                    && rooted_file_key(&regular_file(&path)?) == key, "group file changed during installation");
                Ok(key)
            })();
            if let Ok(key) = verified {
                item.seen.entry(file.folder).or_default().insert(file.path.clone(), key);
            } else {
                available = false;
            }
        }
        available
    }

    pub(crate) fn recover_root_installs(&self) {
        if !self.bridge_enabled { return; }
        let pending = self.state.lock().unwrap().installing.clone();
        for (id, install) in pending {
            if self.root_retry_ready(&id) {
                self.root_attempt(&id, "Could not recover group installation", self.recover_root_install(&id, &install));
            }
        }
    }

    fn recover_root_install(&self, id: &ItemId, install: &Install) -> Result<()> {
        let folder = match install.item.location {
            Location::Root { folder, .. } => folder,
            Location::Private => bail!("invalid group install intent"),
        };
        let approved = self.approved_root(&self.state.lock().unwrap(), folder).as_ref() == Some(&install.root);
        if !approved || !rooted_path(&install.root) || identity(&install.root)? != Some(install.root_identity) {
            return Ok(());
        }
        if install.carrying_local {
            return self.finish_root_install(id, install, true);
        }
        if let Some(files) = &install.files {
            if !files.roots_available(self) {
                return Ok(());
            }
            if files.started(install)? {
                return self.activate_root_install(id, install);
            } else {
                return self.finish_root_install(id, install, false);
            }
        }
        let target = install.target()?;
        ensure!(target.parent().is_some_and(rooted_path), "group recovery destination parent changed");
        let committed = identity(&target)? == Some(install.staged);
        if committed {
            self.verify_replaced_unit(id, install)?;
            if let Some(source_parent) = install.source()?.parent().filter(|path| rooted_path(path)) {
                sync_directory(source_parent)?;
            }
            sync_directory(target.parent().unwrap())?;
        }
        self.finish_root_install(id, install, committed)
    }

    fn prune_root_stages(&self) -> Result<()> {
        let state = self.state.lock().unwrap();
        for folder in state.roots.keys().copied() {
            let Some(root) = self.approved_root(&state, folder) else { continue };
            let staging = root.join(ROOT_STAGING);
            if !rooted_path(&staging) { continue; }
            for entry in fs::read_dir(staging)? {
                let entry = entry?;
                if entry.file_type()?.is_dir()
                    && data_encoding::BASE32_NOPAD.decode(entry.file_name().as_encoded_bytes()).is_ok_and(|bytes| bytes.len() == 16)
                    && !state.installing.values().any(|install| install.stage_dir().is_ok_and(|path| path == entry.path())
                        || install.files.as_ref().is_some_and(|files| files.keeps_stage(&install.stage, &entry.path())))
                {
                    fs::remove_dir_all(entry.path())?;
                }
            }
        }
        Ok(())
    }

    pub(crate) fn migrate_root_installs(&self, space: &space::Ledger) {
        if !self.bridge_enabled { return; }
        let now = now_ms();
        let items = {
            let state = self.state.lock().unwrap();
            state.items.iter().filter(|(id, item)| {
                item.available && !item.deleted && item.location == Location::Private && matches!(item.origin, Origin::Group(_))
                    && !state.installing.contains_key(id) && !state.held.values().any(|row| row.locks_item(id))
            }).filter_map(|(id, item)| {
                let retry = state.migration_retries.get(id).copied().filter(|retry| retry.revision == item.manifest.version);
                retry.is_none_or(|retry| retry.next <= now).then(|| (id.clone(), item.clone(), retry))
            }).collect::<Vec<_>>()
        };
        for (id, item, retry) in items {
            if !self.root_retry_ready(&id) { continue; }
            let revision = item.manifest.version;
            if let Err(error) = self.migrate_root_install(&id, item, space) {
                let delay = retry.map_or(30_000, |retry| retry.delay.saturating_mul(2).min(86_400_000));
                let saved = self.change(|state| {
                    if state.items.get(&id).is_some_and(|item| item.location == Location::Private && item.manifest.version == revision) {
                        state.migration_retries.insert(id.clone(), MigrationRetry { revision, next: now_ms().saturating_add(delay), delay });
                    }
                    Ok(())
                });
                let mut notes = self.root_notes.lock().unwrap();
                notes.push(format!("Could not migrate group installation for {}: {error:#}", id.0));
                if let Err(error) = saved {
                    notes.push(format!("Could not save the group migration retry for {}: {error:#}", id.0));
                    drop(notes);
                    self.root_attempt(&id, "Group migration retry is temporarily in memory", Err(error));
                }
            }
        }
    }

    fn migrate_root_install(&self, id: &ItemId, mut item: Item, space: &space::Ledger) -> Result<()> {
        let Some(root) = self.group_stage_root(&item.manifest) else { return Ok(()) };
        let Some(_reserves): Option<Vec<_>> = self.group_stage_sizes(&item.manifest, &root).into_iter()
            .map(|(path, bytes)| space.reserve(&path, bytes, crate::Inner::free_bytes(&path))).collect()
        else { return Ok(()) };
        let source = self.item_directory(id, &item);
        // A missing or malformed late component should fail before copying
        // earlier components into staging.
        for file in &item.manifest.files {
            let from = managed_path(&source, file.folder, &file.path)?;
            ensure!(regular_file(&from)?.len() == file.entry.size, "managed group component changed before migration");
        }
        let mut stage = root_stage(&root)?;
        for file in &item.manifest.files {
            let from = managed_path(&source, file.folder, &file.path)?;
            let to = inventory_file(&stage.path.join(file.folder.name()), file.folder, &file.path)?;
            recovery::create_path(&stage.path, to.parent().context("invalid group migration parent")?)?;
            fs::copy(from, &to)?;
            let key = file_key(&to)?;
            ensure!(key.0 == file.entry.size && hash_file(&to)? == file.entry.hash && file_key(&to)? == key,
                "managed group item changed during migration");
            fs::File::open(&to)?.sync_all()?;
            item.seen.entry(file.folder).or_default().insert(file.path.clone(), key);
        }
        flush_stage(&stage, &item.manifest)?;
        let result = self.change(|state| {
            ensure!(state.items.get(id).is_some_and(|old| old.directory == item.directory
                && old.location == Location::Private && same_content(&old.manifest, &item.manifest)), "managed group item changed during migration");
            let install = self.prepare_root_install(state, id, &mut stage, item)?;
            stage.admitted = true;
            Ok(install)
        });
        let install = result?;
        self.activate_root_install(id, &install)
    }
}

pub(super) fn flush_stage(stage: &StagedItem, manifest: &Manifest) -> Result<()> {
    for file in &manifest.files {
        let path = managed_path(&stage.path, file.folder, &file.path)?;
        for dir in path.ancestors().skip(1).take_while(|dir| *dir != stage.path) {
            sync_directory(dir)?;
        }
    }
    sync_directory(&stage.path)?;
    sync_directory(stage.path.parent().unwrap())?;
    Ok(())
}

pub(super) fn rename_unit(source: &Path, target: &Path, replace: bool) -> std::io::Result<()> {
    #[cfg(any(target_os = "linux", target_os = "android", target_vendor = "apple"))]
    {
        use std::{ffi::CString, os::unix::ffi::OsStrExt};
        let name = |path: &Path| CString::new(path.as_os_str().as_bytes()).map_err(std::io::Error::other);
        let (source, target) = (name(source)?, name(target)?);
        // Both paths are NUL terminated and remain valid for the syscall.
        #[cfg(any(target_os = "linux", target_os = "android"))]
        let rc = unsafe {
            let flags = if replace { libc::RENAME_EXCHANGE } else { libc::RENAME_NOREPLACE };
            libc::syscall(libc::SYS_renameat2, libc::AT_FDCWD, source.as_ptr(), libc::AT_FDCWD, target.as_ptr(), flags)
        };
        #[cfg(target_vendor = "apple")]
        let rc = unsafe {
            let flags = if replace { libc::RENAME_SWAP } else { libc::RENAME_EXCL };
            libc::renamex_np(source.as_ptr(), target.as_ptr(), flags)
        };
        if rc == 0 { Ok(()) } else { Err(std::io::Error::last_os_error()) }
    }
    #[cfg(not(any(target_os = "linux", target_os = "android", target_vendor = "apple")))]
    {
        let _ = (source, target, replace);
        Err(std::io::Error::new(ErrorKind::Unsupported, "atomic group rename is unavailable"))
    }
}
