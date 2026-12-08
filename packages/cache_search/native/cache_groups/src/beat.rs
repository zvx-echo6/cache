//! The beat: how long it is, when this device sends inside it, who gets the bundle, and what goes in it. No clock and no network:
//! every time is a parameter.

use crate::bundle::{MemberTag, Record, Table};
use crate::position::{own_record, Fix, LastSent, Position};
use crate::roster::GroupId;
use crate::store::{Precision, ShareState};
use cache_store::keys::PublicKey;

pub const MIN_BEAT_MS: u64 = 30_000;
pub const MAX_BEAT_MS: u64 = 900_000;
/// Members up to this number do not lengthen the beat.
pub const FREE_MEMBERS: usize = 40;
pub const JITTER_MS: i64 = 500;
pub const MAX_FANOUT: usize = 3;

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
    let f = others.len().min(MAX_FANOUT);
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
    /// The latest fix, if any.
    pub fix: Option<Fix>,
    pub precision: Precision,
    /// Members reachable one hop away.
    pub one_hop: &'a [MemberTag],
    /// Random bits for choosing the one-hop target.
    pub pick: u64,
    /// Unix seconds.
    pub now: u64,
}

/// One group's sender side: what was last sent of the own position and where the round-robin stands.
#[derive(Debug, Clone)]
pub struct Beat {
    pub last: Option<LastSent>,
    cursor: usize,
}

impl Beat {
    /// `seed` starts the round-robin somewhere different on each device (for example from the slot hash).
    pub fn new(seed: u64) -> Self {
        Self { last: None, cursor: seed as usize }
    }

    /// One beat at `now` (Unix seconds). Returns the bundles to send, each with its target; the caller frames them with a
    /// [`crate::bundle::Header`] and sends them.
    ///
    /// - Off: nothing at all.
    /// - Own record due (see [`own_record`]): it goes first in every bundle.
    /// - Otherwise a bundle is sent only if the table holds news.
    pub fn run(&mut self, table: &mut Table, i: &Inputs) -> Vec<(MemberTag, Vec<Record>)> {
        let Inputs { share, fix, precision, one_hop, pick, now } = *i;
        table.next_beat();
        if share == ShareState::Off {
            return Vec::new();
        }
        let own: Option<Position> = own_record(share, fix.as_ref(), precision, self.last.as_ref(), now);
        if own.is_none() && !table.has_news() {
            return Vec::new();
        }
        let others = table.others();
        if others.is_empty() {
            return Vec::new();
        }
        let targets = pick_targets(&others, one_hop, pick, &mut self.cursor);
        if let Some(p) = &own {
            self.last = Some(LastSent::of(p, now));
        }
        targets
            .into_iter()
            .filter_map(|t| {
                let b = table.bundle_for(&t, own.as_ref(), now);
                (!b.is_empty()).then_some((t, b))
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bundle::{decode, encode, Header};
    use crate::position::EPOCH_2026;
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
        Inputs { share, fix, precision: Precision::Exact, one_hop: &[], pick: 0, now }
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
        // Off: nothing, even with news waiting.
        t.ingest(&[Record { tag: tg(1), pos: Position::sharing(1, 1, (NOW - EPOCH_2026) as u32, 1, ex) }], NOW);
        assert!(b.run(&mut t, &inp(ShareState::Off, Some(fix), NOW)).is_empty());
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
    }

    impl Net {
        /// `n` members; each has `contacts` random others one hop away. Everyone already holds everyone's record from 10 minutes ago.
        fn new(n: usize, contacts: usize, seed: u64) -> Self {
            let mut rng = Rng(seed);
            let now = NOW;
            let tables = (0..n).map(|i| Table::new(tg(i as u32), (0..n as u32).map(tg))).collect();
            let hop = (0..n).map(|i| (0..contacts).map(|_| tg(((i + 1 + rng.below(n - 1)) % n) as u32)).collect()).collect();
            let beats = (0..n).map(|_| Beat::new(rng.next())).collect();
            let mut net = Self { tables, beats, hop, rng, now, n };
            let old = (now - EPOCH_2026) as u32 - 600;
            for i in 0..n {
                let recs: Vec<Record> = (0..n).filter(|&j| j != i).map(|j| Record { tag: tg(j as u32), pos: Position::sharing(j as i32, 0, old, 1, Precision::Exact) }).collect();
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
            self.now += 60;
            let mut mail: Vec<(usize, Vec<Record>)> = Vec::new();
            for i in 0..self.n {
                let fix = Fix { lat: 436_000_000 + (self.now - NOW) as i32 * 100, lon: -1_162_000_000, accuracy: 3 };
                let pick = self.rng.next();
                let fix_in = moving.contains(&i).then_some(fix);
                let hop = self.hop[i].clone();
                let out = self.beats[i].run(&mut self.tables[i], &Inputs { share: ShareState::Sharing, fix: fix_in, precision: Precision::Exact, one_hop: &hop, pick, now: self.now });
                for (target, recs) in out {
                    let h = Header { flags: 0, group: [0; 8], roster_version: 1, epoch: 0 };
                    let (_, back) = decode(&encode(&h, &recs).unwrap()).unwrap();
                    mail.push(((u32::from_be_bytes(target) - 1) as usize, back));
                }
            }
            for (to, recs) in mail {
                self.tables[to].ingest(&recs, self.now);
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
}
