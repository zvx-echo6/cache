//! B2: verified, resumable blob fetch over Reticulum between two real nodes, each with a real cache_store file store on disk.

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::Result;
use cache_rns::blobs::{fetch, WINDOW_CHUNKS};
use cache_rns::{destination_for, Asker, BoxFut, Config, Handler, Iface, RnsNode};
use cache_store::{ChunkNum, ChunkRanges, Hash, Options, Store};
use cache_store::keys::{PublicKey, SecretKey};

#[derive(Default)]
struct Nothing { served_ends: Mutex<Vec<u64>> }
impl Handler for Nothing {
    fn request(&self, _: Asker, _: &str, _: Vec<u8>) -> BoxFut<Result<Vec<u8>>> {
        Box::pin(async { Ok(Vec::new()) })
    }
    fn notify(&self, _: PublicKey, _: Vec<u8>) {}
    fn served(&self, _: PublicKey, _: Hash, end: u64) { self.served_ends.lock().unwrap().push(end); }
}

fn random(n: usize, seed: u64) -> Vec<u8> {
    // xorshift: incompressible enough that Prns ships it uncompressed, like real maps and ZIMs.
    let mut x = seed | 1;
    let mut v = Vec::with_capacity(n);
    while v.len() < n {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        v.extend_from_slice(&x.to_le_bytes());
    }
    v.truncate(n);
    v
}

struct Pair {
    a_store: Store,
    b_store: Store,
    b: RnsNode,
    a_key: PublicKey,
    a_handler: Arc<Nothing>,
    _a: RnsNode,
    _dirs: (tempfile::TempDir, tempfile::TempDir),
}

async fn pair() -> Pair {
    let (ka, kb) = (SecretKey::generate(), SecretKey::generate());
    let (da, db) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let a_store = Store::open(&da.path().join("store"), Options::default()).unwrap();
    let b_store = Store::open(&db.path().join("store"), Options::default()).unwrap();
    let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    let cfg = |k: &SecretKey, i: Iface, peer: &SecretKey, store: &Store| Config {
        device: k.clone(),
        interfaces: vec![i],
        peers: vec![(peer.public(), Some(destination_for(peer).unwrap()))],
        wifi_group: None,
        paths: vec![],
        open_paths: vec![],
        max_bytes: 64 * 1024 * 1024,
        blobs: Some(store.clone()),
        pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
    };
    let a_handler = Arc::new(Nothing::default());
    let a = RnsNode::start(cfg(&ka, Iface::TcpListen(format!("127.0.0.1:{port}")), &kb, &a_store), a_handler.clone())
        .await
        .unwrap();
    let b = RnsNode::start(cfg(&kb, Iface::TcpConnect(format!("127.0.0.1:{port}")), &ka, &b_store), Arc::new(Nothing::default()))
        .await
        .unwrap();
    let end = Instant::now() + Duration::from_secs(20);
    while !(b.reachable(&ka.public()) && a.reachable(&kb.public())) {
        assert!(Instant::now() < end, "the two devices hear each other within 20 s");
        let _ = a.announce().await;
        let _ = b.announce().await;
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    Pair { a_store, b_store, b, a_key: ka.public(), a_handler, _a: a, _dirs: (da, db) }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn fetch_verified_and_resume() {
    let p = pair().await;
    // Three windows: two whole, one part.
    let data = random(2 * 16 * 1024 * 1024 + 123_457, 7);
    let hash = p.a_store.add_bytes(&data).unwrap().hash;

    // Resume: B already holds window 0 (as if an earlier fetch had stopped after it).
    let w = ChunkRanges::from(ChunkNum(0)..ChunkNum(WINDOW_CHUNKS));
    let w0 = p.a_store.encode_ranges_to_vec(&hash, &w).unwrap();
    p.b_store.import_ranges(&hash, &w, &w0).unwrap();

    let mut seen = Vec::new();
    let f = fetch(&p.b, &p.a_key, &p.b_store, hash, Duration::from_secs(60), |f| seen.push(f.have)).await.unwrap();
    assert_eq!(f.size, data.len() as u64);
    assert_eq!(f.skipped, 1, "the window already held is not fetched again");
    // Count changed by the ramp (16-chunk recovery bootstrap, then 64 chunks doubling while no rate is measured, never the whole remainder).
    assert_eq!(f.windows, 10, "the bootstrap, the ramp (64 chunks doubling), the rest of the aligned window, and the tail");
    assert_eq!(seen.last().copied(), Some(data.len() as u64));
    let got = p.b_store.get_bytes(&hash).unwrap();
    assert!(got == data, "the fetched file is byte for byte the original");

    // Fetching again does nothing: it is complete.
    let f = fetch(&p.b, &p.a_key, &p.b_store, hash, Duration::from_secs(60), |_| {}).await.unwrap();
    assert_eq!((f.windows, f.have), (0, data.len() as u64));

    // A file the other device does not have is refused cleanly.
    let missing = Hash::new(b"not there");
    let r = fetch(&p.b, &p.a_key, &p.b_store, missing, Duration::from_secs(30), |_| {}).await;
    assert!(r.is_err());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn fetch_speed_256_mib() {
    let p = pair().await;
    let data = random(256 * 1024 * 1024, 11);
    let hash = p.a_store.add_bytes(&data).unwrap().hash;
    let t = Instant::now();
    let f = fetch(&p.b, &p.a_key, &p.b_store, hash, Duration::from_secs(120), |_| {}).await.unwrap();
    let secs = t.elapsed().as_secs_f64();
    assert_eq!(f.have, 256 * 1024 * 1024);
    println!("RESULT b2_fetch bytes={} windows={} secs={secs:.2} MBps={:.1}", f.size, f.windows, f.size as f64 / 1e6 / secs);
}

// The middle window is verified already, while the prefix and tail are missing.
// Record real authenticated provider request ends, twice per request (arrival/answer).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn sparse_resume_keeps_verified_window_out_of_requested_ranges() {
    let p = pair().await;
    let data = random(2 * 16 * 1024 * 1024 + 123_457, 71);
    let hash = p.a_store.add_bytes(&data).unwrap().hash;
    let middle = ChunkRanges::from(ChunkNum(WINDOW_CHUNKS)..ChunkNum(2 * WINDOW_CHUNKS));
    let encoded = p.a_store.encode_ranges_to_vec(&hash, &middle).unwrap();
    p.b_store.import_ranges(&hash, &middle, &encoded).unwrap();
    let f = fetch(&p.b, &p.a_key, &p.b_store, hash, Duration::from_secs(60), |_| {}).await.unwrap();
    let ends = p.a_handler.served_ends.lock().unwrap().clone();
    // List changed by the ramp: a 16-chunk bootstrap, then 64 chunks doubling, up to the aligned window boundary, then skip the middle and the tail.
    let expected: Vec<u64> = [16384u64, 147456, 409600, 933888, 1982464, 4079616, 8273920, 16662528, WINDOW_CHUNKS * 1024, 3 * WINDOW_CHUNKS * 1024]
        .into_iter().flat_map(|end| [end, end]).collect();
    assert_eq!(ends, expected, "bootstrap, remainder to the original boundary, skip the verified middle, then tail");
    assert_eq!((f.skipped, f.windows), (1, 10));
    let got = p.b_store.get_bytes(&hash).unwrap();
    assert_eq!(Hash::new(&got), hash);
    assert!(got == data, "all requested Bao ranges reconstruct the exact original bytes");
}

// A link whose rate is not measured yet ramps from 64 chunks (after a 16-chunk bootstrap) and doubles; it never asks for the whole remainder in one window.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn unknown_rate_ramps_from_64_chunks_and_never_asks_the_whole_remainder() {
    let p = pair().await;
    let data = random(4 * 1024 * 1024 + 321, 5);
    let hash = p.a_store.add_bytes(&data).unwrap().hash;
    let f = fetch(&p.b, &p.a_key, &p.b_store, hash, Duration::from_secs(60), |_| {}).await.unwrap();
    let mut ends = p.a_handler.served_ends.lock().unwrap().clone();
    ends.dedup();
    assert_eq!(&ends[..3], &[16 * 1024, 144 * 1024, 400 * 1024], "a 16-chunk bootstrap, then 128, then 256: the ramp starts at 64 and doubles with each window fetched");
    let lens: Vec<u64> = std::iter::once(ends[0]).chain(ends.windows(2).map(|w| w[1] - w[0])).collect();
    assert!(lens.windows(2).skip(1).take(5).all(|w| w[1] <= 2 * w[0]), "no window more than double the one before, while the rate is unknown: {lens:?}");
    assert!(f.windows > 3, "the old three-window plan (bootstrap, whole remainder, tail) is gone");
    assert_eq!(f.have, data.len() as u64);
    assert!(p.b_store.get_bytes(&hash).unwrap() == data);
}

// After the ramp a Fast link still reaches its 16 MiB class window, and a 20 MB file is not refused as too big or too slow: ramp-sized
// windows are not judged against the class floor and do not count toward the measured rate.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_fast_link_reaches_its_class_window_and_carries_a_20_mb_file() {
    let p = pair().await;
    let data = random(20 * 1000 * 1000, 9);
    let hash = p.a_store.add_bytes(&data).unwrap().hash;
    let f = fetch(&p.b, &p.a_key, &p.b_store, hash, Duration::from_secs(120), |_| {}).await.expect("not refused");
    assert_eq!(f.have, data.len() as u64);
    assert_eq!(p.b.speeds().ask_speed(&p.a_key), cache_rns::Speed::Fast);
    let mut ends = p.a_handler.served_ends.lock().unwrap().clone();
    ends.dedup();
    assert!(ends.contains(&(WINDOW_CHUNKS * 1024)), "a window ended on the 16 MiB class boundary: {ends:?}");
    assert!(p.b_store.get_bytes(&hash).unwrap() == data);
}

/// An empty file is fetched end to end like any other: it completes at once, with the route, reply time and owner of the one reply
/// that carried it set (the zero-byte path used to skip them).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_empty_blob_completes_at_once_with_its_reply_fields_set() {
    let p = pair().await;
    let hash = p.a_store.add_bytes(&[]).unwrap().hash;
    let t = Instant::now();
    let f = fetch(&p.b, &p.a_key, &p.b_store, hash, Duration::from_secs(20), |_| {}).await.unwrap();
    let took = t.elapsed();
    println!("EMPTY BLOB fetched in {:.3} s", took.as_secs_f64());
    assert!(took < Duration::from_secs(2), "an empty blob completes in under 2 s, took {took:?}");
    assert_eq!((f.size, f.have), (0, 0));
    assert!(f.via.is_some(), "the route the reply came by is set");
    assert!(f.reply_at.is_some(), "the reply time is set");
    assert!(f.reply_wall_ms.is_some_and(|ms| ms > 0), "the reply wall time is set");
    assert!(f.reply_owner.is_some(), "the link owner is set");
    assert_eq!(p.b_store.get_bytes(&hash).unwrap().len(), 0);
}
