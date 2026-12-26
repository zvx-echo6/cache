//! Circle secrets and the rotating codes that let members of one circle recognise each other before connecting.
//!
//! A circle is a set of devices allowed to link to each other: one per group the device is in, and one per configured sync or share
//! peer. Each circle has a 32-byte secret that only its members can compute. From it come a short code that changes every 15 minutes
//! (shown in the Bluetooth advert), a Wi-Fi group id that changes daily, and a proof for the greeting. These are pure functions; nothing
//! here touches Bluetooth, Wi-Fi or the node itself: `cache_rns` wires them into the Bluetooth backends (step 2).
//!
//! The group secret comes from the group's **current epoch** key only, so a removed member, who never gets the next key, stops matching
//! at once and there is no grace period.

use anyhow::{bail, Result};
use crate::keys::{PublicKey, SecretKey};
use std::collections::HashSet;
use x25519_dalek::{PublicKey as XPublic, StaticSecret};

/// A code's length, in bytes.
pub const CODE_LEN: usize = 4;
/// The most codes one advert carries.
pub const MAX_ADVERTISED: usize = 6;
/// How long one code window lasts, in seconds.
pub const WINDOW_SECS: u64 = 900;
/// The length of a handshake nonce, in bytes.
pub const NONCE_LEN: usize = 16;

/// One rotating code.
pub type Code = [u8; CODE_LEN];

/// The secret of a group's circle, from the group's current epoch key (never an older one).
pub fn group_circle_secret(key: &[u8; 32]) -> [u8; 32] {
    blake3::derive_key("cache meet group v1", key)
}

/// The secret of the circle between this device and one sync or share peer: X25519 over the two devices' Ed25519 keys, then a hash of
/// the exchange with the two public keys in sorted order, so both sides get the same value. An error when the peer's key is a point of
/// small order (the exchange would be all zeros).
pub fn peer_circle_secret(my_secret: &SecretKey, their_public: &PublicKey) -> Result<[u8; 32]> {
    let mine = StaticSecret::from(my_secret.to_x25519_secret());
    let dh = mine.diffie_hellman(&XPublic::from(their_public.to_x25519_public()));
    if dh.as_bytes().iter().all(|b| *b == 0) {
        bail!("the peer's key gives no shared secret");
    }
    let (me, them) = (*my_secret.public().as_bytes(), *their_public.as_bytes());
    let (low, high) = if me <= them { (me, them) } else { (them, me) };
    let mut h = blake3::Hasher::new_derive_key("cache meet peer v1");
    h.update(dh.as_bytes());
    h.update(&low);
    h.update(&high);
    Ok(*h.finalize().as_bytes())
}

/// The 15-minute window a time (in unix seconds) falls in.
pub fn window(unix_secs: u64) -> u64 {
    unix_secs / WINDOW_SECS
}

/// The day a time (in unix seconds) falls in, for [`wifi_group_id`].
pub fn day(unix_secs: u64) -> u64 {
    unix_secs / 86_400
}

/// The 4-byte code of a circle in one window.
pub fn code(secret: &[u8; 32], window: u64) -> Code {
    let mut h = blake3::Hasher::new_keyed(secret);
    h.update(b"cache meet code v1");
    h.update(&window.to_be_bytes());
    let d = h.finalize();
    let mut out = [0u8; CODE_LEN];
    out.copy_from_slice(&d.as_bytes()[..CODE_LEN]);
    out
}

/// The fixed 12-byte prefix of a circle UUID: the first 12 bytes of `blake3("cache meet uuid prefix v1")`. It marks the UUID as a Cache
/// circle UUID, so a scanner can tell it from any other service UUID before it compares the code.
pub fn circle_uuid_prefix() -> [u8; 12] {
    let d = blake3::hash(b"cache meet uuid prefix v1");
    let mut out = [0u8; 12];
    out.copy_from_slice(&d.as_bytes()[..12]);
    out
}

/// The 128-bit service UUID an iPhone advertises for a circle: the fixed Cache prefix, then the 4-byte code.
pub fn circle_uuid(code: Code) -> [u8; 16] {
    let mut out = [0u8; 16];
    out[..12].copy_from_slice(&circle_uuid_prefix());
    out[12..].copy_from_slice(&code);
    out
}

/// The fixed Cache Nearby UUID: the first 16 bytes of `blake3("cache nearby uuid v1")`. A device advertises it, with a one-session
/// marker, only while its Nearby page is open (the Nearby invite exception).
pub fn nearby_uuid() -> [u8; 16] {
    let d = blake3::hash(b"cache nearby uuid v1");
    let mut out = [0u8; 16];
    out.copy_from_slice(&d.as_bytes()[..16]);
    out
}

/// The 16-byte Wi-Fi discovery group id of a circle on one day (see [`day`]); it changes daily, so a stranger on the same network never
/// shares a group.
pub fn wifi_group_id(secret: &[u8; 32], day: u64) -> [u8; 16] {
    let mut h = blake3::Hasher::new_derive_key("cache meet wifi v1");
    h.update(secret);
    h.update(&day.to_be_bytes());
    let d = h.finalize();
    let mut out = [0u8; 16];
    out.copy_from_slice(&d.as_bytes()[..16]);
    out
}

/// The handshake proof of one circle: a keyed hash of both nonces and the side's role byte. Each side sends its own, with its own role.
pub fn proof(secret: &[u8; 32], nonce_a: &[u8; NONCE_LEN], nonce_b: &[u8; NONCE_LEN], role: u8) -> [u8; 32] {
    let mut h = blake3::Hasher::new_keyed(secret);
    h.update(b"cache meet proof v1");
    h.update(nonce_a);
    h.update(nonce_b);
    h.update(&[role]);
    *h.finalize().as_bytes()
}

/// The pad that masks a stable Bluetooth identity for one link: the first 16 bytes of a keyed hash of both nonces and the role of the
/// end that sends the identity. XOR the identity with it to send it, and again to read it; only a member of the circle can.
pub fn id_pad(secret: &[u8; 32], nonce_central: &[u8; NONCE_LEN], nonce_peripheral: &[u8; NONCE_LEN], role: u8) -> [u8; 16] {
    let mut h = blake3::Hasher::new_keyed(secret);
    h.update(b"cache meet id v1");
    h.update(nonce_central);
    h.update(nonce_peripheral);
    h.update(&[role]);
    let mut out = [0u8; 16];
    out.copy_from_slice(&h.finalize().as_bytes()[..16]);
    out
}

/// Whether `given` is the proof of this circle for these nonces and this role (compared in constant time).
pub fn verify_proof(secret: &[u8; 32], nonce_a: &[u8; NONCE_LEN], nonce_b: &[u8; NONCE_LEN], role: u8, given: &[u8; 32]) -> bool {
    let want = proof(secret, nonce_a, nonce_b, role);
    want.iter().zip(given).fold(0u8, |d, (x, y)| d | (x ^ y)) == 0
}

/// The code a circle UUID carries (see [`circle_uuid`]), when the UUID has the Cache circle prefix.
pub fn circle_uuid_code(uuid: &[u8; 16]) -> Option<Code> {
    (uuid[..12] == circle_uuid_prefix()).then(|| uuid[12..].try_into().expect("four bytes"))
}

/// The 16-byte Bluetooth identity this device shows in a window, in place of a stable one: a keyed hash of the window, keyed from the
/// device's own secret. It changes every window, so a link can no longer be followed from one window to the next by what it sends, and
/// it is not the same for two devices.
pub fn rotating_identity(device_secret: &[u8; 32], window: u64) -> [u8; 16] {
    let key = blake3::derive_key("cache meet identity v1", device_secret);
    let mut h = blake3::Hasher::new_keyed(&key);
    h.update(&window.to_be_bytes());
    let mut out = [0u8; 16];
    out.copy_from_slice(&h.finalize().as_bytes()[..16]);
    out
}

/// The circles this device is in: each an id (a group id, or a peer's key) and its secret.
#[derive(Clone, Debug)]
pub struct Circles<I> {
    /// Sorted by id and without repeats, so every answer is the same for the same circles whatever order they were given in.
    list: Vec<(I, [u8; 32])>,
}

impl<I: Copy + Ord> Circles<I> {
    /// The circles, in any order; a repeated id keeps its first secret.
    pub fn new(circles: impl IntoIterator<Item = (I, [u8; 32])>) -> Self {
        let mut list: Vec<(I, [u8; 32])> = circles.into_iter().collect();
        list.sort_by_key(|a| a.0);
        list.dedup_by(|b, a| a.0 == b.0);
        Self { list }
    }

    /// How many circles there are.
    pub fn len(&self) -> usize {
        self.list.len()
    }

    /// Whether there are none.
    pub fn is_empty(&self) -> bool {
        self.list.is_empty()
    }

    /// Every code that is valid at `now_secs`: for the windows before, at and after it, to cover 15 minutes of clock difference.
    pub fn expected(&self, now_secs: u64) -> HashSet<Code> {
        let w = window(now_secs);
        let mut out = HashSet::new();
        for (_, secret) in &self.list {
            for w in [w.saturating_sub(1), w, w + 1] {
                out.insert(code(secret, w));
            }
        }
        out
    }

    /// The circle that one of the codes seen in an advert belongs to, if any (the first by id when several do).
    pub fn matches(&self, codes_seen: &[Code], now_secs: u64) -> Option<I> {
        let w = window(now_secs);
        self.list
            .iter()
            .find(|(_, secret)| [w.saturating_sub(1), w, w + 1].iter().any(|w| codes_seen.contains(&code(secret, *w))))
            .map(|(id, _)| *id)
    }

    /// The codes to advertise in this window: every circle's when there are [`MAX_ADVERTISED`] or fewer, otherwise a run of
    /// [`MAX_ADVERTISED`] circles that moves on by that many each window, so every circle is advertised within a few windows.
    pub fn advertised(&self, now_secs: u64) -> Vec<Code> {
        let (w, n) = (window(now_secs), self.list.len());
        if n <= MAX_ADVERTISED {
            return self.list.iter().map(|(_, s)| code(s, w)).collect();
        }
        let start = (w % n as u64) as usize * MAX_ADVERTISED % n;
        (0..MAX_ADVERTISED).map(|i| code(&self.list[(start + i) % n].1, w)).collect()
    }

    /// The one code for the main advert (and an iPhone's first circle UUID): one circle's per window, taking the circles in turn.
    /// None when there are no circles.
    pub fn primary(&self, now_secs: u64) -> Option<Code> {
        let (w, n) = (window(now_secs), self.list.len());
        (n > 0).then(|| code(&self.list[(w % n as u64) as usize].1, w))
    }

    /// The second code of the main advert (in its manufacturer data): the next circle after the primary's, so two circles are in the
    /// main advert per window. None when there are fewer than two circles.
    pub fn secondary(&self, now_secs: u64) -> Option<Code> {
        let (w, n) = (window(now_secs), self.list.len());
        (n > 1).then(|| code(&self.list[((w + 1) % n as u64) as usize].1, w))
    }

    /// The secret of the circle that one code (seen in an advert, or given in a greeting) belongs to, in the windows before, at and
    /// after `now_secs`. None when no circle has it.
    pub fn secret_for_code(&self, code_seen: &Code, now_secs: u64) -> Option<[u8; 32]> {
        let w = window(now_secs);
        self.list
            .iter()
            .find(|(_, secret)| [w.saturating_sub(1), w, w + 1].iter().any(|w| &code(secret, *w) == code_seen))
            .map(|(_, secret)| *secret)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const T: u64 = 1_800_000_000; // a time, in unix seconds
    const W: u64 = T / WINDOW_SECS;

    fn hex(b: &[u8]) -> String {
        data_encoding::HEXLOWER.encode(b)
    }

    /// Pinned values: a change to a label, an order or a width shows up here.
    #[test]
    fn known_answers() {
        let secret = group_circle_secret(&[1; 32]);
        let c = code(&secret, W);
        let all = [
            hex(&secret),
            hex(&c),
            hex(&circle_uuid_prefix()),
            hex(&circle_uuid(c)),
            hex(&wifi_group_id(&secret, day(T))),
            hex(&proof(&secret, &[2; NONCE_LEN], &[3; NONCE_LEN], 1)),
        ];
        // Secret, code, uuid prefix, uuid, wifi group id, proof.
        let want = [
            "956ea0ca531ab2deca2224dedb7e4b6f9ff615b3bb5a7a5618ff55209d7c17ff",
            "5625771d",
            "38ae43dc91143c2765db951f",
            "38ae43dc91143c2765db951f5625771d",
            "928e5705b335cfa895268d0fea27d2cd",
            "6e87f15fc3e5477e98187396b8b7590eeb681b87723cb97a34114faed37f8fdc",
        ];
        assert_eq!(all.to_vec(), want.to_vec());
    }

    #[test]
    fn windows_within_one_match_and_two_do_not() {
        let secret = group_circle_secret(&[1; 32]);
        let circles = Circles::new([(1u8, secret)]);
        let now = W * WINDOW_SECS + 100;
        for w in [W - 1, W, W + 1] {
            assert_eq!(circles.matches(&[code(&secret, w)], now), Some(1), "window {w}");
            assert!(circles.expected(now).contains(&code(&secret, w)));
        }
        for w in [W - 2, W + 2] {
            assert_eq!(circles.matches(&[code(&secret, w)], now), None, "window {w}");
            assert!(!circles.expected(now).contains(&code(&secret, w)));
        }
        assert_eq!(window(now), W);
    }

    #[test]
    fn a_new_epoch_key_no_longer_matches() {
        let (old, new) = (group_circle_secret(&[1; 32]), group_circle_secret(&[2; 32]));
        assert_ne!(old, new);
        assert_ne!(code(&old, W), code(&new, W));
        assert_ne!(wifi_group_id(&old, 5), wifi_group_id(&new, 5));
        // A device holding the new key refuses the removed member's old-epoch code.
        let circles = Circles::new([(1u8, new)]);
        assert_eq!(circles.matches(&[code(&old, W)], W * WINDOW_SECS), None);
        assert_eq!(circles.matches(&[code(&new, W)], W * WINDOW_SECS), Some(1));
    }

    #[test]
    fn peer_secret_is_symmetric_and_private_to_the_pair() {
        let (a, b, c) = (SecretKey::from_bytes(&[7; 32]), SecretKey::from_bytes(&[9; 32]), SecretKey::from_bytes(&[11; 32]));
        let ab = peer_circle_secret(&a, &b.public()).unwrap();
        let ba = peer_circle_secret(&b, &a.public()).unwrap();
        assert_eq!(ab, ba);
        assert_ne!(ab, peer_circle_secret(&a, &c.public()).unwrap());
        assert_ne!(ab, peer_circle_secret(&c, &b.public()).unwrap());
        // A third device that knows only the two public keys cannot compute it.
        assert_ne!(ab, peer_circle_secret(&c, &a.public()).unwrap());
    }

    #[test]
    fn many_circles_rotate_and_are_all_covered() {
        let circles = Circles::new((0u8..9).map(|i| (i, group_circle_secret(&[i; 32]))));
        let now = |w: u64| w * WINDOW_SECS;
        let mut seen: HashSet<Code> = HashSet::new();
        for w in [W, W + 1] {
            let a = circles.advertised(now(w));
            assert!(a.len() <= MAX_ADVERTISED);
            // Each code is a real circle's code for that window.
            for c in &a {
                assert!(circles.matches(&[*c], now(w)).is_some());
            }
            seen.extend(a.iter().copied());
        }
        // Compare as circles: every one of the 9 is matched by what the two windows advertised.
        let seen: Vec<Code> = seen.into_iter().collect();
        for i in 0u8..9 {
            let s = group_circle_secret(&[i; 32]);
            assert!(seen.contains(&code(&s, W)) || seen.contains(&code(&s, W + 1)), "circle {i}");
        }
        assert_ne!(circles.advertised(now(W)), circles.advertised(now(W + 1)));
        // The primary code takes the circles in turn.
        let primaries: HashSet<Code> = (0..9).map(|k| circles.primary(now(W + k)).unwrap()).collect();
        assert!(primaries.len() > 1);
        let mut covered = HashSet::new();
        for k in 0..9 {
            covered.insert(circles.matches(&[circles.primary(now(W + k)).unwrap()], now(W + k)).unwrap());
        }
        assert_eq!(covered.len(), 9);
    }

    #[test]
    fn few_circles_are_all_advertised() {
        let circles = Circles::new((0u8..3).map(|i| (i, group_circle_secret(&[i; 32]))));
        assert_eq!(circles.advertised(T).len(), 3);
        assert!(Circles::<u8>::new([]).primary(T).is_none());
        assert!(Circles::<u8>::new([]).advertised(T).is_empty());
    }

    #[test]
    fn secondary_secret_lookup_and_identity() {
        let circles = Circles::new((0u8..3).map(|i| (i, group_circle_secret(&[i; 32]))));
        let now = W * WINDOW_SECS;
        let (p, s) = (circles.primary(now).unwrap(), circles.secondary(now).unwrap());
        assert_ne!(p, s);
        assert!(Circles::new([(1u8, group_circle_secret(&[1; 32]))]).secondary(now).is_none());
        // The secret a code belongs to is found in the windows around now, and a stranger's code finds none.
        let secret = group_circle_secret(&[1; 32]);
        assert_eq!(circles.secret_for_code(&code(&secret, W + 1), now), Some(secret));
        assert_eq!(circles.secret_for_code(&code(&secret, W + 2), now), None);
        assert_eq!(circles.secret_for_code(&code(&group_circle_secret(&[9; 32]), W), now), None);
        // A circle UUID gives its code back; another UUID gives none.
        assert_eq!(circle_uuid_code(&circle_uuid(p)), Some(p));
        assert_eq!(circle_uuid_code(&[7; 16]), None);
        // The rotating identity changes with the window and is not the same for two devices.
        assert_ne!(rotating_identity(&[1; 32], W), rotating_identity(&[1; 32], W + 1));
        assert_ne!(rotating_identity(&[1; 32], W), rotating_identity(&[2; 32], W));
        assert_eq!(rotating_identity(&[1; 32], W), rotating_identity(&[1; 32], W));
        // The identity pad differs by circle, by nonce and by the sending role, and is the same on both ends.
        let (na, nb) = ([2u8; NONCE_LEN], [3u8; NONCE_LEN]);
        assert_eq!(id_pad(&secret, &na, &nb, 1), id_pad(&secret, &na, &nb, 1));
        assert_ne!(id_pad(&secret, &na, &nb, 1), id_pad(&secret, &na, &nb, 2));
        assert_ne!(id_pad(&secret, &na, &nb, 1), id_pad(&secret, &nb, &na, 1));
        assert_ne!(id_pad(&secret, &na, &nb, 1), id_pad(&group_circle_secret(&[9; 32]), &na, &nb, 1));
    }

    #[test]
    fn proof_accepts_the_right_one_only() {
        let secret = group_circle_secret(&[1; 32]);
        let (na, nb) = ([2u8; NONCE_LEN], [3u8; NONCE_LEN]);
        let p = proof(&secret, &na, &nb, 1);
        assert!(verify_proof(&secret, &na, &nb, 1, &p));
        let mut other = na;
        other[0] ^= 1;
        assert!(!verify_proof(&secret, &other, &nb, 1, &p));
        assert!(!verify_proof(&secret, &na, &nb, 2, &p));
        assert!(!verify_proof(&group_circle_secret(&[2; 32]), &na, &nb, 1, &p));
    }

    #[test]
    fn the_nearby_uuid_is_fixed_and_is_not_a_circle_uuid() {
        let want = blake3::hash(b"cache nearby uuid v1");
        assert_eq!(&nearby_uuid()[..], &want.as_bytes()[..16]);
        // A scanner never reads it as a circle UUID (its first 12 bytes are not the circle prefix).
        assert_eq!(circle_uuid_code(&nearby_uuid()), None);
    }
}
