//! What a device does about a file another device said it cannot supply.
//!
//! The other device answers "not found" when its store cannot give the file: its list still names it, but the file a reference
//! points at moved, changed or is out of reach. Asking again changes nothing, so the answer is remembered (in memory only) per
//! (device, file). That device is not asked for that file again until its list of files changes (`sig`, see
//! [`crate::SyncEngine`]), and then not before a wait that starts at one minute and doubles with every further "not found" up to an
//! hour, so a list that keeps changing for other reasons cannot bring the ask back every round. Other devices that list the file
//! are asked as usual.

use std::collections::HashMap;
use std::time::{Duration, Instant};

pub const BACKOFF_MIN: Duration = Duration::from_secs(60);
pub const BACKOFF_MAX: Duration = Duration::from_secs(3600);
/// A remembered answer is forgotten after this long: the device is asked again (and it is logged again if still not found).
pub const FORGET_AFTER: Duration = Duration::from_secs(6 * 3600);

/// The wait after the `fails`th "not found" in a row (1 for the first): a minute, doubling, at most an hour.
pub fn wait(fails: u32) -> Duration {
    BACKOFF_MIN.saturating_mul(1u32 << fails.saturating_sub(1).min(16)).min(BACKOFF_MAX)
}

#[derive(Debug, Clone)]
struct Entry {
    sig: String,
    fails: u32,
    until: Instant,
    at: Instant,
}

/// The remembered answers.
#[derive(Debug, Default)]
pub struct Memo {
    map: HashMap<(String, String), Entry>,
}

impl Memo {
    /// Whether `peer` may be asked for `hash`, given the signature `sig` of its list of files now.
    pub fn may_ask(&self, peer: &str, hash: &str, sig: &str, now: Instant) -> bool {
        match self.map.get(&(peer.to_string(), hash.to_string())) {
            None => true,
            Some(e) => e.sig != sig && now >= e.until,
        }
    }

    /// `peer` said "not found" for `hash` while its list had signature `sig`. True the first time (that is when it is logged).
    pub fn note(&mut self, peer: &str, hash: &str, sig: String, now: Instant) -> bool {
        self.map.retain(|_, e| now.duration_since(e.at) < FORGET_AFTER);
        let e = self.map.entry((peer.to_string(), hash.to_string()));
        let first = matches!(e, std::collections::hash_map::Entry::Vacant(_));
        let e = e.or_insert(Entry { sig: String::new(), fails: 0, until: now, at: now });
        e.fails = e.fails.saturating_add(1);
        e.sig = sig;
        e.at = now;
        e.until = now + wait(e.fails);
        first
    }

    /// The file arrived (from anywhere): nothing is held against any device for it.
    pub fn forget_hash(&mut self, hash: &str) {
        self.map.retain(|(_, h), _| h != hash);
    }

    pub fn len(&self) -> usize {
        self.map.len()
    }

    pub fn is_empty(&self) -> bool {
        self.map.is_empty()
    }
}
