//! The circles of this device, as the Bluetooth backends ask about them (group-only links).
//!
//! The secrets and codes are `cache_store::meet`; this wraps them in the question set the vendored Bluetooth core asks
//! ([`Meet`]): which code in an advert is one of ours, the proof of a circle for a greeting, the identity to show in this window and
//! what to advertise. Every answer is for the circles and the clock of now, so a window that turns needs no call from the engine.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use cache_store::keys::SecretKey;
use cache_store::meet::{self, Circles, WINDOW_SECS};
use prns_core::interfaces::bluetooth_auto::{
    sighting_nearby_marker, Meet, MeetAdvert, MeetCode, MeetNearby, MeetSighting, NearbyGuard, NearbyMarker, MEET_NONCE_LEN, MEET_PROOF_LEN,
};

use crate::GroupId;

/// Which circle a secret belongs to: a group, or a configured sync or share device (by its public key).
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum CircleId {
    Group(GroupId),
    Peer([u8; 32]),
}

/// The time source, in unix seconds (the system clock, or a fixed one in tests).
pub type Clock = Arc<dyn Fn() -> u64 + Send + Sync>;

/// The Nearby invite exception of this device (cache: group-only-links, step 5): the one-session marker while its Nearby page is
/// open, and the one slot for a stranger link. Shared by every [`CircleSet`] of the node, so replacing the circles never loses it.
#[derive(Default)]
pub struct NearbyState {
    marker: Mutex<Option<NearbyMarker>>,
    linked: Arc<AtomicBool>,
    /// Told when the page opens or closes (the Wi-Fi groups follow it).
    on_change: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
}

impl NearbyState {
    /// A closed page and a free slot.
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    /// The page opened: a fresh random marker for this session.
    pub fn open(&self) {
        *self.marker.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = Some(rand::random());
        self.changed();
    }

    /// The page closed (or its pairing ended): no marker, so no advert, no dial and no greeting, and any stranger link is dropped.
    pub fn close(&self) {
        *self.marker.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = None;
        self.changed();
    }

    /// What to do when the page opens or closes (cache: group-only-links, Nearby over Wi-Fi). Replaces the last.
    pub fn set_on_change(&self, f: Arc<dyn Fn() + Send + Sync>) {
        *self.on_change.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = Some(f);
    }

    fn changed(&self) {
        let f = self.on_change.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone();
        if let Some(f) = f {
            f();
        }
    }

    /// The marker while the page is open.
    pub fn marker(&self) -> Option<NearbyMarker> {
        *self.marker.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// Whether a stranger link holds the slot.
    pub fn linked(&self) -> bool {
        self.linked.load(Ordering::SeqCst)
    }

    /// Takes the one stranger-link slot while the page is open. The guard says the link is to be kept only while the very page that
    /// was open at the claim is still open (a page closed and opened again has a new marker), and frees the slot when dropped.
    pub fn claim(self: &Arc<Self>) -> Option<NearbyGuard> {
        let marker = self.marker()?;
        if self.linked.swap(true, Ordering::SeqCst) {
            return None;
        }
        let (state, linked) = (Arc::clone(self), Arc::clone(&self.linked));
        Some(NearbyGuard::new(move || state.marker() == Some(marker), move || linked.store(false, Ordering::SeqCst)))
    }
}

/// The circles of this device and the secret its rotating identity comes from.
pub struct CircleSet {
    circles: Circles<CircleId>,
    device_secret: [u8; 32],
    clock: Clock,
    nearby: Arc<NearbyState>,
}

fn system_clock() -> Clock {
    Arc::new(|| SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs()))
}

impl CircleSet {
    /// The circles, with the system clock. `device` is this device's key: its rotating Bluetooth identity is keyed from it.
    pub fn new(circles: impl IntoIterator<Item = (CircleId, [u8; 32])>, device: &SecretKey) -> Arc<Self> {
        Self::with_clock(circles, device, system_clock())
    }

    /// The same, with a given clock.
    pub fn with_clock(circles: impl IntoIterator<Item = (CircleId, [u8; 32])>, device: &SecretKey, clock: Clock) -> Arc<Self> {
        Self::with_nearby(circles, device, clock, NearbyState::new())
    }

    /// The same, sharing the node's Nearby state (cache: group-only-links, step 5).
    pub fn with_nearby(circles: impl IntoIterator<Item = (CircleId, [u8; 32])>, device: &SecretKey, clock: Clock, nearby: Arc<NearbyState>) -> Arc<Self> {
        Arc::new(Self { circles: Circles::new(circles), device_secret: device.to_bytes(), clock, nearby })
    }

    /// The circles with the system clock and the node's Nearby state.
    pub fn new_with_nearby(circles: impl IntoIterator<Item = (CircleId, [u8; 32])>, device: &SecretKey, nearby: Arc<NearbyState>) -> Arc<Self> {
        Self::with_nearby(circles, device, system_clock(), nearby)
    }

    /// How many circles there are.
    pub fn len(&self) -> usize {
        self.circles.len()
    }

    /// Whether there are none.
    pub fn is_empty(&self) -> bool {
        self.circles.is_empty()
    }

    fn now(&self) -> u64 {
        (self.clock)()
    }
}

impl Meet for CircleSet {
    fn uuid_code(&self, uuid: &[u8; 16]) -> Option<MeetCode> {
        meet::circle_uuid_code(uuid)
    }

    fn matching_code(&self, seen: &[MeetCode]) -> Option<MeetCode> {
        let now = self.now();
        seen.iter().copied().find(|code| self.circles.secret_for_code(code, now).is_some())
    }

    fn prove(&self, code: &MeetCode, nonce_dialer: &[u8; MEET_NONCE_LEN], nonce_listener: &[u8; MEET_NONCE_LEN], role: u8) -> Option<[u8; MEET_PROOF_LEN]> {
        let secret = self.circles.secret_for_code(code, self.now())?;
        Some(meet::proof(&secret, nonce_dialer, nonce_listener, role))
    }

    fn id_pad(&self, code: &MeetCode, nonce_dialer: &[u8; MEET_NONCE_LEN], nonce_listener: &[u8; MEET_NONCE_LEN], role: u8) -> Option<[u8; 16]> {
        let secret = self.circles.secret_for_code(code, self.now())?;
        Some(meet::id_pad(&secret, nonce_dialer, nonce_listener, role))
    }

    fn nonce(&self) -> [u8; MEET_NONCE_LEN] {
        rand::random()
    }

    fn identity(&self) -> [u8; 16] {
        meet::rotating_identity(&self.device_secret, self.now() / WINDOW_SECS)
    }

    fn advertised(&self) -> Option<MeetAdvert> {
        let now = self.now();
        let nearby = self.nearby.marker().map(|marker| MeetNearby { uuid: meet::nearby_uuid(), marker });
        // With no circles a device advertises nothing, except the Nearby advert while its page is open.
        let Some(primary) = self.circles.primary(now) else {
            return nearby.map(|n| MeetAdvert { uuid: n.uuid, second: None, scan_response: Vec::new(), nearby: Some(n) });
        };
        Some(MeetAdvert { uuid: meet::circle_uuid(primary), second: self.circles.secondary(now), scan_response: self.circles.advertised(now), nearby })
    }

    // cache: group-only-links (step 5). A stranger is dialled or let in only with the page open, only while the slot is free, and only
    // when the sighting shows the Nearby UUID and a marker that is higher than ours (the lower marker dials).
    fn nearby_exception(&self, sighting: &MeetSighting) -> bool {
        let (Some(own), Some(theirs)) = (self.nearby.marker(), sighting_nearby_marker(&meet::nearby_uuid(), sighting)) else {
            return false;
        };
        own < theirs && !self.nearby.linked()
    }

    fn nearby_marker(&self) -> Option<NearbyMarker> {
        self.nearby.marker()
    }

    fn nearby_claim(&self) -> Option<NearbyGuard> {
        self.nearby.claim()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use cache_store::meet::{code, group_circle_secret, peer_circle_secret};
    use std::sync::atomic::{AtomicU64, Ordering};

    const T: u64 = 1_800_000_000;

    fn clock(at: &Arc<AtomicU64>) -> Clock {
        let at = at.clone();
        Arc::new(move || at.load(Ordering::SeqCst))
    }

    // cache: group-only-links (step 5)
    #[test]
    fn the_nearby_state_holds_one_slot_for_the_page_that_was_open_and_the_circle_set_shares_it() {
        let device = SecretKey::from_bytes(&[3; 32]);
        let state = NearbyState::new();
        let set = CircleSet::new_with_nearby([], &device, state.clone());
        // A closed page: no advert (with no circles), no marker, no slot.
        assert!(set.advertised().is_none());
        assert!(set.nearby_claim().is_none() && set.nearby_marker().is_none());
        state.open();
        let marker = state.marker().unwrap();
        // The Nearby advert alone: the Nearby UUID and the marker.
        let advert = set.advertised().unwrap();
        assert_eq!((advert.uuid, advert.nearby.map(|n| n.marker)), (meet::nearby_uuid(), Some(marker)));
        assert!(advert.scan_response.is_empty());
        // One stranger link at a time; the slot frees when its guard drops.
        let guard = set.nearby_claim().unwrap();
        assert!(set.nearby_claim().is_none());
        assert!(guard.watch().keep());
        // A replaced circle set shares the same page and the same slot.
        let replaced = CircleSet::new_with_nearby([(CircleId::Group([9; 16]), group_circle_secret(&[1; 32]))], &device, state.clone());
        assert!(replaced.nearby_claim().is_none() && replaced.nearby_marker() == Some(marker));
        // With circles too, the codes stay in the main advert and the Nearby record is added.
        assert!(replaced.advertised().unwrap().nearby.is_some() && !replaced.advertised().unwrap().scan_response.is_empty());
        // A page closed and opened again has a new marker, so the old link is not kept; closing drops it at once.
        let watch = guard.watch();
        state.close();
        assert!(!watch.keep());
        state.open();
        assert!(!watch.keep(), "the new page is not the one the link was made under");
        drop(guard);
        assert!(watch.gone());
        assert!(set.nearby_claim().is_some());
    }

    #[test]
    fn a_member_answers_to_its_circles_and_a_stranger_does_not() {
        let device = SecretKey::from_bytes(&[3; 32]);
        let now = Arc::new(AtomicU64::new(T));
        let group = group_circle_secret(&[1; 32]);
        let other = SecretKey::from_bytes(&[4; 32]);
        let peer = peer_circle_secret(&device, &other.public()).unwrap();
        let set = CircleSet::with_clock([(CircleId::Group([9; 16]), group), (CircleId::Peer(*other.public().as_bytes()), peer)], &device, clock(&now));
        assert_eq!(set.len(), 2);
        let (mine, theirs) = (code(&group, T / WINDOW_SECS), code(&group_circle_secret(&[7; 32]), T / WINDOW_SECS));
        assert_eq!(set.matching_code(&[theirs, mine]), Some(mine));
        assert_eq!(set.matching_code(&[theirs]), None);
        // The peer's side computes the same circle, so a code of the pair matches here.
        let from_peer_side = peer_circle_secret(&other, &device.public()).unwrap();
        assert_eq!(set.matching_code(&[code(&from_peer_side, T / WINDOW_SECS)]), Some(code(&peer, T / WINDOW_SECS)));
        // A proof exists only for a code of a circle of ours, and both sides compute the same one.
        let (nd, nl) = ([1u8; 16], [2u8; 16]);
        assert_eq!(set.prove(&mine, &nd, &nl, 1), Some(meet::proof(&group, &nd, &nl, 1)));
        assert_eq!(set.prove(&theirs, &nd, &nl, 1), None);
    }

    /// A whole Bluetooth handshake between two real circle sets (the real keyed codes and proofs): a member pair links, and a stranger
    /// is never dialled and is refused at the greeting even when it is dialled by hand with a code it copied.
    #[test]
    fn a_member_pair_links_and_a_stranger_is_never_dialled_and_is_refused_at_the_greeting() {
        use prns_core::interfaces::bluetooth_auto::{
            AndroidHost, BleIdentity, BlueZHost, CloseReason, Control, Endpoint, Handshake, HandshakeOutcome, HandshakeRole,
            LinkCapabilities, LocalPeer, MeetCode,
        };
        use prns_core::interfaces::DiscoveryGroupSet;

        fn local(who: u8, endpoint: Endpoint) -> LocalPeer {
            LocalPeer {
                identity: BleIdentity::new([who; 16]),
                endpoint,
                capabilities: LinkCapabilities { l2cap: None, link_mtu: 247 },
                discovery_groups: DiscoveryGroupSet::reticulum().hashes(),
            }
        }
        // Sends what is in `from` to `to`, collecting what comes back (the reply, then anything queued) and any ending.
        fn deliver(to: &mut Handshake, at: LocalPeer, from: Vec<Control>, end: &mut HandshakeOutcome) -> Vec<Control> {
            let mut back = Vec::new();
            for msg in from {
                let reaction = to.absorb(at, msg);
                back.extend(reaction.reply);
                back.extend(to.take_queued());
                if reaction.outcome != HandshakeOutcome::Pending {
                    *end = reaction.outcome;
                }
            }
            back
        }
        fn run(dialer: Arc<CircleSet>, listener: Arc<CircleSet>, code: MeetCode) -> (HandshakeOutcome, HandshakeOutcome, Vec<Control>) {
            let (dl, ll) = (local(0x11, Endpoint::BlueZ(BlueZHost::Linux)), local(0x22, Endpoint::Android(AndroidHost::Android)));
            let (mut d, open) = Handshake::begin_meet(HandshakeRole::Dialer, dl, None, dialer, Some(code));
            let (mut l, _) = Handshake::begin_meet(HandshakeRole::Listener, ll, None, listener, None);
            let (mut d_end, mut l_end) = (HandshakeOutcome::Pending, HandshakeOutcome::Pending);
            let (mut to_l, mut to_d, mut seen) = (open.into_iter().collect::<Vec<_>>(), Vec::new(), Vec::new());
            for _ in 0..8 {
                seen.extend(to_l.iter().cloned());
                to_d.extend(deliver(&mut l, ll, std::mem::take(&mut to_l), &mut l_end));
                seen.extend(to_d.iter().cloned());
                to_l.extend(deliver(&mut d, dl, std::mem::take(&mut to_d), &mut d_end));
                if to_l.is_empty() && to_d.is_empty() {
                    break;
                }
            }
            (d_end, l_end, seen)
        }

        let (alice, bob, eve) = (SecretKey::from_bytes(&[1; 32]), SecretKey::from_bytes(&[2; 32]), SecretKey::from_bytes(&[5; 32]));
        let now = Arc::new(AtomicU64::new(T));
        let shared = group_circle_secret(&[8; 32]);
        let members = |k: &SecretKey| CircleSet::with_clock([(CircleId::Group([4; 16]), shared)], k, clock(&now));
        let (a, b) = (members(&alice), members(&bob));
        let e = CircleSet::with_clock([(CircleId::Group([6; 16]), group_circle_secret(&[9; 32]))], &eve, clock(&now));

        // Alice sees Bob's advert: its code is one of hers, so she dials.
        let bobs = b.advertised().unwrap();
        let code = a.matching_code(&[a.uuid_code(&bobs.uuid).unwrap()]).expect("a member dials a member");
        let (d, l, seen) = run(a.clone(), b.clone(), code);
        let (HandshakeOutcome::Settled(at_a), HandshakeOutcome::Settled(at_b)) = (d, l) else { panic!("the pair did not link: {d:?} {l:?}") };
        // Each knows the other by its stable identity (here the one `local` gave begin_meet), learned after the proof.
        assert_eq!(at_a.identity, BleIdentity::new([0x22; 16]));
        assert_eq!(at_b.identity, BleIdentity::new([0x11; 16]));
        // Nothing identifying is sent before the proof: the first Hello or Welcome comes after both Meet proofs.
        let first_greeting = seen.iter().position(|m| matches!(m, Control::Hello { .. } | Control::Welcome { .. })).unwrap();
        assert!(seen[..first_greeting].iter().all(|m| matches!(m, Control::Meet(_))));
        assert!(seen[..first_greeting].len() >= 3, "offer, answer and confirm come first");

        // Alice never dials Eve (no code of Eve's advert is hers) and Eve never dials Alice.
        let eves = e.advertised().unwrap();
        assert_eq!(a.matching_code(&[a.uuid_code(&eves.uuid).unwrap()]), None);
        assert_eq!(e.matching_code(&[e.uuid_code(&a.advertised().unwrap().uuid).unwrap()]), None);

        // Eve dials Alice by hand with a code she copied from Alice's advert: she cannot prove the circle.
        let copied = a.uuid_code(&a.advertised().unwrap().uuid).unwrap();
        let (d, l, seen) = run(e.clone(), a.clone(), copied);
        assert!(matches!(d, HandshakeOutcome::Aborted(CloseReason::Incompatible)), "stranger as dialer: {d:?}");
        assert!(matches!(l, HandshakeOutcome::Aborted(CloseReason::Incompatible)) || l == HandshakeOutcome::Pending, "member: {l:?}");
        assert!(!seen.iter().any(|m| matches!(m, Control::Welcome { .. })), "a member told a stranger nothing about itself");

        // A stranger that offers a code of no circle is refused at the greeting.
        let (d, _, seen) = run(e.clone(), b.clone(), eve_code_of(&eves.uuid, &e));
        assert!(matches!(d, HandshakeOutcome::Aborted(CloseReason::Incompatible)), "{d:?}");
        assert!(!seen.iter().any(|m| matches!(m, Control::Welcome { .. } | Control::Hello { .. })));
    }

    fn eve_code_of(uuid: &[u8; 16], set: &CircleSet) -> MeetCode {
        set.uuid_code(uuid).unwrap()
    }

    #[test]
    fn the_advert_follows_the_clock_and_the_identity_rotates() {
        let device = SecretKey::from_bytes(&[3; 32]);
        let now = Arc::new(AtomicU64::new(T));
        let none = CircleSet::with_clock([], &device, clock(&now));
        assert_eq!(none.advertised(), None, "no circles: nothing is advertised");
        let set = CircleSet::with_clock(
            [(CircleId::Group([1; 16]), group_circle_secret(&[1; 32])), (CircleId::Group([2; 16]), group_circle_secret(&[2; 32]))],
            &device,
            clock(&now),
        );
        let first = set.advertised().unwrap();
        assert_eq!(set.uuid_code(&first.uuid), Some(first.uuid[12..].try_into().unwrap()));
        assert_eq!(first.scan_response.len(), 2);
        assert!(first.second.is_some());
        let id = set.identity();
        // The same window gives the same advert and identity; the next window gives new ones.
        now.store(T + 60, Ordering::SeqCst);
        if T / WINDOW_SECS == (T + 60) / WINDOW_SECS {
            assert_eq!(set.advertised().unwrap(), first);
            assert_eq!(set.identity(), id);
        }
        now.store((T / WINDOW_SECS + 1) * WINDOW_SECS, Ordering::SeqCst);
        assert_ne!(set.advertised().unwrap(), first);
        assert_ne!(set.identity(), id);
    }
}
