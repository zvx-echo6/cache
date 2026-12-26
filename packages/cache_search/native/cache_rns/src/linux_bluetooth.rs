//! Linux owns its BlueZ adapter inside the same Reticulum node as IP carriers. Failure to open Bluetooth never tears down IP.

use std::future::Future;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::{anyhow, Result};
use cache_store::keys::SecretKey;
use personal_rns::interfaces::bluetooth_auto::{BleIdentity, BlueZHost, Endpoint, LinkCapabilities, Psm, BLE_HW_MTU};
use personal_rns::interfaces::{ConnectionState, InterfaceId, InterfaceKind, InterfaceStatus};
use personal_rns::prelude::PrnsNodeHandle;
use prns_interfaces_tokio::bluetooth_auto::{
    BluerBackend, BluerHealth, BluerStatus, BluetoothAuto, BluetoothAutoStatus,
};
#[cfg(feature = "diagnostics")]
use tracing::Instrument;

const CONTROL_PSM: u16 = 0x0083; // Same control PSM as PRNS's Linux AutoBle host.
const OPEN_TIMEOUT: Duration = Duration::from_secs(12);
const START_TIMEOUT: Duration = Duration::from_secs(20);
const START_TIMEOUT_MESSAGE: &str =
    "Bluetooth adapter did not become ready; check the BlueZ service and adapter access";

pub struct LinuxSession {
    handle: u64,
    started: Instant,
    node: PrnsNodeHandle,
    state: Arc<Mutex<State>>,
    preparation: tokio::task::JoinHandle<()>,
    #[cfg(feature = "internal-acceptance")]
    fault: Option<Arc<crate::internal_fault::FaultGate>>,
}

#[derive(Default)]
struct State {
    interface: Option<InterfaceId>,
    status: Option<BluetoothAutoStatus>,
    adapter: Option<BluerStatus>,
    error: Option<String>,
    closed: bool,
}

pub struct LinuxHealth {
    pub peers: usize,
    pub ready: bool,
    pub terminal: bool,
    pub message: Option<String>,
    pub gatt: &'static str,
    pub advertising: &'static str,
    pub discovery: &'static str,
    pub l2cap: &'static str,
}

fn linux_health(
    adapter: BluerHealth,
    started: Instant,
    now: Instant,
    supervisor_up: bool,
    peers: usize,
    startup_error: Option<String>,
) -> LinuxHealth {
    let timed_out = adapter.startup_timed_out(started, START_TIMEOUT, now, peers);
    let terminal = adapter.terminal_reason.is_some() || timed_out;
    let message = adapter.failure_reason().map(str::to_owned)
        .or(startup_error)
        .or_else(|| timed_out.then(|| START_TIMEOUT_MESSAGE.to_owned()));
    LinuxHealth {
        peers,
        ready: !terminal && supervisor_up && adapter.ready(),
        terminal,
        message,
        gatt: if terminal { "failed" } else { adapter.gatt() },
        advertising: if terminal { "failed" } else { adapter.advertising() },
        discovery: if terminal { "failed" } else { adapter.discovery() },
        l2cap: if terminal { "failed" } else { adapter.l2cap() },
    }
}

impl LinuxSession {
    /// Opening D-Bus is asynchronous and bounded. The returned handle identifies only this session, not a ready radio.
    pub fn attach(node: &crate::RnsNode, device: &SecretKey) -> Result<Self> {
        Self::attach_with(node, device, |psm, identity| async move {
            BluerBackend::open(psm, identity).await.map_err(|_| {
                "Bluetooth adapter or BlueZ service unavailable; check that Bluetooth is connected and the Cache service has access".to_owned()
            })
        })
    }

    fn attach_with<F>(
        node: &crate::RnsNode,
        device: &SecretKey,
        open: impl FnOnce(Psm, BleIdentity) -> F + Send + 'static,
    ) -> Result<Self>
    where
        F: Future<Output = std::result::Result<BluerBackend, String>> + Send + 'static,
    {
        let handle = super::new_handle()?;
        let started = Instant::now();
        let psm = Psm::new(CONTROL_PSM).ok_or_else(|| anyhow!("Invalid Linux Bluetooth control PSM"))?;
        #[cfg(feature = "diagnostics")]
        let diagnostic = tracing::info_span!(target: "cache::diagnostics", "ble_adapter", operationCode=1u64,
            adapterGeneration=handle, nodeGeneration=node.diagnostic_generation, objectKindCode=3u64, objectGeneration=handle);
        let state = Arc::new(Mutex::new(State::default()));
        let preparing = state.clone();
        let host = node.handle.clone();
        let identity = super::identity(device);
        // cache: group-only-links. A Linux device always enforces its circles: with none set it advertises nothing and links to no one,
        // until the engine gives it circles ([`crate::RnsNode::set_circles`]).
        let meet = node.meet_handle();
        if meet.get().is_none() {
            meet.set(crate::CircleSet::new([], device));
        }
        let observer = node.connector_observer();
        #[cfg(feature = "internal-acceptance")]
        let fault = crate::internal_fault::FaultGate::new(crate::internal_fault::Kind::Bluetooth);
        #[cfg(feature = "internal-acceptance")]
        let preparing_fault = fault.clone();
        let work = async move {
            let opened = tokio::time::timeout(OPEN_TIMEOUT, open(psm, identity)).await;
            let mut backend = match opened {
                Ok(Ok(backend)) => backend,
                failure => {
                    let error = match failure {
                        Ok(Err(error)) => error,
                        _ => "Bluetooth adapter did not respond; check the BlueZ service".to_owned(),
                    };
                    let mut state = preparing.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                    if !state.closed { state.error = Some(error); }
                    return;
                }
            };
            backend.set_meet_handle(meet.clone()); // cache: group-only-links
            let adapter = backend.status();
            let supervisor = BluetoothAuto::<_, { BluerBackend::MAX_PEERS }>::new(
                backend, identity, Endpoint::BlueZ(BlueZHost::Linux),
                LinkCapabilities { l2cap: Some(psm), link_mtu: BLE_HW_MTU as u16 },
            );
            let mut state = preparing.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.closed { return; }
            let status = supervisor.status();
            status.set_connector_observer(observer);
            status.set_meet_handle(meet); // cache: group-only-links
            #[cfg(feature = "internal-acceptance")]
            if let Some(gate) = preparing_fault {
                status.set_data_filter(Arc::new(move |rx, n, accepted| {
                    if accepted { gate.observe_accepted(n); false } else { gate.drop_bytes(rx, n) }
                }));
            }
            state.adapter = Some(adapter);
            state.status = Some(status);
            state.interface = Some(host.supervise(supervisor).id());
        };
        #[cfg(feature = "diagnostics")]
        let preparation = tokio::spawn(work.instrument(diagnostic));
        #[cfg(not(feature = "diagnostics"))]
        let preparation = tokio::spawn(work);
        Ok(Self {
            handle, started, node: node.handle.clone(), state, preparation,
            #[cfg(feature = "internal-acceptance")]
            fault,
        })
    }

    pub fn handle(&self) -> u64 { self.handle }

    pub fn peers(&self) -> usize {
        self.node.interfaces().iter().filter(|s| {
            s.id.kind() == Some(InterfaceKind::BluetoothPeer)
                && matches!(s.connection, ConnectionState::Connected | ConnectionState::Degraded)
        }).count()
    }

    /// Ready means a usable host adapter, even before a peer arrives. Peer authentication is reported by the sync engine.
    pub fn health(&self) -> LinuxHealth {
        let state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let peers = self.peers();
        let adapter = state.adapter.as_ref().map_or_else(BluerHealth::default, BluerStatus::snapshot);
        let supervisor_up = !state.closed && state.status.as_ref().is_some_and(|s| matches!(
            s.connection(), ConnectionState::Connected | ConnectionState::Degraded | ConnectionState::Disconnected
        ));
        let startup_error = state.error.clone().or_else(|| {
            state.status.as_ref().and_then(InterfaceStatus::failure_reason).map(str::to_owned)
        });
        linux_health(adapter, self.started, Instant::now(), supervisor_up, peers, startup_error)
    }

    #[cfg(feature = "internal-acceptance")]
    pub fn internal_target(&self) -> Option<Arc<crate::internal_fault::FaultGate>> { self.fault.clone() }
}

impl Drop for LinuxSession {
    fn drop(&mut self) {
        #[cfg(feature = "internal-acceptance")]
        if let Some(gate) = &self.fault { gate.retire(); }
        let mut state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        state.closed = true;
        self.preparation.abort();
        if let Some(interface) = state.interface.take() { self.node.forget_interface(interface); }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Asker, BoxFut, Config, Handler, RnsNode};
    use std::sync::atomic::{AtomicBool, Ordering};

    struct NoRequests;
    impl Handler for NoRequests {
        fn request(&self, _: Asker, _: &str, _: Vec<u8>) -> BoxFut<Result<Vec<u8>>> {
            Box::pin(async { Err(anyhow!("no peer in this test")) })
        }
        fn notify(&self, _: cache_store::keys::PublicKey, _: Vec<u8>) {}
    }

    async fn node(key: &SecretKey) -> RnsNode {
        RnsNode::start(Config {
            device: key.clone(), interfaces: vec![], peers: vec![], wifi_group: None,
            paths: vec![], open_paths: vec![], max_bytes: 1024, blobs: None, pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
        }, Arc::new(NoRequests)).await.unwrap()
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn denied_bluez_open_is_unavailable_without_attaching_a_portable_bridge() {
        let key = SecretKey::generate();
        let node = node(&key).await;
        let before = node.handle.interfaces().len();
        let session = LinuxSession::attach_with(&node, &key, |_, _| async { Err("D-Bus access denied".to_owned()) }).unwrap();
        tokio::time::timeout(Duration::from_secs(2), async {
            while session.health().message.is_none() { tokio::task::yield_now().await; }
        }).await.unwrap();
        assert!(!session.health().ready);
        assert_eq!(session.health().message.as_deref(), Some("D-Bus access denied"));
        assert!(super::super::android_bridge(session.handle()).is_none());
        assert_eq!(node.handle.interfaces().len(), before, "a failed adapter leaves the rest of the node alone");
        assert_eq!(session.peers(), 0);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_failed_open_reports_failed_while_a_pending_open_does_not() {
        let key = SecretKey::generate();
        let node = node(&key).await;
        let pending = LinuxSession::attach_with(&node, &key, |_, _| std::future::pending()).unwrap();
        assert_eq!(pending.health().message, None);
        assert!(!pending.health().ready);
        let failed = LinuxSession::attach_with(&node, &key, |_, _| async { Err("no adapter".to_owned()) }).unwrap();
        tokio::time::timeout(Duration::from_secs(2), async {
            while failed.health().message.is_none() { tokio::task::yield_now().await; }
        }).await.unwrap();
        assert!(!failed.health().ready);
        assert_ne!(failed.handle(), pending.handle());
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn retiring_a_preparing_linux_session_cancels_only_its_own_open() {
        struct Dropped(Arc<AtomicBool>);
        impl Drop for Dropped { fn drop(&mut self) { self.0.store(true, Ordering::SeqCst); } }
        let key = SecretKey::generate();
        let node = node(&key).await;
        let started = Arc::new(AtomicBool::new(false));
        let retired = Arc::new(AtomicBool::new(false));
        let opening = started.clone();
        let closed = retired.clone();
        let session = LinuxSession::attach_with(&node, &key, move |_, _| async move {
            let _guard = Dropped(closed);
            opening.store(true, Ordering::SeqCst);
            std::future::pending().await
        }).unwrap();
        tokio::time::timeout(Duration::from_secs(2), async {
            while !started.load(Ordering::SeqCst) { tokio::task::yield_now().await; }
        }).await.unwrap();
        let first_handle = session.handle();
        drop(session);
        tokio::time::timeout(Duration::from_secs(2), async {
            while !retired.load(Ordering::SeqCst) { tokio::task::yield_now().await; }
        }).await.unwrap();
        let replacement = LinuxSession::attach_with(&node, &key, |_, _| async { Err("no adapter".to_owned()) }).unwrap();
        assert_ne!(first_handle, replacement.handle());
        assert!(!replacement.health().ready);
    }

    #[test]
    fn late_readiness_and_live_peers_each_prevent_startup_timeout() {
        let started = Instant::now();
        let late = started + START_TIMEOUT + Duration::from_secs(1);
        let mut adapter = BluerHealth::default();
        assert!(!linux_health(adapter, started, late, true, 2, None).terminal);
        adapter.first_ready_at = Some(late);
        assert!(!linux_health(adapter, started, late, true, 2, None).terminal);
        assert!(!linux_health(adapter, started, late, true, 0, None).terminal);
        adapter.terminal_reason = Some("org.bluez exited");
        assert!(linux_health(adapter, started, late, true, 2, None).terminal);
    }

    #[test]
    fn startup_timeout_requires_no_readiness_or_live_peers() {
        let started = Instant::now();
        let adapter = BluerHealth::default();
        assert!(!linux_health(adapter, started, started, false, 0, None).terminal);
        let health = linux_health(adapter, started, started + START_TIMEOUT, false, 0, None);
        assert!(health.terminal);
        assert_eq!(health.message.as_deref(), Some(START_TIMEOUT_MESSAGE));
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn repeated_linux_session_reads_keep_two_connected_peer_interfaces() {
        use personal_rns::interfaces::bluetooth_auto::{
            AdvertisingMode, AndroidHost, BleAddress, BleBackend, BleEvent, BleLink, BleSink,
            BleSource, Control, DialOutcome, L2capPlan, PeerDiscoveryGroups, PeerProtocol,
        };

        struct IdleLink;
        impl BleSource for IdleLink {
            type Error = std::io::Error;
            async fn recv_frame(&mut self, _: &mut [u8]) -> std::io::Result<usize> {
                std::future::pending().await
            }
        }
        impl BleSink for IdleLink {
            type Error = std::io::Error;
            async fn send_frame(&mut self, _: &[u8]) -> std::io::Result<()> { Ok(()) }
        }

        struct InboundPeer(u8);
        impl BleLink for InboundPeer {
            type Error = std::io::Error;
            type Source = IdleLink;
            type Sink = IdleLink;

            fn peer_protocol(&self) -> PeerProtocol { PeerProtocol::Native }
            fn address(&self) -> BleAddress { BleAddress::new([self.0; 6]) }
            async fn control_send(&mut self, _: &Control) -> std::io::Result<()> { Ok(()) }
            async fn control_recv(&mut self) -> std::io::Result<Control> {
                Ok(Control::Hello {
                    identity: BleIdentity::new([self.0; 16]),
                    endpoint: Endpoint::Android(AndroidHost::Android),
                    capabilities: LinkCapabilities { l2cap: None, link_mtu: 512 },
                    peer_rssi: None,
                    discovery_groups: PeerDiscoveryGroups::LegacyReticulum,
                })
            }
            async fn upgrade(&mut self, _: &L2capPlan) -> std::io::Result<()> {
                unreachable!("the fixture uses the GATT data path")
            }
            fn into_data(self) -> (IdleLink, IdleLink) { (IdleLink, IdleLink) }
        }

        struct InboundPeers(std::array::IntoIter<u8, 2>);
        impl BleBackend<8> for InboundPeers {
            type Error = std::io::Error;
            type Link = InboundPeer;

            async fn set_advertising(&mut self, _: AdvertisingMode) -> std::io::Result<()> { Ok(()) }
            async fn next_event(&mut self) -> BleEvent<InboundPeer> {
                match self.0.next() {
                    Some(id) => BleEvent::Inbound(InboundPeer(id)),
                    None => std::future::pending().await,
                }
            }
            async fn dial(&mut self, _: BleAddress) -> DialOutcome { DialOutcome::UnknownPeer }
        }

        let key = SecretKey::generate();
        let node = node(&key).await;
        let session = LinuxSession::attach_with(&node, &key, |_, _| std::future::pending()).unwrap();
        let _supervisor = node.handle.supervise(BluetoothAuto::<_, 8>::new(
            InboundPeers([1, 2].into_iter()),
            BleIdentity::new([3; 16]),
            Endpoint::BlueZ(BlueZHost::Linux),
            LinkCapabilities { l2cap: None, link_mtu: 512 },
        ));
        tokio::time::timeout(Duration::from_secs(2), async {
            while session.peers() != 2 { tokio::task::yield_now().await; }
        }).await.unwrap();
        let handle = session.handle();
        for _ in 0..10 {
            assert_eq!(session.health().discovery, "retrying");
            assert!(!session.health().terminal);
            assert_eq!(session.handle(), handle);
            assert_eq!(session.peers(), 2);
        }
    }
}
