use super::*;
use std::sync::atomic::AtomicBool;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

#[cfg(any(target_os = "android", target_os = "ios", feature = "bluetooth"))]
#[test]
fn bluetooth_status_recovers_a_poisoned_session_lock() {
    let client = MultiTransport::new(SecretKey::generate().public().to_string(), []);
    let panic = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let _state = client.bluetooth.lock().unwrap();
        panic!("poison the Bluetooth lock");
    }));
    assert!(panic.is_err());
    assert!(client.bluetooth.is_poisoned());
    let status = client.bluetooth_status().unwrap();
    assert!(status.supported);
    assert!(status.handle.is_none());
}

#[cfg(any(target_os = "android", target_os = "ios", feature = "bluetooth"))]
#[test]
fn terminal_adapter_or_daemon_loss_retires_one_session_on_next_start() {
    use std::sync::atomic::AtomicUsize;

    struct Session {
        handle: u64,
        terminal_reason: Option<&'static str>,
        retirements: Arc<AtomicUsize>,
    }
    impl Drop for Session {
        fn drop(&mut self) { self.retirements.fetch_add(1, Ordering::SeqCst); }
    }

    for reason in ["Bluetooth adapter removed", "org.bluez left the system bus"] {
        let retirements = Arc::new(AtomicUsize::new(0));
        let mut slot = Some(Session {
            handle: 1,
            terminal_reason: None,
            retirements: retirements.clone(),
        });
        let start = |slot: &mut Option<Session>| reuse_or_open_session(
            slot,
            |s| s.terminal_reason.is_some(),
            |s| s.handle,
            || Ok(Session { handle: 2, terminal_reason: None, retirements: retirements.clone() }),
        ).unwrap();
        assert_eq!(start(&mut slot), 1);
        slot.as_mut().unwrap().terminal_reason = Some(reason);
        assert_eq!(start(&mut slot), 2);
        assert_eq!(start(&mut slot), 2);
        assert_eq!(retirements.load(Ordering::SeqCst), 1);
    }
}

#[derive(Default)]
struct Answer {
    offered_hash: Option<String>,
}
impl Serve for Answer {
    fn pair_short(self: Arc<Self>, _: Vec<u8>) -> BoxFut<'static, Vec<u8>> { panic!("unexpected pairing") }
    fn answer(self: Arc<Self>, _: String, _: Ask) -> BoxFut<'static, Vec<u8>> {
        Box::pin(async { b"answer".to_vec() })
    }
    fn answer_delta(self: Arc<Self>, _: String, _: Delta, _: Vec<u8>) -> BoxFut<'static, Vec<u8>> {
        panic!("unexpected delta")
    }
    fn asked(&self, _: &str) {}
    fn blob_access(&self, _: &str, hash: &str, _: Speed) -> blobs::Access {
        if self.offered_hash.as_deref() == Some(hash) {
            blobs::Access::Offered
        } else {
            blobs::Access::Missing
        }
    }
    fn nearby_linked(&self, _: &str, _: &str, _: &str, _: &str) { panic!("unexpected pairing") }
}

async fn transport(_dir: &std::path::Path, key: &SecretKey) -> Arc<MultiTransport> {
    MultiTransport::new(key.public().to_string(), [])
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

/// Losing IP detaches the Wi-Fi supervisor from the running node, which takes a moment to show in the inventory.
async fn wifi_gone(node: &Arc<RnsNode>) {
    tokio::time::timeout(Duration::from_secs(5), async {
        while !node.test_wifi_auto_ids().is_empty() { tokio::time::sleep(Duration::from_millis(10)).await; }
    }).await.expect("the Wi-Fi supervisor is detached when IP is denied");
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
        client.start_rns(key, &store, Arc::new(Answer::default()), vec![Iface::WifiAuto], false).await.unwrap();
        if !start_denied {
            assert_eq!(wifi_ids(&client.node().unwrap()).await.len(), 1);
            client.set_ip_allowed(false).await.unwrap();
        }
        let local = client.node().unwrap();
        wifi_gone(&local).await;
        #[cfg(all(any(target_os = "android", target_os = "ios", feature = "bluetooth"), not(all(target_os = "linux", feature = "linux-bluetooth"))))]
        let bluetooth = client.bluetooth_start().unwrap();

        client.set_ip_allowed(true).await.unwrap();
        assert!(Arc::ptr_eq(&local, &client.node().unwrap()), "IP restoration must retain the healthy node");
        let attached = wifi_ids(&local).await;
        assert_eq!(attached.len(), 1);
        for _ in 0..3 { client.set_ip_allowed(true).await.unwrap(); }
        assert_eq!(local.test_wifi_auto_ids(), attached, "repeated enable must not create another supervisor");
        #[cfg(all(any(target_os = "android", target_os = "ios", feature = "bluetooth"), not(all(target_os = "linux", feature = "linux-bluetooth"))))]
        assert_eq!(client.bluetooth_handle(), Some(bluetooth), "live Wi-Fi attach must retain the Bluetooth session");

        // A second deny detaches Wi-Fi from the same node again (no restart), and the next enable restores it once more.
        client.set_ip_allowed(false).await.unwrap();
        let next = client.node().unwrap();
        assert!(Arc::ptr_eq(&local, &next), "losing IP does not start the node again");
        wifi_gone(&next).await;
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
    client.start_rns(key, &store, Arc::new(Answer::default()), vec![], false).await.unwrap();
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
    client.start_rns(key, &store, Arc::new(Answer::default()), vec![Iface::WifiAuto], false).await.unwrap();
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
    let kept = client.node().expect("the IP-free node answers once IP is detached");
    assert!(Arc::ptr_eq(&old, &kept), "losing IP does not start the node again");
    wifi_gone(&kept).await;
    client.shutdown().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn denial_rechecks_an_ip_node_published_while_it_waited_for_launch() {
    let dir = tempfile::tempdir().unwrap();
    let key = SecretKey::generate();
    let client = transport(dir.path(), &key).await;
    let store = Store::open(&dir.path().join("store"), Default::default()).unwrap();
    client.start_rns(key, &store, Arc::new(Answer::default()), vec![Iface::WifiAuto], false).await.unwrap();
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
    let local = client.node().expect("the late-published node has its IP interfaces detached");
    assert!(Arc::ptr_eq(&old, &local), "losing IP does not start the node again");
    wifi_gone(&local).await;
    client.shutdown().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn queued_denial_cannot_resurrect_a_node_removed_by_shutdown() {
    let dir = tempfile::tempdir().unwrap();
    let key = SecretKey::generate();
    let client = transport(dir.path(), &key).await;
    let store = Store::open(&dir.path().join("store"), Default::default()).unwrap();
    client.start_rns(key, &store, Arc::new(Answer::default()), vec![Iface::WifiAuto], false).await.unwrap();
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
    {
        let settings = client.start_args.lock().unwrap();
        let args = settings.as_ref().expect("retained configuration exists in this regression");
        assert!(args.serve.is_none(), "the stopped transport no longer owns a serving callback");
    }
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
        pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
    }, Arc::new(Serving { serve: Arc::new(Answer::default()) })).await.unwrap());
    let relay = relay(server.0.tcp_listen_addresses()[0]).await;
    let client = transport(dir.path(), &ka).await;
    let store = Store::open(&dir.path().join("store"), Default::default()).unwrap();
    client.start_rns(ka, &store, Arc::new(Answer::default()), vec![Iface::TcpConnect(relay.address.to_string())], false).await.unwrap();
    let peer = kb.public();
    let peer_text = peer.to_string();
    client.allow(&peer_text);
    let destination = server.0.destination();
    assert!(client.learn_rns(&peer_text, &cache_rns::dest_hex(&destination), &hex(&cache_rns::vouch_destination(&kb, &destination))));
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
        .expect("RNS and refresh fit the shared 10 s budget");
    assert!(matches!(result, crate::transport::RouteProbe::Unknown), "a silent response does not prove peer failure: {result:?}");
    assert!(node.link_id_to(&peer).is_none());
    relay.silent.store(false, Ordering::SeqCst);
    assert_eq!(node.request(&peer, PATH_ENTRIES, b"", Duration::from_secs(5)).await.unwrap(), b"answer");
    assert_ne!(node.link_id_to(&peer).unwrap(), old, "later work authenticates a fresh link");
    client.shutdown().await;
}


struct F6BlobGate {calls:std::sync::atomic::AtomicU64,entered:tokio::sync::Notify,released:(Mutex<bool>,std::sync::Condvar)}
impl F6BlobGate {fn release(&self){*self.released.0.lock().unwrap()=true;self.released.1.notify_all();}}
impl Handler for F6BlobGate {
    fn request(&self,asker:Asker,_:&str,_:Vec<u8>)->RnsFut<Result<Vec<u8>>>{assert!(matches!(asker,Asker::Linked(_)));Box::pin(async{Ok(b"answer".to_vec())})}
    fn notify(&self,_:PublicKey,_:Vec<u8>){}
    fn blobs_ready(&self)->bool{
        let call=self.calls.fetch_add(1,Ordering::SeqCst)+1;
        println!("F6 provider native blob admission {call}");
        if call==2 {self.entered.notify_one();let gate=self.released.0.lock().unwrap();drop(self.released.1.wait_while(gate,|released|!*released).unwrap());}
        true
    }
}
struct F6Peer {node:RnsNode,gate:Arc<F6BlobGate>}
impl Drop for F6Peer {fn drop(&mut self){self.gate.release();self.node.stop();}}
fn f6_real_same_reticulum_case(force_test_epoch:bool,replace_link:bool)->bool{
    let rt=tokio::runtime::Builder::new_multi_thread().worker_threads(4).enable_all().build().unwrap();
    let source_dir=tempfile::tempdir().unwrap();let client_dir=tempfile::tempdir().unwrap();
    let data=vec![0x6f;1024*1024];let source=Store::open(source_dir.path(),Default::default()).unwrap();let hash=source.add_bytes(&data).unwrap().hash;
    let ka=SecretKey::generate();let kb=SecretKey::generate();let peer=kb.public();let peer_text=peer.to_string();
    let gate=Arc::new(F6BlobGate{calls:0.into(),entered:tokio::sync::Notify::new(),released:(Mutex::new(false),std::sync::Condvar::new())});
    let (server,relay,client)=rt.block_on(async{
        let server=F6Peer{node:RnsNode::start(RnsConfig{device:kb.clone(),interfaces:vec![Iface::TcpListen("127.0.0.1:0".into())],peers:vec![(ka.public(),Some(cache_rns::destination_for(&ka).unwrap()))],wifi_group:None,paths:vec![PATH_ENTRIES.into()],open_paths:vec![],max_bytes:MAX_INDEX as u64,blobs:Some(source.clone()),pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false},gate.clone()).await.unwrap(),gate:gate.clone()};
        let relay=relay(server.node.tcp_listen_addresses()[0]).await;let client=transport(client_dir.path(),&ka).await;(server,relay,client)
    });
    let (_engine_dir,e)=crate::route_health_tests::reproduction_engine_with_transport(client.clone());
    rt.block_on(async{
        client.start_rns(ka.clone(),e.inner.store.raw(),Arc::new(Answer::default()),vec![Iface::TcpConnect(relay.address.to_string())],false).await.unwrap();
        client.allow(&peer_text);let dest=server.node.destination();assert!(client.learn_rns(&peer_text,&cache_rns::dest_hex(&dest),&hex(&cache_rns::vouch_destination(&kb,&dest))));
        client.set_probe_every(Duration::from_secs(3600));
        let node=client.node().unwrap();tokio::time::timeout(Duration::from_secs(10),async{while !node.reachable(&peer){server.node.announce().await.unwrap();tokio::time::sleep(Duration::from_millis(25)).await;}}).await.unwrap();
        let reply=client.ask(&peer_text,Ask::Entries,&AtomicU32::new(0)).await.unwrap();assert_eq!(reply.0,b"answer");assert_eq!(client.last_via.lock().unwrap().1.get(&peer_text),Some(&Net::Reticulum));
        node.speeds().note_probe(&peer,400);server.node.speeds().note_probe(&ka.public(),400);
    });
    crate::add_peer(&e.inner,&peer_text,"F6 fixture",false);
    let entry:crate::Entry=serde_json::from_value(json!({"hash":hash.to_hex().to_string(),"size":data.len(),"ver":{"at":1,"by":peer_text}})).unwrap();
    let remote:crate::RemoteIndex=serde_json::from_value(json!({"name":"F6 fixture","shares":[{"id":"f6","name":"f6","index":{"files":{"payload":entry.clone()}}}]})).unwrap();
    e.inner.run.lock().unwrap().peers.entry(peer_text.clone()).or_default().index=Some(remote);
    let node=client.node().unwrap();let old=node.link_id_to(&peer).unwrap();
    // Keep an actual authenticated L1 proposal in flight across L2's later acceptance.
    let delayed_l1=e.rt.block_on(client.probe_route(&peer_text));assert!(matches!(delayed_l1,crate::transport::RouteProbe::Authenticated{file_changed:true,..}));
    let delayed_ticket=e.inner.contact_ticket(&peer_text);
    let folder = e.inner.dir.join("files");
    std::fs::create_dir(&folder).unwrap();
    let destination = folder.join("payload");
    let completed_by_original_deadline=e.rt.block_on(async{
        let _round = e.inner.round.lock().await;
        e.inner.upsert_share("f6", "f6".into(), folder).unwrap();
        let share = e.inner.saved.lock().unwrap().shares[0].clone();
        e.inner.network.store(true, Ordering::Relaxed);
        // Isolate handoff from unrelated periodic probing; the explicit probe below is production MultiTransport code.
        *e.inner.route_task.lock().unwrap()=Some(e.rt.spawn(std::future::pending()));
        let inner=e.inner.clone();let source_peer=peer_text.clone();let entry=entry.clone();let mut work=tokio::spawn(async move{inner.fetch(&share,"payload",entry,false,&source_peer).await});
        tokio::time::timeout(Duration::from_secs(10),gate.entered.notified()).await.expect("second real blob window admitted");
        for _ in 0..100 {if e.inner.run.lock().unwrap().transfer.as_ref().is_some_and(|t|t.done>=16*1024){break;}tokio::time::sleep(Duration::from_millis(5)).await;}
        assert_eq!(e.inner.run.lock().unwrap().transfer.as_ref().unwrap().done,16*1024);
        let retained=cache_store::ChunkRanges::from(cache_store::ChunkNum(0)..cache_store::ChunkNum(16));assert!(matches!(e.inner.store.raw().status(&hash).unwrap(),cache_store::Status::Partial{have,..} if have.is_superset(&retained)));
        if !replace_link {
            let ticket=e.inner.contact_ticket(&peer_text);let epoch=e.inner.run.lock().unwrap().peers[&peer_text].file_epoch.clone();
            let probe=client.probe_route(&peer_text).await;
            assert!(matches!(probe,crate::transport::RouteProbe::Authenticated{file_changed:false,..}),"a healthy probe on L1 must not replace its pending window: {probe:?}");
            e.inner.apply_probe(&peer_text,&ticket,probe);
            assert!(Arc::ptr_eq(&epoch,&e.inner.run.lock().unwrap().peers[&peer_text].file_epoch));
            tokio::time::sleep(Duration::from_millis(200)).await;
            assert_eq!(gate.calls.load(Ordering::SeqCst),2,"no replacement request while the same healthy L1 window is pending");
            assert_eq!(e.inner.run.lock().unwrap().transfer.as_ref().unwrap().done,16*1024);
            gate.release();assert!(tokio::time::timeout(Duration::from_secs(10),&mut work).await.unwrap().unwrap().unwrap());
            assert_eq!(std::fs::read(&destination).unwrap(),data);
            assert_eq!(node.link_id_to(&peer),Some(old));
            e.inner.network.store(false,Ordering::Relaxed);if let Some(task)=e.inner.route_task.lock().unwrap().take(){task.abort();}
            return true;
        }
        let fault=tokio::time::Instant::now();relay.silent.store(true,Ordering::SeqCst);
        assert!(node.contact_receipt(&peer,Duration::from_secs(1)).await.is_err());assert!(node.link_id_to(&peer).is_none());
        relay.silent.store(false,Ordering::SeqCst);
        assert_eq!(node.request(&peer,PATH_ENTRIES,b"",Duration::from_secs(5)).await.unwrap(),b"answer");let new=node.link_id_to(&peer).unwrap();assert_ne!(old,new);
        let ticket=e.inner.contact_ticket(&peer_text);let epoch=e.inner.run.lock().unwrap().peers[&peer_text].file_epoch.clone();
        let probe=client.probe_route(&peer_text).await;assert!(matches!(probe,crate::transport::RouteProbe::Authenticated{..}));
        println!("F6 newly authenticated L2 old={old:?} new={new:?} probe={probe:?} elapsed_ms={}",fault.elapsed().as_millis());
        e.inner.apply_probe(&peer_text,&ticket,probe);
        let changed=!Arc::ptr_eq(&epoch,&e.inner.run.lock().unwrap().peers[&peer_text].file_epoch);
        println!("F6 production file_epoch_changed={changed} forced_positive={force_test_epoch}");
        assert!(changed,"new authenticated L2 must replace the old file owner");
        let accepted=e.inner.run.lock().unwrap().peers[&peer_text].file_epoch.clone();
        e.inner.apply_probe(&peer_text,&delayed_ticket,delayed_l1);
        assert!(Arc::ptr_eq(&accepted,&e.inner.run.lock().unwrap().peers[&peer_text].file_epoch),"late L1 contact cannot rewind L2's accepted file owner");
        if force_test_epoch {e.inner.run.lock().unwrap().peers.get_mut(&peer_text).unwrap().file_epoch=Arc::new(());}
        let progressed=tokio::time::timeout_at(fault+Duration::from_secs(30),async{
            loop {
                if work.is_finished(){break;}
                if e.inner.run.lock().unwrap().transfer.as_ref().is_some_and(|t|t.done>16*1024){break;}
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        }).await.is_ok();
        let progress=e.inner.run.lock().unwrap().transfer.as_ref().map(|t|t.done).unwrap_or(data.len() as u64);
        println!("F6 original_fault_elapsed_ms={} new_verified_bytes_by_deadline={progress} positive_control={force_test_epoch}",fault.elapsed().as_millis());
        gate.release();let completed=tokio::time::timeout(Duration::from_secs(10),&mut work).await.unwrap().unwrap().unwrap();assert!(completed,"production publication completed");assert!(e.inner.store.is_complete(hash).await);assert_eq!(std::fs::read(&destination).unwrap(),data);
        assert_eq!(node.link_id_to(&peer),Some(new),"late L1 completion must not replace authenticated L2");
        let current=node.cached_contact_owner(&peer).unwrap();assert!(client.rns_files.lock().unwrap().get(&peer_text).and_then(|file|file.owner.as_ref()).is_some_and(|owner|Arc::ptr_eq(owner,&current)),"a late L1 verified reply must not roll back the accepted file attachment");
        println!("F6 final destination {} bytes hash={} retained_first16KiB=true lateL1_fenced=true",data.len(),hash.to_hex());
        e.inner.network.store(false,Ordering::Relaxed);if let Some(task)=e.inner.route_task.lock().unwrap().take(){task.abort();}progressed
    });
    gate.release();e.close();drop(server);rt.shutdown_timeout(Duration::from_secs(2));completed_by_original_deadline
}
#[test]
fn f6_same_reticulum_replacement_resumes_actual_pending_file_within_original_30s(){assert!(f6_real_same_reticulum_case(false,true),"authenticated same-Reticulum L2 must advance the active file while L1 remains pending");}
#[test]
fn f6_forced_epoch_positive_control_keeps_chunks_and_late_old_result_fenced(){assert!(f6_real_same_reticulum_case(true,true));}

#[test]
fn f6_healthy_same_link_probe_preserves_actual_pending_file_window(){assert!(f6_real_same_reticulum_case(false,false));}

/// A metadata-only authenticated contact must not invent a file-owner replacement or
/// cancel the shared metadata affinity epoch when there is no file to hand off.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn same_reticulum_contact_without_a_file_preserves_metadata_epoch() {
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
        pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
    }, Arc::new(Serving { serve: Arc::new(Answer::default()) })).await.unwrap());
    let relay = relay(server.0.tcp_listen_addresses()[0]).await;
    let client = transport(dir.path(), &ka).await;
    let store = Store::open(&dir.path().join("store"), Default::default()).unwrap();
    client.start_rns(ka, &store, Arc::new(Answer::default()), vec![Iface::TcpConnect(relay.address.to_string())], false).await.unwrap();
    let peer = kb.public();
    let peer_text = peer.to_string();
    client.allow(&peer_text);
    let destination = server.0.destination();
    assert!(client.learn_rns(&peer_text, &cache_rns::dest_hex(&destination), &hex(&cache_rns::vouch_destination(&kb, &destination))));
    let node = client.node().unwrap();
    node.speeds().set_probe_every(Duration::from_secs(3600));
    tokio::time::timeout(Duration::from_secs(10), async {
        while !node.reachable(&peer) {
            server.0.announce().await.unwrap();
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }).await.unwrap();
    assert_eq!(client.ask(&peer_text, Ask::Entries, &AtomicU32::new(0)).await.unwrap().0, b"answer");
    assert_eq!(client.last_via.lock().unwrap().1.get(&peer_text),Some(&Net::Reticulum));
    assert!(!client.rns_files.lock().unwrap().contains_key(&peer_text));
    let epoch=client.last_via.lock().unwrap().0.clone();
    let probe=client.probe_route(&peer_text).await;
    assert!(probe.succeeded(),"actual signed contact succeeded: {probe:?}");
    let accepted=client.accept_probe(&peer_text,&probe);
    let same=Arc::ptr_eq(&epoch,&client.last_via.lock().unwrap().0);
    println!("METADATA_ONLY accepted={accepted} same_epoch={same} probe={probe:?}");
    client.shutdown().await;
    assert!(!accepted && same,"same-link metadata contact cannot manufacture a file handoff");
}


async fn completed_or_dropped_file_claim(drop_pending:bool) {
    use n0_future::StreamExt;
    let a=tempfile::tempdir().unwrap();let b=tempfile::tempdir().unwrap();let ka=SecretKey::generate();let kb=SecretKey::generate();
    let client=transport(a.path(),&ka).await;let server=transport(b.path(),&kb).await;
    let destination=Store::open(&a.path().join("store"),Default::default()).unwrap();let source=Store::open(&b.path().join("store"),Default::default()).unwrap();
    let data=vec![0x43;1024*1024];let hash=source.add_bytes(&data).unwrap().hash;let peer=kb.public().to_string();let other=ka.public().to_string();
    client.allow(&peer);server.allow(&other);
    let offered = Answer { offered_hash: Some(hash.to_string()) };
    server.start_rns(kb.clone(),&source,Arc::new(offered),vec![Iface::TcpListen("127.0.0.1:0".into())],false).await.unwrap();
    let relay=relay(server.node().unwrap().tcp_listen_addresses()[0]).await;
    client.start_rns(ka.clone(),&destination,Arc::new(Answer::default()),vec![Iface::TcpConnect(relay.address.to_string())],false).await.unwrap();
    for (node,who,key) in [(&client,&peer,&kb),(&server,&other,&ka)] {
        let dest=cache_rns::destination_for(key).unwrap();assert!(node.learn_rns(who,&cache_rns::dest_hex(&dest),&hex(&cache_rns::vouch_destination(key,&dest))));
    }
    client.set_probe_every(Duration::from_secs(3600));let node=client.node().unwrap();
    tokio::time::timeout(Duration::from_secs(10),async {while !node.reachable(&kb.public()) {server.node().unwrap().announce().await.unwrap();tokio::time::sleep(Duration::from_millis(25)).await;}}).await.unwrap();
    assert_eq!(client.ask(&peer,Ask::Entries,&AtomicU32::new(0)).await.unwrap().0,b"answer");
    if drop_pending {relay.silent.store(true,Ordering::SeqCst);}
    let mut fetch=RnsFetch::start(node.clone(),destination.clone(),hash,vec![kb.public()],client.rns_files.clone());
    if drop_pending {
        tokio::time::timeout(Duration::from_secs(2),async {while !client.rns_files.lock().unwrap().contains_key(&peer) {tokio::task::yield_now().await;}}).await.unwrap();
        assert!(!fetch.task.is_finished(),"the actual provider future remains pending on the silent relay");
        assert_eq!(client.rns_files.lock().unwrap()[&peer].active.strong_count(),1,"map and reply callback own no extra strong claim");
        let task=fetch.task.abort_handle();drop(fetch);
        tokio::time::timeout(Duration::from_secs(2),async {while !task.is_finished() {tokio::task::yield_now().await;}}).await.unwrap();
        relay.silent.store(false,Ordering::SeqCst);
    } else {
        tokio::time::timeout(Duration::from_secs(10),async {while let Some(event)=fetch.next().await {assert!(!matches!(event,FetchEvent::Failed(_)|FetchEvent::Waiting(_)|FetchEvent::OverCap(_)),"real file completed: {event:?}");}}).await.unwrap();
        drop(fetch);
        let output=a.path().join("verified-payload");destination.export(&hash,&output,cache_store::ExportMode::Copy).unwrap();
        let received=std::fs::read(&output).unwrap();assert_eq!(received,data);assert_eq!(blake3::hash(&received).as_bytes(),hash.as_bytes());
    }
    assert!(client.rns_files.lock().unwrap().get(&peer).is_some_and(|claim|claim.owner.is_some()&&claim.active.strong_count()==0),"historical attachment remains observable but no active provider owns it");
    node.relink_own(&kb.public());assert!(node.measure(&kb.public(),Duration::from_secs(5)).await.is_ok());
    let epoch=client.last_via.lock().unwrap().0.clone();let probe=client.probe_route(&peer).await;
    assert!(probe.succeeded(),"authenticated replacement contact is still useful");
    assert!(!client.accept_probe(&peer,&probe),"completed or dropped claim cannot manufacture an active-file handoff");
    assert!(Arc::ptr_eq(&epoch,&client.last_via.lock().unwrap().0),"historical claim must not rotate metadata/retry affinity");
    client.shutdown().await;server.shutdown().await;
}

#[tokio::test(flavor="multi_thread",worker_threads=4)]
async fn completed_file_claim_does_not_promote_historical_attachment(){completed_or_dropped_file_claim(false).await;}
#[tokio::test(flavor="multi_thread",worker_threads=4)]
async fn dropped_file_claim_does_not_promote_historical_attachment(){completed_or_dropped_file_claim(true).await;}
