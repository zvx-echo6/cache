//! BLE lifetime. Prns owns negotiation, framing and backpressure. Android supplies its native GATT bridge after
//! permission; iOS attaches Prns's CoreBluetooth backend after permission. Engine handles rotate so late callbacks cannot
//! enter a replacement engine. Linux service builds opt into BlueZ; portable host tests still use the Android bridge.

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

use anyhow::{anyhow, Result};
#[cfg(all(feature="diagnostics",target_os="ios"))]
use tracing::Instrument;
use cache_store::keys::SecretKey;
use personal_rns::interfaces::bluetooth_auto::{AndroidHost, BleIdentity, Endpoint, LinkCapabilities, BLE_HW_MTU};
use personal_rns::interfaces::InterfaceId;
use personal_rns::prelude::PrnsNodeHandle;
use prns_interfaces_tokio::bluetooth_auto::{BluetoothAuto, BluetoothAutoStatus};

pub use prns_ffi::bluetooth_auto::android::{AndroidBleBridge, AndroidBleIngressAdmission};
use prns_ffi::bluetooth_auto::android::AndroidBleBackend;

pub const ANDROID_BLE_PEER_CAPACITY: usize = AndroidBleBackend::MAX_PEERS;

static NEXT_HANDLE: AtomicU64 = AtomicU64::new(1);
static BRIDGES: OnceLock<Mutex<HashMap<u64, AndroidBleBridge>>> = OnceLock::new();

#[cfg(target_os = "ios")]
pub type MobileSession = AppleSession;
#[cfg(all(target_os = "linux", feature = "linux-bluetooth"))]
#[path = "linux_bluetooth.rs"]
mod linux;
#[cfg(all(target_os = "linux", feature = "linux-bluetooth"))]
pub type MobileSession = linux::LinuxSession;
#[cfg(not(any(target_os = "ios", all(target_os = "linux", feature = "linux-bluetooth"))))]
pub type MobileSession = AndroidSession;

pub const fn backend_name() -> &'static str {
    if cfg!(all(target_os = "linux", feature = "linux-bluetooth")) { "bluez" }
    else if cfg!(target_os = "ios") { "corebluetooth" }
    else { "android" }
}

fn new_handle() -> Result<u64> {
    NEXT_HANDLE.try_update(Ordering::Relaxed, Ordering::Relaxed, |n| n.checked_add(1))
        .map_err(|_| anyhow!("Bluetooth session handles exhausted"))
}

fn bridges() -> &'static Mutex<HashMap<u64, AndroidBleBridge>> {
    BRIDGES.get_or_init(Mutex::default)
}

/// The platform's callback handle resolves only while its own session is alive. A missing handle is a closed session,
/// never an instruction to fall back to the most recent engine.
pub fn android_bridge(handle: u64) -> Option<AndroidBleBridge> {
    bridges().lock().unwrap().get(&handle).cloned()
}

/// cache: group-only-links. The scan record a nearby device would show for the advert `peer` is broadcasting now: what the platform
/// merges from the advert and its scan response. Empty when it advertises nothing. For virtual-radio tests.
#[doc(hidden)]
pub fn scan_record_of(peer: &AndroidBleBridge) -> Vec<u8> {
    let mut blob = [0u8; 64];
    let n = peer.advertisement(&mut blob);
    if n < 18 {
        return Vec::new();
    }
    let main_len = usize::from(blob[16]);
    let scan_at = 17 + main_len;
    let scan_len = usize::from(blob[scan_at]);
    let scan_end = scan_at + 1 + scan_len;
    let mut uuids = vec![blob[..16].to_vec()];
    if n >= scan_end + 16 {
        uuids.push(blob[scan_end..scan_end + 16].to_vec());
    }
    let mut record = vec![2, 0x01, 0x06];
    for uuid in uuids {
        record.extend_from_slice(&[17, 0x07]);
        record.extend(uuid.iter().rev());
    }
    for payload in [&blob[17..scan_at], &blob[scan_at + 1..scan_end]] {
        if !payload.is_empty() {
            record.extend_from_slice(&[u8::try_from(3 + payload.len()).unwrap_or(0), 0xff, 0xff, 0xff]);
            record.extend_from_slice(payload);
        }
    }
    record
}

/// cache: group-only-links. A dialer's scan sighting of `peer` at `address`, as the platform reports it; true when the dialer's
/// circles (or its Nearby exception) admit it, so the dial that follows greets with what the sighting showed. Virtual-radio tests.
#[doc(hidden)]
pub fn see_advert(dialer: &AndroidBleBridge, peer: &AndroidBleBridge, address: [u8; 6]) -> bool {
    dialer.sighting_record(address, None, &scan_record_of(peer), true)
}

/// cache: group-only-links. Gives two nodes one shared group circle, as two members of a group have. Virtual-radio tests.
#[doc(hidden)]
pub fn share_a_circle(a: &crate::RnsNode, b: &crate::RnsNode) {
    let circles = [(crate::CircleId::Group([0x61; 16]), cache_store::meet::group_circle_secret(&[0x5a; 32]))];
    a.set_circles(&circles);
    b.set_circles(&circles);
}

/// A stable, opaque discovery identity, distinct from both the device public key and its Reticulum destination.
fn identity(device: &SecretKey) -> BleIdentity {
    let hash = blake3::derive_key("cache_rns bluetooth discovery identity v1", &device.to_bytes());
    let mut bytes = [0; 16];
    bytes.copy_from_slice(&hash[..16]);
    BleIdentity::new(bytes)
}

/// Owns the supervisor and the callback registry entry together. Drop detaches its whole fleet, switches the bridge off,
/// closes its queues and wakes sleeping platform pumps before the engine's handle can be forgotten.
pub struct AndroidSession {
    handle: u64,
    node: PrnsNodeHandle,
    interface: InterfaceId,
    bridge: AndroidBleBridge,
    status: BluetoothAutoStatus,
    #[cfg(feature="internal-acceptance")]
    fault:Option<std::sync::Arc<crate::internal_fault::FaultGate>>,
}

impl AndroidSession {
    /// Attaches a portable BLE supervisor; no Android API or real radio is accessed here.
    pub fn attach(node: &crate::RnsNode, device: &SecretKey) -> Result<Self> {
        let handle = new_handle()?;
        #[cfg(feature="diagnostics")]
        let diagnostic=tracing::info_span!(target:"cache::diagnostics","ble_adapter",operationCode=1u64,adapterGeneration=handle,nodeGeneration=node.diagnostic_generation,objectKindCode=3u64,objectGeneration=handle);
        #[cfg(feature="diagnostics")]
        let _diagnostic_enter=diagnostic.enter();
        let bridge = AndroidBleBridge::new();
        bridge.set_connector_observer(node.connector_observer());
        let identity = identity(device);
        bridge.set_local_identity(identity);
        // cache: group-only-links. The session shares the node's circles with the bridge (which filters scan results and builds the
        // advert) and with the supervisor (which checks every greeting). The circles are set by the engine ([`RnsNode::set_circles`]),
        // normally before this session attaches; until they are set nothing is advertised and no scan result is dialled.
        // Android enforces from attach, as Linux does: with no circles set it refuses everything but the Nearby exception.
        let meet = node.meet_handle_enforcing();
        bridge.set_meet_handle(meet.clone());
        bridge.set_circle_uuid_prefix(cache_store::meet::circle_uuid_prefix());
        let supervisor = BluetoothAuto::<_, { AndroidBleBackend::MAX_PEERS }>::new(
            AndroidBleBackend::new(bridge.clone()), identity, Endpoint::Android(AndroidHost::Android),
            LinkCapabilities { l2cap: None, link_mtu: BLE_HW_MTU as u16 },
        );
        let status = supervisor.status();
        status.set_connector_observer(node.connector_observer());
        status.set_meet_handle(meet); // cache: group-only-links
        #[cfg(feature="internal-acceptance")]
        let fault=crate::internal_fault::FaultGate::new(crate::internal_fault::Kind::Bluetooth);
        #[cfg(feature="internal-acceptance")]
        if let Some(gate)=&fault{let gate=gate.clone();status.set_data_filter(std::sync::Arc::new(move|rx,n,accepted|{if accepted{gate.observe_accepted(n);false}else{gate.drop_bytes(rx,n)}}));}
        let attached = node.handle.supervise(supervisor);
        bridges().lock().unwrap().insert(handle, bridge.clone());
        Ok(Self { handle, node: node.handle.clone(), interface: attached.id(), bridge, status,
            #[cfg(feature="internal-acceptance")]
            fault,
        })
    }

    #[cfg(feature="internal-acceptance")]
    pub fn internal_target(&self)->Option<std::sync::Arc<crate::internal_fault::FaultGate>>{self.fault.clone()}
    pub fn handle(&self) -> u64 {
        self.handle
    }

    pub fn status(&self) -> BluetoothAutoStatus {
        self.status.clone()
    }

    pub fn peers(&self) -> usize {
        use personal_rns::interfaces::{ConnectionState, InterfaceKind};
        self.node.interfaces().iter().filter(|snapshot| {
            snapshot.id.kind() == Some(InterfaceKind::BluetoothPeer) &&
                matches!(snapshot.connection, ConnectionState::Connected | ConnectionState::Degraded)
        }).count()
    }

    pub fn ready(&self) -> Option<bool> { None } // Android's actual adapter readiness comes from its native plugin.

    pub fn error(&self) -> Option<String> {
        use personal_rns::interfaces::InterfaceStatus;
        self.status.failure_reason().map(str::to_owned)
    }
}

/// iOS's data plane stays in Prns/CoreBluetooth; Swift handles permission/power UI, not packet forwarding.
#[cfg(target_os = "ios")]
pub struct AppleSession {
    handle: u64,
    node: PrnsNodeHandle,
    state: std::sync::Arc<Mutex<AppleState>>,
    preparation: tokio::task::JoinHandle<()>,
    #[cfg(feature="internal-acceptance")]
    fault:Option<std::sync::Arc<crate::internal_fault::FaultGate>>,
}

#[cfg(target_os = "ios")]
#[derive(Default)]
struct AppleState {
    interface: Option<InterfaceId>,
    status: Option<BluetoothAutoStatus>,
    error: Option<String>,
    closed: bool,
}

#[cfg(target_os = "ios")]
impl AppleSession {
    pub fn attach(node: &crate::RnsNode, device: &SecretKey) -> Result<Self> {
        let handle = new_handle()?;
        #[cfg(feature="diagnostics")]
        let diagnostic=tracing::info_span!(target:"cache::diagnostics","ble_adapter",operationCode=1u64,adapterGeneration=handle,nodeGeneration=node.diagnostic_generation,objectKindCode=3u64,objectGeneration=handle);
        let state = std::sync::Arc::new(Mutex::new(AppleState::default()));
        let preparing = state.clone();
        let host = node.handle.clone();
        let identity = identity(device);
        let observer=node.connector_observer();
        #[cfg(feature="internal-acceptance")]
        let fault=crate::internal_fault::FaultGate::new(crate::internal_fault::Kind::Bluetooth);
        #[cfg(feature="internal-acceptance")]
        let preparing_fault=fault.clone();
        let work=async move {
            use prns_ffi::bluetooth_auto::macos::MacosBleBackend;
            use personal_rns::interfaces::bluetooth_auto::{AppleHost, Endpoint};
            match MacosBleBackend::new_with_observer(identity,observer.clone()).await {
                Ok(backend) => {
                    let supervisor = BluetoothAuto::<_, { MacosBleBackend::MAX_PEERS }>::new(
                        backend, identity, Endpoint::CoreBluetooth(AppleHost::Ios),
                        LinkCapabilities { l2cap: None, link_mtu: BLE_HW_MTU as u16 },
                    );
                    let mut state = preparing.lock().unwrap();
                    if !state.closed {
                        let status=supervisor.status();status.set_connector_observer(observer);
                        #[cfg(feature="internal-acceptance")]
                        if let Some(gate)=preparing_fault{status.set_data_filter(std::sync::Arc::new(move|rx,n,accepted|{if accepted{gate.observe_accepted(n);false}else{gate.drop_bytes(rx,n)}}));}
                        state.status = Some(status);
                        state.interface = Some(host.supervise(supervisor).id());
                    }
                }
                Err(error) => { preparing.lock().unwrap().error = Some(format!("CoreBluetooth: {error:?}")); }
            }
        };
        #[cfg(feature="diagnostics")]
        let preparation=tokio::spawn(work.instrument(diagnostic));
        #[cfg(not(feature="diagnostics"))]
        let preparation=tokio::spawn(work);
        Ok(Self { handle, node: node.handle.clone(), state, preparation,
            #[cfg(feature="internal-acceptance")]
            fault,
        })
    }
    #[cfg(feature="internal-acceptance")]
    pub fn internal_target(&self)->Option<std::sync::Arc<crate::internal_fault::FaultGate>>{self.fault.clone()}
    pub fn handle(&self) -> u64 { self.handle }
    pub fn peers(&self) -> usize {
        use personal_rns::interfaces::{ConnectionState, InterfaceKind};
        self.node.interfaces().iter().filter(|s| s.id.kind() == Some(InterfaceKind::BluetoothPeer) &&
            matches!(s.connection, ConnectionState::Connected | ConnectionState::Degraded)).count()
    }
    pub fn ready(&self) -> Option<bool> {
        use personal_rns::interfaces::{ConnectionState, InterfaceStatus};
        Some(self.state.lock().unwrap().status.as_ref().is_some_and(|s|
            matches!(s.connection(), ConnectionState::Connected | ConnectionState::Degraded)))
    }
    pub fn error(&self) -> Option<String> {
        use personal_rns::interfaces::InterfaceStatus;
        let state = self.state.lock().unwrap();
        state.error.clone().or_else(|| state.status.as_ref().and_then(|s| s.failure_reason()).map(str::to_owned))
    }
}

#[cfg(target_os = "ios")]
impl Drop for AppleSession {
    fn drop(&mut self) {
        #[cfg(feature="internal-acceptance")]
        if let Some(gate)=&self.fault{gate.retire();}
        let mut state = self.state.lock().unwrap();
        state.closed = true;
        self.preparation.abort();
        if let Some(interface) = state.interface.take() { self.node.forget_interface(interface); }
    }
}

impl Drop for AndroidSession {
    fn drop(&mut self) {
        #[cfg(feature="internal-acceptance")]
        if let Some(gate)=&self.fault{gate.retire();}
        self.node.forget_interface(self.interface);
        bridges().lock().unwrap().remove(&self.handle);
        self.bridge.retire();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use personal_rns::interfaces::bluetooth_auto::RadioMode;
    use std::sync::Arc;
    use crate::{Asker, BoxFut, Config, Handler, RnsNode};
    use std::time::{Duration, Instant};

    struct NoRequests;
    impl Handler for NoRequests {
        fn request(&self, _: Asker, _: &str, _: Vec<u8>) -> BoxFut<Result<Vec<u8>>> {
            Box::pin(async { panic!("no physical adapter is present") })
        }
        fn notify(&self, _: cache_store::keys::PublicKey, _: Vec<u8>) {
            panic!("no physical adapter is present")
        }
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn dropped_session_rejects_late_backend_radio_scan_and_advertising() {
        use personal_rns::interfaces::bluetooth_auto::{BleBackend, AdvertisingMode, ScanningMode};
        let key = SecretKey::generate();
        let node = RnsNode::start(Config {
            device: key.clone(), interfaces: vec![], peers: vec![], wifi_group: None,
            paths: vec![], open_paths: vec![], max_bytes: 1024, blobs: None, pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
        }, Arc::new(NoRequests)).await.unwrap();
        let session = AndroidSession::attach(&node, &key).unwrap();
        let handle = session.handle();
        let old = android_bridge(handle).unwrap();
        let mut late_backend = AndroidBleBackend::new(old.clone());
        drop(session);
        assert!(android_bridge(handle).is_none());
        // This is the same backend callback a queued supervisor startup runs.
        late_backend.set_radio_mode(RadioMode::On).await.unwrap();
        late_backend.set_advertising(AdvertisingMode::On).await.unwrap();
        late_backend.set_scanning(ScanningMode::On).await.unwrap();
        assert_eq!(old.radio_state(), 0, "retirement is permanent for this bridge");

        let next = AndroidSession::attach(&node, &key).unwrap();
        let replacement = android_bridge(next.handle()).unwrap();
        let mut next_backend = AndroidBleBackend::new(replacement.clone());
        next_backend.set_radio_mode(RadioMode::On).await.unwrap();
        assert_ne!(replacement.radio_state(), 0, "retirement does not poison replacement");
        drop(next);
        node.stop();

        let reversible = AndroidBleBridge::new();
        reversible.set_radio_mode(RadioMode::On);
        reversible.set_radio_mode(RadioMode::Off);
        assert_eq!(reversible.radio_state(), 0);
        reversible.set_radio_mode(RadioMode::On);
        assert_ne!(reversible.radio_state(), 0, "ordinary Off is still reversible");
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn an_old_platform_callback_cannot_enter_a_restarted_engine() {
        let key = SecretKey::generate();
        let node = RnsNode::start(Config {
            device: key.clone(), interfaces: vec![], peers: vec![], wifi_group: None,
            paths: vec![], open_paths: vec![], max_bytes: 1024, blobs: None, pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
        }, Arc::new(NoRequests)).await.unwrap();
        let first = AndroidSession::attach(&node, &key).unwrap();
        let old_handle = first.handle();
        let old_bridge = android_bridge(old_handle).unwrap();
        let mut old_identity = [0; 16];
        assert_eq!(old_bridge.local_identity(&mut old_identity), 16);
        drop(first);
        assert!(android_bridge(old_handle).is_none());
        assert_eq!(old_bridge.radio_state(), 0);

        let second = AndroidSession::attach(&node, &key).unwrap();
        assert_ne!(second.handle(), old_handle);
        let new_bridge = android_bridge(second.handle()).unwrap();
        let mut new_identity = [0; 16];
        assert_eq!(new_bridge.local_identity(&mut new_identity), 16);
        assert_eq!(old_identity, new_identity, "restarting the same device keeps its discovery identity");
        assert!(android_bridge(old_handle).is_none(), "old native callbacks stay closed after the new session starts");
        drop(second);
        node.stop();
    }

    // cache: group-only-links. An Android session shares the node's real circles with its bridge: it advertises the circle UUID and a
    // scan response of codes (never the public Prns UUID), dials only a scan record that shows one of its codes, and greets with it.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn an_android_session_advertises_and_dials_only_by_circle_codes() {
        use cache_store::meet::{circle_uuid, circle_uuid_prefix, code, group_circle_secret, window};
        fn record(uuid: [u8; 16], mfr: &[u8]) -> Vec<u8> {
            let mut little = uuid;
            little.reverse();
            let mut out = vec![2, 0x01, 0x06, 17, 0x07];
            out.extend_from_slice(&little);
            out.extend_from_slice(&[u8::try_from(3 + mfr.len()).unwrap(), 0xff, 0xff, 0xff]);
            out.extend_from_slice(mfr);
            out
        }
        let key = SecretKey::generate();
        let node = RnsNode::start(Config {
            device: key.clone(), interfaces: vec![], peers: vec![], wifi_group: None,
            paths: vec![], open_paths: vec![], max_bytes: 1024, blobs: None, pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
        }, Arc::new(NoRequests)).await.unwrap();
        let session = AndroidSession::attach(&node, &key).unwrap();
        let bridge = android_bridge(session.handle()).unwrap();
        let mut buf = [0u8; 64];
        // No circles yet: nothing is advertised and nothing is dialled.
        let secret = group_circle_secret(&[5; 32]);
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs();
        let mine = code(&secret, window(now));
        assert_eq!(bridge.advertisement(&mut buf), 0);
        assert!(!bridge.sighting_record([2, 0, 0, 0, 0, 1], None, &record(circle_uuid(mine), &[4]), true));
        // With a group: the main advert's UUID is the circle UUID with the current code, and the scan response lists it.
        node.set_circles(&[(crate::CircleId::Group([1; 16]), secret)]);
        let n = bridge.advertisement(&mut buf);
        assert_eq!(n, 16 + 1 + 1 + 1 + 5, "one circle: no second code");
        assert_eq!(&buf[..16], &circle_uuid(mine)[..]);
        assert_eq!((buf[16], buf[17], buf[18], buf[19]), (1, 4, 5, 4));
        assert_eq!(&buf[20..n], &mine[..]);
        let mut prefix = [0u8; 12];
        assert_eq!(bridge.circle_uuid_prefix(&mut prefix), 12);
        assert_eq!(prefix, circle_uuid_prefix());
        // A member's code (in the UUID, or in manufacturer data) is dialled; a stranger's, and the public Prns advert, are not.
        let stranger = code(&group_circle_secret(&[6; 32]), window(now));
        assert!(!bridge.sighting_record([2, 0, 0, 0, 0, 2], None, &record(circle_uuid(stranger), &[4]), true));
        assert!(!bridge.sighting_record([2, 0, 0, 0, 0, 2], None, &record([0x37; 16], &[3, 0]), true));
        assert!(bridge.sighting_record([2, 0, 0, 0, 0, 3], None, &record(circle_uuid(stranger), &[&[4u8][..], &stranger[..], &mine[..]].concat()), true));
        assert!(bridge.sighting_record([2, 0, 0, 0, 0, 4], None, &record(circle_uuid(mine), &[4]), true));
        // Two windows ago is no longer a member's code.
        let stale = code(&secret, window(now) - 2);
        assert_ne!(stale, mine);
        assert!(!bridge.sighting_record([2, 0, 0, 0, 0, 5], None, &record(circle_uuid(stale), &[4]), true));
        drop(session);
        node.stop();
    }

    struct Echo;
    impl Handler for Echo {
        fn request(&self, who: Asker, _: &str, bytes: Vec<u8>) -> BoxFut<Result<Vec<u8>>> {
            assert!(matches!(who, Asker::Linked(_)));
            Box::pin(async move { Ok(bytes) })
        }
        fn notify(&self, _: cache_store::keys::PublicKey, _: Vec<u8>) {}
    }

    /// Exercises the pinned native bridge, not a mock policy or a physical Apple adapter.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn rejecting_a_duplicate_keeps_the_admitted_ios_gatt_connection() {
        use personal_rns::interfaces::bluetooth_auto::{AppleHost, Control, PeerDiscoveryGroups, CONTROL_MAX_LEN};
        use personal_rns::interfaces::DiscoveryGroupSet;

        async fn wait(what: &str, mut ready: impl FnMut() -> bool) {
            let end = Instant::now() + Duration::from_secs(5);
            while !ready() {
                assert!(Instant::now() < end, "{what}");
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        }
        // cache: group-only-links. The synthetic iOS peer is a member of the phone's one circle and runs a real circle handshake
        // (an Android session enforces its circles from attach, so a plain greeting is refused).
        fn circle() -> (crate::CircleId, [u8; 32]) {
            (crate::CircleId::Group([0x61; 16]), cache_store::meet::group_circle_secret(&[0x5a; 32]))
        }
        fn circle_code() -> [u8; 4] {
            let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs();
            cache_store::meet::code(&circle().1, cache_store::meet::window(now))
        }
        /// The advert the synthetic peer shows: the circle UUID with its current code.
        fn peer_record() -> Vec<u8> {
            let mut uuid = cache_store::meet::circle_uuid(circle_code());
            uuid.reverse();
            let mut out = vec![2, 0x01, 0x06, 17, 0x07];
            out.extend_from_slice(&uuid);
            out.extend_from_slice(&[4, 0xff, 0xff, 0xff, 4]);
            out
        }
        async fn setup() -> (RnsNode, AndroidSession, AndroidBleBridge, BleIdentity) {
            let key = SecretKey::generate();
            let node = RnsNode::start(Config {
                device: key.clone(), interfaces: vec![], peers: vec![], wifi_group: None,
                paths: vec![], open_paths: vec![], max_bytes: 1024, blobs: None, pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
            }, Arc::new(NoRequests)).await.unwrap();
            node.set_circles(&[circle()]); // cache: group-only-links
            let session = AndroidSession::attach(&node, &key).unwrap();
            let bridge = android_bridge(session.handle()).unwrap();
            wait("virtual radio requested", || bridge.radio_state() != 0).await;
            bridge.set_psm(0x0081);
            let mut identity = [0; 16];
            assert_eq!(bridge.local_identity(&mut identity), 16);
            identity[0] ^= 0x80;
            (node, session, bridge, BleIdentity::new(identity))
        }
        async fn outgoing(bridge: &AndroidBleBridge, id: u32) -> Control {
            let mut bytes = [0; CONTROL_MAX_LEN];
            let mut len = 0;
            wait("native greeting queued", || {
                len = bridge.control_out(id, &mut bytes);
                len != 0
            }).await;
            let message = Control::decode(&bytes[..len]).expect("typed native greeting");
            assert!(bridge.commit_control_out(id));
            message
        }
        fn send(bridge: &AndroidBleBridge, id: u32, message: &Control) {
            let mut bytes = [0; CONTROL_MAX_LEN];
            let len = message.encode(&mut bytes).unwrap();
            assert_eq!(bridge.control_in(id, &bytes[..len]), AndroidBleIngressAdmission::Accepted);
        }
        fn peer_local(peer: BleIdentity) -> prns_core::interfaces::bluetooth_auto::LocalPeer {
            prns_core::interfaces::bluetooth_auto::LocalPeer {
                identity: peer,
                endpoint: Endpoint::CoreBluetooth(AppleHost::Ios),
                capabilities: LinkCapabilities { l2cap: None, link_mtu: BLE_HW_MTU as u16 },
                discovery_groups: DiscoveryGroupSet::reticulum().hashes(),
            }
        }
        async fn greet(bridge: &AndroidBleBridge, id: u32, address: [u8; 6], peer: BleIdentity, dialed: bool) {
            use prns_core::interfaces::bluetooth_auto::{Handshake, HandshakeOutcome, HandshakeRole};
            let circles = crate::CircleSet::new([circle()], &SecretKey::generate());
            let local = peer_local(peer);
            if dialed {
                // The phone dials the peer: it must have seen the peer's code first, and greets with it.
                assert!(bridge.sighting_record(address, None, &peer_record(), true));
            }
            assert!(bridge.link_up(id, address, None, dialed));
            let (mut hs, open) = if dialed {
                Handshake::begin_meet(HandshakeRole::Listener, local, None, circles, None)
            } else {
                Handshake::begin_meet(HandshakeRole::Dialer, local, None, circles, Some(circle_code()))
            };
            let mut pending: Vec<Control> = open.into_iter().collect();
            let mut outcome = HandshakeOutcome::Pending;
            while outcome == HandshakeOutcome::Pending {
                for message in pending.drain(..) {
                    send(bridge, id, &message);
                }
                let message = outgoing(bridge, id).await;
                let reaction = hs.absorb(local, message);
                pending.extend(reaction.reply);
                pending.extend(hs.take_queued());
                outcome = reaction.outcome;
            }
            assert!(matches!(outcome, HandshakeOutcome::Settled(_)), "the synthetic peer settles: {outcome:?}");
            for message in pending {
                send(bridge, id, &message);
            }
        }

        // Zero saved Cache peers does not prevent native admission. Android advertises a
        // real PSM, while the synthetic iOS greeting has the shipped GATT-only capability.
        let (node, session, bridge, peer) = setup().await;
        greet(&bridge, 10, [2, 0, 0, 0, 0, 10], peer, true).await;
        wait("fresh iOS greeting admitted", || session.peers() == 1).await;
        assert_eq!(bridge.next_close(), None);
        println!("fixture=single_ios session={} conn=10 saved_peers=0 native_peers=1 queued_closes=0", session.handle());
        drop(session);
        node.stop();

        let mut results = Vec::new();
        for (same_address, incumbent_dialed) in [(false, false), (true, false), (false, true), (true, true)] {
            let (node, session, bridge, peer) = setup().await;
            let incumbent = [2, 0, 0, 0, 0, 11];
            let challenger = if same_address { incumbent } else { [2, 0, 0, 0, 0, 12] };
            greet(&bridge, 11, incumbent, peer, incumbent_dialed).await;
            wait("incumbent admitted before challenger", || session.peers() == 1).await;
            assert_eq!(bridge.next_close(), None);
            let before = session.peers();
            greet(&bridge, 12, challenger, peer, !incumbent_dialed).await;
            let mut closes = Vec::new();
            wait("duplicate policy requested physical close", || {
                while let Some(id) = bridge.next_close() { closes.push(id); }
                !closes.is_empty()
            }).await;
            closes.sort_unstable();
            // Acknowledge the actual commands, as Kotlin closeLink does. Observe the resulting
            // member count as well as the command list; do not infer readiness from its shape.
            for id in &closes { bridge.disconnected(*id); }
            let expected_observed_members = usize::from(!(closes.contains(&11) && closes.contains(&12)));
            wait("physical-close effects reached member state", || session.peers() == expected_observed_members).await;
            let after = session.peers();
            println!("fixture=duplicate_ios same_address={same_address} winning_challenger={incumbent_dialed} session={} incumbent=11 challenger=12 before={before} queued_closes={closes:?} after={after}", session.handle());
            results.push((same_address, incumbent_dialed, closes, after));
            drop(session);
            node.stop();
        }
        for (same_address, incumbent_dialed, closes, after) in results {
            let rejected = if incumbent_dialed { 11 } else { 12 };
            assert_eq!((closes, after), (vec![rejected], 1), "only the losing connection may close; same_address={same_address}, winning_challenger={incumbent_dialed}");
        }

        // Wrong-phase greeting: exercise actual HandshakeFailed cleanup, not just
        // dropping a test link. A valid incumbent at the same address must survive.
        let (node, session, bridge, peer) = setup().await;
        let address = [2, 0, 0, 0, 0, 11];
        greet(&bridge, 11, address, peer, false).await;
        wait("incumbent ready before failed handshake", || session.peers() == 1).await;
        assert!(bridge.sighting_record(address, None, &peer_record(), true)); // cache: group-only-links
        assert!(bridge.link_up(12, address, None, true));
        assert!(matches!(outgoing(&bridge, 12).await, Control::Meet(_))); // the circle offer comes first, not a plain Hello
        let wrong_phase = Control::Hello {
            identity: peer, endpoint: Endpoint::CoreBluetooth(AppleHost::Ios),
            capabilities: LinkCapabilities { l2cap: None, link_mtu: BLE_HW_MTU as u16 },
            peer_rssi: None, discovery_groups: PeerDiscoveryGroups::Explicit(DiscoveryGroupSet::reticulum().hashes()),
        };
        let mut bytes = [0; CONTROL_MAX_LEN];
        let len = wrong_phase.encode(&mut bytes).unwrap();
        assert_eq!(bridge.control_in(12, &bytes[..len]), AndroidBleIngressAdmission::Accepted);
        let mut closes = Vec::new();
        wait("failed handshake physical close", || {
            while let Some(id) = bridge.next_close() { closes.push(id); }
            !closes.is_empty()
        }).await;
        closes.sort_unstable();
        for id in &closes { bridge.disconnected(*id); }
        println!("fixture=failed_handshake_ios incumbent=11 challenger=12 queued_closes={closes:?} after={}", session.peers());
        assert_eq!(closes, [12]);
        assert_eq!(session.peers(), 1);
        drop(session);
        node.stop();
    }

    // cache: group-only-links (step 5). An Android session enforces from attach, exactly as Linux does: with no circles set it refuses
    // everything except the Nearby exception, and that is open only while its own Nearby page is.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn an_android_session_with_no_circles_refuses_a_stranger_whose_page_is_not_open() {
        use personal_rns::interfaces::bluetooth_auto::{AppleHost, Control, PeerDiscoveryGroups, CONTROL_MAX_LEN};
        use personal_rns::interfaces::DiscoveryGroupSet;
        fn nearby_record(marker: [u8; 4]) -> Vec<u8> {
            let mut uuid = cache_store::meet::nearby_uuid();
            uuid.reverse();
            let mut out = vec![2, 0x01, 0x06, 17, 0x07];
            out.extend_from_slice(&uuid);
            out.extend_from_slice(&[8, 0xff, 0xff, 0xff, 5]);
            out.extend_from_slice(&marker);
            out
        }
        let key = SecretKey::generate();
        let node = RnsNode::start(Config {
            device: key.clone(), interfaces: vec![], peers: vec![], wifi_group: None,
            paths: vec![], open_paths: vec![], max_bytes: 1024, blobs: None, pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
        }, Arc::new(NoRequests)).await.unwrap();
        let session = AndroidSession::attach(&node, &key).unwrap();
        let bridge = android_bridge(session.handle()).unwrap();
        let start = Instant::now();
        while bridge.radio_state() == 0 {
            assert!(start.elapsed() < Duration::from_secs(10), "virtual radio requested");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        // Attached with no circles ever set: the handle is already enforcing, and the device is silent and dials no one.
        assert!(node.meet_handle().get().is_some(), "Android enforces from attach");
        let mut buf = [0u8; 64];
        assert_eq!(bridge.advertisement(&mut buf), 0);
        let stranger = [2, 0, 0, 0, 0, 7];
        assert!(!bridge.sighting_record(stranger, None, &nearby_record([0xff; 4]), true), "a Nearby advert is no invitation while our page is closed");
        // A stranger that dials in with a plain greeting is refused and its connection closed.
        assert!(bridge.link_up(3, stranger, None, false));
        let hello = Control::Hello {
            identity: BleIdentity::new([9; 16]), endpoint: Endpoint::CoreBluetooth(AppleHost::Ios),
            capabilities: LinkCapabilities { l2cap: None, link_mtu: BLE_HW_MTU as u16 },
            peer_rssi: None, discovery_groups: PeerDiscoveryGroups::Explicit(DiscoveryGroupSet::reticulum().hashes()),
        };
        let mut bytes = [0; CONTROL_MAX_LEN];
        let len = hello.encode(&mut bytes).unwrap();
        let admission = bridge.control_in(3, &bytes[..len]);
        // The stranger is never greeted back (no Welcome, no Hello) and never becomes a peer, whatever the platform does with the
        // connection afterwards.
        assert_eq!(admission, AndroidBleIngressAdmission::Accepted);
        let start = Instant::now();
        while start.elapsed() < Duration::from_millis(1500) {
            let mut out = [0u8; CONTROL_MAX_LEN];
            let n = bridge.control_out(3, &mut out);
            if n > 0 {
                let sent = Control::decode(&out[..n]);
                assert!(
                    !matches!(sent, Some(Control::Welcome { .. } | Control::Hello { .. })),
                    "a stranger is never greeted back: {sent:?}"
                );
                assert!(bridge.commit_control_out(3));
            }
            assert_eq!(session.peers(), 0, "a stranger is never a peer");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        bridge.disconnected(3);
        assert_eq!(session.peers(), 0);
        // With the page open the device advertises the Nearby advert (uuid | 5 | version 5, marker | 0) and dials only a higher marker.
        node.nearby().open(crate::PairSelf::default(), crate::PairPageMode::Any).await.unwrap();
        assert_eq!(bridge.advertisement(&mut buf), 16 + 1 + 5 + 1);
        assert_eq!(&buf[..16], &cache_store::meet::nearby_uuid());
        assert_eq!((buf[16], buf[17], buf[22]), (5, 5, 0));
        let own: [u8; 4] = buf[18..22].try_into().unwrap();
        assert!(!bridge.sighting_record(stranger, None, &nearby_record([0; 4]), true), "a lower marker is dialled by the other end");
        assert!(!bridge.sighting_record(stranger, None, &record_without_marker(), true), "the Nearby UUID alone is not enough");
        if own != [0xff; 4] {
            assert!(bridge.sighting_record(stranger, None, &nearby_record([0xff; 4]), false), "the address tie-break plays no part");
        }
        // Closing the page ends it all at once: no advert, no dial.
        node.nearby().close().await;
        assert_eq!(bridge.advertisement(&mut buf), 0);
        assert!(!bridge.sighting_record(stranger, None, &nearby_record([0xff; 4]), true));
        drop(session);
        node.stop();

        fn record_without_marker() -> Vec<u8> {
            let mut uuid = cache_store::meet::nearby_uuid();
            uuid.reverse();
            let mut out = vec![2, 0x01, 0x06, 17, 0x07];
            out.extend_from_slice(&uuid);
            out
        }
    }

    /// The native adapter boundary in software: two separate Android bridges joined by a virtual GATT link. Real Prns BLE
    /// negotiation, fragmentation and bounded queues carry Reticulum announces, identified links and a resource response.
    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn two_devices_exchange_verified_bytes_over_virtual_gatt_only() {
        let (ka, kb) = (SecretKey::generate(), SecretKey::generate());
        let config = |key: &SecretKey, other: &SecretKey| Config {
            device: key.clone(), interfaces: vec![],
            peers: vec![(other.public(), Some(crate::destination_for(other).unwrap()))], wifi_group: None,
            paths: vec!["/proof".into()], open_paths: vec![], max_bytes: 64 * 1024, blobs: None, pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
        };
        let a = RnsNode::start(config(&ka, &kb), Arc::new(Echo)).await.unwrap();
        let b = RnsNode::start(config(&kb, &ka), Arc::new(Echo)).await.unwrap();
        share_a_circle(&a, &b); // cache: group-only-links
        let sa = AndroidSession::attach(&a, &ka).unwrap();
        let sb = AndroidSession::attach(&b, &kb).unwrap();
        let ab = android_bridge(sa.handle()).unwrap();
        let bb = android_bridge(sb.handle()).unwrap();
        let start = Instant::now();
        while ab.radio_state() == 0 || bb.radio_state() == 0 {
            assert!(start.elapsed() < Duration::from_secs(10), "both supervisors ask the virtual platform for its radio");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        // No L2CAP PSM: both supervisors must use their GATT data lane.
        ab.set_psm(0);
        bb.set_psm(0);
        assert!(ab.link_up(1, [2, 0, 0, 0, 0, 2], None, false));
        assert!(see_advert(&bb, &ab, [2, 0, 0, 0, 0, 1]), "the dialer sees a code of its circle"); // cache: group-only-links
        assert!(bb.link_up(1, [2, 0, 0, 0, 0, 1], None, true));
        let pump = tokio::spawn(async move {
            let mut bytes = vec![0; 4096];
            loop {
                for (from, to) in [(&ab, &bb), (&bb, &ab)] {
                    let n = from.control_out(1, &mut bytes);
                    if n > 0 && to.control_in(1, &bytes[..n]) == AndroidBleIngressAdmission::Accepted {
                        assert!(from.commit_control_out(1));
                    }
                    let n = from.data_out(1, &mut bytes);
                    if n > 0 && to.data_in(1, &bytes[..n]) == AndroidBleIngressAdmission::Accepted {
                        assert!(from.commit_data_out(1));
                    }
                }
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        });
        let start = Instant::now();
        while !a.reachable(&kb.public()) || !b.reachable(&ka.public()) {
            assert!(start.elapsed() < Duration::from_secs(30), "announces cross only the virtual BLE carrier");
            a.announce().await.unwrap();
            b.announce().await.unwrap();
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
        let bytes: Vec<u8> = (0..8192).map(|i| (i % 251) as u8).collect();
        let reply = b.request(&ka.public(), "/proof", &bytes, Duration::from_secs(20)).await;
        pump.abort();
        let _ = pump.await;
        drop((sa, sb));
        a.stop();
        b.stop();
        let reply = reply.expect("identified request and resource response over GATT");
        assert_eq!(blake3::hash(&reply), blake3::hash(&bytes));
        assert_eq!(reply, bytes);
    }
    /// Lane J: the serving end of a Bluetooth link paces the windows it answers (the wire has no shorter reply, so it waits), at
    /// the duty that applies, and a phone with Bluetooth audio waits longer. Real blob server, real virtual GATT link.
    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn a_serving_cap_holds_over_a_virtual_gatt_link() {
        use crate::blobs;
        use cache_store::{Options, Store};

        let (ka, kb) = (SecretKey::generate(), SecretKey::generate());
        let dir = tempfile::tempdir().unwrap();
        let source = Store::open(&dir.path().join("store"), Options::default()).unwrap();
        let mut x = 7u64;
        let file: Vec<u8> = (0..200_000).map(|_| { x ^= x << 13; x ^= x >> 7; x ^= x << 17; x as u8 }).collect();
        let hash = source.add_bytes(&file).unwrap().hash;
        let config = |key: &SecretKey, other: &SecretKey, blobs: Option<Store>| Config {
            device: key.clone(), interfaces: vec![],
            peers: vec![(other.public(), Some(crate::destination_for(other).unwrap()))], wifi_group: None,
            paths: vec!["/proof".into()], open_paths: vec![], max_bytes: 2 * 1024 * 1024, blobs, pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
        };
        let a = RnsNode::start(config(&ka, &kb, Some(source)), Arc::new(Echo)).await.unwrap();
        let b = RnsNode::start(config(&kb, &ka, None), Arc::new(Echo)).await.unwrap();
        share_a_circle(&a, &b); // cache: group-only-links
        let sa = AndroidSession::attach(&a, &ka).unwrap();
        let sb = AndroidSession::attach(&b, &kb).unwrap();
        let ab = android_bridge(sa.handle()).unwrap();
        let bb = android_bridge(sb.handle()).unwrap();
        let start = Instant::now();
        while ab.radio_state() == 0 || bb.radio_state() == 0 {
            assert!(start.elapsed() < Duration::from_secs(10), "virtual radio enabled");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        ab.set_psm(0); bb.set_psm(0);
        assert!(ab.link_up(1, [2, 0, 0, 0, 0, 2], None, false));
        assert!(see_advert(&bb, &ab, [2, 0, 0, 0, 0, 1]), "the dialer sees a code of its circle"); // cache: group-only-links
        assert!(bb.link_up(1, [2, 0, 0, 0, 0, 1], None, true));
        let pump = tokio::spawn(async move {
            let mut bytes = vec![0; 4096];
            loop {
                for (from, to) in [(&ab, &bb), (&bb, &ab)] {
                    let n = from.control_out(1, &mut bytes);
                    if n > 0 && to.control_in(1, &bytes[..n]) == AndroidBleIngressAdmission::Accepted {
                        assert!(from.commit_control_out(1));
                    }
                    let n = from.data_out(1, &mut bytes);
                    if n > 0 && to.data_in(1, &bytes[..n]) == AndroidBleIngressAdmission::Accepted {
                        assert!(from.commit_data_out(1));
                    }
                }
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        });
        let start = Instant::now();
        while !a.reachable(&kb.public()) || !b.reachable(&ka.public()) {
            assert!(start.elapsed() < Duration::from_secs(30), "virtual GATT discovery");
            a.announce().await.unwrap(); b.announce().await.unwrap();
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
        b.request(&ka.public(), "/proof", b"ok", Duration::from_secs(20)).await.unwrap();
        a.request(&kb.public(), "/proof", b"ok", Duration::from_secs(20)).await.unwrap();
        b.speeds().note_probe(&ka.public(), 400);
        a.speeds().note_probe(&kb.public(), 400);
        assert!(a.speeds().is_bluetooth(&kb.public()), "the serving end sees a Bluetooth peer first hop");
        // 16 KiB a second: a 16-chunk window is about a second of airtime, so its booking (at the 0.8 duty) is about 1.3 s.
        a.speeds().set_ble_serve_assumed_rate(16_384.0);
        assert_eq!(a.speeds().ble_serve_cap_chunks(&kb.public()), crate::speed::BLE_MIN_WINDOW_CHUNKS, "no measured rate yet: the least window");
        let window = |i: u64| blobs::encode_want(&hash, i * 16, (i + 1) * 16);
        let provider = ka.public();
        let ask = |i: u64| {
            let (b, body, provider) = (&b, window(i), provider.clone());
            async move {
                let r = b.request(&provider, blobs::BLOB_PATH, &body, Duration::from_secs(30)).await.expect("window served");
                assert_eq!(r.first(), Some(&0), "served, not refused");
                Instant::now()
            }
        };
        let t1 = ask(0).await;
        let t2 = ask(1).await;
        let t3 = ask(2).await;
        assert!(t2 - t1 >= Duration::from_millis(1000), "second window held back: {:?}", t2 - t1);
        assert!(t3 - t2 >= Duration::from_millis(1000), "third window held back: {:?}", t3 - t2);
        assert!(t3 - t1 < Duration::from_secs(10));
        // Bluetooth audio on the serving phone: duty 0.5, so the booking is about 2.1 s.
        a.speeds().set_bt_audio(true);
        tokio::time::sleep(Duration::from_millis(2500)).await;
        let t4 = ask(3).await;
        let t5 = ask(4).await;
        assert!(t5 - t4 >= Duration::from_millis(1800), "with audio the wait is longer: {:?}", t5 - t4);
        pump.abort();
        let _ = pump.await;
        drop((sa, sb));
        a.stop();
        b.stop();
    }

    /// Synthetic size/class control, not a reproduction of a physical Apple adapter.
    /// Observe requests in a test Handler (no built-in blob store on the node), then
    /// use the real blob server and verifier. No production observation hook is added.
    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn a_medium_virtual_gatt_file_distinguishes_delivery_refusal_and_budget() {
        use crate::{blobs, speed::{Speeds, WINDOW_BUDGET}, Speed};
        use cache_store::{Options, Store};
        use std::sync::{atomic::{AtomicU8, Ordering}, Mutex};

        #[derive(Debug, Clone)]
        struct Window {
            ask: Speed,
            serve: Speed,
            start: u64,
            end: u64,
            control: u8,
        }
        struct Server {
            store: Store,
            ask_speeds: Mutex<Option<Arc<Speeds>>>,
            provider: cache_store::keys::PublicKey,
            mode: AtomicU8, // 0 normal, 1 provider refusal, 2 withhold, 3 corrupt proof
            windows: Mutex<Vec<Window>>,
            release: Arc<tokio::sync::Notify>,
        }
        impl Handler for Server {
            fn request(&self, _: Asker, _: &str, body: Vec<u8>) -> BoxFut<Result<Vec<u8>>> {
                Box::pin(async move { Ok(body) })
            }
            fn request_at(&self, _: Asker, serve: Speed, path: &str, body: Vec<u8>) -> BoxFut<Result<Vec<u8>>> {
                if path != blobs::BLOB_PATH { return Box::pin(async move { Ok(body) }); }
                let (_, start, end) = blobs::decode_want(&body).expect("synthetic window request");
                let mode = self.mode.load(Ordering::SeqCst);
                let ask = self.ask_speeds.lock().unwrap().as_ref().unwrap().ask_speed(&self.provider);
                let event = Window { ask, serve, start, end, control: mode };
                println!("fixture=medium_gatt window={event:?}");
                self.windows.lock().unwrap().push(event);
                let store = self.store.clone();
                if mode == 2 && start >= 64 {
                    // Approved Bluetooth change (no rate-floor or budget cancel; 120 s stall to Waiting): the first 64 chunks are
                    // served and verified, then a valid response is kept pending until the (test-shortened) stall ends the transfer.
                    let release = self.release.clone();
                    return Box::pin(async move {
                        release.notified().await;
                        Ok(blobs::serve_window(&store, &body, serve, None).await)
                    });
                }
                Box::pin(async move {
                    // Exercise the real provider's class refusal branch, not an error string.
                    let admitted = if mode == 1 { Speed::Slow } else { serve };
                    let mut reply = blobs::serve_window(&store, &body, admitted, None).await;
                    if mode == 3 { reply[9] ^= 1; }
                    Ok(reply)
                })
            }
            fn notify(&self, _: cache_store::keys::PublicKey, _: Vec<u8>) {}
        }

        let (ka, kb) = (SecretKey::generate(), SecretKey::generate());
        let source_dir = tempfile::tempdir().unwrap();
        let source = Store::open(&source_dir.path().join("store"), Options::default()).unwrap();
        let mut x = 43u64;
        let bytes: Vec<u8> = (0..1_289_645).map(|_| {
            x ^= x << 13; x ^= x >> 7; x ^= x << 17; x as u8
        }).collect();
        let hash = source.add_bytes(&bytes).unwrap().hash;
        // A small file for the slow-but-moving phase.
        let small: Vec<u8> = (0..150_000u32).map(|i| (i.wrapping_mul(2_654_435_761) >> 13) as u8).collect();
        let small_hash = source.add_bytes(&small).unwrap().hash;
        let server = Arc::new(Server {
            store: source, ask_speeds: Mutex::new(None), provider: ka.public(),
            mode: AtomicU8::new(0), windows: Mutex::new(Vec::new()), release: Arc::new(tokio::sync::Notify::new()),
        });
        let config = |key: &SecretKey, other: &SecretKey| Config {
            device: key.clone(), interfaces: vec![],
            peers: vec![(other.public(), Some(crate::destination_for(other).unwrap()))], wifi_group: None,
            paths: vec!["/proof".into(), blobs::BLOB_PATH.into()], open_paths: vec![],
            max_bytes: 2 * 1024 * 1024, blobs: None, pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
        };
        let a = RnsNode::start(config(&ka, &kb), server.clone()).await.unwrap();
        let b = RnsNode::start(config(&kb, &ka), Arc::new(Echo)).await.unwrap();
        *server.ask_speeds.lock().unwrap() = Some(b.speeds());
        share_a_circle(&a, &b); // cache: group-only-links
        let sa = AndroidSession::attach(&a, &ka).unwrap();
        let sb = AndroidSession::attach(&b, &kb).unwrap();
        let ab = android_bridge(sa.handle()).unwrap();
        let bb = android_bridge(sb.handle()).unwrap();
        let start = Instant::now();
        while ab.radio_state() == 0 || bb.radio_state() == 0 {
            assert!(start.elapsed() < Duration::from_secs(10), "virtual radio enabled");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        ab.set_psm(0); bb.set_psm(0);
        assert!(ab.link_up(1, [2, 0, 0, 0, 0, 2], None, false));
        assert!(see_advert(&bb, &ab, [2, 0, 0, 0, 0, 1]), "the dialer sees a code of its circle"); // cache: group-only-links
        assert!(bb.link_up(1, [2, 0, 0, 0, 0, 1], None, true));
        let pump = tokio::spawn(async move {
            let mut bytes = vec![0; 4096];
            loop {
                for (from, to) in [(&ab, &bb), (&bb, &ab)] {
                    let n = from.control_out(1, &mut bytes);
                    if n > 0 && to.control_in(1, &bytes[..n]) == AndroidBleIngressAdmission::Accepted {
                        assert!(from.commit_control_out(1));
                    }
                    let n = from.data_out(1, &mut bytes);
                    if n > 0 && to.data_in(1, &bytes[..n]) == AndroidBleIngressAdmission::Accepted {
                        assert!(from.commit_data_out(1));
                    }
                }
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        });
        let start = Instant::now();
        while !a.reachable(&kb.public()) || !b.reachable(&ka.public()) {
            assert!(start.elapsed() < Duration::from_secs(30), "virtual GATT discovery");
            a.announce().await.unwrap(); b.announce().await.unwrap();
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
        // Control the measured class, not the transport timeout or window budget.
        // The carrier remains the ordinary unthrottled virtual GATT fixture.
        // Mode 2 (a withheld window) is its own phase below: on Bluetooth it ends in Waiting after the stall, not at the budget.
        for mode in [0, 1, 3] {
            b.request(&ka.public(), "/proof", b"ok", Duration::from_secs(20)).await.unwrap();
            b.speeds().note_probe(&ka.public(), 400);
            a.speeds().note_probe(&kb.public(), 400);
            server.mode.store(mode, Ordering::SeqCst);
            server.windows.lock().unwrap().clear();
            assert_eq!(b.speeds().ask_speed(&ka.public()), Speed::Medium);
            assert!(b.speeds().is_bluetooth(&ka.public()), "the route's first hop is a Bluetooth peer interface");
            assert_eq!(a.speeds().serve_speed(&kb.public()), Speed::Medium);
            assert_eq!(b.speeds().window_budget(), WINDOW_BUDGET);
            let dir = tempfile::tempdir().unwrap();
            let received = Store::open(&dir.path().join("store"), Options::default()).unwrap();
            let start = Instant::now();
            let mut verified = 0;
            let mut failure = None;
            let result = blobs::fetch_diagnosed(&b, &ka.public(), &received, hash, Duration::from_secs(120), |f| {
                verified = f.have;
                println!("fixture=medium_gatt control={mode} verified_bytes={} windows={}", f.have, f.windows);
            }, &mut failure).await;
            let windows = server.windows.lock().unwrap().clone();
            assert!(!windows.is_empty());
            assert!(windows.iter().all(|w| w.control == mode && w.end > w.start));
            if mode == 0 {
                let fetched = result.expect("normal Medium file delivered");
                // Bluetooth windows are at most 64 chunks (64 KiB): the 16-chunk recovery bootstrap, what is left to the 64-chunk
                // grid, then 64 (this unthrottled fixture is fast, so the rate-sized window is always the 64-chunk cap).
                let expected: Vec<(u64, u64)> = [(0, 16), (16, 64)].into_iter().chain((64..1280).step_by(64).map(|s| (s, s + 64))).collect();
                assert_eq!((fetched.size, fetched.have, fetched.windows), (1_289_645, 1_289_645, expected.len() as u64));
                assert_eq!(received.get_bytes(&hash).unwrap(), bytes);
                assert_eq!(windows.iter().map(|w| (w.start, w.end)).collect::<Vec<_>>(), expected);
                assert!(start.elapsed() >= crate::speed::BLE_MIN_GAP * (expected.len() as u32 - 1), "file windows are paced");
                assert!(windows.iter().all(|w| w.ask == Speed::Medium && w.serve == Speed::Medium));
                println!("fixture=medium_gatt control=0 terminal=verified elapsed_ms={} verified_bytes={verified}", start.elapsed().as_millis());
            } else {
                let error = result.expect_err("controlled refusal/budget stops fetch");
                assert_eq!(blobs::is_too_slow(&error), mode != 3);
                let failure = failure.expect("the original failure must retain its typed origin");
                assert_eq!(failure.kind, match mode {
                    1 => blobs::WindowFailureKind::ProviderRefusal,
                    3 => blobs::WindowFailureKind::Verification,
                    _ => unreachable!(),
                });
                assert_eq!((failure.start_chunk, failure.end_chunk, failure.verified_bytes), (0, 16, 0));
                println!("fixture=medium_gatt diagnostic={failure:?}");
                assert_eq!(verified, 0);
                assert!(!received.has(&hash).unwrap());
                if mode == 1 { assert_eq!(windows.len(), 2, "one relink then typed refusal"); }
                println!("fixture=medium_gatt control={mode} terminal={} elapsed_ms={} verified_bytes={verified}", if mode == 3 { "verification_failure" } else { "typed_too_slow" }, start.elapsed().as_millis());
            }
        }
        // Approved change (Bluetooth: no rate-floor or budget cancel; 120 s stall to Waiting). A window withheld after 64 verified
        // chunks ends the transfer as Waiting (a TooSlow, not a failure) once nothing has verified for the stall, shortened here;
        // the verified windows stay in the store, and a later attempt resumes after them.
        {
            b.request(&ka.public(), "/proof", b"ok", Duration::from_secs(20)).await.unwrap();
            b.speeds().note_probe(&ka.public(), 400);
            a.speeds().note_probe(&kb.public(), 400);
            b.speeds().set_ble_stall(Duration::from_secs(3));
            server.mode.store(2, Ordering::SeqCst);
            server.windows.lock().unwrap().clear();
            let dir = tempfile::tempdir().unwrap();
            let received = Store::open(&dir.path().join("store"), Options::default()).unwrap();
            let start = Instant::now();
            let mut verified = 0;
            let mut failure = None;
            let result = blobs::fetch_diagnosed(&b, &ka.public(), &received, hash, Duration::from_secs(120), |f| verified = f.have, &mut failure).await;
            let error = result.expect_err("a stalled Bluetooth transfer stops");
            assert!(blobs::is_too_slow(&error), "it is Waiting (held back for speed), not a failure");
            let failure = failure.expect("typed origin");
            assert_eq!(failure.kind, blobs::WindowFailureKind::ElapsedBudget);
            assert_eq!((failure.start_chunk, failure.end_chunk, failure.verified_bytes), (64, 128, 64 * 1024));
            assert!(start.elapsed() >= Duration::from_secs(3) && start.elapsed() < WINDOW_BUDGET, "ended by the stall, not the 60 s budget");
            assert_eq!(verified, 64 * 1024, "the verified windows were reported");
            assert!(!received.has(&hash).unwrap());
            // (The middle windows depend on whether the earlier transfer's rate is still inside its 10 s look-back.)
            let asked: Vec<(u64, u64)> = server.windows.lock().unwrap().iter().map(|w| (w.start, w.end)).collect();
            assert_eq!((asked.first().copied(), asked.last().copied()), (Some((0, 16)), Some((64, 128))));
            assert!(asked.windows(2).all(|w| w[0].1 == w[1].0), "contiguous, nothing asked twice");
            // A later attempt resumes after the verified windows (none of them is asked again) and completes.
            server.mode.store(0, Ordering::SeqCst);
            // The short stall was for the stall above; a 64 KiB window over the virtual link may take longer than it.
            b.speeds().set_ble_stall(crate::speed::BLE_STALL);
            server.release.notify_one();
            server.windows.lock().unwrap().clear();
            b.speeds().note_probe(&ka.public(), 400);
            let fetched = blobs::fetch(&b, &ka.public(), &received, hash, Duration::from_secs(120), |_| {}).await.expect("resumed");
            assert_eq!((fetched.size, fetched.have), (1_289_645, 1_289_645));
            assert_eq!(fetched.skipped, 4, "the 64 verified chunks are skipped in four 16-chunk steps (no rate is known yet)");
            assert!(server.windows.lock().unwrap().iter().all(|w| w.start >= 64), "verified windows are not fetched again");
            assert_eq!(received.get_bytes(&hash).unwrap(), bytes);
            b.speeds().set_ble_stall(crate::speed::BLE_STALL);
            println!("fixture=medium_gatt control=2 terminal=waiting_after_stall resumed_skipped={}", fetched.skipped);
        }
        // Approved change: on Bluetooth a slow but moving link (5 KB/s measured) carries on and completes. Without it the measured
        // rate would make the link Slow, and a one second window budget would have refused every window.
        {
            b.request(&ka.public(), "/proof", b"ok", Duration::from_secs(20)).await.unwrap();
            b.speeds().note_probe(&ka.public(), 400);
            b.speeds().note_transfer(&ka.public(), 6 * 1024 * 1024, Duration::from_secs(1200));
            b.speeds().set_window_budget(Duration::from_secs(1));
            server.mode.store(0, Ordering::SeqCst);
            server.windows.lock().unwrap().clear();
            assert!(b.speeds().rate(&ka.public()).is_some_and(|r| r < 8_000.0));
            assert_eq!(b.speeds().ask_speed(&ka.public()), Speed::Medium, "a slow rate does not make Bluetooth Slow");
            let dir = tempfile::tempdir().unwrap();
            let received = Store::open(&dir.path().join("store"), Options::default()).unwrap();
            let fetched = blobs::fetch(&b, &ka.public(), &received, small_hash, Duration::from_secs(120), |_| {}).await.expect("slow but moving Bluetooth completes");
            assert_eq!((fetched.size, fetched.have), (150_000, 150_000));
            assert_eq!(received.get_bytes(&small_hash).unwrap(), small);
            // A 150 000-byte file is a 16-chunk bootstrap and two windows of at most 64 KiB.
            assert!(server.windows.lock().unwrap().len() >= 2);
            b.speeds().set_window_budget(WINDOW_BUDGET);
        }
        let dir = tempfile::tempdir().unwrap();
        let received = Store::open(&dir.path().join("store"), Options::default()).unwrap();
        b.speeds().note_refused(&ka.public());
        let mut failure = None;
        let error = blobs::fetch_diagnosed(&b, &ka.public(), &received, hash, Duration::from_secs(120), |_| {}, &mut failure).await.unwrap_err();
        assert!(blobs::is_too_slow(&error));
        assert_eq!(failure.unwrap().kind, blobs::WindowFailureKind::LocalClass);
        assert_eq!(error.to_string(), "the connection is too slow to carry files");
        let unknown = SecretKey::generate().public();
        let ordinary = b.request(&unknown, "/proof", b"", Duration::from_secs(20)).await.unwrap_err();
        let mut phase = blobs::RequestPhase::Unknown;
        let observed = b.request_diagnosed(&unknown, "/proof", b"", Duration::from_secs(20), &mut phase).await.unwrap_err();
        assert_eq!(phase, blobs::RequestPhase::LinkSetup);
        assert_eq!(ordinary.chain().map(ToString::to_string).collect::<Vec<_>>(), observed.chain().map(ToString::to_string).collect::<Vec<_>>());
        println!("fixture=medium_gatt local_class=typed setup_phase=typed original_error_chain=unchanged");
        server.release.notify_one();
        pump.abort(); let _ = pump.await;
        drop((sa, sb)); a.stop(); b.stop();
    }

}

/// Bluetooth supervision timers fit Cache's 30 s recovery bar. They live in Prns's vendored connection policy (policy.rs); the
/// dead-link signal itself is the platform's GATT disconnect (Prns has no application keepalive).
#[cfg(test)]
mod supervision_tests {
    use personal_rns::interfaces::bluetooth_auto::{
        AndroidHost, BleAddress, BleIdentity, ConnectionPolicy, Endpoint, LinkCapabilities, LocalPeer, PolicyAction, PolicyInput,
        BLE_HW_MTU, DIAL_FAILED_RETRY_TTL_MS, DIAL_PAUSE_MS, DIAL_RETRY_TTL_MS, DUPLICATE_RETRY_TTL_MS, HANDSHAKE_TIMEOUT_MS, SUPPRESS_TTL_MS,
        EstablishedPeer, EstablishedTransport, Origin,
    };
    use personal_rns::interfaces::DiscoveryGroupSet;

    fn policy() -> ConnectionPolicy<2, 8> {
        let mut manager = ConnectionPolicy::<2, 8>::new(LocalPeer {
            identity: BleIdentity::new([1; 16]),
            endpoint: Endpoint::Android(AndroidHost::Android),
            capabilities: LinkCapabilities { l2cap: None, link_mtu: BLE_HW_MTU as u16 },
            discovery_groups: DiscoveryGroupSet::reticulum().hashes(),
        });
        manager.start(&mut |_| {});
        manager
    }

    fn sighting(manager: &mut ConnectionPolicy<2, 8>, now_ms: u64) -> Vec<PolicyAction> {
        let mut actions = Vec::new();
        manager.handle(PolicyInput::Sighting { address: BleAddress::new([9; 6]), now_ms }, &mut |a| actions.push(a));
        actions
    }

    fn addr(byte: u8) -> BleAddress {
        BleAddress::new([byte; 6])
    }

    fn settle(manager: &mut ConnectionPolicy<2, 8>, address: u8, origin: Origin, now_ms: u64) -> Vec<PolicyAction> {
        let mut actions = Vec::new();
        let established = EstablishedPeer {
            identity: BleIdentity::new([2; 16]),
            transport: EstablishedTransport::Native {
                endpoint: Endpoint::Android(AndroidHost::Android),
                capabilities: LinkCapabilities { l2cap: None, link_mtu: BLE_HW_MTU as u16 },
            },
            peer_rssi: None,
        };
        manager.handle(PolicyInput::Settled { address: addr(address), origin, established, now_ms }, &mut |a| actions.push(a));
        actions
    }

    fn sight(manager: &mut ConnectionPolicy<2, 8>, address: u8, now_ms: u64) -> Vec<PolicyAction> {
        let mut actions = Vec::new();
        manager.handle(PolicyInput::Sighting { address: addr(address), now_ms }, &mut |a| actions.push(a));
        actions
    }

    #[test]
    fn a_peer_already_held_is_not_dialled_again_and_a_closed_duplicate_backs_off_a_minute() {
        let mut manager = policy();
        // Peer 2 is held over an inbound link at address 20; its advertising address is 21.
        settle(&mut manager, 20, Origin::Accepted, 0);
        // The advertisement cannot be recognised yet: one dial, which settles as a duplicate and is closed.
        assert_eq!(sight(&mut manager, 21, 10_000), vec![PolicyAction::Dial(addr(21))]);
        assert_eq!(settle(&mut manager, 21, Origin::Dialed, 10_100), vec![PolicyAction::Reject { address: addr(21), dialed: true }]);
        // That address is never dialled again while the link to that peer stands, however long the scan keeps seeing it.
        for step in 1..=30u64 {
            assert!(sight(&mut manager, 21, 10_100 + step * 10_000).is_empty(), "redialled a held peer at step {step}");
        }
        // A rotated advertising address costs one dial, then waits out the duplicate backoff.
        assert_eq!(sight(&mut manager, 22, 400_000), vec![PolicyAction::Dial(addr(22))]);
        assert_eq!(settle(&mut manager, 22, Origin::Dialed, 400_100), vec![PolicyAction::Reject { address: addr(22), dialed: true }]);
        assert!(sight(&mut manager, 23, 400_200).len() <= 1);
        assert!(DUPLICATE_RETRY_TTL_MS >= 60_000);
        // A closed inbound duplicate also backs the address off for the full minute.
        assert_eq!(settle(&mut manager, 24, Origin::Accepted, 500_000), vec![PolicyAction::Reject { address: addr(24), dialed: false }]);
        assert!(sight(&mut manager, 24, 500_000 + DUPLICATE_RETRY_TTL_MS - 1).is_empty());
        // Once the link to the peer is gone the address is dialled again.
        manager.handle(PolicyInput::Closed { identity: BleIdentity::new([2; 16]), address: addr(20) }, &mut |_| {});
        assert_eq!(sight(&mut manager, 21, 700_000), vec![PolicyAction::Dial(addr(21))]);
    }

    #[test]
    fn redial_timers_fit_a_thirty_second_recovery_bar() {
        // A lost peer is dialled again within a few seconds, never after a long backoff.
        assert_eq!(DIAL_FAILED_RETRY_TTL_MS, 5_000, "a failed dial is not retried faster than 5 s: shorter retries add airtime");
        assert!(SUPPRESS_TTL_MS <= 5_000);
        assert!(DIAL_PAUSE_MS <= 5_000);
        // A dial still in flight is not doubled: its retry waits out the whole handshake.
        assert!((HANDSHAKE_TIMEOUT_MS..=10_000).contains(&DIAL_RETRY_TTL_MS));
    }

    #[test]
    fn a_failed_dial_is_retried_on_the_first_sighting_after_the_short_backoff() {
        let mut manager = policy();
        assert_eq!(sighting(&mut manager, 0), vec![PolicyAction::Dial(BleAddress::new([9; 6]))]);
        manager.handle(PolicyInput::DialFailed { address: BleAddress::new([9; 6]), now_ms: 1_000 }, &mut |_| {});
        // Scanning keeps sighting the peer: nothing inside the backoff, a redial as soon as it ends.
        assert!(sighting(&mut manager, 1_000 + DIAL_FAILED_RETRY_TTL_MS - 1).is_empty());
        assert_eq!(sighting(&mut manager, 1_000 + DIAL_FAILED_RETRY_TTL_MS), vec![PolicyAction::Dial(BleAddress::new([9; 6]))]);
    }
}

/// GATT fragments are sized from the negotiated ATT MTU (Android reports it through `set_gatt_mtu`; Apple asks CoreBluetooth).
#[cfg(test)]
mod gatt_fragment_tests {
    use personal_rns::interfaces::bluetooth_auto::{fragments_of, Reassembler, BLE_WIRE_FRAME_LEN, FRAGMENT_HEADER_LEN};
    use prns_ffi::bluetooth_auto::android::{gatt_fragment_len, AndroidBleBridge};

    #[test]
    fn a_fragment_carries_what_one_att_write_carries_up_to_512() {
        assert_eq!(gatt_fragment_len(185), 182);
        assert_eq!(gatt_fragment_len(247), 244);
        assert_eq!(gatt_fragment_len(23), 20);
        assert_eq!(gatt_fragment_len(515), 512);
        assert_eq!(gatt_fragment_len(517), 512);
        assert_eq!(gatt_fragment_len(4096), 512);
    }

    #[test]
    fn an_unknown_or_unusable_mtu_falls_back_to_180() {
        for mtu in [0, 1, 3, 8] {
            assert_eq!(gatt_fragment_len(mtu), 180, "mtu {mtu}");
        }
        // 3 bytes of ATT header plus a fragment header and one byte is the least that carries anything.
        assert_eq!(gatt_fragment_len(3 + FRAGMENT_HEADER_LEN + 1), FRAGMENT_HEADER_LEN + 1);
    }

    #[test]
    fn every_mtu_gives_a_fragment_that_fits_and_reassembles_a_whole_frame() {
        let frame: Vec<u8> = (0..BLE_WIRE_FRAME_LEN).map(|i| i as u8).collect();
        for mtu in [0, 23, 100, 185, 244, 517, 1000] {
            let len = gatt_fragment_len(mtu);
            assert!(len > FRAGMENT_HEADER_LEN && len <= 512);
            if mtu >= 23 { assert!(len + 3 <= mtu, "one fragment fits one ATT write at mtu {mtu}"); }
            let mut reassembler = Reassembler::<600>::new();
            let mut out = None;
            for fragment in fragments_of(&frame, len) {
                let mut buf = [0u8; 512];
                let n = fragment.encode(&mut buf).unwrap();
                assert!(n <= len, "fragment of {n} bytes over the {len} limit");
                let decoded = personal_rns::interfaces::bluetooth_auto::Fragment::decode(&buf[..n]).unwrap();
                if let Some(done) = reassembler.absorb(&decoded) { out = Some(done.to_vec()); }
            }
            assert_eq!(out.as_deref(), Some(&frame[..]), "mtu {mtu}");
        }
    }

    #[test]
    fn reporting_an_mtu_for_a_link_that_is_not_up_is_harmless() {
        AndroidBleBridge::new().set_gatt_mtu(7, 517);
    }
}
