use super::*;
use std::sync::atomic::AtomicBool;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

struct Answer;
impl Serve for Answer {
    fn pair_hello(&self, _: &str, _: &[u8]) -> Vec<u8> { panic!("unexpected pairing") }
    fn pair_short(self: Arc<Self>, _: Vec<u8>) -> BoxFut<'static, Vec<u8>> { panic!("unexpected pairing") }
    fn answer(self: Arc<Self>, _: String, _: Ask) -> BoxFut<'static, Vec<u8>> {
        Box::pin(async { b"answer".to_vec() })
    }
    fn answer_delta(self: Arc<Self>, _: String, _: Delta, _: Vec<u8>) -> BoxFut<'static, Vec<u8>> {
        panic!("unexpected delta")
    }
    fn asked(&self, _: &str) {}
    fn nearby_linked(&self, _: &str, _: &str, _: &str, _: &str) { panic!("unexpected pairing") }
}

async fn transport(dir: &std::path::Path, key: &SecretKey) -> Arc<MultiTransport> {
    let bridge = crate::bridge::Bridge::new(dir.join("iroh-view"), Arc::default(), Arc::default());
    let iroh = IrohTransport::bind(
        iroh::Endpoint::builder(iroh::endpoint::presets::Minimal).secret_key(key.clone()),
        [], Arc::new(crate::GateState::default()), bridge,
    ).await.unwrap();
    MultiTransport::new(iroh, [])
}

async fn wifi_ids(node: &RnsNode) -> Vec<personal_rns::interfaces::InterfaceId> {
    tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            let ids = node.test_wifi_auto_ids();
            if !ids.is_empty() { break ids; }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }).await.expect("configured Wi-Fi supervisor is actually attached")
}

/// Exercises the same policy method the app calls, with actual PRNS interface inventory.
/// No multicast-capable NIC is required to prove that the supervisor is restored once.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn enabling_ip_restores_configured_wifi_on_the_same_bluetooth_node() {
    for start_denied in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let key = SecretKey::generate();
        let client = transport(dir.path(), &key).await;
        if start_denied { client.set_ip_allowed(false).await.unwrap(); }
        let store = Store::open(&dir.path().join("store"), Default::default()).unwrap();
        client.start_rns(key, &store, Arc::new(Answer), vec![Iface::WifiAuto], false).await.unwrap();
        if !start_denied {
            assert_eq!(wifi_ids(&client.node().unwrap()).await.len(), 1);
            client.set_ip_allowed(false).await.unwrap();
        }
        let local = client.node().unwrap();
        assert!(local.test_wifi_auto_ids().is_empty());
        #[cfg(any(target_os = "android", target_os = "ios", feature = "bluetooth"))]
        let bluetooth = client.bluetooth_start().unwrap();

        client.set_ip_allowed(true).await.unwrap();
        assert!(Arc::ptr_eq(&local, &client.node().unwrap()), "IP restoration must retain the healthy node");
        let attached = wifi_ids(&local).await;
        assert_eq!(attached.len(), 1);
        for _ in 0..3 { client.set_ip_allowed(true).await.unwrap(); }
        assert_eq!(local.test_wifi_auto_ids(), attached, "repeated enable must not create another supervisor");
        #[cfg(any(target_os = "android", target_os = "ios", feature = "bluetooth"))]
        assert_eq!(client.bluetooth_handle(), Some(bluetooth), "live Wi-Fi attach must retain the Bluetooth session");

        // A second deny retires this whole IP-capable node. Its retained Arc cannot attach
        // Wi-Fi after stop, and the next local-only node is eligible for another restoration.
        client.set_ip_allowed(false).await.unwrap();
        assert!(local.ensure_wifi_auto().is_err());
        let next = client.node().unwrap();
        assert!(!Arc::ptr_eq(&local, &next));
        assert!(next.test_wifi_auto_ids().is_empty());
        client.set_ip_allowed(true).await.unwrap();
        assert!(Arc::ptr_eq(&next, &client.node().unwrap()));
        assert_eq!(wifi_ids(&next).await.len(), 1);
        client.shutdown().await;
        assert!(next.ensure_wifi_auto().is_err());
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn enabling_ip_does_not_add_wifi_to_an_explicit_no_wifi_configuration() {
    let dir = tempfile::tempdir().unwrap();
    let key = SecretKey::generate();
    let client = transport(dir.path(), &key).await;
    client.set_ip_allowed(false).await.unwrap();
    let store = Store::open(&dir.path().join("store"), Default::default()).unwrap();
    client.start_rns(key, &store, Arc::new(Answer), vec![], false).await.unwrap();
    let node = client.node().unwrap();
    client.set_ip_allowed(true).await.unwrap();
    assert!(Arc::ptr_eq(&node, &client.node().unwrap()));
    assert!(node.test_wifi_auto_ids().is_empty());
    client.shutdown().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn denying_ip_fences_the_retained_node_before_a_busy_restart_gate_opens() {
    let dir = tempfile::tempdir().unwrap();
    let key = SecretKey::generate();
    let client = transport(dir.path(), &key).await;
    let store = Store::open(&dir.path().join("store"), Default::default()).unwrap();
    client.start_rns(key, &store, Arc::new(Answer), vec![Iface::WifiAuto], false).await.unwrap();
    let old = client.node().unwrap();
    let busy = client.restart_gate.lock().await;
    let mut deny = client.set_ip_allowed(false);
    tokio::select! {
        _ = async {
            while client.ip_allowed() { tokio::time::sleep(Duration::from_millis(10)).await; }
        } => {}
        result = &mut deny => panic!("restart gate did not hold denial cleanup: {result:?}"),
        _ = tokio::time::sleep(Duration::from_secs(2)) => panic!("denial waited for node restart before fencing IP"),
    }
    assert!(client.node().is_none(), "new work cannot reuse the retained IP-capable node");
    assert!(Arc::ptr_eq(&old, &client.rns.read().unwrap().as_ref().unwrap().node));
    drop(busy);
    deny.await.unwrap();
    assert!(!Arc::ptr_eq(&old, &client.node().unwrap()));
    client.shutdown().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn denial_rechecks_an_ip_node_published_while_it_waited_for_launch() {
    let dir = tempfile::tempdir().unwrap();
    let key = SecretKey::generate();
    let client = transport(dir.path(), &key).await;
    let store = Store::open(&dir.path().join("store"), Default::default()).unwrap();
    client.start_rns(key, &store, Arc::new(Answer), vec![Iface::WifiAuto], false).await.unwrap();
    let busy = client.restart_gate.lock().await;
    // Hold a real constructed IP node at launch's publication boundary. Denial initially
    // observes no published node, exactly as it can during asynchronous RnsNode::start.
    let prepared = client.rns.write().unwrap().take().unwrap();
    let old = prepared.node.clone();
    let mut deny = client.set_ip_allowed(false);
    tokio::select! {
        _ = async {
            while client.ip_allowed() { tokio::time::sleep(Duration::from_millis(10)).await; }
        } => {}
        result = &mut deny => panic!("denial returned before launch publication settled: {result:?}"),
        _ = tokio::time::sleep(Duration::from_secs(2)) => panic!("IP policy was not fenced"),
    }
    *client.rns.write().unwrap() = Some(prepared);
    assert!(client.node().is_none());
    drop(busy);
    deny.await.unwrap();
    assert!(old.ensure_wifi_auto().is_err(), "the late-published IP node must be stopped");
    let local = client.node().unwrap();
    assert!(!Arc::ptr_eq(&old, &local));
    assert!(local.test_wifi_auto_ids().is_empty());
    client.shutdown().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn queued_denial_cannot_resurrect_a_node_removed_by_shutdown() {
    use std::future::Future;
    let dir = tempfile::tempdir().unwrap();
    let key = SecretKey::generate();
    let client = transport(dir.path(), &key).await;
    let store = Store::open(&dir.path().join("store"), Default::default()).unwrap();
    client.start_rns(key, &store, Arc::new(Answer), vec![Iface::WifiAuto], false).await.unwrap();
    let busy = client.restart_gate.lock().await;
    let mut shutdown = client.shutdown();
    // Tokio's mutex queues shutdown first. Both public operations are then polled together.
    std::future::poll_fn(|cx| {
        assert!(shutdown.as_mut().poll(cx).is_pending());
        std::task::Poll::Ready(())
    }).await;
    let mut deny = client.set_ip_allowed(false);
    tokio::select! {
        _ = async {
            while client.ip_allowed() { tokio::time::sleep(Duration::from_millis(10)).await; }
        } => {}
        result = &mut deny => panic!("denial did not wait for the retained node: {result:?}"),
        _ = tokio::time::sleep(Duration::from_secs(2)) => panic!("IP policy was not fenced"),
    }
    drop(busy);
    let (_, denied) = tokio::time::timeout(Duration::from_secs(10), async {
        tokio::join!(shutdown, deny)
    }).await.unwrap();
    denied.unwrap();
    assert!(client.start_args.lock().unwrap().is_some(), "retained configuration exists in this regression");
    assert!(client.rns.read().unwrap().is_none(), "shutdown must not be undone by a queued policy operation");
    assert!(client.restart().await.is_err(), "a queued pairing-pool restart must also respect the stopped node");
}

struct Relay {
    address: std::net::SocketAddr,
    silent: Arc<AtomicBool>,
    task: tokio::task::JoinHandle<()>,
}
impl Drop for Relay {
    fn drop(&mut self) { self.task.abort(); }
}

async fn relay(to: std::net::SocketAddr) -> Relay {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let silent = Arc::new(AtomicBool::new(false));
    let flag = silent.clone();
    let task = tokio::spawn(async move {
        let (client, _) = listener.accept().await.unwrap();
        let server = tokio::net::TcpStream::connect(to).await.unwrap();
        let (cr, cw) = client.into_split();
        let (sr, sw) = server.into_split();
        tokio::join!(pipe(flag.clone(), cr, sw), pipe(flag, sr, cw));
    });
    Relay { address, silent, task }
}

async fn pipe(silent: Arc<AtomicBool>, mut read: tokio::net::tcp::OwnedReadHalf, mut write: tokio::net::tcp::OwnedWriteHalf) {
    let mut bytes = [0u8; 16384];
    while let Ok(n) = read.read(&mut bytes).await {
        if n == 0 { break; }
        if !silent.load(Ordering::SeqCst) && write.write_all(&bytes[..n]).await.is_err() { break; }
    }
}

struct Server(RnsNode);
impl Drop for Server {
    fn drop(&mut self) { self.0.stop(); }
}

/// Regression for the actual production wrapper: its old 10 s timeout cancelled a 12 s
/// hello before cleanup. Keep TCP connected, suppress packets, and inspect the cached owner
/// before PRNS's separate stale-link teardown can hide the missing application cleanup.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn production_health_wrapper_retires_a_silent_cached_link_before_its_total_deadline() {
    let dir = tempfile::tempdir().unwrap();
    let ka = SecretKey::generate();
    let kb = SecretKey::generate();
    let server = Server(RnsNode::start(RnsConfig {
        device: kb.clone(),
        interfaces: vec![Iface::TcpListen("127.0.0.1:0".into())],
        peers: vec![(ka.public(), Some(cache_rns::destination_for(&ka).unwrap()))],
        wifi_group: None,
        paths: vec![PATH_ENTRIES.into()],
        open_paths: vec![],
        max_bytes: MAX_INDEX as u64,
        blobs: None,
        pair_local_tcp: false,
    }, Arc::new(Serving { serve: Arc::new(Answer) })).await.unwrap());
    let relay = relay(server.0.tcp_listen_addresses()[0]).await;
    let client = transport(dir.path(), &ka).await;
    let store = Store::open(&dir.path().join("store"), Default::default()).unwrap();
    client.start_rns(ka, &store, Arc::new(Answer), vec![Iface::TcpConnect(relay.address.to_string())], false).await.unwrap();
    let peer = kb.public();
    let peer_text = peer.to_string();
    client.allow(&peer_text);
    let destination = server.0.destination();
    assert!(client.learn_rns(&peer_text, &cache_rns::dest_hex(&destination), &hex(&cache_rns::vouch_destination(&kb, &destination))));
    // Keep the unrelated iroh candidate deterministic; it has no endpoint in this fixture.
    client.learn_contact(&peer_text, false);
    let node = client.node().unwrap();
    node.speeds().set_probe_every(Duration::from_secs(3600));
    tokio::time::timeout(Duration::from_secs(10), async {
        while !node.reachable(&peer) {
            server.0.announce().await.unwrap();
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }).await.unwrap();
    assert_eq!(node.request(&peer, PATH_ENTRIES, b"", Duration::from_secs(5)).await.unwrap(), b"answer");
    let old = node.link_id_to(&peer).unwrap();
    relay.silent.store(true, Ordering::SeqCst);
    let started = tokio::time::Instant::now();
    let mut probe = client.probe_route(&peer_text);
    tokio::select! {
        _ = async {
            while node.link_id_to(&peer).is_some() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        } => {}
        result = &mut probe => panic!("probe ended before the failed cached owner retired: {result:?}"),
        _ = tokio::time::sleep_until(started + Duration::from_secs(7)) => panic!("cached hello cleanup was preempted by an outer timeout"),
    }
    let result = tokio::time::timeout_at(started + Duration::from_secs(11), probe).await
        .expect("RNS, refresh, and iroh fit the shared 10 s budget");
    assert!(matches!(result, crate::transport::RouteProbe::Unknown), "a silent response does not prove peer failure: {result:?}");
    assert!(node.link_id_to(&peer).is_none());
    relay.silent.store(false, Ordering::SeqCst);
    assert_eq!(node.request(&peer, PATH_ENTRIES, b"", Duration::from_secs(5)).await.unwrap(), b"answer");
    assert_ne!(node.link_id_to(&peer).unwrap(), old, "later work authenticates a fresh link");
    client.shutdown().await;
}
