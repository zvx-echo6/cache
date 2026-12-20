use super::*;
use std::sync::atomic::Ordering;
struct Answer;
impl Handler for Answer {
 fn request(&self,_:Asker,_:&str,_:Vec<u8>)->BoxFut<Result<Vec<u8>>>{Box::pin(async{Ok(b"ok".to_vec())})}
 fn notify(&self,_:PublicKey,_:Vec<u8>){}
}
async fn pair()->(RnsNode,RnsNode,PublicKey,Arc<SetupTest>){
 let ka=SecretKey::generate();let kb=SecretKey::generate();
 let port=std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
 let cfg=|k:&SecretKey,p:&SecretKey,i:Iface|Config{device:k.clone(),interfaces:vec![i],peers:vec![(p.public(),Some(destination_for(p).unwrap()))],wifi_group:None,paths:vec!["/x".into()],open_paths:vec![],max_bytes:1024,blobs:None,pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false};
 let a=RnsNode::start(cfg(&ka,&kb,Iface::TcpListen(format!("127.0.0.1:{port}"))),Arc::new(Answer)).await.unwrap();
 let b=RnsNode::start(cfg(&kb,&ka,Iface::TcpConnect(format!("127.0.0.1:{port}"))),Arc::new(Answer)).await.unwrap();
 tokio::time::timeout(Duration::from_secs(10),async{while !b.reachable(&ka.public()){a.announce().await.unwrap();tokio::time::sleep(Duration::from_millis(50)).await;}}).await.unwrap();
 let hook=SetupTest::new(true);a.state.lock().unwrap().setup_test=Some(hook.clone());(a,b,ka.public(),hook)
}
#[tokio::test(flavor="multi_thread",worker_threads=4)]
async fn cancelled_probe_waiter_keeps_application_setup_and_cached_link(){
 let(a,b,peer,hook)=pair().await;
 let mut probe=Box::pin(b.contact_receipt(&peer,Duration::from_secs(5)));
 tokio::select!{_ = hook.entered.notified()=>{},r=&mut probe=>panic!("provider hello gate not reached: {r:?}")}
 let mut application=Box::pin(b.request(&peer,"/x",b"",Duration::from_secs(5)));
 std::future::poll_fn(|cx|{assert!(application.as_mut().poll(cx).is_pending());std::task::Poll::Ready(())}).await;
 drop(probe);hook.release.add_permits(1);
 let reply=tokio::time::timeout(Duration::from_secs(5),application).await.unwrap().unwrap();assert_eq!(reply,b"ok");
 assert_eq!(hook.calls.load(Ordering::SeqCst),1,"one shared authenticated setup, not an abandoned link plus a replacement");
 let link=b.state.lock().unwrap().link_to[peer.as_bytes()];
 assert_eq!(b.request(&peer,"/x",b"",Duration::from_secs(5)).await.unwrap(),b"ok");
 assert_eq!(b.state.lock().unwrap().link_to[peer.as_bytes()],link);assert_eq!(hook.calls.load(Ordering::SeqCst),1);
 a.stop();b.stop();
}

fn client_gate(node:&RnsNode)->Arc<SetupTest>{
 let mut hook=SetupTest::new(false);Arc::get_mut(&mut hook).unwrap().before_identify=true;
 node.state.lock().unwrap().setup_test=Some(hook.clone());hook
}

#[tokio::test(flavor="multi_thread",worker_threads=4)]
async fn last_waiter_cancellation_closes_established_unpublished_link(){
 let(a,b,peer,_)=pair().await;let hook=client_gate(&b);
 let mut request=Box::pin(b.request(&peer,"/x",b"",Duration::from_secs(5)));
 tokio::select!{_=hook.entered.notified()=>{},r=&mut request=>panic!("identify gate missed: {r:?}")}
 let link=hook.links.lock().unwrap()[0];
 let weak=Arc::downgrade(b.link_setups.lock().unwrap().get(peer.as_bytes()).unwrap());drop(request);
 assert!(weak.upgrade().is_none(),"retained future wakers do not keep a retired setup alive");
 assert!(b.handle.identify(link,b.my_identity).await.is_err(),"native link actually closed, not only unmapped");
 assert_eq!(b.setup_closes.load(Ordering::SeqCst),1);
 assert!(b.link_setups.lock().unwrap().is_empty());assert!(!b.state.lock().unwrap().link_via.contains_key(&link));
 a.stop();b.stop();
}

#[tokio::test(flavor="multi_thread",worker_threads=4)]
async fn identify_and_hello_errors_close_the_exact_unpublished_link(){
 for identity_error in [true,false]{
  let(a,b,peer,server)=pair().await;server.release.add_permits(1);
  if identity_error {let hook=SetupTest::new(false);hook.fail_identify.store(true,Ordering::SeqCst);b.state.lock().unwrap().setup_test=Some(hook);}
  else{server.reject.store(true,Ordering::SeqCst);}
  assert!(b.request(&peer,"/x",b"",Duration::from_secs(5)).await.is_err());
  assert_eq!(b.setup_closes.load(Ordering::SeqCst),1);assert!(b.state.lock().unwrap().link_to.is_empty());assert!(b.state.lock().unwrap().link_via.is_empty());
  a.stop();b.stop();
 }
}

#[tokio::test(flavor="multi_thread",worker_threads=4)]
async fn shutdown_peer_removal_and_relink_retire_owned_setup_without_replacing_l2(){
 for retirement in 0..3 {
  let(a,b,peer,server)=pair().await;let hook=client_gate(&b);
  let mut request=Box::pin(b.request(&peer,"/x",b"",Duration::from_secs(5)));
  tokio::select!{_=hook.entered.notified()=>{},r=&mut request=>panic!("identify gate missed: {r:?}")}
  let old=hook.links.lock().unwrap()[0];
  match retirement{0=>b.stop(),1=>b.set_peers(&[]),_=>b.relink(&peer)}
  assert!(request.await.is_err());assert_eq!(b.setup_closes.load(Ordering::SeqCst),1);assert!(b.link_setups.lock().unwrap().is_empty());
  if retirement==2 {
   b.state.lock().unwrap().setup_test=None;server.release.add_permits(1);
   assert_eq!(b.request(&peer,"/x",b"",Duration::from_secs(5)).await.unwrap(),b"ok");
   let replacement=b.state.lock().unwrap().link_to[peer.as_bytes()];assert_ne!(replacement,old);
   drop(NewSetupLink{handle:b.handle.clone(),state:b.state.clone(),link:old,committed:false,closes:b.setup_closes.clone()});
   assert_eq!(b.state.lock().unwrap().link_to[peer.as_bytes()],replacement);
   assert_eq!(b.request(&peer,"/x",b"",Duration::from_secs(5)).await.unwrap(),b"ok");
  }
  a.stop();b.stop();
 }
}

#[tokio::test(flavor="multi_thread",worker_threads=4)]
async fn joining_waiter_cannot_restart_the_original_setup_deadline(){
 let(a,b,peer,server)=pair().await;
 let started=tokio::time::Instant::now();let budget=Duration::from_millis(750);
 let mut probe=Box::pin(b.contact_receipt(&peer,budget));
 tokio::select!{_=server.entered.notified()=>{},r=&mut probe=>panic!("hello gate missed: {r:?}")}
 let mut app=Box::pin(b.request(&peer,"/x",b"",Duration::from_secs(5)));
 std::future::poll_fn(|cx|{assert!(app.as_mut().poll(cx).is_pending());std::task::Poll::Ready(())}).await;
 drop(probe);
 assert!(tokio::time::timeout_at(started+Duration::from_secs(2),app).await.unwrap().is_err());
 assert_eq!(server.calls.load(Ordering::SeqCst),1);assert_eq!(b.setup_closes.load(Ordering::SeqCst),1);
 server.release.add_permits(1);a.stop();b.stop();
}

#[test]
fn establish_diagnostics_preserve_only_exact_existing_categories(){
 use personal_rns::{SendError as E,engine::EstablishLinkFailure as F};
 assert_eq!(establish_failure_code(&E::NodeStopped),2);assert_eq!(establish_failure_code(&E::Busy),3);
 assert_eq!(establish_failure_code(&E::Failed(F::Timeout)),14);
 assert_eq!(establish_failure_code(&E::Failed(F::WriteFailed(personal_rns::routing::links::establish::WriteEstablishLinkRejection::Serialize))),12);
 assert_eq!(establish_failure_code(&E::Failed(F::Rejected(personal_rns::engine::EstablishLinkRejection::NoRouteToDestination))),0);
}

#[tokio::test(flavor="multi_thread",worker_threads=4)]
async fn last_waiter_cancelled_during_hello_closes_without_publishing(){
 let(a,b,peer,server)=pair().await;
 let mut request=Box::pin(b.request(&peer,"/x",b"",Duration::from_secs(5)));
 tokio::select!{_=server.entered.notified()=>{},r=&mut request=>panic!("hello gate missed: {r:?}")}
 let link=server.links.lock().unwrap()[0];drop(request);
 assert!(b.handle.identify(link,b.my_identity).await.is_err());
 assert_eq!(b.setup_closes.load(Ordering::SeqCst),1);assert!(!b.state.lock().unwrap().link_to.contains_key(peer.as_bytes()));
 server.release.add_permits(1);a.stop();b.stop();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn cancelling_a_group_hello_closes_each_unpublished_member_link() {
    for scoped in [false, true] {
        let (a, b, peer, server) = pair().await;
        b.set_members(&[(peer, rid_for(&a.device), vec![[1; 16]])]);
        // Member requests can spend 15 seconds refreshing the existing path
        // before they establish the link and send the hello.
        let timeout = Duration::from_secs(30);
        let mut request = Box::pin(async {
            if scoped {
                let policy = GroupRequestPolicy { current: &|| true, carries: &|_| true, pace: false };
                b.request_group_data(&peer, GROUP_SYNC_PATH_PREFIX, b"", timeout, policy)
                    .await.map(|(reply, _)| reply)
            } else {
                b.request_member(&peer, GROUP_ROSTER_PATH, b"", timeout).await
            }
        });
        tokio::select! {
            _ = server.entered.notified() => {}
            result = &mut request => panic!("member hello gate missed (scoped={scoped}): {result:?}"),
        }
        let link = server.links.lock().unwrap()[0];
        drop(request);
        server.release.add_permits(1);

        assert_eq!(b.setup_closes.load(Ordering::SeqCst), 1);
        assert!(b.handle.identify(link, b.my_identity).await.is_err());
        {
            let state = b.state.lock().unwrap();
            assert!(!state.group_links.contains_key(peer.as_bytes()));
            assert!(!state.link_via.contains_key(&link));
        }
        a.stop();
        b.stop();
    }
}

#[test]
fn in_flight_setup_wake_cannot_keep_retired_setup_owned() {
 struct BlockedWake {
  entered:std::sync::mpsc::SyncSender<()>,
  release:Arc<(Mutex<bool>,std::sync::Condvar)>,
 }
 impl std::task::Wake for BlockedWake {
  fn wake(self:Arc<Self>){self.wake_by_ref();}
  fn wake_by_ref(self:&Arc<Self>){
   self.entered.send(()).unwrap();
   let open=self.release.0.lock().unwrap();
   drop(self.release.1.wait_while(open,|open|!*open).unwrap());
  }
 }
 struct Owned(Arc<std::sync::atomic::AtomicBool>);
 impl Drop for Owned {fn drop(&mut self){self.0.store(true,Ordering::SeqCst);}}
 let closed=Arc::new(std::sync::atomic::AtomicBool::new(false));
 let owned=Owned(closed.clone());
 let captured=Arc::new(Mutex::new(None));let saved=captured.clone();
 let flight=SharedSetup::new(Arc::new(()),Box::pin(async move {
  let _owned=owned;
  std::future::poll_fn(move|cx|{*saved.lock().unwrap()=Some(cx.waker().clone());std::task::Poll::<Result<LinkId>>::Pending}).await
 }));
 let registry=Arc::new(Mutex::new(HashMap::new()));let peer=[7;32];
 registry.lock().unwrap().insert(peer,flight.clone());flight.users.store(1,Ordering::SeqCst);
 let waiter=SetupWaiter{registry:Arc::downgrade(&registry),peer,flight:flight.clone()};
 let (entered,ready)=std::sync::mpsc::sync_channel(1);
 let release=Arc::new((Mutex::new(false),std::sync::Condvar::new()));
 let waker=std::task::Waker::from(Arc::new(BlockedWake{entered,release:release.clone()}));
 let mut cx=std::task::Context::from_waker(&waker);assert!(flight.poll(&mut cx).is_pending());
 let weak=Arc::downgrade(&flight);let pending=captured.lock().unwrap().take().unwrap();
 let worker=std::thread::spawn(move||pending.wake());
 let observed=ready.recv_timeout(Duration::from_secs(5));
 drop(waiter);drop(flight);
 let no_owner=weak.upgrade().is_none();let future_closed=closed.load(Ordering::SeqCst);
 *release.0.lock().unwrap()=true;release.1.notify_all();worker.join().unwrap();
 observed.unwrap();
 assert!(registry.lock().unwrap().is_empty());
 assert!(future_closed,"last waiter still retires the actual construction future");
 assert!(no_owner,"an in-flight callback owns only waiter notifications, never the retired setup");
}
