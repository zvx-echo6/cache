// cache: group-only-links
//! Group-only links: how a device recognises, before and during a connection, that the other end is in one of its circles.
//!
//! A circle is a set of devices allowed to connect (a group, or a configured sync peer). The embedding application knows the circles
//! and their secrets; this module only gives the Bluetooth core the questions to ask and the bytes to put in an advert, so the core
//! stays free of any key handling:
//!
//! - The advert carries rotating 4-byte codes ([`MeetCode`]), one circle's per code: the main advert's service UUID is the primary
//!   circle UUID, and manufacturer data (company `0xFFFF`, version `0x04`) carries a second code. A scan response can carry up to six.
//! - A scanner dials only a device whose advert shows a code that one of its own circles has now ([`admit_sighting`]).
//! - The greeting then proves it (see `Handshake::begin_meet`): both sides send a random nonce and a keyed proof of both nonces, so a
//!   copied advert gets nobody in.

use std::sync::{Arc, RwLock};

use super::advertisement::{AD_MANUFACTURER_SPECIFIC, EXPERIMENTAL_ROLE_COMPANY_ID};

/// The length of a code, in bytes.
pub const MEET_CODE_LEN: usize = 4;
/// The length of a handshake nonce, in bytes.
pub const MEET_NONCE_LEN: usize = 16;
/// The length of a handshake proof, in bytes.
pub const MEET_PROOF_LEN: usize = 32;
/// The role byte the dialing (central) side puts in its proof.
pub const MEET_ROLE_DIALER: u8 = 1;
/// The role byte the listening (peripheral) side puts in its proof.
pub const MEET_ROLE_LISTENER: u8 = 2;
/// The most codes one scan response carries.
pub const MEET_MAX_SCAN_RESPONSE_CODES: usize = 6;
pub use super::advertisement::MEET_ADVERT_VERSION;

/// One rotating code.
pub type MeetCode = [u8; MEET_CODE_LEN];

// cache: group-only-links (step 5, the Nearby invite exception)
/// The length of a Nearby marker, in bytes.
pub const NEARBY_MARKER_LEN: usize = 4;
/// The version byte of a Nearby manufacturer record: `0xFFFF`, this byte, then the marker.
pub const MEET_NEARBY_VERSION: u8 = 0x05;
/// The random per-session marker a device shows while its Nearby page is open.
pub type NearbyMarker = [u8; NEARBY_MARKER_LEN];

// cache: group-only-links
/// What a device adds to its advert while its Nearby page is open: the fixed Cache Nearby UUID and this session's marker.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MeetNearby {
    /// The fixed Cache Nearby UUID.
    pub uuid: [u8; 16],
    /// The marker of this Nearby session.
    pub marker: NearbyMarker,
}

/// What a device advertises in one window.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MeetAdvert {
    /// The primary circle UUID: the 128-bit service UUID of the main advert, which carries the primary code. With no circles and
    /// the Nearby page open it is the Nearby UUID (see [`MeetAdvert::nearby_only`]).
    pub uuid: [u8; 16],
    /// The second code, in the manufacturer data of the main advert (none with fewer than two circles).
    pub second: Option<MeetCode>,
    /// Every code to advertise (up to [`MEET_MAX_SCAN_RESPONSE_CODES`]), for a scan response.
    pub scan_response: Vec<MeetCode>,
    // cache: group-only-links
    /// Set while the Nearby page is open.
    pub nearby: Option<MeetNearby>,
}

impl MeetAdvert {
    // cache: group-only-links
    /// Whether the main advert is the Nearby advert itself (the device has no circles): the Nearby UUID as its service UUID and a
    /// `0xFFFF` record of [`MEET_NEARBY_VERSION`] and the marker.
    pub fn nearby_only(&self) -> bool {
        self.nearby.is_some_and(|nearby| nearby.uuid == self.uuid)
    }
}

// cache: group-only-links
/// A guard on the one stranger-link slot of the Nearby exception. The slot is free again when the guard is dropped.
pub struct NearbyGuard(Arc<GuardInner>);

struct GuardInner {
    /// Whether the Nearby page this link was made for is still open.
    open: Box<dyn Fn() -> bool + Send + Sync>,
    release: Option<Box<dyn FnOnce() + Send + Sync>>,
}

impl Drop for GuardInner {
    fn drop(&mut self) {
        if let Some(release) = self.release.take() {
            release();
        }
    }
}

impl NearbyGuard {
    /// A guard that calls `release` when dropped; `open` says whether the page is still open.
    pub fn new(open: impl Fn() -> bool + Send + Sync + 'static, release: impl FnOnce() + Send + Sync + 'static) -> Self {
        Self(Arc::new(GuardInner { open: Box::new(open), release: Some(Box::new(release)) }))
    }

    /// A watcher that does not keep the slot taken.
    pub fn watch(&self) -> NearbyWatch {
        NearbyWatch(Arc::downgrade(&self.0))
    }
}

/// Watches a stranger link's slot without holding it.
#[derive(Clone)]
pub struct NearbyWatch(std::sync::Weak<GuardInner>);

impl NearbyWatch {
    /// Whether the link is to be kept: the guard still exists and its Nearby page is still open.
    pub fn keep(&self) -> bool {
        self.0.upgrade().is_some_and(|inner| (inner.open)())
    }

    /// Whether the guard (and so the link) is gone.
    pub fn gone(&self) -> bool {
        self.0.strong_count() == 0
    }
}

/// What a scanner saw of one device.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct MeetSighting {
    /// The 128-bit service UUIDs, in their usual (big-endian) order.
    pub service_uuids: Vec<[u8; 16]>,
    /// The manufacturer data, by company id (from the main advert and the scan response).
    pub manufacturer_data: Vec<(u16, Vec<u8>)>,
}

/// The circles of this device, as the Bluetooth core asks about them. Every method answers for the circles and the window of now.
pub trait Meet: Send + Sync {
    /// The code a circle UUID carries, when it is a Cache circle UUID.
    fn uuid_code(&self, uuid: &[u8; 16]) -> Option<MeetCode>;
    /// The code, among `seen`, of a circle this device is in (windows before, at and after now); the first when several are.
    fn matching_code(&self, seen: &[MeetCode]) -> Option<MeetCode>;
    /// The proof of the circle that `code` belongs to, for these nonces and this role. None when no circle has that code.
    fn prove(
        &self,
        code: &MeetCode,
        nonce_dialer: &[u8; MEET_NONCE_LEN],
        nonce_listener: &[u8; MEET_NONCE_LEN],
        role: u8,
    ) -> Option<[u8; MEET_PROOF_LEN]>;
    /// The pad that masks a stable identity for one link: 16 bytes keyed by the circle that `code` belongs to, from both nonces and the
    /// role of the end that sends the identity. Only a member of the circle can compute it. None when no circle has that code.
    fn id_pad(&self, code: &MeetCode, nonce_dialer: &[u8; MEET_NONCE_LEN], nonce_listener: &[u8; MEET_NONCE_LEN], role: u8) -> Option<[u8; 16]>;
    /// A fresh random nonce.
    fn nonce(&self) -> [u8; MEET_NONCE_LEN];
    /// The Bluetooth identity to show in this window, in place of a stable one.
    fn identity(&self) -> [u8; 16];
    /// What to advertise now; None when there are no circles (nothing is advertised then).
    fn advertised(&self) -> Option<MeetAdvert>;
    /// The hook for the Nearby invite exception (step 5): whether a device with no matching code is still to be dialled, because both
    /// ends have their Nearby page open (the sighting shows the Nearby UUID and a marker) and this device is the one that dials.
    /// False by default.
    fn nearby_exception(&self, _sighting: &MeetSighting) -> bool {
        false
    }
    // cache: group-only-links
    /// This session's Nearby marker, while the Nearby page is open.
    fn nearby_marker(&self) -> Option<NearbyMarker> {
        None
    }
    // cache: group-only-links
    /// Takes the one stranger-link slot. None when the Nearby page is closed or a stranger link already holds the slot.
    fn nearby_claim(&self) -> Option<NearbyGuard> {
        None
    }
}

/// The circles of a running Bluetooth interface, shared between the application (which sets them) and the backend and the greeting
/// (which read them). While none is set, nothing is enforced; once one is set (even one with no circles), every sighting and every
/// greeting is checked against it.
#[derive(Clone, Default)]
pub struct MeetHandle(Arc<RwLock<Option<Arc<dyn Meet>>>>);

impl MeetHandle {
    /// A handle with no circles set.
    pub fn new() -> Self {
        Self::default()
    }

    /// Sets the circles. From now on every sighting and greeting is checked against them.
    pub fn set(&self, meet: Arc<dyn Meet>) {
        *self.0.write().unwrap_or_else(std::sync::PoisonError::into_inner) = Some(meet);
    }

    /// The circles, when set.
    pub fn get(&self) -> Option<Arc<dyn Meet>> {
        self.0.read().unwrap_or_else(std::sync::PoisonError::into_inner).clone()
    }
}

impl core::fmt::Debug for MeetHandle {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str(if self.get().is_some() { "MeetHandle(set)" } else { "MeetHandle(unset)" })
    }
}

/// Every code a sighting shows: the codes in its circle UUIDs, then those in its `0xFFFF` version-4 manufacturer data.
pub fn sighting_codes(meet: &dyn Meet, sighting: &MeetSighting) -> Vec<MeetCode> {
    let mut out: Vec<MeetCode> = sighting.service_uuids.iter().filter_map(|uuid| meet.uuid_code(uuid)).collect();
    for (company, data) in &sighting.manufacturer_data {
        if *company == u16::from_le_bytes(EXPERIMENTAL_ROLE_COMPANY_ID) && data.first() == Some(&MEET_ADVERT_VERSION) {
            out.extend(data[1..].chunks_exact(MEET_CODE_LEN).map(|c| <MeetCode>::try_from(c).expect("four bytes")));
        }
    }
    out
}

// cache: group-only-links
/// The Nearby marker a sighting shows: it must show the Nearby UUID `nearby_uuid` and a `0xFFFF` record of [`MEET_NEARBY_VERSION`]
/// with a marker. A sighting with only one of the two shows none.
pub fn sighting_nearby_marker(nearby_uuid: &[u8; 16], sighting: &MeetSighting) -> Option<NearbyMarker> {
    if !sighting.service_uuids.contains(nearby_uuid) {
        return None;
    }
    sighting.manufacturer_data.iter().find_map(|(company, data)| {
        if *company != u16::from_le_bytes(EXPERIMENTAL_ROLE_COMPANY_ID) {
            return None;
        }
        let (version, marker) = data.split_first()?;
        (*version == MEET_NEARBY_VERSION).then(|| NearbyMarker::try_from(marker).ok()).flatten()
    })
}

/// The code to send in the greeting when the sighting shows a code of one of our circles, otherwise None.
pub fn admit_sighting(meet: &dyn Meet, sighting: &MeetSighting) -> Option<MeetCode> {
    meet.matching_code(&sighting_codes(meet, sighting))
}

/// Whether a sighting is to be dialled: it shows a code of one of our circles, or the Nearby exception admits it.
pub fn sighting_dialable(meet: &dyn Meet, sighting: &MeetSighting) -> bool {
    admit_sighting(meet, sighting).is_some() || meet.nearby_exception(sighting)
}

/// Equal bytes, taking the same time whatever they hold.
pub(super) fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |d, (x, y)| d | (x ^ y)) == 0
}

/// The main advert of a group-only device: flags, the primary circle UUID, and manufacturer data with the version byte and the second
/// code. 30 bytes with two codes, 26 with one.
pub fn encode_meet_advertisement(out: &mut [u8], advert: &MeetAdvert) -> Option<usize> {
    let mut at = 0;
    let mut put = |ad_type: u8, body: &[u8]| -> Option<()> {
        let end = at + 2 + body.len();
        let slot = out.get_mut(at..end)?;
        slot[0] = u8::try_from(1 + body.len()).ok()?;
        slot[1] = ad_type;
        slot[2..].copy_from_slice(body);
        at = end;
        Some(())
    };
    put(0x01, &[0x06])?;
    let mut little_endian = advert.uuid;
    little_endian.reverse();
    put(0x07, &little_endian)?;
    put(AD_MANUFACTURER_SPECIFIC, &meet_manufacturer_data(advert))?;
    Some(at)
}

/// The manufacturer data of the main advert, with its company id first: `0xFFFF`, the version byte, then the second code if any.
pub fn meet_manufacturer_data(advert: &MeetAdvert) -> Vec<u8> {
    // cache: group-only-links. A device with no circles and its Nearby page open advertises the Nearby record instead.
    if let (true, Some(nearby)) = (advert.nearby_only(), advert.nearby) {
        return meet_nearby_manufacturer_data(&nearby);
    }
    let mut mfr = vec![EXPERIMENTAL_ROLE_COMPANY_ID[0], EXPERIMENTAL_ROLE_COMPANY_ID[1], MEET_ADVERT_VERSION];
    if let Some(second) = advert.second {
        mfr.extend_from_slice(&second);
    }
    mfr
}

// cache: group-only-links
/// The Nearby manufacturer record, with its company id first: `0xFFFF`, [`MEET_NEARBY_VERSION`], then the marker (7 bytes).
pub fn meet_nearby_manufacturer_data(nearby: &MeetNearby) -> Vec<u8> {
    let mut mfr = vec![EXPERIMENTAL_ROLE_COMPANY_ID[0], EXPERIMENTAL_ROLE_COMPANY_ID[1], MEET_NEARBY_VERSION];
    mfr.extend_from_slice(&nearby.marker);
    mfr
}

/// The scan response of a group-only device: manufacturer data (`0xFFFF`, the version byte, then every code), 29 bytes with six.
///
/// cache: group-only-links. While the Nearby page is open and the device has circles, the scan response is the Nearby advert instead
/// (the Nearby UUID, then the version-5 record with the marker: 27 bytes), because a scan response has no room for both it and the
/// codes; the main advert still carries the primary code and a second one. With no circles the Nearby advert is the main advert, and
/// there is no scan response (0 bytes).
pub fn encode_meet_scan_response(out: &mut [u8], advert: &MeetAdvert) -> Option<usize> {
    if let Some(nearby) = advert.nearby {
        if advert.nearby_only() {
            return Some(0);
        }
        let mut little_endian = nearby.uuid;
        little_endian.reverse();
        let record = meet_nearby_manufacturer_data(&nearby);
        let end = 18 + 2 + record.len();
        let slot = out.get_mut(..end)?;
        slot[0] = 17;
        slot[1] = 0x07;
        slot[2..18].copy_from_slice(&little_endian);
        slot[18] = u8::try_from(1 + record.len()).ok()?;
        slot[19] = AD_MANUFACTURER_SPECIFIC;
        slot[20..].copy_from_slice(&record);
        return Some(end);
    }
    let mut body = vec![EXPERIMENTAL_ROLE_COMPANY_ID[0], EXPERIMENTAL_ROLE_COMPANY_ID[1], MEET_ADVERT_VERSION];
    for code in advert.scan_response.iter().take(MEET_MAX_SCAN_RESPONSE_CODES) {
        body.extend_from_slice(code);
    }
    let end = 2 + body.len();
    let slot = out.get_mut(..end)?;
    slot[0] = u8::try_from(1 + body.len()).ok()?;
    slot[1] = AD_MANUFACTURER_SPECIFIC;
    slot[2..].copy_from_slice(&body);
    Some(end)
}

#[cfg(test)]
pub(super) mod test_support {
    use super::*;
    use crate::crypto::hmac_sha256;

    pub(in super::super) const PREFIX: [u8; 12] = [0xca; 12];

    /// A circle set for tests: each circle is a secret byte; its code in a window is the hash of the secret and the window.
    pub(in super::super) struct TestMeet {
        pub secrets: Vec<u8>,
        pub window: u64,
        pub nonce_byte: std::sync::atomic::AtomicU8,
        pub identity: [u8; 16],
        /// The Nearby marker while the page is open, and whether a stranger link holds the slot.
        pub nearby: Arc<std::sync::Mutex<Option<NearbyMarker>>>,
        pub linked: Arc<std::sync::atomic::AtomicBool>,
    }

    /// The Nearby UUID the tests use.
    pub(in super::super) const NEARBY_UUID: [u8; 16] = [0x4e; 16];

    impl TestMeet {
        pub fn new(secrets: &[u8], window: u64) -> Arc<Self> {
            Arc::new(Self {
                secrets: secrets.to_vec(),
                window,
                nonce_byte: std::sync::atomic::AtomicU8::new(1),
                identity: [0x77; 16],
                nearby: Arc::default(),
                linked: Arc::default(),
            })
        }
        /// A device with its Nearby page open (the given marker).
        pub fn with_nearby(secrets: &[u8], window: u64, marker: NearbyMarker) -> Arc<Self> {
            let meet = Self::new(secrets, window);
            *meet.nearby.lock().unwrap() = Some(marker);
            meet
        }
        pub fn code_of(secret: u8, window: u64) -> MeetCode {
            hmac_sha256(&[secret], &window.to_be_bytes())[..MEET_CODE_LEN].try_into().unwrap()
        }
        pub fn uuid_of(code: MeetCode) -> [u8; 16] {
            let mut uuid = [0u8; 16];
            uuid[..12].copy_from_slice(&PREFIX);
            uuid[12..].copy_from_slice(&code);
            uuid
        }
        fn secret_for(&self, code: &MeetCode) -> Option<u8> {
            self.secrets
                .iter()
                .copied()
                .find(|s| (self.window.saturating_sub(1)..=self.window + 1).any(|w| &Self::code_of(*s, w) == code))
        }
    }

    impl Meet for TestMeet {
        fn uuid_code(&self, uuid: &[u8; 16]) -> Option<MeetCode> {
            (uuid[..12] == PREFIX).then(|| uuid[12..].try_into().unwrap())
        }
        fn matching_code(&self, seen: &[MeetCode]) -> Option<MeetCode> {
            seen.iter().copied().find(|c| self.secret_for(c).is_some())
        }
        fn prove(&self, code: &MeetCode, nc: &[u8; 16], np: &[u8; 16], role: u8) -> Option<[u8; 32]> {
            let secret = self.secret_for(code)?;
            let mut message = nc.to_vec();
            message.extend_from_slice(np);
            message.push(role);
            Some(hmac_sha256(&[secret], &message))
        }
        fn id_pad(&self, code: &MeetCode, nc: &[u8; 16], np: &[u8; 16], role: u8) -> Option<[u8; 16]> {
            let secret = self.secret_for(code)?;
            let mut message = b"id".to_vec();
            message.extend_from_slice(nc);
            message.extend_from_slice(np);
            message.push(role);
            Some(hmac_sha256(&[secret], &message)[..16].try_into().unwrap())
        }
        fn nonce(&self) -> [u8; 16] {
            [self.nonce_byte.fetch_add(1, std::sync::atomic::Ordering::SeqCst); 16]
        }
        fn identity(&self) -> [u8; 16] {
            self.identity
        }
        fn advertised(&self) -> Option<MeetAdvert> {
            let codes: Vec<MeetCode> = self.secrets.iter().map(|s| Self::code_of(*s, self.window)).collect();
            let nearby = self.nearby_marker().map(|marker| MeetNearby { uuid: NEARBY_UUID, marker });
            let Some(primary) = codes.first().copied() else {
                return nearby.map(|n| MeetAdvert { uuid: n.uuid, second: None, scan_response: Vec::new(), nearby: Some(n) });
            };
            Some(MeetAdvert { uuid: Self::uuid_of(primary), second: codes.get(1).copied(), scan_response: codes, nearby })
        }
        fn nearby_exception(&self, sighting: &MeetSighting) -> bool {
            let (Some(own), Some(theirs)) = (self.nearby_marker(), sighting_nearby_marker(&NEARBY_UUID, sighting)) else {
                return false;
            };
            own < theirs && !self.linked.load(std::sync::atomic::Ordering::SeqCst)
        }
        fn nearby_marker(&self) -> Option<NearbyMarker> {
            *self.nearby.lock().unwrap()
        }
        fn nearby_claim(&self) -> Option<NearbyGuard> {
            let marker = self.nearby_marker()?;
            if self.linked.swap(true, std::sync::atomic::Ordering::SeqCst) {
                return None;
            }
            let (open, linked) = (Arc::clone(&self.nearby), Arc::clone(&self.linked));
            Some(NearbyGuard::new(move || *open.lock().unwrap() == Some(marker), move || linked.store(false, std::sync::atomic::Ordering::SeqCst)))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::test_support::*;
    use super::*;

    const W: u64 = 2000;

    #[test]
    fn the_main_advert_carries_the_primary_uuid_and_a_second_code_and_no_public_prns_uuid() {
        let meet = TestMeet::new(&[1, 2, 3], W);
        let advert = meet.advertised().unwrap();
        let mut buf = [0u8; 31];
        let n = encode_meet_advertisement(&mut buf, &advert).unwrap();
        assert_eq!(n, 30);
        let mut uuid = advert.uuid;
        uuid.reverse();
        let mut want = vec![2, 0x01, 0x06, 17, 0x07];
        want.extend_from_slice(&uuid);
        want.extend_from_slice(&[8, 0xff, 0xff, 0xff, MEET_ADVERT_VERSION]);
        want.extend_from_slice(&advert.second.unwrap());
        assert_eq!(&buf[..n], &want[..]);
        // The public service UUID of Prns is nowhere in it.
        assert!(!super::super::advertisement::contains_service(&buf[..n]));
        // The UUID's code is the first circle's code of this window.
        assert_eq!(meet.uuid_code(&advert.uuid), Some(TestMeet::code_of(1, W)));
        assert_eq!(advert.second, Some(TestMeet::code_of(2, W)));
        // One circle: no second code, and the manufacturer data is just the version byte.
        let one = TestMeet::new(&[9], W).advertised().unwrap();
        assert_eq!(one.second, None);
        let n = encode_meet_advertisement(&mut buf, &one).unwrap();
        assert_eq!(n, 26);
        assert_eq!(&buf[n - 5..n], &[4, 0xff, 0xff, 0xff, MEET_ADVERT_VERSION]);
        assert_eq!(meet_manufacturer_data(&advert)[..3], [0xff, 0xff, MEET_ADVERT_VERSION]);
        // Code bytes after the version are never read as role flags: any code gives a dual-role device.
        for first in [0u8, 1, 2, 3] {
            let mfr = [&[MEET_ADVERT_VERSION, first][..], &[9, 9, 9]].concat();
            assert_eq!(
                super::super::advertisement::columba_role_capabilities_from_manufacturer(0xffff, &mfr),
                Some(super::super::advertisement::BleRoleCapabilities::DualRole)
            );
        }
    }

    #[test]
    fn the_scan_response_carries_every_code_up_to_six() {
        let meet = TestMeet::new(&[1, 2, 3, 4, 5, 6, 7, 8], W);
        let mut advert = meet.advertised().unwrap();
        let mut buf = [0u8; 31];
        let n = encode_meet_scan_response(&mut buf, &advert).unwrap();
        assert_eq!(n, 29);
        assert_eq!(&buf[..5], &[28, 0xff, 0xff, 0xff, MEET_ADVERT_VERSION]);
        let first_six: Vec<u8> = (1u8..=6).flat_map(|s| TestMeet::code_of(s, W)).collect();
        assert_eq!(&buf[5..n], &first_six[..]);
        advert.scan_response = vec![TestMeet::code_of(1, W)];
        assert_eq!(encode_meet_scan_response(&mut buf, &advert), Some(9));
        assert_eq!(encode_meet_scan_response(&mut [0u8; 8], &advert), None);
    }

    #[test]
    fn a_sighting_is_dialled_only_with_a_matching_code() {
        let meet = TestMeet::new(&[1, 2], W);
        let member = TestMeet::code_of(2, W);
        let stranger = TestMeet::code_of(99, W);
        // No code at all, and a stranger's code in the UUID or the manufacturer data: never dialled.
        let none = MeetSighting::default();
        assert!(!sighting_dialable(&*meet, &none));
        let public = MeetSighting { service_uuids: vec![[0x37; 16]], manufacturer_data: vec![(0xffff, vec![3, 0])] };
        assert!(!sighting_dialable(&*meet, &public), "the public Prns advert of a stranger is not dialled");
        let by_stranger = MeetSighting {
            service_uuids: vec![TestMeet::uuid_of(stranger)],
            manufacturer_data: vec![(0xffff, [&[MEET_ADVERT_VERSION][..], &stranger[..]].concat())],
        };
        assert!(!sighting_dialable(&*meet, &by_stranger));
        // A member's code in the UUID, or in the manufacturer data (the main advert's second code or the scan response): dialled,
        // with that code.
        let in_uuid = MeetSighting { service_uuids: vec![TestMeet::uuid_of(member)], ..Default::default() };
        assert_eq!(admit_sighting(&*meet, &in_uuid), Some(member));
        let in_mfr = MeetSighting {
            service_uuids: vec![TestMeet::uuid_of(stranger)],
            manufacturer_data: vec![(0xffff, [&[MEET_ADVERT_VERSION][..], &stranger[..], &member[..]].concat())],
        };
        assert_eq!(admit_sighting(&*meet, &in_mfr), Some(member));
        // An old version byte, or another company, does not count.
        let old = MeetSighting { manufacturer_data: vec![(0xffff, [&[3u8][..], &member[..]].concat())], ..Default::default() };
        assert!(!sighting_dialable(&*meet, &old));
        let other = MeetSighting { manufacturer_data: vec![(0x004c, [&[MEET_ADVERT_VERSION][..], &member[..]].concat())], ..Default::default() };
        assert!(!sighting_dialable(&*meet, &other));
        // A code from two windows back does not match.
        let old_window = MeetSighting { service_uuids: vec![TestMeet::uuid_of(TestMeet::code_of(2, W - 2))], ..Default::default() };
        assert!(!sighting_dialable(&*meet, &old_window));
    }

    #[test]
    fn the_nearby_exception_hook_is_closed_by_default_and_can_open_a_sighting() {
        struct Open(Arc<TestMeet>);
        impl Meet for Open {
            fn uuid_code(&self, u: &[u8; 16]) -> Option<MeetCode> {
                self.0.uuid_code(u)
            }
            fn matching_code(&self, s: &[MeetCode]) -> Option<MeetCode> {
                self.0.matching_code(s)
            }
            fn prove(&self, c: &MeetCode, a: &[u8; 16], b: &[u8; 16], r: u8) -> Option<[u8; 32]> {
                self.0.prove(c, a, b, r)
            }
            fn id_pad(&self, c: &MeetCode, a: &[u8; 16], b: &[u8; 16], r: u8) -> Option<[u8; 16]> {
                self.0.id_pad(c, a, b, r)
            }
            fn nonce(&self) -> [u8; 16] {
                self.0.nonce()
            }
            fn identity(&self) -> [u8; 16] {
                self.0.identity()
            }
            fn advertised(&self) -> Option<MeetAdvert> {
                self.0.advertised()
            }
            fn nearby_exception(&self, _: &MeetSighting) -> bool {
                true
            }
        }
        let closed = TestMeet::new(&[1], W);
        let nothing = MeetSighting::default();
        assert!(!sighting_dialable(&*closed, &nothing));
        assert!(sighting_dialable(&Open(closed), &nothing));
    }

    mod proof {
        use super::super::super::handshake::{
            AndroidHost, BlueZHost, CloseReason, Control, Endpoint, Handshake, HandshakeOutcome, HandshakeReaction, HandshakeRole,
            LinkCapabilities, LocalPeer, MeetControl,
        };
        use super::super::super::identity::BleIdentity;
        use super::super::test_support::*;
        use super::super::*;
        use crate::interfaces::DiscoveryGroupSet;

        const W: u64 = 2000;

        fn local(identity: u8, endpoint: Endpoint) -> LocalPeer {
            LocalPeer {
                identity: BleIdentity::new([identity; 16]),
                endpoint,
                capabilities: LinkCapabilities { l2cap: None, link_mtu: 247 },
                discovery_groups: DiscoveryGroupSet::reticulum().hashes(),
            }
        }

        fn dialer_local() -> LocalPeer {
            local(0x11, Endpoint::BlueZ(BlueZHost::Linux))
        }

        fn listener_local() -> LocalPeer {
            local(0x22, Endpoint::Android(AndroidHost::Android))
        }

        /// Sends `msg` to a handshake and, as the runtime does, collects what it sends back (the reply, then anything queued).
        fn feed(h: &mut Handshake, l: LocalPeer, msg: Control) -> (Vec<Control>, HandshakeOutcome) {
            let HandshakeReaction { reply, outcome } = h.absorb(l, msg);
            let mut out: Vec<Control> = reply.into_iter().collect();
            out.extend(h.take_queued());
            (out, outcome)
        }

        /// A whole handshake between two circle sets; returns how each side ended.
        fn run(dialer: Arc<TestMeet>, listener: Arc<TestMeet>, code: MeetCode) -> (HandshakeOutcome, HandshakeOutcome) {
            let (mut d, opening) = Handshake::begin_meet(HandshakeRole::Dialer, dialer_local(), Some(-40), dialer, Some(code));
            let (mut l, silent) = Handshake::begin_meet(HandshakeRole::Listener, listener_local(), Some(-55), listener, None);
            assert!(silent.is_none());
            let mut to_listener = vec![opening.unwrap()];
            let mut to_dialer: Vec<Control> = vec![];
            let (mut d_out, mut l_out) = (HandshakeOutcome::Pending, HandshakeOutcome::Pending);
            for _ in 0..8 {
                for msg in std::mem::take(&mut to_listener) {
                    let (back, outcome) = feed(&mut l, listener_local(), msg);
                    to_dialer.extend(back);
                    if outcome != HandshakeOutcome::Pending {
                        l_out = outcome;
                    }
                }
                for msg in std::mem::take(&mut to_dialer) {
                    let (back, outcome) = feed(&mut d, dialer_local(), msg);
                    to_listener.extend(back);
                    if outcome != HandshakeOutcome::Pending {
                        d_out = outcome;
                    }
                }
                if to_listener.is_empty() && to_dialer.is_empty() {
                    break;
                }
            }
            (d_out, l_out)
        }

        #[test]
        fn members_settle_and_see_each_others_identity() {
            let code = TestMeet::code_of(2, W);
            let (d, l) = run(TestMeet::new(&[1, 2], W), TestMeet::new(&[2, 3], W), code);
            let HandshakeOutcome::Settled(at_dialer) = d else { panic!("dialer: {d:?}") };
            let HandshakeOutcome::Settled(at_listener) = l else { panic!("listener: {l:?}") };
            assert_eq!(at_dialer.identity, BleIdentity::new([0x22; 16]));
            assert_eq!(at_listener.identity, BleIdentity::new([0x11; 16]));
        }

        #[test]
        fn a_code_no_circle_has_is_refused_at_the_offer() {
            let (mut l, _) = Handshake::begin_meet(HandshakeRole::Listener, listener_local(), None, TestMeet::new(&[1], W), None);
            let offer = Control::Meet(MeetControl::Offer { code: TestMeet::code_of(99, W), nonce: [5; 16] });
            let (back, outcome) = feed(&mut l, listener_local(), offer);
            assert_eq!(back, vec![Control::Close { reason: CloseReason::Incompatible }]);
            assert_eq!(outcome, HandshakeOutcome::Aborted(CloseReason::Incompatible));
        }

        #[test]
        fn a_listener_proof_from_the_wrong_secret_is_refused_by_the_dialer() {
            // The listener knows the code of circle 2 (it copied it) but not its secret: its proof is made with another one.
            let code = TestMeet::code_of(2, W);
            let (mut d, opening) =
                Handshake::begin_meet(HandshakeRole::Dialer, dialer_local(), None, TestMeet::new(&[2], W), Some(code));
            let Some(Control::Meet(MeetControl::Offer { nonce, .. })) = opening else { panic!("no offer") };
            let fake = TestMeet::new(&[77], W);
            let forged = fake.prove(&TestMeet::code_of(77, W), &nonce, &[9; 16], MEET_ROLE_LISTENER).unwrap();
            let (back, outcome) = feed(&mut d, dialer_local(), Control::Meet(MeetControl::Answer { nonce: [9; 16], proof: forged }));
            assert_eq!(back, vec![Control::Close { reason: CloseReason::Incompatible }]);
            assert_eq!(outcome, HandshakeOutcome::Aborted(CloseReason::Incompatible));
        }

        #[test]
        fn a_replayed_code_with_a_fresh_nonce_fails_the_proof() {
            let member = TestMeet::new(&[2], W);
            let code = TestMeet::code_of(2, W);
            // A first, honest session, recorded by a stranger: the offer, and the dialer's confirmation.
            let (mut d, opening) = Handshake::begin_meet(HandshakeRole::Dialer, dialer_local(), None, member.clone(), Some(code));
            let offer = opening.unwrap();
            let (mut l, _) = Handshake::begin_meet(HandshakeRole::Listener, listener_local(), None, member.clone(), None);
            let (answer, _) = feed(&mut l, listener_local(), offer);
            let (confirm_and_hello, _) = feed(&mut d, dialer_local(), answer[0]);
            let recorded_confirm = confirm_and_hello[0];
            // Now the stranger replays the same code with a new nonce, and answers the new challenge with the recorded proof.
            let (mut victim, _) = Handshake::begin_meet(HandshakeRole::Listener, listener_local(), None, member, None);
            let (answer, _) = feed(&mut victim, listener_local(), Control::Meet(MeetControl::Offer { code, nonce: [0xee; 16] }));
            assert!(matches!(answer[0], Control::Meet(MeetControl::Answer { .. })), "the code alone gets an answer, and nothing else");
            let (back, outcome) = feed(&mut victim, listener_local(), recorded_confirm);
            assert_eq!(back, vec![Control::Close { reason: CloseReason::Incompatible }]);
            assert_eq!(outcome, HandshakeOutcome::Aborted(CloseReason::Incompatible));
        }

        #[test]
        fn nothing_about_the_device_is_sent_before_the_other_end_has_proved_itself() {
            let member = TestMeet::new(&[2], W);
            let code = TestMeet::code_of(2, W);
            let (mut d, opening) = Handshake::begin_meet(HandshakeRole::Dialer, dialer_local(), None, member.clone(), Some(code));
            // The dialer's first message is the offer: no identity, endpoint or groups.
            assert!(matches!(opening, Some(Control::Meet(MeetControl::Offer { .. }))));
            // A listener that is not who it claims (a bad answer) gets no greeting out of the dialer.
            let (back, _) = feed(&mut d, dialer_local(), Control::Meet(MeetControl::Answer { nonce: [1; 16], proof: [0; 32] }));
            assert!(back.iter().all(|m| !matches!(m, Control::Hello { .. })));
            // A listener that has not been proved to gets no greeting either: a Hello out of order is refused.
            let (mut l, _) = Handshake::begin_meet(HandshakeRole::Listener, listener_local(), None, member, None);
            let hello = Control::Hello {
                identity: BleIdentity::new([0x11; 16]),
                endpoint: Endpoint::BlueZ(BlueZHost::Linux),
                capabilities: LinkCapabilities { l2cap: None, link_mtu: 247 },
                peer_rssi: None,
                discovery_groups: crate::interfaces::bluetooth_auto::PeerDiscoveryGroups::LegacyReticulum,
            };
            let (back, outcome) = feed(&mut l, listener_local(), hello);
            assert_eq!(back, vec![Control::Close { reason: CloseReason::Incompatible }]);
            assert_eq!(outcome, HandshakeOutcome::Aborted(CloseReason::Incompatible));
        }

        #[test]
        fn meet_messages_round_trip_on_the_wire() {
            for msg in [
                Control::Meet(MeetControl::Offer { code: [1, 2, 3, 4], nonce: [5; 16] }),
                Control::Meet(MeetControl::Answer { nonce: [6; 16], proof: [7; 32] }),
                Control::Meet(MeetControl::Confirm { proof: [8; 32], id: [9; 16] }),
                Control::Meet(MeetControl::Id { id: [10; 16] }),
            ] {
                let mut buf = [0u8; 64];
                let n = msg.encode(&mut buf).unwrap();
                assert_eq!(Control::decode(&buf[..n]), Some(msg));
                assert_eq!(Control::decode(&buf[..n - 1]), None, "a short message is refused");
            }
            // Without a circle proof a meet message is out of place.
            let (mut plain, _) = Handshake::begin(HandshakeRole::Listener, listener_local(), None);
            let r = plain.absorb(listener_local(), Control::Meet(MeetControl::Confirm { proof: [0; 32], id: [0; 16] }));
            assert_eq!(r.outcome, HandshakeOutcome::Aborted(CloseReason::Incompatible));
        }

        /// A whole handshake in which each end's greeting shows the identity of one window and its stable identity is something else.
        /// Returns what each side settled on and every message that crossed.
        fn run_windows(
            dialer: (Arc<TestMeet>, u8, u8),
            listener: (Arc<TestMeet>, u8, u8),
            code: MeetCode,
        ) -> (HandshakeOutcome, HandshakeOutcome, Vec<Control>) {
            // Each tuple is (circles, stable identity byte, this window's identity byte).
            let (d_stable, d_window) = (local(dialer.1, Endpoint::BlueZ(BlueZHost::Linux)), local(dialer.2, Endpoint::BlueZ(BlueZHost::Linux)));
            let (l_stable, l_window) = (local(listener.1, Endpoint::Android(AndroidHost::Android)), local(listener.2, Endpoint::Android(AndroidHost::Android)));
            let (mut d, opening) = Handshake::begin_meet(HandshakeRole::Dialer, d_stable, None, dialer.0, Some(code));
            let (mut l, _) = Handshake::begin_meet(HandshakeRole::Listener, l_stable, None, listener.0, None);
            let (mut seen, mut to_l, mut to_d) = (Vec::new(), vec![opening.unwrap()], Vec::<Control>::new());
            let (mut d_out, mut l_out) = (HandshakeOutcome::Pending, HandshakeOutcome::Pending);
            for _ in 0..8 {
                for msg in std::mem::take(&mut to_l) {
                    seen.push(msg);
                    let (back, outcome) = feed(&mut l, l_window, msg);
                    to_d.extend(back);
                    if outcome != HandshakeOutcome::Pending {
                        l_out = outcome;
                    }
                }
                for msg in std::mem::take(&mut to_d) {
                    seen.push(msg);
                    let (back, outcome) = feed(&mut d, d_window, msg);
                    to_l.extend(back);
                    if outcome != HandshakeOutcome::Pending {
                        d_out = outcome;
                    }
                }
                if to_l.is_empty() && to_d.is_empty() {
                    break;
                }
            }
            (d_out, l_out, seen)
        }

        #[test]
        fn the_clear_greeting_has_no_stable_identity_and_the_peer_settles_on_the_stable_one() {
            let code = TestMeet::code_of(2, W);
            let (d, l, seen) = run_windows((TestMeet::new(&[2], W), 0x11, 0xa1), (TestMeet::new(&[2], W), 0x22, 0xb2), code);
            let (HandshakeOutcome::Settled(at_dialer), HandshakeOutcome::Settled(at_listener)) = (d, l) else { panic!("{d:?} {l:?}") };
            assert_eq!(at_dialer.identity, BleIdentity::new([0x22; 16]), "the dialer knows the listener by its stable identity");
            assert_eq!(at_listener.identity, BleIdentity::new([0x11; 16]), "the listener knows the dialer by its stable identity");
            let greetings: Vec<BleIdentity> = seen
                .iter()
                .filter_map(|m| match m {
                    Control::Hello { identity, .. } | Control::Welcome { identity, .. } => Some(*identity),
                    _ => None,
                })
                .collect();
            assert_eq!(greetings, vec![BleIdentity::new([0xa1; 16]), BleIdentity::new([0xb2; 16])], "the greeting shows only the window's identity");
            // Not one message carries either stable identity in the clear.
            for msg in &seen {
                let mut buf = [0u8; 128];
                let n = msg.encode(&mut buf).unwrap();
                for stable in [[0x11u8; 16], [0x22u8; 16]] {
                    assert!(!buf[..n].windows(16).any(|w| w == stable), "stable identity in the clear in {msg:?}");
                }
            }
        }

        #[test]
        fn two_links_of_one_member_in_different_windows_settle_on_the_same_identity() {
            // The same two devices meet twice; the window's identity differs between the meetings, the stable one does not.
            let first = run_windows((TestMeet::new(&[2], W), 0x11, 0xa1), (TestMeet::new(&[2], W), 0x22, 0xb2), TestMeet::code_of(2, W));
            let later = run_windows((TestMeet::new(&[2], W + 1), 0x11, 0xa3), (TestMeet::new(&[2], W + 1), 0x22, 0xb4), TestMeet::code_of(2, W + 1));
            let (HandshakeOutcome::Settled(a1), HandshakeOutcome::Settled(b1)) = (first.0, first.1) else { panic!("first") };
            let (HandshakeOutcome::Settled(a2), HandshakeOutcome::Settled(b2)) = (later.0, later.1) else { panic!("later") };
            assert_eq!(a1.identity, a2.identity, "the policy sees one peer, so the second link is a duplicate");
            assert_eq!(b1.identity, b2.identity);
        }

        #[test]
        fn a_stranger_that_copied_a_code_gets_no_stable_identity() {
            // The stranger dials with a copied code but cannot make the proof; the member sends nothing but the answer.
            let member = TestMeet::new(&[2], W);
            let code = TestMeet::code_of(2, W);
            let (d, l, seen) = run_windows((TestMeet::new(&[77], W), 0x55, 0xa5), (member, 0x22, 0xb2), code);
            assert!(matches!(d, HandshakeOutcome::Aborted(_)), "{d:?}");
            assert!(matches!(l, HandshakeOutcome::Aborted(_) | HandshakeOutcome::Pending), "{l:?}");
            assert!(!seen.iter().any(|m| matches!(m, Control::Meet(MeetControl::Id { .. }) | Control::Welcome { .. })));
        }
    }

    // cache: group-only-links (step 5, the Nearby invite exception)
    mod nearby {
        use super::super::super::handshake::{
            AndroidHost, BlueZHost, CloseReason, Control, Endpoint, Handshake, HandshakeOutcome, HandshakeReaction, HandshakeRole,
            LinkCapabilities, LocalPeer, MeetControl,
        };
        use super::super::super::identity::BleIdentity;
        use super::super::test_support::*;
        use super::super::*;
        use crate::interfaces::DiscoveryGroupSet;

        const W: u64 = 2000;

        fn local(identity: u8, endpoint: Endpoint) -> LocalPeer {
            LocalPeer {
                identity: BleIdentity::new([identity; 16]),
                endpoint,
                capabilities: LinkCapabilities { l2cap: None, link_mtu: 247 },
                discovery_groups: DiscoveryGroupSet::reticulum().hashes(),
            }
        }

        fn feed(h: &mut Handshake, l: LocalPeer, msg: Control) -> (Vec<Control>, HandshakeOutcome) {
            let HandshakeReaction { reply, outcome } = h.absorb(l, msg);
            let mut out: Vec<Control> = reply.into_iter().collect();
            out.extend(h.take_queued());
            (out, outcome)
        }

        fn shown(marker: NearbyMarker) -> MeetSighting {
            MeetSighting {
                service_uuids: vec![NEARBY_UUID],
                manufacturer_data: vec![(0xffff, [&[MEET_NEARBY_VERSION][..], &marker[..]].concat())],
            }
        }

        /// A whole Nearby handshake (the dialer sent in `to_listener`), returning how each side ended, every message seen and the guards.
        fn run(
            dialer: Arc<TestMeet>,
            listener: Arc<TestMeet>,
        ) -> (HandshakeOutcome, HandshakeOutcome, Vec<Control>, Option<NearbyGuard>, Option<NearbyGuard>) {
            let (dl, ll) = (local(0x11, Endpoint::BlueZ(BlueZHost::Linux)), local(0x22, Endpoint::Android(AndroidHost::Android)));
            let (mut d, opening) = Handshake::begin_nearby(HandshakeRole::Dialer, dl, None, dialer);
            let (mut l, silent) = Handshake::begin_meet(HandshakeRole::Listener, ll, None, listener, None);
            assert!(silent.is_none());
            let mut to_listener = vec![opening.unwrap()];
            let mut to_dialer: Vec<Control> = vec![];
            let (mut d_out, mut l_out) = (HandshakeOutcome::Pending, HandshakeOutcome::Pending);
            let mut seen = Vec::new();
            for _ in 0..8 {
                for msg in std::mem::take(&mut to_listener) {
                    seen.push(msg);
                    let (back, outcome) = feed(&mut l, ll, msg);
                    to_dialer.extend(back);
                    if outcome != HandshakeOutcome::Pending {
                        l_out = outcome;
                    }
                }
                for msg in std::mem::take(&mut to_dialer) {
                    seen.push(msg);
                    let (back, outcome) = feed(&mut d, dl, msg);
                    to_listener.extend(back);
                    if outcome != HandshakeOutcome::Pending {
                        d_out = outcome;
                    }
                }
                if to_listener.is_empty() && to_dialer.is_empty() {
                    break;
                }
            }
            (d_out, l_out, seen, d.take_nearby_guard(), l.take_nearby_guard())
        }

        #[test]
        fn with_no_circles_the_nearby_advert_is_the_main_advert_and_there_is_no_scan_response() {
            let meet = TestMeet::with_nearby(&[], W, [1, 2, 3, 4]);
            let advert = meet.advertised().expect("a nearby-only advert");
            assert!(advert.nearby_only());
            let mut buf = [0u8; 31];
            let n = encode_meet_advertisement(&mut buf, &advert).unwrap();
            let mut uuid = NEARBY_UUID;
            uuid.reverse();
            let mut want = vec![2, 0x01, 0x06, 17, 0x07];
            want.extend_from_slice(&uuid);
            want.extend_from_slice(&[8, 0xff, 0xff, 0xff, MEET_NEARBY_VERSION, 1, 2, 3, 4]);
            assert_eq!(&buf[..n], &want[..]);
            assert_eq!(n, 30);
            assert_eq!(encode_meet_scan_response(&mut buf, &advert), Some(0));
            // Page closed: nothing at all.
            *meet.nearby.lock().unwrap() = None;
            assert!(meet.advertised().is_none());
        }

        #[test]
        fn with_circles_the_nearby_advert_is_the_scan_response_and_the_codes_stay_in_the_main_advert() {
            let meet = TestMeet::with_nearby(&[1, 2, 3], W, [9, 8, 7, 6]);
            let advert = meet.advertised().unwrap();
            assert!(!advert.nearby_only());
            let mut buf = [0u8; 31];
            let n = encode_meet_advertisement(&mut buf, &advert).unwrap();
            assert_eq!(n, 30, "the main advert is the circle advert, unchanged");
            assert_eq!(&buf[n - 5..n - 4], &[MEET_ADVERT_VERSION][..]);
            let n = encode_meet_scan_response(&mut buf, &advert).unwrap();
            let mut uuid = NEARBY_UUID;
            uuid.reverse();
            let mut want = vec![17, 0x07];
            want.extend_from_slice(&uuid);
            want.extend_from_slice(&[8, 0xff, 0xff, 0xff, MEET_NEARBY_VERSION, 9, 8, 7, 6]);
            assert_eq!((n, &buf[..n]), (27, &want[..]));
            // Without the page, the scan response is the code list again.
            *meet.nearby.lock().unwrap() = None;
            let n = encode_meet_scan_response(&mut buf, &meet.advertised().unwrap()).unwrap();
            assert_eq!(&buf[..5], &[(1 + 3 + 12) as u8, 0xff, 0xff, 0xff, MEET_ADVERT_VERSION]);
            assert_eq!(n, 2 + 3 + 12);
        }

        #[test]
        fn a_sighting_shows_a_nearby_marker_only_with_both_the_uuid_and_the_record() {
            let m = [4, 3, 2, 1];
            assert_eq!(sighting_nearby_marker(&NEARBY_UUID, &shown(m)), Some(m));
            let mut no_uuid = shown(m);
            no_uuid.service_uuids.clear();
            assert_eq!(sighting_nearby_marker(&NEARBY_UUID, &no_uuid), None);
            let mut no_record = shown(m);
            no_record.manufacturer_data.clear();
            assert_eq!(sighting_nearby_marker(&NEARBY_UUID, &no_record), None);
            let mut other_version = shown(m);
            other_version.manufacturer_data = vec![(0xffff, [&[MEET_ADVERT_VERSION][..], &m[..]].concat())];
            assert_eq!(sighting_nearby_marker(&NEARBY_UUID, &other_version), None);
            let mut short = shown(m);
            short.manufacturer_data = vec![(0xffff, vec![MEET_NEARBY_VERSION, 1, 2])];
            assert_eq!(sighting_nearby_marker(&NEARBY_UUID, &short), None);
            // A Nearby advert is not a circle code: the circle rule never admits it.
            let meet = TestMeet::new(&[1], W);
            assert_eq!(admit_sighting(&*meet, &shown(m)), None);
        }

        #[test]
        fn only_the_lower_marker_dials_and_only_while_both_pages_are_open() {
            let low = TestMeet::with_nearby(&[], W, [1, 0, 0, 0]);
            let high = TestMeet::with_nearby(&[], W, [2, 0, 0, 0]);
            let closed = TestMeet::new(&[], W);
            assert!(sighting_dialable(&*low, &shown([2, 0, 0, 0])));
            assert!(!sighting_dialable(&*high, &shown([1, 0, 0, 0])), "the higher marker waits to be dialled");
            assert!(!sighting_dialable(&*low, &shown([1, 0, 0, 0])), "equal markers: nobody dials");
            assert!(!sighting_dialable(&*closed, &shown([2, 0, 0, 0])), "our page is closed");
            assert!(!sighting_dialable(&*low, &MeetSighting::default()), "a device that does not show Nearby is not dialled");
            // While a stranger link holds the slot, no second one is dialled.
            let _held = low.nearby_claim().unwrap();
            assert!(!sighting_dialable(&*low, &shown([2, 0, 0, 0])));
        }

        #[test]
        fn two_open_pages_link_with_no_proof_and_no_stable_identity() {
            let (a, b) = (TestMeet::with_nearby(&[], W, [1, 0, 0, 0]), TestMeet::with_nearby(&[], W, [2, 0, 0, 0]));
            let (d, l, seen, dg, lg) = run(a.clone(), b.clone());
            let (HandshakeOutcome::Settled(at_d), HandshakeOutcome::Settled(at_l)) = (d, l) else { panic!("did not link: {d:?} {l:?}") };
            // Each knows the other only by the identity in its greeting (here the one `local` gave the greeting); no stable identity went.
            assert_eq!(at_d.identity, BleIdentity::new([0x22; 16]));
            assert_eq!(at_l.identity, BleIdentity::new([0x11; 16]));
            assert!(seen.iter().all(|m| !matches!(
                m,
                Control::Meet(MeetControl::Offer { .. } | MeetControl::Answer { .. } | MeetControl::Confirm { .. } | MeetControl::Id { .. })
            )), "no circle proof, no masked stable identity: {seen:?}");
            assert!(matches!(seen[0], Control::Meet(MeetControl::Nearby { marker: [1, 0, 0, 0] })));
            assert!(matches!(seen[1], Control::Meet(MeetControl::Nearby { marker: [2, 0, 0, 0] })));
            // Both ends hold the slot while the link lasts.
            let (dg, lg) = (dg.expect("dialer holds the slot"), lg.expect("listener holds the slot"));
            assert!(a.nearby_claim().is_none() && b.nearby_claim().is_none());
            let (dw, lw) = (dg.watch(), lg.watch());
            assert!(dw.keep() && lw.keep());
            // The page closing ends the link's right to stay, and dropping the guard frees the slot.
            *a.nearby.lock().unwrap() = None;
            assert!(!dw.keep());
            assert!(lw.keep(), "the other end's page is still open");
            drop((dg, lg));
            assert!(dw.gone() && lw.gone());
            assert!(b.nearby_claim().is_some(), "the slot is free again");
        }

        #[test]
        fn a_second_stranger_is_refused_while_one_is_linked() {
            let a = TestMeet::with_nearby(&[], W, [1, 0, 0, 0]);
            let b = TestMeet::with_nearby(&[], W, [2, 0, 0, 0]);
            let (d, l, _, dg, lg) = run(a.clone(), b.clone());
            assert!(matches!((d, l), (HandshakeOutcome::Settled(_), HandshakeOutcome::Settled(_))));
            let _held = (dg, lg);
            // A third device offers to link with B: B's slot is taken, so B closes the link at once.
            let ll = local(0x22, Endpoint::Android(AndroidHost::Android));
            let (mut again, _) = Handshake::begin_meet(HandshakeRole::Listener, ll, None, b, None);
            let (back, outcome) = feed(&mut again, ll, Control::Meet(MeetControl::Nearby { marker: [3, 0, 0, 0] }));
            assert_eq!(back, vec![Control::Close { reason: CloseReason::Incompatible }]);
            assert_eq!(outcome, HandshakeOutcome::Aborted(CloseReason::Incompatible));
            // And A, as a dialer, cannot take a second slot: it opens with a close.
            let (_, opening) = Handshake::begin_nearby(HandshakeRole::Dialer, local(0x11, Endpoint::BlueZ(BlueZHost::Linux)), None, a);
            assert_eq!(opening, Some(Control::Close { reason: CloseReason::Incompatible }));
        }

        #[test]
        fn a_closed_page_refuses_the_nearby_message_and_a_circle_member_is_not_affected() {
            let closed = TestMeet::new(&[1], W);
            let ll = local(0x22, Endpoint::Android(AndroidHost::Android));
            let (mut l, _) = Handshake::begin_meet(HandshakeRole::Listener, ll, None, closed, None);
            let (back, outcome) = feed(&mut l, ll, Control::Meet(MeetControl::Nearby { marker: [3, 0, 0, 0] }));
            assert_eq!(back, vec![Control::Close { reason: CloseReason::Incompatible }]);
            assert_eq!(outcome, HandshakeOutcome::Aborted(CloseReason::Incompatible));
            // A page open with circles still lets a circle member in by its proof.
            let page = TestMeet::with_nearby(&[2], W, [1, 0, 0, 0]);
            let dl = local(0x11, Endpoint::BlueZ(BlueZHost::Linux));
            let (_dialer, opening) = Handshake::begin_meet(HandshakeRole::Dialer, dl, None, TestMeet::new(&[2], W), Some(TestMeet::code_of(2, W)));
            let (mut l, _) = Handshake::begin_meet(HandshakeRole::Listener, ll, None, page, None);
            let (back, _) = feed(&mut l, ll, opening.unwrap());
            assert!(matches!(back[..], [Control::Meet(MeetControl::Answer { .. })]));
        }
    }

    #[test]
    fn the_handle_enforces_only_once_set() {
        let handle = MeetHandle::new();
        assert!(handle.get().is_none());
        let clone = handle.clone();
        handle.set(TestMeet::new(&[], W));
        assert!(clone.get().is_some_and(|m| m.advertised().is_none()), "no circles: nothing is advertised");
    }
}
