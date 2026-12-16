//! Local pronunciation releases for the installed road build. Only one release
//! is active at a time. Staging can share verified objects with the active one.
use super::{matches, Contract, Dictionary, Kind, Release, ReleaseId, ShardRef};
use crate::{
    free_bytes, geo, http, human, index::Current, write_whole, Error, Inner, Next, Region, Result, State, HELD, IDLE, NO_NETWORK,
    RETRY_LATER, ROUTING,
};
use rusqlite::{params, Connection, OptionalExtension};
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet, VecDeque};
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::time::{Duration, Instant};

const NAMES_TIMEOUT: Duration = Duration::from_secs(8);
const PARSED_CELLS: usize = 16;
const MAX_ITEMS: usize = 256;
const MAX_TEXT_BYTES: usize = 512;

fn has_roads(r: &Region, build: &str) -> bool {
    r.has(ROUTING) && r.lists.get(build).is_some_and(|l| !l.is_empty())
}

struct Owner {
    geometry: String,
    shape: geo::Shape,
    cells: BTreeSet<u64>,
}

struct Selection {
    release: Arc<Release>,
    owners: BTreeMap<String, Owner>,
    cells: BTreeSet<u64>,
}

impl Selection {
    fn new(release: Arc<Release>, regions: &[Region]) -> Self {
        let eligible = regions.iter().filter(|r| has_roads(r, &release.id.build));
        let owners = eligible
            .filter_map(|r| {
                let shape = geo::Shape::parse(&Value::String(r.geometry.clone())).ok()?;
                Some(Self::owner(&release, r, shape))
            })
            .collect();
        Self::with_owners(release, owners)
    }

    fn with_owners(release: Arc<Release>, owners: BTreeMap<String, Owner>) -> Self {
        let cells = owners.values().flat_map(|o| o.cells.iter().copied()).collect();
        Self { release, owners, cells }
    }

    fn owner(release: &Release, r: &Region, shape: geo::Shape) -> (String, Owner) {
        let cells = Self::cells(release, &shape).collect();
        (
            r.id.clone(),
            Owner {
                geometry: r.geometry.clone(),
                shape,
                cells,
            },
        )
    }

    fn cells<'a>(release: &'a Release, shape: &geo::Shape) -> impl Iterator<Item = u64> + 'a {
        shape.tiles(1).into_iter().filter(|cell| release.shards.contains_key(cell))
    }

    fn refs<'a>(&'a self, owner: &'a Owner) -> impl Iterator<Item = &'a ShardRef> {
        owner.cells.iter().map(|cell| &self.release.shards[cell])
    }

    fn objects(&self) -> impl Iterator<Item = &ShardRef> {
        self.cells.iter().map(|cell| &self.release.shards[cell])
    }

    fn same_coverage(&self, other: &Self) -> bool {
        self.owners.len() == other.owners.len()
            && self
                .owners
                .iter()
                .all(|(id, owner)| other.owners.get(id).is_some_and(|o| o.geometry == owner.geometry))
    }
}

#[derive(Default)]
pub(crate) struct NamesState {
    active: Option<Selection>,
    staged: Option<Selection>,
    fetched: Option<Arc<Release>>,
    offer: Option<Selection>,
    road_offer: Option<Selection>,
    checked: Option<ReleaseId>,
    present: HashSet<String>,
    parsed: VecDeque<(String, Dictionary)>,
    generation: u64,
    refresh: bool,
    retry: Option<Instant>,
    pause: Option<Error>,
    error: Option<String>,
}

fn root(dir: &Path) -> PathBuf {
    dir.join("voice-names")
}

fn object(dir: &Path, digest: &str) -> PathBuf {
    root(dir).join(format!("{digest}.json"))
}

fn migrate(db: &Connection) -> Result<()> {
    db.execute_batch(
        "CREATE TABLE IF NOT EXISTS voice_names_releases(
            slot TEXT PRIMARY KEY, current TEXT NOT NULL, index_gz BLOB NOT NULL);
         CREATE TABLE IF NOT EXISTS voice_names_cells(
            slot TEXT NOT NULL, region TEXT NOT NULL, build TEXT NOT NULL, revision TEXT NOT NULL,
            cell INTEGER NOT NULL, object TEXT NOT NULL, PRIMARY KEY(slot, region, build, revision, cell));",
    )?;
    Ok(())
}

fn persist(db: &mut Connection, active: Option<&Selection>, staged: Option<&Selection>, generation: u64) -> Result<()> {
    // Make the reference switch durable before gc can unlink the previous
    // release's only copy. Keep the connection's usual mode for road writes.
    let synchronous: i64 = db.pragma_query_value(None, "synchronous", |row| row.get(0))?;
    db.pragma_update(None, "synchronous", "FULL")?;
    let result = persist_transaction(db, active, staged, generation);
    db.pragma_update(None, "synchronous", synchronous)?;
    result
}

fn persist_transaction(
    db: &mut Connection,
    active: Option<&Selection>,
    staged: Option<&Selection>,
    generation: u64,
) -> Result<()> {
    let tx = db.transaction()?;
    tx.execute_batch("DELETE FROM voice_names_releases; DELETE FROM voice_names_cells;")?;
    for (slot, selection) in [("active", active), ("staged", staged)] {
        let Some(s) = selection else { continue };
        let release = &s.release;
        tx.execute(
            "INSERT INTO voice_names_releases (slot, current, index_gz) VALUES (?1, ?2, ?3)",
            params![
                slot,
                serde_json::to_string(&release.current).expect("routing manifest is JSON"),
                release.index_gz
            ],
        )?;
        let mut cell = tx.prepare("INSERT INTO voice_names_cells VALUES (?1, ?2, ?3, ?4, ?5, ?6)")?;
        for (id, owner) in &s.owners {
            for shard in s.refs(owner) {
                cell.execute(params![
                    slot,
                    id,
                    release.id.build,
                    release.id.manifest.revision,
                    shard.cell,
                    shard.gz_sha
                ])?;
            }
        }
    }
    tx.execute(
        "INSERT OR REPLACE INTO meta VALUES ('names_generation', ?1)",
        [generation.to_string()],
    )?;
    tx.commit()?;
    Ok(())
}

impl NamesState {
    pub(crate) fn generation(&self) -> u64 {
        self.generation
    }

    pub(crate) fn open(dir: &Path, db: &mut Connection, st: &State, contract: &Contract) -> Result<Self> {
        migrate(db)?;
        let read = |slot| -> Result<Option<Selection>> {
            let row = db
                .query_row(
                    "SELECT current, index_gz FROM voice_names_releases WHERE slot = ?1",
                    [slot],
                    |row| Ok((row.get::<_, String>(0)?, row.get::<_, Vec<u8>>(1)?)),
                )
                .optional()?;
            Ok(row.and_then(|(text, blob)| {
                let current: Current = serde_json::from_str(&text).ok()?;
                current.check_routing().ok()?;
                let id = ReleaseId::from_current(&current, contract)?;
                let active_road = st.build.as_deref() == Some(&id.build);
                let incoming_road = slot == "staged" && st.updating.as_deref() == Some(&id.build);
                if !active_road && !incoming_road {
                    return None;
                }
                let release = Release::parse(id, current, blob)?;
                let selection = Selection::new(Arc::new(release), &st.regions);
                (!selection.owners.is_empty()).then_some(selection)
            }))
        };
        let active = read("active")?;
        let staged = read("staged")?;
        let generation = db
            .query_row("SELECT value FROM meta WHERE key = 'names_generation'", [], |r| {
                r.get::<_, String>(0)
            })
            .optional()?
            .and_then(|s| s.parse::<u64>().ok())
            .unwrap_or(0);
        let mut names = Self {
            active,
            staged,
            generation,
            refresh: true,
            ..Self::default()
        };
        names.scan(dir);
        persist(db, names.active.as_ref(), names.staged.as_ref(), generation)?;
        names.gc(dir);
        Ok(names)
    }

    fn release(&self, id: &ReleaseId) -> Option<Arc<Release>> {
        self.staged
            .iter()
            .chain(self.active.iter())
            .map(|s| &s.release)
            .chain(self.fetched.iter())
            .find(|r| r.id.same_index(id))
            .cloned()
    }

    fn scan(&mut self, dir: &Path) {
        let known = self
            .active
            .iter()
            .chain(&self.staged)
            .flat_map(Selection::objects)
            .filter(|s| {
                let path = object(dir, &s.gz_sha);
                fs::metadata(&path).is_ok_and(|m| m.is_file() && m.len() == s.bytes)
                    && (self.present.contains(&s.gz_sha) || read_shard(&path, s).is_some())
            })
            .map(|s| s.gz_sha.clone())
            .collect::<HashSet<_>>();
        self.parsed.retain(|(digest, _)| known.contains(digest));
        self.present = known;
    }

    fn gc(&mut self, dir: &Path) {
        let keep: HashSet<_> = self
            .active
            .iter()
            .chain(&self.staged)
            .flat_map(Selection::objects)
            .map(|s| s.gz_sha.as_str())
            .collect();
        if let Ok(entries) = fs::read_dir(root(dir)) {
            for file in entries.flatten() {
                let name = file.file_name();
                let name = name.to_string_lossy();
                let orphan = name
                    .strip_suffix(".json")
                    .is_some_and(|d| super::digest(d).is_some() && !keep.contains(d));
                if orphan || (name.starts_with('.') && name.contains(".json.") && name.ends_with(".tmp")) {
                    let _ = fs::remove_file(file.path());
                }
            }
        }
        self.present.retain(|d| keep.contains(d.as_str()));
        self.parsed.retain(|(d, _)| keep.contains(d.as_str()));
    }

    fn missing_bytes(&self, s: &Selection, compressed: bool) -> u64 {
        s.objects()
            .filter(|r| !self.present.contains(&r.gz_sha))
            .map(|r| if compressed { r.gz } else { r.bytes })
            .sum()
    }

    fn needs(&self, s: &Selection) -> bool {
        let any_cells = !s.cells.is_empty();
        let active = self
            .active
            .as_ref()
            .is_some_and(|a| a.release.id.same_index(&s.release.id) && a.same_coverage(s));
        (any_cells || (!s.owners.is_empty() && self.active.is_some())) && (!active || self.missing_bytes(s, false) > 0)
    }

    fn index_installed(&self, release: &Release) -> bool {
        self.active
            .iter()
            .chain(&self.staged)
            .any(|s| s.release.id.same_index(&release.id))
    }

    fn file_plan<'a>(&self, release: &Release, refs: impl Iterator<Item = &'a ShardRef>) -> Vec<Value> {
        let mut files: Vec<Value> = refs
            .map(|r| {
                json!({
                    "sha256": r.gz_sha, "bytes": r.bytes,
                    "download_bytes": if self.present.contains(&r.gz_sha) { 0 } else { r.gz },
                })
            })
            .collect();
        if !files.is_empty() {
            let m = &release.id.manifest;
            files.push(json!({
                "sha256": m.index_sha256, "bytes": m.gz_bytes,
                "download_bytes": if self.index_installed(release) { 0 } else { m.gz_bytes },
            }));
        }
        files
    }

    fn dictionary(&mut self, dir: &Path, s: &ShardRef) -> Option<&Dictionary> {
        if !self.present.contains(&s.gz_sha) {
            return None;
        }
        if let Some(i) = self.parsed.iter().position(|(d, _)| d == &s.gz_sha) {
            let entry = self.parsed.remove(i)?;
            self.parsed.push_back(entry);
        } else {
            let path = object(dir, &s.gz_sha);
            let Some(dict) = read_shard(&path, s) else {
                self.present.remove(&s.gz_sha);
                let _ = fs::remove_file(path);
                return None;
            };
            if self.parsed.len() >= PARSED_CELLS {
                self.parsed.pop_front();
            }
            self.parsed.push_back((s.gz_sha.clone(), dict));
        }
        self.parsed.back().map(|(_, d)| d)
    }
}

fn read_shard(path: &Path, shard: &ShardRef) -> Option<Dictionary> {
    let mut raw = Vec::new();
    fs::File::open(path).ok()?.take(shard.bytes + 1).read_to_end(&mut raw).ok()?;
    shard.parse(&raw)
}

impl Inner {
    fn names_advertised(&self, st: &State) -> Option<(Current, ReleaseId)> {
        let c = st.current.as_ref()?;
        let id = ReleaseId::from_current(c, self.names_contract.as_ref()?)?;
        Some((c.clone(), id))
    }

    fn names_current(&self, st: &State) -> Option<(Current, ReleaseId)> {
        self.names_advertised(st)
            .filter(|(_, id)| st.build.as_deref() == Some(&id.build))
    }

    fn names_target(&self, st: &State, id: &ReleaseId) -> bool {
        st.build.as_deref() == Some(&id.build) && self.names_current(st).is_none_or(|(_, advertised)| advertised.same_index(id))
    }

    fn names_index(&self, c: Current, id: ReleaseId) -> Result<Arc<Release>> {
        let _fetch = self.names_fetch.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(r) = self.st().names.release(&id) {
            return Ok(r);
        }
        if !self.downloads_go() {
            return Err(Error::offline("Pronunciation data downloads are paused"));
        }
        let m = &id.manifest;
        let url = format!("{}{}", self.base, m.index);
        let gz = http::get_bounded(&self.names_agent, &url, NAMES_TIMEOUT, m.gz_bytes + 1)
            .map_err(|e| Error::new("fetch_failed", e.to_string()))?;
        let release = Arc::new(
            Release::parse(id, c, gz).ok_or_else(|| Error::new("bad_response", "Pronunciation index failed verification"))?,
        );
        let mut st = self.st();
        // A plan can run before the first region sets the road build.
        if st
            .current
            .as_ref()
            .and_then(|c| ReleaseId::from_current(c, self.names_contract.as_ref()?))
            .as_ref()
            == Some(&release.id)
        {
            st.names.fetched = Some(release.clone());
        }
        Ok(release)
    }

    pub(crate) fn names_plan(&self, build: &str, shape: &geo::Shape) -> Option<Vec<Value>> {
        let contract = self.names_contract.as_ref()?;
        let (active, current) = {
            let st = self.st();
            (
                st.names
                    .active
                    .as_ref()
                    .filter(|a| a.release.id.build == build)
                    .map(|a| a.release.clone()),
                st.current.clone().filter(|c| c.build == build),
            )
        };
        let release = current
            .and_then(|c| {
                let id = ReleaseId::from_current(&c, contract)?;
                self.names_index(c, id).ok()
            })
            .or(active)?;
        let st = self.st();
        let refs = Selection::cells(&release, shape).map(|cell| &release.shards[&cell]);
        Some(st.names.file_plan(&release, refs))
    }

    pub(crate) fn names_rebuild(&self, st: &mut State) {
        if self.names_contract.is_none() {
            return;
        }
        let rebuild = |s: &Selection, incoming: bool| {
            let b = Some(s.release.id.build.as_str());
            if st.build.as_deref() != b && (!incoming || st.updating.as_deref() != b) {
                return None;
            }
            let selection = Selection::new(s.release.clone(), &st.regions);
            (!selection.owners.is_empty()).then_some(selection)
        };
        let active = st.names.active.as_ref().and_then(|s| rebuild(s, false));
        let staged = st.names.staged.as_ref().and_then(|s| rebuild(s, true));
        let offered = self
            .names_current(st)
            .and_then(|(_, id)| st.names.release(&id))
            .or_else(|| active.as_ref().map(|s| s.release.clone()));
        st.names.offer = offered.map(|release| Selection::new(release, &st.regions));
        let changed = |before: &Option<Selection>, after: &Option<Selection>| match (before, after) {
            (Some(old), Some(new)) => !old.same_coverage(new),
            (Some(_), None) | (None, Some(_)) => true,
            (None, None) => false,
        };
        let active_changed = changed(&st.names.active, &active);
        let wants_changed = active_changed || changed(&st.names.staged, &staged);
        if active_changed {
            st.names.generation += 1;
        }
        st.names.active = active;
        st.names.staged = staged;
        if wants_changed {
            if let Err(e) = persist(
                &mut self.db(),
                st.names.active.as_ref(),
                st.names.staged.as_ref(),
                st.names.generation,
            ) {
                eprintln!("cache_regions: saving pronunciation coverage: {e}");
                // Keep files if the database still points to them. Restore rebuilds coverage.
            } else {
                st.names.gc(&self.dir);
            }
        }
        st.names.refresh = true;
        st.names.retry = None;
    }

    pub(crate) fn names_check(&self, current: &Current) {
        let Some(contract) = self.names_contract.as_ref() else {
            return;
        };
        let Some(id) = ReleaseId::from_current(current, contract) else {
            return;
        };
        {
            let mut st = self.st();
            if self.names_current(&st).is_none_or(|(_, target)| target != id)
                || !st.regions.iter().any(|r| has_roads(r, &id.build))
            {
                return;
            }
            st.names.scan(&self.dir);
            st.names.checked = Some(id.clone());
        }
        let result = self.names_index(current.clone(), id.clone());
        let mut st = self.st();
        if !self.names_target(&st, &id) {
            return;
        }
        match result {
            Ok(release) => {
                let selection = Selection::new(release, &st.regions);
                st.names.offer = st.names.needs(&selection).then_some(selection);
                if st.names.staged.is_none() {
                    st.names.error = None;
                }
            }
            Err(e) => {
                st.names.offer = None;
                st.names.error = Some(e.message);
            }
        }
    }

    pub(crate) fn names_check_road_update(&self, current: &Current, eligible: Vec<(String, geo::Shape)>) -> u64 {
        let release = (!eligible.is_empty())
            .then(|| {
                let id = ReleaseId::from_current(current, self.names_contract.as_ref()?)?;
                self.names_index(current.clone(), id).ok()
            })
            .flatten();
        let mut st = self.st();
        st.names.road_offer = release.and_then(|release| {
            if self.names_advertised(&st).is_none_or(|(_, id)| !release.id.same_index(&id))
                || st.build.as_deref() == Some(&release.id.build)
            {
                return None;
            }
            let owners = eligible
                .into_iter()
                .filter_map(|(id, shape)| {
                    let region = st.regions.iter().find(|r| r.id == id)?;
                    Some(Selection::owner(&release, region, shape))
                })
                .collect();
            Some(Selection::with_owners(release, owners))
        });
        if st.updating.as_deref() == Some(&current.build) {
            self.names_stage_road_update(&mut st, &current.build);
        }
        self.names_road_update_bytes(&st, &current.build)
    }

    pub(crate) fn names_road_update_bytes(&self, st: &State, build: &str) -> u64 {
        st.names
            .staged
            .iter()
            .chain(st.names.road_offer.iter())
            .find(|s| s.release.id.build == build)
            .map_or(0, |s| st.names.missing_bytes(s, true))
    }

    pub(crate) fn names_stage_road_update(&self, st: &mut State, build: &str) {
        let Some((_, id)) = self.names_advertised(st).filter(|(_, id)| id.build == build) else {
            return;
        };
        if st.names.staged.as_ref().is_some_and(|s| s.release.id.same_index(&id)) {
            return;
        }
        let Some(release) = st.names.release(&id) else { return };
        let selection = Selection::new(release, &st.regions);
        if !st.names.needs(&selection) || self.names_require_space(selection.release.id.manifest.gz_bytes).is_err() {
            return;
        }
        if let Err(e) = persist(
            &mut self.db(),
            st.names.active.as_ref(),
            Some(&selection),
            st.names.generation,
        ) {
            eprintln!("cache_regions: staging pronunciations for new roads: {e}");
            return;
        }
        st.names.staged = Some(selection);
        st.names.road_offer = None;
        st.names.gc(&self.dir);
    }

    fn names_candidate<'a>(&self, st: &'a State) -> Option<&'a Selection> {
        st.names
            .offer
            .as_ref()
            .filter(|s| self.names_target(st, &s.release.id) && st.names.needs(s))
    }

    pub(crate) fn names_update_status(&self, st: &State) -> Value {
        let staged = st.names.staged.as_ref().filter(|s| self.names_target(st, &s.release.id));
        if let Some(s) = staged.or_else(|| self.names_candidate(st)) {
            return self.names_offer(
                st,
                &s.release.id,
                Some(st.names.missing_bytes(s, true)),
                staged.is_some() || st.names.refresh,
            );
        }
        if let Some((_, id)) = self.names_current(st) {
            if st.names.error.is_none()
                && (st.names.checked.as_ref() == Some(&id) || st.names.refresh)
                && st.names.release(&id).is_none()
                && st.regions.iter().any(|r| has_roads(r, &id.build))
            {
                return self.names_offer(st, &id, None, st.names.refresh);
            }
        }
        Value::Null
    }

    fn names_offer(&self, st: &State, id: &ReleaseId, bytes: Option<u64>, downloading: bool) -> Value {
        json!({
            "build": id.build, "names_revision": id.manifest.revision, "names_index_sha256": id.manifest.index_sha256,
            "download_bytes": bytes, "downloading": downloading,
            "paused": st.names.pause.as_ref().map(|p| &p.message), "error": st.names.error,
        })
    }

    fn names_region_status(&self, st: &State, r: &Region, offer: &Value, candidate: Option<&Selection>) -> Value {
        let id = &r.id;
        if st.build.as_ref().is_none_or(|b| !has_roads(r, b)) {
            return Value::Null;
        }
        let active = st.names.active.as_ref().and_then(|s| Some((s, s.owners.get(id)?)));
        let target = st
            .names
            .staged
            .as_ref()
            .filter(|s| self.names_target(st, &s.release.id))
            .or(candidate)
            .and_then(|s| Some((s, s.owners.get(id)?)));
        let had_cells = active.is_some_and(|(_, owner)| !owner.cells.is_empty());
        let has_update = !offer.is_null()
            && target.map_or_else(
                || offer["download_bytes"].is_null(),
                |(_, owner)| !owner.cells.is_empty() || had_cells,
            );
        if !has_update && !had_cells {
            return Value::Null;
        }
        let (bytes, done_bytes, download_bytes) = target.or(active).map_or((0, 0, None), |(s, owner)| {
            let index = if owner.cells.is_empty() {
                0
            } else {
                s.release.id.manifest.gz_bytes
            };
            let mut bytes = index;
            let mut done = if st.names.index_installed(&s.release) { index } else { 0 };
            let mut download = 0;
            for shard in s.refs(owner) {
                bytes += shard.bytes;
                if st.names.present.contains(&shard.gz_sha) {
                    done += shard.bytes;
                } else {
                    download += shard.gz;
                }
            }
            (bytes, done, Some(download))
        });
        let (state, error) = if has_update {
            if let Some(pause) = &st.names.pause {
                ("paused", Some(&pause.message))
            } else if let Some(error) = &st.names.error {
                ("retrying", Some(error))
            } else if offer["downloading"] == true {
                ("downloading", None)
            } else {
                ("waiting", None)
            }
        } else {
            ("ready", None)
        };
        let installed_bytes = active.map_or(0, |(s, owner)| {
            let raw: u64 = s
                .refs(owner)
                .filter(|r| st.names.present.contains(&r.gz_sha))
                .map(|r| r.bytes)
                .sum();
            if raw == 0 {
                0
            } else {
                raw + s.release.id.manifest.gz_bytes
            }
        });
        let no_space = st.names.pause.as_ref().is_some_and(|p| p.code == "no_space");
        json!({
            "state": state, "bytes": bytes, "done_bytes": done_bytes, "installed_bytes": installed_bytes,
            "error": error, "code": no_space.then_some("no_space"),
            "update": has_update.then(|| {
                let mut local = offer.clone();
                if !offer["download_bytes"].is_null() { local["download_bytes"] = json!(download_bytes); }
                local
            })
        })
    }

    pub(crate) fn names_status(&self, st: &State, regions: &mut [Value]) -> Value {
        let offer = self.names_update_status(st);
        let candidate = self.names_candidate(st);
        for (region, record) in regions.iter_mut().zip(&st.regions) {
            let status = self.names_region_status(st, record, &offer, candidate);
            if !status.is_null() {
                region["voice_names"] = status;
            }
        }
        offer
    }

    pub(crate) fn names_enqueue(&self) {
        let mut st = self.st();
        if self.names_update_status(&st).is_null() {
            return;
        }
        if st
            .names
            .staged
            .as_ref()
            .is_none_or(|s| !self.names_target(&st, &s.release.id))
        {
            st.names.refresh = true;
        }
        st.names.retry = None;
        st.names.pause = None;
        drop(st);
        self.poke();
    }

    pub(crate) fn names_next(&self, st: &mut State) -> Option<Next> {
        if self.names_contract.is_none() || (!st.names.refresh && st.names.staged.is_none()) {
            return None;
        }
        if !self.downloads_go() {
            st.names.pause = Some(Error::new("paused", if self.may_use_network() { HELD } else { NO_NETWORK }));
            return Some(Next::Wait(IDLE));
        }
        if let Some(remaining) = st.names.retry.and_then(|when| when.checked_duration_since(Instant::now())) {
            return Some(Next::Wait(remaining));
        }
        st.names.pause = None;
        Some(Next::Names)
    }

    fn names_require_space(&self, need: u64) -> Result<()> {
        let reserved = self.reserve.load(Ordering::Relaxed);
        if free_bytes(&self.dir).is_some_and(|free| free < need.saturating_add(reserved)) {
            return Err(Error::new(
                "no_space",
                format!("Paused: directions need {} of free space for pronunciations", human(need)),
            ));
        }
        Ok(())
    }

    pub(crate) fn names_work(&self) {
        if let Err(e) = self.names_step() {
            let mut st = self.st();
            if e.code == "no_space" {
                st.names.pause = Some(e);
            } else {
                st.names.error = Some(e.message);
            }
            st.names.retry = Some(Instant::now() + RETRY_LATER);
        }
    }

    fn names_step(&self) -> Result<()> {
        let discover = {
            let mut st = self.st();
            if st
                .names
                .staged
                .as_ref()
                .is_some_and(|s| !self.names_target(&st, &s.release.id))
            {
                persist(&mut self.db(), st.names.active.as_ref(), None, st.names.generation)?;
                st.names.staged = None;
                st.names.gc(&self.dir);
            }
            let needs_index = st.build.as_ref().is_some_and(|b| st.regions.iter().any(|r| has_roads(r, b)));
            let discover = (st.names.refresh && needs_index)
                .then(|| {
                    self.names_current(&st).or_else(|| {
                        let r = &st.names.active.as_ref()?.release;
                        Some((r.current.clone(), r.id.clone()))
                    })
                })
                .flatten();
            if discover.is_none() {
                st.names.refresh = false;
            }
            discover
        };
        if let Some((current, id)) = discover {
            let release = self.names_index(current, id.clone());
            let mut st = self.st();
            if !self.downloads_go() || !self.names_target(&st, &id) {
                return Ok(());
            }
            let release = release?;
            let selection = Selection::new(release, &st.regions);
            if st.names.needs(&selection)
                && st
                    .names
                    .staged
                    .as_ref()
                    .is_none_or(|s| !s.release.id.same_index(&selection.release.id))
            {
                let need = st.names.missing_bytes(&selection, false) + selection.release.id.manifest.gz_bytes;
                if let Err(e) = self.names_require_space(need) {
                    st.names.offer = Some(selection);
                    return Err(e);
                }
                persist(
                    &mut self.db(),
                    st.names.active.as_ref(),
                    Some(&selection),
                    st.names.generation,
                )?;
                st.names.staged = Some(selection);
                st.names.gc(&self.dir);
            }
            st.names.refresh = false;
            st.names.error = None;
        }
        let (id, shard) = {
            let mut st = self.st();
            let Some(staged) = st.names.staged.as_ref() else {
                return Ok(());
            };
            if !self.downloads_go() || !self.names_target(&st, &staged.release.id) {
                return Ok(());
            }
            let missing = staged.objects().find(|s| !st.names.present.contains(&s.gz_sha));
            let Some(shard) = missing else {
                let generation = st.names.generation + 1;
                persist(&mut self.db(), Some(staged), None, generation)?;
                st.names.active = st.names.staged.take();
                st.names.offer = None;
                st.names.generation = generation;
                st.names.error = None;
                st.names.pause = None;
                st.names.retry = None;
                st.names.gc(&self.dir);
                return Ok(());
            };
            self.names_require_space(shard.bytes)?;
            (staged.release.id.clone(), shard.clone())
        };
        if !self.downloads_go() {
            return Ok(());
        }
        let url = format!("{}voice-names/objects/{}.json.gz", self.base, shard.gz_sha);
        let raw = http::get_bounded(&self.names_agent, &url, NAMES_TIMEOUT, shard.gz + 1)
            .map_err(|e| Error::new("fetch_failed", e.to_string()))
            .and_then(|gz| {
                shard.verify(&gz).ok_or_else(|| {
                    Error::new(
                        "bad_response",
                        format!("Pronunciation cell {} failed verification", shard.cell),
                    )
                })
            });
        let mut st = self.st();
        if self.downloads_go()
            && self.names_target(&st, &id)
            && st
                .names
                .staged
                .as_ref()
                .is_some_and(|s| s.release.id == id && s.cells.contains(&shard.cell))
        {
            let raw = raw?;
            self.names_require_space(shard.bytes)?;
            write_whole(&object(&self.dir, &shard.gz_sha), &raw, self.seq())?;
            st.names.present.insert(shard.gz_sha);
            st.names.retry = None;
            st.names.error = None;
        }
        Ok(())
    }

    pub(crate) fn names_policy_changed(&self, st: &mut State) {
        st.names.retry = None;
        st.names.pause = None;
    }

    pub(crate) fn names_lookup(&self, args: &Value) -> Value {
        let mut st = self.st();
        let mut hits = Vec::new();
        let mut ready = HashMap::new();
        for item in args["items"].as_array().into_iter().flatten().take(MAX_ITEMS) {
            let (Some(lat), Some(lon), Some(text)) = (item["lat"].as_f64(), item["lon"].as_f64(), item["text"].as_str()) else {
                continue;
            };
            let id = &item["id"];
            let kind = match item["kind"].as_str() {
                Some("road") => Kind::Road,
                Some("place") => Kind::Place,
                _ => continue,
            };
            if !(-90.0..=90.0).contains(&lat)
                || !(-180.0..=180.0).contains(&lon)
                || text.len() > MAX_TEXT_BYTES
                || !(id.is_number() || id.as_str().is_some_and(|s| s.len() <= MAX_TEXT_BYTES))
            {
                continue;
            }
            let Some(active) = &st.names.active else { break };
            let build = &active.release.id.build;
            if st.build.as_ref() != Some(build) {
                break;
            }
            let cell = geo::tile_id(1, lon, lat);
            let Some(shard) = active.release.shard(cell) else {
                continue;
            };
            let covered = st.regions.iter().any(|r| {
                let Some(owner) = active.owners.get(&r.id) else { return false };
                owner.cells.contains(&cell)
                    && owner.shape.contains(lon, lat)
                    && *ready.entry(r.id.clone()).or_insert_with(|| {
                        r.error.is_none() && r.lists.get(build).is_some_and(|l| l.keys().all(|p| st.has(build, p)))
                    })
            });
            if !covered {
                continue;
            }
            let shard = shard.clone();
            if let Some(dict) = st.names.dictionary(&self.dir, &shard) {
                for (start, end, ipa) in matches(dict, kind, text) {
                    hits.push(json!({"id": id, "start16": start, "end16": end, "ipa": ipa}));
                }
            }
        }
        json!({"generation": st.names.generation, "hits": hits})
    }
}
