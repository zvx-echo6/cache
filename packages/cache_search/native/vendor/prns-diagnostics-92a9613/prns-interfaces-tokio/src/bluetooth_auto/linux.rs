use core::time::Duration;
use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};
use std::time::Instant;

use bluer::gatt::local::{
    characteristic_control, service_control, Application, ApplicationHandle, Characteristic,
    CharacteristicControl, CharacteristicControlEvent, CharacteristicControlHandle,
    CharacteristicNotify, CharacteristicNotifyMethod, CharacteristicRead, CharacteristicWrite,
    CharacteristicWriteMethod, Service,
};
use bluer::gatt::remote::{Characteristic as RemoteCharacteristic, CharacteristicWriteRequest};
use bluer::gatt::{CharacteristicReader, CharacteristicWriter, WriteOp};
use bluer::l2cap::{
    Security, SecurityLevel, SeqPacket, SeqPacketListener, Socket, SocketAddr as L2capSocketAddr,
};
use bluer::{
    Adapter, AdapterEvent, Address, AddressType, Device, DeviceEvent, DeviceProperty,
    DiscoveryFilter, DiscoveryTransport, Session, Uuid,
};
use futures_util::stream::{FuturesUnordered, SelectAll};
use futures_util::{Stream, StreamExt};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::oneshot;

use prns_core::interfaces::bluetooth_auto::{
    columba_connection_role, columba_role_capabilities_from_manufacturer, encode_stream_frame,
    fragments_of, BleAddress, BleIdentity, BleRoleCapabilities, BleUuid, ColumbaConnectionRole,
    Control, Fragment, L2capPlan, PeerProtocol, Psm, Reassembler, StreamDeframer, BLE_HW_MTU,
    BLE_SERVICE_UUID, BLE_WIRE_FRAME_LEN, COLUMBA_IDENTITY_UUID, COLUMBA_RX_UUID, COLUMBA_TX_UUID, CONTROL_MAX_LEN,
    FRAGMENT_HEADER_LEN, NATIVE_CONTROL_UUID, NATIVE_DATA_UUID, STREAM_FRAME_PREFIX_LEN,
};
use prns_core::interfaces::bluetooth_auto::{
    AdvertisingMode, BleBackend, BleEvent, BleLink, BleSink, BleSource, DialOutcome, Origin,
    RadioMode, ScanningMode,
};
// cache: group-only-links
use prns_core::interfaces::bluetooth_auto::{admit_sighting, Meet, MeetAdvert, MeetHandle, MeetSighting};

#[path = "linux_health.rs"]
mod health;
pub use health::{BluerHealth, BluerStatus};
use health::ControlPlane;
#[path = "linux_bluez.rs"]
mod bluez;
use bluez::{AdvertisementHandle, BluezEvent, BluezWatch};
#[path = "linux_peer_lifecycle.rs"]
mod peer_lifecycle;
use peer_lifecycle::{
    may_release_device, may_remove_device, ActiveLinkGenerations, DeviceRetention, DeviceUsers,
    DialBackoff, LinkClosure, PeerConnections, ServiceEvidence,
};

const L2CAP_SDU_LEN: usize = STREAM_FRAME_PREFIX_LEN + BLE_HW_MTU;
/// Receive MTU every L2CAP socket (listening or dialing) advertises: one stream frame.
const L2CAP_RECV_MTU: u16 = L2CAP_SDU_LEN as u16; // 502
/// The kernel's default L2CAP receive MTU, in force if setting ours did not take.
const L2CAP_KERNEL_DEFAULT_MTU: usize = 672;
/// One byte more than the largest SDU the kernel can hand us, so a full buffer means "too big".
const L2CAP_READ_BUF_LEN: usize = L2CAP_KERNEL_DEFAULT_MTU + 1; // 673
/// The longest incomplete frame the deframer can hold (prefix + 564-byte body, less one byte) plus one whole SDU.
const L2CAP_DEFRAMER_CAP: usize =
    STREAM_FRAME_PREFIX_LEN + BLE_WIRE_FRAME_LEN + L2CAP_KERNEL_DEFAULT_MTU; // 1238

const GATT_FRAGMENT_PAYLOAD: usize = 180;
const GATT_REASSEMBLY_CAP: usize = 600;
const GATT_HALF_OPEN_TIMEOUT: Duration = super::runtime::HANDSHAKE_TIMEOUT;
const DEVICE_CLEANUP_TIMEOUT: Duration = Duration::from_secs(2);

const RESWEEP_INTERVAL: Duration = Duration::from_secs(5);
const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const L2CAP_UPGRADE_TIMEOUT: Duration = Duration::from_secs(5);
const CONTROL_PLANE_RETRY_INTERVAL: Duration = Duration::from_secs(5);
const GATT_REGISTRATION_TIMEOUT: Duration = Duration::from_secs(10);
const ADVERTISING_CAPACITY_HOLD: Duration = Duration::from_secs(5);
const POWER_RETRY_DELAYS: [Duration; 4] = [
    Duration::from_secs(5),
    Duration::from_secs(15),
    Duration::from_secs(30),
    Duration::from_secs(60),
];
const DISCOVERY_DEGRADED_AFTER: Duration = Duration::from_secs(15);

const EATT_BLOCKED_REASON: &str = "BlueZ GATT Channels >1; set Channels=1";
const PRNS_DEVICE_NAME: &str = "Prns";

fn log_adapter_action(action: &str, reason: &str) {
    use std::io::Write;
    let _ = writeln!(std::io::stderr(), "cache-log: bluetooth: {action} reason={reason}");
}

/// Names the BlueZ error (kind and message) or the local failure behind a dial.
fn describe_dial_error(error: &BluerError) -> String {
    match error {
        BluerError::DeviceNotDiscovered => "device not discovered; ConnectDevice unavailable".to_owned(),
        other => format!("{other:?}"),
    }
}

fn dial_failure_line(target: Address, error: &BluerError, retry_in: Duration) -> String {
    format!(
        "dial failed target={target} error={} retry_in={}s",
        describe_dial_error(error),
        retry_in.as_secs()
    )
}

/// Dial failures go to cache.log through the same stderr path as adapter
/// actions: the crate's `log` feature is off, so `warn!` is compiled out.
fn log_dial_failure(target: Address, error: &BluerError, retry_in: Duration) {
    use std::io::Write;
    let _ = writeln!(
        std::io::stderr(),
        "cache-log: bluetooth: {}",
        dial_failure_line(target, error, retry_in)
    );
}

/// One `cache-log: bluetooth:` line on stderr, the path that reaches cache.log.
fn log_bluetooth(text: &str) {
    use std::io::Write;
    let _ = writeln!(std::io::stderr(), "cache-log: bluetooth: {text}");
}

fn number_or_unknown<T: std::fmt::Display>(value: Option<T>) -> String {
    value.map_or_else(|| "unknown".to_owned(), |value| value.to_string())
}

/// L1: the adapter picked from BlueZ's list, with every candidate in BlueZ order.
fn adapter_chosen_line(
    candidates: &[bluez::AdapterCandidate],
    index: usize,
    reason: bluez::AdapterChoiceReason,
) -> String {
    let listed = candidates
        .iter()
        .map(|candidate| format!("{}:{}", candidate.name, candidate.power.as_str()))
        .collect::<Vec<_>>()
        .join(",");
    let (name, address, power) = candidates.get(index).map_or(("", "", "unknown"), |chosen| {
        (chosen.name.as_str(), chosen.address.as_str(), chosen.power.as_str())
    });
    format!(
        "adapter chosen name={name} address={address} power={power} bluez_default={} candidates={listed} reason={}",
        if index == 0 { "yes" } else { "no" },
        reason.as_str()
    )
}

/// L1b: BlueZ's adapter list could not be read, so bluer's default adapter is used.
fn adapter_list_unavailable_line(name: &str, error: &dbus::Error) -> String {
    format!(
        "adapter chosen name={name} address=unknown power=unknown bluez_default=unknown candidates=unknown error={error:?} reason=adapter-list-unavailable"
    )
}

/// L1c: BlueZ lists no adapter.
fn no_adapter_line() -> String {
    "no bluetooth adapter reason=bluez-lists-none".to_owned()
}

/// L2: the backend retires its adapter session.
fn adapter_session_ended_line(name: &str, reason: &str) -> String {
    format!("adapter session ended name={name} reason={reason}")
}

/// L3: an L2CAP data plane is up.
fn l2cap_link_up_line(peer: Address, side: &str, recv_mtu: Option<usize>, send_mtu: Option<usize>) -> String {
    format!(
        "l2cap link up peer={peer} side={side} recv_mtu={} send_mtu={}",
        number_or_unknown(recv_mtu),
        number_or_unknown(send_mtu)
    )
}

fn log_l2cap_link_up(peer: Address, side: &str, socket: &SeqPacket) {
    log_bluetooth(&l2cap_link_up_line(peer, side, socket.recv_mtu().ok(), socket.send_mtu().ok()));
}

/// L4: a socket's receive MTU is not Cache's 502.
fn l2cap_recv_mtu_not_applied_line(side: &str, actual: Option<u16>, error: Option<&std::io::Error>) -> String {
    let error = error.map_or_else(|| "none".to_owned(), |error| format!("{error:?}"));
    format!(
        "l2cap recv mtu not applied side={side} wanted={L2CAP_RECV_MTU} actual={} error={error}",
        number_or_unknown(actual)
    )
}

/// L5: an L2CAP upgrade failed and the link stays on GATT.
fn l2cap_upgrade_failed_line(peer: Address, side: &str, error: &BluerError) -> String {
    format!("l2cap upgrade failed peer={peer} side={side} error={error:?} fallback=gatt")
}

/// L6: a source or sink failed, so the link is closing.
fn link_closed_line(peer: Address, plane: &str, side: &str, error: &BluerError) -> String {
    format!("link closed peer={peer} plane={plane} side={side} error={error:?}")
}

struct ResweepSchedule {
    due_at: Instant,
}

impl ResweepSchedule {
    fn new(now: Instant) -> Self {
        Self {
            due_at: now + RESWEEP_INTERVAL,
        }
    }

    fn restart(&mut self, now: Instant) {
        self.due_at = now + RESWEEP_INTERVAL;
    }
}

fn identifies_prns_fallback(
    name: Option<&str>,
    manufacturer_data: Option<&HashMap<u16, Vec<u8>>>,
) -> bool {
    name == Some(PRNS_DEVICE_NAME)
        && manufacturer_data.is_some_and(|data| {
            data.iter().any(|(company_id, value)| {
                columba_role_capabilities_from_manufacturer(*company_id, value).is_some()
            })
        })
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum EattRisk {
    Safe,
    Risky,
}

fn gatt_channels_setting() -> Option<EattRisk> {
    let text = std::fs::read_to_string("/etc/bluetooth/main.conf").ok()?;
    gatt_channels_setting_from_str(&text)
}

fn gatt_channels_setting_from_str(text: &str) -> Option<EattRisk> {
    let mut in_gatt = false;
    let mut saw_channels = false;
    for line in text.lines() {
        let line = line.trim();
        if line.starts_with('#') {
            continue;
        }
        if line.starts_with('[') {
            in_gatt = line.eq_ignore_ascii_case("[gatt]");
            continue;
        }
        if in_gatt {
            if let Some((key, value)) = line.split_once('=') {
                if key.trim().eq_ignore_ascii_case("Channels") {
                    if let Ok(n) = value.trim().parse::<u32>() {
                        saw_channels = true;
                        if n != 1 {
                            return Some(EattRisk::Risky);
                        }
                    }
                }
            }
        }
    }
    saw_channels.then_some(EattRisk::Safe)
}

fn bluez_eatt_default_on() -> bool {
    let Ok(output) = std::process::Command::new("bluetoothctl")
        .arg("--version")
        .output()
    else {
        return true;
    };
    let text = String::from_utf8_lossy(&output.stdout);
    let Some(version) = text.split_whitespace().last() else {
        return true;
    };
    let mut parts = version.split('.');
    let (Some(major), Some(minor)) = (
        parts.next().and_then(|p| p.parse::<u32>().ok()),
        parts.next().and_then(|p| p.parse::<u32>().ok()),
    ) else {
        return true;
    };
    major == 5 && (54..=66).contains(&minor)
}

fn eatt_is_risky() -> bool {
    match gatt_channels_setting() {
        Some(EattRisk::Safe) => false,
        Some(EattRisk::Risky) => true,
        None => bluez_eatt_default_on(),
    }
}

#[derive(Debug)]
pub enum BluerError {
    Bluez(bluer::Error),
    Dbus(dbus::Error),
    Io(std::io::Error),
    NoControlCharacteristic,
    NoColumbaIdentity,
    MalformedColumbaIdentity,
    ControlPduTooLarge,
    MalformedControl,
    NotUpgraded,
    FrameTooLarge,
    /// An inbound L2CAP SDU filled the read buffer, so its tail may have been cut. `received` is a lower bound.
    SduOversize { received: usize, limit: usize },
    /// The stream deframer had no room for an inbound SDU.
    DeframerOverflow { incoming: usize, capacity: usize },
    /// A stream frame declared a length no frame can have: the stream is out of step.
    FrameLengthInvalid { length: usize, capacity: usize },
    DialTimeout,
    DeviceNotDiscovered,
    L2capTimeout,
    GattNotificationsEnded,
    GattWriteChannelEnded,
    GattDataReaderUnavailable,
    GattDataWriterUnavailable,
    DeviceCleanupTimeout,
    Closed,
}

impl From<bluer::Error> for BluerError {
    fn from(error: bluer::Error) -> Self {
        BluerError::Bluez(error)
    }
}

impl From<dbus::Error> for BluerError {
    fn from(error: dbus::Error) -> Self {
        Self::Dbus(error)
    }
}

impl From<std::io::Error> for BluerError {
    fn from(error: std::io::Error) -> Self {
        BluerError::Io(error)
    }
}

fn uuid_of(uuid: BleUuid) -> Uuid {
    match uuid {
        BleUuid::Bit128(bytes) => Uuid::from_bytes(bytes),
        BleUuid::Bit16(short) => {
            let mut bytes = [
                0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0x80, 0x5f, 0x9b,
                0x34, 0xfb,
            ];
            bytes[2..4].copy_from_slice(&short.to_be_bytes());
            Uuid::from_bytes(bytes)
        }
    }
}

fn acknowledged_write() -> CharacteristicWriteRequest {
    CharacteristicWriteRequest {
        op_type: WriteOp::Request,
        ..CharacteristicWriteRequest::default()
    }
}

fn native_characteristic(
    uuid: Uuid,
    control_handle: CharacteristicControlHandle,
) -> Characteristic {
    Characteristic {
        uuid,
        write: Some(CharacteristicWrite {
            write: true,
            write_without_response: true,
            method: CharacteristicWriteMethod::Io,
            ..Default::default()
        }),
        notify: Some(CharacteristicNotify {
            notify: true,
            method: CharacteristicNotifyMethod::Io,
            ..Default::default()
        }),
        control_handle,
        ..Default::default()
    }
}

fn columba_rx_characteristic(
    uuid: Uuid,
    control_handle: CharacteristicControlHandle,
) -> Characteristic {
    Characteristic {
        uuid,
        write: Some(CharacteristicWrite {
            write: true,
            write_without_response: true,
            method: CharacteristicWriteMethod::Io,
            ..Default::default()
        }),
        control_handle,
        ..Default::default()
    }
}

fn columba_tx_characteristic(
    uuid: Uuid,
    control_handle: CharacteristicControlHandle,
) -> Characteristic {
    Characteristic {
        uuid,
        read: Some(CharacteristicRead {
            read: true,
            fun: Box::new(|_| Box::pin(async { Ok(Vec::new()) })),
            ..Default::default()
        }),
        notify: Some(CharacteristicNotify {
            notify: true,
            method: CharacteristicNotifyMethod::Io,
            ..Default::default()
        }),
        control_handle,
        ..Default::default()
    }
}

// cache: group-only-links (the `meet` parameter)
fn columba_identity_characteristic(identity: BleIdentity, meet: MeetHandle) -> Characteristic {
    Characteristic {
        uuid: uuid_of(COLUMBA_IDENTITY_UUID),
        read: Some(CharacteristicRead {
            read: true,
            fun: Box::new(move |request| {
                // cache: group-only-links. With circles set a reader gets this window's rotating identity, never the stable one.
                let identity = meet.get().map_or(identity, |meet| BleIdentity::new(meet.identity()));
                Box::pin(async move {
                    let start = usize::from(request.offset).min(identity.as_bytes().len());
                    Ok(identity.as_bytes()[start..].to_vec())
                })
            }),
            ..Default::default()
        }),
        ..Default::default()
    }
}


struct PendingHalves {
    opened_at: Instant,
    reader: Option<CharacteristicReader>,
    writer: Option<CharacteristicWriter>,
}

struct PendingData {
    opened_at: Instant,
    writer: Option<CharacteristicWriter>,
    reader: Option<CharacteristicReader>,
}

struct AwaitingDataReader {
    sender: oneshot::Sender<CharacteristicReader>,
}

struct AwaitingDataWriter {
    sender: oneshot::Sender<CharacteristicWriter>,
}

impl PendingHalves {
    fn new() -> Self {
        Self {
            opened_at: Instant::now(),
            reader: None,
            writer: None,
        }
    }

    fn expired(&self, now: Instant) -> bool {
        now.saturating_duration_since(self.opened_at) >= GATT_HALF_OPEN_TIMEOUT
    }
}

impl PendingData {
    fn new() -> Self {
        Self {
            opened_at: Instant::now(),
            writer: None,
            reader: None,
        }
    }

    fn expired(&self, now: Instant) -> bool {
        now.saturating_duration_since(self.opened_at) >= GATT_HALF_OPEN_TIMEOUT
    }
}

fn can_admit_address<T>(entries: &HashMap<Address, T>, address: Address) -> bool {
    entries.contains_key(&address) || entries.len() < BluerBackend::MAX_PEERS
}

#[derive(Default)]
struct DiscoveryHealth {
    retry_at: Option<Instant>,
    failing_since: Option<Instant>,
    warned: bool,
}


struct AcceptRouter<S> {
    waiting: HashMap<Address, oneshot::Sender<S>>,
}

impl<S> AcceptRouter<S> {
    fn new() -> Self {
        Self {
            waiting: HashMap::new(),
        }
    }

    fn register(&mut self, address: Address) -> oneshot::Receiver<S> {
        let (tx, rx) = oneshot::channel();
        self.waiting.insert(address, tx);
        rx
    }

    fn deliver(&mut self, address: Address, socket: S) -> Result<(), S> {
        match self.waiting.remove(&address) {
            Some(tx) => tx.send(socket),
            None => Err(socket),
        }
    }

    fn cancel(&mut self, address: &Address) {
        self.waiting.remove(address);
    }
}

enum Half {
    Reader(CharacteristicReader),
    Writer(CharacteristicWriter),
}

enum GattAdmission {
    Pending,
    Ready(Box<AcceptedLink>),
    ActiveLinkUpdated,
    ActiveLinkEventIgnored,
    AtCapacity,
}

enum ServerDataAdmission {
    Ready(ServerData),
    AtCapacity,
}

enum DataRead {
    Ready(CharacteristicReader),
    Pending(oneshot::Receiver<CharacteristicReader>),
}

enum DataWrite {
    Ready(CharacteristicWriter),
    Pending(oneshot::Receiver<CharacteristicWriter>),
}

enum ServerData {
    TwoChar { writer: DataWrite, reader: DataRead },
    Columba,
}

type ConnectFuture = Pin<Box<dyn Future<Output = (Address, Result<BluerLink, BluerError>)> + Send>>;
type DeviceEventStream = Pin<Box<dyn Stream<Item = (Address, DeviceEvent)> + Send>>;
type GattRegistration = GattTask<Result<GattServer, GattRegistrationError>>;
type PowerOn = Pin<Box<dyn Future<Output = Result<(), bluer::Error>> + Send>>;

struct GattTask<T>(tokio::task::JoinHandle<T>);

impl<T: Send + 'static> GattTask<T> {
    fn spawn(task: impl Future<Output = T> + Send + 'static) -> Self {
        Self(tokio::spawn(task))
    }
}

impl<T> Future for GattTask<T> {
    type Output = Result<T, tokio::task::JoinError>;

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        Pin::new(&mut self.0).poll(cx)
    }
}

impl<T> Drop for GattTask<T> {
    fn drop(&mut self) {
        self.0.abort();
    }
}

struct GattServer {
    _application: ApplicationHandle,
    _session: Session,
    control: Pin<Box<CharacteristicControl>>,
    data_control: Pin<Box<CharacteristicControl>>,
    columba_rx_control: Pin<Box<CharacteristicControl>>,
    columba_tx_control: Pin<Box<CharacteristicControl>>,
}

#[derive(Debug)]
enum GattRegistrationError {
    Failed(BluerError),
    TimedOut,
    TaskEnded(tokio::task::JoinError),
}

impl GattRegistrationError {
    fn log_recovery_reason(self) -> &'static str {
        match self {
            Self::Failed(error) => {
                crate::diagnostic_log::warn!("bluetooth: GATT registration failed: {error:?}");
                "BlueZ GATT service unavailable; retrying"
            }
            Self::TimedOut => {
                log_adapter_action(
                    "GATT registration timed out",
                    &format!("attempt exceeded the {} s deadline", GATT_REGISTRATION_TIMEOUT.as_secs()),
                );
                "BlueZ GATT registration timed out; retrying"
            }
            Self::TaskEnded(error) => {
                crate::diagnostic_log::warn!("bluetooth: GATT registration task ended: {error}");
                "BlueZ GATT service unavailable; retrying"
            }
        }
    }
}


enum Observed {
    Candidate(Address),
    Greeting {
        protocol: PeerProtocol,
        address: Address,
        half: Half,
    },
    DataHalf {
        address: Address,
        half: Half,
    },
    DiscoveryEnded,
    Bluez(Option<BluezEvent>),
    AdvertisementEnded(&'static str),
    GattRegistered(Result<GattServer, GattRegistrationError>),
    GattServerEnded,
    L2capFailed(BluerError),
    DeviceAdded(Address),
    DeviceRemoved(Address),
    DeviceConnection {
        address: Address,
        state: DeviceConnectionState,
    },
    InboundSetupExpired(Address),
    AdapterEventsEnded,
    AdapterPowered(bool),
    PowerOnFinished(Result<(), bluer::Error>),
    CapacityDisconnectFinished(Result<(Address, Result<(), String>), tokio::task::JoinError>),
    RegistrationRetry,
    BluezWatchRetry,
    Connected(Address, Result<BluerLink, BluerError>),
    Resweep,
    Idle,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum DeviceConnectionState {
    Disconnected,
    Connected,
}

impl DeviceConnectionState {
    fn from_connected(connected: bool) -> Self {
        if connected {
            Self::Connected
        } else {
            Self::Disconnected
        }
    }
}

#[derive(Default)]
struct RadioState {
    requested: bool,
    powered: bool,
    retry_at: Option<Instant>,
    retry_step: usize,
}

impl RadioState {
    fn retry_due(&self, now: Instant) -> bool {
        self.retry_at.is_some_and(|at| now >= at)
    }

    fn power_changed(&mut self, powered: bool, health: &BluerStatus) {
        if !self.requested {
            return;
        }
        self.powered = powered;
        if powered {
            self.retry_at = None;
            self.retry_step = 0;
            health.note(ControlPlane::Radio, Ok(()));
        } else {
            self.retry_at = None;
            self.retry_step = 0;
            health.radio_off(false);
        }
    }

    fn power_on_finished<E: std::fmt::Debug>(
        &mut self,
        result: &Result<(), E>,
        now: Instant,
        health: &BluerStatus,
    ) {
        match result {
            Ok(()) => self.power_changed(true, health),
            Err(error) => {
                if self.retry_at.is_none() {
                    log_adapter_action("Cache could not power on the adapter and will retry", &format!("{error:?}"));
                }
                let retry_step = self.retry_step;
                self.power_changed(false, health);
                self.retry_at = Some(now + POWER_RETRY_DELAYS[retry_step]);
                self.retry_step = (retry_step + 1).min(POWER_RETRY_DELAYS.len() - 1);
                health.radio_off(true);
            }
        }
    }
}

struct AdapterState<A = AdvertisementHandle, G = GattServer> {
    advertisement: Option<A>,
    application: Option<G>,
    connections: PeerConnections<{ BluerBackend::MAX_PEERS }>,
    health: BluerStatus,
    capacity_paused: bool,
    advertising_resume_at: Option<Instant>,
}

impl<A, G> Default for AdapterState<A, G> {
    fn default() -> Self {
        Self {
            advertisement: None,
            application: None,
            connections: PeerConnections::new(),
            health: BluerStatus::default(),
            capacity_paused: false,
            advertising_resume_at: None,
        }
    }
}

impl<A, G> AdapterState<A, G> {
    fn peer_arrived(&mut self, address: Address, evidence: ServiceEvidence) -> bool {
        self.connections.observe(address.0, evidence, Instant::now())
    }

    fn peer_left(&mut self, address: Address) {
        self.connections.retire(address.0);
    }

    fn discovery_interrupted(&self) {
        self.health.note(ControlPlane::Discovery, Err("BlueZ discovery stopped; retrying"));
    }

    fn gatt_retry_after(&self, reason: &'static str, now: Instant) -> Instant {
        self.health.note(ControlPlane::Gatt, Err(reason));
        now + CONTROL_PLANE_RETRY_INTERVAL
    }

    fn advertisement_lost(&mut self, reason: &'static str) -> Option<A> {
        self.health.note(ControlPlane::Advertising, Err(reason));
        self.advertisement.take()
    }

    fn advertisement_registered(&mut self, advertisement: A) {
        self.advertisement = Some(advertisement);
        self.health.note(ControlPlane::Advertising, Ok(()));
    }

    fn advertising_allowed(&mut self, requested: bool, now: Instant) -> bool {
        if self.connections.is_full() || !requested {
            self.capacity_paused = true;
            self.advertising_resume_at = None;
        } else if self.capacity_paused {
            let resume_at = self.advertising_resume_at.get_or_insert(now + ADVERTISING_CAPACITY_HOLD);
            if now >= *resume_at {
                self.capacity_paused = false;
                self.advertising_resume_at = None;
            }
        }
        !self.capacity_paused
    }

    fn pause_advertising(&mut self) -> Option<A> {
        self.health.pause_advertising();
        self.advertisement.take()
    }

    fn l2cap_retry_after(&self, available: bool, now: Instant) -> Option<Instant> {
        if available {
            self.health.note(ControlPlane::L2cap, Ok(()));
            None
        } else {
            self.health.note(ControlPlane::L2cap, Err("Bluetooth L2CAP listener unavailable; retrying"));
            Some(now + CONTROL_PLANE_RETRY_INTERVAL)
        }
    }
}

pub struct BluerBackend {
    state: AdapterState,
    adapter: Adapter,
    address: Address,
    address_type: AddressType,
    psm: Psm,
    identity: BleIdentity,
    radio: RadioState,
    power_on: Option<PowerOn>,
    capacity_disconnects: tokio::task::JoinSet<(Address, Result<(), String>)>,
    rejecting: HashSet<Address>,
    connecting: HashSet<Address>,
    active_links: ActiveLinkGenerations<Address>,
    dial_backoff: DialBackoff<Address>,
    connects: FuturesUnordered<ConnectFuture>,
    pending: HashMap<Address, PendingHalves>,
    scan_enabled: bool,
    resweep_next: usize,
    resweep_schedule: ResweepSchedule,
    adapter_events: Pin<Box<dyn Stream<Item = AdapterEvent> + Send>>,
    bluez: BluezWatch,
    retired: bool,
    device_events: SelectAll<DeviceEventStream>,
    observed_devices: HashSet<Address>,
    discovery: Option<Pin<Box<dyn Stream<Item = AdapterEvent> + Send>>>,
    discovery_health: DiscoveryHealth,
    gatt_registration: Option<GattRegistration>,
    pending_columba: HashMap<Address, PendingHalves>,
    pending_data: HashMap<Address, PendingData>,
    awaiting_data_reader: HashMap<Address, AwaitingDataReader>,
    awaiting_data_writer: HashMap<Address, AwaitingDataWriter>,
    listener: Option<Arc<SeqPacketListener>>,
    l2cap_acceptor: Option<tokio::task::JoinHandle<()>>,
    l2cap_failure: Option<oneshot::Receiver<BluerError>>,
    l2cap_router: Arc<std::sync::Mutex<AcceptRouter<SeqPacket>>>,
    advertising_requested: bool,
    advertisement_reason: &'static str,
    gatt_reason: &'static str,
    registration_retry_at: Option<Instant>,
    l2cap_retry_at: Option<Instant>,
    blocked: Option<&'static str>,
    // cache: group-only-links
    /// The circles of this device. While one is set, only a device whose advert shows one of its codes is dialled, and the advert
    /// carries circle codes instead of the public Prns UUID.
    meet: MeetHandle,
    /// The code each sighted address showed, for the greeting of a link dialled to it.
    meet_seen: std::sync::Mutex<HashMap<Address, [u8; 4]>>,
    /// cache: group-only-links. The devices admitted by the Nearby exception alone (no circle code).
    nearby_seen: std::sync::Mutex<HashSet<Address>>,
    /// The advert that is registered now.
    advertised: Option<MeetAdvert>,
}

impl Drop for BluerBackend {
    fn drop(&mut self) {
        self.state.health.retire("Bluetooth adapter session ended");
        self.stop_radio_resources("Bluetooth session ended");
    }
}

/// Opens the adapter BlueZ lists first among those that are on (see `bluez::choose_adapter`).
/// Runs only when the backend opens; a running session never moves to another adapter.
async fn open_chosen_adapter(session: &Session) -> Result<Adapter, BluerError> {
    match bluez::adapters_in_bluez_order().await {
        Ok(list) => match bluez::choose_adapter(&list) {
            Some((index, reason)) => {
                log_bluetooth(&adapter_chosen_line(&list, index, reason));
                Ok(session.adapter(&list[index].name)?)
            }
            None => {
                log_bluetooth(&no_adapter_line());
                Ok(session.default_adapter().await?)
            }
        },
        Err(error) => {
            let adapter = session.default_adapter().await?;
            log_bluetooth(&adapter_list_unavailable_line(adapter.name(), &error));
            Ok(adapter)
        }
    }
}

/// A bound L2CAP SEQPACKET socket that advertises Cache's receive MTU.
///
/// The MTU is set after `bind`: `BT_RCVMTU` applies to LE sockets, and a socket is LE only
/// once bound to an LE address. A refused setting is logged and the socket is still returned,
/// because the reader also handles the kernel default (672).
fn bound_l2cap_socket(local: L2capSocketAddr, side: &'static str) -> Result<Socket<SeqPacket>, BluerError> {
    let socket = Socket::<SeqPacket>::new_seq_packet()?;
    socket.set_security(BluerBackend::l2cap_security())?;
    socket.bind(local)?;
    let set = socket.set_recv_mtu(L2CAP_RECV_MTU);
    let read = socket.recv_mtu();
    let actual = read.as_ref().ok().copied();
    if set.is_err() || actual != Some(L2CAP_RECV_MTU) {
        let error = set.as_ref().err().or(read.as_ref().err());
        log_bluetooth(&l2cap_recv_mtu_not_applied_line(side, actual, error));
    }
    Ok(socket)
}

/// Appends one inbound SDU. `sdu` is the bytes `recv` returned from an `L2CAP_READ_BUF_LEN` buffer.
fn absorb_sdu<const N: usize>(deframer: &mut StreamDeframer<N>, sdu: &[u8]) -> Result<(), BluerError> {
    if sdu.len() > L2CAP_KERNEL_DEFAULT_MTU {
        return Err(BluerError::SduOversize { received: sdu.len(), limit: L2CAP_KERNEL_DEFAULT_MTU });
    }
    if !deframer.absorb(sdu) {
        return Err(BluerError::DeframerOverflow { incoming: sdu.len(), capacity: N });
    }
    Ok(())
}

/// The next whole frame, `None` when more bytes are needed.
fn next_l2cap_frame<const N: usize>(
    deframer: &mut StreamDeframer<N>,
    out: &mut [u8],
) -> Result<Option<usize>, BluerError> {
    deframer.next_frame_checked(out).map_err(|error| match error {
        prns_core::interfaces::bluetooth_auto::BleReceiveError::BufferTooSmall { length, capacity } => {
            BluerError::FrameLengthInvalid { length, capacity }
        }
    })
}

impl BluerBackend {
    pub const MAX_PEERS: usize = 8;

    pub fn status(&self) -> BluerStatus { self.state.health.clone() }

    pub async fn open(psm: Psm, identity: BleIdentity) -> Result<Self, BluerError> {
        let session = Session::new().await?;
        let adapter = open_chosen_adapter(&session).await?;
        let bluez = BluezWatch::open(adapter.name()).await?;
        let address = adapter.address().await?;
        let address_type = adapter.address_type().await?;
        let adapter_events = Box::pin(adapter.events().await?);
        let blocked = if eatt_is_risky() {
            crate::diagnostic_log::error!(
                "bluetooth: NOT starting — BlueZ Enhanced ATT (EATT) is enabled, so nearby \
                 peers can show pairing prompts (EATT requires an encrypted link). This will not \
                 resolve on its own. Edit /etc/bluetooth/main.conf so it has one active [GATT] \
                 section with Channels = 1, then restart bluetoothd with `sudo systemctl restart \
                 bluetooth`. Channels=1 is the upstream BlueZ default on 5.67+; on those versions \
                 BLE starts with no action."
            );
            Some(EATT_BLOCKED_REASON)
        } else {
            None
        };
        let mut backend = Self {
            state: AdapterState::default(),
            adapter,
            address,
            address_type,
            psm,
            identity,
            radio: RadioState::default(),
            power_on: None,
            capacity_disconnects: tokio::task::JoinSet::new(),
            rejecting: HashSet::new(),
            connecting: HashSet::new(),
            active_links: ActiveLinkGenerations::new(),
            dial_backoff: DialBackoff::new(),
            connects: FuturesUnordered::new(),
            pending: HashMap::new(),
            scan_enabled: false,
            resweep_next: 0,
            resweep_schedule: ResweepSchedule::new(Instant::now()),
            adapter_events,
            bluez,
            retired: false,
            device_events: SelectAll::new(),
            observed_devices: HashSet::new(),
            discovery: None,
            discovery_health: DiscoveryHealth::default(),
            gatt_registration: None,
            pending_columba: HashMap::new(),
            pending_data: HashMap::new(),
            awaiting_data_reader: HashMap::new(),
            awaiting_data_writer: HashMap::new(),
            listener: None,
            l2cap_acceptor: None,
            l2cap_failure: None,
            l2cap_router: Arc::new(std::sync::Mutex::new(AcceptRouter::new())),
            advertising_requested: false,
            advertisement_reason: "Bluetooth startup",
            gatt_reason: "Bluetooth startup",
            registration_retry_at: None,
            l2cap_retry_at: None,
            blocked,
            meet: MeetHandle::new(),                           // cache: group-only-links
            meet_seen: std::sync::Mutex::new(HashMap::new()),  // cache: group-only-links
            nearby_seen: std::sync::Mutex::new(HashSet::new()), // cache: group-only-links
            advertised: None,                                  // cache: group-only-links
        };
        for address in backend.adapter.device_addresses().await? {
            let _ = backend.observe_device(address).await;
        }
        Ok(backend)
    }

    async fn observe_device(
        &mut self,
        address: Address,
    ) -> Result<DeviceConnectionState, BluerError> {
        if self.observed_devices.contains(&address) {
            let device = self.adapter.device(address)?;
            return Ok(DeviceConnectionState::from_connected(
                device.is_connected().await?,
            ));
        }
        let device = self.adapter.device(address)?;
        let events = device.events().await?;
        self.device_events
            .push(Box::pin(events.map(move |event| (address, event))));
        self.observed_devices.insert(address);
        Ok(DeviceConnectionState::from_connected(
            device.is_connected().await?,
        ))
    }

    /// cache: group-only-links. Sets the circles. From now on only a device whose advert shows a code of one of them is dialled, and
    /// this device advertises circle codes (nothing when it has no circles). Call before the backend runs.
    pub fn set_meet_handle(&mut self, handle: MeetHandle) {
        self.meet = handle;
    }

    /// cache: group-only-links. The dial rule for a sighted device when circles are set: its advert (main advert and scan response, as
    /// BlueZ merges them) shows a code of one of our circles. The code is kept for the greeting.
    async fn meet_admits(&self, meet: &dyn Meet, address: Address) -> bool {
        let Ok(device) = self.adapter.device(address) else {
            return false;
        };
        let uuids = device.uuids().await.ok().flatten().unwrap_or_default();
        let manufacturer_data = device.manufacturer_data().await.ok().flatten().unwrap_or_default();
        let sighting = MeetSighting {
            service_uuids: uuids.iter().map(|uuid| *uuid.as_bytes()).collect(),
            manufacturer_data: manufacturer_data.into_iter().collect(),
        };
        let mut seen = self.meet_seen.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut nearby_seen = self.nearby_seen.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        match admit_sighting(meet, &sighting) {
            Some(code) => {
                seen.insert(address, code);
                nearby_seen.remove(&address);
                true
            }
            None => {
                seen.remove(&address);
                // The Nearby exception: a device with no code of ours that shows the Nearby UUID and a marker, while our own page
                // is open and our marker is the lower one, is dialled with the Nearby message in place of a circle offer.
                if meet.nearby_exception(&sighting) {
                    nearby_seen.insert(address);
                    true
                } else {
                    nearby_seen.remove(&address);
                    false
                }
            }
        }
    }

    async fn advertises_our_service(&self, address: Address) -> bool {
        // cache: group-only-links
        if let Some(meet) = self.meet.get() {
            return self.meet_admits(&*meet, address).await;
        }
        self.advertises_prns_service(address).await
    }

    /// The public Prns advert of a stock Prns or Columba node (what every dial used to go by). cache: group-only-links (split out of
    /// `advertises_our_service`).
    async fn advertises_prns_service(&self, address: Address) -> bool {
        let Ok(device) = self.adapter.device(address) else {
            return false;
        };
        if device
            .uuids()
            .await
            .ok()
            .flatten()
            .is_some_and(|uuids| uuids.contains(&uuid_of(BLE_SERVICE_UUID)))
        {
            return true;
        }
        let name = device.name().await.ok().flatten();
        let manufacturer_data = device.manufacturer_data().await.ok().flatten();
        identifies_prns_fallback(name.as_deref(), manufacturer_data.as_ref())
    }

    async fn release_stale_prns_links(&self) {
        let Ok(addresses) = self.adapter.device_addresses().await else {
            return;
        };
        for address in addresses {
            if address == self.address {
                continue;
            }
            let Ok(device) = self.adapter.device(address) else {
                continue;
            };
            if !device.is_connected().await.unwrap_or(false)
                || !self.advertises_prns_service(address).await // cache: group-only-links (a link from a past session is released by the public advert)
            {
                continue;
            }
            match recover_owned_device(&self.adapter, address, "stale link from previous session").await {
                Ok(()) => {}
                Err(error) => crate::diagnostic_log::warn!(
                    "bluetooth: stale Prns link {address} could not be released: {error:?}"
                ),
            }
        }
    }

    async fn should_dial(&self, address: Address) -> bool {
        // cache: group-only-links. A Nearby exception sighting is decided by the markers (the lower one dials), not by address.
        if self.nearby_seen.lock().unwrap_or_else(std::sync::PoisonError::into_inner).contains(&address) {
            return true;
        }
        let Ok(device) = self.adapter.device(address) else {
            return true;
        };
        let peer_capabilities = device
            .manufacturer_data()
            .await
            .ok()
            .flatten()
            .and_then(|data| {
                data.iter().find_map(|(company_id, value)| {
                    columba_role_capabilities_from_manufacturer(*company_id, value)
                })
            });
        columba_connection_role(
            BleAddress::new(self.address.0),
            BleRoleCapabilities::DualRole,
            BleAddress::new(address.0),
            peer_capabilities.unwrap_or(BleRoleCapabilities::DualRole),
        ) == ColumbaConnectionRole::Dial
    }

    async fn resweep_sighting(&mut self) -> Option<Address> {
        let mut addresses = self.adapter.device_addresses().await.ok()?;
        addresses.retain(|address| *address != self.address && !self.connecting.contains(address));
        if addresses.is_empty() {
            return None;
        }
        addresses.sort_by_key(|address| address.0);
        let count = addresses.len();
        for offset in 0..count {
            let index = (self.resweep_next + offset) % count;
            let address = addresses[index];
            if self.advertises_our_service(address).await && self.should_dial(address).await {
                self.resweep_next = index + 1;
                return Some(address);
            }
        }
        None
    }

    async fn peer_rssi(&self, address: Address) -> Option<i8> {
        let device = self.adapter.device(address).ok()?;
        let rssi = device.rssi().await.ok().flatten()?;
        Some(rssi.clamp(i8::MIN as i16, i8::MAX as i16) as i8)
    }

    fn l2cap_security() -> Security {
        Security {
            level: SecurityLevel::Low,
            key_size: 0,
        }
    }

    fn bind_l2cap_listener(&self) -> Result<SeqPacketListener, BluerError> {
        let socket = bound_l2cap_socket(
            L2capSocketAddr::new(self.address, self.address_type, self.psm.get()),
            "listen",
        )?;
        Ok(socket.listen(1)?)
    }

    async fn reconcile_registrations(&mut self) {
        if !self.radio.powered {
            return;
        }
        let advertising_allowed = self.state.advertising_allowed(self.advertising_requested, Instant::now());
        if !advertising_allowed {
            if let Some(advertisement) = self.state.pause_advertising() {
                // LEAdvertisingManager1 has no per-registration pause/resume operation.
                advertisement.end("Bluetooth peer capacity reached");
                self.advertisement_reason = "Bluetooth peer slot available";
            }
        }
        if self.registration_retry_at.is_some_and(|at| Instant::now() < at) {
            return;
        }
        self.registration_retry_at = None;
        if self.state.application.is_none() {
            if self.gatt_registration.is_none() {
                self.gatt_registration = Some(GattTask::spawn(register_gatt_with_timeout(Self::register_gatt(
                    self.adapter.name().to_owned(), self.identity, self.meet.clone() /* cache: group-only-links */, self.gatt_reason,
                ))));
            }
            return;
        }
        if advertising_allowed && self.state.advertisement.is_none() {
            // cache: group-only-links. With circles set the advert carries their codes in place of the public Prns UUID, and a
            // device with no circles advertises nothing.
            let advert = match self.meet.get() {
                Some(meet) => match meet.advertised() {
                    Some(advert) => Some(advert),
                    None => {
                        self.state.health.note(ControlPlane::Advertising, Ok(()));
                        self.advertised = None;
                        return;
                    }
                },
                None => None,
            };
            match AdvertisementHandle::register(&self.bluez, uuid_of(BLE_SERVICE_UUID), advert.as_ref(), self.advertisement_reason).await {
                Ok(advertisement) => {
                    self.state.advertisement_registered(advertisement);
                    self.advertised = advert; // cache: group-only-links
                }
                Err(error) => {
                    self.state.health.note(ControlPlane::Advertising, Err("BlueZ advertising unavailable; retrying"));
                    crate::diagnostic_log::warn!("bluetooth: advertisement registration failed: {error:?}");
                    self.advertisement_reason = "retry after advertisement registration failure";
                    self.retry_registration();
                }
            }
        }
    }

    /// cache: group-only-links. Takes the registered advert down when the window has turned or the circles have changed, so the next
    /// registration (in this same pass) carries the new codes.
    fn refresh_meet_advertisement(&mut self) {
        let Some(meet) = self.meet.get() else {
            return;
        };
        if self.state.advertisement.is_some() && meet.advertised() != self.advertised {
            self.stop_advertisement("circles or code window changed");
        }
    }

    fn retry_registration(&mut self) {
        self.registration_retry_at = Some(Instant::now() + CONTROL_PLANE_RETRY_INTERVAL);
    }

    async fn register_gatt(
        adapter_name: String,
        identity: BleIdentity,
        meet: MeetHandle, // cache: group-only-links
        reason: &'static str,
    ) -> Result<GattServer, BluerError> {
        let (control, control_handle) = characteristic_control();
        let (data, data_handle) = characteristic_control();
        let (columba_rx, columba_rx_handle) = characteristic_control();
        let (columba_tx, columba_tx_handle) = characteristic_control();
        let (_service_control, service_handle) = service_control();
        let application = Application {
            services: vec![Service {
                uuid: uuid_of(BLE_SERVICE_UUID),
                primary: true,
                characteristics: vec![
                    native_characteristic(uuid_of(NATIVE_CONTROL_UUID), control_handle),
                    native_characteristic(uuid_of(NATIVE_DATA_UUID), data_handle),
                    columba_rx_characteristic(uuid_of(COLUMBA_RX_UUID), columba_rx_handle),
                    columba_tx_characteristic(uuid_of(COLUMBA_TX_UUID), columba_tx_handle),
                    columba_identity_characteristic(identity, meet), // cache: group-only-links
                ],
                control_handle: service_handle,
                ..Default::default()
            }],
            ..Default::default()
        };
        // The registration task owns this dedicated session. On cancellation, bluer's
        // SessionInner drop guard aborts I/O and BlueZ drops the application with its sender.
        // A failure inside Session::new before that guard exists can leave one I/O task.
        // That construction failure is outside the RegisterApplication cleanup.
        let session = Session::new().await?;
        let adapter = session.adapter(&adapter_name)?;
        log_adapter_action("register GATT application", reason);
        let application = adapter.serve_gatt_application(application).await?;
        Ok(GattServer {
            _application: application,
            _session: session,
            control: Box::pin(control),
            data_control: Box::pin(data),
            columba_rx_control: Box::pin(columba_rx),
            columba_tx_control: Box::pin(columba_tx),
        })
    }

    fn start_l2cap_listener(&mut self) {
        let bound = self.bind_l2cap_listener();
        self.l2cap_retry_at = self.state.l2cap_retry_after(bound.is_ok(), Instant::now());
        match bound {
            Ok(listener) => {
                let listener = Arc::new(listener);
                let (acceptor, failure) =
                    spawn_l2cap_acceptor(Arc::clone(&listener), Arc::clone(&self.l2cap_router));
                self.listener = Some(listener);
                self.l2cap_acceptor = Some(acceptor);
                self.l2cap_failure = Some(failure);
            }
            Err(error) => {
                crate::diagnostic_log::warn!(
                    "bluetooth: L2CAP listener unavailable: {error:?}; GATT floor only"
                );
            }
        }
    }

    fn stop_gatt_server(&mut self, reason: &'static str) {
        if self.gatt_registration.take().is_some() {
            log_adapter_action("cancel GATT registration", reason);
        }
        if let Some(application) = self.state.application.take() {
            log_adapter_action("unregister GATT application", reason);
            drop(application);
        }
        self.gatt_reason = reason;
        self.pending.clear();
        self.pending_columba.clear();
        self.pending_data.clear();
        self.awaiting_data_reader.clear();
        self.awaiting_data_writer.clear();
        self.state.connections.clear_pending();
    }

    fn stop_l2cap_listener(&mut self) {
        if let Some(acceptor) = self.l2cap_acceptor.take() {
            acceptor.abort();
        }
        self.l2cap_failure = None;
        if let Ok(mut router) = self.l2cap_router.lock() {
            *router = AcceptRouter::new();
        }
        self.listener = None;
    }

    fn stop_advertisement(&mut self, reason: &'static str) {
        if let Some(advertisement) = self.state.advertisement.take() {
            advertisement.end(reason);
        }
        self.advertisement_reason = reason;
    }

    fn stop_radio_resources(&mut self, reason: &'static str) {
        self.discovery = None;
        self.discovery_health = DiscoveryHealth::default();
        self.stop_advertisement(reason);
        self.stop_gatt_server(reason);
        self.stop_l2cap_listener();
        self.connecting.clear();
        self.capacity_disconnects = tokio::task::JoinSet::new();
        self.rejecting.clear();
        self.state.connections.clear();
        self.state.capacity_paused = false;
        self.state.advertising_resume_at = None;
        self.connects = FuturesUnordered::new();
        self.resweep_next = 0;
        self.registration_retry_at = None;
        self.l2cap_retry_at = None;
    }

    fn retire(&mut self, reason: &'static str) {
        log_bluetooth(&adapter_session_ended_line(self.adapter.name(), reason));
        self.retired = true;
        self.radio = RadioState::default();
        self.power_on = None;
        self.active_links.clear();
        self.dial_backoff.clear();
        self.stop_radio_resources(reason);
        self.state.health.retire(reason);
    }

    fn prune_half_open_gatt(&mut self, now: Instant) {
        self.pending.retain(|_, pending| !pending.expired(now));
        self.pending_columba
            .retain(|_, pending| !pending.expired(now));
        self.pending_data.retain(|_, pending| !pending.expired(now));
    }

    async fn begin_physical_connection(&mut self, address: Address) {
        if !self.radio.powered || self.rejecting.contains(&address) {
            return;
        }
        let evidence = if self.connecting.contains(&address) {
            ServiceEvidence::LocalDial
        } else if self.state.connections.contains(address.0) {
            ServiceEvidence::None // A previously admitted service connection.
        } else if self.advertises_our_service(address).await {
            ServiceEvidence::Advertisement
        } else {
            ServiceEvidence::None
        };
        if !self.state.peer_arrived(address, evidence) && evidence == ServiceEvidence::Advertisement {
            self.disconnect_at_capacity(address);
        }
    }

    fn begin_gatt_connection(&mut self, address: Address) -> bool {
        if self.rejecting.contains(&address) {
            return false;
        }
        let evidence = if self.connecting.contains(&address) {
            ServiceEvidence::LocalDial
        } else {
            ServiceEvidence::OwnGatt
        };
        if self.state.peer_arrived(address, evidence) {
            return true;
        }
        self.disconnect_at_capacity(address);
        false
    }

    fn disconnect_at_capacity(&mut self, address: Address) {
        self.end_physical_connection(address);
        if self.rejecting.insert(address) {
            let adapter = self.adapter.clone();
            spawn_capacity_disconnect(&mut self.capacity_disconnects, address, async move {
                let device = adapter.device(address)?;
                log_adapter_action("disconnect device", "inbound peer rejected at capacity");
                device.disconnect().await
            });
        }
    }

    fn end_physical_connection(&mut self, address: Address) {
        self.state.peer_left(address);
        self.clear_inbound_state(address);
    }

    /// A GATT session on this address is still being set up or has data halves
    /// waiting, so the physical connection is in use.
    fn gatt_session_in_progress(&self, address: Address) -> bool {
        self.pending.contains_key(&address)
            || self.pending_columba.contains_key(&address)
            || self.pending_data.contains_key(&address)
            || self.awaiting_data_reader.contains_key(&address)
            || self.awaiting_data_writer.contains_key(&address)
    }

    fn clear_inbound_state(&mut self, address: Address) {
        self.pending.remove(&address);
        self.pending_columba.remove(&address);
        self.pending_data.remove(&address);
        self.awaiting_data_reader.remove(&address);
        self.awaiting_data_writer.remove(&address);
        self.state.connections.complete(address.0);
        if let Ok(mut router) = self.l2cap_router.lock() {
            router.cancel(&address);
        }
    }

    fn recover_gatt_server(&mut self, reason: &'static str) {
        self.stop_gatt_server(reason);
        self.registration_retry_at = Some(self.state.gatt_retry_after(reason, Instant::now()));
    }

    fn recover_advertisement(&mut self, reason: &'static str) {
        if let Some(advertisement) = self.state.advertisement_lost(reason) {
            advertisement.end(reason);
        }
        self.advertisement_reason = reason;
        self.retry_registration();
    }

    async fn start_discovery(&mut self) -> Result<(), BluerError> {
        self.adapter
            .set_discovery_filter(DiscoveryFilter {
                transport: DiscoveryTransport::Le,
                // cache: group-only-links. A group-only device never advertises the public Prns UUID, so scanning cannot filter by it.
                uuids: if self.meet.get().is_some() { Default::default() } else { [uuid_of(BLE_SERVICE_UUID)].into_iter().collect() },
                ..Default::default()
            })
            .await?;
        let discovery = self.adapter.discover_devices().await?;
        self.discovery = Some(Box::pin(discovery));
        Ok(())
    }

    async fn poll_discovery(&mut self) {
        let now = Instant::now();
        if self.discovery_health.retry_at.is_some_and(|at| now < at) {
            return;
        }
        match self.start_discovery().await {
            Ok(()) => {
                if self.discovery_health.warned {
                    crate::diagnostic_log::debug!("bluetooth: scanning resumed");
                }
                self.discovery_health = DiscoveryHealth::default();
                self.state.health.note(ControlPlane::Discovery, Ok(()));
            }
            Err(error) => {
                self.state.health.note(ControlPlane::Discovery, Err("BlueZ discovery unavailable; check Bluetooth service access"));
                self.discovery_health.retry_at = Some(now + CONTROL_PLANE_RETRY_INTERVAL);
                let failing_since = *self.discovery_health.failing_since.get_or_insert(now);
                if !self.discovery_health.warned
                    && now.duration_since(failing_since) >= DISCOVERY_DEGRADED_AFTER
                {
                    crate::diagnostic_log::warn!(
                        "bluetooth: discovery unavailable for {}s ({error:?}); sightings now rely on \
                         the periodic resweep. The adapter likely has stuck discovery state from an \
                         unclean exit or a co-resident scanner — reset it with `bluetoothctl power \
                         off` then `power on` if peers stop being found.",
                        now.duration_since(failing_since).as_secs()
                    );
                    self.discovery_health.warned = true;
                }
            }
        }
    }

    fn admit_greeting(
        &mut self,
        protocol: PeerProtocol,
        address: Address,
        half: Half,
    ) -> GattAdmission {
        if self.active_links.contains(address) && !self.state.connections.pending(address.0) {
            return GattAdmission::ActiveLinkEventIgnored;
        }
        let pending = match protocol {
            PeerProtocol::Native => &mut self.pending,
            PeerProtocol::Columba => &mut self.pending_columba,
        };
        if !can_admit_address(pending, address) {
            return GattAdmission::AtCapacity;
        }
        let entry = pending.entry(address).or_insert_with(PendingHalves::new);
        match half {
            Half::Reader(reader) => entry.reader = Some(reader),
            Half::Writer(writer) => entry.writer = Some(writer),
        }
        self.take_ready_accepted_link(protocol, address)
    }

    fn take_ready_accepted_link(
        &mut self,
        protocol: PeerProtocol,
        address: Address,
    ) -> GattAdmission {
        let pending = match protocol {
            PeerProtocol::Native => &mut self.pending,
            PeerProtocol::Columba => &mut self.pending_columba,
        };
        if !pending
            .get(&address)
            .is_some_and(|entry| entry.reader.is_some() && entry.writer.is_some())
        {
            return GattAdmission::Pending;
        }
        let data = match protocol {
            PeerProtocol::Native => match self.take_server_data(address) {
                ServerDataAdmission::Ready(data) => data,
                ServerDataAdmission::AtCapacity => return GattAdmission::AtCapacity,
            },
            PeerProtocol::Columba => ServerData::Columba,
        };
        let pending = match protocol {
            PeerProtocol::Native => &mut self.pending,
            PeerProtocol::Columba => &mut self.pending_columba,
        };
        let Some(PendingHalves {
            reader: Some(reader),
            writer: Some(writer),
            ..
        }) = pending.remove(&address)
        else {
            return GattAdmission::Pending;
        };
        let l2cap = match protocol {
            PeerProtocol::Native => self.register_l2cap(address),
            PeerProtocol::Columba => None,
        };
        self.active_links.activate(address);
        self.dial_backoff.succeeded(address);
        GattAdmission::Ready(Box::new(AcceptedLink {
            peer_protocol: protocol,
            reader,
            writer,
            address,
            l2cap,
            socket: None,
            data,
        }))
    }

    fn register_l2cap(&mut self, address: Address) -> Option<oneshot::Receiver<SeqPacket>> {
        self.listener.as_ref()?;
        let mut router = self.l2cap_router.lock().ok()?;
        Some(router.register(address))
    }

    fn take_server_data(&mut self, address: Address) -> ServerDataAdmission {
        let (needs_writer, needs_reader) = match self.pending_data.get(&address) {
            Some(pending) => (pending.writer.is_none(), pending.reader.is_none()),
            None => (true, true),
        };
        if needs_writer && !can_admit_address(&self.awaiting_data_writer, address) {
            return ServerDataAdmission::AtCapacity;
        }
        if needs_reader && !can_admit_address(&self.awaiting_data_reader, address) {
            return ServerDataAdmission::AtCapacity;
        }
        let mut data = self
            .pending_data
            .remove(&address)
            .unwrap_or_else(PendingData::new);
        let writer = data.writer.take();
        let reader = data.reader.take();
        let writer = match writer {
            Some(writer) => DataWrite::Ready(writer),
            None => {
                let (tx, rx) = oneshot::channel();
                self.awaiting_data_writer
                    .insert(address, AwaitingDataWriter { sender: tx });
                DataWrite::Pending(rx)
            }
        };
        let reader = match reader {
            Some(reader) => DataRead::Ready(reader),
            None => {
                let (tx, rx) = oneshot::channel();
                self.awaiting_data_reader
                    .insert(address, AwaitingDataReader { sender: tx });
                DataRead::Pending(rx)
            }
        };
        ServerDataAdmission::Ready(ServerData::TwoChar { writer, reader })
    }

    fn admit_data_half(&mut self, address: Address, half: Half) -> GattAdmission {
        if self.active_links.contains(address) && !self.state.connections.pending(address.0) {
            return match half {
                Half::Writer(writer) => match self.awaiting_data_writer.remove(&address) {
                    Some(pending) => match pending.sender.send(writer) {
                        Ok(()) => GattAdmission::ActiveLinkUpdated,
                        Err(_) => GattAdmission::ActiveLinkEventIgnored,
                    },
                    None => GattAdmission::ActiveLinkEventIgnored,
                },
                Half::Reader(reader) => match self.awaiting_data_reader.remove(&address) {
                    Some(pending) => match pending.sender.send(reader) {
                        Ok(()) => GattAdmission::ActiveLinkUpdated,
                        Err(_) => GattAdmission::ActiveLinkEventIgnored,
                    },
                    None => GattAdmission::ActiveLinkEventIgnored,
                },
            };
        }
        match half {
            Half::Writer(writer) => {
                if !can_admit_address(&self.pending_data, address) {
                    return GattAdmission::AtCapacity;
                }
                self.pending_data
                    .entry(address)
                    .or_insert_with(PendingData::new)
                    .writer = Some(writer);
            }
            Half::Reader(reader) => {
                if !can_admit_address(&self.pending_data, address) {
                    return GattAdmission::AtCapacity;
                }
                self.pending_data
                    .entry(address)
                    .or_insert_with(PendingData::new)
                    .reader = Some(reader);
            }
        }
        self.take_ready_accepted_link(PeerProtocol::Native, address)
    }
}

async fn next_or_pending<S>(stream: Option<&mut S>) -> Option<S::Item>
where
    S: Stream + Unpin,
{
    match stream {
        Some(stream) => stream.next().await,
        None => core::future::pending().await,
    }
}

async fn retry_or_pending(retry_at: Option<Instant>) {
    match retry_at {
        Some(retry_at) => tokio::time::sleep_until(retry_at.into()).await,
        None => core::future::pending().await,
    }
}

async fn next_connect(
    connects: &mut FuturesUnordered<ConnectFuture>,
) -> (Address, Result<BluerLink, BluerError>) {
    match connects.next().await {
        Some(done) => done,
        None => core::future::pending().await,
    }
}

async fn next_device_event(events: &mut SelectAll<DeviceEventStream>) -> (Address, DeviceEvent) {
    match events.next().await {
        Some(event) => event,
        None => core::future::pending().await,
    }
}

async fn next_inbound_setup_expiration(connections: &PeerConnections<{ BluerBackend::MAX_PEERS }>) -> Address {
    match connections.next_deadline() {
        Some((address, deadline)) => {
            tokio::time::sleep_until(deadline.into()).await;
            Address::new(address)
        }
        None => core::future::pending().await,
    }
}

fn spawn_l2cap_acceptor(
    listener: Arc<SeqPacketListener>,
    router: Arc<std::sync::Mutex<AcceptRouter<SeqPacket>>>,
) -> (tokio::task::JoinHandle<()>, oneshot::Receiver<BluerError>) {
    let (failure_tx, failure_rx) = oneshot::channel();
    let acceptor = tokio::spawn(async move {
        loop {
            let (socket, peer) = match listener.accept().await {
                Ok(accepted) => accepted,
                Err(error) => {
                    let _ = failure_tx.send(error.into());
                    return;
                }
            };
            let delivered = match router.lock() {
                Ok(mut router) => router.deliver(peer.addr, socket).is_ok(),
                Err(_) => false,
            };
            if !delivered {
                crate::diagnostic_log::debug!(
                    "bluetooth: inbound L2CAP CoC from {} had no waiting link; dropped",
                    peer.addr
                );
            }
        }
    });
    (acceptor, failure_rx)
}

async fn next_l2cap_failure(failure: Option<&mut oneshot::Receiver<BluerError>>) -> BluerError {
    match failure {
        Some(failure) => failure.await.unwrap_or(BluerError::Closed),
        None => core::future::pending().await,
    }
}

async fn next_advertisement_end(released: Option<&mut oneshot::Receiver<()>>) -> &'static str {
    match released {
        Some(released) => match released.await {
            Ok(()) => "BlueZ released the advertisement",
            Err(_) => "advertisement D-Bus connection closed",
        },
        None => std::future::pending().await,
    }
}

async fn poll_registration<T>(registration: Option<&mut (impl Future<Output = T> + Unpin)>) -> T {
    match registration {
        Some(registration) => registration.await,
        None => std::future::pending().await,
    }
}

async fn register_gatt_with_timeout<T: Send + 'static>(
    registration: impl Future<Output = Result<T, BluerError>> + Send + 'static,
) -> Result<T, GattRegistrationError> {
    let mut task = GattTask::spawn(registration);
    match tokio::time::timeout(GATT_REGISTRATION_TIMEOUT, &mut task).await {
        Ok(result) => result.map_err(GattRegistrationError::TaskEnded)?
            .map_err(GattRegistrationError::Failed),
        Err(_) => {
            task.0.abort();
            // Finish dropping the registration future and session before scheduling a retry.
            let _ = task.await;
            Err(GattRegistrationError::TimedOut)
        }
    }
}

fn spawn_capacity_disconnect(
    tasks: &mut tokio::task::JoinSet<(Address, Result<(), String>)>,
    address: Address,
    disconnect: impl Future<Output = Result<(), bluer::Error>> + Send + 'static,
) {
    tasks.spawn(async move {
        let task = tokio::spawn(async move {
            tokio::time::timeout(DEVICE_CLEANUP_TIMEOUT, disconnect).await
        });
        let result = match task.await {
            Ok(Ok(Ok(()))) => Ok(()),
            Ok(result) => Err(format!("{result:?}")),
            Err(error) => Err(format!("disconnect task failed: {error}")),
        };
        (address, result)
    });
}

fn capacity_disconnect_finished(
    rejecting: &mut HashSet<Address>,
    result: Result<(Address, Result<(), String>), tokio::task::JoinError>,
) {
    match result {
        Ok((address, Ok(()))) => { rejecting.remove(&address); }
        Ok((address, Err(error))) => {
            rejecting.remove(&address);
            crate::diagnostic_log::warn!("bluetooth: capacity disconnect task failed for {address}: {error}");
        }
        Err(error) => crate::diagnostic_log::warn!("bluetooth: capacity disconnect task failed: {error}"),
    }
}

/// Only call this for a connection owned by this service. RemoveDevice clears
/// bonding and trust along with the discovery cache, so retained or unreadable
/// devices may only be disconnected. BlueZ disables incoming LE connections
/// after Disconnect for an untrusted device until Connect is called: preserve
/// the existing cache-refresh recovery for confirmed unpaired/untrusted peers.
/// https://github.com/bluez/bluez/blob/master/doc/org.bluez.Adapter.rst
/// https://github.com/bluez/bluez/blob/master/doc/org.bluez.Device.rst
async fn recover_owned_device(adapter: &Adapter, address: Address, reason: &'static str) -> Result<(), BluerError> {
    async fn retention(device: &Device) -> DeviceRetention {
        DeviceRetention {
            paired: device.is_paired().await.ok(),
            trusted: device.is_trusted().await.ok(),
        }
    }
    tokio::time::timeout(DEVICE_CLEANUP_TIMEOUT, async {
        let device = adapter.device(address)?;
        let before = retention(&device).await;
        // Re-read at the mutation boundary rather than reusing metadata from a
        // discovery or earlier connection. A newly paired/trusted peer wins.
        if before.may_remove() && may_remove_device(before, retention(&device).await) {
            log_adapter_action("remove device", reason);
            adapter.remove_device(address).await?;
        } else {
            log_adapter_action("disconnect device", reason);
            device.disconnect().await?;
        }
        Ok(())
    }).await.map_err(|_| BluerError::DeviceCleanupTimeout)?
}

/// The BlueZ operations an outbound dial chooses between.
trait DialSteps {
    type Handle;
    /// An `org.bluez.Device1` object exists for the target (it does after discovery).
    async fn device_exists(&mut self) -> bool;
    /// The adapter introspects `Adapter1.ConnectDevice` (experimental in BlueZ).
    async fn adapter_has_connect_device(&mut self) -> bool;
    async fn device_connect(&mut self) -> Result<Self::Handle, BluerError>;
    async fn adapter_connect_device(&mut self) -> Result<Self::Handle, BluerError>;
}

/// Dials with `Device1.Connect()` on the discovered device. `ConnectDevice` is
/// only a fallback for a missing device object on a bluetoothd that offers it.
/// The peer is never removed first: that would delete the object the dial needs.
async fn establish_connection<S: DialSteps>(steps: &mut S) -> Result<S::Handle, BluerError> {
    if steps.device_exists().await {
        return steps.device_connect().await;
    }
    if steps.adapter_has_connect_device().await {
        return steps.adapter_connect_device().await;
    }
    Err(BluerError::DeviceNotDiscovered)
}

struct BluerDial<'a> {
    adapter: &'a Adapter,
    target: Address,
}

impl DialSteps for BluerDial<'_> {
    type Handle = Device;

    async fn device_exists(&mut self) -> bool {
        self.adapter
            .device_addresses()
            .await
            .is_ok_and(|known| known.contains(&self.target))
    }

    async fn adapter_has_connect_device(&mut self) -> bool {
        bluez::adapter_has_connect_device(self.adapter.name()).await
    }

    async fn device_connect(&mut self) -> Result<Device, BluerError> {
        let device = self.adapter.device(self.target)?;
        device.connect().await?;
        Ok(device)
    }

    async fn adapter_connect_device(&mut self) -> Result<Device, BluerError> {
        // Without a Device1 the address type is unknown; Cache peers advertise
        // from resolvable private (random) addresses.
        Ok(self.adapter.connect_device(self.target, AddressType::LeRandom).await?)
    }
}

async fn connect_link(adapter: Adapter, target: Address) -> Result<BluerLink, BluerError> {
    crate::diagnostic_log::debug!("bluetooth: dialing {target} over LE");
    let device = establish_connection(&mut BluerDial { adapter: &adapter, target }).await?;
    let peer_address_type = device.address_type().await.unwrap_or(AddressType::LeRandom);
    let native_control = find_characteristic(&device, uuid_of(NATIVE_CONTROL_UUID)).await?;
    let (peer_protocol, control, notify, data, data_notify, peer_identity) = if let Some(control) =
        native_control
    {
        let data = find_characteristic(&device, uuid_of(NATIVE_DATA_UUID))
            .await
            .ok()
            .flatten();
        let notify = control.notify().await?;
        let data_notify = match &data {
            Some(data) => match data.notify().await {
                Ok(stream) => Some(Box::pin(stream) as Pin<Box<dyn Stream<Item = Vec<u8>> + Send>>),
                Err(error) => {
                    crate::diagnostic_log::warn!(
                        "bluetooth: {target} data characteristic notify failed: {error}"
                    );
                    None
                }
            },
            None => None,
        };
        (
            PeerProtocol::Native,
            control,
            Box::pin(notify) as Pin<Box<dyn Stream<Item = Vec<u8>> + Send>>,
            data,
            data_notify,
            None,
        )
    } else {
        let rx = find_characteristic(&device, uuid_of(COLUMBA_RX_UUID))
            .await?
            .ok_or(BluerError::NoControlCharacteristic)?;
        let tx = find_characteristic(&device, uuid_of(COLUMBA_TX_UUID))
            .await?
            .ok_or(BluerError::NoControlCharacteristic)?;
        let identity = find_characteristic(&device, uuid_of(COLUMBA_IDENTITY_UUID))
            .await?
            .ok_or(BluerError::NoColumbaIdentity)?;
        let identity = identity.read().await?;
        let identity: [u8; 16] = identity
            .try_into()
            .map_err(|_| BluerError::MalformedColumbaIdentity)?;
        let notify = tx.notify().await?;
        (
            PeerProtocol::Columba,
            rx,
            Box::pin(notify) as Pin<Box<dyn Stream<Item = Vec<u8>> + Send>>,
            None,
            None,
            Some(BleIdentity::new(identity)),
        )
    };
    crate::diagnostic_log::debug!(
        "bluetooth: {target} connected over LE with {peer_protocol:?}; handshaking"
    );
    Ok(BluerLink::Dialed(Box::new(DialedLink {
        peer_protocol,
        peer_identity,
        control,
        notify,
        data,
        data_notify,
        peer_address: target,
        peer_address_type,
        socket: None,
        _device: device,
        meet_code: None, // cache: group-only-links (set by the backend that dialled)
        meet_nearby: false, // cache: group-only-links (set by the backend that dialled)
    })))
}

impl BleBackend<{ BluerBackend::MAX_PEERS }> for BluerBackend {
    type Error = BluerError;
    type Link = BluerLink;

    fn blocked(&self) -> Option<&'static str> {
        self.blocked
    }

    async fn set_radio_mode(&mut self, mode: RadioMode) -> Result<(), BluerError> {
        let enabled = mode.is_on();
        if self.retired || self.radio.requested == enabled {
            return Ok(());
        }
        if !enabled {
            self.radio = RadioState::default();
            self.power_on = None;
            self.active_links.clear();
            self.scan_enabled = false;
            self.advertising_requested = false;
            self.stop_radio_resources("Bluetooth radio disabled");
            self.state.health.reset(None);
            crate::diagnostic_log::debug!("bluetooth: Linux BLE radio resources down");
            return Ok(());
        }
        self.radio.requested = true;
        let adapter = self.adapter.clone();
        self.power_on = Some(Box::pin(async move { adapter.set_powered(true).await }));
        Ok(())
    }

    async fn set_advertising(&mut self, mode: AdvertisingMode) -> Result<(), BluerError> {
        // Apply the settled policy on the next poll, after any transient Off/On group change.
        self.advertising_requested = mode.is_on();
        Ok(())
    }

    async fn set_scanning(&mut self, mode: ScanningMode) -> Result<(), BluerError> {
        let enabled = mode.is_on();
        if enabled && !self.scan_enabled {
            self.resweep_schedule.restart(Instant::now());
        }
        self.scan_enabled = enabled;
        if !enabled || !self.radio.powered {
            self.discovery = None;
            if !enabled {
                crate::diagnostic_log::debug!("bluetooth: scanning off");
            }
        } else {
            crate::diagnostic_log::debug!("bluetooth: scanning LE for Prns peers");
        }
        Ok(())
    }

    async fn next_event(&mut self) -> BleEvent<BluerLink> {
        loop {
            if self.retired {
                return std::future::pending().await;
            }
            self.prune_half_open_gatt(Instant::now());
            if self.power_on.is_none() && self.radio.retry_due(Instant::now()) {
                let adapter = self.adapter.clone();
                self.power_on = Some(Box::pin(async move { adapter.set_powered(true).await }));
            }
            self.refresh_meet_advertisement(); // cache: group-only-links
            self.reconcile_registrations().await;
            if self.radio.powered && self.l2cap_retry_at.is_some_and(|at| Instant::now() >= at) {
                self.start_l2cap_listener();
            }
            let want_discovery =
                self.radio.powered && self.scan_enabled && self.connecting.is_empty();
            // Let GATT finish and advertising start before a potentially slow StartDiscovery call.
            if want_discovery && self.discovery.is_none() && self.gatt_registration.is_none() {
                self.poll_discovery().await;
            } else if !want_discovery && self.discovery.is_some() {
                self.discovery = None;
                self.discovery_health.retry_at = None;
            }
            let observed = {
                let discovery = self.discovery.as_mut();
                let adapter_events = &mut self.adapter_events;
                let bluez_events = self.bluez.events.as_mut();
                let advertisement_release = self.state.advertisement.as_mut()
                    .map(|advertisement| &mut advertisement.released);
                let device_events = &mut self.device_events;
                let connections = &self.state.connections;
                let gatt_registration = self.gatt_registration.as_mut().filter(|_| self.radio.powered);
                let (control, data_control, columba_rx_control, columba_tx_control) =
                    match self.state.application.as_mut() {
                        Some(server) => (
                            Some(&mut server.control),
                            Some(&mut server.data_control),
                            Some(&mut server.columba_rx_control),
                            Some(&mut server.columba_tx_control),
                        ),
                        None => (None, None, None, None),
                    };
                let l2cap_failure = self.l2cap_failure.as_mut();
                let connects = &mut self.connects;
                let registration_retry_at = self.registration_retry_at.filter(|_| self.radio.powered);
                let l2cap_retry_at = self.l2cap_retry_at.filter(|_| self.radio.powered);
                let radio_retry_at = self.radio.retry_at.filter(|_| self.power_on.is_none());
                let radio_power_on = self.power_on.as_mut();
                let advertising_resume_at = self.state.advertising_resume_at.filter(|_| self.radio.powered);
                let capacity_disconnects = &mut self.capacity_disconnects;
                let bluez_watch_retry_at = self.bluez.retry_at;
                let resweep_at = self.resweep_schedule.due_at;
                tokio::select! {
                    event = adapter_events.next() => match event {
                        Some(AdapterEvent::DeviceAdded(address)) => Observed::DeviceAdded(address),
                        Some(AdapterEvent::DeviceRemoved(address)) => Observed::DeviceRemoved(address),
                        Some(AdapterEvent::PropertyChanged(bluer::AdapterProperty::Powered(powered))) => {
                            Observed::AdapterPowered(powered)
                        }
                        Some(AdapterEvent::PropertyChanged(_)) => Observed::Idle,
                        None => Observed::AdapterEventsEnded,
                    },
                    (address, event) = next_device_event(device_events) => match event {
                        DeviceEvent::PropertyChanged(DeviceProperty::Connected(connected)) => {
                            Observed::DeviceConnection {
                                address,
                                state: DeviceConnectionState::from_connected(connected),
                            }
                        }
                        _ => Observed::Idle,
                    },
                    address = next_inbound_setup_expiration(connections) => {
                        Observed::InboundSetupExpired(address)
                    },
                    event = next_or_pending(discovery) => match event {
                        Some(AdapterEvent::DeviceAdded(address)) => Observed::Candidate(address),
                        Some(_) => Observed::Idle,
                        None => Observed::DiscoveryEnded,
                    },
                    event = next_or_pending(bluez_events) => Observed::Bluez(event),
                    () = retry_or_pending(bluez_watch_retry_at) => Observed::BluezWatchRetry,
                    reason = next_advertisement_end(advertisement_release) => Observed::AdvertisementEnded(reason),
                    result = poll_registration(gatt_registration) => {
                        Observed::GattRegistered(result.map_err(GattRegistrationError::TaskEnded).flatten())
                    },
                    event = next_or_pending(control) => match event {
                        Some(CharacteristicControlEvent::Write(request)) => {
                            let address = request.device_address();
                            match request.accept() {
                                Ok(reader) => Observed::Greeting {
                                    protocol: PeerProtocol::Native,
                                    address,
                                    half: Half::Reader(reader),
                                },
                                Err(_) => Observed::Idle,
                            }
                        }
                        Some(CharacteristicControlEvent::Notify(writer)) => Observed::Greeting {
                            protocol: PeerProtocol::Native,
                            address: writer.device_address(),
                            half: Half::Writer(writer),
                        },
                        None => Observed::GattServerEnded,
                    },
                    event = next_or_pending(columba_rx_control) => match event {
                        Some(CharacteristicControlEvent::Write(request)) => {
                            let address = request.device_address();
                            match request.accept() {
                                Ok(reader) => Observed::Greeting {
                                    protocol: PeerProtocol::Columba,
                                    address,
                                    half: Half::Reader(reader),
                                },
                                Err(_) => Observed::Idle,
                            }
                        }
                        Some(_) => Observed::Idle,
                        None => Observed::GattServerEnded,
                    },
                    event = next_or_pending(columba_tx_control) => match event {
                        Some(CharacteristicControlEvent::Notify(writer)) => Observed::Greeting {
                            protocol: PeerProtocol::Columba,
                            address: writer.device_address(),
                            half: Half::Writer(writer),
                        },
                        Some(_) => Observed::Idle,
                        None => Observed::GattServerEnded,
                    },
                    event = next_or_pending(data_control) => match event {
                        Some(CharacteristicControlEvent::Write(request)) => {
                            let address = request.device_address();
                            match request.accept() {
                                Ok(reader) => Observed::DataHalf {
                                    address,
                                    half: Half::Reader(reader),
                                },
                                Err(_) => Observed::Idle,
                            }
                        }
                        Some(CharacteristicControlEvent::Notify(writer)) => Observed::DataHalf {
                            address: writer.device_address(),
                            half: Half::Writer(writer),
                        },
                        None => Observed::GattServerEnded,
                    },
                    (target, result) = next_connect(connects) => Observed::Connected(target, result),
                    failure = next_l2cap_failure(l2cap_failure) => Observed::L2capFailed(failure),
                    result = poll_registration(radio_power_on) => Observed::PowerOnFinished(result),
                    Some(result) = capacity_disconnects.join_next() => Observed::CapacityDisconnectFinished(result),
                    () = retry_or_pending(registration_retry_at) => Observed::RegistrationRetry,
                    () = retry_or_pending(l2cap_retry_at) => Observed::RegistrationRetry,
                    () = retry_or_pending(radio_retry_at) => Observed::RegistrationRetry,
                    () = retry_or_pending(advertising_resume_at) => Observed::RegistrationRetry,
                    () = tokio::time::sleep_until(resweep_at.into()), if want_discovery => Observed::Resweep,
                }
            };
            match observed {
                Observed::Candidate(address) => {
                    let mine = address == self.address;
                    let dialing = self.connecting.contains(&address);
                    if !mine
                        && !dialing
                        && self.advertises_our_service(address).await
                        && self.should_dial(address).await
                    {
                        let rssi = self.peer_rssi(address).await;
                        crate::diagnostic_log::debug!("bluetooth: sighted Prns peer {address}");
                        return BleEvent::Sighting {
                            address: BleAddress::new(address.0),
                            rssi,
                        };
                    }
                }
                Observed::Greeting {
                    protocol,
                    address,
                    half,
                } => {
                    if !self.begin_gatt_connection(address) { continue; }
                    self.prune_half_open_gatt(Instant::now());
                    match self.admit_greeting(protocol, address, half) {
                        GattAdmission::Ready(link) => {
                            self.state.connections.complete(address.0);
                            let peer_rssi = self.peer_rssi(address).await;
                            crate::diagnostic_log::debug!("bluetooth: inbound link from {address}");
                            return BleEvent::LinkReady {
                                link: BluerLink::Accepted(link),
                                origin: Origin::Accepted,
                                peer_rssi,
                            };
                        }
                        GattAdmission::ActiveLinkUpdated => {
                            self.state.connections.complete(address.0);
                        }
                        GattAdmission::AtCapacity => self.disconnect_at_capacity(address),
                        GattAdmission::Pending | GattAdmission::ActiveLinkEventIgnored => {}
                    }
                }
                Observed::DataHalf { address, half } => {
                    if !self.begin_gatt_connection(address) { continue; }
                    self.prune_half_open_gatt(Instant::now());
                    match self.admit_data_half(address, half) {
                        GattAdmission::Ready(link) => {
                            self.state.connections.complete(address.0);
                            let peer_rssi = self.peer_rssi(address).await;
                            crate::diagnostic_log::debug!("bluetooth: inbound link from {address}");
                            return BleEvent::LinkReady {
                                link: BluerLink::Accepted(link),
                                origin: Origin::Accepted,
                                peer_rssi,
                            };
                        }
                        GattAdmission::ActiveLinkUpdated => {
                            self.state.connections.complete(address.0);
                        }
                        GattAdmission::AtCapacity => self.disconnect_at_capacity(address),
                        GattAdmission::Pending | GattAdmission::ActiveLinkEventIgnored => {}
                    }
                }
                Observed::DiscoveryEnded => {
                    self.state.discovery_interrupted();
                    let now = Instant::now();
                    self.discovery = None;
                    self.discovery_health.retry_at = Some(now + CONTROL_PLANE_RETRY_INTERVAL);
                    self.discovery_health.failing_since.get_or_insert(now);
                }
                Observed::Bluez(Some(BluezEvent::OwnerLost)) => self.retire("org.bluez left the system bus"),
                Observed::Bluez(None) => self.bluez.interrupted(Instant::now()),
                Observed::BluezWatchRetry => {
                    let replacement = BluezWatch::open(self.adapter.name()).await;
                    if let Err(reason) = self.bluez.restore(replacement, Instant::now()) {
                        self.retire(reason);
                    }
                }
                Observed::Bluez(Some(BluezEvent::AdapterRemoved)) | Observed::AdapterEventsEnded => {
                    self.retire("Bluetooth adapter removed");
                }
                Observed::Bluez(Some(BluezEvent::AdvertisingManagerRemoved)) => {
                    self.recover_advertisement("BlueZ advertising manager removed");
                }
                Observed::Bluez(Some(BluezEvent::GattManagerRemoved)) => {
                    self.recover_gatt_server("BlueZ GATT manager removed");
                }
                Observed::AdvertisementEnded(reason) => self.recover_advertisement(reason),
                Observed::GattRegistered(result) => {
                    self.gatt_registration = None;
                    match result {
                        Ok(server) => {
                            self.state.application = Some(server);
                            self.state.health.note(ControlPlane::Gatt, Ok(()));
                            if self.listener.is_none() && self.l2cap_retry_at.is_none() {
                                self.start_l2cap_listener();
                            }
                        }
                        Err(error) => {
                            self.recover_gatt_server(error.log_recovery_reason());
                        }
                    }
                }
                Observed::GattServerEnded => self.recover_gatt_server("BlueZ GATT service stopped"),
                Observed::L2capFailed(error) => {
                    crate::diagnostic_log::debug!("bluetooth: L2CAP accept loop ended: {error:?}");
                    self.stop_l2cap_listener();
                    self.l2cap_retry_at = self.state.l2cap_retry_after(false, Instant::now());
                }
                Observed::DeviceAdded(address) => match self.observe_device(address).await {
                    Ok(DeviceConnectionState::Connected) => {
                        self.begin_physical_connection(address).await;
                    }
                    Ok(DeviceConnectionState::Disconnected) => {}
                    Err(error) => crate::diagnostic_log::warn!(
                        "bluetooth: could not observe {address} connection state: {error:?}"
                    ),
                },
                Observed::DeviceRemoved(address) => {
                    self.observed_devices.remove(&address);
                    self.end_physical_connection(address);
                }
                Observed::DeviceConnection {
                    address,
                    state: DeviceConnectionState::Connected,
                } => {
                    self.begin_physical_connection(address).await;
                }
                Observed::DeviceConnection {
                    address,
                    state: DeviceConnectionState::Disconnected,
                } => {
                    self.end_physical_connection(address);
                }
                Observed::InboundSetupExpired(address) => {
                    if self.state.connections.pending(address.0) {
                        self.end_physical_connection(address);
                        match recover_owned_device(&self.adapter, address, "inbound GATT setup expired").await {
                            Ok(()) => {}
                            Err(error) => crate::diagnostic_log::warn!(
                                "bluetooth: inbound GATT setup from {address} expired and could not be released: {error:?}"
                            ),
                        }
                    }
                }
                Observed::AdapterPowered(powered) => {
                    let powered_off = !powered && self.radio.powered;
                    self.radio.power_changed(powered, &self.state.health);
                    if powered_off {
                        self.stop_radio_resources("Bluetooth adapter powered off");
                    }
                    if powered && self.power_on.take().is_some() {
                        self.release_stale_prns_links().await;
                    }
                }
                Observed::PowerOnFinished(result) => {
                    self.power_on = None;
                    self.radio.power_on_finished(&result, Instant::now(), &self.state.health);
                    if result.is_ok() {
                        self.release_stale_prns_links().await;
                        crate::diagnostic_log::debug!("bluetooth: Linux BLE radio resources up");
                    }
                }
                Observed::CapacityDisconnectFinished(result) => {
                    capacity_disconnect_finished(&mut self.rejecting, result);
                }
                Observed::RegistrationRetry => {}
                Observed::Connected(target, result) => {
                    self.connecting.remove(&target);
                    match result {
                        Ok(mut link) => {
                            // cache: group-only-links. The greeting offers the code this device was dialled for.
                            if let BluerLink::Dialed(dialed) = &mut link {
                                dialed.meet_code = self.meet_seen.lock().unwrap_or_else(std::sync::PoisonError::into_inner).get(&target).copied();
                                dialed.meet_nearby = dialed.meet_code.is_none()
                                    && self.nearby_seen.lock().unwrap_or_else(std::sync::PoisonError::into_inner).contains(&target);
                            }
                            self.active_links.activate(target);
                            self.dial_backoff.succeeded(target);
                            let peer_rssi = self.peer_rssi(target).await;
                            return BleEvent::LinkReady {
                                link,
                                origin: Origin::Dialed,
                                peer_rssi,
                            };
                        }
                        Err(error) => {
                            let wait = self.dial_backoff.failed(target, Instant::now());
                            log_dial_failure(target, &error, wait);
                            // A successful inbound link may have arrived while
                            // this outbound attempt was waiting. Its ownership
                            // wins over the failed attempt's cleanup.
                            if self.active_links.may_clean_up_failed_dial(target) {
                                self.end_physical_connection(target);
                                let _ = recover_owned_device(&self.adapter, target, "outbound dial failed").await;
                            }
                            return BleEvent::DialFailed {
                                address: BleAddress::new(target.0),
                            };
                        }
                    }
                }
                Observed::Resweep => {
                    self.resweep_schedule.restart(Instant::now());
                    if let Some(address) = self.resweep_sighting().await {
                        let rssi = self.peer_rssi(address).await;
                        return BleEvent::Sighting {
                            address: BleAddress::new(address.0),
                            rssi,
                        };
                    }
                }
                Observed::Idle => {}
            }
        }
    }

    async fn dial(&mut self, address: BleAddress) -> DialOutcome {
        if !self.radio.powered {
            return DialOutcome::RadioOff;
        }
        let target = Address::new(*address.octets());
        if self.rejecting.contains(&target) {
            return DialOutcome::Busy;
        }
        if self.connecting.contains(&target) {
            return DialOutcome::Started;
        }
        if !self.dial_backoff.ready(target, Instant::now()) {
            return DialOutcome::Busy;
        }
        // Discovery keeps running: BlueZ pauses scanning itself while it connects.
        self.connecting.insert(target);
        let adapter = self.adapter.clone();
        self.connects.push(Box::pin(async move {
            let result =
                match tokio::time::timeout(CONNECT_TIMEOUT, connect_link(adapter, target)).await {
                    Ok(result) => result,
                    Err(_) => Err(BluerError::DialTimeout),
                };
            (target, result)
        }));
        DialOutcome::Started
    }

    async fn on_link_closed(&mut self, address: BleAddress) {
        let target = Address::new(*address.octets());
        let was_connecting = self.connecting.remove(&target);
        match self.active_links.close(target) {
            LinkClosure::SupersededGeneration => {
                crate::diagnostic_log::debug!(
                    "bluetooth: {target} older link generation released; replacement remains active"
                );
                return;
            }
            LinkClosure::Untracked if !was_connecting && !self.state.connections.contains(target.0) => return,
            _ => {}
        }
        let others = DeviceUsers {
            active_link: self.active_links.contains(target),
            gatt_session: self.gatt_session_in_progress(target),
        };
        if !may_release_device(LinkClosure::LastActiveGeneration, others) {
            crate::diagnostic_log::debug!(
                "bluetooth: {target} link closed; device kept for its remaining link or GATT session"
            );
            return;
        }
        self.end_physical_connection(target);
        if self.radio.powered {
            let _ = recover_owned_device(&self.adapter, target, "Reticulum link closed").await;
        }
    }
}

async fn find_characteristic(
    device: &Device,
    uuid: Uuid,
) -> Result<Option<RemoteCharacteristic>, BluerError> {
    let service_uuid = uuid_of(BLE_SERVICE_UUID);
    for service in device.services().await? {
        if service.uuid().await? == service_uuid {
            for characteristic in service.characteristics().await? {
                if characteristic.uuid().await? == uuid {
                    return Ok(Some(characteristic));
                }
            }
        }
    }
    Ok(None)
}

pub enum BluerLink {
    Dialed(Box<DialedLink>),
    Accepted(Box<AcceptedLink>),
}

impl BleLink for BluerLink {
    type Error = BluerError;
    type Source = BluerSource;
    type Sink = BluerSink;

    fn peer_protocol(&self) -> PeerProtocol {
        match self {
            BluerLink::Dialed(link) => link.peer_protocol(),
            BluerLink::Accepted(link) => link.peer_protocol(),
        }
    }

    fn address(&self) -> BleAddress {
        match self {
            BluerLink::Dialed(link) => link.address(),
            BluerLink::Accepted(link) => link.address(),
        }
    }

    // cache: group-only-links
    fn meet_code(&self) -> Option<[u8; 4]> {
        match self {
            BluerLink::Dialed(link) => link.meet_code,
            BluerLink::Accepted(_) => None,
        }
    }

    // cache: group-only-links
    fn meet_nearby(&self) -> bool {
        match self {
            BluerLink::Dialed(link) => link.meet_nearby,
            BluerLink::Accepted(_) => false,
        }
    }

    async fn control_send(&mut self, msg: &Control) -> Result<(), BluerError> {
        match self {
            BluerLink::Dialed(link) => link.control_send(msg).await,
            BluerLink::Accepted(link) => link.control_send(msg).await,
        }
    }

    async fn control_recv(&mut self) -> Result<Control, BluerError> {
        match self {
            BluerLink::Dialed(link) => link.control_recv().await,
            BluerLink::Accepted(link) => link.control_recv().await,
        }
    }

    async fn receive_columba_peer_identity(&mut self) -> Result<BleIdentity, BluerError> {
        match self {
            BluerLink::Dialed(link) => link.receive_columba_peer_identity().await,
            BluerLink::Accepted(link) => link.receive_columba_peer_identity().await,
        }
    }

    async fn send_columba_identity(&mut self, identity: BleIdentity) -> Result<(), BluerError> {
        match self {
            BluerLink::Dialed(link) => link.send_columba_identity(identity).await,
            BluerLink::Accepted(link) => link.send_columba_identity(identity).await,
        }
    }

    async fn upgrade(&mut self, plan: &L2capPlan) -> Result<(), BluerError> {
        let (peer, side, result) = match self {
            BluerLink::Dialed(link) => (link.peer_address, "dial", link.upgrade(plan).await),
            BluerLink::Accepted(link) => (link.address, "accept", link.upgrade(plan).await),
        };
        if let Err(error) = &result {
            log_bluetooth(&l2cap_upgrade_failed_line(peer, side, error));
        }
        result
    }

    fn into_data(self) -> (BluerSource, BluerSink) {
        match self {
            BluerLink::Dialed(link) => link.into_data(),
            BluerLink::Accepted(link) => link.into_data(),
        }
    }
}

pub struct DialedLink {
    peer_protocol: PeerProtocol,
    peer_identity: Option<BleIdentity>,
    control: RemoteCharacteristic,
    notify: Pin<Box<dyn Stream<Item = Vec<u8>> + Send>>,
    data: Option<RemoteCharacteristic>,
    data_notify: Option<Pin<Box<dyn Stream<Item = Vec<u8>> + Send>>>,
    peer_address: Address,
    peer_address_type: AddressType,
    socket: Option<Arc<SeqPacket>>,
    _device: Device,
    // cache: group-only-links
    meet_code: Option<[u8; 4]>,
    meet_nearby: bool,
}

impl BleLink for DialedLink {
    type Error = BluerError;
    type Source = BluerSource;
    type Sink = BluerSink;

    fn peer_protocol(&self) -> PeerProtocol {
        self.peer_protocol
    }

    fn address(&self) -> BleAddress {
        BleAddress::new(self.peer_address.0)
    }

    async fn control_send(&mut self, msg: &Control) -> Result<(), BluerError> {
        let mut buf = [0u8; CONTROL_MAX_LEN];
        let len = msg.encode(&mut buf).ok_or(BluerError::ControlPduTooLarge)?;
        let written = match self.peer_protocol {
            PeerProtocol::Native => {
                self.control
                    .write_ext(&buf[..len], &acknowledged_write())
                    .await
            }
            PeerProtocol::Columba => self.control.write(&buf[..len]).await,
        };
        match written {
            Ok(()) => {
                crate::diagnostic_log::debug!("bluetooth: {} <- {msg:?}", self.peer_address);
                Ok(())
            }
            Err(error) => {
                crate::diagnostic_log::warn!(
                    "bluetooth: {} control write failed: {error}",
                    self.peer_address
                );
                Err(error.into())
            }
        }
    }

    async fn control_recv(&mut self) -> Result<Control, BluerError> {
        let value = self.notify.next().await.ok_or(BluerError::Closed)?;
        match Control::decode(&value) {
            Some(control) => {
                crate::diagnostic_log::debug!("bluetooth: {} -> {control:?}", self.peer_address);
                Ok(control)
            }
            None => {
                crate::diagnostic_log::warn!(
                    "bluetooth: {} sent an undecodable control notification ({} bytes)",
                    self.peer_address,
                    value.len()
                );
                Err(BluerError::MalformedControl)
            }
        }
    }

    async fn receive_columba_peer_identity(&mut self) -> Result<BleIdentity, BluerError> {
        self.peer_identity.ok_or(BluerError::NoColumbaIdentity)
    }

    async fn send_columba_identity(&mut self, identity: BleIdentity) -> Result<(), BluerError> {
        self.control.write(identity.as_bytes()).await?;
        Ok(())
    }

    async fn upgrade(&mut self, plan: &L2capPlan) -> Result<(), BluerError> {
        if self.peer_protocol == PeerProtocol::Columba {
            return Ok(());
        }
        match plan {
            L2capPlan::Open { psm } => {
                crate::diagnostic_log::debug!(
                    "bluetooth: {} handshake settled, opening L2CAP CoC to PSM {:#x}",
                    self.peer_address,
                    psm.get()
                );
                let socket = bound_l2cap_socket(L2capSocketAddr::any_le(), "dial")?;
                let target =
                    L2capSocketAddr::new(self.peer_address, self.peer_address_type, psm.get());
                let connected = match tokio::time::timeout(
                    L2CAP_UPGRADE_TIMEOUT,
                    socket.connect(target),
                )
                .await
                {
                    Ok(Ok(connected)) => connected,
                    Ok(Err(error)) => {
                        crate::diagnostic_log::warn!(
                                "bluetooth: {} L2CAP connect to PSM {:#x} failed: {error}; settling on GATT",
                                self.peer_address,
                                psm.get()
                            );
                        return Err(error.into());
                    }
                    Err(_) => {
                        crate::diagnostic_log::warn!(
                            "bluetooth: {} L2CAP connect to PSM {:#x} timed out; settling on GATT",
                            self.peer_address,
                            psm.get()
                        );
                        return Err(BluerError::L2capTimeout);
                    }
                };
                self.socket = Some(Arc::new(connected));
                if let Some(socket) = &self.socket {
                    log_l2cap_link_up(self.peer_address, "dial", socket);
                }
                crate::diagnostic_log::debug!(
                    "bluetooth: {} L2CAP data plane up",
                    self.peer_address
                );
                Ok(())
            }
            L2capPlan::Accept => {
                crate::diagnostic_log::debug!(
                    "bluetooth: {} stays on the GATT data plane (a dialed Linux link does not L2CAP-accept)",
                    self.peer_address
                );
                Ok(())
            }
            L2capPlan::None => Ok(()),
        }
    }

    fn into_data(self) -> (BluerSource, BluerSink) {
        match self.socket {
            Some(socket) => (
                BluerSource::L2cap(Box::new(L2capSource {
                    socket: Some(socket.clone()),
                    deframer: StreamDeframer::new(),
                    peer: self.peer_address,
                    _gatt_lifetime: L2capGattLifetime::Dialed,
                })),
                BluerSink::L2cap(L2capSink { socket: Some(socket), peer: self.peer_address }),
            ),
            None => {
                crate::diagnostic_log::debug!(
                    "bluetooth: {} GATT data plane up",
                    self.peer_address
                );
                let (rx, tx) = match (self.data_notify, self.data) {
                    (Some(data_notify), Some(data)) => (
                        GattRx::Notify(data_notify),
                        GattTx::remote(self.peer_protocol, data),
                    ),
                    _ => (
                        GattRx::Notify(self.notify),
                        GattTx::remote(self.peer_protocol, self.control),
                    ),
                };
                (
                    BluerSource::Gatt(Box::new(GattSource {
                        rx,
                        reassembler: Reassembler::new(),
                        peer: self.peer_address,
                    })),
                    BluerSink::Gatt(GattSink::new(tx, self.peer_address)),
                )
            }
        }
    }
}

pub struct AcceptedLink {
    peer_protocol: PeerProtocol,
    reader: CharacteristicReader,
    writer: CharacteristicWriter,
    address: Address,
    l2cap: Option<oneshot::Receiver<SeqPacket>>,
    socket: Option<Arc<SeqPacket>>,
    data: ServerData,
}

impl BleLink for AcceptedLink {
    type Error = BluerError;
    type Source = BluerSource;
    type Sink = BluerSink;

    fn peer_protocol(&self) -> PeerProtocol {
        self.peer_protocol
    }

    fn address(&self) -> BleAddress {
        BleAddress::new(self.address.0)
    }

    async fn control_send(&mut self, msg: &Control) -> Result<(), BluerError> {
        let mut buf = [0u8; CONTROL_MAX_LEN];
        let len = msg.encode(&mut buf).ok_or(BluerError::ControlPduTooLarge)?;
        self.writer.write_all(&buf[..len]).await?;
        self.writer.flush().await?;
        crate::diagnostic_log::debug!("bluetooth: {} <- {msg:?}", self.address);
        Ok(())
    }

    async fn control_recv(&mut self) -> Result<Control, BluerError> {
        let mut buf = [0u8; CONTROL_MAX_LEN];
        let read = self.reader.read(&mut buf).await?;
        if read == 0 {
            return Err(BluerError::Closed);
        }
        match Control::decode(&buf[..read]) {
            Some(control) => {
                crate::diagnostic_log::debug!("bluetooth: {} -> {control:?}", self.address);
                Ok(control)
            }
            None => {
                crate::diagnostic_log::warn!(
                    "bluetooth: {} sent an undecodable control write ({read} bytes)",
                    self.address
                );
                Err(BluerError::MalformedControl)
            }
        }
    }

    async fn receive_columba_peer_identity(&mut self) -> Result<BleIdentity, BluerError> {
        let mut identity = [0u8; 16];
        self.reader.read_exact(&mut identity).await?;
        Ok(BleIdentity::new(identity))
    }

    async fn send_columba_identity(&mut self, identity: BleIdentity) -> Result<(), BluerError> {
        self.writer.write_all(identity.as_bytes()).await?;
        self.writer.flush().await?;
        Ok(())
    }

    async fn upgrade(&mut self, plan: &L2capPlan) -> Result<(), BluerError> {
        if self.peer_protocol == PeerProtocol::Columba {
            return Ok(());
        }
        match plan {
            L2capPlan::Accept => {
                let Some(inbound) = self.l2cap.take() else {
                    crate::diagnostic_log::warn!(
                        "bluetooth: {} has no L2CAP listener; settling on GATT",
                        self.address
                    );
                    return Err(BluerError::NotUpgraded);
                };
                crate::diagnostic_log::debug!(
                    "bluetooth: {} handshake settled, awaiting its inbound L2CAP CoC",
                    self.address
                );
                match tokio::time::timeout(L2CAP_UPGRADE_TIMEOUT, inbound).await {
                    Ok(Ok(connected)) => {
                        self.socket = Some(Arc::new(connected));
                        if let Some(socket) = &self.socket {
                            log_l2cap_link_up(self.address, "accept", socket);
                        }
                        crate::diagnostic_log::debug!(
                            "bluetooth: {} L2CAP data plane up",
                            self.address
                        );
                        Ok(())
                    }
                    Ok(Err(_)) => {
                        crate::diagnostic_log::warn!(
                            "bluetooth: {} L2CAP accept channel closed; settling on GATT",
                            self.address
                        );
                        Err(BluerError::Closed)
                    }
                    Err(_) => {
                        crate::diagnostic_log::warn!(
                            "bluetooth: {} L2CAP accept timed out; settling on GATT",
                            self.address
                        );
                        Err(BluerError::L2capTimeout)
                    }
                }
            }
            L2capPlan::Open { .. } => {
                crate::diagnostic_log::debug!(
                    "bluetooth: {} stays on the GATT data plane (accepted link; Linux-opens-CoC-to-peer is the capability-role follow-up)",
                    self.address
                );
                Ok(())
            }
            L2capPlan::None => Ok(()),
        }
    }

    fn into_data(self) -> (BluerSource, BluerSink) {
        let Self {
            reader,
            writer,
            address,
            socket,
            data,
            ..
        } = self;
        match socket {
            Some(socket) => (
                BluerSource::L2cap(Box::new(L2capSource {
                    socket: Some(socket.clone()),
                    deframer: StreamDeframer::new(),
                    peer: address,
                    _gatt_lifetime: L2capGattLifetime::Accepted {
                        _control_reader: reader,
                        _control_writer: writer,
                        _data: Box::new(data),
                    },
                })),
                BluerSink::L2cap(L2capSink { socket: Some(socket), peer: address }),
            ),
            None => {
                crate::diagnostic_log::debug!("bluetooth: {address} GATT data plane up");
                let (rx, tx) = match data {
                    ServerData::TwoChar { writer, reader } => {
                        let rx = match reader {
                            DataRead::Ready(reader) => GattRx::Reader(reader),
                            DataRead::Pending(pending) => GattRx::Pending(pending),
                        };
                        let tx = match writer {
                            DataWrite::Ready(writer) => GattTx::Writer(writer),
                            DataWrite::Pending(pending) => GattTx::Pending(pending),
                        };
                        (rx, tx)
                    }
                    ServerData::Columba => (GattRx::Reader(reader), GattTx::Writer(writer)),
                };
                (
                    BluerSource::Gatt(Box::new(GattSource {
                        rx,
                        reassembler: Reassembler::new(),
                        peer: address,
                    })),
                    BluerSink::Gatt(GattSink::new(tx, address)),
                )
            }
        }
    }
}

enum L2capGattLifetime {
    Dialed,
    Accepted {
        _control_reader: CharacteristicReader,
        _control_writer: CharacteristicWriter,
        _data: Box<ServerData>,
    },
}

pub struct L2capSource {
    socket: Option<Arc<SeqPacket>>,
    deframer: StreamDeframer<L2CAP_DEFRAMER_CAP>,
    peer: Address,
    _gatt_lifetime: L2capGattLifetime,
}

impl BleSource for L2capSource {
    type Error = BluerError;

    async fn recv_frame(&mut self, out: &mut [u8]) -> Result<usize, BluerError> {
        let Some(socket) = self.socket.clone() else {
            return Err(BluerError::NotUpgraded);
        };
        loop {
            if let Some(len) = next_l2cap_frame(&mut self.deframer, out)? {
                return Ok(len);
            }
            let mut scratch = [0u8; L2CAP_READ_BUF_LEN];
            let read = socket.recv(&mut scratch).await?;
            if read == 0 {
                return Err(BluerError::Closed);
            }
            absorb_sdu(&mut self.deframer, &scratch[..read])?;
        }
    }
}

pub struct L2capSink {
    socket: Option<Arc<SeqPacket>>,
    peer: Address,
}

impl BleSink for L2capSink {
    type Error = BluerError;

    async fn send_frame(&mut self, frame: &[u8]) -> Result<(), BluerError> {
        match &self.socket {
            Some(socket) => {
                let mut framed = [0u8; L2CAP_SDU_LEN];
                let n = encode_stream_frame(frame, &mut framed).ok_or(BluerError::FrameTooLarge)?;
                socket.send(&framed[..n]).await?;
                Ok(())
            }
            None => Err(BluerError::NotUpgraded),
        }
    }
}

pub enum BluerSource {
    L2cap(Box<L2capSource>),
    Gatt(Box<GattSource>),
}

impl BleSource for BluerSource {
    type Error = BluerError;

    async fn recv_frame(&mut self, out: &mut [u8]) -> Result<usize, BluerError> {
        let (peer, plane, result) = match self {
            BluerSource::L2cap(source) => (source.peer, "l2cap", source.recv_frame(out).await),
            BluerSource::Gatt(source) => (source.peer, "gatt", source.recv_frame(out).await),
        };
        if let Err(error) = &result {
            log_bluetooth(&link_closed_line(peer, plane, "recv", error));
        }
        result
    }
}

pub enum BluerSink {
    L2cap(L2capSink),
    Gatt(GattSink),
}

impl BleSink for BluerSink {
    type Error = BluerError;

    async fn send_frame(&mut self, frame: &[u8]) -> Result<(), BluerError> {
        let (peer, plane, result) = match self {
            BluerSink::L2cap(sink) => (sink.peer, "l2cap", sink.send_frame(frame).await),
            BluerSink::Gatt(sink) => (sink.peer, "gatt", sink.send_frame(frame).await),
        };
        if let Err(error) = &result {
            log_bluetooth(&link_closed_line(peer, plane, "send", error));
        }
        result
    }
}

enum GattRx {
    Notify(Pin<Box<dyn Stream<Item = Vec<u8>> + Send>>),
    Reader(CharacteristicReader),
    Pending(oneshot::Receiver<CharacteristicReader>),
}

enum GattTx {
    RemoteRequest(RemoteCharacteristic),
    RemoteCommand(RemoteCharacteristic),
    Writer(CharacteristicWriter),
    Pending(oneshot::Receiver<CharacteristicWriter>),
}

impl GattTx {
    fn remote(peer_protocol: PeerProtocol, characteristic: RemoteCharacteristic) -> Self {
        match peer_protocol {
            PeerProtocol::Native => Self::RemoteRequest(characteristic),
            PeerProtocol::Columba => Self::RemoteCommand(characteristic),
        }
    }
}

pub struct GattSource {
    rx: GattRx,
    reassembler: Reassembler<GATT_REASSEMBLY_CAP>,
    peer: Address,
}

impl BleSource for GattSource {
    type Error = BluerError;

    async fn recv_frame(&mut self, out: &mut [u8]) -> Result<usize, BluerError> {
        loop {
            let chunk = match &mut self.rx {
                GattRx::Notify(notify) => notify
                    .next()
                    .await
                    .ok_or(BluerError::GattNotificationsEnded)?,
                GattRx::Reader(reader) => {
                    let mut scratch = [0u8; BLE_HW_MTU];
                    let read = reader.read(&mut scratch).await?;
                    if read == 0 {
                        return Err(BluerError::GattWriteChannelEnded);
                    }
                    scratch[..read].to_vec()
                }
                GattRx::Pending(pending) => {
                    let reader = pending
                        .await
                        .map_err(|_| BluerError::GattDataReaderUnavailable)?;
                    self.rx = GattRx::Reader(reader);
                    continue;
                }
            };
            let Some(fragment) = Fragment::decode(&chunk) else {
                continue;
            };
            if let Some(frame) = self.reassembler.absorb(&fragment) {
                return prns_core::interfaces::bluetooth_auto::copy_received_frame(frame, out)
                    .map_err(|_| BluerError::FrameTooLarge);
            }
        }
    }
}

pub struct GattSink {
    tx: GattTx,
    peer: Address,
}

impl GattSink {
    fn new(tx: GattTx, peer: Address) -> Self {
        Self { tx, peer }
    }
}

impl BleSink for GattSink {
    type Error = BluerError;

    async fn send_frame(&mut self, frame: &[u8]) -> Result<(), BluerError> {
        let mut buf = [0u8; FRAGMENT_HEADER_LEN + GATT_FRAGMENT_PAYLOAD];
        for fragment in fragments_of(frame, GATT_FRAGMENT_PAYLOAD) {
            let n = fragment.encode(&mut buf).ok_or(BluerError::FrameTooLarge)?;
            loop {
                match &mut self.tx {
                    GattTx::RemoteRequest(remote) => {
                        remote.write_ext(&buf[..n], &acknowledged_write()).await?;
                    }
                    GattTx::RemoteCommand(remote) => {
                        remote.write(&buf[..n]).await?;
                    }
                    GattTx::Writer(writer) => {
                        writer.write_all(&buf[..n]).await?;
                        writer.flush().await?;
                    }
                    GattTx::Pending(pending) => {
                        let writer = pending
                            .await
                            .map_err(|_| BluerError::GattDataWriterUnavailable)?;
                        self.tx = GattTx::Writer(writer);
                        continue;
                    }
                }
                break;
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn l2cap_accept_failure_and_failed_rebind_both_schedule_another_attempt() {
        let state = AdapterState::<(), ()>::default();
        for part in [ControlPlane::Radio, ControlPlane::Gatt, ControlPlane::Advertising] {
            state.health.note(part, Ok(()));
        }
        let now = Instant::now();
        let retry = now + CONTROL_PLANE_RETRY_INTERVAL;
        assert_eq!(state.l2cap_retry_after(false, now), Some(retry));
        assert_eq!(state.health.snapshot().l2cap(), "retrying");
        assert!(state.health.ready());
        assert_eq!(state.l2cap_retry_after(false, retry), Some(retry + CONTROL_PLANE_RETRY_INTERVAL));
        assert_eq!(state.l2cap_retry_after(true, retry + CONTROL_PLANE_RETRY_INTERVAL), None);
        assert_eq!(state.health.snapshot().l2cap(), "ok");
        assert_eq!(state.health.failure_reason(), None);
    }

    #[test]
    fn flapping_capacity_requires_a_continuously_free_slot_and_pauses_a_down_advertisement() {
        let mut state = AdapterState { advertisement: Some(1), application: Some(2), ..Default::default() };
        let now = Instant::now();
        for byte in 0..BluerBackend::MAX_PEERS as u8 {
            assert!(state.peer_arrived(Address::new([byte; 6]), ServiceEvidence::OwnGatt));
        }
        let rejected = Address::new([0xff; 6]);
        assert!(!state.peer_arrived(rejected, ServiceEvidence::OwnGatt));
        assert!(!state.advertising_allowed(true, now));
        assert_eq!(state.pause_advertising(), Some(1));
        state.health.note(ControlPlane::Advertising, Err("advertisement was already down"));
        assert_eq!(state.pause_advertising(), None);
        assert_eq!(state.health.snapshot().advertising(), "paused");
        assert_eq!(state.health.failure_reason(), None);
        assert_eq!(state.application, Some(2));

        let flapping = Address::new([0; 6]);
        state.peer_left(flapping);
        assert!(!state.advertising_allowed(true, now));
        let before_hold = now + ADVERTISING_CAPACITY_HOLD - Duration::from_millis(1);
        assert!(!state.advertising_allowed(true, before_hold));
        assert!(state.peer_arrived(flapping, ServiceEvidence::OwnGatt));
        assert!(!state.advertising_allowed(true, before_hold));

        state.peer_left(flapping);
        let slot_freed = now + ADVERTISING_CAPACITY_HOLD;
        assert!(!state.advertising_allowed(true, slot_freed));
        assert_eq!(state.advertising_resume_at, Some(slot_freed + ADVERTISING_CAPACITY_HOLD));
        assert!(state.advertising_allowed(true, slot_freed + ADVERTISING_CAPACITY_HOLD));
        assert!(state.advertisement.is_none());
        state.advertisement_registered(3);
        assert_eq!(state.advertisement, Some(3));
        assert_eq!(state.health.snapshot().advertising(), "ok");
        assert_eq!(state.application, Some(2));
    }

    #[test]
    fn failed_own_power_on_backs_off_at_five_fifteen_thirty_and_sixty_seconds() {
        let health = BluerStatus::default();
        let mut radio = RadioState { requested: true, ..Default::default() };
        let mut now = Instant::now();
        for delay in [5, 15, 30, 60, 60] {
            radio.power_on_finished(&Err("rfkill"), now, &health);
            let retry = now + Duration::from_secs(delay);
            assert_eq!(radio.retry_at, Some(retry));
            assert!(!radio.retry_due(retry - Duration::from_millis(1)));
            assert!(radio.retry_due(retry));
            assert!(!health.ready());
            assert_eq!(health.failure_reason(), Some("Cache could not turn on Bluetooth; retrying"));
            now = retry;
        }
        radio.power_on_finished(&Ok::<_, &str>(()), now, &health);
        assert!(radio.powered);
        assert!(radio.retry_at.is_none());
        assert_eq!(radio.retry_step, 0);
    }

    #[test]
    fn external_power_off_never_retries_and_external_power_on_resumes_startup() {
        let health = BluerStatus::default();
        let mut radio = RadioState { requested: true, powered: true, ..Default::default() };
        let now = Instant::now();
        let timeout = Duration::from_secs(20);
        let started = now - Duration::from_secs(60);
        radio.power_changed(false, &health);
        assert!(!radio.powered);
        assert!(radio.retry_at.is_none());
        assert!(!radio.retry_due(now + Duration::from_secs(600)));
        assert_eq!(health.failure_reason(), Some("Bluetooth was turned off by the user or system"));
        assert!(!health.snapshot().startup_timed_out(started, timeout, now, 0));
        radio.power_changed(true, &health);
        assert!(radio.powered);
        assert!(!radio.retry_due(now + Duration::from_secs(600)));
        assert_eq!(health.failure_reason(), None);
        assert!(!health.snapshot().startup_timed_out(started, timeout, Instant::now(), 0));
        health.note(ControlPlane::Gatt, Ok(()));
        health.note(ControlPlane::Advertising, Ok(()));
        assert!(health.ready());
    }

    #[test]
    fn external_power_off_clears_a_pending_own_power_on_retry() {
        let health = BluerStatus::default();
        let mut radio = RadioState { requested: true, ..Default::default() };
        let now = Instant::now();
        radio.power_on_finished(&Err("rfkill"), now, &health);
        assert_eq!(radio.retry_at, Some(now + POWER_RETRY_DELAYS[0]));

        radio.power_changed(false, &health);
        let later = now + Duration::from_secs(POWER_RETRY_DELAYS[0].as_secs() + 1);
        assert!(radio.retry_at.is_none());
        assert_eq!(radio.retry_step, 0);
        assert!(!radio.retry_due(later), "an external power-off must cancel the scheduled attempt");
    }

    #[tokio::test(start_paused = true)]
    async fn gatt_registration_timeout_marks_gatt_for_recovery_and_schedules_a_retry() {
        let state = AdapterState::<(), ()>::default();
        state.health.note(ControlPlane::Discovery, Ok(()));
        let started = tokio::time::Instant::now();
        let mut registration = Box::pin(register_gatt_with_timeout(std::future::pending::<Result<(), _>>()));
        let error = poll_registration(Some(&mut registration)).await.expect_err("registration times out");
        assert_eq!(started.elapsed(), GATT_REGISTRATION_TIMEOUT);
        let now = Instant::now();
        assert_eq!(state.gatt_retry_after(error.log_recovery_reason(), now), now + CONTROL_PLANE_RETRY_INTERVAL);
        assert_eq!(state.health.failure_reason(), Some("BlueZ GATT registration timed out; retrying"));
        assert_eq!(state.health.snapshot().gatt(), "retrying");
        assert_eq!(state.health.snapshot().discovery(), "ok");
    }

    #[tokio::test]
    async fn capacity_disconnect_can_wait_while_the_loop_observes_another_event() {
        let address = Address::new([7; 6]);
        let mut tasks = tokio::task::JoinSet::new();
        let (finish, waiting) = oneshot::channel();
        spawn_capacity_disconnect(&mut tasks, address, async {
            waiting.await.expect("disconnect reply");
            Ok(())
        });
        let (event, mut observed) = oneshot::channel();
        event.send(Observed::AdapterPowered(false)).ok().expect("queued adapter event");
        tokio::select! {
            event = &mut observed => assert!(matches!(event, Ok(Observed::AdapterPowered(false)))),
            _ = tasks.join_next() => unreachable!("disconnect is still waiting for the reply"),
        }
        finish.send(()).expect("disconnect pending");
        assert_eq!(tasks.join_next().await.and_then(Result::ok), Some((address, Ok(()))));
    }

    #[tokio::test]
    async fn panicked_capacity_disconnect_clears_the_rejecting_address() {
        let address = Address::new([8; 6]);
        let mut rejecting = HashSet::from([address]);
        let mut tasks = tokio::task::JoinSet::new();
        spawn_capacity_disconnect(&mut tasks, address, async {
            panic!("simulated disconnect panic");
            #[allow(unreachable_code)]
            Ok(())
        });

        let result = tasks.join_next().await.expect("disconnect task result");
        capacity_disconnect_finished(&mut rejecting, result);
        assert!(!rejecting.contains(&address));
    }

    #[tokio::test]
    async fn dropping_the_event_poll_keeps_only_one_gatt_registration_in_flight() {
        use std::sync::atomic::{AtomicUsize, Ordering};

        struct Registration(Arc<AtomicUsize>);
        impl Drop for Registration {
            fn drop(&mut self) { self.0.fetch_sub(1, Ordering::SeqCst); }
        }

        let active = Arc::new(AtomicUsize::new(0));
        let started = active.clone();
        let (running, began) = oneshot::channel();
        let (reply, received) = oneshot::channel();
        let mut attempt = GattTask::spawn(register_gatt_with_timeout(async move {
            // BlueZ accepted the registration, but its reply has not reached the event loop.
            assert_eq!(started.fetch_add(1, Ordering::SeqCst), 0);
            let registration = Registration(started);
            running.send(()).expect("registration started");
            received.await.expect("registration reply");
            Ok(registration)
        }));
        began.await.expect("registration running");

        for _ in 0..2 {
            assert!(futures_util::poll!(Box::pin(poll_registration(Some(&mut attempt)))).is_pending());
            assert_eq!(active.load(Ordering::SeqCst), 1);
        }
        reply.send(()).expect("registration waiter");
        let registration = poll_registration(Some(&mut attempt)).await
            .expect("registration task joined").expect("registration succeeded");
        assert_eq!(active.load(Ordering::SeqCst), 1);
        drop(registration);
        assert_eq!(active.load(Ordering::SeqCst), 0);
    }

    #[tokio::test(start_paused = true)]
    async fn repeated_failed_and_timed_out_gatt_attempts_release_their_session() {
        use std::sync::atomic::{AtomicUsize, Ordering};

        struct FakeSession(Arc<AtomicUsize>);

        impl Drop for FakeSession {
            fn drop(&mut self) {
                self.0.fetch_sub(1, Ordering::SeqCst);
            }
        }

        let sessions = Arc::new(AtomicUsize::new(0));
        for timeout in [false, true, false, true, false, true] {
            let active = sessions.clone();
            let attempt = GattTask::spawn(register_gatt_with_timeout(async move {
                assert_eq!(active.fetch_add(1, Ordering::SeqCst), 0);
                let _session = FakeSession(active);
                if timeout {
                    std::future::pending::<Result<(), _>>().await
                } else {
                    Err(BluerError::Dbus(dbus::Error::new_failed("RegisterApplication failed")))
                }
            }));
            let error = attempt.await.expect("registration task joined").expect_err("registration failed");
            assert_eq!(matches!(error, GattRegistrationError::TimedOut), timeout);
            assert_eq!(sessions.load(Ordering::SeqCst), 0);
        }
    }

    #[tokio::test(start_paused = true)]
    async fn dropping_the_gatt_attempt_aborts_a_pending_registration() {
        let (running, began) = oneshot::channel();
        let (session, dropped) = oneshot::channel::<()>();
        let attempt = GattTask::spawn(register_gatt_with_timeout(async move {
            let _session = session;
            running.send(()).expect("registration started");
            std::future::pending::<Result<(), _>>().await
        }));
        began.await.expect("registration running");
        drop(attempt);
        let closed = tokio::time::timeout(Duration::from_secs(1), dropped)
            .await.expect("session dropped before the registration deadline");
        assert!(closed.is_err());
    }

    #[tokio::test]
    async fn small_receive_buffers_refuse_whole_frames_and_preserve_the_next_frame() {
        use prns_core::interfaces::bluetooth_auto::BLE_WIRE_FRAME_LEN;
        let mut values = Vec::new();
        for frame in [vec![1, 2, 3], vec![0x17; BLE_WIRE_FRAME_LEN]] {
            for fragment in fragments_of(&frame, GATT_FRAGMENT_PAYLOAD) {
                let mut value = vec![0; GATT_FRAGMENT_PAYLOAD];
                let length = fragment
                    .encode(&mut value)
                    .unwrap_or_else(|| unreachable!("fragment fits"));
                value.truncate(length);
                values.push(value);
            }
        }
        let mut source = GattSource {
            rx: GattRx::Notify(Box::pin(futures_util::stream::iter(values))),
            reassembler: Reassembler::new(),
            peer: Address::new([0x11; 6]),
        };
        let mut small = [0xA5; 2];
        assert!(matches!(
            source.recv_frame(&mut small).await,
            Err(BluerError::FrameTooLarge)
        ));
        assert_eq!(small, [0xA5; 2]);
        let mut wire = [0; BLE_WIRE_FRAME_LEN];
        assert!(matches!(
            source.recv_frame(&mut wire).await,
            Ok(BLE_WIRE_FRAME_LEN)
        ));
        assert_eq!(wire, [0x17; BLE_WIRE_FRAME_LEN]);
    }

    #[test]
    fn prns_name_and_role_marker_recover_a_missing_bluez_uuid() {
        let manufacturer_data = HashMap::from([(u16::MAX, vec![3, 0])]);

        assert!(identifies_prns_fallback(
            Some(PRNS_DEVICE_NAME),
            Some(&manufacturer_data)
        ));
        assert!(!identifies_prns_fallback(
            Some("Other"),
            Some(&manufacturer_data)
        ));
    }

    #[tokio::test]
    async fn discovery_and_peer_changes_keep_both_registrations_but_release_replaces_the_advertisement() {
        use std::sync::atomic::{AtomicUsize, Ordering};

        struct Registration(Arc<AtomicUsize>);
        impl Drop for Registration {
            fn drop(&mut self) { self.0.fetch_add(1, Ordering::SeqCst); }
        }

        let advertisement_drops = Arc::new(AtomicUsize::new(0));
        let gatt_drops = Arc::new(AtomicUsize::new(0));
        let mut state = AdapterState {
            advertisement: Some(Registration(advertisement_drops.clone())),
            application: Some(Registration(gatt_drops.clone())),
            ..Default::default()
        };
        let a = Address::new([1; 6]);
        let b = Address::new([2; 6]);
        for address in [a, b] {
            assert!(state.peer_arrived(address, ServiceEvidence::OwnGatt));
            state.connections.complete(address.0);
        }
        for part in [ControlPlane::Radio, ControlPlane::Gatt, ControlPlane::Advertising, ControlPlane::Discovery] {
            state.health.note(part, Ok(()));
        }
        state.discovery_interrupted();
        for _ in 0..10 {
            let status = state.health.snapshot();
            assert_eq!(status.discovery(), "retrying");
            assert_eq!(status.gatt(), "ok");
            assert_eq!(status.advertising(), "ok");
            assert!(state.connections.contains(a.0));
            assert!(state.connections.contains(b.0));
        }
        state.peer_left(a);
        assert!(!state.connections.contains(a.0));
        assert!(state.connections.contains(b.0));
        let expiring = Address::new([3; 6]);
        assert!(state.peer_arrived(expiring, ServiceEvidence::OwnGatt));
        assert!(state.connections.pending(expiring.0));
        state.peer_left(expiring);
        assert_eq!(advertisement_drops.load(Ordering::SeqCst), 0);
        assert_eq!(gatt_drops.load(Ordering::SeqCst), 0);

        let (release, mut released) = oneshot::channel();
        assert!(release.send(()).is_ok());
        let reason = next_advertisement_end(Some(&mut released)).await;
        assert_eq!(reason, "BlueZ released the advertisement");
        drop(state.advertisement_lost(reason));
        assert_eq!(advertisement_drops.load(Ordering::SeqCst), 1);
        assert_eq!(gatt_drops.load(Ordering::SeqCst), 0);
        assert_eq!(state.health.snapshot().gatt(), "ok");
        assert_eq!(state.health.snapshot().advertising(), "retrying");
        assert!(state.connections.contains(b.0));
        assert!(state.advertising_allowed(true, Instant::now()));
        state.advertisement_registered(Registration(advertisement_drops.clone()));
        assert!(state.health.ready());
        assert_eq!(state.health.snapshot().advertising(), "ok");
        assert_eq!(advertisement_drops.load(Ordering::SeqCst), 1);
        assert_eq!(gatt_drops.load(Ordering::SeqCst), 0);
    }

    #[test]
    fn an_older_link_generation_cannot_release_its_replacement() {
        let address = Address::new([0xAA; 6]);
        let mut links = ActiveLinkGenerations::new();
        links.activate(address);
        links.activate(address);

        assert!(matches!(
            links.close(address),
            LinkClosure::SupersededGeneration
        ));
        assert!(links.contains(address));
        assert!(matches!(
            links.close(address),
            LinkClosure::LastActiveGeneration
        ));
        assert!(!links.contains(address));
        assert!(matches!(links.close(address), LinkClosure::Untracked));
    }

    /// Records every BlueZ call a dial makes. There is deliberately no method
    /// for RemoveDevice: the dial path cannot call it.
    struct FakeDial {
        device_exists: bool,
        connect_device_available: bool,
        calls: Vec<&'static str>,
        fail_connect: bool,
    }

    impl FakeDial {
        fn new(device_exists: bool, connect_device_available: bool) -> Self {
            Self { device_exists, connect_device_available, calls: Vec::new(), fail_connect: false }
        }
    }

    impl DialSteps for FakeDial {
        type Handle = &'static str;
        async fn device_exists(&mut self) -> bool {
            self.calls.push("device_exists");
            self.device_exists
        }
        async fn adapter_has_connect_device(&mut self) -> bool {
            self.calls.push("introspect ConnectDevice");
            self.connect_device_available
        }
        async fn device_connect(&mut self) -> Result<&'static str, BluerError> {
            self.calls.push("Device1.Connect");
            if self.fail_connect { Err(BluerError::DialTimeout) } else { Ok("device1") }
        }
        async fn adapter_connect_device(&mut self) -> Result<&'static str, BluerError> {
            self.calls.push("Adapter1.ConnectDevice");
            Ok("adapter")
        }
    }

    #[tokio::test]
    async fn dialing_uses_device1_connect_when_the_object_exists_and_never_removes_it() {
        let mut dial = FakeDial::new(true, true);
        assert_eq!(establish_connection(&mut dial).await.unwrap(), "device1");
        assert_eq!(dial.calls, ["device_exists", "Device1.Connect"]);
        assert!(!dial.calls.iter().any(|call| call.contains("Remove") || call.contains("ConnectDevice")));
    }

    #[tokio::test]
    async fn a_device1_connect_error_is_returned_without_trying_connect_device() {
        let mut dial = FakeDial::new(true, true);
        dial.fail_connect = true;
        assert!(matches!(establish_connection(&mut dial).await, Err(BluerError::DialTimeout)));
        assert_eq!(dial.calls, ["device_exists", "Device1.Connect"]);
    }

    #[tokio::test]
    async fn connect_device_is_a_fallback_only_when_the_device_is_missing_and_it_is_introspected() {
        let mut dial = FakeDial::new(false, true);
        assert_eq!(establish_connection(&mut dial).await.unwrap(), "adapter");
        assert_eq!(dial.calls, ["device_exists", "introspect ConnectDevice", "Adapter1.ConnectDevice"]);
    }

    #[tokio::test]
    async fn a_missing_device_without_connect_device_is_a_clear_error() {
        let mut dial = FakeDial::new(false, false);
        let error = establish_connection(&mut dial).await.unwrap_err();
        assert!(matches!(error, BluerError::DeviceNotDiscovered));
        assert_eq!(describe_dial_error(&error), "device not discovered; ConnectDevice unavailable");
        assert_eq!(dial.calls, ["device_exists", "introspect ConnectDevice"]);
    }

    #[test]
    fn dial_failures_name_the_target_and_the_error() {
        let target = Address::new([0x5B, 0x94, 0x71, 0x61, 0xE6, 0xD3]);
        let line = dial_failure_line(target, &BluerError::DialTimeout, Duration::from_secs(15));
        assert_eq!(line, "dial failed target=5B:94:71:61:E6:D3 error=DialTimeout retry_in=15s");
        let bluez = BluerError::Bluez(bluer::Error {
            kind: bluer::ErrorKind::Failed,
            message: "le-connection-abort-by-local".into(),
        });
        let line = dial_failure_line(target, &bluez, Duration::from_secs(5));
        assert!(line.contains("le-connection-abort-by-local") && line.contains("5B:94:71:61:E6:D3"));
    }

    #[test]
    fn resweep_schedule_retains_its_deadline_until_restarted() {
        let now = Instant::now();
        let mut schedule = ResweepSchedule::new(now);
        let first_deadline = schedule.due_at;

        assert_eq!(schedule.due_at, first_deadline);

        schedule.restart(first_deadline);

        assert_eq!(schedule.due_at, first_deadline + RESWEEP_INTERVAL);
    }

    #[test]
    fn gatt_channels_one_is_safe() {
        assert_eq!(
            gatt_channels_setting_from_str("[GATT]\nChannels = 1\n"),
            Some(EattRisk::Safe)
        );
    }

    #[test]
    fn any_gatt_channels_above_one_is_risky() {
        assert_eq!(
            gatt_channels_setting_from_str("[GATT]\nChannels = 3\n"),
            Some(EattRisk::Risky)
        );
    }

    #[test]
    fn duplicate_gatt_section_with_stale_high_channels_is_risky() {
        assert_eq!(
            gatt_channels_setting_from_str("[GATT]\nChannels = 3\n\n[GATT]\nChannels = 1\n"),
            Some(EattRisk::Risky)
        );
    }

    #[test]
    fn native_gatt_uses_remote_acknowledgements() {
        assert_eq!(acknowledged_write().op_type, WriteOp::Request);
    }

    #[test]
    fn half_open_gatt_state_expires_on_monotonic_time() {
        let opened_at = Instant::now();
        let pending = PendingHalves {
            opened_at,
            reader: None,
            writer: None,
        };

        assert!(!pending.expired(opened_at + GATT_HALF_OPEN_TIMEOUT - Duration::from_nanos(1)));
        assert!(pending.expired(opened_at + GATT_HALF_OPEN_TIMEOUT));
    }

    #[test]
    fn half_open_gatt_admission_is_bounded_by_peer_capacity() {
        let mut entries = HashMap::new();
        for byte in 0..BluerBackend::MAX_PEERS {
            entries.insert(Address::new([byte as u8; 6]), ());
        }

        assert!(can_admit_address(&entries, Address::new([0; 6])));
        assert!(!can_admit_address(&entries, Address::new([0xff; 6])));
    }

    #[tokio::test]
    async fn pending_data_reader_survives_a_cancelled_receive() {
        let (sender, receiver) = oneshot::channel::<CharacteristicReader>();
        let mut source = GattSource {
            rx: GattRx::Pending(receiver),
            reassembler: Reassembler::new(),
            peer: Address::new([0x11; 6]),
        };
        let mut out = [0u8; BLE_HW_MTU];

        {
            let mut receive = Box::pin(source.recv_frame(&mut out));
            assert!(matches!(
                futures_util::poll!(&mut receive),
                std::task::Poll::Pending
            ));
        }

        drop(sender);
        assert!(matches!(
            source.recv_frame(&mut out).await,
            Err(BluerError::GattDataReaderUnavailable)
        ));
    }

    #[tokio::test]
    async fn pending_data_writer_survives_a_cancelled_send() {
        let (sender, receiver) = oneshot::channel::<CharacteristicWriter>();
        let mut sink = GattSink {
            tx: GattTx::Pending(receiver),
            peer: Address::new([0x11; 6]),
        };

        {
            let mut send = Box::pin(sink.send_frame(&[0xAA]));
            assert!(matches!(
                futures_util::poll!(&mut send),
                std::task::Poll::Pending
            ));
        }

        drop(sender);
        assert!(matches!(
            sink.send_frame(&[0xAA]).await,
            Err(BluerError::GattDataWriterUnavailable)
        ));
    }

    #[test]
    fn the_accept_router_delivers_each_socket_to_its_own_address() {
        let mut router = AcceptRouter::<u32>::new();
        let a = Address::new([0xAA; 6]);
        let b = Address::new([0xBB; 6]);
        let mut rx_a = router.register(a);
        let mut rx_b = router.register(b);

        assert!(router.deliver(b, 0xB).is_ok());
        assert_eq!(rx_b.try_recv(), Ok(0xB));
        assert_eq!(rx_a.try_recv(), Err(oneshot::error::TryRecvError::Empty));

        assert!(router.deliver(a, 0xA).is_ok());
        assert_eq!(rx_a.try_recv(), Ok(0xA));
    }

    #[test]
    fn the_accept_router_returns_an_unclaimed_socket_for_the_caller_to_drop() {
        let mut router = AcceptRouter::<u32>::new();
        let stranger = Address::new([0xCC; 6]);
        assert_eq!(router.deliver(stranger, 0xC), Err(0xC));
    }

    #[test]
    fn a_cancelled_registration_no_longer_receives() {
        let mut router = AcceptRouter::<u32>::new();
        let a = Address::new([0xAA; 6]);
        let _rx_a = router.register(a);
        router.cancel(&a);
        assert_eq!(router.deliver(a, 0xA), Err(0xA));
    }

    #[tokio::test]
    async fn independent_accept_delivery_unblocks_a_waiting_upgrade() {
        let address = Address::new([0xAA; 6]);
        let mut router = AcceptRouter::<u32>::new();
        let receiver = router.register(address);
        let router = Arc::new(std::sync::Mutex::new(router));
        let delivery_router = Arc::clone(&router);
        let delivery = tokio::spawn(async move {
            tokio::task::yield_now().await;
            match delivery_router.lock() {
                Ok(mut router) => router.deliver(address, 0xA).is_ok(),
                Err(_) => false,
            }
        });

        let received = tokio::time::timeout(Duration::from_secs(1), receiver).await;
        assert!(matches!(received, Ok(Ok(0xA))));
        assert!(matches!(delivery.await, Ok(true)));
    }

    /// One wire frame: the 2-byte length prefix and `len` payload bytes of `fill`.
    fn stream_frame(len: usize, fill: u8) -> Vec<u8> {
        let payload = vec![fill; len];
        let mut wire = vec![0u8; STREAM_FRAME_PREFIX_LEN + len];
        let n = encode_stream_frame(&payload, &mut wire).expect("frame fits");
        wire.truncate(n);
        wire
    }

    fn assert_frame<const N: usize>(deframer: &mut StreamDeframer<N>, len: usize, fill: u8) {
        let mut out = [0u8; BLE_WIRE_FRAME_LEN];
        let got = next_l2cap_frame(deframer, &mut out).expect("valid frame").expect("a whole frame");
        assert_eq!(got, len);
        assert!(out[..got].iter().all(|byte| *byte == fill));
    }

    fn assert_no_frame<const N: usize>(deframer: &mut StreamDeframer<N>) {
        let mut out = [0u8; BLE_WIRE_FRAME_LEN];
        assert!(matches!(next_l2cap_frame(deframer, &mut out), Ok(None)));
    }

    fn two_frames_in_two_sdus(first_sdu: usize) {
        let mut wire = stream_frame(483, 0x01);
        wire.extend(stream_frame(483, 0x02));
        assert_eq!(wire.len(), 970);
        let mut deframer = StreamDeframer::<L2CAP_DEFRAMER_CAP>::new();
        absorb_sdu(&mut deframer, &wire[..first_sdu]).expect("first SDU fits");
        assert_frame(&mut deframer, 483, 0x01);
        assert_no_frame(&mut deframer);
        absorb_sdu(&mut deframer, &wire[first_sdu..]).expect("second SDU fits");
        assert_frame(&mut deframer, 483, 0x02);
        assert_no_frame(&mut deframer);
    }

    #[test]
    fn l2cap_receive_sizes_are_one_frame_and_one_default_sdu() {
        assert_eq!(L2CAP_RECV_MTU, 502);
        assert_eq!(L2CAP_RECV_MTU as usize, L2CAP_SDU_LEN);
        assert_eq!(L2CAP_READ_BUF_LEN, 673);
        assert_eq!(L2CAP_DEFRAMER_CAP, 1238);
    }

    #[test]
    fn a_packed_672_byte_inbound_sdu_yields_both_frames() {
        let mut sdu = stream_frame(334, 0x01);
        sdu.extend(stream_frame(334, 0x02));
        assert_eq!(sdu.len(), 672);
        let mut deframer = StreamDeframer::<L2CAP_DEFRAMER_CAP>::new();
        absorb_sdu(&mut deframer, &sdu).expect("a 672-byte SDU is accepted");
        assert_frame(&mut deframer, 334, 0x01);
        assert_frame(&mut deframer, 334, 0x02);
        assert_no_frame(&mut deframer);
    }

    #[test]
    fn two_frames_split_as_672_then_298_rejoin() {
        two_frames_in_two_sdus(672);
    }

    #[test]
    fn two_frames_split_at_502_rejoin() {
        two_frames_in_two_sdus(502);
    }

    #[test]
    fn the_longest_partial_frame_plus_a_full_sdu_fits() {
        let longest = stream_frame(BLE_WIRE_FRAME_LEN, 0x03);
        let mut deframer = StreamDeframer::<L2CAP_DEFRAMER_CAP>::new();
        absorb_sdu(&mut deframer, &longest[..565]).expect("partial frame fits");
        assert_no_frame(&mut deframer);
        absorb_sdu(&mut deframer, &[0u8; L2CAP_KERNEL_DEFAULT_MTU]).expect("a full SDU still fits");
    }

    #[test]
    fn an_sdu_that_fills_the_read_buffer_is_oversize() {
        let mut deframer = StreamDeframer::<L2CAP_DEFRAMER_CAP>::new();
        assert!(matches!(
            absorb_sdu(&mut deframer, &[0u8; L2CAP_READ_BUF_LEN]),
            Err(BluerError::SduOversize { received: 673, limit: 672 })
        ));
        assert_no_frame(&mut deframer);
    }

    #[test]
    fn a_full_deframer_reports_overflow_by_name() {
        let mut deframer = StreamDeframer::<16>::new();
        absorb_sdu(&mut deframer, &[0u8; 10]).expect("10 bytes fit");
        assert!(matches!(
            absorb_sdu(&mut deframer, &[0u8; 10]),
            Err(BluerError::DeframerOverflow { incoming: 10, capacity: 16 })
        ));
    }

    #[test]
    fn an_impossible_declared_length_is_named() {
        let mut deframer = StreamDeframer::<L2CAP_DEFRAMER_CAP>::new();
        absorb_sdu(&mut deframer, &[0xFF, 0xFF]).expect("prefix fits");
        let mut out = [0u8; BLE_WIRE_FRAME_LEN];
        assert!(matches!(
            next_l2cap_frame(&mut deframer, &mut out),
            Err(BluerError::FrameLengthInvalid { length: 65535, capacity: 564 })
        ));
    }

    #[test]
    fn the_link_closed_line_names_peer_plane_side_and_error() {
        let peer = Address::new([1, 2, 3, 4, 5, 6]);
        let error = BluerError::SduOversize { received: 673, limit: 672 };
        assert_eq!(
            link_closed_line(peer, "l2cap", "recv", &error),
            "link closed peer=01:02:03:04:05:06 plane=l2cap side=recv error=SduOversize { received: 673, limit: 672 }"
        );
    }

    #[test]
    fn the_l2cap_lines_have_their_exact_text() {
        let peer = Address::new([0x7A, 0x11, 0x22, 0x33, 0x44, 0x55]);
        assert_eq!(
            l2cap_link_up_line(peer, "accept", Some(502), Some(65535)),
            "l2cap link up peer=7A:11:22:33:44:55 side=accept recv_mtu=502 send_mtu=65535"
        );
        assert_eq!(
            l2cap_link_up_line(peer, "dial", None, None),
            "l2cap link up peer=7A:11:22:33:44:55 side=dial recv_mtu=unknown send_mtu=unknown"
        );
        assert_eq!(
            l2cap_recv_mtu_not_applied_line("listen", Some(672), None),
            "l2cap recv mtu not applied side=listen wanted=502 actual=672 error=none"
        );
        let refused = std::io::Error::other("refused");
        assert_eq!(
            l2cap_recv_mtu_not_applied_line("dial", None, Some(&refused)),
            "l2cap recv mtu not applied side=dial wanted=502 actual=unknown error=Custom { kind: Other, error: \"refused\" }"
        );
        assert_eq!(
            l2cap_upgrade_failed_line(peer, "dial", &BluerError::L2capTimeout),
            "l2cap upgrade failed peer=7A:11:22:33:44:55 side=dial error=L2capTimeout fallback=gatt"
        );
    }

    #[test]
    fn the_adapter_chosen_line_lists_candidates_in_bluez_order() {
        use bluez::{AdapterCandidate, AdapterChoiceReason, AdapterPower};
        let candidates = [
            AdapterCandidate { name: "hci2".into(), address: "00:E0:43:61:95:58".into(), power: AdapterPower::On },
            AdapterCandidate { name: "hci0".into(), address: "D0:57:7E:86:C8:91".into(), power: AdapterPower::On },
        ];
        assert_eq!(
            adapter_chosen_line(&candidates, 0, AdapterChoiceReason::BluezDefault),
            "adapter chosen name=hci2 address=00:E0:43:61:95:58 power=on bluez_default=yes candidates=hci2:on,hci0:on reason=bluez-default"
        );
        assert_eq!(no_adapter_line(), "no bluetooth adapter reason=bluez-lists-none");
        assert_eq!(
            adapter_session_ended_line("hci2", "Bluetooth adapter removed"),
            "adapter session ended name=hci2 reason=Bluetooth adapter removed"
        );
    }
}
