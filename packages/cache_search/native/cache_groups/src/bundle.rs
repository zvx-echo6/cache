//! The bundle: what one beat sends to one member, and the table of the newest record per member that it is built from.

use crate::position::{unix_time, Position, PositionError, POSITION_LEN};
use cache_store::keys::PublicKey;
use std::collections::{BTreeMap, BTreeSet, HashMap};

/// Version in the high nibble of the first byte.
pub const VERSION: u8 = 1;
pub const HEADER_LEN: usize = 15;
pub const RECORD_LEN: usize = 4 + POSITION_LEN;
/// The most a Cache payload can hold.
pub const MAX_PAYLOAD: usize = 271;
/// Records in a full bundle: (271 - 15) / 18, rounded down.
pub const MAX_RECORDS: usize = (MAX_PAYLOAD - HEADER_LEN) / RECORD_LEN;
/// A record is passed on only while it is at most this old (seconds).
pub const MAX_AGE_S: u64 = 30 * 60;
/// A record is passed on only below this many hops.
pub const MAX_HOPS: u8 = 8;
/// A record dated more than this far ahead of now is dropped (seconds).
pub const FUTURE_S: u64 = 60;
/// A record already sent to a target is not sent again for this many beats.
pub const RESEND_BEATS: u32 = 3;
/// A record counts as news (worth a send of its own) for this many beats after it is learned, counting the beat it arrived in.
pub const NEWS_BEATS: u32 = 3;

/// A member's tag on the wire: the first 4 bytes of blake3 of the device key.
pub type MemberTag = [u8; 4];

pub fn member_tag(dev: &PublicKey) -> MemberTag {
    blake3::hash(dev.as_bytes()).as_bytes()[..4].try_into().unwrap()
}

/// The first 15 bytes of a bundle.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Header {
    /// Low nibble of the first byte; none are defined yet, so a sender sets 0 and a reader rejects anything else.
    pub flags: u8,
    pub group: [u8; 8],
    /// Low 32 bits of the roster version.
    pub roster_version: u32,
    /// Low 16 bits of the key epoch.
    pub epoch: u16,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Record {
    pub tag: MemberTag,
    pub pos: Position,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BundleError {
    Empty,
    TooMany,
    TooShort,
    BadLength,
    BadVersion,
    BadFlags,
    Record(PositionError),
}

/// The Cache payload: header, then 1 to 14 records.
pub fn encode(h: &Header, records: &[Record]) -> Result<Vec<u8>, BundleError> {
    if records.is_empty() {
        return Err(BundleError::Empty);
    }
    if records.len() > MAX_RECORDS {
        return Err(BundleError::TooMany);
    }
    if h.flags > 0x0f {
        return Err(BundleError::BadFlags);
    }
    let mut v = Vec::with_capacity(HEADER_LEN + records.len() * RECORD_LEN);
    v.push(VERSION << 4 | h.flags);
    v.extend_from_slice(&h.group);
    v.extend_from_slice(&h.roster_version.to_be_bytes());
    v.extend_from_slice(&h.epoch.to_be_bytes());
    for r in records {
        v.extend_from_slice(&r.tag);
        v.extend_from_slice(&r.pos.to_bytes());
    }
    debug_assert!(v.len() <= MAX_PAYLOAD);
    Ok(v)
}

/// Reads a payload; anything malformed is an error and nothing from it is used.
pub fn decode(b: &[u8]) -> Result<(Header, Vec<Record>), BundleError> {
    if b.len() < HEADER_LEN {
        return Err(BundleError::TooShort);
    }
    if b.len() > MAX_PAYLOAD || !(b.len() - HEADER_LEN).is_multiple_of(RECORD_LEN) {
        return Err(BundleError::BadLength);
    }
    if b[0] >> 4 != VERSION {
        return Err(BundleError::BadVersion);
    }
    if b[0] & 0x0f != 0 {
        return Err(BundleError::BadFlags);
    }
    let n = (b.len() - HEADER_LEN) / RECORD_LEN;
    if n == 0 {
        return Err(BundleError::Empty);
    }
    let h = Header {
        flags: b[0] & 0x0f,
        group: b[1..9].try_into().unwrap(),
        roster_version: u32::from_be_bytes(b[9..13].try_into().unwrap()),
        epoch: u16::from_be_bytes(b[13..15].try_into().unwrap()),
    };
    let mut out = Vec::with_capacity(n);
    for c in b[HEADER_LEN..].as_chunks::<RECORD_LEN>().0 {
        let pos = Position::from_bytes(c[4..].try_into().unwrap()).map_err(BundleError::Record)?;
        out.push(Record { tag: c[..4].try_into().unwrap(), pos });
    }
    Ok((h, out))
}

#[derive(Debug, Clone, Copy)]
struct Entry {
    pos: Position,
    /// The beat number in which this record was last replaced by a newer one.
    learned: u32,
}

/// The newest record held for each member of one group, and what was sent to whom.
#[derive(Debug, Clone)]
pub struct Table {
    own: MemberTag,
    roster: BTreeSet<MemberTag>,
    entries: BTreeMap<MemberTag, Entry>,
    /// (target, member) -> (beat, t) of the last record sent.
    sent: HashMap<(MemberTag, MemberTag), (u32, u32)>,
    beat: u32,
}

impl Table {
    /// `roster` is every member tag of the current roster; this device's own may be in it.
    pub fn new(own: MemberTag, roster: impl IntoIterator<Item = MemberTag>) -> Self {
        let mut t = Self { own, roster: BTreeSet::new(), entries: BTreeMap::new(), sent: HashMap::new(), beat: 0 };
        t.set_roster(roster);
        t
    }

    /// A new roster: records of members no longer in it are dropped at once.
    pub fn set_roster(&mut self, roster: impl IntoIterator<Item = MemberTag>) {
        self.roster = roster.into_iter().collect();
        let r = &self.roster;
        self.entries.retain(|t, _| r.contains(t));
        self.sent.retain(|(a, b), _| r.contains(a) && r.contains(b));
    }

    /// Starts the next beat.
    pub fn next_beat(&mut self) {
        self.beat += 1;
        let b = self.beat;
        self.sent.retain(|_, (sb, _)| b - *sb <= RESEND_BEATS);
    }

    pub fn beat(&self) -> u32 {
        self.beat
    }

    /// Takes records received (their `hops` as the sender had them) at `now` (Unix seconds); returns how many replaced or added one.
    ///
    /// Dropped: a tag not in the roster, this device's own tag, a `t` more than 60 s ahead of `now`. A record that is not newer
    /// than the one held is ignored; on an equal `t`, fewer hops wins. The hop count is raised by one on the way in.
    pub fn ingest(&mut self, records: &[Record], now: u64) -> usize {
        let mut taken = 0;
        for r in records {
            if r.tag == self.own || !self.roster.contains(&r.tag) || unix_time(r.pos.t) > now + FUTURE_S {
                continue;
            }
            let mut pos = r.pos;
            pos.hops = pos.hops.saturating_add(1);
            let better = match self.entries.get(&r.tag) {
                None => true,
                Some(e) => pos.t > e.pos.t || (pos.t == e.pos.t && pos.hops < e.pos.hops),
            };
            if better {
                let learned = if self.entries.get(&r.tag).is_some_and(|e| e.pos.t == pos.t) { self.entries[&r.tag].learned } else { self.beat };
                self.entries.insert(r.tag, Entry { pos, learned });
                taken += 1;
            }
        }
        taken
    }

    /// The newest record held for a member.
    pub fn get(&self, tag: &MemberTag) -> Option<&Position> {
        self.entries.get(tag).map(|e| &e.pos)
    }

    /// Every other member of the roster, in tag order (the targets a beat can pick from).
    pub fn others(&self) -> Vec<MemberTag> {
        self.roster.iter().filter(|t| **t != self.own).copied().collect()
    }

    /// Members with a record, in tag order.
    pub fn known(&self) -> impl Iterator<Item = (&MemberTag, &Position)> {
        self.entries.iter().map(|(t, e)| (t, &e.pos))
    }

    /// Whether the member was last heard from 30 minutes ago or more, so its place is only "last known". `None` if never heard.
    pub fn last_known(&self, tag: &MemberTag, now: u64) -> Option<bool> {
        self.get(tag).map(|p| now.saturating_sub(unix_time(p.t)) >= MAX_AGE_S)
    }

    /// The records for one bundle to `target`, at most 14: `own` first (if any), then news newest first, then the rest newest first.
    ///
    /// News is a record learned within the last NEWS_BEATS beats. A record is left out if it is older than 30 minutes, has reached 8
    /// hops, is the target's own, or the same or a newer one was sent to this target within the last 3 beats. What is returned is
    /// counted as sent to `target`.
    pub fn bundle_for(&mut self, target: &MemberTag, own: Option<&Position>, now: u64) -> Vec<Record> {
        let mut out = Vec::with_capacity(MAX_RECORDS);
        if let Some(p) = own {
            out.push(Record { tag: self.own, pos: *p });
        }
        let beat = self.beat;
        let mut news = Vec::new();
        let mut rest = Vec::new();
        for (tag, e) in &self.entries {
            if tag == target || e.pos.hops >= MAX_HOPS || now.saturating_sub(unix_time(e.pos.t)) > MAX_AGE_S {
                continue;
            }
            if self.sent.get(&(*target, *tag)).is_some_and(|&(b, t)| beat - b < RESEND_BEATS && t >= e.pos.t) {
                continue;
            }
            let rec = Record { tag: *tag, pos: e.pos };
            if beat - e.learned < NEWS_BEATS { news.push(rec) } else { rest.push(rec) }
        }
        news.sort_by(|a, b| b.pos.t.cmp(&a.pos.t).then(a.tag.cmp(&b.tag)));
        rest.sort_by(|a, b| b.pos.t.cmp(&a.pos.t).then(a.tag.cmp(&b.tag)));
        out.extend(news.into_iter().chain(rest).take(MAX_RECORDS - out.len()));
        for r in out.iter().filter(|r| r.tag != self.own) {
            self.sent.insert((*target, r.tag), (beat, r.pos.t));
        }
        out
    }

    /// Whether any record held is news (learned within the last NEWS_BEATS beats).
    pub fn has_news(&self) -> bool {
        self.entries.values().any(|e| self.beat - e.learned < NEWS_BEATS)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::position::EPOCH_2026;
    use crate::store::Precision;

    const NOW: u64 = EPOCH_2026 + 10_000;
    fn tg(n: u8) -> MemberTag {
        [n, 0, 0, 0]
    }
    fn rec(n: u8, t: u32, hops: u8) -> Record {
        let mut pos = Position::sharing(n as i32 * 1000, 5, t, 3, Precision::Exact);
        pos.hops = hops;
        Record { tag: tg(n), pos }
    }
    fn hdr() -> Header {
        Header { flags: 0, group: [7; 8], roster_version: 0xdead_beef, epoch: 513 }
    }
    fn table() -> Table {
        Table::new(tg(0), (0..=40).map(tg))
    }

    #[test]
    fn sizes() {
        assert_eq!(HEADER_LEN, 15);
        assert_eq!(RECORD_LEN, 18);
        assert_eq!(MAX_RECORDS, 14);
        let recs: Vec<_> = (1..=14).map(|n| rec(n, 100, 0)).collect();
        let b = encode(&hdr(), &recs).unwrap();
        assert_eq!(b.len(), 15 + 14 * 18);
        assert!(b.len() <= MAX_PAYLOAD);
    }

    #[test]
    fn round_trip() {
        for n in [1usize, 2, 7, 14] {
            let recs: Vec<_> = (1..=n as u8).map(|i| rec(i, 100 + i as u32, i % 3)).collect();
            let b = encode(&hdr(), &recs).unwrap();
            assert_eq!(decode(&b).unwrap(), (hdr(), recs));
        }
        let mut r = rec(1, 5, 0);
        r.pos = Position::paused(5, EPOCH_2026 + 99);
        let b = encode(&hdr(), &[r]).unwrap();
        assert_eq!(decode(&b).unwrap().1[0].pos.pause_until(), Some(EPOCH_2026 + 99));
        assert_eq!(b[0], 0x10);
    }

    #[test]
    fn fifteen_records_do_not_fit() {
        let recs: Vec<_> = (1..=15).map(|n| rec(n, 100, 0)).collect();
        assert_eq!(encode(&hdr(), &recs), Err(BundleError::TooMany));
        assert_eq!(encode(&hdr(), &[]), Err(BundleError::Empty));
        let mut b = encode(&hdr(), &recs[..14]).unwrap();
        b.extend_from_slice(&[0u8; 18]);
        assert_eq!(decode(&b), Err(BundleError::BadLength));
    }

    #[test]
    fn malformed_is_rejected() {
        let good = encode(&hdr(), &[rec(1, 1, 0), rec(2, 2, 0)]).unwrap();
        assert!(decode(&good).is_ok());
        assert_eq!(decode(&[]), Err(BundleError::TooShort));
        assert_eq!(decode(&good[..14]), Err(BundleError::TooShort));
        for cut in [16, 20, 32, good.len() - 1] {
            assert_eq!(decode(&good[..cut]), Err(BundleError::BadLength), "cut {cut}");
        }
        assert_eq!(decode(&good[..15]), Err(BundleError::Empty));
        let mut b = good.clone();
        b[0] = 0x20;
        assert_eq!(decode(&b), Err(BundleError::BadVersion));
        b[0] = 0x00;
        assert_eq!(decode(&b), Err(BundleError::BadVersion));
        b[0] = 0x11;
        assert_eq!(decode(&b), Err(BundleError::BadFlags));
        let mut b = good.clone();
        b[15 + 4 + 12] |= 0x80;
        assert_eq!(decode(&b), Err(BundleError::Record(PositionError::ReservedBit)));
        let mut b = good.clone();
        b[15 + 4 + 12] = 3 << 5;
        assert_eq!(decode(&b), Err(BundleError::Record(PositionError::BadState)));
        let mut b = good;
        b[15 + 18 + 4] = 0x7f; // lat far past 90 degrees
        assert_eq!(decode(&b), Err(BundleError::Record(PositionError::OutOfRange)));
        assert_eq!(decode(&vec![0x10; 400]), Err(BundleError::BadLength));
        // No input panics.
        for i in 0..300u32 {
            let junk: Vec<u8> = (0..i % 290).map(|j| (i.wrapping_mul(31).wrapping_add(j * 17)) as u8).collect();
            let _ = decode(&junk);
        }
    }

    #[test]
    fn member_tag_is_the_start_of_blake3() {
        let k = cache_store::keys::SecretKey::generate().public();
        assert_eq!(member_tag(&k), blake3::hash(k.as_bytes()).as_bytes()[..4]);
    }

    #[test]
    fn newest_wins_and_hops_break_ties() {
        let mut t = table();
        let t100 = (NOW - EPOCH_2026) as u32 - 100;
        assert_eq!(t.ingest(&[rec(1, t100, 3)], NOW), 1);
        assert_eq!(t.get(&tg(1)).unwrap().hops, 4); // raised by one on the way in
        // Older: ignored. Newer: taken.
        assert_eq!(t.ingest(&[rec(1, t100 - 1, 0)], NOW), 0);
        assert_eq!(t.get(&tg(1)).unwrap().t, t100);
        assert_eq!(t.ingest(&[rec(1, t100 + 10, 6)], NOW), 1);
        assert_eq!(t.get(&tg(1)).unwrap().t, t100 + 10);
        // Equal t: fewer hops wins; the same or more hops is ignored.
        assert_eq!(t.ingest(&[rec(1, t100 + 10, 2)], NOW), 1);
        assert_eq!(t.get(&tg(1)).unwrap().hops, 3);
        assert_eq!(t.ingest(&[rec(1, t100 + 10, 2)], NOW), 0);
        assert_eq!(t.ingest(&[rec(1, t100 + 10, 5)], NOW), 0);
        assert_eq!(t.get(&tg(1)).unwrap().hops, 3);
    }

    #[test]
    fn unknown_own_and_future_are_dropped() {
        let mut t = table();
        let now_rel = (NOW - EPOCH_2026) as u32;
        assert_eq!(t.ingest(&[rec(99, now_rel, 0)], NOW), 0); // not in the roster
        assert_eq!(t.ingest(&[rec(0, now_rel, 0)], NOW), 0); // this device's own
        assert_eq!(t.ingest(&[rec(1, now_rel + 61, 0)], NOW), 0); // more than 60 s ahead
        assert_eq!(t.ingest(&[rec(1, now_rel + 60, 0)], NOW), 1); // exactly 60 s is fine
        assert!(t.get(&tg(99)).is_none() && t.get(&tg(0)).is_none());
        // Leaving the roster drops the record at once.
        t.set_roster((0..=40).filter(|&n| n != 1).map(tg));
        assert!(t.get(&tg(1)).is_none());
    }

    #[test]
    fn age_and_hop_limits_on_passing_on() {
        let mut t = table();
        let now_rel = (NOW - EPOCH_2026) as u32;
        t.ingest(&[rec(1, now_rel - 1800, 0), rec(2, now_rel - 1801, 0), rec(3, now_rel, 6), rec(4, now_rel, 7)], NOW);
        // Held hops are 1, 1, 7, 8: member 4 is at the limit, member 2 is too old.
        let ids: Vec<u8> = t.bundle_for(&tg(30), None, NOW).iter().map(|r| r.tag[0]).collect();
        assert_eq!(ids.len(), 2);
        assert!(ids.contains(&1) && ids.contains(&3));
        // They are still held, and "last known" once 30 min old.
        assert!(t.get(&tg(2)).is_some() && t.get(&tg(4)).is_some());
        assert_eq!(t.last_known(&tg(2), NOW), Some(true));
        assert_eq!(t.last_known(&tg(1), NOW), Some(true));
        assert_eq!(t.last_known(&tg(3), NOW), Some(false));
        assert_eq!(t.last_known(&tg(9), NOW), None);
    }

    #[test]
    fn ordering_and_resend_skip() {
        let mut t = table();
        let now_rel = (NOW - EPOCH_2026) as u32;
        // Old ones learned in beat 0; then two beats later two newer ones.
        t.ingest(&[rec(1, now_rel - 500, 0), rec(2, now_rel - 400, 0), rec(3, now_rel - 300, 0)], NOW);
        t.next_beat();
        t.next_beat();
        t.ingest(&[rec(4, now_rel - 50, 0), rec(5, now_rel - 20, 0)], NOW);
        let own = Position::sharing(1, 1, now_rel, 1, Precision::Exact);
        let b = t.bundle_for(&tg(30), Some(&own), NOW);
        let order: Vec<u8> = b.iter().map(|r| r.tag[0]).collect();
        // Own first, news newest first (5, 4), then the rest newest first (3, 2, 1).
        assert_eq!(order, vec![0, 5, 4, 3, 2, 1]);
        // The same target gets none of them for 3 beats; another target still gets them.
        t.next_beat();
        assert_eq!(t.bundle_for(&tg(30), Some(&own), NOW).len(), 1);
        assert_eq!(t.bundle_for(&tg(31), None, NOW).len(), 5);
        t.next_beat();
        t.next_beat();
        assert_eq!(t.bundle_for(&tg(30), None, NOW).len(), 5);
        // A newer record for the same member is sent again at once.
        t.ingest(&[rec(5, now_rel - 10, 0)], NOW);
        let again = t.bundle_for(&tg(30), None, NOW);
        assert_eq!(again.len(), 1);
        assert_eq!(again[0].pos.t, now_rel - 10);
        // A target never gets its own record back.
        assert!(t.bundle_for(&tg(5), None, NOW).iter().all(|r| r.tag != tg(5)));
    }

    #[test]
    fn a_bundle_holds_at_most_14() {
        let mut t = table();
        let now_rel = (NOW - EPOCH_2026) as u32;
        let all: Vec<_> = (1..=30).map(|n| rec(n, now_rel - n as u32, 0)).collect();
        t.ingest(&all, NOW);
        let own = Position::sharing(1, 1, now_rel, 1, Precision::Exact);
        let b = t.bundle_for(&tg(40), Some(&own), NOW);
        assert_eq!(b.len(), 14);
        assert_eq!(b[0].tag, tg(0));
        assert!(encode(&hdr(), &b).is_ok());
    }
}
