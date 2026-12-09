//! Cache devices as Reticulum transport nodes (relays): A and C each connect only to B's TCP listener and have no connection
//! to each other. With B's transport on, A reaches C through B (two hops); with it off, A cannot.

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

fn cfg(device: &SecretKey, iface: Iface, peers: &[&SecretKey], transport: bool) -> Config {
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
        transport,
        entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
    }
}

async fn start(c: Config) -> Arc<RnsNode> {
    Arc::new(RnsNode::start(c, Arc::new(Echo)).await.unwrap())
}

/// A and C share the key pair of linked devices; B is a plain hub that both connect to. `b_transport` is B's setting; A and C
/// keep the default (on).
struct Chain {
    a: Arc<RnsNode>,
    b: Arc<RnsNode>,
    c: Arc<RnsNode>,
    kc: SecretKey,
}

async fn chain(b_transport: bool) -> Chain {
    let (ka, kb, kc) = (SecretKey::generate(), SecretKey::generate(), SecretKey::generate());
    let port = free_port();
    let b = start(cfg(&kb, Iface::TcpListen(format!("127.0.0.1:{port}")), &[], b_transport)).await;
    let a = start(cfg(&ka, Iface::TcpConnect(format!("127.0.0.1:{port}")), &[&kc], true)).await;
    let c = start(cfg(&kc, Iface::TcpConnect(format!("127.0.0.1:{port}")), &[&ka], true)).await;
    Chain { a, b, c, kc }
}

#[test]
fn the_transport_identity_is_stable_and_not_the_devices_own() {
    let (a, b) = (SecretKey::generate(), SecretKey::generate());
    assert_eq!(transport_identity_for(&a), transport_identity_for(&a), "stable across calls");
    assert_ne!(transport_identity_for(&a), identity_secret_for(&a), "differs from the device's own identity");
    assert_ne!(transport_identity_for(&a), transport_identity_for(&b), "per device");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_relay_carries_a_link_between_two_devices_that_only_know_it() {
    let Chain { a, b, c, kc, .. } = chain(true).await;
    let end = Instant::now() + Duration::from_secs(40);
    while !a.reachable(&kc.public()) {
        assert!(Instant::now() < end, "A hears C's announce through B within 40 s");
        let _ = (a.announce().await, b.announce().await, c.announce().await);
        tokio::time::sleep(Duration::from_millis(300)).await;
    }
    let reply = a.request(&kc.public(), "/cache/index", b"hello", Duration::from_secs(20)).await.unwrap();
    assert!(String::from_utf8(reply).unwrap().starts_with("/cache/index linked:"), "C answered A");
    #[cfg(feature = "test-hooks")]
    assert_eq!(a.test_route_hops(destination_for(&kc).unwrap()).await, Some(2), "A's route to C is two hops (through B)");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn without_the_relay_a_cannot_reach_c() {
    let Chain { a, b, c, kc, .. } = chain(false).await;
    for _ in 0..20 {
        let _ = (a.announce().await, b.announce().await, c.announce().await);
        tokio::time::sleep(Duration::from_millis(300)).await;
    }
    assert!(!a.reachable(&kc.public()), "B does not rebroadcast C's announce");
    let r = a.request(&kc.public(), "/cache/index", b"hello", Duration::from_secs(8)).await;
    assert!(r.is_err(), "no route to C without a relay, got {r:?}");
    #[cfg(feature = "test-hooks")]
    assert_eq!(a.test_route_hops(destination_for(&kc).unwrap()).await, None);
}


fn entry(id: &str, port: u16) -> cache_rns::EntryPoint {
    cache_rns::EntryPoint { id: id.into(), host: "127.0.0.1".into(), port, network_name: None, passphrase: None, on: true }
}

/// S hangs off rnsd R1 and Z off rnsd R2 (two relays, not joined to each other); M has an entry on each. Whether Z hears S depends on
/// M passing an announce from one entry onto the other: it does with the native TCP mode and does not in Roaming mode (a phone's).
async fn two_entries(m_roaming: bool) -> (Arc<RnsNode>, Arc<RnsNode>, SecretKey) {
    let (ks, kz, km, k1, k2) = (SecretKey::generate(), SecretKey::generate(), SecretKey::generate(), SecretKey::generate(), SecretKey::generate());
    let (p1, p2) = (free_port(), free_port());
    let r1 = start(cfg(&k1, Iface::TcpListen(format!("127.0.0.1:{p1}")), &[], true)).await;
    let r2 = start(cfg(&k2, Iface::TcpListen(format!("127.0.0.1:{p2}")), &[], true)).await;
    let s = start(cfg(&ks, Iface::TcpConnect(format!("127.0.0.1:{p1}")), &[&kz], true)).await;
    let z = start(cfg(&kz, Iface::TcpConnect(format!("127.0.0.1:{p2}")), &[&ks], true)).await;
    let mut mc = cfg(&km, Iface::Entry(entry("e1", p1)), &[], true);
    mc.interfaces.push(Iface::Entry(entry("e2", p2)));
    mc.entry_mode_roaming = m_roaming;
    let m = start(mc).await;
    // Keep the relays alive for the test's length.
    std::mem::forget(r1);
    std::mem::forget(r2);
    std::mem::forget(m);
    (s, z, ks)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_phone_with_two_entries_does_not_carry_an_announce_from_one_to_the_other() {
    let (s, z, ks) = two_entries(true).await;
    for _ in 0..40 {
        let _ = s.announce().await;
        let _ = z.announce().await;
        tokio::time::sleep(Duration::from_millis(300)).await;
    }
    assert!(!z.reachable(&ks.public()), "a Roaming entry does not rebroadcast onto another Roaming entry");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_node_in_the_native_mode_carries_an_announce_between_its_entries() {
    let (s, z, ks) = two_entries(false).await;
    let end = Instant::now() + Duration::from_secs(40);
    while !z.reachable(&ks.public()) {
        assert!(Instant::now() < end, "Z hears S through M within 40 s");
        let _ = s.announce().await;
        let _ = z.announce().await;
        tokio::time::sleep(Duration::from_millis(300)).await;
    }
}
