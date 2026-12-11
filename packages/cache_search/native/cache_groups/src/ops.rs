//! Operations on a roster: what an admin keeps as pending when it loses a conflict, and how it re-applies them on the winner.

use crate::hexs;
use crate::roster::{GroupId, Member, Roster, RosterError};
use cache_store::keys::{PublicKey, SecretKey, Signature};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;

/// The start of what a leave note signs.
const LEAVE_PREFIX: &[u8] = b"cache group leave v1";

/// One change to the member list.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum Op {
    /// Add a member (its seniority is given when it is applied).
    Add(Member),
    Remove(PublicKey),
    MakeAdmin(PublicKey),
    /// The device leaves; `by` must be that device.
    Leave(PublicKey),
}

/// An operation and who made it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PendingOp {
    pub by: PublicKey,
    pub t: u64,
    pub op: Op,
}

/// A new roster made by [`apply`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Applied {
    pub roster: Roster,
    /// A device was removed or left: the epoch went up, so the group key must be rotated.
    pub rotate: bool,
}

/// "`dev` leaves `group`", signed by `dev` and sent to the admins.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LeaveNote {
    #[serde(with = "hexs")]
    pub group: GroupId,
    pub dev: PublicKey,
    /// The roster version the device knew.
    pub version: u64,
    pub t: u64,
    #[serde(with = "hexs")]
    pub sig: [u8; 64],
    /// Not signed: the rosters the leaver signed just before leaving (when it made every member of an older group an admin first), so
    /// a member that has not seen them yet can take them in before it acts on the note. Empty otherwise.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub rosters: Vec<Roster>,
}

impl LeaveNote {
    fn message(group: &GroupId, dev: &PublicKey, version: u64, t: u64) -> Vec<u8> {
        let mut m = LEAVE_PREFIX.to_vec();
        m.extend_from_slice(group);
        m.extend_from_slice(dev.as_bytes());
        m.extend_from_slice(&version.to_be_bytes());
        m.extend_from_slice(&t.to_be_bytes());
        m
    }

    pub fn sign(key: &SecretKey, group: GroupId, version: u64, t: u64) -> Self {
        let dev = key.public();
        let sig = key.sign(&Self::message(&group, &dev, version, t)).to_bytes();
        Self { group, dev, version, t, sig, rosters: Vec::new() }
    }

    /// Whether `dev` signed it.
    pub fn verify(&self) -> bool {
        self.dev.verify(&Self::message(&self.group, &self.dev, self.version, self.t), &Signature::from_bytes(&self.sig)).is_ok()
    }

    /// The operation it asks for.
    pub fn op(&self) -> PendingOp {
        PendingOp { by: self.dev, t: self.t, op: Op::Leave(self.dev) }
    }
}

/// What the roster `child` changed from `parent`, as operations by `child.by`. A leave shows as a remove.
pub fn diff(parent: &Roster, child: &Roster) -> Vec<PendingOp> {
    let mk = |op| PendingOp { by: child.by, t: child.t, op };
    let mut v = Vec::new();
    for m in &child.members {
        match parent.member(&m.dev) {
            None => v.push(mk(Op::Add(m.clone()))),
            Some(p) if m.admin && !p.admin => v.push(mk(Op::MakeAdmin(m.dev))),
            _ => {}
        }
    }
    for p in &parent.members {
        if child.member(&p.dev).is_none() {
            v.push(mk(Op::Remove(p.dev)));
        }
    }
    v
}

/// Applies `ops` on `base` and signs the next version with `signer`; `None` when nothing changes.
///
/// - Only ops by a member of `base` count: an op by a device the winner removed is dropped. Add, Remove and MakeAdmin also need
///   `by` to be an admin in `base`; a Leave needs `by` to be the device leaving.
/// - A removal always wins: a device being removed or leaving is not made admin, and an Add for a device in `removed` (what the
///   winning branch removed, see [`crate::Merge`]) is dropped.
/// - A removal that would leave no admin is dropped. The epoch goes up by one if anyone was removed or left; an add keeps it.
///
/// The ops are checked against `base`, not against each other, so the result does not depend on their order, except that the
/// last-admin guard takes removals in the order given.
pub fn apply(base: &Roster, ops: &[PendingOp], removed: &[PublicKey], signer: &SecretKey, now: u64) -> Result<Option<Applied>, RosterError> {
    if !base.is_admin(&signer.public()) {
        return Err(RosterError::NotAdmin);
    }
    let allowed = |o: &&PendingOp| match &o.op {
        Op::Leave(d) => o.by == *d && base.member(d).is_some(),
        _ => base.is_admin(&o.by),
    };
    let ops: Vec<&PendingOp> = ops.iter().filter(allowed).collect();
    let leaving: HashSet<PublicKey> = ops
        .iter()
        .filter_map(|o| match &o.op {
            Op::Remove(d) | Op::Leave(d) => Some(*d),
            _ => None,
        })
        .collect();
    let gone: HashSet<PublicKey> = removed.iter().copied().collect();
    let mut members = base.members.clone();
    // Promotions first, then adds, then removals one by one.
    for o in &ops {
        if let Op::MakeAdmin(d) = &o.op {
            if !leaving.contains(d) {
                if let Some(m) = members.iter_mut().find(|m| m.dev == *d) {
                    m.admin = true;
                }
            }
        }
    }
    for o in &ops {
        if let Op::Add(m) = &o.op {
            if m.vouch_ok() && !members.iter().any(|x| x.dev == m.dev) && !gone.contains(&m.dev) && !leaving.contains(&m.dev) {
                let seniority = members.iter().map(|x| x.seniority).max().unwrap_or(0) + 1;
                members.push(Member { seniority, ..m.clone() });
            }
        }
    }
    let mut rotate = false;
    for o in &ops {
        if let Op::Remove(d) | Op::Leave(d) = &o.op {
            let Some(i) = members.iter().position(|m| m.dev == *d) else { continue };
            if members[i].admin && members.iter().filter(|m| m.admin).count() == 1 {
                continue;
            }
            members.remove(i);
            rotate = true;
        }
    }
    members.sort_by_key(|m| m.dev);
    if members == base.members {
        return Ok(None);
    }
    let roster = base.next(&base.name, base.epoch + rotate as u32, members, signer, now);
    Ok(Some(Applied { roster, rotate }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::roster::Chain;
    use crate::testutil::*;

    fn op(by: &SecretKey, op: Op) -> PendingOp {
        PendingOp { by: by.public(), t: 5000, op }
    }

    #[test]
    fn add_keeps_epoch_and_remove_bumps_it() {
        let (a, b, x) = (key(), key(), key());
        let mut chain = two_admins(&a, &b);
        let head = chain.head().clone();
        let r = apply(&head, &[op(&a, Op::Add(member(&x, false, 99)))], &[], &a, 5000).unwrap().unwrap();
        assert!(!r.rotate);
        assert_eq!(r.roster.epoch, head.epoch);
        assert_eq!(r.roster.member(&x.public()).unwrap().seniority, 2);
        chain.push(r.roster.clone()).unwrap();
        let r = apply(chain.head(), &[op(&a, Op::Remove(x.public()))], &[], &a, 6000).unwrap().unwrap();
        assert!(r.rotate);
        assert_eq!(r.roster.epoch, head.epoch + 1);
        assert!(r.roster.member(&x.public()).is_none());
        chain.push(r.roster).unwrap();
        chain.verify().unwrap();
    }

    #[test]
    fn a_member_added_as_an_admin_can_sign_and_an_older_group_is_made_equal_once() {
        let (a, x, y, z) = (key(), key(), key(), key());
        // Every joiner is added as an admin: x signs the next roster (adds z) like the creator could.
        let r1 = Roster::create([4; 16], "G", &a, rid(), 1);
        let r2 = apply(&r1, &[op(&a, Op::Add(member(&x, true, 0)))], &[], &a, 2).unwrap().unwrap().roster;
        let r3 = apply(&r2, &[op(&x, Op::Add(member(&z, true, 0)))], &[], &x, 3).unwrap().unwrap().roster;
        assert!(r3.members.iter().all(|m| m.admin));
        let mut chain = Chain::new(r1).unwrap();
        chain.push(r2).unwrap();
        chain.push(r3).unwrap();
        chain.verify().unwrap();
        // An older group: plain members. One admin signs them all in at once; doing it again changes nothing.
        let o1 = Roster::create([5; 16], "Old", &a, rid(), 1);
        let o2 = apply(&o1, &[op(&a, Op::Add(member(&x, false, 0))), op(&a, Op::Add(member(&y, false, 0)))], &[], &a, 2).unwrap().unwrap().roster;
        assert_eq!(o2.members.iter().filter(|m| m.admin).count(), 1);
        let promote: Vec<PendingOp> = o2.members.iter().filter(|m| !m.admin).map(|m| op(&a, Op::MakeAdmin(m.dev))).collect();
        let o3 = apply(&o2, &promote, &[], &a, 3).unwrap().unwrap();
        assert!(!o3.rotate, "the key does not change");
        assert!(o3.roster.members.iter().all(|m| m.admin));
        let again: Vec<PendingOp> = o3.roster.members.iter().filter(|m| !m.admin).map(|m| op(&a, Op::MakeAdmin(m.dev))).collect();
        assert!(again.is_empty());
        assert!(apply(&o3.roster, &promote, &[], &a, 4).unwrap().is_none(), "idempotent");
        // The promoted members can sign: y removes x.
        let o4 = apply(&o3.roster, &[op(&y, Op::Remove(x.public()))], &[], &y, 5).unwrap().unwrap();
        assert!(o4.rotate && o4.roster.member(&x.public()).is_none());
    }

    #[test]
    fn leave_and_make_admin() {
        let (a, x) = (key(), key());
        let r1 = Roster::create([3; 16], "G", &a, rid(), 1);
        let add = op(&a, Op::Add(member(&x, false, 0)));
        let r2 = apply(&r1, &[add], &[], &a, 2).unwrap().unwrap().roster;
        let up = apply(&r2, &[op(&a, Op::MakeAdmin(x.public()))], &[], &a, 3).unwrap().unwrap().roster;
        assert!(up.is_admin(&x.public()));
        // x leaves with a signed note, and a made-up note from someone else is no good.
        let note = LeaveNote::sign(&x, r2.group, 3, 4);
        assert!(note.verify());
        let mut forged = note.clone();
        forged.dev = a.public();
        assert!(!forged.verify());
        let gone = apply(&up, &[note.op()], &[], &a, 5).unwrap().unwrap();
        assert!(gone.rotate && gone.roster.member(&x.public()).is_none());
        // Nobody can make a leave for someone else.
        let fake = op(&a, Op::Leave(x.public()));
        assert!(apply(&up, &[fake], &[], &a, 5).unwrap().is_none());
    }

    #[test]
    fn last_admin_cannot_go_and_non_admin_cannot_sign() {
        let (a, x) = (key(), key());
        let r1 = Roster::create([3; 16], "G", &a, rid(), 1);
        assert!(apply(&r1, &[op(&a, Op::Remove(a.public()))], &[], &a, 2).unwrap().is_none());
        assert!(apply(&r1, &[LeaveNote::sign(&a, r1.group, 1, 2).op()], &[], &a, 2).unwrap().is_none());
        assert_eq!(apply(&r1, &[], &[], &x, 2), Err(RosterError::NotAdmin));
    }

    #[test]
    fn ops_by_non_admins_and_bad_vouches_are_dropped() {
        let (a, b, x, y) = (key(), key(), key(), key());
        let r1 = Roster::create([3; 16], "G", &a, rid(), 1);
        let r2 = apply(&r1, &[op(&a, Op::Add(member(&b, false, 0)))], &[], &a, 2).unwrap().unwrap().roster;
        // b is a member but not an admin; x is not a member at all.
        assert!(apply(&r2, &[op(&b, Op::Add(member(&x, false, 0)))], &[], &a, 3).unwrap().is_none());
        assert!(apply(&r2, &[op(&x, Op::Add(member(&y, false, 0)))], &[], &a, 3).unwrap().is_none());
        let mut bad = member(&x, false, 0);
        bad.vouch = y.sign(&bad.rid).to_bytes();
        assert!(apply(&r2, &[op(&a, Op::Add(bad))], &[], &a, 3).unwrap().is_none());
    }

    #[test]
    fn reapplies_pending_ops_on_the_winner() {
        let (a, b, x, y) = (key(), key(), key(), key());
        let chain = two_admins(&a, &b);
        let head = chain.head().clone();
        // Both admins add a different device at the same version; a is senior and wins.
        let ra = apply(&head, &[op(&a, Op::Add(member(&x, false, 0)))], &[], &a, 3000).unwrap().unwrap().roster;
        let pb = op(&b, Op::Add(member(&y, false, 0)));
        let rb = apply(&head, &[pb], &[], &b, 3000).unwrap().unwrap().roster;
        let mut cb = chain.clone();
        cb.push(rb).unwrap();
        let m = cb.merge(std::slice::from_ref(&ra)).unwrap();
        assert!(m.adopted);
        assert_eq!(cb.head(), &ra);
        // b's add comes back as a pending op, and goes on top of the winner.
        assert_eq!(m.lost_ops.len(), 1);
        assert_eq!(m.lost_ops[0].by, b.public());
        let next = apply(cb.head(), &m.lost_ops, &m.removed, &b, 4000).unwrap().unwrap();
        cb.push(next.roster.clone()).unwrap();
        assert!(next.roster.member(&x.public()).is_some() && next.roster.member(&y.public()).is_some());
        assert_eq!(next.roster.version, 4);
        // The winner takes b's version in, and they agree.
        let mut ca = chain.clone();
        ca.push(ra).unwrap();
        assert!(ca.merge(cb.rosters()).unwrap().adopted);
        assert_eq!(ca.head(), cb.head());
    }

    #[test]
    fn removal_wins() {
        let (a, b, x) = (key(), key(), key());
        let mut chain = two_admins(&a, &b);
        let r = apply(chain.head(), &[op(&a, Op::Add(member(&x, false, 0)))], &[], &a, 2000).unwrap().unwrap().roster;
        chain.push(r).unwrap();
        let head = chain.head().clone();
        // a (the winner) removes x; b, at the same time, makes x an admin and adds x's friend.
        let ra = apply(&head, &[op(&a, Op::Remove(x.public()))], &[], &a, 3000).unwrap().unwrap().roster;
        let pend = [op(&b, Op::MakeAdmin(x.public()))];
        let rb = apply(&head, &pend, &[], &b, 3000).unwrap().unwrap().roster;
        assert!(rb.is_admin(&x.public()));
        let mut cb = chain.clone();
        cb.push(rb).unwrap();
        let m = cb.merge(std::slice::from_ref(&ra)).unwrap();
        assert!(m.adopted);
        assert_eq!(m.removed, vec![x.public()]);
        // Nothing of b's is left to do: x stays removed.
        assert!(apply(cb.head(), &m.lost_ops, &m.removed, &b, 4000).unwrap().is_none());
        assert!(cb.head().member(&x.public()).is_none());
        // An add of x that was made before the removal is dropped too.
        let add = op(&b, Op::Add(member(&x, false, 0)));
        assert!(apply(cb.head(), &[add], &m.removed, &b, 4000).unwrap().is_none());
        // Removal beats a promotion in the same batch.
        let batch = [op(&a, Op::MakeAdmin(x.public())), op(&b, Op::Remove(x.public()))];
        let r = apply(&head, &batch, &[], &a, 4000).unwrap().unwrap().roster;
        assert!(r.member(&x.public()).is_none());
    }

    #[test]
    fn ops_by_a_removed_device_are_dropped() {
        let (a, b, c, x) = (key(), key(), key(), key());
        let mut chain = two_admins(&a, &b);
        let r = apply(chain.head(), &[op(&a, Op::Add(member(&c, true, 0)))], &[], &a, 2000).unwrap().unwrap().roster;
        chain.push(r).unwrap();
        // The winner removed b. b's pending add of x is dropped when c re-applies it.
        let gone = apply(chain.head(), &[op(&a, Op::Remove(b.public()))], &[], &a, 3000).unwrap().unwrap().roster;
        let mut win = chain.clone();
        win.push(gone).unwrap();
        let pend = [op(&b, Op::Add(member(&x, false, 0)))];
        assert!(apply(win.head(), &pend, &[], &c, 4000).unwrap().is_none());
        // b cannot sign anything on the winner either.
        assert_eq!(apply(win.head(), &pend, &[], &b, 4000), Err(RosterError::NotAdmin));
    }

    #[test]
    fn diff_lists_the_changes() {
        let (a, b, x) = (key(), key(), key());
        let chain = two_admins(&a, &b);
        let p = chain.head();
        let c = p.next("G", 1, vec![p.members[0].clone(), member(&x, true, 5)], &a, 9);
        let d = diff(p, &c);
        assert!(d.iter().any(|o| matches!(&o.op, Op::Add(m) if m.dev == x.public())));
        assert!(d.iter().any(|o| matches!(&o.op, Op::Remove(_))));
        let _ = Chain::new(c);
    }
}
