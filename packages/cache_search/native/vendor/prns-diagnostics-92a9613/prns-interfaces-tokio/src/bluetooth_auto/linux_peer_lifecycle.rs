//! Which physical Bluetooth connections this service may recover. Adapter events
//! describe every nearby device, including keyboards and audio devices; they do
//! not, by themselves, grant this service ownership of a connection.

use std::collections::{hash_map::Entry, HashMap, HashSet};
use std::hash::Hash;
use std::time::{Duration, Instant};

pub const INBOUND_GATT_SETUP_TIMEOUT: Duration = Duration::from_secs(4);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ServiceEvidence {
    None,
    Advertisement,
    LocalDial,
    OwnGatt,
}

/// Bounded state for our connections only. Unknown adapter connections consume
/// no slot and never acquire an inbound setup deadline.
#[derive(Default)]
pub struct PeerConnections<const MAX_PEERS: usize> {
    connected: HashSet<[u8; 6]>,
    pending: HashMap<[u8; 6], Instant>,
}

impl<const MAX_PEERS: usize> PeerConnections<MAX_PEERS> {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn contains(&self, address: [u8; 6]) -> bool {
        self.connected.contains(&address)
    }

    pub fn is_full(&self) -> bool {
        self.connected.len() >= MAX_PEERS
    }

    /// Returns whether this is an owned connection. A duplicate event must not
    /// restart an existing deadline or re-arm a completed handshake.
    pub fn observe(&mut self, address: [u8; 6], evidence: ServiceEvidence, now: Instant) -> bool {
        if self.contains(address) {
            return true;
        }
        if evidence == ServiceEvidence::None || self.is_full() {
            return false;
        }
        self.connected.insert(address);
        if evidence != ServiceEvidence::LocalDial {
            self.pending.insert(address, now + INBOUND_GATT_SETUP_TIMEOUT);
        }
        true
    }

    pub fn pending(&self, address: [u8; 6]) -> bool {
        self.pending.contains_key(&address)
    }

    pub fn next_deadline(&self) -> Option<([u8; 6], Instant)> {
        self.pending.iter().min_by_key(|(_, deadline)| *deadline)
            .map(|(address, deadline)| (*address, *deadline))
    }

    pub fn complete(&mut self, address: [u8; 6]) {
        self.pending.remove(&address);
    }

    /// Release local ownership before attempting platform cleanup. A failed or
    /// timed-out D-Bus operation must not consume a peer slot indefinitely.
    pub fn retire(&mut self, address: [u8; 6]) {
        self.connected.remove(&address);
        self.complete(address);
    }

    pub fn clear_pending(&mut self) {
        self.pending.clear();
    }

    pub fn clear(&mut self) {
        self.connected.clear();
        self.pending.clear();
    }
}

pub struct ActiveLinkGenerations<A> {
    counts: HashMap<A, usize>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LinkClosure {
    LastActiveGeneration,
    SupersededGeneration,
    Untracked,
}

impl<A> Default for ActiveLinkGenerations<A> {
    fn default() -> Self {
        Self { counts: HashMap::new() }
    }
}

impl<A: Copy + Eq + Hash> ActiveLinkGenerations<A> {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn contains(&self, address: A) -> bool {
        self.counts.contains_key(&address)
    }

    pub fn activate(&mut self, address: A) {
        *self.counts.entry(address).or_insert(0) += 1;
    }

    pub fn close(&mut self, address: A) -> LinkClosure {
        match self.counts.entry(address) {
            Entry::Occupied(mut entry) if *entry.get() > 1 => {
                *entry.get_mut() -= 1;
                LinkClosure::SupersededGeneration
            }
            Entry::Occupied(entry) => {
                entry.remove();
                LinkClosure::LastActiveGeneration
            }
            Entry::Vacant(_) => LinkClosure::Untracked,
        }
    }

    pub fn may_clean_up_failed_dial(&self, address: A) -> bool {
        !self.contains(address)
    }

    pub fn clear(&mut self) {
        self.counts.clear();
    }
}

/// BlueZ RemoveDevice also deletes bonding/trust metadata. Only a positively
/// unpaired and untrusted service peer is eligible for its cache refresh. An
/// error reading either property is unknown, never permission to remove it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DeviceRetention {
    pub paired: Option<bool>,
    pub trusted: Option<bool>,
}

impl DeviceRetention {
    pub fn may_remove(self) -> bool {
        self.paired == Some(false) && self.trusted == Some(false)
    }
}

pub fn may_remove_device(before: DeviceRetention, current: DeviceRetention) -> bool {
    before.may_remove() && current.may_remove()
}

/// Who else still uses a physical connection when one Reticulum link on it closes.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct DeviceUsers {
    /// Another Reticulum link generation on the same address is still active.
    pub active_link: bool,
    /// A GATT session (half-open setup, data plane or L2CAP upgrade) is in progress.
    pub gatt_session: bool,
}

impl DeviceUsers {
    pub fn any(self) -> bool {
        self.active_link || self.gatt_session
    }
}

/// Disconnecting or removing the BlueZ device drops the shared physical
/// connection, so it is allowed only for the last user of that device.
pub fn may_release_device(closure: LinkClosure, others: DeviceUsers) -> bool {
    closure != LinkClosure::SupersededGeneration && !others.any()
}

/// Waits between dials to the same peer after consecutive failures.
pub const DIAL_BACKOFF_STEPS: [Duration; 4] = [
    Duration::from_secs(5),
    Duration::from_secs(15),
    Duration::from_secs(60),
    Duration::from_secs(300),
];
const DIAL_BACKOFF_TRACKED: usize = 64;

/// Escalating per-peer backoff for failed outbound dials; reset by a link.
pub struct DialBackoff<A> {
    entries: HashMap<A, (u32, Instant)>,
}

impl<A> Default for DialBackoff<A> {
    fn default() -> Self {
        Self { entries: HashMap::new() }
    }
}

impl<A: Copy + Eq + Hash> DialBackoff<A> {
    pub fn new() -> Self {
        Self::default()
    }

    /// Records a failed dial and returns how long this peer must now wait.
    pub fn failed(&mut self, address: A, now: Instant) -> Duration {
        if !self.entries.contains_key(&address) && self.entries.len() >= DIAL_BACKOFF_TRACKED {
            let longest = DIAL_BACKOFF_STEPS[DIAL_BACKOFF_STEPS.len() - 1];
            self.entries.retain(|_, (_, until)| *until + longest > now);
            if self.entries.len() >= DIAL_BACKOFF_TRACKED {
                return DIAL_BACKOFF_STEPS[0];
            }
        }
        let entry = self.entries.entry(address).or_insert((0, now));
        entry.0 = entry.0.saturating_add(1);
        let step = (entry.0 as usize - 1).min(DIAL_BACKOFF_STEPS.len() - 1);
        let wait = DIAL_BACKOFF_STEPS[step];
        entry.1 = now + wait;
        wait
    }

    /// Whether a new dial to this peer may start.
    pub fn ready(&self, address: A, now: Instant) -> bool {
        self.entries.get(&address).is_none_or(|(_, until)| now >= *until)
    }

    #[cfg(test)]
    pub fn failures(&self, address: A) -> u32 {
        self.entries.get(&address).map_or(0, |(count, _)| *count)
    }

    /// A link to this peer came up: forget its failures.
    pub fn succeeded(&mut self, address: A) {
        self.entries.remove(&address);
    }

    pub fn clear(&mut self) {
        self.entries.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const PEER: [u8; 6] = [1; 6];

    #[test]
    fn closing_a_duplicate_link_keeps_the_device_until_the_last_user_is_gone() {
        let mut links = ActiveLinkGenerations::new();
        links.activate(PEER);
        links.activate(PEER);
        let closure = links.close(PEER);
        assert_eq!(closure, LinkClosure::SupersededGeneration);
        assert!(!may_release_device(closure, DeviceUsers::default()));
        // The genuine last-link case keeps the existing behaviour.
        let closure = links.close(PEER);
        assert_eq!(closure, LinkClosure::LastActiveGeneration);
        assert!(may_release_device(closure, DeviceUsers::default()));
    }

    #[test]
    fn an_active_gatt_session_or_link_keeps_the_device_even_for_the_last_close() {
        let last = LinkClosure::LastActiveGeneration;
        assert!(!may_release_device(last, DeviceUsers { active_link: false, gatt_session: true }));
        assert!(!may_release_device(last, DeviceUsers { active_link: true, gatt_session: false }));
        assert!(may_release_device(last, DeviceUsers { active_link: false, gatt_session: false }));
    }

    #[test]
    fn dial_backoff_escalates_five_fifteen_sixty_then_caps_at_five_minutes() {
        let mut backoff = DialBackoff::<[u8; 6]>::new();
        let now = Instant::now();
        let waits: Vec<u64> = (0..7).map(|_| backoff.failed(PEER, now).as_secs()).collect();
        assert_eq!(waits, [5, 15, 60, 300, 300, 300, 300]);
        assert_eq!(backoff.failures(PEER), 7);
    }

    #[test]
    fn dial_backoff_blocks_until_the_wait_has_passed_and_is_per_peer() {
        let mut backoff = DialBackoff::<[u8; 6]>::new();
        let now = Instant::now();
        assert!(backoff.ready(PEER, now));
        backoff.failed(PEER, now);
        assert!(!backoff.ready(PEER, now + Duration::from_secs(4)));
        assert!(backoff.ready(PEER, now + Duration::from_secs(5)));
        assert!(backoff.ready([2; 6], now));
        // Waiting out the delay does not forget the failure count.
        let later = now + Duration::from_secs(6);
        assert_eq!(backoff.failed(PEER, later), Duration::from_secs(15));
    }

    #[test]
    fn dial_backoff_resets_after_a_successful_link() {
        let mut backoff = DialBackoff::<[u8; 6]>::new();
        let now = Instant::now();
        backoff.failed(PEER, now);
        backoff.failed(PEER, now);
        backoff.succeeded(PEER);
        assert!(backoff.ready(PEER, now));
        assert_eq!(backoff.failures(PEER), 0);
        assert_eq!(backoff.failed(PEER, now), Duration::from_secs(5));
    }

    #[test]
    fn dial_backoff_tracking_is_bounded() {
        let mut backoff = DialBackoff::<u32>::new();
        let now = Instant::now();
        for peer in 0..(DIAL_BACKOFF_TRACKED as u32 + 20) {
            backoff.failed(peer, now);
        }
        assert!(backoff.entries.len() <= DIAL_BACKOFF_TRACKED);
    }

    #[test]
    fn ordinary_adapter_connections_never_acquire_cleanup_deadlines() {
        let mut connections = PeerConnections::<8>::new();
        let now = Instant::now();
        for byte in 1..=30 {
            assert!(!connections.observe([byte; 6], ServiceEvidence::None, now));
        }
        assert_eq!(connections.next_deadline(), None);
        assert!(!connections.contains(PEER));
        // Unrelated devices cannot exhaust our slots either.
        assert!(connections.observe(PEER, ServiceEvidence::Advertisement, now));
        assert_eq!(connections.next_deadline(), Some((PEER, now + INBOUND_GATT_SETUP_TIMEOUT)));
    }

    #[test]
    fn a_nonadvertising_central_is_owned_only_after_using_our_gatt_service() {
        let mut connections = PeerConnections::<8>::new();
        let now = Instant::now();
        assert!(!connections.observe(PEER, ServiceEvidence::None, now));
        let gatt_at = now + Duration::from_secs(2);
        assert!(connections.observe(PEER, ServiceEvidence::OwnGatt, gatt_at));
        assert_eq!(connections.next_deadline(), Some((PEER, gatt_at + INBOUND_GATT_SETUP_TIMEOUT)));
    }

    #[test]
    fn duplicate_events_do_not_extend_setup_or_rearm_an_active_link() {
        let mut connections = PeerConnections::<8>::new();
        let now = Instant::now();
        connections.observe(PEER, ServiceEvidence::Advertisement, now);
        let deadline = connections.next_deadline();
        assert!(connections.observe(PEER, ServiceEvidence::OwnGatt, now + Duration::from_secs(2)));
        assert_eq!(connections.next_deadline(), deadline);
        connections.complete(PEER);
        assert!(connections.observe(PEER, ServiceEvidence::None, now + Duration::from_secs(10)));
        assert_eq!(connections.next_deadline(), None);
    }

    #[test]
    fn outgoing_dials_keep_their_separate_connect_budget() {
        let mut connections = PeerConnections::<8>::new();
        let now = Instant::now();
        assert!(connections.observe(PEER, ServiceEvidence::LocalDial, now));
        assert!(connections.observe(PEER, ServiceEvidence::OwnGatt, now));
        assert!(!connections.pending(PEER));
    }

    #[test]
    fn a_new_connection_needs_new_evidence_and_its_own_deadline() {
        let mut connections = PeerConnections::<8>::new();
        let now = Instant::now();
        connections.observe(PEER, ServiceEvidence::OwnGatt, now);
        connections.retire(PEER);
        assert_eq!(connections.next_deadline(), None);
        assert!(!connections.observe(PEER, ServiceEvidence::None, now));
        let later = now + Duration::from_secs(10);
        assert!(connections.observe(PEER, ServiceEvidence::OwnGatt, later));
        assert_eq!(connections.next_deadline(), Some((PEER, later + INBOUND_GATT_SETUP_TIMEOUT)));
    }

    #[test]
    fn owned_connection_state_is_bounded_and_cleared_at_retirement() {
        let mut connections = PeerConnections::<1>::new();
        let now = Instant::now();
        assert!(connections.observe(PEER, ServiceEvidence::OwnGatt, now));
        assert!(!connections.observe([2; 6], ServiceEvidence::OwnGatt, now));
        connections.clear_pending();
        assert!(!connections.pending(PEER));
        assert!(connections.contains(PEER));
        connections.clear();
        assert!(!connections.contains(PEER));
        assert!(connections.observe([2; 6], ServiceEvidence::OwnGatt, now));
    }

    #[test]
    fn abandoned_setups_and_links_free_capacity_without_a_bluez_close_event() {
        let mut connections = PeerConnections::<8>::new();
        let now = Instant::now();
        for byte in 0..8 {
            assert!(connections.observe([byte; 6], ServiceEvidence::OwnGatt, now));
        }
        assert!(!connections.observe([8; 6], ServiceEvidence::OwnGatt, now));
        // Cleanup can time out or fail: local retirement happens first, so no
        // platform Disconnected/DeviceRemoved event is required to reclaim it.
        for byte in 0..8 {
            if byte % 2 == 0 { connections.complete([byte; 6]); }
            connections.retire([byte; 6]);
        }
        assert_eq!(connections.next_deadline(), None);
        assert!(connections.observe([8; 6], ServiceEvidence::OwnGatt, now));
    }

    #[test]
    fn a_failed_dial_cannot_clean_up_a_successful_inbound_replacement() {
        let mut links = ActiveLinkGenerations::new();
        assert!(links.may_clean_up_failed_dial(PEER));
        // The dial was waiting when an inbound connection completed.
        links.activate(PEER);
        assert!(!links.may_clean_up_failed_dial(PEER));
        links.activate(PEER);
        assert_eq!(links.close(PEER), LinkClosure::SupersededGeneration);
        assert!(!links.may_clean_up_failed_dial(PEER));
        assert_eq!(links.close(PEER), LinkClosure::LastActiveGeneration);
        assert!(links.may_clean_up_failed_dial(PEER));
        assert_eq!(links.close(PEER), LinkClosure::Untracked);
        links.clear();
        assert!(!links.contains(PEER));
    }

    #[test]
    fn paired_trusted_or_unknown_devices_are_never_removed() {
        for paired in [None, Some(false), Some(true)] {
            for trusted in [None, Some(false), Some(true)] {
                let state = DeviceRetention { paired, trusted };
                assert_eq!(may_remove_device(state, state), paired == Some(false) && trusted == Some(false));
            }
        }
    }

    #[test]
    fn a_stale_unpaired_observation_cannot_override_new_or_unknown_metadata() {
        let transient = DeviceRetention { paired: Some(false), trusted: Some(false) };
        for retained in [
            DeviceRetention { paired: Some(true), trusted: Some(false) },
            DeviceRetention { paired: Some(false), trusted: Some(true) },
            DeviceRetention { paired: None, trusted: Some(false) },
            DeviceRetention { paired: Some(false), trusted: None },
        ] {
            assert!(!may_remove_device(transient, retained));
            assert!(!may_remove_device(retained, transient));
        }
        assert!(may_remove_device(transient, transient));
    }
}
