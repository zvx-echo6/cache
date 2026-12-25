//! Nearby linking on real Prns nodes over loopback TCP (the test switch makes TCP count as local): what a pairing address
//! answers and when, and that its announces stop when its page closes.

use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{bail, Result};
use cache_rns::nearby::NAME_PATH;
use cache_rns::{Asker, BoxFut, Config, Handler, Iface, PairSelf, RnsNode};
use cache_store::keys::{PublicKey, SecretKey};

struct Quiet;

impl Handler for Quiet {
    fn request(&self, _asker: Asker, _path: &str, _body: Vec<u8>) -> BoxFut<Result<Vec<u8>>> {
        Box::pin(async { bail!("no") })
    }
    fn notify(&self, _from: PublicKey, _body: Vec<u8>) {}
}

async fn node(iface: Iface, local_tcp: bool) -> Arc<RnsNode> {
    let cfg = Config {
        device: SecretKey::generate(),
        interfaces: vec![iface],
        peers: vec![],
        wifi_group: None,
        paths: vec![],
        open_paths: vec![],
        max_bytes: 1024 * 1024,
        blobs: None,
        pair_local_tcp: local_tcp, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
    };
    Arc::new(RnsNode::start(cfg, Arc::new(Quiet)).await.unwrap())
}

async fn listening_node(local_tcp: bool) -> (Arc<RnsNode>, u16) {
    let node = node(Iface::TcpListen("127.0.0.1:0".into()), local_tcp).await;
    let addresses = node.tcp_listen_addresses();
    assert_eq!(addresses.len(), 1);
    assert!(addresses[0].ip().is_loopback());
    let port = addresses[0].port();
    assert_ne!(port, 0);
    (node, port)
}

async fn until(what: &str, secs: u64, mut f: impl FnMut() -> bool) {
    let end = Instant::now() + Duration::from_secs(secs);
    while !f() {
        assert!(Instant::now() < end, "{what} within {secs} s");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

fn me(name: &str, kind: &str) -> PairSelf {
    PairSelf { name: name.into(), kind: Some(kind.into()) }
}

/// A node that never opened its page gets no answer to the name path; one with its page open does; after the page closes its
/// announces stop, its name path is silent again, and it drops out of the other's list. A used address is not used again.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn name_privacy_and_page_close() {
    let (a, port) = listening_node(true).await;
    let b = node(Iface::TcpConnect(format!("127.0.0.1:{port}")), true).await;
    a.pair_open(me("Desk", "computer")).await.unwrap();

    // B never opened its page. Its first pairing address is announced anyway (a test hook), so A can reach it, and it is
    // still silent on the name path.
    let unopened = b.nearby().pool()[0];
    let n = a.nearby().clone();
    // The hook announces once, and B's TCP connection to A is made in the background: an announce sent before it is up reaches
    // no one and is not sent again (this test failed on a busy runner with "A to hear ... within 20 s"). So B announces again
    // every second until A has heard it.
    let end = Instant::now() + Duration::from_secs(20);
    while n.announces_heard(&unopened) == 0 {
        assert!(Instant::now() < end, "A to hear B's unopened pairing address within 20 s");
        b.nearby().announce_unopened(0).await;
        for _ in 0..10 {
            if n.announces_heard(&unopened) > 0 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    }
    let r = a.nearby().ask(unopened, NAME_PATH, b"", Duration::from_secs(4)).await;
    assert!(r.is_err(), "a node that never opened its page answers no name: {r:?}");
    assert!(a.pair_list().is_empty(), "and is not listed");

    // Page open: it answers, and A lists it with the name and kind.
    b.pair_open(me("Phone", "phone")).await.unwrap();
    let active = b.nearby().active().expect("a page is open");
    until("A to list B", 30, || a.pair_list().iter().any(|d| d.name.as_deref() == Some("Phone") && d.kind.as_deref() == Some("phone"))).await;
    let got = a.nearby().ask(active, NAME_PATH, b"", Duration::from_secs(5)).await.unwrap();
    let v: serde_json::Value = serde_json::from_slice(&got).unwrap();
    assert_eq!((v["name"].as_str(), v["kind"].as_str()), (Some("Phone"), Some("phone")));

    // Page closed: the announces stop.
    b.pair_close().await;
    tokio::time::sleep(Duration::from_millis(1500)).await;
    let heard = a.nearby().announces_heard(&active);
    assert!(heard > 0);
    tokio::time::sleep(Duration::from_secs(15)).await;
    assert_eq!(a.nearby().announces_heard(&active), heard, "no new announce from the closed page for 15 s");
    let r = a.nearby().ask(active, NAME_PATH, b"", Duration::from_secs(4)).await;
    assert!(r.is_err(), "the name path no longer answers: {r:?}");
    until("B to drop out of A's list", 20, || a.pair_list().is_empty()).await;

    // The next page takes a different pairing address.
    b.pair_open(me("Phone", "phone")).await.unwrap();
    assert_ne!(b.nearby().active().unwrap(), active, "a pairing address is never reused");
    a.stop();
    b.stop();
}

/// In production TCP is not local: a pairing address is not announced on it, and an announce heard on it is not listed.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn no_pairing_announce_on_tcp_by_default() {
    let (a, port) = listening_node(false).await;
    let b = node(Iface::TcpConnect(format!("127.0.0.1:{port}")), false).await;
    a.pair_open(me("Desk", "computer")).await.unwrap();
    b.pair_open(me("Phone", "phone")).await.unwrap();
    let dest = b.nearby().active().unwrap();
    // The node's own announce (every 30 s) is heard, so the TCP link works; the pairing address is never sent.
    let own = a.nearby().clone();
    tokio::time::sleep(Duration::from_secs(12)).await;
    assert_eq!(own.announces_heard(&dest), 0, "no pairing announce on a TCP interface");
    assert!(a.pair_list().is_empty() && b.pair_list().is_empty());
    a.stop();
    b.stop();
}

/// A page that is left open closes itself after 15 minutes (the test clock): its paths go and it stops being announced.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_page_left_open_closes_after_fifteen_minutes() {
    let (a, _) = listening_node(true).await;
    a.pair_open(me("Desk", "computer")).await.unwrap();
    let dest = a.nearby().active().expect("open");
    a.nearby().skew_clock(14 * 60 * 1000);
    tokio::time::sleep(Duration::from_millis(800)).await;
    assert_eq!(a.nearby().active(), Some(dest), "still open at 14 minutes");
    a.nearby().skew_clock(61 * 1000);
    until("the page to close", 5, || a.nearby().active().is_none()).await;
    assert_eq!(a.pair_status().state, "idle");
    a.stop();
}

/// Only a `cache.pair.v1` announce is taken for one: a device's ordinary announce (its main destination) is heard but is
/// not a pairing announce, so it is never counted, listed or contacted.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_ordinary_announce_is_not_a_pairing_announce() {
    let (a, port) = listening_node(true).await;
    let b = node(Iface::TcpConnect(format!("127.0.0.1:{port}")), true).await;
    a.pair_open(me("Desk", "computer")).await.unwrap();
    let main = b.destination();
    b.announce().await.unwrap();
    tokio::time::sleep(Duration::from_secs(4)).await;
    assert_eq!(a.nearby().announces_heard(&main), 0, "B's main announce is not a pairing announce");
    assert!(a.pair_list().is_empty());
    // A real pairing announce, in the same conditions, is recognised.
    b.pair_open(me("Phone", "phone")).await.unwrap();
    let pair = b.nearby().active().unwrap();
    let n = a.nearby().clone();
    until("the pairing announce to be heard", 20, || n.announces_heard(&pair) > 0).await;
    a.stop();
    b.stop();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn ephemeral_listener_receipts_stay_owned_until_node_stop() {
    let ((a, first), (b, second)) = tokio::join!(listening_node(true), listening_node(true));
    assert_ne!(first, second, "two live listeners cannot share a loopback endpoint");
    for n in [&a, &b] {
        let addr = n.tcp_listen_addresses()[0];
        let error = std::net::TcpListener::bind(addr).unwrap_err();
        assert_eq!(error.kind(), std::io::ErrorKind::AddrInUse,
            "reported endpoint is still owned by the actual node listener");
    }
    a.stop(); b.stop();
}

// ---- group invites: the group's details wait for the inviter's tap on the words ----

use cache_rns::{InviteInfo, InviteReady, PairPageMode};
use std::sync::Mutex;

/// A handler that keeps every finished group invite exchange it is told of.
#[derive(Default)]
struct Capture(Mutex<Vec<InviteReady>>);

impl Handler for Capture {
    fn request(&self, _asker: Asker, _path: &str, _body: Vec<u8>) -> BoxFut<Result<Vec<u8>>> {
        Box::pin(async { bail!("no") })
    }
    fn notify(&self, _from: PublicKey, _body: Vec<u8>) {}
    fn group_invite_ready(&self, ready: InviteReady) {
        self.0.lock().unwrap().push(ready);
    }
}

async fn capturing(iface: Iface) -> (Arc<RnsNode>, Arc<Capture>) {
    let cfg = Config {
        device: SecretKey::generate(),
        interfaces: vec![iface],
        peers: vec![],
        wifi_group: None,
        paths: vec![],
        open_paths: vec![],
        max_bytes: 1024 * 1024,
        blobs: None,
        pair_local_tcp: true, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
    };
    let seen = Arc::new(Capture::default());
    (Arc::new(RnsNode::start(cfg, seen.clone()).await.unwrap()), seen)
}

fn the_invite() -> InviteInfo {
    InviteInfo { id: "ab".repeat(16), group: "cd".repeat(16), roster: "ef".repeat(32), name: "Family".into(), members: 3, from: "Desk".into() }
}

/// A (the inviter, listening) and B (the invited device) with their group invitation pages open and B in A's list; A then invites B.
async fn invite_over_nearby(older_inviter: bool, older_joiner: bool) -> (Arc<RnsNode>, Arc<RnsNode>, Arc<Capture>, Arc<Capture>) {
    let (a, seen_a) = capturing(Iface::TcpListen("127.0.0.1:0".into())).await;
    let port = a.tcp_listen_addresses()[0].port();
    let (b, seen_b) = capturing(Iface::TcpConnect(format!("127.0.0.1:{port}"))).await;
    a.nearby().act_as_older_cache(older_inviter, false);
    b.nearby().act_as_older_cache(false, older_joiner);
    a.pair_open_scoped(me("Desk", "computer"), PairPageMode::GroupInvites).await.unwrap();
    b.pair_open_scoped(me("Phone", "phone"), PairPageMode::GroupInvites).await.unwrap();
    until("A to list B", 30, || a.pair_list().iter().any(|d| d.name.as_deref() == Some("Phone"))).await;
    let id = a.pair_list().into_iter().find(|d| d.name.as_deref() == Some("Phone")).unwrap().id;
    a.pair_invite(&id, me("Desk", "computer"), the_invite()).await.unwrap();
    (a, b, seen_a, seen_b)
}

/// The invited device is told nothing about the group by the Nearby exchange: not its id, roster hash, name, size or the inviter's
/// name. The inviter holds all of it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_invited_device_learns_no_group_details_from_the_exchange() {
    let (a, b, seen_a, seen_b) = invite_over_nearby(false, false).await;
    until("both to hold the words", 30, || !seen_a.0.lock().unwrap().is_empty() && !seen_b.0.lock().unwrap().is_empty()).await;
    let (inviter, invited) = (seen_a.0.lock().unwrap()[0].clone(), seen_b.0.lock().unwrap()[0].clone());
    assert!(inviter.inviter && !invited.inviter);
    assert_eq!(inviter.info, the_invite());
    assert_eq!(inviter.words, invited.words, "both show the same three words");
    assert_eq!(invited.info, InviteInfo { id: the_invite().id, ..InviteInfo::default() }, "only the invite's own id");
    a.stop();
    b.stop();
}

/// An older Cache answers a group invite whose start it does not know with a plain `busy`: the inviter says the other device must
/// update, rather than "busy".
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_older_joiner_that_cannot_take_the_new_start_is_told_to_update() {
    let (a, b, _, seen_b) = invite_over_nearby(false, true).await;
    until("A to say why", 30, || a.pair_status().state == "dropped").await;
    let s = a.pair_status();
    assert_eq!(s.reason, Some("update"), "{s:?}");
    assert!(seen_b.0.lock().unwrap().is_empty(), "nothing was exchanged");
    a.stop();
    b.stop();
}

/// An older inviter still sends the details with its start: a new invited device takes them as it always did.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_new_joiner_still_takes_an_older_inviters_details() {
    let (a, b, seen_a, seen_b) = invite_over_nearby(true, false).await;
    until("both to hold the words", 30, || !seen_a.0.lock().unwrap().is_empty() && !seen_b.0.lock().unwrap().is_empty()).await;
    assert_eq!(seen_b.0.lock().unwrap()[0].info, the_invite());
    a.stop();
    b.stop();
}
