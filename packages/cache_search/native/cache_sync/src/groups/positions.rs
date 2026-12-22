//! Live positions in groups (G8): the location settings, the phone's fixes, the beat task that sends bundles as opportunistic
//! LXMF to a few members each beat, the merge of what arrives, and `group_positions`.
//!
//! The model (record, bundle, table, timing, targets) is in [`cache_groups`]; this file wires it to the engine:
//!
//! - `group_set_location` and `group_pause_all` change what a group may be told (saved in `groups.json` with the rest of the group).
//! - `group_report_position` hands in the phone's latest fix. It is only held: the smart rule (100 m / 30 s, 15-minute heartbeat; a new
//!   Approximate cell) is applied at the device's slot in each beat, so a fix that comes between slots waits for the next one.
//! - One task per engine ([`Inner::beat_loop`]) wakes at each group's slot (hashed, plus or minus 500 ms), builds the bundles from what
//!   this device knows (its own record, then others' by the G4b priority), and
//!   sends each to the targets the beat picked ([`cache_groups::beat::pick_targets_n`]: at most one nearby member, the rest round-robin by
//!   tag, 3 in all). Nothing is kept anywhere but on the devices: the relay only passes packets on.
//! - A bundle that arrives is merged newest-wins ([`cache_groups::bundle::Table::ingest`]) if its sender is on the roster of the group it
//!   names and it decodes; anything else is dropped without an answer. Bundles carry no group-key seal: each travels as an
//!   opportunistic LXMF message encrypted to the one recipient and signed by the sender, and the receiver checks the sender
//!   against the roster. Each record in it is also signed by the member it is about ([`bundle::encode_signed`], 3 to a bundle): a
//!   record passed on by another member is taken only with that signature, checked against the roster, so no member can make up
//!   another's place. Records from an older Cache (unsigned) are taken only from the member they are about, and never passed on.
//! - A member that is no longer on the roster loses its records at once (every roster change reaches [`Inner::positions_sync`]).
//! - The newest record of each member is saved in `groups/<id>/positions.json` (at most once a minute, and when the engine closes) and
//!   put back at start: after a restart a member is shown as live while its record is under 30 minutes old, and as last known after.
//!   A group's own sharing state (on, precision, paused until) is saved with the group in `groups.json`.

use super::*;
use cache_groups::beat::{self, congestion, Beat, Inputs, LinkClass};
use cache_groups::bundle::{self, member_tag, Header, MemberTag, Table, MAX_AGE_S};
use cache_groups::position::{accuracy_class, accuracy_m, approx_floor_class, rel_time, unix_time, Fix, Position, SenderState};
use cache_store::keys::SecretKey;
use std::sync::atomic::AtomicU64;

/// Holds the prior fix across the app's fifteen-minute refresh and the next normal beat.
pub(super) const FIX_MAX_AGE_S: u64 = 20 * 60;
const PLACE_FIX_MAX_AGE_S: u64 = 10 * 60;

/// How long after a member joined this device sends its own place again (ms): the new member polls for the answer every 3 s, so it holds
/// the group well before this.
const NEW_MEMBER_BEAT_MS: u64 = 8_000;

/// How often at most a group's table is written to `positions.json`.
const POSITIONS_SAVE_MS: u64 = 60 * 1000;

/// `positions.json`: each record as hex of the member tag (4 bytes), the record as it came (14 bytes) and its member's signature (64
/// bytes, see [`bundle::record_signed_by`]) when it is held with one.
#[derive(Serialize, Deserialize)]
struct SavedPositions {
    records: Vec<String>,
}

/// What a beat goes by ([`Inner::beat_snap`]).
struct BeatSnap {
    off_generation: u64,
    share: ShareState,
    precision: Precision,
    background: bool,
    others: Vec<(MemberTag, [u8; 64])>,
    n: usize,
    version: u64,
    epoch: u32,
}

/// What this device holds of every group's positions, and the settings the beat task reads.
#[derive(Default)]
pub(super) struct Positions {
    groups: Mutex<HashMap<GroupId, PosGroup>>,
    /// Incremented under the saved settings lock each time Groups turns off. A prepared send keeps the generation it was built in.
    off_generation: AtomicU64,
    /// The phone's latest fix and when it was taken (Unix ms).
    fix: Mutex<Option<(Fix, u64)>>,
    /// The latest fix taken while Cache was open: what a group that was not given sharing while Cache is closed is told.
    fg: Mutex<Option<(Fix, u64)>>,
    /// Counts up whenever what `group_positions` would say changes (the app polls it in `status`).
    rev: AtomicU64,
    /// How many held records are past the 30 minutes and pauses past their end (see [`Inner::positions_deadlines`]): when it changes,
    /// `rev` counts up, so time passing alone (live to last known, a pause that ran out) is seen too.
    deadlines: AtomicU64,
    /// Tests only: a fixed beat length (ms) and a fan-out, instead of `R(N)` and 3. Zero is "not set".
    beat_ms: AtomicU64,
    fanout: AtomicU64,
    /// The beat task waits on this between slots; a setting or a test hook wakes it.
    wake: tokio::sync::Notify,
    /// Bundles handed to the network, bundles the network took, bundles opened and merged, bundles dropped (unknown group or sender,
    /// or not a bundle).
    sent: AtomicU64,
    delivered: AtomicU64,
    received: AtomicU64,
    dropped: AtomicU64,
    /// Beats run (of any group).
    beats: AtomicU64,
}

struct PosGroup {
    table: Table,
    beat: Beat,
    /// When the next beat of this group is due (Unix ms, jitter included); zero is "work it out".
    next_ms: u64,
    /// The slot time (Unix ms) the last beat was for, so the next one is the slot after it.
    base_ms: u64,
    /// A background fix arrived during an Android wake window.
    expedite: bool,
    /// The sharing policy observed by the scheduler, including time-limited pauses.
    policy: (ShareState, Precision),
    /// The table changed since it was last saved to `positions.json`, and when that was (Unix ms).
    dirty: bool,
    saved_ms: u64,
}

impl Positions {
    pub(super) fn rev(&self) -> u64 {
        self.rev.load(Ordering::Relaxed)
    }

    fn bump(&self) {
        self.rev.fetch_add(1, Ordering::Relaxed);
    }

    /// A group is gone from this device: its positions with it.
    /// The fix a group is told: the latest, or for a group given sharing only while Cache is open, the latest taken while it was.
    fn fix_for(&self, background: bool) -> Option<(Fix, u64)> {
        if background {
            *self.fix.lock().unwrap()
        } else {
            *self.fg.lock().unwrap()
        }
    }

    pub(super) fn forget(&self, gid: &GroupId) {
        if self.groups.lock().unwrap().remove(gid).is_some() {
            self.bump();
        }
    }
}

fn degrees(e7: i32) -> f64 {
    f64::from(e7) / 1e7
}

fn e7(deg: f64) -> i32 {
    (deg * 1e7).round() as i32
}

fn precision_name(p: Precision) -> &'static str {
    match p {
        Precision::Exact => "exact",
        Precision::Approx => "approx",
    }
}

/// Older peers still receive signed v2 records. They can hide a superseded fix using a coordinate-free
/// notice when a coarsened reading has the same old fix time. They resume on the next genuinely newer fix.
fn position_payloads(header: &Header, signed: Vec<(bundle::Record, bundle::RecordSig)>, own: MemberTag, key: &SecretKey, gid: &GroupId, legacy_hides_exact: bool) -> Vec<Vec<u8>> {
    let (mut legacy, ordered): (Vec<_>, Vec<_>) = signed.into_iter().partition(|(r, _)| r.pos.order == 0);
    if let Some((r, _)) = ordered.iter().find(|(r, _)| r.tag == own) {
        let mut r = *r;
        let notice_time = rel_time(r.pos.order / 1000).expect("order is derived from a valid position time");
        r.pos.order = 0;
        match r.pos.state {
            SenderState::Off | SenderState::Paused => r.pos.t = notice_time,
            SenderState::Sharing if legacy_hides_exact => r.pos = Position::off(notice_time),
            SenderState::Sharing => {}
        }
        legacy.insert(0, (r, bundle::sign_record(key, gid, &r)));
    }
    let mut payloads: Vec<_> = ordered.chunks(bundle::MAX_ORDERED_RECORDS).filter_map(|records| bundle::encode_ordered(header, records).ok()).collect();
    payloads.extend(bundle::encode_signed(header, &legacy));
    payloads
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_legacy_receiver_can_hide_the_exact_pin_and_accept_the_next_fresh_fix() {
        let key = SecretKey::generate();
        let own = member_tag(&key.public());
        let gid = [7; 16];
        let header = Header { flags: 0, group: cache_groups::tag(&gid), roster_version: 1, epoch: 0 };
        let t = 100;
        let original = Position::sharing(436_123_000, -1_162_070_000, t, 3, Precision::Exact);
        let mut approx = Position::sharing(436_087_500, -1_162_110_000, t, 10, Precision::Approx);
        approx.order = unix_time(t + 1) * 1000 + 1;
        let payloads = |p, hides_exact| {
            let r = bundle::Record { tag: own, pos: p };
            position_payloads(&header, vec![(r, bundle::sign_record(&key, &gid, &r))], own, &key, &gid, hides_exact)
        };
        let read_legacy = |bytes: &[u8]| {
            assert_eq!(bytes[0] >> 4, bundle::SIGNED_VERSION);
            let r = bundle::decode_any(bytes).unwrap().1[0];
            assert!(bundle::record_signed_by(&key.public(), &gid, &r.0, &r.1.unwrap()));
            r.0
        };
        let initial = read_legacy(&payloads(original, false)[0]);
        let changed = payloads(approx, true);
        let hide = read_legacy(&changed[1]);
        assert!(hide.pos.t > initial.pos.t && hide.pos.fix().is_none());
        assert_eq!(read_legacy(&payloads(approx, false)[1]).pos.fix(), approx.fix());
        let new = bundle::decode_any(&changed[0]).unwrap().1[0];
        assert_eq!(new.0.pos, approx);
        assert!(bundle::record_signed_by(&key.public(), &gid, &new.0, &new.1.unwrap()));
        let mut tampered = new.0;
        tampered.pos.order += 1;
        assert!(!bundle::record_signed_by(&key.public(), &gid, &tampered, &new.1.unwrap()));
        let mut reader = Table::new([0; 4], [own, [0; 4]]);
        let now = unix_time(t + 2);
        for r in [initial, hide, new.0] {
            assert_eq!(reader.ingest(&[r], now), 1);
        }
        assert_eq!(reader.ingest(&[initial, hide], now), 0);
        let fresh = read_legacy(&payloads(Position { order: 0, t: t + 2, ..approx }, false)[0]);
        assert!(fresh.pos.t > hide.pos.t && fresh.pos.fix().is_some());
        assert_eq!(reader.ingest(&[fresh], now), 1);
    }
}

impl Inner {
    /// The roster of every group, as the position tables see it: a table for a new group, the members of a changed roster (a member
    /// that went loses its records at once), and none for a group that is gone. Called whenever the rosters change.
    pub(super) fn positions_sync(&self) {
        let me = member_tag(&self.device.public());
        let s = self.groups.saved.lock().unwrap();
        let mut pg = self.groups.pos.groups.lock().unwrap();
        let before = pg.len();
        pg.retain(|id, _| s.get(id).is_some());
        let mut changed = pg.len() != before;
        for g in &s.groups {
            let members = g.chain.head().members.iter().map(|m| m.dev);
            match pg.get_mut(&g.id()) {
                Some(p) => {
                    let held = p.table.known().count();
                    let before: HashSet<_> = p.table.others().iter().filter_map(|tag| p.table.member_key(tag).copied()).collect();
                    p.table.set_members(members);
                    // A new member is owed this device's own record as it is now (an Off said before it came, too).
                    let mut joined = false;
                    for t in p.table.others() {
                        if p.table.member_key(&t).is_some_and(|dev| !before.contains(dev)) {
                            p.beat.owe(t);
                            joined = true;
                        }
                    }
                    if joined {
                        // Replay the current record, including its order, once the new member has taken the group.
                        p.next_ms = self.code_now() + NEW_MEMBER_BEAT_MS;
                    } else {
                        // The number of members changes the beat length, so the next beat is worked out again.
                        p.next_ms = 0;
                    }
                    if p.table.known().count() != held {
                        changed = true;
                        p.dirty = true;
                    }
                }
                None => {
                    let seed = beat::slot_offset_ms(&g.id(), &self.device.public(), 1 << 40);
                    let mut table = Table::new(me, []);
                    table.set_members(members);
                    // Every record is passed on with its member's own signature (and only then): see `positions_take`.
                    table.set_signed(true);
                    // What was last known before a restart comes back (as last known: the 30-minute rule is applied when it is read).
                    let back = self.positions_load(g, &mut table);
                    changed |= back > 0;
                    let now = self.code_now();
                    let policy = (s.share_state_for(g, now / 1000), g.location.precision);
                    pg.insert(g.id(), PosGroup { table, beat: Beat::restored(seed, now / 1000), next_ms: 0, base_ms: 0, expedite: false, policy, dirty: false, saved_ms: now });
                }
            }
        }
        drop(pg);
        drop(s);
        if changed {
            self.groups.pos.bump();
        }
        self.groups.pos.wake.notify_one();
    }

    /// `<sync dir>/groups/<id>/positions.json`: the last known place of each member, so a restart does not forget them.
    fn positions_file(&self, gid: &GroupId) -> Option<PathBuf> {
        self.groups.file.parent().map(|d| d.join("groups").join(hex(gid)).join("positions.json"))
    }

    /// Puts the saved positions of a group into `table`; how many came back. A file that is missing or does not read is no positions
    /// (it is only a cache of what members said, and the next bundles rebuild it). Only a record saved with its member's signature, which
    /// still checks against that member's key in the roster, comes back (with the signature, so it is passed on as before): one saved
    /// without (by an older Cache, which took records passed on unsigned, so one could have been made up by the member that passed it on)
    /// is not shown as live, paused or off from what was saved; the member's next record brings it back.
    fn positions_load(&self, g: &GroupState, table: &mut Table) -> usize {
        let gid = g.id();
        let Some(file) = self.positions_file(&gid) else { return 0 };
        const PLAIN: usize = 4 + cache_groups::position::POSITION_LEN;
        let Ok(bytes) = std::fs::read(&file) else { return 0 };
        let Ok(saved) = serde_json::from_slice::<SavedPositions>(&bytes) else { return 0 };
        let records: Vec<bundle::MaybeSigned> = saved
            .records
            .iter()
            .filter_map(|h| {
                let raw = data_encoding::HEXLOWER.decode(h.as_bytes()).ok()?;
                let sig_at = raw.len().checked_sub(64)?;
                let mut pos = Position::from_bytes(raw.get(4..PLAIN)?.try_into().ok()?).ok()?;
                match sig_at {
                    PLAIN => {}
                    n if n == PLAIN + bundle::ORDER_LEN => pos.order = u64::from_be_bytes(raw[PLAIN..n].try_into().ok()?),
                    _ => return None,
                }
                let r = bundle::Record { tag: raw[..4].try_into().ok()?, pos };
                let sig: bundle::RecordSig = raw[sig_at..].try_into().ok()?;
                bundle::record_signed_by(table.member_key(&r.tag)?, &gid, &r, &sig).then_some((r, Some(sig)))
            })
            .collect();
        table.restore_signed(&records, self.code_now() / 1000)
    }

    /// Saves the tables that changed (at most once a minute for each, through a temporary file and a rename), or every changed one now
    /// (`force`: the engine is closing).
    pub(crate) fn positions_flush(&self, force: bool) {
        let now = self.code_now();
        let mut todo: Vec<(GroupId, SavedPositions)> = Vec::new();
        {
            let mut pg = self.groups.pos.groups.lock().unwrap();
            for (id, p) in pg.iter_mut() {
                if !p.dirty || (!force && now.saturating_sub(p.saved_ms) < POSITIONS_SAVE_MS) {
                    continue;
                }
                p.dirty = false;
                p.saved_ms = now;
                let records = p
                    .table
                    .records_signed()
                    .iter()
                    .map(|(r, sig)| {
                        let order = if r.pos.order == 0 { String::new() } else { data_encoding::HEXLOWER.encode(&r.pos.order.to_be_bytes()) };
                        format!("{}{}{}{}", data_encoding::HEXLOWER.encode(&r.tag), data_encoding::HEXLOWER.encode(&r.pos.to_bytes()), order, sig.map(|s| data_encoding::HEXLOWER.encode(&s)).unwrap_or_default())
                    })
                    .collect();
                todo.push((*id, SavedPositions { records }));
            }
        }
        for (id, saved) in todo {
            let Some(file) = self.positions_file(&id) else { continue };
            // A group that is gone is not written back.
            if self.groups.saved.lock().unwrap().get(&id).is_none() {
                continue;
            }
            let write = || -> std::io::Result<()> {
                if let Some(d) = file.parent() {
                    std::fs::create_dir_all(d)?;
                }
                let tmp = file.with_extension("tmp");
                std::fs::write(&tmp, serde_json::to_vec(&saved).map_err(std::io::Error::other)?)?;
                std::fs::rename(&tmp, &file)
            };
            if let Err(e) = write() {
                self.note(format!("Could not save the positions of a group: {e}"));
                if let Some(p) = self.groups.pos.groups.lock().unwrap().get_mut(&id) {
                    p.dirty = true;
                }
            }
        }
    }

    /// The beat length of a group of `n` members, in ms.
    fn beat_len(&self, n: usize) -> u64 {
        match self.groups.pos.beat_ms.load(Ordering::Relaxed) {
            0 => beat::beat_len_ms(n, congestion(LinkClass::Normal, 0.0)),
            fixed => fixed,
        }
    }

    /// The task that sends every group's beat at its slot. Ends with the engine.
    pub(crate) async fn beat_loop(self: Arc<Self>) {
        loop {
            if self.stop.load(Ordering::Relaxed) {
                return;
            }
            let now = self.code_now();
            let due = self.positions_due(now);
            let d = self.positions_deadlines(now / 1000);
            if self.groups.pos.deadlines.swap(d, Ordering::Relaxed) != d {
                self.groups.pos.bump();
            }
            self.positions_flush(false);
            for (gid, expedited) in due {
                self.run_beat(gid, now, expedited).await;
            }
            let wait = self.positions_wait(self.code_now());
            tokio::select! {
                _ = tokio::time::sleep(std::time::Duration::from_millis(wait)) => {}
                _ = self.groups.pos.wake.notified() => {}
            }
        }
    }

    /// What time alone changes in what `group_positions` says, counted at `now` (Unix seconds): the records held that are 30 minutes old
    /// or more (live becomes last known), the paused records whose pause ran out, and this device's groups paused now.
    fn positions_deadlines(&self, now: u64) -> u64 {
        let mut n: u64 = 0;
        {
            let pg = self.groups.pos.groups.lock().unwrap();
            for p in pg.values() {
                for (_, pos) in p.table.known() {
                    if now.saturating_sub(unix_time(pos.t)) >= MAX_AGE_S {
                        n += 1;
                    }
                    if pos.pause_until().is_some_and(|u| u <= now) {
                        n += 1 << 20;
                    }
                }
            }
        }
        let s = self.groups.saved.lock().unwrap();
        n + ((s.groups.iter().filter(|g| matches!(s.share_state_for(g, now), ShareState::Paused { .. })).count() as u64) << 40)
    }

    /// The next beat of a group: the next slot after `base` (and after `now`), moved by a fresh jitter. Returns (slot, send time).
    fn schedule(&self, gid: &GroupId, n: usize, now_ms: u64, base: u64) -> (u64, u64) {
        let r = self.beat_len(n);
        let slot = beat::slot_offset_ms(gid, &self.device.public(), r);
        let slot_ms = beat::next_send_ms(now_ms.max(base.saturating_add(1)), slot, r, 0);
        (slot_ms, slot_ms.saturating_add_signed(beat::jitter_ms(rand::random())))
    }

    /// The groups whose beat is due at `now_ms`; groups with no time set get one.
    fn positions_due(&self, now_ms: u64) -> Vec<(GroupId, bool)> {
        let saved = self.groups.saved.lock().unwrap();
        let groups: HashMap<_, _> = saved.groups.iter().map(|g| {
            let id = g.id();
            (id, (g.chain.head().members.len(), (saved.share_state_for(g, now_ms / 1000), g.location.precision)))
        }).collect();
        drop(saved);
        let mut pg = self.groups.pos.groups.lock().unwrap();
        let mut due = Vec::new();
        for (id, p) in pg.iter_mut() {
            let Some(&(members, policy)) = groups.get(id) else { continue };
            if p.next_ms == 0 {
                // Worked out again (a new group, a changed roster, a test hook): from now, not from the slot last run.
                let (base, next) = self.schedule(id, members, now_ms, 0);
                (p.base_ms, p.next_ms) = (base, next);
            }
            let expedited = std::mem::take(&mut p.expedite);
            let changed = std::mem::replace(&mut p.policy, policy) != policy;
            if expedited || changed || p.next_ms <= now_ms {
                due.push((*id, expedited));
            }
        }
        due
    }

    /// Milliseconds to sleep: until the nearest beat, never less than 20 or more than 500 (a changed setting is seen within that).
    fn positions_wait(&self, now_ms: u64) -> u64 {
        let pg = self.groups.pos.groups.lock().unwrap();
        pg.values().filter(|p| p.next_ms != 0).map(|p| p.next_ms.saturating_sub(now_ms)).min().unwrap_or(500).clamp(20, 500)
    }

    /// What a beat of `gid` at `now` (Unix seconds) goes by: the choice, the precision and the members, read now.
    fn beat_snap(&self, gid: &GroupId, now: u64) -> Option<BeatSnap> {
        let me = self.device.public();
        let s = self.groups.saved.lock().unwrap();
        let g = s.get(gid)?;
        let head = g.chain.head();
        Some(BeatSnap {
            off_generation: self.groups.pos.off_generation.load(Ordering::Relaxed),
            share: s.share_state_for(g, now),
            precision: g.location.precision,
            background: g.location.background,
            others: head.members.iter().filter(|m| m.dev != me).map(|m| (member_tag(&m.dev), m.rid)).collect(),
            n: head.members.len(),
            version: head.version,
            epoch: head.epoch,
        })
    }

    /// One beat of one group at `now_ms`: what the beat decides to send (see [`cache_groups::beat::Beat::run`]), sent.
    async fn run_beat(self: &Arc<Self>, gid: GroupId, now_ms: u64, expedited: bool) {
        self.groups.pos.beats.fetch_add(1, Ordering::Relaxed);
        let now = now_ms / 1000;
        let me = self.device.public();
        let Some(snap) = self.beat_snap(&gid, now) else { return };
        // Members one hop away, so one target of the beat can be near.
        let mut one_hop: Vec<MemberTag> = Vec::new();
        if snap.share != ShareState::Off || self.groups.pos.groups.lock().unwrap().get(&gid).is_some_and(|p| p.table.has_news()) {
            // A look at the routing table, never waited on for long: the beat does not stop for it.
            let look = async {
                for (tag, rid) in &snap.others {
                    if self.net.group_hops(*rid).await.is_some_and(|h| h <= 1) {
                        one_hop.push(*tag);
                    }
                }
            };
            let _ = tokio::time::timeout(std::time::Duration::from_millis(500), look).await;
        }
        #[cfg(feature = "test-hooks")]
        if let Some(ms) = std::fs::read_to_string(self.dir.join("group-beat-delay")).ok().and_then(|m| m.trim().parse::<u64>().ok()) {
            // Test hook: the beat waits here (as for a slow route lookup) and says so.
            let _ = std::fs::write(self.dir.join("group-beat-waiting"), "");
            tokio::time::sleep(std::time::Duration::from_millis(ms)).await;
        }
        // Taken again after the lookup (which waits): what is sent follows the choice, the precision and the members as they are now,
        // never as they were before it.
        let Some(snap) = self.beat_snap(&gid, now) else { return };
        #[cfg(feature = "test-hooks")]
        if let Some(ms) = std::fs::read_to_string(self.dir.join("group-beat-assemble-delay")).ok().and_then(|m| m.trim().parse::<u64>().ok()) {
            // Test hook: the beat waits here, between reading the members and making its bundles, and says so.
            let _ = std::fs::write(self.dir.join("group-beat-assemble-waiting"), "");
            tokio::time::sleep(std::time::Duration::from_millis(ms)).await;
        }
        let fix = self.groups.pos.fix_for(snap.background).filter(|(_, t)| now_ms.saturating_sub(*t) <= FIX_MAX_AGE_S * 1000).map(|(mut f, t)| {
            if snap.precision == Precision::Approx {
                // The cell is about 1.6 km across: no better accuracy is claimed.
                f.accuracy = f.accuracy.max(approx_floor_class());
            }
            (f, t / 1000)
        });
        let before;
        let attempted;
        let sigs: HashMap<MemberTag, bundle::RecordSig>;
        let out = {
            let mut pg = self.groups.pos.groups.lock().unwrap();
            let Some(p) = pg.get_mut(&gid) else { return };
            if p.next_ms <= now_ms {
                (p.base_ms, p.next_ms) = self.schedule(&gid, snap.n, now_ms, p.base_ms);
            }
            p.beat.max_fanout = match self.groups.pos.fanout.load(Ordering::Relaxed) {
                0 => beat::MAX_FANOUT,
                f => f as usize,
            };
            before = p.beat.last;
            let inputs = Inputs { share: snap.share, fix, precision: snap.precision, one_hop: &one_hop, pick: rand::random(), now, early_heartbeat: expedited && snap.background };
            let out = p.beat.run(&mut p.table, &inputs);
            attempted = p.beat.last;
            sigs = out.iter().flat_map(|(_, rs)| rs.iter()).filter_map(|r| p.table.sig(&r.tag).map(|s| (r.tag, s))).collect();
            out
        };
        let header = Header { flags: 0, group: cache_groups::tag(&gid), roster_version: snap.version as u32, epoch: snap.epoch as u16 };
        let me_tag = member_tag(&me);
        let mut carried_own = false;
        let mut sends = Vec::new();
        for (tag, records) in out {
            let Some((_, rid)) = snap.others.iter().find(|(t, _)| *t == tag) else {
                // A member the beat picked that the members read before it do not list yet (added in between): a notice that sharing
                // is off or paused stays owed to it, for the next beat.
                if snap.share != ShareState::Sharing && records.iter().any(|r| r.tag == me_tag) {
                    if let Some(p) = self.groups.pos.groups.lock().unwrap().get_mut(&gid) {
                        p.beat.owe(tag);
                    }
                }
                continue;
            };
            // Each record goes with the signature of the member it is about: this device signs its own; the others' came with theirs
            // (the table passes on no record without one).
            let signed: Vec<(bundle::Record, bundle::RecordSig)> = records
                .iter()
                .filter_map(|r| if r.tag == me_tag { Some((*r, bundle::sign_record(&self.device, &gid, r))) } else { sigs.get(&r.tag).map(|s| (*r, *s)) })
                .collect();
            if signed.is_empty() {
                continue;
            }
            let payloads = position_payloads(&header, signed, me_tag, &self.device, &gid, attempted.is_some_and(|l| l.legacy_hides_exact));
            carried_own |= records.iter().any(|r| r.tag == me_tag);
            self.groups.pos.sent.fetch_add(payloads.len() as u64, Ordering::Relaxed);
            let (inner, rid) = (self.clone(), *rid);
            let (share, precision, background) = (snap.share, snap.precision, snap.background);
            let off_generation = snap.off_generation;
            // A notice that sharing is off or paused, for this member: it stays owed until the network takes it.
            let notice = records.iter().any(|r| r.tag == me_tag
                && (r.pos.state != SenderState::Sharing || r.pos.order != 0
                    || before.is_some_and(|l| l.state != r.pos.state || l.precision != r.pos.precision)));
            sends.push(self.runtime.spawn(async move {
                // Checked just before it goes, and again at the moment each try goes out (one after a route was found too): the choice, the
                // precision and the recipient are still those it was made for.
                let i2 = inner.clone();
                let check: Arc<dyn Fn() -> bool + Send + Sync> = Arc::new(move || {
                    i2.beat_snap(&gid, now).is_some_and(|s| {
                        s.off_generation == off_generation && s.share == share && s.precision == precision && s.background == background && s.others.contains(&(tag, rid))
                    })
                });
                let still = check();
                // Test hook: while this file names a device, the network takes no beat for it.
                #[cfg(feature = "test-hooks")]
                let still = still
                    && std::fs::read_to_string(inner.dir.join("group-beat-drop")).ok().and_then(|s| s.trim().parse::<PublicKey>().ok()).is_none_or(|d| member_tag(&d) != tag);
#[cfg(feature = "test-hooks")]
                if let Some(ms) = std::fs::read_to_string(inner.dir.join("group-send-delay")).ok().and_then(|m| m.trim().parse::<u64>().ok()) {
                    // Test hook: the send is held here, after it was checked and before it goes (as while a link comes up), and says so.
                    let _ = std::fs::write(inner.dir.join("group-send-waiting"), "");
                    tokio::time::sleep(std::time::Duration::from_millis(ms)).await;
                }
                let mut ok = still;
                if still {
                    for plain in payloads {
                        let sent = inner.net.group_send_checked(rid, plain, check.clone()).await.is_ok();
                        ok &= sent;
                        if sent {
                            inner.groups.pos.delivered.fetch_add(1, Ordering::Relaxed);
                        }
                    }
                }
                if !ok && notice {
                    if let Some(p) = inner.groups.pos.groups.lock().unwrap().get_mut(&gid) {
                        p.beat.owe(tag);
                    }
                }
                ok
            }));
        }
        if carried_own {
            // Nothing is acknowledged by the members, only handed to the network (a receipt per packet): if no target took the own
            // record (the packet was lost, no path yet), it is due again at the next beat instead of waiting for the heartbeat.
            let inner = self.clone();
            self.runtime.spawn(async move {
                let mut any = false;
                for s in sends {
                    any |= s.await.unwrap_or(false);
                }
                if !any {
                    if let Some(p) = inner.groups.pos.groups.lock().unwrap().get_mut(&gid) {
                        if p.beat.last == attempted {
                            p.beat.last = before;
                        }
                    }
                }
            });
        }
    }

    /// A bundle from `sender` (a member, proved by the LXMF signature and the roster the node checks) arrived (as an LXMF message
    /// encrypted to this device): decoded and merged into the group's table if it names a group this device is in. Anything that
    /// does not decode is dropped without a word.
    pub(super) fn positions_take(&self, sender: &PublicKey, payload: &[u8]) {
        let pos = &self.groups.pos;
        let Ok(header) = bundle::peek_header(payload) else { return };
        let s = self.groups.saved.lock().unwrap();
        let Some(g) = s.groups.iter().find(|g| cache_groups::tag(&g.id()) == header.group && g.chain.head().member(sender).is_some()) else {
            pos.dropped.fetch_add(1, Ordering::Relaxed);
            return;
        };
        let gid = g.id();
        let Ok((_, records)) = bundle::decode_any(payload) else {
            pos.dropped.fetch_add(1, Ordering::Relaxed);
            return;
        };
        let tag = member_tag(sender);
        // A record is taken from the member it is about (the sender, proved by the LXMF signature), or passed on by another member when it
        // carries the signature of the member it is about, checked against that member's key in the roster. A record passed on without
        // one (an older Cache passes records on unsigned), or with one that does not check, is dropped: the member passing it on could
        // have made it up. A record from its own member with a signature that does not check is dropped too, so it is never passed on.
        let mut pg = pos.groups.lock().unwrap();
        let Some(p) = pg.get_mut(&gid) else { return };
        let records: Vec<_> = records.into_iter().filter(|(r, sig)| {
            let Some(dev) = p.table.member_key(&r.tag) else { return false };
            g.chain.head().member(dev).is_some() && match sig {
                Some(sig) => bundle::record_signed_by(dev, &gid, r, sig),
                None => sender == dev,
            }
        }).collect();
        pos.received.fetch_add(1, Ordering::Relaxed);
        // The first word from a member, or the first after 30 minutes or more of silence (it was away, and may have missed a change: an
        // Off said to a few members, a pause): it is owed this device's own record as it is now.
        let now_s = self.code_now() / 1000;
        let back = p.table.get(&tag).is_none_or(|pos| now_s.saturating_sub(unix_time(pos.t)) >= MAX_AGE_S);
        if p.table.ingest_signed(&records, self.code_now() / 1000) > 0 {
            pos.bump();
            p.dirty = true;
            if back && p.table.get(&tag).is_some_and(|pos| now_s.saturating_sub(unix_time(pos.t)) < MAX_AGE_S) {
                p.beat.owe(tag);
            }
        }
    }
}

// ---- calls ----

fn opt_u64(args: &Value, key: &str) -> Result<Option<Option<u64>>> {
    match args.get(key) {
        None => Ok(None),
        Some(Value::Null) => Ok(Some(None)),
        Some(v) => Ok(Some(Some(v.as_u64().ok_or_else(|| anyhow!("{key} must be a time in Unix seconds, or null"))?))),
    }
}

/// A pause end that is zero (or in the past) is no pause.
fn pause_end(u: Option<u64>, now: u64) -> Option<u64> {
    u.filter(|&u| u > now)
}

/// `group_set_location{group, on?, precision?, paused_until?, background?}`: what this device shares with one group. What is left out
/// stays as it was; `paused_until` is a time in Unix seconds (`u64::MAX`: until turned back on) or `null` to end a pause; `background`
/// is whether the group is also told where the phone is while Cache is closed (the person's choice for this group; off until chosen,
/// so only fixes reported while Cache is open reach it). A group starts off, with Approximate precision.
pub(super) fn set_location(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    let gid = group_arg(args)?;
    let on = match args.get("on") {
        None => None,
        Some(v) => Some(v.as_bool().ok_or_else(|| anyhow!("on must be true or false"))?),
    };
    let precision = match args.get("precision").map(|v| v.as_str()) {
        None => None,
        Some(Some("exact")) => Some(Precision::Exact),
        Some(Some("approx")) => Some(Precision::Approx),
        Some(_) => bail!("precision must be \"exact\" or \"approx\""),
    };
    let paused = opt_u64(args, "paused_until")?;
    let only_if_paused = match args.get("only_if_paused") {
        Some(value) => value.as_bool().ok_or_else(|| anyhow!("only_if_paused must be true or false"))?,
        None => false,
    };
    let background = match args.get("background") {
        None => None,
        Some(v) => Some(v.as_bool().ok_or_else(|| anyhow!("background must be true or false"))?),
    };
    let now = inner.code_now() / 1000;
    {
        let mut s = inner.groups.saved.lock().unwrap();
        // Compare under the same lock as the write. Another client may have stopped
        // sharing since the caller last listed the groups.
        if only_if_paused && !matches!(s.share_state(&gid, now), ShareState::Paused { .. }) {
            drop(s);
            return Ok(list_one(inner, &gid));
        }
        let g = s.get_mut(&gid).ok_or_else(|| anyhow!("no such group"))?;
        if let Some(on) = on {
            g.location.on = on;
        }
        if let Some(p) = precision {
            g.location.precision = p;
        }
        if let Some(p) = paused {
            g.location.paused_until = pause_end(p, now);
        }
        if let Some(b) = background {
            g.location.background = b;
        }
        inner.groups.save(&s)?;
    }
    inner.place_unshared();
    inner.groups.pos.bump();
    inner.groups.pos.wake.notify_one();
    Ok(list_one(inner, &gid))
}

/// `group_pause_all{paused_until}`: pauses every group at once (the later end counts, see [`Saved::share_state`]); `null` ends it.
pub(super) fn pause_all(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    let paused = opt_u64(args, "paused_until")?.ok_or_else(|| anyhow!("paused_until is required (a time in Unix seconds, or null)"))?;
    let now = inner.code_now() / 1000;
    {
        let mut s = inner.groups.saved.lock().unwrap();
        s.paused_until = pause_end(paused, now);
        inner.groups.save(&s)?;
    }
    inner.place_unshared();
    inner.groups.pos.bump();
    inner.groups.pos.wake.notify_one();
    Ok(json!({"ok": true, "paused_until": s_paused(inner, now)}))
}

fn s_paused(inner: &Arc<Inner>, now: u64) -> Option<u64> {
    inner.groups.saved.lock().unwrap().paused_until.filter(|&u| u > now)
}

/// What a group's location setting is now, as `groups` lists it.
fn list_one(inner: &Arc<Inner>, gid: &GroupId) -> Value {
    let now = inner.code_now() / 1000;
    let s = inner.groups.saved.lock().unwrap();
    let (state, until) = match s.share_state(gid, now) {
        ShareState::Sharing => ("sharing", None),
        ShareState::Paused { until } => ("paused", Some(until)),
        ShareState::Off => ("off", None),
    };
    let precision = s.get(gid).map(|g| precision_name(g.location.precision)).unwrap_or("approx");
    let background = s.get(gid).is_some_and(|g| g.location.background);
    json!({"ok": true, "group": hex(gid), "location": {"state": state, "precision": precision, "paused_until": until, "background": background}})
}

/// `group_report_position{lat, lon, acc, t?, moving?, background?}`: the phone's latest fix (degrees, accuracy in metres, `t` in Unix ms;
/// now if left out; `background: true` when Cache is closed and the fix came from the background location service). A background fix
/// is shared only with the groups that were given sharing while Cache is closed. With Groups turned off the fix is not taken at all
/// (`{ok, ignored: "groups_off"}`). It is only held here: the beat decides at the device's slot whether it changes the position this device shares, and
/// snaps it first when a group is Approximate. Android can request `send_now` for a background fix during its short wake window.
/// Those groups run the same beat immediately, including the usual movement, heartbeat and permission checks.
pub(super) fn report_position(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    let num = |k: &str| args.get(k).and_then(|v| v.as_f64()).filter(|v| v.is_finite()).ok_or_else(|| anyhow!("{k} is required (a number)"));
    let (lat, lon) = (num("lat")?, num("lon")?);
    if !(-90.0..=90.0).contains(&lat) || !(-180.0..=180.0).contains(&lon) {
        bail!("that is not a place on Earth");
    }
    let acc = args.get("acc").and_then(|v| v.as_f64()).unwrap_or(0.0);
    let background = args.get("background").and_then(|v| v.as_bool()).unwrap_or(false);
    let send_now = background && args.get("send_now").and_then(|v| v.as_bool()).unwrap_or(false);
    let now = inner.code_now();
    // A time in the future is taken as now.
    let t = args.get("t").and_then(|v| v.as_u64()).unwrap_or(now).min(now);
    let fix = Some((Fix { lat: e7(lat), lon: e7(lon), accuracy: accuracy_class(acc) }, t));
    {
        let settings = inner.groups.saved.lock().unwrap();
        if settings.sharing_off() {
            return Ok(json!({"ok": true, "ignored": "groups_off"}));
        }
        *inner.groups.pos.fix.lock().unwrap() = fix;
        if !background {
            *inner.groups.pos.fg.lock().unwrap() = fix;
        }
        if send_now {
            let mut groups = inner.groups.pos.groups.lock().unwrap();
            for (id, group) in groups.iter_mut() {
                if settings.get(id).is_some_and(|g| g.location.background)
                    && settings.share_state(id, now / 1000) == ShareState::Sharing
                {
                    group.expedite = true;
                }
            }
        }
    }
    if send_now {
        inner.groups.pos.wake.notify_one();
    }
    inner.groups.pos.bump();
    // Location events (arrived, landed, stops) for the groups this device is sharing with; the dwell is measured by when the fix was
    // taken, so a heartbeat that resends the last fix does not make a stay longer, and a fix too old to be shown makes no event.
    if now.saturating_sub(t) <= PLACE_FIX_MAX_AGE_S * 1000 {
        inner.place_feed(lat, lon, acc, background, t / 1000);
    }
    Ok(json!({"ok": true}))
}

/// `group_clear_position{}`: this device has no location any more (the Linux helper calls it when the fixed location is removed): the
/// fix it holds is dropped at once, so no beat sends the old place (members see the last one they were told as last known), and every
/// group's location events are closed as when sharing stops.
pub(super) fn clear_position(inner: &Arc<Inner>, _args: &Value) -> Result<Value> {
    *inner.groups.pos.fix.lock().unwrap() = None;
    *inner.groups.pos.fg.lock().unwrap() = None;
    inner.groups.pos.bump();
    inner.place_cleared();
    Ok(json!({"ok": true}))
}

/// `group_positions{group}` -> `{rev, positions}`: for each member with a record, and this device, `{dev, name, lat, lon, acc, t,
/// state, precision, ...}`. `acc` is metres (the top of the accuracy class), `t` is Unix seconds.
///
/// - `live`: sharing, heard from in the last 30 minutes. `last_known`: sharing, not heard from for 30 minutes (the place is where it
///   was then); also a pause that has run out with nothing new heard.
/// - `paused`: the member said it paused (`until` is when, Unix seconds, or null for until turned back on); there is no place.
/// - `off`: the member said it stopped sharing; there is no place.
pub(super) fn positions(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    let gid = group_arg(args)?;
    let me = inner.device.public();
    let now = inner.code_now() / 1000;
    let (members, share, precision, background) = {
        let s = inner.groups.saved.lock().unwrap();
        let g = s.get(&gid).ok_or_else(|| anyhow!("no such group"))?;
        let members: Vec<PublicKey> = g.chain.head().members.iter().map(|m| m.dev).collect();
        (members, s.share_state(&gid, now), g.location.precision, g.location.background)
    };
    let fix = inner.groups.pos.fix_for(background).filter(|(_, t)| now.saturating_sub(t / 1000) <= FIX_MAX_AGE_S);
    let heard: HashMap<PublicKey, cache_groups::position::Position> = {
        let pg = inner.groups.pos.groups.lock().unwrap();
        pg.get(&gid).map(|p| p.table.known().filter_map(|(t, pos)| Some((*p.table.member_key(t)?, *pos))).collect()).unwrap_or_default()
    };
    let mut rows = Vec::new();
    for dev in members {
        let name = inner.name_of(&dev.to_string()).or_else(|| (dev == me).then(|| inner.saved.lock().unwrap().name.clone()));
        let base = |state: &str, pos: Option<(i32, i32)>, acc: u8, t: Option<u64>, prec: Precision, until: Option<u64>, hops: u8| {
            json!({
                "dev": dev.to_string(), "name": name, "this_device": dev == me, "state": state,
                "lat": pos.map(|p| degrees(p.0)), "lon": pos.map(|p| degrees(p.1)),
                "acc": (acc > 0).then(|| accuracy_m(acc)), "t": t, "precision": precision_name(prec), "until": until, "hops": hops,
            })
        };
        if dev == me {
            // This device as it is sharing: the place as it is shared (snapped when Approximate).
            let row = match share {
                ShareState::Off => base("off", None, 0, None, precision, None, 0),
                ShareState::Paused { until } => base("paused", None, 0, None, precision, (until != u64::MAX).then_some(until), 0),
                ShareState::Sharing => match fix {
                    Some((f, t)) => {
                        let (la, lo) = if precision == Precision::Approx { cache_groups::position::snap(f.lat, f.lon) } else { (f.lat, f.lon) };
                        let acc = if precision == Precision::Approx { f.accuracy.max(approx_floor_class()) } else { f.accuracy };
                        base("live", Some((la, lo)), acc, Some(t / 1000), precision, None, 0)
                    }
                    None => base("live", None, 0, None, precision, None, 0),
                },
            };
            rows.push(row);
            continue;
        }
        let Some(p) = heard.get(&dev) else { continue };
        let t = unix_time(p.t);
        let age = now.saturating_sub(t);
        rows.push(match p.state {
            SenderState::Sharing => base(if age >= MAX_AGE_S { "last_known" } else { "live" }, p.fix(), p.accuracy, Some(t), p.precision, None, p.hops),
            SenderState::Paused => {
                let until = p.pause_until().filter(|&u| u != u64::MAX);
                let over = until.is_some_and(|u| u <= now);
                base(if over { "last_known" } else { "paused" }, None, 0, Some(t), p.precision, until, p.hops)
            }
            SenderState::Off => base("off", None, 0, Some(t), p.precision, None, p.hops),
        });
    }
    Ok(json!({"group": hex(&gid), "rev": inner.groups.pos.rev(), "positions": rows}))
}

/// `groups_set_enabled{on}`: turns Groups off (or back on) on this device, kept across restarts. Off: nothing is shared with any group (each
/// group's own choice is kept for when it is on again), the fixes held are dropped, an open stop is closed for the members as "stopped
/// sharing", and fixes reported are not taken. What members send is still taken. Gives `{ok, off}`.
pub(super) fn set_enabled(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    let on = args.get("on").and_then(|v| v.as_bool()).ok_or_else(|| anyhow!("on must be true or false"))?;
    change_enabled(inner, on, false)
}

/// A Join tap permits group sync. Persist the location pauses in the same write that lifts Off.
/// This has its own method so a caller cannot accidentally enable location through an older engine.
pub(super) fn enable_for_join(inner: &Arc<Inner>) -> Result<Value> {
    change_enabled(inner, true, true)
}

fn change_enabled(inner: &Arc<Inner>, on: bool, pause_for_join: bool) -> Result<Value> {
    {
        let mut s = inner.groups.saved.lock().unwrap();
        if pause_for_join && s.held {
            bail!("Groups is waiting for the app to read its settings. Try again.");
        }
        if !on {
            let _ = inner.groups.codes.clear();
        } else if s.off {
            // Never remove the durable Off gate while invalidated codes could still be loaded from disk.
            inner.groups.codes.clear()?;
        }
        if !pause_for_join && s.off == !on {
            return Ok(json!({"ok": true, "off": s.off}));
        }
        // Saved first: the flag changes here only once it is on disk, so a save that fails leaves it as it was and a retry writes it.
        let mut next = s.clone();
        if pause_for_join {
            for group in &mut next.groups {
                if group.location.on {
                    group.location.paused_until = Some(u64::MAX);
                }
            }
        }
        next.set_off(!on);
        inner.groups.save(&next)?;
        *s = next;
        if !on || pause_for_join {
            clear_outgoing(inner);
        }
    }
    sharing_switch_changed(inner);
    Ok(json!({"ok": true, "off": !on}))
}

pub(super) fn set_hold(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    let hold = args.get("hold").and_then(Value::as_bool).ok_or_else(|| anyhow!("hold must be true or false"))?;
    {
        let mut saved = inner.groups.saved.lock().unwrap();
        if saved.held == hold {
            return Ok(json!({"ok": true}));
        }
        saved.set_hold(hold);
        inner.groups.bump();
        if hold {
            clear_outgoing(inner);
        }
    }
    sharing_switch_changed(inner);
    Ok(json!({"ok": true}))
}

fn clear_outgoing(inner: &Inner) {
    inner.groups.pos.off_generation.fetch_add(1, Ordering::Relaxed);
    *inner.groups.pos.fix.lock().unwrap() = None;
    *inner.groups.pos.fg.lock().unwrap() = None;
}

fn sharing_switch_changed(inner: &Inner) {
    inner.place_unshared();
    inner.groups.pos.bump();
    inner.groups.pos.wake.notify_one();
    if inner.group_exchange {
        if let Err(error) = inner.reconcile_group_routes() {
            inner.note(format!("Could not update group sync routes: {error:#}"));
        }
        inner.circles.group_wake.notify_one();
    }
}

// ---- test hooks ----

#[cfg(feature = "test-hooks")]
pub(super) fn test_beat(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    let pos = &inner.groups.pos;
    if let Some(ms) = args.get("ms").and_then(|v| v.as_u64()) {
        pos.beat_ms.store(ms, Ordering::Relaxed);
    }
    if let Some(f) = args.get("fanout").and_then(|v| v.as_u64()) {
        pos.fanout.store(f, Ordering::Relaxed);
    }
    // Every group works out its next beat again.
    for p in pos.groups.lock().unwrap().values_mut() {
        p.next_ms = 0;
    }
    pos.wake.notify_one();
    Ok(json!({}))
}

#[cfg(feature = "test-hooks")]
pub(super) fn test_stats(inner: &Arc<Inner>) -> Value {
    let p = &inner.groups.pos;
    json!({
        "sent": p.sent.load(Ordering::Relaxed), "delivered": p.delivered.load(Ordering::Relaxed),
        "received": p.received.load(Ordering::Relaxed), "dropped": p.dropped.load(Ordering::Relaxed), "beats": p.beats.load(Ordering::Relaxed),
    })
}

/// Tests only: hands the engine an LXMF payload as if `from` (a device id) had sent it: `{from, payload}` with the payload in hex.
#[cfg(feature = "test-hooks")]
pub(super) fn test_take(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    let from = args.get("from").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("from is required"))?;
    let payload = data_encoding::HEXLOWER.decode(args.get("payload").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("payload is required"))?.as_bytes())?;
    inner.groups_lxmf(rand::random(), from, &payload);
    Ok(json!({}))
}

/// Tests only: this device's own record for a group, signed, as one signed bundle: `{group, state: "sharing"|"off", lat?, lon?}` ->
/// `{payload}` (hex), the time now. A test hands it to another device as if a third member had passed it on.
#[cfg(feature = "test-hooks")]
pub(super) fn test_signed_record(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    use cache_groups::position::{rel_time, Position};
    let gid = group_arg(args)?;
    let (version, epoch) = {
        let s = inner.groups.saved.lock().unwrap();
        let h = s.get(&gid).ok_or_else(|| anyhow!("no such group"))?.chain.head().clone();
        (h.version, h.epoch)
    };
    let t = rel_time(inner.code_now() / 1000).ok_or_else(|| anyhow!("bad time"))?;
    let num = |k: &str| args.get(k).and_then(|v| v.as_f64()).unwrap_or(0.0);
    let pos = match args.get("state").and_then(|v| v.as_str()) {
        Some("off") => Position::off(t),
        _ => Position::sharing(e7(num("lat")), e7(num("lon")), t, 3, Precision::Exact),
    };
    let rec = bundle::Record { tag: member_tag(&inner.device.public()), pos };
    let header = Header { flags: 0, group: cache_groups::tag(&gid), roster_version: version as u32, epoch: epoch as u16 };
    let payload = bundle::encode_signed(&header, &[(rec, bundle::sign_record(&inner.device, &gid, &rec))]).map_err(|e| anyhow!("{e:?}"))?;
    Ok(json!({"payload": data_encoding::HEXLOWER.encode(&payload)}))
}
