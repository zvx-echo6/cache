//! Notices a device still owes other devices, kept on disk (`group-notices.json`, next to `groups.json`) so a restart loses none.
//!
//! A notice is a small message the engine sends on a group path: "the member list has a new version" ([`Kind::Roster`]), the new group
//! key ([`Kind::Key`]), the farewell to a device that was removed ([`Kind::Gone`]) and a leave note for an admin ([`Kind::Leave`]).
//! Each is tried at once and again with a growing wait ([`gap_ms`]) until the other device takes it, until it is no longer
//! relevant (the caller says so), or until it is [`TTL_MS`] (7 days) old, whichever comes first. Nothing here sends anything or reads
//! a clock: the caller gives `now` (Unix ms), so tests run a week in an instant.
//!
//! Only what is needed to build the message again is kept (the group, the recipients and, for a leave, the signed note), never the
//! message: the rosters and the key are read from the group when it is sent, so a late try carries the newest.

use crate::hexs;
use crate::ops::LeaveNote;
use crate::roster::GroupId;
use cache_store::keys::PublicKey;
use serde::{Deserialize, Serialize};
use std::io;
use std::path::Path;

/// How long a notice is tried before it is dropped: 7 days.
pub const TTL_MS: u64 = 7 * 24 * 3600 * 1000;

/// The waits before the first tries, in seconds: at once, then growing. After the last, a try every [`LONG_GAP_S`].
pub const BACKOFF_S: [u64; 10] = [0, 3, 10, 30, 60, 120, 300, 900, 3600, 3 * 3600];
/// The wait between tries once the table has run out.
pub const LONG_GAP_S: u64 = 6 * 3600;

/// The most notices held at once (a group's members, a few groups); the oldest go first if a bug ever fills it.
pub const MAX_NOTICES: usize = 4096;

/// The wait (ms) before try number `tries` counting from zero: [`BACKOFF_S`] for the first ten, [`LONG_GAP_S`] after.
pub fn gap_ms(tries: u32) -> u64 {
    BACKOFF_S.get(tries as usize).copied().unwrap_or(LONG_GAP_S) * 1000
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    /// A member is told the roster is at a new version (it fetches the rosters).
    Roster,
    /// A member is given the new group key (with the rosters it is bound to).
    Key,
    /// A device that was removed is told (with the rosters) and drops the group.
    Gone,
    /// A signed leave note for an admin; any one of the targets taking it is enough.
    Leave,
    /// A member is told a device asks to join (the request is in `info`).
    JoinAsk,
    /// A member gives the device that holds a join request its answer (`info`).
    JoinAnswer,
    /// The device that holds a join request tells a member who answered it, and how (`info`).
    JoinDecided,
}

/// A device a notice goes to: its key, and its public Reticulum identity (so it can be reached after it left the roster).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Target {
    pub dev: PublicKey,
    #[serde(with = "hexs")]
    pub rid: [u8; 64],
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Notice {
    pub id: u64,
    pub kind: Kind,
    #[serde(with = "hexs")]
    pub group: GroupId,
    /// One device, or for a leave the admins that may take it.
    pub targets: Vec<Target>,
    /// When it was made (Unix ms): it is dropped [`TTL_MS`] after.
    pub created_ms: u64,
    /// When the next try is due (Unix ms).
    pub next_ms: u64,
    /// Tries made.
    #[serde(default)]
    pub tries: u32,
    /// Tries in a row that reached the device (a link came up) and were not answered as a member: it is on, and does not list this
    /// device. Reset by any other failure.
    #[serde(default)]
    pub unlisted: u32,
    /// The signed note of a leave.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<LeaveNote>,
    /// A device that just joined and the name it gave (advisory), for a roster notice.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub joined: Option<(String, String)>,
    /// What a roster notice says of the change (devices removed, by the sender), or the request a join notice is about.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub info: Option<serde_json::Value>,
}

impl Notice {
    /// Whether the notice is past its week at `now`.
    pub fn expired(&self, now: u64) -> bool {
        now >= self.created_ms.saturating_add(TTL_MS)
    }
}

/// A notice to owe ([`Queue::add`]).
#[derive(Debug, Clone)]
pub struct New {
    pub kind: Kind,
    pub group: GroupId,
    pub targets: Vec<Target>,
    /// How long to wait before the first try (ms).
    pub delay_ms: u64,
    pub note: Option<LeaveNote>,
    pub joined: Option<(String, String)>,
    /// What a roster notice says of the change (who was removed), or the request a join notice is about (advisory for the first, the
    /// content for the others).
    pub info: Option<serde_json::Value>,
}

/// The notices owed.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Queue {
    #[serde(default)]
    items: Vec<Notice>,
    #[serde(default)]
    next_id: u64,
}

fn invalid<E: std::error::Error + Send + Sync + 'static>(e: E) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, e)
}

impl Queue {
    /// Reads the file; a missing file is no notices. A file that does not read or parse is an error (the caller sets it aside).
    pub fn load(p: &Path) -> io::Result<Self> {
        match std::fs::read(p) {
            Ok(b) => serde_json::from_slice(&b).map_err(invalid),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(Self::default()),
            Err(e) => Err(e),
        }
    }

    /// Writes the file through a temporary file and a rename.
    pub fn save(&self, p: &Path) -> io::Result<()> {
        if let Some(d) = p.parent() {
            std::fs::create_dir_all(d)?;
        }
        let tmp = p.with_extension("tmp");
        std::fs::write(&tmp, serde_json::to_vec(self).map_err(invalid)?)?;
        std::fs::rename(&tmp, p)
    }

    pub fn items(&self) -> &[Notice] {
        &self.items
    }

    pub fn len(&self) -> usize {
        self.items.len()
    }

    pub fn is_empty(&self) -> bool {
        self.items.is_empty()
    }

    /// Owes a notice at `now`, first tried `delay_ms` after. One notice of a kind per group and first target: an older one is replaced
    /// (the newer says what the older did, and starts its tries again). Returns its id.
    pub fn add(&mut self, new: New, now: u64) -> u64 {
        let New { kind, group, targets, delay_ms, note, joined, info } = new;
        let first = targets.first().map(|t| t.dev);
        // Join notices are one for each request (its `req` id), not one for each kind.
        let req = |i: &Option<serde_json::Value>| i.as_ref().and_then(|v| v.get("req")).cloned();
        let joinish = matches!(kind, Kind::JoinAsk | Kind::JoinAnswer | Kind::JoinDecided);
        self.items.retain(|n| !(n.kind == kind && n.group == group && n.targets.first().map(|t| t.dev) == first && (!joinish || req(&n.info) == req(&info))));
        let id = self.next_id;
        self.next_id += 1;
        self.items.push(Notice { id, kind, group, targets, created_ms: now, next_ms: now.saturating_add(delay_ms), tries: 0, unlisted: 0, note, joined, info });
        while self.items.len() > MAX_NOTICES {
            self.items.remove(0);
        }
        id
    }

    /// Drops the notices past their week; how many.
    pub fn expire(&mut self, now: u64) -> usize {
        let before = self.items.len();
        self.items.retain(|n| !n.expired(now));
        before - self.items.len()
    }

    /// The notices whose try is due at `now` (the expired are dropped first).
    pub fn due(&mut self, now: u64) -> Vec<Notice> {
        self.expire(now);
        self.items.iter().filter(|n| n.next_ms <= now).cloned().collect()
    }

    /// The soonest time a try is due, if any.
    pub fn next_due(&self) -> Option<u64> {
        self.items.iter().map(|n| n.next_ms).min()
    }

    /// The notice was taken, or is no longer needed.
    pub fn done(&mut self, id: u64) -> bool {
        let before = self.items.len();
        self.items.retain(|n| n.id != id);
        before != self.items.len()
    }

    /// A try failed at `now`: the next waits longer.
    pub fn failed(&mut self, id: u64, now: u64) {
        if let Some(n) = self.items.iter_mut().find(|n| n.id == id) {
            n.tries += 1;
            n.unlisted = 0;
            n.next_ms = now.saturating_add(gap_ms(n.tries));
        }
    }

    /// A try reached the device (a link came up) and it did not answer as a member: the next waits longer as after any failure, and the
    /// tries in a row of this kind are counted. Returns that count.
    pub fn failed_unlisted(&mut self, id: u64, now: u64) -> u32 {
        let Some(n) = self.items.iter_mut().find(|n| n.id == id) else { return 0 };
        n.tries += 1;
        n.unlisted += 1;
        n.next_ms = now.saturating_add(gap_ms(n.tries));
        n.unlisted
    }

    /// Drops every notice of `group` that is not a leave note (the group is gone from this device).
    pub fn forget_group(&mut self, group: &GroupId) {
        self.items.retain(|n| &n.group != group || n.kind == Kind::Leave);
    }

    /// Every device a farewell or a leave note is owed to, with its identity: they must stay reachable for this device's own requests
    /// though they are on no roster.
    pub fn departing(&self) -> Vec<Target> {
        let mut out: Vec<Target> = Vec::new();
        for n in self.items.iter().filter(|n| matches!(n.kind, Kind::Gone | Kind::Leave)) {
            for t in &n.targets {
                if !out.iter().any(|o| o.dev == t.dev) {
                    out.push(t.clone());
                }
            }
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::new_group_id;
    use crate::testutil::*;

    const H: u64 = 3600 * 1000;

    fn target() -> Target {
        Target { dev: key().public(), rid: rid() }
    }

    #[test]
    fn the_waits_grow_and_then_repeat_every_six_hours() {
        let g: Vec<u64> = (0..14).map(gap_ms).collect();
        assert_eq!(g[0], 0);
        assert!(g.windows(2).all(|w| w[0] <= w[1]), "{g:?}");
        assert_eq!(g[9], 3 * H);
        assert_eq!(g[10], 6 * H);
        assert_eq!(g[13], 6 * H);
    }

    #[test]
    fn a_notice_is_tried_with_back_off_for_a_week_and_then_dropped() {
        let mut q = Queue::default();
        let g = new_group_id();
        let start = 1_000_000u64;
        q.add(New { kind: Kind::Gone, group: g, targets: vec![target()], delay_ms: 0, note: None, joined: None, info: None }, start);
        let (mut now, mut tries) = (start, 0u32);
        // Every try fails: the clock jumps from one due time to the next (and to the end of the week, when the next is past it).
        while !q.is_empty() {
            match q.due(now).first() {
                Some(n) => {
                    assert!(now < start + TTL_MS, "no try after the week");
                    tries += 1;
                    let id = n.id;
                    q.failed(id, now);
                }
                None => {
                    if let Some(t) = q.next_due() {
                        now = t.min(start + TTL_MS);
                    }
                }
            }
        }
        // Ten tries in the first four hours, then one every six hours: about 37 in a week.
        assert!((30..=45).contains(&tries), "{tries} tries");
    }

    #[test]
    fn a_notice_still_owed_hours_later_is_due_and_goes_when_taken() {
        let mut q = Queue::default();
        let g = new_group_id();
        let id = q.add(New { kind: Kind::Roster, group: g, targets: vec![target()], delay_ms: 0, note: None, joined: None, info: None }, 0);
        assert_eq!(q.due(0).len(), 1);
        q.failed(id, 0);
        assert!(q.due(1000).is_empty(), "not due again at once");
        // The other device is back five hours later.
        assert_eq!(q.due(5 * H).len(), 1);
        assert!(q.done(id));
        assert!(q.due(100 * H).is_empty());
    }

    #[test]
    fn a_newer_notice_of_the_same_kind_to_the_same_device_replaces_the_older() {
        let mut q = Queue::default();
        let (g, t) = (new_group_id(), target());
        let a = q.add(New { kind: Kind::Roster, group: g, targets: vec![t.clone()], delay_ms: 0, note: None, joined: None, info: None }, 0);
        q.failed(a, 0);
        let b = q.add(New { kind: Kind::Roster, group: g, targets: vec![t.clone()], delay_ms: 0, note: None, joined: None, info: None }, 10);
        assert_ne!(a, b);
        assert_eq!(q.len(), 1);
        assert_eq!(q.items()[0].tries, 0);
        // A different kind or a different group is kept.
        q.add(New { kind: Kind::Key, group: g, targets: vec![t.clone()], delay_ms: 0, note: None, joined: None, info: None }, 10);
        q.add(New { kind: Kind::Roster, group: new_group_id(), targets: vec![t], delay_ms: 0, note: None, joined: None, info: None }, 10);
        assert_eq!(q.len(), 3);
    }

    #[test]
    fn a_delay_holds_the_first_try_back() {
        let mut q = Queue::default();
        q.add(New { kind: Kind::Gone, group: new_group_id(), targets: vec![target()], delay_ms: 600_000, note: None, joined: None, info: None }, 100);
        assert!(q.due(100).is_empty());
        assert!(q.due(600_099).is_empty());
        assert_eq!(q.due(600_100).len(), 1);
    }

    #[test]
    fn the_queue_survives_a_save_and_a_load_and_a_damaged_file_is_an_error() {
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("group-notices.json");
        assert!(Queue::load(&p).unwrap().is_empty(), "a missing file is no notices");
        let me = key();
        let g = new_group_id();
        let mut q = Queue::default();
        q.add(New { kind: Kind::Leave, group: g, targets: vec![target(), target()], delay_ms: 0, note: Some(LeaveNote::sign(&me, g, 3, 5)), joined: None, info: None }, 5);
        q.add(New { kind: Kind::Roster, group: g, targets: vec![target()], delay_ms: 0, note: None, joined: Some(("dev".into(), "Phone".into())), info: None }, 5);
        let id = q.items()[1].id;
        q.failed(id, 9);
        q.save(&p).unwrap();
        let back = Queue::load(&p).unwrap();
        assert_eq!(back, q);
        assert!(back.items()[0].note.as_ref().unwrap().verify());
        std::fs::write(&p, b"{not json").unwrap();
        assert!(Queue::load(&p).is_err());
    }

    #[test]
    fn only_farewells_and_leave_notes_keep_a_device_reachable_and_a_group_forgotten_keeps_its_leave() {
        let mut q = Queue::default();
        let (g, h) = (new_group_id(), new_group_id());
        let (gone, admin, member) = (target(), target(), target());
        q.add(New { kind: Kind::Gone, group: g, targets: vec![gone.clone()], delay_ms: 0, note: None, joined: None, info: None }, 0);
        q.add(New { kind: Kind::Leave, group: g, targets: vec![admin.clone()], delay_ms: 0, note: Some(LeaveNote::sign(&key(), g, 1, 0)), joined: None, info: None }, 0);
        q.add(New { kind: Kind::Key, group: g, targets: vec![member.clone()], delay_ms: 0, note: None, joined: None, info: None }, 0);
        q.add(New { kind: Kind::Roster, group: h, targets: vec![member], delay_ms: 0, note: None, joined: None, info: None }, 0);
        let d = q.departing();
        assert_eq!(d.len(), 2);
        assert!(d.contains(&gone) && d.contains(&admin));
        q.forget_group(&g);
        assert_eq!(q.items().iter().map(|n| n.kind).collect::<Vec<_>>(), vec![Kind::Leave, Kind::Roster]);
    }

    #[test]
    fn tries_that_reached_a_device_that_does_not_list_us_are_counted_in_a_row() {
        let mut q = Queue::default();
        let id = q.add(New { kind: Kind::Gone, group: new_group_id(), targets: vec![target()], delay_ms: 0, note: None, joined: None, info: None }, 0);
        assert_eq!(q.failed_unlisted(id, 0), 1);
        assert_eq!(q.failed_unlisted(id, 5000), 2);
        assert_eq!(q.items()[0].tries, 2);
        assert!(q.due(5000).is_empty(), "the next try waits as after any failure");
        // Any other failure (the device was not reached) starts the count again.
        q.failed(id, 20_000);
        assert_eq!(q.items()[0].unlisted, 0);
        assert_eq!(q.failed_unlisted(id, 30_000), 1);
        assert_eq!(q.failed_unlisted(9999, 0), 0, "an unknown notice counts nothing");
    }
}
