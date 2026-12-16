//! The roster: the signed member list, its validity rules, the chain of rosters and the conflict rules.

use crate::hexs;
use crate::ops::{diff, PendingOp};
use cache_store::keys::{PublicKey, SecretKey, Signature};
use serde::{Deserialize, Serialize};
use std::cmp::Ordering;
use std::collections::HashSet;
use std::fmt;

/// A group id: 16 random bytes.
pub type GroupId = [u8; 16];
/// A blake3 hash.
pub type Hash = [u8; 32];

/// The longest group name, in bytes of UTF-8.
pub const NAME_MAX: usize = 64;

/// The start of what a roster signature covers.
const ROSTER_PREFIX: &[u8] = b"cache group roster v1";

/// Why a roster, a chain or a merge was refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RosterError {
    /// The name is longer than [`NAME_MAX`] bytes.
    NameTooLong,
    /// A roster with no members, or members not sorted by device id and unique.
    BadMembers,
    /// This member's vouch (its device key's signature over its `rid`) does not check.
    BadVouch(PublicKey),
    /// The roster's signature does not check.
    BadSignature,
    /// `by` is not an admin in the parent roster.
    NotAdmin,
    /// The parent hash is not the parent roster's hash.
    BadParent,
    /// The version is not the parent's plus one (or not 1 for a first roster).
    BadVersion,
    /// A first roster must have its signer as the only member, and an admin.
    BadFirst,
    /// The roster is for another group.
    WrongGroup,
    /// The rosters given do not follow on from each other.
    Gap,
    /// The rosters given do not follow on from any roster this device holds.
    UnknownBase,
    /// A change that another member must approve came without its proof (see [`crate::approval`]).
    NotApproved,
}

impl fmt::Display for RosterError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::BadVouch(d) => write!(f, "bad vouch for {d}"),
            other => write!(f, "{other:?}"),
        }
    }
}
impl std::error::Error for RosterError {}

/// One member: its device key, its Reticulum identity, and the device's vouch for that identity.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Member {
    /// The device key; the device id.
    pub dev: PublicKey,
    /// The public Reticulum identity (X25519 + Ed25519).
    #[serde(with = "hexs")]
    pub rid: [u8; 64],
    /// The device key's signature over `rid`.
    #[serde(with = "hexs")]
    pub vouch: [u8; 64],
    pub admin: bool,
    /// When it was added (ms since 1970).
    pub added_at: u64,
    /// The order it was added in; the creator is 0.
    pub seniority: u32,
}

impl Member {
    /// A member for the device `key`, with its vouch signed.
    pub fn new(key: &SecretKey, rid: [u8; 64], admin: bool, added_at: u64, seniority: u32) -> Self {
        Self { dev: key.public(), rid, vouch: key.sign(&rid).to_bytes(), admin, added_at, seniority }
    }

    /// Whether the vouch is the device's signature over `rid`.
    pub fn vouch_ok(&self) -> bool {
        self.dev.verify(&self.rid, &Signature::from_bytes(&self.vouch)).is_ok()
    }
}

/// The signed member list. Each version is signed by an admin of the one before it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Roster {
    #[serde(with = "hexs")]
    pub group: GroupId,
    pub name: String,
    pub version: u64,
    /// The hash of the previous roster; zero for version 1.
    #[serde(with = "hexs")]
    pub parent: Hash,
    /// Goes up only when a device is removed or leaves.
    pub epoch: u32,
    /// Sorted by device id.
    pub members: Vec<Member>,
    /// The admin that signed.
    pub by: PublicKey,
    /// When (ms since 1970, on `by`'s clock).
    pub t: u64,
    #[serde(with = "hexs")]
    pub sig: [u8; 64],
}

impl Roster {
    /// Version 1 of a new group: `creator` is the only member, an admin, with seniority 0.
    pub fn create(group: GroupId, name: &str, creator: &SecretKey, rid: [u8; 64], t: u64) -> Self {
        let m = Member::new(creator, rid, true, t, 0);
        Self::signed(group, name, 1, [0; 32], 0, vec![m], creator, t)
    }

    /// The next version after `self`, signed by `by`, with these members (sorted here).
    pub fn next(&self, name: &str, epoch: u32, members: Vec<Member>, by: &SecretKey, t: u64) -> Self {
        Self::signed(self.group, name, self.version + 1, self.hash(), epoch, members, by, t)
    }

    #[allow(clippy::too_many_arguments)]
    fn signed(group: GroupId, name: &str, version: u64, parent: Hash, epoch: u32, mut members: Vec<Member>, by: &SecretKey, t: u64) -> Self {
        members.sort_by_key(|m| m.dev);
        let mut r = Self { group, name: name.to_string(), version, parent, epoch, members, by: by.public(), t, sig: [0; 64] };
        r.sig = by.sign(&r.signing_bytes()).to_bytes();
        r
    }

    /// What the signature covers: the prefix, then every field in a fixed binary form (big endian numbers).
    pub fn signing_bytes(&self) -> Vec<u8> {
        let mut m = ROSTER_PREFIX.to_vec();
        m.extend_from_slice(&self.group);
        m.extend_from_slice(&(self.name.len() as u16).to_be_bytes());
        m.extend_from_slice(self.name.as_bytes());
        m.extend_from_slice(&self.version.to_be_bytes());
        m.extend_from_slice(&self.parent);
        m.extend_from_slice(&self.epoch.to_be_bytes());
        m.extend_from_slice(&(self.members.len() as u32).to_be_bytes());
        for x in &self.members {
            m.extend_from_slice(x.dev.as_bytes());
            m.extend_from_slice(&x.rid);
            m.extend_from_slice(&x.vouch);
            m.push(x.admin as u8);
            m.extend_from_slice(&x.added_at.to_be_bytes());
            m.extend_from_slice(&x.seniority.to_be_bytes());
        }
        m.extend_from_slice(self.by.as_bytes());
        m.extend_from_slice(&self.t.to_be_bytes());
        m
    }

    /// The roster's hash: blake3 over the signed bytes and the signature.
    pub fn hash(&self) -> Hash {
        let mut h = blake3::Hasher::new();
        h.update(&self.signing_bytes());
        h.update(&self.sig);
        *h.finalize().as_bytes()
    }

    pub fn member(&self, dev: &PublicKey) -> Option<&Member> {
        self.members.iter().find(|m| &m.dev == dev)
    }

    pub fn is_admin(&self, dev: &PublicKey) -> bool {
        self.member(dev).is_some_and(|m| m.admin)
    }

    /// The signer's seniority in this roster; a signer that is not in it counts as the most junior.
    pub fn signer_seniority(&self) -> u32 {
        self.member(&self.by).map_or(u32::MAX, |m| m.seniority)
    }

    /// The checks that need no parent: the name, the members, every vouch and the signature.
    pub fn verify_alone(&self) -> Result<(), RosterError> {
        if self.name.len() > NAME_MAX {
            return Err(RosterError::NameTooLong);
        }
        if self.members.is_empty() || !self.members.windows(2).all(|w| w[0].dev < w[1].dev) {
            return Err(RosterError::BadMembers);
        }
        if let Some(m) = self.members.iter().find(|m| !m.vouch_ok()) {
            return Err(RosterError::BadVouch(m.dev));
        }
        self.by.verify(&self.signing_bytes(), &Signature::from_bytes(&self.sig)).map_err(|_| RosterError::BadSignature)
    }

    /// Whether the roster is valid after `parent` (`None`: as version 1).
    ///
    /// Valid means: `by` is an admin in the parent (for version 1, the only member and an admin), the signature checks, every
    /// vouch checks, and `version == parent.version + 1`.
    pub fn verify(&self, parent: Option<&Roster>) -> Result<(), RosterError> {
        self.verify_alone()?;
        match parent {
            None => {
                if self.version != 1 || self.parent != [0; 32] {
                    return Err(RosterError::BadVersion);
                }
                if self.members.len() != 1 || self.members[0].dev != self.by || !self.members[0].admin {
                    return Err(RosterError::BadFirst);
                }
            }
            Some(p) => {
                if self.group != p.group {
                    return Err(RosterError::WrongGroup);
                }
                if self.parent != p.hash() {
                    return Err(RosterError::BadParent);
                }
                if self.version != p.version + 1 {
                    return Err(RosterError::BadVersion);
                }
                if !p.is_admin(&self.by) {
                    return Err(RosterError::NotAdmin);
                }
            }
        }
        Ok(())
    }

    /// Whether `self` wins a conflict against `other` at the same version: the signer with the lower seniority, then the lower hash.
    pub fn beats(&self, other: &Roster) -> bool {
        let key = |r: &Roster| (r.signer_seniority(), r.hash());
        key(self).cmp(&key(other)) == Ordering::Less
    }
}

/// What [`Chain::merge`] did.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Merge {
    /// The head changed to the incoming one.
    pub adopted: bool,
    /// The operations in the rosters that were dropped (diffed from them), to re-apply on the new head. Includes other admins' ops;
    /// a device re-applies its own (`by == its key`).
    pub lost_ops: Vec<PendingOp>,
    /// Devices the winning branch removed: members of the common base or of the winning branch that the new head lacks. A removal
    /// always wins, so pass this to [`crate::ops::apply`].
    pub removed: Vec<PublicKey>,
}

/// The head roster and the rosters back to the last one this device holds.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Chain {
    rosters: Vec<Roster>,
}

impl Chain {
    /// A chain of one: version 1, or a trusted later roster this device was handed.
    pub fn new(first: Roster) -> Result<Self, RosterError> {
        Self::load(vec![first])
    }

    /// A chain from stored rosters, checking all of them. The first is checked as version 1 or, when later, on its own.
    pub fn load(rosters: Vec<Roster>) -> Result<Self, RosterError> {
        let c = Self { rosters };
        c.verify()?;
        Ok(c)
    }

    /// Checks the whole chain again.
    pub fn verify(&self) -> Result<(), RosterError> {
        let first = self.rosters.first().ok_or(RosterError::Gap)?;
        if first.version == 1 {
            first.verify(None)?;
        } else {
            first.verify_alone()?;
        }
        for w in self.rosters.windows(2) {
            w[1].verify(Some(&w[0]))?;
        }
        Ok(())
    }

    pub fn head(&self) -> &Roster {
        self.rosters.last().expect("a chain is never empty")
    }

    pub fn rosters(&self) -> &[Roster] {
        &self.rosters
    }

    /// The held roster with this hash.
    pub fn by_hash(&self, h: &Hash) -> Option<&Roster> {
        self.rosters.iter().find(|r| &r.hash() == h)
    }

    /// The held roster at this version, if it is within the retained contiguous history.
    pub fn at_version(&self, version: u64) -> Option<&Roster> {
        let i = usize::try_from(version.checked_sub(self.rosters[0].version)?).ok()?;
        self.rosters.get(i)
    }

    pub(crate) fn first_unseen(&self, incoming: &[Roster]) -> usize {
        let oldest = &self.rosters[0];
        let before = incoming.iter().take_while(|r| r.version < oldest.version).count();
        // A pre-upgrade store may have discarded the beginning of this run. Ignore those
        // earlier rows only if the run reaches the exact signed roster retained on disk.
        if before > 0 && !incoming.get(before).is_some_and(|r| r.version == oldest.version && r.hash() == oldest.hash()) {
            return 0;
        }
        before + incoming[before..].iter().take_while(|r| self.at_version(r.version).is_some_and(|held| held.hash() == r.hash())).count()
    }

    /// Adds the next version after the head.
    pub fn push(&mut self, r: Roster) -> Result<(), RosterError> {
        r.verify(Some(self.head()))?;
        self.rosters.push(r);
        Ok(())
    }

    /// Keeps only the newest `keep` rosters (at least the head).
    pub fn trim(&mut self, keep: usize) {
        let n = self.rosters.len().saturating_sub(keep.max(1));
        self.rosters.drain(..n);
    }

    /// Takes in rosters given by another device: a run of consecutive versions that follows on from a roster held here.
    ///
    /// The run is checked link by link. The valid roster with the highest version is adopted; at the same version the tie rule
    /// decides ([`Roster::beats`]). When the head is replaced, what the dropped rosters did comes back as `lost_ops`.
    pub fn merge(&mut self, incoming: &[Roster]) -> Result<Merge, RosterError> {
        self.merge_checked(incoming, |_, _| Ok(()))
    }

    /// [`Chain::merge`], with `check(history, roster)` run on every roster that is new here (`history`: the rosters before it, its parent
    /// last), after its link checks (the proofs of
    /// [`crate::approval::Proofs::check`]): a roster it refuses refuses the whole run.
    pub fn merge_checked(&mut self, incoming: &[Roster], mut check: impl FnMut(&[Roster], &Roster) -> Result<(), RosterError>) -> Result<Merge, RosterError> {
        let first = incoming.first().ok_or(RosterError::Gap)?;
        if incoming.windows(2).any(|w| w[1].parent != w[0].hash()) {
            return Err(RosterError::Gap);
        }
        // The part of the run already held is the common base; the rest is new.
        let j = self.first_unseen(incoming);
        let base_hash = if j == 0 { first.parent } else { incoming[j - 1].hash() };
        if j == incoming.len() {
            return Ok(Merge::default());
        }
        let b = self.rosters.iter().rposition(|r| r.hash() == base_hash).ok_or(RosterError::UnknownBase)?;
        let new = &incoming[j..];
        // Each is checked with the rosters before it (those held up to the base, then the new ones before it), oldest first.
        let mut history: Vec<Roster> = self.rosters[..=b].to_vec();
        for r in new {
            r.verify(history.last())?;
            check(&history, r)?;
            history.push(r.clone());
        }
        let (mine, theirs) = (self.head(), new.last().expect("not empty"));
        let wins = match theirs.version.cmp(&mine.version) {
            Ordering::Greater => true,
            Ordering::Equal => theirs.beats(mine),
            Ordering::Less => false,
        };
        if !wins {
            return Ok(Merge::default());
        }
        let dropped: Vec<Roster> = self.rosters.drain(b + 1..).collect();
        let mut lost_ops = Vec::new();
        let mut before = &self.rosters[b];
        for d in &dropped {
            lost_ops.extend(diff(before, d));
            before = d;
        }
        let mut seen: HashSet<PublicKey> = self.rosters[b].members.iter().map(|m| m.dev).collect();
        seen.extend(new.iter().flat_map(|r| r.members.iter().map(|m| m.dev)));
        self.rosters.extend(new.iter().cloned());
        let removed = seen.into_iter().filter(|d| self.head().member(d).is_none()).collect();
        Ok(Merge { adopted: true, lost_ops, removed })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testutil::*;

    fn one() -> (SecretKey, Roster) {
        let a = key();
        (a.clone(), Roster::create([7; 16], "Trip", &a, rid(), 1000))
    }

    #[test]
    fn sign_and_verify() {
        let (a, r1) = one();
        r1.verify(None).unwrap();
        assert_eq!(r1.members[0].seniority, 0);
        let b = key();
        let r2 = r1.next("Trip", 0, vec![r1.members[0].clone(), member(&b, false, 1)], &a, 2000);
        r2.verify(Some(&r1)).unwrap();
        assert_eq!(r2.members.len(), 2);
        assert!(r2.members.windows(2).all(|w| w[0].dev < w[1].dev));
        // The same bytes survive JSON, and the hash and signature still hold.
        let back: Roster = serde_json::from_str(&serde_json::to_string(&r2).unwrap()).unwrap();
        assert_eq!(back, r2);
        back.verify(Some(&r1)).unwrap();
        // Any changed field breaks the signature.
        let mut bad = r2.clone();
        bad.epoch = 9;
        assert_eq!(bad.verify(Some(&r1)), Err(RosterError::BadSignature));
        let mut bad = r2.clone();
        bad.name = "Other".into();
        assert_eq!(bad.verify(Some(&r1)), Err(RosterError::BadSignature));
    }

    #[test]
    fn name_limit() {
        let a = key();
        let long = "x".repeat(65);
        let r = Roster::create([1; 16], &long, &a, rid(), 1);
        assert_eq!(r.verify(None), Err(RosterError::NameTooLong));
        Roster::create([1; 16], &"x".repeat(64), &a, rid(), 1).verify(None).unwrap();
    }

    #[test]
    fn wrong_signer_is_rejected() {
        let (a, r1) = one();
        let (b, c) = (key(), key());
        let members = vec![r1.members[0].clone(), member(&b, false, 1)];
        // Signed by a device that is not in the parent at all.
        let r2 = r1.next("Trip", 0, members.clone(), &c, 2000);
        assert_eq!(r2.verify(Some(&r1)), Err(RosterError::NotAdmin));
        // Signed by a member who is not an admin.
        let r2 = r1.next("Trip", 0, members, &a, 2000);
        r2.verify(Some(&r1)).unwrap();
        let r3 = r2.next("Trip", 0, r2.members.clone(), &b, 3000);
        assert_eq!(r3.verify(Some(&r2)), Err(RosterError::NotAdmin));
        // A claimed signer that did not sign.
        let mut forged = r2.clone();
        forged.by = r1.members[0].dev;
        forged.sig = c.sign(&forged.signing_bytes()).to_bytes();
        assert_eq!(forged.verify(Some(&r1)), Err(RosterError::BadSignature));
    }

    #[test]
    fn first_roster_rules() {
        let (a, _) = one();
        let b = key();
        let two = Roster::signed([1; 16], "x", 1, [0; 32], 0, vec![member(&a, true, 0), member(&b, false, 1)], &a, 1);
        assert_eq!(two.verify(None), Err(RosterError::BadFirst));
        let not_admin = Roster::signed([1; 16], "x", 1, [0; 32], 0, vec![member(&a, false, 0)], &a, 1);
        assert_eq!(not_admin.verify(None), Err(RosterError::BadFirst));
        let other = Roster::signed([1; 16], "x", 1, [0; 32], 0, vec![member(&b, true, 0)], &a, 1);
        assert_eq!(other.verify(None), Err(RosterError::BadFirst));
        let v2 = Roster::signed([1; 16], "x", 2, [0; 32], 0, vec![member(&a, true, 0)], &a, 1);
        assert_eq!(v2.verify(None), Err(RosterError::BadVersion));
    }

    #[test]
    fn chain_gap_is_rejected() {
        let (a, r1) = one();
        let r2 = r1.next("Trip", 0, r1.members.clone(), &a, 2);
        let r3 = r2.next("Trip", 0, r2.members.clone(), &a, 3);
        let mut chain = Chain::new(r1.clone()).unwrap();
        assert_eq!(chain.push(r3.clone()), Err(RosterError::BadParent));
        assert_eq!(chain.merge(std::slice::from_ref(&r3)), Err(RosterError::UnknownBase));
        // A run with a hole in it.
        assert_eq!(chain.merge(&[r1.clone(), r3.clone()]), Err(RosterError::Gap));
        assert!(Chain::load(vec![r1.clone(), r3.clone()]).is_err());
        // The right version number with the wrong parent hash.
        let mut odd = r2.clone();
        odd.parent = [9; 32];
        assert!(odd.verify(Some(&r1)).is_err());
        chain.push(r2).unwrap();
        chain.push(r3).unwrap();
        assert_eq!(chain.head().version, 3);
        chain.trim(1);
        assert_eq!(chain.rosters().len(), 1);
        chain.verify().unwrap();
    }

    #[test]
    fn bad_vouch_is_rejected() {
        let (a, r1) = one();
        let (b, c) = (key(), key());
        // b's member record carrying c's vouch.
        let mut m = member(&b, false, 1);
        m.vouch = c.sign(&m.rid).to_bytes();
        assert!(!m.vouch_ok());
        let r2 = r1.next("Trip", 0, vec![r1.members[0].clone(), m.clone()], &a, 2);
        assert_eq!(r2.verify(Some(&r1)), Err(RosterError::BadVouch(b.public())));
        // A vouch for another identity.
        let mut m = member(&b, false, 1);
        m.rid = rid();
        let r2 = r1.next("Trip", 0, vec![r1.members[0].clone(), m], &a, 2);
        assert!(matches!(r2.verify(Some(&r1)), Err(RosterError::BadVouch(_))));
    }

    #[test]
    fn tie_rule_lower_seniority_then_hash() {
        let (a, b) = (key(), key());
        let chain = two_admins(&a, &b);
        let head = chain.head().clone();
        let (x, y) = (key(), key());
        let ra = head.next("Trip", 0, [head.members.clone(), vec![member(&x, false, 2)]].concat(), &a, 3000);
        let rb = head.next("Trip", 0, [head.members.clone(), vec![member(&y, false, 2)]].concat(), &b, 3000);
        assert_eq!((ra.signer_seniority(), rb.signer_seniority()), (0, 1));
        assert!(ra.beats(&rb) && !rb.beats(&ra));
        // Same signer, same version: the lower hash wins.
        let ra2 = head.next("Trip", 0, [head.members.clone(), vec![member(&y, false, 2)]].concat(), &a, 3001);
        assert_eq!(ra.beats(&ra2), ra.hash() < ra2.hash());
        assert_ne!(ra.beats(&ra2), ra2.beats(&ra));

        // Merging picks the same winner whichever way round it happens.
        let mut ca = chain.clone();
        ca.push(ra.clone()).unwrap();
        let mut cb = chain.clone();
        cb.push(rb.clone()).unwrap();
        let m = ca.merge(std::slice::from_ref(&rb)).unwrap();
        assert!(!m.adopted);
        let m = cb.merge(std::slice::from_ref(&ra)).unwrap();
        assert!(m.adopted);
        assert_eq!(cb.head(), ca.head());
        assert_eq!(m.lost_ops.len(), 1);

        let mut group = crate::GroupState::new(chain.rosters()[0].clone()).unwrap();
        group.push_roster(head.clone()).unwrap();
        group.push_roster(rb.clone()).unwrap();
        let losing_generation = group.sync_generation();
        let (merged, _) = group.merge_rosters(std::slice::from_ref(&ra), &crate::Proofs::default(), false).unwrap();
        assert!(merged.adopted);
        assert_eq!(group.chain.head().version, rb.version);
        assert_eq!(group.chain.head().epoch, rb.epoch);
        assert_ne!(group.sync_generation(), losing_generation);
        let winning_generation = group.sync_generation();
        let (merged, _) = group.merge_rosters(&[rb], &crate::Proofs::default(), false).unwrap();
        assert!(!merged.adopted);
        assert_eq!(group.sync_generation(), winning_generation);
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("groups.json");
        let id = group.id();
        crate::Saved { groups: vec![group], ..Default::default() }.save(&path).unwrap();
        let saved = crate::Saved::load(&path).unwrap();
        assert_eq!(saved.get(&id).unwrap().sync_generation(), winning_generation);
    }

    #[test]
    fn higher_version_wins_over_tie_rule() {
        let (a, b) = (key(), key());
        let chain = two_admins(&a, &b);
        let head = chain.head().clone();
        // The junior admin (b) is two versions ahead of the senior one (a) on a different branch: the higher version is adopted.
        let ra = head.next("Trip", 0, head.members.clone(), &a, 3000);
        let rb = head.next("Trip", 0, head.members.clone(), &b, 3001);
        let rb2 = rb.next("Trip", 0, rb.members.clone(), &b, 3002);
        let mut ca = chain.clone();
        ca.push(ra).unwrap();
        let m = ca.merge(&[rb, rb2.clone()]).unwrap();
        assert!(m.adopted);
        assert_eq!(ca.head(), &rb2);
    }

    #[test]
    fn trimmed_overlap_checks_the_oldest_hash_and_verifies_the_rest_of_a_fork() {
        let (admin, first) = one();
        let oldest = first.next("Oldest", 0, first.members.clone(), &admin, 2000);
        let local = oldest.next("Local", 0, oldest.members.clone(), &admin, 3000);
        let mut retained = Chain::load(vec![oldest.clone(), local.clone()]).unwrap();
        let sibling = first.next("Different", 0, first.members.clone(), &admin, 2001);
        let next = sibling.next("Next", 0, sibling.members.clone(), &admin, 3001);
        let tip = next.next("Tip", 0, next.members.clone(), &admin, 4001);
        assert_eq!(retained.merge(&[first.clone(), sibling, next, tip]), Err(RosterError::UnknownBase));
        assert_eq!(retained.head(), &local);

        let winning = oldest.next("Winning", 0, oldest.members.clone(), &admin, 3002);
        let tip = winning.next("Tip", 0, winning.members.clone(), &admin, 4002);
        let mut invalid = tip.clone();
        invalid.sig[0] ^= 1;
        assert_eq!(retained.merge(&[first.clone(), oldest.clone(), winning.clone(), invalid]), Err(RosterError::BadSignature));
        assert_eq!(retained.head(), &local);
        let mut checked = Vec::new();
        let merged = retained.merge_checked(&[first, oldest.clone(), winning, tip.clone()], |_, child| {
            checked.push(child.version);
            Ok(())
        }).unwrap();
        assert!(merged.adopted);
        assert_eq!(checked, [3, 4]);
        assert_eq!(retained.rosters().first(), Some(&oldest));
        assert_eq!(retained.head(), &tip);
    }

    #[test]
    fn merge_ignores_held_and_older() {
        let (a, b) = (key(), key());
        let chain = two_admins(&a, &b);
        let mut c = chain.clone();
        assert_eq!(c.merge(chain.rosters()).unwrap(), Merge::default());
        assert_eq!(c, chain);
    }
}
