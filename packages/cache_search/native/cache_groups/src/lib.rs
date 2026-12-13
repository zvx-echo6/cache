//! Cache groups: the data model, with no networking, so it can be unit-tested.
//!
//! - [`roster`]: the signed member list ([`Roster`]), its validity rules, the [`Chain`] of rosters and the conflict rules.
//! - [`ops`]: the pending operations an admin re-applies on the winning roster, and the signed leave note.
//! - [`key`]: the group key by epoch ([`KeyRing`]) and the item keys derived from it.
//! - [`position`], [`bundle`], [`beat`]: the live-position record, the bundle with its gossip table, and the beat (timing, targets, send rule).
//! - [`places`]: location events ("arrived in", "landed in", stops) worked out on the traveller's phone, and where they are kept.
//! - [`notices`]: the notices a device still owes other devices (`group-notices.json`), retried with back-off for 7 days.
//! - [`store`]: `groups.json`, written through a temporary file and a rename.

pub mod approval;
pub mod beat;
pub mod bundle;
pub mod key;
pub mod notices;
pub mod ops;
pub mod places;
pub mod position;
pub mod roster;
pub mod store;

#[cfg(test)]
mod converge;

pub use approval::{Approval, ApprovalKind, JoinConsent, Proofs};
pub use key::{GroupKey, KeyError, KeyRing};
pub use ops::{apply, diff, Applied, LeaveNote, Op, PendingOp};
pub use roster::{Chain, GroupId, Hash, Member, Merge, Roster, RosterError, NAME_MAX};
pub use store::{Activity, GroupShare, GroupState, Location, Precision, Saved, ShareState, ACTIVITY_MAX};

/// The first 8 bytes of a group's id, used on the wire.
pub fn tag(id: &GroupId) -> [u8; 8] {
    id[..8].try_into().expect("8 of 16 bytes")
}

/// A fresh random group id (16 bytes, shown as 32 hex characters).
pub fn new_group_id() -> GroupId {
    rand::random()
}

/// Serde for fixed-size byte arrays as lower-case hex text.
pub(crate) mod hexs {
    use serde::{de, Deserialize, Deserializer, Serializer};

    pub fn serialize<S: Serializer, const N: usize>(v: &[u8; N], s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(&data_encoding::HEXLOWER.encode(v))
    }

    pub fn deserialize<'de, D: Deserializer<'de>, const N: usize>(d: D) -> Result<[u8; N], D::Error> {
        let t = String::deserialize(d)?;
        let b = data_encoding::HEXLOWER.decode(t.as_bytes()).map_err(de::Error::custom)?;
        <[u8; N]>::try_from(b.as_slice()).map_err(|_| de::Error::custom("wrong length"))
    }
}

#[cfg(test)]
pub(crate) mod testutil {
    use super::*;
    use cache_store::keys::SecretKey;

    pub fn key() -> SecretKey {
        SecretKey::generate()
    }

    pub fn rid() -> [u8; 64] {
        let mut r = [0u8; 64];
        for b in r.iter_mut() {
            *b = rand::random();
        }
        r
    }

    pub fn member(k: &SecretKey, admin: bool, seniority: u32) -> Member {
        Member::new(k, rid(), admin, 1000 + seniority as u64, seniority)
    }

    /// A group made by `a`, then `b` added as an admin (version 2).
    pub fn two_admins(a: &SecretKey, b: &SecretKey) -> Chain {
        let r1 = Roster::create(new_group_id(), "Trip", a, rid(), 1000);
        let mut chain = Chain::new(r1.clone()).unwrap();
        let op = PendingOp { by: a.public(), t: 1100, op: Op::Add(member(b, true, 0)) };
        let ap = apply(&r1, &[op], &[], a, 1100).unwrap().unwrap();
        chain.push(ap.roster).unwrap();
        chain
    }
}
