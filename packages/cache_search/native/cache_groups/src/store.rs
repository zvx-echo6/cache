//! The saved state: `groups.json`, written through a temporary file and a rename.

use crate::hexs;
use crate::key::KeyRing;
use crate::approval::Proofs;
use crate::ops::PendingOp;
use crate::roster::{Chain, GroupId, Merge, Roster, RosterError, NAME_MAX};
use cache_store::keys::PublicKey;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::io;
use std::path::Path;

/// How exactly a position is shared.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum Precision {
    Exact,
    /// Snapped to a grid cell.
    #[default]
    Approx,
}

/// Sharing the position with a group. Off until the person turns it on.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct Location {
    pub on: bool,
    pub precision: Precision,
    /// Paused until this time (Unix seconds); `u64::MAX` is stopped until turned back on.
    #[serde(default)]
    pub paused_until: Option<u64>,
    /// The person chose to keep sharing with this group while Cache is closed. Off (the default, and what groups saved before this
    /// choice existed read as): only fixes taken while Cache is open are shared with the group, and only they make its location events.
    #[serde(default)]
    pub background: bool,
}

/// What a group's position sharing is doing right now.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ShareState {
    Sharing,
    /// Paused until this time (Unix seconds; `u64::MAX` is until turned back on).
    Paused { until: u64 },
    Off,
}

impl Location {
    /// The state at `now` (Unix seconds) for this group alone: off, paused (the pause has not run out) or sharing.
    pub fn state(&self, now: u64) -> ShareState {
        match self.paused_until {
            _ if !self.on => ShareState::Off,
            Some(until) if until > now => ShareState::Paused { until },
            _ => ShareState::Sharing,
        }
    }
}

/// Something shared to a group: a request from a member is answered only for what is listed here.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupShare {
    #[serde(with = "hexs")]
    pub group: GroupId,
    /// "location", "notebook", "places", ...
    pub kind: String,
    pub share_id: String,
}

/// How many entries of a group's activity log are kept (the oldest go first).
pub const ACTIVITY_MAX: usize = 500;

/// One line of a group's activity log: something that happened to the group, kept on this device with the group's local state.
///
/// `kind` names what happened (`join_requested`, `join_approved`, `join_rejected`, `join_expired`, `joined`, `left`, `removed`,
/// `renamed`; later kinds are added without changing this shape) and `data` holds what that kind needs (a device id and name, who
/// did it, ...). A reader that does not know a kind shows it as an unknown event.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Activity {
    /// Counts up for the group on this device (the newest has the highest), so a reader can tell what it has seen.
    pub n: u64,
    /// When it happened (Unix ms).
    pub t: u64,
    pub kind: String,
    #[serde(default)]
    pub data: serde_json::Value,
}

/// The most names a group keeps ([`GroupState::names`]).
pub const NAMES_MAX: usize = 256;

/// One group as this device holds it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupState {
    pub chain: Chain,
    pub keys: KeyRing,
    /// Local incarnation of this head and Groups switch state, persisted with the roster.
    #[serde(default, with = "hexs")]
    sync_generation: [u8; 16],
    /// Changes waiting to be applied on the head roster.
    #[serde(default)]
    pub pending: Vec<PendingOp>,
    #[serde(default)]
    pub shares: Vec<GroupShare>,
    #[serde(default)]
    pub location: Location,
    /// What happened to the group, oldest first (at most [`ACTIVITY_MAX`]).
    #[serde(default)]
    pub activity: Vec<Activity>,
    /// The approvals and leave notes of recent changes, given with the rosters so other members can check them
    /// ([`crate::approval`]).
    #[serde(default, skip_serializing_if = "Proofs::is_empty")]
    pub proofs: Proofs,
    /// Proofs attached to accepted changes, indexed by the child roster's version.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub proof_history: BTreeMap<u64, Proofs>,
    /// The names members gave when they joined (device id to name), as far as this device heard them: a member it is not linked to
    /// is shown by its name, not as "a device". Advisory (each device names itself); at most [`NAMES_MAX`].
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub names: BTreeMap<String, String>,
}

impl GroupState {
    /// A group just made: its first roster and key.
    pub fn new(first: Roster) -> io::Result<Self> {
        let keys = KeyRing::new(&first);
        let chain = Chain::new(first).map_err(invalid)?;
        Ok(Self::from_verified_chain(chain, keys))
    }

    /// Starts local state for a chain and key ring already checked during admission.
    pub fn from_verified_chain(chain: Chain, keys: KeyRing) -> Self {
        Self { chain, keys, sync_generation: rand::random(), pending: Vec::new(), shares: Vec::new(), location: Location::default(), activity: Vec::new(), proofs: Proofs::default(), proof_history: BTreeMap::new(), names: BTreeMap::new() }
    }

    pub fn sync_generation(&self) -> [u8; 16] {
        self.sync_generation
    }

    /// Append a locally signed roster before saving the group.
    pub fn push_roster(&mut self, roster: Roster) -> Result<(), RosterError> {
        self.chain.push(roster)?;
        self.sync_generation = rand::random();
        Ok(())
    }

    /// Keep the signed evidence for a change made locally, including after the recent cache rolls over.
    pub fn record_proofs(&mut self, proofs: Proofs) {
        self.proofs.extend(&proofs);
        if !proofs.is_empty() {
            self.proof_history.insert(self.chain.head().version, proofs);
        }
    }

    /// Proofs for an inclusive run of versions, using the original flat wire format.
    pub fn proofs_for(&self, rosters: &[Roster]) -> Proofs {
        let mut out = Proofs::default();
        if let (Some(first), Some(last)) = (rosters.first(), rosters.last()) {
            for (_, p) in self.proof_history.range(first.version..=last.version) {
                out.approvals.extend_from_slice(&p.approvals);
                out.leaves.extend_from_slice(&p.leaves);
                out.consents.extend_from_slice(&p.consents);
            }
        }
        out
    }

    /// Index the evidence a newly joined device or a legacy store has for the retained history.
    /// Older changes may predate approval proofs entirely.
    pub fn index_proofs(&mut self, proofs: &Proofs) {
        let rs = self.chain.rosters();
        let first = &rs[0];
        if first.version > 1 {
            // A peer can still hold the parent of an upgraded, already truncated store.
            // It needs the proofs for this first link, whose parent we cannot check here.
            let mut prefix = Proofs::default();
            for a in &proofs.approvals {
                if a.group == first.group && a.base.abs_diff(first.version) <= crate::approval::APPROVAL_SPAN {
                    prefix.approvals.push(a.clone());
                }
            }
            prefix.consents = proofs.consents.iter().filter(|c| c.group == first.group &&
                prefix.approvals.iter().any(|a| a.req == c.req && a.dev == Some(c.dev))).cloned().collect();
            prefix.leaves = proofs.leaves.iter().filter(|l| l.group == first.group && l.version < first.version).map(|note| {
                let mut note = note.clone();
                note.rosters.clear();
                note
            }).collect();
            if !prefix.is_empty() {
                let mut bounded = Proofs::default();
                bounded.extend(&prefix);
                self.proof_history.insert(first.version, bounded);
            }
        }
        let indexed = proofs.index();
        for i in 1..rs.len() {
            if let Ok(p) = indexed.witnesses_in(&rs[..i], &rs[i]) {
                if !p.is_empty() {
                    self.proof_history.insert(rs[i].version, p);
                }
            }
        }
    }

    /// Validate a peer's suffix before updating either the chain or its archived evidence.
    /// Return discarded proofs with the lost operations, for an admin reapplying them.
    pub fn merge_rosters(&mut self, rosters: &[Roster], incoming: &Proofs, require_approval: bool) -> Result<(Merge, Proofs), RosterError> {
        let mut available = self.proofs.clone();
        available.approvals.extend_from_slice(&incoming.approvals);
        available.leaves.extend_from_slice(&incoming.leaves);
        available.consents.extend_from_slice(&incoming.consents);
        let indexed = available.index();
        let mut first = None;
        let mut archive = BTreeMap::new();
        let merged = self.chain.merge_checked(rosters, |history, child| {
            first.get_or_insert(child.version);
            match indexed.witnesses_in(history, child) {
                Ok(p) if !p.is_empty() => { archive.insert(child.version, p); }
                Err(e) if require_approval => return Err(e),
                _ => {}
            }
            Ok(())
        })?;
        let mut discarded = Proofs::default();
        if merged.adopted {
            self.sync_generation = rand::random();
            if let Some(start) = first {
                for (_, p) in self.proof_history.split_off(&start) {
                    discarded.append(p);
                }
            }
            self.proof_history.append(&mut archive);
            self.proofs.extend(incoming);
        }
        Ok((merged, discarded))
    }

    /// Whether the device's current membership entitles it to a key of this epoch.
    pub fn member_in_epoch(&self, dev: &PublicKey, epoch: u32) -> bool {
        let head = self.chain.head();
        let Some(current) = head.member(dev) else { return false };
        head.epoch == epoch || self.chain.rosters().iter().rev().any(|r| {
            r.epoch == epoch && r.member(dev).is_some_and(|m| m.added_at == current.added_at)
        })
    }

    pub fn id(&self) -> GroupId {
        self.chain.head().group
    }

    /// Keeps the name `dev` gave: a name already held is kept unless `own` (the device itself said it). Whether it changed. A name that
    /// is empty or longer than [`NAME_MAX`] bytes, or one past [`NAMES_MAX`] names, is not kept.
    pub fn learn_name(&mut self, dev: &str, name: &str, own: bool) -> bool {
        let name = name.trim();
        if name.is_empty() || name.len() > NAME_MAX || (!self.names.contains_key(dev) && self.names.len() >= NAMES_MAX) {
            return false;
        }
        match self.names.get(dev) {
            Some(n) if n == name || !own => false,
            _ => {
                self.names.insert(dev.to_string(), name.to_string());
                true
            }
        }
    }

    /// Adds a line to the activity log at `t` (Unix ms) and trims it to [`ACTIVITY_MAX`]; its number.
    pub fn record(&mut self, t: u64, kind: &str, data: serde_json::Value) -> u64 {
        let n = self.activity.last().map_or(1, |a| a.n + 1);
        self.activity.push(Activity { n, t, kind: kind.to_string(), data });
        if self.activity.len() > ACTIVITY_MAX {
            let extra = self.activity.len() - ACTIVITY_MAX;
            self.activity.drain(..extra);
        }
        n
    }

    /// Like [`GroupState::record`], but a line of `kind` whose data has the same `id` is replaced in place (it keeps its number and time),
    /// so a thing that changes (a stop that lasts) is one line. Its number.
    pub fn record_or_replace(&mut self, t: u64, kind: &str, id: &str, data: serde_json::Value) -> u64 {
        if let Some(a) = self.activity.iter_mut().find(|a| a.kind == kind && a.data.get("id").and_then(|v| v.as_str()) == Some(id)) {
            a.data = data;
            return a.n;
        }
        self.record(t, kind, data)
    }

    /// Whether `kind`/`share_id` is shared to this group.
    pub fn shared(&self, kind: &str, share_id: &str) -> bool {
        self.shares.iter().any(|s| s.kind == kind && s.share_id == share_id)
    }

    /// Lists a share (once).
    pub fn share(&mut self, kind: &str, share_id: &str) {
        if !self.shared(kind, share_id) {
            self.shares.push(GroupShare { group: self.id(), kind: kind.into(), share_id: share_id.into() });
        }
    }

    /// Takes a share off the list.
    pub fn unshare(&mut self, kind: &str, share_id: &str) {
        self.shares.retain(|s| !(s.kind == kind && s.share_id == share_id));
    }
}

/// Everything in `groups.json`.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct Saved {
    #[serde(default)]
    pub groups: Vec<GroupState>,
    /// Pause all groups until this time (Unix seconds); `u64::MAX` is until turned back on.
    #[serde(default)]
    pub paused_until: Option<u64>,
    /// Groups is turned off on this device: nothing is shared with any group (each group's own choice is kept for when it is on again).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub off: bool,
    /// The app has not read its Groups preference yet. Hold sharing for this engine run.
    #[serde(skip)]
    pub held: bool,
}

fn invalid<E: std::error::Error + Send + Sync + 'static>(e: E) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, e)
}

impl Saved {
    pub fn sharing_off(&self) -> bool {
        self.off || self.held
    }

    pub fn set_hold(&mut self, hold: bool) {
        if self.held != hold {
            self.held = hold;
            self.advance_sync_generations();
        }
    }

    pub fn set_off(&mut self, off: bool) {
        if self.off != off {
            self.off = off;
            self.advance_sync_generations();
        }
    }

    fn advance_sync_generations(&mut self) {
        for group in &mut self.groups {
            group.sync_generation = rand::random();
        }
    }

    /// What sharing to this group is doing at `now` (Unix seconds): off if the group is off, paused if the group or all groups are
    /// paused (the later end counts), sharing otherwise.
    pub fn share_state(&self, id: &GroupId, now: u64) -> ShareState {
        let Some(g) = self.get(id) else { return ShareState::Off };
        self.share_state_for(g, now)
    }

    /// The combined sharing state when the group's settings are already available.
    pub fn share_state_for(&self, g: &GroupState, now: u64) -> ShareState {
        if self.sharing_off() {
            return ShareState::Off;
        }
        let all = self.paused_until.filter(|&u| u > now);
        match (g.location.state(now), all) {
            (ShareState::Off, _) => ShareState::Off,
            (ShareState::Paused { until }, all) => ShareState::Paused { until: until.max(all.unwrap_or(0)) },
            (s, None) => s,
            (_, Some(until)) => ShareState::Paused { until },
        }
    }

    pub fn get(&self, id: &GroupId) -> Option<&GroupState> {
        self.groups.iter().find(|g| &g.id() == id)
    }

    pub fn get_mut(&mut self, id: &GroupId) -> Option<&mut GroupState> {
        self.groups.iter_mut().find(|g| &g.id() == id)
    }

    /// Reads the file. A missing file is a fresh start. A file that cannot be read, does not parse, or holds a chain that does not
    /// check is an error, so nothing is saved over it.
    pub fn load(p: &Path) -> io::Result<Self> {
        let bytes = match std::fs::read(p) {
            Ok(b) => b,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Self::default()),
            Err(e) => return Err(e),
        };
        let mut s: Self = serde_json::from_slice(&bytes).map_err(invalid)?;
        for g in &mut s.groups {
            g.chain.verify().map_err(invalid)?;
            // Older stores kept a flat, bounded cache. Preserve whatever evidence is still available.
            if g.proof_history.is_empty() && !g.proofs.is_empty() {
                let legacy = std::mem::take(&mut g.proofs);
                g.index_proofs(&legacy);
                g.proofs.extend(&legacy);
            }
        }
        Ok(s)
    }

    /// Writes the file through a temporary file and a rename, so it is the old one or the new one, never half of either.
    pub fn save(&self, p: &Path) -> io::Result<()> {
        if let Some(d) = p.parent() {
            std::fs::create_dir_all(d)?;
        }
        let tmp = p.with_extension("tmp");
        std::fs::write(&tmp, serde_json::to_vec(self).map_err(invalid)?)?;
        std::fs::rename(&tmp, p)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ops::Op;
    use crate::testutil::*;

    fn sample() -> (Saved, GroupId) {
        let (a, b) = (key(), key());
        let chain = two_admins(&a, &b);
        let mut g = GroupState::new(chain.rosters()[0].clone()).unwrap();
        g.chain = chain;
        g.share("location", "loc-1");
        g.pending.push(PendingOp { by: a.public(), t: 1, op: Op::Remove(b.public()) });
        let id = g.id();
        (Saved { groups: vec![g], ..Default::default() }, id)
    }

    #[test]
    fn a_line_with_an_id_is_replaced_in_place_and_the_log_still_keeps_500() {
        let (mut s, id) = sample();
        let g = s.get_mut(&id).unwrap();
        g.activity.clear();
        let n = g.record_or_replace(10, "place", "s1", serde_json::json!({"id": "s1", "v": 1}));
        g.record(20, "joined", serde_json::json!({}));
        assert_eq!(g.record_or_replace(30, "place", "s1", serde_json::json!({"id": "s1", "v": 2})), n);
        assert_eq!(g.activity.len(), 2);
        assert_eq!((g.activity[0].t, g.activity[0].data["v"].clone()), (10, serde_json::json!(2)));
        for i in 0..(ACTIVITY_MAX + 5) {
            g.record_or_replace(40, "place", &format!("e{i}"), serde_json::json!({"id": format!("e{i}")}));
        }
        assert_eq!(g.activity.len(), ACTIVITY_MAX);
    }

    #[test]
    fn the_activity_log_counts_up_keeps_500_and_survives_a_save() {
        let (mut s, id) = sample();
        let g = s.get_mut(&id).unwrap();
        for i in 0..520u64 {
            let n = g.record(1000 + i, if i % 2 == 0 { "joined" } else { "some_later_kind" }, serde_json::json!({"i": i}));
            assert_eq!(n, i + 1);
        }
        assert_eq!(g.activity.len(), ACTIVITY_MAX);
        assert_eq!((g.activity.first().unwrap().n, g.activity.last().unwrap().n), (21, 520));
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("groups.json");
        s.save(&p).unwrap();
        let back = Saved::load(&p).unwrap();
        assert_eq!(back, s);
        assert_eq!(back.get(&id).unwrap().activity.last().unwrap().kind, "some_later_kind");
        // A file saved before the log existed loads with an empty one.
        let old = std::fs::read_to_string(&p).unwrap().replace("\"activity\"", "\"activity_gone\"");
        std::fs::write(&p, old).unwrap();
        assert!(Saved::load(&p).unwrap().get(&id).unwrap().activity.is_empty());
    }

    #[test]
    fn location_is_off_by_default() {
        let l = Location::default();
        assert!(!l.on);
        assert_eq!(l.precision, Precision::Approx);
    }

    #[test]
    fn pauses() {
        let (mut s, id) = sample();
        let now = 1_000;
        assert_eq!(s.share_state(&id, now), ShareState::Off);
        s.get_mut(&id).unwrap().location.on = true;
        assert_eq!(s.share_state(&id, now), ShareState::Sharing);
        // A pause counts until it runs out; an expired pause is Sharing again.
        s.get_mut(&id).unwrap().location.paused_until = Some(now + 3600);
        assert_eq!(s.share_state(&id, now), ShareState::Paused { until: now + 3600 });
        assert_eq!(s.share_state(&id, now + 3599), ShareState::Paused { until: now + 3600 });
        assert_eq!(s.share_state(&id, now + 3600), ShareState::Sharing);
        assert_eq!(s.share_state(&id, now + 9999), ShareState::Sharing);
        // Stopped until turned back on never runs out.
        s.get_mut(&id).unwrap().location.paused_until = Some(u64::MAX);
        assert_eq!(s.share_state(&id, u64::MAX - 1), ShareState::Paused { until: u64::MAX });
        // Pause all groups: the later end wins, and an expired one counts for nothing.
        s.get_mut(&id).unwrap().location.paused_until = None;
        s.paused_until = Some(now + 60);
        assert_eq!(s.share_state(&id, now), ShareState::Paused { until: now + 60 });
        assert_eq!(s.share_state(&id, now + 60), ShareState::Sharing);
        s.get_mut(&id).unwrap().location.paused_until = Some(now + 600);
        assert_eq!(s.share_state(&id, now), ShareState::Paused { until: now + 600 });
        // A group that is off stays off, paused or not.
        s.get_mut(&id).unwrap().location.on = false;
        assert_eq!(s.share_state(&id, now), ShareState::Off);
        // The settings are saved and read back.
        s.get_mut(&id).unwrap().location.on = true;
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("groups.json");
        s.save(&p).unwrap();
        assert_eq!(Saved::load(&p).unwrap(), s);
    }

    #[test]
    fn shares() {
        let (mut s, id) = sample();
        let g = s.get_mut(&id).unwrap();
        assert!(g.shared("location", "loc-1"));
        assert!(!g.shared("notebook", "loc-1"));
        g.share("location", "loc-1");
        assert_eq!(g.shares.len(), 1);
        g.unshare("location", "loc-1");
        assert!(!g.shared("location", "loc-1"));
    }

    #[test]
    fn save_and_load() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("sync").join("groups.json");
        assert_eq!(Saved::load(&p).unwrap(), Saved::default());
        let (mut s, id) = sample();
        s.get_mut(&id).unwrap().location = Location { on: true, precision: Precision::Exact, paused_until: None, background: false };
        s.save(&p).unwrap();
        assert!(!p.with_extension("tmp").exists());
        let back = Saved::load(&p).unwrap();
        assert_eq!(back, s);
        assert!(back.get(&id).unwrap().location.on);
    }

    #[test]
    fn crash_during_save_leaves_the_old_file() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("groups.json");
        let (s, _) = sample();
        s.save(&p).unwrap();
        // A save that stopped half way: a torn temporary file next to the good one.
        let full = serde_json::to_vec(&Saved::default()).unwrap();
        std::fs::write(p.with_extension("tmp"), &full[..full.len() / 2]).unwrap();
        assert_eq!(Saved::load(&p).unwrap(), s);
        // The next save replaces the leftovers.
        let (s2, _) = sample();
        s2.save(&p).unwrap();
        assert_eq!(Saved::load(&p).unwrap(), s2);
        assert!(!p.with_extension("tmp").exists());
    }

    #[test]
    fn damaged_files_are_errors_not_empty() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("groups.json");
        std::fs::write(&p, b"{ not json").unwrap();
        assert!(Saved::load(&p).is_err());
        // A chain with a forged roster does not load.
        let (s, _) = sample();
        let mut v: serde_json::Value = serde_json::to_value(&s).unwrap();
        v["groups"][0]["chain"]["rosters"][1]["epoch"] = 7.into();
        std::fs::write(&p, serde_json::to_vec(&v).unwrap()).unwrap();
        assert!(Saved::load(&p).is_err());
    }

    /// A name heard for a member is kept (and saved with the group); another device cannot change it, the member itself can; an empty
    /// or overlong name is not kept.
    #[test]
    fn a_members_name_is_kept_and_only_the_member_itself_changes_it() {
        let (mut s, id) = sample();
        let g = s.get_mut(&id).unwrap();
        assert!(g.learn_name("dev1", " Sam's phone ", false));
        assert!(!g.learn_name("dev1", "Not Sam", false));
        assert!(g.learn_name("dev1", "Sam", true));
        assert!(!g.learn_name("dev2", "   ", false));
        assert!(!g.learn_name("dev2", &"x".repeat(NAME_MAX + 1), false));
        assert_eq!(g.names.get("dev1").map(String::as_str), Some("Sam"));
        assert_eq!(g.names.len(), 1);
        let back: GroupState = serde_json::from_value(serde_json::to_value(&*g).unwrap()).unwrap();
        assert_eq!(back.names, g.names);
    }
}
