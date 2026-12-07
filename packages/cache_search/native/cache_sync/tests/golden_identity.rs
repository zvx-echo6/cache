//! Golden values for the device identity: what a 32-byte seed in `identity.key` becomes. Recorded against iroh's key types
//! (2026-12-06) before they were replaced, and kept as the proof that the replacement changes nothing a device has already
//! published: the public key, the device id text, the parse round trip, an Ed25519 signature and the Reticulum identity derived
//! from the key. The expected values are literals and must never be edited to make a change pass.
#![cfg(any(target_os = "linux", target_os = "android"))]

use cache_sync::identity::{load_or_create, KEY_FILE};
use cache_store::keys::{PublicKey, SecretKey, Signature};

const MESSAGE: &[u8] = b"cache golden identity v1";

fn seeds() -> Vec<[u8; 32]> {
    let mut counting = [0u8; 32];
    for (i, b) in counting.iter_mut().enumerate() {
        *b = i as u8;
    }
    vec![[0u8; 32], counting, [0xAB; 32], [0xFF; 32]]
}

fn hex(b: &[u8]) -> String {
    data_encoding::HEXLOWER.encode(b)
}

/// seed -> (public key hex, device id text, signature hex over MESSAGE, Reticulum identity secret hex)
const GOLDEN: &[(&str, &str, &str, &str)] = &[
    ("3b6a27bcceb6a42d62a3a8d02a6f0d73653215771de243a63ac048a18b59da29", "3b6a27bcceb6a42d62a3a8d02a6f0d73653215771de243a63ac048a18b59da29", "b06cf37a95fa95bab49cbc4a5314bbdbad4760202ea1da1875194b6169646747f2e1bb1f4c86714b6214c434d94b23db36c78baca404125aa92bd456f7549d07", "3c4dd8ea7d34b8d14008fcf7f5e9776b32b882aa83b56d0f28e0c1b09c50ef71cf00266aae06fcf4bae4bfe355aa2b461baef9c2c96824cafa50b00932cac2bc"),
    ("03a107bff3ce10be1d70dd18e74bc09967e4d6309ba50d5f1ddc8664125531b8", "03a107bff3ce10be1d70dd18e74bc09967e4d6309ba50d5f1ddc8664125531b8", "9e344d996ee2e75b5d07d82181ce114cae538d15d9707b67a9939f9f43265a83ad1a550025fdc7a3057618c01deb9d4a89a0d1d9c655434d9ce3b77c56aa2102", "5a080ba19d9b579c1c69ae6c6a01f51bd7cac9260a068429629d1ce9b59258820e93e5ec1b947e9cd7108d77614f8315666811b37cc09cea8c4cc5f067f91bce"),
    ("248acbdbaf9e050196de704bea2d68770e519150d103b587dae2d9cad53dd930", "248acbdbaf9e050196de704bea2d68770e519150d103b587dae2d9cad53dd930", "56bc4bca8dabf63ded68c53a0b141893455fc56fd0df8746e2cc363a5ba7e29bb775847e900b21959e475e5d547adf849e670ddb36fc962fa4691fbba136550a", "d2bce9513d2f867b37912e63182c239da323325e94bcd5ce816c99f40eae587df74da7de379ebf063f7e269916677f457086c30d6b6cba026ef891e751c72abd"),
    ("76a1592044a6e4f511265bca73a604d90b0529d1df602be30a19a9257660d1f5", "76a1592044a6e4f511265bca73a604d90b0529d1df602be30a19a9257660d1f5", "d66fdd5329809b1243fbf552206a5ada3b9ca78e2ef048d68cae3861de54e0cdde43b28cf0c99337a94d8edf1392d9c358fad6b0cbabd54588965c2d4cc23c00", "ea98a7c12057215777dbaba745da6581b100be1262ab79f54995c949c3431ee6151963b00ccfcfb920fc4ffcc5bf08a07b7e3fcb1f3e932dcd31a248cc8b274b"),
];

#[test]
fn seeds_keep_their_public_key_id_signature_and_reticulum_identity() {
    let print = std::env::var("GOLDEN_PRINT").is_ok();
    for (n, seed) in seeds().iter().enumerate() {
        let key = SecretKey::from_bytes(seed);
        let public = key.public();
        let id = public.to_string();
        let sig = key.sign(MESSAGE);
        let rns = cache_rns::identity_secret_for(&key);
        let row = (hex(public.as_bytes()), id.clone(), hex(&sig.to_bytes()), hex(&rns));
        if print {
            println!("GOLDEN (\"{}\", \"{}\", \"{}\", \"{}\"),", row.0, row.1, row.2, row.3);
            continue;
        }
        let g = GOLDEN[n];
        assert_eq!(row.0, g.0, "public key bytes, seed {n}");
        assert_eq!(row.1, g.1, "device id text, seed {n}");
        assert_eq!(row.2, g.2, "signature, seed {n}");
        assert_eq!(row.3, g.3, "Reticulum identity secret, seed {n}");
        assert_eq!(id, g.0, "the id text is the public key in lower-case hex");
        assert_eq!(id.parse::<PublicKey>().unwrap(), public, "parse round trip, seed {n}");
        assert_eq!(id.parse::<PublicKey>().unwrap().to_string(), g.1, "re-prints unchanged, seed {n}");
        assert_eq!(public.verify(MESSAGE, &Signature::from_bytes(&sig.to_bytes())).is_ok(), true, "signature verifies, seed {n}");
        assert!(public.verify(b"another message", &sig).is_err(), "and only for its message, seed {n}");
        // The same seed through the file identity.rs reads.
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join(KEY_FILE), seed).unwrap();
        let (loaded, loaded_id) = load_or_create(dir.path()).unwrap();
        assert_eq!(loaded.to_bytes(), *seed, "the file's key is the seed, seed {n}");
        assert_eq!(loaded_id, g.1, "the id identity.rs reports, seed {n}");
        assert_eq!(std::fs::read(dir.path().join(KEY_FILE)).unwrap(), seed.to_vec(), "the file is left as it was, seed {n}");
    }
}

/// Device ids as they were published: they parse (hex, or base32 as iroh also read it) and print as lower-case hex.
#[test]
fn published_device_ids_parse_and_print_unchanged() {
    for seed in seeds() {
        let id = SecretKey::from_bytes(&seed).public().to_string();
        let parsed: PublicKey = id.parse().unwrap();
        assert_eq!(parsed.to_string(), id);
        let upper = data_encoding::BASE32_NOPAD.encode(parsed.as_bytes());
        assert_eq!(upper.parse::<PublicKey>().unwrap().to_string(), id, "base32 text reads as the same key");
    }
    assert!("not a device id".parse::<PublicKey>().is_err());
    assert!("".parse::<PublicKey>().is_err());
}
