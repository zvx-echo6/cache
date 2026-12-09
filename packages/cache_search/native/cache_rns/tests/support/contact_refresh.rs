use super::*;
use std::sync::atomic::Ordering;

struct Answer {
    entered: tokio::sync::Notify,
    release: Arc<tokio::sync::Notify>,
    blob_entered: tokio::sync::Notify,
    blob_gate: (Mutex<bool>, std::sync::Condvar),
    hold_blob: std::sync::atomic::AtomicBool,
}

impl Answer {
    fn release_blob(&self) {
        *self.blob_gate.0.lock().unwrap() = true;
        self.blob_gate.1.notify_all();
    }
}

impl Handler for Answer {
    fn request(&self, asker: Asker, _: &str, body: Vec<u8>) -> BoxFut<Result<Vec<u8>>> {
        assert!(matches!(asker, Asker::Linked(_)));
        let release = self.release.clone();
        if body == b"held" {
            self.entered.notify_one();
            return Box::pin(async move {
                release.notified().await;
                Ok(body)
            });
        }
        Box::pin(async move { Ok(body) })
    }
    fn notify(&self, _: PublicKey, _: Vec<u8>) {}
    fn blobs_ready(&self) -> bool {
        if self.hold_blob.load(Ordering::SeqCst) {
            self.blob_entered.notify_one();
            let released = self.blob_gate.0.lock().unwrap();
            drop(self.blob_gate.1.wait_while(released, |released| !*released).unwrap());
        }
        true
    }
}

struct Pair {
    server: RnsNode,
    client: RnsNode,
    peer: PublicKey,
    answer: Arc<Answer>,
}

impl Drop for Pair {
    fn drop(&mut self) {
        self.answer.release.notify_one();
        self.answer.release_blob();
        self.server.stop();
        self.client.stop();
    }
}

async fn pair() -> Pair {
    pair_with_stores(None, None).await
}

async fn pair_with_stores(source: Option<cache_store::Store>, sink: Option<cache_store::Store>) -> Pair {
    let ka = SecretKey::generate();
    let kb = SecretKey::generate();
    let answer = Arc::new(Answer {
        entered: tokio::sync::Notify::new(),
        release: Arc::new(tokio::sync::Notify::new()),
        blob_entered: tokio::sync::Notify::new(),
        blob_gate: (Mutex::new(false), std::sync::Condvar::new()),
        hold_blob: false.into(),
    });
    let config = |key: &SecretKey, peer: &SecretKey, interface: Iface, blobs| Config {
        device: key.clone(),
        interfaces: vec![interface],
        peers: vec![(peer.public(), Some(destination_for(peer).unwrap()))],
        wifi_group: None,
        paths: vec!["/contact-test".into()],
        open_paths: vec![],
        max_bytes: 65536,
        blobs,
        pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
    };
    let server = RnsNode::start(
        config(&ka, &kb, Iface::TcpListen("127.0.0.1:0".into()), source), answer.clone(),
    ).await.unwrap();
    let address = server.tcp_listen_addresses()[0];
    let client = RnsNode::start(
        config(&kb, &ka, Iface::TcpConnect(address.to_string()), sink), answer.clone(),
    ).await.unwrap();
    client.speeds().set_probe_every(Duration::from_secs(3600));
    let pair = Pair { server, client, peer: ka.public(), answer };
    tokio::time::timeout(Duration::from_secs(10), async {
        while !pair.client.reachable(&pair.peer) {
            pair.server.announce().await.unwrap();
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }).await.unwrap();
    assert_eq!(pair.client.request(&pair.peer, "/contact-test", b"warm", Duration::from_secs(5)).await.unwrap(), b"warm");
    pair
}

fn hold_next_hello(server: &RnsNode) -> Arc<SetupTest> {
    let hook = SetupTest::new(true);
    server.state.lock().unwrap().setup_test = Some(hook.clone());
    hook
}

#[test]
fn a_probe_deadline_is_retryable_but_not_definitive_peer_failure() {
    let deadline = anyhow::Error::new(ContactDeadline("probe deadline".into()));
    assert!(retryable_contact(&deadline));
    assert!(!is_contact_failure(&deadline));
    assert!(is_contact_failure(&anyhow::Error::new(ContactFailure("closed".into()))));
    assert!(retryable_contact(&anyhow::Error::new(StaleContact("stale".into()))));
    assert!(!retryable_contact(&anyhow!("local admission unavailable")));
}

/// A real authenticated request keeps its physical link while a concurrent hello exceeds
/// both contact attempts. A deadline removes only the exact cached owner for future work.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn contact_deadline_retires_cached_owner_without_closing_an_active_request() {
    let pair = pair().await;
    let old = pair.client.state.lock().unwrap().link_to[pair.peer.as_bytes()];
    let mut request = Box::pin(pair.client.request_with_receipt(
        &pair.peer, "/contact-test", b"held", Duration::from_secs(10),
    ));
    tokio::select! {
        _ = pair.answer.entered.notified() => {}
        result = &mut request => panic!("held request ended early: {result:?}"),
        _ = tokio::time::sleep(Duration::from_secs(5)) => panic!("request was not admitted"),
    }
    let hook = hold_next_hello(&pair.server);
    let started = tokio::time::Instant::now();
    let result = tokio::time::timeout(Duration::from_secs(3),
        pair.client.contact_receipt(&pair.peer, Duration::from_secs(1)),
    ).await.expect("one total budget includes refresh and cleanup").unwrap_err();
    assert!(started.elapsed() < Duration::from_secs(3));
    assert!(!is_contact_failure(&result), "a deadline is not proof that the peer is down");
    assert!(pair.client.link_id_to(&pair.peer).is_none(), "a future request must not reuse the timed-out cached link");
    assert!(pair.client.link_setups.lock().unwrap().is_empty(), "last setup waiter owns unpublished-link retirement");

    // The application response can finish while the provider's hello is still held. If the
    // health path physically closed L1, this real request would fail instead of completing.
    pair.answer.release.notify_one();
    let receipt = tokio::time::timeout(Duration::from_secs(3), request).await.unwrap().unwrap();
    assert_eq!(receipt.body, b"held");
    assert_eq!(receipt.link, old);
    hook.release.add_permits(1);
}

/// Bao verification must still finish on an admitted file window even if a separate health
/// request times out. This exercises the real blob provider and native resource response.
#[tokio::test(flavor = "multi_thread", worker_threads = 6)]
async fn contact_deadline_preserves_an_active_verified_file_window() {
    let dirs = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let source = cache_store::Store::open(dirs.0.path(), Default::default()).unwrap();
    let sink = cache_store::Store::open(dirs.1.path(), Default::default()).unwrap();
    let data = vec![42; 8192];
    let hash = source.add_bytes(&data).unwrap().hash;
    let pair = pair_with_stores(Some(source), Some(sink.clone())).await;
    let old = pair.client.state.lock().unwrap().link_to[pair.peer.as_bytes()];
    pair.answer.hold_blob.store(true, Ordering::SeqCst);
    let mut fetch = Box::pin(blobs::fetch(&pair.client, &pair.peer, &sink, hash, Duration::from_secs(10), |_| {}));
    tokio::select! {
        _ = pair.answer.blob_entered.notified() => {}
        result = &mut fetch => panic!("file window ended before admission: {result:?}"),
        _ = tokio::time::sleep(Duration::from_secs(5)) => panic!("file window was not admitted"),
    }
    let hook = hold_next_hello(&pair.server);
    assert!(tokio::time::timeout(Duration::from_secs(3),
        pair.client.contact_receipt(&pair.peer, Duration::from_secs(1)),
    ).await.unwrap().is_err());
    assert!(pair.client.link_id_to(&pair.peer).is_none());
    pair.answer.release_blob();
    let fetched = tokio::time::timeout(Duration::from_secs(4), fetch).await.unwrap().unwrap();
    assert_eq!(fetched.have, data.len() as u64);
    assert_eq!(sink.get_bytes(&hash).unwrap(), data);
    assert!(pair.client.state.lock().unwrap().link_via.contains_key(&old), "the admitted file's physical link was retained");
    hook.release.add_permits(1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn cached_hello_timeout_can_authenticate_one_replacement_within_the_same_budget() {
    let pair = pair().await;
    let old = pair.client.state.lock().unwrap().link_to[pair.peer.as_bytes()];
    let hook = hold_next_hello(&pair.server);
    let started = tokio::time::Instant::now();
    let mut contact = Box::pin(pair.client.contact_receipt(&pair.peer, Duration::from_secs(4)));
    tokio::select! {
        _ = hook.entered.notified() => {}
        result = &mut contact => panic!("hello gate was not reached: {result:?}"),
        _ = tokio::time::sleep(Duration::from_secs(2)) => panic!("hello was not admitted"),
    }
    tokio::select! {
        _ = async {
            while pair.client.state.lock().unwrap().link_to.get(pair.peer.as_bytes()) == Some(&old) {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        } => {}
        result = &mut contact => panic!("contact ended before the cached owner retired: {result:?}"),
        _ = tokio::time::sleep_until(started + Duration::from_secs(3)) => panic!("first attempt consumed the refresh budget"),
    }
    hook.release.add_permits(1);
    tokio::time::timeout_at(started + Duration::from_secs(5), contact).await.unwrap().unwrap();
    let new = pair.client.state.lock().unwrap().link_to[pair.peer.as_bytes()];
    assert_ne!(new, old, "the second authenticated attempt uses a new link");
    assert!(started.elapsed() < Duration::from_secs(4));
    let mut links = hook.links.lock().unwrap().clone();
    links.sort_by_key(|link| format!("{link:?}"));
    links.dedup();
    assert_eq!(links.len(), 2, "one failed cached link and one replacement, never a third attempt");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_old_hello_deadline_cannot_retire_an_authenticated_replacement() {
    let pair = pair().await;
    let old = pair.client.state.lock().unwrap().link_to[pair.peer.as_bytes()];
    pair.client.forget_link(&pair.peer, old);
    pair.client.request(&pair.peer, "/contact-test", b"replacement", Duration::from_secs(5)).await.unwrap();
    let new = pair.client.state.lock().unwrap().link_to[pair.peer.as_bytes()];
    assert_ne!(old, new);
    // Both are real authenticated native links. Capture L1 for this attempt, then let a
    // concurrent winner publish L2 before L1's own deadline reaches its cleanup branch.
    pair.client.state.lock().unwrap().link_to.insert(*pair.peer.as_bytes(), old);
    let hook = hold_next_hello(&pair.server);
    let mut contact = Box::pin(pair.client.contact_once(&pair.peer, tokio::time::Instant::now() + Duration::from_secs(1)));
    tokio::select! {
        _ = hook.entered.notified() => {}
        result = &mut contact => panic!("hello gate was not reached: {result:?}"),
        _ = tokio::time::sleep(Duration::from_secs(2)) => panic!("hello was not admitted"),
    }
    pair.client.state.lock().unwrap().link_to.insert(*pair.peer.as_bytes(), new);
    assert!(tokio::time::timeout(Duration::from_secs(2), contact).await.unwrap().is_err());
    assert_eq!(pair.client.state.lock().unwrap().link_to[pair.peer.as_bytes()], new);
    hook.release.add_permits(1);
    assert_eq!(pair.client.request(&pair.peer, "/contact-test", b"still works", Duration::from_secs(5)).await.unwrap(), b"still works");
    assert_eq!(pair.client.state.lock().unwrap().link_to[pair.peer.as_bytes()], new);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn early_cancellation_and_expired_admission_preserve_a_healthy_cached_link() {
    let pair = pair().await;
    let old = pair.client.state.lock().unwrap().link_to[pair.peer.as_bytes()];
    assert!(pair.client.contact_receipt(&pair.peer, Duration::ZERO).await.is_err());
    assert_eq!(pair.client.state.lock().unwrap().link_to[pair.peer.as_bytes()], old);
    let hook = hold_next_hello(&pair.server);
    let mut contact = Box::pin(pair.client.contact_receipt(&pair.peer, Duration::from_secs(10)));
    tokio::select! {
        _ = hook.entered.notified() => {}
        result = &mut contact => panic!("hello gate was not reached: {result:?}"),
        _ = tokio::time::sleep(Duration::from_secs(3)) => panic!("hello was not admitted"),
    }
    drop(contact);
    assert_eq!(pair.client.state.lock().unwrap().link_to[pair.peer.as_bytes()], old);
    assert_eq!(hook.calls.load(Ordering::SeqCst), 1);
    hook.release.add_permits(1);
    assert_eq!(pair.client.request(&pair.peer, "/contact-test", b"still works", Duration::from_secs(5)).await.unwrap(), b"still works");
}


#[tokio::test(flavor="multi_thread",worker_threads=4)]
async fn authenticated_contact_owner_is_stable_until_the_exact_link_retires(){
    let pair=pair().await;
    let first=pair.client.contact_with_owner_until(&pair.peer,tokio::time::Instant::now()+Duration::from_secs(5)).await.unwrap();
    let same=pair.client.contact_with_owner_until(&pair.peer,tokio::time::Instant::now()+Duration::from_secs(5)).await.unwrap();
    assert!(Arc::ptr_eq(&first.owner,&same.owner));assert!(pair.client.contact_owner_is_current(&pair.peer,&first.owner));
    let reply=pair.client.request_with_receipt(&pair.peer,"/contact-test",b"owned",Duration::from_secs(5)).await.unwrap();assert!(Arc::ptr_eq(&reply.owner,&first.owner));
    pair.client.relink(&pair.peer);
    let replacement=pair.client.contact_with_owner_until(&pair.peer,tokio::time::Instant::now()+Duration::from_secs(5)).await.unwrap();
    assert!(!Arc::ptr_eq(&first.owner,&replacement.owner));assert!(!pair.client.contact_owner_is_current(&pair.peer,&first.owner));assert!(pair.client.contact_owner_is_current(&pair.peer,&replacement.owner));
    let mut retired=State::default();let before=retired.contact_owner(reply.link);retired.forget_closed_link(reply.link);let after=retired.contact_owner(reply.link);
    assert!(!Arc::ptr_eq(&before,&after),"even a reused native LinkId cannot alias a physically retired incarnation");
}


/// A delayed native response on L1 must not own progress after L1 was removed
/// from the cache. This is the synchronous half of relink/health retirement;
/// the native close/response event may be delivered later independently.
#[tokio::test(flavor="multi_thread",worker_threads=4)]
async fn a_pending_old_measurement_cannot_hide_an_authenticated_replacement() {
    let pair=pair().await;
    let old=pair.client.state.lock().unwrap().link_to[pair.peer.as_bytes()];
    let old_owner=pair.client.cached_contact_owner(&pair.peer).unwrap();
    assert!(pair.client.speeds().take_fresh(&pair.peer));
    let hook=SetupTest::new(false);hook.defer_hello_reply.store(true,Ordering::SeqCst);
    pair.server.state.lock().unwrap().setup_test=Some(hook.clone());
    let mut measurement=Box::pin(pair.client.measure(&pair.peer,Duration::from_secs(5)));
    tokio::select! {
        _=hook.entered.notified()=>{},
        result=&mut measurement=>panic!("old native HELLO finished before its response was released: {result:?}"),
        _=tokio::time::sleep(Duration::from_secs(2))=>panic!("native L1 measurement was not admitted"),
    }
    assert!(hook.deferred_hello_reply.lock().unwrap().is_some(),"a real verified HELLO response is owned by the gate");
    pair.server.state.lock().unwrap().setup_test=None;
    let fault=tokio::time::Instant::now();pair.client.forget_link(&pair.peer,old);
    let reply=pair.client.request_with_receipt(&pair.peer,"/contact-test",b"L2",Duration::from_secs(3)).await.unwrap();
    assert_ne!(reply.link,old);let new_owner=pair.client.cached_contact_owner(&pair.peer).unwrap();
    assert!(!Arc::ptr_eq(&old_owner,&new_owner),"a real signed HELLO installed a distinct L2 owner");
    let authenticated=tokio::time::Instant::now();
    let result=tokio::time::timeout(Duration::from_secs(1),&mut measurement).await;
    let timely=matches!(result,Ok(Ok(true)));
    eprintln!("native pending measurement: fault_to_auth_ms={} auth_to_observation_ms={} fault_to_observation_ms={} fresh={timely} old_response_still_held={}",authenticated.duration_since(fault).as_millis(),authenticated.elapsed().as_millis(),fault.elapsed().as_millis(),hook.deferred_hello_reply.lock().unwrap().is_some());
    // Always release the native token before asserting the expected outcome.
    let (handle,token,body)=hook.deferred_hello_reply.lock().unwrap().take().unwrap();
    let _=handle.respond_bytes(token,&body);
    if result.is_err(){let late=tokio::time::timeout(Duration::from_secs(3),measurement).await.unwrap();eprintln!("late L1 measurement result after release: {late:?}");}
    assert!(timely,"an authenticated current L2 must be visible without waiting for a retired L1 measurement response");
}

fn defer_next_hello_reply(server:&RnsNode)->Arc<SetupTest> {
    let hook=SetupTest::new(false);hook.defer_hello_reply.store(true,Ordering::SeqCst);
    server.state.lock().unwrap().setup_test=Some(hook.clone());hook
}
fn release_deferred_hello_reply(hook:&SetupTest) {
    let (handle,token,body)=hook.deferred_hello_reply.lock().unwrap().take().unwrap();
    assert!(handle.respond_bytes(token,&body).is_some(),"the withheld native response is submitted");
}

#[tokio::test(flavor="multi_thread",worker_threads=4)]
async fn a_same_owner_measurement_keeps_its_pending_reply_across_owner_polls() {
    let pair=pair().await;let owner=pair.client.cached_contact_owner(&pair.peer).unwrap();
    assert!(pair.client.speeds().take_fresh(&pair.peer));
    let hook=defer_next_hello_reply(&pair.server);
    let mut measurement=Box::pin(pair.client.measure(&pair.peer,Duration::from_secs(5)));
    tokio::select! {_=hook.entered.notified()=>{},result=&mut measurement=>panic!("probe ended before native admission: {result:?}")}
    let waited=tokio::time::timeout(Duration::from_millis(250),&mut measurement).await;
    assert!(waited.is_err(),"100 ms ownership checks must not cancel or restart a healthy same-owner probe");
    assert!(pair.client.contact_owner_is_current(&pair.peer,&owner));
    assert_eq!(hook.calls.load(Ordering::SeqCst),1,"one original measurement, not a short timeout/retry loop");
    release_deferred_hello_reply(&hook);
    assert!(!tokio::time::timeout(Duration::from_secs(1),measurement).await.unwrap().unwrap(),"the same measured link is not fresh");
    assert!(pair.client.contact_owner_is_current(&pair.peer,&owner));
}

#[tokio::test(flavor="multi_thread",worker_threads=4)]
async fn a_measurement_replacement_keeps_the_original_absolute_deadline() {
    let pair=pair().await;let old=pair.client.state.lock().unwrap().link_to[pair.peer.as_bytes()];
    pair.client.speeds().take_fresh(&pair.peer);
    // This older fixture holds the application pump: neither the old response
    // nor a replacement's HELLO can finish before the one original deadline.
    let hook=hold_next_hello(&pair.server);let started=tokio::time::Instant::now();
    let mut measurement=Box::pin(pair.client.measure(&pair.peer,Duration::from_millis(600)));
    tokio::select! {_=hook.entered.notified()=>{},result=&mut measurement=>panic!("probe ended before native admission: {result:?}")}
    tokio::time::sleep(Duration::from_millis(200)).await;pair.client.forget_link(&pair.peer,old);
    let result=tokio::time::timeout(Duration::from_secs(1),measurement).await.unwrap().unwrap_err();
    let elapsed=started.elapsed();hook.release.add_permits(2);
    assert!(elapsed>=Duration::from_millis(500) && elapsed<Duration::from_millis(900),"replacement must share the original 600 ms, not restart it: {elapsed:?}");
    assert!(result.chain().any(|error|error.is::<ContactDeadline>()),"deadline remains an inconclusive measurement: {result:?}");
    assert!(pair.client.link_setups.lock().unwrap().is_empty(),"the cancelled caller retires its unpublished replacement");
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert!(pair.client.cached_contact_owner(&pair.peer).is_none(),"no response after the deadline may publish a replacement");
    eprintln!("measurement one-deadline control: elapsed_ms={}",elapsed.as_millis());
}

// Keep the virtual owner-poll clock fixed while real native I/O progresses.
// This forces the old result before the 100 ms retirement-poll branch, rather
// than depending on which select branch happens to win under host load.
async fn drive_native_io<F:std::future::Future>(work:F)->F::Output {
    tokio::pin!(work);let end=std::time::Instant::now()+Duration::from_secs(2);
    loop {
        tokio::select! {result=&mut work=>return result,_=tokio::task::yield_now()=>{}}
        assert!(std::time::Instant::now()<end,"live native I/O did not reach its controlled barrier");
    }
}

async fn late_old_measurement_result(rejected:bool) {
        let pair=pair().await;let old=pair.client.state.lock().unwrap().link_to[pair.peer.as_bytes()];
        assert!(pair.client.speeds().take_fresh(&pair.peer));let first=defer_next_hello_reply(&pair.server);
        tokio::time::pause();
        let mut measurement=Box::pin(pair.client.measure(&pair.peer,Duration::from_secs(5)));
        drive_native_io(async {tokio::select! {_=first.entered.notified()=>{},result=&mut measurement=>panic!("old measurement ended before native admission: {result:?}")}}).await;
        pair.server.state.lock().unwrap().setup_test=None;pair.client.forget_link(&pair.peer,old);
        let reply=drive_native_io(pair.client.request_with_receipt(&pair.peer,"/contact-test",b"L2",Duration::from_secs(3))).await.unwrap();assert_ne!(reply.link,old);
        let current=pair.client.cached_contact_owner(&pair.peer).unwrap();
        pair.client.speeds().note_probe(&pair.peer,2000);
        assert_eq!(pair.client.speeds().ask_speed(&pair.peer),Speed::Slow,"controlled current L2 speed");
        let second=defer_next_hello_reply(&pair.server);
        let (handle,token,body)=first.deferred_hello_reply.lock().unwrap().take().unwrap();
        assert!(handle.respond_bytes(token,if rejected{NOT_LINKED}else{&body}).is_some());
        drive_native_io(async {tokio::select! {
            _=second.entered.notified()=>{},
            result=&mut measurement=>panic!("obsolete L1 result escaped before measuring current L2 (rejected={rejected}): {result:?}"),
        }}).await;
        assert_eq!(pair.client.speeds().ask_speed(&pair.peer),Speed::Slow,"old L1 success must not overwrite current L2 RTT/class");
        assert!(pair.client.contact_owner_is_current(&pair.peer,&current),"obsolete failure must not retire authenticated L2");
        release_deferred_hello_reply(&second);
        assert!(drive_native_io(measurement).await.unwrap(),"only the actual current L2 response consumes its freshness");
        assert!(pair.client.contact_owner_is_current(&pair.peer,&current));
        tokio::time::resume();
}

#[tokio::test]
async fn a_late_old_measurement_reply_cannot_consume_current_freshness() {late_old_measurement_result(false).await;}
#[tokio::test]
async fn an_obsolete_measurement_error_cannot_abort_the_authenticated_replacement() {late_old_measurement_result(true).await;}

#[tokio::test(flavor="multi_thread",worker_threads=4)]
async fn a_current_measurement_failure_keeps_its_error_and_exact_cleanup() {
    let pair=pair().await;let owner=pair.client.cached_contact_owner(&pair.peer).unwrap();
    let hook=SetupTest::new(false);hook.reject.store(true,Ordering::SeqCst);pair.server.state.lock().unwrap().setup_test=Some(hook.clone());
    let error=pair.client.measure(&pair.peer,Duration::from_secs(3)).await.unwrap_err();
    assert_eq!(error.to_string(),NOT_LINKED_ERROR);
    assert_eq!(hook.calls.load(Ordering::SeqCst),1,"a current-owner refusal is not retried or ignored");
    assert!(!pair.client.contact_owner_is_current(&pair.peer,&owner));
    assert!(pair.client.cached_contact_owner(&pair.peer).is_none(),"current failure retires exactly its cached owner");
}
