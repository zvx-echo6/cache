//! Local app views and a bounded journal committed with the catalogue.

use super::*;
use crate::group_serving::{serves_kind, RecordOperation};
use serde_json::{json, Value};
use std::{collections::VecDeque, io::Read};

pub(super) const KINDS: [Kind; 7] = [
    Kind::Library, Kind::Maps, Kind::Models, Kind::Videos, Kind::Notebooks, Kind::Settings, Kind::ApiKeys,
];
const MAX_BATCHES: usize = 128;
const MAX_HISTORY_BYTES: usize = 2 * 1024 * 1024;

/// A folder-wide lookup cannot authorize deleting any of the units beneath it.
#[derive(Debug)]
pub struct ContainsGroupItems {
    pub items: Vec<String>,
}

impl std::fmt::Display for ContainsGroupItems {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("contains_group_items")
    }
}

impl std::error::Error for ContainsGroupItems {}

#[derive(PartialEq)]
pub(super) struct FileStamp {
    size: u64,
    modified: Option<std::time::SystemTime>,
    #[cfg(unix)]
    identity: (u64, u64, i64, i64),
}

impl FileStamp {
    pub(super) fn read(path: &Path) -> std::io::Result<Option<Self>> {
        #[cfg(unix)]
        use std::os::unix::fs::MetadataExt;
        match fs::symlink_metadata(path) {
            Ok(meta) if meta.is_file() => Ok(Some(Self {
                size: meta.len(),
                modified: meta.modified().ok(),
                #[cfg(unix)]
                identity: (meta.dev(), meta.ino(), meta.ctime(), meta.ctime_nsec()),
            })),
            Ok(_) => Err(std::io::Error::other("catalogue is not a regular file")),
            Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error),
        }
    }
}

pub(crate) struct Group {
    pub id: GroupId,
    pub name: String,
    pub on: bool,
    pub update_required: bool,
}

#[derive(Clone, Copy, Debug, Default, Ord, PartialOrd, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
enum Status {
    #[default]
    Unavailable,
    UpToDate,
    UpdateRequired,
    Downloading,
    WaitingForSpace,
}

#[derive(Clone, Copy, Debug, Default, Ord, PartialOrd, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
enum Publication {
    #[default]
    Unpublished,
    Withdrawn,
    Deleted,
    Received,
    Published,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
struct FileLocation {
    folder: Folder,
    relative_path: String,
    path: PathBuf,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    dependency: bool,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
struct UnitLocation {
    folder: Folder,
    name: String,
    path: PathBuf,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum ChangeType {
    Install,
    Update,
    Hold,
    Delete,
    Restore,
    Unavailable,
    Selection,
    Publication,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
struct Change {
    kind: String,
    id: String,
    #[serde(rename = "type")]
    change_type: ChangeType,
    group: Option<String>,
    files: Vec<FileLocation>,
    previous_files: Vec<FileLocation>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
struct Batch {
    cursor: u64,
    changes: Vec<Change>,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub(super) struct History {
    #[serde(default, skip_serializing_if = "no_generation")]
    epoch: [u8; 16],
    cursor: u64,
    batches: VecDeque<Batch>,
}

impl History {
    pub(super) fn is_empty(&self) -> bool {
        self.cursor == 0
    }

    pub(super) fn cursor(&self) -> u64 {
        self.cursor
    }

    pub(super) fn has_epoch(&self) -> bool {
        !no_generation(&self.epoch)
    }

    fn epoch(&self) -> String {
        data_encoding::HEXLOWER.encode(&self.epoch)
    }

    pub(super) fn start_epoch(&mut self) {
        self.epoch = rand::random();
        self.reset_to(1);
    }

    pub(super) fn fence_for(&mut self, next: &Self) -> bool {
        if self.epoch != next.epoch || self.cursor < next.cursor {
            self.epoch = next.epoch;
            self.reset_to(next.cursor);
            return true;
        }
        false
    }

    fn reset_to(&mut self, cursor: u64) {
        self.cursor = cursor;
        self.batches.clear();
    }

    pub(super) fn recover(&mut self) -> Result<bool> {
        if self.is_empty() {
            return Ok(false);
        }
        self.reset_to(self.next_cursor()?);
        Ok(true)
    }

    fn next_cursor(&self) -> Result<u64> {
        self.cursor.checked_add(1).context("group change cursor exhausted")
    }

    fn push(&mut self, changes: Vec<Change>) -> Result<()> {
        if changes.is_empty() {
            return Ok(());
        }
        self.cursor = self.next_cursor()?;
        self.batches.push_back(Batch { cursor: self.cursor, changes });
        let mut bytes = 0;
        let keep = self.batches.iter().rev().take(MAX_BATCHES).take_while(|batch| {
            bytes += batch.changes.iter().map(Change::size).sum::<usize>();
            bytes <= MAX_HISTORY_BYTES
        }).count();
        self.batches.drain(..self.batches.len() - keep);
        Ok(())
    }

    fn since(&self, epoch: &str, cursor: u64) -> Value {
        let current_epoch = self.epoch();
        let oldest = self.batches.front().map_or(self.cursor, |batch| batch.cursor.saturating_sub(1));
        let reset = epoch != current_epoch || cursor < oldest || cursor > self.cursor;
        let changes: Vec<_> = self.batches.iter().filter(|batch| !reset && batch.cursor > cursor)
            .flat_map(|batch| batch.changes.iter().map(|change| {
                let mut row = json!(change);
                row["cursor"] = json!(batch.cursor);
                row["epoch"] = json!(current_epoch);
                row
            })).collect();
        json!({"enabled": true, "state": "ok", "epoch": current_epoch, "cursor": self.cursor, "reset": reset, "changes": changes})
    }
}

impl Change {
    fn scope(circle: Circle, group: GroupId, change_type: ChangeType) -> Self {
        let group = data_encoding::HEXLOWER.encode(&group);
        Self {
            kind: kind_name(circle.kind).into(),
            id: group.clone(),
            change_type,
            group: Some(group),
            files: Vec::new(),
            previous_files: Vec::new(),
        }
    }

    fn size(&self) -> usize {
        // Bound retained path data as well as the number of commits. A single
        // large install can require a snapshot refresh instead of a delta.
        128 + self.id.len() + self.files.iter().chain(&self.previous_files)
            .map(|file| 64 + file.relative_path.len() + file.path.as_os_str().len())
            .sum::<usize>()
    }
}

pub(super) fn kind_name(kind: Kind) -> &'static str {
    match kind {
        Kind::Library => "library",
        Kind::Maps => "maps",
        Kind::Models => "models",
        Kind::Videos => "videos",
        Kind::Notebooks => "notebooks",
        Kind::Settings => "settings",
        Kind::ApiKeys => "api_keys",
    }
}

pub(crate) fn inventory_folder(folder: Folder) -> bool {
    matches!(folder, Folder::Library | Folder::Libraries | Folder::Maps | Folder::Regions | Folder::Models | Folder::Videos)
}

fn circle_ref(circle: Circle) -> Value {
    let Audience::Group(group) = circle.audience else { unreachable!("a group circle is required") };
    json!({"group": data_encoding::HEXLOWER.encode(&group), "kind": kind_name(circle.kind)})
}

fn active_routes(state: &State, id: &ItemId) -> BTreeSet<Circle> {
    if state.root_issues.contains_key(id) || state.items.get(id).is_some_and(|item| item.deleted || item.package_issue().is_some()) {
        return BTreeSet::new();
    }
    state.active_group_routes(id)
}

fn circle_refs(circles: BTreeSet<Circle>) -> Vec<Value> {
    circles.into_iter().map(circle_ref).collect()
}

impl CircleState {
    fn download_status(&self, id: &ItemId) -> Status {
        if self.waiting_space.contains(id) { Status::WaitingForSpace } else { Status::Downloading }
    }

    fn transfer_statuses<'a>(&'a self, state: &'a State) -> BTreeMap<&'a ItemId, Status> {
        let mut statuses = BTreeMap::<_, Status>::new();
        for offer in self.bridge_offers(state).filter(|offer| offer.active) {
            let status = if offer.needs_download {
                self.download_status(offer.id)
            } else if state.items.get(offer.id).is_some_and(|item| item.available && !item.deleted) {
                Status::UpToDate
            } else {
                Status::Unavailable
            };
            let current = statuses.entry(offer.id).or_default();
            *current = (*current).max(status);
        }
        statuses
    }
}

pub(crate) fn snapshot_off() -> Value {
    json!({"enabled": false, "state": "ok", "epoch": null, "cursor": null, "groups": [], "inventory": []})
}

pub(crate) fn changes_off() -> Value {
    json!({"enabled": false, "state": "ok", "epoch": null, "cursor": null, "reset": false, "changes": []})
}

pub(crate) fn unavailable() -> Value {
    json!({"enabled": true, "state": "unavailable", "epoch": null, "cursor": null})
}

fn unit_name(folder: Folder, unit: &str) -> &str {
    match folder {
        Folder::Maps => unit.strip_prefix("store-share/").unwrap_or(unit),
        Folder::Regions => "regions",
        Folder::Videos => unit.strip_prefix("downloads/").unwrap_or(unit),
        _ => unit,
    }
}

fn manifest_unit(files: &[ManifestFile]) -> Option<(Folder, &str)> {
    files.iter().find_map(|file| Some((file.folder, file.folder.unit(&file.path)?)))
}

fn read_title_metadata(path: &Path) -> Option<Value> {
    // Only catalogue files, with bounded reads and no symlink traversal.
    if fs::canonicalize(path).ok().as_deref() != Some(path) || file_key(path).is_err() {
        return None;
    }
    let mut bytes = Vec::new();
    fs::File::open(path).ok()?.take(64 * 1024).read_to_end(&mut bytes).ok()?;
    serde_json::from_slice(&bytes).ok()
}

fn display_title(value: &Value) -> Option<String> {
    value.as_str().filter(|title| !title.trim().is_empty()).map(str::to_owned)
}

fn title_from_metadata(folder: Folder, unit: &str, files: &[FileLocation]) -> Option<String> {
    if folder == Folder::Library {
        let zim = files.iter().find(|file| file.folder == folder && file.relative_path == unit)?;
        let sidecar = zim.path.with_file_name(format!("{unit}.origin.json"));
        return display_title(&read_title_metadata(&sidecar)?["title"]);
    }
    let relative = match folder {
        Folder::Libraries => format!("{unit}/cache-library.json"),
        Folder::Videos => format!("{unit}/manifest.json"),
        _ => return None,
    };
    let file = files.iter().find(|file| file.folder == folder && file.relative_path == relative)?;
    display_title(&read_title_metadata(&file.path)?["title"])
}

fn item_title(kind: Kind, manifest: &[ManifestFile], files: &[FileLocation]) -> Option<String> {
    if kind == Kind::Notebooks && notebooks::private(manifest) {
        return None;
    }
    Some(manifest_unit(manifest).map_or_else(|| kind_name(kind).to_owned(), |(folder, unit)| {
        title_from_metadata(folder, unit, files).unwrap_or_else(|| match folder {
            Folder::Regions => "Regions".to_owned(),
            Folder::Videos => unit.rsplit('/').next().unwrap_or(unit).to_owned(),
            _ => unit_name(folder, unit).to_owned(),
        })
    }))
}

impl Catalogue {
    pub(crate) fn bridge_available(&self) -> bool {
        if !self.available {
            return false;
        }
        let good = self.bridge_primary.lock().unwrap();
        let stamp = FileStamp::read(&self.state_path);
        if stamp.as_ref().is_ok_and(|stamp| stamp.is_some() && stamp == &*good) {
            return true;
        }
        // Native commits use atomic replacement. If the primary changed from
        // outside this engine, verify that at least one readable copy remains.
        let primary = read_catalogue(&self.state_path);
        let backup = || read_catalogue(&self.state_path.with_extension("json.bak"));
        match primary {
            Ok(Some(_)) => true,
            Ok(None) if good.is_none() => backup().is_ok(),
            _ => matches!(backup(), Ok(Some(_))),
        }
    }

    fn file_locations(&self, state: &State, id: &ItemId, item: &Item, rejected: &BTreeSet<String>) -> Vec<FileLocation> {
        if !item.available || item.deleted || item.kind == Kind::Notebooks {
            // Notebook transport files enter the app through the signed notebook inbox.
            return Vec::new();
        }
        item.group_files().iter().filter_map(|file| {
            if packages::file_rejected_at(file, rejected, state.root_component_paths.get(id)) { return None; }
            let path = if item.projection.is_some() && item.location != Location::Private {
                self.projection_location(state, item, file)?
            } else {
                self.catalogued_file_path(state, id, item, file.folder, &file.path)?
            };
            Some(FileLocation { folder: file.folder, relative_path: file.path.clone(), path,
                dependency: packages::dependency(file.folder, &file.path) })
        }).collect()
    }

    pub(super) fn choice_title(&self, state: &State, id: &ItemId, item: &Item, rejected: &BTreeSet<String>) -> String {
        let files = self.file_locations(state, id, item, rejected);
        item_title(item.kind, item.group_files(), &files).unwrap_or_else(|| kind_name(item.kind).to_owned())
    }

    fn item_unit(&self, state: &State, id: &ItemId, item: &Item) -> Option<UnitLocation> {
        let (folder, unit) = match &item.location {
            Location::Root { folder, unit } => (*folder, unit.as_str()),
            Location::Private => manifest_unit(&item.manifest.files)?,
        };
        let root = match item.location {
            Location::Root { .. } => state.roots.get(&folder)?.path.clone(),
            Location::Private => self.item_directory(id, item).join(folder.name()),
        };
        let path = if folder == Folder::Regions { root } else { safe_join_with(&root, unit, &[])? };
        Some(UnitLocation { folder, name: unit_name(folder, unit).to_owned(), path })
    }

    fn notebook_title(&self, state: &State, id: &ItemId, item: &Item) -> Option<String> {
        if item.kind != Kind::Notebooks || notebooks::private(&item.manifest.files) {
            return None;
        }
        let uuid = notebooks::unit(&item.manifest.files)?;
        let path = self.catalogued_file_path(state, id, item, Folder::Notebooks, &format!("{uuid}/book.json"))?;
        let package = read_title_metadata(&path)?;
        let body: Value = serde_json::from_str(package["body"].as_str()?).ok()?;
        display_title(&body["definition"]["data"]["def"]["name"])
    }

    pub(super) fn record_bridge_changes(&self, old: &State, new: &mut State) -> Result<()> {
        let mut changes = Vec::new();
        let index_root_changed = packages::index_root(old) != packages::index_root(new);
        let prior_rejections = packages::committed_package_rejections(old);
        let rejections = packages::committed_package_rejections(new);
        let holds: BTreeSet<_> = new.held.iter().filter(|(key, row)| {
            row.group_hold_committed() && !old.held.get(*key).is_some_and(recovery::HeldItem::group_hold_committed)
        }).map(|(_, row)| &row.item_id).collect();
        let restores: BTreeSet<_> = old.held.iter().filter(|(key, _)| !new.held.contains_key(*key))
            .filter_map(|(_, row)| row.group_restore_id()).collect();

        for id in old.items.keys().chain(new.items.keys().filter(|id| !old.items.contains_key(*id))) {
            let before = old.items.get(id);
            let after = new.items.get(id);
            let was_installed = before.is_some_and(|item| item.available && !item.deleted);
            let installed = after.is_some_and(|item| item.available && !item.deleted);
            let changed = |before: &Item, after: &Item| {
                before.group_manifest() != after.group_manifest() || before.directory != after.directory
                    || before.location != after.location || self.item_unit(old, id, before) != self.item_unit(new, id, after)
                    || (index_root_changed && before.projection.is_some()
                        && before.group_files().iter().any(|file| file.folder == Folder::Indexes))
                    || (prior_rejections != rejections && before.group_files().iter().any(|file| {
                        packages::file_rejected_at(file, &prior_rejections, old.root_component_paths.get(id))
                            != packages::file_rejected_at(file, &rejections, new.root_component_paths.get(id))
                    }))
            };
            let change_type = match (before, after, was_installed, installed) {
                (_, _, _, _) if holds.contains(id) => ChangeType::Hold,
                (_, _, _, true) if restores.contains(id) => ChangeType::Restore,
                (Some(a), Some(b), _, false) if !a.deleted && b.deleted => ChangeType::Delete,
                (_, _, false, true) => ChangeType::Install,
                (Some(a), Some(b), true, true) if changed(a, b) => ChangeType::Update,
                (_, _, true, false) => ChangeType::Unavailable,
                _ => continue,
            };
            let item = after.or(before).expect("an item changed");
            let files = after.map_or_else(Vec::new, |item| self.file_locations(new, id, item, &rejections));
            let mut previous_files = before.map_or_else(Vec::new, |item| self.file_locations(old, id, item, &prior_rejections));
            if previous_files == files {
                previous_files.clear();
            }
            changes.push(Change {
                kind: kind_name(item.kind).into(), id: id.0.clone(), change_type, group: None, files, previous_files,
            });
        }

        let transfer_inputs_changed = old.items != new.items || old.item_deletes != new.item_deletes
            || old.bridge_linked != new.bridge_linked;
        for scope in &new.circles {
            let Audience::Group(group) = scope.circle.audience else { continue };
            let previous = old.get(scope.circle);
            let policy_changed = previous.map_or_else(
                || scope.selection != Selection::default() || !scope.notebook_choices.is_empty() || !scope.notebook_public_choices.is_empty(),
                |previous| previous.selection != scope.selection || previous.retired != scope.retired
                    || scope.selection.enabled && previous.selection_generation != scope.selection_generation
                    || previous.notebook_choices != scope.notebook_choices || previous.notebook_aliases != scope.notebook_aliases
                    || previous.notebook_public_choices != scope.notebook_public_choices,
            );
            if policy_changed {
                changes.push(Change::scope(scope.circle, group, ChangeType::Selection));
            }
            let publication_changed = serves_kind(scope.circle.kind) && previous.map_or_else(
                || !scope.incoming.is_empty() || !scope.serving.is_empty() || !scope.deletes.is_empty(),
                |previous| previous.incoming != scope.incoming || previous.serving != scope.serving
                    || previous.deletes != scope.deletes || previous.waiting_space != scope.waiting_space
                    || (transfer_inputs_changed && previous.transfer_statuses(old) != scope.transfer_statuses(new)),
            );
            if publication_changed {
                changes.push(Change::scope(scope.circle, group, ChangeType::Publication));
            }
        }
        new.bridge.push(changes)
    }

    pub(crate) fn group_changes_since(&self, epoch: &str, cursor: u64) -> Value {
        if !self.bridge_available() {
            return unavailable();
        }
        self.state.lock().unwrap().bridge.since(epoch, cursor)
    }

    pub(crate) fn group_snapshot(&self, groups: &[Group]) -> Value {
        if !self.bridge_available() {
            return unavailable();
        }
        let state = self.state.lock().unwrap();
        let rejected = packages::package_rejections(&state);
        let inventory: BTreeMap<_, _> = state.items.iter().filter(|(_, item)| item.available && !item.deleted)
            .map(|(id, item)| {
                let files = self.file_locations(&state, id, item, &rejected);
                let title = self.notebook_title(&state, id, item)
                    .or_else(|| item_title(item.kind, &item.manifest.files, &files));
                let private = title.is_none();
                let unit = (item.kind != Kind::Notebooks).then(|| self.item_unit(&state, id, item)).flatten();
                (id, json!({
                    "id": id, "kind": kind_name(item.kind), "title": title, "private": private,
                    "managed": item.location == Location::Private, "unit": unit,
                    "restored_locally": item.restored_locally,
                    "files": files, "active_circles": circle_refs(active_routes(&state, id)),
                }))
            }).collect();
        let groups: Vec<_> = groups.iter().map(|group| {
            let kinds: Vec<_> = KINDS.into_iter().map(|kind| {
                let circle = Circle::group(group.id, kind);
                let scope = state.get(circle);
                let on = group.on && scope.is_some_and(|scope| scope.selection.enabled && !scope.retired);
                let mut status = if on && serves_kind(kind) && group.update_required { Status::UpdateRequired } else { Status::Unavailable };
                let mut publication = Publication::Unpublished;
                let mut items = Vec::new();
                if let Some(scope) = scope.filter(|_| serves_kind(kind)) {
                    let mut offered: BTreeMap<&ItemId, Vec<_>> = BTreeMap::new();
                    for offer in scope.bridge_offers(&state) {
                        offered.entry(offer.id).or_default().push(offer);
                    }
                    let ids: BTreeSet<_> = state.items.iter().filter(|(_, item)| item.kind == kind)
                        .map(|(id, _)| id).chain(offered.keys().copied()).collect();
                    for id in ids {
                        let item = state.items.get(id);
                        let offers = offered.get(id).map_or(&[][..], Vec::as_slice);
                        let received = on && offers.iter().any(|offer| offer.active);
                        let reason = state.root_issues.get(id).map(|issue| issue.reason())
                            .or_else(|| item.filter(|item| !item.deleted).and_then(Item::package_issue));
                        let chosen = item.is_some_and(|item| {
                            !item.deleted
                                && (reason != Some("empty_projection") || scope.selection.items.get(id) == Some(&true))
                                && if kind == Kind::Notebooks { scope.notebook_visible(item) } else { scope.selected(id, item) }
                        });
                        let selected = on && (received || chosen);
                        let mut published = match scope.serving.publication_operation(id) {
                            Some(RecordOperation::Upsert) if on && chosen && reason.is_none() && inventory.contains_key(id) => Publication::Published,
                            Some(RecordOperation::Delete) => Publication::Deleted,
                            Some(_) => Publication::Withdrawn,
                            None => Publication::Unpublished,
                        };
                        if received {
                            published = published.max(Publication::Received);
                        } else if offers.iter().any(|offer| offer.operation == RecordOperation::Delete) || scope.serving.has_delete(id) {
                            published = published.max(Publication::Deleted);
                        } else if !offers.is_empty() {
                            published = published.max(Publication::Withdrawn);
                        }
                        if !selected && (reason.is_some() && published < Publication::Received
                            || published == Publication::Unpublished && !inventory.contains_key(id))
                        {
                            continue;
                        }
                        let active = active_routes(&state, id);
                        let item_status = if reason.is_some() {
                            Status::Unavailable
                        } else if on && offers.iter().any(|offer| offer.needs_download) {
                            scope.download_status(id)
                        } else if active.contains(&circle) && inventory.contains_key(id) {
                            Status::UpToDate
                        } else if selected && group.update_required {
                            Status::UpdateRequired
                        } else {
                            Status::Unavailable
                        };
                        let manifest = item.map(|item| &item.manifest).or_else(|| offers.iter().find_map(|offer| offer.manifest.as_ref()));
                        let title = inventory.get(id).map_or_else(
                            || json!(item_title(kind, manifest.map_or(&[][..], |m| &m.files), &[])),
                            |installed| installed["title"].clone(),
                        );
                        let private = title.is_null();
                        let mut row = json!({
                            "id": id, "kind": kind_name(kind), "title": title, "private": private,
                            "selected": selected, "publication": published, "status": item_status,
                            "active_circles": circle_refs(active),
                        });
                        if let Some(reason) = reason { row["reason"] = json!(reason); }
                        if item.is_some_and(|item| item.restored_locally) { row["restored_locally"] = json!(true); }
                        items.push(row);
                        status = status.max(item_status);
                        publication = publication.max(published);
                    }
                }
                json!({"kind": kind_name(kind), "on": on, "selection": items, "publication": publication, "status": status})
            }).collect();
            json!({"group": data_encoding::HEXLOWER.encode(&group.id), "name": group.name, "on": group.on, "kinds": kinds})
        }).collect();
        json!({"enabled": true, "state": "ok", "epoch": state.bridge.epoch(), "cursor": state.bridge.cursor(),
            "groups": groups, "inventory": inventory.values().collect::<Vec<_>>()})
    }

    pub(crate) fn group_item_for_path(&self, path: &Path) -> Result<Value> {
        ensure!(self.bridge_available(), "circle catalogue unavailable");
        ensure!(path.is_absolute(), "an absolute item path is required");
        let resolved = path.canonicalize().with_context(|| format!("could not resolve item path {}", path.display()))?;
        let state = self.state.lock().unwrap();
        let exact = self.lookup_item(&state, |id, item, _| {
            if !state.rooted_group_items.contains(id) {
                return Ok(false);
            }
            Ok(item.manifest.files.iter().any(|file| {
                !state.group_borrowed_files.get(id).is_some_and(|paths| paths.contains(&(file.folder, file.path.clone())))
                    && self.catalogued_file_path(&state, id, item, file.folder, &file.path).as_ref() == Some(&resolved)
            }))
        })?;
        if exact.is_some() {
            return Ok(json!({"enabled":true, "item":exact}));
        }
        let items: Vec<_> = state.items.iter().filter(|(_, item)| item.available)
            .filter_map(|(id, item)| {
                let unit = self.item_unit(&state, id, item).filter(|unit| inventory_folder(unit.folder))?;
                (unit.path != resolved && (unit.path.starts_with(&resolved) || unit.path.starts_with(path))
                    && !active_routes(&state, id).is_empty()).then(|| id.as_str().to_owned())
            }).collect();
        if !items.is_empty() {
            return Err(ContainsGroupItems { items }.into());
        }
        self.check_shared_unit(&state, |unit| unit.path == resolved && resolved.is_dir())?;
        let item = self.lookup_item(&state, |id, _, unit| {
            if state.rooted_group_items.contains(id) && matches!(unit.folder, Folder::Maps | Folder::Regions)
                && !resolved.is_dir()
            {
                return Ok(false);
            }
            let matches = |path: &Path| {
                if unit.folder == Folder::Library {
                    path == unit.path || [".icon.png", ".origin.json", ".illustration.png"].iter().any(|suffix| {
                        path.file_name().and_then(|name| name.to_str()).and_then(|name| name.strip_suffix(suffix))
                            .is_some_and(|name| path.with_file_name(name) == unit.path)
                    })
                } else if unit.folder == Folder::Maps {
                    path.starts_with(&unit.path) || unit.path.parent().and_then(Path::parent).is_some_and(|root| {
                        path == root.join("store").join(format!("{}.sqlite", unit.name))
                    })
                } else {
                    path.starts_with(&unit.path)
                }
            };
            ensure!(!matches(path) || matches(&resolved), "item path leaves its catalogue unit");
            Ok(matches(&resolved))
        })?;
        ensure!(item.is_some() || !resolved.starts_with(&self.private), "managed item path has no catalogue entry");
        Ok(json!({"enabled": true, "item": item}))
    }

    pub(crate) fn group_item_for_unit(&self, folder: Folder, name: &str) -> Result<Value> {
        ensure!(self.bridge_available(), "circle catalogue unavailable");
        let valid = match folder {
            Folder::Library => folder.unit(name) == Some(name),
            Folder::Regions => name == "regions",
            Folder::Videos => name.split('/').count() == 2,
            Folder::Libraries | Folder::Maps | Folder::Models => !name.contains('/'),
            _ => false,
        };
        ensure!(valid && safe_join_with(Path::new(""), name, &[]).is_some(), "invalid inventory unit name");
        let state = self.state.lock().unwrap();
        self.check_shared_unit(&state, |unit| unit.folder == folder && unit.name == name)?;
        let item = self.lookup_item(&state, |_, _, unit| Ok(unit.folder == folder && unit.name == name))?;
        Ok(json!({"enabled": true, "item": item}))
    }

    fn check_shared_unit(&self, state: &State, matches: impl Fn(&UnitLocation) -> bool) -> Result<()> {
        let mut items = state.items.iter().filter(|(id, item)| {
            !item.deleted && self.item_unit(state, id, item).is_some_and(|unit| {
                matches!(unit.folder, Folder::Maps | Folder::Regions) && matches(&unit)
            })
        });
        if items.nth(1).is_some() {
            return Err(ContainsGroupItems { items: Vec::new() }.into());
        }
        Ok(())
    }

    fn lookup_item(&self, state: &State, matches: impl Fn(&ItemId, &Item, &UnitLocation) -> Result<bool>) -> Result<Option<Value>> {
        let mut found = None;
        for (id, item) in &state.items {
            let Some(unit) = self.item_unit(state, id, item).filter(|unit| inventory_folder(unit.folder)) else { continue };
            if !matches(id, item, &unit)? {
                continue;
            }
            ensure!(!state.held.values().any(|row| row.locks_item(id)), "item recovery is in progress");
            ensure!(!state.installing.contains_key(id), "item installation is in progress");
            if item.deleted {
                continue;
            }
            ensure!(item.available, "catalogue item is unavailable");
            ensure!(unit.path.canonicalize()? == unit.path, "catalogue unit path changed");
            ensure!(found.is_none(), "item lookup is ambiguous");
            found = Some(json!({"id": id, "kind": kind_name(item.kind), "active_circles": circle_refs(active_routes(state, id)),
                "restored_locally": item.restored_locally}));
        }
        Ok(found)
    }
}
