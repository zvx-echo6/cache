//! Cache patch: a link request can be sent out on an interface chosen by the caller, and what the node has heard of its linked
//! devices on each interface is kept so the caller can choose.
//!
//! Prns sends a commanded link request out on the interface of the one route it holds for the destination (the newest announce wins
//! that route, whatever interface it came on), and the link stays on that interface for its life. A device that is reachable on a better
//! interface than its route's therefore could not be linked over it. This module adds process-wide tables, both written and read
//! through plain functions so that no command, settlement or event type of the runtime crates changes:
//!
//! - [`heard_on`]: every verified announce (accepted as the route or not) for a destination the caller registered ([`register`])
//!   leaves the interface it arrived on, its hop count and its next hop. Only registered destinations are kept, so a busy network
//!   cannot fill the table.
//! - [`establish_via`]: arms the next `EstablishLink` for a destination to go out on the given interface (one use, 10 s); it
//!   returns a token, and only that token disarms it ([`cancel_via`]).
//!
//! Everything is keyed by a node scope plus the destination, so two nodes in one process (a restart, the tests) never see each
//! other's entries. The node's engine thread names its scope once ([`enter_node`]); the engine's own calls read it from there.
//! A scope is cleared when its node stops ([`clear_node`]).
//!
//! `EstablishLink { destination }` itself is unchanged, so every existing caller behaves as before.
use std::cell::Cell;
use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use crate::interfaces::{InterfaceId, InterfaceKind};
use crate::routing::NextHop;
use crate::wire::DestinationHash;

/// How long an arming stays good: the link request is written within moments of the command.
const VIA_VALID: Duration = Duration::from_secs(10);
/// An observation older than this is dropped.
const HEARD_KEEP: Duration = Duration::from_secs(600);
/// Registered destinations are the node's linked devices: a few, but the bound keeps a misuse from growing without end.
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

type Key = (u64, [u8; 16]);

fn key(scope: u64, destination: &DestinationHash) -> Key {
    let mut k = [0u8; 16];
    let b = destination.as_bytes();
    let n = k.len().min(b.len());
    k[..n].copy_from_slice(&b[..n]);
    (scope, k)
}

#[derive(Default)]
struct Tables {
    registered: HashSet<Key>,
    heard: HashMap<Key, Vec<HeardOn>>,
    armed: HashMap<Key, (InterfaceId, Instant, u64)>,
}

fn tables() -> &'static Mutex<Tables> {
    static TABLES: OnceLock<Mutex<Tables>> = OnceLock::new();
    TABLES.get_or_init(Default::default)
}

static NEXT_TOKEN: AtomicU64 = AtomicU64::new(1);

thread_local! {
    /// The node scope of the engine running on this thread (0: none named).
    static SCOPE: Cell<u64> = const { Cell::new(0) };
}

/// Names the node the engine running on this thread belongs to. Called once on the node's thread; the engine's recording and arming
/// reads then use this scope.
pub fn enter_node(scope: u64) {
    SCOPE.with(|s| s.set(scope));
}

fn current_scope() -> u64 {
    SCOPE.with(|s| s.get())
}

/// `destination` is one the node cares about: announces for it are recorded. (Registering again is harmless.)
pub fn register(scope: u64, destination: &DestinationHash) {
    if let Ok(mut t) = tables().lock() {
        if t.registered.len() < HEARD_MAX_DESTINATIONS || t.registered.contains(&key(scope, destination)) {
            t.registered.insert(key(scope, destination));
        }
    }
}

/// `destination` is no longer cared about: what was heard of it and any arming for it are dropped.
pub fn unregister(scope: u64, destination: &DestinationHash) {
    if let Ok(mut t) = tables().lock() {
        let k = key(scope, destination);
        t.registered.remove(&k);
        t.heard.remove(&k);
        t.armed.remove(&k);
    }
}

// cache: group-only-links (members across a hub). The destinations of this node's own sync devices and current group members, per
// node scope. A packet for one of them that arrives on a TCP hub (an interface with no transport) may be relayed onto a member link,
// and a member's packet or announce may be relayed out to the hub; anything else on a hub is never relayed.
fn member_destinations() -> &'static Mutex<HashMap<u64, HashSet<[u8; 16]>>> {
    static MEMBERS: OnceLock<Mutex<HashMap<u64, HashSet<[u8; 16]>>>> = OnceLock::new();
    MEMBERS.get_or_init(Default::default)
}

/// cache: group-only-links. Replaces the destinations the node `scope` may relay for across a hub (empty clears them).
pub fn set_member_destinations(scope: u64, destinations: &[DestinationHash]) {
    if let Ok(mut m) = member_destinations().lock() {
        if destinations.is_empty() {
            m.remove(&scope);
        } else {
            m.insert(scope, destinations.iter().map(|d| key(scope, d).1).collect());
        }
    }
}

/// cache: group-only-links. Whether `destination` is one of the node's own devices or group members (the node this thread runs).
pub(crate) fn is_member_destination(destination: &DestinationHash) -> bool {
    let scope = current_scope();
    member_destinations()
        .lock()
        .is_ok_and(|m| m.get(&scope).is_some_and(|set| set.contains(&key(scope, destination).1)))
}

/// Everything of the node `scope` is dropped (its node stopped or started again).
pub fn clear_node(scope: u64) {
    set_member_destinations(scope, &[]); // cache: group-only-links
    if let Ok(mut t) = tables().lock() {
        t.registered.retain(|k| k.0 != scope);
        t.heard.retain(|k, _| k.0 != scope);
        t.armed.retain(|k, _| k.0 != scope);
    }
}

/// What was heard on `interface` is dropped (the interface was forgotten or lost).
pub fn forget_interface(scope: u64, interface: InterfaceId) {
    if let Ok(mut t) = tables().lock() {
        t.heard.retain(|k, list| {
            if k.0 != scope {
                return true;
            }
            list.retain(|h| h.interface != interface);
            !list.is_empty()
        });
        t.armed.retain(|k, (i, _, _)| !(k.0 == scope && *i == interface));
    }
}

/// How many destinations of `scope` have something heard (tests).
pub fn heard_destinations(scope: u64) -> usize {
    tables().lock().map_or(0, |t| t.heard.keys().filter(|k| k.0 == scope).count())
}

/// Called by the engine for every verified announce, before the route table decides whether it becomes the route. Only a destination
/// registered by the node ([`register`]) is kept.
pub fn record_heard(destination: &DestinationHash, interface: InterfaceId, hops: u8, next_hop: NextHop, path_response: bool) {
    record_heard_in(current_scope(), destination, interface, hops, next_hop, path_response);
}

/// [`record_heard`] for a named node scope (a test standing in for the engine).
pub fn record_heard_in(scope: u64, destination: &DestinationHash, interface: InterfaceId, hops: u8, next_hop: NextHop, path_response: bool) {
    let now = Instant::now();
    let k = key(scope, destination);
    let Ok(mut t) = tables().lock() else { return };
    if !t.registered.contains(&k) {
        return;
    }
    let list = t.heard.entry(k).or_default();
    list.retain(|h| h.interface != interface && now.duration_since(h.at) < HEARD_KEEP);
    if list.len() >= HEARD_MAX_PER_DESTINATION {
        if let Some(oldest) = list.iter().enumerate().min_by_key(|(_, h)| h.at).map(|(i, _)| i) {
            list.swap_remove(oldest);
        }
    }
    list.push(HeardOn { interface, hops, next_hop, at: now, path_response });
}

/// What `scope` has heard of `destination`: the latest verified announce on each interface (newest first).
pub fn heard_on(scope: u64, destination: &DestinationHash) -> Vec<HeardOn> {
    let now = Instant::now();
    let Ok(t) = tables().lock() else { return Vec::new() };
    let mut list: Vec<HeardOn> = t
        .heard
        .get(&key(scope, destination))
        .map(|v| v.iter().filter(|h| now.duration_since(h.at) < HEARD_KEEP).copied().collect())
        .unwrap_or_default();
    list.sort_by(|a, b| b.at.cmp(&a.at));
    list
}

/// Makes the next `EstablishLink` for `destination` send its link request out on `interface`, with the hop count and next hop of the
/// latest announce heard on it (a device directly on that interface when it is a direct peer interface; on any other kind, with no
/// announce heard there, no override is made). There is no effect on a link already made, and none on a destination the node holds no
/// route for (the command is then refused as before). The link request reaching nobody on that interface ends as the establishment
/// timeout of the command, as for any link request. Returns the token that [`cancel_via`] needs.
pub fn establish_via(scope: u64, destination: &DestinationHash, interface: InterfaceId) -> u64 {
    let token = NEXT_TOKEN.fetch_add(1, Ordering::Relaxed);
    if let Ok(mut t) = tables().lock() {
        t.armed.insert(key(scope, destination), (interface, Instant::now(), token));
    }
    token
}

/// Disarms the arming `token` made, if it is still there (a command that was never sent). An arming made since by another attempt is
/// left. Returns whether the arming was still there (not used by a link request).
pub fn cancel_via(scope: u64, destination: &DestinationHash, token: u64) -> bool {
    let Ok(mut t) = tables().lock() else { return false };
    let k = key(scope, destination);
    if t.armed.get(&k).is_some_and(|(_, _, tk)| *tk == token) {
        t.armed.remove(&k);
        return true;
    }
    false
}

/// Disarms whatever is armed for `destination`: an ordinary link attempt must never use an arming made for a move.
pub fn cancel_all_via(scope: u64, destination: &DestinationHash) {
    if let Ok(mut t) = tables().lock() {
        t.armed.remove(&key(scope, destination));
    }
}

/// The interface the next link request for `destination` is armed for, once (the engine's own scope).
pub(crate) fn take_via(destination: &DestinationHash) -> Option<InterfaceId> {
    let mut t = tables().lock().ok()?;
    let (interface, at, _) = t.armed.remove(&key(current_scope(), destination))?;
    (at.elapsed() < VIA_VALID).then_some(interface)
}

/// Whether `interface` is one whose far end is the one device it was made for (a Wi-Fi or Bluetooth peer).
fn is_direct_peer(interface: InterfaceId) -> bool {
    matches!(interface.kind(), Some(InterfaceKind::WifiPeer | InterfaceKind::BluetoothPeer))
}

/// The hop count and next hop to use on `interface`: what was heard there, or a device directly on it when it is a direct peer
/// interface. On any other interface with nothing heard there (TCP, backbone), nothing: no override.
pub(crate) fn path_on(destination: &DestinationHash, interface: InterfaceId) -> Option<(u8, NextHop)> {
    heard_on(current_scope(), destination)
        .into_iter()
        .find(|h| h.interface == interface)
        .map(|h| (h.hops, h.next_hop))
        .or_else(|| is_direct_peer(interface).then_some((1, NextHop::Direct)))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn d(n: u8) -> DestinationHash {
        DestinationHash::new([n; 16])
    }
    fn iface(kind: InterfaceKind, tag: &str) -> InterfaceId {
        InterfaceId::from_channel_tag(kind, tag.as_bytes())
    }

    #[test]
    fn only_registered_destinations_are_recorded_and_a_flood_cannot_crowd_them_out() {
        let scope = 9001;
        let wifi = iface(InterfaceKind::WifiPeer, "a");
        // A busy rnsd: thousands of announces nobody asked about.
        for i in 0..6000u32 {
            let mut b = [0u8; 16];
            b[..4].copy_from_slice(&i.to_le_bytes());
            record_heard_in(scope, &DestinationHash::new(b), wifi, 1, NextHop::Direct, false);
        }
        assert_eq!(heard_destinations(scope), 0, "nothing registered, nothing kept");
        register(scope, &d(1));
        record_heard_in(scope, &d(1), wifi, 1, NextHop::Direct, false);
        assert_eq!(heard_on(scope, &d(1)).len(), 1);
        unregister(scope, &d(1));
        assert!(heard_on(scope, &d(1)).is_empty(), "unregistering drops what was heard");
        record_heard_in(scope, &d(1), wifi, 1, NextHop::Direct, false);
        assert!(heard_on(scope, &d(1)).is_empty(), "and nothing more is kept");
        clear_node(scope);
    }

    #[test]
    fn forgetting_an_interface_drops_what_was_heard_on_it() {
        let scope = 9002;
        let (a, b) = (iface(InterfaceKind::WifiPeer, "fa"), iface(InterfaceKind::TcpClient, "fb"));
        register(scope, &d(2));
        record_heard_in(scope, &d(2), a, 1, NextHop::Direct, false);
        record_heard_in(scope, &d(2), b, 2, NextHop::Direct, false);
        forget_interface(scope, a);
        let left = heard_on(scope, &d(2));
        assert_eq!(left.len(), 1);
        assert_eq!(left[0].interface, b);
        clear_node(scope);
    }

    #[test]
    fn nodes_do_not_see_each_others_entries_and_a_stopped_node_is_cleared() {
        let (one, two) = (9003, 9004);
        let wifi = iface(InterfaceKind::WifiPeer, "n");
        register(one, &d(3));
        record_heard_in(one, &d(3), wifi, 1, NextHop::Direct, false);
        assert!(heard_on(two, &d(3)).is_empty(), "another node's table is separate");
        record_heard_in(two, &d(3), wifi, 1, NextHop::Direct, false);
        assert!(heard_on(two, &d(3)).is_empty(), "not registered by that node");
        clear_node(one);
        assert!(heard_on(one, &d(3)).is_empty(), "stopping a node clears its entries");
    }

    #[test]
    fn a_stale_cancel_does_not_disarm_a_later_arming() {
        let scope = 9005;
        let wifi = iface(InterfaceKind::WifiPeer, "t");
        let first = establish_via(scope, &d(4), wifi);
        let second = establish_via(scope, &d(4), wifi);
        assert!(!cancel_via(scope, &d(4), first), "the earlier attempt's token no longer matches");
        enter_node(scope);
        assert_eq!(take_via(&d(4)), Some(wifi), "the later arming is still there, and is used once");
        assert_eq!(take_via(&d(4)), None);
        assert!(!cancel_via(scope, &d(4), second));
        // A node's arming is not taken by another node's engine.
        establish_via(scope, &d(5), wifi);
        enter_node(scope + 1);
        assert_eq!(take_via(&d(5)), None);
        clear_node(scope);
    }

    #[test]
    fn a_non_peer_interface_with_nothing_heard_has_no_path() {
        let scope = 9006;
        enter_node(scope);
        let tcp = iface(InterfaceKind::TcpClient, "p1");
        let backbone = iface(InterfaceKind::BackboneClient, "p2");
        let wifi = iface(InterfaceKind::WifiPeer, "p3");
        let ble = iface(InterfaceKind::BluetoothPeer, "p4");
        assert_eq!(path_on(&d(6), tcp), None);
        assert_eq!(path_on(&d(6), backbone), None);
        assert_eq!(path_on(&d(6), wifi), Some((1, NextHop::Direct)));
        assert_eq!(path_on(&d(6), ble), Some((1, NextHop::Direct)));
        register(scope, &d(6));
        record_heard_in(scope, &d(6), tcp, 3, NextHop::Direct, false);
        assert_eq!(path_on(&d(6), tcp), Some((3, NextHop::Direct)), "what was heard there is used");
        clear_node(scope);
    }
}
