//! The proof that a change to a group's members or name was approved, as every member checks it before it adopts a roster.
//!
//! A roster is signed by one member. On its own that proves only that this one member made the change, while the rule is that another
//! member approves it (see the requests in the sync engine). So a roster that adds or removes a member, or renames the group, is adopted
//! from another device only with its proof:
//!
//! - an add: an [`Approval`] of kind `join` (by any member of the parent roster: a code's joiner may be let in by the member that gave
//!   the code) or `add` (by a member other than the one that signed the roster);
//! - a removal: the device's own signed [`LeaveNote`] (it left), or an [`Approval`] of kind `remove` by a member that is neither the
//!   signer nor the device removed, bound to the membership removed (its `added_at`), so it is never good for a later membership;
//! - a rename: an [`Approval`] of kind `rename` for that name, by a member other than the signer.
//!
//! When the parent roster has nobody who could approve (the signer is alone; for a removal, the signer and the device are the only two),
//! no proof is needed: that is the rule the requests follow too. Making a member an admin needs none. An approval is good for rosters
//! within [`APPROVAL_SPAN`] versions of the roster its approver held, so an old one cannot be kept for later.
//!
//! The proofs travel with the rosters ([`Proofs`]) and are kept with the group, at most [`PROOFS_KEEP`] of each.

use crate::hexs;
use crate::ops::{diff, LeaveNote, Op};
use crate::roster::{GroupId, Roster, RosterError};
use cache_store::keys::{PublicKey, SecretKey, Signature};
use serde::{Deserialize, Serialize};

/// The start of what an approval signs.
const APPROVAL_PREFIX: &[u8] = b"cache group approval v1";
/// An approval made at roster version `v` is good for a roster version within this many of `v`, either way.
pub const APPROVAL_SPAN: u64 = 16;
/// How many approvals, and how many leave notes, a group keeps.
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

/// The proofs that go with rosters: approvals and leave notes.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Proofs {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub approvals: Vec<Approval>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub leaves: Vec<LeaveNote>,
}

impl Proofs {
    pub fn is_empty(&self) -> bool {
        self.approvals.is_empty() && self.leaves.is_empty()
    }

    /// Takes in other proofs (each once; leave notes without the rosters they carried), keeping the newest [`PROOFS_KEEP`] of each.
    pub fn extend(&mut self, other: &Proofs) {
        for a in &other.approvals {
            if !self.approvals.contains(a) {
                self.approvals.push(a.clone());
            }
        }
        for l in &other.leaves {
            let mut l = l.clone();
            l.rosters.clear();
            if !self.leaves.contains(&l) {
                self.leaves.push(l);
            }
        }
        let n = self.approvals.len().saturating_sub(PROOFS_KEEP);
        self.approvals.drain(..n);
        let n = self.leaves.len().saturating_sub(PROOFS_KEEP);
        self.leaves.drain(..n);
    }

    /// Checks that every change `child` makes to `parent` that needs approval has it (see the module notes). `Err(NotApproved)` names
    /// nothing more: the roster is simply not adopted.
    pub fn check(&self, parent: &Roster, child: &Roster) -> Result<(), RosterError> {
        let signer = child.by;
        let others = |skip: &[PublicKey]| parent.members.iter().any(|m| m.dev != signer && !skip.contains(&m.dev));
        let approved = |kind: ApprovalKind, f: &dyn Fn(&Approval) -> bool| self.approvals.iter().any(|a| a.kind == kind && a.good_for(parent, child) && f(a));
        for op in diff(parent, child) {
            let ok = match op.op {
                Op::Add(m) => {
                    !others(&[])
                        || approved(ApprovalKind::Join, &|a| a.dev == Some(m.dev))
                        || approved(ApprovalKind::Add, &|a| a.dev == Some(m.dev) && a.by != signer)
                }
                Op::Remove(d) | Op::Leave(d) => {
                    let since = parent.member(&d).map_or(0, |m| m.added_at);
                    self.leaves.iter().any(|l| l.group == child.group && l.dev == d && l.t.saturating_add(LEAVE_SKEW_MS) >= since && l.verify())
                        || !others(&[d])
                        || approved(ApprovalKind::Remove, &|a| a.dev == Some(d) && a.by != signer && a.by != d && a.since == since)
                }
                Op::MakeAdmin(_) => true,
            };
            if !ok {
                return Err(RosterError::NotApproved);
            }
        }
        if child.name != parent.name && others(&[]) && !approved(ApprovalKind::Rename, &|a| a.name == child.name && a.by != signer) {
            return Err(RosterError::NotApproved);
        }
        Ok(())
    }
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
            let p = Proofs { approvals: vec![Approval::sign(k, head.group, ApprovalKind::Remove, Some(c.public()), "", since, head.version, "r1")], leaves: vec![] };
            assert_eq!(p.check(&head, &r), Err(RosterError::NotApproved));
        }
        // B's approval does.
        let ok = Proofs { approvals: vec![Approval::sign(&b, head.group, ApprovalKind::Remove, Some(c.public()), "", since, head.version, "r1")], leaves: vec![] };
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
            let p = Proofs { approvals: vec![x.clone()], leaves: vec![] };
            assert_eq!(p.check(&head, &r), Err(RosterError::NotApproved), "{x:?}");
        }
        // C's own leave note is proof of a leave.
        let note = LeaveNote::sign(&c, head.group, head.version, 3000);
        assert_eq!(Proofs { approvals: vec![], leaves: vec![note] }.check(&head, &r), Ok(()));
        // A leave note signed by another device is not.
        let mut forged = LeaveNote::sign(&b, head.group, head.version, 3000);
        forged.dev = c.public();
        assert_eq!(Proofs { approvals: vec![], leaves: vec![forged] }.check(&head, &r), Err(RosterError::NotApproved));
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
        let own = Proofs { approvals: vec![Approval::sign(&a, head.group, ApprovalKind::Add, Some(x.public()), "", 0, head.version, "q")], leaves: vec![] };
        assert_eq!(own.check(&head, &added), Err(RosterError::NotApproved));
        let by_b = Proofs { approvals: vec![Approval::sign(&b, head.group, ApprovalKind::Add, Some(x.public()), "", 0, head.version, "q")], leaves: vec![] };
        assert_eq!(by_b.check(&head, &added), Ok(()));
        // A join by code: any member's yes, the member that made the code too.
        let join = Proofs { approvals: vec![Approval::sign(&a, head.group, ApprovalKind::Join, Some(x.public()), "", 0, head.version, "q")], leaves: vec![] };
        assert_eq!(join.check(&head, &added), Ok(()));
        // A stranger's yes is not one.
        let s = key();
        let stranger = Proofs { approvals: vec![Approval::sign(&s, head.group, ApprovalKind::Join, Some(x.public()), "", 0, head.version, "q")], leaves: vec![] };
        assert_eq!(stranger.check(&head, &added), Err(RosterError::NotApproved));
        // A rename needs a yes for that name by another member.
        let renamed = head.next("Other", head.epoch, head.members.clone(), &a, 1600);
        assert_eq!(Proofs::default().check(&head, &renamed), Err(RosterError::NotApproved));
        let wrong = Proofs { approvals: vec![Approval::sign(&b, head.group, ApprovalKind::Rename, None, "Else", 0, head.version, "n")], leaves: vec![] };
        assert_eq!(wrong.check(&head, &renamed), Err(RosterError::NotApproved));
        let right = Proofs { approvals: vec![Approval::sign(&b, head.group, ApprovalKind::Rename, None, "Other", 0, head.version, "n")], leaves: vec![] };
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
            p.extend(&Proofs { approvals: vec![Approval::sign(&a, head.group, ApprovalKind::Join, Some(b.public()), "", 0, i as u64, "x")], leaves: vec![] });
        }
        p.extend(&p.clone());
        assert_eq!(p.approvals.len(), PROOFS_KEEP);
        assert_eq!(p.approvals.last().unwrap().base, (PROOFS_KEEP + 9) as u64);
    }
}
