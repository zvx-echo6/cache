//! Reticulum for Cache (1.2 spike, not shipped): one Reticulum node per device, on Prns.
//!
//! - **Identity.** A device's Reticulum identity is derived from its device secret key, so there is nothing new to keep or back
//!   up, and reinstalling with the same key gives the same Reticulum address.
//! - **Empty announces.** A device's announce carries no app data: no name and no signature (owner, 2026-11-22). Each linked
//!   device is stored with its Reticulum destination; hearing an announce only marks that destination reachable, and on what.
//! - **The hello.** The device key's signature moved from the announce into the first message inside a link: right after it
//!   identifies, the opener sends `/cache/hello` with its device key and a signature over its Reticulum identity. Nothing
//!   else is answered on a link until a hello from a linked device has checked out.
//! - **Requests.** Cache's requests (pairing, the index, secrets) are Reticulum link requests on paths the caller names.
//!   A request is answered only on a hello-verified link, except on the paths the caller marks as open (pairing).
//! - **Notify.** "Something changed" goes over the link's Channel, which is acknowledged and ordered. Raw link packets are
//!   never used: they are not proven by the side that opened a link and are not retried (trial R1).

use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{anyhow, bail, Context, Result};
use cache_store::keys::{PublicKey, SecretKey, Signature};
use personal_rns::engine::LinkClosedReason;
use personal_rns::interfaces::{ConnectionState, IfacContext, IfacSize, InterfaceId};
use announce_policy::{Carrier, ReadyInterface, Schedule};
pub mod announce_policy;
use personal_rns::identity::IdentityHash;
use personal_rns::identity::{PrivateIdentityMaterial, PublicIdentityMaterial};
use personal_rns::prelude::*;
/// The wiping string an [`EntryPoint`]'s passphrase is held in.
pub use personal_rns::prelude::Zeroizing;
use personal_rns::wifi_auto::AutoWifiStatus;
use personal_rns::routing::links::channel::MessageType;
use personal_rns::routing::links::LinkId;
use personal_rns::routing::request_handlers::{RequestPathHash, RequestPolicy};
use tokio::sync::mpsc;
#[cfg(feature="diagnostics")]
use tracing::Instrument as _;

pub use personal_rns::prelude::DestinationHash;

pub mod blobs;
pub mod circles;
pub use circles::{CircleId, CircleSet, NearbyState};
// cache: group-only-links (step 3). Wi-Fi discovery groups, one per circle.
pub mod wifi_groups;
#[cfg(feature="internal-acceptance")]
pub mod internal_fault;
#[cfg(feature="diagnostics")]
mod request_diagnostics;
#[cfg(feature = "bluetooth")]
pub mod bluetooth;
#[cfg(feature = "rnode")]
pub mod rnode;
#[cfg(feature = "rnode")]
pub mod standin;
pub mod lxmf;
pub mod pair_core;
pub mod speed;
pub mod nearby;
pub mod route_store;
mod link_supervisor;
pub use nearby::{InviteInfo, InviteReady, NearbyDevice, PairPageMode, PairSelf, PairStatus};
pub use speed::{set_device_bluetooth_audio, Speed, Speeds};

/// Cache's Reticulum destination name: `cache.sync.v1`.
/// A checked send ([`RnsNode::request_checked`], [`RnsNode::request_member_checked`], [`RnsNode::send_lxmf_checked`]) whose content
/// was no longer due when it would have gone out: nothing was sent.
pub const NOT_DUE: &str = "not sent: no longer due";
pub const APP_NAME: &str = "cache";
pub const ASPECTS: &[&str] = &["sync", "v1"];
/// LXMF's delivery destination name (`lxmf.delivery`), registered on the device's identity next to `cache.sync.v1`.
pub const LXMF_APP_NAME: &str = "lxmf";
pub const LXMF_ASPECTS: &[&str] = &["delivery"];
/// The Channel message type for notifications (below 0xf000, which RNS reserves).
pub const NOTIFY_TYPE: MessageType = MessageType(0x0C01);

const IDENTITY_CONTEXT: &str =
    "cache_rns 2026-11-14 reticulum identity from the iroh device key v1";
const VOUCH_PREFIX: &[u8] = b"cache_rns vouch v2: hello on a link, signed over the Reticulum identity";
/// The always-open path for the first message on a link ([`hello`]).
pub const HELLO_PATH: &str = "/cache/hello";

/// The error [`RnsNode::request_member`] gives when a link to the other device came up (it is on) but the device did not answer the
/// hello as one that lists this device as a member: it refused, or said nothing (a device answers no one it does not list).
#[derive(Debug)]
pub struct Unlisted;

impl std::fmt::Display for Unlisted {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("the other device does not list this device as a member")
    }
}

impl std::error::Error for Unlisted {}

#[derive(Debug)]
struct NoResponse(String);

impl std::fmt::Display for NoResponse {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for NoResponse {}

/// Distinguish a Reticulum timeout from transport, decoding and remote handler errors.
pub fn is_no_response(error: &anyhow::Error) -> bool {
    error.is::<NoResponse>() || error.is::<ContactDeadline>()
}

fn response_error(error: SendError<personal_rns::engine::SendRequestFailure>) -> anyhow::Error {
    let text = format!("the request failed: {error:?}");
    if matches!(error, SendError::Failed(personal_rns::engine::SendRequestFailure::Timeout)) {
        NoResponse(text).into()
    } else {
        anyhow!(text)
    }
}

/// What a device answers to the hello of a device it used to be linked with and is not linked with now.
pub const NOT_LINKED: &[u8] = b"not linked";
/// This peer was unlinked but still has authenticated group access. Linked requests see the unlink;
/// member requests proceed under the current roster or recovery-only policy.
const GROUP_ONLY: &[u8] = b"group only";

/// The text of the error a request fails with when the hello was answered [`NOT_LINKED`]: the caller looks for it
/// (see [`is_not_linked`]).
const NOT_LINKED_ERROR: &str = "the other device says this device is not linked";

/// Whether `e` is the failure of a hello the other device answered "not linked".
pub fn is_not_linked(e: &anyhow::Error) -> bool {
    e.chain().any(|c| c.to_string() == NOT_LINKED_ERROR)
}
const PATH_EVERY: Duration = Duration::from_secs(5);
/// While connected, an entry point is announced on once every this long (and once when it connects), so a path survives an rnsd restart.
pub const ENTRY_ANNOUNCE_EVERY: Duration = Duration::from_secs(6 * 60 * 60);
/// An entry point that is not connected for this long is [`EntryState::NotAnswering`].
pub const NOT_ANSWERING_AFTER: Duration = Duration::from_secs(20);
/// At least this long between two re-announces made because an interface dropped (node-wide), so a flapping interface cannot spam
/// anyone's rnsd.
pub const DROP_REANNOUNCE_GAP: Duration = Duration::from_secs(30);
/// How often entry points are looked at.
const ENTRY_POLL: Duration = Duration::from_secs(1);
/// Legacy short-gap fixture value; production recovery no longer infers failure from announce silence.
pub const REACHABLE_GAP: Duration = Duration::from_secs(95);

/// The 64-byte Reticulum identity secret (X25519 then Ed25519, RNS's layout) for a device's key.
pub fn identity_secret_for(device: &SecretKey) -> [u8; 64] {
    let mut out = [0u8; 64];
    blake3::Hasher::new_derive_key(IDENTITY_CONTEXT)
        .update(&device.to_bytes())
        .finalize_xof()
        .fill(&mut out);
    out
}

/// The 64-byte Reticulum identity secret of this device's transport node (a relay), as native Reticulum keeps one apart from the
/// identities of its destinations. Stable for a device and different from [`identity_secret_for`].
pub fn transport_identity_for(device: &SecretKey) -> [u8; 64] {
    let mut out = [0u8; 64];
    blake3::Hasher::new_derive_key("cache_rns transport identity v1")
        .update(&device.to_bytes())
        .finalize_xof()
        .fill(&mut out);
    out
}

fn vouch_message(identity: &IdentityHash) -> Vec<u8> {
    let mut m = VOUCH_PREFIX.to_vec();
    m.extend_from_slice(identity.as_bytes());
    m
}

/// The device key's signature over the Reticulum identity a link proved (the hello's proof).
pub fn vouch(device: &SecretKey, identity: &IdentityHash) -> [u8; 64] {
    device.sign(&vouch_message(identity)).to_bytes()
}

/// Whether `sig` is `peer`'s vouch for `identity`.
pub fn check_vouch(peer: &PublicKey, identity: &IdentityHash, sig: &[u8]) -> bool {
    let Ok(bytes) = <[u8; 64]>::try_from(sig) else {
        return false;
    };
    peer.verify(&vouch_message(identity), &Signature::from_bytes(&bytes))
        .is_ok()
}

const DEST_VOUCH_PREFIX: &[u8] = b"cache_rns vouch v2: link, signed over the Reticulum destination";

fn dest_vouch_message(destination: &DestinationHash) -> Vec<u8> {
    let mut m = DEST_VOUCH_PREFIX.to_vec();
    m.extend_from_slice(destination.as_bytes());
    m
}

/// The device key's signature over its Reticulum destination: what a link code, a pairing and an index carry, so a device
/// that knows only the destination (not the secret behind it) can check that the destination is the device's own. A
/// destination is a hash of the identity, so this binds the device key to the identity the same way [`vouch`] does.
pub fn vouch_destination(device: &SecretKey, destination: &DestinationHash) -> [u8; 64] {
    device.sign(&dest_vouch_message(destination)).to_bytes()
}

/// Whether `sig` is `peer`'s vouch for `destination` ([`vouch_destination`]).
pub fn check_vouch_destination(peer: &PublicKey, destination: &DestinationHash, sig: &[u8]) -> bool {
    let Ok(bytes) = <[u8; 64]>::try_from(sig) else {
        return false;
    };
    peer.verify(&dest_vouch_message(destination), &Signature::from_bytes(&bytes))
        .is_ok()
}

/// A destination as 32 lowercase hex characters (what sync.json and link codes hold).
pub fn dest_hex(d: &DestinationHash) -> String {
    d.as_bytes().iter().map(|b| format!("{b:02x}")).collect()
}

/// The destination of 32 hex characters (either case), if it is one.
pub fn dest_from_hex(s: &str) -> Option<DestinationHash> {
    if s.len() != 32 || !s.is_ascii() {
        return None;
    }
    let mut out = [0u8; 16];
    for (i, b) in out.iter_mut().enumerate() {
        *b = u8::from_str_radix(&s[2 * i..2 * i + 2], 16).ok()?;
    }
    Some(DestinationHash::new(out))
}

/// The hello body: the device's public key then its vouch (32 + 64 bytes).
fn hello_body(device: &SecretKey, identity: &IdentityHash) -> Vec<u8> {
    let mut b = device.public().as_bytes().to_vec();
    b.extend_from_slice(&vouch(device, identity));
    b
}

fn parse_hello(body: &[u8]) -> Option<(PublicKey, [u8; 64])> {
    if body.len() != 96 {
        return None;
    }
    let key = PublicKey::from_bytes(<&[u8; 32]>::try_from(&body[..32]).ok()?).ok()?;
    let sig = <[u8; 64]>::try_from(&body[32..]).ok()?;
    Some((key, sig))
}

/// The Reticulum identity hash of a device (derived from its device key).
pub fn identity_hash_for(device: &SecretKey) -> IdentityHash {
    personal_rns::identity::PrivateIdentityMaterial::from_bytes(identity_secret_for(device))
        .identity_hash()
}

/// The public Reticulum identity of a device (X25519 then Ed25519 public keys, 64 bytes): what a group roster holds for it.
pub fn rid_for(device: &SecretKey) -> Rid {
    *personal_rns::identity::PrivateIdentityMaterial::from_bytes(identity_secret_for(device)).public().as_bytes()
}

/// The `cache.sync.v1` destination of the device whose public identity is `rid` (what a linked device stores for it).
pub fn destination_of_rid(rid: &Rid) -> Result<DestinationHash> {
    let identity_hash = PublicIdentityMaterial::from_bytes(*rid).identity_hash();
    personal_rns::routing::announce::derive_single_destination_hash(&identity_hash, APP_NAME, ASPECTS).map_err(|e| anyhow!("bad destination name: {e:?}"))
}

/// The Reticulum destination of a device (what its linked devices store, and what a link code carries).
pub fn destination_for(device: &SecretKey) -> Result<DestinationHash> {
    let d = PreConfiguredDestination::Single {
        resource_strategy: ResourceStrategy::AcceptNone,
        maximum_request_bytes: Default::default(),
        app_name: APP_NAME,
        aspects: ASPECTS,
        identity: Zeroizing::new(identity_secret_for(device)),
        announce_app_data: b"",
        proof: ProofStrategy::ProveAll,
        link_requests: LinkRequestPolicy::AcceptAll,
        ratchet: RatchetPolicy::NoRatchets,
        request_endpoints: ServeMyRequestEndpoints::No,
    };
    d.destination_hash()
        .map_err(|e| anyhow!("bad destination name: {e:?}"))
}

/// How a heard announce reached us.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Via {
    /// Over Wi-Fi/LAN discovery (auto Wi-Fi, or one of its peers).
    Wifi,
    /// A directly attached Bluetooth peer, not an internet entry point or a Wi-Fi interface.
    Bluetooth,
    /// Through the entry point (an rnsd the person entered) with this id ([`EntryPoint::id`]).
    Entry(String),
    /// Over anything else (TCP, hubs, radio).
    Other,
}

/// An entry point: an rnsd the person entered (an address and port, and for a private one its IFAC network name and passphrase).
/// Cache connects to it as a TCP client, never relays for others (its interface is a non-transport one: nothing that arrives on it is
/// passed on and nothing of anyone else's is sent out on it, whatever [`Config::transport`] says), and announces on it only when it connects.
#[derive(Clone)]
pub struct EntryPoint {
    /// The entry's own id (16 random bytes in hex, made by whoever stores the list); the key every change is matched by.
    pub id: String,
    pub host: String,
    pub port: u16,
    /// The IFAC network name. `None` or empty is no name.
    pub network_name: Option<String>,
    /// The IFAC passphrase. `None` or empty is no passphrase. Wiped when dropped.
    pub passphrase: Option<Zeroizing<String>>,
    /// Switched on. Off keeps the settings but is not connected.
    pub on: bool,
}

impl std::fmt::Debug for EntryPoint {
    // Never the passphrase (this is what a log line or a failed assert would print).
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("EntryPoint")
            .field("id", &self.id)
            .field("host", &self.host)
            .field("port", &self.port)
            .field("network_name", &self.network_name)
            .field("has_passphrase", &self.passphrase.as_ref().is_some_and(|p| !p.is_empty()))
            .field("on", &self.on)
            .finish()
    }
}

/// Where an entry point stands ([`RnsNode::entry_status`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EntryState {
    /// Switched off (the settings are kept).
    Off,
    /// Not connected yet, or lost for less than [`NOT_ANSWERING_AFTER`].
    Connecting,
    /// Connected and at least one valid frame has arrived on it.
    Connected,
    /// Reconnecting, failed or disconnected for more than [`NOT_ANSWERING_AFTER`].
    NotAnswering,
    // There is no "network name or passphrase doesn't match" state. It returns only with an upstream Prns counter of inbound IFAC
    // failures per interface (the plan, decision 2, option A). Inferring it from bytes with no valid frame fired for the right
    // passphrase on a quiet rnsd (it echoes a frame back), so it was dropped (2026-11-25).
    /// Connected, but no valid frame has arrived yet: a quiet rnsd, or one that answers a wrong passphrase with silence or noise.
    /// Cache cannot tell which.
    NothingHeard,
}

/// One network attachment.
#[derive(Debug, Clone)]
pub enum Iface {
    /// Accept TCP connections on this address (a hub, or a fixed-address peer).
    TcpListen(String),
    /// Connect to a TCP listener at this address.
    TcpConnect(String),
    /// Wi-Fi/LAN auto-discovery (Prns's `AutoWifi`): finds other devices on the local network with no address typed.
    /// Which discovery group it uses is [`Config::wifi_group`].
    WifiAuto,
    /// An entry point the person entered (an rnsd). Attached at start like any other; the list can change later with
    /// [`RnsNode::set_entry_points`], which never restarts the node.
    Entry(EntryPoint),
    /// Tests only: a TCP listener that relays for others the way a Wi-Fi or Bluetooth carrier does between circle members.
    /// [`Iface::TcpListen`] is a hub and never relays (cache: group-only-links, step 4), and loopback Wi-Fi cannot make a chain.
    #[cfg(feature = "test-hooks")]
    TestRelayListen(String),
    /// Tests only: the connecting end of [`Iface::TestRelayListen`].
    #[cfg(feature = "test-hooks")]
    TestRelayConnect(String),
    #[cfg(feature = "rnode")]
    /// An RNode (LoRa), by a name for the interface, where it is, and its radio settings ([`rnode`]).
    RNode { name: String, port: rnode::RNodePort, radio: rnode::Radio },
}

impl Iface {
    /// Whether attaching this carrier requires IP permission. A remote TCP radio still uses IP, unlike direct serial/BLE.
    pub fn uses_ip(&self) -> bool {
        match self {
            #[cfg(feature = "test-hooks")]
            Self::TestRelayListen(_) | Self::TestRelayConnect(_) => true,
            Self::TcpListen(_) | Self::TcpConnect(_) | Self::WifiAuto | Self::Entry(_) => true,
            #[cfg(feature = "rnode")]
            Self::RNode { port, .. } => matches!(port, rnode::RNodePort::Tcp(_)),
        }
    }
}

/// Who is asking.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Asker {
    /// A linked device, proven by its identity on the link.
    Linked(PublicKey),
    /// A device that is not linked but is in some group's roster ([`RnsNode::set_members`]), proven by its hello like a linked
    /// device. It may use only the `/cache/group/` paths ([`GROUP_PATH_PREFIX`]).
    Member(PublicKey),
    /// Not a linked device (only seen on open paths).
    Unlinked,
}

/// A group's id, as a roster names it.
pub type GroupId = [u8; 16];
/// A member's Reticulum public identity (X25519 then Ed25519 public keys, 64 bytes): what an LXMF message is addressed to
/// and verified against.
pub type Rid = [u8; 64];
/// A device's key, Reticulum identity and current groups. An empty group list in the membership table permits only roster recovery.
pub type MemberRow = (PublicKey, Rid, Vec<GroupId>);
/// The request paths a [`Asker::Member`] may use, all of them under this prefix. The caller lists them in [`Config::paths`].
pub const GROUP_PATH_PREFIX: &str = "/cache/group/";
pub const GROUP_SYNC_PATH_PREFIX: &str = "/cache/group/sync/v1/";
/// A group roster, asked of a member or linked device (the handler answers with the signed roster; a long one travels as a
/// Resource, as any long reply does).
pub const GROUP_ROSTER_PATH: &str = "/cache/group/roster";
/// The table swap between two members over an open link ([`RnsNode::send_snapshot`]): the body is the sender's table (up to
/// [`MAX_SNAPSHOT`] bytes) and the answer is the receiver's.
pub const GROUP_SNAPSHOT_PATH: &str = "/cache/group/snapshot";
/// The most a snapshot body may be.
pub const MAX_SNAPSHOT: usize = 40 * 1024;

/// How many heard `cache.sync.v1` destinations are kept, and for how long.
const HEARD_SYNC_MAX: usize = 256;
const HEARD_SYNC_TTL: Duration = Duration::from_secs(60 * 60);

/// How long a path request for an LXMF recipient may take, and how long one opportunistic packet waits for its receipt.
const LXMF_PATH_WAIT: Duration = Duration::from_secs(8);
const LXMF_SEND_WAIT: Duration = Duration::from_secs(60);

/// A delivered opportunistic LXMF message: its id and the round trip time of the delivery receipt.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LxmfReceipt {
    pub message_id: [u8; 32],
    pub rtt_ms: u64,
}

/// What taught the node a route that moved ([`Handler::route_moved`]). Prns's announce event does not say whether an announce
/// answered a path request (`is_path_response` is not on it), so a route heard in an announce is always `Announce`; `PathResponse`
/// is a route read from the routing table after Cache's own path request.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RouteFrom {
    Announce,
    PathResponse,
}

impl RouteFrom {
    pub fn text(self) -> &'static str {
        match self {
            RouteFrom::Announce => "an announce",
            RouteFrom::PathResponse => "a path response",
        }
    }
}

pub type BoxFut<T> = Pin<Box<dyn Future<Output = T> + Send>>;

/// Limits taken from the link that carried this request.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct GroupRoute {
    pub speed: Speed,
    pub byte_cap: Option<u64>,
    pub bluetooth: bool,
}

/// A scoped data request checks the actual link before sending and before
/// returning bytes to the sync engine.
pub struct GroupRequestPolicy<'a> {
    pub current: &'a (dyn Fn() -> bool + Send + Sync),
    pub carries: &'a (dyn Fn(GroupRoute) -> bool + Send + Sync),
    pub pace: bool,
}

/// The engine's final admission check for a scoped reply, including after pacing.
pub struct GroupReply {
    pub body: Vec<u8>,
    pub still_allowed: Box<dyn Fn() -> bool + Send>,
}

/// The caller's side: answers requests and takes notifications.
pub trait Handler: Send + Sync + 'static {
    fn connector_changed(&self,_observed:std::time::Instant) {}
    fn group_reachable(&self) {}
    fn authenticated_contact(&self,_peer:PublicKey,_via:Option<Via>,_observed:std::time::Instant) {}
    fn request(&self, asker: Asker, path: &str, body: Vec<u8>) -> BoxFut<Result<Vec<u8>>>;
    /// [`Handler::request`] with the class this end judges the asker's link to be ([`speed`]): what a request on a path may be
    /// answered with depends on it. The node calls this one; the default ignores the class.
    fn request_at(&self, asker: Asker, _speed: Speed, path: &str, body: Vec<u8>) -> BoxFut<Result<Vec<u8>>> {
        self.request(asker, path, body)
    }
    /// Check the linked offer before reading or releasing a window.
    fn blob_access(&self, _peer: PublicKey, _hash: cache_store::Hash, _speed: Speed) -> blobs::Access {
        blobs::Access::Offered
    }
    /// A v1 group data request. The engine checks the exact scope and supplies a final admission check.
    fn group_data(&self, _asker: Asker, _route: GroupRoute, _path: &str, _body: Vec<u8>) -> BoxFut<Result<GroupReply>> {
        Box::pin(async { Err(anyhow!("unknown path")) })
    }
    #[cfg(feature = "test-hooks")]
    fn test_serve_speed(&self, speed: Speed) -> Speed {
        speed
    }
    /// A window of the blob `hash` was refused to `peer` because the file is bigger than the cap of the entry point its route comes
    /// in through ([`blobs::OVER_CAP`]). Called per refusal; do not block.
    fn refused_over_cap(&self, _peer: PublicKey, _hash: cache_store::Hash) {}
    /// A window of the file `hash` was answered "missing" to `peer`: this device's store cannot supply it (never held, or its
    /// source file cannot be read).
    fn answered_missing(&self, _peer: PublicKey, _hash: cache_store::Hash) {}
    /// Tests only: every window is answered "too slow", whatever the link measures (an answering end that judges a link slow
    /// that the asking end thinks is fine).
    #[cfg(feature = "test-hooks")]
    fn refuse_blobs(&self) -> bool {
        false
    }
    fn notify(&self, from: PublicKey, body: Vec<u8>);
    /// An LXMF message from a member arrived, its signature checked against the identity the roster lists for it, carrying a
    /// `cache.v1` payload: the sender's identity, its device key and the payload bytes. Messages from anyone else, with a bad
    /// signature or without a Cache payload never get here. Called from the node's event task: do not block.
    fn lxmf(&self, _from_rid: Rid, _from_dev: PublicKey, _payload: Vec<u8>) {}
    /// [`Handler::lxmf`] with the LXMF message id (a retry of one message carries the same id). The node calls this one; the default
    /// drops the id.
    fn lxmf_message(&self, _message_id: [u8; 32], from_rid: Rid, from_dev: PublicKey, payload: Vec<u8>) {
        self.lxmf(from_rid, from_dev, payload);
    }
    /// A linked device recovered: an announce followed an observed closed link/failed request,
    /// or an authenticated request superseded an earlier failure. Silence alone is not failure. Called
    /// from the node's event task: do not block.
    fn reachable(&self, _peer: PublicKey) {}
    /// A link to or from a linked device closed: why (`reason`), how long it had been open, and the round trip time measured
    /// when it opened (when known). Called from the node's event task: do not block. Prns's event carries nothing more.
    fn link_closed(&self, _peer: PublicKey, _reason: &str, _open_secs: Option<u64>, _rtt_ms: Option<u64>) {}
    /// A link was lost (an interface went, or a link closed or failed a check): what waits for a link may try again now. Called from
    /// the node's own tasks: do not block.
    fn links_lost(&self) {}
    /// A link was opened, a move up to a better interface was tried, a link was made again, or an interface went (cache.log, same
    /// path as [`Handler::link_closed`]). `head` and `tail` make the line `reticulum {head} {name}: {tail}` (no name: `reticulum
    /// {head}: {tail}`); `peer` is the linked device it is about. Called from the node's own tasks: do not block.
    fn link_event(&self, _peer: Option<PublicKey>, _head: &str, _tail: &str) {}
    /// The route to a linked device now goes through a different interface or entry point than before (`now` and `was` read like
    /// "host:port", "Wi-Fi" or "other"), learned from `from`. Called once per change, never for the first route learned, from the
    /// node's event task or a path request: do not block.
    fn route_moved(&self, _peer: PublicKey, _now: &str, _was: &str, _from: RouteFrom) {}
    /// Whether the file store may be served yet (false while it is being moved to a new format). While false, a window request
    /// is answered "not ready" (a temporary failure for the asker), never "missing". Called per request; do not block.
    fn blobs_ready(&self) -> bool {
        true
    }
    /// A linked device asked for a window of a blob: the blob's hash and the byte just past the last one the window covers. Called
    /// when the request arrives and again when the answer has been made; do not block.
    fn served(&self, _peer: PublicKey, _hash: cache_store::Hash, _end: u64) {}
    /// Both people confirmed a Nearby link and the other device's signature over its destination checked out: keep it
    /// (device key, name, Reticulum destination, and the device key's signature over it).
    fn pair_linked(&self, _peer: PublicKey, _name: String, _destination: DestinationHash, _sig: Vec<u8>) {}
    /// A Nearby group invite's exchange finished (nothing is linked): both devices hold the same three words and key. Called from the
    /// node's tasks: do not block.
    fn group_invite_ready(&self, _ready: InviteReady) {}
}

pub struct Config {
    pub device: SecretKey,
    pub interfaces: Vec<Iface>,
    /// Linked devices, each with its Reticulum destination when known (given when linking or by the link code).
    pub peers: Vec<(PublicKey, Option<DestinationHash>)>,
    /// The Wi-Fi auto discovery group. `None` (what the app gives) is one group per circle ([`RnsNode::set_circles`], [`wifi_groups`]),
    /// and none while there are no circles: a device is never in Prns's default group. `Some` is an explicit group, used as it is
    /// whatever the circles are (a test, or a Nearby page that has a shared name).
    pub wifi_group: Option<Vec<u8>>,
    /// Paths this device answers.
    pub paths: Vec<String>,
    /// Of those, the ones an unlinked device may ask (pairing).
    pub open_paths: Vec<String>,
    /// The largest request or response, in bytes.
    pub max_bytes: u64,
    /// Cache's blob store: when set, linked devices may fetch verified windows of its blobs ([`blobs`]).
    pub blobs: Option<cache_store::Store>,
    /// For tests only, off in production: pairing announces are only ever sent on, and listed from, local Wi-Fi/LAN
    /// interfaces; with this on, TCP interfaces count as local so a loopback test can run.
    pub pair_local_tcp: bool,
    /// The devices of the groups this device is in, linked or not ([`RnsNode::set_members`]): who may use the group paths without
    /// being linked, and whose LXMF messages are read.
    pub members: Vec<MemberRow>,
    /// Relay for others: this node is a Reticulum transport node (rebroadcasts announces, answers path requests, forwards links)
    /// under its own transport identity ([`transport_identity_for`]). `false` is a plain end node.
    pub transport: bool,
    /// Entry points (TCP clients to an rnsd) use Reticulum's Roaming interface mode, as a phone's do: the node does not rebroadcast an
    /// announce heard on one entry onto another entry (RNS 1.4.2 announce gating), still passes Wi-Fi and Bluetooth to an entry and an
    /// entry to Wi-Fi, and keeps routes learned over an entry 6 h instead of 7 days. `false` keeps the native TCP default.
    pub entry_mode_roaming: bool,
    /// Reticulum's ingress control (held announces on a young or busy interface) on the configured TCP clients. `true` is the product
    /// behaviour; tests that put many nodes on one hub turn it off.
    pub ingress_control: bool,
    /// Where the node keeps its Reticulum routes between runs ([`route_store`]): restored before the node runs, written every 30
    /// minutes, by [`RnsNode::flush_routes`] and when the node stops. `None` keeps nothing (no files are written). A damaged file
    /// costs its routes, never the start.
    pub route_dir: Option<std::path::PathBuf>,
    /// Bluetooth is on at launch: routes learned over Bluetooth are restored only then, as Wi-Fi ones only when a Wi-Fi interface is
    /// given and TCP ones only for the TCP clients and entry points that are on (a route over an interface that is not there is
    /// not restored). Used only with [`Config::route_dir`].
    pub route_bluetooth: bool,
}

/// What the node keeps of one group member.
#[derive(Clone)]
struct MemberInfo {
    rid: Rid,
    groups: Vec<GroupId>,
}

#[derive(Clone)]
struct MemberLink {
    id: LinkId,
    requests: Arc<tokio::sync::Mutex<()>>,
}

#[derive(Default)]
struct State {
    /// The `cache.sync.v1` destinations heard announced lately (validated announces), with when: what a group invite code's
    /// destination prefix is resolved against. Bounded ([`HEARD_SYNC_MAX`]); the oldest goes first.
    heard_sync: HashMap<[u8; 16], std::time::Instant>,
    /// The group members, by device key.
    members: HashMap<[u8; 32], MemberInfo>,
    /// Devices that just left a roster, kept only so this device's own requests can still reach them (a farewell, a leave note).
    /// They are not members: no hello from them is answered and no path is open to them.
    departing: HashMap<[u8; 32], MemberInfo>,
    /// Each member's `lxmf.delivery` hash (an LXMF message's source) back to its device key.
    member_by_delivery: HashMap<[u8; 16], [u8; 32]>,
    group_destinations: HashSet<[u8; 16]>,
    group_links: HashMap<[u8; 32], MemberLink>,
    /// Link -> the member (not linked) whose hello checked out on it, and the identity that hello was for.
    verified_members: HashMap<LinkId, ([u8; 32], IdentityHash)>,
    #[cfg(test)]
    setup_test: Option<Arc<SetupTest>>,
    /// This node's scope in the process-wide tables of Prns's `establish::via` patch (heard announces, armed link requests).
    scope: u64,
    /// Entry points attach in Roaming mode ([`Config::entry_mode_roaming`]).
    entry_roaming: bool,
    /// The attachment epoch of the interface each link came up on: a link on an interface that has since reconnected (same id, new
    /// epoch) is on a dead socket ([`link_supervisor`]).
    link_epoch: HashMap<LinkId, u64>,
    /// Links whose closure was already reported to the handler ([`State::report_closed`]): one closure is reported once.
    closed_reported: link_supervisor::ClosedLog,
    /// When each link last carried anything this end could see of its own (a request sent or answered, one arriving, a notice):
    /// the idle probe's sign of life ([`link_supervisor`]). Pruned when the link closes.
    link_active: HashMap<LinkId, std::time::Instant>,
    /// One link establishment at a time per destination (a move up, a relink, a request's link): an arming for a move is only ever
    /// seen by the attempt that made it ([`State::establish_lock`]).
    establish_locks: HashMap<[u8; 16], Arc<tokio::sync::Mutex<()>>>,
    /// Tests only: how many probes (signed hellos) the supervisor has sent.
    #[cfg(feature = "test-hooks")]
    probes_sent: u64,
    /// Tests only: how many path requests the supervisor has made to find a better interface for a linked device.
    #[cfg(feature = "test-hooks")]
    supervisor_asks: u64,
    /// Tests only: while the supervisor has made no more asks than this, what was heard of a device on a better interface is
    /// ignored (the responses of those asks were lost on the way).
    #[cfg(feature = "test-hooks")]
    lose_responses_until: Option<u64>,
    /// Tests only: the steps of [`RnsNode::detach_ip`], in the order they were made.
    #[cfg(feature = "test-hooks")]
    detach_steps: Vec<&'static str>,
    /// Devices whose tries to make a lost link ran out: an announce or path response from them, or an interface coming up, starts
    /// them again ([`State::wake_gave_up`]).
    gave_up: HashSet<[u8; 32]>,
    peers: HashSet<[u8; 32]>,
    #[cfg(feature="diagnostics")]
    diagnostic_links: HashMap<LinkId,u64>,
    /// Devices that used to be linked and are not now: their signed hello is answered "not linked".
    former: HashSet<[u8; 32]>,
    /// Linked device -> its stored destination.
    destination_of: HashMap<[u8; 32], DestinationHash>,
    /// Linked devices whose announce has been heard, and how.
    heard: HashMap<[u8; 32], Via>,
    /// The interface each linked device's announce was last heard on: what is forgotten with that interface when it goes.
    heard_iface: HashMap<[u8; 32], InterfaceId>,
    /// When `heard_iface` was last heard from: a route held on a better interface is held only while this is within HEARD_FRESH.
    heard_at: HashMap<[u8; 32], std::time::Instant>,
    /// Devices whose link was lost and is being made again, and how that stands ([`link_supervisor`]).
    relink: HashMap<[u8; 32], link_supervisor::Relink>,
    /// Wakes the link supervisor ahead of its next look.
    sup_wake: Arc<tokio::sync::Notify>,
    /// A change of the network was reported: every live link is probed at the supervisor's next look ([`RnsNode::network_changed`]).
    probe_links: bool,
    /// Entry interfaces (with the epoch of their attachment) that were lost without the link supervisor having seen them online: the
    /// supervisor treats them as lost interfaces at its next look ([`link_supervisor::interface_lost`]).
    lost_unseen: Vec<(InterfaceId, u64)>,
    /// Tests only: how many times a lost link has been tried again.
    #[cfg(feature = "test-hooks")]
    relink_attempts: u64,
    /// Link -> the identity the other end proved on it.
    identity_on_link: HashMap<LinkId, IdentityHash>,
    /// Link -> the linked device whose hello checked out on it, and the identity that hello was for.
    verified: HashMap<LinkId, ([u8; 32], IdentityHash)>,
    /// Our open link to each device.
    link_to: HashMap<[u8; 32], LinkId>,
    /// This device is on mobile data and has not allowed it for downloads ([`RnsNode::set_metered`]): a link that goes out through an
    /// entry point (the only kind that can use the cellular connection) counts as no faster than Medium. Wi-Fi, hotspot and
    /// Bluetooth links are not affected.
    metered: bool,
    /// Attachment provenance captured for the exact established link; never refreshed from an announce.
    link_via: HashMap<LinkId,Via>,
    /// The interface each link came up on (the `attached_interface` Prns reports for it): what the link supervisor judges a link by
    /// ([`link_supervisor`]). Prns pins a link to it; the link never moves, a new one is made.
    link_iface: HashMap<LinkId, InterfaceId>,
    /// Requests in flight per link: the link a device moved away from is closed once they are done.
    inflight: HashMap<LinkId, usize>,
    /// Tests only: an entry point's preference as this number instead of its kind's ([`RnsNode::test_set_rank`]), by entry id.
    #[cfg(feature = "test-hooks")]
    rank_override: HashMap<String, u8>,
    /// Tests only: how many times a device's link has moved to a better interface.
    #[cfg(feature = "test-hooks")]
    switches: u64,
    /// Tests only: how many of those moves were made over an interface the route did not leave by.
    #[cfg(feature = "test-hooks")]
    via_moves: u64,
    /// Opaque per-link incarnation, retained while an admitted window still uses the link.
    contact_owners: HashMap<LinkId,Arc<()>>,
    /// When each linked device's announce was last heard.
    last_announce: HashMap<[u8; 32], std::time::Instant>,
    path_flights: HashMap<[u8; 16], tokio::sync::watch::Receiver<Option<bool>>>,
    /// Each failure has a distinct version. An authenticated request may recover the version observed before it started,
    /// never a newer failure. Recovery is delivered once, by its success event or the next announce.
    down: HashMap<[u8; 32], Arc<()>>,
    /// Link -> when it was seen first and the round trip time it opened with (for the line that says why it closed).
    link_info: HashMap<LinkId, (std::time::Instant, Option<u64>)>,
    /// The entry points known to the node (on or off), by id.
    entries: HashMap<String, Slot>,
    /// The interface of each attached entry point, back to its id.
    iface_entry: HashMap<InterfaceId, String>,
    /// The address of an entry point's interface that went (detached or lost), by interface, so the line that says it went can name
    /// it. Bounded: cleared when it holds more than 64.
    gone_iface: HashMap<InterfaceId, String>,
    /// The most a file may be to go through each entry point (bytes), by entry id ([`RnsNode::set_entry_caps`]). An entry with no
    /// number here has no cap.
    caps: HashMap<String, u64>,
    /// Where each linked device's route last went through, as the words a log line uses ([`route_label`]); kept when an entry
    /// is lost or removed, so the move to another one can say what it was.
    last_route: HashMap<[u8; 32], String>,
    /// Told when a route moves ([`Handler::route_moved`]).
    handler: Option<Arc<dyn Handler>>,
}

/// The last node scope handed out ([`RnsNode::start_with_schedule`]).
static NODE_SCOPES: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

#[cfg(feature="diagnostics")]
static DIAGNOSTIC_LINKS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
#[cfg(feature="diagnostics")]
fn diagnostic_link(state: &Mutex<State>, link: LinkId) -> Option<u64> {
    let mut state=state.lock().unwrap();
    if let Some(token)=state.diagnostic_links.get(&link) { return Some(*token); }
    if state.diagnostic_links.len()>=1024 { return None; }
    let token=DIAGNOSTIC_LINKS.try_update(std::sync::atomic::Ordering::AcqRel,std::sync::atomic::Ordering::Relaxed,
        |n| (n<((1u64<<53)-1)).then_some(n+1)).ok()?.checked_add(1)?;
    state.diagnostic_links.insert(link,token); Some(token)
}

impl State {
    fn contact_owner(&mut self,link:LinkId)->Arc<()> {self.contact_owners.entry(link).or_insert_with(||Arc::new(())).clone()}
    /// Whether the closure of `link` has not been reported yet (it is now marked reported, until the node's own close event for it).
    fn report_closed(&mut self, link: LinkId) -> bool {
        self.closed_reported.insert(link)
    }
    /// The lock that serialises making links to `destination`: held from the arming of a move (or its clearing, for an ordinary
    /// attempt) until the link request has been answered or has failed.
    fn establish_lock(&mut self, destination: &DestinationHash) -> Arc<tokio::sync::Mutex<()>> {
        if self.establish_locks.len() > 64 {
            self.establish_locks.retain(|_, l| Arc::strong_count(l) > 1);
        }
        self.establish_locks.entry(*destination.as_bytes()).or_default().clone()
    }
    /// `link` carried something just now.
    fn touch_link(&mut self, link: LinkId) {
        let now = std::time::Instant::now();
        if self.link_active.len() > 2048 {
            self.link_active.retain(|_, t| now.duration_since(*t) < Duration::from_secs(120));
        }
        self.link_active.insert(link, now);
    }
    /// The tries to make a lost link ran out for these devices; each is tried again now (an announce, path response or interface
    /// came that could make it reachable).
    fn wake_gave_up(&mut self, only: Option<&[u8; 32]>) {
        let due: Vec<[u8; 32]> = self.gave_up.iter().filter(|p| only.is_none_or(|o| o == *p)).copied().collect();
        for peer in due {
            self.gave_up.remove(&peer);
            if self.peers.contains(&peer) && !self.link_to.contains_key(&peer) {
                self.arm_relink(peer);
            }
        }
    }
    fn forget_failed_link(&mut self, peer: &[u8; 32], failed: LinkId) {
        // The link is closed by whoever calls this: its attachment epoch is of no use any more (the node's own close event, if it
        // comes, prunes the rest).
        self.link_epoch.remove(&failed);
        if self.link_to.get(peer) == Some(&failed) {
            self.link_to.remove(peer);
            self.down.insert(*peer, Arc::new(()));
        }
    }
    /// A device's link is lost: it is made again now (unless that is already going on), and the supervisor is woken to do it.
    fn arm_relink(&mut self, peer: [u8; 32]) {
        self.relink.entry(peer).and_modify(|r| r.rearm()).or_insert_with(link_supervisor::Relink::new);
        self.sup_wake.notify_one();
    }
    fn forget_closed_link(&mut self, link: LinkId) {
        self.link_via.remove(&link);
        self.link_iface.remove(&link);
        self.link_epoch.remove(&link);
        self.link_active.remove(&link);
        self.inflight.remove(&link);
        self.contact_owners.remove(&link);
        #[cfg(feature="diagnostics")]
        self.diagnostic_links.remove(&link);
        self.identity_on_link.remove(&link);
        self.verified_members.remove(&link);
        self.group_links.retain(|_, current| current.id != link);
        if let Some((peer, _)) = self.verified.remove(&link) {
            // This inbound link may close after a newer outbound link was installed.
            if self.link_to.get(&peer).is_none_or(|current| *current == link) {
                self.down.insert(peer, Arc::new(()));
            }
        }
        let gone: Vec<_> = self.link_to.iter().filter(|(_, current)| **current == link).map(|(peer, _)| *peer).collect();
        self.down.extend(gone.into_iter().map(|peer| (peer, Arc::new(()))));
        self.link_to.retain(|_, current| *current != link);
    }
}

#[derive(Clone, Copy)]
#[repr(u64)]
enum ProviderVerdict {
    MissingIdentity=1, MalformedHello=2, InvalidSignature=3, CurrentPeerAccepted=4,
    FormerPeerNotLinked=5, UnknownPeerSilentDrop=6, UnlinkedRequestSilentDrop=7, FormerRequestNotLinked=8, MemberAccepted=9,
}

/// The exact link used by a successful request, kept inside Rust for result-owned cleanup.
/// Only completed transport attempts carry this marker; outer deadlines and local admission never do.
#[derive(Debug)]
struct ContactFailure(String);
impl std::fmt::Display for ContactFailure {fn fmt(&self,f:&mut std::fmt::Formatter<'_>)->std::fmt::Result{f.write_str(&self.0)}}
impl std::error::Error for ContactFailure {}
#[derive(Debug)]
struct ContactDeadline(String);
impl std::fmt::Display for ContactDeadline {fn fmt(&self,f:&mut std::fmt::Formatter<'_>)->std::fmt::Result{f.write_str(&self.0)}}
impl std::error::Error for ContactDeadline {}
pub fn is_contact_failure(e:&anyhow::Error)->bool{e.chain().any(|e|e.is::<ContactFailure>())}
#[derive(Debug)]
struct StaleContact(String);
impl std::fmt::Display for StaleContact {fn fmt(&self,f:&mut std::fmt::Formatter<'_>)->std::fmt::Result{f.write_str(&self.0)}}
impl std::error::Error for StaleContact {}
fn retryable_contact(e:&anyhow::Error)->bool {is_contact_failure(e)||e.chain().any(|e|e.is::<StaleContact>()||e.is::<ContactDeadline>())}

#[derive(Debug)]
pub struct RequestReceipt {
    pub body: Vec<u8>,
    pub via: Option<Via>,
    /// Internal immutable owner of the actual admitted authenticated link, never a wire field.
    pub owner: Arc<()>,
    link: LinkId,
}

/// Authenticated contact and the exact link incarnation that answered it (Rust only).
#[derive(Debug,Clone)]
pub struct ContactReceipt {pub via:Option<Via>,pub owner:Arc<()>}

/// A retained Arc makes failure versions immune to reuse while an older request is still in flight.
fn clear_observed_down(down: &mut HashMap<[u8; 32], Arc<()>>, peer: &[u8; 32], observed: Option<&Arc<()>>) -> bool {
    let Some(observed) = observed else { return false };
    if down.get(peer).is_some_and(|current| Arc::ptr_eq(current, observed)) {
        down.remove(peer);
        true
    } else { false }
}

enum Ev {
    RecoveredRequest { peer: PublicKey, observed: Arc<()> },
    Announce {
        destination: DestinationHash,
        via: Via,
        /// The interface the announce came in on.
        iface: InterfaceId,
    },
    Identified {
        link: LinkId,
        identity: IdentityHash,
    },
    Closed {
        link: LinkId,
        reason: &'static str,
    },
    Established {
        link: LinkId,
        rtt_ms: u64,
        attached_interface: InterfaceId,
    },
    Request {
        observed:std::time::Instant,
        token: RespondToken,
        destination: DestinationHash,
        requester: Option<IdentityHash>,
        path: RequestPathHash,
        data: Vec<u8>,
    },
    Notify {
        observed:std::time::Instant,
        link: LinkId,
        data: Vec<u8>,
    },
    PairAnnounce {
        destination: DestinationHash,
        via: Via,
        hops: u8,
    },
    /// A validated announce of some device's `cache.sync.v1` destination.
    SyncAnnounce {
        destination: DestinationHash,
    },
    Pair {
        link: LinkId,
        data: Vec<u8>,
    },
    /// A single packet to this device's `lxmf.delivery` destination, decrypted by the node.
    Lxmf {
        data: Vec<u8>,
    },
}

#[cfg(feature="diagnostics")]
static DIAGNOSTIC_NODES: std::sync::atomic::AtomicU64=std::sync::atomic::AtomicU64::new(0);

// Exact protocol constants, never a path/prose heuristic or an exported raw path.
#[cfg(feature="diagnostics")]
fn diagnostic_request_kind(path:&str)->u64 {
    match path {
        "/cache/index"=>1,
        "/cache/summary"=>2,
        "/cache/diff"=>3,
        "/cache/secrets"=>4,
        "/cache/entries"=>5,
        "/cache/notice"=>6,
        "/cache/blob/window"=>7,
        "/cache/pair"=>8,
        _=>0,
    }
}

type SetupRegistry=Mutex<HashMap<[u8;32],Arc<SharedSetup>>>;
type SetupResult=std::result::Result<LinkId,Arc<anyhow::Error>>;
type SetupFuture=Pin<Box<dyn Future<Output=Result<LinkId>>+Send>>;
struct SharedSetup {
    token:Arc<()>,
    state:Mutex<(Option<SetupFuture>,Option<SetupResult>)>,
    waiters:Arc<Mutex<Vec<std::task::Waker>>>,
    users:std::sync::atomic::AtomicUsize,
}
struct SetupWaiter {registry:std::sync::Weak<SetupRegistry>,peer:[u8;32],flight:Arc<SharedSetup>}
impl Drop for SetupWaiter {
    fn drop(&mut self){
        if self.flight.users.fetch_sub(1,std::sync::atomic::Ordering::AcqRel)!=1{return;}
        let Some(registry)=self.registry.upgrade() else{return;};
        let retired={let mut registry=registry.lock().unwrap();
            if self.flight.users.load(std::sync::atomic::Ordering::Acquire)==0
                && registry.get(&self.peer).is_some_and(|f|Arc::ptr_eq(f,&self.flight)){registry.remove(&self.peer)}else{None}};
        if let Some(flight)=retired{flight.retire();}
    }
}
// Futures may retain their waker. Wake callbacks own only the notification queue,
// never the construction flight, including while an arbitrary waiter is waking.
struct SetupWake(std::sync::Weak<Mutex<Vec<std::task::Waker>>>);
impl std::task::Wake for SetupWake {
    fn wake(self:Arc<Self>){self.wake_by_ref();}
    fn wake_by_ref(self:&Arc<Self>){
        if let Some(waiters)=self.0.upgrade(){
            let ready=std::mem::take(&mut *waiters.lock().unwrap());
            for waker in ready{waker.wake();}
        }
    }
}
#[derive(Debug)]
struct SharedSetupError(Arc<anyhow::Error>);
impl std::fmt::Display for SharedSetupError {fn fmt(&self,f:&mut std::fmt::Formatter<'_>)->std::fmt::Result{std::fmt::Display::fmt(&self.0,f)}}
impl std::error::Error for SharedSetupError {fn source(&self)->Option<&(dyn std::error::Error+'static)>{Some(self.0.as_ref().as_ref())}}
impl SharedSetup {
    fn new(token:Arc<()>,future:SetupFuture)->Arc<Self>{Arc::new(Self{token,state:Mutex::new((Some(future),None)),waiters:Arc::default(),users:0.into()})}
    fn poll(self:&Arc<Self>,cx:&mut std::task::Context<'_>)->std::task::Poll<Result<LinkId>>{
        {let mut waiters=self.waiters.lock().unwrap();if !waiters.iter().any(|w|w.will_wake(cx.waker())){waiters.push(cx.waker().clone());}}
        let mut state=self.state.lock().unwrap();let mut completed=false;
        if state.1.is_none(){
            let waker=std::task::Waker::from(Arc::new(SetupWake(Arc::downgrade(&self.waiters))));let mut context=std::task::Context::from_waker(&waker);
            if let std::task::Poll::Ready(result)=state.0.as_mut().expect("live setup").as_mut().poll(&mut context){
                state.0=None;state.1=Some(result.map_err(Arc::new));
                completed=true;
            }
        }
        let result=state.1.clone();drop(state);if completed{self.wake_waiters();}
        match result {Some(Ok(link))=>std::task::Poll::Ready(Ok(link)),Some(Err(e))=>std::task::Poll::Ready(Err(anyhow::Error::new(SharedSetupError(e)))),None=>std::task::Poll::Pending}
    }
    fn wake_waiters(&self){let waiters=std::mem::take(&mut *self.waiters.lock().unwrap());for w in waiters{w.wake();}}
    fn retire(self:&Arc<Self>){let mut state=self.state.lock().unwrap();state.0=None;state.1=Some(Err(Arc::new(anyhow!("link setup retired"))));drop(state);self.wake_waiters();}
}

struct NewSetupLink {handle:PrnsNodeHandle,state:Arc<Mutex<State>>,link:LinkId,committed:bool,
    #[cfg(test)] closes:Arc<std::sync::atomic::AtomicUsize>,}
impl Drop for NewSetupLink {
    fn drop(&mut self){if !self.committed{
        #[cfg(test)] self.closes.fetch_add(1,std::sync::atomic::Ordering::SeqCst);
        let _=self.handle.close_link(self.link);
        self.state.lock().unwrap().forget_closed_link(self.link);
    }}
}
#[cfg(any(feature="diagnostics",test))]
fn establish_failure_code(error:&personal_rns::SendError<personal_rns::engine::EstablishLinkFailure>)->u64{
    use personal_rns::{SendError as E,engine::EstablishLinkFailure as F};
    match error {E::NodeStopped=>2,E::Busy=>3,E::Failed(F::WriteFailed(_))=>12,E::Failed(F::Timeout)=>14,_=>0}
}
struct SetupContext {
    handle:PrnsNodeHandle,state:Arc<Mutex<State>>,speeds:Arc<Speeds>,device:SecretKey,my_identity:IdentityHash,
    registry:std::sync::Weak<SetupRegistry>,token:Arc<()>,active:Arc<std::sync::atomic::AtomicBool>,
    #[cfg(feature="diagnostics")] diagnostic_generation:u64,
    #[cfg(test)] closes:Arc<std::sync::atomic::AtomicUsize>,
}
impl SetupContext {
    fn reachable(&self,peer:&PublicKey)->bool{self.state.lock().unwrap().heard.contains_key(peer.as_bytes())}
    #[cfg_attr(feature="diagnostics", tracing::instrument(target="cache::diagnostics", name="rns_link", skip_all, fields(operationCode=9u64,nodeGeneration=self.diagnostic_generation,objectKindCode=2u64,objectGeneration=self.diagnostic_generation)))]
    async fn make_link(&self, peer: &PublicKey, timeout: Duration, deadline:tokio::time::Instant) -> Result<LinkId> {
        let (existing, destination) = {
            let s = self.state.lock().unwrap();
            if !s.peers.contains(peer.as_bytes()) {
                #[cfg(feature="diagnostics")]
                tracing::info!(target:"cache::diagnostics",operationCode=9u64,phaseCode=6u64,outcomeCode=5u64,reasonCode=63u64);
                bail!("not a linked device");
            }
            (
                s.link_to.get(peer.as_bytes()).copied(),
                s.destination_of.get(peer.as_bytes()).copied(),
            )
        };
        if let Some(l) = existing {
            #[cfg(feature="diagnostics")]
            tracing::info!(target:"cache::diagnostics",operationCode=9u64,phaseCode=6u64,outcomeCode=1u64,reasonCode=0u64);
            return Ok(l);
        }
        let destination = destination
            .ok_or_else(|| {
                #[cfg(feature="diagnostics")]
                tracing::info!(target:"cache::diagnostics",operationCode=9u64,phaseCode=6u64,outcomeCode=5u64,reasonCode=62u64,runtimeBindingPresent=false);
                anyhow!("no Reticulum destination stored for this device")
            })?;
        if !self.reachable(peer) {
            find_path(&self.handle, &self.state, &self.speeds, *peer.as_bytes(), destination).await;
        }
        // An ordinary link attempt never uses a link request armed for a move ([`link_supervisor`]): it clears any arming and sends its
        // own request under the destination's lock, which a move holds from arming to the end of its request, so neither is ever
        // between the other's two steps.
        let establish_lock = self.state.lock().unwrap().establish_lock(&destination);
        let established = {
            let _one_at_a_time = establish_lock.lock().await;
            {
                let scope = self.state.lock().unwrap().scope;
                prns_core::routing::links::establish::via::cancel_all_via(scope, &destination);
            }
            self.handle.establish_link_with_rtt(destination).await
        }
            .map_err(|e| {
                #[cfg(feature="diagnostics")]
                tracing::info!(target:"cache::diagnostics",operationCode=9u64,phaseCode=6u64,outcomeCode=2u64,reasonCode=65u64,requestFailureCode=establish_failure_code(&e));
                let text=format!("not reachable: {e:?}");
                if matches!(e,personal_rns::SendError::Failed(personal_rns::engine::EstablishLinkFailure::Timeout)) {anyhow::Error::new(ContactDeadline(text))} else {anyhow!(text)}
            })?;
        let link=established.link_id;
        let mut owned=NewSetupLink {handle:self.handle.clone(),state:self.state.clone(),link,committed:false,
            #[cfg(test)] closes:self.closes.clone(),};
        let epoch=epoch_of(&self.handle,established.attached_interface);
        {
            let mut state=self.state.lock().unwrap();
            let via=via_interface(&state,established.attached_interface);
            state.link_via.insert(link,via);
            state.link_iface.insert(link,established.attached_interface);
            if let Some(e)=epoch {state.link_epoch.insert(link,e);}
        }
        #[cfg(test)]
        let setup_test={self.state.lock().unwrap().setup_test.clone()};
        #[cfg(test)]
        if let Some(hook)=&setup_test {if hook.before_identify {
            hook.links.lock().unwrap().push(link);hook.entered.notify_one();hook.release.acquire().await.unwrap().forget();
        }}
        #[cfg(test)]
        let identify_as=if setup_test.as_ref().is_some_and(|h|h.fail_identify.load(std::sync::atomic::Ordering::SeqCst)){IdentityHash::new([0;16])}else{self.my_identity};
        #[cfg(not(test))]
        let identify_as=self.my_identity;
        self.handle
            .identify(link, identify_as)
            .await
            .map_err(|e| {
                #[cfg(feature="diagnostics")]
                tracing::info!(target:"cache::diagnostics",operationCode=10u64,phaseCode=6u64,outcomeCode=2u64,reasonCode=66u64);
                anyhow!("could not identify on the link: {e:?}")
            })?;
        #[cfg(feature="diagnostics")]
        tracing::info!(target:"cache::diagnostics",operationCode=10u64,phaseCode=6u64,outcomeCode=1u64,reasonCode=0u64);
        let rtt = self.hello(link, timeout).await?;
        let first_hop=self.first_hop(destination).await;
        let first_hop_bluetooth=self.first_hop_is_bluetooth(destination).await;
        // A delayed poll must not publish a ready result after the immutable setup deadline.
        if tokio::time::Instant::now()>=deadline {return Err(anyhow::Error::new(ContactDeadline("link setup deadline".into())));}
        let registry=self.registry.upgrade().ok_or_else(||anyhow!("link setup retired"))?;
        let registry=registry.lock().unwrap();
        let opened:Option<(String,Option<Arc<dyn Handler>>)>;
        if !self.active.load(std::sync::atomic::Ordering::Acquire)
            || !registry.get(peer.as_bytes()).is_some_and(|flight|Arc::ptr_eq(&flight.token,&self.token)) {
            bail!("link setup retired");
        }
        {
            let mut s = self.state.lock().unwrap();
            if !s.peers.contains(peer.as_bytes()) {bail!("not a linked device");}
            if tokio::time::Instant::now()>=deadline {return Err(anyhow::Error::new(ContactDeadline("link setup deadline".into())));}
            if let Some(current)=s.link_to.get(peer.as_bytes()).copied() {return Ok(current);}
            // Bookkeeping belongs to this publication, never a retired setup racing L2.
            apply_first_hop(&self.speeds,peer,first_hop,first_hop_bluetooth);
            self.speeds.set_opened_rtt(peer,rtt);
            s.link_to.insert(*peer.as_bytes(), link);
            s.link_info.entry(link).or_insert((std::time::Instant::now(), None));
            owned.committed=true;
            opened=Some((iface_label(&s,established.attached_interface),s.handler.clone()));
        }
        drop(registry);
        if let Some((label,handler))=opened {
            link_event(&handler,Some(peer.as_bytes()),"link to",&format!("opened on {label}, rtt {rtt} ms, opened by this device"));
        }
        #[cfg(feature="diagnostics")]
        tracing::info!(target:"cache::diagnostics",operationCode=9u64,phaseCode=6u64,outcomeCode=1u64,reasonCode=0u64);
        Ok(link)
    }

    /// The nominal bitrate (bits a second) of the interface the route to `destination` leaves by, when Prns knows it.
    async fn first_hop(&self, destination: DestinationHash) -> Option<u64> {
        first_hop(&self.handle, destination).await
    }

    /// Whether the route to `destination` leaves by a Bluetooth peer interface (Prns's interface kind, not a name anyone typed), when
    /// there is a route. Bluetooth is never Fast ([`speed::classify_link`]).
    async fn first_hop_is_bluetooth(&self, destination: DestinationHash) -> Option<bool> {
        first_hop_is_bluetooth(&self.handle, destination).await
    }

    /// The first message on a link: who we are (device key), signed over the identity the link proved. Its answer carries the
    /// link's round trip time (ms) as Reticulum measured it.
    #[cfg_attr(feature="diagnostics", tracing::instrument(target="cache::diagnostics", name="cache_hello", skip_all, fields(operationCode=11u64,nodeGeneration=self.diagnostic_generation,objectKindCode=2u64,objectGeneration=self.diagnostic_generation)))]
    async fn hello(&self, link: LinkId, timeout: Duration) -> Result<u64> {
        #[cfg(feature="diagnostics")]
        let observe_request=!tracing::Span::current().is_disabled();
        #[cfg(feature="diagnostics")]
        let diagnostic_link_token=if observe_request {diagnostic_link(&self.state,link)} else {None};
        #[cfg(feature="diagnostics")]
        if observe_request { tracing::info!(target:"cache::diagnostics",operationCode=11u64,phaseCode=2u64,outcomeCode=0u64,reasonCode=0u64,rnsLinkToken=diagnostic_link_token.unwrap_or(0)); }
        let body = hello_body(&self.device, &self.my_identity);
        let r = tokio::time::timeout(
            timeout + Duration::from_secs(1),
            self.handle.request_with_response_timeout(
                link,
                RequestPathHash::of(HELLO_PATH),
                &body,
                exact(timeout),
            ),
        )
        .await;
        match r {
            Ok(Ok((reply, rtt))) if unpack_bin(reply.clone()).is_ok_and(|b| b == b"ok") => {
                #[cfg(feature="diagnostics")]
                if observe_request { tracing::info!(target:"cache::diagnostics",operationCode=11u64,phaseCode=6u64,outcomeCode=1u64,reasonCode=0u64,rnsLinkToken=diagnostic_link_token.unwrap_or(0)); }
                Ok(rtt.millis())
            },
            Ok(Ok((reply, _))) if unpack_bin(reply.clone()).is_ok_and(|b| b == NOT_LINKED || b == GROUP_ONLY) => {
                #[cfg(feature="diagnostics")]
                if observe_request { tracing::info!(target:"cache::diagnostics",operationCode=11u64,phaseCode=6u64,outcomeCode=2u64,reasonCode=63u64,rnsLinkToken=diagnostic_link_token.unwrap_or(0)); }
                bail!(NOT_LINKED_ERROR)
            },
            Ok(Ok(_)) => {
                #[cfg(feature="diagnostics")]
                if observe_request { tracing::info!(target:"cache::diagnostics",operationCode=11u64,phaseCode=6u64,outcomeCode=2u64,reasonCode=67u64,rnsLinkToken=diagnostic_link_token.unwrap_or(0)); }
                bail!("the other device did not accept the hello")
            },
            Ok(Err(e)) => {
                #[cfg(feature="diagnostics")]
                if observe_request { request_diagnostics::failure(11,&e,diagnostic_link_token); }
                let text=format!("no answer to the hello: {e:?}");
                if matches!(e,personal_rns::SendError::Failed(personal_rns::engine::SendRequestFailure::LinkClosed)) {Err(anyhow::Error::new(ContactFailure(text)))}
                else if matches!(e,personal_rns::SendError::Failed(personal_rns::engine::SendRequestFailure::Timeout)) {Err(anyhow::Error::new(ContactDeadline(text)))}
                else if matches!(e,personal_rns::SendError::Failed(personal_rns::engine::SendRequestFailure::Rejected(personal_rns::engine::SendRequestRejection::NoSuchLink|personal_rns::engine::SendRequestRejection::LinkNotActive))) {Err(anyhow::Error::new(StaleContact(text)))}
                else {Err(anyhow!(text))}
            },
            Err(_) => {
                #[cfg(feature="diagnostics")]
                if observe_request { tracing::info!(target:"cache::diagnostics",operationCode=11u64,phaseCode=6u64,outcomeCode=3u64,reasonCode=68u64,rnsLinkToken=diagnostic_link_token.unwrap_or(0)); }
                Err(anyhow::Error::new(ContactDeadline("the hello timed out".into())))
            },
        }
    }

}

/// What making a link to a linked device needs. The node makes one for each call; the link supervisor task (which cannot hold the
/// node) keeps one.
#[derive(Clone)]
struct Linker {
    handle:PrnsNodeHandle,state:Arc<Mutex<State>>,speeds:Arc<Speeds>,device:SecretKey,my_identity:IdentityHash,
    link_setups:Arc<SetupRegistry>,active:Arc<std::sync::atomic::AtomicBool>,
    #[cfg(feature="diagnostics")] diagnostic_generation:u64,
    #[cfg(test)] closes:Arc<std::sync::atomic::AtomicUsize>,
}
impl Linker {
    fn setup_context(&self,token:Arc<()>)->SetupContext {
        SetupContext {handle:self.handle.clone(),state:self.state.clone(),speeds:self.speeds.clone(),device:self.device.clone(),my_identity:self.my_identity,
            registry:Arc::downgrade(&self.link_setups),token,active:self.active.clone(),
            #[cfg(feature="diagnostics")] diagnostic_generation:self.diagnostic_generation,
            #[cfg(test)] closes:self.closes.clone(),}
    }

    /// Every waiter polls one node-owned construction future. Dropping a short probe drops
    /// only its wait; another caller can finish the same authentication and fixed deadline.
    async fn link_to(&self,peer:&PublicKey,timeout:Duration)->Result<LinkId>{
        let flight={
            let mut registry=self.link_setups.lock().unwrap();
            if !self.active.load(std::sync::atomic::Ordering::Acquire){bail!("Reticulum stopped");}
            {let state=self.state.lock().unwrap();
                if !state.peers.contains(peer.as_bytes()){bail!("not a linked device");}
                if let Some(link)=state.link_to.get(peer.as_bytes()){return Ok(*link);}
            }
            let flight=registry.entry(*peer.as_bytes()).or_insert_with(||{
                let token=Arc::new(());let context=self.setup_context(token.clone());let peer=*peer;
                let deadline=tokio::time::Instant::now()+timeout;
                SharedSetup::new(token,Box::pin(async move {
                    tokio::time::timeout_at(deadline,context.make_link(&peer,timeout,deadline)).await
                        .unwrap_or_else(|_|Err(anyhow::Error::new(ContactDeadline("link setup deadline".into()))))
                }))
            }).clone();
            flight.users.fetch_add(1,std::sync::atomic::Ordering::AcqRel);flight
        };
        let _waiter=SetupWaiter {registry:Arc::downgrade(&self.link_setups),peer:*peer.as_bytes(),flight:flight.clone()};
        let result=std::future::poll_fn(|cx|flight.poll(cx)).await;
        let mut registry=self.link_setups.lock().unwrap();
        if registry.get(peer.as_bytes()).is_some_and(|current|Arc::ptr_eq(current,&flight)){registry.remove(peer.as_bytes());}
        result
    }
}

// Owns the reactor from the moment it is spawned, including during startup.
// Dropping an unfinished start must stop the worker before returning to its caller.
struct Reactor {
    stop: Option<tokio::sync::oneshot::Sender<()>>,
    thread: Option<std::thread::JoinHandle<()>>,
    scope: u64,
}

impl Reactor {
    fn stop(&mut self) {
        if let Some(stop) = self.stop.take() {
            let _ = stop.send(());
        }
    }

    fn join(&mut self) {
        self.stop();
        if let Some(thread) = self.thread.take() {
            if thread.join().is_err() {
                eprintln!("cache_rns: the Reticulum reactor panicked");
            }
            prns_core::routing::links::establish::via::clear_node(self.scope);
        }
    }
}

impl Drop for Reactor {
    fn drop(&mut self) {
        self.join();
    }
}

pub struct RnsNode {
    #[cfg(feature="diagnostics")]
    diagnostic_generation: u64,
    handle: PrnsNodeHandle,
    connector_active:Arc<std::sync::atomic::AtomicBool>,
    #[cfg(test)]
    automatic_close_submissions: std::sync::atomic::AtomicUsize,
    me: DestinationHash,
    /// This device's `lxmf.delivery` destination.
    lxmf_dest: DestinationHash,
    my_identity: IdentityHash,
    device: SecretKey,
    tcp_listeners: Vec<std::net::SocketAddr>,
    /// Shared with Nearby so live attachment also restores local pairing announces.
    wifi: Arc<Mutex<Option<AutoWifiStatus>>>,
    /// cache: group-only-links (step 3). The Wi-Fi discovery groups, one per circle ([`RnsNode::set_circles`]).
    wifi_groups: Arc<wifi_groups::WifiGroups>,
    /// Nearby linking.
    nearby: Arc<nearby::Nearby>,
    /// The linked devices' stored destinations, as Nearby needs them (their announces are not pairing announces).
    peers_dest: Arc<Mutex<Vec<DestinationHash>>>,
    /// The node's RNode interfaces (slow carriers), as Prns numbered them.
    #[cfg(feature = "rnode")]
    rnode_ifaces: Arc<Mutex<Vec<personal_rns::interfaces::InterfaceId>>>,
    state: Arc<Mutex<State>>,
    schedule: Arc<Mutex<Schedule>>,
    schedule_generation: u64,
    recovery_tx: mpsc::UnboundedSender<Ev>,
    /// Random per node: keys the fingerprint of an entry point's settings, so a changed passphrase is noticed without keeping it.
    entry_salt: [u8; 32],
    speeds: Arc<Speeds>,
    /// Explicit legacy test override only; u64::MAX disables silence-only recovery (production default).
    reach_gap_ms: Arc<std::sync::atomic::AtomicU64>,
    /// How often the periodic path request loop asks (ms); tests lengthen it ([`RnsNode::set_path_every`]).
    path_every_ms: Arc<std::sync::atomic::AtomicU64>,
    /// What the node's interfaces looked like when [`RnsNode::interface_gen`] last looked, and how many changes it has seen.
    iface_sig: Mutex<Option<u64>>,
    /// Node-owned construction futures; their contexts hold only a Weak reference back.
    link_setups: Arc<Mutex<HashMap<[u8;32],Arc<SharedSetup>>>>,
    #[cfg(test)] setup_closes:Arc<std::sync::atomic::AtomicUsize>,
    iface_gen: std::sync::atomic::AtomicU64,
    tasks: Vec<tokio::task::JoinHandle<()>>,
    /// Keeps the routes ([`Config::route_dir`]); `None` when they are not kept.
    routes: Option<Arc<route_store::RouteFlusher>>,
    route_restore: route_store::RestoreReport,
    reactor: Mutex<Reactor>,
    /// The circles the Bluetooth backends check every sighting and greeting against ([`RnsNode::set_circles`]).
    meet: prns_core::interfaces::bluetooth_auto::MeetHandle,
    /// cache: group-only-links (step 5). The Nearby page's marker and the one stranger-link slot, kept across [`RnsNode::set_circles`].
    nearby_state: Arc<NearbyState>,
}

impl RnsNode {
    /// Starts the node on the current tokio runtime.
    pub async fn start(cfg: Config, handler: Arc<dyn Handler>) -> Result<RnsNode> {
        Self::start_with_schedule(cfg, handler, Arc::new(Mutex::new(Schedule::default()))).await
    }

    pub async fn start_with_schedule(cfg: Config, handler: Arc<dyn Handler>, schedule: Arc<Mutex<Schedule>>) -> Result<RnsNode> {
        let schedule_generation = schedule.lock().unwrap().new_node();
        // This node's scope in the heard/armed tables of Prns's `establish::via` patch (a restart is a new scope).
        let scope = NODE_SCOPES.fetch_add(1, std::sync::atomic::Ordering::Relaxed) + 1;
        #[cfg(feature="diagnostics")]
        let diagnostic_generation=DIAGNOSTIC_NODES.try_update(std::sync::atomic::Ordering::AcqRel,std::sync::atomic::Ordering::Relaxed,|n|(n<((1u64<<53)-1)).then_some(n+1)).ok().map(|n|n+1).unwrap_or(0);
        let identity = Zeroizing::new(identity_secret_for(&cfg.device));
        let destination = PreConfiguredDestination::Single {
            resource_strategy: ResourceStrategy::Accept {
                max_uncompressed_bytes: cfg.max_bytes,
                accept_compressed: true,
            },
            maximum_request_bytes: Default::default(),
            app_name: APP_NAME,
            aspects: ASPECTS,
            identity,
            announce_app_data: b"",
            proof: ProofStrategy::ProveAll,
            link_requests: LinkRequestPolicy::AcceptAll,
            ratchet: RatchetPolicy::NoRatchets,
            // No static endpoints: the paths are registered at run time and answered from events.
            request_endpoints: ServeMyRequestEndpoints::No,
        };
        let me = destination
            .destination_hash()
            .map_err(|e| anyhow!("bad destination name: {e:?}"))?;
        // The pairing pool (Nearby linking): random identities, never derived from the device key, each a destination
        // `cache.pair.v1` with empty announce data. Prns registers destinations only at start, so they are made here.
        // `lxmf.delivery` on the same identity (owner decision 2026-12-08: announced like the sync destination, with empty app data; it also answers path requests,
        // which is how a sender learns the route and the identity to encrypt to). Single packets only: no direct links, no Resources.
        let lxmf_destination = PreConfiguredDestination::Single {
            resource_strategy: ResourceStrategy::AcceptNone,
            maximum_request_bytes: Default::default(),
            app_name: LXMF_APP_NAME,
            aspects: LXMF_ASPECTS,
            identity: Zeroizing::new(identity_secret_for(&cfg.device)),
            announce_app_data: b"",
            proof: ProofStrategy::ProveAll,
            link_requests: LinkRequestPolicy::AcceptNone,
            ratchet: RatchetPolicy::NoRatchets,
            request_endpoints: ServeMyRequestEndpoints::No,
        };
        let lxmf_dest = lxmf_destination
            .destination_hash()
            .map_err(|e| anyhow!("bad lxmf destination name: {e:?}"))?;
        let mut destinations = vec![destination, lxmf_destination];
        let mut pool: Vec<DestinationHash> = Vec::new();
        for _ in 0..nearby::POOL_SIZE {
            let mut secret = [0u8; 64];
            rand::Rng::fill_bytes(&mut rand::rng(), &mut secret);
            let d = PreConfiguredDestination::Single {
                resource_strategy: ResourceStrategy::AcceptNone,
                maximum_request_bytes: Default::default(),
                app_name: APP_NAME,
                aspects: nearby::PAIR_ASPECTS,
                identity: Zeroizing::new(secret),
                announce_app_data: b"",
                proof: ProofStrategy::ProveAll,
                link_requests: LinkRequestPolicy::AcceptAll,
                ratchet: RatchetPolicy::NoRatchets,
                request_endpoints: ServeMyRequestEndpoints::No,
            };
            zeroize::Zeroize::zeroize(&mut secret);
            pool.push(d.destination_hash().map_err(|e| anyhow!("bad pairing destination name: {e:?}"))?);
            destinations.push(d);
        }
        let (tx, mut rx) = mpsc::unbounded_channel::<Ev>();
        let observer_tx = tx.clone();
        let recovery_tx = tx.clone();
        let ingress_control = cfg.ingress_control;
        let clients: Vec<(String, bool)> = cfg
            .interfaces
            .iter()
            .filter_map(|i| match i {
                Iface::TcpConnect(a) => Some((a.clone(), false)),
                #[cfg(feature = "test-hooks")]
                Iface::TestRelayConnect(a) => Some((a.clone(), true)),
                _ => None,
            })
            .collect();
        // RNodes: planned from RNS-style entries, so Prns's own bring-up, radio validation and reconnects are used.
        #[cfg(feature = "rnode")]
        let rnode_plan = {
        let mut rnode_text = String::new();
        for i in &cfg.interfaces {
            if let Iface::RNode { name, port, radio } = i {
                rnode_text.push_str(&rnode::config_entry(name, port, radio)?);
            }
        }
        if rnode_text.is_empty() {
            None
        } else {
            let report = prns_config::parse_and_plan(&format!("[interfaces]\n{rnode_text}"))
                .map_err(|e| anyhow!("the RNode settings are not valid: {e:?}"))?;
            Some(report.value)
        }
        };
        let cfg_transport = cfg.transport;
        let cfg_device = cfg.device.clone();
        let rnode_ids: Arc<Mutex<Vec<personal_rns::interfaces::InterfaceId>>> = Arc::default();
        #[cfg(feature = "rnode")]
        let rnode_ids_thread = rnode_ids.clone();
        // cache: group-only-links (step 3). Wi-Fi is never in Prns's default group: the interface starts switched off in a group nobody is
        // in, and joins one group per circle once the circles are given ([`RnsNode::set_circles`]).
        let wifi_status: Arc<Mutex<Option<AutoWifiStatus>>> = Arc::default();
        let nearby_state = NearbyState::new(); // cache: group-only-links
        let wifi_groups = Arc::new(wifi_groups::WifiGroups::new(wifi_status.clone(), cfg.wifi_group.as_deref(), nearby_state.clone())?);
        {
            // The Nearby page opening or closing joins or leaves the Nearby Wi-Fi group (a weak reference: the state must not keep the groups alive).
            let weak = Arc::downgrade(&wifi_groups);
            nearby_state.set_on_change(Arc::new(move || {
                if let Some(groups) = weak.upgrade() {
                    groups.apply();
                }
            }));
        }
        let wifi_auto = if cfg.interfaces.iter().any(|i| matches!(i, Iface::WifiAuto)) { Some(wifi_groups.interface()?) } else { None };
        *wifi_status.lock().unwrap() = wifi_auto.as_ref().map(|w| w.status());
        let listens: Vec<(String, bool)> = cfg
            .interfaces
            .iter()
            .filter_map(|i| match i {
                Iface::TcpListen(a) => Some((a.clone(), false)),
                #[cfg(feature = "test-hooks")]
                Iface::TestRelayListen(a) => Some((a.clone(), true)),
                _ => None,
            })
            .collect();
        // Prns's run loop is not Send, so the node lives on its own thread with a single-threaded runtime; its handle is
        // thread-safe and is all the rest of this crate uses. The listeners are bound there too, on the node's own reactor.
        let (ready_tx, ready_rx) = tokio::sync::oneshot::channel::<Result<(PrnsNodeHandle, Vec<std::net::SocketAddr>, Option<Arc<route_store::RouteFlusher>>, route_store::RestoreReport)>>();
        let (stop_tx, stop_rx) = tokio::sync::oneshot::channel::<()>();
        // Route persistence: the clock origin Prns restores against (wall clock, so time the device was off counts toward expiry) and
        // the store, filtered to the interfaces that attach at launch. A directory that cannot be used costs the routes, not the start.
        let route_state = cfg.route_dir.as_ref().and_then(|dir| {
            let origin = match personal_rns::runtime::NodePersistence::custom_dir(dir.clone()) {
                Ok(p) => p.timeline_origin(),
                Err(e) => {
                    eprintln!("cache_rns: routes are not kept ({}): {e}", dir.display());
                    return None;
                }
            };
            let mut filter = route_store::RouteFilter {
                wifi: cfg.interfaces.iter().any(|i| matches!(i, Iface::WifiAuto)),
                bluetooth: cfg.route_bluetooth,
                ..Default::default()
            };
            for i in &cfg.interfaces {
                match i {
                    Iface::TcpConnect(a) => {
                        filter.tcp_clients.insert(route_store::RouteFilter::tcp_client_id(a));
                    }
                    Iface::Entry(e) if e.on => {
                        filter.tcp_clients.insert(route_store::RouteFilter::tcp_client_id(&entry_addr(e)));
                    }
                    _ => {}
                }
            }
            Some((origin, route_store::CacheRouteStore::new(dir.clone(), filter)))
        });
        let thread = std::thread::Builder::new()
            .name("cache-rns".into())
            // Prns's futures are large: the default 2 MiB stack overflows in debug builds (found 2026-11-22), so give it margin.
            .stack_size(32 * 1024 * 1024)
            .spawn(move || {
                // The engine runs on this thread: its heard-announce recording and armed link requests are this node's.
                prns_core::routing::links::establish::via::enter_node(scope);
                let rt = match tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                {
                    Ok(rt) => rt,
                    Err(e) => {
                        let _ =
                            ready_tx.send(Err(anyhow!("no runtime for the Reticulum node: {e}")));
                        return;
                    }
                };
                let local = tokio::task::LocalSet::new();
                local.block_on(&rt, async move {
                    let mut stop_rx = stop_rx;
                    let node = PrnsNode::new(PrnsNodeRecipe {
                        transport_identity: cfg_transport.then(|| Zeroizing::new(transport_identity_for(&cfg_device))),
                        remote_control: RemoteControlService::Unavailable.into(),
                        pre_configured_destinations: destinations,
                        app_state: personal_rns::runtime::NoRemoteControlHostControls,
                        storage: GrowableHeap,
                        request_endpoints: request_endpoints![],
                        on_event: move |event, _state| {
                            #[cfg(feature = "test-hooks")]
                            diag_push(format!("event {event:?}"));
                            #[cfg(feature="diagnostics")]
                            match &event {
                                PrnsEvent::Diagnostic(Diagnostic::AnnounceHeard{..})=>tracing::info!(target:"cache::diagnostics",nodeGeneration=diagnostic_generation,operationCode=8u64,phaseCode=4u64,outcomeCode=0u64,reasonCode=0u64,pathKnown=true),
                                PrnsEvent::Diagnostic(Diagnostic::PeerIdentified{..})=>tracing::info!(target:"cache::diagnostics",nodeGeneration=diagnostic_generation,operationCode=10u64,phaseCode=6u64,outcomeCode=1u64,reasonCode=0u64),
                                PrnsEvent::Diagnostic(Diagnostic::LinkEstablished(e))=>tracing::info!(target:"cache::diagnostics",nodeGeneration=diagnostic_generation,operationCode=9u64,phaseCode=3u64,outcomeCode=1u64,reasonCode=0u64,rttMs=e.rtt_millis),
                                PrnsEvent::Diagnostic(Diagnostic::LinkClosed{reason,..})=>tracing::info!(target:"cache::diagnostics",nodeGeneration=diagnostic_generation,operationCode=9u64,phaseCode=6u64,outcomeCode=if matches!(reason,LinkClosedReason::Timeout){3u64}else{9u64},reasonCode=if matches!(reason,LinkClosedReason::LocallyClosed){35u64}else{1u64}),
                                PrnsEvent::Diagnostic(Diagnostic::ResourceFailed{..})=>tracing::info!(target:"cache::diagnostics",nodeGeneration=diagnostic_generation,operationCode=13u64,phaseCode=6u64,outcomeCode=2u64,reasonCode=1u64),
                                PrnsEvent::Diagnostic(Diagnostic::ResourceAssembled{total_size_bytes,..})=>tracing::info!(target:"cache::diagnostics",nodeGeneration=diagnostic_generation,operationCode=13u64,phaseCode=6u64,outcomeCode=1u64,reasonCode=0u64,bytes=*total_size_bytes),
                                _=>{}
                            }
                            let ev = match event {
                                PrnsEvent::Diagnostic(Diagnostic::AnnounceHeard {
                                    destination,
                                    source_interface,
                                    ..
                                }) => Ev::Announce {
                                    destination,
                                    iface: source_interface,
                                    via: match source_interface.kind() {
                                        Some(InterfaceKind::AutoWifi | InterfaceKind::WifiPeer) => Via::Wifi,
                                        Some(InterfaceKind::BluetoothAuto | InterfaceKind::BluetoothPeer) => Via::Bluetooth,
                                        _ => Via::Other,
                                    },
                                },
                                PrnsEvent::Diagnostic(Diagnostic::PeerIdentified {
                                    link_id,
                                    identity,
                                }) => Ev::Identified {
                                    link: link_id,
                                    identity,
                                },
                                PrnsEvent::Diagnostic(Diagnostic::LinkClosed { link_id, reason }) => Ev::Closed {
                                    link: link_id,
                                    reason: match reason {
                                        LinkClosedReason::Timeout => "timeout (nothing heard on it for too long)",
                                        LinkClosedReason::PeerClosed => "closed by the other device",
                                        LinkClosedReason::LocallyClosed => "closed on this device",
                                        _ => "closed (bad round trip message)",
                                    },
                                },
                                PrnsEvent::Diagnostic(Diagnostic::LinkEstablished(e)) => Ev::Established {
                                    link: e.link_id,
                                    rtt_ms: e.rtt_millis,
                                    attached_interface: e.attached_interface,
                                },
                                PrnsEvent::Message(Message::Request {
                                    destination: request_destination,
                                    link_id,
                                    request_id,
                                    requester,
                                    path_hash,
                                    rtt,
                                    data,
                                    ..
                                }) => Ev::Request {
                                    observed:std::time::Instant::now(),
                                    destination: request_destination,
                                    token: RespondToken {
                                        link_id,
                                        request_id,
                                        rtt,
                                    },
                                    requester,
                                    path: path_hash,
                                    data: data.to_vec(),
                                },
                                PrnsEvent::Message(Message::ChannelMessage {
                                    link_id,
                                    message_type,
                                    data,
                                }) if message_type == NOTIFY_TYPE => Ev::Notify {
                                    observed:std::time::Instant::now(),
                                    link: link_id,
                                    data: data.to_vec(),
                                },
                                PrnsEvent::Message(Message::ChannelMessage {
                                    link_id,
                                    message_type,
                                    data,
                                }) if message_type == nearby::PAIR_TYPE => Ev::Pair {
                                    link: link_id,
                                    data: data.to_vec(),
                                },
                                PrnsEvent::Message(Message::Delivered(personal_rns::routing::delivery::Delivery::Single(d)))
                                    if d.destination == lxmf_dest => Ev::Lxmf { data: d.plaintext.to_vec() },
                                _ => return,
                            };
                            let _ = tx.send(ev);
                        },
                        interfaces: move |node: &PrnsNodeHandle| {
                            for (a, relays) in &clients {
                                // cache: group-only-links (step 4). A TCP hub is never relayed for (`relays` is true only for the test carriers
                                // that stand in for Wi-Fi and Bluetooth).
                                let policy = tcp_policy(!ingress_control, false, *relays);
                                node.attach(TcpClientInterface::with_policy(a.clone(), policy, ReconnectPolicy::STANDARD));
                            }
                            if let Some(w) = wifi_auto {
                                node.attach(w);
                            }
                        },
                        persistence: NoPersistence,
                    })
                    // A validated announce, with the identity it was made by: a `cache.pair.v1` destination is recognised
                    // by recomputing its hash from that identity, so nothing is contacted until it matches.
                    .with_accepted_announce_observer(move |obs| {
                        #[cfg(feature = "test-hooks")]
                        diag_push(format!("accepted announce {:?} hops {} from {:?}", obs.destination, obs.hops.0, obs.source_interface));
                        let is_pair = personal_rns::routing::announce::derive_single_destination_hash(
                            &obs.announced_identity,
                            APP_NAME,
                            nearby::PAIR_ASPECTS,
                        )
                        .is_ok_and(|d| d == obs.destination);
                        let is_sync = personal_rns::routing::announce::derive_single_destination_hash(&obs.announced_identity, APP_NAME, ASPECTS)
                            .is_ok_and(|d| d == obs.destination);
                        if is_sync {
                            let _ = observer_tx.send(Ev::SyncAnnounce { destination: obs.destination });
                        }
                        if is_pair {
                            let _ = observer_tx.send(Ev::PairAnnounce {
                                destination: obs.destination,
                                via: match obs.source_interface.kind() {
                                    Some(InterfaceKind::AutoWifi | InterfaceKind::WifiPeer) => Via::Wifi,
                                    Some(InterfaceKind::BluetoothAuto | InterfaceKind::BluetoothPeer) => Via::Bluetooth,
                                    _ => Via::Other,
                                },
                                hops: obs.hops.0,
                            });
                        }
                    });
                    // Routes kept from the last run go back before the node runs (each is verified again as it lands, and lands as if its
                    // interface had just gone: it expires on Reticulum's own clock unless the interface comes back).
                    let mut node = node;
                    let mut restore = route_store::RestoreReport::default();
                    let mut route_store = None;
                    if let Some((origin, store)) = route_state {
                        node = node.with_timeline_origin(origin);
                        let routes = node.seed_routes_from_store(&store);
                        node.seed_destination_identities_from_store(&store);
                        node.seed_tunnels_from_store(&store);
                        restore = route_store::RestoreReport {
                            restored: routes.seeded_count,
                            filtered: store.filtered().load(std::sync::atomic::Ordering::Relaxed),
                            refused: routes.refused_count,
                            dropped: routes.dropped_count,
                        };
                        route_store = Some(store);
                    }
                    let handle = node.handle();
                    let flusher = route_store.map(|store| Arc::new(route_store::RouteFlusher::new(handle.clone(), store)));
                    let mut guards = Vec::new();
                    let mut tcp_listeners = Vec::new();
                    for (a, relays) in &listens {
                        // cache: group-only-links (step 4). A hub's connections are non-transport interfaces: nothing is relayed over them.
                        let policy = tcp_policy(false, false, *relays);
                        let bound = tokio::select! {
                            _ = &mut stop_rx => return,
                            result = TcpServer::bind_with_policy(a.as_str(), policy) => result,
                        };
                        match bound {
                            Ok(s) => {
                                match s.local_addr() {
                                    Ok(addr) => tcp_listeners.push(addr),
                                    Err(e) => {
                                        let _ = ready_tx.send(Err(anyhow!("cannot inspect listener {a}: {e}")));
                                        return;
                                    }
                                }
                                guards.push(handle.supervise(s));
                            },
                            Err(e) => {
                                let _ = ready_tx.send(Err(anyhow!("cannot listen on {a}: {e}")));
                                return;
                            }
                        }
                    }
                    #[cfg(feature = "rnode")]
                    let mut rnode_attachments = None;
                    #[cfg(feature = "rnode")]
                    if let Some(plan) = &rnode_plan {
                        let ids = rnode_ids_thread.clone();
                        let mut on_outcome = |outcome| match outcome {
                            personal_rns::from_plan::PlanOutcome::Up { id, .. } => ids.lock().unwrap().push(id),
                            personal_rns::from_plan::PlanOutcome::Failed { error, .. } => {
                                eprintln!("cache_rns: an RNode interface did not start: {error}")
                            }
                        };
                        rnode_attachments = Some(tokio::select! {
                            _ = &mut stop_rx => return,
                            attached = personal_rns::from_plan::attach_plan(&handle, plan, &mut on_outcome) => attached,
                        });
                    }
                    if ready_tx.send(Ok((handle, tcp_listeners, flusher.clone(), restore))).is_err() {
                        return;
                    }
                    // On stop the routes are written while the engine is still live (run_until), within a short time.
                    let ran = node
                        .run_until(async move {
                            let _ = stop_rx.await;
                            if let Some(f) = flusher {
                                f.flush_at_stop().await;
                            }
                        })
                        .await;
                    if let Err(e) = ran {
                        eprintln!("cache_rns: the node stopped: {e:?}");
                    }
                    drop(guards);
                    #[cfg(feature = "rnode")]
                    drop(rnode_attachments);
                });
            })
            .context("cannot start the Reticulum thread")?;
        let reactor = Reactor { stop: Some(stop_tx), thread: Some(thread), scope };
        let (handle, tcp_listeners, routes, route_restore) = ready_rx
            .await
            .map_err(|_| anyhow!("the Reticulum thread ended at start"))??;

        let open: HashSet<String> = cfg.open_paths.iter().cloned().collect();
        let mut paths: Vec<(RequestPathHash, String)> = Vec::new();
        let mut all_paths = cfg.paths.clone();
        all_paths.push(HELLO_PATH.to_string());
        if cfg.blobs.is_some() {
            all_paths.push(blobs::BLOB_PATH.to_string());
        }
        let store = cfg.blobs.clone();
        for p in &all_paths {
            let policy = if open.contains(p) || p == HELLO_PATH {
                RequestPolicy::AllowAll
            } else {
                RequestPolicy::RequireIdentified
            };
            handle
                .register_request_path(me, p, policy)
                .await
                .map_err(|e| anyhow!("cannot register {p}: {e:?}"))?;
            paths.push((RequestPathHash::of(p), p.clone()));
        }
        let mut tasks: Vec<tokio::task::JoinHandle<()>> = Vec::new();
        // Start these only after the last fallible await in startup.
        if let Some(f) = routes.clone() {
            tasks.push(tokio::spawn(async move {
                loop {
                    tokio::time::sleep(route_store::ROUTE_FLUSH_EVERY).await;
                    if let Err(e) = f.flush().await {
                        eprintln!("cache_rns: {e}");
                    }
                }
            }));
        }
        let my_identity = identity_hash_for(&cfg.device);

        let peers_dest: Arc<Mutex<Vec<DestinationHash>>> =
            Arc::new(Mutex::new(cfg.peers.iter().filter_map(|(_, d)| *d).collect()));
        let nearby = nearby::Nearby::new(
            nearby_state.clone(),
            handle.clone(),
            cfg.device.clone(),
            me,
            handler.clone(),
            wifi_status.clone(),
            cfg.pair_local_tcp,
            pool,
            peers_dest.clone(),
        );
        tasks.push(nearby.start_tick());

        {
            for (_, d) in cfg.peers.iter() {
                if let Some(d) = d {
                    prns_core::routing::links::establish::via::register(scope, d);
                }
            }
        }
        let state = Arc::new(Mutex::new(State {
            scope,
            entry_roaming: cfg.entry_mode_roaming,
            handler: Some(handler.clone()),
            peers: cfg.peers.iter().map(|(p, _)| *p.as_bytes()).collect(),
            members: member_table(&cfg.members).0,
            member_by_delivery: member_table(&cfg.members).1,
            group_destinations: group_destinations(&cfg.members),
            destination_of: cfg
                .peers
                .iter()
                .filter_map(|(p, d)| d.map(|d| (*p.as_bytes(), d)))
                .collect(),
            ..Default::default()
        }));

        let reach_gap_ms = Arc::new(std::sync::atomic::AtomicU64::new(u64::MAX));
        let path_every_ms = Arc::new(std::sync::atomic::AtomicU64::new(PATH_EVERY.as_millis() as u64));
        let speeds = Speeds::new();
        // Events: heard announces, identities on links, hellos, requests, notifications.
        {
            let reach_gap_ms = reach_gap_ms.clone();
            let state = state.clone();
            let handle = handle.clone();
            let nearby = nearby.clone();
            let speeds = speeds.clone();
            tasks.push(tokio::spawn(async move {
                while let Some(ev) = rx.recv().await {
                    match ev {
                        Ev::RecoveredRequest { peer, observed } => {
                            let recovered = {
                                let mut s = state.lock().unwrap();
                                s.peers.contains(peer.as_bytes()) && clear_observed_down(&mut s.down, peer.as_bytes(), Some(&observed))
                            };
                            // Keep recovery callbacks on this event task and outside the state lock, as for announces.
                            if recovered { handler.reachable(peer); }
                        }
                        Ev::Announce { destination, via, iface } => {
                            // A frame that passed the interface's IFAC check and parsed as an announce: on an entry point that is
                            // the proof the network name and passphrase match.
                            let via = {
                                let mut s = state.lock().unwrap();
                                match s.iface_entry.get(&iface).cloned() {
                                    Some(id) => {
                                        if let Some(slot) = s.entries.get_mut(&id) {
                                            slot.t.valid = true;
                                        }
                                        Via::Entry(id)
                                    }
                                    None => via,
                                }
                            };
                            if destination == me {
                                continue;
                            }
                            // An announce proves nothing about who sent it (it is empty): it only says a stored
                            // destination can be reached, and on what.
                            // The state lock is held in this block only (a guard may not live across the awaits below).
                            let online_ifaces: HashSet<InterfaceId> = handle
                                .interfaces()
                                .iter()
                                .filter(|i| matches!(i.connection, ConnectionState::Connected | ConnectionState::Degraded))
                                .map(|i| i.id)
                                .collect();
                            let (hit, again, moved) = {
                            let mut s = state.lock().unwrap();
                            let hit = s
                                .destination_of
                                .iter()
                                .find(|(_, d)| **d == destination)
                                .map(|(k, _)| *k);
                            let mut again = None;
                            let mut moved = None;
                            if let Some(k) = hit {
                                moved = hear_announce(&mut s, k, via, iface, &online_ifaces);
                                // An announce or path response from a device whose tries ran out starts them again.
                                s.wake_gave_up(Some(&k));
                                let now = std::time::Instant::now();
                                // Production has no silence-only recovery: a six-hour refresh is normal.
                                // Explicit test overrides retain the old short-gap fixture seam.
                                let previous = s.last_announce.insert(k, now);
                                let late = cfg!(feature = "test-hooks") && previous.is_some_and(|t| now.duration_since(t).as_millis() as u64 > reach_gap_ms.load(std::sync::atomic::Ordering::Relaxed));
                                let was_down = s.down.remove(&k).is_some();
                                if late || was_down {
                                    again = Some(k);
                                }
                            }
                            (hit, again, moved)
                            };
                            // The route moved to another interface: the link's class follows it (first hop and Bluetooth flag, in place).
                            if let (Some(_), Some(k)) = (&moved, hit) {
                                let _ = tokio::time::timeout(Duration::from_secs(2), follow_route(&handle, &speeds, k, destination)).await;
                            }
                            if let Some(((now, was), k)) = moved.zip(hit).and_then(|(m, k)| Some((m, PublicKey::from_bytes(&k).ok()?))) {
                                // Prns's event does not say whether this announce answered a path request.
                                handler.route_moved(k, &now, &was, RouteFrom::Announce);
                            }
                            if let Some(k) = again.and_then(|k| PublicKey::from_bytes(&k).ok()) {
                                handler.reachable(k);
                            }
                        }
                        Ev::Identified { link, identity } => {
                            state
                                .lock()
                                .unwrap()
                                .identity_on_link
                                .insert(link, identity);
                        }
                        Ev::PairAnnounce { destination, via, hops } => nearby.on_announce(destination, via, hops),
                        Ev::SyncAnnounce { destination } => {
                            if destination != me {
                                let mut s = state.lock().unwrap();
                                let now = std::time::Instant::now();
                                s.heard_sync.retain(|_, t| now.duration_since(*t) < HEARD_SYNC_TTL);
                                if s.heard_sync.len() >= HEARD_SYNC_MAX && !s.heard_sync.contains_key(destination.as_bytes()) {
                                    if let Some(old) = s.heard_sync.iter().min_by_key(|(_, t)| **t).map(|(d, _)| *d) {
                                        s.heard_sync.remove(&old);
                                    }
                                }
                                let prior = s.heard_sync.insert(*destination.as_bytes(), now);
                                let group_reachable = s.group_destinations.contains(destination.as_bytes())
                                    && prior.is_none_or(|time| now.duration_since(time) > Duration::from_secs(5));
                                drop(s);
                                if group_reachable {
                                    handler.group_reachable();
                                }
                            }
                        }
                        Ev::Pair { link, data } => nearby.on_message(link, &data),
                        Ev::Lxmf { data } => {
                            if let Some((id, rid, dev, payload)) = read_lxmf(&state, lxmf_dest, &data) {
                                handler.lxmf_message(id, rid, dev, payload);
                            }
                        }
                        Ev::Established { link, rtt_ms, attached_interface } => {
                            let epoch = epoch_of(&handle, attached_interface);
                            let mut s = state.lock().unwrap();
                            let via=via_interface(&s,attached_interface);
                            s.link_via.entry(link).or_insert(via);
                            s.link_iface.entry(link).or_insert(attached_interface);
                            if let Some(e) = epoch {
                                s.link_epoch.entry(link).or_insert(e);
                            }
                            s.link_info
                                .entry(link)
                                .and_modify(|i| i.1 = Some(rtt_ms))
                                .or_insert((std::time::Instant::now(), Some(rtt_ms)));
                            // The opener's RTT packet can arrive after its hello checked out: the round trip time is this
                            // end's measure of the other device's link either way.
                            let who = s.verified.get(&link).map(|(d, _)| *d);
                            drop(s);
                            if let Some(k) = who.and_then(|d| PublicKey::from_bytes(&d).ok()) {
                                speeds.set_accepted_rtt(&k, rtt_ms);
                            }
                        }
                        Ev::Closed { link, reason } => {
                            nearby.on_link_closed(link);
                            let mut s = state.lock().unwrap();
                            // Which linked device it was (an unlinked or unknown one is not logged), and how long it was open.
                            let who = s
                                .link_to
                                .iter()
                                .find(|(_, l)| **l == link)
                                .map(|(k, _)| *k)
                                .or_else(|| s.verified.get(&link).map(|(k, _)| *k));
                            let info = s.link_info.remove(&link);
                            // A closure the supervisor already reported (it closed the link itself) is not reported again.
                            let already = s.closed_reported.remove(&link);
                            // The link this device was using closed (the other end, a timeout): it is made again at once, rather
                            // than when the next request finds it dead.
                            let lost = who.filter(|k| s.link_to.get(k) == Some(&link));
                            if let Some(k) = lost {
                                s.link_to.remove(&k);
                                s.down.insert(k, Arc::new(()));
                                s.arm_relink(k);
                            }
                            s.forget_closed_link(link);
                            drop(s);
                            if lost.is_some() {
                                handler.links_lost();
                            }
                            if let Some(k) = who.and_then(|k| PublicKey::from_bytes(&k).ok()).filter(|_| !already) {
                                handler.link_closed(k, reason, info.map(|(t, _)| t.elapsed().as_secs()), info.and_then(|(_, r)| r));
                            }
                        }
                        Ev::Request {
                            observed,
                            token,
                            destination,
                            requester,
                            path,
                            data,
                        } => {
                            if nearby.owns(destination) {
                                nearby.on_request(token, destination, path, data);
                                continue;
                            }
                            // A request arriving is a sign the link is alive (the idle probe leaves it alone).
                            state.lock().unwrap().touch_link(token.link_id);
                            let Some(name) = paths
                                .iter()
                                .find(|(h, _)| *h == path)
                                .map(|(_, n)| n.clone())
                            else {
                                continue;
                            };
                            let identity = {
                                let s = state.lock().unwrap();
                                requester.or_else(|| s.identity_on_link.get(&token.link_id).copied())
                            };
                            #[cfg(feature="diagnostics")]
                            let diagnostic_link_token=diagnostic_link(&state,token.link_id);
                            #[cfg(feature="diagnostics")]
                            let provider_span=request_diagnostics::provider_span(diagnostic_generation,if name==HELLO_PATH{11}else{12},diagnostic_request_kind(&name),diagnostic_link_token);
                            #[cfg(feature="diagnostics")]
                            let observe_provider=!provider_span.is_disabled();
                            #[cfg(feature="diagnostics")]
                            let _provider_scope=provider_span.enter();
                            if name == HELLO_PATH {
                                #[cfg(test)]
                                let setup_test={state.lock().unwrap().setup_test.clone()};
                                #[cfg(test)]
                                if let Some(hook) = setup_test {
                                    hook.links.lock().unwrap().push(token.link_id);
                                    if hook.calls.fetch_add(1,std::sync::atomic::Ordering::SeqCst)==0 {
                                        if !hook.defer_hello_reply.load(std::sync::atomic::Ordering::SeqCst) {hook.entered.notify_one();}
                                        if hook.hold {hook.release.acquire().await.unwrap().forget();}
                                    }
                                    if hook.reject.load(std::sync::atomic::Ordering::SeqCst) {handle.respond_bytes(token,NOT_LINKED);continue;}
                                }
                                // The first message on a link: the device key and its signature over the identity the
                                // link proved. Anything that does not check out gets no answer at all.
                                // The one exception: a device that used to be linked and whose hello is signed correctly
                                // is told "not linked" (so it can learn it was unlinked).
                                let mut _verdict=ProviderVerdict::MissingIdentity;
                                let mut opened_in: Option<([u8; 32], String, Option<u64>)> = None;
                                let reply = identity.and_then(|id| {
                                    let Some((device,sig))=parse_hello(&data) else { _verdict=ProviderVerdict::MalformedHello; return None; };
                                    let mut s = state.lock().unwrap();
                                    if !check_vouch(&device, &id, &sig) {
                                        _verdict=ProviderVerdict::InvalidSignature;
                                        return None;
                                    }
                                    if s.peers.contains(device.as_bytes()) {
                                        _verdict=ProviderVerdict::CurrentPeerAccepted;
                                        let first = s.verified.insert(token.link_id, (*device.as_bytes(), id)).is_none();
                                        if first {
                                            let label = s.link_iface.get(&token.link_id).map_or("an unknown interface".to_string(), |i| iface_label(&s, *i));
                                            opened_in = Some((*device.as_bytes(), label, s.link_info.get(&token.link_id).and_then(|i| i.1)));
                                        }
                                        // The round trip time this link came up with is this end's measure of the device's link.
                                        if let Some((up, Some(ms))) = s.link_info.get(&token.link_id).copied() {
                                            speeds.set_accepted_rtt_at(&device, ms, up);
                                        }
                                        Some(&b"ok"[..])
                                    } else if s.former.contains(device.as_bytes()) {
                                        _verdict=ProviderVerdict::FormerPeerNotLinked;
                                        if s.members.contains_key(device.as_bytes()) {
                                            s.verified_members.insert(token.link_id, (*device.as_bytes(), id));
                                            Some(GROUP_ONLY)
                                        } else {
                                            Some(NOT_LINKED)
                                        }
                                    } else if s.members.contains_key(device.as_bytes()) {
                                        // Not linked, but in a group roster: the hello is answered, and the link may use the group paths only.
                                        _verdict=ProviderVerdict::MemberAccepted;
                                        s.verified_members.insert(token.link_id, (*device.as_bytes(), id));
                                        Some(&b"ok"[..])
                                    } else {
                                        _verdict=ProviderVerdict::UnknownPeerSilentDrop;
                                        None
                                    }
                                });
                                if let Some((device, label, rtt)) = opened_in {
                                    let rtt = rtt.map_or(String::new(), |r| format!(", rtt {r} ms"));
                                    link_event(&Some(handler.clone()), Some(&device), "link to", &format!("opened on {label}{rtt}, opened by the other device"));
                                }
                                #[cfg(feature="diagnostics")]
                                if observe_provider { request_diagnostics::provider(11,_verdict,diagnostic_link_token); }
                                if matches!(_verdict,ProviderVerdict::CurrentPeerAccepted) {
                                    let proof={let st=state.lock().unwrap();st.verified.get(&token.link_id).and_then(|(device,_)|PublicKey::from_bytes(device).ok()).map(|peer|(peer,st.link_via.get(&token.link_id).cloned()))};
                                    if let Some((peer,via))=proof {handler.authenticated_contact(peer,via,observed);}
                                }
                                if let Some(reply) = reply {
                                    #[cfg(test)]
                                    if let Some(hook)=state.lock().unwrap().setup_test.clone().filter(|h|h.defer_hello_reply.swap(false,std::sync::atomic::Ordering::SeqCst)) {
                                        *hook.deferred_hello_reply.lock().unwrap()=Some((handle.clone(),token,reply.to_vec()));
                                        hook.entered.notify_one();
                                        continue;
                                    }
                                    let _submitted = handle.respond_bytes(token, reply).is_some();
                                    #[cfg(feature="diagnostics")]
                                    if observe_provider { request_diagnostics::submission(11,_submitted,diagnostic_link_token); }
                                }
                                #[cfg(feature="diagnostics")]
                                if observe_provider { request_diagnostics::provider_done(11,diagnostic_link_token); }
                                continue;
                            }
                            let asker = {
                                let s = state.lock().unwrap();
                                verified_device(&s, &token.link_id, identity)
                                    .map(Asker::Linked)
                                    .or_else(|| verified_member(&s, &token.link_id, identity, &name).map(Asker::Member))
                                    .unwrap_or(Asker::Unlinked)
                            };
                            // A member may use the group paths only: anything else is refused
                            // in silence, as an unlinked device is, except the paths marked open.
                            if matches!(asker, Asker::Member(_)) && !name.starts_with(GROUP_PATH_PREFIX) && !open.contains(&name) {
                                #[cfg(feature="diagnostics")]
                                if observe_provider { request_diagnostics::provider(12,ProviderVerdict::UnlinkedRequestSilentDrop,diagnostic_link_token); request_diagnostics::provider_done(12,diagnostic_link_token); }
                                continue;
                            }
                            if asker == Asker::Unlinked && !open.contains(&name) {
                                // A device whose hello verified on this link but that has since been unlinked is told
                                // "not linked" (its link predates the unlink, so no new hello will come).
                                let former = {
                                    let s = state.lock().unwrap();
                                    verified_former_device(&s, &token.link_id, identity)
                                };
                                let _verdict=if former{ProviderVerdict::FormerRequestNotLinked}else{ProviderVerdict::UnlinkedRequestSilentDrop};
                                #[cfg(feature="diagnostics")]
                                if observe_provider { request_diagnostics::provider(12,_verdict,diagnostic_link_token); }
                                if former {
                                    let _submitted=handle.respond_bytes(token, NOT_LINKED).is_some();
                                    #[cfg(feature="diagnostics")]
                                    if observe_provider { request_diagnostics::submission(12,_submitted,diagnostic_link_token); }
                                }
                                #[cfg(feature="diagnostics")]
                                if observe_provider { request_diagnostics::provider_done(12,diagnostic_link_token); }
                                // Otherwise no hello from a linked device, and not an open path: no answer at all.
                                continue;
                            }
                            if let Asker::Linked(peer)=asker {
                                let via=state.lock().unwrap().link_via.get(&token.link_id).cloned();
                                handler.authenticated_contact(peer,via,observed);
                            }
                            if name == blobs::BLOB_PATH && store.is_some() {
                                // Built in: only for linked devices (the path is never open). With no store given the path
                                // goes to the handler like any other (the interop test serves it with the pre-6a code).
                                let (Some(store), Asker::Linked(_)) = (store.clone(), asker) else {
                                    continue;
                                };
                                let handle = handle.clone();
                                let (handler, from) = (handler.clone(), match asker {
                                    Asker::Linked(p) => p,
                                    Asker::Member(_) | Asker::Unlinked => continue,
                                });
                                // Over the cellular connection while this device is metered, the class is held to Medium (the link the
                                // request came in on is the one that counts).
                                #[allow(unused_mut)]
                                let mut speed = {
                                    let s = state.lock().unwrap();
                                    metered_class(speeds.serve_speed(&from), s.metered, s.link_via.get(&token.link_id))
                                };
                                #[cfg(feature = "test-hooks")]
                                { speed = handler.test_serve_speed(speed); }
                                let state = state.clone();
                                let serve_speeds = speeds.clone();
                                // Counted on the link while it is served: a serving link is never probed, and a link the device
                                // moves away from stays open until the transfer is done.
                                let serving = link_supervisor::Inflight::new(&state, token.link_id);
                                let response=async move {
                                    let _serving = serving;
                                    if !handler.blobs_ready() {
                                        let _submitted=handle.respond_owned_bytes(token, blobs::not_ready()).is_some();
                                        #[cfg(feature="diagnostics")]
                                        if observe_provider { request_diagnostics::submission(12,_submitted,diagnostic_link_token); }
                                        #[cfg(feature="diagnostics")]
                                        if observe_provider { request_diagnostics::provider_done(12,diagnostic_link_token); }
                                        return;
                                    }
                                    let want = blobs::decode_want(&data);
                                    if let Some((hash, start, end)) = want {
                                        // The class this end judges the link to be decides first, whatever the asker thinks of it.
                                        #[cfg(feature = "test-hooks")]
                                        let refused = handler.refuse_blobs();
                                        #[cfg(not(feature = "test-hooks"))]
                                        let refused = false;
                                        let refusal = if refused
                                            || (speed != Speed::Fast && speed.window_chunks().is_none_or(|w| end.saturating_sub(start) > w))
                                        {
                                            Some(blobs::TOO_SLOW)
                                        } else if end > start && end - start <= blobs::WINDOW_CHUNKS {
                                            handler.blob_access(from, hash, speed).refusal()
                                        } else {
                                            None
                                        };
                                        if let Some(reason) = refusal {
                                            let _submitted=handle.respond_owned_bytes(token, vec![reason]).is_some();
                                            #[cfg(feature="diagnostics")]
                                            if observe_provider { request_diagnostics::submission(12,_submitted,diagnostic_link_token); }
                                            #[cfg(feature="diagnostics")]
                                            if observe_provider { request_diagnostics::provider_done(12,diagnostic_link_token); }
                                            return;
                                        }
                                        if end > start && end - start <= blobs::WINDOW_CHUNKS {
                                            handler.served(from, hash, end.saturating_mul(blobs::CHUNK));
                                        }
                                    }
                                    // The most this file may be for the route the asker's windows come back by: the entry point it comes in
                                    // through has a cap, and a bigger file is not served over it, whatever the asker thinks of it.
                                    let cap = asker_cap(&handle, &state, from).await;
                                    let access = || want
                                        .filter(|(_, start, end)| end > start && end - start <= blobs::WINDOW_CHUNKS)
                                        .and_then(|(hash, _, _)| handler.blob_access(from, hash, speed).refusal());
                                    let mut reply = match access() {
                                        Some(reason) => vec![reason],
                                        None => blobs::serve_window(&store, &data, speed, cap).await,
                                    };
                                    // Bluetooth airtime on the serving side: the wire has no shorter reply, so a window is paced instead.
                                    // It is answered after the wait that leaves the link its duty for other Bluetooth use (headphones).
                                    if reply.first() == Some(&blobs::OK) && serve_speeds.is_bluetooth(&from) {
                                        let wait = serve_speeds.ble_serve_pace(&from, reply.len() as u64);
                                        if !wait.is_zero() { tokio::time::sleep(wait).await; }
                                    }
                                    if reply.first() == Some(&blobs::OK) {
                                        if let Some(reason) = access() {
                                            reply = vec![reason];
                                        }
                                    }
                                    if let (Some((hash, _, _)), true) = (want, reply.first() == Some(&blobs::OVER_CAP)) {
                                        handler.refused_over_cap(from, hash);
                                    }
                                    if let (Some((hash, _, _)), true) = (want, reply.first() == Some(&blobs::MISSING)) {
                                        handler.answered_missing(from, hash);
                                    }
                                    if let (Some((hash, _, end)), Some(&blobs::OK)) = (want, reply.first()) {
                                        handler.served(from, hash, end.saturating_mul(blobs::CHUNK));
                                    }
                                    let _submitted=handle.respond_owned_bytes(token, reply).is_some();
                                    #[cfg(feature="diagnostics")]
                                    if observe_provider { request_diagnostics::submission(12,_submitted,diagnostic_link_token); }
                                    #[cfg(feature="diagnostics")]
                                    if observe_provider { request_diagnostics::provider_done(12,diagnostic_link_token); }
                                };
                                #[cfg(feature="diagnostics")]
                                let response=response.instrument(provider_span.clone());
                                tokio::spawn(response);
                                continue;
                            }
                            if name.starts_with(GROUP_SYNC_PATH_PREFIX) {
                                let (Asker::Linked(peer) | Asker::Member(peer)) = asker else { continue };
                                let (class, pace) = (group_route(&handle, &state, token.link_id, None),
                                    name.ends_with("/window") || name.ends_with("/list") || name.ends_with("/changes")
                                    || name.ends_with("/settings") || name.ends_with("/keys"));
                                #[cfg(feature = "test-hooks")]
                                let route = GroupRoute { speed: handler.test_serve_speed(class.speed), ..class };
                                #[cfg(not(feature = "test-hooks"))]
                                let route = class;
                                let serving = link_supervisor::Inflight::new(&state, token.link_id);
                                let (handler, handle, speeds, state) = (handler.clone(), handle.clone(), speeds.clone(), state.clone());
                                let response = async move {
                                    let _serving = serving;
                                    let reply = match handler.group_data(asker, route, &name, data).await {
                                        Ok(reply) => {
                                            if route.bluetooth && pace {
                                                let wait = speeds.ble_serve_pace(&peer, reply.body.len() as u64);
                                                if !wait.is_zero() { tokio::time::sleep(wait).await; }
                                            }
                                            let after = group_route(&handle, &state, token.link_id, None);
                                            if after.speed >= class.speed
                                                && after.byte_cap.unwrap_or(u64::MAX) >= class.byte_cap.unwrap_or(u64::MAX)
                                                && (!after.bluetooth || class.bluetooth)
                                                && (reply.still_allowed)()
                                            {
                                                reply.body
                                            } else {
                                                b"error: group sync refused".to_vec()
                                            }
                                        }
                                        Err(e) => format!("error: {e}").into_bytes(),
                                    };
                                    let _submitted = handle.respond_owned_bytes(token, reply).is_some();
                                    #[cfg(feature="diagnostics")]
                                    if observe_provider {
                                        request_diagnostics::submission(12, _submitted, diagnostic_link_token);
                                        request_diagnostics::provider_done(12, diagnostic_link_token);
                                    }
                                };
                                #[cfg(feature="diagnostics")]
                                let response = response.instrument(provider_span.clone());
                                tokio::spawn(response);
                                continue;
                            }
                            let handler = handler.clone();
                            let handle = handle.clone();
                            let speed = match asker {
                                Asker::Linked(p) => speeds.serve_speed(&p),
                                Asker::Member(_) => group_route(&handle, &state, token.link_id, None).speed,
                                Asker::Unlinked => Speed::Fast,
                            };
                            let serving = link_supervisor::Inflight::new(&state, token.link_id);
                            let response=async move {
                                let _serving = serving;
                                let reply = match handler.request_at(asker, speed, &name, data).await {
                                    Ok(r) => r,
                                    Err(e) => format!("error: {e}").into_bytes(),
                                };
                                let _submitted=handle.respond_bytes(token, &reply).is_some();
                                #[cfg(feature="diagnostics")]
                                if observe_provider { request_diagnostics::submission(12,_submitted,diagnostic_link_token); }
                                #[cfg(feature="diagnostics")]
                                if observe_provider { request_diagnostics::provider_done(12,diagnostic_link_token); }
                            };
                            #[cfg(feature="diagnostics")]
                            let response=response.instrument(provider_span.clone());
                            tokio::spawn(response);
                        }
                        Ev::Notify { link, data, observed } => {
                            state.lock().unwrap().touch_link(link);
                            let from = {
                                let s = state.lock().unwrap();
                                let id = s.identity_on_link.get(&link).copied();
                                verified_device(&s, &link, id)
                            };
                            if let Some(from) = from {
                                let via=state.lock().unwrap().link_via.get(&link).cloned();
                                handler.authenticated_contact(from,via,observed);
                                handler.notify(from, data);
                            }
                        }
                    }
                }
            }));
        }

        // One fair scheduled probe at a time, with per-destination backoff and a global
        // constrained-carrier floor. Explicit request-driven discovery remains prompt.
        {
            let handle = handle.clone();
            let state = state.clone();
            let schedule = schedule.clone();
            let speeds = speeds.clone();
            let path_every_ms = path_every_ms.clone();
            tasks.push(tokio::spawn(async move {
                // At most one new probe per opportunity; a slow destination cannot block a
                // different peer's next opportunity. Dropping the owner cancels all children.
                let mut work = tokio::task::JoinSet::new();
                loop {
                    while work.try_join_next().is_some() {}
                    let missing: Vec<DestinationHash> = {
                        let s = state.lock().unwrap();
                        s.destination_of.iter().filter(|(k, _)| !s.heard.contains_key(*k)).map(|(_, d)| *d).collect()
                    };
                    let selected = {
                        let mut policy = schedule.lock().unwrap();
                        if !policy.is_node(schedule_generation) { break; }
                        if work.len() < 3 { policy.probe(&missing, std::time::Instant::now()) } else { None }
                    };
                    if let Some((destination, version)) = selected {
                        let peer = state.lock().unwrap().destination_of.iter().find(|(_, d)| **d == destination).map(|(k, _)| *k);
                        let (handle, state, schedule, speeds) = (handle.clone(), state.clone(), schedule.clone(), speeds.clone());
                        work.spawn(async move {
                            let success = match peer {
                                Some(k) => find_path(&handle, &state, &speeds, k, destination).await,
                                None => false,
                            };
                            schedule.lock().unwrap().probed(destination, version, std::time::Instant::now(), success);
                        });
                    }
                    let from = std::time::Instant::now();
                    while from.elapsed() < Duration::from_millis(path_every_ms.load(std::sync::atomic::Ordering::Relaxed)) {
                        tokio::time::sleep(Duration::from_millis(200)).await;
                        // Connect/recovery refreshes are durable queued work, independent of the
                        // routine interval. Recheck on the existing bounded poll, never bypassing
                        // admission floors or letting an old node drain its replacement's queue.
                        let policy = schedule.lock().unwrap();
                        if !policy.is_node(schedule_generation) || policy.refresh_due(std::time::Instant::now()) {
                            break;
                        }
                    }
                }
            }));
        }

        // The entry points given at start; later changes come through `set_entry_points`.
        let entry_salt: [u8; 32] = rand::random();
        let first: Vec<EntryPoint> = cfg
            .interfaces
            .iter()
            .filter_map(|i| if let Iface::Entry(e) = i { Some(e.clone()) } else { None })
            .collect();
        if !first.is_empty() {
            apply_entries(&handle, &state, &entry_salt, &first);
        }
        // Entry point status, the announce when one connects, and the path requests that follow.
        {
            let handle = handle.clone();
            let state = state.clone();
            tasks.push(tokio::spawn(entry_monitor(handle, state, me, lxmf_dest, schedule.clone(), schedule_generation, rnode_ids.clone())));
        }

        // cache: group-only-links (step 3). The day turns without a call from anyone: the Wi-Fi groups are worked out again every so often.
        {
            let wifi_groups = wifi_groups.clone();
            tasks.push(tokio::spawn(async move {
                loop {
                    tokio::time::sleep(wifi_groups::REFRESH_EVERY).await;
                    wifi_groups.apply();
                }
            }));
        }

        let mut node = RnsNode {
            #[cfg(feature="diagnostics")]
            diagnostic_generation,
            handle,
            #[cfg(test)]
            automatic_close_submissions: std::sync::atomic::AtomicUsize::new(0),
            me,
            lxmf_dest,
            my_identity,
            device: cfg.device.clone(),
            wifi: wifi_status,
            wifi_groups,
            tcp_listeners,
            #[cfg(feature = "rnode")]
            rnode_ifaces: rnode_ids,
            nearby,
            peers_dest,
            state,
            schedule,
            schedule_generation,
            recovery_tx,
            entry_salt,
            speeds,
            reach_gap_ms,
            path_every_ms,
            iface_sig: Mutex::new(None),
            link_setups: Arc::default(),
            #[cfg(test)] setup_closes:Arc::default(),
            iface_gen: std::sync::atomic::AtomicU64::new(0),
            tasks,
            connector_active:Arc::new(std::sync::atomic::AtomicBool::new(true)),
            routes,
            route_restore,
            reactor: Mutex::new(reactor),
            meet: prns_core::interfaces::bluetooth_auto::MeetHandle::new(),
            nearby_state,
        };
        // Keeps each device's link on the best interface ([`link_supervisor`]).
        let linker = node.linker();
        node.tasks.push(tokio::spawn(link_supervisor::run(linker, me, lxmf_dest, node.schedule.clone(), schedule_generation)));
        node.refresh_relay_allowlist(); // cache: group-only-links (members across a hub)
        Ok(node)
    }

    /// cache: group-only-links (members across a hub). Tells the router which destinations it may relay for across a TCP hub: the
    /// node's own sync devices, the current group members' sync destinations and their lxmf.delivery destinations (group positions
    /// are LXMF messages). Everything else that arrives on a hub is never relayed. Called whenever the peers, the members or the
    /// circles change.
    fn refresh_relay_allowlist(&self) {
        let (scope, destinations): (u64, Vec<DestinationHash>) = {
            let s = self.state.lock().unwrap();
            let own = s.destination_of.values().copied();
            let members = s.group_destinations.iter().filter_map(|d| DestinationHash::from_slice(d));
            let delivery = s.member_by_delivery.keys().filter_map(|k| DestinationHash::from_slice(k));
            (s.scope, own.chain(members).chain(delivery).collect())
        };
        prns_core::routing::links::establish::via::set_member_destinations(scope, &destinations);
    }

    /// Actual bound addresses of explicit TCP listeners, including the port
    /// assigned by the OS when configuration requests port zero.
    pub fn tcp_listen_addresses(&self) -> &[std::net::SocketAddr] {
        &self.tcp_listeners
    }

    /// How many RNode interfaces came up.
    #[cfg(feature = "rnode")]
    pub fn rnode_count(&self) -> usize {
        self.rnode_ifaces.lock().unwrap().len()
    }

    /// What this node knows of each linked device's link speed ([`speed`]).
    pub fn speeds(&self) -> Arc<Speeds> {
        self.speeds.clone()
    }

    /// Whether this device is on mobile data with downloads over it not allowed. Takes effect for the next window of every
    /// transfer, in flight or not, and for what this device serves.
    pub fn set_metered(&self, metered: bool) {
        self.state.lock().unwrap().metered = metered;
    }

    /// The class for what this device asks of `peer` ([`Speeds::ask_speed`]), held to Medium while metered when the link in use
    /// goes out through an entry point (the cellular connection). Read before each window of a file.
    pub fn ask_speed(&self, peer: &PublicKey) -> Speed {
        let class = self.speeds.ask_speed(peer);
        let s = self.state.lock().unwrap();
        let via = s.link_to.get(peer.as_bytes()).and_then(|l| s.link_via.get(l)).or_else(|| s.heard.get(peer.as_bytes()));
        metered_class(class, s.metered, via)
    }

    pub fn destination(&self) -> DestinationHash {
        self.me
    }

    /// Replaces the list of linked devices (each with its stored destination, when known).
    pub fn set_peers(&self, peers: &[(PublicKey, Option<DestinationHash>)]) {
        let mut registry=self.link_setups.lock().unwrap();
        let gone:Vec<_>=registry.keys().filter(|key|!peers.iter().any(|(peer,_)|peer.as_bytes()==*key)).copied().collect();
        let retired:Vec<_>=gone.into_iter().filter_map(|key|registry.remove(&key)).collect();
        let mut s = self.state.lock().unwrap();
        let before: Vec<DestinationHash> = s.destination_of.values().copied().collect();
        s.peers = peers.iter().map(|(p, _)| *p.as_bytes()).collect();
        let keep = s.peers.clone();
        // A destination already stored stays when the caller does not know it (None); a changed one is not heard yet.
        for (p, d) in peers {
            if let Some(d) = d {
                if s.destination_of.insert(*p.as_bytes(), *d) != Some(*d) {
                    s.heard.remove(p.as_bytes());
                    s.last_route.remove(p.as_bytes());
                }
            }
        }
        s.destination_of.retain(|k, _| keep.contains(k));
        {
            // The heard table keeps only what this node's linked devices are: registered here, dropped when no longer.
            use prns_core::routing::links::establish::via;
            let now: Vec<DestinationHash> = s.destination_of.values().copied().collect();
            for d in before.iter().filter(|d| !now.contains(d)) {
                via::unregister(s.scope, d);
            }
            for d in &now {
                via::register(s.scope, d);
            }
        }
        *self.peers_dest.lock().unwrap() = s.destination_of.values().copied().collect();
        s.heard.retain(|k, _| keep.contains(k));
        s.heard_iface.retain(|k, _| keep.contains(k));
        s.relink.retain(|k, _| keep.contains(k));
        s.gave_up.retain(|k| keep.contains(k));
        s.last_route.retain(|k, _| keep.contains(k));
        // `verified` is kept: `verified_device` checks the peer list, and an unlinked device's open link must still be
        // recognised (to answer it "not linked") until `set_former` says whether it is remembered.
        s.link_to.retain(|k, _| keep.contains(k));
        drop(s);drop(registry);
        self.refresh_relay_allowlist(); // cache: group-only-links
        for flight in retired{flight.retire();}
    }

    /// Tests only: how long without an announce makes a linked device reachable again.
    pub fn set_reach_gap(&self, d: Duration) {
        self.reach_gap_ms.store(d.as_millis() as u64, std::sync::atomic::Ordering::Relaxed);
    }

    /// Tests only: how often the periodic path request loop asks for the devices not heard yet (a long time leaves finding a path
    /// to the requests sent when an entry point connects).
    pub fn set_path_every(&self, d: Duration) {
        self.path_every_ms.store(d.as_millis() as u64, std::sync::atomic::Ordering::Relaxed);
    }

    /// Replaces the list of devices that used to be linked (not linked now): a signed hello from one is answered "not linked".
    pub fn set_former(&self, former: &[PublicKey]) {
        let mut s = self.state.lock().unwrap();
        s.former = former.iter().map(|p| *p.as_bytes()).collect();
        let (peers, former) = (s.peers.clone(), s.former.clone());
        s.verified.retain(|_, (d, _)| peers.contains(d) || former.contains(d));
    }

    /// Whether a path to `peer`'s stored destination is known: its announce was heard (from any number of hops away), or a
    /// standard path request for it was answered.
    pub fn reachable(&self, peer: &PublicKey) -> bool {
        self.state.lock().unwrap().heard.contains_key(peer.as_bytes())
    }

    /// Sends a standard path request for `peer`'s stored destination now (without waiting for the next periodic one) and says
    /// whether a path is known after it. False when no destination is stored.
    pub async fn find_path_to(&self, peer: &PublicKey) -> bool {
        let destination = self.state.lock().unwrap().destination_of.get(peer.as_bytes()).copied();
        let Some(destination) = destination else { return false };
        if self.reachable(peer) {
            return true;
        }
        find_path(&self.handle, &self.state, &self.speeds, *peer.as_bytes(), destination).await
    }

    /// The `cache.sync.v1` destinations heard announced lately whose hash starts with `prefix` (a group invite code's destination
    /// prefix), newest first. Only validated announces count, so each hash is really of a `cache.sync.v1` destination.
    pub fn heard_sync(&self, prefix: &[u8]) -> Vec<DestinationHash> {
        let s = self.state.lock().unwrap();
        let now = std::time::Instant::now();
        let mut v: Vec<([u8; 16], std::time::Instant)> =
            s.heard_sync.iter().filter(|(d, t)| d.starts_with(prefix) && now.duration_since(**t) < HEARD_SYNC_TTL).map(|(d, t)| (*d, *t)).collect();
        v.sort_by_key(|(_, t)| std::cmp::Reverse(*t));
        v.into_iter().map(|(d, _)| DestinationHash::new(d)).collect()
    }

    /// Announces this device (the sync destination and `lxmf.delivery`, empty app data) now on every interface that is up: every
    /// announce site, entry points and local carriers alike. Used while a group invite code is live, so a joiner can hear it. Not
    /// bound by the routine schedule's spacing.
    /// Of those, only the interfaces of one [`LinkSpeed`] class: a slow link (Bluetooth, radio) is announced on less often than a fast one.
    pub async fn announce_everywhere(&self, speed: LinkSpeed) -> (usize, usize) {
        let (mut tried, mut accepted) = (0, 0);
        let up = |c: ConnectionState| matches!(c, ConnectionState::Connected | ConnectionState::Degraded);
        for snap in self.handle.interfaces() {
            // The supervisors announce on each of their peers, which are listed themselves.
            if !up(snap.connection) || matches!(snap.id.kind(), Some(InterfaceKind::AutoWifi | InterfaceKind::BluetoothAuto | InterfaceKind::TcpServer)) {
                continue;
            }
            if link_speed(snap.id.kind()) != speed {
                continue;
            }
            tried += 1;
            if announce_both(&self.handle, self.me, self.lxmf_dest, AnnounceTarget::Interface(snap.id)).await {
                accepted += 1;
            }
        }
        (tried, accepted)
    }

    /// Whether every interface that is up (the supervisors left out) is a slow link ([`link_speed`]); false when none is up. A joiner
    /// whose only links are slow listens longer for an invite code.
    pub fn all_links_slow(&self) -> bool {
        let up = |c: ConnectionState| matches!(c, ConnectionState::Connected | ConnectionState::Degraded);
        let kinds: Vec<_> = self.handle.interfaces().into_iter()
            .filter(|s| up(s.connection) && !matches!(s.id.kind(), Some(InterfaceKind::AutoWifi | InterfaceKind::BluetoothAuto | InterfaceKind::TcpServer)))
            .map(|s| s.id.kind()).collect();
        links_all_slow(&kinds)
    }

    /// Sends a standard path request for a destination that is not a stored device (the destination a short link code names)
    /// and says whether a path is known after it: `wait` is how long a routed answer may take.
    pub async fn find_path_dest(&self, destination: DestinationHash, wait: Duration) -> bool {
        matches!(tokio::time::timeout(wait, self.handle.request_path(destination)).await, Ok(Ok(_)))
    }

    /// What `peer`'s route comes in on (its first hop's interface): [`Via::Wifi`] only for Wi-Fi auto interfaces.
    pub fn via(&self, peer: &PublicKey) -> Option<Via> {
        self.state.lock().unwrap().heard.get(peer.as_bytes()).cloned()
    }

    /// What the interface of the link this device has open to `peer` is: the link it opened, else one the device opened to us that
    /// checked out. `None` when no link is open. This is the path in use, which the status shows ahead of the last contact proof.
    pub fn link_via_now(&self, peer: &PublicKey) -> Option<Via> {
        current_link_via(&self.state.lock().unwrap(), peer.as_bytes())
    }

    /// What the node's own route to `destination` comes in on, from its routing table (the first hop's interface): the entry point
    /// it came through, Wi-Fi, or anything else; `None` when the node holds no route. This is what a path found by a path request
    /// (which brings no announce of its own to hear) is tied to an entry point by.
    pub async fn route_via(&self, destination: DestinationHash) -> Option<Via> {
        route_via(&self.handle, &self.state, destination).await
    }

    /// Queues a bounded, coalesced announcement after a network change. Entry points have their
    /// own connect/refresh schedule. App data stays empty; acceptance is not physical delivery.
    pub async fn announce(&self) -> Result<()> {
        let mut schedule = self.schedule.lock().unwrap();
        if schedule.is_node(self.schedule_generation) { schedule.wake(std::time::Instant::now()); }
        Ok(())
    }

    /// The network this device uses changed (the app's network-change path): within 2 s every live link is probed with the signed hello
    /// (5 s to answer), and one that does not answer is treated as lost, as after the loss of an interface. Prns's keepalives are not
    /// shortened: a silently dead link would otherwise be found after minutes.
    pub fn network_changed(&self) {
        let mut s = self.state.lock().unwrap();
        s.probe_links = true;
        s.sup_wake.notify_one();
    }

    /// Makes the entry points the ones listed, by id, on the running node (it is never restarted): a new entry that is on, or
    /// one newly switched on, is attached; one switched off or removed is detached and its routes dropped (`forget_interface`);
    /// an edited one is detached and attached again. Each is keyed with its IFAC network name and passphrase (either may be
    /// empty). The passphrase copies made here are wiped once the key is derived, and only a salted hash of the settings is
    /// kept to notice an edit.
    pub fn set_entry_points(&self, entries: &[EntryPoint]) {
        apply_entries(&self.handle, &self.state, &self.entry_salt, entries);
    }

    /// The most a file may be to go through each entry point (by id, in bytes). A device answering a window for a file bigger than the
    /// cap of the entry its asker's route comes in through refuses it ([`blobs::OVER_CAP`]). Not a setting of the entry itself, so
    /// changing one does not reconnect it. The ids not listed have no cap.
    pub fn set_entry_caps(&self, caps: &[(String, u64)]) {
        self.state.lock().unwrap().caps = caps.iter().cloned().collect();
    }

    /// The cap of the entry point `id`, if it has one.
    pub fn entry_cap(&self, id: &str) -> Option<u64> {
        self.state.lock().unwrap().caps.get(id).copied()
    }

    /// Where each entry point stands, by id, with when that was checked (ms since the Unix epoch): sorted by id.
    pub fn entry_status(&self) -> Vec<(String, EntryState, u64)> {
        observe_entries(&self.handle, &self.state);
        let now = std::time::Instant::now();
        let checked = unix_ms();
        let s = self.state.lock().unwrap();
        let mut out: Vec<(String, EntryState, u64)> =
            s.entries.iter().map(|(id, slot)| (id.clone(), judge(slot, now), checked)).collect();
        out.sort_by(|a, b| a.0.cmp(&b.0));
        out
    }

    /// Wi-Fi auto discovery's current members (interfaces to other devices found on the local network).
    pub fn wifi_members(&self) -> usize {
        self.wifi.lock().unwrap().as_ref().map_or(0, |w| w.members().len())
    }

    /// The local addresses Wi-Fi auto discovery is using.
    pub fn wifi_local_addresses(&self) -> Vec<(std::net::IpAddr, u32)> {
        self.wifi.lock().unwrap().as_ref().map(|w| w.local_addresses()).unwrap_or_default()
    }

    /// Attach configured Wi-Fi discovery after IP permission returns, without replacing this
    /// node or its Bluetooth links. The shared slot serializes attach with stop and with other
    /// enable requests; Nearby reads the same live status. No lock is held across an await.
    pub fn ensure_wifi_auto(&self) -> Result<()> {
        let mut wifi = self.wifi.lock().unwrap();
        if !self.connector_active.load(std::sync::atomic::Ordering::Acquire) {
            bail!("Reticulum stopped");
        }
        if wifi.is_some() {
            return Ok(());
        }
        // cache: group-only-links (step 3). The interface comes back in the groups of the circles, never in the default group.
        let interface = self.wifi_groups.interface()?;
        let status = interface.status();
        self.handle.attach(interface);
        *wifi = Some(status);
        drop(wifi);
        self.wifi_groups.apply();
        Ok(())
    }

    /// The Wi-Fi discovery groups this device is in now: one per circle (and the neighbouring day's for 10 minutes either side of
    /// midnight UTC), at most 4, none when there are no circles or Wi-Fi is not attached.
    pub fn wifi_discovery_groups(&self) -> Vec<String> {
        self.wifi_groups.groups()
    }

    /// Whether Wi-Fi discovery is attached and running (it is switched off while there are no circles).
    pub fn wifi_running(&self) -> bool {
        self.wifi_groups.is_on()
    }

    /// Works the Wi-Fi groups out again for the time now. The node does this every 15 seconds and whenever the circles change; a
    /// caller needs it only to apply a change of the clock at once.
    pub fn refresh_wifi_groups(&self) {
        self.wifi_groups.apply();
    }

    /// Tests only: the clock the Wi-Fi groups follow (a fixed time makes the day turn on demand).
    #[cfg(feature = "test-hooks")]
    pub fn test_set_wifi_clock(&self, clock: circles::Clock) {
        self.wifi_groups.set_clock(clock);
    }

    /// Takes the IP interfaces off the running node when IP permission is lost: Wi-Fi auto discovery (with its peers) and every entry
    /// point are detached with their routes dropped, and the node, its identity and its other interfaces (Bluetooth) keep running.
    /// [`RnsNode::ensure_wifi_auto`] and [`RnsNode::set_entry_points`] put them back when IP returns.
    pub fn detach_ip(&self) {
        if let Some(status) = self.wifi.lock().unwrap().take() {
            status.disable();
        }
        // The links on the IP interfaces (Wi-Fi auto and its peers, the entry points) are closed now, not at the supervisor's next
        // look: the permission is gone, so nothing may go on carrying traffic on them.
        let ip: Vec<InterfaceId> = {
            let s = self.state.lock().unwrap();
            self.handle
                .interfaces()
                .iter()
                .map(|i| i.id)
                .filter(|id| matches!(id.kind(), Some(InterfaceKind::AutoWifi | InterfaceKind::WifiPeer)) || s.iface_entry.contains_key(id))
                .collect()
        };
        // The interfaces go first, then the links on them: dropping a link arms its relink, and a relink must find no IP interface left
        // to go out over.
        let lost: Vec<(InterfaceId, Option<u64>)> = ip.iter().map(|id| (*id, None)).collect();
        for id in ip.iter().filter(|id| id.kind() == Some(InterfaceKind::AutoWifi)) {
            self.handle.forget_interface(*id);
        }
        #[cfg(feature = "test-hooks")]
        self.state.lock().unwrap().detach_steps.push("forget_interfaces");
        self.set_entry_points(&[]);
        #[cfg(feature = "test-hooks")]
        self.state.lock().unwrap().detach_steps.push("entry_points_cleared");
        link_supervisor::drop_links_on(&self.linker(), &lost, "closed on this device (IP was turned off)");
        #[cfg(feature = "test-hooks")]
        self.state.lock().unwrap().detach_steps.push("links_dropped");
    }

    /// Turns Wi-Fi auto discovery on or off (when attached).
    pub fn set_wifi_enabled(&self, on: bool) {
        // cache: group-only-links (step 3). On means "allowed": it runs only while there is a circle to be in a group for.
        self.wifi_groups.set_enabled(on);
    }

    /// What making a link needs, as the node holds it (the supervisor task holds the same).
    fn linker(&self)->Linker {
        Linker {handle:self.handle.clone(),state:self.state.clone(),speeds:self.speeds.clone(),device:self.device.clone(),my_identity:self.my_identity,
            link_setups:self.link_setups.clone(),active:self.connector_active.clone(),
            #[cfg(feature="diagnostics")] diagnostic_generation:self.diagnostic_generation,
            #[cfg(test)] closes:self.setup_closes.clone(),}
    }

    fn setup_context(&self,token:Arc<()>)->SetupContext {self.linker().setup_context(token)}

    async fn link_to(&self,peer:&PublicKey,timeout:Duration)->Result<LinkId>{self.linker().link_to(peer,timeout).await}

    async fn hello(&self,link:LinkId,timeout:Duration)->Result<u64>{
        self.setup_context(Arc::new(())).hello(link,timeout).await
    }


    /// A link that has gone without a measurement is measured before it is used: the time of a small request (the hello again,
    /// which every build answers) is its round trip time now. If that puts it in another class than before, the class changes on
    /// this end and the link stays: it is neither closed nor made again (cache-pm, 2026-11-24), and only what the new class allows
    /// goes on. Returns the link to use.
    ///
    /// How each end learns the new class: the asking end (this one) takes the probe's time as its round trip time. The answering
    /// end cannot learn it from the link: Prns fixes a link's round trip time when the link comes up (the `rtt` on a request is
    /// that one, and nothing newer reaches the app). It keeps its own estimate: the round trip time it was given at link-up and
    /// the first hop, or, when it asks this device too and so probes a link of its own, that newer measurement (the path is the
    /// same both ways, [`Speeds::serve_speed`]). That
    /// is enough because the asker never asks for what its own class forbids; the answering end's check is the backstop for an
    /// asker that does. A link that has got faster is the one case where a stale answering end refuses what the asker may now ask
    /// for: [`RnsNode::relink`] is for that (the asking end calls it when it is refused as too slow while its own class says the
    /// file is fine).
    async fn probe(&self, peer: &PublicKey, link: LinkId, timeout: Duration) -> Result<LinkId> {
        let sent = std::time::Instant::now();
        if let Err(e) = self.hello(link, timeout.min(Duration::from_secs(30))).await {
            self.forget_link(peer, link);
            let _ = self.handle.close_link(link);
            return Err(e);
        }
        self.speeds.note_probe(peer, sent.elapsed().as_millis() as u64);
        Ok(link)
    }

    /// Authenticated fixed-size hello, returning the attachment captured on the used link.
    /// `timeout` bounds the entire check, including at most one refreshed link.
    pub async fn contact_receipt(&self,peer:&PublicKey,timeout:Duration)->Result<Option<Via>> {
        self.contact_receipt_until(peer,tokio::time::Instant::now()+timeout).await
    }

    /// Own the caller's absolute health deadline and complete failed-hello cleanup before
    /// returning, without an outer timeout. A cached link gets half the time, reserving one refresh; a
    /// first connection gets the full budget for path discovery and authentication.
    pub async fn contact_receipt_until(&self,peer:&PublicKey,deadline:tokio::time::Instant)->Result<Option<Via>> {
        self.contact_with_owner_until(peer,deadline).await.map(|receipt|receipt.via)
    }

    /// The original deadline and result-owned cleanup also apply to this opaque owner receipt.
    pub async fn contact_with_owner_until(&self,peer:&PublicKey,deadline:tokio::time::Instant)->Result<ContactReceipt> {
        let now=tokio::time::Instant::now();
        if now>=deadline {return Err(anyhow::Error::new(ContactDeadline("contact deadline".into())));}
        let cached=self.state.lock().unwrap().link_to.contains_key(peer.as_bytes());
        let first_deadline=if cached {now+(deadline-now)/2}else{deadline};
        match self.contact_once(peer,first_deadline).await {
            Err(error) if retryable_contact(&error) && tokio::time::Instant::now()<deadline => {
                self.contact_once(peer,deadline).await
            }
            result=>result,
        }
    }

    async fn contact_once(&self,peer:&PublicKey,deadline:tokio::time::Instant)->Result<ContactReceipt> {
        let remaining=deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {return Err(anyhow::Error::new(ContactDeadline("contact deadline".into())));}
        let link=tokio::time::timeout_at(deadline,self.link_to(peer,remaining)).await
            .unwrap_or_else(|_|Err(anyhow::Error::new(ContactDeadline("contact setup deadline".into()))))?;
        let remaining=deadline.saturating_duration_since(tokio::time::Instant::now());
        // No hello was submitted when setup exhausted the budget. Leave a shared, successfully
        // published link alone; cancellation of unpublished setup is owned by SetupWaiter.
        if remaining.is_zero() {return Err(anyhow::Error::new(ContactDeadline("contact deadline".into())));}
        let (via,owner)={let mut state=self.state.lock().unwrap();(state.link_via.get(&link).cloned(),state.contact_owner(link))};
        let mut answer=tokio::time::timeout_at(deadline,self.hello(link,remaining)).await
            .unwrap_or_else(|_|Err(anyhow::Error::new(ContactDeadline("contact hello deadline".into()))));
        // Tokio polls a ready inner future before its timer. A delayed poll must not turn a
        // response observed after this attempt's immutable deadline into a timely receipt.
        if answer.is_ok() && tokio::time::Instant::now()>=deadline {
            answer=Err(anyhow::Error::new(ContactDeadline("contact hello deadline".into())));
        }
        if let Err(error)=answer {
            // Retire only this cached ownership. Existing file windows keep their actual LinkId;
            // a failed health probe must never close their transport underneath them.
            if retryable_contact(&error){self.forget_link(peer,link);}
            return Err(error);
        }
        Ok(ContactReceipt{via,owner})
    }

    /// The cached link was published only after its signed hello succeeded.
    pub fn cached_contact_owner(&self,peer:&PublicKey)->Option<Arc<()>> {
        if !self.connector_active.load(std::sync::atomic::Ordering::Acquire){return None;}
        let mut state=self.state.lock().unwrap();let link=*state.link_to.get(peer.as_bytes())?;Some(state.contact_owner(link))
    }

    /// An older contact cannot promote a link superseded during the other candidate's wait.
    pub fn contact_owner_is_current(&self,peer:&PublicKey,owner:&Arc<()>)->bool {
        if !self.connector_active.load(std::sync::atomic::Ordering::Acquire){return false;}
        let state=self.state.lock().unwrap();state.link_to.get(peer.as_bytes()).and_then(|link|state.contact_owners.get(link)).is_some_and(|current|Arc::ptr_eq(current,owner))
    }

    /// Measures the link to `peer` now with a small request (making the link first if there is none), whatever the time since the
    /// last measurement. Whether a new link had to come up since the last call.
    pub async fn measure(&self, peer: &PublicKey, timeout: Duration) -> Result<bool> {
        let deadline=tokio::time::Instant::now()+timeout;
        loop {
            if tokio::time::Instant::now()>=deadline {return Err(anyhow::Error::new(ContactDeadline("link measurement deadline".into())));}
            let link=tokio::time::timeout_at(deadline,self.link_to(peer,deadline.saturating_duration_since(tokio::time::Instant::now())))
                .await.map_err(|_|anyhow::Error::new(ContactDeadline("link measurement deadline".into())))??;
            let owner={
                let mut state=self.state.lock().unwrap();
                if state.link_to.get(peer.as_bytes())!=Some(&link) {continue;}
                state.contact_owner(link)
            };
            let sent=std::time::Instant::now();
            // Await only the authenticated reply here. The shared probe helper
            // commits RTT/cleanup before a measurement can fence an old owner.
            let probe=tokio::time::timeout_at(deadline,self.hello(link,deadline.saturating_duration_since(tokio::time::Instant::now()).min(Duration::from_secs(30))));
            tokio::pin!(probe);
            loop {
                tokio::select! {
                    result=&mut probe=>{
                        let mut state=self.state.lock().unwrap();
                        let current=state.link_to.get(peer.as_bytes()).and_then(|link|state.contact_owners.get(link))
                            .is_some_and(|current|Arc::ptr_eq(current,&owner));
                        // An old success or error cannot change the current
                        // speed, consume its freshness, or retire its cache.
                        if !current {break;}
                        let result=if tokio::time::Instant::now()>=deadline {
                            Err(anyhow::Error::new(ContactDeadline("link measurement deadline".into())))
                        }else{result.unwrap_or_else(|_|Err(anyhow::Error::new(ContactDeadline("link measurement deadline".into()))))};
                        match result {
                            Ok(_)=>{
                                self.speeds.note_probe(peer,sent.elapsed().as_millis() as u64);
                                return Ok(self.speeds.take_fresh(peer));
                            }
                            Err(error)=>{
                                state.forget_failed_link(peer.as_bytes(),link);
                                drop(state);
                                let _=self.handle.close_link(link);
                                return Err(error);
                            }
                        }
                    }
                    _=tokio::time::sleep(Duration::from_millis(100))=>{
                        // Only an obsolete probe is dropped. A healthy same-owner
                        // probe keeps its full remaining operation budget.
                        if !self.contact_owner_is_current(peer,&owner) {break;}
                    }
                }
            }
            // Replacement setup shares the one original absolute deadline.
        }
    }

    /// [`RnsNode::relink`] for a link this device ends itself to tell the answering end the current round trip time: the link that
    /// comes up in its place is not taken as a new link by [`Speeds::take_fresh`] (the path did not change, only the other end's
    /// number for it).
    pub fn relink_own(&self, peer: &PublicKey) {
        self.speeds.note_own_relink(peer);
        self.relink(peer);
    }

    /// Automatic speed refresh belongs to the link that produced the refusal.
    fn relink_own_if_current(&self, peer: &PublicKey, used_link: LinkId) -> bool {
        {
            let mut state=self.state.lock().unwrap();
            if state.link_to.get(peer.as_bytes())!=Some(&used_link) { return false; }
            state.link_to.remove(peer.as_bytes());
            // Keep bookkeeping inside the same ownership boundary: a replacement cannot be
            // installed before the matched retirement's own-relink marker is applied.
            self.speeds.note_own_relink(peer);
        }
        #[cfg(test)]
        self.automatic_close_submissions.fetch_add(1,std::sync::atomic::Ordering::SeqCst);
        let _=self.handle.close_link(used_link);
        true
    }

    /// A number that changes when an interface of this node comes up, goes down or is added or removed since the last call that
    /// saw it change (the first call sets the baseline). A held back item resumes at once on a change: the path may be faster.
    pub fn interface_gen(&self) -> u64 {
        use std::hash::{Hash as _, Hasher};
        let mut states: Vec<String> = self.handle.interfaces().iter().map(|i| format!("{:?}:{:?}", i.id, i.connection)).collect();
        states.sort();
        let mut h = std::collections::hash_map::DefaultHasher::new();
        states.hash(&mut h);
        let sig = h.finish();
        let mut last = self.iface_sig.lock().unwrap();
        if last.is_some_and(|s| s != sig) {
            self.iface_gen.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        }
        *last = Some(sig);
        self.iface_gen.load(std::sync::atomic::Ordering::Relaxed)
    }

    /// Closes the link this device has to `peer` and lets the next request make a new one: the other end learns the round trip
    /// time of the new link when it comes up (the only way an answering end that asks nothing itself can).
    pub fn relink(&self, peer: &PublicKey) {
        let (flight,link)={let mut registry=self.link_setups.lock().unwrap();
            let flight=registry.remove(peer.as_bytes());
            let link=self.state.lock().unwrap().link_to.remove(peer.as_bytes());(flight,link)};
        if let Some(flight)=flight{flight.retire();}
        if let Some(l) = link {
            let _ = self.handle.close_link(l);
        }
    }

    /// Tests only: attaches one more TCP client interface to the running node (an interface coming up).
    #[cfg(feature = "test-hooks")]
    pub fn attach_tcp_client(&self, addr: &str) {
        self.handle.attach(TcpClientInterface::new(addr.to_string()));
    }

    /// How many hops the routing table says a group member's `lxmf.delivery` destination is away (0 or 1: reached directly, on the
    /// same network or over Bluetooth); `None` when no route is held. Used to pick one nearby member per beat.
    pub async fn member_hops(&self, rid: &Rid) -> Option<u8> {
        let dest = DestinationHash::new(lxmf::delivery_hash(&PublicIdentityMaterial::from_bytes(*rid)));
        self.handle.route(dest).await.map(|r| r.hops)
    }

    /// Tests only: how many hops the node's routing table says `destination` is away (Prns `NodeIntrospection::route`, the
    /// route's `hops`); `None` when the node holds no route.
    #[cfg(feature = "test-hooks")]
    pub async fn test_route_hops(&self, destination: DestinationHash) -> Option<u8> {
        self.handle.route(destination).await.map(|r| r.hops)
    }

    /// Tests only: every interface's snapshot (Prns `interfaces()`) as text: connection state, rx and tx bytes, destinations, links.
    #[cfg(feature = "test-hooks")]
    pub fn test_interfaces(&self) -> Vec<String> {
        self.handle.interfaces().iter().map(|x| format!("{x:?}")).collect()
    }

    /// Tests only: the actual attached Wi-Fi supervisors, independent of local NIC availability.
    #[cfg(feature = "test-hooks")]
    pub fn test_wifi_auto_ids(&self) -> Vec<InterfaceId> {
        self.handle.interfaces().iter().filter(|i| i.id.kind()==Some(InterfaceKind::AutoWifi)).map(|i|i.id).collect()
    }

    /// Tests only: this node's scope in Prns's `establish::via` tables (heard announces, armed link requests).
    #[cfg(feature = "test-hooks")]
    pub fn test_scope(&self) -> u64 {
        self.state.lock().unwrap().scope
    }

    /// Tests only: ranks the entry point `id` as `rank` (Wi-Fi is 3, TCP 2, Bluetooth 1) instead of its kind's, so two stand-in
    /// rnsds on loopback can be a better and a worse interface.
    #[cfg(feature = "test-hooks")]
    pub fn test_set_rank(&self, id: &str, rank: u8) {
        self.state.lock().unwrap().rank_override.insert(id.to_string(), rank);
    }

    /// Tests only: how many times a device's link has moved to a better interface.
    #[cfg(feature = "test-hooks")]
    pub fn test_switches(&self) -> u64 {
        self.state.lock().unwrap().switches
    }

    /// Tests only: how many of those moves were made over an interface the route did not leave by (Prns's `establish_via`).
    #[cfg(feature = "test-hooks")]
    pub fn test_via_moves(&self) -> u64 {
        self.state.lock().unwrap().via_moves
    }

    /// Tests only: announces this device on the entry point `id` alone (a new announce, which the devices that hear it take as
    /// the freshest, so their route to this device leaves by that entry point).
    #[cfg(feature = "test-hooks")]
    pub async fn test_announce_on(&self, id: &str) -> bool {
        let interface = self.state.lock().unwrap().iface_entry.iter().find(|(_, e)| e.as_str() == id).map(|(i, _)| *i);
        let Some(interface) = interface else { return false };
        announce_both(&self.handle, self.me, self.lxmf_dest, AnnounceTarget::Interface(interface)).await
    }

    /// Tests only: the entry point this device's route to `peer` leaves by.
    #[cfg(feature = "test-hooks")]
    pub async fn test_route_entry(&self, peer: &PublicKey) -> Option<String> {
        let destination = *self.state.lock().unwrap().destination_of.get(peer.as_bytes())?;
        let route = self.handle.route(destination).await?;
        self.state.lock().unwrap().iface_entry.get(&route.interface).cloned()
    }

    /// Tests only: how many probes (signed hellos) the link supervisor has sent.
    #[cfg(feature = "test-hooks")]
    pub fn test_probes_sent(&self) -> u64 {
        self.state.lock().unwrap().probes_sent
    }

    /// Tests only: how many path requests the supervisor has made to find a better interface for a linked device (the ones dropped
    /// by [`RnsNode::test_drop_supervisor_asks`] included).
    #[cfg(feature = "test-hooks")]
    pub fn test_supervisor_asks(&self) -> u64 {
        self.state.lock().unwrap().supervisor_asks
    }

    /// Tests only: the responses to the next `n` such path requests are lost on the way: until the supervisor has made `n` more asks,
    /// whatever was heard of a device on a better interface (announces included) is ignored by it, as if it had not arrived.
    #[cfg(feature = "test-hooks")]
    pub fn test_lose_supervisor_responses(&self, n: u64) {
        let mut s = self.state.lock().unwrap();
        s.lose_responses_until = Some(s.supervisor_asks + n);
    }

    /// Tests only: the steps [`RnsNode::detach_ip`] made, in order.
    #[cfg(feature = "test-hooks")]
    pub fn test_detach_steps(&self) -> Vec<&'static str> {
        self.state.lock().unwrap().detach_steps.clone()
    }

    /// Tests only: how many links the node keeps an attachment epoch for.
    #[cfg(feature = "test-hooks")]
    pub fn test_link_epochs(&self) -> usize {
        self.state.lock().unwrap().link_epoch.len()
    }

    /// Tests only: how many times a lost link has been tried again.
    #[cfg(feature = "test-hooks")]
    pub fn test_relink_attempts(&self) -> u64 {
        self.state.lock().unwrap().relink_attempts
    }

    /// Tests only: what the link this device has open to `peer` is on (where the link came up, not where the route is now).
    #[cfg(feature = "test-hooks")]
    pub fn test_link_via(&self, peer: &PublicKey) -> Option<Via> {
        let s = self.state.lock().unwrap();
        s.link_via.get(s.link_to.get(peer.as_bytes())?).cloned()
    }

    /// The link this device has open to `peer` (one it opened), as Prns numbers it: for telling whether a link was kept or made
    /// again.
    pub fn link_id_to(&self, peer: &PublicKey) -> Option<impl std::fmt::Debug + PartialEq + Clone> {
        self.state.lock().unwrap().link_to.get(peer.as_bytes()).copied()
    }

    fn forget_link(&self, peer: &PublicKey, failed: LinkId) {
        self.state.lock().unwrap().forget_failed_link(peer.as_bytes(), failed);
    }

    /// Asks a linked device on `path`.
    pub async fn request(
        &self,
        peer: &PublicKey,
        path: &str,
        body: &[u8],
        timeout: Duration,
    ) -> Result<Vec<u8>> {
        self.request_diagnosed(peer, path, body, timeout, &mut blobs::RequestPhase::Unknown).await.map(|reply| reply.body)
    }

    pub async fn request_with_receipt(&self,peer:&PublicKey,path:&str,body:&[u8],timeout:Duration)->Result<RequestReceipt> {
        self.request_diagnosed(peer,path,body,timeout,&mut blobs::RequestPhase::Unknown).await
    }

    pub(crate) async fn request_diagnosed(
        &self,
        peer: &PublicKey,
        path: &str,
        body: &[u8],
        timeout: Duration,
        phase: &mut blobs::RequestPhase,
    ) -> Result<RequestReceipt> {
        self.request_diagnosed_checked(peer, path, body, timeout, phase, None).await
    }

    /// [`RnsNode::request`], sent only if `still` says so at the moment it goes out (after the link is up): otherwise [`NOT_DUE`].
    pub async fn request_checked(&self, peer: &PublicKey, path: &str, body: &[u8], timeout: Duration, still: &(dyn Fn() -> bool + Send + Sync)) -> Result<Vec<u8>> {
        self.request_diagnosed_checked(peer, path, body, timeout, &mut blobs::RequestPhase::Unknown, Some(still)).await.map(|reply| reply.body)
    }

    #[cfg_attr(feature="diagnostics", tracing::instrument(target="cache::diagnostics", name="sync_request", skip_all, fields(operationCode=12u64,nodeGeneration=self.diagnostic_generation,objectKindCode=2u64,objectGeneration=self.diagnostic_generation,requestKindCode=diagnostic_request_kind(path))))]
    async fn request_diagnosed_checked(
        &self,
        peer: &PublicKey,
        path: &str,
        body: &[u8],
        timeout: Duration,
        phase: &mut blobs::RequestPhase,
        still: Option<&(dyn Fn() -> bool + Send + Sync)>,
    ) -> Result<RequestReceipt> {
        #[cfg(feature="diagnostics")]
        let observe_request=!tracing::Span::current().is_disabled();
        *phase = blobs::RequestPhase::Unknown;
        let mut link = self.link_to(peer, timeout).await.inspect_err(|_| { *phase = blobs::RequestPhase::LinkSetup; })?;
        if self.speeds.probe_due(peer) {
            link = self.probe(peer, link, timeout).await.inspect_err(|_| { *phase = blobs::RequestPhase::Probe; })?;
        }
        #[cfg(feature="diagnostics")]
        let diagnostic_link_token=if observe_request {diagnostic_link(&self.state,link)} else {None};
        #[cfg(feature="diagnostics")]
        if observe_request { tracing::info!(target:"cache::diagnostics",operationCode=12u64,phaseCode=2u64,outcomeCode=0u64,reasonCode=0u64,rnsLinkToken=diagnostic_link_token.unwrap_or(0)); }
        let (receipt_via,receipt_owner)={let mut state=self.state.lock().unwrap();(state.link_via.get(&link).cloned(),state.contact_owner(link))};
        let observed_down = self.state.lock().unwrap().down.get(peer.as_bytes()).cloned();
        // What the caller sends may no longer be due once the link is up (the link and a probe can take a while): asked now.
        if still.is_some_and(|f| !f()) {
            bail!(NOT_DUE);
        }
        // Counted while the request is on the link: a link the device is moving away from stays open for it.
        let _inflight = link_supervisor::Inflight::new(&self.state, link);
        let r = tokio::time::timeout(
            timeout + Duration::from_secs(1),
            self.handle.request_with_response_timeout(
                link,
                RequestPathHash::of(path),
                body,
                exact(timeout),
            ),
        )
        .await;
        match r {
            Ok(Ok((reply, _rtt))) => {
                let body = unpack_bin(reply).inspect_err(|_| {
                    #[cfg(feature="diagnostics")]
                    if observe_request { tracing::info!(target:"cache::diagnostics",operationCode=12u64,phaseCode=6u64,outcomeCode=2u64,reasonCode=90u64,requestKindCode=diagnostic_request_kind(path),rnsLinkToken=diagnostic_link_token.unwrap_or(0)); }
                    *phase = blobs::RequestPhase::Decode;
                })?;
                if body == NOT_LINKED {
                    #[cfg(feature="diagnostics")]
                    if observe_request { tracing::info!(target:"cache::diagnostics",operationCode=12u64,phaseCode=6u64,outcomeCode=2u64,reasonCode=63u64); }
                    *phase = blobs::RequestPhase::NotLinked;
                    bail!(NOT_LINKED_ERROR);
                }
                if let Some(observed) = observed_down {
                    let _ = self.recovery_tx.send(Ev::RecoveredRequest { peer: *peer, observed });
                }
                #[cfg(feature="diagnostics")]
                if observe_request { tracing::info!(target:"cache::diagnostics",operationCode=12u64,phaseCode=6u64,outcomeCode=1u64,reasonCode=0u64,bytes=body.len() as u64,requestKindCode=diagnostic_request_kind(path),rnsLinkToken=diagnostic_link_token.unwrap_or(0)); }
                Ok(RequestReceipt { body, link, via: receipt_via, owner: receipt_owner })
            }
            Ok(Err(e)) => {
                #[cfg(feature="diagnostics")]
                if observe_request { request_diagnostics::failure(12,&e,diagnostic_link_token); }
                *phase = blobs::RequestPhase::NativeRequest;
                self.forget_link(peer, link);
                Err(response_error(e))
            }
            Err(_) => {
                #[cfg(feature="diagnostics")]
                if observe_request { tracing::info!(target:"cache::diagnostics",operationCode=12u64,phaseCode=6u64,outcomeCode=3u64,reasonCode=68u64,requestKindCode=diagnostic_request_kind(path),rnsLinkToken=diagnostic_link_token.unwrap_or(0)); }
                *phase = blobs::RequestPhase::ResponseDeadline;
                self.forget_link(peer, link);
                Err(NoResponse("timed out".into()).into())
            }
        }
    }


    /// This device's `lxmf.delivery` destination (registered next to `cache.sync.v1` and announced the same way, with empty app data).
    pub fn lxmf_destination(&self) -> DestinationHash {
        self.lxmf_dest
    }

    /// Replaces the group members: each device's key, its Reticulum identity and the groups it is in. A listed device that is not
    /// linked may use the `/cache/group/` request paths ([`Asker::Member`]), and an LXMF message from one is read
    /// ([`Handler::lxmf`]).
    pub fn set_members(&self, members: &[MemberRow]) {
        let (table, by_delivery) = member_table(members);
        let mut s = self.state.lock().unwrap();
        let retired: Vec<_> = s.group_links.iter().filter_map(|(key, link)| {
            let still_member = table.get(key).is_some_and(|new| !new.groups.is_empty()
                && s.members.get(key).is_some_and(|old| old.rid == new.rid));
            (!still_member).then_some(link.id)
        }).collect();
        for link in &retired {
            s.forget_closed_link(*link);
        }
        s.members = table;
        s.member_by_delivery = by_delivery;
        s.group_destinations = group_destinations(members);
        // A hello that checked out for a device that has left every roster no longer counts.
        let keep: HashSet<[u8; 32]> = s.members.keys().copied().collect();
        s.verified_members.retain(|_, (d, _)| keep.contains(d));
        drop(s);
        self.refresh_relay_allowlist(); // cache: group-only-links
        for link in retired {
            let _ = self.handle.close_link(link);
        }
    }

    /// Replaces the circles of this device: each a group or a configured sync or share device, with its secret. From now on a
    /// Bluetooth backend that has attached to this node dials only a device that advertises a code of one of them, advertises their
    /// codes (nothing when there are none), and lets in only a device that proves it is in one. Call again whenever the groups,
    /// their keys or the linked devices change.
    pub fn set_circles(&self, circles: &[(CircleId, [u8; 32])]) {
        self.meet.set(CircleSet::new_with_nearby(circles.iter().copied(), &self.device, self.nearby_state.clone()));
        // cache: group-only-links (step 3). Wi-Fi follows the same circles: one discovery group each, none when there are none.
        self.wifi_groups.set_circles(circles);
        self.refresh_relay_allowlist(); // the allowlist follows the circles' devices too
    }

    /// The circles as a Bluetooth session that attaches reads them, enforcing from the start (cache: group-only-links): when none are
    /// set yet, an empty set is set, so the device advertises nothing and links to no one, except through the Nearby exception
    /// while its Nearby page is open. Linux and Android both attach through this.
    pub fn meet_handle_enforcing(&self) -> prns_core::interfaces::bluetooth_auto::MeetHandle {
        if self.meet.get().is_none() {
            self.meet.set(CircleSet::new_with_nearby([], &self.device, self.nearby_state.clone()));
        }
        self.meet.clone()
    }

    /// The circles as the Bluetooth backends read them.
    pub fn meet_handle(&self) -> prns_core::interfaces::bluetooth_auto::MeetHandle {
        self.meet.clone()
    }

    /// Devices that left a roster but must still be asked once or twice by this device (told they were removed, or handed a leave
    /// note). Only [`RnsNode::request_member`] reads them; the list given replaces the last.
    pub fn set_departing(&self, rows: &[MemberRow]) {
        self.state.lock().unwrap().departing = member_table(rows).0;
    }

    /// The groups a device is a member of, as last given to [`RnsNode::set_members`].
    pub fn member_groups(&self, member: &PublicKey) -> Vec<GroupId> {
        self.state.lock().unwrap().members.get(member.as_bytes()).map(|m| m.groups.clone()).unwrap_or_default()
    }

    /// Sends a Cache message to the device with identity `to_rid` as one opportunistic LXMF packet: packed and signed by this
    /// device, at most [`lxmf::MAX_OPPORTUNISTIC_PAYLOAD`] bytes, no link. A path to the recipient's `lxmf.delivery` destination is
    /// asked for when there is none. Returns once the recipient's delivery receipt arrives (a receipt proves the packet reached its
    /// node, not that the node accepted the message: a message from a device the recipient does not list is dropped there).
    pub async fn send_lxmf(&self, to_rid: &Rid, payload: &[u8]) -> Result<LxmfReceipt> {
        if payload.len() > lxmf::MAX_OPPORTUNISTIC_PAYLOAD {
            bail!("the message is {} bytes; one packet carries at most {}", payload.len(), lxmf::MAX_OPPORTUNISTIC_PAYLOAD);
        }
        let to = PublicIdentityMaterial::from_bytes(*to_rid);
        let dest = lxmf::delivery_hash(&to);
        let timestamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0.0, |d| d.as_secs_f64());
        let me = PrivateIdentityMaterial::from_bytes(identity_secret_for(&self.device));
        let packed = lxmf::pack_cache(&me, dest, timestamp, payload);
        self.send_lxmf_packed(to_rid, &packed).await
    }

    /// [`RnsNode::send_lxmf`] for a message already packed ([`lxmf::pack_cache`]): the opportunistic form of `packed` goes out in one
    /// packet to the `lxmf.delivery` destination of `to_rid`. (For a caller that packs its own, and for tests of what a receiver
    /// refuses.)
    pub async fn send_lxmf_packed(&self, to_rid: &Rid, packed: &lxmf::Packed) -> Result<LxmfReceipt> {
        self.send_lxmf_packed_checked(to_rid, packed, None).await
    }

    /// [`RnsNode::send_lxmf`], each try (the first, and the one after the path is found) sent only if `still` says so then: otherwise
    /// [`NOT_DUE`].
    pub async fn send_lxmf_checked(&self, to_rid: &Rid, payload: &[u8], still: &(dyn Fn() -> bool + Send + Sync)) -> Result<LxmfReceipt> {
        if payload.len() > lxmf::MAX_OPPORTUNISTIC_PAYLOAD {
            bail!("the message is {} bytes; one packet carries at most {}", payload.len(), lxmf::MAX_OPPORTUNISTIC_PAYLOAD);
        }
        let to = PublicIdentityMaterial::from_bytes(*to_rid);
        let dest = lxmf::delivery_hash(&to);
        let timestamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0.0, |d| d.as_secs_f64());
        let me = PrivateIdentityMaterial::from_bytes(identity_secret_for(&self.device));
        let packed = lxmf::pack_cache(&me, dest, timestamp, payload);
        self.send_lxmf_packed_checked(to_rid, &packed, Some(still)).await
    }

    async fn send_lxmf_packed_checked(&self, to_rid: &Rid, packed: &lxmf::Packed, still: Option<&(dyn Fn() -> bool + Send + Sync)>) -> Result<LxmfReceipt> {
        use personal_rns::engine::{SendSinglePacketFailure as F, SendSinglePacketRejection as R};
        let dest = DestinationHash::new(lxmf::delivery_hash(&PublicIdentityMaterial::from_bytes(*to_rid)));
        let data = packed.opportunistic();
        let mut asked = false;
        loop {
            if still.is_some_and(|f| !f()) {
                bail!(NOT_DUE);
            }
            let sent = tokio::time::timeout(LXMF_SEND_WAIT, self.handle.send_single_packet(dest, data)).await;
            match sent {
                Ok(Ok(receipt)) => return Ok(LxmfReceipt { message_id: packed.message_id, rtt_ms: receipt.rtt.millis() }),
                // No route yet: a path request is answered by the recipient with an announce of the destination, which also teaches
                // this node the identity the packet is encrypted to. Asked once.
                Ok(Err(personal_rns::SendError::Failed(F::Rejected(R::NoRouteToDestination)))) if !asked => {
                    asked = true;
                    match tokio::time::timeout(LXMF_PATH_WAIT, self.handle.request_path(dest)).await {
                        Ok(Ok(_)) => {}
                        Ok(Err(e)) => bail!("no path to the recipient: {e:?}"),
                        Err(_) => bail!("no path to the recipient: no answer in time"),
                    }
                }
                Ok(Err(e)) => bail!("not delivered: {e:?}"),
                Err(_) => bail!("not delivered: no receipt in time"),
            }
        }
    }

    /// Asks a group member (a device that may not be linked) on `path`: a link to its `cache.sync.v1` destination, its identity, a
    /// hello it answers as a member, then the request. The reply may be long (a Resource). `member` must be in the table given to
    /// [`RnsNode::set_members`].
    pub async fn request_member(&self, member: &PublicKey, path: &str, body: &[u8], timeout: Duration) -> Result<Vec<u8>> {
        self.request_member_inner(member, path, body, timeout, None).await
    }

    /// [`RnsNode::request_member`], sent only if `still` says so at the moment it goes out (after the link and the hello): otherwise
    /// [`NOT_DUE`].
    pub async fn request_member_checked(&self, member: &PublicKey, path: &str, body: &[u8], timeout: Duration, still: &(dyn Fn() -> bool + Send + Sync)) -> Result<Vec<u8>> {
        self.request_member_inner(member, path, body, timeout, Some(still)).await
    }

    /// Data uses the signed roster member's carrier. Reuse its authenticated
    /// link between windows and check the caller's scope for every request.
    pub async fn request_group_data(&self, member: &PublicKey, path: &str, body: &[u8], timeout: Duration, policy: GroupRequestPolicy<'_>) -> Result<(Vec<u8>, GroupRoute)> {
        anyhow::ensure!(path.starts_with(GROUP_SYNC_PATH_PREFIX) && (policy.current)(), NOT_DUE);
        let deadline = tokio::time::Instant::now() + timeout;
        let carrier = tokio::time::timeout_at(deadline, self.group_data_link(member, timeout, policy.current))
            .await.map_err(|_| NoResponse("group link timed out".into()))??;
        // A member link can carry several circles. Prns must finish one
        // Resource exchange before a second scoped request uses that link.
        let _request = tokio::time::timeout_at(deadline, carrier.requests.lock())
            .await.map_err(|_| NoResponse("group request queue timed out".into()))?;
        let link = carrier.id;
        anyhow::ensure!(self.state.lock().unwrap().group_links.get(member.as_bytes()).is_some_and(|row| row.id == link), NOT_DUE);
        let route = || group_route(&self.handle, &self.state, link, self.speeds.rate(member));
        anyhow::ensure!((policy.current)(), NOT_DUE);
        anyhow::ensure!((policy.carries)(route()), speed::TOO_SLOW_TEXT);
        let _inflight = link_supervisor::Inflight::new(&self.state, link);
        let before = std::time::Instant::now();
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        let response = tokio::time::timeout_at(deadline, self.handle.request_with_response_timeout(
            link, RequestPathHash::of(path), body, exact(remaining),
        )).await;
        let reply = match response {
            Ok(Ok((reply, _))) => unpack_bin(reply)?,
            error => {
                self.state.lock().unwrap().forget_closed_link(link);
                let _ = self.handle.close_link(link);
                return Err(match error {
                    Ok(Err(error)) => response_error(error),
                    _ => NoResponse("group request timed out".into()).into(),
                });
            }
        };
        let taken = before.elapsed();
        if policy.pace && route().bluetooth {
            tokio::time::sleep(speed::ble_gap_for(Some(taken), self.speeds.bt_audio())).await;
        }
        let actual = route();
        anyhow::ensure!((policy.current)() && (policy.carries)(actual), NOT_DUE);
        Ok((reply, actual))
    }

    async fn group_data_link(&self, member: &PublicKey, timeout: Duration, still: &(dyn Fn() -> bool + Send + Sync)) -> Result<MemberLink> {
        let rid = {
            let s = self.state.lock().unwrap();
            let row = s.members.get(member.as_bytes()).filter(|row| !row.groups.is_empty())
                .ok_or_else(|| anyhow!("not a group member"))?;
            if let Some(link) = s.group_links.get(member.as_bytes()) {
                return Ok(link.clone());
            }
            row.rid
        };
        let destination = member_destination(rid)?;
        let setup = self.state.lock().unwrap().establish_lock(&destination);
        let _building = setup.lock().await;
        if let Some(link) = self.state.lock().unwrap().group_links.get(member.as_bytes()) {
            return Ok(link.clone());
        }
        anyhow::ensure!(still(), NOT_DUE);
        let _ = self.handle.request_path(destination).await;
        let established = self.handle.establish_link_with_rtt(destination).await.map_err(|e| anyhow!("not reachable: {e:?}"))?;
        let link = established.link_id;
        let mut owned = NewSetupLink { handle: self.handle.clone(), state: self.state.clone(), link, committed: false,
            #[cfg(test)] closes: self.setup_closes.clone() };
        {
            let mut s = self.state.lock().unwrap();
            let iface = established.attached_interface;
            let via = via_interface(&s, iface);
            s.link_via.insert(link, via);
            s.link_iface.insert(link, iface);
            s.link_info.insert(link, (std::time::Instant::now(), Some(established.rtt_millis)));
        }
        self.handle.identify(link, self.my_identity).await.map_err(|e| anyhow!("could not identify: {e:?}"))?;
        let answer = self.member_hello(link, timeout).await?;
        anyhow::ensure!(answer == b"ok" || answer == GROUP_ONLY, Unlisted);
        anyhow::ensure!(still(), NOT_DUE);
        let mut s = self.state.lock().unwrap();
        anyhow::ensure!(s.members.get(member.as_bytes()).is_some_and(|row| row.rid == rid && !row.groups.is_empty()), Unlisted);
        let carrier = MemberLink { id: link, requests: Arc::new(tokio::sync::Mutex::new(())) };
        s.group_links.insert(*member.as_bytes(), carrier.clone());
        owned.committed = true;
        Ok(carrier)
    }

    async fn member_hello(&self, link: LinkId, timeout: Duration) -> Result<Vec<u8>> {
        let (hello, _) = self.handle
            .request_with_response_timeout(link, RequestPathHash::of(HELLO_PATH), &hello_body(&self.device, &self.my_identity), exact(timeout))
            .await.map_err(|e| {
                let text = format!("no hello answer: {e:?}");
                let error = anyhow::Error::new(Unlisted);
                if matches!(e, SendError::Failed(personal_rns::engine::SendRequestFailure::Timeout)) {
                    error.context(NoResponse(text))
                } else {
                    error.context(text)
                }
            })?;
        unpack_bin(hello)
    }

    async fn request_member_inner(&self, member: &PublicKey, path: &str, body: &[u8], timeout: Duration, still: Option<&(dyn Fn() -> bool + Send + Sync)>) -> Result<Vec<u8>> {
        let rid = {
            let s = self.state.lock().unwrap();
            s.members.get(member.as_bytes()).filter(|m| !m.groups.is_empty()).or_else(|| s.departing.get(member.as_bytes())).map(|m| m.rid)
        }
        .ok_or_else(|| anyhow!("not a group member"))?;
        let destination = member_destination(rid)?;
        let deadline = tokio::time::Instant::now() + timeout;
        // Set while the hello is waiting for its answer: the deadline passing then means the device is on (the link came up and it
        // took our identity) and said nothing, which a device does to anyone it does not list.
        let hello_pending = std::sync::atomic::AtomicBool::new(false);
        let work = async {
            // The member's announce may not have been heard: a path request is answered with one.
            let _ = self.handle.request_path(destination).await;
            let link = self.handle.establish_link(destination).await.map_err(|e| anyhow!("not reachable: {e:?}"))?;
            let mut owned = NewSetupLink { handle: self.handle.clone(), state: self.state.clone(), link, committed: false,
                #[cfg(test)] closes: self.setup_closes.clone() };
            let out = async {
                self.handle.identify(link, self.my_identity).await.map_err(|e| anyhow!("could not identify: {e:?}"))?;
                hello_pending.store(true, std::sync::atomic::Ordering::Relaxed);
                let answer = self.member_hello(link, timeout).await?;
                if answer != b"ok" && !(path.starts_with(GROUP_PATH_PREFIX) && answer == GROUP_ONLY) {
                    return Err(Unlisted.into());
                }
                hello_pending.store(false, std::sync::atomic::Ordering::Relaxed);
                if still.is_some_and(|f| !f()) {
                    bail!(NOT_DUE);
                }
                let (reply, _) = self
                    .handle
                    .request_with_response_timeout(link, RequestPathHash::of(path), body, exact(timeout))
                    .await
                    .map_err(response_error)?;
                unpack_bin(reply)
            }
            .await;
            let _ = self.handle.close_link(link);
            owned.committed = true;
            out
        };
        match tokio::time::timeout_at(deadline, work).await {
            Ok(r) => r,
            Err(_) if hello_pending.load(std::sync::atomic::Ordering::Relaxed) => Err(anyhow::Error::new(Unlisted).context(NoResponse("no hello answer in time".into()))),
            Err(_) => Err(NoResponse("timed out".into()).into()),
        }
    }

    /// The table swap between two members (G4b): sends `snapshot` (an opaque blob of at most [`MAX_SNAPSHOT`] bytes, a Resource on
    /// the link as any body over one packet is) to `member` on [`GROUP_SNAPSHOT_PATH`] and returns the member's own table, which
    /// its handler answers with. The engine makes and reads the bytes; this only carries them.
    pub async fn send_snapshot(&self, member: &PublicKey, snapshot: &[u8], timeout: Duration) -> Result<Vec<u8>> {
        if snapshot.len() > MAX_SNAPSHOT {
            bail!("a snapshot is at most {MAX_SNAPSHOT} bytes");
        }
        self.request_member(member, GROUP_SNAPSHOT_PATH, snapshot, timeout).await
    }

    /// Asks a device that is not linked yet (pairing), at a destination it gave out of band (the link code).
    pub async fn request_unlinked(
        &self,
        destination: DestinationHash,
        path: &str,
        body: &[u8],
        timeout: Duration,
    ) -> Result<Vec<u8>> {
        let link = self
            .handle
            .establish_link(destination)
            .await
            .map_err(|e| anyhow!("not reachable: {e:?}"))?;
        self.handle
            .identify(link, self.my_identity)
            .await
            .map_err(|e| anyhow!("could not identify: {e:?}"))?;
        // The hello of a device the other end does not list is not answered, and pairing does not need it: send it and
        // do not wait.
        {
            let handle = self.handle.clone();
            let body = hello_body(&self.device, &self.my_identity);
            tokio::spawn(async move {
                let _ = handle
                    .request_with_response_timeout(link, RequestPathHash::of(HELLO_PATH), &body, exact(Duration::from_secs(5)))
                    .await;
            });
        }
        let r = tokio::time::timeout(
            timeout + Duration::from_secs(1),
            self.handle.request_with_response_timeout(
                link,
                RequestPathHash::of(path),
                body,
                exact(timeout),
            ),
        )
        .await;
        let _ = self.handle.close_link(link);
        match r {
            Ok(Ok((reply, _))) => unpack_bin(reply),
            Ok(Err(e)) => Err(anyhow!("the request failed: {e:?}")),
            Err(_) => Err(anyhow!("timed out")),
        }
    }

    /// Tells a linked device something changed (acknowledged, in order).
    pub async fn notify(&self, peer: &PublicKey, body: &[u8]) -> Result<()> {
        let link = self.link_to(peer, Duration::from_secs(10)).await?;
        match self
            .handle
            .send_channel_message(link, NOTIFY_TYPE, body)
            .await
        {
            Ok(_) => Ok(()),
            Err(e) => {
                self.forget_link(peer, link);
                Err(anyhow!("not delivered: {e:?}"))
            }
        }
    }

    /// Nearby linking: the page opened. Takes an unused pairing address and answers for it ([`nearby`]).
    pub async fn pair_open(&self, me: PairSelf) -> Result<()> {
        self.nearby.open(me, PairPageMode::Any).await
    }

    /// Opens discovery with the restrictions of the authenticated browser page.
    pub async fn pair_open_scoped(&self, me: PairSelf, mode: PairPageMode) -> Result<()> {
        self.nearby.open(me, mode).await
    }

    /// Nearby linking: the page closed. Stops announcing and answering; nothing in progress is kept.
    pub async fn pair_close(&self) {
        self.nearby.close().await
    }

    /// Nearby linking: the devices heard nearby that gave their name, while our page is open.
    pub fn pair_list(&self) -> Vec<NearbyDevice> {
        self.nearby.list()
    }

    /// Nearby linking: Link was tapped on the device `id` of [`RnsNode::pair_list`].
    pub async fn pair_link(&self, id: &str, me: PairSelf) -> Result<()> {
        self.nearby.link(id, me).await
    }

    /// A group invite over Nearby: the same exchange as [`RnsNode::pair_link`], carrying `info`; the handler is told when both
    /// devices have the words ([`Handler::group_invite_ready`]).
    pub async fn pair_invite(&self, id: &str, me: PairSelf, info: InviteInfo) -> Result<()> {
        self.nearby.invite(id, me, info).await
    }

    /// Nearby linking: where it stands.
    pub fn pair_status(&self) -> PairStatus {
        self.nearby.status()
    }

    /// Nearby linking: Link (`true`) or Cancel on the words.
    pub async fn pair_answer(&self, ok: bool) -> Result<()> {
        self.nearby.answer(ok).await
    }

    /// The Nearby state itself (tests: the pool, the clock, who was heard).
    pub fn nearby(&self) -> &Arc<nearby::Nearby> {
        &self.nearby
    }

    /// Stops the node and its thread.
    pub fn connector_observer(&self)->Arc<dyn Fn(std::time::Instant)+Send+Sync>{
        let handler=self.state.lock().unwrap().handler.as_ref().map(Arc::downgrade);let active=self.connector_active.clone();
        Arc::new(move|observed|{if active.load(std::sync::atomic::Ordering::Acquire){if let Some(handler)=handler.as_ref().and_then(|h|h.upgrade()){handler.connector_changed(observed);}}})
    }
    /// Writes the routes now (what changed since the last write). Does nothing when [`Config::route_dir`] was `None`. The app calls it
    /// when it goes to the background; the node also writes every 30 minutes and when it stops.
    pub async fn flush_routes(&self) -> Result<()> {
        match &self.routes {
            Some(f) => f.flush().await,
            None => Ok(()),
        }
    }
    /// What restoring the routes did at start.
    pub fn route_restore(&self) -> route_store::RestoreReport {
        self.route_restore
    }
    pub fn stop(&self) {
        {
            let mut wifi=self.wifi.lock().unwrap();
            self.connector_active.store(false,std::sync::atomic::Ordering::Release);
            if let Some(status)=wifi.take() {status.disable();}
        }
        let flights:Vec<_>=self.link_setups.lock().unwrap().drain().map(|(_,flight)|flight).collect();
        for flight in flights {flight.retire();}
        // What this node heard and armed is dropped with it.
        prns_core::routing::links::establish::via::clear_node(self.state.lock().unwrap().scope);
        for t in &self.tasks {
            t.abort();
        }
        self.reactor.lock().unwrap().stop();
    }

    /// Wait until the separate reactor has stopped serving and released its interfaces.
    pub fn stop_and_join(&self) {
        self.stop();
        self.reactor.lock().unwrap().join();
    }
}

/// Tests only: what the node reports as it happens (every Prns event, every accepted announce), taken by [`test_take_diag`].
#[cfg(feature = "test-hooks")]
static DIAG: Mutex<Vec<String>> = Mutex::new(Vec::new());

#[cfg(feature = "test-hooks")]
fn diag_push(mut line: String) {
    line.truncate(240);
    DIAG.lock().unwrap().push(line);
}

/// Tests only: the lines [`diag_push`] collected since the last call.
#[cfg(feature = "test-hooks")]
pub fn test_take_diag() -> Vec<String> {
    std::mem::take(&mut *DIAG.lock().unwrap())
}

/// The attachment epoch of `id` now: a new one means the interface reconnected (same id, new socket).
fn epoch_of(handle: &PrnsNodeHandle, id: InterfaceId) -> Option<u64> {
    handle.interface_inventory().into_iter().find(|i| i.snapshot.id == id).map(|i| i.attachment_epoch)
}

/// What `destination`'s route in the node's routing table comes in on (its next-hop interface: Prns `NodeIntrospection::route`).
fn via_interface(state:&State,interface:InterfaceId)->Via {
    match state.iface_entry.get(&interface) {
        Some(id)=>Via::Entry(id.clone()),
        None=>match interface.kind() {
            Some(InterfaceKind::AutoWifi|InterfaceKind::WifiPeer)=>Via::Wifi,
            Some(InterfaceKind::BluetoothAuto|InterfaceKind::BluetoothPeer)=>Via::Bluetooth,
            _=>Via::Other,
        }
    }
}


async fn route_via(handle: &PrnsNodeHandle, state: &Arc<Mutex<State>>, destination: DestinationHash) -> Option<Via> {
    let route = handle.route(destination).await?;
    let s = state.lock().unwrap();
    Some(match s.iface_entry.get(&route.interface) {
        Some(id) => Via::Entry(id.clone()),
        None => match route.interface.kind() {
            Some(InterfaceKind::AutoWifi | InterfaceKind::WifiPeer) => Via::Wifi,
            Some(InterfaceKind::BluetoothAuto | InterfaceKind::BluetoothPeer) => Via::Bluetooth,
            _ => Via::Other,
        },
    })
}

/// The cap of the entry point `asker`'s route goes through (none: it does not go through an entry point, or the entry has none).
/// The route table is asked first; with no route in it, the entry the asker's announce was last heard through.
async fn asker_cap(handle: &PrnsNodeHandle, state: &Arc<Mutex<State>>, asker: PublicKey) -> Option<u64> {
    let destination = state.lock().unwrap().destination_of.get(asker.as_bytes()).copied();
    let via = match destination {
        Some(d) => route_via(handle, state, d).await,
        None => None,
    };
    let s = state.lock().unwrap();
    let via = via.or_else(|| s.heard.get(asker.as_bytes()).cloned());
    match via {
        Some(Via::Entry(id)) => s.caps.get(&id).copied(),
        _ => None,
    }
}

/// The class a link counts as while this device is `metered` (on mobile data, downloads over it not allowed): a Fast link that goes
/// out through an entry point (`via`, the only kind that can use the cellular connection) is held to Medium, so only notes and files up
/// to 10 MiB go and the big kinds wait for Wi-Fi. A Wi-Fi, hotspot or Bluetooth link, and one not known, keep their class.
pub(crate) fn metered_class(class: Speed, metered: bool, via: Option<&Via>) -> Speed {
    if metered && class == Speed::Fast && matches!(via, Some(Via::Entry(_))) { Speed::Medium } else { class }
}

fn group_route(handle: &PrnsNodeHandle, state: &Arc<Mutex<State>>, link: LinkId, rate: Option<f64>) -> GroupRoute {
    let (via, iface, rtt, metered, byte_cap) = {
        let s = state.lock().unwrap();
        let via = s.link_via.get(&link).cloned();
        let cap = match &via {
            Some(Via::Entry(id)) => s.caps.get(id).copied(),
            _ => None,
        };
        (via, s.link_iface.get(&link).copied(), s.link_info.get(&link).and_then(|info| info.1), s.metered, cap)
    };
    let bluetooth = matches!(via, Some(Via::Bluetooth));
    let hop = iface.and_then(|id| handle.interface_timing_inventory().into_iter().find(|i| i.id == id).map(|i| i.bitrate.get()));
    let speed = if via.is_none() { Speed::Slow } else { speed::classify_link(rtt, rate, hop, bluetooth) };
    GroupRoute { speed: metered_class(speed, metered, via.as_ref()), byte_cap, bluetooth }
}

/// The interface of the link open to `peer`: the one this device opened ([`State::link_to`]), else one the device opened to us whose
/// hello checked out; `None` when there is none.
fn current_link_via(s: &State, peer: &[u8; 32]) -> Option<Via> {
    if let Some(v) = s.link_to.get(peer).and_then(|l| s.link_via.get(l)) {
        return Some(v.clone());
    }
    s.verified.iter().filter(|(_, (d, _))| d == peer).find_map(|(l, _)| s.link_via.get(l).cloned())
}

/// The interface `interface` as the log names it: an entry point by its address, Wi-Fi, Bluetooth, or "other".
pub(crate) fn iface_label(s: &State, interface: InterfaceId) -> String {
    match (via_interface(s, interface), s.gone_iface.get(&interface)) {
        (Via::Other, Some(addr)) => addr.clone(),
        (via, _) => route_label(s, &via),
    }
}

/// Tells the handler (if any) about a link event; never call with the state lock held.
pub(crate) fn link_event(handler: &Option<Arc<dyn Handler>>, peer: Option<&[u8; 32]>, head: &str, tail: &str) {
    if let Some(h) = handler {
        h.link_event(peer.and_then(|p| PublicKey::from_bytes(p).ok()), head, tail);
    }
}

/// How a route is named in the log: an entry point by its address, Wi-Fi, or anything else.
fn route_label(s: &State, via: &Via) -> String {
    match via {
        Via::Wifi => "Wi-Fi".to_string(),
        Via::Bluetooth => "Bluetooth".to_string(),
        Via::Other => "other".to_string(),
        Via::Entry(id) => s.entries.get(id).map_or("an entry point that was removed".to_string(), |e| e.wire.addr.clone()),
    }
}

/// The nominal bitrate (bits a second) of the interface the route to `destination` leaves by, when Prns knows it.
async fn first_hop(handle: &PrnsNodeHandle, destination: DestinationHash) -> Option<u64> {
    let route = handle.route(destination).await?;
    handle.interface_timing_inventory().into_iter().find(|i| i.id == route.interface).map(|i| i.bitrate.get())
}

/// Whether the route to `destination` leaves by a Bluetooth peer interface (Prns's interface kind, not a name anyone typed), when
/// there is a route. Bluetooth is never Fast ([`speed::classify_link`]).
async fn first_hop_is_bluetooth(handle: &PrnsNodeHandle, destination: DestinationHash) -> Option<bool> {
    let route = handle.route(destination).await?;
    Some(route.interface.kind() == Some(InterfaceKind::BluetoothPeer))
}

/// Records what the route's first hop says on `peer`'s speed state: what a link opened over it and a route that moved both do.
/// A hop not known (no route) leaves what was there.
fn apply_first_hop(speeds: &Speeds, peer: &PublicKey, first_hop: Option<u64>, bluetooth: Option<bool>) {
    if let Some(hop) = first_hop {
        speeds.set_first_hop(peer, Some(hop));
    }
    if let Some(bluetooth) = bluetooth {
        speeds.set_first_hop_bluetooth(peer, bluetooth);
    }
}

/// The route to `peer` moved to another interface: its first hop and Bluetooth flag are read again, in place, so the class follows
/// the route (Bluetooth is Medium and paced; Wi-Fi or TCP is classed by measurement), without closing the link.
async fn follow_route(handle: &PrnsNodeHandle, speeds: &Speeds, peer: [u8; 32], destination: DestinationHash) {
    let Ok(peer) = PublicKey::from_bytes(&peer) else { return };
    let (hop, bluetooth) = (first_hop(handle, destination).await, first_hop_is_bluetooth(handle, destination).await);
    apply_first_hop(speeds, &peer, hop, bluetooth);
}

/// Records an announce heard from device `k` on `iface` (the device's "heard" state, which is what makes it reachable), unless
/// [`outranked_by_route`] holds. Returns `(now, was)` when the device's route moved ([`note_route`]).
fn hear_announce(s: &mut State, k: [u8; 32], via: Via, iface: InterfaceId, online: &HashSet<InterfaceId>) -> Option<(String, String)> {
    // An announce on a lower-ranked interface does not replace a route on a higher-ranked one that is
    // still up and was heard within HEARD_FRESH (Prns's table is last-announce-wins; Cache's view is not).
    let held = outranked_by_route(s, &k, iface, online);
    // An entry point's interface that was dropped (a lost connection) is forgotten together with what was heard through it. An
    // announce event queued before that and handled after it must not bring the device back: nothing would clear it again.
    let forgotten = !s.iface_entry.contains_key(&iface) && s.gone_iface.contains_key(&iface);
    if held || forgotten {
        return None;
    }
    let moved = note_route(s, k, &via);
    // A device heard for the first time is not "again": the round every device makes at its start, and
    // the notices, cover it (and a round at that instant can ask before the link can be made).
    s.heard.insert(k, via);
    s.heard_iface.insert(k, iface);
    s.heard_at.insert(k, std::time::Instant::now());
    moved
}

/// Whether an announce for `peer` that came in on `iface` must not replace the route Cache holds: that route is on an interface of
/// a higher rank ([`link_supervisor::rank_of`]) that is still online and was heard within [`link_supervisor::HEARD_FRESH`]. A
/// higher or equal rank replaces it; so does anything once that interface is gone or has been silent.
fn outranked_by_route(s: &State, peer: &[u8; 32], iface: InterfaceId, online: &HashSet<InterfaceId>) -> bool {
    let (Some(held), Some(at)) = (s.heard_iface.get(peer), s.heard_at.get(peer)) else { return false };
    *held != iface
        && online.contains(held)
        && at.elapsed() <= link_supervisor::HEARD_FRESH
        && link_supervisor::rank_of(s, iface) < link_supervisor::rank_of(s, *held)
}

/// Records where `peer`'s route goes through and returns `(now, was)` when that is a different place than the last one recorded
/// (never for the first route learned, and never for an unchanged one).
fn note_route(s: &mut State, peer: [u8; 32], via: &Via) -> Option<(String, String)> {
    let now = route_label(s, via);
    match s.last_route.insert(peer, now.clone()) {
        Some(was) if was != now => Some((now, was)),
        _ => None,
    }
}

/// A standard Reticulum path request for a stored destination; a returned path makes it reachable (over whatever
/// transport nodes carry it: nothing here needs a direct neighbour). The interface it came in on is learned from the
/// announce that answers, or else from the routing table ([`route_via`]).
#[cfg_attr(feature="diagnostics", tracing::instrument(target="cache::diagnostics", name="rns_path", skip_all, fields(operationCode=8u64)))]
async fn find_path(
    handle: &PrnsNodeHandle,
    state: &Arc<Mutex<State>>,
    speeds: &Speeds,
    peer: [u8; 32],
    destination: DestinationHash,
) -> bool {
    // Coalesce demand and scheduled discovery of the same destination, including cancellation.
    let (mut receiver, sender) = {
        let mut s = state.lock().unwrap();
        match s.path_flights.get(destination.as_bytes()) {
            Some(receiver) => (receiver.clone(), None),
            None => {
                let (sender, receiver) = tokio::sync::watch::channel(None);
                s.path_flights.insert(*destination.as_bytes(), receiver.clone());
                (receiver, Some(sender))
            }
        }
    };
    let Some(sender) = sender else {
        return receiver.wait_for(|value| value.is_some()).await.map(|value| value.unwrap_or(false)).unwrap_or(false);
    };
    struct Flight {
        state: Arc<Mutex<State>>,
        destination: DestinationHash,
        sender: tokio::sync::watch::Sender<Option<bool>>,
    }
    impl Drop for Flight {
        fn drop(&mut self) {
            let incomplete = self.sender.borrow().is_none();
            if incomplete { self.sender.send_replace(Some(false)); }
            self.state.lock().unwrap().path_flights.remove(self.destination.as_bytes());
        }
    }
    let flight = Flight { state: state.clone(), destination, sender };
    let result = match tokio::time::timeout(Duration::from_secs(10), handle.request_path(destination)).await {
        Ok(Ok(_)) => {
            // A path found by a request brings no announce of its own to hear (it may already be in the table), so the interface of
            // the route is read from the routing table. An announce heard meanwhile (or before) has set the better answer: only
            // "not known" and "anything else" give way to it.
            let via = route_via(handle, state, destination).await.unwrap_or(Via::Other);
            let (moved, handler) = {
                let mut s = state.lock().unwrap();
                let mut moved = None;
                match s.heard.get(&peer) {
                    None | Some(Via::Other) => {
                        moved = note_route(&mut s, peer, &via);
                        s.heard.insert(peer, via);
                    }
                    Some(_) => {}
                }
                (moved, s.handler.clone())
            };
            if moved.is_some() {
                follow_route(handle, speeds, peer, destination).await;
            }
            if let (Some((now, was)), Some(h), Ok(k)) = (moved, handler, PublicKey::from_bytes(&peer)) {
                h.route_moved(k, &now, &was, RouteFrom::PathResponse);
            }
            true
        }
        _ => false,
    };
    flight.sender.send_replace(Some(result));
    #[cfg(feature="diagnostics")]
    tracing::info!(target:"cache::diagnostics",operationCode=8u64,phaseCode=6u64,outcomeCode=if result{1u64}else{2u64},reasonCode=if result{0u64}else{64u64},pathKnown=result);
    result
}

/// The linked device whose hello checked out on `link`, if it still does: the identity on the link is the one the hello
/// was for, and the device is still in the list.
fn verified_device(s: &State, link: &LinkId, identity: Option<IdentityHash>) -> Option<PublicKey> {
    let (device, hello_id) = s.verified.get(link)?;
    if identity != Some(*hello_id) || !s.peers.contains(device) {
        return None;
    }
    PublicKey::from_bytes(device).ok()
}

/// The member table and its `lxmf.delivery` index, from the rows a caller gives.
type MemberTables = (HashMap<[u8; 32], MemberInfo>, HashMap<[u8; 16], [u8; 32]>);

fn member_table(rows: &[MemberRow]) -> MemberTables {
    let mut table = HashMap::new();
    let mut by_delivery = HashMap::new();
    for (dev, rid, groups) in rows {
        if !groups.is_empty() {
            by_delivery.insert(lxmf::delivery_hash(&PublicIdentityMaterial::from_bytes(*rid)), *dev.as_bytes());
        }
        table.insert(*dev.as_bytes(), MemberInfo { rid: *rid, groups: groups.clone() });
    }
    (table, by_delivery)
}

fn group_destinations(rows: &[MemberRow]) -> HashSet<[u8; 16]> {
    rows.iter().filter(|(_, _, groups)| !groups.is_empty()).filter_map(|(_, rid, _)| {
        let destination = member_destination(*rid).ok()?;
        Some(*destination.as_bytes())
    }).collect()
}

fn member_destination(rid: Rid) -> Result<DestinationHash> {
    let identity = PublicIdentityMaterial::from_bytes(rid).identity_hash();
    personal_rns::routing::announce::derive_single_destination_hash(&identity, APP_NAME, ASPECTS)
        .map_err(|e| anyhow!("bad destination name: {e:?}"))
}

/// The member (not linked) whose hello checked out on `link`, if it still does: the identity on the link is the one the hello was
/// for, and the device is still a member and still not linked.
fn verified_member(s: &State, link: &LinkId, identity: Option<IdentityHash>, path: &str) -> Option<PublicKey> {
    let (device, hello_id) = s.verified_members.get(link)?;
    let member = s.members.get(device)?;
    if identity != Some(*hello_id) || s.peers.contains(device) || (member.groups.is_empty() && path != GROUP_ROSTER_PATH) {
        return None;
    }
    PublicKey::from_bytes(device).ok()
}

/// An LXMF packet's data (the destination hash is in the packet header, not in the data): the sender's identity, device key and
/// Cache payload, when the sender is a listed member, the signature checks out and the message is a `cache.v1` one.
fn read_lxmf(state: &Mutex<State>, dest: DestinationHash, data: &[u8]) -> Option<([u8; 32], Rid, PublicKey, Vec<u8>)> {
    let source: [u8; lxmf::HASH_LEN] = data.get(..lxmf::HASH_LEN)?.try_into().ok()?;
    let (dev, rid) = {
        let s = state.lock().unwrap();
        let dev = *s.member_by_delivery.get(&source)?;
        (dev, s.members.get(&dev)?.rid)
    };
    let message = lxmf::unpack_opportunistic(dest.as_bytes(), data, &PublicIdentityMaterial::from_bytes(rid)).ok()?;
    let payload = message.cache_payload()?.to_vec();
    Some((message.message_id, rid, PublicKey::from_bytes(&dev).ok()?, payload))
}

/// True when the hello on `link` verified a device that is no longer linked but is in the former set.
fn verified_former_device(s: &State, link: &LinkId, identity: Option<IdentityHash>) -> bool {
    let Some((device, hello_id)) = s.verified.get(link) else {
        return false;
    };
    identity == Some(*hello_id) && !s.peers.contains(device) && s.former.contains(device)
}

/// Responses travel as a msgpack value, as RNS packs them; `respond_bytes` sends a msgpack bin. Unwraps it.
pub(crate) fn unpack_bin(packed: Vec<u8>) -> Result<Vec<u8>> {
    let (len, head) = match packed.first() {
        Some(0xc4) if packed.len() >= 2 => (packed[1] as usize, 2),
        Some(0xc5) if packed.len() >= 3 => (u16::from_be_bytes([packed[1], packed[2]]) as usize, 3),
        Some(0xc6) if packed.len() >= 5 => (
            u32::from_be_bytes([packed[1], packed[2], packed[3], packed[4]]) as usize,
            5,
        ),
        _ => bail!("the answer is not a byte string"),
    };
    if packed.len() != head + len {
        bail!("the answer's length does not match");
    }
    let mut v = packed;
    v.drain(..head);
    Ok(v)
}

fn exact(t: Duration) -> personal_rns::engine::RequestResponseTimeout {
    personal_rns::engine::RequestResponseTimeout::Exact(personal_rns::units::DurationMillis(
        t.as_millis() as u64,
    ))
}

/// What the node keeps of one entry point.
struct Slot {
    /// A salted hash of (host, port, network name, passphrase): an edit is a different fingerprint.
    fp: [u8; 32],
    /// What it takes to attach the interface again (the derived IFAC key, never the passphrase): a lost connection's routes are dropped
    /// by detaching the interface, and a fresh one then keeps trying to reconnect.
    wire: Wire,
    /// Lost its connection: the old interface (same id as the next one will have) was forgotten, and the new one is attached once
    /// the old one is gone from the node, since the same id re-attached too soon would be taken down with it.
    reattach: Option<(InterfaceId, std::time::Instant)>,
    on: bool,
    /// Its interface while attached.
    iid: Option<InterfaceId>,
    t: Tracker,
}

/// The address and the derived IFAC key of an entry point (what [`attach_wire`] needs).
struct Wire {
    /// Roaming interface mode ([`Config::entry_mode_roaming`]).
    roaming: bool,
    addr: String,
    ifac: Option<IfacContext>,
    name: Option<String>,
}

#[derive(Default)]
struct Tracker {
    attached_at: Option<std::time::Instant>,
    /// The interface's connection state when last looked at.
    conn: Option<ConnectionState>,
    /// Since when it has not been Connected (first seen, from attach on).
    not_connected_since: Option<std::time::Instant>,
    /// A valid frame has arrived on this attachment (it passed IFAC and parsed: an announce was heard, or a route or link exists).
    valid: bool,
    announced_at: Option<std::time::Instant>,
    /// Became Connected since the monitor last ran: announce once on it and ask for paths.
    up_pending: bool,
    /// Was online and now is Reconnecting, Failed or Disconnected, since the monitor last ran: its routes are dropped.
    lost_pending: bool,
    /// [`Tracker::lost_pending`] was set although no look had seen it online (it delivered an announce before the first look): the
    /// link supervisor never saw the interface go either, so the entry monitor hands it over ([`State::lost_unseen`]).
    lost_unseen: bool,
    /// Connected and [`ENTRY_ANNOUNCE_EVERY`] has passed since the last announce on it.
    due_pending: bool,
}

fn unix_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_millis() as u64)
}

fn judge(slot: &Slot, now: std::time::Instant) -> EntryState {
    if !slot.on || (slot.iid.is_none() && slot.reattach.is_none()) {
        return EntryState::Off;
    }
    let t = &slot.t;
    match t.conn {
        Some(ConnectionState::Connected | ConnectionState::Degraded) => {
            if t.valid {
                EntryState::Connected
            } else {
                EntryState::NothingHeard
            }
        }
        Some(ConnectionState::Disabled) => EntryState::Off,
        _ => {
            let since = t.not_connected_since.or(t.attached_at);
            if since.is_some_and(|c| now.duration_since(c) > NOT_ANSWERING_AFTER) {
                EntryState::NotAnswering
            } else {
                EntryState::Connecting
            }
        }
    }
}

/// Looks at every attached entry point's interface once and updates what is known of it.
fn observe_entries(handle: &PrnsNodeHandle, state: &Arc<Mutex<State>>) {
    if state.lock().unwrap().entries.values().all(|s| s.iid.is_none()) {
        return;
    }
    let snaps = handle.interfaces();
    let now = std::time::Instant::now();
    let mut s = state.lock().unwrap();
    for slot in s.entries.values_mut() {
        let Some(iid) = slot.iid else { continue };
        let Some(sn) = snaps.iter().find(|x| x.id == iid) else { continue };
        let t = &mut slot.t;
        let was_connected = matches!(t.conn, Some(ConnectionState::Connected));
        let was_online = matches!(t.conn, Some(ConnectionState::Connected | ConnectionState::Degraded));
        let connected = matches!(sn.connection, ConnectionState::Connected);
        // An entry that delivered a valid frame before the first look at it was online, even if no look saw it Connected.
        if (was_online || (t.conn.is_none() && t.valid))
            && matches!(sn.connection, ConnectionState::Reconnecting | ConnectionState::Failed | ConnectionState::Disconnected)
        {
            t.lost_pending = true;
            t.lost_unseen = !was_online;
        }
        t.conn = Some(sn.connection);
        if sn.destinations > 0 || sn.links > 0 {
            t.valid = true;
        }
        if connected {
            t.not_connected_since = None;
            if !was_connected {
                t.up_pending = true;
                t.announced_at = Some(now);
            } else if t.announced_at.is_some_and(|a| now.duration_since(a) >= ENTRY_ANNOUNCE_EVERY) {
                t.due_pending = true;
                t.announced_at = Some(now);
            }
        } else {
            if t.not_connected_since.is_none() {
                t.not_connected_since = Some(now);
            }
        }
    }
}

/// Announces the sync destination and, the same way, `lxmf.delivery` (owner decision 2026-12-08), both with empty app data, on `target`.
/// Whether the sync destination's announce was accepted.
pub(crate) async fn announce_both(handle: &PrnsNodeHandle, me: DestinationHash, lxmf: DestinationHash, target: AnnounceTarget) -> bool {
    let accepted = handle.announce_now(AnnounceNow { destination: me, target, app_data: AnnounceAppData::Data(Default::default()) }).await.is_ok();
    let _ = handle.announce_now(AnnounceNow { destination: lxmf, target, app_data: AnnounceAppData::Data(Default::default()) }).await;
    accepted
}

/// How fast a link carries an announce: a fast one (a TCP client, whether an internet relay or over mobile data, a TCP peer, or
/// Wi-Fi) or a slow one (Bluetooth, and anything else: radio such as LoRa).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LinkSpeed {
    Fast,
    Slow,
}

/// The [`LinkSpeed`] of an interface of this kind.
pub fn link_speed(kind: Option<InterfaceKind>) -> LinkSpeed {
    match kind {
        Some(InterfaceKind::WifiPeer | InterfaceKind::TcpClient | InterfaceKind::TcpServerPeer) => LinkSpeed::Fast,
        _ => LinkSpeed::Slow,
    }
}

/// True when there is at least one link and every one is slow.
pub fn links_all_slow(kinds: &[Option<InterfaceKind>]) -> bool {
    !kinds.is_empty() && kinds.iter().all(|k| link_speed(*k) == LinkSpeed::Slow)
}

/// The routine announce schedule's carrier for an interface: `None` for a supervisor (it announces on each actual peer). Wi-Fi and
/// TCP links are local; Bluetooth and radio (an RNode, or anything else) are constrained.
fn carrier_for(kind: Option<InterfaceKind>, rnode: bool) -> Option<Carrier> {
    if rnode {
        return Some(Carrier::Constrained);
    }
    match kind {
        Some(InterfaceKind::AutoWifi | InterfaceKind::BluetoothAuto | InterfaceKind::TcpServer) => None,
        Some(InterfaceKind::WifiPeer | InterfaceKind::TcpClient | InterfaceKind::TcpServerPeer) => Some(Carrier::Local),
        _ => Some(Carrier::Constrained),
    }
}

/// Entry points retain connect/six-hour announces. Path discovery joins the bounded fair sweep;
/// raw usable-member transitions schedule the other carriers without waiting for routine refresh.
async fn entry_monitor(handle: PrnsNodeHandle, state: Arc<Mutex<State>>, me: DestinationHash, lxmf: DestinationHash, schedule: Arc<Mutex<Schedule>>, schedule_generation: u64, rnode_ids: Arc<Mutex<Vec<InterfaceId>>>) {
    let mut tick = tokio::time::interval(ENTRY_POLL);
    // Which interfaces were online when last looked at, and when the last re-announce for a drop was made (node-wide).
    let mut was_online: HashMap<InterfaceId, bool> = HashMap::new();
    let mut last_drop_announce: Option<std::time::Instant> = None;
    loop {
        tick.tick().await;
        observe_entries(&handle, &state);
        let entries: Vec<_> = state.lock().unwrap().iface_entry.keys().copied().collect();
        let rnodes = rnode_ids.lock().unwrap().clone();
        let inventory = handle.interface_inventory();
        let ready: Vec<_> = inventory.iter().filter_map(|item| {
            let snapshot = &item.snapshot;
            if entries.contains(&snapshot.id) || snapshot.connection != ConnectionState::Connected { return None; }
            let carrier = carrier_for(snapshot.id.kind(), rnodes.contains(&snapshot.id))?;
            Some(ReadyInterface { id: snapshot.id, epoch: item.attachment_epoch, carrier })
        }).collect();
        let now = std::time::Instant::now();
        let due = {
            let mut policy = schedule.lock().unwrap();
            if !policy.is_node(schedule_generation) { break; }
            policy.observe(&ready, now, rand::random());
            let entry_ready = inventory.iter().any(|i| entries.contains(&i.snapshot.id) && matches!(i.snapshot.connection, ConnectionState::Connected | ConnectionState::Degraded));
            let constrained = inventory.iter().any(|i| !entries.contains(&i.snapshot.id)
                && matches!(i.snapshot.connection, ConnectionState::Connected | ConnectionState::Degraded)
                && (rnodes.contains(&i.snapshot.id) || !matches!(i.snapshot.id.kind(), Some(InterfaceKind::AutoWifi | InterfaceKind::WifiPeer | InterfaceKind::BluetoothAuto | InterfaceKind::BluetoothPeer | InterfaceKind::TcpClient | InterfaceKind::TcpServer | InterfaceKind::TcpServerPeer))));
            policy.path_context(entry_ready || !ready.is_empty(), constrained);
            policy.due(now, rand::random())
        };
        for id in due {
            let accepted = announce_both(&handle, me, lxmf, AnnounceTarget::Interface(id)).await;
            let mut policy = schedule.lock().unwrap();
            if policy.is_node(schedule_generation) { policy.announced(id, std::time::Instant::now(), accepted, rand::random()); }
        }
        // An interface that was up and is not any more (an entry lost, Wi-Fi gone): once per [`DROP_REANNOUNCE_GAP`] at most, the node
        // announces itself once on each interface still up, entries included, so peers learn the new path to it.
        {
            let snaps = handle.interfaces();
            let online = |c: ConnectionState| matches!(c, ConnectionState::Connected | ConnectionState::Degraded);
            let dropped = was_online.iter().any(|(id, up)| *up && !snaps.iter().any(|x| x.id == *id && online(x.connection)));
            was_online = snaps.iter().map(|x| (x.id, online(x.connection))).collect();
            let now = std::time::Instant::now();
            if dropped && last_drop_announce.is_none_or(|t| now.duration_since(t) >= DROP_REANNOUNCE_GAP) {
                last_drop_announce = Some(now);
                {
                    let mut policy = schedule.lock().unwrap();
                    if policy.is_node(schedule_generation) { policy.wake(now); }
                }
                // Entry-point behavior is unchanged; other carriers share their policy budget.
                let entry_ids: Vec<_> = state.lock().unwrap().iface_entry.keys().copied().collect();
                for x in snaps.iter().filter(|x| online(x.connection) && entry_ids.contains(&x.id)) {
                    let _ = announce_both(&handle, me, lxmf, AnnounceTarget::Interface(x.id)).await;
                }
            }
        }
        let (announce, connected, dests, lost) = {
            let mut s = state.lock().unwrap();
            // A lost entry drops its routes and queues discovery through the same shared probe budget.
            // Demand-driven requests can still discover a route promptly.
            let ids: Vec<(String, bool)> = s
                .entries
                .iter_mut()
                .filter_map(|(id, sl)| std::mem::take(&mut sl.t.lost_pending).then(|| (id.clone(), std::mem::take(&mut sl.t.lost_unseen))))
                .collect();
            let mut lost = Vec::new();
            for (id, unseen) in ids {
                let old = s.entries.get(&id).and_then(|sl| sl.iid);
                if let (true, Some(old)) = (unseen, old) {
                    if let Some(item) = inventory.iter().find(|i| i.snapshot.id == old) {
                        s.lost_unseen.push((old, item.attachment_epoch));
                        s.sup_wake.notify_one();
                    }
                }
                lost.extend(drop_lost_entry(&handle, &mut s, &id));
            }
            finish_reattach(&handle, &mut s);
            let mut announce = Vec::new();
            let mut connected = false;
            for slot in s.entries.values_mut() {
                let Some(iid) = slot.iid else { continue };
                if slot.t.up_pending {
                    slot.t.up_pending = false;
                    slot.t.due_pending = false;
                    announce.push(iid);
                    connected = true;
                } else if slot.t.due_pending {
                    slot.t.due_pending = false;
                    announce.push(iid);
                }
            }
            let dests: Vec<([u8; 32], DestinationHash)> =
                s.destination_of.iter().map(|(k, d)| (*k, *d)).collect();
            (announce, connected, dests, lost)
        };
        if !lost.is_empty() {
            let mut policy = schedule.lock().unwrap();
            if policy.is_node(schedule_generation) { policy.refresh_paths(&lost.iter().map(|(_, d)| *d).collect::<Vec<_>>(), std::time::Instant::now()); }
        }
        for iid in announce {
            let _ = announce_both(&handle, me, lxmf, AnnounceTarget::Interface(iid)).await;
        }
        if connected {
            // Every stored linked device, at once (the periodic loop asks only for the ones not heard yet).
            let mut policy = schedule.lock().unwrap();
            if policy.is_node(schedule_generation) { policy.refresh_paths(&dests.iter().map(|(_, d)| *d).collect::<Vec<_>>(), std::time::Instant::now()); }
        }
    }
}

fn fingerprint(salt: &[u8; 32], e: &EntryPoint) -> [u8; 32] {
    let mut h = blake3::Hasher::new_keyed(salt);
    let field = |h: &mut blake3::Hasher, b: &[u8]| {
        h.update(&(b.len() as u64).to_le_bytes());
        h.update(b);
    };
    field(&mut h, e.host.as_bytes());
    field(&mut h, &e.port.to_le_bytes());
    field(&mut h, e.network_name.as_deref().unwrap_or("").as_bytes());
    field(&mut h, e.passphrase.as_ref().map_or("", |p| p.as_str()).as_bytes());
    *h.finalize().as_bytes()
}

/// Detaches an entry point's interface (dropping its routes at once) and forgets what was heard through it.
fn detach_entry(handle: &PrnsNodeHandle, s: &mut State, id: &str) {
    let Some(slot) = s.entries.get_mut(id) else { return };
    slot.reattach = None;
    if let Some(iid) = slot.iid.take() {
        handle.forget_interface(iid);
        prns_core::routing::links::establish::via::forget_interface(s.scope, iid);
        if s.gone_iface.len() > 64 { s.gone_iface.clear(); }
        s.gone_iface.insert(iid, slot.wire.addr.clone());
        s.iface_entry.remove(&iid);
    }
    let me = Via::Entry(id.to_string());
    s.heard.retain(|_, v| *v != me);
}

/// The `host:port` an entry point connects to (what names its TCP client interface).
fn entry_addr(e: &EntryPoint) -> String {
    let host = if e.host.contains(':') && !e.host.starts_with('[') { format!("[{}]", e.host) } else { e.host.clone() };
    format!("{host}:{}", e.port)
}

fn wire_of(e: &EntryPoint, roaming: bool) -> Wire {
    let name = e.network_name.clone().filter(|n| !n.is_empty());
    let pass = e.passphrase.clone().filter(|p| !p.is_empty());
    // WIDE, as Prns's config gives a TCP client and RNS's TCP default. The copy of the passphrase is wiped as it goes out of scope.
    let ifac = IfacContext::derive(name.as_deref(), pass.as_ref().map(|p| p.as_str()), IfacSize::WIDE);
    drop(pass);
    Wire { roaming, addr: entry_addr(e), ifac, name }
}

/// The policy of a TCP interface (a hub or an entry point). cache: group-only-links (step 4): it is a non-transport interface, so this
/// device never relays for others over it (nothing that arrives on it is passed on, and nothing of anyone else's is sent out on it); its
/// own announces, links and requests go over it as before. `relays` is for the test carriers that stand in for Wi-Fi and Bluetooth, which do
/// relay between circle members. `roaming` is a phone's entry mode; `no_ingress_control` switches the announce flood guard off.
fn tcp_policy(no_ingress_control: bool, roaming: bool, relays: bool) -> prns_core::interfaces::EffectiveInterfacePolicy {
    use prns_core::interfaces::{EgressCapability, IngressCapability, InterfaceCapabilities, InterfaceCommonPolicy, InterfaceMode, TransportCapability};
    let capabilities = (!relays).then_some(InterfaceCapabilities {
        ingress: IngressCapability::Enabled,
        egress: EgressCapability::Enabled(TransportCapability::NoTransport),
    });
    let common = no_ingress_control.then(|| {
        let mut common = InterfaceCommonPolicy::RNS_DEFAULT;
        common.ingress_control.enabled = false;
        common
    });
    personal_rns::interfaces::tcp::configured_policy(personal_rns::interfaces::ConfiguredInterfacePolicy {
        capabilities,
        common,
        bitrate: roaming.then_some(personal_rns::interfaces::tcp::TCP_BITRATE_ESTIMATE),
        mode: roaming.then_some(InterfaceMode::Roaming),
        ..Default::default()
    })
}

fn attach_wire(handle: &PrnsNodeHandle, w: &Wire) -> InterfaceId {
    let client = TcpClientInterface::with_policy(w.addr.clone(), tcp_policy(false, w.roaming, false), ReconnectPolicy::STANDARD);
    let attached = match w.ifac.clone() {
        Some(ifac) => handle.attach_with_ifac_name(client, ifac, w.name.clone()),
        None => handle.attach(client),
    };
    attached.id()
}

fn attach_entry(handle: &PrnsNodeHandle, s: &mut State, e: &EntryPoint) {
    let Some(slot) = s.entries.get_mut(&e.id) else { return };
    let iid = attach_wire(handle, &slot.wire);
    slot.iid = Some(iid);
    slot.t = Tracker { attached_at: Some(std::time::Instant::now()), ..Default::default() };
    s.iface_entry.insert(iid, e.id.clone());
}

/// An entry point that was online and has lost its connection: the routes learned through it point at a dead interface, and Prns
/// keeps routing through them (a path response for the same announce does not replace a live-looking route), so the interface is
/// detached with its routes dropped at once and attached again (it keeps reconnecting), and what was heard through it is
/// forgotten. Returns the linked devices that were reached through it: they are asked for a path now.
fn drop_lost_entry(handle: &PrnsNodeHandle, s: &mut State, id: &str) -> Vec<([u8; 32], DestinationHash)> {
    let me = Via::Entry(id.to_string());
    let lost: Vec<[u8; 32]> = s.heard.iter().filter(|(_, v)| **v == me).map(|(k, _)| *k).collect();
    let Some(slot) = s.entries.get_mut(id) else { return Vec::new() };
    let Some(old) = slot.iid.take() else { return Vec::new() };
    let now = std::time::Instant::now();
    handle.forget_interface(old);
    prns_core::routing::links::establish::via::forget_interface(s.scope, old);
    // Still not answering since the old connection was lost; a new connection (nothing seen on it yet) is attached in a moment.
    slot.t = Tracker { attached_at: Some(now), not_connected_since: Some(slot.t.not_connected_since.unwrap_or(now)), ..Default::default() };
    slot.reattach = Some((old, now));
    if s.gone_iface.len() > 64 { s.gone_iface.clear(); }
    s.gone_iface.insert(old, slot.wire.addr.clone());
    s.iface_entry.remove(&old);
    s.heard.retain(|_, v| *v != me);
    lost.into_iter().filter_map(|k| s.destination_of.get(&k).map(|d| (k, *d))).collect()
}

/// Attaches the interface of every entry point that lost its connection, once the old one is gone from the node (or after 5 s).
fn finish_reattach(handle: &PrnsNodeHandle, s: &mut State) {
    if s.entries.values().all(|sl| sl.reattach.is_none()) {
        return;
    }
    let present: Vec<InterfaceId> = handle.interfaces().iter().map(|x| x.id).collect();
    let ids: Vec<String> = s
        .entries
        .iter()
        .filter(|(_, sl)| sl.reattach.is_some_and(|(old, at)| !present.contains(&old) || at.elapsed() >= Duration::from_secs(5)))
        .map(|(id, _)| id.clone())
        .collect();
    for id in ids {
        let Some(slot) = s.entries.get_mut(&id) else { continue };
        slot.reattach = None;
        let iid = attach_wire(handle, &slot.wire);
        slot.iid = Some(iid);
        slot.t.attached_at = Some(std::time::Instant::now());
        s.iface_entry.insert(iid, id);
    }
}

fn apply_entries(handle: &PrnsNodeHandle, state: &Arc<Mutex<State>>, salt: &[u8; 32], entries: &[EntryPoint]) {
    let mut s = state.lock().unwrap();
    let want: HashSet<&str> = entries.iter().map(|e| e.id.as_str()).collect();
    let gone: Vec<String> = s.entries.keys().filter(|k| !want.contains(k.as_str())).cloned().collect();
    for id in gone {
        detach_entry(handle, &mut s, &id);
        s.entries.remove(&id);
    }
    let roaming = s.entry_roaming;
    for e in entries {
        let fp = fingerprint(salt, e);
        // Already as wanted: same settings, and attached exactly when it is on.
        if s.entries.get(&e.id).is_some_and(|sl| sl.fp == fp && (sl.iid.is_some() || sl.reattach.is_some()) == e.on) {
            continue;
        }
        detach_entry(handle, &mut s, &e.id);
        s.entries.insert(e.id.clone(), Slot { fp, wire: wire_of(e, roaming), reattach: None, on: e.on, iid: None, t: Tracker::default() });
        if e.on {
            attach_entry(handle, &mut s, e);
        }
    }
}

#[cfg(test)]
mod failure_hint_tests {
    use super::*;

    #[test]
    fn a_success_recovers_only_the_failure_it_observed_once() {
        let peer = [7; 32];
        let hint = Arc::new(());
        let mut down = HashMap::from([(peer, hint.clone())]);
        assert!(clear_observed_down(&mut down, &peer, Some(&hint)));
        assert!(!clear_observed_down(&mut down, &peer, Some(&hint)), "a later announce/success cannot repeat the recovery");
        assert!(down.is_empty());
    }

    #[test]
    fn an_older_success_cannot_erase_a_newer_failure() {
        let peer = [7; 32];
        let old = Arc::new(());
        let newer = Arc::new(());
        let mut down = HashMap::from([(peer, newer.clone())]);
        assert!(!clear_observed_down(&mut down, &peer, Some(&old)));
        assert!(Arc::ptr_eq(down.get(&peer).unwrap(), &newer));
        assert!(clear_observed_down(&mut down, &peer, Some(&newer)));
    }

    #[test]
    fn a_request_started_healthy_cannot_clear_a_later_failure() {
        let peer = [7; 32];
        let newer = Arc::new(());
        let mut down = HashMap::from([(peer, newer.clone())]);
        assert!(!clear_observed_down(&mut down, &peer, None));
        assert!(Arc::ptr_eq(down.get(&peer).unwrap(), &newer));
    }
}

#[cfg(test)]
#[path = "../../vendor/prns-ffi-0.3.8/src/bluetooth_auto/listener_notify.rs"]
mod listener_notify_tests;

#[cfg(test)]
mod link_via_now_tests {
    use super::*;

    #[test]
    fn the_via_is_the_open_links_interface_bluetooth_then_the_entry_after_a_move_up() {
        let peer = [7; 32];
        let (ble, relay) = (LinkId::new([1; 16]), LinkId::new([2; 16]));
        let mut s = State::default();
        assert_eq!(current_link_via(&s, &peer), None, "no link, no via");
        s.link_to.insert(peer, ble);
        s.link_via.insert(ble, Via::Bluetooth);
        assert_eq!(current_link_via(&s, &peer), Some(Via::Bluetooth));
        // The move up: the device's link is now the one on the entry point.
        s.link_via.insert(relay, Via::Entry("e1".into()));
        s.link_to.insert(peer, relay);
        assert_eq!(current_link_via(&s, &peer), Some(Via::Entry("e1".into())));
        s.link_to.remove(&peer);
        assert_eq!(current_link_via(&s, &peer), None);
    }

    #[test]
    fn roster_recovery_only_devices_have_no_lxmf_delivery_entry() {
        let device = SecretKey::generate();
        let rid = rid_for(&device);
        let (members, delivery) = member_table(&[(device.public(), rid, Vec::new())]);
        assert!(delivery.is_empty());
        let link = LinkId::new([1; 16]);
        let identity = identity_hash_for(&device);
        let mut state = State { members, ..State::default() };
        state.verified_members.insert(link, (*device.public().as_bytes(), identity));
        assert_eq!(verified_member(&state, &link, Some(identity), GROUP_ROSTER_PATH), Some(device.public()));
        assert_eq!(verified_member(&state, &link, Some(identity), GROUP_SNAPSHOT_PATH), None);
        assert_eq!(verified_member(&state, &link, None, GROUP_ROSTER_PATH), None);
        let (_, delivery) = member_table(&[(device.public(), rid, vec![[1; 16]])]);
        assert_eq!(delivery.len(), 1);
    }

    #[test]
    fn a_link_the_other_device_opened_counts_once_its_hello_checked_out() {
        let peer = [7; 32];
        let inbound = LinkId::new([3; 16]);
        let mut s = State::default();
        s.link_via.insert(inbound, Via::Wifi);
        assert_eq!(current_link_via(&s, &peer), None, "an unverified link is nobody's");
        s.verified.insert(inbound, (peer, IdentityHash::new([4; 16])));
        assert_eq!(current_link_via(&s, &peer), Some(Via::Wifi));
        assert_eq!(current_link_via(&s, &[8; 32]), None);
    }

    #[test]
    fn a_lower_ranked_announce_is_held_only_while_the_better_interface_is_up_and_fresh() {
        let peer = [7; 32];
        let (wifi, ble) = (InterfaceId::from_channel_tag(InterfaceKind::AutoWifi, b"w"), InterfaceId::from_channel_tag(InterfaceKind::BluetoothPeer, b"b"));
        let mut s = State::default();
        let both: HashSet<InterfaceId> = [wifi, ble].into_iter().collect();
        assert!(!outranked_by_route(&s, &peer, ble, &both), "no route yet");
        s.heard_iface.insert(peer, wifi);
        s.heard_at.insert(peer, std::time::Instant::now());
        assert!(outranked_by_route(&s, &peer, ble, &both), "BLE does not replace a fresh Wi-Fi route");
        assert!(!outranked_by_route(&s, &peer, wifi, &both), "the same interface refreshes it");
        s.heard_iface.insert(peer, ble);
        assert!(!outranked_by_route(&s, &peer, wifi, &both), "a better one replaces a worse one");
        s.heard_iface.insert(peer, wifi);
        let only_ble: HashSet<InterfaceId> = [ble].into_iter().collect();
        assert!(!outranked_by_route(&s, &peer, ble, &only_ble), "the better interface is gone: the lower route takes over");
        s.heard_at.insert(peer, std::time::Instant::now() - link_supervisor::HEARD_FRESH - Duration::from_secs(1));
        assert!(!outranked_by_route(&s, &peer, ble, &both), "a stale route is replaced");
    }
}

#[cfg(test)]
mod link_incarnation_tests {
    use super::*;
    #[test]
    fn late_failure_preserves_replacement_and_failure_version() {
        let peer=[7;32]; let old=LinkId::new([1;16]); let new=LinkId::new([2;16]);
        let version=Arc::new(()); let mut s=State::default();
        s.link_to.insert(peer,new); s.down.insert(peer,version.clone());
        s.forget_failed_link(&peer,old);
        assert_eq!(s.link_to.get(&peer),Some(&new));
        assert!(Arc::ptr_eq(s.down.get(&peer).unwrap(),&version));
    }
    #[test]
    fn current_failure_removes_only_its_link_and_marks_down() {
        let peer=[7;32]; let link=LinkId::new([1;16]); let mut s=State::default();
        s.link_to.insert(peer,link); s.forget_failed_link(&peer,link);
        assert!(!s.link_to.contains_key(&peer)); assert!(s.down.contains_key(&peer));
    }
    #[test]
    fn stale_verified_close_does_not_mark_replacement_down() {
        let peer=[7;32]; let old=LinkId::new([1;16]); let new=LinkId::new([2;16]);
        let mut s=State::default(); s.link_to.insert(peer,new);
        s.verified.insert(old,(peer,IdentityHash::new([3;16])));
        s.identity_on_link.insert(old,IdentityHash::new([3;16]));
        s.forget_closed_link(old);
        assert_eq!(s.link_to.get(&peer),Some(&new)); assert!(!s.down.contains_key(&peer));
        assert!(!s.verified.contains_key(&old)); assert!(!s.identity_on_link.contains_key(&old));
    }
    #[test]
    fn current_close_marks_down_without_touching_another_peer() {
        let peer=[7;32]; let other=[8;32]; let link=LinkId::new([1;16]); let new=LinkId::new([2;16]);
        let mut s=State::default(); s.link_to.insert(peer,link); s.link_to.insert(other,new);
        s.forget_closed_link(link);
        assert!(!s.link_to.contains_key(&peer)); assert!(s.down.contains_key(&peer));
        assert_eq!(s.link_to.get(&other),Some(&new)); assert!(!s.down.contains_key(&other));
    }
}

#[cfg(test)]
mod repair_integration_tests {
    use super::*;
    use super::listener_notify_tests::{send_ordered, NotificationSession, Submission};
    use personal_rns::interfaces::bluetooth_auto::{fragments_of, Fragment, Reassembler};
    use std::task::Poll;

    #[tokio::test]
    async fn apple_listener_backpressure_preserves_complete_reticulum_packet() {
        let frame: Vec<u8> = (0..180).map(|n| (n % 251) as u8).collect();
        let session=NotificationSession::new();
        let accepted=Mutex::new(Vec::new()); let attempts=Mutex::new(Vec::new());
        let mut refused=false; let mut scratch=[0;64];
        let send=send_ordered(&session,fragments_of(&frame,50),&mut scratch,
            |f,out| f.encode(out), |bytes| {
                let f=Fragment::decode(bytes).unwrap(); attempts.lock().unwrap().push(f.seq);
                if f.seq==1 && !refused { refused=true; Submission::Backpressure }
                else { accepted.lock().unwrap().push(bytes.to_vec()); Submission::Accepted }
            });
        tokio::pin!(send);
        assert!(matches!(std::future::poll_fn(|cx| Poll::Ready(send.as_mut().poll(cx))).await,Poll::Pending));
        assert_eq!(*attempts.lock().unwrap(),vec![0,1]);
        assert_eq!(accepted.lock().unwrap().len(),1);
        session.ready(); assert_eq!(send.await,Ok(()));
        assert_eq!(*attempts.lock().unwrap(),vec![0,1,1,2,3]);
        let mut reassembler=Reassembler::<512>::new(); let mut reconstructed=None;
        for bytes in accepted.lock().unwrap().iter() {
            if let Some(frame)=reassembler.absorb(&Fragment::decode(bytes).unwrap()) { reconstructed=Some(frame.to_vec()); }
        }
        assert_eq!(reconstructed,Some(frame.clone()));
    }

    struct RequestGate { started: tokio::sync::Notify, release: Arc<tokio::sync::Notify> }
    impl Handler for RequestGate {
        fn request(&self, asker: Asker, _path: &str, body: Vec<u8>) -> BoxFut<Result<Vec<u8>>> {
            assert!(matches!(asker,Asker::Linked(_)),"the test must use authenticated links");
            if body==b"hold" {
                self.started.notify_one();
                // The provider must not answer the old request. Its task is released at cleanup.
                let release=self.release.clone();
                return Box::pin(async move { release.notified().await; Ok(Vec::new()) });
            }
            Box::pin(async move { Ok(body) })
        }
        fn notify(&self,_from:PublicKey,_body:Vec<u8>) {}
    }
    fn config(key:&SecretKey,other:&SecretKey,iface:Iface)->Config {
        Config { device:key.clone(), interfaces:vec![iface],
            peers:vec![(other.public(),Some(destination_for(other).unwrap()))],
            wifi_group:None,paths:vec!["/cache/index".into()],open_paths:vec![],
            max_bytes:1024*1024,blobs:None,pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false}
    }
    #[tokio::test(flavor="multi_thread",worker_threads=4)]
    async fn failed_old_request_does_not_forget_authenticated_replacement() {
        let ka=SecretKey::generate(); let kb=SecretKey::generate();
        let port=std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        let gate=Arc::new(RequestGate{started:tokio::sync::Notify::new(),release:Arc::new(tokio::sync::Notify::new())});
        let a=RnsNode::start(config(&ka,&kb,Iface::TcpListen(format!("127.0.0.1:{port}"))),gate.clone()).await.unwrap();
        let b=RnsNode::start(config(&kb,&ka,Iface::TcpConnect(format!("127.0.0.1:{port}"))),gate.clone()).await.unwrap();
        let result=async {
            tokio::time::timeout(Duration::from_secs(10),async {
                while !(a.reachable(&kb.public()) && b.reachable(&ka.public())) {
                    a.announce().await.unwrap(); b.announce().await.unwrap();
                    tokio::time::sleep(Duration::from_millis(100)).await;
                }
            }).await.unwrap();
            let peer=ka.public();
            let old=b.request(&peer,"/cache/index",b"hold",Duration::from_secs(10));
            tokio::pin!(old);
            tokio::select! {
                _=gate.started.notified()=>{},
                result=&mut old=>panic!("old request ended before barrier: {result:?}"),
                _=tokio::time::sleep(Duration::from_secs(12))=>panic!("provider barrier not reached"),
            }
            let l1=b.state.lock().unwrap().link_to[peer.as_bytes()];
            // Stop polling the old request before its error cleanup. Retire L1, then fully
            // authenticate L2 using the unchanged explicit relink and request paths.
            b.relink(&peer);
            assert_eq!(b.request(&peer,"/cache/index",b"new",Duration::from_secs(10)).await.unwrap(),b"new");
            let l2=b.state.lock().unwrap().link_to[peer.as_bytes()]; assert_ne!(l1,l2);
            assert!(old.await.is_err());
            assert_eq!(b.state.lock().unwrap().link_to.get(peer.as_bytes()),Some(&l2));
            assert!(!b.state.lock().unwrap().down.contains_key(peer.as_bytes()));
            assert_eq!(b.request(&peer,"/cache/index",b"still-new",Duration::from_secs(10)).await.unwrap(),b"still-new");
        };
        let finished=tokio::time::timeout(Duration::from_secs(40),result).await;
        gate.release.notify_one(); a.stop(); b.stop(); finished.unwrap();
    }
}

#[cfg(all(test, feature = "test-hooks"))]
mod blob_link_ownership_tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Condvar;
    struct Provider {
        entered: tokio::sync::Notify,
        gate: (Mutex<bool>, Condvar),
        blob_calls: AtomicUsize,
        hold_first: bool,
    }
    impl Provider {
        fn release(&self) { *self.gate.0.lock().unwrap() = true; self.gate.1.notify_all(); }
    }
    impl Handler for Provider {
        fn request(&self, asker: Asker, _: &str, body: Vec<u8>) -> BoxFut<Result<Vec<u8>>> {
            assert!(matches!(asker, Asker::Linked(_)));
            if body == b"timeout" { return Box::pin(std::future::pending()); }
            Box::pin(async move { Ok(body) })
        }
        fn notify(&self, _: PublicKey, _: Vec<u8>) {}
        fn refuse_blobs(&self) -> bool {
            if self.blob_calls.fetch_add(1, Ordering::SeqCst) == 0 {
                self.entered.notify_one();
                if self.hold_first {
                    let guard = self.gate.0.lock().unwrap();
                    drop(self.gate.1.wait_while(guard, |released| !*released).unwrap());
                }
                true
            } else { false }
        }
    }
    struct Fixture {
        a: RnsNode, b: RnsNode, peer: PublicKey, provider: Arc<Provider>,
        source: cache_store::Store, sink: cache_store::Store,
        _dirs: (tempfile::TempDir, tempfile::TempDir),
    }
    impl Drop for Fixture {
        fn drop(&mut self) { self.provider.release(); self.a.stop(); self.b.stop(); }
    }
    async fn fixture(hold_first: bool) -> Fixture {
        let ka=SecretKey::generate(); let kb=SecretKey::generate();
        let dirs=(tempfile::tempdir().unwrap(),tempfile::tempdir().unwrap());
        let source=cache_store::Store::open(&dirs.0.path().join("store"),cache_store::Options::default()).unwrap();
        let sink=cache_store::Store::open(&dirs.1.path().join("store"),cache_store::Options::default()).unwrap();
        let provider=Arc::new(Provider { entered:tokio::sync::Notify::new(),gate:(Mutex::new(false),Condvar::new()),blob_calls:AtomicUsize::new(0),hold_first });
        let port=std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        let config=|key:&SecretKey,other:&SecretKey,iface:Iface,store:cache_store::Store| Config {
            device:key.clone(),interfaces:vec![iface],peers:vec![(other.public(),Some(destination_for(other).unwrap()))],
            wifi_group:None,paths:vec!["/cache/index".into()],open_paths:vec![],max_bytes:1024*1024,blobs:Some(store),pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
        };
        let a=RnsNode::start(config(&ka,&kb,Iface::TcpListen(format!("127.0.0.1:{port}")),source.clone()),provider.clone()).await.unwrap();
        let b=RnsNode::start(config(&kb,&ka,Iface::TcpConnect(format!("127.0.0.1:{port}")),sink.clone()),provider.clone()).await.unwrap();
        let f=Fixture { a,b,peer:ka.public(),provider,source,sink,_dirs:dirs };
        tokio::time::timeout(Duration::from_secs(10),async {
            while !(f.a.reachable(&kb.public()) && f.b.reachable(&f.peer)) {
                f.a.announce().await.unwrap(); f.b.announce().await.unwrap();
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        }).await.unwrap(); f
    }
    #[tokio::test(flavor="multi_thread",worker_threads=6)]
    async fn stale_blob_refusal_preserves_authenticated_replacement_and_bookkeeping() {
        let f=fixture(true).await;
        let data=vec![42;8192]; let hash=f.source.add_bytes(&data).unwrap().hash;
        let fetch=blobs::fetch(&f.b,&f.peer,&f.sink,hash,Duration::from_secs(15),|_|{});
        tokio::pin!(fetch);
        tokio::select! {
            _=f.provider.entered.notified()=>{},
            result=&mut fetch=>panic!("blob path ended before provider barrier: {result:?}"),
            _=tokio::time::sleep(Duration::from_secs(20))=>panic!("blob provider not reached"),
        }
        let l1=f.b.state.lock().unwrap().link_to[f.peer.as_bytes()];
        // A distinct request fails and forgets L1 without closing it. Keep the blob reply pending.
        assert!(f.b.request(&f.peer,"/cache/index",b"timeout",Duration::from_millis(30)).await.is_err());
        assert!(!f.b.state.lock().unwrap().link_to.contains_key(f.peer.as_bytes()));
        assert_eq!(f.b.request(&f.peer,"/cache/index",b"replacement",Duration::from_secs(5)).await.unwrap(),b"replacement");
        let l2=f.b.state.lock().unwrap().link_to[f.peer.as_bytes()]; assert_ne!(l1,l2);
        f.b.speeds.take_fresh(&f.peer);
        f.provider.release();
        let got=tokio::time::timeout(Duration::from_secs(20),fetch).await.unwrap().unwrap();
        assert_eq!(got.have,data.len() as u64); assert_eq!(f.sink.get_bytes(&hash).unwrap(),data);
        assert_eq!(f.b.state.lock().unwrap().link_to.get(f.peer.as_bytes()),Some(&l2),"old refusal must not remove L2 or create L3");
        assert_eq!(f.b.automatic_close_submissions.load(Ordering::SeqCst),0,"no automatic close command may be submitted for L2");
        assert_eq!(f.b.request(&f.peer,"/cache/index",b"still-L2",Duration::from_secs(5)).await.unwrap(),b"still-L2");
        // Use the existing speed API to prove stale refusal did not arm suppression for a future opening.
        f.b.speeds.set_opened_rtt(&f.peer,5);
        assert!(f.b.speeds.take_fresh(&f.peer),"stale result must not apply own-relink bookkeeping");
        assert_eq!(f.provider.blob_calls.load(Ordering::SeqCst),2);
    }
    #[tokio::test(flavor="multi_thread",worker_threads=6)]
    async fn current_blob_refusal_performs_one_refresh_and_delivers_verified_bytes() {
        let f=fixture(false).await;
        assert_eq!(f.b.request(&f.peer,"/cache/index",b"L1",Duration::from_secs(5)).await.unwrap(),b"L1");
        let l1=f.b.state.lock().unwrap().link_to[f.peer.as_bytes()];
        f.b.speeds.take_fresh(&f.peer);
        let data=vec![13;8192];let hash=f.source.add_bytes(&data).unwrap().hash;
        let got=blobs::fetch(&f.b,&f.peer,&f.sink,hash,Duration::from_secs(15),|_|{}).await.unwrap();
        let l2=f.b.state.lock().unwrap().link_to[f.peer.as_bytes()];assert_ne!(l1,l2);
        assert_eq!(f.b.automatic_close_submissions.load(Ordering::SeqCst),1,"current refusal submits exactly one automatic close");
        assert_eq!(got.have,data.len() as u64);assert_eq!(f.sink.get_bytes(&hash).unwrap(),data);
        assert!(!f.b.speeds.take_fresh(&f.peer),"current refusal should apply own-relink bookkeeping");
        assert_eq!(f.provider.blob_calls.load(Ordering::SeqCst),2);
        assert_eq!(f.b.request(&f.peer,"/cache/index",b"L2",Duration::from_secs(5)).await.unwrap(),b"L2");
    }
}

/// Fixed typed fixture used only by the native collector/export regression process.
#[cfg(all(feature="diagnostics",feature="test-hooks"))]
pub fn test_emit_typed_request_diagnostics() {
    use personal_rns::engine::{SendRequestFailure as F,SendRequestRejection as R};
    let state=Mutex::new(State::default());
    let link=diagnostic_link(&state,LinkId::new([73;16]));
    let span=request_diagnostics::provider_span(1,11,1,link);
    let _entered=span.enter();
    for error in [SendError::NodeStopped,SendError::Failed(F::Rejected(R::NoSuchLink)),SendError::Failed(F::Rejected(R::LinkNotActive)),SendError::Failed(F::WriteFailed),SendError::Failed(F::Timeout),SendError::Failed(F::LinkClosed)] {
        request_diagnostics::failure(11,&error,link);
    }
    for verdict in [ProviderVerdict::MissingIdentity,ProviderVerdict::MalformedHello,ProviderVerdict::InvalidSignature,ProviderVerdict::CurrentPeerAccepted,ProviderVerdict::FormerPeerNotLinked,ProviderVerdict::UnknownPeerSilentDrop,ProviderVerdict::UnlinkedRequestSilentDrop,ProviderVerdict::FormerRequestNotLinked] { request_diagnostics::provider(11,verdict,link); }
    request_diagnostics::submission(11,true,link);request_diagnostics::submission(11,false,link);
    tracing::info!(target:"cache::diagnostics",operationCode=11u64,phaseCode=6u64,outcomeCode=3u64,reasonCode=68u64,rnsLinkToken=link.unwrap_or(0),raw_error="PRIVATE_TYPED_CANARY",raw_key="PRIVATE_KEY_CANARY");
}

#[cfg(all(test,feature="diagnostics"))]
mod diagnostic_link_tests {
    use super::*;
    #[test]
    fn actual_link_tokens_are_stable_bounded_and_not_reused_after_retirement() {
        let state=Mutex::new(State::default());let link=LinkId::new([71;16]);
        let captured=diagnostic_link(&state,link).unwrap();
        assert_eq!(diagnostic_link(&state,link),Some(captured));
        state.lock().unwrap().forget_closed_link(link);
        let replacement=diagnostic_link(&state,link).unwrap();assert_ne!(replacement,captured);
        let mut guard=state.lock().unwrap();
        for n in 0u64..1024 {let mut bytes=[0;16];bytes[..8].copy_from_slice(&n.to_le_bytes());guard.diagnostic_links.insert(LinkId::new(bytes),n+1);}
        drop(guard);
        assert_eq!(diagnostic_link(&state,LinkId::new([72;16])),None);
    }
}

/// A deferred provider observation using the production ingress scope, only for lifecycle tests.
#[cfg(all(feature="diagnostics",feature="test-hooks"))]
pub fn test_capture_provider_diagnostics() -> impl FnOnce() {
    let state=Mutex::new(State::default());
    let link=diagnostic_link(&state,LinkId::new([74;16]));
    let span=request_diagnostics::provider_span(1,12,1,link);
    let observed=!span.is_disabled();
    move || span.in_scope(|| {
        if !observed { return; }
        request_diagnostics::provider(12,ProviderVerdict::CurrentPeerAccepted,link);
        request_diagnostics::submission(12,true,link);
        request_diagnostics::provider_done(12,link);
    })
}

#[cfg(test)]
mod route_receipt_tests {
    use super::*;
    struct Echo { admitted: tokio::sync::Notify, release: Arc<tokio::sync::Notify>, contacts:std::sync::atomic::AtomicU64 }
    impl Handler for Echo {
        fn authenticated_contact(&self,_:PublicKey,_:Option<Via>,_:std::time::Instant){self.contacts.fetch_add(1,std::sync::atomic::Ordering::Relaxed);}
        fn request(&self, asker:Asker,_:&str,body:Vec<u8>)->BoxFut<Result<Vec<u8>>> {
            assert!(matches!(asker,Asker::Linked(_)));
            let release=self.release.clone();
            if body==b"held" {self.admitted.notify_one();return Box::pin(async move{release.notified().await;Ok(body)});}
            Box::pin(async move{Ok(body)})
        }
        fn notify(&self,_:PublicKey,_:Vec<u8>){}
    }
    #[tokio::test(flavor="multi_thread",worker_threads=4)]
    async fn successful_request_keeps_actual_link_attachment_across_route_change_and_retirement() {
        let akey=SecretKey::generate();let bkey=SecretKey::generate();
        let port=std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        let handler=Arc::new(Echo{admitted:tokio::sync::Notify::new(),release:Arc::new(tokio::sync::Notify::new()),contacts:std::sync::atomic::AtomicU64::new(0)});
        let cfg=|key:&SecretKey,peer:&SecretKey,iface:Iface|Config{device:key.clone(),interfaces:vec![iface],peers:vec![(peer.public(),Some(destination_for(peer).unwrap()))],wifi_group:None,paths:vec!["/route-proof".into()],open_paths:vec![],max_bytes:65536,blobs:None,pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false};
        let a=RnsNode::start(cfg(&akey,&bkey,Iface::TcpListen(format!("127.0.0.1:{port}"))),handler.clone()).await.unwrap();
        let b=RnsNode::start(cfg(&bkey,&akey,Iface::TcpConnect(format!("127.0.0.1:{port}"))),handler.clone()).await.unwrap();
        let result=async {
            tokio::time::timeout(Duration::from_secs(10),async{
                while !(a.reachable(&bkey.public())&&b.reachable(&akey.public())){
                    a.announce().await.unwrap();b.announce().await.unwrap();tokio::time::sleep(Duration::from_millis(100)).await;
                }
            }).await.unwrap();
            // Name the exact attached test interface as a configured entry. No route-table snapshot.
            let interface=b.handle.interfaces().first().unwrap().id;
            b.state.lock().unwrap().iface_entry.insert(interface,"entry-A".into());
            let peer=akey.public();
            let warm=b.request_with_receipt(&peer,"/route-proof",b"warm",Duration::from_secs(5)).await.unwrap();
            assert!(matches!(b.state.lock().unwrap().link_via.get(&warm.link),Some(Via::Entry(id)) if id=="entry-A"));
            assert!(handler.contacts.load(std::sync::atomic::Ordering::Relaxed)>=2,"signed hello and authenticated request report contact");
            let measured=b.contact_receipt(&peer,Duration::from_secs(5)).await.unwrap();
            assert_eq!(measured,Some(Via::Entry("entry-A".into())));
            b.state.lock().unwrap().heard.insert(*peer.as_bytes(),Via::Wifi);
            let pending=b.request_with_receipt(&peer,"/route-proof",b"held",Duration::from_secs(5));tokio::pin!(pending);
            tokio::select!{_ =handler.admitted.notified()=>{},r=&mut pending=>panic!("ended before route change: {r:?}"),_=tokio::time::sleep(Duration::from_secs(8))=>panic!("provider not reached")}
            {
                let mut state=b.state.lock().unwrap();
                state.heard.insert(*peer.as_bytes(),Via::Bluetooth);
                state.iface_entry.insert(interface,"entry-B".into());
                state.link_via.remove(&warm.link); // Pending receipt must outlive retirement of retained bookkeeping.
            }
            handler.release.notify_one();let receipt=pending.await.unwrap();assert_eq!(receipt.body,b"held");assert_eq!(receipt.link,warm.link);
            assert!(matches!(receipt.via,Some(Via::Entry(id)) if id=="entry-A"),"receipt must name actual admitted attachment, never historical/current route");
            let unknown=b.request_with_receipt(&peer,"/route-proof",b"unknown",Duration::from_secs(5)).await.unwrap();
            assert!(unknown.via.is_none(),"missing attachment must stay unknown despite cached Bluetooth label");
        };
        let completed=tokio::time::timeout(Duration::from_secs(30),result).await;
        handler.release.notify_one();a.stop();b.stop();completed.unwrap();
    }
}

#[cfg(test)]
#[path="../tests/support/contact_refresh.rs"]
mod contact_refresh_tests;

#[cfg(test)]
struct SetupTest {
    entered:tokio::sync::Notify,release:tokio::sync::Semaphore,hold:bool,
    calls:std::sync::atomic::AtomicUsize,reject:std::sync::atomic::AtomicBool,links:Mutex<Vec<LinkId>>,
    before_identify:bool,fail_identify:std::sync::atomic::AtomicBool,
    defer_hello_reply:std::sync::atomic::AtomicBool,
    deferred_hello_reply:Mutex<Option<(PrnsNodeHandle,RespondToken,Vec<u8>)>>,
}
#[cfg(test)]
impl SetupTest {
    fn new(hold:bool)->Arc<Self>{Arc::new(Self{entered:tokio::sync::Notify::new(),release:tokio::sync::Semaphore::new(0),hold,calls:0.into(),reject:false.into(),links:Mutex::new(Vec::new()),before_identify:false,fail_identify:false.into(),defer_hello_reply:false.into(),deferred_hello_reply:Mutex::new(None)})}
}
#[cfg(test)]
#[path="../tests/support/setup_ownership.rs"]
mod setup_ownership_tests;

/// The class follows the route: what a moved route does to a peer's speed state ([`follow_route`] reads the new first hop and hands
/// it to [`apply_first_hop`]).
#[cfg(test)]
mod route_follow_tests {
    use super::*;

    fn linked() -> (Arc<Speeds>, PublicKey) {
        let speeds = Speeds::new();
        let peer = SecretKey::from_bytes(&[9; 32]).public();
        speeds.set_opened_rtt(&peer, 20);
        speeds.set_accepted_rtt(&peer, 20);
        (speeds, peer)
    }

    #[test]
    fn a_route_moving_from_bluetooth_to_wifi_lifts_the_bluetooth_cap() {
        let (speeds, peer) = linked();
        apply_first_hop(&speeds, &peer, Some(1_000_000), Some(true));
        assert!(speeds.is_bluetooth(&peer));
        assert_eq!(speeds.ask_speed(&peer), speed::Speed::Medium, "Bluetooth is Medium");
        assert_eq!(speeds.serve_speed(&peer), speed::Speed::Medium);
        // The route moves to Wi-Fi: not Bluetooth now, and a quick link is classed Fast again.
        apply_first_hop(&speeds, &peer, Some(100_000_000), Some(false));
        assert!(!speeds.is_bluetooth(&peer), "the Bluetooth flag is lifted");
        assert_eq!(speeds.ask_speed(&peer), speed::Speed::Fast);
        assert_eq!(speeds.serve_speed(&peer), speed::Speed::Fast);
        // Off Bluetooth the class is by measurement: a measured 5 KB/s is Slow (on Bluetooth it never was).
        speeds.note_transfer(&peer, 600 * 1024, Duration::from_secs(120));
        assert_eq!(speeds.ask_speed(&peer), speed::Speed::Slow);
    }

    #[test]
    fn a_route_moving_from_wifi_to_bluetooth_applies_the_bluetooth_cap() {
        let (speeds, peer) = linked();
        apply_first_hop(&speeds, &peer, Some(100_000_000), Some(false));
        assert_eq!(speeds.ask_speed(&peer), speed::Speed::Fast);
        apply_first_hop(&speeds, &peer, Some(1_000_000), Some(true));
        assert!(speeds.is_bluetooth(&peer));
        assert_eq!(speeds.ask_speed(&peer), speed::Speed::Medium);
        assert_eq!(speeds.serve_speed(&peer), speed::Speed::Medium);
    }

    #[test]
    fn a_route_not_known_leaves_the_class_as_it_was() {
        let (speeds, peer) = linked();
        apply_first_hop(&speeds, &peer, Some(1_000_000), Some(true));
        apply_first_hop(&speeds, &peer, None, None);
        assert!(speeds.is_bluetooth(&peer));
        assert_eq!(speeds.ask_speed(&peer), speed::Speed::Medium);
    }
}

/// The metered rule holds only the links that use mobile data (an entry point), not Wi-Fi, hotspot or Bluetooth ones.
#[cfg(test)]
mod metered_class_tests {
    use super::*;

    #[test]
    fn metered_holds_an_entry_point_link_to_medium_and_leaves_local_links_alone() {
        let entry = Via::Entry("e".into());
        assert_eq!(metered_class(Speed::Fast, true, Some(&entry)), Speed::Medium);
        for local in [Via::Wifi, Via::Bluetooth, Via::Other] {
            assert_eq!(metered_class(Speed::Fast, true, Some(&local)), Speed::Fast, "{local:?} is not mobile data");
        }
        assert_eq!(metered_class(Speed::Fast, true, None), Speed::Fast, "no route known: not held");
        assert_eq!(metered_class(Speed::Fast, false, Some(&entry)), Speed::Fast, "not metered");
        assert_eq!(metered_class(Speed::Slow, true, Some(&entry)), Speed::Slow);
        assert_eq!(metered_class(Speed::Medium, true, Some(&entry)), Speed::Medium);
    }
}

#[cfg(all(test, feature = "test-hooks"))]
mod metered_link_tests {
    use super::*;
    struct Quiet;
    impl Handler for Quiet {
        fn request(&self, _: Asker, _: &str, body: Vec<u8>) -> BoxFut<Result<Vec<u8>>> { Box::pin(async move { Ok(body) }) }
        fn notify(&self, _: PublicKey, _: Vec<u8>) {}
    }
    struct F { a: RnsNode, b: RnsNode, peer: PublicKey, source: cache_store::Store, sink: cache_store::Store, _d: (tempfile::TempDir, tempfile::TempDir) }
    impl Drop for F { fn drop(&mut self) { self.a.stop(); self.b.stop(); } }
    async fn fixture() -> F {
        let (ka, kb) = (SecretKey::generate(), SecretKey::generate());
        let d = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let source = cache_store::Store::open(&d.0.path().join("s"), cache_store::Options::default()).unwrap();
        let sink = cache_store::Store::open(&d.1.path().join("s"), cache_store::Options::default()).unwrap();
        let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        let config = |key: &SecretKey, other: &SecretKey, iface: Iface, store: cache_store::Store| Config {
            device: key.clone(), interfaces: vec![iface], peers: vec![(other.public(), Some(destination_for(other).unwrap()))],
            wifi_group: None, paths: vec!["/cache/index".into()], open_paths: vec![], max_bytes: 1024 * 1024, blobs: Some(store), pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
        };
        let a = RnsNode::start(config(&ka, &kb, Iface::TcpListen(format!("127.0.0.1:{port}")), source.clone()), Arc::new(Quiet)).await.unwrap();
        let b = RnsNode::start(config(&kb, &ka, Iface::TcpConnect(format!("127.0.0.1:{port}")), sink.clone()), Arc::new(Quiet)).await.unwrap();
        let f = F { a, b, peer: ka.public(), source, sink, _d: d };
        tokio::time::timeout(Duration::from_secs(10), async {
            while !(f.a.reachable(&kb.public()) && f.b.reachable(&f.peer)) {
                f.a.announce().await.unwrap(); f.b.announce().await.unwrap();
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        }).await.unwrap();
        // One small request makes the link both ways.
        assert_eq!(f.b.request(&f.peer, "/cache/index", b"hi", Duration::from_secs(5)).await.unwrap(), b"hi");
        f
    }
    /// Labels every link of `node` as coming in through the entry point `e` (a link to an rnsd over the internet, as on mobile data), or
    /// as `via`.
    fn label(node: &RnsNode, via: Via) {
        let mut s = node.state.lock().unwrap();
        let links: Vec<LinkId> = s.link_via.keys().copied().collect();
        for l in links { s.link_via.insert(l, via.clone()); }
    }
    fn mb12() -> Vec<u8> { (0..12_000_000u32).map(|i| (i % 251) as u8).collect() }

    #[tokio::test(flavor = "multi_thread", worker_threads = 6)]
    async fn metered_caps_the_asked_class_of_an_entry_point_link_but_not_a_local_one() {
        let f = fixture().await;
        assert_eq!(f.b.ask_speed(&f.peer), Speed::Fast, "loopback, unmetered");
        f.b.set_metered(true);
        assert_eq!(f.b.ask_speed(&f.peer), Speed::Fast, "metered, but this link is not an entry point (a local one)");
        label(&f.b, Via::Wifi);
        assert_eq!(f.b.ask_speed(&f.peer), Speed::Fast, "a Wi-Fi link");
        label(&f.b, Via::Entry("e".into()));
        assert_eq!(f.b.ask_speed(&f.peer), Speed::Medium, "metered over an entry point");
        f.b.set_metered(false);
        assert_eq!(f.b.ask_speed(&f.peer), Speed::Fast, "unmetered again");
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 6)]
    async fn a_fetch_in_flight_goes_to_waiting_when_metered_turns_on_and_resumes_after() {
        let f = fixture().await;
        label(&f.b, Via::Entry("e".into()));
        let data = mb12();
        let hash = f.source.add_bytes(&data).unwrap().hash;
        let flipped = std::sync::atomic::AtomicBool::new(false);
        let err = blobs::fetch(&f.b, &f.peer, &f.sink, hash, Duration::from_secs(30), |p| {
            if p.have > 0 && !flipped.swap(true, std::sync::atomic::Ordering::SeqCst) { f.b.set_metered(true); }
        }).await.unwrap_err();
        assert!(flipped.load(std::sync::atomic::Ordering::SeqCst), "the first window arrived before metered turned on");
        assert!(blobs::is_too_slow(&err), "waiting, not failed: {err:#}");
        // What verified stays; with metered off the fetch carries on from it.
        f.b.set_metered(false);
        let got = blobs::fetch(&f.b, &f.peer, &f.sink, hash, Duration::from_secs(60), |_| {}).await.unwrap();
        assert_eq!(got.have, data.len() as u64);
        assert!(got.skipped > 0, "resumed over the windows it held");
        assert_eq!(f.sink.get_bytes(&hash).unwrap(), data);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 6)]
    async fn a_metered_server_refuses_a_12_mb_window_to_a_cellular_asker_and_serves_a_local_one() {
        let f = fixture().await;
        let data = mb12();
        let hash = f.source.add_bytes(&data).unwrap().hash;
        let want = blobs::encode_want(&hash, 0, 12_000_000u64.div_ceil(blobs::CHUNK));
        let ask = || f.b.request(&f.peer, blobs::BLOB_PATH, &want, Duration::from_secs(30));
        // Not metered: served.
        assert_eq!(ask().await.unwrap()[0], 0);
        f.a.set_metered(true);
        // Metered, the asker's link is local (not an entry point): still served.
        label(&f.a, Via::Wifi);
        assert_eq!(ask().await.unwrap()[0], 0, "a local link is not held");
        // Metered, the asker's link comes in through an entry point: refused the way a slow link is, so the asker shows Waiting.
        label(&f.a, Via::Entry("e".into()));
        assert_eq!(ask().await.unwrap(), vec![blobs::TOO_SLOW]);
        f.a.set_metered(false);
        assert_eq!(ask().await.unwrap()[0], 0);
    }
}

#[cfg(test)]
mod link_class_tests {
    use super::*;

    #[test]
    fn tcp_and_wifi_links_are_fast_and_bluetooth_and_everything_else_is_slow() {
        for k in [InterfaceKind::TcpClient, InterfaceKind::TcpServerPeer, InterfaceKind::WifiPeer] {
            assert_eq!(link_speed(Some(k)), LinkSpeed::Fast, "{k:?}");
        }
        for k in [Some(InterfaceKind::BluetoothPeer), Some(InterfaceKind::BluetoothAuto), None] {
            assert_eq!(link_speed(k), LinkSpeed::Slow, "{k:?}");
        }
    }

    #[test]
    fn links_are_all_slow_only_when_there_is_one_and_every_one_is_slow() {
        assert!(!links_all_slow(&[]));
        assert!(links_all_slow(&[Some(InterfaceKind::BluetoothPeer)]));
        assert!(links_all_slow(&[Some(InterfaceKind::BluetoothPeer), None]));
        assert!(!links_all_slow(&[Some(InterfaceKind::BluetoothPeer), Some(InterfaceKind::TcpClient)]));
        assert!(!links_all_slow(&[Some(InterfaceKind::WifiPeer)]));
    }

    #[test]
    fn bluetooth_is_a_constrained_carrier_in_the_routine_schedule() {
        assert_eq!(carrier_for(Some(InterfaceKind::BluetoothPeer), false), Some(Carrier::Constrained));
        assert_eq!(carrier_for(Some(InterfaceKind::TcpClient), false), Some(Carrier::Local));
        assert_eq!(carrier_for(Some(InterfaceKind::WifiPeer), false), Some(Carrier::Local));
        assert_eq!(carrier_for(Some(InterfaceKind::TcpServerPeer), false), Some(Carrier::Local));
        assert_eq!(carrier_for(Some(InterfaceKind::TcpClient), true), Some(Carrier::Constrained));
        assert_eq!(carrier_for(None, false), Some(Carrier::Constrained));
        for k in [InterfaceKind::AutoWifi, InterfaceKind::BluetoothAuto, InterfaceKind::TcpServer] {
            assert_eq!(carrier_for(Some(k), false), None, "{k:?}");
        }
    }
}

/// An announce event that was queued before an entry point's interface was dropped and is handled after it must not make the
/// device heard again: nothing would clear it (the interface is already forgotten).
#[cfg(test)]
mod stale_announce_tests {
    use super::*;
    struct Quiet;
    impl Handler for Quiet {
        fn authenticated_contact(&self,_:PublicKey,_:Option<Via>,_:std::time::Instant){}
        fn request(&self, _:Asker,_:&str,body:Vec<u8>)->BoxFut<Result<Vec<u8>>> { Box::pin(async move{Ok(body)}) }
        fn notify(&self,_:PublicKey,_:Vec<u8>){}
    }
    #[tokio::test(flavor="multi_thread",worker_threads=2)]
    async fn an_announce_handled_after_its_entry_was_dropped_does_not_make_the_device_heard() {
        let akey=SecretKey::generate();let bkey=SecretKey::generate();
        let cfg=Config{device:akey.clone(),interfaces:vec![Iface::TcpConnect("127.0.0.1:9".into())],peers:vec![(bkey.public(),Some(destination_for(&bkey).unwrap()))],wifi_group:None,paths:vec![],open_paths:vec![],max_bytes:65536,blobs:None,pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false};
        let a=RnsNode::start(cfg,Arc::new(Quiet)).await.unwrap();
        let b=*bkey.public().as_bytes();
        let iid=a.handle.interfaces().first().unwrap().id;
        let online: HashSet<InterfaceId> = [iid].into_iter().collect();
        let mut s=a.state.lock().unwrap();
        // An attached entry point whose interface the announce arrived on.
        s.entries.insert("e1".into(),Slot{fp:[0;32],wire:Wire{roaming:false,addr:"127.0.0.1:9".into(),ifac:None,name:None},reattach:None,on:true,iid:Some(iid),t:Default::default()});
        s.iface_entry.insert(iid,"e1".into());
        hear_announce(&mut s,b,Via::Entry("e1".into()),iid,&online);
        assert!(s.heard.contains_key(&b),"heard on the attached entry");
        // The entry's connection is lost: the interface is dropped and what was heard through it is forgotten.
        drop_lost_entry(&a.handle,&mut s,"e1");
        assert!(!s.heard.contains_key(&b),"forgotten with the entry's interface");
        // A stale announce event for the same device on the forgotten interface is handled now (it reaches the handler as the
        // plain route, because the interface no longer maps to an entry).
        hear_announce(&mut s,b,Via::Wifi,iid,&HashSet::new());
        assert!(!s.heard.contains_key(&b),"a device is not heard on an interface that was dropped");
        drop(s);
        a.stop();
    }
}

/// An entry point whose interface delivered an announce but was never seen connected by the poll (its first look came after the
/// connection was lost) is still a lost entry: what was heard through it must be forgotten.
#[cfg(test)]
mod loss_never_seen_connected_tests {
    use super::*;
    struct Quiet;
    impl Handler for Quiet {
        fn authenticated_contact(&self,_:PublicKey,_:Option<Via>,_:std::time::Instant){}
        fn request(&self, _:Asker,_:&str,body:Vec<u8>)->BoxFut<Result<Vec<u8>>> { Box::pin(async move{Ok(body)}) }
        fn notify(&self,_:PublicKey,_:Vec<u8>){}
    }
    #[tokio::test(flavor="multi_thread",worker_threads=2)]
    async fn an_entry_that_delivered_an_announce_but_was_first_seen_disconnected_is_flagged_lost() {
        let akey=SecretKey::generate();let bkey=SecretKey::generate();
        let cfg=Config{device:akey.clone(),interfaces:vec![Iface::TcpConnect("127.0.0.1:9".into())],peers:vec![(bkey.public(),Some(destination_for(&bkey).unwrap()))],wifi_group:None,paths:vec![],open_paths:vec![],max_bytes:65536,blobs:None,pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false};
        let a=RnsNode::start(cfg,Arc::new(Quiet)).await.unwrap();
        let iid=a.handle.interfaces().first().unwrap().id;
        // Wait until the interface (nothing listens on the port) reports a lost-connection state.
        let end=std::time::Instant::now()+Duration::from_secs(20);
        while !a.handle.interfaces().iter().any(|i| i.id==iid && matches!(i.connection, ConnectionState::Reconnecting|ConnectionState::Failed|ConnectionState::Disconnected)) {
            assert!(std::time::Instant::now()<end,"the interface never reported a lost connection");
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        {
            let mut s=a.state.lock().unwrap();
            // An announce arrived on it (valid), yet no poll saw it connected.
            s.entries.insert("e1".into(),Slot{fp:[0;32],wire:Wire{roaming:false,addr:"127.0.0.1:9".into(),ifac:None,name:None},reattach:None,on:true,iid:Some(iid),t:Tracker{valid:true,..Default::default()}});
            s.iface_entry.insert(iid,"e1".into());
        }
        observe_entries(&a.handle,&a.state);
        let lost=a.state.lock().unwrap().entries.get("e1").unwrap().t.lost_pending;
        a.stop();
        assert!(lost,"an entry that delivered an announce and is now down is flagged lost");
    }

    /// The whole path: the entry monitor flags the loss, and the link supervisor then does what it does for any lost interface:
    /// the device is no longer heard and its link is dropped and armed to be made again.
    /// (Within 5 s: an idle link that fails its probe is dropped too, but only after 8 s, so that cannot make this pass.)
    #[tokio::test(flavor="multi_thread",worker_threads=2)]
    async fn an_entry_never_seen_connected_that_is_lost_drops_the_heard_device_and_its_link_and_arms_a_relink() {
        let akey=SecretKey::generate();let bkey=SecretKey::generate();
        let cfg=Config{device:akey.clone(),interfaces:vec![Iface::TcpConnect("127.0.0.1:9".into())],peers:vec![(bkey.public(),Some(destination_for(&bkey).unwrap()))],wifi_group:None,paths:vec![],open_paths:vec![],max_bytes:65536,blobs:None,pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false};
        let a=RnsNode::start(cfg,Arc::new(Quiet)).await.unwrap();
        let b=*bkey.public().as_bytes();
        let iid=a.handle.interfaces().first().unwrap().id;
        let end=std::time::Instant::now()+Duration::from_secs(20);
        // Nothing listens on the port: the interface is down before anything looks at it as an entry point.
        loop {
            let down=a.handle.interfaces().iter().any(|i| i.id==iid && matches!(i.connection, ConnectionState::Reconnecting|ConnectionState::Failed|ConnectionState::Disconnected));
            if down { break; }
            assert!(std::time::Instant::now()<end,"the interface never reported a lost connection");
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let link=LinkId::new([5;16]);
        {
            let mut s=a.state.lock().unwrap();
            s.entries.insert("e1".into(),Slot{fp:[0;32],wire:Wire{roaming:false,addr:"127.0.0.1:9".into(),ifac:None,name:None},reattach:None,on:true,iid:Some(iid),t:Tracker{valid:true,..Default::default()}});
            s.iface_entry.insert(iid,"e1".into());
            // B was heard on it and a link to B was made over it.
            s.heard.insert(b,Via::Entry("e1".into()));
            s.heard_iface.insert(b,iid);
            s.link_to.insert(b,link);
            s.link_iface.insert(link,iid);
        }
        let end=std::time::Instant::now()+Duration::from_secs(5);
        let (heard,linked,armed)=loop {
            let (heard,linked,armed)={let s=a.state.lock().unwrap();(s.heard.contains_key(&b),s.link_to.contains_key(&b),s.relink.contains_key(&b))};
            if (!heard&&!linked&&armed)||std::time::Instant::now()>end { break (heard,linked,armed); }
            tokio::time::sleep(Duration::from_millis(50)).await;
        };
        a.stop();
        assert!(!heard,"B is no longer heard");
        assert!(!linked,"B's link on the lost interface is dropped");
        assert!(armed,"a relink to B is armed");
    }
}
