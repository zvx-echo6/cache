//! Deterministic transport controls around the production engine, never a second engine implementation.
use super::*;
use crate::transport::{Ask,BoxFut,BoxStream,FetchEvent};
use std::cell::RefCell;

#[test]
fn bluetooth_status_reports_degraded_parts_with_the_same_handle_and_two_peers() {
    use crate::runtime_tests::{engine_with_adapter, TestAdapter};

    for part in ["discovery", "advertising"] {
        let (_dir, engine) = engine_with_adapter(TestAdapter { degraded: Some(part) });
        let handle = engine.call("bluetooth_start", &json!({})).unwrap()["handle"].clone();
        for _ in 0..10 {
            let status = engine.call("bluetooth_status", &json!({})).unwrap();
            assert_eq!(status["handle"], handle);
            assert_eq!(status["peers"], 2);
            assert_eq!(status["ready"], false);
            assert_eq!(status["terminal"], false);
            assert_eq!(status["gatt"], "ok");
            assert_eq!(status[part], "retrying");
            assert!(status["health_message"].is_string());
            assert!(status.get("error").is_none());
        }
        assert_eq!(engine.call("bluetooth_start", &json!({})).unwrap()["handle"], handle);
        engine.close();
    }
}

thread_local! {static CONTROL:RefCell<Option<Arc<Control>>>=const{RefCell::new(None)};}
#[derive(Default)]
struct Control {override_net:Mutex<Option<Arc<dyn Transport>>>,fast:AtomicBool,ip:AtomicBool,whole_calls:AtomicU64,probe_calls:AtomicU64,probe_result:AtomicU32,successful_probes:AtomicU64,hold:AtomicBool,malformed:AtomicBool,window_source:Mutex<Option<Store>>,fetch_payload:Mutex<Option<Vec<u8>>>,fetch_calls:AtomicU64,fetch_drops:AtomicU64,
    failed_peers: Mutex<HashSet<String>>,
    measure_hold:AtomicBool,measure_calls:AtomicU64,measure_completed:AtomicU64,measure_active:AtomicU64,measure_fresh:AtomicBool,interface_gen:AtomicU64,measure_release:tokio::sync::Notify,
    #[cfg(feature="diagnostics")] diagnostic_verified:AtomicBool,
    #[cfg(feature="diagnostics")] diagnostic_owner:Mutex<std::sync::Weak<Inner>>,
}
pub(super) fn inject(base:Arc<dyn Transport>)->Option<Arc<dyn Transport>> {
    CONTROL.with(|slot|slot.borrow().clone().map(|control|{let override_net=control.override_net.lock().unwrap().clone();override_net.unwrap_or_else(||Arc::new(Network{base,control}) as Arc<dyn Transport>)}))
}
struct Network {base:Arc<dyn Transport>,control:Arc<Control>}
#[derive(Debug)]
struct TestContactLost;
impl std::fmt::Display for TestContactLost {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result { f.write_str("test peer did not answer") }
}
impl std::error::Error for TestContactLost {}
struct ActiveMeasurement<'a>(&'a AtomicU64);
impl Drop for ActiveMeasurement<'_> {fn drop(&mut self){self.0.fetch_sub(1,Ordering::Relaxed);}}
impl Transport for Network {
    fn measure(&self,_:&str)->BoxFut<'_,bool> {
        Box::pin(async move {
            if self.control.measure_hold.load(Ordering::Relaxed) {
                self.control.measure_active.fetch_add(1,Ordering::Relaxed);
                let _active=ActiveMeasurement(&self.control.measure_active);
                self.control.measure_calls.fetch_add(1,Ordering::Relaxed);
                self.control.measure_release.notified().await;
                self.control.measure_completed.fetch_add(1,Ordering::Relaxed);
            }
            self.control.measure_fresh.swap(false,Ordering::Relaxed)
        })
    }
    fn interface_gen(&self)->u64 {self.control.interface_gen.load(Ordering::Relaxed)}

    fn probe_route<'a>(&'a self,_:&'a str)->BoxFut<'a,transport::RouteProbe> {
        self.control.probe_calls.fetch_add(1,Ordering::Relaxed);
        Box::pin(async move {match self.control.probe_result.load(Ordering::Relaxed) {
            1=>transport::RouteProbe::observed(Some("entry:test".into())).file_change(self.control.successful_probes.fetch_add(1,Ordering::Relaxed)==0),
            2=>transport::RouteProbe::Failed,
            3=>std::future::pending().await,
            _=>transport::RouteProbe::Unknown,
        }})
    }

    fn id(&self)->String{self.base.id()}
    fn is_contact_failure(&self, error: &anyhow::Error) -> bool {
        error.is::<TestContactLost>()
    }
    fn ask<'a>(&'a self,peer:&'a str,_:Ask,_:&'a AtomicU32)->BoxFut<'a,Result<(Vec<u8>,String)>> {
        self.control.whole_calls.fetch_add(1,Ordering::Relaxed);Box::pin(async move {if self.control.hold.load(Ordering::Relaxed){std::future::pending::<()>().await;}
            if self.control.failed_peers.lock().unwrap().contains(peer) { return Err(TestContactLost.into()); }
            if self.control.fast.load(Ordering::Relaxed){return Ok((if self.control.malformed.load(Ordering::Relaxed){b"not json".to_vec()}else{br#"{"name":"peer","shares":[]}"#.to_vec()},"direct".into()));}
            bail!("whole request on slow route must not be used")})
    }
    fn ask_delta<'a>(&'a self,_:&'a str,_:transport::Delta,_:Vec<u8>,_:&'a AtomicU32)->BoxFut<'a,Result<(Vec<u8>,String)>>{Box::pin(async{Err(anyhow::Error::new(transport::TooSlow))})}
    fn speed(&self,_:&str)->transport::Speed{if self.control.window_source.lock().unwrap().is_some(){return transport::Speed::Medium;}
        if self.control.hold.load(Ordering::Relaxed)||self.control.fast.load(Ordering::Relaxed){transport::Speed::Fast}else{transport::Speed::Slow}}
    fn ip_allowed(&self)->bool{self.control.ip.load(Ordering::Relaxed)}
    fn allow(&self,p:&str){self.base.allow(p)}
    fn disallow(&self,p:&str){self.base.disallow(p)}
    fn fetch<'a>(&'a self,store:&'a Store,hash:Hash,providers:Vec<String>)->BoxFut<'a,Result<BoxStream<FetchEvent>>>{
        let source=self.control.window_source.lock().unwrap().clone();
        #[cfg(feature="diagnostics")]
        if self.control.diagnostic_verified.load(Ordering::Relaxed) {
            let source=source.expect("real verified fixture store");let store=store.clone();let peer=providers[0].clone();
            let owner=self.control.diagnostic_owner.lock().unwrap().clone();
            let start=if self.control.fetch_calls.fetch_add(1,Ordering::Relaxed)==0 {0u8}else{7};
            return Box::pin(async move {Ok(Box::pin(n0_future::stream::unfold(start,move|step| {
                let source=source.clone();let store=store.clone();let peer=peer.clone();let owner=owner.clone();
                async move {
                    if step>=9 {return None;}
                    let end=match step {1=>Some(256),5=>Some(512),6=>Some(768),_=>None};
                    if let Some(end)=end {
                        let ranges=cache_store::ChunkRanges::from(cache_store::ChunkNum(end-256)..cache_store::ChunkNum(end));
                        let proof=source.encode_ranges_to_vec(&hash,&ranges).unwrap();store.import_ranges(&hash,&ranges,&proof).unwrap();
                    }
                    if step==6 {
                        owner.upgrade().unwrap().run.lock().unwrap().peers.get_mut(&peer).unwrap().file_epoch=Arc::new(());
                    }
                    let event=match step {
                        0=>FetchEvent::Progress(0),
                        1|4=>FetchEvent::Progress(256*1024),
                        7=>FetchEvent::Progress(768*1024),
                        _=>FetchEvent::Verified{peer,bytes:match step {2|3=>256*1024,5=>512*1024,_=>768*1024},via:match step {2|3=>Some("bluetooth".into()),5=>None,_=>Some("direct".into())},at:tokio::time::Instant::now(),at_ms:now_ms(),verified_at:tokio::time::Instant::now(),verified_at_ms:now_ms()},
                    };
                    Some((event,step+1))
                }
            })) as BoxStream<FetchEvent>)})
        }
        if let Some(source)=source {
            self.control.fetch_calls.fetch_add(1,Ordering::Relaxed);let store=store.clone();let peer=providers[0].clone();
            let size=match source.status(&hash).unwrap(){cache_store::Status::Complete{size}=>size,_=>panic!("complete fixture source")};
            return Box::pin(async move{Ok(Box::pin(n0_future::stream::unfold(0u64,move|at|{
                let source=source.clone();let store=store.clone();let peer=peer.clone();
                async move{
                    if at>=size.div_ceil(1024){return None;}
                    tokio::time::sleep(Duration::from_secs(13)).await;
                    let end=(at+256).min(size.div_ceil(1024));let ranges=cache_store::ChunkRanges::from(cache_store::ChunkNum(at)..cache_store::ChunkNum(end));
                    let encoded=source.encode_ranges_to_vec(&hash,&ranges).unwrap();store.import_ranges(&hash,&ranges,&encoded).unwrap();
                    Some((FetchEvent::Verified{verified_at:tokio::time::Instant::now(),verified_at_ms:now_ms(),peer,bytes:(end*1024).min(size),via:Some("bluetooth".into()),at:tokio::time::Instant::now(),at_ms:now_ms()},end))
                }
            })) as BoxStream<FetchEvent>)})
        }
        let payload=self.control.fetch_payload.lock().unwrap().clone();
        if let Some(payload)=payload {
            let call=self.control.fetch_calls.fetch_add(1,Ordering::Relaxed);let control=self.control.clone();let store=store.clone();
            return Box::pin(async move {
                if call==0{return Ok(Box::pin(HeartbeatFetch{control,beat:tokio::time::interval(Duration::from_secs(5))}) as BoxStream<FetchEvent>);}
                Ok(Box::pin(n0_future::stream::once_future(async move{
                    let first=cache_store::ChunkRanges::from(cache_store::ChunkNum(0)..cache_store::ChunkNum(16));
                    assert!(matches!(store.status(&hash).unwrap(),cache_store::Status::Partial{have,..} if have.is_superset(&first)),"verified first16KiB must survive stale-stream cancellation");
                    let added=store.add_bytes(&payload).unwrap();assert_eq!(added.hash,hash);
                    FetchEvent::Verified{verified_at:tokio::time::Instant::now(),verified_at_ms:now_ms(),peer:"peer".into(),at:tokio::time::Instant::now(),bytes:payload.len() as u64,via:Some("wifi".into()),at_ms:now_ms()}
                })) as BoxStream<FetchEvent>)
            });
        }
        self.base.fetch(store,hash,providers)
    }
    fn network_change(&self)->BoxFut<'_,()>{Box::pin(async{})}
    fn shutdown(&self)->BoxFut<'_,()>{self.base.shutdown()}
}
fn engine(control:Arc<Control>)->(tempfile::TempDir,SyncEngine) {
    let dir=tempfile::tempdir().unwrap();CONTROL.with(|slot|*slot.borrow_mut()=Some(control));
    let opened=SyncEngine::open(serde_json::from_value(json!({"dir":dir.path(),"reticulum":false,"interval_secs":600})).unwrap());
    CONTROL.with(|slot|*slot.borrow_mut()=None);let e=opened.unwrap();e.inner.network.store(false,Ordering::Relaxed);(dir,e)
}

#[test]
fn sync_now_reports_fresh_answers_failures_and_skips_despite_cached_connections() {
    let control = Arc::new(Control::default());
    control.fast.store(true, Ordering::Relaxed);
    control.failed_peers.lock().unwrap().extend(["failed".into(), "lost".into()]);
    let (_dir, e) = engine(control);
    wait_for_initial_round(&e);
    for peer in ["answered", "failed", "skipped", "lost"] {
        add_peer(&e.inner, peer, peer, peer == "skipped");
        if peer != "lost" {
            e.inner.contact(peer, Some("direct".into()));
        }
    }
    e.inner.saved.lock().unwrap().peers.iter_mut().find(|p| p.id == "skipped").unwrap().rns =
        Some(RnsPeer { dest: "00".repeat(16) });
    e.inner.network.store(true, Ordering::Relaxed);
    let result = e.call("sync_now", &json!({})).unwrap();
    assert_eq!(result["round"], json!({
        "complete": true,
        "contacts": {"answered": "answered", "failed": "failed", "skipped": "skipped", "lost": "unreachable"},
        "pending_shares": [],
    }));
    e.close();
}

fn wait_for_initial_round(e: &SyncEngine) {
    e.rt.block_on(async {
        // The startup round can finish before the fixture disables networking.
        tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let completed = {
                    let run = e.inner.run.lock().unwrap();
                    run.last_round.is_some() || run.paused.is_some()
                };
                if completed {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            drop(e.inner.round.lock().await);
        }).await.unwrap();
    });
}

#[test]
fn sync_now_reports_a_slow_link_without_calling_it_unreachable() {
    let control = Arc::new(Control::default());
    let (_dir, e) = engine(control.clone());
    wait_for_initial_round(&e);
    add_peer(&e.inner, "peer", "peer", false);
    e.inner.network.store(true, Ordering::Relaxed);
    let result = e.call("sync_now", &json!({})).unwrap();
    assert_eq!(result["round"]["contacts"], json!({"peer": "failed"}));
    assert_eq!(control.whole_calls.load(Ordering::Relaxed), 0, "the too-slow carrier was not asked for a full index");
    e.close();
}

#[test]
fn sync_now_reports_why_no_peer_was_asked() {
    let (_dir, e) = engine(Arc::new(Control::default()));
    wait_for_initial_round(&e);
    // Cover a startup round that finished online before the fixture disabled networking.
    e.inner.network.store(true, Ordering::Relaxed);
    e.rt.block_on(e.inner.round_with(&Scope::default(), None, false));
    e.inner.network.store(false, Ordering::Relaxed);
    assert!(e.inner.run.lock().unwrap().paused.is_none());
    wait_for_initial_round(&e);
    add_peer(&e.inner, "peer", "peer", false);
    for (ready, stopped, reason) in [
        (false, false, "store_converting"),
        (true, false, "no_network"),
        (true, true, "stopping"),
    ] {
        e.inner.store_ready.store(ready, Ordering::SeqCst);
        e.inner.stop.store(stopped, Ordering::Relaxed);
        let result = e.call("sync_now", &json!({"peer": "peer"})).unwrap();
        assert_eq!(result["round"]["blocked"], reason);
        assert_eq!(result["round"]["contacts"], json!({"peer": "skipped"}));
    }
    e.close();
}

#[test]
fn index_file_io_leaves_the_global_saved_lock_available() {
    let (_dir, e) = engine(Arc::new(Control::default()));
    let root = e.inner.dir.join("folder");
    std::fs::create_dir(&root).unwrap();
    let round = e.rt.block_on(e.inner.round.lock());
    e.inner.upsert_share("files", "Files".into(), root).unwrap();
    let share = e.inner.saved.lock().unwrap().shares[0].clone();
    let hold = e.inner.dir.join("hold-index-write");
    std::fs::write(&hold, b"").unwrap();
    std::thread::scope(|threads| {
        let writer = threads.spawn(|| e.inner.store_index(&share, &Index::default(), &Seen::default()));
        let held = e.inner.dir.join("hold-index-write.held");
        let end = Instant::now() + Duration::from_secs(5);
        while !held.exists() && Instant::now() < end {
            std::thread::sleep(Duration::from_millis(10));
        }
        let (writing, available) = (held.exists(), e.inner.saved.try_lock().is_ok());
        std::fs::remove_file(&hold).unwrap();
        writer.join().unwrap().unwrap();
        assert!(writing, "the writer must be inside its write fence");
        assert!(available, "other shares and peers can still read saved state");
    });
    drop(round);
    e.close();
}

#[test]
fn share_remove_succeeds_and_continues_after_a_tag_delete_fails() {
    let (_dir, e) = engine(Arc::new(Control::default()));
    let root = e.inner.dir.join("folder");
    std::fs::create_dir(&root).unwrap();
    let round = e.rt.block_on(e.inner.round.lock());
    e.inner.upsert_share("files", "Files".into(), root).unwrap();
    let share = e.inner.saved.lock().unwrap().shares[0].clone();
    e.inner.store_index(&share, &Index::default(), &Seen::default()).unwrap();
    let store = e.inner.store.raw();
    let added = store.add_bytes(b"file").unwrap();
    let failed = b"f/files/a-failed";
    store.set_tag(failed, &added.hash).unwrap();
    store.set_tag(b"f/files/b-cleaned", &added.hash).unwrap();
    std::fs::write(e.inner.dir.join("fail-share-tag-delete"), failed).unwrap();

    let reply = e.call("share_remove", &json!({"id": "files"})).unwrap();

    assert_eq!(reply, json!({"ok": true}));
    let saved: Saved = read_json(&e.inner.saved_path()).unwrap();
    assert!(saved.shares.is_empty());
    assert!(!e.inner.index_path("files").exists() && !e.inner.seen_path("files").exists());
    assert_eq!(store.tags_with_prefix(b"f/files/").unwrap(), vec![(failed.to_vec(), added.hash)]);
    assert!(e.inner.run.lock().unwrap().log.iter().any(|note|
        note.text.contains("f/files/a-failed") && note.text.contains("injected tag delete failure")));
    drop(round);
    e.close();
}

#[test]
fn sync_now_receipt_times_out_even_if_a_round_cannot_take_the_transfer_lock() {
    let (_dir, e) = engine(Arc::new(Control::default()));
    add_peer(&e.inner, "peer", "peer", false);
    let held = e.rt.block_on(e.inner.round.lock());
    let scoped = Scope { peer: Some("peer".into()), ..Scope::default() };
    let started = Instant::now();
    let receipt = e.request_sync(&scoped, Duration::from_millis(50));
    assert!(started.elapsed() < Duration::from_secs(2));
    assert_eq!(receipt["round"]["complete"], false);
    assert_eq!(receipt["round"]["contacts"], json!({"peer": "pending"}));
    drop(held);
    e.close();
}

#[test]
fn sync_now_cannot_report_current_with_work_in_either_direction_or_a_held_index() {
    let (_dir, e) = engine(Arc::new(Control::default()));
    let root = e.inner.dir.join("folder");
    std::fs::create_dir(&root).unwrap();
    let held = e.rt.block_on(e.inner.round.lock());
    e.inner.upsert_share("files", "Files".into(), root).unwrap();
    let shares = e.inner.saved.lock().unwrap().shares.clone();
    let mut remote = e.inner.our_index_for("peer");
    let mut file_index = Index::default();
    file_index.files.insert("note".into(), Entry {
        hash: "content".into(), size: 1, deleted: false,
        ver: Ver { at: 1, by: "device".into() }, hist: vec![], ctr: 0,
    });
    let pending = |remote: &RemoteIndex| e.inner.pending_round_shares(&Scope::default(), &shares, "peer", remote);
    remote.shares[0].index = file_index.clone();
    assert!(pending(&remote).contains("files"), "the file still needs fetching locally");
    e.inner.store_index(&shares[0], &file_index, &Seen::default()).unwrap();
    assert!(pending(&remote).is_empty(), "both indexes already contain the file");
    remote.shares[0].index = Index::default();
    assert!(pending(&remote).contains("files"), "the other device still needs to fetch the file");
    e.inner.store_index(&shares[0], &Index::default(), &Seen::default()).unwrap();
    remote.held_shares.push("files".into());
    assert!(pending(&remote).contains("files"), "a summary skipped on a slow link cannot prove the folder is current");
    drop(held);
    e.close();
}
#[test]
fn authenticated_inbound_contact_fences_old_probe_failure_and_unknown_route_stays_unknown() {
    let (_dir,e)=engine(Arc::new(Control::default()));
    let old=e.inner.contact_ticket("peer");
    e.inner.contact("peer",Some("bluetooth".into()));
    e.inner.apply_probe("peer",&old,transport::RouteProbe::Failed);
    {let run=e.inner.run.lock().unwrap();let st=&run.peers["peer"];
        assert_eq!(st.connection_state,ConnectionState::Connected);assert_eq!(st.via.as_deref(),Some("bluetooth"));}
    let current=e.inner.contact_ticket("peer");
    e.inner.apply_probe("peer",&current,transport::RouteProbe::Connected(None));
    {let run=e.inner.run.lock().unwrap();let st=&run.peers["peer"];
        assert_eq!(st.connection_state,ConnectionState::Connected);assert_eq!(st.via,None);assert!(st.last_seen.is_some());}
    e.close();
}
#[test]
fn connector_change_fences_old_contact_and_old_probe_completions() {
    let (_dir,e)=engine(Arc::new(Control::default()));
    let old=e.inner.contact_ticket("peer");
    e.inner.run.lock().unwrap().connector=Arc::new(());
    e.rt.block_on(CONTACT_EPOCH.scope(old.epoch.clone(),async {e.inner.contact("peer",Some("wifi".into()));}));
    e.inner.apply_probe("peer",&old,transport::RouteProbe::Connected(Some("wifi".into())));
    assert!(e.inner.run.lock().unwrap().peers["peer"].last_seen.is_none());
    let current=e.inner.contact_ticket("peer");
    e.inner.apply_probe("peer",&current,transport::RouteProbe::Failed);
    assert_eq!(e.inner.run.lock().unwrap().peers["peer"].connection_state,ConnectionState::Unreachable);
    e.inner.apply_probe("peer",&current,transport::RouteProbe::Unknown);
    assert_eq!(e.inner.run.lock().unwrap().peers["peer"].connection_state,ConnectionState::Checking);
    e.close();
}

#[test]
fn connector_check_does_not_wait_for_long_metadata_or_file_round_lock() {
    let c=Arc::new(Control::default());c.probe_result.store(1,Ordering::Relaxed);
    let (_dir,e)=engine(c.clone());add_peer(&e.inner,"peer","peer",false);
    e.rt.block_on(async {
        // An existing file round owns this lock. Connector checks must not acquire or abort it.
        let held=e.inner.round.lock().await;
        e.inner.network.store(true,Ordering::Relaxed);
        let began=tokio::time::Instant::now();e.inner.recheck_routes(true);
        tokio::time::timeout(Duration::from_secs(2),async {
            loop {if e.inner.run.lock().unwrap().peers.get("peer").is_some_and(|s|s.connection_state==ConnectionState::Connected){break;}tokio::task::yield_now().await;}
        }).await.unwrap();
        assert!(began.elapsed()<Duration::from_secs(28));
        assert!(e.inner.round.try_lock().is_err(),"the transfer round remains owned");
        assert_eq!(e.inner.run.lock().unwrap().peers["peer"].via.as_deref(),Some("entry:test"));
        drop(held);
    });e.close();
}

#[test]
fn connector_change_cancels_superseded_metadata_without_waiting_its_transfer_budget() {
    let c=Arc::new(Control::default());c.hold.store(true,Ordering::Relaxed);c.probe_result.store(1,Ordering::Relaxed);
    let (_dir,e)=engine(c.clone());add_peer(&e.inner,"peer","peer",false);
    e.rt.block_on(async {
        let inner=e.inner.clone();let mut round=tokio::spawn(async move{inner.fetch_current_metadata("peer",&AtomicU32::new(0)).await});
        tokio::time::timeout(Duration::from_secs(2),async {while c.whole_calls.load(Ordering::Relaxed)==0 {tokio::task::yield_now().await;}}).await.unwrap();
        e.inner.network.store(true,Ordering::Relaxed);
        e.inner.recheck_routes(true);
        assert!(tokio::time::timeout(Duration::from_secs(2),&mut round).await.unwrap().unwrap().is_none());
        tokio::time::timeout(Duration::from_secs(2),async {loop {if e.inner.run.lock().unwrap().peers["peer"].connection_state==ConnectionState::Connected {break;}tokio::task::yield_now().await;}}).await.unwrap();
        let run=e.inner.run.lock().unwrap();assert_eq!(run.peers["peer"].error,None);assert_eq!(run.peers["peer"].via.as_deref(),Some("entry:test"));
        assert!(c.hold.load(Ordering::Relaxed));
    });e.close();
}
#[test]
fn actual_check_deadline_keeps_unknown_instead_of_fabricating_unreachable() {
    let c=Arc::new(Control::default());c.probe_result.store(3,Ordering::Relaxed);
    let (_dir,e)=engine(c);add_peer(&e.inner,"peer","peer",false);
    e.rt.block_on(async {
        e.inner.network.store(true,Ordering::Relaxed);
        let start=tokio::time::Instant::now();e.inner.recheck_routes(true);
        let admitted=e.inner.route_task.lock().unwrap().as_ref().unwrap().abort_handle();
        tokio::time::timeout(Duration::from_secs(30),async {
            loop {if admitted.is_finished(){break;}tokio::time::sleep(Duration::from_millis(10)).await;}
        }).await.unwrap();
        assert!(start.elapsed()>=Duration::from_secs(12));assert!(start.elapsed()<Duration::from_secs(30));
        let run=e.inner.run.lock().unwrap();assert_eq!(run.peers["peer"].connection_state,ConnectionState::Checking);assert_eq!(run.peers["peer"].last_seen,None);
    });e.close();
}

#[test]
fn no_permitted_network_does_not_run_health_probes() {
    let c=Arc::new(Control::default());c.probe_result.store(1,Ordering::Relaxed);
    let (_dir,e)=engine(c.clone());add_peer(&e.inner,"peer","peer",false);
    e.inner.recheck_routes(true);
    assert_eq!(c.probe_calls.load(Ordering::Relaxed),0);
    assert_eq!(e.inner.run.lock().unwrap().peers["peer"].connection_state,ConnectionState::Idle);e.close();
}

#[test]
fn queued_old_authenticated_packet_cannot_relabel_new_connector_or_newer_contact() {
    let (_dir,e)=engine(Arc::new(Control::default()));add_peer(&e.inner,"peer","peer",false);
    let queued=Instant::now();e.inner.prepare_route_check(true);
    e.inner.contact_at("peer",Some("wifi".into()),queued);
    assert_eq!(e.inner.run.lock().unwrap().peers["peer"].connection_state,ConnectionState::Idle);
    let older=Instant::now();e.inner.contact("peer",Some("bluetooth".into()));
    e.inner.contact_at("peer",Some("wifi".into()),older);
    assert_eq!(e.inner.run.lock().unwrap().peers["peer"].via.as_deref(),Some("bluetooth"));e.close();
}
#[test]
fn malformed_index_is_work_failure_after_authenticated_receipt() {
    let c=Arc::new(Control::default());c.fast.store(true,Ordering::Relaxed);c.ip.store(true,Ordering::Relaxed);c.malformed.store(true,Ordering::Relaxed);
    let (_dir,e)=engine(c);let ticket=e.inner.contact_ticket("peer");
    let result=e.rt.block_on(e.inner.fetch_current_metadata("peer",&AtomicU32::new(0))).unwrap().response;
    assert!(result.is_err());
    // The production late-error health path must not undo the authenticated response.
    e.inner.recheck_failed_peer("peer",&ticket);
    let run=e.inner.run.lock().unwrap();let st=&run.peers["peer"];
    assert_eq!(st.connection_state,ConnectionState::Connected);assert_eq!(st.via.as_deref(),Some("direct"));assert!(st.last_seen.is_some());drop(run);e.close();
}

#[test]
fn probe_failures_cannot_rule_out_an_existing_file_transfer_route() {
    let (_dir,e)=engine(Arc::new(Control::default()));
    e.inner.run.lock().unwrap().transfer=Some(Transfer{share_id:"s".into(),share:"s".into(),path:"p".into(),size:100,done:50,from:vec!["Peer display name".into()],provider_ids:vec!["peer".into()],progress_observed:tokio::time::Instant::now(),verified_at_ms:None,via:None});
    let ticket=e.inner.contact_ticket("peer");e.inner.apply_probe("peer",&ticket,transport::RouteProbe::Failed);
    let run=e.inner.run.lock().unwrap();assert_eq!(run.peers["peer"].connection_state,ConnectionState::Checking);assert_eq!(run.transfer.as_ref().unwrap().done,50);drop(run);e.close();
}

#[test]
fn admission_after_expired_change_deadline_cannot_start_a_probe() {
    let c=Arc::new(Control::default());c.probe_result.store(1,Ordering::Relaxed);
    let (_dir,e)=engine(c.clone());add_peer(&e.inner,"peer","peer",false);
    e.inner.network.store(true,Ordering::Relaxed);let epoch=e.inner.prepare_route_check(true);
    e.inner.launch_route_check(epoch,tokio::time::Instant::now()-Duration::from_secs(1),true);
    assert_eq!(c.probe_calls.load(Ordering::Relaxed),0);
    assert_eq!(e.inner.run.lock().unwrap().peers["peer"].connection_state,ConnectionState::Checking);e.close();
}

#[test]
fn connector_change_cancels_followup_metadata_and_rejects_old_admission() {
    let c=Arc::new(Control::default());c.hold.store(true,Ordering::Relaxed);
    let (_dir,e)=engine(c.clone());let ticket=e.inner.contact_ticket("peer");
    e.rt.block_on(async {
        let inner=e.inner.clone();let old=ticket.clone();
        let mut pending=tokio::spawn(async move{inner.current_metadata_step(&old,inner.fetch_secrets("peer")).await});
        tokio::time::timeout(Duration::from_secs(2),async{while c.whole_calls.load(Ordering::Relaxed)==0{tokio::task::yield_now().await;}}).await.unwrap();
        e.inner.prepare_route_check(true);
        assert!(tokio::time::timeout(Duration::from_secs(2),&mut pending).await.unwrap().unwrap().is_none());
        let calls=c.whole_calls.load(Ordering::Relaxed);
        assert!(e.inner.current_metadata_step(&ticket,e.inner.fetch_entries("peer")).await.is_none());
        // The transport method returns a lazy future; no old request is polled/admitted.
        assert_eq!(c.whole_calls.load(Ordering::Relaxed),calls);
    });e.close();
}

fn paused_engine(control:Arc<Control>)->(tempfile::TempDir,SyncEngine){
    let dir=tempfile::tempdir().unwrap();CONTROL.with(|slot|*slot.borrow_mut()=Some(control));
    let cfg=serde_json::from_value(json!({"dir":dir.path(),"reticulum":false,"interval_secs":600})).unwrap();
    let opened=SyncEngine::open_using(cfg,None,None,||Ok(tokio::runtime::Builder::new_current_thread().enable_all().start_paused(true).build()?));
    CONTROL.with(|slot|*slot.borrow_mut()=None);let e=opened.unwrap();e.inner.network.store(false,Ordering::Relaxed);(dir,e)
}
#[test]
fn production_watchdog_escapes_silent_stall_and_serialized_round_under_one_clock(){
    let c=Arc::new(Control::default());c.probe_result.store(3,Ordering::Relaxed);
    let (_dir,e)=paused_engine(c.clone());add_peer(&e.inner,"peer","peer",false);
    e.rt.block_on(async{
        let _long_round=e.inner.round.lock().await;
        e.inner.contact("peer",Some("bluetooth".into()));let loss=tokio::time::Instant::now();
        e.inner.network.store(true,Ordering::Relaxed);
        // No native status/network callback: first attempt is a genuinely pending future.
        for _ in 0..14 {tokio::time::advance(Duration::from_secs(1)).await;for _ in 0..8{tokio::task::yield_now().await;}}
        assert!(c.probe_calls.load(Ordering::Relaxed)>=1);
        c.probe_result.store(1,Ordering::Relaxed);
        for _ in 0..12 {tokio::time::advance(Duration::from_secs(1)).await;for _ in 0..8{tokio::task::yield_now().await;}}
        let run=e.inner.run.lock().unwrap();let peer=&run.peers["peer"];
        assert_eq!(peer.connection_state,ConnectionState::Connected);
        assert_eq!(peer.via.as_deref(),Some("entry:test"));
        assert!(peer.contact_observed.unwrap().duration_since(loss)<Duration::from_secs(28));
        assert!(c.probe_calls.load(Ordering::Relaxed)>=2);
    });e.close();
}
#[test]
fn inbound_only_traffic_and_late_hint_do_not_renew_roundtrip_outage_origin(){
    let (_dir,e)=paused_engine(Arc::new(Control::default()));add_peer(&e.inner,"peer","peer",false);
    e.rt.block_on(async{
        e.inner.contact("peer",Some("bluetooth".into()));let origin=tokio::time::Instant::now();
        e.inner.run.lock().unwrap().peers.get_mut("peer").unwrap().recovery_origin=Some(origin);
        for _ in 0..6{
            tokio::time::advance(Duration::from_secs(5)).await;
            e.inner.inbound_contact("peer",Some("wifi".into()),tokio::time::Instant::now().into_std());
        }
        let ticket=e.inner.contact_ticket("peer");e.inner.apply_probe("peer",&ticket,transport::RouteProbe::Unknown);
        let run=e.inner.run.lock().unwrap();let peer=&run.peers["peer"];
        assert_eq!(peer.recovery_origin,Some(origin));assert_eq!(peer.contact_observed,Some(origin));
        assert!(peer.inbound_at.unwrap()>origin);assert_eq!(peer.connection_state,ConnectionState::Checking);assert!(peer.recovery_late);
    });e.close();
}
#[test]
fn candidate_failure_preserves_fresh_working_route_but_all_definitive_failures_expire(){
    let (_dir,e)=paused_engine(Arc::new(Control::default()));add_peer(&e.inner,"peer","peer",false);
    e.rt.block_on(async{
        e.inner.contact("peer",Some("bluetooth".into()));
        e.inner.prepare_route_check(true);
        let ticket=e.inner.contact_ticket("peer");e.inner.apply_probe("peer",&ticket,transport::RouteProbe::Failed);
        {let run=e.inner.run.lock().unwrap();assert_eq!(run.peers["peer"].via.as_deref(),Some("bluetooth"));assert_eq!(run.peers["peer"].connection_state,ConnectionState::Connected);}
        tokio::time::advance(Duration::from_secs(29)).await;
        e.inner.apply_probe("peer",&ticket,transport::RouteProbe::Failed);
        assert_eq!(e.inner.run.lock().unwrap().peers["peer"].connection_state,ConnectionState::Unreachable);
    });e.close();
}

struct HeartbeatFetch {control:Arc<Control>,beat:tokio::time::Interval}
impl n0_future::Stream for HeartbeatFetch {
    type Item=FetchEvent;
    fn poll_next(mut self:std::pin::Pin<&mut Self>,cx:&mut std::task::Context<'_>)->std::task::Poll<Option<FetchEvent>>{
        match self.beat.poll_tick(cx){std::task::Poll::Ready(_)=>std::task::Poll::Ready(Some(FetchEvent::Progress(0))),std::task::Poll::Pending=>std::task::Poll::Pending}
    }
}
impl Drop for HeartbeatFetch {fn drop(&mut self){self.control.fetch_drops.fetch_add(1,Ordering::Relaxed);}}
#[test]
fn actual_ensure_blob_requeues_stalled_stream_after_authenticated_upgrade_and_keeps_hash(){
    let c=Arc::new(Control::default());c.fast.store(true,Ordering::Relaxed);c.hold.store(true,Ordering::Relaxed);c.probe_result.store(3,Ordering::Relaxed);let data=vec![0x5a;64*1024];*c.fetch_payload.lock().unwrap()=Some(data.clone());
    let (_dir,e)=paused_engine(c.clone());add_peer(&e.inner,"peer","Friendly display name",false);
    let hash=blake3::hash(&data).to_hex().to_string();let entry:Entry=serde_json::from_value(json!({"hash":hash,"size":data.len(),"ver":{"at":1,"by":"peer"}})).unwrap();
    let remote:RemoteIndex=serde_json::from_value(json!({"name":"peer","shares":[{"id":"s","name":"s","index":{"files":{"p":entry.clone()}}}]})).unwrap();
    e.inner.run.lock().unwrap().peers.entry("peer".into()).or_default().index=Some(remote);
    let source_dir=tempfile::tempdir().unwrap();let source=Store::open(source_dir.path(),Default::default()).unwrap();let added=source.add_bytes(&data).unwrap();
    let first=cache_store::ChunkRanges::from(cache_store::ChunkNum(0)..cache_store::ChunkNum(16));let encoded=source.encode_ranges_to_vec(&added.hash,&first).unwrap();
    e.inner.store.raw().import_ranges(&added.hash,&first,&encoded).unwrap();
    let share=Share::new("s".into(),"s".into(),e.inner.dir.clone());let full=e.inner.dir.join("p");
    e.rt.block_on(async{
        let _long_round=e.inner.round.lock().await;
        e.inner.network.store(true,Ordering::Relaxed);e.inner.contact("peer",Some("bluetooth".into()));let loss=tokio::time::Instant::now();
        let inner=e.inner.clone();let path=full.clone();let entry=entry.clone();
        let work=tokio::spawn(async move{inner.ensure_blob(&share,"p",&path,&entry).await});
        for _ in 0..100_000{if c.fetch_calls.load(Ordering::Relaxed)>0{break;}
            if work.is_finished(){panic!("fetch did not admit: {:?}",work.await);}tokio::task::yield_now().await;}
        assert!(c.fetch_calls.load(Ordering::Relaxed)>0,"bounded fetch admission");
        for _ in 0..10{tokio::time::advance(Duration::from_secs(1)).await;tokio::task::yield_now().await;}
        // The alternate transport becomes able to return its authenticated receipt. The
        // production watchdog, not this fixture, must apply it and resume pending work.
        c.probe_result.store(1,Ordering::Relaxed);
        for _ in 0..10{tokio::time::advance(Duration::from_secs(1)).await;for _ in 0..8{tokio::task::yield_now().await;}}
        let result=tokio::time::timeout(Duration::from_secs(10),work).await.unwrap().unwrap().unwrap();assert_eq!(result.to_hex().to_string(),hash);assert!(loss.elapsed()<Duration::from_secs(28));
        assert_eq!(c.fetch_calls.load(Ordering::Relaxed),2);assert_eq!(c.fetch_drops.load(Ordering::Relaxed),1);
        assert!(e.inner.store.is_complete(result).await);
    });e.close();
}

#[test]
fn periodic_admission_cannot_replace_active_recovery_or_reset_its_deadline(){
    let c=Arc::new(Control::default());c.probe_result.store(3,Ordering::Relaxed);let (_dir,e)=paused_engine(c);add_peer(&e.inner,"peer","peer",false);
    e.rt.block_on(async{
        e.inner.network.store(true,Ordering::Relaxed);let epoch=e.inner.run.lock().unwrap().connector.clone();
        e.inner.launch_route_check(epoch.clone(),tokio::time::Instant::now()+Duration::from_secs(12),false);
        let owner=e.inner.route_task.lock().unwrap().as_ref().unwrap().id();
        e.inner.launch_route_check(epoch,tokio::time::Instant::now()+Duration::from_secs(28),false);
        assert_eq!(e.inner.route_task.lock().unwrap().as_ref().unwrap().id(),owner,"later admission must not restart original action clock");
    });e.close();
}

#[cfg(feature="bluetooth")]
#[test]
fn actual_bridge_lifecycle_wakes_recovery_while_round_is_owned_without_duplicate_callbacks(){
    let c=Arc::new(Control::default());c.probe_result.store(1,Ordering::Relaxed);let (_dir,e)=engine(c.clone());add_peer(&e.inner,"peer","peer",false);
    let bridge=cache_rns::bluetooth::AndroidBleBridge::new();let calls=Arc::new(AtomicU64::new(0));let count=calls.clone();let weak=Arc::downgrade(&e.inner);
    bridge.set_connector_observer(Arc::new(move|at|{count.fetch_add(1,Ordering::Relaxed);if let Some(inner)=weak.upgrade(){inner.connector_changed(at);}}));
    e.rt.block_on(async{
        let _round=e.inner.round.lock().await;e.inner.network.store(true,Ordering::Relaxed);
        assert!(bridge.link_up(7,[2,0,0,0,0,7],None,true));bridge.disconnected(7);
        for _ in 0..100{bridge.disconnected(7);}
        assert_eq!(calls.load(Ordering::Relaxed),2,"only real admission/removal reaches engine ingress");
        tokio::time::timeout(Duration::from_secs(2),async{loop{if e.inner.run.lock().unwrap().peers.get("peer").is_some_and(|peer|peer.connection_state==ConnectionState::Connected){break;}tokio::task::yield_now().await;}}).await.unwrap();
        assert!(c.probe_calls.load(Ordering::Relaxed)>0);assert!(e.inner.round.try_lock().is_err());
    });e.close();
}

#[test]
fn healthy_medium_verified_windows_continue_beyond_120_seconds_without_false_stall(){
    let c=Arc::new(Control::default());c.hold.store(true,Ordering::Relaxed);
    let source_dir=tempfile::tempdir().unwrap();let source=Store::open(source_dir.path(),Default::default()).unwrap();let data=vec![0x6b;3*1024*1024];let added=source.add_bytes(&data).unwrap();*c.window_source.lock().unwrap()=Some(source);
    let (_dir,e)=paused_engine(c.clone());add_peer(&e.inner,"peer","Display name",false);let hash=added.hash.to_hex().to_string();
    let entry:Entry=serde_json::from_value(json!({"hash":hash,"size":data.len(),"ver":{"at":1,"by":"peer"}})).unwrap();let remote:RemoteIndex=serde_json::from_value(json!({"name":"peer","shares":[{"id":"s","name":"s","index":{"files":{"p":entry.clone()}}}]})).unwrap();e.inner.run.lock().unwrap().peers.entry("peer".into()).or_default().index=Some(remote);
    let share=Share::new("s".into(),"s".into(),e.inner.dir.clone());let full=e.inner.dir.join("p");
    e.rt.block_on(async{
        let _round=e.inner.round.lock().await;e.inner.network.store(true,Ordering::Relaxed);e.inner.contact("peer",Some("bluetooth".into()));let began=tokio::time::Instant::now();
        let inner=e.inner.clone();let work=tokio::spawn(async move{inner.ensure_blob(&share,"p",&full,&entry).await});
        for _ in 0..100_000{if c.fetch_calls.load(Ordering::Relaxed)>0{break;}
            if work.is_finished(){panic!("early fetch result: {:?}",work.await);}tokio::task::yield_now().await;}
        assert!(c.fetch_calls.load(Ordering::Relaxed)>0);
        // 256KiB/13s is above20KB/s. Each event imports a real Bao proof before it advances.
        for _ in 0..160{tokio::time::advance(Duration::from_secs(1)).await;for _ in 0..8{tokio::task::yield_now().await;}}
        let complete=tokio::time::timeout(Duration::from_secs(10),work).await.unwrap().unwrap().unwrap();assert_eq!(complete,added.hash);assert!(began.elapsed()>Duration::from_secs(120));assert_eq!(c.fetch_calls.load(Ordering::Relaxed),1);assert!(e.inner.store.is_complete(complete).await);assert_eq!(e.inner.run.lock().unwrap().peers["peer"].connection_state,ConnectionState::Connected);
    });e.close();
}

#[test]
fn newer_old_carrier_progress_does_not_starve_authenticated_superior_file_promotion(){
    let (_dir,e)=paused_engine(Arc::new(Control::default()));add_peer(&e.inner,"peer","peer",false);
    e.rt.block_on(async{
        e.inner.contact("peer",Some("bluetooth".into()));
        e.inner.run.lock().unwrap().transfer=Some(Transfer{share_id:"s".into(),share:"s".into(),path:"p".into(),size:100,done:50,from:vec!["Display name".into()],provider_ids:vec!["peer".into()],progress_observed:tokio::time::Instant::now(),verified_at_ms:Some(now_ms()),via:Some("bluetooth".into())});
        let ticket=e.inner.contact_ticket("peer");
        let candidate=transport::RouteProbe::observed(Some("direct".into())).file_change(true);
        let prior=e.inner.run.lock().unwrap().peers["peer"].file_epoch.clone();
        tokio::time::advance(Duration::from_secs(1)).await;e.inner.contact("peer",Some("bluetooth".into()));
        let newest=e.inner.run.lock().unwrap().peers["peer"].contact_observed;
        e.inner.apply_probe("peer",&ticket,candidate);
        let run=e.inner.run.lock().unwrap();let peer=&run.peers["peer"];
        assert!(!Arc::ptr_eq(&prior,&peer.file_epoch),"valid superior candidate must release pending file despite newer old-carrier progress");
        assert_eq!(peer.contact_observed,newest);assert_eq!(peer.via.as_deref(),Some("bluetooth"),"older candidate receipt cannot masquerade as newer health timestamp");
    });e.close();
}

#[test]
fn proof_expiry_is_not_serialized_behind_a_pending_auth_attempt(){
    let c=Arc::new(Control::default());c.probe_result.store(3,Ordering::Relaxed);let (_dir,e)=paused_engine(c);add_peer(&e.inner,"peer","peer",false);
    e.rt.block_on(async{
        let _round=e.inner.round.lock().await;e.inner.contact("peer",Some("bluetooth".into()));e.inner.network.store(true,Ordering::Relaxed);
        for _ in 0..29{tokio::time::advance(Duration::from_secs(1)).await;for _ in 0..8{tokio::task::yield_now().await;}}
        assert_eq!(e.inner.run.lock().unwrap().peers["peer"].connection_state,ConnectionState::Checking,"no fresh proof within display envelope; pendingattempt cannot keep Connected");
    });e.close();
}

#[cfg(all(feature="bluetooth",not(all(target_os="linux",feature="linux-bluetooth"))))]
#[test]
fn actual_app_policy_enable_keeps_bluetooth_and_hot_entries_disable_revokes_old_node(){
    let dir=tempfile::tempdir().unwrap();
    let e=SyncEngine::open(serde_json::from_value(json!({"dir":dir.path(),"reticulum":true,"rns_interfaces":{},"interval_secs":600})).unwrap()).unwrap();
    e.call("set_policy",&json!({"ip_network":false})).unwrap();
    let first=e.call("bluetooth_start",&json!({})).unwrap()["handle"].as_u64().unwrap();
    assert!(cache_rns::bluetooth::android_bridge(first).is_some());
    let listener=std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    e.call("entry_point_set",&json!({"host":"127.0.0.1","port":listener.local_addr().unwrap().port(),"on":true})).unwrap();
    assert_eq!(e.call("entry_points",&json!({})).unwrap()["entries"][0]["status"],"not_running");
    // Exact app order: connector notification, then current policy computation.
    e.call("network_changed",&json!({})).unwrap();
    e.call("set_policy",&json!({"ip_network":true})).unwrap();
    assert_eq!(e.call("bluetooth_status",&json!({})).unwrap()["handle"].as_u64(),Some(first),"IP availability must not drop existing BT before auth");
    assert!(cache_rns::bluetooth::android_bridge(first).is_some());
    assert_ne!(e.call("entry_points",&json!({})).unwrap()["entries"][0]["status"],"not_running","existing entry API attaches without node restart");
    e.call("set_policy",&json!({"ip_network":false})).unwrap();
    // Losing IP detaches the entry points from the running node: no restart, so the Bluetooth session is the same one.
    assert_eq!(e.call("bluetooth_status",&json!({})).unwrap()["handle"].as_u64(),Some(first),"denying IP must not drop Bluetooth");
    assert!(cache_rns::bluetooth::android_bridge(first).is_some());
    assert_eq!(e.call("entry_points",&json!({})).unwrap()["entries"][0]["status"],"not_running");
    e.close();
}

#[test]
fn initial_authenticated_affinity_does_not_cancel_same_route_metadata() {
    let (_dir,e)=engine(Arc::new(Control::default()));
    e.inner.contact("peer",Some("reticulum".into()));
    let ticket=e.inner.contact_ticket("peer");
    e.inner.apply_probe("peer",&ticket,transport::RouteProbe::observed(Some("reticulum".into())).file_change(true));
    e.rt.block_on(async {
        assert_eq!(e.inner.current_metadata_step(&ticket,async {42}).await,Some(42),"initial affinity is not a superseding carrier");
    });
    e.close();
}

#[test]
fn authenticated_liveness_does_not_renew_cached_fetching_metadata() {
    let (_dir,e)=engine(Arc::new(Control::default()));
    let index:RemoteIndex=serde_json::from_value(json!({"name":"peer","shares":[],"fetching":{"share":"s","size":100,"done":10}})).unwrap();
    {
        let mut run=e.inner.run.lock().unwrap();let peer=run.peers.entry("peer".into()).or_default();
        peer.index=Some(index);peer.index_received_at=Some(now_ms()-SUMMARY_FETCHING_FOR.as_millis() as u64-1);
    }
    e.inner.contact("peer",Some("reticulum".into()));
    let run=e.inner.run.lock().unwrap();let peer=&run.peers["peer"];
    assert!(peer.last_seen.is_some_and(|at|now_ms()-at<1000));
    assert!(e.inner.fetching_by("peer",peer.index.as_ref(),peer.index_received_at).is_none());
    drop(run);e.close();
}

#[test]
fn unconfirmed_reticulum_pairing_is_not_probed_before_confirmation() {
    let c=Arc::new(Control::default());c.probe_result.store(1,Ordering::Relaxed);
    let (_dir,e)=paused_engine(c.clone());add_peer(&e.inner,"peer","peer",true);
    e.inner.saved.lock().unwrap().peers[0].rns=Some(RnsPeer{dest:"00".repeat(16)});
    // Let background tasks consume their initial offline tick. This fixture
    // owns explicit admissions; no virtual time advances during either check.
    e.rt.block_on(async {for _ in 0..8 {tokio::task::yield_now().await;}});
    e.inner.network.store(true,Ordering::Relaxed);
    e.rt.block_on(async {
        // Successful route checks wake ordinary sync work. Keep that unrelated
        // rejecting fixture transport behind the real round mutex; route checks
        // must still run independently of it.
        let _round=e.inner.round.lock().await;
        for expected in [0,1] {
            if expected==1 {e.inner.confirm_peer("peer");}
            let epoch=e.inner.run.lock().unwrap().connector.clone();
            e.inner.launch_route_check(epoch,tokio::time::Instant::now()+Duration::from_secs(2),false);
            // Keep the in-flight handle installed until completion, preserving
            // the production single-check admission guard.
            while !e.inner.route_task.lock().unwrap().as_ref().unwrap().is_finished() {
                tokio::task::yield_now().await;
            }
            let task=e.inner.route_task.lock().unwrap().take().unwrap();
            task.await.unwrap();
            assert_eq!(c.probe_calls.load(Ordering::Relaxed),expected);
        }
    });
    e.close();
}

/// Uses the actual publication/consumer path and real Bao imports; the fixed stream
/// contains heartbeats, a duplicate proof notice, an unknown carrier and a retired epoch.
#[cfg(feature="diagnostics")]
pub(super) fn verified_progress_consumer_fixture() {
    let control=Arc::new(Control::default());control.diagnostic_verified.store(true,Ordering::Relaxed);
    let source_dir=tempfile::tempdir().unwrap();let source=Store::open(source_dir.path(),Default::default()).unwrap();
    let data=vec![0x45;768*1024];let added=source.add_bytes(&data).unwrap();*control.window_source.lock().unwrap()=Some(source);
    let (_dir,e)=paused_engine(control.clone());*control.diagnostic_owner.lock().unwrap()=Arc::downgrade(&e.inner);
    add_peer(&e.inner,"PRIVATE_PROVIDER","PRIVATE_DISPLAY",false);
    let entry:Entry=serde_json::from_value(json!({"hash":added.hash.to_hex().to_string(),"size":data.len(),"ver":{"at":1,"by":"PRIVATE_PROVIDER"}})).unwrap();
    let remote:RemoteIndex=serde_json::from_value(json!({"name":"PRIVATE_PROVIDER","shares":[{"id":"PRIVATE_SHARE","name":"PRIVATE_NAME","index":{"files":{"PRIVATE_FILE":entry.clone()}}}]})).unwrap();
    e.inner.run.lock().unwrap().peers.entry("PRIVATE_PROVIDER".into()).or_default().index=Some(remote);
    let folder = e.inner.dir.join("PRIVATE_FOLDER");
    std::fs::create_dir(&folder).unwrap();
    let destination = folder.join("PRIVATE_FILE");
    e.rt.block_on(async {
        let _round = e.inner.round.lock().await;
        e.inner.upsert_share("PRIVATE_SHARE", "PRIVATE_NAME".into(), folder).unwrap();
        let share = e.inner.saved.lock().unwrap().shares[0].clone();
        e.inner.network.store(true, Ordering::Relaxed);
        assert!(e.inner.fetch(&share,"PRIVATE_FILE",entry,false,"PRIVATE_PROVIDER").await.unwrap());
        assert!(e.inner.store.is_complete(added.hash).await);
    });
    assert_eq!(std::fs::read(destination).unwrap(),data);
    assert_eq!(control.fetch_calls.load(Ordering::Relaxed),2,"retired epoch requeues without discarding verified chunks");
    e.close();
}

// F6 fixture uses the existing Transport injection boundary, with the real MultiTransport.
pub(super) fn reproduction_engine_with_transport(net:Arc<dyn Transport>)->(tempfile::TempDir,SyncEngine){
    let c=Arc::new(Control::default());*c.override_net.lock().unwrap()=Some(net);engine(c)
}

// Measurement may establish a link and wait for its signed reply. That time is
// part of the retry hold, not a reason to start the entire hold over afterward.
#[test]
fn retry_hold_includes_measurement_setup_at_every_backoff_step() {
    let c=Arc::new(Control::default());c.hold.store(true,Ordering::Relaxed);c.measure_hold.store(true,Ordering::Relaxed);
    let dir=tempfile::tempdir().unwrap();CONTROL.with(|slot|*slot.borrow_mut()=Some(c.clone()));
    let opened=SyncEngine::open(serde_json::from_value(json!({"dir":dir.path(),"reticulum":false,"interval_secs":600,"resume_check_ms":50,"resume_hold_ms":100,"resume_backoff_max_ms":300})).unwrap());
    CONTROL.with(|slot|*slot.borrow_mut()=None);let e=opened.unwrap();e.inner.network.store(false,Ordering::Relaxed);add_peer(&e.inner,"peer","peer",false);
    e.rt.block_on(async {
        let _round=e.inner.round.lock().await;
        e.inner.waiting.lock().unwrap().insert(("peer".into(),"share".into(),String::new()),1);
        e.inner.network.store(true,Ordering::Relaxed);
        for (step,hold_ms) in [100,200,300,300,300].into_iter().enumerate() {
            tokio::time::timeout(Duration::from_secs(2),async {while c.measure_calls.load(Ordering::Relaxed)<step as u64+1 {tokio::task::yield_now().await;}}).await.unwrap();
            // The real production watcher is suspended inside Transport::measure.
            // This state assertion is independent of OS scheduling or timer jitter.
            let anchor=e.inner.resume_since.lock().unwrap().get("peer").copied();
            assert!(anchor.is_some(),"retry hold must begin before awaiting link measurement; cancel step {step}");
            assert_eq!(e.inner.resume_hold_for("peer"),Duration::from_millis(hold_ms));
            tokio::time::sleep(Duration::from_millis(hold_ms+20)).await;
            assert!(anchor.unwrap().elapsed()>=Duration::from_millis(hold_ms));
            c.measure_release.notify_one();
            tokio::time::timeout(Duration::from_secs(2),async {while !e.inner.resume_trial.lock().unwrap().contains("peer") {tokio::task::yield_now().await;}}).await.unwrap();
            assert!(e.inner.resume_since.lock().unwrap().get("peer").is_none_or(|next|*next>anchor.unwrap()),"the original hold was consumed, even if the next timer poll has begun another hold");
            e.inner.note_slow_cancel("peer");
            assert_eq!(e.inner.resume_cancels.lock().unwrap().get("peer"),Some(&(step as u32+1)));
        }
        e.inner.network.store(false,Ordering::Relaxed);
    });e.close();
}


/// The retry timer must still run while the original signed measurement waits
/// for its reply. In particular, firing a retry must not cancel that work or
/// restart an authentication budget merely to satisfy the retry timer.
#[test]
fn retry_hold_expires_while_the_original_measurement_stays_pending() {
    let c=Arc::new(Control::default());c.hold.store(true,Ordering::Relaxed);c.measure_hold.store(true,Ordering::Relaxed);
    let dir=tempfile::tempdir().unwrap();CONTROL.with(|slot|*slot.borrow_mut()=Some(c.clone()));
    let opened=SyncEngine::open(serde_json::from_value(json!({"dir":dir.path(),"reticulum":false,"interval_secs":600,"resume_check_ms":50,"resume_hold_ms":100,"resume_backoff_max_ms":300})).unwrap());
    CONTROL.with(|slot|*slot.borrow_mut()=None);let e=opened.unwrap();e.inner.network.store(false,Ordering::Relaxed);add_peer(&e.inner,"peer","peer",false);
    e.rt.block_on(async {
        let _round=e.inner.round.lock().await;
        e.inner.waiting.lock().unwrap().insert(("peer".into(),"share".into(),String::new()),1);
        e.inner.network.store(true,Ordering::Relaxed);
        tokio::time::timeout(Duration::from_secs(2),async {while c.measure_calls.load(Ordering::Relaxed)==0 {tokio::task::yield_now().await;}}).await.unwrap();
        for (step,hold_ms) in [100,200,300,300,300].into_iter().enumerate() {
            assert_eq!(e.inner.resume_hold_for("peer"),Duration::from_millis(hold_ms));
            let started=Instant::now();
            let mut anchor=None;
            tokio::time::timeout(Duration::from_secs(2),async {
                loop {
                    if anchor.is_none() {anchor=e.inner.resume_since.lock().unwrap().get("peer").copied();}
                    if e.inner.resume_trial.lock().unwrap().contains("peer") {break;}
                    tokio::task::yield_now().await;
                }
            }).await.expect("expired retry hold is independent of a still-pending measurement");
            assert_eq!(c.measure_calls.load(Ordering::Relaxed),1,"do not replace/restart the pending measurement");
            assert_eq!(c.measure_completed.load(Ordering::Relaxed),0,"no measurement reply has been supplied");
            let anchor=anchor.expect("observed the allowed hold before its fire");
            assert!(e.inner.resume_since.lock().unwrap().get("peer").is_none_or(|next|*next>anchor),"this hold was consumed even if another poll has already begun the next hold");
            e.inner.note_slow_cancel("peer");
            assert_eq!(e.inner.resume_cancels.lock().unwrap().get("peer"),Some(&(step as u32+1)));
            eprintln!("pending measurement retry step={step} hold_ms={hold_ms} observed_ms={}",started.elapsed().as_millis());
        }
        c.measure_release.notify_one();
        tokio::time::timeout(Duration::from_secs(2),async {while c.measure_completed.load(Ordering::Relaxed)==0 {tokio::task::yield_now().await;}}).await.unwrap();
        assert_eq!(c.measure_calls.load(Ordering::Relaxed),1,"original authentication work completed rather than being cancelled at the hold");
        e.inner.network.store(false,Ordering::Relaxed);
    });e.close();
}


#[test]
fn pending_measurement_preserves_disallowed_class_and_fresh_route_resets() {
    let c=Arc::new(Control::default());c.measure_hold.store(true,Ordering::Relaxed);
    let dir=tempfile::tempdir().unwrap();CONTROL.with(|slot|*slot.borrow_mut()=Some(c.clone()));
    let opened=SyncEngine::open(serde_json::from_value(json!({"dir":dir.path(),"reticulum":false,"interval_secs":600,"resume_check_ms":50,"resume_hold_ms":100,"resume_backoff_max_ms":300})).unwrap());
    CONTROL.with(|slot|*slot.borrow_mut()=None);let e=opened.unwrap();e.inner.network.store(false,Ordering::Relaxed);add_peer(&e.inner,"peer","peer",false);
    e.rt.block_on(async {
        let _round=e.inner.round.lock().await;
        e.inner.waiting.lock().unwrap().insert(("peer".into(),"share".into(),String::new()),1);
        e.inner.resume_cancels.lock().unwrap().insert("peer".into(),3);
        e.inner.network.store(true,Ordering::Relaxed);
        tokio::time::timeout(Duration::from_secs(2),async {while c.measure_calls.load(Ordering::Relaxed)==0 {tokio::task::yield_now().await;}}).await.unwrap();
        tokio::time::sleep(Duration::from_millis(350)).await;
        assert!(!e.inner.resume_since.lock().unwrap().contains_key("peer"),"disallowed class never accumulates an allowed hold");
        assert!(!e.inner.resume_trial.lock().unwrap().contains("peer"),"pending measurement must not bypass the class policy");
        assert_eq!(e.inner.resume_cancels.lock().unwrap().get("peer"),Some(&3));
        c.hold.store(true,Ordering::Relaxed);
        c.interface_gen.store(1,Ordering::Relaxed);
        tokio::time::timeout(Duration::from_secs(2),async {while !e.inner.resume_trial.lock().unwrap().contains("peer") {tokio::task::yield_now().await;}}).await.unwrap();
        assert!(!e.inner.resume_cancels.lock().unwrap().contains_key("peer"),"a fresh interface resets the backoff even during a pending measurement");
        tokio::time::timeout(Duration::from_secs(2),async {while c.measure_calls.load(Ordering::Relaxed)<2 {tokio::task::yield_now().await;}}).await.unwrap();
        tokio::time::timeout(Duration::from_secs(2),async {while c.measure_active.load(Ordering::Relaxed)!=1 {tokio::task::yield_now().await;}}).await.unwrap();
        assert_eq!(c.measure_active.load(Ordering::Relaxed),1,"the obsolete interface's measurement was cancelled");
        assert_eq!(c.measure_completed.load(Ordering::Relaxed),0);
        e.inner.note_slow_cancel("peer");
        assert_eq!(e.inner.resume_cancels.lock().unwrap().get("peer"),Some(&1));
        c.measure_fresh.store(true,Ordering::Relaxed);c.measure_release.notify_one();
        tokio::time::timeout(Duration::from_secs(2),async {while c.measure_completed.load(Ordering::Relaxed)==0 || !e.inner.resume_trial.lock().unwrap().contains("peer") {tokio::task::yield_now().await;}}).await.unwrap();
        assert!(!e.inner.resume_cancels.lock().unwrap().contains_key("peer"),"the completed original measurement still reports a genuinely new link");
        e.inner.network.store(false,Ordering::Relaxed);
    });e.close();
}


/// Virtual time fixes the ordering: an old measurement completes with `fresh`,
/// then the owner changes, then the real watcher polls it. No late result may
/// end the current backoff. Other cases keep the measurement genuinely pending.
#[test]
fn retry_measurements_are_owned_by_network_peer_connector_and_lifetime() {
    for cause in ["network","connector","interface","removed","stop"] {
        let c=Arc::new(Control::default());c.measure_hold.store(true,Ordering::Relaxed);
        let (_dir,e)=paused_engine(c.clone());add_peer(&e.inner,"peer","peer",false);
        e.rt.block_on(async {
            let _round=e.inner.round.lock().await;
            e.inner.waiting.lock().unwrap().insert(("peer".into(),"share".into(),String::new()),1);
            e.inner.resume_cancels.lock().unwrap().insert("peer".into(),3);
            e.inner.network.store(true,Ordering::Relaxed);
            for _ in 0..8 {tokio::task::yield_now().await;}
            tokio::time::advance(Duration::from_secs(5)).await;
            for _ in 0..8 {tokio::task::yield_now().await;}
            assert_eq!(c.measure_calls.load(Ordering::Relaxed),1,"{cause}: one pending measure");
            assert_eq!(c.measure_active.load(Ordering::Relaxed),1);
            if cause=="connector" || cause=="interface" {
                c.measure_fresh.store(true,Ordering::Relaxed);c.measure_release.notify_one();
                for _ in 0..8 {tokio::task::yield_now().await;}
                assert_eq!(c.measure_completed.load(Ordering::Relaxed),1,"old result is completed but not polled by the sleeping watcher");
            }
            match cause {
                "network"=>e.inner.network.store(false,Ordering::Relaxed),
                "connector"=>e.inner.run.lock().unwrap().connector=Arc::new(()),
                "interface"=>{c.interface_gen.store(1,Ordering::Relaxed);},
                "removed"=>e.inner.waiting.lock().unwrap().clear(),
                "stop"=>e.inner.stop.store(true,Ordering::Relaxed),
                _=>unreachable!(),
            }
            tokio::time::advance(Duration::from_secs(5)).await;
            for _ in 0..8 {tokio::task::yield_now().await;}
            assert_eq!(c.measure_active.load(Ordering::Relaxed),if cause=="connector" || cause=="interface" {1}else{0},"{cause}: only a current owner's work may remain");
            if cause=="connector" {assert_eq!(e.inner.resume_cancels.lock().unwrap().get("peer"),Some(&3),"old fresh reply cannot reset replacement connector's backoff");}
            if cause=="interface" {assert!(!e.inner.resume_cancels.lock().unwrap().contains_key("peer"),"the actual new interface still resets backoff independently");}
            if cause=="connector" || cause=="interface" {assert_eq!(c.measure_calls.load(Ordering::Relaxed),2);}
            assert!(!e.inner.resume_trial.lock().unwrap().contains("peer"),"{cause}: class is still disallowed");
            e.inner.network.store(false,Ordering::Relaxed);
        });e.close();
        assert_eq!(c.measure_active.load(Ordering::Relaxed),0,"{cause}: engine close drops the last owned measurement");
    }
}


#[test]
fn deadline_observer_identity_witness() {
    let c=Arc::new(Control::default());c.probe_result.store(3,Ordering::Relaxed);
    let (_dir,e)=paused_engine(c.clone());add_peer(&e.inner,"peer","peer",false);
    e.rt.block_on(async {
        for _ in 0..16 {tokio::task::yield_now().await;}
        let _round=e.inner.round.lock().await;
        e.inner.network.store(true,Ordering::Relaxed);
        let start=tokio::time::Instant::now();e.inner.recheck_routes(true);
        let admitted=e.inner.route_task.lock().unwrap().as_ref().unwrap().abort_handle();
        let mut first_finished=None;
        for _ in 0..28 {
            tokio::time::advance(Duration::from_secs(1)).await;
            for _ in 0..32 {tokio::task::yield_now().await;}
            if admitted.is_finished() && first_finished.is_none() {first_finished=Some(start.elapsed());}
        }
        let completed=first_finished.expect("the original production check finishes by its unchanged28s deadline");
        assert!(completed>=Duration::from_secs(12) && completed<Duration::from_secs(30));
        // Leave production liveness enabled and let its next2s tick admit a
        // periodic check before the delayed fixture observer reads the slot.
        tokio::time::advance(Duration::from_secs(2)).await;
        for _ in 0..32 {tokio::task::yield_now().await;}
        let slot=e.inner.route_task.lock().unwrap().as_ref().unwrap().abort_handle();
        assert_ne!(slot.id(),admitted.id(),"actual production liveness replaced the completed handle");
        assert!(!slot.is_finished());assert!(admitted.is_finished());
        assert!(c.probe_calls.load(Ordering::Relaxed)>=2);
        let run=e.inner.run.lock().unwrap();assert_eq!(run.peers["peer"].connection_state,ConnectionState::Checking);assert_eq!(run.peers["peer"].last_seen,None);drop(run);
        eprintln!("DEADLINE_IDENTITY original={} completed_at_ms={} original_finished={} replacement={} replacement_finished={} observed_at_ms={} calls={}",admitted.id(),completed.as_millis(),admitted.is_finished(),slot.id(),slot.is_finished(),start.elapsed().as_millis(),c.probe_calls.load(Ordering::Relaxed));
        let observed_finished=admitted.is_finished();
        assert!(observed_finished,"the deadline observer must report completion of its admitted attempt, not the later periodic slot");
    });e.close();
}

/// Approved Bluetooth change: a Bluetooth link reads Medium, which carries files up to 10 MiB, and never the big kinds (`bulk`).
#[test]
fn a_bluetooth_class_carries_photos_but_refuses_bulk_folders() {
    let c=Arc::new(Control::default());
    let dir=tempfile::tempdir().unwrap();CONTROL.with(|slot|*slot.borrow_mut()=Some(c));
    let opened=SyncEngine::open(serde_json::from_value(json!({"dir":dir.path(),"reticulum":false,"interval_secs":600,"bulk":["library","libraries","models","maps","regions","videos"]})).unwrap());
    CONTROL.with(|slot|*slot.borrow_mut()=None);let e=opened.unwrap();
    let ble=transport::Speed::Medium;
    assert!(e.inner.class_allows(ble,"photos",1024*1024),"a 1 MB photo goes over Bluetooth");
    assert!(e.inner.class_allows(ble,"photos",10*1024*1024),"up to 10 MiB");
    assert!(!e.inner.class_allows(ble,"photos",10*1024*1024+1),"not more than 10 MiB");
    for folder in ["library","libraries","models","maps","regions","videos"] {assert!(!e.inner.class_allows(ble,folder,1024),"{folder} never goes over Bluetooth");}
    assert!(e.inner.class_allows(transport::Speed::Fast,"maps",1<<30),"Wi-Fi carries them");
    e.close();
}

/// Approved change D: a change of the usable network wakes the resume watcher and ends the backoff, though the hold is long and the
/// node's own interfaces did not change.
#[test]
fn a_network_change_wakes_resume_and_ends_the_backoff() {
    let c=Arc::new(Control::default());c.hold.store(true,Ordering::Relaxed);
    let dir=tempfile::tempdir().unwrap();CONTROL.with(|slot|*slot.borrow_mut()=Some(c.clone()));
    let opened=SyncEngine::open(serde_json::from_value(json!({"dir":dir.path(),"reticulum":false,"interval_secs":600,"resume_check_ms":50,"resume_hold_ms":600000,"resume_backoff_max_ms":600000})).unwrap());
    CONTROL.with(|slot|*slot.borrow_mut()=None);let e=opened.unwrap();e.inner.network.store(false,Ordering::Relaxed);add_peer(&e.inner,"peer","peer",false);
    e.rt.block_on(async {
        let _round=e.inner.round.lock().await;
        e.inner.waiting.lock().unwrap().insert(("peer".into(),"share".into(),"photo.jpg".into()),1);
        e.inner.resume_cancels.lock().unwrap().insert("peer".into(),3);
        e.inner.network.store(true,Ordering::Relaxed);
        tokio::time::sleep(Duration::from_millis(400)).await;
        assert!(!e.inner.resume_trial.lock().unwrap().contains("peer"),"the long hold keeps it waiting");
        assert_eq!(e.inner.resume_cancels.lock().unwrap().get("peer"),Some(&3));
        e.inner.note_network_change();
        tokio::time::timeout(Duration::from_secs(2),async {while !e.inner.resume_trial.lock().unwrap().contains("peer") {tokio::task::yield_now().await;}}).await.expect("a network change starts the retry at once");
        assert!(!e.inner.resume_cancels.lock().unwrap().contains_key("peer"),"and ends the backoff");
        e.inner.network.store(false,Ordering::Relaxed);
    });e.close();
}
