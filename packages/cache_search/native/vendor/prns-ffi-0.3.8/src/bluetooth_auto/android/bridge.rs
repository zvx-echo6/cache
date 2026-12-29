use portable_atomic::AtomicU64;
use std::collections::{HashMap, HashSet, VecDeque}; // cache: group-only-links (HashSet)
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, Weak};
use std::time::Duration;

use tokio::sync::mpsc::{channel, Receiver, Sender};
use tokio::sync::Notify;

use prns_core::interfaces::bluetooth_auto::{AdvertisingMode, RadioMode, ScanningMode};
use prns_core::interfaces::bluetooth_auto::{BleAddress, BleIdentity, PeerProtocol};

use prns_core::interfaces::bluetooth_auto::{admit_sighting, MeetHandle}; // cache: group-only-links

use super::meet::{encode_advert_blob, parse_scan_record, ADVERT_BLOB_MAX}; // cache: group-only-links
use super::outbound::{BoundedByteQueue, BoundedMessageQueue};
use super::{RADIO_ADVERTISING, RADIO_ENABLED, RADIO_SCANNING};

#[cfg(feature="cache-diagnostics")]
static DIAGNOSTIC_OBJECTS:AtomicU64=AtomicU64::new(0);
#[cfg(feature="cache-diagnostics")]
fn diagnostic_object()->u64 {
    DIAGNOSTIC_OBJECTS.fetch_update(Ordering::AcqRel,Ordering::Relaxed,|n|(n<((1u64<<53)-1)).then_some(n+1)).ok().map(|n|n+1).unwrap_or(0)
}

const CONTROL_IN_DEPTH: usize = 8;
const DATA_IN_DEPTH: usize = 16;
const OUTBOUND_BYTE_CAP: usize = 8 * prns_core::interfaces::bluetooth_auto::BLE_HW_MTU;
const OUTBOUND_FRAME_DEPTH: usize = 16;
pub(super) const PEER_CAPACITY: usize = 7;
const LIFECYCLE_EVENT_DEPTH: usize = 3 * PEER_CAPACITY;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum AndroidBleIngressAdmission {
    Accepted,
    Full,
    Closed,
}

pub(super) struct LinkSignal {
    pub(super) is_up: AtomicBool,
    /// The ATT MTU the platform negotiated for this link (0 until it reports one); sizes GATT fragments.
    pub(super) gatt_mtu: AtomicUsize,
    notify: Notify,
}

#[derive(Default)]
pub(super) struct WorkSignal {
    generation: Mutex<u64>,
    ready: Condvar,
}

impl WorkSignal {
    fn generation(&self) -> u64 {
        self.generation.lock().map(|value| *value).unwrap_or(0)
    }

    pub(super) fn wake(&self) {
        if let Ok(mut generation) = self.generation.lock() {
            *generation = generation.wrapping_add(1);
            self.ready.notify_all();
        }
    }

    fn wait(&self, observed: u64, timeout: Option<Duration>) -> u64 {
        let Ok(mut generation) = self.generation.lock() else {
            return observed.wrapping_add(1);
        };
        if let Some(timeout) = timeout {
            if *generation == observed {
                let Ok((next, _)) = self.ready.wait_timeout(generation, timeout) else {
                    return observed.wrapping_add(1);
                };
                generation = next;
            }
        } else {
            while *generation == observed {
                let Ok(next) = self.ready.wait(generation) else {
                    return observed.wrapping_add(1);
                };
                generation = next;
            }
        }
        *generation
    }
}

pub(super) struct Endpoints {
    address: BleAddress,
    incarnation: Arc<()>,
    control_in_tx: Sender<Vec<u8>>,
    l2cap_in_tx: Sender<Vec<u8>>,
    data_in_tx: Sender<Vec<u8>>,
    pub(super) control_out: Arc<BoundedMessageQueue>,
    l2cap_out: Arc<BoundedByteQueue>,
    pub(super) data_out: Arc<BoundedMessageQueue>,
    l2cap_up: Arc<LinkSignal>,
}

impl Endpoints {
    fn close(&self) {
        self.control_out.close();
        self.l2cap_out.close();
        self.data_out.close();
    }
}

pub(super) enum LinkRecord {
    Active(Endpoints),
    Closing { address: BleAddress, incarnation: Arc<()> },
}

impl LinkRecord {
    fn address(&self) -> BleAddress {
        match self {
            Self::Active(endpoints) => endpoints.address,
            Self::Closing { address, .. } => *address,
        }
    }

    fn incarnation(&self) -> &Arc<()> {
        match self {
            Self::Active(endpoints) => &endpoints.incarnation,
            Self::Closing { incarnation, .. } => incarnation,
        }
    }

    pub(super) fn active(&self) -> Option<&Endpoints> {
        match self {
            Self::Active(endpoints) => Some(endpoints),
            Self::Closing { .. } => None,
        }
    }

    fn request_close(&mut self) -> bool {
        let Self::Active(endpoints) = self else {
            return false;
        };
        let address = endpoints.address;
        let incarnation = Arc::clone(&endpoints.incarnation);
        let previous = core::mem::replace(self, Self::Closing { address, incarnation });
        if let Self::Active(endpoints) = previous {
            endpoints.close();
        }
        true
    }

    fn close(self) {
        if let Self::Active(endpoints) = self {
            endpoints.close();
        }
    }
}

/// A physical connection's ownership survives negotiation into both data halves.
/// Neither a duplicate address nor a reused connection ID names this incarnation.
pub(super) struct LinkCloseGuard {
    #[cfg(feature="cache-diagnostics")]
    pub(super) diagnostic_object: u64,
    shared: Weak<Shared>,
    conn_id: u32,
    incarnation: Arc<()>,
}

impl LinkCloseGuard {
    pub(super) fn new(shared: &Arc<Shared>, conn_id: u32, incarnation: Arc<()>) -> Self {
        Self {
            #[cfg(feature="cache-diagnostics")]
            diagnostic_object: diagnostic_object(),
            shared: Arc::downgrade(shared), conn_id, incarnation
        }
    }
}

impl Drop for LinkCloseGuard {
    fn drop(&mut self) {
        if let Some(shared) = self.shared.upgrade() {
            if !shared.close_incarnation(self.conn_id, &self.incarnation) {
                crate::diagnostic_log::error!("bluetooth: could not queue Android physical close");
            }
        }
    }
}

#[derive(Default)]
pub(super) struct CloseRequests {
    pending: VecDeque<u32>,
}

impl CloseRequests {
    fn enqueue(&mut self, conn_id: u32) -> bool {
        if self.pending.contains(&conn_id) {
            return true;
        }
        if self.pending.len() >= PEER_CAPACITY {
            return false;
        }
        self.pending.push_back(conn_id);
        true
    }

    fn remove(&mut self, conn_id: u32) {
        self.pending.retain(|pending| *pending != conn_id);
    }

    fn next(&mut self) -> Option<u32> {
        self.pending.pop_front()
    }

    fn clear(&mut self) {
        self.pending.clear();
    }

    #[cfg(test)]
    pub(super) fn len(&self) -> usize {
        self.pending.len()
    }

    #[cfg(test)]
    pub(super) fn is_empty(&self) -> bool {
        self.pending.is_empty()
    }
}

pub(super) struct PendingLink {
    pub(super) conn_id: u32,
    pub(super) incarnation: Arc<()>,
    pub(super) address: BleAddress,
    pub(super) rssi: Option<i8>,
    pub(super) dialed: bool,
    pub(super) meet_code: Option<[u8; 4]>, // cache: group-only-links
    pub(super) meet_nearby: bool, // cache: group-only-links
    pub(super) peer_protocol: PeerProtocol,
    pub(super) peer_identity: Option<BleIdentity>,
    pub(super) control_in: Receiver<Vec<u8>>,
    pub(super) l2cap_in: Receiver<Vec<u8>>,
    pub(super) data_in: Receiver<Vec<u8>>,
    pub(super) control_out: Arc<BoundedMessageQueue>,
    pub(super) l2cap_out: Arc<BoundedByteQueue>,
    pub(super) data_out: Arc<BoundedMessageQueue>,
    pub(super) l2cap_up: Arc<LinkSignal>,
    pub(super) l2cap_opens: Arc<Mutex<VecDeque<(u32, u16)>>>,
    pub(super) work: Arc<WorkSignal>,
}

pub(super) enum Event {
    Sighting {
        address: BleAddress,
        rssi: Option<i8>,
    },
    Link(PendingLink),
    DialFailed {
        address: BleAddress,
    },
}

#[derive(Clone, Copy, Default)]
struct RadioState {
    retired: bool,
    enabled: bool,
    advertising: bool,
    scanning: bool,
}

impl RadioState {
    fn bits(self) -> u32 {
        if !self.enabled {
            return 0;
        }
        RADIO_ENABLED
            | if self.advertising {
                RADIO_ADVERTISING
            } else {
                0
            }
            | if self.scanning { RADIO_SCANNING } else { 0 }
    }
}

pub(super) struct Shared {
    #[cfg(feature="cache-diagnostics")]
    diagnostic_object: u64,
    hooks:Arc<crate::bluetooth_auto::connector::NativeHooks>,
    radio: Mutex<RadioState>,
    local_identity: Mutex<Option<[u8; 16]>>,
    pub(super) psm: Mutex<Option<u16>>,
    psm_ready: Notify,
    pub(super) links: Mutex<HashMap<u32, LinkRecord>>,
    pub(super) events: Mutex<VecDeque<Event>>,
    pub(super) events_ready: Notify,
    pub(super) dial_requests: Mutex<VecDeque<[u8; 6]>>,
    pub(super) close_requests: Mutex<CloseRequests>,
    pub(super) l2cap_opens: Arc<Mutex<VecDeque<(u32, u16)>>>,
    work: Arc<WorkSignal>,
    ingress_pressure_events: AtomicU64,
    /// cache: group-only-links. The circles of this device (set by the application), the fixed prefix of a circle UUID (for the scan
    /// filter) and the code each admitted address showed, kept for the greeting of a dial.
    meet: Mutex<Option<MeetHandle>>,
    circle_uuid_prefix: Mutex<[u8; 12]>,
    meet_seen: Mutex<HashMap<[u8; 6], [u8; 4]>>,
    /// cache: group-only-links. The addresses admitted by the Nearby exception alone (no circle code).
    nearby_seen: Mutex<HashSet<[u8; 6]>>,
}

/// cache: group-only-links. The most addresses whose code is remembered; a full table is cleared, and a device that is still in range
/// shows its code again at its next sighting.
const MEET_SEEN_CAP: usize = 64;

impl Shared {
    fn close_incarnation(&self, conn_id: u32, incarnation: &Arc<()>) -> bool {
        let Ok(mut links) = self.links.lock() else { return false };
        let Some(link) = links.get_mut(&conn_id) else { return true };
        if !Arc::ptr_eq(link.incarnation(), incarnation) || !matches!(link, LinkRecord::Active(_)) {
            #[cfg(feature="cache-diagnostics")]
            tracing::info!(target:"cache::diagnostics",operationCode=7u64,phaseCode=6u64,outcomeCode=7u64,reasonCode=6u64,resultApplied=false);
            return true;
        }
        let Ok(mut requests) = self.close_requests.lock() else { return false };
        if !requests.enqueue(conn_id) {
            return false;
        }
        let queued = link.request_close();
        #[cfg(feature="cache-diagnostics")]
        tracing::info!(target:"cache::diagnostics",operationCode=7u64,phaseCode=2u64,outcomeCode=0u64,reasonCode=0u64,resultApplied=queued);
        drop(requests);
        drop(links);
        if queued {
            self.work.wake();
        }
        true
    }
}

pub struct AndroidBleBridge {
    pub(super) shared: Arc<Shared>,
}

impl Clone for AndroidBleBridge {
    fn clone(&self) -> Self {
        Self {
            shared: Arc::clone(&self.shared),
        }
    }
}

impl AndroidBleBridge {
    #[must_use]
    pub fn new() -> Self {
        Self {
            shared: Arc::new(Shared {
                #[cfg(feature="cache-diagnostics")]
                diagnostic_object: diagnostic_object(),
                hooks:Arc::default(),
                radio: Mutex::new(RadioState::default()),
                local_identity: Mutex::new(None),
                psm: Mutex::new(None),
                psm_ready: Notify::new(),
                links: Mutex::new(HashMap::new()),
                events: Mutex::new(VecDeque::new()),
                events_ready: Notify::new(),
                dial_requests: Mutex::new(VecDeque::new()),
                close_requests: Mutex::new(CloseRequests::default()),
                l2cap_opens: Arc::new(Mutex::new(VecDeque::new())),
                work: Arc::new(WorkSignal::default()),
                ingress_pressure_events: AtomicU64::new(0),
                meet: Mutex::new(None),                    // cache: group-only-links
                circle_uuid_prefix: Mutex::new([0; 12]),   // cache: group-only-links
                meet_seen: Mutex::new(HashMap::new()),     // cache: group-only-links
                nearby_seen: Mutex::new(HashSet::new()),   // cache: group-only-links
            }),
        }
    }

    pub fn set_connector_observer(&self,observer:crate::bluetooth_auto::connector::Observer){self.shared.hooks.set_observer(observer);}
    pub fn set_local_identity(&self, identity: BleIdentity) {
        if let Ok(mut slot) = self.shared.local_identity.lock() {
            *slot = Some(*identity.as_bytes());
        }
    }

    pub fn local_identity(&self, out: &mut [u8]) -> usize {
        if out.len() < 16 {
            return 0;
        }
        let identity = self
            .shared
            .local_identity
            .lock()
            .ok()
            .and_then(|slot| *slot);
        // cache: group-only-links. With circles set, the identity a GATT client can read is this window's rotating one, never the
        // stable one.
        let identity = match self.shared.meet.lock().ok().and_then(|slot| slot.as_ref().and_then(MeetHandle::get)) {
            Some(meet) => Some(meet.identity()),
            None => identity,
        };
        let Some(identity) = identity else {
            return 0;
        };
        out[..16].copy_from_slice(&identity);
        16
    }

    pub fn set_radio_mode(&self, mode: RadioMode) {
        self.update_radio_mode(mode, false);
    }

    /// Permanently close this exact bridge incarnation. A queued supervisor
    /// startup must never turn it back on after its session has been dropped.
    pub fn retire(&self) {
        self.update_radio_mode(RadioMode::Off, true);
    }

    fn update_radio_mode(&self, mode: RadioMode, retiring: bool) {
        let observed = std::time::Instant::now();
        let enabled = mode.is_on();
        let changed = {
            let Ok(mut radio) = self.shared.radio.lock() else { return; };
            if radio.retired { return; }
            radio.retired = retiring;
            let changed = radio.enabled != enabled;
            radio.enabled = enabled;
            if !enabled {
                radio.advertising = false;
                radio.scanning = false;
            }
            changed
        };
        #[cfg(feature="cache-diagnostics")]
        tracing::info!(target:"cache::diagnostics",objectKindCode=4u64,objectGeneration=self.shared.diagnostic_object,operationCode=1u64,phaseCode=5u64,outcomeCode=0u64,reasonCode=if mode.is_on(){0u64}else{11u64},radioEnabled=enabled);
        if !enabled {
            self.clear_radio_state();
        }
        self.shared.work.wake();
        if changed { self.shared.hooks.changed(observed); }
    }

    pub fn set_advertising(&self, mode: AdvertisingMode) {
        if let Ok(mut radio) = self.shared.radio.lock() {
            if radio.retired { return; }
            radio.advertising = mode.is_on();
        }
        self.shared.work.wake();
    }

    pub fn set_scanning(&self, mode: ScanningMode) {
        if let Ok(mut radio) = self.shared.radio.lock() {
            if radio.retired { return; }
            radio.scanning = mode.is_on();
        }
        self.shared.work.wake();
    }

    pub fn radio_state(&self) -> u32 {
        self.shared
            .radio
            .lock()
            .map(|state| state.bits())
            .unwrap_or(0)
    }

    pub fn work_generation(&self) -> u64 {
        self.shared.work.generation()
    }

    pub fn wait_for_work(&self, observed: u64, timeout_millis: u64) -> u64 {
        let timeout = (timeout_millis != 0).then(|| Duration::from_millis(timeout_millis));
        self.shared.work.wait(observed, timeout)
    }

    pub fn wake_work(&self) {
        self.shared.work.wake();
    }

    fn clear_radio_state(&self) {
        if let Ok(mut slot) = self.shared.psm.lock() {
            *slot = None;
        }
        if let Ok(mut links) = self.shared.links.lock() {
            links.drain().for_each(|(_, link)| link.close());
        }
        if let Ok(mut events) = self.shared.events.lock() {
            events.clear();
        }
        if let Ok(mut requests) = self.shared.dial_requests.lock() {
            requests.clear();
        }
        if let Ok(mut requests) = self.shared.close_requests.lock() {
            requests.clear();
        }
        if let Ok(mut opens) = self.shared.l2cap_opens.lock() {
            opens.clear();
        }
    }

    pub fn set_psm(&self, psm: u16) {
        if let Ok(mut slot) = self.shared.psm.lock() {
            *slot = Some(psm);
        }
        self.shared.psm_ready.notify_one();
    }

    pub async fn await_psm(&self) -> u16 {
        loop {
            if let Ok(slot) = self.shared.psm.lock() {
                if let Some(psm) = *slot {
                    return psm;
                }
            }
            self.shared.psm_ready.notified().await;
        }
    }

    pub fn sighting(&self, address: [u8; 6], rssi: Option<i8>) {
        if let Ok(mut events) = self.shared.events.lock() {
            let address = BleAddress::new(address);
            if let Some(Event::Sighting {
                rssi: existing_rssi,
                ..
            }) = events.iter_mut().find(|event| {
                matches!(event, Event::Sighting { address: existing, .. } if *existing == address)
            }) {
                *existing_rssi = rssi;
                return;
            }
            if events.len() >= LIFECYCLE_EVENT_DEPTH {
                return;
            }
            events.push_back(Event::Sighting { address, rssi });
        }
        self.shared.events_ready.notify_one();
    }

    /// cache: group-only-links. Sets the circles. From now on a scan result is dialled only when its record shows a code of one of
    /// them ([`Self::sighting_record`]), and the advert is built from them ([`Self::advertisement`]).
    pub fn set_meet_handle(&self, handle: MeetHandle) {
        if let Ok(mut slot) = self.shared.meet.lock() {
            *slot = Some(handle);
        }
        self.shared.work.wake();
    }

    /// cache: group-only-links. Sets the fixed prefix of a circle UUID, which the platform scan filter matches on.
    pub fn set_circle_uuid_prefix(&self, prefix: [u8; 12]) {
        if let Ok(mut slot) = self.shared.circle_uuid_prefix.lock() {
            *slot = prefix;
        }
    }

    /// cache: group-only-links. Writes the 12-byte circle UUID prefix to `out` and returns 12 (0 when `out` is too small).
    pub fn circle_uuid_prefix(&self, out: &mut [u8]) -> usize {
        let Some(slot) = out.get_mut(..12) else {
            return 0;
        };
        match self.shared.circle_uuid_prefix.lock() {
            Ok(prefix) => {
                slot.copy_from_slice(&*prefix);
                12
            }
            Err(_) => 0,
        }
    }

    /// cache: group-only-links. The advert of this window, for the platform to advertise: written to `out` in the layout of
    /// `meet::encode_advert_blob`, and its length returned. 0 means advertise nothing (no circles, or none set yet). The platform asks
    /// again about once a second, so a window that turns or a change of circles shows at its next ask.
    pub fn advertisement(&self, out: &mut [u8]) -> usize {
        let meet = self.shared.meet.lock().ok().and_then(|slot| slot.as_ref().and_then(MeetHandle::get));
        let Some(advert) = meet.and_then(|meet| meet.advertised()) else {
            return 0;
        };
        let mut blob = [0u8; ADVERT_BLOB_MAX];
        let len = encode_advert_blob(&advert, &mut blob);
        match out.get_mut(..len) {
            Some(slot) => {
                slot.copy_from_slice(&blob[..len]);
                len
            }
            None => 0,
        }
    }

    /// cache: group-only-links. A scan result with its raw scan record (the main advert and, when the stack merged it, the scan
    /// response). The sighting is queued, and its code kept for the greeting, only when the record shows a code of one of our circles;
    /// otherwise it is dropped and never dialled. With no circles set, nothing is queued. Returns whether it was queued.
    ///
    /// Step 5: `address_wins` is the platform's address tie-break (only one end of a pair dials). A circle-admitted sighting is queued
    /// only when it holds; a Nearby exception sighting (no code, the Nearby UUID and a marker, our page open, our marker the lower)
    /// ignores it, because the markers decide who dials.
    pub fn sighting_record(&self, address: [u8; 6], rssi: Option<i8>, record: &[u8], address_wins: bool) -> bool {
        let meet = self.shared.meet.lock().ok().and_then(|slot| slot.as_ref().and_then(MeetHandle::get));
        let Some(meet) = meet else {
            return false;
        };
        let sighting = parse_scan_record(record);
        let admitted = admit_sighting(&*meet, &sighting);
        let nearby = admitted.is_none() && meet.nearby_exception(&sighting);
        if let Ok(mut set) = self.shared.nearby_seen.lock() {
            if nearby {
                if set.len() >= MEET_SEEN_CAP {
                    set.clear();
                }
                set.insert(address);
            } else {
                set.remove(&address);
            }
        }
        if let Ok(mut seen) = self.shared.meet_seen.lock() {
            match admitted {
                Some(code) => {
                    if seen.len() >= MEET_SEEN_CAP && !seen.contains_key(&address) {
                        seen.clear();
                    }
                    seen.insert(address, code);
                }
                None => {
                    seen.remove(&address);
                }
            }
        }
        if admitted.is_none() && !nearby {
            return false;
        }
        if admitted.is_some() && !address_wins {
            return false;
        }
        self.sighting(address, rssi);
        true
    }

    pub fn dial_failed(&self, address: [u8; 6]) -> bool {
        if let Ok(mut events) = self.shared.events.lock() {
            let address = BleAddress::new(address);
            if events.iter().any(
                |event| matches!(event, Event::DialFailed { address: existing } if *existing == address),
            ) {
                return true;
            }
            if events.len() >= LIFECYCLE_EVENT_DEPTH && !remove_oldest_sighting(&mut events) {
                return false;
            }
            events.push_back(Event::DialFailed { address });
        } else {
            return false;
        }
        self.shared.events_ready.notify_one();
        true
    }

    pub fn link_up(&self, conn_id: u32, address: [u8; 6], rssi: Option<i8>, dialed: bool) -> bool {
        self.link_up_with_protocol(conn_id, address, rssi, dialed, PeerProtocol::Native, None)
    }

    pub fn columba_link_up(
        &self,
        conn_id: u32,
        address: [u8; 6],
        rssi: Option<i8>,
        dialed: bool,
        peer_identity: [u8; 16],
    ) -> bool {
        self.link_up_with_protocol(
            conn_id,
            address,
            rssi,
            dialed,
            PeerProtocol::Columba,
            Some(peer_identity),
        )
    }

    #[cfg_attr(feature="cache-diagnostics",tracing::instrument(target="cache::diagnostics",name="android_link_admission",skip_all,fields(operationCode=3u64,objectKindCode=4u64,objectGeneration=self.shared.diagnostic_object)))]
    fn link_up_with_protocol(
        &self,
        conn_id: u32,
        address: [u8; 6],
        rssi: Option<i8>,
        dialed: bool,
        peer_protocol: PeerProtocol,
        peer_identity: Option<[u8; 16]>,
    ) -> bool {
        let observed=std::time::Instant::now();
        let (control_tx, control_rx) = channel::<Vec<u8>>(CONTROL_IN_DEPTH);
        let (l2cap_tx, l2cap_rx) = channel::<Vec<u8>>(DATA_IN_DEPTH);
        let (data_tx, data_rx) = channel::<Vec<u8>>(DATA_IN_DEPTH);
        let control_out = Arc::new(BoundedMessageQueue::with_byte_limit(OUTBOUND_BYTE_CAP));
        let l2cap_out = Arc::new(BoundedByteQueue::new(OUTBOUND_BYTE_CAP));
        let data_out = Arc::new(BoundedMessageQueue::with_count_limit(OUTBOUND_FRAME_DEPTH));
        let l2cap_up = Arc::new(LinkSignal {
            is_up: AtomicBool::new(false),
            gatt_mtu: AtomicUsize::new(0),
            notify: Notify::new(),
        });
        let peer_identity = peer_identity.map(BleIdentity::new);
        let incarnation = Arc::new(());
        if let Ok(mut links) = self.shared.links.lock() {
            if links.len() >= PEER_CAPACITY || links.contains_key(&conn_id) {
                #[cfg(feature="cache-diagnostics")]
                tracing::info!(target:"cache::diagnostics",operationCode=3u64,phaseCode=6u64,outcomeCode=5u64,reasonCode=if links.len()>=PEER_CAPACITY{31u64}else{6u64},dialed=dialed);
                return false;
            }
            let replaced = links.insert(
                conn_id,
                LinkRecord::Active(Endpoints {
                    address: BleAddress::new(address),
                    incarnation: Arc::clone(&incarnation),
                    control_in_tx: control_tx,
                    l2cap_in_tx: l2cap_tx,
                    data_in_tx: data_tx,
                    control_out: Arc::clone(&control_out),
                    l2cap_out: Arc::clone(&l2cap_out),
                    data_out: Arc::clone(&data_out),
                    l2cap_up: Arc::clone(&l2cap_up),
                }),
            );
            debug_assert!(replaced.is_none());
        } else {
            return false;
        }
        if let Ok(mut events) = self.shared.events.lock() {
            if events.len() >= LIFECYCLE_EVENT_DEPTH && !remove_oldest_sighting(&mut events) {
                if let Ok(mut links) = self.shared.links.lock() {
                    if let Some(link) = links.remove(&conn_id) {
                        link.close();
                    }
                }
                return false;
            }
            events.push_back(Event::Link(PendingLink {
                conn_id,
                incarnation,
                address: BleAddress::new(address),
                rssi,
                dialed,
                // cache: group-only-links. A dialled link greets with the code its advert showed.
                meet_code: if dialed {
                    self.shared.meet_seen.lock().ok().and_then(|seen| seen.get(&address).copied())
                } else {
                    None
                },
                meet_nearby: dialed
                    && self.shared.meet_seen.lock().ok().is_some_and(|seen| !seen.contains_key(&address))
                    && self.shared.nearby_seen.lock().ok().is_some_and(|seen| seen.contains(&address)),
                peer_protocol,
                peer_identity,
                control_in: control_rx,
                l2cap_in: l2cap_rx,
                data_in: data_rx,
                control_out,
                l2cap_out,
                data_out,
                l2cap_up,
                l2cap_opens: Arc::clone(&self.shared.l2cap_opens),
                work: Arc::clone(&self.shared.work),
            }));
        } else {
            if let Ok(mut links) = self.shared.links.lock() {
                if let Some(link) = links.remove(&conn_id) {
                    link.close();
                }
            }
            return false;
        }
        self.shared.events_ready.notify_one();
        self.shared.hooks.changed(observed);
        #[cfg(feature="cache-diagnostics")]
        tracing::info!(target:"cache::diagnostics",operationCode=3u64,phaseCode=2u64,outcomeCode=1u64,reasonCode=0u64,dialed=dialed);
        true
    }

    pub fn control_in(&self, conn_id: u32, bytes: &[u8]) -> AndroidBleIngressAdmission {
        if let Ok(links) = self.shared.links.lock() {
            if let Some(ep) = links.get(&conn_id).and_then(LinkRecord::active) {
                return self.try_ingress(&ep.control_in_tx, bytes);
            }
        }
        AndroidBleIngressAdmission::Closed
    }

    pub fn control_out(&self, conn_id: u32, out: &mut [u8]) -> usize {
        match self.out_message_queue(conn_id, |ep| Arc::clone(&ep.control_out)) {
            Some(queue) => queue.peek(out),
            None => 0,
        }
    }

    pub fn commit_control_out(&self, conn_id: u32) -> bool {
        match self.out_message_queue(conn_id, |ep| Arc::clone(&ep.control_out)) {
            Some(queue) => queue.commit(),
            None => false,
        }
    }

    pub fn l2cap_in(&self, conn_id: u32, bytes: &[u8]) -> bool {
        let sender = self.shared.links.lock().ok().and_then(|links| {
            links
                .get(&conn_id)
                .and_then(LinkRecord::active)
                .map(|ep| ep.l2cap_in_tx.clone())
        });
        sender.is_some_and(|sender| sender.blocking_send(bytes.to_vec()).is_ok())
    }

    pub fn l2cap_out(&self, conn_id: u32, out: &mut [u8]) -> usize {
        match self.out_byte_queue(conn_id, |ep| Arc::clone(&ep.l2cap_out)) {
            Some(queue) => queue.drain(out),
            None => 0,
        }
    }

    pub fn data_in(&self, conn_id: u32, bytes: &[u8]) -> AndroidBleIngressAdmission {
        if let Ok(links) = self.shared.links.lock() {
            if let Some(ep) = links.get(&conn_id).and_then(LinkRecord::active) {
                return self.try_ingress(&ep.data_in_tx, bytes);
            }
        }
        AndroidBleIngressAdmission::Closed
    }

    pub fn data_out(&self, conn_id: u32, out: &mut [u8]) -> usize {
        let queue = self.shared.links.lock().ok().and_then(|links| {
            links
                .get(&conn_id)
                .and_then(LinkRecord::active)
                .map(|ep| Arc::clone(&ep.data_out))
        });
        let Some(queue) = queue else {
            return 0;
        };
        queue.peek(out)
    }

    pub fn commit_data_out(&self, conn_id: u32) -> bool {
        let queue = self.shared.links.lock().ok().and_then(|links| {
            links
                .get(&conn_id)
                .and_then(LinkRecord::active)
                .map(|ep| Arc::clone(&ep.data_out))
        });
        match queue {
            Some(queue) => queue.commit(),
            None => false,
        }
    }

    /// The platform negotiated `mtu` as the ATT MTU of this link (Cache: onMtuChanged). Ignored for a link that is not up yet; the
    /// platform layer repeats it once the link is up.
    pub fn set_gatt_mtu(&self, conn_id: u32, mtu: usize) {
        if let Some(signal) = self.out_signal(conn_id) {
            signal.gatt_mtu.store(mtu, Ordering::Release);
        }
    }

    pub fn l2cap_up(&self, conn_id: u32) {
        let signal = self.out_signal(conn_id);
        if let Some(signal) = signal {
            signal.is_up.store(true, Ordering::Release);
            signal.notify.notify_one();
        }
    }

    #[cfg_attr(feature="cache-diagnostics",tracing::instrument(target="cache::diagnostics",name="android_disconnect",skip_all,fields(operationCode=7u64,objectKindCode=4u64,objectGeneration=self.shared.diagnostic_object)))]
    pub fn disconnected(&self, conn_id: u32) {
        let observed=std::time::Instant::now();
        #[cfg(feature="cache-diagnostics")]
        tracing::info!(target:"cache::diagnostics",objectKindCode=4u64,objectGeneration=self.shared.diagnostic_object,operationCode=7u64,phaseCode=6u64,outcomeCode=9u64,reasonCode=53u64);
        let removed = if let Ok(mut links) = self.shared.links.lock() {
            let removed = links.remove(&conn_id);
            if let Ok(mut closes) = self.shared.close_requests.lock() {
                closes.remove(conn_id);
            }
            removed
        } else {
            None
        };
        if let Some(link) = removed {
            link.close();
            self.shared.hooks.changed(observed);
        }
        self.shared.work.wake();
    }

    /// Explicitly close every link at an address. Runtime link cleanup uses its incarnation guard.
    pub fn close_by_address(&self, address: [u8; 6]) -> bool {
        let target = BleAddress::new(address);
        let Ok(mut links) = self.shared.links.lock() else {
            return false;
        };
        let Ok(mut requests) = self.shared.close_requests.lock() else {
            return false;
        };
        let mut queued = false;
        let mut complete = true;
        for (conn_id, link) in links.iter_mut() {
            if link.address() == target && matches!(link, LinkRecord::Active(_)) {
                if requests.enqueue(*conn_id) {
                    queued |= link.request_close();
                } else {
                    complete = false;
                }
            }
        }
        drop(requests);
        drop(links);
        if queued {
            self.shared.work.wake();
        }
        complete
    }

    pub fn next_close(&self) -> Option<u32> {
        self.shared
            .close_requests
            .lock()
            .ok()
            .and_then(|mut requests| requests.next())
    }

    pub fn push_dial(&self, address: [u8; 6]) -> bool {
        if let Ok(mut requests) = self.shared.dial_requests.lock() {
            if requests.contains(&address) {
                return true;
            }
            if requests.len() >= PEER_CAPACITY {
                return false;
            }
            requests.push_back(address);
        } else {
            return false;
        }
        self.shared.work.wake();
        true
    }

    pub fn next_dial(&self, out: &mut [u8]) -> bool {
        if out.len() < 6 {
            return false;
        }
        let address = match self.shared.dial_requests.lock() {
            Ok(mut requests) => requests.pop_front(),
            Err(_) => None,
        };
        match address {
            Some(address) => {
                out[..6].copy_from_slice(&address);
                true
            }
            None => false,
        }
    }

    pub fn next_l2cap_open(&self, out: &mut [u8]) -> bool {
        if out.len() < 6 {
            return false;
        }
        let request = match self.shared.l2cap_opens.lock() {
            Ok(mut requests) => requests.pop_front(),
            Err(_) => None,
        };
        match request {
            Some((conn_id, psm)) => {
                out[..4].copy_from_slice(&conn_id.to_be_bytes());
                out[4..6].copy_from_slice(&psm.to_be_bytes());
                true
            }
            None => false,
        }
    }

    pub fn ingress_pressure_events(&self) -> u64 {
        self.shared.ingress_pressure_events.load(Ordering::Relaxed)
    }

    fn try_ingress(&self, sender: &Sender<Vec<u8>>, bytes: &[u8]) -> AndroidBleIngressAdmission {
        match sender.try_reserve() {
            Ok(permit) => {
                permit.send(bytes.to_vec());
                AndroidBleIngressAdmission::Accepted
            }
            Err(tokio::sync::mpsc::error::TrySendError::Full(_)) => {
                let _ = self.shared.ingress_pressure_events.fetch_update(
                    Ordering::Relaxed,
                    Ordering::Relaxed,
                    |count| Some(count.saturating_add(1)),
                );
                AndroidBleIngressAdmission::Full
            }
            Err(tokio::sync::mpsc::error::TrySendError::Closed(_)) => {
                AndroidBleIngressAdmission::Closed
            }
        }
    }

    fn out_message_queue(
        &self,
        conn_id: u32,
        pick: impl Fn(&Endpoints) -> Arc<BoundedMessageQueue>,
    ) -> Option<Arc<BoundedMessageQueue>> {
        self.shared
            .links
            .lock()
            .ok()
            .and_then(|links| links.get(&conn_id).and_then(LinkRecord::active).map(pick))
    }

    fn out_byte_queue(
        &self,
        conn_id: u32,
        pick: impl Fn(&Endpoints) -> Arc<BoundedByteQueue>,
    ) -> Option<Arc<BoundedByteQueue>> {
        self.shared
            .links
            .lock()
            .ok()
            .and_then(|links| links.get(&conn_id).and_then(LinkRecord::active).map(pick))
    }

    fn out_signal(&self, conn_id: u32) -> Option<Arc<LinkSignal>> {
        self.shared.links.lock().ok().and_then(|links| {
            links
                .get(&conn_id)
                .and_then(LinkRecord::active)
                .map(|ep| Arc::clone(&ep.l2cap_up))
        })
    }
}

impl Default for AndroidBleBridge {
    fn default() -> Self {
        Self::new()
    }
}

fn remove_oldest_sighting(events: &mut VecDeque<Event>) -> bool {
    let Some(index) = events
        .iter()
        .position(|event| matches!(event, Event::Sighting { .. }))
    else {
        return false;
    };
    events.remove(index);
    true
}
