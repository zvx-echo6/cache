//! The LXMF message envelope, in Rust, checked by hand against the LXMF source (no Python package is used or installed).
//!
//! Source read: LXMF `15ca16fc37e7992cbc6c18cc936479befebad91c` (`LXMF/LXMessage.py`, `LXMF/LXMF.py`) and Reticulum
//! `88bbf939a8e2a3b61f2504d011cfd685c9de290c` (`RNS/Packet.py`, `RNS/Identity.py`, `RNS/Destination.py`).
//!
//! Layout (`LXMessage.pack`, `LXMessage.py:370-402`):
//! `packed = dest(16) | source(16) | signature(64) | msgpack([timestamp f64, title bin, content bin, fields map(, stamp)])`.
//! `hashed_part = dest | source | msgpack([timestamp, title, content, fields])` (always the 4-element form, never the stamp),
//! `message_id = SHA-256(hashed_part)`, `signature = Ed25519(hashed_part | message_id)` (`LXMessage.py:377-393`).
//! The opportunistic form is `packed[16..]`: the destination hash travels in the packet header (`LXMessage.py:664`).
//!
//! Cache never sends a stamp and never reads one; an incoming 5th element is accepted and ignored (`unpack_from_bytes`,
//! `LXMessage.py:783-789`: it is cut off before the hash is made, so it is not signed).

use prns_core::crypto::{
    ed25519_verify, sha256, sha256_chunks, Ed25519PublicKey, Ed25519Signature, TOKEN_OVERHEAD,
};
use prns_core::identity::{PrivateIdentityMaterial, PublicIdentityMaterial};
use prns_core::wire::BROADCAST_MDU;

/// `LXMF.py:44`: FIELD_CUSTOM_TYPE.
pub const FIELD_CUSTOM_TYPE: u8 = 0xFB;
/// `LXMF.py:45`: FIELD_CUSTOM_DATA.
pub const FIELD_CUSTOM_DATA: u8 = 0xFC;
/// The value of FIELD_CUSTOM_TYPE on every Cache message.
pub const CACHE_TYPE: &[u8] = b"cache.v1";

/// 16-byte truncated hash (`Reticulum.TRUNCATED_HASHLENGTH` = 128 bits).
pub const HASH_LEN: usize = 16;
pub const SIGNATURE_LEN: usize = 64;
pub const MESSAGE_ID_LEN: usize = 32;
/// dest | source | signature.
const HEADER_LEN: usize = HASH_LEN * 2 + SIGNATURE_LEN;

/// The most plaintext one encrypted single packet carries: `Packet.ENCRYPTED_MDU` (`Packet.py:106`), 383 with MTU 500.
/// Derived from the same constants Prns uses: `floor((MDU - TOKEN_OVERHEAD - KEYSIZE/16) / 16) * 16 - 1`, KEYSIZE/16 = 32.
pub const SINGLE_PACKET_PLAINTEXT: usize = (BROADCAST_MDU - TOKEN_OVERHEAD - 32) / 16 * 16 - 1;

/// msgpack bytes of everything in an opportunistic packet that is not the Cache payload bytes themselves:
/// source 16 + signature 64, then `fixarray(1) + f64(9) + empty bin(2) + empty bin(2)`, then the fields map:
/// `fixmap(1) + 0xFB as uint8(2) + bin8 "cache.v1"(2 + 8) + 0xFC as uint8(2) + bin16 header(3)`.
const OPPORTUNISTIC_OVERHEAD: usize = HASH_LEN + SIGNATURE_LEN + (1 + 9 + 2 + 2) + (1 + 2 + (2 + 8) + 2 + 3);

/// The largest Cache payload (FIELD_CUSTOM_DATA bytes) that fits one opportunistic single packet: 271.
/// (Payloads of 256 or more use the 3-byte bin16 header assumed above; shorter ones use bin8 and have room to spare.)
pub const MAX_OPPORTUNISTIC_PAYLOAD: usize = SINGLE_PACKET_PLAINTEXT - OPPORTUNISTIC_OVERHEAD;

/// Why a message was refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    /// Too short, or not the msgpack shape LXMF defines.
    Malformed,
    /// The source's public identity does not belong to the source hash in the message.
    WrongSource,
    /// The Ed25519 signature does not verify.
    BadSignature,
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Error::Malformed => "malformed LXMF message",
            Error::WrongSource => "LXMF source does not match the sender identity",
            Error::BadSignature => "LXMF signature does not verify",
        })
    }
}
impl std::error::Error for Error {}

/// The `lxmf.delivery` destination hash of an identity (`Destination.hash`, `Destination.py:118-132`):
/// `SHA-256(SHA-256("lxmf.delivery")[..10] | identity_hash)[..16]`, `identity_hash = SHA-256(public keys)[..16]`.
pub fn delivery_hash(identity: &PublicIdentityMaterial) -> [u8; HASH_LEN] {
    let name = sha256(b"lxmf.delivery");
    let id = sha256(identity.as_bytes());
    let full = sha256_chunks(&[&name[..10], &id[..HASH_LEN]]);
    let mut out = [0u8; HASH_LEN];
    out.copy_from_slice(&full[..HASH_LEN]);
    out
}

/// A packed message and its id.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Packed {
    /// The full packed form, destination hash included (what LXMF calls `packed`).
    pub bytes: Vec<u8>,
    /// `SHA-256(hashed_part)`.
    pub message_id: [u8; MESSAGE_ID_LEN],
}

impl Packed {
    /// The form sent in one opportunistic packet: without the destination hash.
    pub fn opportunistic(&self) -> &[u8] {
        to_opportunistic(&self.bytes)
    }
}

/// A message whose signature has been checked against a known source identity.
#[derive(Debug, Clone, PartialEq)]
pub struct Message {
    pub destination: [u8; HASH_LEN],
    pub source: [u8; HASH_LEN],
    pub signature: [u8; SIGNATURE_LEN],
    pub message_id: [u8; MESSAGE_ID_LEN],
    pub timestamp: f64,
    pub title: Vec<u8>,
    pub content: Vec<u8>,
    /// Fields whose key is an unsigned integer and whose value is bin; others are ignored.
    pub fields: Vec<(u64, Vec<u8>)>,
    /// Whether a 5th (stamp) element was present. Cache ignores its contents.
    pub had_stamp: bool,
}

impl Message {
    pub fn field(&self, id: u8) -> Option<&[u8]> {
        self.fields.iter().find(|(k, _)| *k == u64::from(id)).map(|(_, v)| v.as_slice())
    }

    /// The Cache payload, if this is a `cache.v1` message.
    pub fn cache_payload(&self) -> Option<&[u8]> {
        (self.field(FIELD_CUSTOM_TYPE)? == CACHE_TYPE).then(|| self.field(FIELD_CUSTOM_DATA)).flatten()
    }
}

/// The fields map of a message: bin values under unsigned-integer keys.
pub type Fields<'a> = &'a [(u8, &'a [u8])];

fn encode_payload(timestamp: f64, fields: Fields<'_>, stamp: Option<&[u8]>) -> Vec<u8> {
    let mut out = Vec::new();
    // Writing to a Vec cannot fail.
    rmp::encode::write_array_len(&mut out, if stamp.is_some() { 5 } else { 4 }).expect("vec");
    rmp::encode::write_f64(&mut out, timestamp).expect("vec");
    rmp::encode::write_bin(&mut out, &[]).expect("vec");
    rmp::encode::write_bin(&mut out, &[]).expect("vec");
    rmp::encode::write_map_len(&mut out, fields.len() as u32).expect("vec");
    for (k, v) in fields {
        rmp::encode::write_uint(&mut out, u64::from(*k)).expect("vec");
        rmp::encode::write_bin(&mut out, v).expect("vec");
    }
    if let Some(s) = stamp {
        rmp::encode::write_bin(&mut out, s).expect("vec");
    }
    out
}

/// The signed form of a Cache message: `FIELD_CUSTOM_TYPE = "cache.v1"`, `FIELD_CUSTOM_DATA = payload`, empty title and content.
pub fn pack_cache(
    source: &PrivateIdentityMaterial,
    dest_hash: [u8; HASH_LEN],
    timestamp: f64,
    payload: &[u8],
) -> Packed {
    pack(source, dest_hash, timestamp, &[(FIELD_CUSTOM_TYPE, CACHE_TYPE), (FIELD_CUSTOM_DATA, payload)])
}

/// Packs and signs a message from `source` (its `lxmf.delivery` hash is the source hash). Title and content are empty.
pub fn pack(
    source: &PrivateIdentityMaterial,
    dest_hash: [u8; HASH_LEN],
    timestamp: f64,
    fields: Fields<'_>,
) -> Packed {
    pack_inner(source, dest_hash, timestamp, fields, None)
}

/// Like [`pack`] with a 5th (stamp) element, for interoperability tests only: Cache never sends a stamp.
pub fn pack_with_stamp(
    source: &PrivateIdentityMaterial,
    dest_hash: [u8; HASH_LEN],
    timestamp: f64,
    fields: Fields<'_>,
    stamp: &[u8],
) -> Packed {
    pack_inner(source, dest_hash, timestamp, fields, Some(stamp))
}

fn pack_inner(
    source: &PrivateIdentityMaterial,
    dest_hash: [u8; HASH_LEN],
    timestamp: f64,
    fields: Fields<'_>,
    stamp: Option<&[u8]>,
) -> Packed {
    let source_hash = delivery_hash(&source.public());
    let unstamped = encode_payload(timestamp, fields, None);
    let message_id = sha256_chunks(&[&dest_hash, &source_hash, &unstamped]);
    let signature = source.sign(&hashed_and_id(&dest_hash, &source_hash, &unstamped, &message_id));
    let payload = if stamp.is_some() { encode_payload(timestamp, fields, stamp) } else { unstamped };
    let mut bytes = Vec::with_capacity(HEADER_LEN + payload.len());
    bytes.extend_from_slice(&dest_hash);
    bytes.extend_from_slice(&source_hash);
    bytes.extend_from_slice(&signature.0);
    bytes.extend_from_slice(&payload);
    Packed { bytes, message_id }
}

fn hashed_and_id(dest: &[u8], source: &[u8], payload: &[u8], id: &[u8]) -> Vec<u8> {
    let mut m = Vec::with_capacity(dest.len() + source.len() + payload.len() + id.len());
    m.extend_from_slice(dest);
    m.extend_from_slice(source);
    m.extend_from_slice(payload);
    m.extend_from_slice(id);
    m
}

/// `packed` without its destination hash (`LXMessage.py:664`). Empty if `packed` is shorter than a hash.
pub fn to_opportunistic(packed: &[u8]) -> &[u8] {
    packed.get(HASH_LEN..).unwrap_or(&[])
}

/// Rebuilds `packed` from an opportunistic packet's data and the destination hash from the packet header.
pub fn from_opportunistic(dest_hash: &[u8; HASH_LEN], data: &[u8]) -> Vec<u8> {
    let mut v = Vec::with_capacity(HASH_LEN + data.len());
    v.extend_from_slice(dest_hash);
    v.extend_from_slice(data);
    v
}

/// Unpacks and verifies an opportunistic packet's data, given the destination from the packet header.
pub fn unpack_opportunistic(
    dest_hash: &[u8; HASH_LEN],
    data: &[u8],
    source: &PublicIdentityMaterial,
) -> Result<Message, Error> {
    unpack(&from_opportunistic(dest_hash, data), source)
}

/// Unpacks `packed` and verifies it against the sender's public identity. Refuses a malformed message, a source hash that
/// is not that identity's `lxmf.delivery` hash, and a bad signature.
pub fn unpack(packed: &[u8], source: &PublicIdentityMaterial) -> Result<Message, Error> {
    if packed.len() < HEADER_LEN {
        return Err(Error::Malformed);
    }
    let destination: [u8; HASH_LEN] = packed[..HASH_LEN].try_into().map_err(|_| Error::Malformed)?;
    let source_hash: [u8; HASH_LEN] = packed[HASH_LEN..2 * HASH_LEN].try_into().map_err(|_| Error::Malformed)?;
    let signature: [u8; SIGNATURE_LEN] = packed[2 * HASH_LEN..HEADER_LEN].try_into().map_err(|_| Error::Malformed)?;
    let body = &packed[HEADER_LEN..];

    let mut r = Reader { b: body, at: 0 };
    let n = r.array_len()?;
    if n != 4 && n != 5 {
        return Err(Error::Malformed);
    }
    let start = r.at;
    let timestamp = r.float()?;
    let title = r.bin()?.to_vec();
    let content = r.bin()?.to_vec();
    let fields = r.fields()?;
    // LXMF hashes the 4-element form; the stamp is cut off before hashing (`LXMessage.py:783-789`).
    let mut unstamped = vec![0x94];
    unstamped.extend_from_slice(&body[start..r.at]);
    let had_stamp = n == 5;
    if had_stamp {
        r.skip()?;
    }
    if r.at != body.len() {
        return Err(Error::Malformed);
    }

    if delivery_hash(source) != source_hash {
        return Err(Error::WrongSource);
    }
    let message_id = sha256_chunks(&[&destination, &source_hash, &unstamped]);
    let signed = hashed_and_id(&destination, &source_hash, &unstamped, &message_id);
    let key: [u8; 32] = source.as_bytes()[32..].try_into().map_err(|_| Error::Malformed)?;
    ed25519_verify(&Ed25519PublicKey(key), &signed, &Ed25519Signature(signature)).map_err(|_| Error::BadSignature)?;

    Ok(Message { destination, source: source_hash, signature, message_id, timestamp, title, content, fields, had_stamp })
}

/// A minimal msgpack reader over exactly what an LXMF payload needs, plus a skipper for anything else.
struct Reader<'a> {
    b: &'a [u8],
    at: usize,
}

impl<'a> Reader<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8], Error> {
        let end = self.at.checked_add(n).ok_or(Error::Malformed)?;
        let s = self.b.get(self.at..end).ok_or(Error::Malformed)?;
        self.at = end;
        Ok(s)
    }
    fn byte(&mut self) -> Result<u8, Error> {
        Ok(self.take(1)?[0])
    }
    fn be(&mut self, n: usize) -> Result<usize, Error> {
        let mut v: u64 = 0;
        for x in self.take(n)? {
            v = (v << 8) | u64::from(*x);
        }
        usize::try_from(v).map_err(|_| Error::Malformed)
    }
    fn array_len(&mut self) -> Result<usize, Error> {
        match self.byte()? {
            m @ 0x90..=0x9f => Ok(usize::from(m & 0x0f)),
            0xdc => self.be(2),
            0xdd => self.be(4),
            _ => Err(Error::Malformed),
        }
    }
    fn map_len(&mut self) -> Result<usize, Error> {
        match self.byte()? {
            m @ 0x80..=0x8f => Ok(usize::from(m & 0x0f)),
            0xde => self.be(2),
            0xdf => self.be(4),
            _ => Err(Error::Malformed),
        }
    }
    fn float(&mut self) -> Result<f64, Error> {
        match self.byte()? {
            0xcb => Ok(f64::from_be_bytes(self.take(8)?.try_into().map_err(|_| Error::Malformed)?)),
            0xca => Ok(f64::from(f32::from_be_bytes(self.take(4)?.try_into().map_err(|_| Error::Malformed)?))),
            _ => Err(Error::Malformed),
        }
    }
    fn bin(&mut self) -> Result<&'a [u8], Error> {
        let n = match self.byte()? {
            0xc4 => self.be(1)?,
            0xc5 => self.be(2)?,
            0xc6 => self.be(4)?,
            _ => return Err(Error::Malformed),
        };
        self.take(n)
    }
    /// A map of which the unsigned-integer-keyed bin entries are kept and everything else is skipped.
    fn fields(&mut self) -> Result<Vec<(u64, Vec<u8>)>, Error> {
        let n = self.map_len()?;
        let mut out = Vec::new();
        for _ in 0..n {
            let key = match self.b.get(self.at).copied().ok_or(Error::Malformed)? {
                0x00..=0x7f | 0xcc..=0xcf => Some(self.uint()?),
                _ => {
                    self.skip()?;
                    None
                }
            };
            let is_bin = matches!(self.b.get(self.at), Some(0xc4..=0xc6));
            match (key, is_bin) {
                (Some(k), true) => out.push((k, self.bin()?.to_vec())),
                _ => self.skip()?,
            }
        }
        Ok(out)
    }
    fn uint(&mut self) -> Result<u64, Error> {
        match self.byte()? {
            m @ 0x00..=0x7f => Ok(u64::from(m)),
            0xcc => Ok(self.be(1)? as u64),
            0xcd => Ok(self.be(2)? as u64),
            0xce => Ok(self.be(4)? as u64),
            0xcf => {
                let mut v = 0u64;
                for x in self.take(8)? {
                    v = (v << 8) | u64::from(*x);
                }
                Ok(v)
            }
            _ => Err(Error::Malformed),
        }
    }
    /// Skips one msgpack value of any type.
    fn skip(&mut self) -> Result<(), Error> {
        let mut pending: u64 = 1;
        while pending > 0 {
            pending -= 1;
            let m = self.byte()?;
            match m {
                0x00..=0x7f | 0xe0..=0xff | 0xc0 | 0xc2 | 0xc3 => {}
                0x80..=0x8f => pending += 2 * u64::from(m & 0x0f),
                0x90..=0x9f => pending += u64::from(m & 0x0f),
                0xa0..=0xbf => {
                    self.take(usize::from(m & 0x1f))?;
                }
                0xc4 | 0xd9 => {
                    let n = self.be(1)?;
                    self.take(n)?;
                }
                0xc5 | 0xda => {
                    let n = self.be(2)?;
                    self.take(n)?;
                }
                0xc6 | 0xdb => {
                    let n = self.be(4)?;
                    self.take(n)?;
                }
                0xc7 => {
                    let n = self.be(1)?;
                    self.take(n + 1)?;
                }
                0xc8 => {
                    let n = self.be(2)?;
                    self.take(n + 1)?;
                }
                0xc9 => {
                    let n = self.be(4)?;
                    self.take(n.checked_add(1).ok_or(Error::Malformed)?)?;
                }
                0xca | 0xce | 0xd2 => {
                    self.take(4)?;
                }
                0xcb | 0xcf | 0xd3 => {
                    self.take(8)?;
                }
                0xcc | 0xd0 => {
                    self.take(1)?;
                }
                0xcd | 0xd1 => {
                    self.take(2)?;
                }
                0xd4 => {
                    self.take(2)?;
                }
                0xd5 => {
                    self.take(3)?;
                }
                0xd6 => {
                    self.take(5)?;
                }
                0xd7 => {
                    self.take(9)?;
                }
                0xd8 => {
                    self.take(17)?;
                }
                0xdc => pending += self.be(2)? as u64,
                0xdd => pending += self.be(4)? as u64,
                0xde => pending += 2 * self.be(2)? as u64,
                0xdf => pending += 2 * self.be(4)? as u64,
                _ => return Err(Error::Malformed),
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn identity(x: u8, e: u8) -> PrivateIdentityMaterial {
        let mut b = [0u8; 64];
        b[..32].fill(x);
        b[32..].fill(e);
        PrivateIdentityMaterial::from_bytes(b)
    }
    const DEST: [u8; 16] = [0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7, 0xA8, 0xA9, 0xAA, 0xAB, 0xAC, 0xAD, 0xAE, 0xAF];

    #[test]
    fn budget_is_271() {
        assert_eq!(SINGLE_PACKET_PLAINTEXT, 383);
        assert_eq!(MAX_OPPORTUNISTIC_PAYLOAD, 271);
        let s = identity(1, 2);
        // The largest payload fits exactly: opportunistic data is the whole 383-byte plaintext.
        let full = pack_cache(&s, DEST, 1.0, &[7u8; MAX_OPPORTUNISTIC_PAYLOAD]);
        assert_eq!(full.opportunistic().len(), SINGLE_PACKET_PLAINTEXT);
        // One more byte does not.
        let over = pack_cache(&s, DEST, 1.0, &[7u8; MAX_OPPORTUNISTIC_PAYLOAD + 1]);
        assert_eq!(over.opportunistic().len(), SINGLE_PACKET_PLAINTEXT + 1);
        // LXMF's own limit (`LXMessage.py:79`, content_size = len(packed payload) - 16 <= 287) agrees.
        let content_size = full.bytes.len() - HEADER_LEN - 16;
        assert_eq!(content_size, 287);
    }

    #[test]
    fn round_trip() {
        let s = identity(3, 4);
        let p = pack_cache(&s, DEST, 1_700_000_000.25, b"hello");
        let m = unpack(&p.bytes, &s.public()).unwrap();
        assert_eq!(m.destination, DEST);
        assert_eq!(m.source, delivery_hash(&s.public()));
        assert_eq!(m.message_id, p.message_id);
        assert_eq!(m.timestamp, 1_700_000_000.25);
        assert!(m.title.is_empty() && m.content.is_empty() && !m.had_stamp);
        assert_eq!(m.cache_payload(), Some(&b"hello"[..]));
        // Every payload size round-trips, across the bin8/bin16 boundary.
        for n in [0usize, 1, 255, 256, 271] {
            let data = vec![0x5a; n];
            let p = pack_cache(&s, DEST, 2.0, &data);
            assert_eq!(unpack(&p.bytes, &s.public()).unwrap().cache_payload(), Some(&data[..]));
        }
    }

    #[test]
    fn stamp_is_accepted_and_not_signed() {
        let s = identity(3, 4);
        let fields: Fields = &[(FIELD_CUSTOM_TYPE, CACHE_TYPE), (FIELD_CUSTOM_DATA, b"x")];
        let plain = pack(&s, DEST, 5.0, fields);
        let stamped = pack_with_stamp(&s, DEST, 5.0, fields, &[9u8; 32]);
        assert_eq!(plain.message_id, stamped.message_id);
        assert_eq!(&plain.bytes[..HEADER_LEN], &stamped.bytes[..HEADER_LEN]);
        assert_eq!(stamped.bytes.len(), plain.bytes.len() + 34);
        let m = unpack(&stamped.bytes, &s.public()).unwrap();
        assert!(m.had_stamp);
        assert_eq!(m.message_id, plain.message_id);
        assert_eq!(m.cache_payload(), Some(&b"x"[..]));
    }

    #[test]
    fn rejects_bad_messages() {
        let s = identity(3, 4);
        let p = pack_cache(&s, DEST, 1.0, b"hello");
        // Bad signature.
        let mut bad = p.bytes.clone();
        bad[32] ^= 1;
        assert_eq!(unpack(&bad, &s.public()), Err(Error::BadSignature));
        // Tampered body (changes the id, so the signature fails).
        let mut bad = p.bytes.clone();
        let last = bad.len() - 1;
        bad[last] ^= 1;
        assert_eq!(unpack(&bad, &s.public()), Err(Error::BadSignature));
        // Tampered destination.
        let mut bad = p.bytes.clone();
        bad[0] ^= 1;
        assert_eq!(unpack(&bad, &s.public()), Err(Error::BadSignature));
        // Truncated, at every length.
        for n in 0..p.bytes.len() {
            assert!(unpack(&p.bytes[..n], &s.public()).is_err(), "len {n}");
        }
        // Trailing bytes.
        let mut long = p.bytes.clone();
        long.push(0);
        assert_eq!(unpack(&long, &s.public()), Err(Error::Malformed));
        // Wrong source.
        let other = identity(5, 6);
        assert_eq!(unpack(&p.bytes, &other.public()), Err(Error::WrongSource));
        // Right source hash but another key signed it.
        let mut forged = pack_cache(&other, DEST, 1.0, b"hello").bytes;
        forged[16..32].copy_from_slice(&delivery_hash(&s.public()));
        assert_eq!(unpack(&forged, &s.public()), Err(Error::BadSignature));
        // Wrong array length.
        let mut wrong = p.bytes.clone();
        wrong[HEADER_LEN] = 0x93;
        assert!(unpack(&wrong, &s.public()).is_err());
    }

    #[test]
    fn opportunistic_round_trip() {
        let s = identity(3, 4);
        let p = pack_cache(&s, DEST, 7.5, b"position");
        assert_eq!(p.opportunistic().len(), p.bytes.len() - 16);
        assert_eq!(from_opportunistic(&DEST, p.opportunistic()), p.bytes);
        let m = unpack_opportunistic(&DEST, p.opportunistic(), &s.public()).unwrap();
        assert_eq!(m.message_id, p.message_id);
        // A different destination in the header does not verify: it is part of the signed bytes.
        let mut other = DEST;
        other[0] ^= 0xff;
        assert_eq!(unpack_opportunistic(&other, p.opportunistic(), &s.public()), Err(Error::BadSignature));
        assert!(to_opportunistic(&[1, 2, 3]).is_empty());
    }

    #[test]
    fn other_fields_are_skipped() {
        // A message from a real LXMF client: a str-keyed entry, a nested array and an int value around the Cache fields.
        let s = identity(3, 4);
        let src = delivery_hash(&s.public());
        let mut body = vec![0x94, 0xcb];
        body.extend_from_slice(&1.5f64.to_be_bytes());
        body.extend_from_slice(&[0xc4, 0x00, 0xc4, 0x00, 0x84, 0xa1, b'k', 0x92, 0x01, 0xa1, b'z', 0x02, 0x05, 0xcc, 0xfb, 0xc4, 0x08]);
        body.extend_from_slice(CACHE_TYPE);
        body.extend_from_slice(&[0xcc, 0xfc, 0xc4, 0x01, 0x42]);
        let id = sha256_chunks(&[&DEST, &src, &body]);
        let sig = s.sign(&hashed_and_id(&DEST, &src, &body, &id));
        let mut packed = [DEST.as_slice(), &src, &sig.0, &body].concat();
        let m = unpack(&packed, &s.public()).unwrap();
        assert_eq!(m.cache_payload(), Some(&[0x42u8][..]));
        packed.truncate(packed.len() - 1);
        assert!(unpack(&packed, &s.public()).is_err());
    }
}

/// One message derived by hand from the LXMF source (LXMF `15ca16fc`, Reticulum `88bbf939`), replacing reference-implementation fixtures.
///
/// Inputs: identity secret = X25519 seed `0x11 * 32` then Ed25519 seed `0x22 * 32`; destination hash `a0a1..af`;
/// timestamp `1700000000.5`; fields `{0xFB: b"cache.v1", 0xFC: b"hi"}`; no title, no content, no stamp.
///
/// 1. Source hash (`Destination.hash`, `RNS/Destination.py:118-132`, with `Identity.hash = truncated_hash(public key)`,
///    `RNS/Identity.py:1167`): `identity_hash = SHA-256(pub64)[..16] = 0b586e4a729968b321ffc949fc7088b8`;
///    `name_hash = SHA-256("lxmf.delivery")[..10] = 6ec60bc318e2c0f0d908`;
///    `source = SHA-256(name_hash | identity_hash)[..16] = 58ead48e0227a546df7a9712ea53572c`
///    (both hashes checked outside this crate with `sha256sum`).
/// 2. Payload, `msgpack.packb([timestamp, title, content, fields])` (`LXMessage.py:377`, `:382`; the msgpack library LXMF
///    uses writes the smallest forms, bytes as bin, floats as float64):
///    - `94`: fixarray of 4;
///    - `cb 41d954fc40200000`: float64. 1700000000.5 = 3400000001 / 2 and 3400000001 = 0xcaa7e201, a 32-bit number, so the
///      exponent is 30 (biased 0x41d) and the mantissa is its low 31 bits 0x4aa7e201 shifted up by 21 = 0x954fc40200000;
///    - `c4 00`, `c4 00`: empty title and content as bin8 (`LXMessage.py:377`: `self.title`, `self.content` are bytes);
///    - `82`: fixmap of 2; `cc fb` key FIELD_CUSTOM_TYPE 0xFB (`LXMF.py:44`) as uint8, since 0xFB > 0x7f;
///      `c4 08 63616368652e7631`: bin8 "cache.v1"; `cc fc` key FIELD_CUSTOM_DATA 0xFC (`LXMF.py:45`);
///      `c4 02 6869`: bin8 "hi".
/// 3. `hashed_part = dest | source | payload` (`LXMessage.py:380-382`, destination first).
/// 4. `message_id = SHA-256(hashed_part)` (`LXMessage.py:383`) = `06f4922b...dd6b5` (checked with `sha256sum`).
/// 5. `signature = Ed25519(hashed_part | message_id)` (`LXMessage.py:391-393`; Ed25519 is deterministic, so it is a fixed
///    64 bytes for this key; it is checked here by comparison with the value the first run produced, and by verifying).
/// 6. `packed = dest | source | signature | payload` (`LXMessage.py:398-401`); the opportunistic data is `packed[16..]`
///    (`LXMessage.py:664`).
#[cfg(test)]
mod vector {
    use super::*;

    fn unhex(s: &str) -> Vec<u8> {
        (0..s.len() / 2).map(|i| u8::from_str_radix(&s[2 * i..2 * i + 2], 16).unwrap()).collect()
    }

    #[test]
    fn hand_derived_message() {
        let mut secret = [0u8; 64];
        secret[..32].fill(0x11);
        secret[32..].fill(0x22);
        let s = PrivateIdentityMaterial::from_bytes(secret);
        assert_eq!(
            s.public().as_bytes().as_slice(),
            unhex("7b4e909bbe7ffe44c465a220037d608ee35897d31ef972f07f74892cb0f73f13a09aa5f47a6759802ff955f8dc2d2a14a5c99d23be97f864127ff9383455a4f0")
        );
        let dest: [u8; 16] = std::array::from_fn(|i| 0xA0 + i as u8);
        let source = unhex("58ead48e0227a546df7a9712ea53572c");
        assert_eq!(delivery_hash(&s.public()).as_slice(), source);

        let payload = unhex("94cb41d954fc40200000c400c40082ccfbc40863616368652e7631ccfcc4026869");
        assert_eq!(encode_payload(1_700_000_000.5, &[(0xFB, CACHE_TYPE), (0xFC, b"hi")], None), payload);

        let hashed_part = [dest.as_slice(), &source, &payload].concat();
        assert_eq!(
            hashed_part,
            unhex("a0a1a2a3a4a5a6a7a8a9aaabacadaeaf58ead48e0227a546df7a9712ea53572c94cb41d954fc40200000c400c40082ccfbc40863616368652e7631ccfcc4026869")
        );
        let id = unhex("06f4922b46412566838407a8325d203291ae90e26f40fcd6a251aa77334dd6b5");
        assert_eq!(sha256(&hashed_part).as_slice(), id);

        let p = pack_cache(&s, dest, 1_700_000_000.5, b"hi");
        assert_eq!(p.message_id.as_slice(), id);
        let sig = unhex("42f1e9091f8feab699481137b9f5740addef303cda1f09a9bd6d961ad877f8413119ac481a90b51344b0a7c5c0bd7ade4834d1dd84d8ba0e38a5154e1c2f6406");
        let expected = [dest.as_slice(), &source, &sig, &payload].concat();
        assert_eq!(p.bytes, expected);
        assert_eq!(p.opportunistic(), &expected[16..]);
        let m = unpack(&expected, &s.public()).unwrap();
        assert_eq!(m.cache_payload(), Some(&b"hi"[..]));
    }
}
