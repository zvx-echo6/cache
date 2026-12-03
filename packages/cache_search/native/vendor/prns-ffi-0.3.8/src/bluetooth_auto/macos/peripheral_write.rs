//! Queue-confined admission for one CoreBluetooth ATT write callback.
//!
//! Validate and reserve the entire batch before publishing any session or message. After the
//! admission boundary, receiver teardown is delivery loss, not a fallible partial batch commit.

use std::collections::HashMap;
use std::sync::Arc;

use tokio::sync::mpsc;

use prns_core::interfaces::bluetooth_auto::{BleIdentity, Control, PeerProtocol};

use super::gatt_link::{
    gatt_inbound_channel, GattInboundReceiver, GattInboundReservation, GattInboundSender,
};
use super::peripheral::can_open_inbound;
use super::CoreBluetoothPeerId;

#[derive(Clone, Copy)]
pub(super) enum InboundProfile {
    Native,
    Columba(BleIdentity),
}

impl InboundProfile {
    pub(super) fn protocol(self) -> PeerProtocol {
        match self {
            Self::Native => PeerProtocol::Native,
            Self::Columba(_) => PeerProtocol::Columba,
        }
    }

    pub(super) fn peer_identity(self) -> Option<BleIdentity> {
        match self {
            Self::Native => None,
            Self::Columba(identity) => Some(identity),
        }
    }
}

/// A queue-owned CONTROL subscription incarnation, never a physical BLE identity.
#[derive(Clone)]
pub(super) struct NativeSubscription(Arc<()>);

impl NativeSubscription {
    pub(super) fn new() -> Self {
        Self(Arc::new(()))
    }
    pub(super) fn same(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.0, &other.0)
    }
}

/// Called only for a native CONTROL subscription callback, with the existing session quota.
pub(super) fn register_native_subscription(
    subscriptions: &mut HashMap<CoreBluetoothPeerId, NativeSubscription>,
    peer: CoreBluetoothPeerId,
    capacity: usize,
) -> bool {
    if !subscriptions.contains_key(&peer) && subscriptions.len() >= capacity {
        return false;
    }
    subscriptions.insert(peer, NativeSubscription::new());
    true
}

/// Reclaim missed-unsubscribe bookkeeping without retiring a live DATA session. The caller
/// obtains its current CONTROL subscriber set on CoreBluetooth's owning serial queue.
pub(super) fn reap_native_subscriptions(
    subscriptions: &mut HashMap<CoreBluetoothPeerId, NativeSubscription>,
    mut still_subscribed: impl FnMut(CoreBluetoothPeerId) -> bool,
) -> usize {
    let before = subscriptions.len();
    subscriptions.retain(|peer, _| still_subscribed(*peer));
    before - subscriptions.len()
}

/// A late unsubscribe must not retire a replacement subscription. The platform's current
/// subscriber list is checked as well because its callback carries no incarnation token.
pub(super) fn may_retire_subscription(
    current: &NativeSubscription,
    expected: &NativeSubscription,
    still_subscribed: bool,
) -> bool {
    !still_subscribed && current.same(expected)
}

// The context is the retained CBCentral in production. Keeping only that platform object
// generic lets tests exercise the actual admission code without constructing Bluetooth objects.
pub(super) struct WriteSession<C> {
    pub(super) central: C,
    pub(super) protocol: PeerProtocol,
    pub(super) subscription: Option<NativeSubscription>,
    pub(super) control_tx: mpsc::Sender<Control>,
    pub(super) data_tx: GattInboundSender,
}

#[derive(Clone, Copy)]
pub(super) enum WriteTarget {
    Control,
    Data,
    ColumbaRx,
    Unsupported,
}

pub(super) struct WriteRequest<C> {
    pub(super) central: C,
    pub(super) peer_id: CoreBluetoothPeerId,
    pub(super) target: WriteTarget,
    pub(super) subscription: Option<NativeSubscription>,
    pub(super) offset: usize,
    pub(super) value: Option<Box<[u8]>>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum WriteError {
    InsufficientResources,
    InvalidOffset,
    InvalidValueLength,
    WriteNotPermitted,
}

enum ReservedWrite {
    Control(mpsc::OwnedPermit<Control>, Control),
    Data(GattInboundReservation),
}

impl ReservedWrite {
    fn commit(self) {
        match self {
            Self::Control(permit, control) => {
                permit.send(control);
            }
            Self::Data(reservation) => reservation.commit(),
        }
    }
}

/// CoreBluetooth supplies at least one request. An empty defensive input has no request to
/// answer; every nonempty callback executes admission once and answers only its first request.
pub(super) fn respond_to_write_batch<R>(
    first: Option<&R>,
    admit: impl FnOnce() -> Result<(), WriteError>,
    respond: impl FnOnce(&R, Result<(), WriteError>),
) {
    if let Some(first) = first {
        let result = admit();
        respond(first, result);
    }
}

// The observer returns the SAME typed error: no admission/rollback/ATT semantics change.
fn observed_error(error:WriteError, _reason:u64)->WriteError {
    #[cfg(feature="cache-diagnostics")]
    tracing::info!(target:"cache::diagnostics",operationCode=5u64,phaseCode=6u64,outcomeCode=2u64,reasonCode=_reason,inbound=true);
    error
}

/// Closed native profile-admission statuses for operation5/reason47. These values describe
/// the typed admission state, NOT OS/CoreBluetooth ATT error codes. The ATT reply remains
/// WriteNotPermitted for every case; no peer identity, characteristic UUID or bytes are emitted.
#[repr(u64)]
enum ProfileAdmissionStatus {
    ControlOnColumba = 1001,
    DataWithoutSession = 1002,
    DataOnColumba = 1003,
    ColumbaRxOnNative = 1004,
    UnsupportedTarget = 1005,
}

fn observed_profile_mismatch(_status: ProfileAdmissionStatus) -> WriteError {
    #[cfg(feature = "cache-diagnostics")]
    tracing::info!(target:"cache::diagnostics",operationCode=5u64,phaseCode=6u64,
        outcomeCode=2u64,reasonCode=47u64,nativeStatusCode=_status as u64,inbound=true);
    WriteError::WriteNotPermitted
}

#[cfg_attr(feature="cache-diagnostics", tracing::instrument(target="cache::diagnostics", name="apple_write_admission", skip_all, fields(operationCode=5u64)))]
pub(super) fn admit_write_batch<C: Clone, L>(
    radio_enabled: bool,
    requests: impl IntoIterator<Item = Result<WriteRequest<C>, WriteError>>,
    sessions: &mut HashMap<CoreBluetoothPeerId, WriteSession<C>>,
    session_capacity: usize,
    inbound: &mpsc::Sender<L>,
    mut make_link: impl FnMut(
        &WriteRequest<C>,
        InboundProfile,
        mpsc::Receiver<Control>,
        GattInboundReceiver,
    ) -> L,
) -> Result<(), WriteError> {
    if !radio_enabled {
        return Err(observed_error(WriteError::InsufficientResources,40));
    }
    let mut new_sessions = HashMap::<CoreBluetoothPeerId, WriteSession<C>>::new();
    let mut new_links = Vec::new();
    let mut writes = Vec::new();
    let mut replacements = Vec::new();

    for request in requests {
        let mut request = request?;
        // These are message endpoints, not mutable long-write attributes. Never interpret an
        // offset fragment as a complete control message or transport frame.
        if request.offset != 0 {
            return Err(observed_error(WriteError::InvalidOffset,45));
        }
        let value = request
            .value
            .as_deref()
            .ok_or_else(||observed_error(WriteError::InvalidValueLength,46))?;
        let protocol = new_sessions
            .get(&request.peer_id)
            .or_else(|| sessions.get(&request.peer_id))
            .map(|session| session.protocol);
        let mut control = None;
        let mut data = false;
        // A valid Hello on a different logical CONTROL subscription may replace even a
        // handshake still waiting to send its Welcome. Repeated/malformed CONTROL cannot
        // evict healthy DATA; all replacement reservations must succeed before retirement.
        let replace_native = !new_sessions.contains_key(&request.peer_id)
            && control_reconnect(&request, sessions.get(&request.peer_id));
        let new_profile = match (request.target, protocol) {
            (WriteTarget::Control, None | Some(PeerProtocol::Native)) => {
                control = Some(Control::decode(value).ok_or_else(||observed_error(WriteError::InvalidValueLength,20))?);
                (protocol.is_none() || replace_native).then_some(InboundProfile::Native)
            }
            (WriteTarget::Data, Some(PeerProtocol::Native))
            | (WriteTarget::ColumbaRx, Some(PeerProtocol::Columba)) => {
                // Preserve existing data-fragment admission, including its charged empty values.
                data = true;
                None
            }
            (WriteTarget::ColumbaRx, None) => {
                let identity: [u8; 16] = value
                    .try_into()
                    .map_err(|_| observed_error(WriteError::InvalidValueLength,46))?;
                Some(InboundProfile::Columba(BleIdentity::new(identity)))
            }
            (WriteTarget::Control, Some(PeerProtocol::Columba)) => {
                return Err(observed_profile_mismatch(ProfileAdmissionStatus::ControlOnColumba));
            }
            (WriteTarget::Data, None) => {
                return Err(observed_profile_mismatch(ProfileAdmissionStatus::DataWithoutSession));
            }
            (WriteTarget::Data, Some(PeerProtocol::Columba)) => {
                return Err(observed_profile_mismatch(ProfileAdmissionStatus::DataOnColumba));
            }
            (WriteTarget::ColumbaRx, Some(PeerProtocol::Native)) => {
                return Err(observed_profile_mismatch(ProfileAdmissionStatus::ColumbaRxOnNative));
            }
            (WriteTarget::Unsupported, _) => {
                return Err(observed_profile_mismatch(ProfileAdmissionStatus::UnsupportedTarget));
            }
        };

        if let Some(profile) = new_profile {
            if !can_open_inbound(
                sessions.len()
                    .saturating_add(new_sessions.len())
                    .saturating_sub(replacements.len())
                    .saturating_sub(usize::from(replace_native)),
                session_capacity,
            ) {
                return Err(observed_error(WriteError::InsufficientResources,41));
            }
            let permit = inbound
                .clone()
                .try_reserve_owned()
                .map_err(|_| observed_error(WriteError::InsufficientResources,42))?;
            let (control_tx, control_rx) = mpsc::channel(8);
            let (data_tx, data_rx) = gatt_inbound_channel();
            let link = make_link(&request, profile, control_rx, data_rx);
            new_sessions.insert(
                request.peer_id,
                WriteSession {
                    central: request.central.clone(),
                    protocol: profile.protocol(),
                    subscription: request.subscription.clone(),
                    control_tx,
                    data_tx,
                },
            );
            if replace_native {
                replacements.push(request.peer_id);
            }
            new_links.push((permit, link));
        }

        let session = new_sessions
            .get(&request.peer_id)
            .or_else(|| sessions.get(&request.peer_id))
            .ok_or(WriteError::WriteNotPermitted)?;
        if let Some(control) = control {
            let permit = session
                .control_tx
                .clone()
                .try_reserve_owned()
                .map_err(|_| observed_error(WriteError::InsufficientResources,43))?;
            writes.push(ReservedWrite::Control(permit, control));
        } else if data {
            if let (Some(expected), Some(actual)) = (&session.subscription, &request.subscription) {
                if !expected.same(actual) {
                    return Err(observed_error(WriteError::WriteNotPermitted,6));
                }
            }
            let reservation = session
                .data_tx
                .try_reserve(request.value.take().ok_or(WriteError::InvalidValueLength)?)
                .map_err(|_| observed_error(WriteError::InsufficientResources,44))?;
            writes.push(ReservedWrite::Data(reservation));
        }
    }

    // Admission boundary: every operation below is infallible. Owned permits and data byte
    // reservations roll back on every earlier return. A receiver closing after reservation is
    // ordinary teardown of accepted work and must not turn this into a partially rejected batch.
    #[cfg(feature="cache-diagnostics")]
    tracing::info!(target:"cache::diagnostics",operationCode=5u64,phaseCode=3u64,outcomeCode=1u64,reasonCode=0u64,inbound=true,queueItems=writes.len() as u64);
    // Retire only after all reservations succeeded. Old notification futures wake closed;
    // the exact-session check in notify also prevents their bytes reaching this replacement.
    for peer in replacements {
        if let Some(old) = sessions.remove(&peer) {
            old.data_tx.notifications.close();
        }
    }
    sessions.extend(new_sessions);
    for write in writes {
        write.commit();
    }
    // Publish new links last, with their initial input already queued. No staged receiver or
    // session escapes on a refused batch.
    for (permit, link) in new_links {
        permit.send(link);
    }
    Ok(())
}

fn control_reconnect<C>(request: &WriteRequest<C>, session: Option<&WriteSession<C>>) -> bool {
    let Some(session) = session else {
        return false;
    };
    let (Some(old), Some(new)) = (&session.subscription, &request.subscription) else {
        return false;
    };
    matches!(request.target, WriteTarget::Control)
        && session.protocol == PeerProtocol::Native
        && !old.same(new)
        && matches!(
            request.value.as_deref().and_then(Control::decode),
            Some(Control::Hello { .. })
        )
}
