//! Entry points (step 4): rnsds the person enters, added, switched off, edited and removed on the running node, with stand-in
//! rnsds (Prns transport nodes keyed with IFAC, on loopback) in place of the real thing. The real rnsd run is the `#[ignore]`d
//! test at the end, run by hand on cache-build-1.

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::Result;
use cache_rns::{
    destination_for, Asker, BoxFut, Config, EntryPoint, EntryState, Handler, Iface, RnsNode, RouteFrom, Via, DROP_REANNOUNCE_GAP,
};
use cache_store::keys::{PublicKey, SecretKey};
use personal_rns::interfaces::{IfacContext, IfacSize};
use personal_rns::prelude::*;

fn free_port() -> u16 {
    std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port()
}

#[derive(Default)]
struct Rec {
    closed: Mutex<Vec<PublicKey>>,
    moved: Mutex<Vec<(String, String, RouteFrom)>>,
}
impl Handler for Rec {
    fn request(&self, _: Asker, _: &str, body: Vec<u8>) -> BoxFut<Result<Vec<u8>>> {
        Box::pin(async move { Ok(body) })
    }
    fn notify(&self, _: PublicKey, _: Vec<u8>) {}
    fn link_closed(&self, peer: PublicKey, _: &str, _: Option<u64>, _: Option<u64>) {
        self.closed.lock().unwrap().push(peer);
    }
    fn route_moved(&self, _: PublicKey, now: &str, was: &str, from: RouteFrom) {
        self.moved.lock().unwrap().push((now.to_string(), was.to_string(), from));
    }
}

fn peer(k: &SecretKey) -> (PublicKey, Option<DestinationHash>) {
    (k.public(), Some(destination_for(k).unwrap()))
}

fn config(device: &SecretKey, interfaces: Vec<Iface>, peers: Vec<&SecretKey>) -> Config {
    Config {
        device: device.clone(),
        interfaces,
        peers: peers.into_iter().map(peer).collect(),
        wifi_group: None,
        paths: vec!["/x".to_string()],
        open_paths: vec![],
        max_bytes: 64 * 1024 * 1024,
        blobs: None,
        pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
    }
}

fn entry(id: &str, port: u16, name: Option<&str>, pass: Option<&str>, on: bool) -> EntryPoint {
    EntryPoint {
        id: id.to_string(),
        host: "127.0.0.1".to_string(),
        port,
        network_name: name.map(str::to_string),
        passphrase: pass.map(|p| Zeroizing::new(p.to_string())),
        on,
    }
}

async fn start(device: &SecretKey, interfaces: Vec<Iface>, peers: Vec<&SecretKey>) -> (RnsNode, Arc<Rec>) {
    let rec = Arc::new(Rec::default());
    let n = RnsNode::start(config(device, interfaces, peers), rec.clone()).await.unwrap();
    (n, rec)
}

/// A stand-in for an rnsd: a Prns node with transport on, the announces it hears recorded.
struct StandIn {
    heard: Arc<Mutex<Vec<DestinationHash>>>,
    stop: Option<tokio::sync::oneshot::Sender<()>>,
}

impl StandIn {
    /// A TCP server on `port`, keyed with IFAC `(name, passphrase)` when given; `chatty` makes it announce a destination of its own
    /// every second (so bytes keep arriving on a client's connection, as on an rnsd with traffic).
    fn server(port: u16, ifac: Option<(&str, &str)>, chatty: bool) -> StandIn {
        Self::spawn(Some(port), ifac.map(|(n, p)| (n.to_string(), p.to_string())), None, chatty)
    }

    /// A plain TCP client of `connect`, standing in for a device on a local network.
    fn client(connect: u16) -> StandIn {
        Self::spawn(None, None, Some(connect), false)
    }

    fn spawn(listen: Option<u16>, ifac: Option<(String, String)>, connect: Option<u16>, chatty: bool) -> StandIn {
        let heard: Arc<Mutex<Vec<DestinationHash>>> = Arc::default();
        let h2 = heard.clone();
        let (ready_tx, ready_rx) = std::sync::mpsc::channel();
        let (stop_tx, stop_rx) = tokio::sync::oneshot::channel::<()>();
        std::thread::Builder::new()
            .stack_size(32 * 1024 * 1024)
            .spawn(move || {
                let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
                let local = tokio::task::LocalSet::new();
                local.block_on(&rt, async move {
                    let destination = PreConfiguredDestination::Single {
                        resource_strategy: ResourceStrategy::AcceptNone,
                        maximum_request_bytes: Default::default(),
                        app_name: "cache-test",
                        aspects: &["standin"],
                        identity: try_generate_identity_secret().unwrap(),
                        announce_app_data: b"",
                        proof: ProofStrategy::ProveAll,
                        link_requests: LinkRequestPolicy::AcceptAll,
                        ratchet: RatchetPolicy::NoRatchets,
                        request_endpoints: ServeMyRequestEndpoints::No,
                    };
                    let mine = destination.destination_hash().unwrap();
                    let node = PrnsNode::new(PrnsNodeRecipe {
                        transport_identity: listen.map(|_| try_generate_identity_secret().unwrap()),
                        remote_control: RemoteControlService::Unavailable.into(),
                        pre_configured_destinations: [destination],
                        app_state: personal_rns::runtime::NoRemoteControlHostControls,
                        storage: GrowableHeap,
                        request_endpoints: request_endpoints![],
                        on_event: move |event, _state| {
                            if let PrnsEvent::Diagnostic(Diagnostic::AnnounceHeard { destination, .. }) = event {
                                h2.lock().unwrap().push(destination);
                            }
                        },
                        interfaces: move |node: &PrnsNodeHandle| {
                            if let Some(p) = connect {
                                node.attach(TcpClientInterface::new(format!("127.0.0.1:{p}")));
                            }
                        },
                        persistence: NoPersistence,
                    });
                    let handle = node.handle();
                    let _guard = if let Some(p) = listen {
                        let server = TcpServer::bind(format!("127.0.0.1:{p}")).await.unwrap();
                        Some(match ifac {
                            Some((n, k)) => {
                                let ctx = IfacContext::derive(Some(&n), Some(&k), IfacSize::WIDE).unwrap();
                                handle.supervise_with_ifac_name(server, ctx, Some(n))
                            }
                            None => handle.supervise(server),
                        })
                    } else {
                        None
                    };
                    if chatty {
                        let h = handle.clone();
                        tokio::task::spawn_local(async move {
                            loop {
                                tokio::time::sleep(Duration::from_secs(1)).await;
                                let _ = h
                                    .announce_now(AnnounceNow {
                                        destination: mine,
                                        target: AnnounceTarget::AllInterfaces,
                                        app_data: AnnounceAppData::Data(Default::default()),
                                    })
                                    .await;
                            }
                        });
                    }
                    ready_tx.send(()).unwrap();
                    tokio::select! {
                        _ = node.run() => {}
                        _ = stop_rx => {}
                    }
                });
            })
            .unwrap();
        ready_rx.recv().unwrap();
        StandIn { heard, stop: Some(stop_tx) }
    }

    /// How many times this stand-in heard an announce of `d`.
    fn heard_of(&self, d: DestinationHash) -> usize {
        self.heard.lock().unwrap().iter().filter(|x| **x == d).count()
    }

    fn stop(&mut self) {
        if let Some(s) = self.stop.take() {
            let _ = s.send(());
        }
    }
}

async fn until(what: &str, secs: u64, mut f: impl FnMut() -> bool) {
    let end = Instant::now() + Duration::from_secs(secs);
    while !f() {
        assert!(Instant::now() < end, "{what} within {secs} s");
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
}

fn state_of(n: &RnsNode, id: &str) -> Option<EntryState> {
    n.entry_status().into_iter().find(|(i, _, _)| i == id).map(|(_, s, _)| s)
}

const NAME1: &str = "cache-test-one";
const PASS1: &str = "pass-one-test-value";
const NAME2: &str = "cache-test-two";
const PASS2: &str = "pass-two-test-value";

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn entry_points_attach_off_edit_remove_without_a_restart() {
    let (p1, p2, p3) = (free_port(), free_port(), free_port());
    let (_s1, _s2, _s3) = (
        StandIn::server(p1, Some((NAME1, PASS1)), true),
        StandIn::server(p2, Some((NAME2, PASS2)), true),
        StandIn::server(p3, None, false),
    );
    let (ka, kb, kc) = (SecretKey::generate(), SecretKey::generate(), SecretKey::generate());
    // A is the node under test: on S3 from the start (an interface the entry changes must not touch) and linked to B and C.
    let (a, ra) = start(&ka, vec![Iface::TcpConnect(format!("127.0.0.1:{p3}"))], vec![&kb, &kc]).await;
    // B reaches S1 as an entry point given at start; C is on S3 like A.
    let (_b, _) = start(&kb, vec![Iface::Entry(entry("b1", p1, Some(NAME1), Some(PASS1), true))], vec![&ka]).await;
    let (_c, _) = start(&kc, vec![Iface::TcpConnect(format!("127.0.0.1:{p3}"))], vec![&ka]).await;
    let me = a.destination();
    assert!(a.entry_status().is_empty());

    // The unrelated interface works, and a link over it is made now: it must survive every change below.
    until("A hears C on S3", 40, || a.reachable(&kc.public())).await;
    assert_eq!(a.request(&kc.public(), "/x", b"one", Duration::from_secs(20)).await.unwrap(), b"one");

    // Add: attached, connected, and B is found through it.
    a.set_entry_points(&[entry("e1", p1, Some(NAME1), Some(PASS1), true)]);
    until("e1 connected", 30, || state_of(&a, "e1") == Some(EntryState::Connected)).await;
    until("A finds B through e1", 40, || a.via(&kb.public()) == Some(Via::Entry("e1".to_string()))).await;
    assert_eq!(a.request(&kb.public(), "/x", b"two", Duration::from_secs(20)).await.unwrap(), b"two");

    // Off: forgotten with its routes, nothing is reached through it, the entry keeps its place in the list.
    a.set_entry_points(&[entry("e1", p1, Some(NAME1), Some(PASS1), false)]);
    assert_eq!(state_of(&a, "e1"), Some(EntryState::Off));
    assert_eq!(a.via(&kb.public()), None, "what was heard through the entry is forgotten at once");
    assert!(!a.reachable(&kb.public()));
    assert_eq!(a.request(&kc.public(), "/x", b"three", Duration::from_secs(20)).await.unwrap(), b"three");

    // On again: the path requests sent on connect bring B back (B's announces no longer go out on its entry but once).
    a.set_entry_points(&[entry("e1", p1, Some(NAME1), Some(PASS1), true)]);
    until("e1 connected again", 30, || state_of(&a, "e1") == Some(EntryState::Connected)).await;
    until("B found again through e1", 40, || a.via(&kb.public()) == Some(Via::Entry("e1".to_string()))).await;

    // The same list again changes nothing.
    a.set_entry_points(&[entry("e1", p1, Some(NAME1), Some(PASS1), true)]);
    assert_eq!(state_of(&a, "e1"), Some(EntryState::Connected));

    // Edit: another rnsd and key; B is not on it, so it is no longer reachable through the entry.
    a.set_entry_points(&[entry("e1", p2, Some(NAME2), Some(PASS2), true)]);
    assert_eq!(a.via(&kb.public()), None);
    until("e1 connected to the other rnsd", 30, || state_of(&a, "e1") == Some(EntryState::Connected)).await;
    assert_eq!(a.request(&kc.public(), "/x", b"four", Duration::from_secs(20)).await.unwrap(), b"four");

    // Remove: gone from the list.
    a.set_entry_points(&[]);
    assert!(a.entry_status().is_empty());
    assert_eq!(a.request(&kc.public(), "/x", b"five", Duration::from_secs(20)).await.unwrap(), b"five");

    // No node restart in any of it: the node is the same and its link to C over the untouched interface never closed.
    assert_eq!(a.destination(), me);
    assert!(
        ra.closed.lock().unwrap().iter().all(|p| *p != kc.public()),
        "the link to C was never closed"
    );
}

/// A path found by a path request, with no announce on the entry to hear, is still tied to the entry it came in on: the node's own
/// routing table says which interface the route uses (Prns `NodeIntrospection::route`, `RouteSnapshot::interface`).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_peer_found_by_path_request_alone_shows_the_entry_it_came_through() {
    let p1 = free_port();
    let _s1 = StandIn::server(p1, Some((NAME1, PASS1)), true);
    let (ka, kb) = (SecretKey::generate(), SecretKey::generate());
    // A is on e1 and knows no device yet, so B's announce (made when B connects, once) is heard by no one's account.
    let (a, _) = start(&ka, vec![], vec![]).await;
    a.set_entry_points(&[entry("e1", p1, Some(NAME1), Some(PASS1), true)]);
    until("e1 connected", 30, || state_of(&a, "e1") == Some(EntryState::Connected)).await;
    let (_b, _) = start(&kb, vec![Iface::Entry(entry("b1", p1, Some(NAME1), Some(PASS1), true))], vec![]).await;
    let db = destination_for(&kb).unwrap();
    // The route is in A's table, through e1.
    let mut via = None;
    for _ in 0..100 {
        via = a.route_via(db).await;
        if via.is_some() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    assert_eq!(via, Some(Via::Entry("e1".to_string())), "the routing table says which entry the route is through");
    // Only now is B a linked device: nothing about it was heard as a stored destination, so the path request is all there is.
    a.set_peers(&[peer(&kb)]);
    assert_eq!(a.via(&kb.public()), None);
    assert!(a.find_path_to(&kb.public()).await);
    assert_eq!(a.via(&kb.public()), Some(Via::Entry("e1".to_string())), "a path request through an entry shows the entry");
}

// Direct tests of three things the larger test above only passes through (a mutation check asked for them): the path requests
// sent when an entry connects, the routes dropped with an entry, and the `Via::Entry` a route is reported with.

/// Every stored linked device is asked for a path when an entry becomes Connected. The periodic loop is made too slow to cover for it
/// (set to an hour, and the one wait it may still be in is let pass first), and neither device announces after A connects.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn path_requests_go_out_for_every_stored_device_when_an_entry_connects() {
    let p1 = free_port();
    let _s1 = StandIn::server(p1, Some((NAME1, PASS1)), true);
    let (ka, kb, kc) = (SecretKey::generate(), SecretKey::generate(), SecretKey::generate());
    // B and C announce once each (when their entry connects), before A is on the rnsd.
    let (_b, _) = start(&kb, vec![Iface::Entry(entry("b1", p1, Some(NAME1), Some(PASS1), true))], vec![]).await;
    let (_c, _) = start(&kc, vec![Iface::Entry(entry("c1", p1, Some(NAME1), Some(PASS1), true))], vec![]).await;
    tokio::time::sleep(Duration::from_secs(4)).await;
    let (a, _) = start(&ka, vec![], vec![]).await;
    a.set_path_every(Duration::from_secs(3600));
    tokio::time::sleep(Duration::from_secs(1)).await;
    a.set_peers(&[peer(&kb), peer(&kc)]);
    // Nothing is connected, and the periodic loop does not run: nothing is found.
    tokio::time::sleep(Duration::from_secs(7)).await;
    assert!(!a.reachable(&kb.public()) && !a.reachable(&kc.public()));
    a.set_entry_points(&[entry("e1", p1, Some(NAME1), Some(PASS1), true)]);
    until("both found through the requests sent on connect", 30, || a.reachable(&kb.public()) && a.reachable(&kc.public())).await;
    assert_eq!(a.via(&kb.public()), Some(Via::Entry("e1".to_string())));
    assert_eq!(a.via(&kc.public()), Some(Via::Entry("e1".to_string())));
}

/// What was learned through an entry is gone from the node's routing table (not only from what Cache remembers) when the entry is
/// switched off, and again when it is removed.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn routes_learned_through_an_entry_are_dropped_when_it_is_off_or_removed() {
    let p1 = free_port();
    let _s1 = StandIn::server(p1, Some((NAME1, PASS1)), true);
    let (ka, kb) = (SecretKey::generate(), SecretKey::generate());
    let (_b, _) = start(&kb, vec![Iface::Entry(entry("b1", p1, Some(NAME1), Some(PASS1), true))], vec![]).await;
    let db = destination_for(&kb).unwrap();
    let (a, _) = start(&ka, vec![Iface::Entry(entry("e1", p1, Some(NAME1), Some(PASS1), true))], vec![&kb]).await;
    until("B found through e1", 40, || a.via(&kb.public()) == Some(Via::Entry("e1".to_string()))).await;
    assert_eq!(a.route_via(db).await, Some(Via::Entry("e1".to_string())), "the node holds the route");

    a.set_entry_points(&[entry("e1", p1, Some(NAME1), Some(PASS1), false)]);
    // `forget_interface` is a command to the node: a moment, not the same instant.
    let mut left = a.route_via(db).await;
    for _ in 0..25 {
        if left.is_none() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
        left = a.route_via(db).await;
    }
    assert_eq!(left, None, "off: the route is gone from the routing table");
    assert_eq!(a.via(&kb.public()), None);

    a.set_entry_points(&[entry("e1", p1, Some(NAME1), Some(PASS1), true)]);
    until("B found again", 40, || a.via(&kb.public()) == Some(Via::Entry("e1".to_string()))).await;
    assert_eq!(a.route_via(db).await, Some(Via::Entry("e1".to_string())));
    a.set_entry_points(&[]);
    let mut left = a.route_via(db).await;
    for _ in 0..25 {
        if left.is_none() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
        left = a.route_via(db).await;
    }
    assert_eq!(left, None, "removed: the route is gone");
    assert_eq!(a.via(&kb.public()), None);
}

/// A peer reached through an entry is reported as `Via::Entry` with that entry's own id, one for each entry.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn via_reports_the_entry_each_peer_is_reached_through() {
    let (p1, p2) = (free_port(), free_port());
    let (_s1, _s2) = (StandIn::server(p1, Some((NAME1, PASS1)), true), StandIn::server(p2, Some((NAME2, PASS2)), true));
    let (ka, kb, kc) = (SecretKey::generate(), SecretKey::generate(), SecretKey::generate());
    let (_b, _) = start(&kb, vec![Iface::Entry(entry("b1", p1, Some(NAME1), Some(PASS1), true))], vec![]).await;
    let (_c, _) = start(&kc, vec![Iface::Entry(entry("c1", p2, Some(NAME2), Some(PASS2), true))], vec![]).await;
    let (a, _) = start(
        &ka,
        vec![
            Iface::Entry(entry("e1", p1, Some(NAME1), Some(PASS1), true)),
            Iface::Entry(entry("e2", p2, Some(NAME2), Some(PASS2), true)),
        ],
        vec![&kb, &kc],
    )
    .await;
    until("B through e1 and C through e2", 40, || {
        a.via(&kb.public()) == Some(Via::Entry("e1".to_string())) && a.via(&kc.public()) == Some(Via::Entry("e2".to_string()))
    })
    .await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_periodic_announce_skips_entries_and_the_connect_announce_goes_to_one() {
    let (p1, p2, p3, pa) = (free_port(), free_port(), free_port(), free_port());
    let (s1, s2, s3) = (
        StandIn::server(p1, Some((NAME1, PASS1)), false),
        StandIn::server(p2, Some((NAME2, PASS2)), false),
        StandIn::server(p3, None, false),
    );
    let ka = SecretKey::generate();
    // A has a "Wi-Fi" interface (a TCP listener with a plain client on it, as a device on the local network) and two entries.
    let (a, _) = start(&ka, vec![Iface::TcpListen(format!("127.0.0.1:{pa}"))], vec![]).await;
    let wifi = StandIn::client(pa);
    let me = a.destination();
    a.set_entry_points(&[
        entry("e1", p1, Some(NAME1), Some(PASS1), true),
        entry("e2", p2, Some(NAME2), Some(PASS2), true),
    ]);
    until("e1 and e2 each heard the connect announce", 30, || s1.heard_of(me) >= 1 && s2.heard_of(me) >= 1).await;
    // The periodic announce (every 30 s, and now) goes to the local interface only.
    until("the local interface heard A", 45, || wifi.heard_of(me) >= 1).await;
    // An explicit announce (after a network change) skips the entries too. (The local side may drop a repeat inside its announce
    // rate limit, so only the entries are checked after it.)
    a.announce().await.unwrap();
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert_eq!(s1.heard_of(me), 1, "e1 heard A once (when it connected), not the periodic ones");
    assert_eq!(s2.heard_of(me), 1, "e2 heard A once");

    // A third entry coming up is announced on alone, once.
    a.set_entry_points(&[
        entry("e1", p1, Some(NAME1), Some(PASS1), true),
        entry("e2", p2, Some(NAME2), Some(PASS2), true),
        entry("e3", p3, None, None, true),
    ]);
    until("e3 heard the connect announce", 30, || s3.heard_of(me) >= 1).await;
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert_eq!(s3.heard_of(me), 1);
    assert_eq!(s1.heard_of(me), 1, "the entries that did not change are not announced on again");
    assert_eq!(s2.heard_of(me), 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_entry_that_stops_answering_is_not_answering_after_20_seconds() {
    let p1 = free_port();
    let mut s1 = StandIn::server(p1, Some((NAME1, PASS1)), true);
    let ka = SecretKey::generate();
    let (a, _) = start(&ka, vec![], vec![]).await;
    a.set_entry_points(&[entry("e1", p1, Some(NAME1), Some(PASS1), true)]);
    until("e1 connected", 30, || state_of(&a, "e1") == Some(EntryState::Connected)).await;
    let (_, _, checked) = a.entry_status().remove(0);
    assert!(checked > 0, "each state comes with when it was checked");
    s1.stop();
    let stopped = Instant::now();
    until("e1 not answering", 90, || state_of(&a, "e1") == Some(EntryState::NotAnswering)).await;
    assert!(stopped.elapsed() >= Duration::from_secs(19), "not before 20 s without it: {:?}", stopped.elapsed());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_wrong_passphrase_is_nothing_heard_and_finds_no_path() {
    let p1 = free_port();
    // The rnsd has traffic (it announces a destination of its own every second), so bytes arrive on every client's connection.
    let _s1 = StandIn::server(p1, Some((NAME1, PASS1)), true);
    let (kg, kb) = (SecretKey::generate(), SecretKey::generate());
    // B is right and heard; G has the wrong passphrase.
    let (_b, _) = start(&kb, vec![Iface::Entry(entry("b1", p1, Some(NAME1), Some(PASS1), true))], vec![&kg]).await;
    let (g, _) = start(&kg, vec![Iface::Entry(entry("g1", p1, Some(NAME1), Some("not-the-passphrase"), true))], vec![&kb]).await;
    until("g1 connected and nothing valid heard", 20, || {
        matches!(state_of(&g, "g1"), Some(EntryState::NothingHeard))
    })
    .await;
    // Cache cannot tell a wrong passphrase from a quiet rnsd, so it stays "nothing heard yet" however long bytes keep arriving.
    let end = Instant::now() + Duration::from_secs(40);
    while Instant::now() < end {
        assert_eq!(state_of(&g, "g1"), Some(EntryState::NothingHeard), "a wrong passphrase is only ever nothing heard yet");
        tokio::time::sleep(Duration::from_millis(500)).await;
    }
    assert!(!g.reachable(&kb.public()), "no path through a wrong passphrase");
    assert!(!g.find_path_to(&kb.public()).await);
}

/// A raw TCP server standing in for a quiet rnsd that sends back bytes the node cannot use (a 202-byte frame once a second, like the
/// echo a real rnsd gave): nothing a node with the right credentials can take as a valid frame.
async fn echo_server(port: u16) -> tokio::task::JoinHandle<()> {
    use tokio::io::AsyncWriteExt;
    let l = tokio::net::TcpListener::bind(("127.0.0.1", port)).await.unwrap();
    tokio::spawn(async move {
        loop {
            let Ok((mut sock, _)) = l.accept().await else { return };
            tokio::spawn(async move {
                let mut frame = vec![0x7E];
                frame.extend(std::iter::repeat_n(0x41u8, 200));
                frame.push(0x7E);
                loop {
                    if sock.write_all(&frame).await.is_err() {
                        return;
                    }
                    tokio::time::sleep(Duration::from_secs(1)).await;
                }
            });
        }
    })
}

/// Correct credentials alone on a quiet rnsd that sends back bytes the node cannot use: stays "nothing heard yet", never a mismatch.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn correct_credentials_on_a_quiet_rnsd_that_echoes_stay_nothing_heard() {
    let p1 = free_port();
    let srv = echo_server(p1).await;
    let ka = SecretKey::generate();
    let (a, _) = start(&ka, vec![], vec![]).await;
    a.set_entry_points(&[entry("e1", p1, Some(NAME1), Some(PASS1), true)]);
    until("e1 nothing heard", 20, || state_of(&a, "e1") == Some(EntryState::NothingHeard)).await;
    let end = Instant::now() + Duration::from_secs(60);
    while Instant::now() < end {
        assert_eq!(state_of(&a, "e1"), Some(EntryState::NothingHeard), "unusable bytes never make a state of their own");
        tokio::time::sleep(Duration::from_millis(500)).await;
    }
    srv.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_silent_rnsd_is_connected_with_nothing_heard_yet() {
    let p1 = free_port();
    let _s1 = StandIn::server(p1, Some((NAME1, PASS1)), false);
    let ka = SecretKey::generate();
    let (a, _) = start(&ka, vec![], vec![]).await;
    a.set_entry_points(&[entry("e1", p1, Some(NAME1), Some(PASS1), true)]);
    until("e1 nothing heard", 20, || state_of(&a, "e1") == Some(EntryState::NothingHeard)).await;
    tokio::time::sleep(Duration::from_secs(35)).await;
    // Nothing ever arrived, so it is not "doesn't match" and not Connected: it can't be told.
    assert_eq!(state_of(&a, "e1"), Some(EntryState::NothingHeard));
}

/// Step 4 failover: A and B each have entries e1 (S1) and e2 (S2), the two stand-ins not joined. A request to B runs over the entry
/// the route is through; that stand-in then stops. Within ~30 s A reaches B through the other entry (the route and `via` move to
/// it) and a request goes through again.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn when_the_entry_in_use_dies_the_peer_is_reached_through_the_other_entry() {
    let p1 = free_port();
    let mut s1 = StandIn::server(p1, Some((NAME1, PASS1)), true);
    let p2 = free_port();
    let mut s2 = StandIn::server(p2, Some((NAME2, PASS2)), true);
    let (ka, kb) = (SecretKey::generate(), SecretKey::generate());
    let two = |p: &str, second_on: bool| {
        vec![
            Iface::Entry(entry(&format!("{p}1"), p1, Some(NAME1), Some(PASS1), true)),
            Iface::Entry(entry(&format!("{p}2"), p2, Some(NAME2), Some(PASS2), second_on)),
        ]
    };
    let startup_deadline = Instant::now() + Duration::from_secs(60);
    let (a, rec_a) = start(&ka, two("e", true), vec![&kb]).await;
    let (b, _) = start(&kb, two("f", false), vec![&ka]).await;
    until("a reaches b", 60, || matches!(a.via(&kb.public()), Some(Via::Entry(_)))).await;
    assert_eq!(a.via(&kb.public()), Some(Via::Entry("e1".to_string())));
    assert!(rec_a.moved.lock().unwrap().is_empty(), "the first route learned is not a move");
    // Each entry announces when it connects. A later startup announce can legitimately replace the first route; timestamps
    // have whole-second precision. Exercise that ordering explicitly, within the original 60 s startup budget.
    // Both stand-ins stay bound; only B's second entry is delayed, so its port cannot be taken by another test.
    tokio::time::sleep(Duration::from_secs(2)).await;
    b.set_entry_points(&[
        entry("f1", p1, Some(NAME1), Some(PASS1), true),
        entry("f2", p2, Some(NAME2), Some(PASS2), true),
    ]);
    while a.via(&kb.public()) != Some(Via::Entry("e2".to_string())) || rec_a.moved.lock().unwrap().is_empty() {
        assert!(Instant::now() < startup_deadline, "the second entry's startup announce moves the route within 60 s");
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    {
        let m = rec_a.moved.lock().unwrap();
        assert_eq!(m.len(), 1, "exactly one move when the second entry starts: {m:?}");
        assert_eq!(m[0].0, format!("127.0.0.1:{p2}"));
        assert_eq!(m[0].1, format!("127.0.0.1:{p1}"));
        assert_eq!(m[0].2, RouteFrom::Announce);
    }
    assert_eq!(a.route_via(destination_for(&kb).unwrap()).await, Some(Via::Entry("e2".to_string())), "the routing table agrees with the startup move");
    let startup_moves = rec_a.moved.lock().unwrap().len();
    // Once both entries have announced, the stable route says nothing more.
    tokio::time::sleep(Duration::from_secs(8)).await;
    assert_eq!(rec_a.moved.lock().unwrap().len(), startup_moves, "no additional route-move line while the route is stable");
    let first = match a.via(&kb.public()) {
        Some(Via::Entry(id)) => id,
        v => panic!("not through an entry: {v:?}"),
    };
    assert_eq!(a.route_via(destination_for(&kb).unwrap()).await, Some(Via::Entry(first.clone())), "the route to stop is the one currently in use");
    let r = a.request(&kb.public(), "/x", b"one", Duration::from_secs(20)).await;
    assert_eq!(r.expect("a request over the first entry"), b"one".to_vec());
    // Stop the stand-in the route runs through.
    let (dead, other) = if first == "e1" { (&mut s1, "e2") } else { (&mut s2, "e1") };
    dead.stop();
    let stopped = Instant::now();
    until("the route moves to the other entry", 30, || {
        a.via(&kb.public()) == Some(Via::Entry(other.to_string()))
    })
    .await;
    println!("failover took {:?}", stopped.elapsed());
    // Exactly one line for the move, naming the new entry's address and the old one's; none more while the route holds.
    let (new_port, old_port) = if other == "e2" { (p2, p1) } else { (p1, p2) };
    until("one failover route-move line", 10, || rec_a.moved.lock().unwrap().len() > startup_moves).await;
    tokio::time::sleep(Duration::from_secs(12)).await;
    {
        let m = rec_a.moved.lock().unwrap();
        assert_eq!(m.len(), startup_moves + 1, "exactly one failover route-move line: {m:?}");
        assert_eq!(m[startup_moves].0, format!("127.0.0.1:{new_port}"));
        assert_eq!(m[startup_moves].1, format!("127.0.0.1:{old_port}"));
    }
    assert_eq!(a.route_via(destination_for(&kb).unwrap()).await, Some(Via::Entry(other.to_string())), "the routing table agrees");
    let mut got = None;
    for _ in 0..4 {
        match a.request(&kb.public(), "/x", b"two", Duration::from_secs(15)).await {
            Ok(r) => {
                got = Some(r);
                break;
            }
            Err(_) => continue,
        }
    }
    assert_eq!(got, Some(b"two".to_vec()), "a request goes through the other entry");
}

/// An entry that was Connected (a valid frame was seen on it) and then goes quiet stays Connected for as long as the connection
/// holds: quiet is not a state of its own.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_quiet_entry_that_was_connected_stays_connected_or_nothing_heard() {
    let p1 = free_port();
    // Not chatty: it announces nothing of its own, so after B's one announce nothing more crosses.
    let _s1 = StandIn::server(p1, Some((NAME1, PASS1)), false);
    let (ka, kb) = (SecretKey::generate(), SecretKey::generate());
    let (a, _) = start(&ka, vec![Iface::Entry(entry("e1", p1, Some(NAME1), Some(PASS1), true))], vec![&kb]).await;
    let (_b, _) = start(&kb, vec![Iface::Entry(entry("b1", p1, Some(NAME1), Some(PASS1), true))], vec![&ka]).await;
    until("e1 connected (B was heard)", 30, || state_of(&a, "e1") == Some(EntryState::Connected)).await;
    let end = Instant::now() + Duration::from_secs(62);
    while Instant::now() < end {
        let s = state_of(&a, "e1");
        assert!(matches!(s, Some(EntryState::Connected | EntryState::NothingHeard)), "a quiet entry that was Connected is never a state of its own: {s:?}");
        tokio::time::sleep(Duration::from_millis(500)).await;
    }
}

/// The memory is per connection: an entry whose connection dropped and came back is judged afresh (nothing heard, then Connected when
/// a frame comes).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_entry_that_drops_and_returns_is_judged_afresh() {
    let p1 = free_port();
    let mut s1 = StandIn::server(p1, Some((NAME1, PASS1)), true);
    let ka = SecretKey::generate();
    let (a, _) = start(&ka, vec![Iface::Entry(entry("e1", p1, Some(NAME1), Some(PASS1), true))], vec![]).await;
    until("e1 connected", 30, || state_of(&a, "e1") == Some(EntryState::Connected)).await;
    s1.stop();
    until("e1 lost", 30, || !matches!(state_of(&a, "e1"), Some(EntryState::Connected)) ).await;
    let _s1b = StandIn::server(p1, Some((NAME1, PASS1)), true);
    let end = Instant::now() + Duration::from_secs(45);
    let mut back = false;
    while Instant::now() < end {
        let s = state_of(&a, "e1");
        if s == Some(EntryState::Connected) {
            back = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(300)).await;
    }
    assert!(back, "e1 is Connected again within 45 s");
}

/// When an interface drops, the node announces itself once on each remaining interface that is up (entries included), so peers learn
/// the new path to it. Three entries drop, a few seconds apart, inside [`DROP_REANNOUNCE_GAP`]: the one still up hears one re-announce
/// (not three), and nothing more later.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_drop_makes_one_announce_on_the_remaining_entry_and_drops_close_together_make_one() {
    let (p1, p2, p3, p4) = (free_port(), free_port(), free_port(), free_port());
    let mut s1 = StandIn::server(p1, Some((NAME1, PASS1)), false);
    let s2 = StandIn::server(p2, Some((NAME2, PASS2)), false);
    let mut s3 = StandIn::server(p3, None, false);
    let mut s4 = StandIn::server(p4, None, false);
    let ka = SecretKey::generate();
    let (a, _) = start(&ka, vec![], vec![]).await;
    let me = a.destination();
    a.set_entry_points(&[
        entry("e1", p1, Some(NAME1), Some(PASS1), true),
        entry("e2", p2, Some(NAME2), Some(PASS2), true),
        entry("e3", p3, None, None, true),
        entry("e4", p4, None, None, true),
    ]);
    until("every entry heard the connect announce", 40, || [&s1, &s2, &s3, &s4].iter().all(|s| s.heard_of(me) >= 1)).await;
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert_eq!(s2.heard_of(me), 1, "e2 heard only the connect announce so far");
    s1.stop();
    until("e2 heard the re-announce after e1 dropped", 15, || s2.heard_of(me) >= 2).await;
    tokio::time::sleep(Duration::from_secs(2)).await;
    s3.stop();
    tokio::time::sleep(Duration::from_secs(4)).await;
    s4.stop();
    tokio::time::sleep(Duration::from_secs(6)).await;
    assert_eq!(s2.heard_of(me), 2, "three drops within {:?} made one re-announce, exactly one", DROP_REANNOUNCE_GAP);
}

/// The real test rnsd on cache-build-1 (`~/rns4/run.sh start hub1` first; it starts nothing itself). The address, network name and
/// passphrase are read from `~/rns4/test-ifac.env` here and never printed. Run on that box:
/// `cargo test -p cache_rns --test entry_points -- --ignored --nocapture real_rnsd_hub1`
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn real_rnsd_hub1() {
    let text = std::fs::read_to_string(format!("{}/rns4/test-ifac.env", std::env::var("HOME").unwrap())).unwrap();
    let get = |k: &str| -> String {
        text.lines()
            .find_map(|l| l.strip_prefix(&format!("{k}=")))
            .unwrap_or_else(|| panic!("{k} is not in test-ifac.env"))
            .trim()
            .trim_matches('"')
            .to_string()
    };
    let addr = get("HUB1_ADDR");
    let (host, port) = addr.rsplit_once(':').expect("HUB1_ADDR is host:port");
    let (host, port): (String, u16) = (host.to_string(), port.parse().unwrap());
    let (name, pass) = (get("HUB1_NAME"), get("HUB1_PASS"));
    let mk = |id: &str, pass: &str| EntryPoint {
        id: id.to_string(),
        host: host.clone(),
        port,
        network_name: Some(name.clone()),
        passphrase: Some(Zeroizing::new(pass.to_string())),
        on: true,
    };
    let (ka, kb, kw) = (SecretKey::generate(), SecretKey::generate(), SecretKey::generate());
    let (a, _) = start(&ka, vec![Iface::Entry(mk("a1", &pass))], vec![&kb, &kw]).await;
    let (b, _) = start(&kb, vec![Iface::Entry(mk("b1", &pass))], vec![&ka, &kw]).await;
    // W has the wrong passphrase.
    let (w, _) = start(&kw, vec![Iface::Entry(mk("w1", "not-the-passphrase"))], vec![&ka, &kb]).await;
    until("a and b connected", 60, || {
        state_of(&a, "a1") == Some(EntryState::Connected) && state_of(&b, "b1") == Some(EntryState::Connected)
    })
    .await;
    until("a and b find each other", 60, || a.reachable(&kb.public()) && b.reachable(&ka.public())).await;
    assert_eq!(a.via(&kb.public()), Some(Via::Entry("a1".to_string())));
    assert_eq!(b.via(&ka.public()), Some(Via::Entry("b1".to_string())));
    println!("a: {:?}", a.entry_status().iter().map(|(i, s, _)| (i.clone(), *s)).collect::<Vec<_>>());
    println!("b: {:?}", b.entry_status().iter().map(|(i, s, _)| (i.clone(), *s)).collect::<Vec<_>>());
    // The wrong passphrase: no path, and the state is "nothing heard yet" (Cache cannot tell it from a quiet rnsd).
    until("w settles", 60, || state_of(&w, "w1") == Some(EntryState::NothingHeard)).await;
    tokio::time::sleep(Duration::from_secs(35)).await;
    println!("w (wrong passphrase): {:?}", w.entry_status().iter().map(|(i, s, _)| (i.clone(), *s)).collect::<Vec<_>>());
    assert!(!w.reachable(&ka.public()) && !w.reachable(&kb.public()), "no path through a wrong passphrase");
    assert_ne!(state_of(&w, "w1"), Some(EntryState::Connected));
}
