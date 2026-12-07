//! Cache patch: a link request can be sent out on an interface chosen by the caller, and what the node has heard of a destination on
//! each interface is kept so the caller can choose.
//!
//! Prns sends a commanded link request out on the interface of the one route it holds for the destination (the newest announce wins
//! that route, whatever interface it came on), and the link stays on that interface for its life. A device that is reachable on a better
//! interface than its route's therefore could not be linked over it. This module adds two process-wide tables, both written and read
//! through plain functions so that no command, settlement or event type of the runtime crates changes:
//!
//! - [`heard_on`]: every verified announce (accepted as the route or not) leaves the interface it arrived on, its hop count and its
//!   next hop.
//! - [`establish_via`]: arms the next `EstablishLink` for a destination to go out on the given interface (one use, 10 s).
//!
//! `EstablishLink { destination }` itself is unchanged, so every existing caller behaves as before.
use std::collections::HashMap;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use crate::interfaces::InterfaceId;
use crate::routing::NextHop;
use crate::wire::DestinationHash;

/// How long an arming stays good: the link request is written within moments of the command.
const VIA_VALID: Duration = Duration::from_secs(10);
/// An observation older than this is dropped, as is the oldest when the table is full.
const HEARD_KEEP: Duration = Duration::from_secs(600);
const HEARD_MAX_DESTINATIONS: usize = 4096;
const HEARD_MAX_PER_DESTINATION: usize = 8;

/// One verified announce for a destination, on one interface.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HeardOn {
    pub interface: InterfaceId,
    /// The hop count the announce arrived with (1: the sender is the next node on this interface).
    pub hops: u8,
    pub next_hop: NextHop,
    pub at: Instant,
    pub path_response: bool,
}

type Key = [u8; 16];

fn key(destination: &DestinationHash) -> Key {
    let mut k = [0u8; 16];
    let b = destination.as_bytes();
    let n = k.len().min(b.len());
    k[..n].copy_from_slice(&b[..n]);
    k
}

fn heard() -> &'static Mutex<HashMap<Key, Vec<HeardOn>>> {
    static HEARD: OnceLock<Mutex<HashMap<Key, Vec<HeardOn>>>> = OnceLock::new();
    HEARD.get_or_init(Default::default)
}

fn armed() -> &'static Mutex<HashMap<Key, (InterfaceId, Instant)>> {
    static ARMED: OnceLock<Mutex<HashMap<Key, (InterfaceId, Instant)>>> = OnceLock::new();
    ARMED.get_or_init(Default::default)
}

/// Called by the engine for every verified announce, before the route table decides whether it becomes the route (public so a test
/// can stand in for the engine).
pub fn record_heard(destination: &DestinationHash, interface: InterfaceId, hops: u8, next_hop: NextHop, path_response: bool) {
    let now = Instant::now();
    let Ok(mut table) = heard().lock() else { return };
    if table.len() >= HEARD_MAX_DESTINATIONS && !table.contains_key(&key(destination)) {
        table.retain(|_, v| v.iter().any(|h| now.duration_since(h.at) < HEARD_KEEP));
        if table.len() >= HEARD_MAX_DESTINATIONS {
            return;
        }
    }
    let list = table.entry(key(destination)).or_default();
    list.retain(|h| h.interface != interface && now.duration_since(h.at) < HEARD_KEEP);
    if list.len() >= HEARD_MAX_PER_DESTINATION {
        if let Some(oldest) = list.iter().enumerate().min_by_key(|(_, h)| h.at).map(|(i, _)| i) {
            list.swap_remove(oldest);
        }
    }
    list.push(HeardOn { interface, hops, next_hop, at: now, path_response });
}

/// What this process has heard of `destination`: the latest verified announce on each interface (newest first).
pub fn heard_on(destination: &DestinationHash) -> Vec<HeardOn> {
    let now = Instant::now();
    let Ok(table) = heard().lock() else { return Vec::new() };
    let mut list: Vec<HeardOn> = table
        .get(&key(destination))
        .map(|v| v.iter().filter(|h| now.duration_since(h.at) < HEARD_KEEP).copied().collect())
        .unwrap_or_default();
    list.sort_by(|a, b| b.at.cmp(&a.at));
    list
}

/// Makes the next `EstablishLink` for `destination` send its link request out on `interface`, with the hop count and next hop of the
/// latest announce heard on it (a device directly on that interface when none is known). There is no effect on a link already made,
/// and none on a destination the node holds no route for (the command is then refused as before). The link request reaching nobody on
/// that interface ends as the establishment timeout of the command, as for any link request.
pub fn establish_via(destination: &DestinationHash, interface: InterfaceId) {
    if let Ok(mut table) = armed().lock() {
        table.insert(key(destination), (interface, Instant::now()));
    }
}

/// Disarms [`establish_via`] (a command that was never sent).
pub fn cancel_via(destination: &DestinationHash) {
    if let Ok(mut table) = armed().lock() {
        table.remove(&key(destination));
    }
}

/// The interface the next link request for `destination` is armed for, once.
pub(crate) fn take_via(destination: &DestinationHash) -> Option<InterfaceId> {
    let mut table = armed().lock().ok()?;
    let (interface, at) = table.remove(&key(destination))?;
    (at.elapsed() < VIA_VALID).then_some(interface)
}

/// The hop count and next hop to use on `interface`: what was heard there, or a device directly on it.
pub(crate) fn path_on(destination: &DestinationHash, interface: InterfaceId) -> (u8, NextHop) {
    heard_on(destination).into_iter().find(|h| h.interface == interface).map_or((1, NextHop::Direct), |h| (h.hops, h.next_hop))
}
