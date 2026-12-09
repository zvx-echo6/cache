//! Sealing a bundle with the group key of its epoch.
//!
//! A bundle already fills a whole opportunistic LXMF packet (15 + 14 x 18 = 267 of 271 bytes), so a Token (48 bytes of overhead)
//! cannot fit. The seal costs 4 bytes: the header stays in the clear (it names the group, the roster version and the epoch, which is
//! what a receiver needs to pick the key); the records are masked with a keystream and the whole is covered by a 4-byte tag.
//!
//! - The keys come from the epoch key: `item_key(b"beat")`, then two BLAKE3 `derive_key`s (one to mask, one to tag).
//! - The tag is a keyed BLAKE3 over header and plain records, cut to 4 bytes; the keystream is a keyed BLAKE3 stream over the header and
//!   the tag. The tag is therefore a synthetic IV: the same header and records give the same bytes, and any change gives an
//!   unrelated stream, so a keystream is never used for two different messages.
//! - Who sent it is proved by the LXMF signature and checked against the roster; the seal shows that the sender held the key of the
//!   epoch it names. Four bytes are not a strong authenticator on their own (1 in 4.3 billion for a guess), and are not meant to be:
//!   the outer packet is encrypted to the recipient and signed by the sender.

use crate::bundle::{HEADER_LEN, MAX_PAYLOAD};
use crate::key::GroupKey;

/// Bytes a seal adds.
pub const SEAL_LEN: usize = 4;

/// Why bytes did not open.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SealError {
    TooShort,
    TooLong,
    /// The tag does not match: another key, another epoch, or altered bytes.
    Bad,
}

fn keys(k: &GroupKey) -> ([u8; 32], [u8; 32]) {
    let base = k.item_key(b"beat");
    (blake3::derive_key("cache group beat mask v1", &base), blake3::derive_key("cache group beat tag v1", &base))
}

fn tag(mac: &[u8; 32], header: &[u8], plain: &[u8]) -> [u8; SEAL_LEN] {
    let mut h = blake3::Hasher::new_keyed(mac);
    h.update(&(header.len() as u32).to_be_bytes());
    h.update(header);
    h.update(plain);
    h.finalize().as_bytes()[..SEAL_LEN].try_into().unwrap()
}

fn mask(mask_key: &[u8; 32], header: &[u8], tag: &[u8; SEAL_LEN], data: &mut [u8]) {
    let mut h = blake3::Hasher::new_keyed(mask_key);
    h.update(header);
    h.update(tag);
    let mut stream = h.finalize_xof();
    let mut ks = vec![0u8; data.len()];
    stream.fill(&mut ks);
    for (d, k) in data.iter_mut().zip(ks) {
        *d ^= k;
    }
}

/// Seals an encoded bundle (see [`crate::bundle::encode`]): the header, the masked records, the tag.
pub fn seal(key: &GroupKey, bundle: &[u8]) -> Result<Vec<u8>, SealError> {
    if bundle.len() <= HEADER_LEN {
        return Err(SealError::TooShort);
    }
    if bundle.len() + SEAL_LEN > MAX_PAYLOAD {
        return Err(SealError::TooLong);
    }
    let (m, t) = keys(key);
    let (header, plain) = bundle.split_at(HEADER_LEN);
    let tg = tag(&t, header, plain);
    let mut out = bundle.to_vec();
    mask(&m, header, &tg, &mut out[HEADER_LEN..]);
    out.extend_from_slice(&tg);
    Ok(out)
}

/// Opens sealed bytes with the key: the plain bundle, or an error (and nothing else) when the key is not the one that sealed them.
pub fn open(key: &GroupKey, sealed: &[u8]) -> Result<Vec<u8>, SealError> {
    if sealed.len() <= HEADER_LEN + SEAL_LEN {
        return Err(SealError::TooShort);
    }
    if sealed.len() > MAX_PAYLOAD {
        return Err(SealError::TooLong);
    }
    let (m, t) = keys(key);
    let (body, tg) = sealed.split_at(sealed.len() - SEAL_LEN);
    let tg: [u8; SEAL_LEN] = tg.try_into().unwrap();
    let mut out = body.to_vec();
    mask(&m, &body[..HEADER_LEN], &tg, &mut out[HEADER_LEN..]);
    // Constant time is not needed: the tag is public on the wire and the result says only "opened" or "not".
    if tag(&t, &out[..HEADER_LEN], &out[HEADER_LEN..]) != tg {
        return Err(SealError::Bad);
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bundle::{decode, encode, member_tag, Header, Record, MAX_RECORDS, RECORD_LEN};
    use crate::position::Position;
    use crate::store::Precision;
    use cache_store::keys::SecretKey;

    fn gk(n: u8, epoch: u32) -> GroupKey {
        GroupKey { epoch, roster_hash: [n; 32], key: [n; 32] }
    }

    fn bundle(n: usize) -> Vec<u8> {
        let recs: Vec<Record> = (0..n)
            .map(|i| Record {
                tag: member_tag(&SecretKey::from_bytes(&[i as u8 + 1; 32]).public()),
                pos: Position::sharing(436_000_000 + i as i32, -1_162_000_000, 100 + i as u32, 3, Precision::Exact),
            })
            .collect();
        encode(&Header { flags: 0, group: [7; 8], roster_version: 3, epoch: 1 }, &recs).unwrap()
    }

    #[test]
    fn a_full_bundle_seals_into_exactly_one_packet_and_opens_again() {
        let b = bundle(MAX_RECORDS);
        assert_eq!(b.len(), HEADER_LEN + MAX_RECORDS * RECORD_LEN);
        let s = seal(&gk(1, 1), &b).unwrap();
        assert_eq!(s.len(), MAX_PAYLOAD);
        assert_eq!(&s[..HEADER_LEN], &b[..HEADER_LEN], "the header stays readable");
        assert_ne!(&s[HEADER_LEN..HEADER_LEN + 18], &b[HEADER_LEN..HEADER_LEN + 18], "the records do not");
        assert_eq!(open(&gk(1, 1), &s).unwrap(), b);
        assert_eq!(decode(&open(&gk(1, 1), &s).unwrap()).unwrap().1.len(), MAX_RECORDS);
        for n in 1..=MAX_RECORDS {
            let b = bundle(n);
            assert_eq!(open(&gk(1, 1), &seal(&gk(1, 1), &b).unwrap()).unwrap(), b);
        }
    }

    #[test]
    fn the_header_of_a_sealed_bundle_is_read_without_the_key() {
        let b = bundle(4);
        let s = seal(&gk(1, 1), &b).unwrap();
        let h = crate::bundle::peek_header(&s).unwrap();
        assert_eq!((h.group, h.roster_version, h.epoch, h.flags), ([7; 8], 3, 1, 0));
        assert_eq!(h, decode(&b).unwrap().0);
        assert_eq!(crate::bundle::peek_header(&s[..14]), Err(crate::bundle::BundleError::TooShort));
        let mut bad = s.clone();
        bad[0] = 0x20;
        assert_eq!(crate::bundle::peek_header(&bad), Err(crate::bundle::BundleError::BadVersion));
    }

    #[test]
    fn another_key_or_altered_bytes_do_not_open() {
        let b = bundle(5);
        let s = seal(&gk(1, 1), &b).unwrap();
        assert_eq!(open(&gk(2, 1), &s), Err(SealError::Bad));
        for i in 0..s.len() {
            let mut x = s.clone();
            x[i] ^= 1;
            assert_eq!(open(&gk(1, 1), &x), Err(SealError::Bad), "byte {i}");
        }
        // Plain bytes (an unsealed bundle) do not open either.
        assert_eq!(open(&gk(1, 1), &b), Err(SealError::Bad));
        assert_eq!(open(&gk(1, 1), &s[..HEADER_LEN + SEAL_LEN]), Err(SealError::TooShort));
        assert_eq!(open(&gk(1, 1), &[0u8; 272]), Err(SealError::TooLong));
    }

    #[test]
    fn different_messages_never_share_a_keystream() {
        let (a, b) = (bundle(3), bundle(4));
        let (sa, sb) = (seal(&gk(1, 1), &a).unwrap(), seal(&gk(1, 1), &b).unwrap());
        // Same header, different records: the masked prefix differs from the plain xor (it would equal it under a reused stream).
        let (pa, pb) = (&a[HEADER_LEN..HEADER_LEN + 18], &b[HEADER_LEN..HEADER_LEN + 18]);
        let plain_xor: Vec<u8> = pa.iter().zip(pb).map(|(x, y)| x ^ y).collect();
        let sealed_xor: Vec<u8> = sa[HEADER_LEN..HEADER_LEN + 18].iter().zip(&sb[HEADER_LEN..HEADER_LEN + 18]).map(|(x, y)| x ^ y).collect();
        assert_ne!(plain_xor, sealed_xor);
        // And the same message seals the same way (so a retry is the same bytes).
        assert_eq!(sa, seal(&gk(1, 1), &a).unwrap());
    }

    #[test]
    fn too_big_or_empty_does_not_seal() {
        assert_eq!(seal(&gk(1, 1), &[0u8; HEADER_LEN]), Err(SealError::TooShort));
        assert_eq!(seal(&gk(1, 1), &[0u8; MAX_PAYLOAD - SEAL_LEN + 1]), Err(SealError::TooLong));
    }
}
