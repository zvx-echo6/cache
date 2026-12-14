//! The group key: one 32-byte key per epoch, bound to the roster it was made with, and the item keys derived from it.

use crate::hexs;
use crate::roster::{Chain, GroupId, Hash, Roster};
use hkdf::Hkdf;
use serde::{Deserialize, Serialize};
use sha2::Sha256;

/// The start of what an item key is derived with.
const ITEM_INFO: &[u8] = b"cache group item v1";

/// Why a key was refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyError {
    /// The roster is not the next epoch (or not newer than the key held).
    NotNewer,
    /// The key is not bound to a roster of its epoch in the chain.
    NotBound,
}

impl std::fmt::Display for KeyError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{self:?}")
    }
}
impl std::error::Error for KeyError {}

/// The key of one epoch.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupKey {
    pub epoch: u32,
    /// The hash of the roster the key was made with.
    #[serde(with = "hexs")]
    pub roster_hash: Hash,
    #[serde(with = "hexs")]
    pub key: [u8; 32],
}

impl GroupKey {
    /// A new random key for the epoch of `roster`, bound to it.
    pub fn make(roster: &Roster) -> Self {
        Self { epoch: roster.epoch, roster_hash: roster.hash(), key: rand::random() }
    }

    /// The key for one item: HKDF-SHA256 over the key, with `"cache group item v1" ‖ item_id` as info.
    pub fn item_key(&self, item_id: &[u8]) -> [u8; 32] {
        let mut info = ITEM_INFO.to_vec();
        info.extend_from_slice(item_id);
        let mut out = [0u8; 32];
        Hkdf::<Sha256>::new(None, &self.key).expand(&info, &mut out).expect("32 bytes is a valid length");
        out
    }

    /// Whether the key is bound to a roster of its epoch that `chain` holds.
    pub fn bound_in(&self, chain: &Chain) -> bool {
        chain.by_hash(&self.roster_hash).is_some_and(|r| r.epoch == self.epoch)
    }
}

/// The keys of a group, oldest first. Old epochs stay so older sealed items can still be read.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct KeyRing {
    #[serde(with = "hexs")]
    pub group: GroupId,
    keys: Vec<GroupKey>,
}

impl KeyRing {
    /// The first key of a group, for its first roster.
    pub fn new(first: &Roster) -> Self {
        Self { group: first.group, keys: vec![GroupKey::make(first)] }
    }

    /// A ring from stored keys.
    pub fn from_keys(group: GroupId, mut keys: Vec<GroupKey>) -> Self {
        keys.sort_by_key(|k| k.epoch);
        Self { group, keys }
    }

    pub fn keys(&self) -> &[GroupKey] {
        &self.keys
    }

    /// A key to send with this history. Keep an existing binding; a legacy prefix may have
    /// lost the issuing roster of its first epoch. That key survives conflict cleanup (see
    /// `drop_unbound`), so bind its outgoing copy to the first held roster of that epoch.
    pub fn for_chain(&self, epoch: u32, chain: &Chain) -> Option<GroupKey> {
        let mut key = self.get(epoch)?.clone();
        if !key.bound_in(chain) {
            let first = &chain.rosters()[0];
            if first.epoch != epoch {
                return None;
            }
            key.roster_hash = first.hash();
        }
        Some(key)
    }

    /// The newest key.
    pub fn current(&self) -> Option<&GroupKey> {
        self.keys.last()
    }

    pub fn get(&self, epoch: u32) -> Option<&GroupKey> {
        self.keys.iter().find(|k| k.epoch == epoch)
    }

    /// A new key after a removal or leave: `roster` must be a newer epoch than the key held. An add makes no new key, so there is
    /// nothing to call; the current key is handed out as it is.
    pub fn rotate(&mut self, roster: &Roster) -> Result<&GroupKey, KeyError> {
        if self.current().is_some_and(|k| roster.epoch <= k.epoch) {
            return Err(KeyError::NotNewer);
        }
        self.keys.push(GroupKey::make(roster));
        Ok(self.keys.last().expect("just pushed"))
    }

    /// Drops keys made for a roster that lost a conflict: a key whose epoch is after the oldest roster `chain` holds, and that is not
    /// bound to a roster in it. (The epoch's first roster is always in the chain then, unless it was dropped by a merge.) The admin that
    /// lost rotates again on the winning roster, so the epoch is free for the new key.
    pub fn drop_unbound(&mut self, chain: &Chain) {
        let first = chain.rosters().first().map_or(0, |r| r.epoch);
        self.keys.retain(|k| k.epoch <= first || k.bound_in(chain));
    }

    /// Takes in a key handed over by another member, if it is bound to a roster of its epoch in `chain`. A key for an epoch already
    /// held is kept as it was.
    pub fn accept(&mut self, k: GroupKey, chain: &Chain) -> Result<(), KeyError> {
        if !k.bound_in(chain) {
            return Err(KeyError::NotBound);
        }
        if self.get(k.epoch).is_none() {
            self.keys.push(k);
            self.keys.sort_by_key(|k| k.epoch);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ops::{apply, Op, PendingOp};
    use crate::testutil::*;

    #[test]
    fn epochs_and_roster_binding() {
        let (a, b, x) = (key(), key(), key());
        let mut chain = two_admins(&a, &b);
        let mut ring = KeyRing::new(&chain.rosters()[0]);
        let k0 = ring.current().unwrap().clone();
        assert_eq!(k0.epoch, 0);
        assert!(k0.bound_in(&chain));

        // An add: the epoch and the key stay, and the key still fits the chain.
        let add = PendingOp { by: a.public(), t: 3, op: Op::Add(member(&x, false, 0)) };
        let r = apply(chain.head(), &[add], &[], &a, 3000).unwrap().unwrap();
        assert!(!r.rotate);
        chain.push(r.roster).unwrap();
        assert_eq!(ring.current(), Some(&k0));
        assert!(ring.current().unwrap().bound_in(&chain));
        assert_eq!(ring.rotate(chain.head()), Err(KeyError::NotNewer));

        // A removal: a new epoch and a new key bound to the new roster; the old key is kept.
        let rm = PendingOp { by: a.public(), t: 4, op: Op::Remove(x.public()) };
        let r = apply(chain.head(), &[rm], &[], &a, 4000).unwrap().unwrap();
        assert!(r.rotate);
        chain.push(r.roster).unwrap();
        let k1 = ring.rotate(chain.head()).unwrap().clone();
        assert_eq!(k1.epoch, 1);
        assert_eq!(k1.roster_hash, chain.head().hash());
        assert_ne!(k1.key, k0.key);
        assert_eq!(ring.keys().len(), 2);
        assert_eq!(ring.get(0), Some(&k0));
        assert!(k1.bound_in(&chain));

        // Another member takes the grant in; a key for the wrong epoch or roster is refused.
        let mut other = KeyRing::new(&chain.rosters()[0]);
        other.keys[0] = k0.clone();
        other.accept(k1.clone(), &chain).unwrap();
        assert_eq!(other.current(), Some(&k1));
        let wrong_epoch = GroupKey { epoch: 5, ..k1.clone() };
        assert_eq!(other.accept(wrong_epoch, &chain), Err(KeyError::NotBound));
        let wrong_roster = GroupKey { roster_hash: [1; 32], ..k1.clone() };
        assert_eq!(other.accept(wrong_roster, &chain), Err(KeyError::NotBound));
        // A later epoch-1 key from someone else does not replace the first one.
        let again = GroupKey { key: [9; 32], ..k1.clone() };
        other.accept(again, &chain).unwrap();
        assert_eq!(other.get(1), Some(&k1));
        assert_eq!(other.keys().len(), 2);
    }

    #[test]
    fn item_keys() {
        let a = key();
        let r = Roster::create([1; 16], "G", &a, rid(), 1);
        let k = GroupKey::make(&r);
        let one = k.item_key(b"item one");
        assert_eq!(one, k.item_key(b"item one"));
        assert_ne!(one, k.item_key(b"item two"));
        assert_ne!(one, GroupKey::make(&r).item_key(b"item one"));
        assert_ne!(one, k.key);
        // The same derivation, written out: HKDF-SHA256, no salt, info = prefix and item id.
        let mut want = [0u8; 32];
        let mut info = b"cache group item v1".to_vec();
        info.extend_from_slice(b"item one");
        Hkdf::<Sha256>::new(None, &k.key).expand(&info, &mut want).unwrap();
        assert_eq!(one, want);
    }
}
