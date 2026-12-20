//! Group packages have one publication, including the files the parent needs.
//! Root projections never enter the linked index or the linked share view.

use super::*;
use cache_regions::GroupPackageFile;
use cache_snapshot as snapshot;
use serde_json::Value;
use std::io::Read;

const MAX_METADATA: u64 = 16 * 1024 * 1024;
const MAX_CACHED_SNAPSHOTS: usize = 256;
const INDEX_HIDDEN: &[&str] = &["*/*/snap/*/.managed.json", "*/*/snap/*/.tantivy-meta.lock"];
const LIBRARY_HIDDEN: &[&str] = &[
    "*/published-keywords/library/*/snap/*/.managed.json",
    "*/published-keywords/library/*/snap/*/.tantivy-meta.lock",
];

#[derive(Debug, Clone, PartialEq, Eq, Ord, PartialOrd, Serialize, Deserialize)]
pub(crate) struct IndexSource {
    pub folder: Folder,
    pub unit: String,
    pub kind: String,
    pub source_id: String,
    pub build_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(super) struct Indexes {
    root: PathBuf,
    sources: BTreeSet<IndexSource>,
    rejected: BTreeSet<String>,
    /// The disk policy applied to the committed projections and journal.
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    disk_rejected: BTreeSet<String>,
}

#[derive(PartialEq, Eq)]
pub(super) struct IndexInputs {
    seals: Vec<(PathBuf, FileIdentity)>,
    rejected: BTreeSet<String>,
}

impl Indexes {
    fn inputs(&self) -> IndexInputs {
        let seals = self.sources.iter().flat_map(|source| {
            let relative = format!("{}/{}", source.kind, snapshot::encode_source_id(&source.source_id));
            let Some(directory) = join(&self.root, Folder::Indexes, &relative) else { return Vec::new() };
            let builds = source.build_id.clone().map_or_else(|| snapshot::list(&directory), |build| vec![build]);
            builds.into_iter().filter_map(|build| {
                let seal = format!("{relative}/snap/{build}/{}", snapshot::MANIFEST);
                let path = checked_file(&self.root, Folder::Indexes, &seal)?;
                let identity = FileIdentity::read(&path)?;
                Some((path, identity))
            }).collect()
        }).collect();
        IndexInputs { seals, rejected: self.committed_rejections() }
    }

    fn disk_rejections(&self) -> BTreeSet<String> {
        snapshot::read_rejected(&self.root).into_iter().filter_map(|row| {
            let kind = row["kind"].as_str()?;
            let source = snapshot::encode_source_id(row["source_id"].as_str()?);
            let build = row["build_id"].as_str()?;
            Some(format!("{kind}/{source}/snap/{build}"))
        }).collect()
    }

    fn committed_rejections(&self) -> BTreeSet<String> {
        self.rejected.union(&self.disk_rejected).cloned().collect()
    }

    fn rejects(&self, part: SnapshotPath<'_>) -> bool {
        self.rejected.contains(&snapshot_key(part)) || rejected_on_disk(&self.root, part)
    }
}

pub(super) fn index_root(state: &State) -> Option<&Path> {
    state.package_indexes.as_ref().map(|indexes| indexes.root.as_path())
}

pub(super) fn package_rejections(state: &State) -> BTreeSet<String> {
    state.package_indexes.as_ref().map_or_else(BTreeSet::new, |indexes| {
        let mut rejected = indexes.disk_rejections();
        rejected.extend(indexes.rejected.iter().cloned());
        rejected
    })
}

pub(super) fn committed_package_rejections(state: &State) -> BTreeSet<String> {
    state.package_indexes.as_ref().map_or_else(BTreeSet::new, Indexes::committed_rejections)
}

pub(super) fn hidden(folder: Folder) -> Vec<String> {
    let patterns = match folder {
        Folder::Indexes => INDEX_HIDDEN,
        Folder::Libraries => LIBRARY_HIDDEN,
        _ => &[],
    };
    patterns.iter().map(|pattern| (*pattern).to_owned()).collect()
}

pub(super) fn join(root: &Path, folder: Folder, relative: &str) -> Option<PathBuf> {
    if relative.contains('\0') {
        return None;
    }
    safe_join_with(root, relative, &hidden(folder))
}

fn checked_file(root: &Path, folder: Folder, relative: &str) -> Option<PathBuf> {
    let path = join(root, folder, relative)?;
    if !path.ancestors().skip(1).take_while(|parent| *parent != root)
        .chain(std::iter::once(root)).all(|dir| fs::symlink_metadata(dir).is_ok_and(|meta| meta.is_dir()))
        || file_key(&path).is_err()
    {
        return None;
    }
    Some(path)
}

#[derive(PartialEq, Eq)]
struct FileIdentity {
    size: u64,
    modified: std::time::SystemTime,
    #[cfg(unix)]
    inode: (u64, u64, i64, i64),
}

impl FileIdentity {
    fn read(path: &Path) -> Option<Self> {
        #[cfg(unix)]
        use std::os::unix::fs::MetadataExt;
        let meta = fs::symlink_metadata(path).ok()?;
        meta.is_file().then_some(Self {
            size: meta.len(), modified: meta.modified().ok()?,
            #[cfg(unix)]
            inode: (meta.dev(), meta.ino(), meta.ctime(), meta.ctime_nsec()),
        })
    }
}

struct SnapshotFile {
    relative: String,
    full: PathBuf,
    stamp: FileIdentity,
}

impl SnapshotFile {
    fn read(root: &Path, folder: Folder, relative: String) -> Option<Self> {
        let full = checked_file(root, folder, &relative)?;
        let stamp = FileIdentity::read(&full)?;
        Some(Self { relative, full, stamp })
    }

    fn current(&self, root: &Path, folder: Folder) -> bool {
        checked_file(root, folder, &self.relative).as_ref() == Some(&self.full)
            && FileIdentity::read(&self.full).as_ref() == Some(&self.stamp)
    }
}

struct SealedSnapshot {
    manifest: snapshot::Manifest,
    files: Vec<SnapshotFile>,
}

#[derive(Default)]
pub(super) struct SnapshotCache {
    entries: BTreeMap<PathBuf, (SealedSnapshot, Vec<ManifestFile>)>,
}

fn metadata<T: serde::de::DeserializeOwned>(path: &Path) -> Option<T> {
    let mut bytes = Vec::new();
    fs::File::open(path).ok()?.take(MAX_METADATA + 1).read_to_end(&mut bytes).ok()?;
    (bytes.len() as u64 <= MAX_METADATA).then(|| serde_json::from_slice(&bytes).ok()).flatten()
}

/// A wire path for a file in one sealed snapshot. Embedded library indexes
/// use the same structure under their package's published-keywords directory.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
struct SnapshotPath<'a> {
    kind: &'a str,
    source: &'a str,
    build: &'a str,
    name: &'a str,
    prefix: &'a str,
}

fn snapshot_path(folder: Folder, path: &str) -> Option<SnapshotPath<'_>> {
    let rest = match folder {
        Folder::Indexes => path,
        Folder::Libraries => path.split_once('/')?.1.strip_prefix("published-keywords/")?,
        _ => return None,
    };
    let [kind, source, "snap", build, name]: [&str; 5] = rest.split('/').collect::<Vec<_>>().try_into().ok()? else {
        return None;
    };
    let prefix = path.strip_suffix(name)?.strip_suffix('/')?;
    Some(SnapshotPath { kind, source, build, name, prefix })
}

pub(crate) fn published_last(folder: Folder, path: &str) -> bool {
    snapshot_path(folder, path).is_some_and(|part| part.name == snapshot::MANIFEST)
        || (folder == Folder::Videos && path.split('/').count() == 4 && path.ends_with("/manifest.json"))
}

/// Dependency rows in the same manifest and recovery unit as their parent.
pub(super) fn dependency(folder: Folder, path: &str) -> bool {
    let name = path.rsplit('/').next().unwrap_or(path);
    match folder {
        Folder::Indexes => true,
        Folder::Library => name.ends_with(".icon.png"),
        Folder::Libraries => snapshot_path(folder, path).is_some() || name.ends_with(".icon.png") || name == "icon.png",
        Folder::Maps => map_part(path).is_some_and(|(_, name)| !name.ends_with(".sqlite")) || map_root_delete(path).is_some(),
        Folder::Regions => matches!(region_part(path), Some(GroupPackageFile::Places { .. } | GroupPackageFile::Record { .. })),
        Folder::Videos => name.starts_with("captions-") || name.ends_with(".vtt"),
        _ => false,
    }
}

pub(super) fn detached_dependency(folder: Folder, path: &str) -> bool {
    folder == Folder::Indexes || generated_projection(folder, path)
}

pub(super) fn generated_projection(folder: Folder, path: &str) -> bool {
    (folder == Folder::Maps && !path.ends_with(".sqlite"))
        || (folder == Folder::Regions && matches!(region_part(path), Some(GroupPackageFile::Record { deletes: false, .. })))
}

pub(super) fn can_recreate_map_package(folder: Folder, root: &Path, files: &[ManifestFile], me: &str) -> bool {
    match folder {
        Folder::Maps => files.iter().any(|file| file.entry.ver.by == me && file.path.ends_with(".sqlite")),
        Folder::Regions => {
            let writer = map_writer(root);
            let build = cache_regions::group_routing_build(root);
            files.iter().any(|file| matches!(owned_region_part(file, me, writer.as_deref(), build.as_deref()),
                Some(GroupPackageFile::Routing { .. } | GroupPackageFile::Places { .. } | GroupPackageFile::Offroad)))
        }
        _ => true,
    }
}

fn map_part(path: &str) -> Option<(&str, &str)> {
    let (layer, name) = path.strip_prefix("store-share/")?.split_once('/')?;
    (!layer.is_empty() && cache_layers::share::group_layer_file(name)).then_some((layer, name))
}

fn map_root_delete(path: &str) -> Option<&str> {
    let name = path.strip_prefix("store-share/")?;
    (!name.contains('/') && name.ends_with(".deletes.json") && cache_layers::share::group_layer_file(name)).then_some(name)
}

fn region_part(path: &str) -> Option<GroupPackageFile<'_>> {
    if [".part", ".tmp", "-wal", "-shm", "-journal"].iter().any(|suffix| path.ends_with(suffix)) {
        return None;
    }
    cache_regions::group_package_file(path)
}

fn owned_region_part<'a>(file: &'a ManifestFile, me: &str, writer: Option<&str>, routing: Option<&str>) -> Option<GroupPackageFile<'a>> {
    let part = region_part(&file.path)?;
    if file.entry.ver.by != me { return None; }
    let own_history = || file.entry.hist.iter().all(|v| v.by == me);
    let allowed = match part {
        GroupPackageFile::Places { device, .. } | GroupPackageFile::Record { device, .. } => writer.is_none_or(|id| id == device),
        GroupPackageFile::Routing { build } => routing == Some(build) && own_history(),
        GroupPackageFile::Offroad => own_history(),
    };
    allowed.then_some(part)
}

fn index_kind(folder: Folder, kind: &str) -> bool {
    match folder {
        Folder::Library => matches!(kind, "zim" | "zim-pdf" | "zim-captions" | "zim-epub"),
        Folder::Libraries => kind == "library",
        Folder::Regions => matches!(kind, "region-index" | "places-index"),
        Folder::Videos => kind == "captions",
        _ => false,
    }
}

fn parent_unit(files: &[ManifestFile]) -> Option<(Folder, &str)> {
    files.iter().find_map(|file| Some((file.folder, file.folder.unit(&file.path)?)))
}

pub(super) fn wire_shape(files: &[ManifestFile]) -> bool {
    let Some((parent, unit)) = parent_unit(files) else { return false };
    if parent == Folder::Libraries && !files.iter().any(|file| {
        file.folder == parent && !dependency(file.folder, &file.path)
    }) {
        return false;
    }
    if parent == Folder::Videos && !files.iter().any(|file| file.path == format!("{unit}/manifest.json")) {
        return false;
    }
    let mut snapshots = BTreeMap::new();
    let mut hashes = BTreeMap::new();
    let mut routing_build = None;
    files.iter().all(|file| {
        if hashes.insert(&file.entry.hash, file.entry.size).is_some_and(|size| size != file.entry.size) {
            return false;
        }
        let folder = file.folder;
        let path = file.path.as_str();
        if folder == Folder::Indexes || (folder == Folder::Libraries && embedded(path)) {
            return snapshot_path(folder, path).is_some_and(|part| {
                let entry = snapshots.entry((part.kind, part.source)).or_insert((folder, part.prefix, false));
                entry.2 |= part.name == snapshot::MANIFEST;
                index_kind(parent, part.kind) && (entry.0, entry.1) == (folder, part.prefix)
            });
        }
        match folder {
            Folder::Maps => map_part(path).is_some() || map_root_delete(path).is_some(),
            Folder::Regions => match region_part(path) {
                Some(GroupPackageFile::Routing { build }) => *routing_build.get_or_insert(build) == build,
                part => part.is_some(),
            },
            Folder::Videos => ![".part", ".tmp", ".download"].iter().any(|suffix| path.ends_with(suffix)),
            _ => true,
        }
    }) && snapshots.values().all(|(_, _, sealed)| *sealed)
}

fn embedded(path: &str) -> bool {
    path.split_once('/').is_some_and(|(_, tail)| tail.starts_with("published-keywords/"))
}

/// libzim and the Rust ZIM reader both use the UUID stored in the 80-byte
/// header. Reading its first 24 bytes avoids opening or indexing the archive.
fn zim_uuid(path: &Path) -> Option<String> {
    let mut header = [0u8; 24];
    fs::File::open(path).ok()?.read_exact(&mut header).ok()?;
    if header[..4] != [0x5a, 0x49, 0x4d, 0x04] { return None; }
    let hex = data_encoding::HEXLOWER.encode(&header[8..]);
    Some(format!("{}-{}-{}-{}-{}", &hex[..8], &hex[8..12], &hex[12..16], &hex[16..20], &hex[20..]))
}

fn library_source(unit: &str, mut locate: impl FnMut(&str) -> Option<PathBuf>) -> Option<String> {
    let path = format!("{unit}/cache-library.json");
    let Some(path) = locate(&path) else { return Some(unit.to_owned()) };
    let value: Value = metadata(&path)?;
    let id = value["library_id"].as_str()?.trim();
    if id.is_empty() { return None; }
    let version = value["version"].as_u64().map(|n| n.to_string())
        .or_else(|| value["version"].as_str().map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned));
    Some(version.map_or_else(|| id.to_owned(), |v| format!("{id}@{v}")))
}

struct VideoFiles {
    source: String,
    paths: BTreeSet<String>,
    has_captions: bool,
}

fn video_files(unit: &str, mut locate: impl FnMut(&str) -> Option<PathBuf>) -> Option<VideoFiles> {
    let manifest = format!("{unit}/manifest.json");
    let value: Value = metadata(&locate(&manifest)?)?;
    let expected = unit.strip_prefix("downloads/")?;
    let id = format!("{}/{}", value["instance"].as_str()?, value["uuid"].as_str()?);
    if id != expected && !expected.strip_prefix(&id).is_some_and(root_install::is_collision_suffix) {
        return None;
    }
    let primary = value["file"].as_str()?;
    let captions = value["captions"].as_array();
    let mut names = BTreeSet::new();
    for name in std::iter::once(primary).chain(value["thumbnail"].as_str())
        .chain(captions.into_iter().flatten().map(|caption| caption["file"].as_str().unwrap_or_default()))
    {
        if name.contains('/') || name.starts_with('.') || name == snapshot::MANIFEST
            || [".part", ".tmp", ".download"].iter().any(|suffix| name.ends_with(suffix))
        {
            return None;
        }
        let relative = format!("{unit}/{name}");
        let path = locate(&relative)?;
        if name == primary && value["size"].as_u64().is_some_and(|size| file_key(&path).ok().is_none_or(|key| key.0 != size)) {
            return None;
        }
        names.insert(relative);
    }
    names.insert(manifest);
    Some(VideoFiles { source: id.to_ascii_lowercase(), paths: names, has_captions: captions.is_some_and(|files| !files.is_empty()) })
}

fn sources_for(files: &[ManifestFile], mut locate: impl FnMut(Folder, &str) -> Option<PathBuf>) -> BTreeSet<(String, String)> {
    let Some((folder, unit)) = parent_unit(files) else { return BTreeSet::new() };
    match folder {
        Folder::Library => locate(folder, unit).and_then(|path| zim_uuid(&path)).into_iter().flat_map(|id| {
            ["zim", "zim-pdf", "zim-captions", "zim-epub"].map(move |kind| (kind.to_owned(), id.clone()))
        }).collect(),
        Folder::Libraries => library_source(unit, |path| locate(folder, path)).into_iter()
            .map(|id| ("library".to_owned(), id)).collect(),
        Folder::Videos => video_files(unit, |path| locate(folder, path)).into_iter()
            .filter(|files| files.has_captions).map(|files| ("captions".to_owned(), files.source)).collect(),
        Folder::Regions => files.iter().filter_map(|file| {
            match region_part(&file.path)? {
                GroupPackageFile::Routing { build } => Some(("region-index".to_owned(), build.to_owned())),
                GroupPackageFile::Places { build, .. } => Some(("places-index".to_owned(), build.to_owned())),
                _ => None,
            }
        }).collect(),
        _ => BTreeSet::new(),
    }
}

fn rejected_on_disk(root: &Path, part: SnapshotPath<'_>) -> bool {
    snapshot::read_rejected(root).iter().any(|row| {
        row["kind"].as_str() == Some(part.kind) && row["build_id"].as_str() == Some(part.build)
            && row["source_id"].as_str().is_some_and(|id| snapshot::encode_source_id(id) == part.source)
    })
}

fn snapshot_files(
    root: &Path, folder: Folder, part: SnapshotPath<'_>, source: &str,
) -> Option<SealedSnapshot> {
    let manifest_path = format!("{}/{}", part.prefix, snapshot::MANIFEST);
    let seal = SnapshotFile::read(root, folder, manifest_path.clone())?;
    let manifest: snapshot::Manifest = metadata(&seal.full)?;
    if manifest.kind != part.kind || manifest.source_id != source || manifest.format == 0 {
        return None;
    }
    if matches!(part.kind, "region-index" | "places-index") && !cache_regions::group_index_compatible(&manifest) {
        return None;
    }
    let mut files = BTreeMap::new();
    for file in &manifest.files {
        if file.path.contains('/') || file.path == snapshot::MANIFEST {
            return None;
        }
        let relative = format!("{}/{}", part.prefix, file.path);
        let part = SnapshotFile::read(root, folder, relative.clone())?;
        if !Folder::Indexes.valid(&relative) || !folder.valid(&relative)
            || snapshot::hash_file(&part.full).ok()? != (file.sha256.clone(), file.size)
            || files.insert(relative, part).is_some()
        {
            return None;
        }
    }
    // The empty Tantivy lock is part of the sealed representation, but isn't listed by Tantivy.
    let lock = format!("{}/{}", part.prefix, snapshot::META_LOCK);
    if let Some(part) = SnapshotFile::read(root, folder, lock.clone()).filter(|file| file.stamp.size == 0) {
        files.insert(lock, part);
    }
    if files.is_empty() {
        return None;
    }
    files.insert(manifest_path, seal);
    let files: Vec<_> = files.into_values().collect();
    files.iter().all(|file| file.current(root, folder)).then_some(SealedSnapshot { manifest, files })
}

impl Item {
    pub(super) fn group_manifest(&self) -> &Manifest {
        self.projection.as_ref().unwrap_or(&self.manifest)
    }

    pub(super) fn group_files(&self) -> &[ManifestFile] {
        &self.group_manifest().files
    }

    pub(super) fn package_issue(&self) -> Option<&'static str> {
        if self.index_rejected {
            Some("index_rejected")
        } else if self.projection.as_ref().is_some_and(|projection| projection.files.is_empty()) {
            Some("empty_projection")
        } else {
            None
        }
    }

    pub(super) fn group_available(&self) -> bool {
        self.available && self.package_issue().is_none()
    }
}

impl Catalogue {
    pub(crate) fn set_package_indexes(
        &self, root: &Path, sources: BTreeSet<IndexSource>, rejected: BTreeSet<String>,
    ) -> Result<()> {
        ensure!(self.bridge_available(), "circle catalogue unavailable");
        self.protect_root(root)?;
        let root = root.canonicalize()?;
        ensure!(root.is_dir(), "index package root must be a directory");
        self.refresh_package_indexes_with(Some(Indexes { root, sources, rejected, disk_rejected: BTreeSet::new() }))
    }

    pub(crate) fn refresh_package_indexes(&self) -> Result<()> {
        self.refresh_package_indexes_with(None)
    }

    pub(crate) fn refresh_package_rejections(&self) -> Result<()> {
        let changed = self.state.lock().unwrap().package_indexes.as_ref()
            .is_some_and(|indexes| indexes.disk_rejected != indexes.disk_rejections());
        if changed { self.refresh_package_indexes()?; }
        Ok(())
    }

    fn refresh_package_indexes_with(&self, plan: Option<Indexes>) -> Result<()> {
        if !self.bridge_enabled || !self.available { return Ok(()); }
        let mut last_inputs = self.package_index_inputs.lock().unwrap();
        let stored = self.state.lock().unwrap().package_indexes.clone();
        let Some(mut indexes) = plan.or_else(|| stored.clone()) else { return Ok(()) };
        indexes.disk_rejected = indexes.disk_rejections();
        let inputs = indexes.inputs();
        if stored.as_ref() == Some(&indexes) && last_inputs.as_ref() == Some(&inputs) { return Ok(()); }
        self.change(|state| {
            state.package_indexes = Some(indexes.clone());
            self.refresh_root_packages(state, None);
            if last_inputs.as_ref().is_none_or(|last| last.rejected != inputs.rejected) {
                for (id, item) in &mut state.items {
                    if state.rooted_group_items.contains(id) {
                        item.index_rejected = manifest_rejected_at(item.group_manifest(), &inputs.rejected, state.root_component_paths.get(id));
                        continue;
                    }
                    if item.location != Location::Private || item.deleted { continue; }
                    let rejected = manifest_rejected(item.group_manifest(), &inputs.rejected);
                    item.index_rejected = rejected || (item.index_rejected && item.available
                        && verify_package(&item.manifest, &self.item_directory(id, item), Some(&indexes)).is_err());
                }
            }
            state.refresh(None);
            Ok(())
        })?;
        *last_inputs = Some(inputs);
        self.clean_package_projections();
        Ok(())
    }

    pub(super) fn refresh_root_packages(&self, state: &mut State, only: Option<Folder>) {
        if !self.bridge_enabled {
            return;
        }
        let rejected = package_rejections(state);
        for (id, item) in state.items.iter_mut().filter(|(_, item)| item.available && !item.deleted) {
            // Rooted imports already own a verified wire manifest across the final roots.
            // A local source plan only projects items discovered by the local scanner.
            if state.rooted_group_items.contains(id) { continue; }
            let Location::Root { folder, .. } = &item.location else { continue };
            if only.map_or(*folder == Folder::Maps, |only| only != *folder) { continue; }
            let Some(root) = state.roots.get(folder).map(|root| root.path.as_path()) else { continue };
            self.project_root_item(item, root, state.package_indexes.as_ref(), &rejected, None);
        }
    }

    /// Recovery previews use the held file in place of its live path and
    /// compute generated entries without writing them into projection storage.
    pub(super) fn project_root_item(
        &self, item: &mut Item, root: &Path, indexes: Option<&Indexes>,
        rejected: &BTreeSet<String>, restoring: Option<(&str, &Path)>,
    ) {
        let Location::Root { folder, .. } = &item.location else { return };
        if !matches!(folder, Folder::Library | Folder::Libraries | Folder::Maps | Folder::Regions | Folder::Videos) {
            return;
        }
        let locate = |folder, path: &str| restoring.filter(|(relative, _)| *relative == path)
            .map(|(_, held)| held.to_owned()).or_else(|| checked_file(root, folder, path));
        let mut files = self.project_files(item, root, indexes, &locate, restoring.is_none());
        item.index_rejected = item.projection.as_ref().is_some_and(|prior| {
            if !manifest_rejected(prior, rejected) { return false; }
            let owned = sources_for(&files, &locate);
            let replacements: BTreeSet<_> = files.iter().filter_map(|file| snapshot_path(file.folder, &file.path))
                .map(|part| (part.kind, part.source)).collect();
            prior.files.iter().filter_map(|file| snapshot_path(file.folder, &file.path)).any(|part| {
                rejected.contains(&snapshot_key(part)) && !replacements.contains(&(part.kind, part.source))
                    && owned.iter().any(|(kind, source)| kind == part.kind && snapshot::encode_source_id(source) == part.source)
            })
        });
        if item.index_rejected { return; }
        files.sort_by(|a, b| (a.folder, &a.path).cmp(&(b.folder, &b.path)));
        let version = item.projection.as_ref().map_or(item.manifest.version, |prior| {
            prior.version.saturating_add(u64::from(!same_files(&prior.files, &files)))
        });
        let mut projection = Manifest { version, files, dependencies: BTreeSet::new() };
        projection.project_dependencies();
        item.projection = Some(projection);
    }

    pub(super) fn clean_package_projections(&self) {
        if !self.bridge_enabled { return; }
        let dir = self.private.join("projections");
        let state = self.state.lock().unwrap();
        if !fs::symlink_metadata(&dir).is_ok_and(|meta| meta.is_dir()) { return; }
        let keep: BTreeSet<_> = state.items.values().filter(|item| item.available && !item.deleted)
            .filter_map(|item| item.projection.as_ref()).flat_map(|manifest| &manifest.files)
            .filter(|file| generated_projection(file.folder, &file.path)).map(|file| file.entry.hash.as_str())
            .chain(state.held.values().flat_map(|hold| hold.pending_dependency_paths())
                .filter(|path| path.parent() == Some(dir.as_path())).filter_map(|path| path.file_name()?.to_str()))
            .collect();
        for file in fs::read_dir(dir).into_iter().flatten().flatten() {
            let name = file.file_name();
            let Some(name) = name.to_str() else { continue };
            let hash = name.split_once(".tmp.").map_or(name, |(hash, _)| hash);
            if hash.parse::<cache_store::Hash>().is_ok() && !keep.contains(name) && file.file_type().is_ok_and(|kind| kind.is_file()) {
                let _ = fs::remove_file(file.path());
            }
        }
    }

    fn project_files(
        &self, item: &Item, root: &Path, indexes: Option<&Indexes>,
        locate: &impl Fn(Folder, &str) -> Option<PathBuf>, persist: bool,
    ) -> Vec<ManifestFile> {
        let Location::Root { folder, unit } = &item.location else { return Vec::new() };
        let folder = *folder;
        let device = if matches!(folder, Folder::Maps | Folder::Regions) {
            map_writer(root)
        } else {
            None
        };
        let own_writer = |name: &str, file: &ManifestFile| {
            file.entry.ver.by == self.me && device.as_deref().is_none_or(|id| id == name)
        };
        let routing_build = (folder == Folder::Regions).then(|| cache_regions::group_routing_build(root)).flatten();
        let mut files: Vec<_> = item.manifest.files.iter().filter(|file| match folder {
            Folder::Libraries => !embedded(&file.path),
            Folder::Maps => map_part(&file.path).and_then(|(_, name)| name.strip_suffix(".sqlite"))
                .is_some_and(|name| own_writer(name, file)),
            Folder::Regions => owned_region_part(file, &self.me, device.as_deref(), routing_build.as_deref()).is_some(),
            Folder::Videos => ![".part", ".tmp", ".download"].iter().any(|suffix| file.path.ends_with(suffix)),
            _ => true,
        }).cloned().collect();
        if folder == Folder::Regions {
            for file in &mut files {
                if !generated_projection(folder, &file.path) { continue; }
                let record = locate(folder, &file.path).and_then(|path| metadata(&path));
                let Some(value) = record.and_then(|value| cache_regions::group_region_record(&value)) else {
                    return Vec::new();
                };
                let Ok(projected) = self.projected_json(folder, file.path.clone(), value, persist) else { return Vec::new() };
                *file = projected;
            }
        }
        if folder == Folder::Videos {
            let Some(video) = video_files(unit, |path| locate(folder, path)) else { return Vec::new() };
            files.retain(|file| video.paths.contains(&file.path));
            if files.len() != video.paths.len() { return Vec::new(); }
        }
        if folder == Folder::Maps {
            let layer = unit.strip_prefix("store-share/").unwrap_or(unit);
            let mut metadata = cache_layers::share::group_layer_metadata(root, layer);
            let delete_name = device.as_ref().map(|id| format!("{id}.deletes.json"));
            if let Some((id, name)) = device.as_ref().zip(delete_name.as_deref()) {
                if let Some(deletes) = cache_layers::share::group_layer_deletes(root, id, layer) {
                    metadata.push((name, deletes));
                }
            }
            if !files.is_empty() || metadata.iter().any(|(name, _)| name.ends_with(".deletes.json")) {
                for (name, value) in metadata {
                    let Ok(file) = self.projected_json(folder, format!("{unit}/{name}"), value, persist) else {
                        return Vec::new();
                    };
                    files.push(file);
                }
            }
        }
        let owned = sources_for(&files, locate);
        for (kind, source) in &owned {
            let encoded = snapshot::encode_source_id(source);
            let shared = indexes.and_then(|indexes| {
                let source_dir = format!("{kind}/{encoded}");
                let allowed = indexes.sources.iter().find(|allowed| {
                    allowed.folder == folder && allowed.unit == *unit && allowed.kind == *kind && allowed.source_id == *source
                })?;
                self.pick_snapshot(&indexes.root, Folder::Indexes, &source_dir, source,
                    allowed.build_id.as_deref(), Some(indexes))
            });
            let picked = shared.or_else(|| {
                (folder == Folder::Libraries).then(|| {
                    let source_dir = format!("{unit}/published-keywords/library/{encoded}");
                    self.pick_snapshot(root, folder, &source_dir, source, None, indexes)
                }).flatten()
            });
            files.extend(picked.into_iter().flatten());
        }
        files
    }

    fn pick_snapshot(
        &self, root: &Path, folder: Folder, source_dir: &str, source: &str,
        build: Option<&str>, indexes: Option<&Indexes>,
    ) -> Option<Vec<ManifestFile>> {
        let directory = join(root, folder, source_dir)?;
        let candidates = build.map_or_else(|| snapshot::list(&directory), |build| vec![build.to_owned()]);
        let mut picks = Vec::new();
        for build in candidates {
            let relative = format!("{source_dir}/snap/{build}/manifest.json");
            let Some(part) = snapshot_path(folder, &relative) else { continue };
            let index_root = if folder == Folder::Libraries {
                root.join(source_dir.split_once("/published-keywords/")?.0).join("published-keywords")
            } else {
                root.to_owned()
            };
            if indexes.is_some_and(|indexes| indexes.rejects(part))
                || rejected_on_disk(&index_root, part)
            {
                continue;
            }
            let Some((manifest, rows)) = self.cached_snapshot(root, folder, part, source, &relative) else { continue };
            let generation = if part.kind == "library" { snapshot::generation_of(&manifest) } else { 0 };
            let created = chrono::DateTime::parse_from_rfc3339(&manifest.created).ok();
            picks.push((std::cmp::Reverse(generation), std::cmp::Reverse(created), build, rows));
        }
        picks.sort_by(|a, b| (&a.0, &a.1, &a.2).cmp(&(&b.0, &b.1, &b.2)));
        picks.into_iter().next().map(|(_, _, _, rows)| rows)
    }

    fn cached_snapshot(
        &self, root: &Path, folder: Folder, part: SnapshotPath<'_>, source: &str, relative: &str,
    ) -> Option<(snapshot::Manifest, Vec<ManifestFile>)> {
        let key = checked_file(root, folder, relative)?;
        let mut cache = self.snapshot_cache.lock().ok()?;
        if let Some((sealed, rows)) = cache.entries.get(&key) {
            if sealed.files.iter().all(|file| file.current(root, folder)) {
                return Some((sealed.manifest.clone(), rows.clone()));
            }
        }
        cache.entries.remove(&key);
        #[cfg(test)]
        {
            let device = self.private.parent().expect("device directory");
            let marker = device.join("hold-linked-recovery-hash");
            if marker.exists() {
                fs::write(device.join("linked-recovery-hash-waiting"), b"").ok()?;
                let deadline = std::time::Instant::now() + std::time::Duration::from_secs(8);
                while marker.exists() && std::time::Instant::now() < deadline {
                    std::thread::sleep(std::time::Duration::from_millis(10));
                }
            }
        }
        let sealed = snapshot_files(root, folder, part, source)?;
        let rows = sealed.files.iter().map(|file| {
            let hash = hash_file(&file.full).ok()?;
            file.current(root, folder).then(|| ManifestFile {
                folder, path: file.relative.clone(), entry: Entry {
                    hash, size: file.stamp.size, deleted: false, ver: Ver { at: 0, by: self.me.clone() },
                    hist: Vec::new(), ctr: 0,
                },
            })
        }).collect::<Option<Vec<_>>>()?;
        let result = (sealed.manifest.clone(), rows.clone());
        if cache.entries.len() >= MAX_CACHED_SNAPSHOTS {
            cache.entries.pop_first();
        }
        cache.entries.insert(key, (sealed, rows));
        Some(result)
    }

    fn projected_json(&self, folder: Folder, path: String, value: Value, persist: bool) -> Result<ManifestFile> {
        let bytes = serde_json::to_vec(&value)?;
        let hash = blake3::hash(&bytes).to_hex().to_string();
        if persist {
            create_catalogue_dir(&self.private)?;
            let dir = self.private.join("projections");
            fs::create_dir_all(&dir)?;
            ensure!(fs::symlink_metadata(&dir)?.is_dir(), "projection storage is not a directory");
            let target = dir.join(&hash);
            if !fs::symlink_metadata(&target).is_ok_and(|meta| meta.is_file() && meta.len() == bytes.len() as u64) {
                replace_catalogue(&target, &bytes)?;
            }
        }
        let entry = Entry { hash, size: bytes.len() as u64, deleted: false,
            ver: Ver { at: 0, by: self.me.clone() }, hist: Vec::new(), ctr: 0 };
        Ok(ManifestFile { folder, path, entry })
    }

    pub(super) fn projection_location(&self, state: &State, item: &Item, file: &ManifestFile) -> Option<PathBuf> {
        let Location::Root { folder, .. } = item.location else { return None };
        if generated_projection(file.folder, &file.path) {
            let hash: cache_store::Hash = file.entry.hash.parse().ok()?;
            return Some(self.private.join("projections").join(hash.to_hex()));
        }
        let root = if file.folder == Folder::Indexes {
            &state.package_indexes.as_ref()?.root
        } else {
            &state.roots.get(&folder)?.path
        };
        join(root, file.folder, &file.path)
    }

    pub(super) fn rejected_package_index(&self, state: &State, file: &ManifestFile) -> bool {
        rejected_index(state.package_indexes.as_ref(), file)
    }

    pub(super) fn projection_path(&self, state: &State, item: &Item, file: &ManifestFile) -> Option<PathBuf> {
        if self.rejected_package_index(state, file) { return None; }
        if generated_projection(file.folder, &file.path) {
            let path = self.projection_location(state, item, file)?;
            return checked_file(&self.private.join("projections"), file.folder, path.file_name()?.to_str()?);
        }
        let root = if file.folder == Folder::Indexes {
            &state.package_indexes.as_ref()?.root
        } else {
            &state.roots.get(&file.folder)?.path
        };
        checked_file(root, file.folder, &file.path)
    }

    /// Verify each sealed snapshot against its plan, the parent identity,
    /// its own SHA-256 manifest, and the exact set admitted by the offer.
    pub(super) fn verify_package_on_disk(&self, manifest: &Manifest, base: &Path) -> Result<()> {
        let indexes = self.state.lock().unwrap().package_indexes.clone();
        verify_package(manifest, base, indexes.as_ref())
    }
}

pub(super) fn map_writer(root: &Path) -> Option<String> {
    file_key(&root.join(cache_places::share::SHARE_ID_FILE)).ok()?;
    cache_places::share::read_share_id(root)
}

pub(super) fn rejected_index(indexes: Option<&Indexes>, file: &ManifestFile) -> bool {
    rejected_index_path(indexes, file.folder, &file.path)
}

pub(super) fn rejected_index_path(indexes: Option<&Indexes>, folder: Folder, path: &str) -> bool {
    let Some(part) = snapshot_path(folder, path) else { return false };
    indexes.is_some_and(|indexes| indexes.rejects(part))
}

pub(super) fn manifest_rejected(manifest: &Manifest, rejected: &BTreeSet<String>) -> bool {
    manifest_rejected_at(manifest, rejected, None)
}

pub(super) fn manifest_rejected_at(
    manifest: &Manifest, rejected: &BTreeSet<String>, aliases: Option<&ComponentPaths>,
) -> bool {
    manifest.files.iter().any(|file| file_rejected_at(file, rejected, aliases))
}

pub(super) fn file_rejected_at(file: &ManifestFile, rejected: &BTreeSet<String>, aliases: Option<&ComponentPaths>) -> bool {
    let original = component_source_path(aliases, file.folder, &file.path);
    [&file.path, original].into_iter().filter_map(|path| snapshot_path(file.folder, path))
        .any(|part| rejected.contains(&snapshot_key(part)))
}

fn snapshot_key(part: SnapshotPath<'_>) -> String {
    format!("{}/{}/snap/{}", part.kind, part.source, part.build)
}

pub(super) fn verify_package(manifest: &Manifest, base: &Path, indexes: Option<&Indexes>) -> Result<()> {
    ensure!(wire_shape(&manifest.files), Refused);
    if let Some((Folder::Videos, unit)) = parent_unit(&manifest.files) {
        let video = video_files(unit, |path| managed_path(base, Folder::Videos, path).ok()).ok_or(Refused)?;
        let offered = manifest.files.iter().filter(|file| file.folder == Folder::Videos).map(|file| file.path.as_str());
        ensure!(video.paths.iter().map(String::as_str).eq(offered), Refused);
    }
    let map_layer = parent_unit(&manifest.files).and_then(|(folder, unit)| {
        (folder == Folder::Maps).then(|| unit.strip_prefix("store-share/")).flatten()
    });
    let owned = sources_for(&manifest.files, |folder, path| managed_path(base, folder, path).ok());
    let mut snapshots = BTreeMap::<_, (_, BTreeSet<_>)>::new();
    for file in &manifest.files {
        if let Some(part) = snapshot_path(file.folder, &file.path) {
            snapshots.entry((file.folder, part.prefix)).or_insert_with(|| (part, BTreeSet::new())).1.insert(file.path.as_str());
        }
        if file.folder == Folder::Maps {
            let (layer, name) = map_part(&file.path).or_else(|| Some((map_layer?, map_root_delete(&file.path)?))).ok_or(Refused)?;
            if !name.ends_with(".sqlite") {
                let value = metadata(&managed_path(base, file.folder, &file.path)?).ok_or(Refused)?;
                ensure!(cache_layers::share::group_layer_metadata_fits(name, layer, &value), Refused);
            }
        } else if file.folder == Folder::Regions && generated_projection(file.folder, &file.path) {
            let value: Value = metadata(&managed_path(base, file.folder, &file.path)?).ok_or(Refused)?;
            ensure!(cache_regions::group_region_record(&value).as_ref() == Some(&value), Refused);
        }
    }
    for ((folder, _), (part, offered)) in snapshots {
        let source = snapshot::decode_source_id(part.source).ok_or(Refused)?;
        ensure!(snapshot::encode_source_id(&source) == part.source
            && owned.contains(&(part.kind.to_owned(), source.clone())), Refused);
        let canonical = format!("{}/{}/snap/{}", part.kind, part.source, part.build);
        ensure!(indexes.is_none_or(|indexes| {
            !indexes.rejected.contains(&canonical) && !rejected_on_disk(&indexes.root, part)
        }), Refused);
        let sealed = snapshot_files(&base.join(folder.name()), folder, part, &source).ok_or(Refused)?;
        let expected: BTreeSet<_> = sealed.files.iter().map(|file| file.relative.as_str()).collect();
        ensure!(expected == offered, Refused);
    }
    Ok(())
}
