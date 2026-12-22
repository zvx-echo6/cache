//! The bundle: what one beat sends to one member, and the table of the newest record per member that it is built from.

use crate::position::{cell, distance_m, unix_time, Position, PositionError, MOVE_M, POSITION_LEN};
use crate::store::Precision;
use std::cmp::Reverse;
use cache_store::keys::{PublicKey, SecretKey, Signature};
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
/// Flag bit (low nibble of the first byte) of a whole-table snapshot frame; a bundle has none.
pub const SNAPSHOT_FLAG: u8 = 0x01;
/// The most records one snapshot frame holds (36,015 bytes with the header).
pub const MAX_SNAPSHOT_RECORDS: usize = 2000;
/// Rings of the "near the target" rank, in metres: a record whose fix is closer than 1.6 km to the target ranks first, then 3.2, 6.4 and
/// 12.8 km; anything farther, without a fix, or with no known position for the target shares the last ring.
pub const RING_M: [f64; 4] = [1600.0, 3200.0, 6400.0, 12_800.0];

/// Version of a bundle whose records are each signed by the member they are about ([`encode_signed`]).
pub const SIGNED_VERSION: u8 = 2;
/// A signed record: the member tag, the position, and the member's signature.
pub const SIGNED_RECORD_LEN: usize = RECORD_LEN + 64;
/// Records in a full signed bundle: (271 - 15) / 82, rounded down.
pub const MAX_SIGNED_RECORDS: usize = (MAX_PAYLOAD - HEADER_LEN) / SIGNED_RECORD_LEN;
/// Signed records with a separate ordering time for sharing changes.
const ORDERED_VERSION: u8 = 3;
pub const ORDER_LEN: usize = 8;
const ORDERED_RECORD_LEN: usize = SIGNED_RECORD_LEN + ORDER_LEN;
pub const MAX_ORDERED_RECORDS: usize = (MAX_PAYLOAD - HEADER_LEN) / ORDERED_RECORD_LEN;
/// The start of what a record's signature covers.
const RECORD_SIGN_PREFIX: &[u8] = b"cache group position v2";

/// A member's signature of one of its own records ([`sign_record`]).
pub type RecordSig = [u8; 64];

/// A record as read from a bundle, with its signature when the bundle is a signed one (version 2).
pub type MaybeSigned = (Record, Option<RecordSig>);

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

/// What a record's signature covers: the group (all 16 bytes), the member tag and the record with its hop count left out (the hop count
/// is raised on the way and is the one thing a member passing the record on changes). The time in it orders a member's records.
fn record_message(group: &[u8; 16], r: &Record) -> Vec<u8> {
    let mut pos = r.pos;
    pos.hops = 0;
    let mut m = RECORD_SIGN_PREFIX.to_vec();
    m.extend_from_slice(group);
    m.extend_from_slice(&r.tag);
    m.extend_from_slice(&pos.to_bytes());
    if pos.order != 0 {
        m.extend_from_slice(&pos.order.to_be_bytes());
    }
    m
}

/// `key`'s signature of its own record `r` in the group `group`.
pub fn sign_record(key: &SecretKey, group: &[u8; 16], r: &Record) -> RecordSig {
    key.sign(&record_message(group, r)).to_bytes()
}

/// Whether `sig` is `dev`'s signature of the record `r` in `group`, and `r` is `dev`'s own (its tag).
pub fn record_signed_by(dev: &PublicKey, group: &[u8; 16], r: &Record, sig: &RecordSig) -> bool {
    r.tag == member_tag(dev) && dev.verify(&record_message(group, r), &Signature::from_bytes(sig)).is_ok()
}

/// A signed bundle (version 2): the header, then 1 to 3 records of 82 bytes (tag, position, the member's signature).
pub fn encode_signed(h: &Header, records: &[(Record, RecordSig)]) -> Result<Vec<u8>, BundleError> {
    encode_signed_version(h, records, false)
}

pub fn encode_ordered(h: &Header, records: &[(Record, RecordSig)]) -> Result<Vec<u8>, BundleError> {
    encode_signed_version(h, records, true)
}

fn encode_signed_version(h: &Header, records: &[(Record, RecordSig)], ordered: bool) -> Result<Vec<u8>, BundleError> {
    if records.is_empty() {
        return Err(BundleError::Empty);
    }
    let len = if ordered { ORDERED_RECORD_LEN } else { SIGNED_RECORD_LEN };
    if records.len() > (MAX_PAYLOAD - HEADER_LEN) / len {
        return Err(BundleError::TooMany);
    }
    if h.flags != 0 || records.iter().any(|(r, _)| (r.pos.order != 0) != ordered) {
        return Err(BundleError::BadFlags);
    }
    let mut v = Vec::with_capacity(HEADER_LEN + records.len() * len);
    v.push(if ordered { ORDERED_VERSION } else { SIGNED_VERSION } << 4);
    v.extend_from_slice(&h.group);
    v.extend_from_slice(&h.roster_version.to_be_bytes());
    v.extend_from_slice(&h.epoch.to_be_bytes());
    for (r, s) in records {
        v.extend_from_slice(&r.tag);
        v.extend_from_slice(&r.pos.to_bytes());
        if ordered {
            v.extend_from_slice(&r.pos.order.to_be_bytes());
        }
        v.extend_from_slice(s);
    }
    debug_assert!(v.len() <= MAX_PAYLOAD);
    Ok(v)
}

/// Reads a bundle. Version 1 records are unsigned, version 2 records are signed, and version 3 also carries a signed ordering time.
/// The receiver checks signatures against the roster. Malformed bundles are rejected as a whole.
pub fn decode_any(b: &[u8]) -> Result<(Header, Vec<MaybeSigned>), BundleError> {
    if b.first().is_some_and(|v| v >> 4 == VERSION) {
        let (h, recs) = decode(b)?;
        return Ok((h, recs.into_iter().map(|r| (r, None)).collect()));
    }
    if b.len() < HEADER_LEN {
        return Err(BundleError::TooShort);
    }
    let len = if b[0] >> 4 == ORDERED_VERSION { ORDERED_RECORD_LEN } else { SIGNED_RECORD_LEN };
    if b.len() > MAX_PAYLOAD || !(b.len() - HEADER_LEN).is_multiple_of(len) {
        return Err(BundleError::BadLength);
    }
    if b[0] >> 4 != SIGNED_VERSION && b[0] >> 4 != ORDERED_VERSION {
        return Err(BundleError::BadVersion);
    }
    if b[0] & 0x0f != 0 {
        return Err(BundleError::BadFlags);
    }
    let h = peek_header(b)?;
    let mut out = Vec::new();
    for c in b[HEADER_LEN..].chunks_exact(len) {
        let mut pos = Position::from_bytes(c[4..RECORD_LEN].try_into().unwrap()).map_err(BundleError::Record)?;
        let sig = len - 64;
        if len == ORDERED_RECORD_LEN {
            pos.order = u64::from_be_bytes(c[RECORD_LEN..sig].try_into().unwrap());
            if pos.order == 0 || pos.order < unix_time(pos.t) * 1000 {
                return Err(BundleError::BadFlags);
            }
        }
        out.push((Record { tag: c[..4].try_into().unwrap(), pos }, Some(c[sig..].try_into().unwrap())));
    }
    if out.is_empty() {
        return Err(BundleError::Empty);
    }
    Ok((h, out))
}

/// The header alone, from the first 15 bytes of a bundle, or a snapshot frame.
/// Whether the rest is well formed is for [`decode`] to say.
pub fn peek_header(b: &[u8]) -> Result<Header, BundleError> {
    if b.len() < HEADER_LEN {
        return Err(BundleError::TooShort);
    }
    if !matches!(b[0] >> 4, VERSION | SIGNED_VERSION | ORDERED_VERSION) {
        return Err(BundleError::BadVersion);
    }
    Ok(Header {
        flags: b[0] & 0x0f,
        group: b[1..9].try_into().unwrap(),
        roster_version: u32::from_be_bytes(b[9..13].try_into().unwrap()),
        epoch: u16::from_be_bytes(b[13..15].try_into().unwrap()),
    })
}

/// Reads a payload; anything malformed is an error and nothing from it is used.
pub fn decode(b: &[u8]) -> Result<(Header, Vec<Record>), BundleError> {
    read(b, 0, MAX_PAYLOAD)
}

/// Reads a snapshot frame (see [`Table::snapshot`]): the 15-byte header with [`SNAPSHOT_FLAG`] set, then 1 to 2,000 records.
pub fn decode_snapshot(b: &[u8]) -> Result<(Header, Vec<Record>), BundleError> {
    read(b, SNAPSHOT_FLAG, HEADER_LEN + MAX_SNAPSHOT_RECORDS * RECORD_LEN)
}

fn read(b: &[u8], flags: u8, max_len: usize) -> Result<(Header, Vec<Record>), BundleError> {
    if b.len() < HEADER_LEN {
        return Err(BundleError::TooShort);
    }
    if b.len() > max_len || !(b.len() - HEADER_LEN).is_multiple_of(RECORD_LEN) {
        return Err(BundleError::BadLength);
    }
    if b[0] >> 4 != VERSION {
        return Err(BundleError::BadVersion);
    }
    if b[0] & 0x0f != flags {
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

/// How a record ranks in a bundle (smaller first): rest not news, not moving, ring, newest, tag.
type RankKey = (bool, bool, usize, Reverse<u32>, MemberTag);

#[derive(Debug, Clone, Copy)]
struct Entry {
    pos: Position,
    /// The record this one replaced, kept to tell whether the member is moving.
    prev: Option<Position>,
    /// The beat number in which this record was last replaced by a newer one.
    learned: u32,
}

fn position_key(p: &Position) -> (u64, u8, u32) {
    (p.ordering_time(), p.privacy_rank(), p.t)
}

fn valid_time(p: &Position, now: u64) -> bool {
    p.ordering_time() <= (now + FUTURE_S) * 1000 + 999
}

/// The newest record held for each member of one group, and what was sent to whom.
#[derive(Debug, Clone)]
pub struct Table {
    own: MemberTag,
    /// Each unambiguous tag and its full device key when supplied by the caller.
    roster: BTreeMap<MemberTag, Option<PublicKey>>,
    entries: BTreeMap<MemberTag, Entry>,
    /// The member's own signature of the record held for it, when it came with one ([`Table::ingest_signed`]).
    sigs: BTreeMap<MemberTag, RecordSig>,
    /// Signed bundles: only records with their member's signature are passed on, at most [`MAX_SIGNED_RECORDS`] a bundle.
    signed: bool,
    /// (target, member) -> (beat, position) of the last record sent.
    sent: HashMap<(MemberTag, MemberTag), (u32, Position)>,
    beat: u32,
}

impl Table {
    /// `roster` is every member tag of the current roster; this device's own may be in it.
    pub fn new(own: MemberTag, roster: impl IntoIterator<Item = MemberTag>) -> Self {
        let mut t = Self { own, roster: BTreeMap::new(), entries: BTreeMap::new(), sigs: BTreeMap::new(), signed: false, sent: HashMap::new(), beat: 0 };
        t.set_roster(roster);
        t
    }

    /// A new roster: records of members no longer in it are dropped at once. A tag two members of the roster share (a tag is 4 bytes of
    /// the key's hash, so a member could make a key to match another's) says nothing for sure about either: it is left out, so no record
    /// with it is held, taken or passed on.
    pub fn set_roster(&mut self, roster: impl IntoIterator<Item = MemberTag>) {
        self.set_tagged_members(roster.into_iter().map(|tag| (tag, None)));
    }

    /// Install the current device keys so a replacement at the same tag starts without its predecessor's records.
    pub fn set_members(&mut self, members: impl IntoIterator<Item = PublicKey>) {
        self.set_tagged_members(members.into_iter().map(|dev| (member_tag(&dev), Some(dev))));
    }

    fn set_tagged_members(&mut self, members: impl IntoIterator<Item = (MemberTag, Option<PublicKey>)>) {
        let mut next = BTreeMap::new();
        let mut ambiguous = BTreeSet::new();
        for (tag, owner) in members {
            if next.insert(tag, owner).is_some() {
                ambiguous.insert(tag);
            }
        }
        for tag in ambiguous {
            next.remove(&tag);
        }
        let same_owner = |tag: &MemberTag| next.get(tag).is_some_and(|owner| self.roster.get(tag) == Some(owner));
        self.entries.retain(|tag, _| same_owner(tag));
        self.sigs.retain(|tag, _| same_owner(tag));
        self.sent.retain(|(from, to), _| same_owner(from) && same_owner(to));
        self.roster = next;
    }

    /// The device owning an unambiguous tag in a roster installed with full device keys.
    pub fn member_key(&self, tag: &MemberTag) -> Option<&PublicKey> {
        self.roster.get(tag)?.as_ref()
    }

    /// Signed bundles from now on: a bundle passes on only records that came with their member's signature, at most
    /// [`MAX_SIGNED_RECORDS`] (this device's own is signed by the caller).
    pub fn set_signed(&mut self, on: bool) {
        self.signed = on;
    }

    /// The member's own signature of the record held for it, if it came with one.
    pub fn sig(&self, tag: &MemberTag) -> Option<RecordSig> {
        self.sigs.get(tag).copied()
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
    /// than the one held is ignored. At equal order, less revealing wins before hop count. The hop count is raised on the way in.
    pub fn ingest(&mut self, records: &[Record], now: u64) -> usize {
        let with: Vec<(Record, Option<RecordSig>)> = records.iter().map(|r| (*r, None)).collect();
        self.ingest_signed(&with, now)
    }

    /// [`Table::ingest`], each record with its member's signature when it has one (the caller has checked it): a record taken keeps it,
    /// to pass it on.
    pub fn ingest_signed(&mut self, records: &[(Record, Option<RecordSig>)], now: u64) -> usize {
        let mut taken = 0;
        for (r, sig) in records {
            if r.tag == self.own || !self.roster.contains_key(&r.tag) || !valid_time(&r.pos, now) {
                continue;
            }
            let mut pos = r.pos;
            pos.hops = pos.hops.saturating_add(1);
            let better = match self.entries.get(&r.tag) {
                None => true,
                Some(e) => (position_key(&pos), Reverse(pos.hops)) > (position_key(&e.pos), Reverse(e.pos.hops)),
            };
            if better {
                let (learned, prev) = match self.entries.get(&r.tag) {
                    Some(e) if position_key(&e.pos) == position_key(&pos) => (e.learned, e.prev),
                    Some(e) => (self.beat, Some(e.pos)),
                    None => (self.beat, None),
                };
                self.entries.insert(r.tag, Entry { pos, prev, learned });
                match sig {
                    Some(s) => self.sigs.insert(r.tag, *s),
                    None => self.sigs.remove(&r.tag),
                };
                taken += 1;
            }
        }
        taken
    }

    /// Every record held, as the saved form of the table (a device keeps it across a restart): the member, the record as received and
    /// its hop count. Nothing about what was sent to whom is kept.
    pub fn records(&self) -> Vec<Record> {
        self.entries.iter().map(|(tag, e)| Record { tag: *tag, pos: e.pos }).collect()
    }

    /// [`Table::records`], each with its member's signature when it is held with one.
    pub fn records_signed(&self) -> Vec<MaybeSigned> {
        self.entries.iter().map(|(tag, e)| (Record { tag: *tag, pos: e.pos }, self.sigs.get(tag).copied())).collect()
    }

    /// Puts back records [`Table::records`] gave, at `now` (Unix seconds), into an empty or a younger table: a record is taken when
    /// it is for a member of the roster (not this device), not more than 60 s ahead of `now`, and newer than the one held. They go back
    /// as they were saved (the hop count is not raised) and are not news. How old a record is does not decide here: one older than 30
    /// minutes is kept and shown as last known, and is never passed on (see [`Table::bundle_for`]). Returns how many were taken.
    pub fn restore(&mut self, records: &[Record], now: u64) -> usize {
        let with: Vec<MaybeSigned> = records.iter().map(|r| (*r, None)).collect();
        self.restore_signed(&with, now)
    }

    /// [`Table::restore`], each record with its member's signature when it was saved with one (the caller has checked it): it is kept, so
    /// the record is passed on after a restart as before it.
    pub fn restore_signed(&mut self, records: &[MaybeSigned], now: u64) -> usize {
        // "Not news" is a learned beat NEWS_BEATS back: the table's own beat must be at least that far on.
        self.beat = self.beat.max(NEWS_BEATS);
        let learned = self.beat - NEWS_BEATS;
        let mut taken = 0;
        for (r, sig) in records {
            if r.tag == self.own || !self.roster.contains_key(&r.tag) || !valid_time(&r.pos, now) {
                continue;
            }
            if self.entries.get(&r.tag).is_some_and(|e| position_key(&e.pos) >= position_key(&r.pos)) {
                continue;
            }
            self.entries.insert(r.tag, Entry { pos: r.pos, prev: None, learned });
            match sig {
                Some(s) => self.sigs.insert(r.tag, *s),
                None => self.sigs.remove(&r.tag),
            };
            taken += 1;
        }
        taken
    }

    /// The newest record held for a member.
    pub fn get(&self, tag: &MemberTag) -> Option<&Position> {
        self.entries.get(tag).map(|e| &e.pos)
    }

    /// Every other member of the roster, in tag order (the targets a beat can pick from).
    pub fn others(&self) -> Vec<MemberTag> {
        self.roster.keys().filter(|t| **t != self.own).copied().collect()
    }

    /// Members with a record, in tag order.
    pub fn known(&self) -> impl Iterator<Item = (&MemberTag, &Position)> {
        self.entries.iter().map(|(t, e)| (t, &e.pos))
    }

    /// Whether the member was last heard from 30 minutes ago or more, so its place is only "last known". `None` if never heard.
    pub fn last_known(&self, tag: &MemberTag, now: u64) -> Option<bool> {
        self.get(tag).map(|p| now.saturating_sub(unix_time(p.t)) >= MAX_AGE_S)
    }

    /// Whether the member is moving: its last two records, both sharing a fix and at most 30 minutes apart, differ by more than 100 m
    /// (Approximate: by a grid cell). The newer one must itself be at most 30 minutes old, which `bundle_for` already requires.
    fn is_moving(e: &Entry) -> bool {
        let Some(prev) = e.prev else { return false };
        let (Some(a), Some(b)) = (prev.fix(), e.pos.fix()) else { return false };
        if e.pos.t.saturating_sub(prev.t) as u64 > MAX_AGE_S {
            return false;
        }
        if prev.precision == Precision::Approx || e.pos.precision == Precision::Approx {
            cell(a.0, a.1) != cell(b.0, b.1)
        } else {
            distance_m(a, b) > MOVE_M
        }
    }

    /// Whether the member is moving, by the rule of `bundle_for`'s first rank.
    pub fn moving(&self, tag: &MemberTag) -> bool {
        self.entries.get(tag).is_some_and(Self::is_moving)
    }

    /// The ring (0 nearest) of a record's fix around the target's last known position; the last ring when either is unknown.
    fn ring(target_at: Option<(i32, i32)>, e: &Entry) -> usize {
        match (target_at, e.pos.fix()) {
            (Some(t), Some(p)) => {
                let d = distance_m(t, p);
                RING_M.iter().position(|&r| d < r).unwrap_or(RING_M.len())
            }
            _ => RING_M.len(),
        }
    }

    /// The records for one bundle to `target`, at most 14: `own` first (if any), then news, then the rest.
    ///
    /// News is a record learned within the last NEWS_BEATS beats. Within news, and within the rest, records are ranked by
    /// 1. members moving (see [`Table::moving`]) before members standing still;
    /// 2. then nearer to the target's own last known position first, in rings of 1.6, 3.2, 6.4 and 12.8 km (no known position for
    ///    the target, or no fix in the record: the last ring);
    /// 3. then newest first (ties by tag).
    ///
    /// A record is left out if it is older than 30 minutes, has reached 8 hops, is the target's own, or the same or a newer one was
    /// sent to this target within the last 3 beats. What is returned is counted as sent to `target`.
    pub fn bundle_for(&mut self, target: &MemberTag, own: Option<&Position>, now: u64) -> Vec<Record> {
        let cap = if self.signed { MAX_SIGNED_RECORDS } else { MAX_RECORDS };
        let mut out = Vec::with_capacity(cap);
        if let Some(p) = own {
            out.push(Record { tag: self.own, pos: *p });
        }
        let beat = self.beat;
        let target_at = self.entries.get(target).and_then(|e| e.pos.fix());
        // (is news, not moving, ring, newest first, tag)
        let mut ranked: Vec<(RankKey, Record)> = Vec::new();
        for (tag, e) in &self.entries {
            if tag == target || e.pos.hops >= MAX_HOPS || now.saturating_sub(unix_time(e.pos.t)) > MAX_AGE_S {
                continue;
            }
            if self.signed && !self.sigs.contains_key(tag) {
                continue;
            }
            if self.sent.get(&(*target, *tag)).is_some_and(|&(b, p)| beat - b < RESEND_BEATS && position_key(&p) >= position_key(&e.pos)) {
                continue;
            }
            let key = (beat - e.learned >= NEWS_BEATS, !Self::is_moving(e), Self::ring(target_at, e), Reverse(e.pos.t), *tag);
            ranked.push((key, Record { tag: *tag, pos: e.pos }));
        }
        ranked.sort_by_key(|a| a.0);
        out.extend(ranked.into_iter().map(|(_, r)| r).take(cap - out.len()));
        for r in out.iter().filter(|r| r.tag != self.own) {
            self.sent.insert((*target, r.tag), (beat, r.pos));
        }
        out
    }

    /// Every record that can be passed on, as one frame for a whole-table swap over an open link (carried as a Resource by the
    /// caller): the 15-byte header (`h` with [`SNAPSHOT_FLAG`] set in place of its flags) and then up to 2,000 records of 18 bytes,
    /// `own` first, the rest newest first. Passable means the same as for a bundle (at most 30 minutes old, below 8 hops), without
    /// the resend rule. `None` if there is nothing to send. Sending it does not count as "sent" for the bundle rule.
    pub fn snapshot(&self, h: &Header, own: Option<&Position>, now: u64) -> Option<Vec<u8>> {
        let mut recs: Vec<Record> = own.map(|p| Record { tag: self.own, pos: *p }).into_iter().collect();
        let mut rest: Vec<Record> = self
            .entries
            .iter()
            .filter(|(_, e)| e.pos.hops < MAX_HOPS && now.saturating_sub(unix_time(e.pos.t)) <= MAX_AGE_S)
            .map(|(tag, e)| Record { tag: *tag, pos: e.pos })
            .collect();
        rest.sort_by(|a, b| b.pos.t.cmp(&a.pos.t).then(a.tag.cmp(&b.tag)));
        recs.extend(rest);
        recs.truncate(MAX_SNAPSHOT_RECORDS);
        if recs.is_empty() {
            return None;
        }
        let mut v = Vec::with_capacity(HEADER_LEN + recs.len() * RECORD_LEN);
        v.push(VERSION << 4 | SNAPSHOT_FLAG);
        v.extend_from_slice(&h.group);
        v.extend_from_slice(&h.roster_version.to_be_bytes());
        v.extend_from_slice(&h.epoch.to_be_bytes());
        for r in &recs {
            v.extend_from_slice(&r.tag);
            v.extend_from_slice(&r.pos.to_bytes());
        }
        Some(v)
    }

    /// Takes a snapshot frame received at `now`: every record gets the same checks and the same hop raise as in [`Table::ingest`]. Returns
    /// the header (the caller checks the group, roster version and epoch against its own, as for a bundle) and how many records
    /// replaced or added one. A malformed frame is an error and nothing from it is used.
    pub fn ingest_snapshot(&mut self, bytes: &[u8], now: u64) -> Result<(Header, usize), BundleError> {
        let (h, recs) = decode_snapshot(bytes)?;
        let taken = self.ingest(&recs, now);
        Ok((h, taken))
    }

    /// Whether any record held is news (learned within the last NEWS_BEATS beats).
    pub fn has_news(&self) -> bool {
        self.entries.values().any(|e| self.beat - e.learned < NEWS_BEATS)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::position::{snap, EPOCH_2026};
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
    fn equal_time_legacy_downgrade_wins_and_is_forwarded_over_the_old_record() {
        let mut table = table();
        let exact = rec(1, 10_000, 0);
        assert_eq!(table.ingest(&[exact], NOW), 1);
        assert_eq!(table.bundle_for(&tg(2), None, NOW).len(), 1);
        let (lat, lon) = snap(exact.pos.lat, exact.pos.lon);
        let coarser = Record {
            tag: exact.tag,
            pos: Position { hops: 2, ..Position::sharing(lat, lon, exact.pos.t, 10, Precision::Approx) },
        };
        assert_eq!(table.ingest(&[coarser], NOW), 1);
        assert_eq!(table.ingest(&[exact], NOW), 0);
        let passed_on = table.bundle_for(&tg(2), None, NOW);
        assert_eq!(passed_on[0].pos.precision, Precision::Approx);
        assert_eq!(passed_on[0].pos.t, exact.pos.t);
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
    // ---- capacity: priorities and snapshots ----

    const L: i32 = 436_000_000;
    const LON: i32 = -1_162_000_000;
    /// 1e-7 degrees of latitude per 100 m, about.
    const M100: i32 = 8_983;

    fn at(n: u8, t: u32, lat: i32, lon: i32) -> Record {
        Record { tag: tg(n), pos: Position::sharing(lat, lon, t, 3, Precision::Exact) }
    }
    fn order(v: &[Record]) -> Vec<u8> {
        v.iter().map(|r| r.tag[0]).collect()
    }

    #[test]
    fn moving_means_over_100_m_or_a_grid_cell_within_30_minutes() {
        let now_rel = (NOW - EPOCH_2026) as u32;
        let still = |first: Record, second: Record| {
            let mut t = table();
            t.ingest(&[first], NOW);
            t.ingest(&[second], NOW);
            t.moving(&tg(1))
        };
        assert!(still(at(1, now_rel - 100, L, LON), at(1, now_rel, L + M100 * 102 / 100, LON)));
        assert!(!still(at(1, now_rel - 100, L, LON), at(1, now_rel, L + M100 * 97 / 100, LON)));
        // Only one record: not moving. A first record that is itself a pause notice or too far back does not count.
        let mut t = table();
        t.ingest(&[at(1, now_rel, L, LON)], NOW);
        assert!(!t.moving(&tg(1)) && !t.moving(&tg(9)));
        let paused = Record { tag: tg(1), pos: Position::paused(now_rel - 100, EPOCH_2026 + 99_999) };
        assert!(!still(paused, at(1, now_rel, L + 10 * M100, LON)));
        assert!(!still(at(1, now_rel - 1990, L, LON), at(1, now_rel - 10, L + 10 * M100, LON)));
        assert!(still(at(1, now_rel - 1700, L, LON), at(1, now_rel - 10, L + 10 * M100, LON)));
        // Approximate: a change of grid cell, not 100 m.
        let (clat, clon) = snap(L, LON);
        let ap = |lat, lon, t| Record { tag: tg(1), pos: Position::sharing(lat, lon, t, 3, Precision::Approx) };
        assert!(!still(ap(clat, clon, now_rel - 100), ap(clat + 1000, clon + 1000, now_rel)));
        assert!(still(ap(clat, clon, now_rel - 100), ap(clat + 200_000, clon, now_rel)));
        // A record that arrives twice (equal t, fewer hops) does not make the member look still.
        let mut t = table();
        t.ingest(&[at(1, now_rel - 100, L, LON), at(1, now_rel, L + 10 * M100, LON)], NOW);
        t.ingest(&[at(1, now_rel, L + 10 * M100, LON)], NOW);
        assert!(t.moving(&tg(1)));
    }

    #[test]
    fn bundles_rank_moving_then_near_then_newest_inside_news_and_inside_the_rest() {
        let now_rel = (NOW - EPOCH_2026) as u32;
        let far = L + 9_000_000; // about 100 km north
        let build = |aged: bool| {
            let mut t = table();
            // The target (30) is at (L, LON). Members 1..=5 have an earlier record, then a current one.
            let mut firsts = vec![at(30, now_rel - 5, L, LON)];
            let seconds = [
                at(1, now_rel - 10, L + 1000, LON),      // still, near, newest of the still ones
                at(2, now_rel - 9, far + M100 * 3, LON), // moving, far
                at(3, now_rel - 20, L + 5000 + M100 * 3, LON), // moving, near
                at(4, now_rel - 8, far, LON),            // still, far, newest overall
                at(5, now_rel - 30, L + 2000, LON),      // still, near, older than 1
            ];
            let prev = [L + 1000, far, L + 5000, far, L + 2000];
            for (i, s) in seconds.iter().enumerate() {
                firsts.push(at(s.tag[0], now_rel - 700 - i as u32, prev[i], LON));
            }
            t.ingest(&firsts, NOW);
            if aged {
                for _ in 0..3 {
                    t.next_beat();
                }
            }
            t.ingest(&seconds, NOW);
            t
        };
        // All news: moving near, moving far, then still near newest first (1, 5), then still far (4).
        let mut t = build(false);
        assert_eq!(order(&t.bundle_for(&tg(30), None, NOW)), vec![3, 2, 1, 5, 4]);
        // Same ranking in the rest.
        let mut t = build(true);
        t.next_beat();
        t.next_beat();
        t.next_beat();
        assert_eq!(order(&t.bundle_for(&tg(30), None, NOW)), vec![3, 2, 1, 5, 4]);
        // News still goes before the rest, however the rest ranks: a moving, near member learned long ago comes after a still,
        // far one learned now.
        let mut t = table();
        t.ingest(&[at(30, now_rel - 5, L, LON), at(6, now_rel - 700, L, LON)], NOW);
        t.ingest(&[at(6, now_rel - 100, L + 10 * M100, LON)], NOW);
        for _ in 0..3 {
            t.next_beat();
        }
        t.ingest(&[at(4, now_rel - 8, far, LON)], NOW);
        assert_eq!(order(&t.bundle_for(&tg(30), None, NOW)), vec![4, 6]);
        // With no known position for the target, near does not matter: moving first, then newest.
        let mut t = build(false);
        t.set_roster((0..=40).filter(|&n| n != 30).map(tg).chain([tg(31)]));
        assert_eq!(order(&t.bundle_for(&tg(31), None, NOW)), vec![2, 3, 4, 1, 5]);
        // Own record is still first and counts toward the 14.
        let mut t = build(false);
        let own = Position::sharing(1, 1, now_rel, 1, Precision::Exact);
        assert_eq!(order(&t.bundle_for(&tg(30), Some(&own), NOW)), vec![0, 3, 2, 1, 5, 4]);
    }

    #[test]
    fn the_resend_rule_still_applies_to_moving_members() {
        let now_rel = (NOW - EPOCH_2026) as u32;
        let mut t = table();
        t.ingest(&[at(1, now_rel - 100, L, LON)], NOW);
        t.ingest(&[at(1, now_rel - 50, L + 10 * M100, LON)], NOW);
        assert!(t.moving(&tg(1)));
        assert_eq!(t.bundle_for(&tg(30), None, NOW).len(), 1);
        t.next_beat();
        assert!(t.bundle_for(&tg(30), None, NOW).is_empty());
        t.ingest(&[at(1, now_rel - 5, L + 20 * M100, LON)], NOW);
        assert_eq!(t.bundle_for(&tg(30), None, NOW).len(), 1);
    }

    fn big(n: u32) -> MemberTag {
        (n + 1).to_be_bytes()
    }

    #[test]
    fn a_snapshot_round_trips_and_is_checked_like_a_bundle() {
        let now_rel = (NOW - EPOCH_2026) as u32;
        let mut a = table();
        a.ingest(&[rec(1, now_rel - 50, 0), rec(2, now_rel - 10, 0), rec(3, now_rel - 1801, 0), rec(4, now_rel, 7), rec(5, now_rel - 900, 2)], NOW);
        // Held hops: 1, 1, 1, 8 (too many), 3. Member 3 is too old.
        let own = Position::sharing(7, 7, now_rel, 1, Precision::Exact);
        let bytes = a.snapshot(&hdr(), Some(&own), NOW).unwrap();
        assert_eq!(bytes.len(), HEADER_LEN + 4 * RECORD_LEN);
        assert_eq!(bytes[0], 0x11);
        let (h, recs) = decode_snapshot(&bytes).unwrap();
        assert_eq!((h.group, h.roster_version, h.epoch, h.flags), (hdr().group, hdr().roster_version, hdr().epoch, SNAPSHOT_FLAG));
        assert_eq!(order(&recs), vec![0, 2, 1, 5]); // own first, then newest first
        // Another member takes it in: the same checks as a bundle, and the hop count rises by one.
        let mut b = Table::new(tg(2), (0..=40).map(tg));
        assert_eq!(b.ingest_snapshot(&bytes, NOW).unwrap().1, 3); // its own record (2) is dropped
        assert_eq!(b.get(&tg(0)).unwrap().hops, 1);
        assert_eq!(b.get(&tg(1)).unwrap().hops, 2);
        assert_eq!(b.get(&tg(5)).unwrap().hops, 4);
        assert!(b.get(&tg(2)).is_none() && b.get(&tg(3)).is_none() && b.get(&tg(4)).is_none());
        assert_eq!(b.ingest_snapshot(&bytes, NOW).unwrap().1, 0); // nothing newer the second time
        // Not in the roster, and ahead of the clock: dropped.
        let mut c = Table::new(tg(2), (0..=3).map(tg));
        let mut ahead = a.clone();
        ahead.ingest(&[rec(3, now_rel + 60, 0)], NOW);
        let bytes2 = ahead.snapshot(&hdr(), None, NOW + 120).unwrap();
        assert_eq!(c.ingest_snapshot(&bytes2, NOW).unwrap().1, 2); // 1 and 3 in (3 is exactly 60 s ahead); 2 is its own, 5 is not in this roster
        assert!(c.get(&tg(5)).is_none() && c.get(&tg(3)).is_some());
        let mut ahead = a.clone();
        ahead.ingest(&[rec(3, now_rel + 61, 0)], NOW + 1);
        let bytes3 = ahead.snapshot(&hdr(), None, NOW + 1).unwrap();
        let mut c = Table::new(tg(2), (0..=3).map(tg));
        assert_eq!(c.ingest_snapshot(&bytes3, NOW).unwrap().1, 1); // 3 is 61 s ahead: dropped
        assert!(c.get(&tg(3)).is_none());
        // Sending a snapshot does not use up the bundle rule.
        let mut a2 = a.clone();
        assert!(a2.snapshot(&hdr(), None, NOW).is_some());
        assert_eq!(a2.bundle_for(&tg(30), None, NOW).len(), 3);
        // Nothing passable: no frame.
        assert!(table().snapshot(&hdr(), None, NOW).is_none());
    }

    #[test]
    fn a_snapshot_and_a_bundle_are_not_mistaken_for_each_other() {
        let now_rel = (NOW - EPOCH_2026) as u32;
        let mut a = table();
        a.ingest(&[rec(1, now_rel - 50, 0), rec(2, now_rel - 10, 0)], NOW);
        let snap = a.snapshot(&hdr(), None, NOW).unwrap();
        let bundle = encode(&hdr(), &[rec(1, 5, 0)]).unwrap();
        assert_eq!(decode(&snap), Err(BundleError::BadFlags));
        assert_eq!(decode_snapshot(&bundle), Err(BundleError::BadFlags));
        let mut t = table();
        assert_eq!(t.ingest_snapshot(&bundle, NOW).unwrap_err(), BundleError::BadFlags);
        // Malformed frames are errors and nothing from them is used.
        assert_eq!(t.ingest_snapshot(&[], NOW).unwrap_err(), BundleError::TooShort);
        assert_eq!(t.ingest_snapshot(&snap[..HEADER_LEN], NOW).unwrap_err(), BundleError::Empty);
        assert_eq!(t.ingest_snapshot(&snap[..snap.len() - 1], NOW).unwrap_err(), BundleError::BadLength);
        let mut bad = snap.clone();
        bad[0] = 0x21;
        assert_eq!(t.ingest_snapshot(&bad, NOW).unwrap_err(), BundleError::BadVersion);
        let mut bad = snap.clone();
        bad[HEADER_LEN + 4 + 12] |= 0x80;
        assert_eq!(t.ingest_snapshot(&bad, NOW).unwrap_err(), BundleError::Record(PositionError::ReservedBit));
        assert!(t.get(&tg(1)).is_none() && t.get(&tg(2)).is_none());
        for i in 0..300u32 {
            let junk: Vec<u8> = (0..i * 7 % 700).map(|j| (i.wrapping_mul(31).wrapping_add(j * 17)) as u8).collect();
            let _ = decode_snapshot(&junk);
        }
    }

    #[test]
    fn a_snapshot_holds_at_most_2000_records() {
        let now_rel = (NOW - EPOCH_2026) as u32;
        let mut t = Table::new(big(0), (0..2100).map(big));
        let recs: Vec<Record> = (1..2100u32).map(|n| Record { tag: big(n), pos: Position::sharing(n as i32, 1, now_rel - 1 - (n % 1500), 1, Precision::Exact) }).collect();
        t.ingest(&recs, NOW);
        let own = Position::sharing(1, 1, now_rel, 1, Precision::Exact);
        let bytes = t.snapshot(&hdr(), Some(&own), NOW).unwrap();
        assert_eq!(bytes.len(), HEADER_LEN + MAX_SNAPSHOT_RECORDS * RECORD_LEN);
        assert_eq!(bytes.len(), 36_015);
        let (_, back) = decode_snapshot(&bytes).unwrap();
        assert_eq!(back.len(), 2000);
        assert_eq!(back[0].tag, big(0)); // own stays
        assert!(back[1..].windows(2).all(|w| w[0].pos.t >= w[1].pos.t)); // the newest are kept
        let mut longer = bytes.clone();
        longer.extend_from_slice(&[0u8; RECORD_LEN]);
        assert_eq!(decode_snapshot(&longer), Err(BundleError::BadLength));
        let mut other = Table::new(big(5), (0..2100).map(big));
        assert_eq!(other.ingest_snapshot(&bytes, NOW).unwrap().1, 1999); // all but its own
    }

    #[test]
    fn records_saved_come_back_as_they_were_and_are_not_news() {
        let mut a = table();
        let t = (NOW - EPOCH_2026) as u32;
        a.ingest(&[rec(1, t, 0), rec(2, t - 5, 2)], NOW);
        let saved = a.records();
        assert_eq!(saved.len(), 2);
        // A fresh table (a restart) takes them back: hops as held (raised once on the way in, not again), none of them news.
        let mut b = table();
        assert_eq!(b.restore(&saved, NOW), 2);
        assert_eq!(b.get(&tg(1)), a.get(&tg(1)));
        assert_eq!(b.get(&tg(2)).unwrap().hops, 3);
        assert!(!b.has_news());
        // Not for a member that is gone, not this device's own, not from the future, and never over a newer record.
        let mut c = Table::new(tg(0), [tg(0), tg(1)]);
        let mut own = saved[0];
        own.tag = tg(0);
        let mut future = saved[0];
        future.pos.t += 1000;
        assert_eq!(c.restore(&[saved[1], own, future], NOW), 0);
        assert_eq!(c.restore(&saved, NOW), 1);
        assert_eq!(c.restore(&[rec(1, t - 100, 0)], NOW), 0, "an older record does not replace the held one");
        // Old records are kept (they show as last known) but are never passed on.
        let mut d = table();
        let old = (NOW - EPOCH_2026) as u32 - MAX_AGE_S as u32 - 10;
        assert_eq!(d.restore(&[rec(3, old, 0)], NOW), 1);
        assert_eq!(d.last_known(&tg(3), NOW), Some(true));
        assert!(d.bundle_for(&tg(9), None, NOW).is_empty());
        assert!(d.snapshot(&hdr(), None, NOW).is_none());
    }

    // ---- signed records (version 2) ----

    const GROUP: [u8; 16] = [9; 16];

    /// A member key and one of its records, signed.
    fn signed(pos: Position) -> (SecretKey, Record, RecordSig) {
        let k = SecretKey::generate();
        let r = Record { tag: member_tag(&k.public()), pos };
        let s = sign_record(&k, &GROUP, &r);
        (k, r, s)
    }

    #[test]
    fn a_signed_record_checks_only_for_its_own_member_group_and_bytes_and_the_hop_count_may_change() {
        let (k, r, s) = signed(Position::sharing(436_000_000, -1_162_000_000, 100, 3, Precision::Exact));
        assert!(record_signed_by(&k.public(), &GROUP, &r, &s));
        // Passed on: only the hop count changes, and it is not signed.
        let mut relayed = r;
        relayed.pos.hops = 4;
        assert!(record_signed_by(&k.public(), &GROUP, &relayed, &s));
        // Another member's key, another group, another place: refused.
        let other = SecretKey::generate().public();
        assert!(!record_signed_by(&other, &GROUP, &r, &s));
        assert!(!record_signed_by(&k.public(), &[8; 16], &r, &s));
        let mut moved = r;
        moved.pos.lat += 1;
        assert!(!record_signed_by(&k.public(), &GROUP, &moved, &s));
        // A record signed by one member, put under another's tag, is refused for both.
        let mut retagged = r;
        retagged.tag = member_tag(&other);
        assert!(!record_signed_by(&other, &GROUP, &retagged, &s));
    }

    #[test]
    fn a_tampered_off_record_is_refused() {
        let (k, r, s) = signed(Position::off(100));
        assert!(record_signed_by(&k.public(), &GROUP, &r, &s));
        // The same member made to look sharing, or the off made newer, by a member passing it on.
        let mut b = r.pos.to_bytes();
        b[12] ^= 0x40;
        let p = Position::from_bytes(&b).unwrap();
        assert_ne!(p.state, r.pos.state);
        assert!(!record_signed_by(&k.public(), &GROUP, &Record { tag: r.tag, pos: p }, &s));
        let mut later = r;
        later.pos.t += 60;
        assert!(!record_signed_by(&k.public(), &GROUP, &later, &s));
    }

    #[test]
    fn a_signed_bundle_holds_three_records_reads_back_and_an_older_reader_drops_it() {
        assert_eq!((SIGNED_RECORD_LEN, MAX_SIGNED_RECORDS), (82, 3));
        let recs: Vec<(Record, RecordSig)> = (0..3).map(|i| signed(Position::sharing(1000 * i as i32, 5, 100 + i, 3, Precision::Exact))).map(|(_, r, s)| (r, s)).collect();
        let b = encode_signed(&hdr(), &recs).unwrap();
        assert_eq!(b.len(), 15 + 3 * 82);
        assert!(b.len() <= MAX_PAYLOAD);
        let (h, got) = decode_any(&b).unwrap();
        assert_eq!(h, hdr());
        assert_eq!(got, recs.iter().map(|(r, s)| (*r, Some(*s))).collect::<Vec<_>>());
        assert_eq!(peek_header(&b).unwrap(), hdr());
        // A reader of version 1 only (an older Cache) drops it whole, as it drops anything it cannot read.
        assert!(decode(&b).is_err());
        // Four do not fit; a version 1 bundle reads with no signatures; a cut or padded one is refused.
        let four: Vec<_> = (0..4).map(|_| recs[0]).collect();
        assert_eq!(encode_signed(&hdr(), &four), Err(BundleError::TooMany));
        let v1 = encode(&hdr(), &[rec(1, 100, 0)]).unwrap();
        assert_eq!(decode_any(&v1).unwrap().1, vec![(rec(1, 100, 0), None)]);
        assert_eq!(decode_any(&b[..b.len() - 1]), Err(BundleError::BadLength));
        let mut long = b.clone();
        long.push(0);
        assert_eq!(decode_any(&long), Err(BundleError::BadLength));
    }

    #[test]
    fn a_signed_table_passes_on_only_records_with_their_signature_three_at_most() {
        let mut t = table();
        t.set_signed(true);
        let unsigned = rec(1, 9_990, 0);
        let signed_recs: Vec<(Record, Option<RecordSig>)> = (2..=6).map(|n| (rec(n, 9_990, 0), Some([n; 64]))).collect();
        t.ingest_signed(&[(unsigned, None)], NOW);
        t.ingest_signed(&signed_recs, NOW);
        assert_eq!(t.sig(&tg(1)), None);
        assert_eq!(t.sig(&tg(2)), Some([2; 64]));
        let own = Position::sharing(1, 1, 100, 3, Precision::Exact);
        let out = t.bundle_for(&tg(9), Some(&own), NOW);
        assert_eq!(out.len(), 3, "own and two others: {out:?}");
        assert_eq!(out[0].tag, tg(0));
        assert!(out.iter().all(|r| r.tag != tg(1)), "the unsigned record is not passed on");
        // A newer record without a signature replaces the signed one, and is not passed on either.
        t.ingest_signed(&[(rec(2, 9_995, 0), None)], NOW);
        assert_eq!(t.sig(&tg(2)), None);
    }

    #[test]
    fn a_replacement_at_the_same_tag_starts_without_the_previous_pin() {
        let old = SecretKey::from_bytes(&[1; 32]).public();
        let replacement = SecretKey::from_bytes(&[2; 32]).public();
        let steady = SecretKey::from_bytes(&[3; 32]).public();
        // Supply the wire tags directly so this exercises replacement deterministically.
        for signature in [Some([8; 64]), None] {
            let mut table = Table::new(tg(0), []);
            table.set_tagged_members([(tg(1), Some(old)), (tg(2), Some(steady))]);
            assert_eq!(table.ingest_signed(&[(rec(1, 9_998, 0), signature), (rec(2, 9_999, 0), None)], NOW), 2);
            table.set_tagged_members([(tg(1), Some(replacement)), (tg(2), Some(steady))]);
            assert!(table.get(&tg(1)).is_none(), "the old pin belongs to the departed device");
            assert!(table.sig(&tg(1)).is_none());
            assert!(table.get(&tg(2)).is_some());
            // Even an earlier fix from the incoming member is new for that identity.
            assert_eq!(table.ingest(&[rec(1, 9_995, 0)], NOW), 1);
        }
    }

    #[test]
    fn a_tag_two_members_share_is_left_out_and_nothing_with_it_is_taken() {
        let t = 9000;
        let mut a = Table::new(tg(0), [tg(0), tg(1), tg(2), tg(2)]);
        assert_eq!(a.others(), vec![tg(1)]);
        assert_eq!(a.ingest(&[rec(1, t, 0), rec(2, t, 0)], NOW), 1);
        assert!(a.get(&tg(2)).is_none());
        assert_eq!(a.restore(&[rec(2, t + 1, 0)], NOW), 0);
        // The other member goes: the tag is one member's again.
        a.set_roster([tg(0), tg(1), tg(2)]);
        assert_eq!(a.ingest(&[rec(2, t, 0)], NOW), 1);
    }

    #[test]
    fn restored_records_keep_the_signatures_they_were_saved_with() {
        let t = 9000;
        let mut a = Table::new(tg(0), (0..=3).map(tg));
        let saved: Vec<MaybeSigned> = vec![(rec(1, t, 0), Some([7; 64])), (rec(2, t, 0), None)];
        assert_eq!(a.restore_signed(&saved, NOW), 2);
        assert_eq!((a.sig(&tg(1)), a.sig(&tg(2))), (Some([7; 64]), None));
        assert_eq!(a.records_signed(), saved);
    }
}
