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
