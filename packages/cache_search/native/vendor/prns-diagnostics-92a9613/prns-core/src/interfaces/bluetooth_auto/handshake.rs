use super::identity::BleIdentity;
use crate::crypto::SHA256_OUTPUT_LEN;
use crate::interfaces::{
    DiscoveryGroupHash, DiscoveryGroupHashSet, DiscoveryGroupHashSetError,
    DEFAULT_DISCOVERY_GROUP_HASH, MAX_DISCOVERY_GROUPS,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Psm(u16);

impl Psm {
    pub const DYNAMIC_LE: core::ops::RangeInclusive<u16> = 0x0080..=0x00FF;

    pub fn new(raw: u16) -> Option<Self> {
        if Self::DYNAMIC_LE.contains(&raw) {
            Some(Self(raw))
        } else {
            None
        }
    }

    pub const fn get(self) -> u16 {
        self.0
    }

    pub const fn as_byte(self) -> u8 {
        self.0.to_be_bytes()[1]
    }

    pub fn from_byte(byte: u8) -> Option<Self> {
        Self::new(u16::from(byte))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PeerProtocol {
    Native,
    Columba,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Endpoint {
    CoreBluetooth(AppleHost),
    BlueZ(BlueZHost),
    Android(AndroidHost),
    WinRt(WinRtHost),
    Esp32(Esp32Host),
    Nrf52(Nrf52Host),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AppleHost {
    MacOs,
    Ios,
    IpadOs,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum BlueZHost {
    Linux,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidHost {
    Android,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum WinRtHost {
    Windows,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Esp32Host {
    Esp32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Nrf52Host {
    Nrf52,
}

impl AppleHost {
    fn from_u8(byte: u8) -> Option<Self> {
        match byte {
            0 => Some(Self::MacOs),
            1 => Some(Self::Ios),
            2 => Some(Self::IpadOs),
            _ => None,
        }
    }
}

impl BlueZHost {
    fn from_u8(byte: u8) -> Option<Self> {
        match byte {
            0 => Some(Self::Linux),
            _ => None,
        }
    }
}

impl AndroidHost {
    fn from_u8(byte: u8) -> Option<Self> {
        match byte {
            0 => Some(Self::Android),
            _ => None,
        }
    }
}

impl WinRtHost {
    fn from_u8(byte: u8) -> Option<Self> {
        match byte {
            0 => Some(Self::Windows),
            _ => None,
        }
    }
}

impl Esp32Host {
    fn from_u8(byte: u8) -> Option<Self> {
        match byte {
            0 => Some(Self::Esp32),
            _ => None,
        }
    }
}

impl Nrf52Host {
    fn from_u8(byte: u8) -> Option<Self> {
        match byte {
            0 => Some(Self::Nrf52),
            _ => None,
        }
    }
}

fn endpoint_bytes(endpoint: Endpoint) -> [u8; ENDPOINT_LEN] {
    match endpoint {
        Endpoint::CoreBluetooth(host) => [1, host as u8],
        Endpoint::BlueZ(host) => [2, host as u8],
        Endpoint::Android(host) => [3, host as u8],
        Endpoint::WinRt(host) => [4, host as u8],
        Endpoint::Esp32(host) => [5, host as u8],
        Endpoint::Nrf52(host) => [6, host as u8],
    }
}

fn decode_endpoint(bytes: &[u8]) -> Option<Endpoint> {
    let stack = *bytes.first()?;
    let host = *bytes.get(1)?;
    Some(match stack {
        1 => Endpoint::CoreBluetooth(AppleHost::from_u8(host)?),
        2 => Endpoint::BlueZ(BlueZHost::from_u8(host)?),
        3 => Endpoint::Android(AndroidHost::from_u8(host)?),
        4 => Endpoint::WinRt(WinRtHost::from_u8(host)?),
        5 => Endpoint::Esp32(Esp32Host::from_u8(host)?),
        6 => Endpoint::Nrf52(Nrf52Host::from_u8(host)?),
        _ => return None,
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LinkCapabilities {
    pub l2cap: Option<Psm>,
    pub link_mtu: u16,
}

pub(super) const CONTROL_HELLO: u8 = 0x01;
const CONTROL_WELCOME: u8 = 0x02;
pub(super) const CONTROL_CLOSE: u8 = 0x03;
// cache: group-only-links. The three messages of the circle proof, sent before the greeting (see `Handshake::begin_meet`).
const CONTROL_MEET_OFFER: u8 = 0x10;
const CONTROL_MEET_ANSWER: u8 = 0x11;
const CONTROL_MEET_CONFIRM: u8 = 0x12;
// cache: group-only-links. The listener's stable identity, masked for this link, sent after the proof (the dialer's rides in its confirmation).
const CONTROL_MEET_ID: u8 = 0x13;
// cache: group-only-links. The Nearby invite exception: a stranger link between two open Nearby pages, with no circle proof.
const CONTROL_MEET_NEARBY: u8 = 0x14;
const MEET_NEARBY_MARKER: usize = 4;
const MEET_ID: usize = 16;
const MEET_CODE: usize = 4;
const MEET_NONCE: usize = 16;
const MEET_PROOF: usize = 32;
const CONTROL_IDENTITY_LEN: usize = 16;
const ENDPOINT_LEN: usize = 2;
const CONTROL_CAP_LEN: usize = 3;
const CONTROL_RSSI_LEN: usize = 1;
const GREETING_ID_AT: usize = 1;
const GREETING_ENDPOINT_AT: usize = GREETING_ID_AT + CONTROL_IDENTITY_LEN;
const GREETING_CAP_AT: usize = GREETING_ENDPOINT_AT + ENDPOINT_LEN;
const GREETING_RSSI_AT: usize = GREETING_CAP_AT + CONTROL_CAP_LEN;
const LEGACY_GREETING_WITHOUT_RSSI_LEN: usize = GREETING_RSSI_AT;
const LEGACY_GREETING_LEN: usize = GREETING_RSSI_AT + CONTROL_RSSI_LEN;
const DISCOVERY_GROUP_EXTENSION_VERSION: u8 = 1;
const DISCOVERY_GROUP_EXTENSION_HEADER_LEN: usize = 2;
const DISCOVERY_GROUP_EXTENSION_AT: usize = LEGACY_GREETING_LEN;
pub const CONTROL_MAX_LEN: usize = LEGACY_GREETING_LEN
    + DISCOVERY_GROUP_EXTENSION_HEADER_LEN
    + MAX_DISCOVERY_GROUPS * SHA256_OUTPUT_LEN;

fn encode_rssi(rssi: Option<i8>) -> u8 {
    rssi.filter(|&dbm| dbm != i8::MIN).unwrap_or(i8::MIN) as u8
}

fn decode_rssi(byte: u8) -> Option<i8> {
    let dbm = byte as i8;
    (dbm != i8::MIN).then_some(dbm)
}

impl LinkCapabilities {
    fn encode(&self, out: &mut [u8; CONTROL_CAP_LEN]) {
        out[0] = match self.l2cap {
            Some(psm) => psm.as_byte(),
            None => 0,
        };
        out[1..3].copy_from_slice(&self.link_mtu.to_be_bytes());
    }

    fn decode(bytes: &[u8]) -> Option<Self> {
        let psm_byte = *bytes.first()?;
        let link_mtu = u16::from_be_bytes(bytes.get(1..3)?.try_into().ok()?);
        let l2cap = if psm_byte == 0 {
            None
        } else {
            Some(Psm::from_byte(psm_byte)?)
        };
        Some(Self { l2cap, link_mtu })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum L2capArrangement {
    GattOnly,
    EitherOpens,
    Opens(Endpoint),
}

pub fn l2cap_arrangement(local: Endpoint, peer: Endpoint) -> L2capArrangement {
    known_arrangement(local, peer)
        .or_else(|| known_arrangement(peer, local))
        .unwrap_or(L2capArrangement::GattOnly)
}

fn known_arrangement(a: Endpoint, b: Endpoint) -> Option<L2capArrangement> {
    use AppleHost::{Ios, IpadOs, MacOs};
    use Endpoint::{Android, BlueZ, CoreBluetooth, Esp32, Nrf52};
    match (a, b) {
        (CoreBluetooth(MacOs), BlueZ(host)) => Some(L2capArrangement::Opens(BlueZ(host))),
        (CoreBluetooth(MacOs), Android(host)) => Some(L2capArrangement::Opens(Android(host))),
        (CoreBluetooth(Ios | IpadOs), Android(_)) => Some(L2capArrangement::Opens(a)),
        (BlueZ(_), Android(_)) => Some(L2capArrangement::EitherOpens),
        (BlueZ(_), Nrf52(_)) => Some(L2capArrangement::EitherOpens),
        (Android(_), Nrf52(_)) => Some(L2capArrangement::EitherOpens),
        (Esp32(_), Esp32(_)) => Some(L2capArrangement::EitherOpens),
        (Esp32(_), Nrf52(_)) => Some(L2capArrangement::EitherOpens),
        (BlueZ(_), Esp32(_)) => Some(L2capArrangement::EitherOpens),
        (Android(_), Esp32(_)) => Some(L2capArrangement::EitherOpens),
        _ => None,
    }
}

pub fn we_should_be_central(
    l2cap_arrangement: L2capArrangement,
    ours: BleIdentity,
    our_endpoint: Endpoint,
    theirs: BleIdentity,
) -> bool {
    match l2cap_arrangement {
        L2capArrangement::Opens(opener) => opener == our_endpoint,
        L2capArrangement::GattOnly | L2capArrangement::EitherOpens => ours < theirs,
    }
}

pub fn is_keeper(
    l2cap_arrangement: L2capArrangement,
    our_role: HandshakeRole,
    ours: BleIdentity,
    our_endpoint: Endpoint,
    theirs: BleIdentity,
) -> bool {
    matches!(our_role, HandshakeRole::Dialer)
        == we_should_be_central(l2cap_arrangement, ours, our_endpoint, theirs)
}

/// True when this handshake landed in the wrong GATT role for an `Opens(E)` arrangement.
///
/// The designated opener must be GATT central to open CoC. Either side may dial for discovery,
/// but a settle in the wrong role must drop so the opener can dial (or re-dial) as central:
/// - opener stuck as listener/peripheral → drop and dial
/// - non-opener who dialed (wrong central) → drop and wait for the opener's dial
pub fn needs_redial(
    l2cap_arrangement: L2capArrangement,
    our_role: HandshakeRole,
    our_endpoint: Endpoint,
) -> bool {
    match l2cap_arrangement {
        L2capArrangement::Opens(opener) => {
            let we_open = opener == our_endpoint;
            (we_open && matches!(our_role, HandshakeRole::Listener))
                || (!we_open && matches!(our_role, HandshakeRole::Dialer))
        }
        L2capArrangement::GattOnly | L2capArrangement::EitherOpens => false,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum L2capPlan {
    Open { psm: Psm },
    Accept,
    None,
}

pub fn l2cap_plan(
    l2cap_arrangement: L2capArrangement,
    our_role: HandshakeRole,
    our_endpoint: Endpoint,
    our_capabilities: &LinkCapabilities,
    peer_capabilities: &LinkCapabilities,
) -> L2capPlan {
    let we_are_central = matches!(our_role, HandshakeRole::Dialer);
    let we_open = match l2cap_arrangement {
        L2capArrangement::GattOnly => return L2capPlan::None,
        L2capArrangement::EitherOpens => we_are_central,
        L2capArrangement::Opens(opener) => opener == our_endpoint,
    };
    if we_open {
        if !we_are_central {
            return L2capPlan::None;
        }
        match (our_capabilities.l2cap, peer_capabilities.l2cap) {
            (Some(_), Some(psm)) => L2capPlan::Open { psm },
            _ => L2capPlan::None,
        }
    } else {
        match (our_capabilities.l2cap, peer_capabilities.l2cap) {
            (Some(_), Some(_)) => L2capPlan::Accept,
            _ => L2capPlan::None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HandshakeRole {
    Dialer,
    Listener,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CloseReason {
    SelfConnection,
    DuplicateLink,
    Incompatible,
}

impl CloseReason {
    const fn as_u8(self) -> u8 {
        match self {
            CloseReason::SelfConnection => 0x01,
            CloseReason::DuplicateLink => 0x02,
            CloseReason::Incompatible => 0x03,
        }
    }

    const fn from_u8(byte: u8) -> Option<Self> {
        match byte {
            0x01 => Some(CloseReason::SelfConnection),
            0x02 => Some(CloseReason::DuplicateLink),
            0x03 => Some(CloseReason::Incompatible),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PeerDiscoveryGroups {
    LegacyReticulum,
    Explicit(DiscoveryGroupHashSet),
}

impl PeerDiscoveryGroups {
    fn shares_group_with(self, local: &DiscoveryGroupHashSet) -> bool {
        match self {
            Self::LegacyReticulum => local.contains(&DEFAULT_DISCOVERY_GROUP_HASH),
            Self::Explicit(peer) => local.shares_group_with(&peer),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ControlParseError {
    Empty,
    UnknownKind(u8),
    InvalidLength,
    InvalidEndpoint,
    InvalidCapabilities,
    InvalidCloseReason,
    UnknownDiscoveryGroupVersion(u8),
    InvalidDiscoveryGroupCount(u8),
    InvalidDiscoveryGroups(DiscoveryGroupHashSetError),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Control {
    Hello {
        identity: BleIdentity,
        endpoint: Endpoint,
        capabilities: LinkCapabilities,
        peer_rssi: Option<i8>,
        discovery_groups: PeerDiscoveryGroups,
    },
    Welcome {
        identity: BleIdentity,
        endpoint: Endpoint,
        capabilities: LinkCapabilities,
        peer_rssi: Option<i8>,
        discovery_groups: PeerDiscoveryGroups,
    },
    Close {
        reason: CloseReason,
    },
    // cache: group-only-links
    Meet(MeetControl),
}

// cache: group-only-links
/// The messages of the circle proof. The dialer opens with an offer (the code it matched in the advert and a nonce); the listener
/// answers with its nonce and its proof; the dialer confirms with its own proof, then sends the usual greeting.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MeetControl {
    Offer {
        code: [u8; MEET_CODE],
        nonce: [u8; MEET_NONCE],
    },
    Answer {
        nonce: [u8; MEET_NONCE],
        proof: [u8; MEET_PROOF],
    },
    /// The dialer's proof and its stable identity, masked for this link (only a member that passed the proof can unmask it).
    Confirm {
        proof: [u8; MEET_PROOF],
        id: [u8; MEET_ID],
    },
    /// The listener's stable identity, masked for this link, sent once the dialer's proof checked out.
    Id {
        id: [u8; MEET_ID],
    },
    /// The Nearby exception, in place of the circle proof: the sender's Nearby marker. The dialer sends it first; a listener whose own
    /// page is open and whose stranger slot is free answers with its own. No stable identity is ever sent on such a link.
    Nearby {
        marker: [u8; MEET_NEARBY_MARKER],
    },
}

impl MeetControl {
    fn encode(&self, out: &mut [u8]) -> Option<usize> {
        match self {
            MeetControl::Offer { code, nonce } => {
                let slot = out.get_mut(..1 + MEET_CODE + MEET_NONCE)?;
                slot[0] = CONTROL_MEET_OFFER;
                slot[1..1 + MEET_CODE].copy_from_slice(code);
                slot[1 + MEET_CODE..].copy_from_slice(nonce);
                Some(slot.len())
            }
            MeetControl::Answer { nonce, proof } => {
                let slot = out.get_mut(..1 + MEET_NONCE + MEET_PROOF)?;
                slot[0] = CONTROL_MEET_ANSWER;
                slot[1..1 + MEET_NONCE].copy_from_slice(nonce);
                slot[1 + MEET_NONCE..].copy_from_slice(proof);
                Some(slot.len())
            }
            MeetControl::Confirm { proof, id } => {
                let slot = out.get_mut(..1 + MEET_PROOF + MEET_ID)?;
                slot[0] = CONTROL_MEET_CONFIRM;
                slot[1..1 + MEET_PROOF].copy_from_slice(proof);
                slot[1 + MEET_PROOF..].copy_from_slice(id);
                Some(slot.len())
            }
            MeetControl::Id { id } => {
                let slot = out.get_mut(..1 + MEET_ID)?;
                slot[0] = CONTROL_MEET_ID;
                slot[1..].copy_from_slice(id);
                Some(slot.len())
            }
            MeetControl::Nearby { marker } => {
                let slot = out.get_mut(..1 + MEET_NEARBY_MARKER)?;
                slot[0] = CONTROL_MEET_NEARBY;
                slot[1..].copy_from_slice(marker);
                Some(slot.len())
            }
        }
    }

    fn decode(kind: u8, body: &[u8]) -> Result<Self, ControlParseError> {
        let bad = ControlParseError::InvalidLength;
        match kind {
            CONTROL_MEET_OFFER if body.len() == MEET_CODE + MEET_NONCE => Ok(MeetControl::Offer {
                code: body[..MEET_CODE].try_into().map_err(|_| bad)?,
                nonce: body[MEET_CODE..].try_into().map_err(|_| bad)?,
            }),
            CONTROL_MEET_ANSWER if body.len() == MEET_NONCE + MEET_PROOF => Ok(MeetControl::Answer {
                nonce: body[..MEET_NONCE].try_into().map_err(|_| bad)?,
                proof: body[MEET_NONCE..].try_into().map_err(|_| bad)?,
            }),
            CONTROL_MEET_CONFIRM if body.len() == MEET_PROOF + MEET_ID => Ok(MeetControl::Confirm {
                proof: body[..MEET_PROOF].try_into().map_err(|_| bad)?,
                id: body[MEET_PROOF..].try_into().map_err(|_| bad)?,
            }),
            CONTROL_MEET_ID if body.len() == MEET_ID => Ok(MeetControl::Id { id: body.try_into().map_err(|_| bad)? }),
            CONTROL_MEET_NEARBY if body.len() == MEET_NEARBY_MARKER => Ok(MeetControl::Nearby { marker: body.try_into().map_err(|_| bad)? }),
            _ => Err(bad),
        }
    }
}

impl Control {
    pub fn encode(&self, out: &mut [u8]) -> Option<usize> {
        match self {
            Control::Hello {
                identity,
                endpoint,
                capabilities,
                peer_rssi,
                discovery_groups,
            }
            | Control::Welcome {
                identity,
                endpoint,
                capabilities,
                peer_rssi,
                discovery_groups,
            } => encode_greeting(
                if matches!(self, Control::Hello { .. }) {
                    CONTROL_HELLO
                } else {
                    CONTROL_WELCOME
                },
                identity,
                *endpoint,
                capabilities,
                *peer_rssi,
                *discovery_groups,
                out,
            ),
            Control::Close { reason } => {
                let slot = out.get_mut(..2)?;
                slot[0] = CONTROL_CLOSE;
                slot[1] = reason.as_u8();
                Some(2)
            }
            // cache: group-only-links
            Control::Meet(message) => message.encode(out),
        }
    }

    pub fn decode(bytes: &[u8]) -> Option<Self> {
        Self::try_decode(bytes).ok()
    }

    pub fn try_decode(bytes: &[u8]) -> Result<Self, ControlParseError> {
        let (tag, body) = bytes.split_first().ok_or(ControlParseError::Empty)?;
        match *tag {
            kind @ (CONTROL_HELLO | CONTROL_WELCOME) => {
                let (identity, endpoint, capabilities, peer_rssi, discovery_groups) =
                    decode_greeting(body)?;
                if kind == CONTROL_HELLO {
                    Ok(Control::Hello {
                        identity,
                        endpoint,
                        capabilities,
                        peer_rssi,
                        discovery_groups,
                    })
                } else {
                    Ok(Control::Welcome {
                        identity,
                        endpoint,
                        capabilities,
                        peer_rssi,
                        discovery_groups,
                    })
                }
            }
            CONTROL_CLOSE if body.len() == 1 => Ok(Control::Close {
                reason: CloseReason::from_u8(body[0])
                    .ok_or(ControlParseError::InvalidCloseReason)?,
            }),
            CONTROL_CLOSE => Err(ControlParseError::InvalidLength),
            // cache: group-only-links
            kind @ (CONTROL_MEET_OFFER | CONTROL_MEET_ANSWER | CONTROL_MEET_CONFIRM | CONTROL_MEET_ID | CONTROL_MEET_NEARBY) => {
                MeetControl::decode(kind, body).map(Control::Meet)
            }
            unknown => Err(ControlParseError::UnknownKind(unknown)),
        }
    }
}

fn encode_greeting(
    tag: u8,
    identity: &BleIdentity,
    endpoint: Endpoint,
    capabilities: &LinkCapabilities,
    peer_rssi: Option<i8>,
    discovery_groups: PeerDiscoveryGroups,
    out: &mut [u8],
) -> Option<usize> {
    let encoded_len = match discovery_groups {
        PeerDiscoveryGroups::LegacyReticulum => LEGACY_GREETING_LEN,
        PeerDiscoveryGroups::Explicit(groups) => {
            LEGACY_GREETING_LEN
                + DISCOVERY_GROUP_EXTENSION_HEADER_LEN
                + groups.len() * SHA256_OUTPUT_LEN
        }
    };
    let slot = out.get_mut(..encoded_len)?;
    slot[0] = tag;
    slot[GREETING_ID_AT..GREETING_ENDPOINT_AT].copy_from_slice(identity.as_bytes());
    slot[GREETING_ENDPOINT_AT..GREETING_CAP_AT].copy_from_slice(&endpoint_bytes(endpoint));
    let mut caps = [0u8; CONTROL_CAP_LEN];
    capabilities.encode(&mut caps);
    slot[GREETING_CAP_AT..GREETING_RSSI_AT].copy_from_slice(&caps);
    slot[GREETING_RSSI_AT] = encode_rssi(peer_rssi);
    if let PeerDiscoveryGroups::Explicit(groups) = discovery_groups {
        slot[DISCOVERY_GROUP_EXTENSION_AT] = DISCOVERY_GROUP_EXTENSION_VERSION;
        slot[DISCOVERY_GROUP_EXTENSION_AT + 1] = groups.len() as u8;
        let mut at = DISCOVERY_GROUP_EXTENSION_AT + DISCOVERY_GROUP_EXTENSION_HEADER_LEN;
        for hash in groups.iter() {
            slot[at..at + SHA256_OUTPUT_LEN].copy_from_slice(hash.as_bytes());
            at += SHA256_OUTPUT_LEN;
        }
    }
    Some(encoded_len)
}

fn decode_greeting(
    body: &[u8],
) -> Result<
    (
        BleIdentity,
        Endpoint,
        LinkCapabilities,
        Option<i8>,
        PeerDiscoveryGroups,
    ),
    ControlParseError,
> {
    let full_len = body.len() + 1;
    if full_len != LEGACY_GREETING_WITHOUT_RSSI_LEN && full_len != LEGACY_GREETING_LEN {
        let minimum_extended = LEGACY_GREETING_LEN + DISCOVERY_GROUP_EXTENSION_HEADER_LEN;
        if full_len < minimum_extended || full_len > CONTROL_MAX_LEN {
            return Err(ControlParseError::InvalidLength);
        }
    }
    let id_end = CONTROL_IDENTITY_LEN;
    let endpoint_end = id_end + ENDPOINT_LEN;
    let cap_end = endpoint_end + CONTROL_CAP_LEN;
    let identity_bytes: [u8; CONTROL_IDENTITY_LEN] = body
        .get(..id_end)
        .ok_or(ControlParseError::InvalidLength)?
        .try_into()
        .map_err(|_| ControlParseError::InvalidLength)?;
    let endpoint = decode_endpoint(
        body.get(id_end..endpoint_end)
            .ok_or(ControlParseError::InvalidLength)?,
    )
    .ok_or(ControlParseError::InvalidEndpoint)?;
    let capabilities = LinkCapabilities::decode(
        body.get(endpoint_end..cap_end)
            .ok_or(ControlParseError::InvalidLength)?,
    )
    .ok_or(ControlParseError::InvalidCapabilities)?;
    let peer_rssi = body.get(cap_end).copied().and_then(decode_rssi);
    let discovery_groups = if full_len <= LEGACY_GREETING_LEN {
        PeerDiscoveryGroups::LegacyReticulum
    } else {
        let extension_version = body[LEGACY_GREETING_LEN - 1];
        if extension_version != DISCOVERY_GROUP_EXTENSION_VERSION {
            return Err(ControlParseError::UnknownDiscoveryGroupVersion(
                extension_version,
            ));
        }
        let count = body[LEGACY_GREETING_LEN];
        if count == 0 || usize::from(count) > MAX_DISCOVERY_GROUPS {
            return Err(ControlParseError::InvalidDiscoveryGroupCount(count));
        }
        let expected_len = LEGACY_GREETING_LEN
            + DISCOVERY_GROUP_EXTENSION_HEADER_LEN
            + usize::from(count) * SHA256_OUTPUT_LEN;
        if full_len != expected_len {
            return Err(ControlParseError::InvalidLength);
        }
        let mut hashes =
            [DiscoveryGroupHash::from_bytes([0; SHA256_OUTPUT_LEN]); MAX_DISCOVERY_GROUPS];
        let first_hash_at = LEGACY_GREETING_LEN + 1;
        let mut index = 0;
        while index < usize::from(count) {
            let at = first_hash_at + index * SHA256_OUTPUT_LEN;
            let bytes: [u8; SHA256_OUTPUT_LEN] = body[at..at + SHA256_OUTPUT_LEN]
                .try_into()
                .map_err(|_| ControlParseError::InvalidLength)?;
            hashes[index] = DiscoveryGroupHash::from_bytes(bytes);
            index += 1;
        }
        PeerDiscoveryGroups::Explicit(
            DiscoveryGroupHashSet::try_from_wire_array(hashes, count)
                .map_err(ControlParseError::InvalidDiscoveryGroups)?,
        )
    };
    Ok((
        BleIdentity::new(identity_bytes),
        endpoint,
        capabilities,
        peer_rssi,
        discovery_groups,
    ))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LocalPeer {
    pub identity: BleIdentity,
    pub endpoint: Endpoint,
    pub capabilities: LinkCapabilities,
    pub discovery_groups: DiscoveryGroupHashSet,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct EstablishedPeer {
    pub identity: BleIdentity,
    pub transport: EstablishedTransport,
    pub peer_rssi: Option<i8>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EstablishedTransport {
    Native {
        endpoint: Endpoint,
        capabilities: LinkCapabilities,
    },
    ColumbaGatt,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HandshakeOutcome {
    Pending,
    Settled(EstablishedPeer),
    Aborted(CloseReason),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HandshakeReaction {
    pub reply: Option<Control>,
    pub outcome: HandshakeOutcome,
}

pub struct Handshake {
    role: HandshakeRole,
    measured_rssi: Option<i8>,
    // cache: group-only-links
    queued: Option<Control>,
    #[cfg(feature = "std")]
    meet: Option<MeetState>,
}

// cache: group-only-links
/// Where the circle proof stands, and the circles it checks against.
#[cfg(feature = "std")]
struct MeetState {
    meet: std::sync::Arc<dyn super::meet::Meet>,
    stage: MeetStage,
    /// This device's stable identity, which only a member that passed the proof is told (masked for the link).
    stable: [u8; MEET_ID],
    /// The other end's stable identity, once it has been unmasked; the handshake settles on it, not on the window's value in the greeting.
    peer_stable: Option<BleIdentity>,
    /// The stranger-link slot, once this handshake is a Nearby exception link (it is freed when the guard drops).
    nearby: Option<super::meet::NearbyGuard>,
}

#[cfg(feature = "std")]
#[derive(Clone, Copy)]
enum MeetStage {
    /// Dialer, Nearby exception: the Nearby message is sent; the listener's is next.
    AwaitNearby,
    /// Dialer: the offer is sent; the listener's answer is next.
    AwaitAnswer { code: [u8; MEET_CODE], nonce: [u8; MEET_NONCE] },
    /// Dialer: confirmed; the listener's masked stable identity is next.
    AwaitId { code: [u8; MEET_CODE], nonce_dialer: [u8; MEET_NONCE], nonce_listener: [u8; MEET_NONCE] },
    /// Dialer: the listener's greeting is next.
    AwaitWelcome,
    /// Listener: the dialer's offer is next.
    AwaitOffer,
    /// Listener: answered; the dialer's confirmation is next.
    AwaitConfirm { code: [u8; MEET_CODE], nonce_dialer: [u8; MEET_NONCE], nonce_listener: [u8; MEET_NONCE] },
    /// Listener: confirmed; the dialer's greeting is next.
    AwaitHello,
}

// cache: group-only-links
/// A stable identity masked or unmasked with the pad of one link (the same operation both ways).
#[cfg(feature = "std")]
fn xor_id(id: &[u8; MEET_ID], pad: &[u8; MEET_ID]) -> [u8; MEET_ID] {
    let mut out = *id;
    for (byte, mask) in out.iter_mut().zip(pad) {
        *byte ^= mask;
    }
    out
}

impl Handshake {
    // cache: group-only-links
    /// The identity a handshake settles on: the stable one the other end sent after the circle proof, in place of the window's value
    /// in its greeting. Without a circle proof, the greeting's own.
    fn settled_identity(&self, greeting: BleIdentity) -> BleIdentity {
        #[cfg(feature = "std")]
        if let Some(stable) = self.meet.as_ref().and_then(|m| m.peer_stable) {
            return stable;
        }
        greeting
    }

    // cache: group-only-links
    /// Like [`Handshake::begin`], but the other end must first prove that it is in one of our circles. A dialer opens with the code it
    /// matched in the advert (`code`, which it must have), a listener waits for the dialer's. Neither end sends its identity before the
    /// other has proved itself. A failed proof ends the handshake as [`CloseReason::Incompatible`], which the policy backs off from.
    #[cfg(feature = "std")]
    pub fn begin_meet(
        role: HandshakeRole,
        local: LocalPeer,
        measured_rssi: Option<i8>,
        meet: std::sync::Arc<dyn super::meet::Meet>,
        code: Option<[u8; MEET_CODE]>,
    ) -> (Self, Option<Control>) {
        let (stage, opening) = match (role, code) {
            (HandshakeRole::Dialer, Some(code)) => {
                let nonce = meet.nonce();
                (MeetStage::AwaitAnswer { code, nonce }, Some(Control::Meet(MeetControl::Offer { code, nonce })))
            }
            // A dialer with no code has nothing to offer: it closes at once.
            (HandshakeRole::Dialer, None) => (MeetStage::AwaitAnswer { code: [0; MEET_CODE], nonce: [0; MEET_NONCE] }, Some(Control::Close { reason: CloseReason::Incompatible })),
            (HandshakeRole::Listener, _) => (MeetStage::AwaitOffer, None),
        };
        (
            Self { role, measured_rssi, queued: None, meet: Some(MeetState { meet, stage, stable: *local.identity.as_bytes(), peer_stable: None, nearby: None }) },
            opening,
        )
    }

    // cache: group-only-links
    /// A dialer's handshake for the Nearby exception (a device with no matching circle code, both Nearby pages open). It takes the one
    /// stranger-link slot and opens with its marker; if the page is closed or the slot is taken it closes at once. The proof is
    /// skipped (no circle exists yet), and the stable identity is never sent, masked or not: both ends settle on the greeting's
    /// window identity. A listener needs no special start: [`Handshake::begin_meet`] accepts the Nearby message too.
    #[cfg(feature = "std")]
    pub fn begin_nearby(role: HandshakeRole, local: LocalPeer, measured_rssi: Option<i8>, meet: std::sync::Arc<dyn super::meet::Meet>) -> (Self, Option<Control>) {
        let guard = meet.nearby_claim();
        let marker = meet.nearby_marker();
        let (opening, nearby) = match (role, guard, marker) {
            (HandshakeRole::Dialer, Some(guard), Some(marker)) => (Control::Meet(MeetControl::Nearby { marker }), Some(guard)),
            _ => (Control::Close { reason: CloseReason::Incompatible }, None),
        };
        (
            Self {
                role,
                measured_rssi,
                queued: None,
                meet: Some(MeetState { meet, stage: MeetStage::AwaitNearby, stable: *local.identity.as_bytes(), peer_stable: None, nearby }),
            },
            Some(opening),
        )
    }

    // cache: group-only-links
    /// The stranger-link slot this handshake holds, when it is a Nearby exception link. The caller keeps it for as long as the link
    /// lasts; dropping it frees the slot.
    #[cfg(feature = "std")]
    pub fn take_nearby_guard(&mut self) -> Option<super::meet::NearbyGuard> {
        self.meet.as_mut().and_then(|state| state.nearby.take())
    }

    // cache: group-only-links
    /// A message that follows the last reply at once (the dialer's greeting after its confirmation); the caller sends it next.
    pub fn take_queued(&mut self) -> Option<Control> {
        self.queued.take()
    }

    pub fn begin(
        role: HandshakeRole,
        local: LocalPeer,
        measured_rssi: Option<i8>,
    ) -> (Self, Option<Control>) {
        let opening = match role {
            HandshakeRole::Dialer => Some(Control::Hello {
                identity: local.identity,
                endpoint: local.endpoint,
                capabilities: local.capabilities,
                peer_rssi: measured_rssi,
                discovery_groups: PeerDiscoveryGroups::Explicit(local.discovery_groups),
            }),
            HandshakeRole::Listener => None,
        };
        (
            Self {
                role,
                measured_rssi,
                // cache: group-only-links
                queued: None,
                #[cfg(feature = "std")]
                meet: None,
            },
            opening,
        )
    }

    pub fn absorb(&mut self, local: LocalPeer, msg: Control) -> HandshakeReaction {
        // cache: group-only-links
        // Without a circle proof a meet message is out of place and falls to the closing arm at the end.
        #[cfg(feature = "std")]
        if self.meet.is_some() {
            if let Some(reaction) = self.absorb_meet(local, msg) {
                return reaction;
            }
        }
        match (self.role, msg) {
            (
                HandshakeRole::Listener,
                Control::Hello {
                    identity,
                    endpoint,
                    capabilities,
                    peer_rssi,
                    discovery_groups,
                },
            ) => {
                if identity == local.identity {
                    #[cfg(feature="cache-diagnostics")]
                    tracing::info!(target:"cache::diagnostics",operationCode=4u64,phaseCode=5u64,outcomeCode=2u64,reasonCode=25u64);
                    return self.we_close(CloseReason::SelfConnection);
                }
                if !discovery_groups.shares_group_with(&local.discovery_groups) {
                    #[cfg(feature="cache-diagnostics")]
                    tracing::info!(target:"cache::diagnostics",operationCode=4u64,phaseCode=5u64,outcomeCode=2u64,reasonCode=26u64);
                    return self.we_close(CloseReason::Incompatible);
                }
                HandshakeReaction {
                    reply: Some(Control::Welcome {
                        identity: local.identity,
                        endpoint: local.endpoint,
                        capabilities: local.capabilities,
                        peer_rssi: self.measured_rssi,
                        discovery_groups: PeerDiscoveryGroups::Explicit(local.discovery_groups),
                    }),
                    outcome: HandshakeOutcome::Settled(EstablishedPeer {
                        identity: self.settled_identity(identity), // cache: group-only-links
                        transport: EstablishedTransport::Native {
                            endpoint,
                            capabilities,
                        },
                        peer_rssi,
                    }),
                }
            }
            (
                HandshakeRole::Dialer,
                Control::Welcome {
                    identity,
                    endpoint,
                    capabilities,
                    peer_rssi,
                    discovery_groups,
                },
            ) => {
                if identity == local.identity {
                    #[cfg(feature="cache-diagnostics")]
                    tracing::info!(target:"cache::diagnostics",operationCode=4u64,phaseCode=5u64,outcomeCode=2u64,reasonCode=25u64);
                    return self.we_close(CloseReason::SelfConnection);
                }
                if !discovery_groups.shares_group_with(&local.discovery_groups) {
                    #[cfg(feature="cache-diagnostics")]
                    tracing::info!(target:"cache::diagnostics",operationCode=4u64,phaseCode=5u64,outcomeCode=2u64,reasonCode=26u64);
                    return self.we_close(CloseReason::Incompatible);
                }
                HandshakeReaction {
                    reply: None,
                    outcome: HandshakeOutcome::Settled(EstablishedPeer {
                        identity: self.settled_identity(identity), // cache: group-only-links
                        transport: EstablishedTransport::Native {
                            endpoint,
                            capabilities,
                        },
                        peer_rssi,
                    }),
                }
            }
            (_, Control::Close { reason }) => {
                #[cfg(feature="cache-diagnostics")]
                tracing::info!(target:"cache::diagnostics",operationCode=4u64,phaseCode=5u64,outcomeCode=2u64,reasonCode=28u64);
                HandshakeReaction { reply: None, outcome: HandshakeOutcome::Aborted(reason) }
            },
            _ => {
                #[cfg(feature="cache-diagnostics")]
                tracing::info!(target:"cache::diagnostics",operationCode=4u64,phaseCode=5u64,outcomeCode=2u64,reasonCode=27u64);
                self.we_close(CloseReason::Incompatible)
            },
        }
    }

    // cache: group-only-links
    /// The circle proof's part of a handshake. `None` hands a message on to the usual greeting (a close, or the greeting that is due
    /// once the proof is through); anything out of order or unproven closes as incompatible.
    #[cfg(feature = "std")]
    fn absorb_meet(&mut self, local: LocalPeer, msg: Control) -> Option<HandshakeReaction> {
        use super::meet::{ct_eq, MEET_ROLE_DIALER, MEET_ROLE_LISTENER};
        let state = self.meet.as_mut()?;
        let (meet, stage) = (state.meet.clone(), state.stage);
        let pending = |reply: Option<Control>| HandshakeReaction { reply, outcome: HandshakeOutcome::Pending };
        match (stage, msg) {
            (_, Control::Close { .. }) => None,
            (MeetStage::AwaitWelcome, Control::Welcome { .. }) | (MeetStage::AwaitHello, Control::Hello { .. }) => None,
            // Dialer, Nearby exception: the listener has answered with its own marker, so its page is open too. Follow with the usual
            // greeting (the window identity); nothing else is sent.
            (MeetStage::AwaitNearby, Control::Meet(MeetControl::Nearby { .. })) => {
                if self.meet.as_ref()?.nearby.is_none() {
                    return Some(self.we_close(CloseReason::Incompatible));
                }
                self.meet.as_mut()?.stage = MeetStage::AwaitWelcome;
                self.queued = Some(Control::Hello {
                    identity: local.identity,
                    endpoint: local.endpoint,
                    capabilities: local.capabilities,
                    peer_rssi: self.measured_rssi,
                    discovery_groups: PeerDiscoveryGroups::Explicit(local.discovery_groups),
                });
                Some(pending(None))
            }
            // Listener, Nearby exception: the dialer's page is open. Accept only if ours is open and the one stranger slot is free,
            // and answer with our marker (no proof, no identity).
            (MeetStage::AwaitOffer, Control::Meet(MeetControl::Nearby { .. })) => {
                let (Some(guard), Some(marker)) = (meet.nearby_claim(), meet.nearby_marker()) else {
                    return Some(self.we_close(CloseReason::Incompatible));
                };
                let state = self.meet.as_mut()?;
                state.nearby = Some(guard);
                state.stage = MeetStage::AwaitHello;
                Some(pending(Some(Control::Meet(MeetControl::Nearby { marker }))))
            }
            // Dialer: the listener has answered. Check its proof, then confirm with ours and follow with the usual greeting.
            (MeetStage::AwaitAnswer { code, nonce }, Control::Meet(MeetControl::Answer { nonce: nonce_listener, proof })) => {
                let proven = meet
                    .prove(&code, &nonce, &nonce_listener, MEET_ROLE_LISTENER)
                    .is_some_and(|want| ct_eq(&want, &proof));
                let mine = meet.prove(&code, &nonce, &nonce_listener, MEET_ROLE_DIALER);
                let Some(mine) = mine.filter(|_| proven) else {
                    return Some(self.we_close(CloseReason::Incompatible));
                };
                // The proof is through: tell the listener our stable identity, masked for this link.
                let stable = self.meet.as_ref()?.stable;
                let Some(masked) = meet.id_pad(&code, &nonce, &nonce_listener, MEET_ROLE_DIALER).map(|pad| xor_id(&stable, &pad)) else {
                    return Some(self.we_close(CloseReason::Incompatible));
                };
                self.meet.as_mut()?.stage = MeetStage::AwaitId { code, nonce_dialer: nonce, nonce_listener };
                self.queued = Some(Control::Hello {
                    identity: local.identity,
                    endpoint: local.endpoint,
                    capabilities: local.capabilities,
                    peer_rssi: self.measured_rssi,
                    discovery_groups: PeerDiscoveryGroups::Explicit(local.discovery_groups),
                });
                Some(pending(Some(Control::Meet(MeetControl::Confirm { proof: mine, id: masked }))))
            }
            // Dialer: the listener's stable identity, masked for this link (it sent it after checking our proof).
            (MeetStage::AwaitId { code, nonce_dialer, nonce_listener }, Control::Meet(MeetControl::Id { id })) => {
                let Some(pad) = meet.id_pad(&code, &nonce_dialer, &nonce_listener, MEET_ROLE_LISTENER) else {
                    return Some(self.we_close(CloseReason::Incompatible));
                };
                let state = self.meet.as_mut()?;
                state.peer_stable = Some(BleIdentity::new(xor_id(&id, &pad)));
                state.stage = MeetStage::AwaitWelcome;
                Some(pending(None))
            }
            // Listener: the dialer has offered a code. A code no circle of ours has is refused here; otherwise answer with a nonce and
            // our proof (nothing about this device is sent yet).
            (MeetStage::AwaitOffer, Control::Meet(MeetControl::Offer { code, nonce })) => {
                let nonce_listener = meet.nonce();
                let Some(proof) = meet.prove(&code, &nonce, &nonce_listener, MEET_ROLE_LISTENER) else {
                    return Some(self.we_close(CloseReason::Incompatible));
                };
                self.meet.as_mut()?.stage = MeetStage::AwaitConfirm { code, nonce_dialer: nonce, nonce_listener };
                Some(pending(Some(Control::Meet(MeetControl::Answer { nonce: nonce_listener, proof }))))
            }
            // Listener: the dialer has confirmed. A wrong proof (a copied code, a replayed offer) closes the link.
            (MeetStage::AwaitConfirm { code, nonce_dialer, nonce_listener }, Control::Meet(MeetControl::Confirm { proof, id })) => {
                let proven = meet
                    .prove(&code, &nonce_dialer, &nonce_listener, MEET_ROLE_DIALER)
                    .is_some_and(|want| ct_eq(&want, &proof));
                if !proven {
                    return Some(self.we_close(CloseReason::Incompatible));
                }
                // The dialer is proven: unmask its stable identity and send ours, masked for this link.
                let stable = self.meet.as_ref()?.stable;
                let pads = (
                    meet.id_pad(&code, &nonce_dialer, &nonce_listener, MEET_ROLE_DIALER),
                    meet.id_pad(&code, &nonce_dialer, &nonce_listener, MEET_ROLE_LISTENER),
                );
                let (Some(theirs), Some(ours)) = pads else {
                    return Some(self.we_close(CloseReason::Incompatible));
                };
                let state = self.meet.as_mut()?;
                state.peer_stable = Some(BleIdentity::new(xor_id(&id, &theirs)));
                state.stage = MeetStage::AwaitHello;
                Some(pending(Some(Control::Meet(MeetControl::Id { id: xor_id(&stable, &ours) }))))
            }
            _ => Some(self.we_close(CloseReason::Incompatible)),
        }
    }

    #[must_use]
    pub const fn measured_rssi(&self) -> Option<i8> {
        self.measured_rssi
    }

    fn we_close(&self, reason: CloseReason) -> HandshakeReaction {
        HandshakeReaction {
            reply: Some(Control::Close { reason }),
            outcome: HandshakeOutcome::Aborted(reason),
        }
    }
}

#[cfg_attr(mutants, mutants::skip)]
#[cfg(kani)]
mod kani_proofs {
    use super::*;

    #[kani::proof]
    #[kani::unwind(40)]
    fn control_parser_handles_every_legacy_greeting_shape() {
        let bytes: [u8; LEGACY_GREETING_LEN] = kani::any();
        let _result = Control::try_decode(&bytes);
    }

    #[kani::proof]
    #[kani::unwind(40)]
    fn control_parser_accepts_every_single_group_extension_shape() {
        const SINGLE_GROUP_GREETING_LEN: usize =
            LEGACY_GREETING_LEN + DISCOVERY_GROUP_EXTENSION_HEADER_LEN + SHA256_OUTPUT_LEN;
        let mut bytes = [0u8; SINGLE_GROUP_GREETING_LEN];
        bytes[0] = CONTROL_HELLO;
        let identity: [u8; CONTROL_IDENTITY_LEN] = kani::any();
        bytes[GREETING_ID_AT..GREETING_ENDPOINT_AT].copy_from_slice(&identity);
        bytes[GREETING_ENDPOINT_AT] = 1;
        bytes[GREETING_ENDPOINT_AT + 1] = AppleHost::MacOs as u8;
        bytes[GREETING_CAP_AT] = 0;
        let link_mtu: [u8; 2] = kani::any();
        bytes[GREETING_CAP_AT + 1..GREETING_RSSI_AT].copy_from_slice(&link_mtu);
        bytes[GREETING_RSSI_AT] = kani::any();
        bytes[DISCOVERY_GROUP_EXTENSION_AT] = DISCOVERY_GROUP_EXTENSION_VERSION;
        bytes[DISCOVERY_GROUP_EXTENSION_AT + 1] = 1;

        let first_hash_at = DISCOVERY_GROUP_EXTENSION_AT + DISCOVERY_GROUP_EXTENSION_HEADER_LEN;
        let hash: [u8; SHA256_OUTPUT_LEN] = kani::any();
        bytes[first_hash_at..].copy_from_slice(&hash);

        assert!(Control::try_decode(&bytes).is_ok());
    }
}
