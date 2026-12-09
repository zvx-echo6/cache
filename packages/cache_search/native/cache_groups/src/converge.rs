//! Property-style test: random concurrent edits by two admins always end on one roster.

use crate::ops::{apply, Op, PendingOp};
use crate::roster::{Chain, Member, Roster};
use crate::testutil::two_admins;
use cache_store::keys::SecretKey;
use rand::rngs::StdRng;
use rand::{Rng, SeedableRng};

const CASES: u64 = 1500;

struct Admin {
    key: SecretKey,
    chain: Chain,
}

fn rkey(rng: &mut StdRng) -> SecretKey {
    SecretKey::from_bytes(&rng.random())
}

fn rmember(rng: &mut StdRng, k: &SecretKey, admin: bool) -> Member {
    let mut rid = [0u8; 64];
    rng.fill(&mut rid[..]);
    Member::new(k, rid, admin, 0, 0)
}

/// One random edit by `who` on its own head, signed and pushed to its chain. An admin that was removed cannot edit.
fn edit(rng: &mut StdRng, who: &mut Admin, pool: &[SecretKey], now: &mut u64) -> bool {
    *now += 1;
    let head = who.chain.head().clone();
    let op = match rng.random_range(0..3) {
        0 => {
            let k = &pool[rng.random_range(0..pool.len())];
            let admin = rng.random_bool(0.3);
            Op::Add(rmember(rng, k, admin))
        }
        1 => Op::Remove(head.members[rng.random_range(0..head.members.len())].dev),
        _ => Op::MakeAdmin(head.members[rng.random_range(0..head.members.len())].dev),
    };
    let ops = [PendingOp { by: who.key.public(), t: *now, op }];
    match apply(&head, &ops, &[], &who.key, *now) {
        Ok(Some(a)) => {
            who.chain.push(a.roster).unwrap();
            true
        }
        _ => false,
    }
}

/// `who` takes `theirs` in, and re-applies its own lost operations on the winner.
fn sync(who: &mut Admin, theirs: &[Roster], now: &mut u64) {
    let m = who.chain.merge(theirs).unwrap();
    if !m.adopted {
        return;
    }
    let mine: Vec<PendingOp> = m.lost_ops.into_iter().filter(|o| o.by == who.key.public()).collect();
    *now += 1;
    if let Ok(Some(a)) = apply(who.chain.head(), &mine, &m.removed, &who.key, *now) {
        who.chain.push(a.roster).unwrap();
    }
}

#[test]
fn random_concurrent_edits_converge() {
    let (mut edits, mut conflicts) = (0u64, 0u64);
    for seed in 0..CASES {
        let mut rng = StdRng::seed_from_u64(seed);
        let (ka, kb) = (rkey(&mut rng), rkey(&mut rng));
        let pool: Vec<SecretKey> = (0..6).map(|_| rkey(&mut rng)).collect();
        let base = two_admins(&ka, &kb);
        let mut a = Admin { key: ka, chain: base.clone() };
        let mut b = Admin { key: kb, chain: base };
        let mut now = 10_000u64;
        for _round in 0..rng.random_range(1..=4) {
            for who in [&mut a, &mut b] {
                for _ in 0..rng.random_range(0..=3) {
                    edits += edit(&mut rng, who, &pool, &mut now) as u64;
                }
            }
            if a.chain.head().hash() != b.chain.head().hash() {
                conflicts += 1;
            }
            // Exchange chains, both ways at once, until they agree; a conflict settles in at most two exchanges.
            let mut exchanges = 0;
            while a.chain.head().hash() != b.chain.head().hash() {
                exchanges += 1;
                assert!(exchanges <= 2, "seed {seed}: no agreement after two exchanges");
                let (ta, tb) = (a.chain.rosters().to_vec(), b.chain.rosters().to_vec());
                sync(&mut a, &tb, &mut now);
                sync(&mut b, &ta, &mut now);
            }
            for who in [&a, &b] {
                who.chain.verify().unwrap();
                assert!(who.chain.head().members.iter().any(|m| m.admin), "seed {seed}: no admin left");
            }
        }
    }
    assert!(edits > 1000 && conflicts > 200, "the test must really exercise conflicts: {edits} edits, {conflicts} conflicts");
}

// ---- leave and remove (G7) ----

mod removal {
    use super::*;
    use crate::key::KeyRing;
    use crate::ops::LeaveNote;
    use crate::roster::Roster;
    use crate::testutil::{key, member, rid};

    /// Admins A (creator, most senior) and B, with the plain members `d` and `x` added (version 4, epoch 0).
    struct Setup {
        a: Admin,
        b: Admin,
        d: SecretKey,
        x: SecretKey,
    }

    fn setup() -> Setup {
        let (ka, kb, d, x) = (key(), key(), key(), key());
        let mut chain = two_admins(&ka, &kb);
        for (t, k) in [(3000, &d), (4000, &x)] {
            let add = PendingOp { by: ka.public(), t, op: Op::Add(member(k, false, 0)) };
            let r = apply(chain.head(), &[add], &[], &ka, t).unwrap().unwrap();
            chain.push(r.roster).unwrap();
        }
        assert_eq!(chain.head().version, 4);
        Setup { a: Admin { key: ka, chain: chain.clone() }, b: Admin { key: kb, chain }, d, x }
    }

    fn op(by: &SecretKey, o: Op) -> PendingOp {
        PendingOp { by: by.public(), t: 9000, op: o }
    }

    /// Both admins end on the same roster after exchanging chains (as `sync` does), at most two rounds.
    fn settle(a: &mut Admin, b: &mut Admin) {
        let mut now = 20_000;
        for _ in 0..3 {
            if a.chain.head().hash() == b.chain.head().hash() {
                return;
            }
            let (ta, tb) = (a.chain.rosters().to_vec(), b.chain.rosters().to_vec());
            sync(a, &tb, &mut now);
            sync(b, &ta, &mut now);
        }
        assert_eq!(a.chain.head().hash(), b.chain.head().hash());
    }

    #[test]
    fn a_removal_that_loses_the_tie_is_applied_again_on_the_winner() {
        let Setup { mut a, mut b, d, .. } = setup();
        // A (senior) renames while B removes D, both from version 4: A's roster wins, B's removal is lost and must come back.
        let head = a.chain.head().clone();
        a.chain.push(head.next("Renamed", head.epoch, head.members.clone(), &a.key, 9000)).unwrap();
        let rm = apply(b.chain.head(), &[op(&b.key, Op::Remove(d.public()))], &[], &b.key, 9000).unwrap().unwrap();
        assert!(rm.rotate);
        b.chain.push(rm.roster).unwrap();
        settle(&mut a, &mut b);
        for who in [&a, &b] {
            who.chain.verify().unwrap();
            assert!(who.chain.head().member(&d.public()).is_none(), "the removal won");
            assert_eq!(who.chain.head().name, "Renamed");
            assert_eq!(who.chain.head().epoch, 1);
        }
    }

    #[test]
    fn a_removal_that_wins_the_tie_stays_and_an_add_of_that_device_is_dropped() {
        let Setup { mut a, mut b, d, .. } = setup();
        // A removes D; B (junior) adds a new device Y and tries to add D back, both from version 4.
        let rm = apply(a.chain.head(), &[op(&a.key, Op::Remove(d.public()))], &[], &a.key, 9000).unwrap().unwrap();
        a.chain.push(rm.roster).unwrap();
        let y = key();
        let adds = [op(&b.key, Op::Add(member(&y, false, 0))), op(&b.key, Op::Add(member(&d, false, 0)))];
        // D is already in B's roster, so only Y is new; B also re-adds D after seeing it removed, which must not stick.
        let ap = apply(b.chain.head(), &adds[..1], &[], &b.key, 9000).unwrap().unwrap();
        b.chain.push(ap.roster).unwrap();
        settle(&mut a, &mut b);
        for who in [&a, &b] {
            assert!(who.chain.head().member(&d.public()).is_none(), "D stays removed");
            assert!(who.chain.head().member(&y.public()).is_some(), "the add that did not touch D is kept");
        }
        // Applying B's add of D on A's roster is dropped when the winning branch removed D.
        let again = apply(a.chain.head(), &adds[1..], &[d.public()], &a.key, 9100).unwrap();
        assert!(again.is_none());
    }

    #[test]
    fn two_admins_removing_different_devices_at_once_end_on_one_roster() {
        let Setup { mut a, mut b, d, x } = setup();
        let ra = apply(a.chain.head(), &[op(&a.key, Op::Remove(d.public()))], &[], &a.key, 9000).unwrap().unwrap();
        a.chain.push(ra.roster).unwrap();
        let rb = apply(b.chain.head(), &[op(&b.key, Op::Remove(x.public()))], &[], &b.key, 9000).unwrap().unwrap();
        b.chain.push(rb.roster).unwrap();
        settle(&mut a, &mut b);
        for who in [&a, &b] {
            assert!(who.chain.head().member(&d.public()).is_none());
            assert!(who.chain.head().member(&x.public()).is_none());
            assert_eq!(who.chain.head().members.len(), 2);
        }
    }

    #[test]
    fn a_leave_note_removes_the_leaver_and_the_last_admin_cannot_leave() {
        let Setup { a, d, .. } = setup();
        let head = a.chain.head().clone();
        let note = LeaveNote::sign(&d, head.group, head.version, 9000);
        assert!(note.verify());
        let r = apply(&head, &[note.op()], &[], &a.key, 9000).unwrap().unwrap();
        assert!(r.rotate && r.roster.epoch == head.epoch + 1 && r.roster.member(&d.public()).is_none());
        // A note signed by someone else for D is not a leave of D.
        let forged = PendingOp { by: a.key.public(), t: 1, op: Op::Leave(d.public()) };
        assert!(apply(&head, &[forged], &[], &a.key, 9000).unwrap().is_none());
        // With one admin only, that admin's leave changes nothing.
        let solo = Roster::create([5; 16], "Solo", &a.key, rid(), 1);
        let add = apply(&solo, &[op(&a.key, Op::Add(member(&d, false, 0)))], &[], &a.key, 2).unwrap().unwrap().roster;
        let own = LeaveNote::sign(&a.key, add.group, add.version, 3);
        assert!(apply(&add, &[own.op()], &[], &a.key, 4).unwrap().is_none(), "the only admin cannot be left without");
    }

    #[test]
    fn an_admin_leaves_when_another_admin_signs_it_out() {
        let Setup { a, b, .. } = setup();
        let head = a.chain.head().clone();
        let note = LeaveNote::sign(&b.key, head.group, head.version, 9000);
        // B (an admin) leaves: A signs the next roster, since a leaver never makes the key for the group it left.
        let r = apply(&head, &[note.op()], &[], &a.key, 9000).unwrap().unwrap();
        assert!(r.rotate);
        assert!(r.roster.member(&b.key.public()).is_none());
        assert_eq!(r.roster.by, a.key.public());
        r.roster.verify(Some(&head)).unwrap();
    }

    #[test]
    fn the_key_after_a_removal_is_new_and_the_loser_key_is_dropped() {
        let Setup { mut a, mut b, d, .. } = setup();
        let mut ring_a = KeyRing::new(&a.chain.rosters()[0]);
        let ring_d = ring_a.clone();
        let mut ring_b = ring_a.clone();
        // A removes D and makes the epoch-1 key; B, at the same time, removes X and makes its own epoch-1 key.
        let ra = apply(a.chain.head(), &[op(&a.key, Op::Remove(d.public()))], &[], &a.key, 9000).unwrap().unwrap();
        a.chain.push(ra.roster).unwrap();
        let ka1 = ring_a.rotate(a.chain.head()).unwrap().clone();
        let x = a.chain.rosters()[3].members.iter().find(|m| !m.admin && m.dev != d.public()).unwrap().dev;
        let rb = apply(b.chain.head(), &[op(&b.key, Op::Remove(x))], &[], &b.key, 9000).unwrap().unwrap();
        b.chain.push(rb.roster).unwrap();
        let kb1 = ring_b.rotate(b.chain.head()).unwrap().clone();
        assert_ne!(ka1.key, kb1.key);
        // B takes A's chain in (A wins), drops its own epoch-1 key, re-applies its removal and makes a new key at epoch 2.
        let m = b.chain.merge(a.chain.rosters()).unwrap();
        assert!(m.adopted);
        ring_b.drop_unbound(&b.chain);
        assert!(ring_b.get(1).is_none(), "the key of the roster that lost is gone");
        assert_eq!(ring_b.keys().len(), 1);
        ring_b.accept(ka1.clone(), &b.chain).unwrap();
        assert_eq!(ring_b.get(1), Some(&ka1));
        let mine: Vec<PendingOp> = m.lost_ops.into_iter().filter(|o| o.by == b.key.public()).collect();
        let re = apply(b.chain.head(), &mine, &m.removed, &b.key, 9500).unwrap().unwrap();
        assert!(re.rotate && re.roster.epoch == 2);
        b.chain.push(re.roster).unwrap();
        let kb2 = ring_b.rotate(b.chain.head()).unwrap().clone();
        assert_eq!((kb2.epoch, ring_b.keys().len()), (2, 3));
        // D's ring still holds epoch 0 only: the new keys are not derivable from it, and an item key differs per epoch.
        assert_eq!(ring_d.keys().len(), 1);
        assert_ne!(ring_d.current().unwrap().item_key(b"item"), ka1.item_key(b"item"));
        // Keys older than the oldest roster held are never dropped.
        ring_b.drop_unbound(&b.chain);
        assert_eq!(ring_b.keys().len(), 3);
    }
}
