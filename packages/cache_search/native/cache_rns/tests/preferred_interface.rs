//! Links follow the best interface available, and move when one is lost or a better one comes. Two devices reach each other through
//! stand-in rnsds (Prns transport nodes on loopback); one rnsd is made the "better" interface by a test-only rank on its entry point
//! (a real device's better interface is Wi-Fi, which loopback cannot be). Timings are real clocks, with the owner's 30 s bound.
//!
//! Needs `--features test-hooks`.
#![cfg(feature = "test-hooks")]

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::Result;
use cache_rns::blobs::fetch;
use cache_rns::{destination_for, Asker, BoxFut, Config, EntryPoint, Handler, RnsNode, Via};
use cache_store::keys::{PublicKey, SecretKey};
use cache_store::{Options, Store};
use personal_rns::interfaces::{IfacContext, IfacSize};
use personal_rns::prelude::*;

/// What the owner asks: a link is on another interface within this long, both ways.
const BOUND: Duration = Duration::from_secs(30);

#[derive(Default)]
struct Echo {
    closed: Mutex<Vec<PublicKey>>,
    /// Why each of those was told closed.
    reasons: Mutex<Vec<String>>,
    /// Every link event told, as "head | tail", and every route move told, as the entry address it moved to.
    events: Mutex<Vec<String>>,
    moves: Mutex<Vec<String>>,
}
impl Handler for Echo {
    fn request(&self, _: Asker, _: &str, body: Vec<u8>) -> BoxFut<Result<Vec<u8>>> {
        Box::pin(async move {
            // A request that takes a long time to answer (a long transfer in miniature).
            if body == b"slow" {
                tokio::time::sleep(Duration::from_secs(15)).await;
            }
            Ok(body)
        })
    }
    fn notify(&self, _: PublicKey, _: Vec<u8>) {}
    fn link_event(&self, _: Option<PublicKey>, head: &str, tail: &str) {
        self.events.lock().unwrap().push(format!("{head} | {tail}"));
    }
    fn route_moved(&self, _: PublicKey, now: &str, _: &str, _: cache_rns::RouteFrom) {
        self.moves.lock().unwrap().push(now.to_string());
    }
    fn link_closed(&self, peer: PublicKey, reason: &str, _: Option<u64>, _: Option<u64>) {
        self.reasons.lock().unwrap().push(reason.to_string());
        self.closed.lock().unwrap().push(peer);
    }
}

/// A stand-in rnsd: a Prns transport node with an IFAC-keyed TCP server that announces a destination of its own every second (so
/// bytes keep arriving on a client's connection). Stopped by `stop` or by dropping it.
struct Rnsd {
    stop: Option<tokio::sync::oneshot::Sender<()>>,
}

const NAMES: [(&str, &str); 2] = [("cache-test-one", "pass-one-test-value"), ("cache-test-two", "pass-two-test-value")];

impl Rnsd {
    /// Binds its own port (port 0) and returns it with the stand-in: the port is never free in between, so nothing can take it first.
    fn start(which: usize) -> (Rnsd, u16) {
        let (name, pass) = NAMES[which];
        let (ready_tx, ready_rx) = std::sync::mpsc::channel::<u16>();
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
                        transport_identity: Some(try_generate_identity_secret().unwrap()),
                        remote_control: RemoteControlService::Unavailable.into(),
                        pre_configured_destinations: [destination],
                        app_state: personal_rns::runtime::NoRemoteControlHostControls,
                        storage: GrowableHeap,
                        request_endpoints: request_endpoints![],
                        on_event: |_event, _state| {},
                        interfaces: |_: &PrnsNodeHandle| {},
                        persistence: NoPersistence,
                    });
                    let handle = node.handle();
                    let server = TcpServer::bind("127.0.0.1:0").await.unwrap();
                    let port = server.local_addr().unwrap().port();
                    let ctx = IfacContext::derive(Some(name), Some(pass), IfacSize::WIDE).unwrap();
                    let _guard = handle.supervise_with_ifac_name(server, ctx, Some(name.to_string()));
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
                    ready_tx.send(port).unwrap();
                    tokio::select! {
                        _ = node.run() => {}
                        _ = stop_rx => {}
                    }
                });
            })
            .unwrap();
        let port = ready_rx.recv().unwrap();
        (Rnsd { stop: Some(stop_tx) }, port)
    }

    fn stop(&mut self) {
        if let Some(s) = self.stop.take() {
            let _ = s.send(());
        }
    }
}

fn entry(id: &str, port: u16, which: usize) -> EntryPoint {
    let (name, pass) = NAMES[which];
    EntryPoint {
        id: id.to_string(),
        host: "127.0.0.1".to_string(),
        port,
        network_name: Some(name.to_string()),
        passphrase: Some(Zeroizing::new(pass.to_string())),
        on: true,
    }
}

fn config(device: &SecretKey, other: &SecretKey, blobs: Option<Store>) -> Config {
    Config {
        device: device.clone(),
        interfaces: vec![],
        peers: vec![(other.public(), Some(destination_for(other).unwrap()))],
        wifi_group: None,
        paths: vec!["/x".to_string()],
        open_paths: vec![],
        max_bytes: 64 * 1024 * 1024,
        blobs,
        pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: true, ingress_control: true, route_dir: None, route_bluetooth: false,
    }
}

async fn until(what: &str, secs: u64, mut f: impl FnMut() -> bool) {
    let end = Instant::now() + Duration::from_secs(secs);
    while !f() {
        assert!(Instant::now() < end, "{what} within {secs} s");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

fn random(n: usize, seed: u64) -> Vec<u8> {
    let mut x = seed | 1;
    let mut v = Vec::with_capacity(n + 8);
    while v.len() < n {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        v.extend_from_slice(&x.to_le_bytes());
    }
    v.truncate(n);
    v
}

fn e(id: &str) -> Via {
    Via::Entry(id.to_string())
}

/// Two devices, each on the given rnsds as entry points (`e1` is on the first, `e2` on the second), A ranking `e1` the better.
/// B holds a store with a file when `file_mb` is given.
struct Pair {
    a: RnsNode,
    b: RnsNode,
    kb: SecretKey,
    a_store: Store,
    b_store: Store,
    ports: [u16; 2],
    /// What A's handler was told (the links it was told closed).
    a_echo: Arc<Echo>,
    rnsd: [Mutex<Option<Rnsd>>; 2],
    _dirs: (tempfile::TempDir, tempfile::TempDir),
}

async fn pair() -> Pair {
    let (ka, kb) = (SecretKey::generate(), SecretKey::generate());
    let (da, db) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let a_store = Store::open(&da.path().join("store"), Options::default()).unwrap();
    let b_store = Store::open(&db.path().join("store"), Options::default()).unwrap();
    let ((rnsd0, port0), (rnsd1, port1)) = (Rnsd::start(0), Rnsd::start(1));
    let ports = [port0, port1];
    let rnsd = [Mutex::new(Some(rnsd0)), Mutex::new(Some(rnsd1))];
    let a_echo = Arc::new(Echo::default());
    let a = RnsNode::start(config(&ka, &kb, Some(a_store.clone())), a_echo.clone()).await.unwrap();
    let b = RnsNode::start(config(&kb, &ka, Some(b_store.clone())), Arc::new(Echo::default())).await.unwrap();
    a.test_set_rank("e1", 3);
    Pair { a, b, kb, a_store, b_store, ports, a_echo, rnsd, _dirs: (da, db) }
}

impl Pair {
    /// Both devices' entry points: `e1` (the better) and `e2` as listed.
    fn entries(&self, one: bool, two: bool) {
        let mut list = Vec::new();
        if one {
            list.push(entry("e1", self.ports[0], 0));
        }
        if two {
            list.push(entry("e2", self.ports[1], 1));
        }
        self.a.set_entry_points(&list);
        self.b.set_entry_points(&list);
    }

    /// A makes a link to B (a request on it) and says what it is on.
    async fn linked(&self) -> Option<Via> {
        self.a.request(&self.kb.public(), "/x", b"hi", Duration::from_secs(20)).await.ok()?;
        self.a.test_link_via(&self.kb.public())
    }
}

/// Transfer a 6 MB file from B to A, the way Cache's fetch loop does (a failed fetch is asked again and resumes), and return when it
/// was whole.
async fn fetch_whole(p: &Pair, hash: cache_store::Hash, size: u64, mut on_progress: impl FnMut(u64)) -> Instant {
    let end = Instant::now() + Duration::from_secs(150);
    loop {
        assert!(Instant::now() < end, "the file did not arrive in 150 s");
        let r = fetch(&p.a, &p.kb.public(), &p.a_store, hash, Duration::from_secs(60), |f| on_progress(f.have)).await;
        if r.is_ok() {
            assert_eq!(p.a_store.get_bytes(&hash).unwrap().len() as u64, size);
            return Instant::now();
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
}

/// A better interface comes while the link is on a worse one: the link moves to it within 30 s, once, and stays there.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_link_moves_to_a_better_interface_when_one_comes() {
    let p = pair().await;
    // Only the worse rnsd at first; the link is made over it.
    p.entries(false, true);
    until("A hears B through e2", 40, || p.a.reachable(&p.kb.public())).await;
    assert_eq!(p.linked().await, Some(e("e2")));
    let before = p.a.test_switches();

    // The better one comes (on both devices, as Wi-Fi coming up would).
    let t = Instant::now();
    p.entries(true, true);
    until("the link moves to e1", 30, || p.a.test_link_via(&p.kb.public()) == Some(e("e1"))).await;
    let took = t.elapsed();
    println!("FAILBACK link moved to the better interface in {:.1} s", took.as_secs_f64());
    assert!(took < BOUND);
    assert_eq!(p.a.request(&p.kb.public(), "/x", b"after", Duration::from_secs(20)).await.unwrap(), b"after");

    // No flapping: it stays, and has moved once.
    tokio::time::sleep(Duration::from_secs(25)).await;
    assert_eq!(p.a.test_link_via(&p.kb.public()), Some(e("e1")));
    assert_eq!(p.a.test_switches() - before, 1, "one move up, none after");
}

/// The interface a transfer is on is lost mid-transfer: the file arrives whole over the other interface, and the device is linked
/// again over it, each within 30 s of the loss.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_transfer_carries_on_over_the_other_interface_when_the_one_in_use_is_lost() {
    let p = Arc::new(pair().await);
    // The better interface first: the link is made over it. Then the worse one is added; the link stays where it is.
    p.entries(true, false);
    until("A hears B through e1", 40, || p.a.reachable(&p.kb.public())).await;
    assert_eq!(p.linked().await, Some(e("e1")));
    p.entries(true, true);
    until("e2 is connected on both", 40, || {
        let up = |n: &RnsNode| n.entry_status().iter().any(|(id, st, _)| id == "e2" && *st == cache_rns::EntryState::Connected);
        up(&p.a) && up(&p.b)
    })
    .await;
    assert_eq!(p.a.test_link_via(&p.kb.public()), Some(e("e1")), "adding the worse interface does not move the link");

    let size = 8 * 1024 * 1024;
    let data = random(size, 5);
    let hash = p.b_store.add_bytes(&data).unwrap().hash;
    drop(data);
    let stopped: Arc<Mutex<Option<Instant>>> = Arc::default();
    let relinked: Arc<Mutex<Option<Instant>>> = Arc::default();
    {
        let (p, stopped, relinked) = (p.clone(), stopped.clone(), relinked.clone());
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_millis(50)).await;
                if stopped.lock().unwrap().is_some() && p.a.test_link_via(&p.kb.public()) == Some(e("e2")) {
                    *relinked.lock().unwrap() = Some(Instant::now());
                    break;
                }
            }
        });
    }
    let on_progress = {
        let (p, stopped) = (p.clone(), stopped.clone());
        move |have: u64| {
            let mut s = stopped.lock().unwrap();
            if s.is_none() && have >= 1024 * 1024 {
                // The better rnsd stops: the interface in use is lost.
                *s = Some(Instant::now());
                p.rnsd[0].lock().unwrap().take().unwrap().stop();
            }
        }
    };
    let done = fetch_whole(&p, hash, size as u64, on_progress).await;
    let stopped = stopped.lock().unwrap().expect("the transfer was still going when the interface was lost");
    let to_done = done.duration_since(stopped);
    // The watcher polls fast; give it a moment if the transfer was done first.
    until("the relink was seen", 5, || relinked.lock().unwrap().is_some()).await;
    let to_link = relinked.lock().unwrap().unwrap().duration_since(stopped);
    println!("FAILOVER re-linked over the other interface in {:.1} s; the 8 MB file whole {:.1} s after the loss", to_link.as_secs_f64(), to_done.as_secs_f64());
    assert!(to_link < BOUND, "re-linked within 30 s");
    assert!(to_done < BOUND, "the file whole within 30 s of the loss");
    assert!(p.a_store.get_bytes(&hash).unwrap() == random(size, 5), "byte for byte the original");
    assert_eq!(p.a.test_link_via(&p.kb.public()), Some(e("e2")));
}

/// The only interface is lost: the device shows as not reachable, and the tries to link it again are few (not a busy loop).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn with_no_interface_left_the_device_is_unreachable_and_the_tries_are_bounded() {
    let p = pair().await;
    p.entries(true, false);
    until("A hears B through e1", 40, || p.a.reachable(&p.kb.public())).await;
    assert_eq!(p.linked().await, Some(e("e1")));
    p.rnsd[0].lock().unwrap().take().unwrap().stop();
    let t = Instant::now();
    until("A no longer holds a path to B", 15, || !p.a.reachable(&p.kb.public())).await;
    println!("NO ALTERNATIVE shown unreachable after {:.1} s", t.elapsed().as_secs_f64());
    assert!(p.a.request(&p.kb.public(), "/x", b"gone", Duration::from_secs(5)).await.is_err());
    // A minute: a handful of tries at most (each waits out its own 10 s, then 5, 10, 20, 30 s gaps).
    let before = p.a.test_relink_attempts();
    tokio::time::sleep(Duration::from_secs(60)).await;
    let tries = p.a.test_relink_attempts();
    println!("NO ALTERNATIVE {tries} tries in the loss and the minute after (first {before} in the first moments)");
    assert!(tries >= 1, "it did try");
    assert!(tries <= 6, "bounded: {tries} tries");
    assert!(!p.a.reachable(&p.kb.public()));
}

/// A link that died with nothing saying so (the other device went away without its rnsd telling this one) is found when the network
/// changes: the probe sent within 2 s gets no answer in 5 s, and the link is dropped, long before Prns's own keepalive would say so.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_silently_dead_link_is_found_within_the_probe_time_of_a_network_change() {
    let p = pair().await;
    p.entries(true, false);
    until("A hears B through e1", 40, || p.a.reachable(&p.kb.public())).await;
    assert_eq!(p.linked().await, Some(e("e1")));
    // B stops without a word: A's interface to the rnsd is up and nothing closes A's link.
    p.b.stop();
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert_eq!(p.a.test_link_via(&p.kb.public()), Some(e("e1")), "nothing has said the link is dead");
    let t = Instant::now();
    p.a.network_changed();
    until("the dead link is dropped", 20, || p.a.test_link_via(&p.kb.public()).is_none()).await;
    let took = t.elapsed();
    println!("PROBE the silently dead link was dropped {:.1} s after the network change", took.as_secs_f64());
    // 2 s to start the probe at the latest, 5 s to answer it, and the second the hello adds to its own timer.
    assert!(took < Duration::from_secs(10), "dropped within the probe time");
}

/// The better interface is there, and the device is heard on it, but the worse interface carried the freshest announce, so the
/// node's route to the device leaves by the worse one (the freshest announce decides a route, even over more hops). Before Prns
/// could be told which interface to open a link on, the link stayed on the worse one. Now the link request goes out on the better
/// interface anyway and the link moves to it within 30 s, once, while the route still points at the worse one.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_link_moves_to_a_better_interface_the_route_does_not_leave_by() {
    let p = pair().await;
    p.entries(false, true);
    until("A hears B through e2", 40, || p.a.reachable(&p.kb.public())).await;
    assert_eq!(p.linked().await, Some(e("e2")));
    let before = (p.a.test_switches(), p.a.test_via_moves());

    // B comes onto the better rnsd alone and announces there (rnsd one keeps it), then announces on the worse one: the newer
    // announce, so A's route to B leaves by e2.
    p.b.set_entry_points(&[entry("e1", p.ports[0], 0), entry("e2", p.ports[1], 1)]);
    until("B is connected to e1", 40, || p.b.entry_status().iter().any(|(id, st, _)| id == "e1" && *st == cache_rns::EntryState::Connected)).await;
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert!(p.b.test_announce_on("e2").await, "B announces on e2");
    tokio::time::sleep(Duration::from_secs(1)).await;

    // A comes onto the better rnsd: B was heard there (rnsd one answers A's path request with B's older announce).
    let t = Instant::now();
    p.a.set_entry_points(&[entry("e1", p.ports[0], 0), entry("e2", p.ports[1], 1)]);
    let key = p.kb.public();
    let mut route_at_move = None;
    let end = Instant::now() + BOUND;
    while p.a.test_link_via(&key) != Some(e("e1")) {
        assert!(Instant::now() < end, "the link did not move to e1 within 30 s (route leaves by {:?})", p.a.test_route_entry(&key).await);
        tokio::time::sleep(Duration::from_millis(100)).await;
        // Keep the worse interface the freshest one: B announces on it again, as a device's periodic announce would.
        if t.elapsed().as_secs() % 5 == 4 {
            p.b.test_announce_on("e2").await;
        }
    }
    let took = t.elapsed();
    route_at_move.replace(p.a.test_route_entry(&key).await);
    println!("VIA FAILBACK link moved to the better interface in {:.1} s, route leaves by {:?}", took.as_secs_f64(), route_at_move.as_ref().unwrap());
    assert!(took < BOUND);
    assert_eq!(p.a.test_via_moves() - before.1, 1, "the move was made over an interface the route did not leave by");
    let after = p.a.request(&key, "/x", b"after", Duration::from_secs(20)).await;
    assert_eq!(after.as_deref().ok(), Some(&b"after"[..]), "a request after the move is answered: {after:?}");

    tokio::time::sleep(Duration::from_secs(20)).await;
    assert_eq!(p.a.test_link_via(&key), Some(e("e1")), "it stays");
    assert_eq!(p.a.test_switches() - before.0, 1, "one move up, none after");
}

/// A link that died with nothing saying so is found without anyone reporting a change of the network: it is idle for 8 s, and two
/// probes in a row go unanswered for 5 s each. That is 18 s (plus the supervisor's 1 s look), well inside the 30 s the owner asks for;
/// the transports' own timeouts (22 to 24 s) and Prns's keepalives (minutes) would not do.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_idle_probe_finds_a_silently_dead_link_with_no_report_of_a_network_change() {
    let p = pair().await;
    p.entries(true, false);
    until("A hears B through e1", 40, || p.a.reachable(&p.kb.public())).await;
    assert_eq!(p.linked().await, Some(e("e1")));
    // B stops without a word: A's interface to the rnsd is up (and the rnsd keeps announcing on it) and nothing closes A's link.
    p.b.stop();
    let t = Instant::now();
    tokio::time::sleep(Duration::from_secs(4)).await;
    assert_eq!(p.a.test_link_via(&p.kb.public()), Some(e("e1")), "nothing has said the link is dead, and it is not idle long enough to probe");
    until("the dead link is dropped", 30, || p.a.test_link_via(&p.kb.public()).is_none()).await;
    let took = t.elapsed();
    println!("IDLE PROBE the silently dead link was dropped {:.1} s after B stopped, with no network change reported", took.as_secs_f64());
    // 8 s idle + 2 probes of 5 s + the 1 s look, and a margin for the clock of the first look.
    assert!(took < Duration::from_secs(8 + 2 * 5 + 3), "dropped within 8 s + two probe times, not the transport's 22 to 24 s");
}

/// Only what the node registered is recorded of the announces it hears, so a busy network cannot crowd its devices out of the table
/// (here the stand-in rnsds announce destinations of their own every second); the other device's table is its own; and a stopped
/// node leaves nothing behind.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_heard_table_holds_only_the_linked_devices_and_a_stopped_node_clears_it() {
    use prns_core::routing::links::establish::via::{heard_destinations, heard_on};
    let p = pair().await;
    p.entries(true, true);
    until("A hears B", 40, || p.a.reachable(&p.kb.public())).await;
    let scope = p.a.test_scope();
    let db = cache_rns::destination_for(&p.kb).unwrap();
    until("B is recorded as heard", 30, || !heard_on(scope, &db).is_empty()).await;
    // Give the rnsds' own announces time to arrive too: they are heard by the node but are nobody's device.
    tokio::time::sleep(Duration::from_secs(4)).await;
    assert_eq!(heard_destinations(scope), 1, "only the linked device, not the rnsds' destinations");
    assert_ne!(scope, p.b.test_scope(), "each node has a scope of its own");
    assert!(heard_on(p.b.test_scope(), &db).is_empty(), "B's table holds nothing of B's own destination");
    p.a.stop();
    assert_eq!(heard_destinations(scope), 0, "a stopped node leaves nothing");
}

/// IP permission is lost: the link on an IP interface (here an entry point) is closed by the call itself, not at the supervisor's next
/// look, and its closure is reported once.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn losing_ip_closes_the_links_on_the_ip_interfaces_at_once_and_reports_once() {
    let p = pair().await;
    p.entries(true, false);
    until("A hears B through e1", 40, || p.a.reachable(&p.kb.public())).await;
    assert_eq!(p.linked().await, Some(e("e1")));
    p.a.detach_ip();
    assert_eq!(p.a.test_link_via(&p.kb.public()), None, "the link is gone when the call returns");
    tokio::time::sleep(Duration::from_secs(4)).await;
    let closed = p.a_echo.closed.lock().unwrap().iter().filter(|k| **k == p.kb.public()).count();
    assert_eq!(closed, 1, "one closure, one report (not one per way of learning of it)");
    // IP returns: the entry point is attached again and the device is linked again over it.
    p.entries(true, false);
    until("linked again over e1", 40, || p.a.reachable(&p.kb.public())).await;
    assert_eq!(p.linked().await, Some(e("e1")));
}

/// The interface in use goes away: the closure is reported once, though the supervisor and the node's own close event both learn of it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_closure_of_a_link_lost_with_its_interface_is_reported_once() {
    let p = pair().await;
    // The link is made over e1 first (the better one); e2 is added after, as the other way to go.
    p.entries(true, false);
    until("A hears B", 40, || p.a.reachable(&p.kb.public())).await;
    assert_eq!(p.linked().await, Some(e("e1")));
    p.entries(true, true);
    until("e2 is connected on both", 40, || {
        let up = |n: &RnsNode| n.entry_status().iter().any(|(id, st, _)| id == "e2" && *st == cache_rns::EntryState::Connected);
        up(&p.a) && up(&p.b)
    })
    .await;
    p.rnsd[0].lock().unwrap().take().unwrap().stop();
    until("linked over e2", 30, || p.a.test_link_via(&p.kb.public()) == Some(e("e2"))).await;
    tokio::time::sleep(Duration::from_secs(5)).await;
    let closed = p.a_echo.closed.lock().unwrap().iter().filter(|k| **k == p.kb.public()).count();
    assert_eq!(closed, 1, "one closure, one report");
}

/// The link is on the worse interface; the better one comes, the device was heard on it only by an older announce an rnsd keeps (so
/// only a path request finds it), the worse interface carries the freshest announce, and the first two path requests the supervisor
/// makes get no answer. It asks again, and the third lands: the link is on the better interface within 30 s.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_failback_through_an_entry_with_the_first_two_path_responses_lost_still_moves_within_30_s() {
    let p = pair().await;
    p.entries(false, true);
    until("A hears B through e2", 40, || p.a.reachable(&p.kb.public())).await;
    assert_eq!(p.linked().await, Some(e("e2")));
    let before = (p.a.test_switches(), p.a.test_supervisor_asks());

    p.b.set_entry_points(&[entry("e1", p.ports[0], 0), entry("e2", p.ports[1], 1)]);
    until("B is connected to e1", 40, || p.b.entry_status().iter().any(|(id, st, _)| id == "e1" && *st == cache_rns::EntryState::Connected)).await;
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert!(p.b.test_announce_on("e2").await, "B announces on e2");
    tokio::time::sleep(Duration::from_secs(1)).await;

    p.a.test_lose_supervisor_responses(2);
    let t = Instant::now();
    p.a.set_entry_points(&[entry("e1", p.ports[0], 0), entry("e2", p.ports[1], 1)]);
    let key = p.kb.public();
    let end = Instant::now() + BOUND;
    let mut last_announce = 0;
    while p.a.test_link_via(&key) != Some(e("e1")) {
        assert!(
            Instant::now() < end,
            "the link did not move to e1 within 30 s ({} asks made, route leaves by {:?})",
            p.a.test_supervisor_asks() - before.1,
            p.a.test_route_entry(&key).await
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
        // Keep the worse interface the freshest one: B announces on it again, as a device's periodic announce would.
        if t.elapsed().as_secs() / 5 > last_announce {
            last_announce = t.elapsed().as_secs() / 5;
            p.b.test_announce_on("e2").await;
        }
    }
    let took = t.elapsed();
    let asks = p.a.test_supervisor_asks() - before.1;
    println!("LOST PATH RESPONSES link moved to the better interface in {:.1} s after {asks} asks (the responses to the first 2 lost)", took.as_secs_f64());
    assert!(took < BOUND);
    assert!(asks >= 3, "the two lost asks and the one that was answered: {asks}");
    assert_eq!(p.a.test_switches() - before.0, 1, "one move up");
    assert_eq!(p.a.request(&key, "/x", b"after", Duration::from_secs(20)).await.unwrap(), b"after");
}

/// An idle linked device is probed at a steady, slow rate, and a link with a request on it is never probed: not while the request
/// is out (a long one), and not for the 8 s after it ends (its answer was traffic).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_idle_link_is_probed_steadily_and_a_link_with_a_long_request_on_it_never() {
    let p = pair().await;
    p.entries(true, false);
    until("A hears B through e1", 40, || p.a.reachable(&p.kb.public())).await;
    assert_eq!(p.linked().await, Some(e("e1")));
    let key = p.kb.public();
    let link = p.a.link_id_to(&key);
    tokio::time::sleep(Duration::from_secs(3)).await;

    let before = p.a.test_probes_sent();
    tokio::time::sleep(Duration::from_secs(60)).await;
    let idle = p.a.test_probes_sent() - before;
    println!("IDLE PROBES one idle linked device, 60 s: {idle} probes ({:.1} s apart)", 60.0 / idle.max(1) as f64);
    assert!((5..=8).contains(&idle), "one probe about every 8 to 10 s of idleness: {idle}");
    assert_eq!(p.a.link_id_to(&key), link, "the answered probes kept the one link");

    // A long request (15 s: the answer is slow): the link is not probed while it is on it, nor closed.
    let before = p.a.test_probes_sent();
    let started = Instant::now();
    let answer = p.a.request(&key, "/x", b"slow", Duration::from_secs(40)).await;
    let answer = answer.unwrap_or_else(|e| panic!("the long request failed after {:?}: {e} (links closed: {:?}, probes {})", started.elapsed(), p.a_echo.reasons.lock().unwrap(), p.a.test_probes_sent() - before));
    assert_eq!(answer, b"slow");
    let during = p.a.test_probes_sent() - before;
    println!("BUSY PROBES a link with a 15 s request on it: {during} probes");
    assert_eq!(during, 0, "a link with a request on it is never probed");
    assert_eq!(p.a.link_id_to(&key), link, "and never closed");
    // The end of the request was traffic: the next probe is 8 s on, not at once.
    tokio::time::sleep(Duration::from_secs(5)).await;
    assert_eq!(p.a.test_probes_sent() - before, 0, "no probe within 5 s of the answer");
}

/// IP permission is lost: the interfaces are forgotten before the links on them are dropped (dropping a link arms its relink), so no
/// relink finds an IP interface to go out over, and no link is made over one afterwards.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn losing_ip_forgets_the_interfaces_before_the_links_are_dropped_and_no_link_is_made_over_them() {
    let p = pair().await;
    p.entries(true, true);
    until("A hears B", 40, || p.a.reachable(&p.kb.public())).await;
    let key = p.kb.public();
    assert!(matches!(p.linked().await, Some(Via::Entry(_))));
    p.a.detach_ip();
    assert_eq!(p.a.test_detach_steps(), vec!["forget_interfaces", "entry_points_cleared", "links_dropped"]);
    // The relink tries run (5 s, 10 s, ...): none may end on a link over a revoked entry point.
    let end = Instant::now() + Duration::from_secs(20);
    while Instant::now() < end {
        assert!(!matches!(p.a.test_link_via(&key), Some(Via::Entry(_))), "a link was made over a revoked interface");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(p.a.test_relink_attempts() >= 1, "the relink did try");
}

/// Every link open, move up, relink and lost interface is told to the handler (the app logs them), and the via of the device is the
/// interface of its open link, before and after the move up.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn link_opens_and_move_ups_are_told_and_the_via_is_the_open_links() {
    let p = pair().await;
    let key = p.kb.public();
    let (addr1, addr2) = (format!("127.0.0.1:{}", p.ports[0]), format!("127.0.0.1:{}", p.ports[1]));
    p.entries(false, true);
    until("A hears B through e2", 40, || p.a.reachable(&key)).await;
    assert_eq!(p.linked().await, Some(e("e2")));
    assert_eq!(p.a.link_via_now(&key), Some(e("e2")));
    let opened = format!("link to | opened on {addr2}, rtt");
    assert!(p.a_echo.events.lock().unwrap().iter().any(|l| l.starts_with(&opened) && l.ends_with("opened by this device")), "open told: {:?}", p.a_echo.events.lock().unwrap());

    p.entries(true, true);
    until("the link moves to e1", 30, || p.a.link_via_now(&key) == Some(e("e1"))).await;
    let events = p.a_echo.events.lock().unwrap().clone();
    println!("EVENTS {events:#?}");
    assert!(events.iter().any(|l| l.starts_with(&format!("move up to | trying {addr2} -> {addr1}"))), "trying told: {events:?}");
    assert!(events.iter().any(|l| l.starts_with(&format!("move up to | moved from {addr2} to {addr1}, rtt"))), "moved told: {events:?}");

    // The better rnsd is lost: the interface and the relink are told.
    p.entries(false, true);
    until("the link is on e2 again", 30, || p.a.link_via_now(&key) == Some(e("e2"))).await;
    let events = p.a_echo.events.lock().unwrap().clone();
    assert!(events.iter().any(|l| l.starts_with("interface lost | ") && l.contains(&addr1)), "interface lost told: {events:?}");
    assert!(events.iter().any(|l| l.starts_with("relink to | attempt 1")), "relink told: {events:?}");
    assert!(events.iter().any(|l| l.starts_with(&format!("relink to | made on {addr2}"))), "relink result told: {events:?}");
}

/// An announce on a lower-ranked interface does not replace a fresh route on a higher-ranked one; the lower route takes over at once
/// when the higher interface goes away.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_announce_on_a_lower_interface_does_not_replace_a_fresh_route_and_losing_the_better_falls_to_it_at_once() {
    let p = pair().await;
    let key = p.kb.public();
    let (addr1, addr2) = (format!("127.0.0.1:{}", p.ports[0]), format!("127.0.0.1:{}", p.ports[1]));
    // e1 stands for the relay (rank 3 here), e2 for Bluetooth (rank 1).
    p.a.test_set_rank("e2", 1);
    p.entries(true, true);
    until("A hears B", 40, || p.a.reachable(&key)).await;
    assert!(p.b.test_announce_on("e2").await);
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert!(p.b.test_announce_on("e1").await);
    until("the route is e1", 10, || p.a.via(&key) == Some(e("e1"))).await;
    p.a_echo.moves.lock().unwrap().clear();

    // BLE announces, four times in six seconds, as on the phones.
    for _ in 0..4 {
        assert!(p.b.test_announce_on("e2").await);
        tokio::time::sleep(Duration::from_millis(1500)).await;
        assert_eq!(p.a.via(&key), Some(e("e1")), "a BLE announce replaced the fresh relay route");
    }
    println!("PRNS TABLE after the BLE announces: route leaves by {:?}; Cache holds {:?}", p.a.test_route_entry(&key).await, p.a.via(&key));
    assert!(!p.a_echo.moves.lock().unwrap().contains(&addr2), "no route move to BLE was told: {:?}", p.a_echo.moves.lock().unwrap());

    // The relay interface goes away: the BLE route takes over at once.
    let t = Instant::now();
    p.a.set_entry_points(&[entry("e2", p.ports[1], 1)]);
    until("the route falls to e2", 10, || p.a.via(&key) == Some(e("e2"))).await;
    println!("FALL TO LOWER route took over {:.1} s after the better interface was lost (from {addr1})", t.elapsed().as_secs_f64());
    assert!(t.elapsed() < Duration::from_secs(10));
}
