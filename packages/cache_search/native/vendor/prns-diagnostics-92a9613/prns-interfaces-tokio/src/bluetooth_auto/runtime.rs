use std::collections::HashMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures_util::stream::FuturesUnordered;
use futures_util::StreamExt;
use tokio::sync::{mpsc, watch, Mutex as AsyncMutex};
use tokio::time::Instant;

use prns_core::interfaces::bluetooth_auto::{
    self as contract, BleAddress, BleIdentity, CloseReason, DiscoveryGroupSet, EstablishedPeer,
    EstablishedTransport, Handshake, HandshakeFailureKind, HandshakeOutcome, HandshakeRole,
    LinkCapabilities, LocalPeer, PeerProtocol,
};
use prns_core::interfaces::bluetooth_auto::{
    role_for, ConnectionPolicy, PolicyAction, PolicyInput,
};
use prns_core::interfaces::bluetooth_auto::{
    AdvertisingMode, BleBackend, BleEvent, BleLink, BleSink, BleSource, Origin, RadioMode,
    ScanningMode,
};
use prns_core::interfaces::bluetooth_auto::{Endpoint, L2capPlan};

#[cfg(feature="cache-diagnostics")]
use tracing::Instrument;
#[cfg(feature="cache-diagnostics")]
static DIAGNOSTIC_OBJECTS:std::sync::atomic::AtomicU64=std::sync::atomic::AtomicU64::new(0);
#[cfg(feature="cache-diagnostics")]
fn diagnostic_object()->u64 {
    DIAGNOSTIC_OBJECTS.try_update(Ordering::AcqRel,Ordering::Relaxed,|n|(n<((1u64<<53)-1)).then_some(n+1)).ok().map(|n|n+1).unwrap_or(0)
}

const DIAL_TRACK: usize = 16;
// cache: group-only-links. How often a stranger link checks that its Nearby page is still open.
const NEARBY_WATCH_EVERY: Duration = Duration::from_millis(500);
const RECENT_MEMBER_GRACE: Duration = Duration::from_secs(3);
use prns_core::interfaces::{
    ConfiguredInterfacePolicy, ConnectionState, DiscoveryGroupApplyOutcome,
    EffectiveInterfacePolicy, InterfaceDescriptor, InterfaceId, InterfaceKind, InterfaceStatus,
    TransferRates, DEFAULT_DISCOVERY_GROUP_HASH,
};
use prns_runtime::manifold::driver::TokioInterfaceStatus;
use prns_runtime::manifold::interface_seam::{
    Interface, InterfaceSeam, OutboundDisposition, OutboundDropReason,
};
use prns_runtime::runtime::{AttachedInterface, Fleet, InterfaceSupervisor};

use contract::{send_frame_duplex, BleDuplexOutcome, BleFrameForwarder};

#[cfg(feature="internal-acceptance")]
type AcceptanceFilter=Arc<dyn Fn(bool,usize,bool)->bool+Send+Sync>;
struct PeerInbound<'a, Seam> {
    seam: &'a mut Seam,
    status: &'a TokioInterfaceStatus,
    #[cfg(feature="internal-acceptance")]
    filter:Option<AcceptanceFilter>,
}

impl<Seam: InterfaceSeam> BleFrameForwarder for PeerInbound<'_, Seam> {
    type Error = core::convert::Infallible;

    async fn forward(&mut self, frame: &[u8]) -> Result<(), Self::Error> {
        self.status.add_rx(frame.len() as u64);
        #[cfg(feature="internal-acceptance")]
        if let Some(filter)=&self.filter {if filter(true,frame.len(),false){return Ok(());}filter(true,frame.len(),true);}
        self.seam.next_inbound(frame).await;
        Ok(())
    }
}

struct ClosedSignal {
    identity: BleIdentity,
    address: BleAddress,
    sink: mpsc::UnboundedSender<PeerClosed>,
}

struct PeerClosed {
    #[cfg(feature="cache-diagnostics")]
    diagnostic_operation:Option<tracing::Span>,
    identity: BleIdentity,
    address: BleAddress,
    status: TokioInterfaceStatus,
}

impl PeerClosed {
    fn matches(&self, address: BleAddress, status: &TokioInterfaceStatus) -> bool {
        self.address == address && self.status.same_instance(status)
    }
}

pub struct BluetoothPeer<Src, Snk> {
    #[cfg(feature="cache-diagnostics")]
    diagnostic_object:u64,
    id: InterfaceId,
    identity: BleIdentity,
    source: Src,
    sink: Snk,
    channel_tag: [u8; 16],
    policy: EffectiveInterfacePolicy,
    status: TokioInterfaceStatus,
    closed: Option<ClosedSignal>,
    #[cfg(feature="internal-acceptance")]
    filter:Option<AcceptanceFilter>,
}

impl<Src: BleSource, Snk: BleSink> BluetoothPeer<Src, Snk> {
    pub fn new(identity: BleIdentity, source: Src, sink: Snk) -> Self {
        Self::with_policy(
            identity,
            source,
            sink,
            contract::defaults_for_bitrate(contract::BLE_BITRATE_GUESS_BPS)
                .configured(ConfiguredInterfacePolicy::default()),
        )
    }

    pub fn with_policy(
        identity: BleIdentity,
        source: Src,
        sink: Snk,
        policy: EffectiveInterfacePolicy,
    ) -> Self {
        let channel_tag = *identity.as_bytes();
        let id = InterfaceId::from_channel_tag(InterfaceKind::BluetoothPeer, &channel_tag);
        Self {
            #[cfg(feature="cache-diagnostics")]
            diagnostic_object:diagnostic_object(),
            id,
            identity,
            source,
            sink,
            channel_tag,
            policy,
            status: TokioInterfaceStatus::new_unaccounted(id, ConnectionState::Connected),
            closed: None,
            #[cfg(feature="internal-acceptance")]
            filter:None,
        }
    }

    #[cfg(feature="internal-acceptance")]
    fn with_filter(mut self,filter:Option<AcceptanceFilter>)->Self{self.filter=filter;self}
    fn report_close_to(
        mut self,
        address: BleAddress,
        sink: mpsc::UnboundedSender<PeerClosed>,
    ) -> Self {
        self.closed = Some(ClosedSignal {
            identity: self.identity,
            address,
            sink,
        });
        self
    }

    #[must_use]
    pub fn id(&self) -> InterfaceId {
        self.id
    }

    #[must_use]
    pub fn identity(&self) -> BleIdentity {
        self.identity
    }

    #[must_use]
    pub fn status(&self) -> TokioInterfaceStatus {
        self.status.clone()
    }
}

impl<Src: BleSource, Snk: BleSink> Interface for BluetoothPeer<Src, Snk> {
    const HW_MTU: usize = contract::BLE_HW_MTU;
    const KIND: InterfaceKind = InterfaceKind::BluetoothPeer;

    fn descriptor(&self) -> InterfaceDescriptor {
        self.policy.descriptor(self.id)
    }

    fn channel_tag(&self) -> &[u8] {
        &self.channel_tag
    }

    async fn run<Seam: InterfaceSeam>(mut self, mut seam: Seam) {
        let mut buf = [0u8; contract::BLE_WIRE_FRAME_LEN];
        let mut pending_outbound = [0u8; contract::BLE_WIRE_FRAME_LEN];
        #[cfg(feature="cache-diagnostics")]
        let mut diagnostic_close=None;
        loop {
            #[cfg(feature="cache-diagnostics")]
            let diagnostic_receive=tracing::info_span!(target:"cache::diagnostics","ble_receive",operationCode=6u64,objectKindCode=9u64,objectGeneration=self.diagnostic_object,inbound=true);
            let receive=contract::receive_frame(&mut self.source,&mut buf);
            #[cfg(feature="cache-diagnostics")]
            let receive=receive.instrument(diagnostic_receive.clone());
            tokio::select! {
                received = receive => {
                    let frame = match received {
                        Ok(frame) => frame,
                        Err(error) => {
                            #[cfg(feature="cache-diagnostics")]
                            {diagnostic_close=Some(diagnostic_receive.clone());}
                            #[cfg(feature="cache-diagnostics")]
                            tracing::info!(target:"cache::diagnostics",parent:&diagnostic_receive,operationCode=6u64,phaseCode=6u64,outcomeCode=2u64,reasonCode=50u64);
                            crate::diagnostic_log::warn!(
                                "bluetooth: peer {:?} receive closed: {error:?}",
                                self.identity
                            );
                            break;
                        }
                    };
                    if frame.is_empty() {
                        continue;
                    }
                    #[cfg(feature="cache-diagnostics")]
                    tracing::info!(target:"cache::diagnostics",parent:&diagnostic_receive,operationCode=6u64,phaseCode=4u64,outcomeCode=0u64,reasonCode=0u64,bytes=frame.len() as u64,inbound=true);
                    self.status.add_rx(frame.len() as u64);
                    #[cfg(feature="internal-acceptance")]
                    if let Some(filter)=&self.filter {if filter(true,frame.len(),false){continue;}filter(true,frame.len(),true);}
                    seam.next_inbound(frame).await;
                }
                outbound = seam.next_outbound() => {
                    #[cfg(feature="cache-diagnostics")]
                    tracing::info!(target:"cache::diagnostics",parent:&diagnostic_receive,operationCode=6u64,phaseCode=6u64,outcomeCode=4u64,reasonCode=0u64);
                    if outbound.is_empty() {
                        continue;
                    }
                    let outbound_len = outbound.len();
                    if outbound_len > pending_outbound.len() {
                        seam.complete_outbound(OutboundDisposition::Dropped(OutboundDropReason::Rejected));
                        break;
                    }
                    pending_outbound[..outbound_len].copy_from_slice(outbound);
                    seam.accept_outbound_custody();
                    #[cfg(feature="internal-acceptance")]
                    if self.filter.as_ref().is_some_and(|f|f(false,outbound_len,false)){seam.complete_outbound(OutboundDisposition::Sent);continue;}
                    #[cfg(feature="cache-diagnostics")]
                    let diagnostic_send=tracing::info_span!(target:"cache::diagnostics","ble_send",operationCode=6u64,objectKindCode=9u64,objectGeneration=self.diagnostic_object,inbound=false);
                    let send=send_frame_duplex(
                        &mut self.source, &mut self.sink,
                        &pending_outbound[..outbound_len], &mut buf,
                        PeerInbound { seam: &mut seam, status: &self.status,
                            #[cfg(feature="internal-acceptance")]
                            filter:self.filter.clone(),
                        },
                    );
                    #[cfg(feature="cache-diagnostics")]
                    let send=send.instrument(diagnostic_send.clone());
                    let result = match send.await {
                        BleDuplexOutcome::Finished(result) => result,
                        BleDuplexOutcome::ForwardFailed(never) => match never {},
                        BleDuplexOutcome::ReceiveFailed(error) => {
                            #[cfg(feature="cache-diagnostics")]
                            {diagnostic_close=Some(diagnostic_send.clone());}
                            seam.complete_outbound(OutboundDisposition::Dropped(OutboundDropReason::TransportFailure));
                            crate::diagnostic_log::warn!(
                                "bluetooth: peer {:?} receive closed during send: {error:?}",
                                self.identity
                            );
                            break;
                        }
                        BleDuplexOutcome::InvalidReceiveLength(length) => {
                            #[cfg(feature="cache-diagnostics")]
                            {diagnostic_close=Some(diagnostic_send.clone());}
                            seam.complete_outbound(OutboundDisposition::Dropped(OutboundDropReason::TransportFailure));
                            crate::diagnostic_log::warn!(
                                "bluetooth: peer {:?} reported invalid receive length {length} during send",
                                self.identity
                            );
                            break;
                        }
                    };
                    if let Err(error) = result {
                        #[cfg(feature="cache-diagnostics")]
                        {diagnostic_close=Some(diagnostic_send.clone());}
                        #[cfg(feature="cache-diagnostics")]
                        tracing::info!(target:"cache::diagnostics",parent:&diagnostic_send,operationCode=6u64,phaseCode=6u64,outcomeCode=2u64,reasonCode=51u64);
                        seam.complete_outbound(OutboundDisposition::Dropped(OutboundDropReason::TransportFailure));
                        crate::diagnostic_log::warn!(
                            "bluetooth: peer {:?} send closed: {error:?}",
                            self.identity
                        );
                        break;
                    }
                    #[cfg(feature="cache-diagnostics")]
                    tracing::info!(target:"cache::diagnostics",parent:&diagnostic_send,operationCode=6u64,phaseCode=4u64,outcomeCode=0u64,reasonCode=0u64,bytes=outbound_len as u64,inbound=false);
                    self.status.add_tx(outbound_len as u64);
                    #[cfg(feature="internal-acceptance")]
                    if let Some(filter)=&self.filter{filter(false,outbound_len,true);}
                    seam.complete_outbound(OutboundDisposition::Sent);
                }
            }
        }
        let closed = self
            .closed
            .take()
            .map(|signal| (signal, self.status.clone()));
        drop(self);
        if let Some((
            ClosedSignal {
                identity,
                address,
                sink,
            },
            status,
        )) = closed
        {
            let _ = sink.send(PeerClosed {
                #[cfg(feature="cache-diagnostics")]
                diagnostic_operation:diagnostic_close,
                identity,
                address,
                status,
            });
            std::future::pending::<()>().await;
        }
    }
}

impl<Src: BleSource, Snk: BleSink> prns_core::interfaces::ReportsStatus
    for BluetoothPeer<Src, Snk>
{
    fn status_view(&self) -> Option<prns_core::interfaces::StatusView> {
        let status = self.status.clone();
        Some(std::sync::Arc::new(move || {
            std::vec![prns_core::interfaces::InterfaceVitals::of(&status)]
        }))
    }

    fn connection_view(&self) -> Option<prns_core::interfaces::ConnectionView> {
        Some(prns_core::interfaces::ConnectionView::of(
            self.status.clone(),
        ))
    }
}

struct MemberPolicy {
    policy: EffectiveInterfacePolicy,
    // cache: group-only-links. The stranger-link slot, when this member is a Nearby exception link.
    nearby: Option<contract::NearbyGuard>,
    #[cfg(feature="internal-acceptance")]
    data_filter: Option<AcceptanceFilter>,
}

struct TokioMember {
    // cache: group-only-links. Holds the stranger-link slot for as long as the member lives.
    #[allow(dead_code)]
    nearby: Option<contract::NearbyGuard>,
    attached: AttachedInterface,
    status: TokioInterfaceStatus,
    address: BleAddress,
    retirement_witness: Box<dyn Fn() -> bool + Send + Sync>,
}

struct HandshakeDone<L: BleLink> {
    #[cfg(feature="cache-diagnostics")]
    diagnostic_operation:tracing::Span,
    address: BleAddress,
    origin: Origin,
    outcome: Result<(EstablishedPeer, L), HandshakeFailure>,
    // cache: group-only-links
    /// The identity this device showed in the greeting (a rotating one when circles are set).
    local_identity: BleIdentity,
    /// The stranger-link slot, when this link is a Nearby exception link (a stranger with its page open).
    nearby: Option<contract::NearbyGuard>,
}

type HandshakeQueue<L> = FuturesUnordered<Pin<Box<dyn Future<Output = HandshakeDone<L>>>>>;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum HandshakeFailure {
    Timeout,
    MissingColumbaIdentity,
    ColumbaIdentitySend,
    InitialSend,
    Recv,
    ReplySend,
    Aborted(CloseReason),
}

#[cfg(feature="cache-diagnostics")]
fn handshake_reason(reason:HandshakeFailure)->u64 {
    match reason {
        HandshakeFailure::Timeout=>24,
        HandshakeFailure::InitialSend|HandshakeFailure::ColumbaIdentitySend=>22,
        HandshakeFailure::Recv|HandshakeFailure::MissingColumbaIdentity=>21,
        HandshakeFailure::ReplySend=>23,
        HandshakeFailure::Aborted(CloseReason::SelfConnection)=>25,
        HandshakeFailure::Aborted(CloseReason::DuplicateLink)=>32,
        HandshakeFailure::Aborted(CloseReason::Incompatible)=>1,
    }
}

enum Step<L: BleLink> {
    Event(BleEvent<L>),
    Handshake(HandshakeDone<L>),
    Closed(PeerClosed),
    Disabled,
    DiscoveryGroups(DiscoveryGroupSet),
}

pub struct BluetoothAuto<B, const MAX_PEERS: usize, S = super::TokioFairBleEvents> {
    #[cfg(feature="cache-diagnostics")]
    diagnostic_object:u64,
    backend: B,
    local: LocalPeer,
    policy: EffectiveInterfacePolicy,
    status: BluetoothAutoStatus,
    event_selector: S,
}

impl<B, const MAX_PEERS: usize> BluetoothAuto<B, MAX_PEERS>
where
    B: BleBackend<MAX_PEERS>,
{
    pub fn new(
        backend: B,
        identity: BleIdentity,
        endpoint: Endpoint,
        capabilities: LinkCapabilities,
    ) -> Self {
        Self::with_status(
            backend,
            identity,
            endpoint,
            capabilities,
            BluetoothAutoStatus::new(),
        )
    }

    pub(crate) fn with_status(
        backend: B,
        identity: BleIdentity,
        endpoint: Endpoint,
        capabilities: LinkCapabilities,
        status: BluetoothAutoStatus,
    ) -> Self {
        let discovery_groups = status.discovery_groups();
        Self {
            #[cfg(feature="cache-diagnostics")]
            diagnostic_object:diagnostic_object(),
            backend,
            local: LocalPeer {
                identity,
                endpoint,
                capabilities,
                discovery_groups: discovery_groups.hashes(),
            },
            policy: contract::defaults_for_bitrate(contract::BLE_BITRATE_GUESS_BPS)
                .configured(ConfiguredInterfacePolicy::default()),
            status,
            event_selector: super::TokioFairBleEvents,
        }
    }
}

impl<B, const MAX_PEERS: usize, S> BluetoothAuto<B, MAX_PEERS, S> {
    #[must_use]
    pub fn with_policy(mut self, policy: EffectiveInterfacePolicy) -> Self {
        self.policy = policy;
        self
    }

    /// Replaces only supervisor arbitration; backend, identity and status stay owned
    /// by this instance. Ordinary constructors retain Tokio's fair selection.
    #[must_use]
    pub fn with_event_selector<N: super::BleEventSelector>(
        self,
        event_selector: N,
    ) -> BluetoothAuto<B, MAX_PEERS, N> {
        BluetoothAuto {
            #[cfg(feature="cache-diagnostics")]
            diagnostic_object:self.diagnostic_object,
            backend: self.backend,
            local: self.local,
            policy: self.policy,
            status: self.status,
            event_selector,
        }
    }

    #[must_use]
    pub fn status(&self) -> BluetoothAutoStatus {
        self.status.clone()
    }
}

#[derive(Clone)]
pub struct BluetoothAutoStatus {
    shared: Arc<BluetoothAutoShared>,
}

type ConnectorObserver = Arc<dyn Fn(std::time::Instant) + Send + Sync>;

struct BluetoothAutoShared {
    id: InterfaceId,
    enabled: watch::Sender<bool>,
    discovery_groups: watch::Sender<DiscoveryGroupSet>,
    applied_discovery_groups: watch::Sender<DiscoveryGroupSet>,
    discovery_group_replacement: AsyncMutex<()>,
    connector_observer:Mutex<Option<ConnectorObserver>>,
    // cache: group-only-links
    meet: Mutex<contract::MeetHandle>,
    #[cfg(feature="internal-acceptance")]
    data_filter:Mutex<Option<AcceptanceFilter>>,
    up: AtomicBool,
    failed: AtomicBool,
    failure_reason: Mutex<Option<&'static str>>,
    members: Mutex<std::vec::Vec<TokioInterfaceStatus>>,
    last_member_at: Mutex<Option<Instant>>,
}

impl BluetoothAutoStatus {
    pub(crate) fn new() -> Self {
        Self::new_with_discovery_groups(DiscoveryGroupSet::reticulum())
    }

    pub(crate) fn new_with_discovery_groups(discovery_groups: DiscoveryGroupSet) -> Self {
        let (enabled, _) = watch::channel(true);
        let (groups, _) = watch::channel(discovery_groups);
        let (applied_groups, _) = watch::channel(discovery_groups);
        Self {
            shared: Arc::new(BluetoothAutoShared {
                id: InterfaceId::from_channel_tag(InterfaceKind::BluetoothAuto, contract::GROUP_ID),
                enabled,
                discovery_groups: groups,
                applied_discovery_groups: applied_groups,
                discovery_group_replacement: AsyncMutex::new(()),
                connector_observer:Mutex::new(None),
                meet:Mutex::new(contract::MeetHandle::new()), // cache: group-only-links
                #[cfg(feature="internal-acceptance")]
                data_filter:Mutex::new(None),
                up: AtomicBool::new(false),
                failed: AtomicBool::new(false),
                failure_reason: Mutex::new(None),
                members: Mutex::new(std::vec::Vec::new()),
                last_member_at: Mutex::new(None),
            }),
        }
    }

    #[cfg(feature="internal-acceptance")]
    pub fn set_data_filter(&self,filter:AcceptanceFilter){*self.shared.data_filter.lock().unwrap()=Some(filter);}
    #[cfg(feature="internal-acceptance")]
    fn data_filter(&self)->Option<AcceptanceFilter>{self.shared.data_filter.lock().unwrap().clone()}
    /// cache: group-only-links. The circles this interface checks every greeting against (shared with the backend that checks
    /// sightings). While none is set on the handle, greetings are not checked.
    pub fn meet_handle(&self) -> contract::MeetHandle {
        self.shared.meet.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone()
    }
    /// cache: group-only-links. Uses `handle` as this interface's circles from the next greeting on.
    pub fn set_meet_handle(&self, handle: contract::MeetHandle) {
        *self.shared.meet.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = handle;
    }
    pub fn set_connector_observer(&self,observer:Arc<dyn Fn(std::time::Instant)+Send+Sync>){*self.shared.connector_observer.lock().unwrap()=Some(observer);}
    fn connector_changed(&self,observed:std::time::Instant){let observer=self.shared.connector_observer.lock().unwrap().clone();if let Some(observer)=observer{observer(observed);}}
    fn mark_up(&self) {
        if !self.shared.up.swap(true, Ordering::Relaxed){self.connector_changed(std::time::Instant::now());}
    }

    pub(crate) fn mark_failed(&self, reason: Option<&'static str>) {
        let changed=!self.shared.failed.swap(true, Ordering::Relaxed);
        if let Ok(mut slot) = self.shared.failure_reason.lock() {
            *slot = reason;
        }
        if changed{self.connector_changed(std::time::Instant::now());}
    }

    #[cfg(any(
        test,
        all(
            feature = "bluetooth-auto",
            any(target_os = "macos", target_os = "ios")
        )
    ))]
    pub(crate) fn clear_failure(&self) {
        self.shared.failed.store(false, Ordering::Relaxed);
        if let Ok(mut slot) = self.shared.failure_reason.lock() {
            *slot = None;
        }
    }

    pub fn enable(&self) {
        self.update_enabled(true);
    }

    pub fn disable(&self) {
        self.update_enabled(false);
    }

    pub fn toggle_enabled(&self) {
        self.shared.enabled.send_if_modified(|current| {
            *current = !*current;
            true
        });
    }

    #[must_use]
    pub fn discovery_groups(&self) -> DiscoveryGroupSet {
        *self.shared.discovery_groups.borrow()
    }

    /// Requests an atomic replacement. The running supervisor acknowledges it only after all old
    /// peers and handshakes have been torn down and discovery has restarted with the new set.
    pub async fn replace_discovery_groups(
        &self,
        groups: DiscoveryGroupSet,
    ) -> DiscoveryGroupApplyOutcome {
        let _replacement = self.shared.discovery_group_replacement.lock().await;
        if self.discovery_groups() == groups {
            return DiscoveryGroupApplyOutcome::Unchanged;
        }
        let mut applied = self.shared.applied_discovery_groups.subscribe();
        self.shared.discovery_groups.send_replace(groups);
        if !self.is_enabled() || !self.shared.up.load(Ordering::Acquire) {
            self.shared.applied_discovery_groups.send_replace(groups);
            return DiscoveryGroupApplyOutcome::Applied;
        }
        loop {
            if *applied.borrow_and_update() == groups {
                return DiscoveryGroupApplyOutcome::Applied;
            }
            if applied.changed().await.is_err() {
                return DiscoveryGroupApplyOutcome::Failed;
            }
        }
    }

    async fn wait_for_discovery_groups_change(
        &self,
        current: &DiscoveryGroupSet,
    ) -> DiscoveryGroupSet {
        let mut changed = self.shared.discovery_groups.subscribe();
        loop {
            let candidate = *changed.borrow_and_update();
            if &candidate != current {
                return candidate;
            }
            let _ = changed.changed().await;
        }
    }

    fn acknowledge_discovery_groups(&self, groups: DiscoveryGroupSet) {
        self.shared.applied_discovery_groups.send_replace(groups);
    }

    fn update_enabled(&self, enabled: bool) {
        self.shared.enabled.send_if_modified(|current| {
            let changed = *current != enabled;
            *current = enabled;
            changed
        });
    }

    #[must_use]
    pub fn is_enabled(&self) -> bool {
        *self.shared.enabled.borrow()
    }

    async fn wait_until_enabled(&self) {
        self.wait_for_enabled_state(true).await;
    }

    async fn wait_until_disabled(&self) {
        self.wait_for_enabled_state(false).await;
    }

    async fn wait_for_enabled_state(&self, enabled: bool) {
        let mut changed = self.shared.enabled.subscribe();
        let _ = changed.wait_for(|current| *current == enabled).await;
    }

    fn set_members(&self, members: std::vec::Vec<TokioInterfaceStatus>) {
        if !members.is_empty() {
            if let Ok(mut last_member_at) = self.shared.last_member_at.lock() {
                *last_member_at = Some(Instant::now());
            }
        }
        let observed=std::time::Instant::now();
        let changed=if let Ok(mut slot) = self.shared.members.lock() {
            let changed=slot.len()!=members.len() || members.iter().any(|new|!slot.iter().any(|old|old.same_instance(new)));
            *slot = members;changed
        }else{false};
        if changed{self.connector_changed(observed);}
    }
}

impl InterfaceStatus for BluetoothAutoStatus {
    fn id(&self) -> InterfaceId {
        self.shared.id
    }

    fn connection(&self) -> ConnectionState {
        if !self.is_enabled() {
            ConnectionState::Disabled
        } else if self.shared.failed.load(Ordering::Relaxed) {
            ConnectionState::Failed
        } else if !self.shared.up.load(Ordering::Relaxed) {
            ConnectionState::Initializing
        } else if self
            .shared
            .members
            .lock()
            .is_ok_and(|members| !members.is_empty())
        {
            ConnectionState::Connected
        } else if self
            .shared
            .last_member_at
            .lock()
            .ok()
            .and_then(|slot| *slot)
            .is_some_and(|last| last.elapsed() < RECENT_MEMBER_GRACE)
        {
            ConnectionState::Degraded
        } else {
            ConnectionState::Disconnected
        }
    }

    fn failure_reason(&self) -> Option<&'static str> {
        self.shared
            .failure_reason
            .lock()
            .ok()
            .and_then(|slot| *slot)
    }

    fn rx_bytes(&self) -> u64 {
        self.shared
            .members
            .lock()
            .map(|members| members.iter().map(InterfaceStatus::rx_bytes).sum())
            .unwrap_or(0)
    }

    fn tx_bytes(&self) -> u64 {
        self.shared
            .members
            .lock()
            .map(|members| members.iter().map(InterfaceStatus::tx_bytes).sum())
            .unwrap_or(0)
    }

    fn transfer_rates(&self) -> Option<TransferRates> {
        let members = self.shared.members.lock().ok()?;
        members
            .iter()
            .filter_map(InterfaceStatus::transfer_rates)
            .reduce(|acc, rates| TransferRates {
                rx_bps: acc.rx_bps.saturating_add(rates.rx_bps),
                tx_bps: acc.tx_bps.saturating_add(rates.tx_bps),
            })
    }
}

impl<B, const MAX_PEERS: usize, S: super::BleEventSelector + 'static> InterfaceSupervisor
    for BluetoothAuto<B, MAX_PEERS, S>
where
    B: BleBackend<MAX_PEERS>,
    B::Link: 'static,
    <B::Link as BleLink>::Source: Send + 'static,
    <B::Link as BleLink>::Sink: Send + 'static,
{
    const KIND: InterfaceKind = InterfaceKind::BluetoothAuto;

    fn channel_tag(&self) -> &[u8] {
        contract::GROUP_ID
    }

    fn policy(&self) -> EffectiveInterfacePolicy {
        self.policy
    }

    async fn run(self, fleet: Fleet) {
        let Self {
            #[cfg(feature="cache-diagnostics")]
            diagnostic_object:_diagnostic_object,
            mut backend,
            local,
            policy,
            status,
            mut event_selector,
        } = self;
        if let Some(reason) = backend.blocked() {
            #[cfg(feature="cache-diagnostics")]
            tracing::info!(target:"cache::diagnostics",operationCode=1u64,phaseCode=6u64,outcomeCode=6u64,reasonCode=2u64);
            status.mark_failed(Some(reason));
            std::future::pending::<()>().await;
        }
        let configured_capabilities = local.capabilities;
        let mut local = local;
        let mut discovery_groups = status.discovery_groups();
        prepare_radio::<B, MAX_PEERS>(&mut backend, &mut local, configured_capabilities).await;
        let started = Instant::now();
        let mut manager = ConnectionPolicy::<MAX_PEERS, DIAL_TRACK>::new(local);
        let mut members: HashMap<BleIdentity, TokioMember> = HashMap::new();
        let mut handshakes: HandshakeQueue<B::Link> = FuturesUnordered::new();
        let (closed_tx, mut closed_rx) = mpsc::unbounded_channel::<PeerClosed>();
        let mut pending: std::vec::Vec<PolicyAction> = std::vec::Vec::new();
        status.mark_up();
        manager.start(&mut |action| pending.push(action));
        apply_radio::<B, MAX_PEERS>(&mut pending, &mut members, &mut backend).await;
        loop {
            if !status.is_enabled() {
                #[cfg(feature="cache-diagnostics")]
                tracing::info!(target:"cache::diagnostics",operationCode=1u64,phaseCode=5u64,outcomeCode=6u64,reasonCode=11u64,radioEnabled=false);
                let _ = backend.set_advertising(AdvertisingMode::Off).await;
                let _ = backend.set_scanning(ScanningMode::Off).await;
                for (_, member) in members.drain() {
                    member.attached.teardown();
                    backend.on_link_closed(member.address).await;
                }
                handshakes = FuturesUnordered::new();
                pending.clear();
                status.set_members(std::vec::Vec::new());
                let _ = backend.set_radio_mode(RadioMode::Off).await;
                status.wait_until_enabled().await;
                prepare_radio::<B, MAX_PEERS>(&mut backend, &mut local, configured_capabilities)
                    .await;
                manager = ConnectionPolicy::<MAX_PEERS, DIAL_TRACK>::new(local);
                manager.start(&mut |action| pending.push(action));
                apply_radio::<B, MAX_PEERS>(&mut pending, &mut members, &mut backend).await;
                continue;
            }
            let step = event_selector
                .select(super::BleEventSources {
                    backend: async { Step::Event(backend.next_event().await) },
                    handshake: async {
                        if let Some(done) = handshakes.next().await {
                            return Step::Handshake(done);
                        }
                        std::future::pending().await
                    },
                    closed: async {
                        if let Some(closed) = closed_rx.recv().await {
                            return Step::Closed(closed);
                        }
                        std::future::pending().await
                    },
                    disabled: async {
                        status.wait_until_disabled().await;
                        Step::Disabled
                    },
                    groups: async {
                        Step::DiscoveryGroups(
                            status
                                .wait_for_discovery_groups_change(&discovery_groups)
                                .await,
                        )
                    },
                })
                .await;
            match step {
                Step::Disabled => {}
                Step::DiscoveryGroups(groups) => {
                    let _ = backend.set_advertising(AdvertisingMode::Off).await;
                    let _ = backend.set_scanning(ScanningMode::Off).await;
                    for (_, member) in members.drain() {
                        member.attached.teardown();
                        backend.on_link_closed(member.address).await;
                    }
                    handshakes = FuturesUnordered::new();
                    pending.clear();
                    status.set_members(std::vec::Vec::new());
                    discovery_groups = groups;
                    local.discovery_groups = groups.hashes();
                    manager = ConnectionPolicy::<MAX_PEERS, DIAL_TRACK>::new(local);
                    manager.start(&mut |action| pending.push(action));
                    apply_radio::<B, MAX_PEERS>(&mut pending, &mut members, &mut backend).await;
                    status.acknowledge_discovery_groups(groups);
                }
                Step::Event(BleEvent::Sighting { address, .. }) => {
                    let now_ms = started.elapsed().as_millis() as u64;
                    manager.handle(PolicyInput::Sighting { address, now_ms }, &mut |action| {
                        pending.push(action);
                    });
                    apply_radio::<B, MAX_PEERS>(&mut pending, &mut members, &mut backend).await;
                }
                Step::Event(BleEvent::LinkReady {
                    link,
                    origin,
                    peer_rssi,
                }) => {
                    #[cfg(feature="cache-diagnostics")]
                    tracing::info!(target:"cache::diagnostics",operationCode=3u64,phaseCode=3u64,outcomeCode=1u64,reasonCode=0u64,dialed=matches!(origin,Origin::Dialed));
                    let address = link.address();
                    if manager.begin_handshake(origin) {
                        let work=run_handshake_task(
                            link,
                            role_for(origin),
                            local,
                            address,
                            origin,
                            peer_rssi,
                            status.meet_handle().get(), // cache: group-only-links
                        );
                        #[cfg(feature="cache-diagnostics")]
                        let work=work.instrument(tracing::info_span!(target:"cache::diagnostics","ble_admission",operationCode=4u64,objectKindCode=8u64,objectGeneration=_diagnostic_object));
                        handshakes.push(Box::pin(work));
                    } else {
                        drop(link);
                        backend.on_link_closed(address).await;
                    }
                }
                Step::Event(BleEvent::Inbound(link)) => {
                    let address = link.address();
                    if manager.begin_handshake(Origin::Accepted) {
                        let work=run_handshake_task(
                            link,
                            HandshakeRole::Listener,
                            local,
                            address,
                            Origin::Accepted,
                            None,
                            status.meet_handle().get(), // cache: group-only-links
                        );
                        #[cfg(feature="cache-diagnostics")]
                        let work=work.instrument(tracing::info_span!(target:"cache::diagnostics","ble_admission",operationCode=4u64,objectKindCode=8u64,objectGeneration=_diagnostic_object));
                        handshakes.push(Box::pin(work));
                    } else {
                        drop(link);
                        backend.on_link_closed(address).await;
                    }
                }
                Step::Event(BleEvent::DialFailed { address }) => {
                    let now_ms = started.elapsed().as_millis() as u64;
                    manager.handle(PolicyInput::DialFailed { address, now_ms }, &mut |action| {
                        pending.push(action);
                    });
                    apply_radio::<B, MAX_PEERS>(&mut pending, &mut members, &mut backend).await;
                }
                Step::Handshake(HandshakeDone {
                    #[cfg(feature="cache-diagnostics")]
                    diagnostic_operation,
                    address,
                    origin,
                    outcome,
                    local_identity, // cache: group-only-links
                    nearby, // cache: group-only-links
                }) => {
                    if outcome.is_ok() {
                        // A replacement may finish its handshake while the old member's actual
                        // close is already queued. Retire those exact dead instances before the
                        // duplicate policy chooses its incumbent; stale closes cannot retire B.
                        // Snapshot the queue length so concurrent closes cannot starve settlement.
                        let queued_closes = closed_rx.len();
                        for _ in 0..queued_closes {
                            let Ok(closed) = closed_rx.try_recv() else { break };
                            apply_peer_closed::<B, MAX_PEERS>(
                                closed, &mut manager, &mut pending, &mut members, &mut backend,
                            ).await;
                        }
                    }
                    let now_ms = started.elapsed().as_millis() as u64;
                    match outcome {
                        Ok((established, link)) => {
                            // Only the negotiated BLE identity's exact incumbent can supply
                            // affirmative retirement. This does not wait for a detached merge
                            // or member poll to produce PeerClosed, and never prefers newest.
                            if let Some(member) = members.get(&established.identity)
                                .filter(|member| (member.retirement_witness)())
                            {
                                let closed = PeerClosed {
                                    identity: established.identity,
                                    address: member.address,
                                    status: member.status.clone(),
                                    #[cfg(feature="cache-diagnostics")]
                                    diagnostic_operation: None,
                                };
                                apply_peer_closed::<B, MAX_PEERS>(
                                    closed, &mut manager, &mut pending, &mut members, &mut backend,
                                ).await;
                            }
                            // cache: group-only-links. The keeper decision uses this device's stable identity (the peer learns it after the proof).
                            manager.set_local_identity(local_identity);
                            let settle=||manager.handle(
                                PolicyInput::Settled {
                                    address,
                                    origin,
                                    established,
                                    now_ms,
                                },
                                &mut |action| pending.push(action),
                            );
                            #[cfg(feature="cache-diagnostics")]
                            diagnostic_operation.in_scope(settle);
                            #[cfg(not(feature="cache-diagnostics"))]
                            {let mut settle=settle;settle();}
                            let apply=apply_settle::<B, MAX_PEERS>(
                                &mut pending,
                                link,
                                &fleet,
                                &closed_tx,
                                &mut members,
                                &mut backend,
                                MemberPolicy {
                                    policy,
                                    nearby, // cache: group-only-links
                                    #[cfg(feature="internal-acceptance")]
                                    data_filter: status.data_filter(),
                                },
                            );
                            #[cfg(feature="cache-diagnostics")]
                            apply.instrument(diagnostic_operation.clone()).await;
                            #[cfg(not(feature="cache-diagnostics"))]
                            apply.await;
                        }
                        Err(reason) => {
                            #[cfg(feature="cache-diagnostics")]
                            tracing::info!(target:"cache::diagnostics",parent:&diagnostic_operation,operationCode=4u64,phaseCode=6u64,
                                outcomeCode=if matches!(reason,HandshakeFailure::Timeout){3u64}else{2u64},reasonCode=handshake_reason(reason));
                            let failure = match reason {
                                HandshakeFailure::Aborted(CloseReason::Incompatible) => {
                                    HandshakeFailureKind::Incompatible
                                }
                                HandshakeFailure::Timeout
                                | HandshakeFailure::MissingColumbaIdentity
                                | HandshakeFailure::ColumbaIdentitySend
                                | HandshakeFailure::InitialSend
                                | HandshakeFailure::Recv
                                | HandshakeFailure::ReplySend
                                | HandshakeFailure::Aborted(
                                    CloseReason::SelfConnection | CloseReason::DuplicateLink,
                                ) => HandshakeFailureKind::Other,
                            };
                            manager.handle(
                                PolicyInput::HandshakeFailed {
                                    address,
                                    origin,
                                    failure,
                                    now_ms,
                                },
                                &mut |action| pending.push(action),
                            );
                            let apply=apply_radio::<B, MAX_PEERS>(&mut pending,&mut members,&mut backend);
                            #[cfg(feature="cache-diagnostics")]
                            apply.instrument(diagnostic_operation).await;
                            #[cfg(not(feature="cache-diagnostics"))]
                            apply.await;
                        }
                    }
                }
                Step::Closed(closed) => {
                    apply_peer_closed::<B, MAX_PEERS>(
                        closed, &mut manager, &mut pending, &mut members, &mut backend,
                    ).await;
                }
            }
            status.set_members(
                members
                    .values()
                    .map(|member| member.status.clone())
                    .collect(),
            );
        }
    }
}

impl<B, const MAX_PEERS: usize, S> prns_core::interfaces::ReportsStatus
    for BluetoothAuto<B, MAX_PEERS, S>
where
    B: BleBackend<MAX_PEERS>,
{
    fn status_view(&self) -> Option<prns_core::interfaces::StatusView> {
        let status = self.status.clone();
        Some(std::sync::Arc::new(move || {
            std::vec![prns_core::interfaces::InterfaceVitals::of(&status)]
        }))
    }
}

pub(super) const HANDSHAKE_TIMEOUT: Duration =
    Duration::from_millis(contract::HANDSHAKE_TIMEOUT_MS);

async fn prepare_radio<B, const MAX_PEERS: usize>(
    backend: &mut B,
    local: &mut LocalPeer,
    configured_capabilities: LinkCapabilities,
) where
    B: BleBackend<MAX_PEERS>,
{
    let _ = backend.set_radio_mode(RadioMode::On).await;
    if let Ok(capabilities) = backend.local_capabilities(configured_capabilities).await {
        local.capabilities = capabilities;
    }
}

// Apply only a close owned by the current exact member instance. Both the ordinary close
// branch and settlement's queued-close reconciliation use this same ownership fence.
async fn apply_peer_closed<B, const MAX_PEERS: usize>(
    closed: PeerClosed,
    manager: &mut ConnectionPolicy<MAX_PEERS, DIAL_TRACK>,
    pending: &mut std::vec::Vec<PolicyAction>,
    members: &mut HashMap<BleIdentity, TokioMember>,
    backend: &mut B,
) where B: BleBackend<MAX_PEERS> {
    #[cfg(feature="cache-diagnostics")]
    let diagnostic_operation=closed.diagnostic_operation.clone().unwrap_or_else(tracing::Span::none);
    #[cfg(feature="cache-diagnostics")]
    tracing::info!(target:"cache::diagnostics",parent:&diagnostic_operation,operationCode=7u64,phaseCode=5u64,outcomeCode=0u64,reasonCode=50u64);
    let Some(member) = members.get(&closed.identity) else {
        return;
    };
    if !closed.matches(member.address, &member.status) {
        return;
    }
    let PeerClosed {
        identity, address, ..
    } = closed;
    if let Some(member) = members.remove(&identity) {
        member.attached.teardown();
    }
    manager.handle(PolicyInput::Closed { identity, address }, &mut |action| {
        pending.push(action)
    });
    let apply=apply_radio::<B, MAX_PEERS>(pending,members,backend);
    #[cfg(feature="cache-diagnostics")]
    apply.instrument(diagnostic_operation).await;
    #[cfg(not(feature="cache-diagnostics"))]
    apply.await;
}

async fn apply_one<B, const MAX_PEERS: usize>(
    action: PolicyAction,
    members: &mut HashMap<BleIdentity, TokioMember>,
    backend: &mut B,
) where
    B: BleBackend<MAX_PEERS>,
{
    match action {
        PolicyAction::Dial(address) => {
            let _ = backend.dial(address).await;
        }
        PolicyAction::Evict { identity, .. } => {
            if let Some(member) = members.remove(&identity) {
                member.attached.teardown();
            }
        }
        PolicyAction::NotifyClosed(address) => backend.on_link_closed(address).await,
        PolicyAction::SetAdvertising(mode) => {
            let _ = backend.set_advertising(mode).await;
        }
        PolicyAction::SetScanning(mode) => {
            let _ = backend.set_scanning(mode).await;
        }
        PolicyAction::Admit { .. } | PolicyAction::Reject { .. } => {}
    }
}

async fn apply_radio<B, const MAX_PEERS: usize>(
    pending: &mut std::vec::Vec<PolicyAction>,
    members: &mut HashMap<BleIdentity, TokioMember>,
    backend: &mut B,
) where
    B: BleBackend<MAX_PEERS>,
{
    let actions = std::mem::take(pending);
    for action in actions {
        apply_one::<B, MAX_PEERS>(action, members, backend).await;
    }
}

async fn apply_settle<B, const MAX_PEERS: usize>(
    pending: &mut std::vec::Vec<PolicyAction>,
    link: B::Link,
    fleet: &Fleet,
    closed: &mpsc::UnboundedSender<PeerClosed>,
    members: &mut HashMap<BleIdentity, TokioMember>,
    backend: &mut B,
    mut member_policy: MemberPolicy,
) where
    B: BleBackend<MAX_PEERS>,
    B::Link: 'static,
    <B::Link as BleLink>::Source: Send + 'static,
    <B::Link as BleLink>::Sink: Send + 'static,
{
    let actions = std::mem::take(pending);
    let mut link = Some(link);
    for action in actions {
        match action {
            PolicyAction::Admit {
                identity,
                address,
                lane,
                ..
            } => {
                if let Some(mut held) = link.take() {
                    arm_fast_lane(&mut held, &lane).await;
                    let retirement_witness = Box::new(held.retirement_witness());
                    let (source, sink) = held.into_data();
                    // cache: group-only-links. A Nearby exception link allows no transport: nothing is forwarded to it, and what
                    // arrives on it is never relayed (see the router's `source_may_relay`).
                    let mut policy = member_policy.policy;
                    let nearby = member_policy.nearby.take();
                    if nearby.is_some() {
                        policy.capabilities.egress =
                            prns_core::interfaces::EgressCapability::Enabled(prns_core::interfaces::TransportCapability::NoTransport);
                    }
                    let member = BluetoothPeer::with_policy(identity, source, sink, policy)
                        .report_close_to(address, closed.clone());
                    #[cfg(feature="internal-acceptance")]
                    let member=member.with_filter(member_policy.data_filter.clone());
                    let status = member.status();
                    let attached = fleet.add(member);
                    // cache: group-only-links. The link is dropped when its Nearby page closes (the pairing ending closes the page).
                    if let Some(guard) = &nearby {
                        let (watch, closed_tx, watched) = (guard.watch(), closed.clone(), status.clone());
                        tokio::spawn(async move {
                            loop {
                                tokio::time::sleep(NEARBY_WATCH_EVERY).await;
                                if watch.gone() || closed_tx.is_closed() {
                                    break;
                                }
                                if !watch.keep() {
                                    let _ = closed_tx.send(PeerClosed {
                                        #[cfg(feature="cache-diagnostics")]
                                        diagnostic_operation: None,
                                        identity,
                                        address,
                                        status: watched,
                                    });
                                    break;
                                }
                            }
                        });
                    }
                    members.insert(
                        identity,
                        TokioMember {
                            nearby,
                            attached,
                            status,
                            address,
                            retirement_witness,
                        },
                    );
                }
            }
            PolicyAction::Reject { address, .. } => {
                link = None;
                backend.on_link_closed(address).await;
            }
            other => apply_one::<B, MAX_PEERS>(other, members, backend).await,
        }
    }
}

#[cfg_attr(feature="cache-diagnostics", tracing::instrument(target="cache::diagnostics", name="ble_handshake", skip_all, fields(operationCode=4u64)))]
async fn run_handshake_task<L: BleLink>(
    mut link: L,
    role: HandshakeRole,
    local: LocalPeer,
    address: BleAddress,
    origin: Origin,
    measured_rssi: Option<i8>,
    meet: Option<std::sync::Arc<dyn contract::Meet>>, // cache: group-only-links
) -> HandshakeDone<L> {
    // cache: group-only-links. The stable identity stays this device's own for keeper arbitration and de-duplication; the greeting
    // shows the window's value (see `drive_handshake_meet`), and the stable one goes only to a member that passed the proof.
    let local_identity = local.identity;
    let (outcome, nearby) = drive_handshake_nearby(&mut link, role, local, measured_rssi, meet).await;
    let outcome = outcome.map(|established| (established, link));
    #[cfg(feature="cache-diagnostics")]
    match &outcome {
        Ok(_)=>tracing::info!(target:"cache::diagnostics",operationCode=4u64,phaseCode=6u64,outcomeCode=1u64,reasonCode=0u64),
        Err(reason)=>tracing::info!(target:"cache::diagnostics",operationCode=4u64,phaseCode=6u64,outcomeCode=if matches!(reason,HandshakeFailure::Timeout){3u64}else{2u64},reasonCode=handshake_reason(*reason)),
    }
    HandshakeDone {
        #[cfg(feature="cache-diagnostics")]
        diagnostic_operation:tracing::Span::current(),
        address,
        origin,
        outcome,
        local_identity, // cache: group-only-links
        nearby, // cache: group-only-links
    }
}

// cache: group-only-links (the plain greeting is now a wrapper of `drive_handshake_meet`, used by tests)
#[cfg(test)]
async fn drive_handshake<L: BleLink>(
    link: &mut L,
    role: HandshakeRole,
    local: LocalPeer,
    measured_rssi: Option<i8>,
) -> Result<EstablishedPeer, HandshakeFailure> {
    drive_handshake_meet(link, role, local, measured_rssi, None).await
}

// cache: group-only-links (the tests' name for the handshake that drops the Nearby guard)
#[cfg(test)]
async fn drive_handshake_meet<L: BleLink>(
    link: &mut L,
    role: HandshakeRole,
    local: LocalPeer,
    measured_rssi: Option<i8>,
    meet: Option<std::sync::Arc<dyn contract::Meet>>, // cache: group-only-links
) -> Result<EstablishedPeer, HandshakeFailure> {
    drive_handshake_nearby(link, role, local, measured_rssi, meet).await.0
}

// cache: group-only-links
/// [`drive_handshake_meet`], also giving back the stranger-link slot when the link was made under the Nearby exception.
async fn drive_handshake_nearby<L: BleLink>(
    link: &mut L,
    role: HandshakeRole,
    local: LocalPeer,
    measured_rssi: Option<i8>,
    meet: Option<std::sync::Arc<dyn contract::Meet>>,
) -> (Result<EstablishedPeer, HandshakeFailure>, Option<contract::NearbyGuard>) {
    let mut nearby = None;
    let result = match tokio::time::timeout(HANDSHAKE_TIMEOUT, async {
        // cache: group-only-links. A device with circles talks only to a device that proves it is in one: a Columba peer cannot, and
        // a dialer with no code of ours from the advert has no circle to name.
        if meet.is_some() && link.peer_protocol() == PeerProtocol::Columba {
            return Err(HandshakeFailure::Aborted(CloseReason::Incompatible));
        }
        if meet.is_some() && role == HandshakeRole::Dialer && link.meet_code().is_none() && !link.meet_nearby() {
            return Err(HandshakeFailure::Aborted(CloseReason::Incompatible));
        }
        if link.peer_protocol() == PeerProtocol::Columba {
            if !local
                .discovery_groups
                .contains(&DEFAULT_DISCOVERY_GROUP_HASH)
            {
                return Err(HandshakeFailure::Aborted(CloseReason::Incompatible));
            }
            let identity = link
                .receive_columba_peer_identity()
                .await
                .map_err(|_| HandshakeFailure::MissingColumbaIdentity)?;
            if role == HandshakeRole::Dialer {
                link.send_columba_identity(local.identity)
                    .await
                    .map_err(|_| HandshakeFailure::ColumbaIdentitySend)?;
            }
            return Ok(EstablishedPeer {
                identity,
                transport: EstablishedTransport::ColumbaGatt,
                peer_rssi: measured_rssi,
            });
        }
        // cache: group-only-links. With circles set, the greeting shows this window's identity, never the stable one (`local` is the
        // stable one, which the handshake keeps to send masked after the proof).
        let stable_local = local;
        let mut local = local;
        if let Some(meet) = &meet {
            local.identity = BleIdentity::new(meet.identity());
        }
        let (mut handshake, opening) = match &meet {
            // cache: group-only-links. A dialer with no circle code but a Nearby advert opens with the Nearby message.
            Some(meet) if role == HandshakeRole::Dialer && link.meet_code().is_none() && link.meet_nearby() => {
                Handshake::begin_nearby(role, stable_local, measured_rssi, meet.clone())
            }
            Some(meet) => Handshake::begin_meet(role, stable_local, measured_rssi, meet.clone(), link.meet_code()), // cache: group-only-links
            None => Handshake::begin(role, local, measured_rssi),
        };
        if let Some(msg) = opening {
            link.control_send(&msg)
                .await
                .map_err(|_| HandshakeFailure::InitialSend)?;
        }
        loop {
            let msg = link
                .control_recv()
                .await
                .map_err(|_| HandshakeFailure::Recv)?;
            let reaction = handshake.absorb(local, msg);
            if let Some(reply) = reaction.reply {
                link.control_send(&reply)
                    .await
                    .map_err(|_| HandshakeFailure::ReplySend)?;
            }
            // cache: group-only-links. The dialer's greeting follows its confirmation at once.
            if let Some(next) = handshake.take_queued() {
                link.control_send(&next)
                    .await
                    .map_err(|_| HandshakeFailure::ReplySend)?;
            }
            match reaction.outcome {
                HandshakeOutcome::Settled(established) => {
                    nearby = handshake.take_nearby_guard(); // cache: group-only-links
                    return Ok(established);
                }
                HandshakeOutcome::Aborted(reason) => return Err(HandshakeFailure::Aborted(reason)),
                HandshakeOutcome::Pending => {}
            }
        }
    })
    .await
    {
        Ok(result) => result,
        Err(_) => Err(HandshakeFailure::Timeout),
    };
    (result, nearby)
}

async fn arm_fast_lane<L: BleLink>(link: &mut L, lane: &L2capPlan) {
    if matches!(lane, L2capPlan::None) {
        return;
    }
    let _ = link.upgrade(lane).await;
}

// Exercise the exact Apple submission helper inside the production handshake deadline.
#[cfg(test)]
#[path = "../../../../prns-ffi-0.3.8/src/bluetooth_auto/listener_notify.rs"]
mod cache_listener_notify_control_tests;

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use tokio::sync::{mpsc, oneshot};

    use super::*;
    use prns_core::interfaces::bluetooth_auto::{
        is_keeper, l2cap_arrangement, l2cap_plan, AndroidHost, AppleHost, BleAddress, BlueZHost,
        Control, PeerProtocol, Psm,
    };
    use prns_runtime::manifold::driver::{tokio_grant_lane, TokioGrantConsumer};

    const TEST_FRAME_CAP: usize = 2_048;

    fn mac() -> Endpoint {
        Endpoint::CoreBluetooth(AppleHost::MacOs)
    }

    fn native_transport(established: EstablishedPeer) -> (Endpoint, LinkCapabilities) {
        let EstablishedTransport::Native {
            endpoint,
            capabilities,
        } = established.transport
        else {
            unreachable!("native loopback settles as native")
        };
        (endpoint, capabilities)
    }

    fn linux() -> Endpoint {
        Endpoint::BlueZ(BlueZHost::Linux)
    }

    fn android() -> Endpoint {
        Endpoint::Android(AndroidHost::Android)
    }

    fn caps(psm: u16) -> LinkCapabilities {
        LinkCapabilities {
            l2cap: Psm::new(psm),
            link_mtu: 247,
        }
    }

    #[tokio::test(start_paused = true)]
    async fn aggregate_status_lingers_degraded_after_last_member_drops() {
        let status = BluetoothAutoStatus::new();
        status.mark_up();

        status.set_members(std::vec![TokioInterfaceStatus::new_unaccounted(
            InterfaceId::new([0xB2; 8]),
            ConnectionState::Connected,
        )]);
        assert_eq!(status.connection(), ConnectionState::Connected);

        status.set_members(std::vec::Vec::new());
        assert_eq!(status.connection(), ConnectionState::Degraded);

        tokio::time::advance(RECENT_MEMBER_GRACE - Duration::from_millis(1)).await;
        assert_eq!(status.connection(), ConnectionState::Degraded);

        tokio::time::advance(Duration::from_millis(1)).await;
        assert_eq!(status.connection(), ConnectionState::Disconnected);
    }

    #[test]
    fn asynchronous_readiness_can_clear_a_transient_bluetooth_failure() {
        let status = BluetoothAutoStatus::new();
        status.mark_failed(Some("Bluetooth not granted or radio unavailable"));
        assert_eq!(status.connection(), ConnectionState::Failed);
        assert_eq!(
            status.failure_reason(),
            Some("Bluetooth not granted or radio unavailable")
        );

        status.clear_failure();
        status.mark_up();
        assert_eq!(status.connection(), ConnectionState::Disconnected);
        assert_eq!(status.failure_reason(), None);
    }

    struct MockSeam {
        inbound: mpsc::UnboundedSender<std::vec::Vec<u8>>,
        sink: std::vec::Vec<u8>,
        outbound: TokioGrantConsumer,
    }

    use prns_core::interfaces::FrameSink;

    impl InterfaceSeam for MockSeam {
        fn fill_random(&mut self, bytes: &mut [u8]) {
            bytes.fill(0);
        }

        async fn inbound_sink(&mut self) -> &mut dyn FrameSink {
            &mut self.sink
        }

        async fn commit_inbound(&mut self) {
            if !self.sink.is_empty() {
                let _ = self.inbound.send(std::mem::take(&mut self.sink));
            }
        }

        async fn next_outbound(&mut self) -> &[u8] {
            self.outbound.release();
            self.outbound.peek().await.frame()
        }
    }

    #[derive(Debug)]
    struct Closed;

    struct LoopbackLink {
        address: BleAddress,
        control_tx: mpsc::Sender<Control>,
        control_rx: mpsc::Receiver<Control>,
        data_tx: mpsc::Sender<std::vec::Vec<u8>>,
        data_rx: mpsc::Receiver<std::vec::Vec<u8>>,
        // cache: group-only-links (tests)
        code: Option<[u8; 4]>,
        nearby: bool,
        sent: Arc<Mutex<std::vec::Vec<Control>>>,
    }

    struct LoopbackSource {
        data_rx: mpsc::Receiver<std::vec::Vec<u8>>,
    }

    struct LoopbackSink {
        data_tx: mpsc::Sender<std::vec::Vec<u8>>,
    }

    struct BlockingSink {
        started: Option<oneshot::Sender<()>>,
    }

    struct ColumbaLink {
        address: BleAddress,
        peer_identity: Option<BleIdentity>,
        sent_identity: Option<BleIdentity>,
    }

    struct BackpressuredControlLink {
        session: std::sync::Arc<super::cache_listener_notify_control_tests::NotificationSession>,
        attempts: std::sync::Arc<std::sync::atomic::AtomicUsize>,
    }

    impl BleLink for BackpressuredControlLink {
        type Error = Closed;
        type Source = LoopbackSource;
        type Sink = LoopbackSink;

        fn peer_protocol(&self) -> PeerProtocol {
            PeerProtocol::Native
        }
        fn address(&self) -> BleAddress {
            BleAddress::new([9; 6])
        }
        async fn control_send(&mut self, msg: &Control) -> Result<(), Closed> {
            let mut encoded = [0; contract::CONTROL_MAX_LEN];
            let len = msg.encode(&mut encoded).ok_or(Closed)?;
            super::cache_listener_notify_control_tests::send_control(
                &self.session,
                &encoded[..len],
                |_| {
                    self.attempts
                        .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    super::cache_listener_notify_control_tests::Submission::Backpressure
                },
            )
            .await
            .map_err(|_| Closed)
        }
        async fn control_recv(&mut self) -> Result<Control, Closed> {
            std::future::pending().await
        }
        async fn upgrade(&mut self, _plan: &L2capPlan) -> Result<(), Closed> {
            Ok(())
        }
        fn into_data(self) -> (LoopbackSource, LoopbackSink) {
            unreachable!()
        }
    }

    #[tokio::test(start_paused = true)]
    async fn apple_control_backpressure_obeys_original_handshake_deadline() {
        use std::sync::{
            atomic::{AtomicUsize, Ordering},
            Arc,
        };
        use std::{future::Future, task::Poll};
        let session =
            Arc::new(super::cache_listener_notify_control_tests::NotificationSession::new());
        let attempts = Arc::new(AtomicUsize::new(0));
        let mut link = BackpressuredControlLink {
            session: session.clone(),
            attempts: attempts.clone(),
        };
        let local = LocalPeer {
            identity: BleIdentity::new([1; 16]),
            endpoint: mac(),
            capabilities: caps(0),
            discovery_groups: DiscoveryGroupSet::reticulum().hashes(),
        };
        {
            let handshake = drive_handshake(&mut link, HandshakeRole::Dialer, local, None);
            tokio::pin!(handshake);
            assert!(matches!(
                std::future::poll_fn(|cx| Poll::Ready(handshake.as_mut().poll(cx))).await,
                Poll::Pending
            ));
            assert_eq!(attempts.load(Ordering::Relaxed), 1);
            tokio::time::advance(HANDSHAKE_TIMEOUT - Duration::from_millis(1)).await;
            session.ready();
            assert!(matches!(
                std::future::poll_fn(|cx| Poll::Ready(handshake.as_mut().poll(cx))).await,
                Poll::Pending
            ));
            assert_eq!(attempts.load(Ordering::Relaxed), 2);
            tokio::time::advance(Duration::from_millis(1)).await;
            assert!(matches!(handshake.await, Err(HandshakeFailure::Timeout)));
        }
        session.ready();
        tokio::task::yield_now().await;
        assert_eq!(
            attempts.load(Ordering::Relaxed),
            2,
            "expired control must never replay"
        );
    }

    impl BleLink for ColumbaLink {
        type Error = Closed;
        type Source = LoopbackSource;
        type Sink = LoopbackSink;

        fn peer_protocol(&self) -> PeerProtocol {
            PeerProtocol::Columba
        }

        fn address(&self) -> BleAddress {
            self.address
        }

        async fn receive_columba_peer_identity(&mut self) -> Result<BleIdentity, Closed> {
            self.peer_identity.ok_or(Closed)
        }

        async fn send_columba_identity(&mut self, identity: BleIdentity) -> Result<(), Closed> {
            self.sent_identity = Some(identity);
            Ok(())
        }

        async fn control_send(&mut self, _msg: &Control) -> Result<(), Closed> {
            Err(Closed)
        }

        async fn control_recv(&mut self) -> Result<Control, Closed> {
            Err(Closed)
        }

        async fn upgrade(&mut self, _plan: &L2capPlan) -> Result<(), Closed> {
            Ok(())
        }

        fn into_data(self) -> (LoopbackSource, LoopbackSink) {
            let (data_tx, data_rx) = mpsc::channel(1);
            (LoopbackSource { data_rx }, LoopbackSink { data_tx })
        }
    }

    impl BleLink for LoopbackLink {
        type Error = Closed;
        type Source = LoopbackSource;
        type Sink = LoopbackSink;

        fn peer_protocol(&self) -> PeerProtocol {
            PeerProtocol::Native
        }

        fn address(&self) -> BleAddress {
            self.address
        }

        // cache: group-only-links (tests)
        fn meet_code(&self) -> Option<[u8; 4]> {
            self.code
        }

        // cache: group-only-links (tests)
        fn meet_nearby(&self) -> bool {
            self.nearby
        }

        async fn control_send(&mut self, msg: &Control) -> Result<(), Closed> {
            self.sent.lock().unwrap().push(*msg); // cache: group-only-links (tests)
            self.control_tx.send(*msg).await.map_err(|_| Closed)
        }

        async fn control_recv(&mut self) -> Result<Control, Closed> {
            self.control_rx.recv().await.ok_or(Closed)
        }

        async fn upgrade(&mut self, _plan: &L2capPlan) -> Result<(), Closed> {
            Ok(())
        }

        fn into_data(self) -> (LoopbackSource, LoopbackSink) {
            (
                LoopbackSource {
                    data_rx: self.data_rx,
                },
                LoopbackSink {
                    data_tx: self.data_tx,
                },
            )
        }
    }

    impl BleSource for LoopbackSource {
        type Error = Closed;

        async fn recv_frame(&mut self, out: &mut [u8]) -> Result<usize, Closed> {
            let frame = self.data_rx.recv().await.ok_or(Closed)?;
            contract::copy_received_frame(&frame, out).map_err(|_| Closed)
        }
    }

    #[tokio::test]
    async fn a_columba_dialer_sends_its_identity_and_settles_without_native_metadata() {
        let local = LocalPeer {
            identity: BleIdentity::new([1; 16]),
            endpoint: linux(),
            capabilities: caps(0x0080),
            discovery_groups: DiscoveryGroupSet::reticulum().hashes(),
        };
        let peer_identity = BleIdentity::new([2; 16]);
        let mut link = ColumbaLink {
            address: BleAddress::new([3; 6]),
            peer_identity: Some(peer_identity),
            sent_identity: None,
        };

        let established = drive_handshake(&mut link, HandshakeRole::Dialer, local, Some(-42))
            .await
            .unwrap();

        assert_eq!(
            established,
            EstablishedPeer {
                identity: peer_identity,
                transport: EstablishedTransport::ColumbaGatt,
                peer_rssi: Some(-42),
            }
        );
        assert_eq!(link.sent_identity, Some(local.identity));
    }

    #[tokio::test]
    async fn a_columba_listener_uses_the_received_identity_without_writing_one() {
        let local = LocalPeer {
            identity: BleIdentity::new([1; 16]),
            endpoint: android(),
            capabilities: caps(0x0080),
            discovery_groups: DiscoveryGroupSet::reticulum().hashes(),
        };
        let peer_identity = BleIdentity::new([2; 16]);
        let mut link = ColumbaLink {
            address: BleAddress::new([3; 6]),
            peer_identity: Some(peer_identity),
            sent_identity: None,
        };

        let established = drive_handshake(&mut link, HandshakeRole::Listener, local, None)
            .await
            .unwrap();

        assert_eq!(established.identity, peer_identity);
        assert_eq!(established.transport, EstablishedTransport::ColumbaGatt);
        assert_eq!(link.sent_identity, None);
    }

    impl BleSink for LoopbackSink {
        type Error = Closed;

        async fn send_frame(&mut self, frame: &[u8]) -> Result<(), Closed> {
            self.data_tx.send(frame.to_vec()).await.map_err(|_| Closed)
        }
    }

    impl BleSink for BlockingSink {
        type Error = Closed;

        async fn send_frame(&mut self, _frame: &[u8]) -> Result<(), Closed> {
            if let Some(started) = self.started.take() {
                let _ = started.send(());
            }
            std::future::pending().await
        }
    }

    fn link_pair(addr_a: BleAddress, addr_b: BleAddress) -> (LoopbackLink, LoopbackLink) {
        let (ctl_a_tx, ctl_a_rx) = mpsc::channel(8);
        let (ctl_b_tx, ctl_b_rx) = mpsc::channel(8);
        let (dat_a_tx, dat_a_rx) = mpsc::channel(8);
        let (dat_b_tx, dat_b_rx) = mpsc::channel(8);
        let a = LoopbackLink {
            address: addr_b,
            control_tx: ctl_a_tx,
            control_rx: ctl_b_rx,
            data_tx: dat_a_tx,
            data_rx: dat_b_rx,
            code: None,            // cache: group-only-links (tests)
            nearby: false,         // cache: group-only-links (tests)
            sent: Arc::default(),  // cache: group-only-links (tests)
        };
        let b = LoopbackLink {
            address: addr_a,
            control_tx: ctl_b_tx,
            control_rx: ctl_a_rx,
            data_tx: dat_b_tx,
            data_rx: dat_a_rx,
            code: None,            // cache: group-only-links (tests)
            nearby: false,         // cache: group-only-links (tests)
            sent: Arc::default(),  // cache: group-only-links (tests)
        };
        (a, b)
    }

    struct LoopbackBleBackend {
        inbound_rx: mpsc::Receiver<LoopbackLink>,
        peer_inbound_tx: mpsc::Sender<LoopbackLink>,
        our_address: BleAddress,
        peer_address: BleAddress,
        sighting_pending: bool,
        dialed: Option<LoopbackLink>,
    }

    impl LoopbackBleBackend {
        fn pair() -> (Self, Self) {
            let addr_a = BleAddress::new([0xAA; 6]);
            let addr_b = BleAddress::new([0xBB; 6]);
            let (a_inbound_tx, a_inbound_rx) = mpsc::channel(8);
            let (b_inbound_tx, b_inbound_rx) = mpsc::channel(8);
            let a = Self {
                inbound_rx: a_inbound_rx,
                peer_inbound_tx: b_inbound_tx,
                our_address: addr_a,
                peer_address: addr_b,
                sighting_pending: true,
                dialed: None,
            };
            let b = Self {
                inbound_rx: b_inbound_rx,
                peer_inbound_tx: a_inbound_tx,
                our_address: addr_b,
                peer_address: addr_a,
                sighting_pending: false,
                dialed: None,
            };
            (a, b)
        }
    }

    impl BleBackend<8> for LoopbackBleBackend {
        type Error = Closed;
        type Link = LoopbackLink;

        async fn set_advertising(&mut self, _mode: AdvertisingMode) -> Result<(), Closed> {
            Ok(())
        }

        async fn next_event(&mut self) -> BleEvent<LoopbackLink> {
            if self.sighting_pending {
                self.sighting_pending = false;
                return BleEvent::Sighting {
                    address: self.peer_address,
                    rssi: None,
                };
            }
            if let Some(link) = self.dialed.take() {
                return BleEvent::LinkReady {
                    link,
                    origin: Origin::Dialed,
                    peer_rssi: None,
                };
            }
            match self.inbound_rx.recv().await {
                Some(link) => BleEvent::LinkReady {
                    link,
                    origin: Origin::Accepted,
                    peer_rssi: None,
                },
                None => std::future::pending().await,
            }
        }

        async fn dial(
            &mut self,
            address: BleAddress,
        ) -> prns_core::interfaces::bluetooth_auto::DialOutcome {
            let (mine, theirs) = link_pair(self.our_address, address);
            if self.peer_inbound_tx.send(theirs).await.is_ok() {
                self.dialed = Some(mine);
                prns_core::interfaces::bluetooth_auto::DialOutcome::Started
            } else {
                prns_core::interfaces::bluetooth_auto::DialOutcome::Busy
            }
        }
    }

    #[derive(Debug, PartialEq, Eq)]
    enum StartupCall {
        Radio(RadioMode),
        Capabilities(LinkCapabilities),
        Advertising(AdvertisingMode),
        Scanning(ScanningMode),
        NextEvent,
    }

    struct RecordingStartupBackend {
        calls: Vec<StartupCall>,
        first_event: Option<oneshot::Sender<Vec<StartupCall>>>,
    }

    impl BleBackend<7> for RecordingStartupBackend {
        type Error = Closed;
        type Link = LoopbackLink;

        async fn set_radio_mode(&mut self, mode: RadioMode) -> Result<(), Closed> {
            self.calls.push(StartupCall::Radio(mode));
            Ok(())
        }

        async fn local_capabilities(
            &mut self,
            configured: LinkCapabilities,
        ) -> Result<LinkCapabilities, Closed> {
            self.calls.push(StartupCall::Capabilities(configured));
            Ok(configured)
        }

        async fn set_advertising(&mut self, mode: AdvertisingMode) -> Result<(), Closed> {
            self.calls.push(StartupCall::Advertising(mode));
            Ok(())
        }

        async fn set_scanning(&mut self, mode: ScanningMode) -> Result<(), Closed> {
            self.calls.push(StartupCall::Scanning(mode));
            Ok(())
        }

        async fn next_event(&mut self) -> BleEvent<LoopbackLink> {
            if let Some(first_event) = self.first_event.take() {
                self.calls.push(StartupCall::NextEvent);
                let _ = first_event.send(std::mem::take(&mut self.calls));
            }
            std::future::pending().await
        }

        async fn dial(
            &mut self,
            _address: BleAddress,
        ) -> prns_core::interfaces::bluetooth_auto::DialOutcome {
            prns_core::interfaces::bluetooth_auto::DialOutcome::UnknownPeer
        }
    }

    #[tokio::test]
    async fn ios_gatt_only_startup_enables_scanning_before_waiting_for_peers() {
        let (first_event_tx, first_event_rx) = oneshot::channel();
        let capabilities = LinkCapabilities {
            l2cap: None,
            link_mtu: contract::BLE_HW_MTU as u16,
        };
        let bluetooth = BluetoothAuto::<_, 7>::new(
            RecordingStartupBackend {
                calls: Vec::new(),
                first_event: Some(first_event_tx),
            },
            BleIdentity::new([1; 16]),
            Endpoint::CoreBluetooth(AppleHost::Ios),
            capabilities,
        );
        let status = bluetooth.status();
        assert!(status.is_enabled());
        let (fleet, _detached_fleet) = Fleet::detached(status.id());
        let calls = tokio::select! {
            result = tokio::time::timeout(Duration::from_secs(1), first_event_rx) => {
                result.unwrap().unwrap()
            }
            () = bluetooth.run(fleet) => unreachable!("the BLE supervisor runs until cancelled"),
        };
        assert_eq!(
            calls,
            vec![
                StartupCall::Radio(RadioMode::On),
                StartupCall::Capabilities(capabilities),
                StartupCall::Advertising(AdvertisingMode::On),
                StartupCall::Scanning(ScanningMode::On),
                StartupCall::NextEvent,
            ]
        );
    }

    #[tokio::test]
    async fn two_nodes_handshake_over_loopback_and_a_frame_crosses() {
        let local_a = LocalPeer {
            identity: BleIdentity::new([1u8; 16]),
            endpoint: mac(),
            capabilities: caps(0x0081),
            discovery_groups: DiscoveryGroupSet::reticulum().hashes(),
        };
        let local_b = LocalPeer {
            identity: BleIdentity::new([2u8; 16]),
            endpoint: linux(),
            capabilities: caps(0x0082),
            discovery_groups: DiscoveryGroupSet::reticulum().hashes(),
        };
        let (mut backend_a, mut backend_b) = LoopbackBleBackend::pair();

        let dialer = async move {
            let BleEvent::Sighting { address, .. } = backend_a.next_event().await else {
                unreachable!("the dialer side only sights")
            };
            assert_eq!(
                backend_a.dial(address).await,
                prns_core::interfaces::bluetooth_auto::DialOutcome::Started
            );
            let BleEvent::LinkReady { mut link, .. } = backend_a.next_event().await else {
                unreachable!("the dial completes into a link")
            };
            let established = drive_handshake(&mut link, HandshakeRole::Dialer, local_a, None)
                .await
                .unwrap();
            (established, link)
        };
        let listener = async move {
            let BleEvent::LinkReady { mut link, .. } = backend_b.next_event().await else {
                unreachable!("the listener side accepts an inbound link")
            };
            let established = drive_handshake(&mut link, HandshakeRole::Listener, local_b, None)
                .await
                .unwrap();
            (established, link)
        };
        let ((established_a, link_a), (established_b, link_b)) = tokio::join!(dialer, listener);
        let (endpoint_a, _) = native_transport(established_a);
        let (endpoint_b, _) = native_transport(established_b);

        assert_eq!(established_a.identity, local_b.identity);
        assert_eq!(endpoint_a, local_b.endpoint);
        assert_eq!(established_b.identity, local_a.identity);
        assert_eq!(endpoint_b, local_a.endpoint);

        let (source_a, sink_a) = link_a.into_data();
        let (source_b, sink_b) = link_b.into_data();
        let member_a = BluetoothPeer::new(established_a.identity, source_a, sink_a);
        let member_b = BluetoothPeer::new(established_b.identity, source_b, sink_b);

        let (discard_a, _discard_a_rx) = mpsc::unbounded_channel::<std::vec::Vec<u8>>();
        let (mut out_a_producer, out_a_consumer) = tokio_grant_lane(TEST_FRAME_CAP, 2);
        let seam_a = MockSeam {
            inbound: discard_a,
            sink: std::vec::Vec::new(),
            outbound: out_a_consumer,
        };

        let (capture_tx, mut capture_rx) = mpsc::unbounded_channel::<std::vec::Vec<u8>>();
        let (_idle_b_producer, idle_b_consumer) = tokio_grant_lane(TEST_FRAME_CAP, 2);
        let seam_b = MockSeam {
            inbound: capture_tx,
            sink: std::vec::Vec::new(),
            outbound: idle_b_consumer,
        };

        tokio::spawn(member_a.run(seam_a));
        tokio::spawn(member_b.run(seam_b));

        let frame = [0x10u8, 0x20, 0x30, 0x40];
        out_a_producer.try_grant().unwrap().fill(&frame);
        out_a_producer.commit();

        let received = tokio::time::timeout(Duration::from_secs(2), capture_rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(received, frame);
    }

    #[tokio::test]
    async fn a_blocked_peer_does_not_stall_another_peer() {
        let (slow_data_tx, slow_data_rx) = mpsc::channel(1);
        let _keep_slow_source_alive = slow_data_tx;
        let (slow_started_tx, slow_started_rx) = oneshot::channel();
        let slow_peer = BluetoothPeer::new(
            BleIdentity::new([1; 16]),
            LoopbackSource {
                data_rx: slow_data_rx,
            },
            BlockingSink {
                started: Some(slow_started_tx),
            },
        );
        let (slow_discard_tx, _slow_discard_rx) = mpsc::unbounded_channel::<std::vec::Vec<u8>>();
        let (mut slow_outbound_tx, slow_outbound_rx) = tokio_grant_lane(TEST_FRAME_CAP, 2);
        let slow_seam = MockSeam {
            inbound: slow_discard_tx,
            sink: std::vec::Vec::new(),
            outbound: slow_outbound_rx,
        };
        let slow_task = tokio::spawn(slow_peer.run(slow_seam));

        slow_outbound_tx.try_grant().unwrap().fill(&[0xAA]);
        slow_outbound_tx.commit();
        tokio::time::timeout(Duration::from_secs(1), slow_started_rx)
            .await
            .unwrap()
            .unwrap();

        let (fast_data_tx, fast_data_rx) = mpsc::channel(1);
        let (fast_sink_tx, mut fast_sink_rx) = mpsc::channel(1);
        let fast_peer = BluetoothPeer::new(
            BleIdentity::new([2; 16]),
            LoopbackSource {
                data_rx: fast_data_rx,
            },
            LoopbackSink {
                data_tx: fast_sink_tx,
            },
        );
        let (fast_capture_tx, mut fast_capture_rx) = mpsc::unbounded_channel::<std::vec::Vec<u8>>();
        let (_fast_outbound_tx, fast_outbound_rx) = tokio_grant_lane(TEST_FRAME_CAP, 2);
        let fast_seam = MockSeam {
            inbound: fast_capture_tx,
            sink: std::vec::Vec::new(),
            outbound: fast_outbound_rx,
        };
        let fast_task = tokio::spawn(fast_peer.run(fast_seam));

        fast_data_tx.send(vec![0x10, 0x20]).await.unwrap();
        let received = tokio::time::timeout(Duration::from_secs(1), fast_capture_rx.recv())
            .await
            .unwrap()
            .unwrap();

        assert_eq!(received, [0x10, 0x20]);
        assert!(fast_sink_rx.try_recv().is_err());
        assert!(!slow_task.is_finished());

        slow_task.abort();
        fast_task.abort();
    }

    #[test]
    fn configured_policy_reaches_a_bluetooth_auto_peer_descriptor() {
        let identity = BleIdentity::new([0x44; 16]);
        let (link, _peer) = link_pair(BleAddress::new([0x11; 6]), BleAddress::new([0x22; 6]));
        let (source, sink) = link.into_data();
        let policy = contract::defaults_for_bitrate(contract::BLE_BITRATE_GUESS_BPS).configured(
            ConfiguredInterfacePolicy {
                mode: Some(prns_core::interfaces::InterfaceMode::AccessPoint),
                bitrate: Some(prns_core::interfaces::BitrateBps::guess(7_654_321)),
                ..ConfiguredInterfacePolicy::default()
            },
        );
        let member = BluetoothPeer::with_policy(identity, source, sink, policy);

        assert_eq!(member.descriptor(), policy.descriptor(member.id()));
    }

    #[tokio::test]
    async fn concurrent_group_replacements_settle_in_request_order() {
        fn groups(name: &str) -> DiscoveryGroupSet {
            let id = prns_core::interfaces::DiscoveryGroupId::parse(name).expect("valid group");
            DiscoveryGroupSet::singleton(id).expect("valid set")
        }

        let status = BluetoothAutoStatus::new();
        status.mark_up();
        let initial = status.discovery_groups();
        let first = groups("alpha");
        let second = groups("bravo");
        let first_task = {
            let status = status.clone();
            tokio::spawn(async move { status.replace_discovery_groups(first).await })
        };
        tokio::task::yield_now().await;
        let second_task = {
            let status = status.clone();
            tokio::spawn(async move { status.replace_discovery_groups(second).await })
        };

        let first_requested = status.wait_for_discovery_groups_change(&initial).await;
        assert_eq!(first_requested, first);
        status.acknowledge_discovery_groups(first_requested);
        let second_requested = status
            .wait_for_discovery_groups_change(&first_requested)
            .await;
        assert_eq!(second_requested, second);
        status.acknowledge_discovery_groups(second_requested);

        assert_eq!(
            first_task.await.expect("first task"),
            DiscoveryGroupApplyOutcome::Applied
        );
        assert_eq!(
            second_task.await.expect("second task"),
            DiscoveryGroupApplyOutcome::Applied
        );
    }

    #[tokio::test]
    async fn a_gatt_only_listener_settles_the_link_on_the_floor() {
        let local_a = LocalPeer {
            identity: BleIdentity::new([1u8; 16]),
            endpoint: mac(),
            capabilities: caps(0x0081),
            discovery_groups: DiscoveryGroupSet::reticulum().hashes(),
        };
        let local_b = LocalPeer {
            identity: BleIdentity::new([2u8; 16]),
            endpoint: linux(),
            capabilities: LinkCapabilities {
                l2cap: None,
                link_mtu: 247,
            },
            discovery_groups: DiscoveryGroupSet::reticulum().hashes(),
        };
        let (mut backend_a, mut backend_b) = LoopbackBleBackend::pair();

        let dialer = async move {
            let BleEvent::Sighting { address, .. } = backend_a.next_event().await else {
                unreachable!("the dialer side only sights")
            };
            assert_eq!(
                backend_a.dial(address).await,
                prns_core::interfaces::bluetooth_auto::DialOutcome::Started
            );
            let BleEvent::LinkReady { mut link, .. } = backend_a.next_event().await else {
                unreachable!("the dial completes into a link")
            };
            drive_handshake(&mut link, HandshakeRole::Dialer, local_a, None)
                .await
                .unwrap()
        };
        let listener = async move {
            let BleEvent::LinkReady { mut link, .. } = backend_b.next_event().await else {
                unreachable!("the listener side accepts an inbound link")
            };
            drive_handshake(&mut link, HandshakeRole::Listener, local_b, None)
                .await
                .unwrap()
        };
        let (established_a, established_b) = tokio::join!(dialer, listener);
        let (endpoint_a, capabilities_a) = native_transport(established_a);
        let (endpoint_b, capabilities_b) = native_transport(established_b);

        let arr_a = l2cap_arrangement(local_a.endpoint, endpoint_a);
        let arr_b = l2cap_arrangement(local_b.endpoint, endpoint_b);
        assert_eq!(
            l2cap_plan(
                arr_a,
                HandshakeRole::Dialer,
                local_a.endpoint,
                &local_a.capabilities,
                &capabilities_a,
            ),
            L2capPlan::None
        );
        assert_eq!(
            l2cap_plan(
                arr_b,
                HandshakeRole::Listener,
                local_b.endpoint,
                &local_b.capabilities,
                &capabilities_b,
            ),
            L2capPlan::None
        );
    }

    #[tokio::test]
    async fn an_android_peer_is_the_l2cap_opener_and_the_mac_accepts() {
        let mac_local = LocalPeer {
            identity: BleIdentity::new([1u8; 16]),
            endpoint: mac(),
            capabilities: caps(0x00c0),
            discovery_groups: DiscoveryGroupSet::reticulum().hashes(),
        };
        let android_local = LocalPeer {
            identity: BleIdentity::new([2u8; 16]),
            endpoint: android(),
            capabilities: caps(0x0080),
            discovery_groups: DiscoveryGroupSet::reticulum().hashes(),
        };
        let (mut mac_backend, mut android_backend) = LoopbackBleBackend::pair();

        let mac_side = async move {
            let BleEvent::Sighting { address, .. } = mac_backend.next_event().await else {
                unreachable!("mac sights android")
            };
            assert_eq!(
                mac_backend.dial(address).await,
                prns_core::interfaces::bluetooth_auto::DialOutcome::Started
            );
            let BleEvent::LinkReady { mut link, .. } = mac_backend.next_event().await else {
                unreachable!("the dial completes into a link")
            };
            drive_handshake(&mut link, HandshakeRole::Dialer, mac_local, None)
                .await
                .unwrap()
        };
        let android_side = async move {
            let BleEvent::LinkReady { mut link, .. } = android_backend.next_event().await else {
                unreachable!("android accepts an inbound link")
            };
            drive_handshake(&mut link, HandshakeRole::Listener, android_local, None)
                .await
                .unwrap()
        };
        let (mac_established, android_established) = tokio::join!(mac_side, android_side);
        let (mac_endpoint, mac_capabilities) = native_transport(mac_established);
        let (_, android_capabilities) = native_transport(android_established);

        let arr = l2cap_arrangement(mac_local.endpoint, mac_endpoint);
        let mac_keeper = is_keeper(
            arr,
            HandshakeRole::Dialer,
            mac_local.identity,
            mac_local.endpoint,
            mac_established.identity,
        );
        let android_keeper = is_keeper(
            arr,
            HandshakeRole::Listener,
            android_local.identity,
            android_local.endpoint,
            android_established.identity,
        );
        assert!(!mac_keeper);
        assert!(!android_keeper);
        assert_eq!(
            l2cap_plan(
                arr,
                HandshakeRole::Listener,
                android_local.endpoint,
                &android_local.capabilities,
                &android_capabilities,
            ),
            L2capPlan::None
        );
        assert_eq!(
            l2cap_plan(
                arr,
                HandshakeRole::Dialer,
                mac_local.endpoint,
                &mac_local.capabilities,
                &mac_capabilities,
            ),
            L2capPlan::Accept
        );
    }

    fn idle_seam() -> MockSeam {
        let (discard, _discard_rx) = mpsc::unbounded_channel::<std::vec::Vec<u8>>();
        let (_idle_producer, idle_consumer) = tokio_grant_lane(TEST_FRAME_CAP, 2);
        MockSeam {
            inbound: discard,
            sink: std::vec::Vec::new(),
            outbound: idle_consumer,
        }
    }

    #[tokio::test]
    async fn a_dying_member_fires_its_close_signal() {
        let addr = BleAddress::new([0x11; 6]);
        let (link_a, link_b) = link_pair(addr, BleAddress::new([0x22; 6]));
        let (source, sink) = link_a.into_data();
        drop(link_b);

        let identity = BleIdentity::new([1u8; 16]);
        let (closed_tx, mut closed_rx) = mpsc::unbounded_channel::<PeerClosed>();
        let member =
            BluetoothPeer::new(identity, source, sink).report_close_to(addr, closed_tx.clone());
        let status = member.status();
        tokio::spawn(member.run(idle_seam()));

        let reported = tokio::time::timeout(Duration::from_secs(2), closed_rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!((reported.identity, reported.address), (identity, addr));
        assert!(reported.matches(addr, &status));
    }

    #[test]
    fn queued_close_belongs_to_one_incarnation_even_at_the_same_address() {
        let identity = BleIdentity::new([1; 16]);
        let address = BleAddress::new([2; 6]);
        let id = InterfaceId::from_channel_tag(InterfaceKind::BluetoothPeer, identity.as_bytes());
        let old = TokioInterfaceStatus::new_unaccounted(id, ConnectionState::Connected);
        let replacement = TokioInterfaceStatus::new_unaccounted(id, ConnectionState::Connected);
        let delayed = PeerClosed {
            #[cfg(feature="cache-diagnostics")]
            diagnostic_operation:None,
            identity,
            address,
            status: old.clone(),
        };
        let current = PeerClosed {
            #[cfg(feature="cache-diagnostics")]
            diagnostic_operation:None,
            identity,
            address,
            status: replacement.clone(),
        };
        assert_eq!(
            [
                delayed.matches(address, &old),
                delayed.matches(address, &replacement),
                current.matches(address, &replacement),
                current.matches(BleAddress::new([3; 6]), &replacement),
            ],
            [true, false, true, false]
        );
    }

    #[tokio::test]
    async fn a_torn_down_member_does_not_fire_its_close_signal() {
        let addr = BleAddress::new([0x11; 6]);
        let (link_a, link_b) = link_pair(addr, BleAddress::new([0x22; 6]));
        let (source, sink) = link_a.into_data();
        let _keep_peer_alive = link_b;

        let (closed_tx, mut closed_rx) = mpsc::unbounded_channel::<PeerClosed>();
        let member = BluetoothPeer::new(BleIdentity::new([1u8; 16]), source, sink)
            .report_close_to(addr, closed_tx.clone());
        let handle = tokio::spawn(member.run(idle_seam()));

        tokio::time::sleep(Duration::from_millis(50)).await;
        handle.abort();
        tokio::time::sleep(Duration::from_millis(50)).await;

        assert!(closed_rx.try_recv().is_err());
    }
    struct ReplacementGate {
        inbound: std::sync::atomic::AtomicUsize,
        old_dropped: AtomicBool,
        old_drop: tokio::sync::Notify,
        picked: AtomicBool,
        handled: tokio::sync::Notify,
        wait_for_old_drop: AtomicBool,
    }
    struct ObservedLoopback {
        link: LoopbackLink,
        gate: Option<Arc<ReplacementGate>>,
        received: mpsc::UnboundedSender<Vec<u8>>,
        retirement: Option<Arc<super::cache_listener_notify_control_tests::NotificationSession>>,
    }
    struct ObservedSource {
        inner: LoopbackSource,
        gate: Option<Arc<ReplacementGate>>,
        received: mpsc::UnboundedSender<Vec<u8>>,
    }
    impl Drop for ObservedSource {
        fn drop(&mut self) {
            if let Some(gate)=&self.gate {
                gate.old_dropped.store(true,Ordering::SeqCst);
                gate.old_drop.notify_one();
            }
        }
    }
    impl BleSource for ObservedSource {
        type Error=Closed;
        async fn recv_frame(&mut self,out:&mut[u8])->Result<usize,Closed>{
            let len=self.inner.recv_frame(out).await?;
            self.received.send(out[..len].to_vec()).unwrap();Ok(len)
        }
    }
    impl BleLink for ObservedLoopback {
        type Error=Closed;type Source=ObservedSource;type Sink=LoopbackSink;
        fn peer_protocol(&self)->PeerProtocol{self.link.peer_protocol()}
        fn address(&self)->BleAddress{self.link.address()}
        fn retirement_witness(&self)->impl Fn()->bool+Send+Sync+'static{
            let retirement=self.retirement.clone();
            move || retirement.as_ref().is_some_and(|session|session.is_closed())
        }
        async fn control_send(&mut self,msg:&Control)->Result<(),Closed>{self.link.control_send(msg).await}
        async fn control_recv(&mut self)->Result<Control,Closed>{self.link.control_recv().await}
        async fn upgrade(&mut self,plan:&L2capPlan)->Result<(),Closed>{self.link.upgrade(plan).await}
        fn into_data(self)->(ObservedSource,LoopbackSink){
            let (inner,sink)=self.link.into_data();
            (ObservedSource{inner,gate:self.gate,received:self.received},sink)
        }
    }
    struct ReplacementBackend {
        incoming:mpsc::UnboundedReceiver<ObservedLoopback>,
        gate:Arc<ReplacementGate>,
        closes:Arc<std::sync::atomic::AtomicUsize>,
    }
    impl BleBackend<7> for ReplacementBackend {
        type Error=Closed;type Link=ObservedLoopback;
        async fn set_radio_mode(&mut self,_:RadioMode)->Result<(),Closed>{Ok(())}
        async fn local_capabilities(&mut self,c:LinkCapabilities)->Result<LinkCapabilities,Closed>{Ok(c)}
        async fn set_advertising(&mut self,_:AdvertisingMode)->Result<(),Closed>{Ok(())}
        async fn set_scanning(&mut self,_:ScanningMode)->Result<(),Closed>{Ok(())}
        async fn next_event(&mut self)->BleEvent<ObservedLoopback>{
            let link=self.incoming.recv().await.unwrap();
            self.gate.inbound.fetch_add(1,Ordering::SeqCst);BleEvent::Inbound(link)
        }
        async fn dial(&mut self,_:BleAddress)->contract::DialOutcome{contract::DialOutcome::UnknownPeer}
        async fn on_link_closed(&mut self,_:BleAddress){self.closes.fetch_add(1,Ordering::SeqCst);}
    }
    struct SettleBeforeOldClose(Arc<ReplacementGate>);
    impl super::super::BleEventSelector for SettleBeforeOldClose {
        async fn select<T>(&mut self,s:super::super::BleEventSources<impl Future<Output=T>,impl Future<Output=T>,impl Future<Output=T>,impl Future<Output=T>,impl Future<Output=T>>)->T{
            if self.0.inbound.load(Ordering::SeqCst)>=2 {
                if !self.0.picked.swap(true,Ordering::SeqCst) {
                    if self.0.wait_for_old_drop.load(Ordering::SeqCst) && !self.0.old_dropped.load(Ordering::SeqCst){self.0.old_drop.notified().await;}
                    return s.handshake.await;
                }
                self.0.handled.notify_one();
            }
            tokio::select!{biased;
                x=s.backend=>x,x=s.handshake=>x,x=s.closed=>x,x=s.disabled=>x,x=s.groups=>x,
            }
        }
    }
    fn replacement_gate()->Arc<ReplacementGate>{
        Arc::new(ReplacementGate{inbound:std::sync::atomic::AtomicUsize::new(0),old_dropped:AtomicBool::new(false),old_drop:tokio::sync::Notify::new(),picked:AtomicBool::new(false),handled:tokio::sync::Notify::new(),wait_for_old_drop:AtomicBool::new(true)})
    }
    fn replacement_local()->LocalPeer{
        LocalPeer{identity:BleIdentity::new([1;16]),endpoint:Endpoint::CoreBluetooth(AppleHost::Ios),capabilities:LinkCapabilities{l2cap:None,link_mtu:512},discovery_groups:DiscoveryGroupSet::reticulum().hashes()}
    }
    fn replacement_link(gate:Option<Arc<ReplacementGate>>,received:mpsc::UnboundedSender<Vec<u8>>)->(ObservedLoopback,mpsc::Receiver<Control>,mpsc::Sender<Vec<u8>>){
        let (incoming,control_rx)=mpsc::channel(8);let (control_tx,welcomes)=mpsc::channel(8);
        let (data,data_rx)=mpsc::channel(8);let(data_tx,_outbound)=mpsc::channel(8);
        incoming.try_send(Control::Hello{identity:BleIdentity::new([2;16]),endpoint:android(),capabilities:LinkCapabilities{l2cap:None,link_mtu:512},peer_rssi:None,discovery_groups:contract::PeerDiscoveryGroups::LegacyReticulum}).unwrap();
        (ObservedLoopback{link:LoopbackLink{address:BleAddress::new([0x42;6]),control_tx,control_rx,data_tx,data_rx,code:None,nearby:false,sent:Arc::default()},gate,received,retirement:None},welcomes,data) // cache: group-only-links (tests: code, sent)
    }

    #[tokio::test]
    async fn queued_old_member_close_is_applied_before_replacement_settlement() {
        use prns_runtime::runtime::{PrnsNode,PrnsNodeRecipe,ManuallyAttached,NoPersistence,NoRemoteControlHostControls};
        use prns_core::{storage::GrowableHeap,remote_control::RemoteControlService};
        let gate=replacement_gate();let(incoming,receiver)=mpsc::unbounded_channel();let(received,mut frames)=mpsc::unbounded_channel();
        let backend=ReplacementBackend{incoming:receiver,gate:gate.clone(),closes:Arc::new(std::sync::atomic::AtomicUsize::new(0))};
        let local=replacement_local();
        let supervisor=BluetoothAuto::<_,7>::new(backend,local.identity,local.endpoint,local.capabilities).with_event_selector(SettleBeforeOldClose(gate.clone()));
        let status=supervisor.status();
        let node=PrnsNode::new(PrnsNodeRecipe{remote_control:RemoteControlService::Unavailable.into(),transport_identity:None,pre_configured_destinations:[],app_state:NoRemoteControlHostControls,storage:GrowableHeap,request_endpoints:(),on_event:|_,_|{},interfaces:ManuallyAttached,persistence:NoPersistence});
        let _supervised=node.handle().supervise(supervisor);
        let exercise=async{
            let(a,mut welcome_a,data_a)=replacement_link(Some(gate.clone()),received.clone());incoming.send(a).unwrap_or_else(|_|panic!("fixture ingress"));
            assert!(matches!(welcome_a.recv().await,Some(Control::Welcome{..})));
            while status.shared.members.lock().unwrap().is_empty(){tokio::task::yield_now().await;}
            data_a.send(vec![1,2]).await.unwrap();assert_eq!(frames.recv().await,Some(vec![1,2]));
            drop(data_a); // Actual Apple subscription replacement closes this old DATA sender.
            let(b,mut welcome_b,data_b)=replacement_link(None,received);incoming.send(b).unwrap_or_else(|_|panic!("fixture ingress"));
            assert!(matches!(welcome_b.recv().await,Some(Control::Welcome{..})));
            gate.handled.notified().await;
            assert!(gate.old_dropped.load(Ordering::SeqCst));
            assert!(data_b.send(vec![7,8]).await.is_ok(),"new member must survive queued old close");
            assert_eq!(frames.recv().await,Some(vec![7,8]));
            assert_eq!(status.shared.members.lock().unwrap().len(),1);
        };
        tokio::select!{biased;result=tokio::time::timeout(Duration::from_secs(2),exercise)=>result.unwrap(),_=node.run()=>panic!("node stopped")}
    }

    #[tokio::test]
    async fn exact_retirement_witness_precedes_old_member_close_production() {
        use prns_runtime::runtime::{PrnsNode,PrnsNodeRecipe,ManuallyAttached,NoPersistence,NoRemoteControlHostControls};
        use prns_core::{storage::GrowableHeap,remote_control::RemoteControlService};
        let gate=replacement_gate();gate.wait_for_old_drop.store(false,Ordering::SeqCst);let(incoming,receiver)=mpsc::unbounded_channel();let(received,mut frames)=mpsc::unbounded_channel();
        let backend=ReplacementBackend{incoming:receiver,gate:gate.clone(),closes:Arc::new(std::sync::atomic::AtomicUsize::new(0))};
        let local=replacement_local();
        let supervisor=BluetoothAuto::<_,7>::new(backend,local.identity,local.endpoint,local.capabilities).with_event_selector(SettleBeforeOldClose(gate.clone()));
        let status=supervisor.status();
        let node=PrnsNode::new(PrnsNodeRecipe{remote_control:RemoteControlService::Unavailable.into(),transport_identity:None,pre_configured_destinations:[],app_state:NoRemoteControlHostControls,storage:GrowableHeap,request_endpoints:(),on_event:|_,_|{},interfaces:ManuallyAttached,persistence:NoPersistence});
        let _supervised=node.handle().supervise(supervisor);
        let exercise=async{
            let(mut a,mut welcome_a,data_a)=replacement_link(Some(gate.clone()),received.clone());
            let retirement=Arc::new(super::cache_listener_notify_control_tests::NotificationSession::new());
            a.retirement=Some(retirement.clone());
            incoming.send(a).unwrap_or_else(|_|panic!("fixture ingress"));
            assert!(matches!(welcome_a.recv().await,Some(Control::Welcome{..})));
            while status.shared.members.lock().unwrap().is_empty(){tokio::task::yield_now().await;}
            data_a.send(vec![1,2]).await.unwrap();assert_eq!(frames.recv().await,Some(vec![1,2]));
            // Keep A's source/data alive: no member-close can be produced yet. The exact
            // Apple lifetime signal is irreversibly closed by subscription replacement.
            retirement.close();
            assert!(!gate.old_dropped.load(Ordering::SeqCst));
            let(b,mut welcome_b,data_b)=replacement_link(None,received);incoming.send(b).unwrap_or_else(|_|panic!("fixture ingress"));
            assert!(matches!(welcome_b.recv().await,Some(Control::Welcome{..})));
            gate.handled.notified().await;

            assert!(data_b.send(vec![7,8]).await.is_ok(),"new member must survive queued old close");
            assert_eq!(frames.recv().await,Some(vec![7,8]));
            assert_eq!(status.shared.members.lock().unwrap().len(),1);
            drop(data_a);
            while !gate.old_dropped.load(Ordering::SeqCst){tokio::task::yield_now().await;}
            tokio::task::yield_now().await;
            data_b.send(vec![9,10]).await.unwrap();
            assert_eq!(frames.recv().await,Some(vec![9,10]));
            assert_eq!(status.shared.members.lock().unwrap().len(),1);
        };
        tokio::select!{biased;result=tokio::time::timeout(Duration::from_secs(2),exercise)=>result.unwrap(),_=node.run()=>panic!("node stopped")}
    }

    #[tokio::test]
    async fn stale_close_cannot_retire_a_new_status_instance_at_the_same_address() {
        let local=replacement_local();let identity=BleIdentity::new([2;16]);let address=BleAddress::new([0x42;6]);
        let mut manager=ConnectionPolicy::<7,DIAL_TRACK>::new(local);let mut pending=Vec::new();let gate=replacement_gate();
        let (_events,receiver)=mpsc::unbounded_channel();let closes=Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let mut backend=ReplacementBackend{incoming:receiver,gate,closes:closes.clone()};
        let (fleet,_tail)=Fleet::detached(InterfaceId::new([0;8]));
        let (_data,data_rx)=mpsc::channel(8);let(data_tx,_out)=mpsc::channel(8);
        let peer=BluetoothPeer::with_policy(identity,LoopbackSource{data_rx},LoopbackSink{data_tx},contract::defaults_for_bitrate(contract::BLE_BITRATE_GUESS_BPS).configured(ConfiguredInterfacePolicy::default()));
        let current=peer.status();let old=TokioInterfaceStatus::new_unaccounted(current.id(),ConnectionState::Connected);
        let attached=fleet.add(peer);let mut members=HashMap::from([(identity,TokioMember{nearby:None,attached,status:current.clone(),address,retirement_witness:Box::new(||false)})]);
        let closed=PeerClosed{#[cfg(feature="cache-diagnostics")]diagnostic_operation:None,identity,address,status:old};
        apply_peer_closed::<_,7>(closed,&mut manager,&mut pending,&mut members,&mut backend).await;
        assert!(members[&identity].status.same_instance(&current));assert_eq!(closes.load(Ordering::SeqCst),0);
        let wrong_address=PeerClosed{#[cfg(feature="cache-diagnostics")]diagnostic_operation:None,identity,address:BleAddress::new([0x43;6]),status:current.clone()};
        apply_peer_closed::<_,7>(wrong_address,&mut manager,&mut pending,&mut members,&mut backend).await;
        assert_eq!(members.len(),1);assert_eq!(closes.load(Ordering::SeqCst),0);
        let owned=PeerClosed{#[cfg(feature="cache-diagnostics")]diagnostic_operation:None,identity,address,status:current};
        apply_peer_closed::<_,7>(owned,&mut manager,&mut pending,&mut members,&mut backend).await;
        assert!(members.is_empty());assert_eq!(closes.load(Ordering::SeqCst),1);
    }

    // cache: group-only-links
    const MEET_WINDOW: u64 = 3000;

    /// Circles for tests: each circle is a secret byte, and its code in a window is the HMAC of the window under it.
    struct StubMeet {
        secrets: std::vec::Vec<u8>,
        nonce: std::sync::atomic::AtomicU8,
        identity: u8,
        // cache: group-only-links. The Nearby marker while the page is open, and whether a stranger link holds the slot.
        page: Arc<Mutex<Option<[u8; 4]>>>,
        linked: Arc<AtomicBool>,
    }

    impl StubMeet {
        fn new(secrets: &[u8], identity: u8) -> Arc<Self> {
            Arc::new(Self {
                secrets: secrets.to_vec(),
                nonce: std::sync::atomic::AtomicU8::new(0x40),
                identity,
                page: Arc::default(),
                linked: Arc::default(),
            })
        }
        /// A device with its Nearby page open.
        fn with_page(secrets: &[u8], identity: u8, marker: [u8; 4]) -> Arc<Self> {
            let meet = Self::new(secrets, identity);
            *meet.page.lock().unwrap() = Some(marker);
            meet
        }
        fn code_of(secret: u8, window: u64) -> [u8; 4] {
            prns_core::crypto::hmac_sha256(&[secret], &window.to_be_bytes())[..4].try_into().unwrap()
        }
        fn secret_for(&self, code: &[u8; 4]) -> Option<u8> {
            self.secrets.iter().copied().find(|s| (MEET_WINDOW - 1..=MEET_WINDOW + 1).any(|w| &Self::code_of(*s, w) == code))
        }
    }

    impl contract::Meet for StubMeet {
        fn uuid_code(&self, _: &[u8; 16]) -> Option<[u8; 4]> {
            None
        }
        fn matching_code(&self, seen: &[[u8; 4]]) -> Option<[u8; 4]> {
            seen.iter().copied().find(|c| self.secret_for(c).is_some())
        }
        fn prove(&self, code: &[u8; 4], nd: &[u8; 16], nl: &[u8; 16], role: u8) -> Option<[u8; 32]> {
            let secret = self.secret_for(code)?;
            let mut message = nd.to_vec();
            message.extend_from_slice(nl);
            message.push(role);
            Some(prns_core::crypto::hmac_sha256(&[secret], &message))
        }
        fn id_pad(&self, code: &[u8; 4], nd: &[u8; 16], nl: &[u8; 16], role: u8) -> Option<[u8; 16]> {
            let secret = self.secret_for(code)?;
            let mut message = b"id".to_vec();
            message.extend_from_slice(nd);
            message.extend_from_slice(nl);
            message.push(role);
            Some(prns_core::crypto::hmac_sha256(&[secret], &message)[..16].try_into().unwrap())
        }
        fn nonce(&self) -> [u8; 16] {
            [self.nonce.fetch_add(1, Ordering::SeqCst); 16]
        }
        fn identity(&self) -> [u8; 16] {
            [self.identity; 16]
        }
        fn advertised(&self) -> Option<contract::MeetAdvert> {
            None
        }
        fn nearby_marker(&self) -> Option<[u8; 4]> {
            *self.page.lock().unwrap()
        }
        fn nearby_claim(&self) -> Option<contract::NearbyGuard> {
            let marker = self.nearby_marker()?;
            if self.linked.swap(true, Ordering::SeqCst) {
                return None;
            }
            let (page, linked) = (Arc::clone(&self.page), Arc::clone(&self.linked));
            Some(contract::NearbyGuard::new(move || *page.lock().unwrap() == Some(marker), move || linked.store(false, Ordering::SeqCst)))
        }
    }

    fn meet_local(identity: u8, endpoint: Endpoint) -> LocalPeer {
        LocalPeer {
            identity: BleIdentity::new([identity; 16]),
            endpoint,
            capabilities: caps(0),
            discovery_groups: DiscoveryGroupSet::reticulum().hashes(),
        }
    }

    /// Runs the dialer and listener greetings over a loopback link pair, each with its own circles.
    async fn meet_pair(
        dialer: Arc<StubMeet>,
        listener: Arc<StubMeet>,
        code: Option<[u8; 4]>,
    ) -> (HandshakeDone<LoopbackLink>, HandshakeDone<LoopbackLink>, Arc<Mutex<std::vec::Vec<Control>>>, Arc<Mutex<std::vec::Vec<Control>>>) {
        let (mut a, b) = link_pair(BleAddress::new([0xAA; 6]), BleAddress::new([0xBB; 6]));
        a.code = code;
        let (sent_a, sent_b) = (a.sent.clone(), b.sent.clone());
        let d: Arc<dyn contract::Meet> = dialer;
        let l: Arc<dyn contract::Meet> = listener;
        let dialer_task = run_handshake_task(a, HandshakeRole::Dialer, meet_local(1, mac()), BleAddress::new([0xBB; 6]), Origin::Dialed, None, Some(d));
        let listener_task = run_handshake_task(b, HandshakeRole::Listener, meet_local(2, linux()), BleAddress::new([0xAA; 6]), Origin::Accepted, None, Some(l));
        let (done_a, done_b) = tokio::join!(dialer_task, listener_task);
        (done_a, done_b, sent_a, sent_b)
    }

    #[tokio::test]
    async fn circle_members_link_and_the_greeting_has_no_stable_identity() {
        let code = StubMeet::code_of(2, MEET_WINDOW);
        let (a, b, sent_a, sent_b) =
            meet_pair(StubMeet::new(&[1, 2], 0xA1), StubMeet::new(&[2, 3], 0xB2), Some(code)).await;
        let (peer_a, _) = a.outcome.expect("the dialer settles");
        let (peer_b, _) = b.outcome.expect("the listener settles");
        // Each end knows the other by its stable identity, learned after the proof (so a peer is one peer in every window).
        assert_eq!(peer_a.identity, BleIdentity::new([2; 16]));
        assert_eq!(peer_b.identity, BleIdentity::new([1; 16]));
        assert_eq!(a.local_identity, BleIdentity::new([1; 16]));
        assert_eq!(b.local_identity, BleIdentity::new([2; 16]));
        // The greeting shows the window's identity only.
        let shown = |sent: &Arc<Mutex<std::vec::Vec<Control>>>| {
            sent.lock().unwrap().iter().find_map(|m| match m {
                Control::Hello { identity, .. } | Control::Welcome { identity, .. } => Some(*identity),
                _ => None,
            })
        };
        assert_eq!(shown(&sent_a), Some(BleIdentity::new([0xA1; 16])));
        assert_eq!(shown(&sent_b), Some(BleIdentity::new([0xB2; 16])));
        // No message of either side carries the stable identity (1s or 2s) anywhere in its bytes.
        for (sent, stable) in [(&sent_a, [1u8; 16]), (&sent_b, [2u8; 16])] {
            let sent = sent.lock().unwrap();
            assert!(sent.len() >= 2,"the proof messages and the greeting were sent");
            for msg in sent.iter() {
                let mut buf = [0u8; contract::CONTROL_MAX_LEN];
                let n = msg.encode(&mut buf).unwrap();
                assert!(!buf[..n].windows(16).any(|w| w == stable), "stable identity found in {msg:?}");
            }
        }
        // The dialer opened with the offer, before any greeting.
        assert!(matches!(sent_a.lock().unwrap()[0], Control::Meet(contract::MeetControl::Offer { .. })));
        assert!(!sent_a.lock().unwrap().iter().any(|m| matches!(m, Control::Welcome { .. })));
    }

    #[tokio::test]
    async fn a_stranger_is_refused_by_a_member_and_is_told_nothing_about_it() {
        // The dialer is not in the circle: it offers a code of a circle it does not hold, so it cannot prove it.
        let stranger = StubMeet::new(&[77], 0xC3);
        let code = StubMeet::code_of(2, MEET_WINDOW);
        let (a, b, _, sent_b) = meet_pair(stranger.clone(), StubMeet::new(&[2], 0xB2), Some(code)).await;
        assert!(matches!(b.outcome, Err(HandshakeFailure::Aborted(CloseReason::Incompatible))));
        assert!(matches!(a.outcome, Err(HandshakeFailure::Aborted(CloseReason::Incompatible))));
        // The member sent a nonce and a proof, and nothing that names it: no greeting.
        assert!(sent_b.lock().unwrap().iter().all(|m| !matches!(m, Control::Welcome { .. } | Control::Hello { .. })));
        // A code no circle of the member has is refused at the offer, before any answer.
        let (a, b, _, sent_b) =
            meet_pair(stranger, StubMeet::new(&[2], 0xB2), Some(StubMeet::code_of(77, MEET_WINDOW))).await;
        assert!(matches!(b.outcome, Err(HandshakeFailure::Aborted(CloseReason::Incompatible))));
        assert!(matches!(a.outcome, Err(HandshakeFailure::Aborted(CloseReason::Incompatible))));
        assert!(sent_b.lock().unwrap().iter().all(|m| matches!(m, Control::Close { .. })));
    }

    #[tokio::test]
    async fn a_dialer_without_a_code_and_a_columba_peer_are_refused_when_circles_are_set() {
        let (a, b, sent_a, _) = meet_pair(StubMeet::new(&[2], 0xA1), StubMeet::new(&[2], 0xB2), None).await;
        assert!(matches!(a.outcome, Err(HandshakeFailure::Aborted(CloseReason::Incompatible))));
        assert!(sent_a.lock().unwrap().is_empty(), "nothing is sent without a code to offer");
        // The listener, which never hears from it, ends when the link closes.
        assert!(b.outcome.is_err());
        let meet: Arc<dyn contract::Meet> = StubMeet::new(&[2], 0xB2);
        let mut columba = ColumbaLink { address: BleAddress::new([3; 6]), peer_identity: Some(BleIdentity::new([5; 16])), sent_identity: None };
        let refused = drive_handshake_meet(&mut columba, HandshakeRole::Listener, meet_local(2, linux()), None, Some(meet)).await;
        assert_eq!(refused, Err(HandshakeFailure::Aborted(CloseReason::Incompatible)));
        // Without circles the same Columba peer still settles as before.
        let open = drive_handshake_meet(&mut columba, HandshakeRole::Listener, meet_local(2, linux()), None, None).await;
        assert!(open.is_ok());
    }

    // cache: group-only-links (step 5, the Nearby invite exception)
    /// A dialer that saw only a Nearby advert (no circle code) greets a listener, each with its own meet.
    async fn nearby_pair(
        dialer: Arc<StubMeet>,
        listener: Arc<StubMeet>,
    ) -> (HandshakeDone<LoopbackLink>, HandshakeDone<LoopbackLink>, Arc<Mutex<std::vec::Vec<Control>>>, Arc<Mutex<std::vec::Vec<Control>>>) {
        let (mut a, b) = link_pair(BleAddress::new([0xAA; 6]), BleAddress::new([0xBB; 6]));
        a.nearby = true;
        let (sent_a, sent_b) = (a.sent.clone(), b.sent.clone());
        let d: Arc<dyn contract::Meet> = dialer;
        let l: Arc<dyn contract::Meet> = listener;
        let dialer_task = run_handshake_task(a, HandshakeRole::Dialer, meet_local(1, mac()), BleAddress::new([0xBB; 6]), Origin::Dialed, None, Some(d));
        let listener_task = run_handshake_task(b, HandshakeRole::Listener, meet_local(2, linux()), BleAddress::new([0xAA; 6]), Origin::Accepted, None, Some(l));
        let (done_a, done_b) = tokio::join!(dialer_task, listener_task);
        (done_a, done_b, sent_a, sent_b)
    }

    #[tokio::test]
    async fn two_open_nearby_pages_link_a_stranger_with_no_stable_identity_in_any_form() {
        use contract::Meet as _;
        let (a, b) = (StubMeet::with_page(&[], 0xA1, [1, 0, 0, 0]), StubMeet::with_page(&[], 0xB2, [2, 0, 0, 0]));
        let (da, db, sent_a, sent_b) = nearby_pair(a.clone(), b.clone()).await;
        let (peer_a, _) = da.outcome.expect("the dialer settles");
        let (peer_b, _) = db.outcome.expect("the listener settles");
        // Each end knows the other only by the window identity in its greeting; both hold the one slot.
        assert_eq!(peer_a.identity, BleIdentity::new([0xB2; 16]));
        assert_eq!(peer_b.identity, BleIdentity::new([0xA1; 16]));
        assert!(da.nearby.is_some() && db.nearby.is_some());
        assert!(a.nearby_claim().is_none() && b.nearby_claim().is_none(), "the slot is taken on both ends");
        // No message carries the stable identity (1s or 2s), clear or masked, and none is a circle proof message.
        for (sent, stable) in [(&sent_a, [1u8; 16]), (&sent_b, [2u8; 16])] {
            for msg in sent.lock().unwrap().iter() {
                let mut buf = [0u8; contract::CONTROL_MAX_LEN];
                let n = msg.encode(&mut buf).unwrap();
                assert!(!buf[..n].windows(16).any(|w| w == stable), "stable identity found in {msg:?}");
                assert!(!matches!(
                    msg,
                    Control::Meet(contract::MeetControl::Offer { .. } | contract::MeetControl::Answer { .. } | contract::MeetControl::Confirm { .. } | contract::MeetControl::Id { .. })
                ));
            }
        }
        assert!(matches!(sent_a.lock().unwrap()[0], Control::Meet(contract::MeetControl::Nearby { marker: [1, 0, 0, 0] })));
        // Dropping the links frees the slots.
        drop(da.nearby);
        drop(db.nearby);
        assert!(a.nearby_claim().is_some() && b.nearby_claim().is_some());
    }

    #[tokio::test]
    async fn a_stranger_is_refused_when_the_page_is_closed_or_the_slot_is_taken() {
        // The listener's page is closed: it refuses and sends no greeting.
        let (da, db, _, sent_b) = nearby_pair(StubMeet::with_page(&[], 0xA1, [1, 0, 0, 0]), StubMeet::new(&[2], 0xB2)).await;
        assert!(matches!(db.outcome, Err(HandshakeFailure::Aborted(CloseReason::Incompatible))));
        assert!(da.outcome.is_err());
        assert!(sent_b.lock().unwrap().iter().all(|m| matches!(m, Control::Close { .. })));
        // The dialer's own page is closed: it never opens, and nothing is sent but a close.
        let (da, _, sent_a, _) = nearby_pair(StubMeet::new(&[], 0xA1), StubMeet::with_page(&[], 0xB2, [2, 0, 0, 0])).await;
        assert!(da.outcome.is_err());
        assert!(sent_a.lock().unwrap().iter().all(|m| matches!(m, Control::Close { .. })));
        // A second stranger is refused while the slot is taken.
        let b = StubMeet::with_page(&[], 0xB2, [2, 0, 0, 0]);
        let first = nearby_pair(StubMeet::with_page(&[], 0xA1, [1, 0, 0, 0]), b.clone()).await;
        assert!(first.0.outcome.is_ok() && first.1.outcome.is_ok());
        let (second, second_listener, _, _) = nearby_pair(StubMeet::with_page(&[], 0xC3, [3, 0, 0, 0]), b).await;
        assert!(matches!(second_listener.outcome, Err(HandshakeFailure::Aborted(CloseReason::Incompatible))));
        assert!(second.outcome.is_err());
    }
}
