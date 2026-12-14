//! The proof that a change to a group's members or name was approved, as every member checks it before it adopts a roster.
//!
//! A roster is signed by one member. On its own that proves only that this one member made the change, while the rule is that another
//! member approves it (see the requests in the sync engine). So a roster that adds or removes a member, or renames the group, is adopted
//! from another device only with its proof:
//!
//! - an add: an [`Approval`] of kind `join` (by any member of the parent roster: a code's joiner may be let in by the member that gave
//!   the code, and then only with the joiner's own signed [`JoinConsent`] to that request) or `add` (by a member other than the one
//!   that signed the roster);
//! - a removal: the device's own signed [`LeaveNote`] (it left), or an [`Approval`] of kind `remove` by a member that is neither the
//!   signer nor the device removed, bound to the membership removed (its `added_at`), so it is never good for a later membership;
//! - a rename: an [`Approval`] of kind `rename` for that name, by a member other than the signer.
//!
//! When the parent roster has nobody who could approve (the signer is alone; for a removal, the signer and the device are the only two),
//! no proof is needed: that is the rule the requests follow too. Making a member an admin needs none. An approval is good for rosters
//! within [`APPROVAL_SPAN`] versions of the roster its approver held, so an old one cannot be kept for later, and it is good for its
//! change once: an add or join approval is spent once a roster after the approver's has the device in it, a rename approval once one
//! has that name. A leave note counts only for the membership the device held when it signed it. These are checked against the rosters
//! before the one checked ([`Proofs::check_in`]).
//!
//! Proofs travel with their rosters. The group archives the evidence for accepted changes and retains a bounded cache of recent proofs.

use crate::hexs;
use crate::ops::{diff, LeaveNote, Op};
use crate::roster::{GroupId, Roster, RosterError};
use cache_store::keys::{PublicKey, SecretKey, Signature};
use serde::{Deserialize, Serialize};

/// The start of what an approval signs.
const APPROVAL_PREFIX: &[u8] = b"cache group approval v1";
/// The start of what a join consent signs.
const CONSENT_PREFIX: &[u8] = b"cache group join consent v1";
/// An approval made at roster version `v` is good for a roster version within this many of `v`, either way.
pub const APPROVAL_SPAN: u64 = 16;
/// The recent proof cache size per kind, independent of archived transition evidence.
pub const PROOFS_KEEP: usize = 64;
/// A leave note counts for a membership only if it was signed after that membership began, allowing for clocks this far apart (ms).
const LEAVE_SKEW_MS: u64 = 10 * 60 * 1000;

/// What was approved.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ApprovalKind {
    Join,
    Add,
    Remove,
    Rename,
}

/// A member's signed yes to one change.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Approval {
    #[serde(with = "hexs")]
    pub group: GroupId,
    pub kind: ApprovalKind,
    /// The device added or removed; none for a rename.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dev: Option<PublicKey>,
    /// A rename: the new name.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub name: String,
    /// A removal: when the membership removed began (the member's `added_at`); 0 otherwise.
    #[serde(default)]
    pub since: u64,
    /// The roster version the approver held when it said yes.
    pub base: u64,
    /// The request it answers.
    pub req: String,
    pub by: PublicKey,
    #[serde(with = "hexs")]
    pub sig: [u8; 64],
}

impl Approval {
    #[allow(clippy::too_many_arguments)]
    fn message(group: &GroupId, kind: ApprovalKind, dev: Option<&PublicKey>, name: &str, since: u64, base: u64, req: &str, by: &PublicKey) -> Vec<u8> {
        let mut m = APPROVAL_PREFIX.to_vec();
        m.extend_from_slice(group);
        m.push(kind as u8);
        m.extend_from_slice(dev.map_or(&[0u8; 32], |d| d.as_bytes()));
        for part in [name.as_bytes(), req.as_bytes()] {
            m.extend_from_slice(&(part.len() as u32).to_be_bytes());
            m.extend_from_slice(part);
        }
        m.extend_from_slice(&since.to_be_bytes());
        m.extend_from_slice(&base.to_be_bytes());
        m.extend_from_slice(by.as_bytes());
        m
    }

    /// `key`'s approval of a change to `group` it was asked about in request `req`, with `base` the roster version it holds.
    #[allow(clippy::too_many_arguments)]
    pub fn sign(key: &SecretKey, group: GroupId, kind: ApprovalKind, dev: Option<PublicKey>, name: &str, since: u64, base: u64, req: &str) -> Self {
        let by = key.public();
        let sig = key.sign(&Self::message(&group, kind, dev.as_ref(), name, since, base, req, &by)).to_bytes();
        Self { group, kind, dev, name: name.to_string(), since, base, req: req.to_string(), by, sig }
    }

    /// Whether `by` signed it.
    pub fn verify(&self) -> bool {
        let m = Self::message(&self.group, self.kind, self.dev.as_ref(), &self.name, self.since, self.base, &self.req, &self.by);
        self.by.verify(&m, &Signature::from_bytes(&self.sig)).is_ok()
    }

    /// Whether it is good for the roster `child` (after `parent`): signed, for this group, by a member of the parent, and made near
    /// enough this version.
    fn good_for(&self, parent: &Roster, child: &Roster) -> bool {
        self.group == child.group && parent.member(&self.by).is_some() && child.version.abs_diff(self.base) <= APPROVAL_SPAN && self.verify()
    }
}

/// A device's signed word that it asked to join `group` with request `req` (the request id its host gave it): what lets the member
/// that holds the request be the one that approves it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct JoinConsent {
    #[serde(with = "hexs")]
    pub group: GroupId,
    pub dev: PublicKey,
    pub req: String,
    #[serde(with = "hexs")]
    pub sig: [u8; 64],
}

impl JoinConsent {
    fn message(group: &GroupId, dev: &PublicKey, req: &str) -> Vec<u8> {
        let mut m = CONSENT_PREFIX.to_vec();
        m.extend_from_slice(group);
        m.extend_from_slice(dev.as_bytes());
        m.extend_from_slice(&(req.len() as u32).to_be_bytes());
        m.extend_from_slice(req.as_bytes());
        m
    }

    /// `key`'s consent to join `group` with request `req`.
    pub fn sign(key: &SecretKey, group: GroupId, req: &str) -> Self {
        let dev = key.public();
        let sig = key.sign(&Self::message(&group, &dev, req)).to_bytes();
        Self { group, dev, req: req.to_string(), sig }
    }

    /// Whether `dev` signed it.
    pub fn verify(&self) -> bool {
        self.dev.verify(&Self::message(&self.group, &self.dev, &self.req), &Signature::from_bytes(&self.sig)).is_ok()
    }
}

/// The proofs that go with rosters: approvals and leave notes.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Proofs {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub approvals: Vec<Approval>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub leaves: Vec<LeaveNote>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub consents: Vec<JoinConsent>,
}

/// A long reply can cover many approval windows. Index the signed bases once per batch.
pub(crate) struct ProofIndex<'a> {
    proofs: &'a Proofs,
    approvals: Vec<&'a Approval>,
}

impl ProofIndex<'_> {
    pub(crate) fn witnesses_in(&self, history: &[Roster], child: &Roster) -> Result<Proofs, RosterError> {
        let low = child.version.saturating_sub(APPROVAL_SPAN);
        let high = child.version.saturating_add(APPROVAL_SPAN);
        let start = self.approvals.partition_point(|a| a.base < low);
        let end = self.approvals.partition_point(|a| a.base <= high);
        self.proofs.witnesses_using(history, child, self.approvals[start..end].iter().copied())
    }
}

impl Proofs {
    pub(crate) fn index(&self) -> ProofIndex<'_> {
        let mut approvals: Vec<_> = self.approvals.iter().collect();
        approvals.sort_by_key(|a| a.base);
        ProofIndex { proofs: self, approvals }
    }

    /// Combine evidence for validation, without applying the recent-cache retention policy.
    pub fn append(&mut self, mut other: Proofs) {
        self.approvals.append(&mut other.approvals);
        self.consents.append(&mut other.consents);
        self.leaves.append(&mut other.leaves);
    }

    pub fn is_empty(&self) -> bool {
        self.approvals.is_empty() && self.leaves.is_empty() && self.consents.is_empty()
    }

    /// Proofs of one approval.
    pub fn of_approval(a: &Approval) -> Self {
        Self { approvals: vec![a.clone()], ..Self::default() }
    }

    /// Takes in other proofs (each once; leave notes without the rosters they carried), keeping the newest [`PROOFS_KEEP`] of each.
    pub fn extend(&mut self, other: &Proofs) {
        fn remember<T: PartialEq + Clone>(recent: &mut Vec<T>, item: &T) {
            if !recent.contains(item) {
                recent.push(item.clone());
            }
            recent.drain(..recent.len().saturating_sub(PROOFS_KEEP));
        }
        for a in &other.approvals {
            remember(&mut self.approvals, a);
        }
        for l in &other.leaves {
            let mut note = l.clone();
            note.rosters.clear();
            remember(&mut self.leaves, &note);
        }
        for c in &other.consents {
            remember(&mut self.consents, c);
        }
    }

    /// What a device new to a group (it holds none of its rosters) checks of the rosters it is given: the roster that began its own
    /// membership (the one that added it) and every one after it, each against the rosters before it. Those before it are taken as they
    /// are: the device has nothing older to go by (as for any first roster), and a group's earlier changes may have been made before
    /// these proofs were kept. When the first roster given already lists the device, there is no roster to check its own add against.
    pub fn check_from_member(&self, rosters: &[Roster], dev: &PublicKey) -> Result<(), RosterError> {
        let head = rosters.last().ok_or(RosterError::Gap)?;
        let since = head.member(dev).ok_or(RosterError::NotApproved)?.added_at;
        let start = rosters.iter().rposition(|r| !r.member(dev).is_some_and(|m| m.added_at == since)).map_or(0, |i| i + 1);
        let proofs = self.index();
        for i in start.max(1)..rosters.len() {
            proofs.witnesses_in(&rosters[..i], &rosters[i])?;
        }
        Ok(())
    }

    /// What a device new to a group checks when its invite named the roster it was invited from (`anchor`, the roster's hash, which came
    /// through the inviter's own channel: a code, link, QR, Nearby or a linked device): that roster is among those given, and every one
    /// after it is checked against the rosters before it. `Err(Gap)` when that roster is not among them (the history kept no longer
    /// reaches back to it: the invite is too old to check).
    pub fn check_from_anchor(&self, rosters: &[Roster], anchor: &crate::roster::Hash) -> Result<(), RosterError> {
        let start = rosters.iter().position(|r| &r.hash() == anchor).ok_or(RosterError::Gap)?;
        let proofs = self.index();
        for i in start + 1..rosters.len() {
            proofs.witnesses_in(&rosters[..i], &rosters[i])?;
        }
        Ok(())
    }

    /// Checks that every change `child` makes to `parent` that needs approval has it (see the module notes), with no rosters before
    /// `parent` to go by (see [`Proofs::check_in`]).
    pub fn check(&self, parent: &Roster, child: &Roster) -> Result<(), RosterError> {
        self.check_in(std::slice::from_ref(parent), child)
    }

    /// Checks that every change `child` makes to the last of `history` (its parent; the rosters before it, oldest first, as far back as
    /// they are held) that needs approval has it (see the module notes). `Err(NotApproved)` names nothing more: the roster is simply not
    /// adopted.
    pub fn check_in(&self, history: &[Roster], child: &Roster) -> Result<(), RosterError> {
        self.witnesses_using(history, child, self.approvals.iter()).map(|_| ())
    }

    /// The specific signed proofs that justify this transition. Only these need to be archived
    /// with the accepted roster, regardless of how many unrelated proofs a peer supplied.
    pub fn witnesses_in(&self, history: &[Roster], child: &Roster) -> Result<Proofs, RosterError> {
        self.witnesses_using(history, child, self.approvals.iter())
    }

    fn witnesses_using<'a>(&self, history: &[Roster], child: &Roster, candidates: impl Iterator<Item = &'a Approval> + Clone) -> Result<Proofs, RosterError> {
        let mut used = Proofs::default();
        let parent = history.last().ok_or(RosterError::Gap)?;
        let after = |base: u64| &history[history.partition_point(|r| r.version <= base)..];
        let signer = child.by;
        let others = |skip: &[PublicKey]| parent.members.iter().any(|m| m.dev != signer && !skip.contains(&m.dev));
        let approval = |kind: ApprovalKind, f: &dyn Fn(&Approval) -> bool| candidates.clone().find(|a| a.kind == kind && f(a) && a.good_for(parent, child));
        for op in diff(parent, child) {
            match op.op {
                Op::Add(m) => {
                    if !others(&[]) {
                        continue;
                    }
                    let fresh = |a: &Approval| a.dev == Some(m.dev) && after(a.base).iter().all(|r| r.member(&m.dev).is_none());
                    let consent = |a: &Approval| self.consents.iter().find(|c| c.group == child.group && c.dev == m.dev && c.req == a.req && c.verify());
                    let a = approval(ApprovalKind::Join, &|a| fresh(a) && (a.by != signer || consent(a).is_some()))
                        .or_else(|| approval(ApprovalKind::Add, &|a| a.by != signer && fresh(a)))
                        .ok_or(RosterError::NotApproved)?;
                    if a.by == signer {
                        used.consents.push(consent(a).ok_or(RosterError::NotApproved)?.clone());
                    }
                    used.approvals.push(a.clone());
                }
                Op::Remove(d) | Op::Leave(d) => {
                    let since = parent.member(&d).map_or(0, |m| m.added_at);
                    // A note signed before this membership began (the device knew only rosters from before it) was for an earlier one.
                    let start = membership_start(history, &d, since);
                    if let Some(note) = self.leaves.iter().find(|l| l.group == child.group && l.dev == d && l.t.saturating_add(LEAVE_SKEW_MS) >= since && start.is_none_or(|s| l.version >= s) && l.verify()) {
                        let mut note = note.clone();
                        note.rosters.clear();
                        used.leaves.push(note);
                    } else if others(&[d]) {
                        let a = approval(ApprovalKind::Remove, &|a| a.dev == Some(d) && a.by != signer && a.by != d && a.since == since).ok_or(RosterError::NotApproved)?;
                        used.approvals.push(a.clone());
                    }
                }
                Op::MakeAdmin(_) => {}
            }
        }
        if child.name != parent.name && others(&[]) {
            let a = approval(ApprovalKind::Rename, &|a| a.name == child.name && a.by != signer && after(a.base).iter().all(|r| r.name != child.name)).ok_or(RosterError::NotApproved)?;
            used.approvals.push(a.clone());
        }
        Ok(used)
    }
}

/// The version of the first roster of the membership of `dev` that began at `since` (its `added_at`), when `history` shows where it
/// began; none when it began before the oldest roster held (or `dev` is not in the last).
fn membership_start(history: &[Roster], dev: &PublicKey, since: u64) -> Option<u64> {
    let mut start = None;
    for r in history.iter().rev() {
        if r.member(dev).is_some_and(|m| m.added_at == since) {
            start = Some(r.version);
        } else {
            return start;
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ops::{apply, PendingOp};
    use crate::roster::Chain;
    use crate::testutil::*;

    /// A group of A, B and C (all admins), made by A.
    fn three() -> (SecretKey, SecretKey, SecretKey, Chain) {
        let (a, b, c) = (key(), key(), key());
        let mut chain = two_admins(&a, &b);
        let op = PendingOp { by: a.public(), t: 1200, op: Op::Add(member(&c, true, 0)) };
        chain.push(apply(chain.head(), &[op], &[], &a, 1200).unwrap().unwrap().roster).unwrap();
        (a, b, c, chain)
    }

    fn removed(chain: &Chain, by: &SecretKey, dev: &PublicKey) -> Roster {
        let op = PendingOp { by: by.public(), t: 2000, op: Op::Remove(*dev) };
        apply(chain.head(), &[op], &[], by, 2000).unwrap().unwrap().roster
    }

    #[test]
    fn a_removal_signed_by_one_member_alone_is_refused_and_another_members_approval_lets_it_in() {
        let (a, b, c, chain) = three();
        let head = chain.head().clone();
        let r = removed(&chain, &a, &c.public());
        let none = Proofs::default();
        assert_eq!(none.check(&head, &r), Err(RosterError::NotApproved));
        let since = head.member(&c.public()).unwrap().added_at;
        // The signer's own approval, and the removed device's, do not count.
        for k in [&a, &c] {
            let p = Proofs { approvals: vec![Approval::sign(k, head.group, ApprovalKind::Remove, Some(c.public()), "", since, head.version, "r1")], leaves: vec![], ..Default::default() };
            assert_eq!(p.check(&head, &r), Err(RosterError::NotApproved));
        }
        // B's approval does.
        let ok = Proofs { approvals: vec![Approval::sign(&b, head.group, ApprovalKind::Remove, Some(c.public()), "", since, head.version, "r1")], leaves: vec![], ..Default::default() };
        assert_eq!(ok.check(&head, &r), Ok(()));
        // B's approval for an earlier membership of C (another `added_at`), for another group, too old, or forged: refused.
        let bad = [
            Approval::sign(&b, head.group, ApprovalKind::Remove, Some(c.public()), "", since + 1, head.version, "r1"),
            Approval::sign(&b, [9; 16], ApprovalKind::Remove, Some(c.public()), "", since, head.version, "r1"),
            Approval::sign(&b, head.group, ApprovalKind::Remove, Some(c.public()), "", since, head.version + APPROVAL_SPAN + 5, "r1"),
            Approval::sign(&b, head.group, ApprovalKind::Remove, Some(b.public()), "", since, head.version, "r1"),
            Approval { req: "r2".into(), ..ok.approvals[0].clone() },
        ];
        for x in bad {
            let p = Proofs { approvals: vec![x.clone()], leaves: vec![], ..Default::default() };
            assert_eq!(p.check(&head, &r), Err(RosterError::NotApproved), "{x:?}");
        }
        // C's own leave note is proof of a leave.
        let note = LeaveNote::sign(&c, head.group, head.version, 3000);
        assert_eq!(Proofs { approvals: vec![], leaves: vec![note], ..Default::default() }.check(&head, &r), Ok(()));
        // A leave note signed by another device is not.
        let mut forged = LeaveNote::sign(&b, head.group, head.version, 3000);
        forged.dev = c.public();
        assert_eq!(Proofs { approvals: vec![], leaves: vec![forged], ..Default::default() }.check(&head, &r), Err(RosterError::NotApproved));
    }

    #[test]
    fn with_nobody_else_to_approve_no_proof_is_needed() {
        let (a, b) = (key(), key());
        let chain = two_admins(&a, &b);
        let head = chain.head().clone();
        // Two members: removing the other one is the deliberate exception.
        assert_eq!(Proofs::default().check(&head, &removed(&chain, &a, &b.public())), Ok(()));
        // Alone: adding and renaming.
        let solo = Chain::new(chain.rosters()[0].clone()).unwrap();
        let x = key();
        let op = PendingOp { by: a.public(), t: 1500, op: Op::Add(member(&x, true, 0)) };
        let added = apply(solo.head(), &[op], &[], &a, 1500).unwrap().unwrap().roster;
        assert_eq!(Proofs::default().check(solo.head(), &added), Ok(()));
        let renamed = solo.head().next("New", 0, solo.head().members.clone(), &a, 1600);
        assert_eq!(Proofs::default().check(solo.head(), &renamed), Ok(()));
    }

    #[test]
    fn adds_and_renames_need_another_members_yes_and_a_join_may_be_let_in_by_the_member_it_asked() {
        let (a, b, _c, chain) = three();
        let head = chain.head().clone();
        let x = key();
        let op = PendingOp { by: a.public(), t: 1500, op: Op::Add(member(&x, true, 0)) };
        let added = apply(&head, &[op], &[], &a, 1500).unwrap().unwrap().roster;
        assert_eq!(Proofs::default().check(&head, &added), Err(RosterError::NotApproved));
        // A Nearby or linked add: approved by the signer itself is not enough; by B it is.
        let own = Proofs { approvals: vec![Approval::sign(&a, head.group, ApprovalKind::Add, Some(x.public()), "", 0, head.version, "q")], leaves: vec![], ..Default::default() };
        assert_eq!(own.check(&head, &added), Err(RosterError::NotApproved));
        let by_b = Proofs { approvals: vec![Approval::sign(&b, head.group, ApprovalKind::Add, Some(x.public()), "", 0, head.version, "q")], leaves: vec![], ..Default::default() };
        assert_eq!(by_b.check(&head, &added), Ok(()));
        // A join by code: any member's yes; the member that made the code (and signs the roster) too, but only with the joiner's own
        // consent to that request.
        let join = Proofs { approvals: vec![Approval::sign(&a, head.group, ApprovalKind::Join, Some(x.public()), "", 0, head.version, "q")], leaves: vec![], ..Default::default() };
        assert_eq!(join.check(&head, &added), Err(RosterError::NotApproved));
        for (c, ok) in [(JoinConsent::sign(&x, head.group, "q"), true), (JoinConsent::sign(&x, head.group, "other"), false), (JoinConsent::sign(&x, [9; 16], "q"), false), (JoinConsent { dev: x.public(), ..JoinConsent::sign(&b, head.group, "q") }, false)] {
            let p = Proofs { consents: vec![c], ..join.clone() };
            assert_eq!(p.check(&head, &added).is_ok(), ok);
        }
        let by_b_join = Proofs { approvals: vec![Approval::sign(&b, head.group, ApprovalKind::Join, Some(x.public()), "", 0, head.version, "q")], ..Default::default() };
        assert_eq!(by_b_join.check(&head, &added), Ok(()));
        // A stranger's yes is not one.
        let s = key();
        let stranger = Proofs { approvals: vec![Approval::sign(&s, head.group, ApprovalKind::Join, Some(x.public()), "", 0, head.version, "q")], leaves: vec![], ..Default::default() };
        assert_eq!(stranger.check(&head, &added), Err(RosterError::NotApproved));
        // A rename needs a yes for that name by another member.
        let renamed = head.next("Other", head.epoch, head.members.clone(), &a, 1600);
        assert_eq!(Proofs::default().check(&head, &renamed), Err(RosterError::NotApproved));
        let wrong = Proofs { approvals: vec![Approval::sign(&b, head.group, ApprovalKind::Rename, None, "Else", 0, head.version, "n")], leaves: vec![], ..Default::default() };
        assert_eq!(wrong.check(&head, &renamed), Err(RosterError::NotApproved));
        let right = Proofs { approvals: vec![Approval::sign(&b, head.group, ApprovalKind::Rename, None, "Other", 0, head.version, "n")], leaves: vec![], ..Default::default() };
        assert_eq!(right.check(&head, &renamed), Ok(()));
        // Making a member an admin needs nothing.
        let same = head.next(&head.name, head.epoch, head.members.clone(), &a, 1700);
        assert_eq!(Proofs::default().check(&head, &same), Ok(()));
    }

    #[test]
    fn proofs_survive_json_and_are_kept_bounded() {
        let (a, b, c, chain) = three();
        let head = chain.head().clone();
        let ap = Approval::sign(&b, head.group, ApprovalKind::Remove, Some(c.public()), "", 7, head.version, "r");
        let back: Approval = serde_json::from_str(&serde_json::to_string(&ap).unwrap()).unwrap();
        assert!(back.verify());
        let mut p = Proofs::default();
        for i in 0..(PROOFS_KEEP + 10) {
            p.extend(&Proofs { approvals: vec![Approval::sign(&a, head.group, ApprovalKind::Join, Some(b.public()), "", 0, i as u64, "x")], leaves: vec![], ..Default::default() });
        }
        p.extend(&p.clone());
        assert_eq!(p.approvals.len(), PROOFS_KEEP);
        assert_eq!(p.approvals.last().unwrap().base, (PROOFS_KEEP + 9) as u64);
    }

    /// `chain` with `next` signed by `by` pushed.
    fn push(chain: &mut Chain, by: &SecretKey, op: Op, t: u64) -> Roster {
        let r = apply(chain.head(), &[PendingOp { by: by.public(), t, op }], &[], by, t).unwrap().unwrap().roster;
        chain.push(r.clone()).unwrap();
        r
    }

    #[test]
    fn an_add_or_rename_approval_is_good_for_its_change_once() {
        let (a, b, _c, mut chain) = three();
        let x = key();
        let base = chain.head().version;
        let add = Proofs::of_approval(&Approval::sign(&b, chain.head().group, ApprovalKind::Add, Some(x.public()), "", 0, base, "q"));
        // X is added with B's yes, then removed (B agreeing); A adds X again with the same yes: refused.
        let first = apply(chain.head(), &[PendingOp { by: a.public(), t: 3000, op: Op::Add(member(&x, false, 0)) }], &[], &a, 3000).unwrap().unwrap().roster;
        assert_eq!(add.check_in(chain.rosters(), &first), Ok(()));
        chain.push(first).unwrap();
        push(&mut chain, &a, Op::Remove(x.public()), 3100);
        let again = apply(chain.head(), &[PendingOp { by: a.public(), t: 3200, op: Op::Add(member(&x, false, 0)) }], &[], &a, 3200).unwrap().unwrap().roster;
        assert_eq!(add.check_in(chain.rosters(), &again), Err(RosterError::NotApproved));
        // A yes made after X went is good.
        let fresh = Proofs::of_approval(&Approval::sign(&b, chain.head().group, ApprovalKind::Add, Some(x.public()), "", 0, chain.head().version, "q2"));
        assert_eq!(fresh.check_in(chain.rosters(), &again), Ok(()));
        // Renamed to "Camp" with B's yes, then back; the same yes does not rename it to "Camp" again.
        let old = chain.head().name.clone();
        let rename = Proofs::of_approval(&Approval::sign(&b, chain.head().group, ApprovalKind::Rename, None, "Camp", 0, chain.head().version, "n"));
        let trip = chain.head().next("Camp", chain.head().epoch, chain.head().members.clone(), &a, 3300);
        assert_eq!(rename.check_in(chain.rosters(), &trip), Ok(()));
        chain.push(trip).unwrap();
        let back = chain.head().next(&old, chain.head().epoch, chain.head().members.clone(), &a, 3400);
        chain.push(back).unwrap();
        let trip2 = chain.head().next("Camp", chain.head().epoch, chain.head().members.clone(), &a, 3500);
        assert_eq!(rename.check_in(chain.rosters(), &trip2), Err(RosterError::NotApproved));
    }

    #[test]
    fn a_leave_note_counts_only_for_the_membership_it_was_signed_in() {
        let (a, b, c, mut chain) = three();
        // C leaves (its note signed at the version it knew), and is added again a moment later.
        let note = LeaveNote::sign(&c, chain.head().group, chain.head().version, 5000);
        push(&mut chain, &a, Op::Remove(c.public()), 5000);
        let added = push(&mut chain, &a, Op::Add(member(&c, false, 0)), 5001);
        let since = added.member(&c.public()).unwrap().added_at;
        assert!(note.t.saturating_add(LEAVE_SKEW_MS) >= since, "within the clock allowance, so only the version tells");
        let removed = apply(chain.head(), &[PendingOp { by: a.public(), t: 5100, op: Op::Remove(c.public()) }], &[], &a, 5100).unwrap().unwrap().roster;
        let old_note = Proofs { leaves: vec![note], ..Default::default() };
        assert_eq!(old_note.check_in(chain.rosters(), &removed), Err(RosterError::NotApproved));
        // A note C signs in its new membership counts.
        let new_note = Proofs { leaves: vec![LeaveNote::sign(&c, chain.head().group, chain.head().version, 5050)], ..Default::default() };
        assert_eq!(new_note.check_in(chain.rosters(), &removed), Ok(()));
        let _ = b;
    }

    #[test]
    fn a_device_new_to_a_group_checks_the_roster_that_added_it_and_every_one_after() {
        let (a, b, c, mut chain) = three();
        let x = key();
        // Before X: C removed by A alone (as before proofs were kept). X cannot judge that, and takes it.
        push(&mut chain, &a, Op::Remove(c.public()), 3000);
        let base = chain.head().version;
        let add_x = push(&mut chain, &a, Op::Add(member(&x, false, 0)), 3100);
        let ok = Proofs::of_approval(&Approval::sign(&b, add_x.group, ApprovalKind::Add, Some(x.public()), "", 0, base, "q"));
        assert_eq!(ok.check_from_member(chain.rosters(), &x.public()), Ok(()));
        // X's own add without its approval: refused.
        assert_eq!(Proofs::default().check_from_member(chain.rosters(), &x.public()), Err(RosterError::NotApproved));
        // A change after X's add without its proof: refused.
        push(&mut chain, &a, Op::Remove(b.public()), 3200);
        assert_eq!(ok.check_from_member(chain.rosters(), &x.public()), Err(RosterError::NotApproved));
        // A device not in the rosters given takes nothing.
        assert_eq!(ok.check_from_member(chain.rosters(), &key().public()), Err(RosterError::NotApproved));
    }

    #[test]
    fn a_device_invited_from_a_roster_checks_every_change_after_it_and_needs_that_roster() {
        let (a, b, c, mut chain) = three();
        let x = key();
        let anchor = chain.head().hash();
        // After the roster the invite named: C removed by A alone. A list that starts with X already in it does not hide that.
        push(&mut chain, &a, Op::Remove(c.public()), 3000);
        let base = chain.head().version;
        let add_x = push(&mut chain, &a, Op::Add(member(&x, false, 0)), 3100);
        let ok = Proofs::of_approval(&Approval::sign(&b, add_x.group, ApprovalKind::Add, Some(x.public()), "", 0, base, "q"));
        assert_eq!(ok.check_from_anchor(chain.rosters(), &anchor), Err(RosterError::NotApproved));
        // Invited from the roster after that removal: X's own add, with its approval, is all there is to check.
        let later = chain.rosters()[chain.rosters().len() - 2].hash();
        assert_eq!(ok.check_from_anchor(chain.rosters(), &later), Ok(()));
        assert_eq!(Proofs::default().check_from_anchor(chain.rosters(), &later), Err(RosterError::NotApproved));
        // The roster the invite named is not among those given (too old, or another group's): nothing is taken.
        let given = &chain.rosters()[chain.rosters().len() - 1..];
        assert_eq!(ok.check_from_anchor(given, &later), Err(RosterError::Gap));
        assert_eq!(ok.check_from_anchor(chain.rosters(), &[7; 32]), Err(RosterError::Gap));
    }
}
