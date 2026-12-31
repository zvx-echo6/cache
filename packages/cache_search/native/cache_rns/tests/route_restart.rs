//! Routes kept between runs: B learns C, stops and starts again with C silent; it still holds the route to C that it kept, for its own
//! traffic. (Group-only links, step 4: B is a TCP hub, which never relays for others, so a new device's path request for C is no longer
//! answered from B's routes: that part of the old test now asserts the opposite.) Only routes over interfaces that attach at launch
//! come back, a damaged file never stops the start, and without a route directory nothing is written.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::Result;
use cache_rns::{destination_for, Asker, BoxFut, Config, EntryPoint, Handler, Iface, RnsNode};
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
    assert!(b2.route_via(destination_for(&kc).unwrap()).await.is_some(), "B holds the route to C that it kept, for its own traffic");
    assert!(!a_asks_for_c(&b2, &kc, Duration::from_secs(8)).await, "B is a hub: it does not answer A's path request for C from its routes");
    b2.stop();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_stop_writes_the_routes_too() {
    let dir = tempfile::tempdir().unwrap();
    let (b, c, _kc, pc) = b_learns_c(dir.path()).await;
    assert!(!dir.path().join("routing_table").exists(), "nothing was written yet");
    tokio::task::spawn_blocking(move || b.stop_and_join()).await.unwrap();
    assert!(dir.path().join("routing_table").exists(), "the routes are written before shutdown returns");
    c.stop();
    wait_closed(pc).await;
    let b2 = start(cfg(&SecretKey::generate(), vec![Iface::Entry(entry(pc, true))], Some(dir.path().to_path_buf()))).await;
    assert!(b2.route_restore().restored >= 1, "what stop wrote is restored: {:?}", b2.route_restore());
    b2.stop();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_route_over_an_entry_that_is_off_is_not_restored() {
    let dir = tempfile::tempdir().unwrap();
    let (b, c, kc, pc) = b_learns_c(dir.path()).await;
    b.flush_routes().await.unwrap();
    b.stop();
    c.stop();
    wait_closed(pc).await;

    // The same entry, switched off: its route is filtered out, so nobody gets an answer about C.
    let b2 = start(cfg(&SecretKey::generate(), vec![Iface::TcpListen("127.0.0.1:0".into()), Iface::Entry(entry(pc, false))], Some(dir.path().to_path_buf()))).await;
    let report = b2.route_restore();
    assert_eq!(report.restored, 0, "nothing is restored over an entry that is off: {report:?}");
    assert!(report.filtered >= 1, "the row was filtered out: {report:?}");
    assert!(!b2.find_path_dest(destination_for(&kc).unwrap(), Duration::from_secs(6)).await, "no route to C is kept, so B has none");
    b2.stop();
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
