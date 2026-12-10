//! Routes kept between runs: B (a relay) learns C, stops and starts again with C silent; it still answers a new device's path request
//! for C from the routes it kept. Every saved row is seeded; one whose connection is not up is held in the file (never lost) until it
//! expires or the node learns a newer route, a damaged file never stops the start, and without a route directory nothing is written.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::Result;
use cache_rns::route_store::{CacheRouteStore, RouteFilter};
use cache_rns::{destination_for, Asker, BoxFut, Config, EntryPoint, Handler, Iface, RnsNode};
use personal_rns::interfaces::{InterfaceId, InterfaceKind, InterfaceMode};
use personal_rns::persistence::{
    read_routing_table_snapshot, routing_table_snapshot_len, write_routing_table_snapshot, write_timebase_snapshot, PersistedStore, SnapshotRegion,
    TIMEBASE_SNAPSHOT_LEN,
};
use prns_core::engine::InstantMillis;
use prns_core::routing::announce::defaults::route_expiry_millis;
use prns_core::routing::announce::{AnnounceId, ANNOUNCE_ID_WIRE_LEN};
use prns_core::routing::PersistedRouteRow;
use cache_store::keys::SecretKey;

struct Quiet;

impl Handler for Quiet {
    fn request(&self, _asker: Asker, path: &str, _body: Vec<u8>) -> BoxFut<Result<Vec<u8>>> {
        let path = path.to_string();
        Box::pin(async move { Ok(path.into_bytes()) })
    }
    fn notify(&self, _from: cache_store::keys::PublicKey, _body: Vec<u8>) {}
}

fn free_port() -> u16 {
    std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port()
}

fn cfg(device: &SecretKey, interfaces: Vec<Iface>, route_dir: Option<PathBuf>) -> Config {
    Config {
        device: device.clone(),
        interfaces,
        peers: Vec::new(),
        wifi_group: None,
        paths: vec!["/cache/index".into()],
        open_paths: vec![],
        max_bytes: 1024 * 1024,
        blobs: None,
        pair_local_tcp: false,
        members: Vec::new(),
        transport: true,
        entry_mode_roaming: false,
        ingress_control: true,
        route_dir,
        route_bluetooth: false,
    }
}

async fn start(c: Config) -> Arc<RnsNode> {
    Arc::new(RnsNode::start(c, Arc::new(Quiet)).await.unwrap())
}

fn entry(port: u16, on: bool) -> EntryPoint {
    EntryPoint { id: "c-entry".into(), host: "127.0.0.1".into(), port, network_name: None, passphrase: None, on }
}

/// Waits until nothing accepts connections on `port` (a stopped node's listener is closed on its own thread, a moment later).
async fn wait_closed(port: u16) {
    let end = Instant::now() + Duration::from_secs(10);
    while tokio::net::TcpStream::connect(("127.0.0.1", port)).await.is_ok() {
        assert!(Instant::now() < end, "the stopped node's listener closes within 10 s");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

/// C listens; B (kept routes in `dir`) listens and reaches C through an entry point; B learns C's route. Returns B, C's key and port.
async fn b_learns_c(dir: &Path) -> (Arc<RnsNode>, Arc<RnsNode>, SecretKey, u16) {
    let (kb, kc) = (SecretKey::generate(), SecretKey::generate());
    let pc = free_port();
    let c = start(cfg(&kc, vec![Iface::TcpListen(format!("127.0.0.1:{pc}"))], None)).await;
    let b = start(cfg(
        &kb,
        vec![Iface::TcpListen("127.0.0.1:0".into()), Iface::Entry(entry(pc, true))],
        Some(dir.to_path_buf()),
    ))
    .await;
    let dest_c = destination_for(&kc).unwrap();
    let end = Instant::now() + Duration::from_secs(40);
    while !b.find_path_dest(dest_c, Duration::from_secs(3)).await {
        assert!(Instant::now() < end, "B learns C's route within 40 s");
        let _ = (b.announce().await, c.announce().await);
        tokio::time::sleep(Duration::from_millis(300)).await;
    }
    (b, c, kc, pc)
}

/// A new device A that only knows B's listener asks for a path to C.
async fn a_asks_for_c(b: &RnsNode, kc: &SecretKey, wait: Duration) -> bool {
    let ka = SecretKey::generate();
    let a = start(cfg(&ka, vec![Iface::TcpConnect(b.tcp_listen_addresses()[0].to_string())], None)).await;
    let found = a.find_path_dest(destination_for(kc).unwrap(), wait).await;
    a.stop();
    found
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn b_restarts_with_c_silent_and_still_answers_a_path_request_for_c() {
    let dir = tempfile::tempdir().unwrap();
    let (b, c, kc, pc) = b_learns_c(dir.path()).await;
    b.flush_routes().await.unwrap();
    b.stop();
    c.stop();
    wait_closed(pc).await;

    // B again, with the same entry point and C gone silent.
    let kb2 = SecretKey::generate();
    let b2 = start(cfg(&kb2, vec![Iface::TcpListen("127.0.0.1:0".into()), Iface::Entry(entry(pc, true))], Some(dir.path().to_path_buf()))).await;
    let report = b2.route_restore();
    assert!(report.restored >= 1, "routes are restored: {report:?}");
    assert!(a_asks_for_c(&b2, &kc, Duration::from_secs(15)).await, "B answers A's path request for C from the routes it kept");
    b2.stop();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_stop_writes_the_routes_too() {
    let dir = tempfile::tempdir().unwrap();
    let (b, c, _kc, pc) = b_learns_c(dir.path()).await;
    assert!(!dir.path().join("routing_table").exists(), "nothing was written yet");
    b.stop();
    let end = Instant::now() + Duration::from_secs(10);
    while !dir.path().join("routing_table").exists() {
        assert!(Instant::now() < end, "the routes are written when the node stops");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    c.stop();
    wait_closed(pc).await;
    let b2 = start(cfg(&SecretKey::generate(), vec![Iface::Entry(entry(pc, true))], Some(dir.path().to_path_buf()))).await;
    assert!(b2.route_restore().restored >= 1, "what stop wrote is restored: {:?}", b2.route_restore());
    b2.stop();
}

/// The routes file `dir` holds, as bytes.
fn saved_file(dir: &Path) -> Vec<u8> {
    std::fs::read(dir.join("routing_table")).expect("the routing table file exists")
}

fn dests_in(dir: &Path) -> Vec<prns_core::wire::DestinationHash> {
    match std::fs::read(dir.join("routing_table")) {
        Ok(b) => read_routing_table_snapshot(&b).map(|r| r.filter_map(|r| r.ok()).map(|r| r.destination).collect()).unwrap_or_default(),
        Err(_) => Vec::new(),
    }
}

fn rows_in(dir: &Path) -> usize {
    match std::fs::read(dir.join("routing_table")) {
        Ok(b) => read_routing_table_snapshot(&b).map(|r| r.count()).unwrap_or(0),
        Err(_) => 0,
    }
}

fn last_use(row: &PersistedRouteRow<'_>) -> u64 {
    row.entry.learned_at.0.max(row.entry.last_route_activity_at.0)
}

fn load_all(store: &CacheRouteStore) -> usize {
    let len = store.stored_len(SnapshotRegion::RoutingTable).unwrap().expect("a routing table is stored");
    let mut buf = vec![0u8; len];
    let bytes = store.load(SnapshotRegion::RoutingTable, &mut buf).unwrap().unwrap();
    read_routing_table_snapshot(bytes).unwrap().count()
}

fn timebase(at: u64) -> Vec<u8> {
    let mut out = [0u8; TIMEBASE_SNAPSHOT_LEN];
    let n = write_timebase_snapshot(InstantMillis(at), &mut out).unwrap();
    out[..n].to_vec()
}

fn snapshot_of(rows: &[PersistedRouteRow<'_>]) -> Vec<u8> {
    let mut out = vec![0u8; routing_table_snapshot_len(rows.iter().cloned())];
    let n = write_routing_table_snapshot(rows.iter().cloned(), &mut out).unwrap();
    out.truncate(n);
    out
}

/// A routes file with one real row (B's route to C, signed), copied into a fresh directory, and the row's last use.
async fn one_real_row() -> (tempfile::TempDir, u64, u64, usize) {
    let dir = tempfile::tempdir().unwrap();
    let (b, c, _kc, pc) = b_learns_c(dir.path()).await;
    b.flush_routes().await.unwrap();
    b.stop();
    c.stop();
    wait_closed(pc).await;
    // The stopped node writes once more (its stop write) into the same directory: wait until it has run down.
    assert!(b.wait_stopped(Duration::from_secs(5)).await, "the node ran down");
    let bytes = saved_file(dir.path());
    let rows: Vec<_> = read_routing_table_snapshot(&bytes).unwrap().map(|r| r.unwrap()).collect();
    assert!(!rows.is_empty(), "B kept a row");
    let (first, last) = (rows.iter().map(last_use).min().unwrap(), rows.iter().map(last_use).max().unwrap());
    let n = rows.len();
    (dir, first, last, n)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_route_over_an_entry_that_is_off_is_seeded_and_counted_held() {
    let dir = tempfile::tempdir().unwrap();
    let (b, c, _kc, pc) = b_learns_c(dir.path()).await;
    b.flush_routes().await.unwrap();
    b.stop();
    c.stop();
    wait_closed(pc).await;

    // The same entry, switched off. Every saved row is seeded all the same (Prns keeps it warm for its grace) and counted as
    // waiting for its connection.
    let b2 = start(cfg(&SecretKey::generate(), vec![Iface::TcpListen("127.0.0.1:0".into()), Iface::Entry(entry(pc, false))], Some(dir.path().to_path_buf()))).await;
    let report = b2.route_restore();
    assert!(report.restored >= 1, "the route is restored although its entry is off: {report:?}");
    assert!(report.held_tcp >= 1, "the row is counted as held for its TCP entry: {report:?}");
    assert_eq!(report.expired, 0, "{report:?}");
    assert!(report.line().starts_with(&format!("routes: {} restored, {} held (tcp", report.restored, report.held())), "{}", report.line());
    b2.stop();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_entry_turned_on_within_the_grace_keeps_its_route_live() {
    let dir = tempfile::tempdir().unwrap();
    let (b, c, kc, pc) = b_learns_c(dir.path()).await;
    b.flush_routes().await.unwrap();
    b.stop();
    c.stop();
    wait_closed(pc).await;

    let b2 = start(cfg(&SecretKey::generate(), vec![Iface::TcpListen("127.0.0.1:0".into())], Some(dir.path().to_path_buf()))).await;
    assert!(b2.route_restore().restored >= 1, "{:?}", b2.route_restore());
    // The entry is turned on during the run: its connection comes up under the same id, so the seeded route is live over it.
    b2.set_entry_points(&[entry(pc, true)]);
    tokio::time::sleep(Duration::from_secs(2)).await;
    b2.flush_routes().await.unwrap();
    assert!(rows_in(dir.path()) >= 1, "the route is still in the file");
    assert!(a_asks_for_c(&b2, &kc, Duration::from_secs(15)).await, "a path to C works");
    b2.stop();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_route_whose_connection_never_comes_up_is_held_through_flushes_and_restarts_and_restored_when_it_is_up() {
    let dir = tempfile::tempdir().unwrap();
    let (b, c, kc, pc) = b_learns_c(dir.path()).await;
    b.flush_routes().await.unwrap();
    b.stop();
    c.stop();
    wait_closed(pc).await;
    let saved = dests_in(dir.path());
    assert!(!saved.is_empty());
    let all_kept = |dir: &Path| {
        let now = dests_in(dir);
        saved.iter().all(|d| now.contains(d))
    };

    // B again with its entry on (C is silent), then the entry is switched off: Prns drops the route from the live table, so the live
    // table has none, like a route whose connection did not come back within the grace.
    let b2 = start(cfg(&SecretKey::generate(), vec![Iface::TcpListen("127.0.0.1:0".into()), Iface::Entry(entry(pc, true))], Some(dir.path().to_path_buf()))).await;
    b2.set_entry_points(&[entry(pc, false)]);
    assert!(!a_asks_for_c(&b2, &kc, Duration::from_secs(6)).await, "the live table no longer has a route to C");
    b2.flush_routes().await.unwrap();
    b2.flush_routes().await.unwrap();
    assert!(all_kept(dir.path()), "the saved route survives flushes of a live table that lacks it");
    b2.stop();
    assert!(b2.wait_stopped(Duration::from_secs(5)).await);
    assert!(all_kept(dir.path()), "and the write at stop");

    // Another start with the entry still off, and a flush: still kept.
    let b3 = start(cfg(&SecretKey::generate(), vec![Iface::TcpListen("127.0.0.1:0".into())], Some(dir.path().to_path_buf()))).await;
    b3.flush_routes().await.unwrap();
    b3.stop();
    assert!(b3.wait_stopped(Duration::from_secs(5)).await);
    assert!(all_kept(dir.path()), "kept across another restart");

    // The connection is up at the next start: restored, live, and a path to C works.
    let b4 = start(cfg(&SecretKey::generate(), vec![Iface::TcpListen("127.0.0.1:0".into()), Iface::Entry(entry(pc, true))], Some(dir.path().to_path_buf()))).await;
    let report = b4.route_restore();
    assert!(report.restored >= 1 && report.held() == 0, "restored with its connection attached: {report:?}");
    assert!(a_asks_for_c(&b4, &kc, Duration::from_secs(15)).await, "a path to C works");
    b4.stop();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_held_route_past_its_lifetime_is_gone_from_the_file_and_not_restored() {
    let (dir, _first, last, n) = one_real_row().await;
    let week = route_expiry_millis(InterfaceMode::Full);

    // At start, long after: the row is left out and counted expired; the next write drops it from the file.
    let store = CacheRouteStore::new(dir.path(), RouteFilter::default(), last + week + 1);
    assert_eq!(load_all(&store), 0, "an expired row is not handed to Prns");
    assert_eq!(store.load_counts().expired as usize, n);
    let mut store = store;
    store.store(SnapshotRegion::Timebase, &timebase(last + week + 2)).unwrap();
    store.store(SnapshotRegion::RoutingTable, &snapshot_of(&[])).unwrap();
    assert_eq!(rows_in(dir.path()), 0, "the expired row is removed from storage");

    // The row expires while the node runs (not yet at start): held until its lifetime ends, then dropped at the write after.
    let (dir, first, last, n) = one_real_row().await;
    let mut store = CacheRouteStore::new(dir.path(), RouteFilter::default(), first + 1);
    assert_eq!(load_all(&store), n);
    store.store(SnapshotRegion::Timebase, &timebase(first + week - 1_000)).unwrap();
    store.store(SnapshotRegion::RoutingTable, &snapshot_of(&[])).unwrap();
    assert_eq!(rows_in(dir.path()), n, "held while it has not expired");
    store.store(SnapshotRegion::Timebase, &timebase(last + week)).unwrap();
    store.store(SnapshotRegion::RoutingTable, &snapshot_of(&[])).unwrap();
    assert_eq!(rows_in(dir.path()), 0, "gone once it has expired");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_held_route_is_never_restored_over_a_newer_route_for_the_same_destination() {
    let (dir, first, _last, n) = one_real_row().await;
    let bytes = saved_file(dir.path());
    let saved: Vec<_> = read_routing_table_snapshot(&bytes).unwrap().map(|r| r.unwrap()).collect();
    let mut newer = saved[0].clone();
    newer.announce_id = AnnounceId::from_wire([0x7a; ANNOUNCE_ID_WIRE_LEN]);
    newer.entry.hops = newer.entry.hops.saturating_add(1);

    let mut store = CacheRouteStore::new(dir.path(), RouteFilter::default(), first + 1);
    assert_eq!(load_all(&store), n);
    // The same route live: one row, nothing doubled.
    store.store(SnapshotRegion::RoutingTable, &snapshot_of(&saved)).unwrap();
    assert_eq!(rows_in(dir.path()), n);
    // A newer route for that destination is live: it is written, the saved one is not added next to it...
    store.store(SnapshotRegion::RoutingTable, &snapshot_of(std::slice::from_ref(&newer))).unwrap();
    let after = saved_file(dir.path());
    let rows: Vec<_> = read_routing_table_snapshot(&after).unwrap().map(|r| r.unwrap()).collect();
    assert_eq!(rows.len(), n);
    assert_eq!(rows[0].announce_id, newer.announce_id, "the newer route is the one kept");
    // ...and when that route goes, the older one does not come back.
    store.store(SnapshotRegion::RoutingTable, &snapshot_of(&[])).unwrap();
    assert_eq!(rows_in(dir.path()), n - 1, "the superseded saved row never returns");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn bluetooth_rows_are_counted_held_and_kept_until_bluetooth_attaches() {
    // Bluetooth is never attached when the node opens, so its saved rows are always held, whatever the setting.
    let (dir, first, _last, _n) = one_real_row().await;
    let n = 1;
    let bytes = saved_file(dir.path());
    let mut row = read_routing_table_snapshot(&bytes).unwrap().next().unwrap().unwrap();
    row.entry.receiving_interface = InterfaceId::from_channel_tag(InterfaceKind::BluetoothPeer, b"peer-a");
    std::fs::write(dir.path().join("routing_table"), snapshot_of(std::slice::from_ref(&row))).unwrap();

    let mut store = CacheRouteStore::new(dir.path(), RouteFilter::default(), first + 1);
    assert_eq!(load_all(&store), n, "the Bluetooth row is handed to Prns to seed");
    assert_eq!(store.load_counts().held_bluetooth, 1);
    // Bluetooth does not attach in time: the live table lacks it, and the file keeps it.
    store.store(SnapshotRegion::Timebase, &timebase(first + 600_000)).unwrap();
    store.store(SnapshotRegion::RoutingTable, &snapshot_of(&[])).unwrap();
    assert_eq!(rows_in(dir.path()), n, "kept while Bluetooth is not attached");
    // A restart with Bluetooth attached in time seeds it again.
    let again = CacheRouteStore::new(dir.path(), RouteFilter::default(), first + 700_000);
    assert_eq!(load_all(&again), n, "seeded again at the next start");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_damaged_file_costs_its_routes_but_never_the_start() {
    let dir = tempfile::tempdir().unwrap();
    let (b, c, _kc, pc) = b_learns_c(dir.path()).await;
    b.flush_routes().await.unwrap();
    b.stop();
    c.stop();
    wait_closed(pc).await;
    for name in ["routing_table", "known_destinations", "tunnels", "timebase"] {
        let p = dir.path().join(name);
        if p.exists() {
            let mut bytes = std::fs::read(&p).unwrap();
            let mid = bytes.len() / 2;
            bytes[mid] ^= 0xff;
            let last = bytes.len() - 1;
            bytes[last] ^= 0xff;
            std::fs::write(&p, bytes).unwrap();
        }
    }
    std::fs::write(dir.path().join("tunnels"), b"not a snapshot at all").unwrap();
    let b2 = RnsNode::start(cfg(&SecretKey::generate(), vec![Iface::Entry(entry(pc, true))], Some(dir.path().to_path_buf())), Arc::new(Quiet)).await;
    let b2 = b2.expect("the node starts with damaged route files");
    assert_eq!(b2.route_restore().restored, 0, "a damaged routing table restores nothing: {:?}", b2.route_restore());
    b2.flush_routes().await.unwrap();
    b2.stop();

    // A directory that is not one costs the routes too, not the start.
    let file = dir.path().join("routing_table");
    let b3 = RnsNode::start(cfg(&SecretKey::generate(), vec![], Some(file)), Arc::new(Quiet)).await.expect("the node starts without a usable route directory");
    b3.flush_routes().await.ok();
    b3.stop();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn without_a_route_directory_nothing_is_written() {
    let here = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let listing = |d: &Path| {
        let mut v: Vec<_> = std::fs::read_dir(d).unwrap().map(|e| e.unwrap().file_name()).collect();
        v.sort();
        v
    };
    let (before_here, scratch) = (listing(&here), tempfile::tempdir().unwrap());
    let (kb, kc) = (SecretKey::generate(), SecretKey::generate());
    let pc = free_port();
    let c = start(cfg(&kc, vec![Iface::TcpListen(format!("127.0.0.1:{pc}"))], None)).await;
    let b = start(cfg(&kb, vec![Iface::TcpConnect(format!("127.0.0.1:{pc}"))], None)).await;
    let dest_c = destination_for(&kc).unwrap();
    let end = Instant::now() + Duration::from_secs(40);
    while !b.find_path_dest(dest_c, Duration::from_secs(3)).await {
        assert!(Instant::now() < end, "B learns C's route within 40 s");
        let _ = (b.announce().await, c.announce().await);
        tokio::time::sleep(Duration::from_millis(300)).await;
    }
    b.flush_routes().await.expect("flushing without a route directory is a no-op");
    assert_eq!(b.route_restore(), Default::default());
    b.stop();
    c.stop();
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert!(listing(scratch.path()).is_empty(), "nothing in the scratch directory");
    assert_eq!(listing(&here), before_here, "nothing next to the crate either");
}

/// Two writers on one directory in one process (a node replaced while the old one still writes its stop write) share Prns's staging
/// file name, so one can find it renamed away. Both writers still succeed: the write is tried again.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn two_writers_overlapping_on_one_directory_both_succeed() {
    let dir = tempfile::tempdir().unwrap();
    let snapshot = snapshot_of(&[]);
    let writer = |dir: PathBuf, snapshot: Vec<u8>| {
        std::thread::spawn(move || {
            let mut store = CacheRouteStore::new(dir, RouteFilter::default(), 0);
            let mut failed = 0;
            for _ in 0..300 {
                if store.store(SnapshotRegion::RoutingTable, &snapshot).is_err() {
                    failed += 1;
                }
            }
            failed
        })
    };
    let (a, b) = (writer(dir.path().to_path_buf(), snapshot.clone()), writer(dir.path().to_path_buf(), snapshot));
    assert_eq!((a.join().unwrap(), b.join().unwrap()), (0, 0), "no write failed");
    assert_eq!(rows_in(dir.path()), 0);
}

/// A node replaced on the same directory: the engine waits for the old node's stop write before it starts the new one, and the
/// wait says when the old one has run down.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_stopped_node_reports_when_it_has_run_down() {
    let dir = tempfile::tempdir().unwrap();
    let b = start(cfg(&SecretKey::generate(), vec![Iface::TcpListen("127.0.0.1:0".into())], Some(dir.path().to_path_buf()))).await;
    assert!(!b.wait_stopped(Duration::from_millis(100)).await, "a running node has not stopped");
    b.stop();
    assert!(b.wait_stopped(Duration::from_secs(5)).await, "a stopped node runs down within 5 s");
    assert!(dir.path().join("timebase").exists(), "its stop write is done by then");
}
