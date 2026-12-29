//! The device's Ed25519 keys: [`SecretKey`], [`PublicKey`] and [`Signature`], thin wrappers over `ed25519-dalek`.
//!
//! They replace iroh's key types with the same methods and the same text: a device id is its public key as 64 lower-case hex
//! characters (parsing also reads the base32 form iroh accepted), and signatures are the strict Ed25519 ones iroh made and checked,
//! so every id, signature and derived identity a device has already published stays valid. The golden test
//! (`cache_sync/tests/golden_identity.rs`) holds those values.

use ed25519_dalek::{Signer, SigningKey, VerifyingKey};
use serde::{de, ser, Deserialize, Serialize};
use std::borrow::Borrow;
use std::fmt::{self, Debug, Display};
use std::ops::Deref;
use std::str::FromStr;

/// Why a key could not be read from bytes or text.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyParsingError {
    /// The text is not valid hex.
    FailedToDecodeHex,
    /// The text is not valid base32.
    FailedToDecodeBase32,
    /// Wrong length.
    InvalidLength,
    /// The 32 bytes are not a valid Ed25519 public key.
    InvalidKeyData,
}

impl Display for KeyParsingError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::FailedToDecodeHex => "failed to decode hex string",
            Self::FailedToDecodeBase32 => "failed to decode base32 string",
            Self::InvalidLength => "invalid length",
            Self::InvalidKeyData => "data is not a valid public key",
        })
    }
}
impl std::error::Error for KeyParsingError {}

/// A signature did not verify.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SignatureError;
impl Display for SignatureError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Invalid signature")
    }
}
impl std::error::Error for SignatureError {}

/// Bytes that are not an Ed25519 signature.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SignatureParsingError;
impl Display for SignatureParsingError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Could not parse ed25519 signature")
    }
}
impl std::error::Error for SignatureParsingError {}

/// A public key: 32 bytes that were checked to be a valid curve point when it was made.
#[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct PublicKey([u8; 32]);

impl PublicKey {
    /// The length of a public key, in bytes.
    pub const LENGTH: usize = 32;

    /// The key as bytes.
    pub fn as_bytes(&self) -> &[u8; 32] {
        &self.0
    }

    /// The key from 32 bytes; an error when they are not a valid Ed25519 public key.
    pub fn from_bytes(bytes: &[u8; 32]) -> Result<Self, KeyParsingError> {
        let key = VerifyingKey::from_bytes(bytes).map_err(|_| KeyParsingError::InvalidKeyData)?;
        Ok(Self(key.to_bytes()))
    }

    /// The same point as an X25519 public key (its Montgomery form), for the exchange with [`SecretKey::to_x25519_secret`].
    pub fn to_x25519_public(&self) -> [u8; 32] {
        // The bytes were checked to be a valid point when the key was made, so this cannot fail.
        VerifyingKey::from_bytes(&self.0).map(|k| k.to_montgomery().to_bytes()).unwrap_or([0; 32])
    }

    /// Whether `signature` is this key's (strict) signature over `message`.
    pub fn verify(&self, message: &[u8], signature: &Signature) -> Result<(), SignatureError> {
        let key = VerifyingKey::from_bytes(&self.0).map_err(|_| SignatureError)?;
        key.verify_strict(message, &signature.0).map_err(|_| SignatureError)
    }

    /// The first five bytes as hex, for logs.
    pub fn fmt_short(&self) -> impl Display + Copy + 'static {
        struct Short([u8; 5]);
        impl Clone for Short {
            fn clone(&self) -> Self {
                *self
            }
        }
        impl Copy for Short {}
        impl Display for Short {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                data_encoding::HEXLOWER.encode_write(&self.0, f)
            }
        }
        Short(self.0[0..5].try_into().expect("5 of 32 bytes"))
    }
}

impl Deref for PublicKey {
    type Target = [u8; 32];
    fn deref(&self) -> &[u8; 32] {
        &self.0
    }
}
impl Borrow<[u8; 32]> for PublicKey {
    fn borrow(&self) -> &[u8; 32] {
        &self.0
    }
}
impl AsRef<[u8]> for PublicKey {
    fn as_ref(&self) -> &[u8] {
        &self.0
    }
}
impl TryFrom<&[u8]> for PublicKey {
    type Error = KeyParsingError;
    fn try_from(bytes: &[u8]) -> Result<Self, Self::Error> {
        let bytes: &[u8; 32] = bytes.try_into().map_err(|_| KeyParsingError::InvalidKeyData)?;
        Self::from_bytes(bytes)
    }
}
impl TryFrom<&[u8; 32]> for PublicKey {
    type Error = KeyParsingError;
    fn try_from(bytes: &[u8; 32]) -> Result<Self, Self::Error> {
        Self::from_bytes(bytes)
    }
}

impl Debug for PublicKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "PublicKey({})", data_encoding::HEXLOWER.encode(&self.0))
    }
}
/// The device id text: 64 lower-case hex characters.
impl Display for PublicKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", data_encoding::HEXLOWER.encode(&self.0))
    }
}
/// Reads the hex text, or the base32 text iroh also accepted.
impl FromStr for PublicKey {
    type Err = KeyParsingError;
    fn from_str(s: &str) -> Result<Self, Self::Err> {
        Self::from_bytes(&decode_base32_hex(s)?)
    }
}

impl Serialize for PublicKey {
    fn serialize<S: ser::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        if serializer.is_human_readable() {
            serializer.serialize_str(&self.to_string())
        } else {
            self.0.serialize(serializer)
        }
    }
}
impl<'de> Deserialize<'de> for PublicKey {
    fn deserialize<D: de::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        if deserializer.is_human_readable() {
            let s = String::deserialize(deserializer)?;
            Self::from_str(&s).map_err(de::Error::custom)
        } else {
            let data: [u8; 32] = Deserialize::deserialize(deserializer)?;
            Self::from_bytes(&data).map_err(de::Error::custom)
        }
    }
}

/// A secret key: the 32 seed bytes kept in `identity.key`. Wiped from memory when dropped (by `ed25519-dalek`).
#[derive(Clone)]
pub struct SecretKey(SigningKey);

impl SecretKey {
    /// A new random key.
    pub fn generate() -> Self {
        Self::from_bytes(&rand::random())
    }
    /// The key from its 32 seed bytes.
    pub fn from_bytes(bytes: &[u8; 32]) -> Self {
        Self(SigningKey::from_bytes(bytes))
    }
    /// The 32 seed bytes.
    pub fn to_bytes(&self) -> [u8; 32] {
        self.0.to_bytes()
    }
    /// The matching public key.
    pub fn public(&self) -> PublicKey {
        PublicKey(self.0.verifying_key().to_bytes())
    }
    /// A signature over `msg`.
    pub fn sign(&self, msg: &[u8]) -> Signature {
        Signature(self.0.sign(msg))
    }
    /// The X25519 secret that goes with [`PublicKey::to_x25519_public`]: the first half of SHA-512 of the seed. These bytes are
    /// unclamped; `x25519_dalek::StaticSecret::from` clamps them when it does the exchange. Use them only for that exchange, and
    /// keep them as secret as the key itself.
    pub fn to_x25519_secret(&self) -> [u8; 32] {
        self.0.to_scalar_bytes()
    }
}
impl Debug for SecretKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "SecretKey(..)")
    }
}
impl From<[u8; 32]> for SecretKey {
    fn from(value: [u8; 32]) -> Self {
        Self::from_bytes(&value)
    }
}
impl From<&[u8; 32]> for SecretKey {
    fn from(value: &[u8; 32]) -> Self {
        Self::from_bytes(value)
    }
}
impl TryFrom<&[u8]> for SecretKey {
    type Error = KeyParsingError;
    fn try_from(bytes: &[u8]) -> Result<Self, Self::Error> {
        let bytes: &[u8; 32] = bytes.try_into().map_err(|_| KeyParsingError::InvalidLength)?;
        Ok(Self::from_bytes(bytes))
    }
}
impl FromStr for SecretKey {
    type Err = KeyParsingError;
    fn from_str(s: &str) -> Result<Self, Self::Err> {
        Ok(Self::from_bytes(&decode_base32_hex(s)?))
    }
}

/// An Ed25519 signature.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Signature(ed25519_dalek::Signature);

impl Signature {
    /// The length of a signature, in bytes.
    pub const LENGTH: usize = 64;
    /// The 64 bytes.
    pub fn to_bytes(&self) -> [u8; 64] {
        self.0.to_bytes()
    }
    /// The signature from its 64 bytes.
    pub fn from_bytes(bytes: &[u8; 64]) -> Self {
        Self(ed25519_dalek::Signature::from_bytes(bytes))
    }
}
impl TryFrom<&[u8]> for Signature {
    type Error = SignatureParsingError;
    fn try_from(bytes: &[u8]) -> Result<Self, Self::Error> {
        ed25519_dalek::Signature::from_slice(bytes).map(Self).map_err(|_| SignatureParsingError)
    }
}
impl Debug for Signature {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{:?}", self.0)
    }
}
impl Display for Signature {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self.0)
    }
}
impl Serialize for Signature {
    fn serialize<S: ser::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use ser::SerializeTuple;
        let mut seq = serializer.serialize_tuple(Self::LENGTH)?;
        for byte in self.to_bytes() {
            seq.serialize_element(&byte)?;
        }
        seq.end()
    }
}
impl<'de> Deserialize<'de> for Signature {
    fn deserialize<D: de::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ByteArrayVisitor;
        impl<'de> de::Visitor<'de> for ByteArrayVisitor {
            type Value = [u8; Signature::LENGTH];
            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("bytestring of length 64")
            }
            fn visit_seq<A: de::SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut arr = [0u8; Signature::LENGTH];
                for (i, byte) in arr.iter_mut().enumerate() {
                    *byte = seq.next_element()?.ok_or_else(|| de::Error::invalid_length(i, &self))?;
                }
                Ok(arr)
            }
        }
        deserializer.deserialize_tuple(Self::LENGTH, ByteArrayVisitor).map(|b| Self::from_bytes(&b))
    }
}

/// 64 hex characters, or the unpadded base32 text of 32 bytes (either case).
fn decode_base32_hex(s: &str) -> Result<[u8; 32], KeyParsingError> {
    let mut bytes = [0u8; 32];
    let len = if s.len() == PublicKey::LENGTH * 2 {
        data_encoding::HEXLOWER.decode_mut(s.as_bytes(), &mut bytes).map_err(|_| KeyParsingError::FailedToDecodeHex)?
    } else {
        let input = s.to_ascii_uppercase();
        let input = input.as_bytes();
        if data_encoding::BASE32_NOPAD.decode_len(input.len()) != Ok(bytes.len()) {
            return Err(KeyParsingError::InvalidLength);
        }
        data_encoding::BASE32_NOPAD.decode_mut(input, &mut bytes).map_err(|_| KeyParsingError::FailedToDecodeBase32)?
    };
    if len != PublicKey::LENGTH {
        return Err(KeyParsingError::InvalidLength);
    }
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn text_signature_and_serde_round_trips() {
        let key = SecretKey::from_bytes(&[7; 32]);
        let public = key.public();
        assert_eq!(public.to_string().parse::<PublicKey>().unwrap(), public);
        assert_eq!(SecretKey::from_str(&data_encoding::HEXLOWER.encode(&key.to_bytes())).unwrap().to_bytes(), key.to_bytes());
        let sig = key.sign(b"hello");
        assert!(public.verify(b"hello", &sig).is_ok() && public.verify(b"other", &sig).is_err());
        assert_eq!(serde_json::to_string(&public).unwrap(), format!("\"{public}\""));
        assert_eq!(serde_json::from_str::<PublicKey>(&serde_json::to_string(&public).unwrap()).unwrap(), public);
        let bytes = postcard::to_stdvec(&sig).unwrap();
        assert_eq!(postcard::from_bytes::<Signature>(&bytes).unwrap(), sig);
        let bytes = postcard::to_stdvec(&public).unwrap();
        assert_eq!(bytes, public.as_bytes());
        assert!("foobarbaz".parse::<PublicKey>().is_err());
        assert!(PublicKey::try_from(&[1u8; 31][..]).is_err());
    }

    /// The X25519 form of a key pair: pinned values, the public half is the secret's own X25519 public key, and the exchange agrees both ways.
    #[test]
    fn x25519_conversion_known_answer_and_agreement() {
        use x25519_dalek::{PublicKey as XPublic, StaticSecret};
        let a = SecretKey::from_bytes(&[7; 32]);
        let b = SecretKey::from_bytes(&[9; 32]);
        let hex = |b: &[u8]| data_encoding::HEXLOWER.encode(b);
        assert_eq!(hex(&a.to_x25519_secret()), "2fad39fefd7fa3e200a9c626eef599e61a2d055c48a8288a4e7e4c4bca3928f8");
        assert_eq!(hex(&a.public().to_x25519_public()), "761d88ec830413919dfe9d4d1d56f17e653c8c994082df5b137b90a0ae6edf74");
        for k in [&a, &b] {
            let x = StaticSecret::from(k.to_x25519_secret());
            assert_eq!(XPublic::from(&x).to_bytes(), k.public().to_x25519_public());
        }
        let ab = StaticSecret::from(a.to_x25519_secret()).diffie_hellman(&XPublic::from(b.public().to_x25519_public()));
        let ba = StaticSecret::from(b.to_x25519_secret()).diffie_hellman(&XPublic::from(a.public().to_x25519_public()));
        assert_eq!(ab.as_bytes(), ba.as_bytes());
        assert_ne!(ab.as_bytes(), &[0u8; 32]);
    }
}
