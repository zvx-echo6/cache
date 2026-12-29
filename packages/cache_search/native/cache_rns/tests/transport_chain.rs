//! Cache devices as Reticulum transport nodes (relays), after group-only links (step 4).
//!
//! Between circle members (Wi-Fi and Bluetooth carriers) a device relays: A reaches B through a member M. Over a TCP interface (a hub,
//! a TCP connection or an entry point) it never relays for others: nothing that arrives on it is passed on and nothing of anyone else's is
//! sent out on it, though the device's own traffic over it works as before. Wi-Fi and Bluetooth cannot make a chain on one host, so
//! `Iface::TestRelayListen` and `Iface::TestRelayConnect` (TCP carriers that keep the relaying policy) stand in for them.
//!
//! Needs `--features test-hooks`.
#![cfg(feature = "test-hooks")]

use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::Result;
use cache_rns::{
    destination_for, identity_secret_for, transport_identity_for, Asker, BoxFut, Config, Handler, Iface, RnsNode,
};
use cache_store::keys::{PublicKey, SecretKey};

struct Echo;

impl Handler for Echo {
    fn request(&self, asker: Asker, path: &str, body: Vec<u8>) -> BoxFut<Result<Vec<u8>>> {
        let path = path.to_string();
        Box::pin(async move {
            let who = match asker {
                Asker::Linked(p) => format!("linked:{}", p.fmt_short()),
                Asker::Unlinked => "unlinked".to_string(),
                Asker::Member(p) => format!("member:{}", p.fmt_short()),
            };
            Ok(format!("{path} {who} {}", body.len()).into_bytes())
        })
    }
    fn notify(&self, _from: PublicKey, _body: Vec<u8>) {}
}

fn free_port() -> u16 {
    std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port()
}

fn cfg(device: &SecretKey, iface: Iface, peers: &[&SecretKey]) -> Config {
    Config {
        device: device.clone(),
        interfaces: vec![iface],
        peers: peers.iter().map(|k| (k.public(), Some(destination_for(k).unwrap()))).collect(),
        wifi_group: None,
        paths: vec!["/cache/index".into()],
        open_paths: vec![],
        max_bytes: 1024 * 1024,
        blobs: None,
        pair_local_tcp: false,
        members: Vec::new(),
        transport: true,
        entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
    }
}

async fn start(c: Config) -> Arc<RnsNode> {
    Arc::new(RnsNode::start(c, Arc::new(Echo)).await.unwrap())
}

/// A and B are linked devices; the middle node is what they both connect to, as a circle member (a relaying carrier) or as a hub or
/// stranger (a plain TCP listener, which never relays).
struct Chain {
    a: Arc<RnsNode>,
    mid: Arc<RnsNode>,
    b: Arc<RnsNode>,
    kb: SecretKey,
}

async fn chain(member: bool) -> Chain {
    let (ka, kmid, kb) = (SecretKey::generate(), SecretKey::generate(), SecretKey::generate());
    let port = free_port();
    let addr = format!("127.0.0.1:{port}");
    let (listen, connect) = if member {
        (Iface::TestRelayListen(addr.clone()), Iface::TestRelayConnect(addr.clone()))
    } else {
        (Iface::TcpListen(addr.clone()), Iface::TcpConnect(addr.clone()))
    };
    let mid = start(cfg(&kmid, listen, &[])).await;
    let a = start(cfg(&ka, connect, &[&kb])).await;
    let b = start(cfg(&kb, if member { Iface::TestRelayConnect(addr) } else { Iface::TcpConnect(addr) }, &[&ka])).await;
    Chain { a, mid, b, kb }
}

#[test]
fn the_transport_identity_is_stable_and_not_the_devices_own() {
    let (a, b) = (SecretKey::generate(), SecretKey::generate());
    assert_eq!(transport_identity_for(&a), transport_identity_for(&a), "stable across calls");
    assert_ne!(transport_identity_for(&a), identity_secret_for(&a), "differs from the device's own identity");
    assert_ne!(transport_identity_for(&a), transport_identity_for(&b), "per device");
}

/// Member A, member M, member B: A reaches B through M (two hops).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_circle_member_relays_between_two_members() {
    let Chain { a, mid, b, kb } = chain(true).await;
    let end = Instant::now() + Duration::from_secs(40);
    while !a.reachable(&kb.public()) {
        assert!(Instant::now() < end, "A hears B's announce through M within 40 s");
        let _ = (a.announce().await, mid.announce().await, b.announce().await);
        tokio::time::sleep(Duration::from_millis(300)).await;
    }
    let reply = a.request(&kb.public(), "/cache/index", b"hello", Duration::from_secs(20)).await.unwrap();
    assert!(String::from_utf8(reply).unwrap().starts_with("/cache/index linked:"), "B answered A");
    assert_eq!(a.test_route_hops(destination_for(&kb).unwrap()).await, Some(2), "A's route to B is two hops (through M)");
}

/// Member A, stranger S, member B: A and B can each reach S only as a hub (a TCP listener, whatever its own transport setting says), so
/// A cannot reach B through it and S forwards nothing: neither announce crosses it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_stranger_between_two_members_forwards_nothing() {
    let Chain { a, mid: s, b, kb } = chain(false).await;
    for _ in 0..20 {
        let _ = (a.announce().await, s.announce().await, b.announce().await);
        tokio::time::sleep(Duration::from_millis(300)).await;
    }
    assert!(!a.reachable(&kb.public()), "S does not pass B's announce to A");
    assert_eq!(a.test_route_hops(destination_for(&kb).unwrap()).await, None, "A has no route to B");
    let r = a.request(&kb.public(), "/cache/index", b"hello", Duration::from_secs(8)).await;
    assert!(r.is_err(), "A cannot reach B through S, got {r:?}");
}

/// A hub does not forward for others, but A's own traffic with the hub works (A and the hub are linked devices).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_hub_forwards_nothing_for_others_but_own_traffic_over_it_works() {
    let (ka, kh, kb) = (SecretKey::generate(), SecretKey::generate(), SecretKey::generate());
    let port = free_port();
    let addr = format!("127.0.0.1:{port}");
    let h = start(cfg(&kh, Iface::TcpListen(addr.clone()), &[&ka])).await;
    let a = start(cfg(&ka, Iface::TcpConnect(addr.clone()), &[&kh, &kb])).await;
    let b = start(cfg(&kb, Iface::TcpConnect(addr), &[&ka])).await;
    let end = Instant::now() + Duration::from_secs(40);
    while !a.reachable(&kh.public()) {
        assert!(Instant::now() < end, "A hears the hub's own announce within 40 s");
        let _ = (a.announce().await, h.announce().await, b.announce().await);
        tokio::time::sleep(Duration::from_millis(300)).await;
    }
    let reply = a.request(&kh.public(), "/cache/index", b"hi", Duration::from_secs(20)).await.unwrap();
    assert!(String::from_utf8(reply).unwrap().starts_with("/cache/index linked:"), "the hub answered A over its own link");
    for _ in 0..10 {
        let _ = (a.announce().await, h.announce().await, b.announce().await);
        tokio::time::sleep(Duration::from_millis(300)).await;
    }
    assert!(!a.reachable(&kb.public()), "the hub does not pass B's announce on to A");
    assert!(!b.reachable(&ka.public()), "nor A's to B");
}

/// The allowlisted variant: P has a member link (T, a circle member) and a TCP connection to the rnsd stand-in R, where X (P's own
/// device) and Z (not a member) are. For P's own devices T and X it relays across the hub; for anything else it relays nothing.
/// The router's allowlist is P's peers and group members.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_node_relays_across_its_tcp_connection_for_its_own_devices_only() {
    let (kt, kp, kx, kz, kr) = (SecretKey::generate(), SecretKey::generate(), SecretKey::generate(), SecretKey::generate(), SecretKey::generate());
    let (port_p, port_r) = (free_port(), free_port());
    let r = start(cfg(&kr, Iface::TestRelayListen(format!("127.0.0.1:{port_r}")), &[])).await;
    let mut pc = cfg(&kp, Iface::TestRelayListen(format!("127.0.0.1:{port_p}")), &[&kt, &kx]);
    pc.interfaces.push(Iface::TcpConnect(format!("127.0.0.1:{port_r}")));
    let p = start(pc).await;
    let t = start(cfg(&kt, Iface::TestRelayConnect(format!("127.0.0.1:{port_p}")), &[&kx])).await;
    let x = start(cfg(&kx, Iface::TcpConnect(format!("127.0.0.1:{port_r}")), &[&kt])).await;
    let z = start(cfg(&kz, Iface::TcpConnect(format!("127.0.0.1:{port_r}")), &[&kt])).await;
    let all = [&r, &p, &t, &x, &z];
    let end = Instant::now() + Duration::from_secs(60);
    while !x.reachable(&kt.public()) {
        assert!(Instant::now() < end, "X hears T's announce across P's TCP connection within 60 s");
        for n in all {
            let _ = n.announce().await;
        }
        tokio::time::sleep(Duration::from_millis(300)).await;
    }
    let reply = x.request(&kt.public(), "/cache/index", b"from X", Duration::from_secs(30)).await.unwrap();
    assert!(String::from_utf8(reply).unwrap().starts_with("/cache/index linked:"), "T answered its own device X across the hub");
    for _ in 0..10 {
        for n in all {
            let _ = n.announce().await;
        }
        tokio::time::sleep(Duration::from_millis(300)).await;
    }
    // Z is on the hub too and hears T, but T is not linked to it: a closed path gets no answer.
    let to_t = z.request(&kt.public(), "/cache/index", b"from Z", Duration::from_secs(10)).await;
    assert!(to_t.is_err(), "a non-member on the hub gets no answer, got {to_t:?}");
    // And nothing of Z's crosses to T: P never passed Z's announce onto the member link.
    assert_eq!(t.test_route_hops(destination_for(&kz).unwrap()).await, None, "T holds no route to Z");
}

fn entry(id: &str, port: u16) -> cache_rns::EntryPoint {
    cache_rns::EntryPoint { id: id.into(), host: "127.0.0.1".into(), port, network_name: None, passphrase: None, on: true }
}

/// How the middle node M reaches its two relays.
#[derive(Clone, Copy)]
enum TwoWays {
    /// Two entry points, the phone's Roaming mode.
    EntriesRoaming,
    /// Two entry points, the native TCP mode.
    EntriesNative,
    /// Two plain TCP connections.
    TcpConnects,
}

/// S hangs off rnsd R1 and Z off rnsd R2 (two relays standing in for rnsd, not joined to each other); M has a connection to each.
/// Whether Z hears S would depend on M passing an announce from one connection onto the other. It does in none of the ways: M learns S
/// (the control), but never passes it on. Returns S, Z, M and S's key.
async fn two_links(how: TwoWays) -> (Arc<RnsNode>, Arc<RnsNode>, Arc<RnsNode>, SecretKey) {
    let (ks, kz, km, k1, k2) = (SecretKey::generate(), SecretKey::generate(), SecretKey::generate(), SecretKey::generate(), SecretKey::generate());
    let (p1, p2) = (free_port(), free_port());
    // The rnsd stand-ins keep the relaying policy; S and Z connect to them as ordinary TCP clients.
    let r1 = start(cfg(&k1, Iface::TestRelayListen(format!("127.0.0.1:{p1}")), &[])).await;
    let r2 = start(cfg(&k2, Iface::TestRelayListen(format!("127.0.0.1:{p2}")), &[])).await;
    let s = start(cfg(&ks, Iface::TcpConnect(format!("127.0.0.1:{p1}")), &[&kz])).await;
    let z = start(cfg(&kz, Iface::TcpConnect(format!("127.0.0.1:{p2}")), &[&ks])).await;
    let mut mc = match how {
        TwoWays::TcpConnects => {
            let mut c = cfg(&km, Iface::TcpConnect(format!("127.0.0.1:{p1}")), &[]);
            c.interfaces.push(Iface::TcpConnect(format!("127.0.0.1:{p2}")));
            c
        }
        TwoWays::EntriesRoaming | TwoWays::EntriesNative => {
            let mut c = cfg(&km, Iface::Entry(entry("e1", p1)), &[]);
            c.interfaces.push(Iface::Entry(entry("e2", p2)));
            c.entry_mode_roaming = matches!(how, TwoWays::EntriesRoaming);
            c
        }
    };
    mc.transport = true;
    let m = start(mc).await;
    // Keep the relays alive for the test's length.
    std::mem::forget(r1);
    std::mem::forget(r2);
    (s, z, m, ks)
}

async fn z_never_hears_s(how: TwoWays) {
    let (s, z, m, ks) = two_links(how).await;
    let dest_s = destination_for(&ks).unwrap();
    let end = Instant::now() + Duration::from_secs(40);
    while m.test_route_hops(dest_s).await.is_none() {
        assert!(Instant::now() < end, "M hears S's announce through R1 within 40 s (the control)");
        let _ = (s.announce().await, z.announce().await, m.announce().await);
        tokio::time::sleep(Duration::from_millis(300)).await;
    }
    for _ in 0..30 {
        let _ = (s.announce().await, z.announce().await, m.announce().await);
        tokio::time::sleep(Duration::from_millis(300)).await;
    }
    assert!(!z.reachable(&ks.public()), "M does not rebroadcast S's announce onto its other connection");
    assert_eq!(z.test_route_hops(dest_s).await, None, "Z holds no route to S");
    m.stop();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_phone_with_two_entries_does_not_carry_an_announce_from_one_to_the_other() {
    z_never_hears_s(TwoWays::EntriesRoaming).await;
}

/// Changed meaning (group-only links, step 4): the native TCP mode used to carry an announce between its entries; it no longer does.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_node_in_the_native_mode_no_longer_carries_an_announce_between_its_entries() {
    z_never_hears_s(TwoWays::EntriesNative).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_node_with_two_tcp_connections_does_not_carry_an_announce_from_one_to_the_other() {
    z_never_hears_s(TwoWays::TcpConnects).await;
}
