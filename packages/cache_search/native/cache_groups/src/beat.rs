//! The beat: how long it is, when this device sends inside it, who gets the bundle, and what goes in it. No clock and no network:
//! every time is a parameter.

use crate::bundle::{MemberTag, Record, Table, MAX_AGE_S};
use std::collections::{BTreeSet, HashMap};
use crate::position::{approx_floor_class, own_record, rel_time, unix_time, Fix, LastSent, Position, SenderState, HEARTBEAT_S};
use crate::roster::GroupId;
use crate::store::{Precision, ShareState};
use cache_store::keys::PublicKey;

pub const MIN_BEAT_MS: u64 = 30_000;
pub const MAX_BEAT_MS: u64 = 900_000;
/// Members up to this number do not lengthen the beat.
pub const FREE_MEMBERS: usize = 40;
pub const JITTER_MS: i64 = 500;
pub const MAX_FANOUT: usize = 3;
/// While a link stays open, its table swap repeats at most once every this many beats.
pub const SWAP_BEATS: u32 = 10;

/// How fast the link is, from the Reticulum layer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LinkClass {
    Slow,
    Normal,
}

/// The stretch factor `c`: 1 normally; 2 for a Slow link or transmit use over 25%; 4 over 50%. `tx_use` is 0.0 to 1.0.
pub fn congestion(link: LinkClass, tx_use: f64) -> u32 {
    if tx_use > 0.5 {
        4
    } else if link == LinkClass::Slow || tx_use > 0.25 {
        2
    } else {
        1
    }
}

/// `R(N) = 30 s x (1 + 0.075 x max(0, N - 40)) x c`, at least 30 s and at most 900 s, in milliseconds. `n` is the member count.
pub fn beat_len_ms(n: usize, c: u32) -> u64 {
    let r = MIN_BEAT_MS as f64 * (1.0 + 0.075 * n.saturating_sub(FREE_MEMBERS) as f64) * c as f64;
    (r.round() as u64).clamp(MIN_BEAT_MS, MAX_BEAT_MS)
}

/// This device's offset into the beat, in ms on the UTC clock: it may send at times `t` with `t mod R == slot`.
pub fn slot_offset_ms(group: &GroupId, dev: &PublicKey, r_ms: u64) -> u64 {
    let mut h = blake3::Hasher::new();
    h.update(b"cache group slot v1");
    h.update(group);
    h.update(dev.as_bytes());
    let d = u64::from_be_bytes(h.finalize().as_bytes()[..8].try_into().unwrap());
    d % r_ms.max(1)
}

/// A jitter from random bits: uniform in -500 to +500 ms.
pub fn jitter_ms(random: u64) -> i64 {
    (random % (2 * JITTER_MS as u64 + 1)) as i64 - JITTER_MS
}

/// The next send time at or after `now_ms` (Unix ms): the next `t mod R == slot`, moved by `jitter` (never before 0).
pub fn next_send_ms(now_ms: u64, slot_ms: u64, r_ms: u64, jitter: i64) -> u64 {
    let r = r_ms.max(1);
    let slot = slot_ms % r;
    let base = now_ms - now_ms % r + slot;
    let base = if base < now_ms { base + r } else { base };
    base.saturating_add_signed(jitter)
}

/// Targets per beat: `min(N - 1, 3)`.
pub fn fanout(n: usize) -> usize {
    n.saturating_sub(1).min(MAX_FANOUT)
}

/// Chooses the targets of one beat from `others` (every other member, in tag order).
///
/// At most one target is a member one hop away (`one_hop`, chosen by `pick`); the rest go round-robin by tag order from `cursor`, so
/// with no one-hop contacts every member is a target at least once every ceil((N-1)/F) beats.
pub fn pick_targets(others: &[MemberTag], one_hop: &[MemberTag], pick: u64, cursor: &mut usize) -> Vec<MemberTag> {
    pick_targets_n(others, one_hop, pick, cursor, MAX_FANOUT)
}

/// [`pick_targets`] with a fan-out of `max` instead of 3 (tests force 1).
pub fn pick_targets_n(others: &[MemberTag], one_hop: &[MemberTag], pick: u64, cursor: &mut usize, max: usize) -> Vec<MemberTag> {
    let f = others.len().min(max);
    let mut out: Vec<MemberTag> = Vec::with_capacity(f);
    let near: Vec<&MemberTag> = one_hop.iter().filter(|t| others.contains(t)).collect();
    if f > 0 && !near.is_empty() {
        out.push(*near[(pick % near.len() as u64) as usize]);
    }
    while out.len() < f {
        let c = others[*cursor % others.len()];
        *cursor = cursor.wrapping_add(1);
        if !out.contains(&c) {
            out.push(c);
        }
    }
    out
}

/// What one beat needs to know from outside.
#[derive(Debug, Clone, Copy)]
pub struct Inputs<'a> {
    pub share: ShareState,
    /// The latest fix and its reading time (Unix seconds), if any.
    pub fix: Option<(Fix, u64)>,
    pub precision: Precision,
    /// Members reachable one hop away.
    pub one_hop: &'a [MemberTag],
    /// Random bits for choosing the one-hop target.
    pub pick: u64,
    /// Unix seconds.
    pub now: u64,
    /// An Android wakeup can precede the normal heartbeat because that clock starts at the last send.
    pub early_heartbeat: bool,
}

/// One group's sender side: what was last sent of the own position and where the round-robin stands.
#[derive(Debug, Clone)]
pub struct Beat {
    pub last: Option<LastSent>,
    min_order: u64,
    cursor: usize,
    /// Targets per beat at most (3; tests force fewer).
    pub max_fanout: usize,
    /// Beats run so far.
    beats: u32,
    /// Per peer with an open link: the beat of the last swap, and the Unix time of the last question about it.
    swaps: HashMap<MemberTag, (u32, u64)>,
    /// Members owed this device's current record. Off notices eventually go to everyone, one fan-out per beat. A downgrade
    /// goes to everyone at once. A new or returning member is also owed a record ([`Beat::owe`]).
    owed: BTreeSet<MemberTag>,
}

impl Beat {
    /// `seed` starts the round-robin somewhere different on each device (for example from the slot hash).
    pub fn new(seed: u64) -> Self {
        Self { last: None, min_order: 0, cursor: seed as usize, max_fanout: MAX_FANOUT, beats: 0, swaps: HashMap::new(), owed: BTreeSet::new() }
    }

    /// A previously signed sharing record can still be in a peer's table after this engine restarts.
    pub fn restored(seed: u64, now: u64) -> Self {
        // Reserve the preceding whole second for the compatible legacy notice.
        Self { min_order: now.saturating_add(2).saturating_mul(1000).saturating_add(1), ..Self::new(seed) }
    }

    /// Whether to swap whole position tables with `peer` now, over a link that is open: yes on the first ask after the link opens,
    /// then at most once every 10 beats while it stays open. Asking counts as swapping when the answer is yes. The caller asks
    /// once per beat (or at the link open) for each open link, and calls [`Beat::link_closed`] when one closes; if a peer has not been
    /// asked about for 30 minutes the link is taken to have been reopened.
    pub fn swap_due(&mut self, peer: &MemberTag, now: u64) -> bool {
        let beats = self.beats;
        let due = match self.swaps.get(peer) {
            None => true,
            Some(&(last, asked)) => now.saturating_sub(asked) > MAX_AGE_S || beats.saturating_sub(last) >= SWAP_BEATS,
        };
        let last = if due { beats } else { self.swaps[peer].0 };
        self.swaps.insert(*peer, (last, now));
        due
    }

    /// `peer` is owed this device's own record as it is now (its sharing state, and its place when sharing): it came back after a
    /// silence long enough that it may have missed a change (Off said once to a few members, a pause), or it is new. It is sent to it
    /// at the next beat that has the record, besides the usual targets.
    pub fn owe(&mut self, peer: MemberTag) {
        self.owed.insert(peer);
    }

    /// Members still owed the own record.
    pub fn owed(&self) -> impl Iterator<Item = &MemberTag> {
        self.owed.iter()
    }

    /// The link to `peer` closed: the next open swaps at once.
    pub fn link_closed(&mut self, peer: &MemberTag) {
        self.swaps.remove(peer);
    }

    /// One beat at `now` (Unix seconds). Returns the bundles to send, each with its target; the caller frames them with a
    /// [`crate::bundle::Header`] and sends them.
    ///
    /// - Off: nothing at all, except the notice that sharing is off (so members see "not sharing", not "waiting for location", and drop
    ///   the last pin). It is made when the last thing sent was not already "off", and when nothing was sent yet (joined with sharing off,
    ///   or the engine restarted); then every other member is owed it, and it is given to a fan-out of them a beat (the same record each
    ///   time) until each was sent it, and again to a member owed it later ([`Beat::owe`]). It is the 14-byte Off record, with no place.
    /// - A member owed the own record ([`Beat::owe`]) gets it besides the beat's targets (the own record is made anew for it).
    /// - Own record due (see [`own_record`]): it goes first in every bundle.
    /// - Otherwise a bundle is sent only if the table holds news.
    pub fn run(&mut self, table: &mut Table, i: &Inputs) -> Vec<(MemberTag, Vec<Record>)> {
        let Inputs { share, fix, precision, one_hop, pick, now, early_heartbeat } = *i;
        table.next_beat();
        self.beats = self.beats.wrapping_add(1);
        let others = table.others();
        self.owed.retain(|t| others.contains(t));
        if share == ShareState::Off {
            // A new notice (the last thing sent was not already "off", or nothing was sent yet): every other member is owed it.
            let fresh = match (self.last.as_ref(), rel_time(now)) {
                (Some(l), Some(t)) if l.state != SenderState::Off => Some(Position::off(t)),
                (None, Some(t)) => Some(Position::off(t)),
                _ => None,
            };
            let off = match fresh {
                Some(mut p) => {
                    self.order_change(&mut p, now);
                    self.last = Some(LastSent::of(&p, now));
                    self.owed = others.iter().copied().collect();
                    p
                }
                // The notice made before, given to the members still owed it (the same record: its time is when it was made).
                None => match self.last.filter(|l| l.state == SenderState::Off) {
                    Some(l) if !self.owed.is_empty() => Position { order: l.order, ..Position::off(l.t) },
                    _ => return Vec::new(),
                },
            };
            let owed: Vec<MemberTag> = self.owed.iter().copied().collect();
            let targets = pick_targets_n(&owed, one_hop, pick, &mut self.cursor, self.max_fanout);
            for t in &targets {
                self.owed.remove(t);
            }
            return targets.into_iter().map(|t| (t, table.bundle_for(&t, Some(&off), now))).collect();
        }
        // A member owed the own record: it is made anew (as when nothing was sent yet).
        let near_heartbeat = early_heartbeat && share == ShareState::Sharing
            && self.last.is_some_and(|last| now.saturating_sub(last.at) >= HEARTBEAT_S - 60);
        let last = if self.owed.is_empty() && !near_heartbeat { self.last.as_ref() } else { None };
        let downgrade = share == ShareState::Sharing && precision == Precision::Approx
            && self.last.is_some_and(|l| l.state == SenderState::Sharing && l.precision == Precision::Exact);
        // A downgrade can coarsen a fix already shared even if the local provider has stopped supplying it.
        let fix = fix.or_else(|| {
            let l = self.last.filter(|_| downgrade)?;
            let taken = unix_time(l.t);
            (now.saturating_sub(taken) <= MAX_AGE_S)
                .then_some((Fix { lat: l.lat, lon: l.lon, accuracy: approx_floor_class() }, taken))
        });
        let replay = self.last.filter(|l| {
            !self.owed.is_empty() && share == ShareState::Sharing && precision == Precision::Approx
                && l.precision == precision && l.legacy_hides_exact
                && fix.is_none_or(|(_, taken)| taken <= unix_time(l.t))
        }).map(LastSent::record);
        let mut own = replay.or_else(|| own_record(share, fix, precision, last, now));
        if own.is_none() && downgrade {
            // Withdraw the old exact pin even when its reading has expired. Wait for a usable fix to share again.
            own = rel_time(now).map(Position::off);
        }
        let mut changed = false;
        if let (Some(p), Some(l)) = (&mut own, self.last) {
            changed = p.state != l.state || p.precision != l.precision
                || (p.state == SenderState::Paused && p.lat != l.lat);
            if changed {
                self.order_change(p, now);
                if downgrade {
                    // A legacy peer that is not in this beat's fan-out otherwise could keep an exact pin.
                    self.owed.extend(others.iter().copied());
                }
            } else if p.t < l.t || (p.t == l.t && self.owed.is_empty()) {
                own = None;
            } else if p.ordering_time() <= l.order {
                p.order = l.order;
            }
        } else if let Some(p) = &mut own {
            self.order_change(p, now);
        }
        if own.is_none() && !table.has_news() {
            return Vec::new();
        }
        if others.is_empty() {
            return Vec::new();
        }
        let mut targets = pick_targets_n(&others, one_hop, pick, &mut self.cursor, self.max_fanout);
        if let Some(p) = &own {
            // Replaying a cached record to a returning member does not put off the next fresh heartbeat.
            if changed || self.last.is_none_or(|last| p.t > last.t) {
                let legacy_hides_exact = downgrade || (p.order != 0 && p.state == SenderState::Sharing && p.precision == Precision::Approx
                    && self.last.is_some_and(|l| l.legacy_hides_exact));
                self.last = Some(LastSent { legacy_hides_exact, ..LastSent::of(p, now) });
            }
            // The members owed it get it too.
            for t in std::mem::take(&mut self.owed) {
                if !targets.contains(&t) {
                    targets.push(t);
                }
            }
        }
        targets
            .into_iter()
            .filter_map(|t| {
                let b = table.bundle_for(&t, own.as_ref(), now);
                (!b.is_empty()).then_some((t, b))
            })
            .collect()
    }

    fn order_change(&self, p: &mut Position, now: u64) {
        let previous = self.last.map_or(0, |last| (unix_time(last.t) * 1000).max(last.order));
        if p.ordering_time() <= previous || p.ordering_time() < self.min_order {
            // Reserve the preceding whole-second value for the older peer's coordinate-free notice.
            // The fix time (or the last one sent) can run ahead of the device clock, so the reserved second follows the latest of them.
            let base = now.max(unix_time(p.t)).max(self.last.map_or(0, |last| unix_time(last.t)));
            p.order = (base.saturating_add(1) * 1000 + 1).max(previous + 1).max(self.min_order);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bundle::{decode, encode, Header};
    use crate::position::{distance_m, EPOCH_2026};
    use cache_store::keys::SecretKey;

    #[test]
    fn beat_length_and_c_at_the_boundaries() {
        assert_eq!(beat_len_ms(0, 1), 30_000);
        assert_eq!(beat_len_ms(1, 1), 30_000);
        assert_eq!(beat_len_ms(40, 1), 30_000);
        assert_eq!(beat_len_ms(41, 1), 32_250);
        assert_eq!(beat_len_ms(50, 1), 52_500); // 1 + 0.075 * 10 = 1.75
        assert_eq!(beat_len_ms(200, 1), 390_000); // 1 + 0.075 * 160 = 13
        assert_eq!(beat_len_ms(10, 2), 60_000);
        assert_eq!(beat_len_ms(10, 4), 120_000);
        assert_eq!(beat_len_ms(200, 2), 780_000);
        assert_eq!(beat_len_ms(200, 4), 900_000); // cap
        assert_eq!(beat_len_ms(100_000, 1), 900_000);
        assert_eq!(congestion(LinkClass::Normal, 0.0), 1);
        assert_eq!(congestion(LinkClass::Normal, 0.25), 1);
        assert_eq!(congestion(LinkClass::Normal, 0.2501), 2);
        assert_eq!(congestion(LinkClass::Slow, 0.0), 2);
        assert_eq!(congestion(LinkClass::Normal, 0.5), 2);
        assert_eq!(congestion(LinkClass::Normal, 0.5001), 4);
        assert_eq!(congestion(LinkClass::Slow, 0.9), 4);
    }

    #[test]
    fn slots_are_spread_and_stable() {
        let group = [9u8; 16];
        let r = 300_000;
        let n = 3000;
        let mut buckets = [0usize; 10];
        for i in 0..n {
            let mut seed = [0u8; 32];
            seed[..8].copy_from_slice(&(i as u64).to_be_bytes());
            let dev = SecretKey::from_bytes(&seed).public();
            let s = slot_offset_ms(&group, &dev, r);
            assert!(s < r);
            assert_eq!(s, slot_offset_ms(&group, &dev, r));
            buckets[(s * 10 / r) as usize] += 1;
        }
        // 300 per bucket expected; a fair spread stays within +-25%.
        for (i, b) in buckets.iter().enumerate() {
            assert!((225..=375).contains(b), "bucket {i}: {b} of {n}: {buckets:?}");
        }
        // Another group gives another slot.
        let dev = SecretKey::from_bytes(&[1; 32]).public();
        assert_ne!(slot_offset_ms(&group, &dev, r), slot_offset_ms(&[8u8; 16], &dev, r));
    }

    #[test]
    fn jitter_stays_within_bounds_and_covers_them() {
        let (mut lo, mut hi, mut sum) = (i64::MAX, i64::MIN, 0i64);
        for i in 0..200_000u64 {
            let j = jitter_ms(i.wrapping_mul(0x9e37_79b9_7f4a_7c15) >> 7);
            assert!((-500..=500).contains(&j));
            (lo, hi, sum) = (lo.min(j), hi.max(j), sum + j);
        }
        assert_eq!((lo, hi), (-500, 500));
        assert!(sum.abs() < 200_000 * 5, "mean {}", sum as f64 / 200_000.0);
        assert!((-500..=500).contains(&jitter_ms(rand::random())));
    }

    #[test]
    fn next_send_lands_on_the_slot() {
        let r = 30_000;
        assert_eq!(next_send_ms(0, 12_345, r, 0), 12_345);
        assert_eq!(next_send_ms(12_345, 12_345, r, 0), 12_345);
        assert_eq!(next_send_ms(12_346, 12_345, r, 0), 42_345);
        assert_eq!(next_send_ms(100_000, 12_345, r, 0), 102_345);
        assert_eq!(next_send_ms(100_000, 12_345, r, -500), 101_845);
        assert_eq!(next_send_ms(0, 100, r, -500), 0);
        assert_eq!(next_send_ms(100_000, 12_345, r, 0) % r, 12_345);
    }

    #[test]
    fn fanout_and_round_robin() {
        assert_eq!((fanout(0), fanout(1), fanout(2), fanout(3), fanout(4), fanout(200)), (0, 0, 1, 2, 3, 3));
        let others: Vec<MemberTag> = (1..=10u8).map(|n| [n, 0, 0, 0]).collect();
        // No one-hop contacts: every member is a target within ceil(10/3) = 4 beats.
        let mut c = 0;
        let mut seen = std::collections::BTreeSet::new();
        for _ in 0..4 {
            let t = pick_targets(&others, &[], 0, &mut c);
            assert_eq!(t.len(), 3);
            seen.extend(t);
        }
        assert_eq!(seen.len(), 10);
        // One one-hop target at most; the others come from the round-robin.
        let hop: Vec<MemberTag> = vec![[4, 0, 0, 0], [5, 0, 0, 0], [77, 0, 0, 0]];
        let mut c = 0;
        for p in 0..20 {
            let t = pick_targets(&others, &hop, p, &mut c);
            assert_eq!(t.len(), 3);
            assert!(hop[..2].contains(&t[0]));
            assert!(!t[1..].contains(&t[0]) && t[1] != t[2]);
        }
        // Small groups.
        let one: Vec<MemberTag> = vec![[1, 0, 0, 0]];
        assert_eq!(pick_targets(&one, &[], 0, &mut 0), one);
        assert!(pick_targets(&[], &[], 0, &mut 0).is_empty());
        let two: Vec<MemberTag> = vec![[1, 0, 0, 0], [2, 0, 0, 0]];
        assert_eq!(pick_targets(&two, &two, 5, &mut 0).len(), 2);
    }

    const NOW: u64 = EPOCH_2026 + 100_000;
    fn inp(share: ShareState, fix: Option<Fix>, now: u64) -> Inputs<'static> {
        Inputs { share, fix: fix.map(|f| (f, now)), precision: Precision::Exact, one_hop: &[], pick: 0, now, early_heartbeat: false }
    }
    fn tg(n: u32) -> MemberTag {
        (n + 1).to_be_bytes()
    }

    #[test]
    fn run_follows_the_share_state() {
        let mut t = Table::new(tg(0), (0..5).map(tg));
        let mut b = Beat::new(0);
        let fix = Fix { lat: 436_000_000, lon: -1_162_000_000, accuracy: 4 };
        let ex = Precision::Exact;
        // Off: the notice (nothing was sent yet) to a fan-out, then to the one member left, then nothing, even with news waiting.
        t.ingest(&[Record { tag: tg(1), pos: Position::sharing(1, 1, (NOW - EPOCH_2026) as u32, 1, ex) }], NOW);
        assert_eq!(b.run(&mut t, &inp(ShareState::Off, Some(fix), NOW - 100)).len(), 3);
        assert_eq!(b.run(&mut t, &inp(ShareState::Off, Some(fix), NOW - 99)).len(), 1);
        assert!(b.run(&mut t, &inp(ShareState::Off, Some(fix), NOW - 98)).is_empty());
        // Sharing: three bundles, own first.
        let out = b.run(&mut t, &inp(ShareState::Sharing, Some(fix), NOW + 1));
        assert_eq!(out.len(), 3);
        assert!(out.iter().all(|(_, r)| r[0].tag == tg(0) && r[0].pos.fix() == Some((fix.lat, fix.lon))));
        // Nothing due and no news (the news is two beats old): silent.
        for i in 0..3 {
            assert!(b.run(&mut t, &inp(ShareState::Sharing, Some(fix), NOW + 40 + i)).is_empty());
        }
        // Pause: told at once as Paused, with no fix and the end of the pause, then silent until the heartbeat.
        let until = NOW + 3600;
        let out = b.run(&mut t, &inp(ShareState::Paused { until }, Some(fix), NOW + 50));
        assert_eq!(out.len(), 3);
        let p = out[0].1[0].pos;
        assert_eq!((p.fix(), p.pause_until()), (None, Some(until)));
        assert!(b.run(&mut t, &inp(ShareState::Paused { until }, Some(fix), NOW + 100)).is_empty());
        let out = b.run(&mut t, &inp(ShareState::Paused { until }, Some(fix), NOW + 50 + 900));
        assert_eq!(out.len(), 3);
        // Bundles from a run encode and decode.
        let h = Header { flags: 0, group: [1; 8], roster_version: 3, epoch: 0 };
        assert_eq!(decode(&encode(&h, &out[0].1).unwrap()).unwrap().1, out[0].1);
    }

    #[test]
    fn turning_sharing_off_tells_each_member_once_and_so_does_a_device_that_never_shared() {
        let fix = Fix { lat: 436_000_000, lon: -1_162_000_000, accuracy: 4 };
        // Never shared (joined with sharing off): an Off notice with no place in it, to a fan-out of the four others and then to the
        // fourth, then nothing however many beats.
        let mut t = Table::new(tg(0), (0..5).map(tg));
        let mut b = Beat::new(0);
        let out = b.run(&mut t, &inp(ShareState::Off, Some(fix), NOW));
        assert_eq!(out.len(), 3);
        for (_, r) in &out {
            assert_eq!((r.len(), r[0].tag, r[0].pos.state, r[0].pos.fix()), (1, tg(0), SenderState::Off, None));
            assert_eq!((r[0].pos.lat, r[0].pos.lon, r[0].pos.accuracy), (0, 0, 0));
        }
        assert_eq!(b.run(&mut t, &inp(ShareState::Off, Some(fix), NOW + 1)).len(), 1);
        for i in 2..5 {
            assert!(b.run(&mut t, &inp(ShareState::Off, Some(fix), NOW + i)).is_empty());
        }
        // Shared, then off: the notice (no fix) to the targets, then to the member left, then silence.
        assert_eq!(b.run(&mut t, &inp(ShareState::Sharing, Some(fix), NOW + 40)).len(), 3);
        let out = b.run(&mut t, &inp(ShareState::Off, Some(fix), NOW + 50));
        assert_eq!(out.len(), 3);
        for (_, r) in &out {
            assert_eq!((r[0].tag, r[0].pos.state, r[0].pos.fix()), (tg(0), SenderState::Off, None));
        }
        assert_eq!(b.run(&mut t, &inp(ShareState::Off, Some(fix), NOW + 59)).len(), 1);
        for i in 0..5 {
            assert!(b.run(&mut t, &inp(ShareState::Off, Some(fix), NOW + 60 + i)).is_empty());
        }
        // On again: the fix goes out at once.
        let out = b.run(&mut t, &inp(ShareState::Sharing, Some(fix), NOW + 100));
        assert_eq!(out.len(), 3);
        assert_eq!(out[0].1[0].pos.fix(), Some((fix.lat, fix.lon)));
    }

    #[test]
    fn same_second_changes_keep_the_cached_fix_time_and_cannot_be_undone_by_old_records() {
        let mut t = Table::new(tg(0), [tg(0), tg(1)]);
        let mut reader = Table::new(tg(1), [tg(0), tg(1)]);
        let mut b = Beat::new(0);
        let fix = Fix { lat: 436_000_000, lon: -1_162_000_000, accuracy: 4 };
        let exact = inp(ShareState::Sharing, Some(fix), NOW);
        let original = b.run(&mut t, &exact)[0].1[0];
        assert_eq!(reader.ingest(&[original], NOW), 1);
        assert!(b.run(&mut t, &exact).is_empty());
        let approximate = Inputs { precision: Precision::Approx, ..exact };
        let coarsened = b.run(&mut t, &approximate)[0].1[0];
        assert_eq!(coarsened.pos.t, original.pos.t);
        assert_ne!(coarsened.pos.fix(), original.pos.fix());
        assert_eq!(reader.ingest(&[coarsened], NOW), 1);
        assert_eq!(reader.ingest(&[original], NOW), 0);
        for state in [ShareState::Paused { until: NOW + 3600 }, ShareState::Off] {
            let notice = b.run(&mut t, &Inputs { share: state, ..approximate })[0].1[0];
            assert!(notice.pos.fix().is_none());
            assert_eq!(reader.ingest(&[notice], NOW), 1);
            assert_eq!(reader.ingest(&[coarsened, original], NOW), 0);
            let resumed = b.run(&mut t, &approximate)[0].1[0];
            assert_eq!(resumed.pos.t, original.pos.t);
            assert_eq!(resumed.pos.fix(), coarsened.pos.fix());
            assert_eq!(reader.ingest(&[resumed], NOW), 1);
            assert_eq!(reader.ingest(&[notice], NOW), 0);
        }
        b.owe(tg(1));
        let replay = b.run(&mut t, &approximate)[0].1[0].pos;
        assert_eq!(Position { hops: 1, ..replay }, *reader.get(&tg(0)).unwrap());
    }

    #[test]
    fn a_downgrade_with_an_expired_exact_fix_withdraws_the_pin() {
        let mut t = Table::new(tg(0), [tg(0), tg(1)]);
        let mut b = Beat::new(0);
        let fix = Fix { lat: 436_000_000, lon: -1_162_000_000, accuracy: 4 };
        b.run(&mut t, &inp(ShareState::Sharing, Some(fix), NOW));
        let out = b.run(&mut t, &Inputs {
            precision: Precision::Approx,
            ..inp(ShareState::Sharing, None, NOW + MAX_AGE_S + 1)
        });
        assert_eq!(out[0].1[0].pos.state, SenderState::Off);
        assert!(out[0].1[0].pos.fix().is_none());
    }

    #[test]
    fn a_pause_after_restart_supersedes_a_pre_restart_order() {
        let mut sender = Table::new(tg(0), [tg(0), tg(1)]);
        let mut reader = Table::new(tg(1), [tg(0), tg(1)]);
        let fix = Fix { lat: 436_000_000, lon: -1_162_000_000, accuracy: 4 };
        let mut before = Beat::restored(0, NOW);
        let live = before.run(&mut sender, &inp(ShareState::Sharing, Some(fix), NOW))[0].1[0];
        assert_eq!(reader.ingest(&[live], NOW), 1);
        let mut restarted = Beat::restored(0, NOW + 1);
        let notice = restarted.run(&mut sender, &inp(ShareState::Paused { until: NOW + 300 }, None, NOW + 1))[0].1[0];
        assert!(notice.pos.order >= (NOW + 3) * 1000);
        assert_eq!(reader.ingest(&[notice], NOW + 1), 1);
        assert_eq!(reader.ingest(&[live], NOW + 1), 0);
        assert_eq!(reader.get(&tg(0)).unwrap().state, SenderState::Paused);
    }

    #[test]
    fn a_peer_owed_a_downgrade_gets_the_identical_record_without_a_new_fix() {
        for expiry in [1, MAX_AGE_S + 1] {
            let mut table = Table::new(tg(0), [tg(0), tg(1)]);
            let mut beat = Beat::new(0);
            let fix = Fix { lat: 436_000_000, lon: -1_162_000_000, accuracy: 12 };
            beat.run(&mut table, &inp(ShareState::Sharing, Some(fix), NOW));
            let now = NOW + expiry;
            let approximate = Inputs {
                precision: Precision::Approx,
                fix: (expiry == 1).then_some((fix, NOW)),
                ..inp(ShareState::Sharing, None, now)
            };
            let sent = beat.run(&mut table, &approximate)[0].1[0];
            let last = beat.last;
            beat.owe(tg(1));
            let replay = beat.run(&mut table, &Inputs { fix: None, now: now + 1, ..approximate });
            assert_eq!(replay[0].1[0], sent);
            assert_eq!(beat.last, last);
            assert!(beat.owed().next().is_none());
            if expiry == 1 {
                beat.owe(tg(1));
                let same_reading = Some((Fix { accuracy: 15, ..fix }, NOW));
                let replay = beat.run(&mut table, &Inputs { fix: same_reading, now: now + 2, ..approximate });
                assert_eq!(replay[0].1[0], sent);
            }
        }
    }

    #[test]
    fn replaying_a_reading_to_a_returning_member_does_not_delay_a_fresh_heartbeat() {
        let mut table = Table::new(tg(0), (0..3).map(tg));
        let mut beat = Beat::new(0);
        let fix = Fix { lat: 436_000_000, lon: -1_162_000_000, accuracy: 4 };
        let share = ShareState::Sharing;
        assert!(!beat.run(&mut table, &inp(share, Some(fix), NOW)).is_empty());

        beat.owe(tg(1));
        let now = NOW + HEARTBEAT_S + 60;
        let cached = Inputs { fix: Some((fix, NOW)), ..inp(share, None, now) };
        let replay = beat.run(&mut table, &cached);
        assert_eq!(replay[0].1[0].pos.t, rel_time(NOW).unwrap());
        assert_eq!(beat.last.unwrap().at, NOW);

        let fresh = Inputs { fix: Some((fix, now)), ..inp(share, None, now + 1) };
        let out = beat.run(&mut table, &fresh);
        assert_eq!(out[0].1[0].pos.t, rel_time(now).unwrap());
    }

    #[test]
    fn the_fan_out_can_be_forced_lower() {
        let mut t = Table::new(tg(0), (0..5).map(tg));
        let mut b = Beat::new(0);
        b.max_fanout = 1;
        let fix = Fix { lat: 436_000_000, lon: -1_162_000_000, accuracy: 4 };
        assert_eq!(b.run(&mut t, &inp(ShareState::Sharing, Some(fix), NOW)).len(), 1);
        let (mut cursor, others) = (0, [tg(1), tg(2), tg(3)]);
        assert_eq!(pick_targets_n(&others, &[], 0, &mut cursor, 1).len(), 1);
        assert_eq!(pick_targets_n(&others, &[], 0, &mut cursor, 0).len(), 0);
        assert_eq!(pick_targets_n(&others, &[], 0, &mut cursor, 9).len(), 3);
    }

    #[test]
    fn swaps_happen_on_link_open_then_every_10_beats() {
        let mut t = Table::new(tg(0), (0..5).map(tg));
        let mut b = Beat::new(0);
        let (p1, p2) = (tg(1), tg(2));
        let mut now = NOW;
        assert!(b.swap_due(&p1, now)); // link open
        assert!(!b.swap_due(&p1, now)); // asking again in the same beat is no
        let mut due_at = Vec::new();
        for beat in 1..=35 {
            now += 60;
            b.run(&mut t, &inp(ShareState::Off, None, now));
            if b.swap_due(&p1, now) {
                due_at.push(beat);
            }
            if beat == 5 {
                assert!(b.swap_due(&p2, now), "a second peer is independent"); // opens at beat 5
            }
            if beat == 14 {
                assert!(!b.swap_due(&p2, now));
            }
            if beat == 15 {
                assert!(b.swap_due(&p2, now), "10 beats after its own swap");
            }
        }
        assert_eq!(due_at, vec![10, 20, 30]);
        // A closed link swaps at once when it opens again.
        b.link_closed(&p1);
        assert!(b.swap_due(&p1, now));
        assert!(!b.swap_due(&p1, now));
        // A link not asked about for over 30 minutes counts as reopened.
        assert!(b.swap_due(&p1, now + 1801));
        assert!(!b.swap_due(&p1, now + 1802));
    }

    // ---- the simulation ----

    struct Rng(u64);
    impl Rng {
        fn next(&mut self) -> u64 {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            self.0
        }
        fn below(&mut self, n: usize) -> usize {
            (self.next() % n as u64) as usize
        }
    }

    struct Net {
        tables: Vec<Table>,
        beats: Vec<Beat>,
        hop: Vec<Vec<MemberTag>>,
        rng: Rng,
        now: u64,
        n: usize,
        /// Snapshot frames sent and their total bytes.
        snaps: usize,
        snap_bytes: usize,
    }

    impl Net {
        /// `n` members; each has `contacts` random others one hop away. Everyone already holds everyone's record from 10 minutes ago.
        fn new(n: usize, contacts: usize, seed: u64) -> Self {
            Self::with_old_positions(n, contacts, seed, &(0..n).map(|j| (j as i32, 0)).collect::<Vec<_>>())
        }

        /// As [`Net::new`], but the 10-minute-old records hold the given positions (1e-7 degrees).
        fn with_old_positions(n: usize, contacts: usize, seed: u64, old_pos: &[(i32, i32)]) -> Self {
            let mut rng = Rng(seed);
            let now = NOW;
            let tables = (0..n).map(|i| Table::new(tg(i as u32), (0..n as u32).map(tg))).collect();
            let hop = (0..n).map(|i| (0..contacts).map(|_| tg(((i + 1 + rng.below(n - 1)) % n) as u32)).collect()).collect();
            let beats = (0..n).map(|_| Beat::new(rng.next())).collect();
            let mut net = Self { tables, beats, hop, rng, now, n, snaps: 0, snap_bytes: 0 };
            let old = (now - EPOCH_2026) as u32 - 600;
            for i in 0..n {
                let recs: Vec<Record> = (0..n).filter(|&j| j != i).map(|j| Record { tag: tg(j as u32), pos: Position::sharing(old_pos[j].0, old_pos[j].1, old, 1, Precision::Exact) }).collect();
                net.tables[i].ingest(&recs, now);
                // Age the knowledge so it is not "news".
                for _ in 0..5 {
                    net.tables[i].next_beat();
                }
            }
            net
        }

        /// One beat (60 s) for everyone. `moving` members have a new fix, so their own record is due. Bundles go through the wire
        /// format and are delivered after everyone has sent.
        fn beat(&mut self, moving: &[usize]) {
            let fix = Fix { lat: 436_000_000 + (self.now + 60 - NOW) as i32 * 100, lon: -1_162_000_000, accuracy: 3 };
            let fixes: Vec<Option<Fix>> = (0..self.n).map(|i| moving.contains(&i).then_some(fix)).collect();
            self.beat_fixes(&fixes, &[]);
        }

        /// One beat (60 s) where member `i` has the fix `fixes[i]` (none: nothing new). `links[i]` are the members `i` has an open link
        /// to: when its [`Beat::swap_due`] says so, `i` sends that member its whole table as a snapshot frame, in the same delivery
        /// round as the bundles.
        fn beat_fixes(&mut self, fixes: &[Option<Fix>], links: &[Vec<usize>]) {
            self.now += 60;
            let mut mail: Vec<(usize, Vec<Record>)> = Vec::new();
            let mut swaps: Vec<(usize, Vec<u8>)> = Vec::new();
            for (i, &fix_in) in fixes.iter().enumerate().take(self.n) {
                let pick = self.rng.next();
                let hop = self.hop[i].clone();
                let out = self.beats[i].run(&mut self.tables[i], &Inputs { share: ShareState::Sharing, fix: fix_in.map(|f| (f, self.now)), precision: Precision::Exact, one_hop: &hop, pick, now: self.now, early_heartbeat: false });
                for (target, recs) in out {
                    let h = Header { flags: 0, group: [0; 8], roster_version: 1, epoch: 0 };
                    let (_, back) = decode(&encode(&h, &recs).unwrap()).unwrap();
                    mail.push(((u32::from_be_bytes(target) - 1) as usize, back));
                }
                let now_rel = (self.now - EPOCH_2026) as u32;
                for &peer in links.get(i).map(|l| l.as_slice()).unwrap_or(&[]) {
                    if self.beats[i].swap_due(&tg(peer as u32), self.now) {
                        let own = fix_in.map(|f| Position::sharing(f.lat, f.lon, now_rel, f.accuracy, Precision::Exact));
                        let h = Header { flags: 0, group: [0; 8], roster_version: 1, epoch: 0 };
                        let bytes = self.tables[i].snapshot(&h, own.as_ref(), self.now).unwrap();
                        self.snap_bytes += bytes.len();
                        self.snaps += 1;
                        swaps.push((peer, bytes));
                    }
                }
            }
            for (to, recs) in mail {
                self.tables[to].ingest(&recs, self.now);
            }
            for (to, bytes) in swaps {
                self.tables[to].ingest_snapshot(&bytes, self.now).unwrap();
            }
        }

        /// How many members hold `origin`'s record with `t >= since` (the origin itself counts).
        fn holders(&self, origin: usize, since: u32) -> usize {
            (0..self.n).filter(|&i| i == origin || self.tables[i].get(&tg(origin as u32)).is_some_and(|p| p.t >= since)).count()
        }
    }

    /// One member moves and everyone else is still. Returns how many of the 200 hold its new position after beats 1..=8.
    fn spread_of(origin: usize, seed: u64) -> Vec<usize> {
        let mut net = Net::new(200, 4, seed);
        let since = (net.now + 60 - EPOCH_2026) as u32;
        let mut counts = Vec::new();
        for _ in 0..8 {
            net.beat(&[origin]);
            counts.push(net.holders(origin, since));
        }
        counts
    }

    #[test]
    fn simulation_200_members_one_position_reaches_95_percent_in_6_beats() {
        let (mut worst, mut sum6, mut runs) = (200usize, 0usize, 0usize);
        let mut by_beat = [0usize; 8];
        for origin in (0..200).step_by(5) {
            let c = spread_of(origin, 0x1234_5678 + origin as u64 * 7919);
            worst = worst.min(c[5]);
            sum6 += c[5];
            runs += 1;
            for (i, v) in c.iter().enumerate() {
                by_beat[i] += v;
            }
        }
        let avg: Vec<f64> = by_beat.iter().map(|&s| s as f64 / runs as f64).collect();
        println!(
            "SIM A (one mover, N=200, F=3, 4 one-hop contacts each, {runs} origins): mean members holding it after beats 1..8: {avg:.1?}; after beat 6: worst {worst}/200, mean {:.1}/200",
            sum6 as f64 / runs as f64
        );
        assert!(worst >= 190, "worst after 6 beats: {worst}/200");
    }

    #[test]
    fn simulation_200_members_all_moving_is_reported() {
        // The hard case: all 200 members have a new position every beat, so every bundle is full of news.
        let mut net = Net::new(200, 4, 99);
        let all: Vec<usize> = (0..200).collect();
        let since = (net.now + 60 - EPOCH_2026) as u32;
        let mut line = Vec::new();
        for _ in 0..8 {
            net.beat(&all);
            // Share of (holder, origin) pairs where the holder has the first beat's position or a newer one.
            let tot: usize = (0..200).map(|o| net.holders(o, since)).sum();
            line.push(tot as f64 / 200.0 / 200.0 * 100.0);
        }
        println!("SIM B (all 200 moving every beat): % of beat-1 positions held (or newer) after beats 1..8: {line:.1?}");
        assert!(line[7] > 50.0);
    }

    // ---- the geographic simulation (Sim B): 200 members in a 12 km square, all walking or driving at 3 m/s ----

    /// What the all-moving simulation measured, after beats 1..=8.
    struct GeoReport {
        /// Percent of (holder, origin) pairs where the holder has the beat-1 position or a newer one.
        all: Vec<f64>,
        /// The same for origins within 1 mile of the holder (distance at beat 1).
        near: Vec<f64>,
        /// Mean age, in beats, of the record held for origins within 1 mile (the beat-k position is age 0).
        near_age: Vec<f64>,
        snaps: usize,
        snap_bytes: usize,
    }

    const MILE_M: f64 = 1609.0;
    const GEO_BEATS: usize = 8;

    fn geo_sim(seed: u64, swaps: bool) -> GeoReport {
        let n = 200;
        let mut rng = Rng(seed);
        // Start points in a 12 km square near Boise (1e-7 degrees); velocity 3 m/s on a random heading, per second in 1e-7 degrees.
        let (lat0, lon0) = (436_000_000i64, -1_162_000_000i64);
        let start: Vec<(i64, i64)> = (0..n).map(|_| (lat0 + rng.below(1_080_000) as i64, lon0 + rng.below(1_490_000) as i64)).collect();
        let vel: Vec<(f64, f64)> = (0..n)
            .map(|_| {
                let a = (rng.below(3600) as f64 / 10.0).to_radians();
                (a.cos() * 3.0 / 0.111_32, a.sin() * 3.0 / 0.111_32 / (43.6f64).to_radians().cos())
            })
            .collect();
        let at = |i: usize, secs: f64| -> (i32, i32) { ((start[i].0 as f64 + vel[i].0 * secs) as i32, (start[i].1 as f64 + vel[i].1 * secs) as i32) };
        let old: Vec<(i32, i32)> = (0..n).map(|i| at(i, -600.0)).collect();
        let mut net = Net::with_old_positions(n, 4, seed ^ 0xabcd, &old);
        let links: Vec<Vec<usize>> = if swaps { ring_links(n, &mut rng) } else { vec![Vec::new(); n] };
        let since = (net.now + 60 - EPOCH_2026) as u32;
        let near_pairs: Vec<(usize, usize)> = (0..n)
            .flat_map(|r| (0..n).filter(move |&o| o != r).map(move |o| (r, o)))
            .filter(|&(r, o)| distance_m(at(r, 60.0), at(o, 60.0)) <= MILE_M)
            .collect();
        let mut rep = GeoReport { all: Vec::new(), near: Vec::new(), near_age: Vec::new(), snaps: 0, snap_bytes: 0 };
        for k in 1..=GEO_BEATS {
            let fixes: Vec<Option<Fix>> = (0..n)
                .map(|i| {
                    let p = at(i, 60.0 * k as f64);
                    Some(Fix { lat: p.0, lon: p.1, accuracy: 3 })
                })
                .collect();
            net.beat_fixes(&fixes, &links);
            let tot: usize = (0..n).map(|o| net.holders(o, since)).sum();
            rep.all.push(tot as f64 / (n * n) as f64 * 100.0);
            let held = near_pairs.iter().filter(|&&(r, o)| net.tables[r].get(&tg(o as u32)).is_some_and(|p| p.t >= since)).count();
            rep.near.push(held as f64 / near_pairs.len() as f64 * 100.0);
            let now_rel = (net.now - EPOCH_2026) as f64;
            let age: f64 = near_pairs.iter().map(|&(r, o)| (now_rel - net.tables[r].get(&tg(o as u32)).map_or(now_rel - 3600.0, |p| p.t as f64)) / 60.0).sum();
            rep.near_age.push(age / near_pairs.len() as f64);
        }
        rep.snaps = net.snaps;
        rep.snap_bytes = net.snap_bytes;
        rep
    }

    /// Every member linked to two others: one random ring through all members.
    fn ring_links(n: usize, rng: &mut Rng) -> Vec<Vec<usize>> {
        let mut order: Vec<usize> = (0..n).collect();
        for i in (1..n).rev() {
            order.swap(i, rng.below(i + 1));
        }
        let mut links = vec![Vec::new(); n];
        for w in 0..n {
            let (a, b) = (order[w], order[(w + 1) % n]);
            links[a].push(b);
            links[b].push(a);
        }
        links
    }

    fn mean_of(reports: &[GeoReport], f: impl Fn(&GeoReport) -> &Vec<f64>) -> Vec<f64> {
        (0..GEO_BEATS).map(|k| reports.iter().map(|r| f(r)[k]).sum::<f64>() / reports.len() as f64).collect()
    }

    #[test]
    fn simulation_200_members_all_moving_geographic() {
        let run = |swaps: bool| (0..3).map(|s| geo_sim(7 + s, swaps)).collect::<Vec<_>>();
        let (i, ii) = (run(false), run(true));
        let m = |r: &[GeoReport]| (mean_of(r, |x| &x.all), mean_of(r, |x| &x.near), mean_of(r, |x| &x.near_age));
        let ((all_i, near_i, age_i), (all_ii, near_ii, age_ii)) = (m(&i), m(&ii));
        println!("SIM B(i) priorities only, all 200 moving: all pairs % after beats 1..8: {all_i:.1?}");
        println!("SIM B(i): near (<=1 mile) pairs %: {near_i:.1?}; mean age in beats of near records: {age_i:.2?}");
        println!("SIM B(ii) priorities + swaps (2 open links each): all pairs % after beats 1..8: {all_ii:.1?}");
        println!("SIM B(ii): near (<=1 mile) pairs %: {near_ii:.1?}; mean age in beats of near records: {age_ii:.2?}");
        println!("SIM B(ii): {} snapshot frames, {} bytes in all (one swap per link, at the link open)", ii[0].snaps, ii[0].snap_bytes);
        // Measured, 3 seeds, 200 members in 12 km, 3 m/s, 60 s beats (the "before" is the same simulation with the old ranking: newest
        // first only). Before: all pairs 2.0 6.3 19.5 32.8 39.2 40.8 43.1 47.0; near pairs 1.8 5.8 18.5 31.1 37.6 39.3 41.9 45.8.
        // B(i) all  : 2.0 6.3 19.5 33.0 41.4 46.5 51.4 56.3   near: 1.8 5.8 20.4 52.2 78.2 87.4 91.3 93.6
        // B(ii) all : 3.0 10.0 25.4 36.6 43.2 48.2 53.0 57.8   near: 3.3 9.6 31.4 63.8 83.1 89.0 92.1 94.0
        // Floors, a little under what was measured.
        assert!(near_i[5] >= 82.0 && near_i[7] >= 90.0, "B(i) near: {near_i:.1?}");
        assert!(all_i[7] >= 52.0, "B(i) all: {all_i:.1?}");
        assert!(near_ii[5] >= 85.0 && near_ii[7] >= 91.0, "B(ii) near: {near_ii:.1?}");
        assert!(all_ii[7] >= 54.0, "B(ii) all: {all_ii:.1?}");
        // The swap helps most in the middle beats.
        assert!(near_ii[2] >= near_i[2] + 5.0 && near_ii[3] >= near_i[3] + 7.0, "swap gain: {near_i:.1?} vs {near_ii:.1?}");
        assert!(ii.iter().all(|r| r.snaps == 400), "every one of 200 members has 2 links, each swapped once in 8 beats");
    }

    #[test]
    fn off_is_told_to_every_member_once_and_again_to_one_that_comes_back() {
        let mut t = Table::new(tg(0), (0..9).map(tg));
        let mut b = Beat::new(0);
        let mut told: Vec<MemberTag> = Vec::new();
        let mut times = std::collections::BTreeSet::new();
        for i in 0..5 {
            for (to, recs) in b.run(&mut t, &inp(ShareState::Off, None, NOW + i)) {
                assert_eq!(recs[0].tag, tg(0));
                assert_eq!(recs[0].pos.state, SenderState::Off);
                times.insert(recs[0].pos.t);
                told.push(to);
            }
        }
        told.sort();
        assert_eq!(told, (1..9).map(tg).collect::<Vec<_>>(), "each of the 8 others once");
        assert_eq!(times.len(), 1, "the same notice each time");
        // A member that comes back is told again, alone.
        b.owe(tg(4));
        let out = b.run(&mut t, &inp(ShareState::Off, None, NOW + 10));
        assert_eq!(out.iter().map(|(to, _)| *to).collect::<Vec<_>>(), vec![tg(4)]);
        assert!(b.run(&mut t, &inp(ShareState::Off, None, NOW + 11)).is_empty());
        // Sharing: a member owed the own record gets it besides the fan-out, and the record is made anew.
        let fix = Fix { lat: 436_000_000, lon: -1_162_000_000, accuracy: 4 };
        b.max_fanout = 1;
        assert_eq!(b.run(&mut t, &inp(ShareState::Sharing, Some(fix), NOW + 20)).len(), 1);
        assert!(b.run(&mut t, &inp(ShareState::Sharing, Some(fix), NOW + 21)).is_empty(), "not due");
        b.owe(tg(7));
        let out = b.run(&mut t, &inp(ShareState::Sharing, Some(fix), NOW + 22));
        assert!(out.iter().any(|(to, r)| *to == tg(7) && r[0].tag == tg(0) && r[0].pos.fix() == Some((fix.lat, fix.lon))), "{out:?}");
        assert_eq!(b.owed().count(), 0);
    }

    #[test]
    fn a_downgrade_with_a_fix_ahead_of_the_clock_reserves_a_second_after_the_fix() {
        let mut t = Table::new(tg(0), [tg(0), tg(1)]);
        let mut b = Beat::new(0);
        let fix = Fix { lat: 436_000_000, lon: -1_162_000_000, accuracy: 12 };
        let taken = NOW + 5; // the GPS clock runs ahead of the device clock
        let first = b.run(&mut t, &Inputs { fix: Some((fix, taken)), ..inp(ShareState::Sharing, None, NOW) });
        assert_eq!(first[0].1[0].pos.precision, Precision::Exact);
        let out = b.run(&mut t, &Inputs { precision: Precision::Approx, fix: Some((fix, taken)), ..inp(ShareState::Sharing, None, NOW + 1) });
        let p = out[0].1[0].pos;
        assert_eq!(unix_time(p.t), taken, "t stays the reading time");
        assert!(b.last.unwrap().legacy_hides_exact);
        // The coordinate-free notice for older peers is dated order / 1000 whole seconds: strictly after the exact record's second.
        assert!(p.order / 1000 > taken, "notice second {} must follow the fix second {taken}", p.order / 1000);
        assert!(p.order >= taken * 1000 && p.ordering_time() > taken * 1000);
    }
}
