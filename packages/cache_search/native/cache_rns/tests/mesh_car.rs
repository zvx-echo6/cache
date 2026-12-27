//! A tablet in the car: T has only Bluetooth to the phone P. P has Bluetooth and an entry (Roaming, as a phone's) to rnsd R. X is
//! a member on R. X finds T's `cache.sync.v1` through P and a request from X to T is answered, over at least two hops.
//!
//! Group-only links: P's entry is a TCP hub, which never relays for others, except for the node's own sync devices and current group
//! members (the router's allowlist, set from the peers and the group members). So the car works for members only: X and T are P's
//! linked devices here, and a non-member Z on the same rnsd is neither reached by T nor can it reach T.
//!
//! Needs `--features bluetooth,test-hooks` (the in-process Android bridge; the test relay stands in for rnsd, which relays).
#![cfg(all(feature = "bluetooth", feature = "test-hooks"))]

use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::Result;
use cache_rns::bluetooth::{android_bridge, see_advert, share_a_circle, AndroidBleIngressAdmission, AndroidSession};
use cache_rns::{destination_for, identity_secret_for, Asker, BoxFut, Config, EntryPoint, Handler, Iface, MemberRow, RnsNode};
use cache_store::keys::{PublicKey, SecretKey};

struct Echo;
impl Handler for Echo {
    fn request(&self, _: Asker, _: &str, body: Vec<u8>) -> BoxFut<Result<Vec<u8>>> {
        Box::pin(async move { Ok(body) })
    }
    fn notify(&self, _: PublicKey, _: Vec<u8>) {}
}

/// Records the LXMF messages a node's handler is given.
#[derive(Default)]
struct Rec {
    lxmf: std::sync::Mutex<Vec<Vec<u8>>>,
}
impl Handler for Rec {
    fn request(&self, _: Asker, _: &str, body: Vec<u8>) -> BoxFut<Result<Vec<u8>>> {
        Box::pin(async move { Ok(body) })
    }
    fn notify(&self, _: PublicKey, _: Vec<u8>) {}
    fn lxmf(&self, _: [u8; 64], _: PublicKey, payload: Vec<u8>) {
        self.lxmf.lock().unwrap().push(payload);
    }
}

/// A device's roster row: its key, its Reticulum identity and one shared group.
fn member_row(k: &SecretKey) -> MemberRow {
    let rid = *personal_rns::identity::PrivateIdentityMaterial::from_bytes(identity_secret_for(k)).public().as_bytes();
    (k.public(), rid, vec![[7; 16]])
}

fn rid_of(k: &SecretKey) -> [u8; 64] {
    member_row(k).1
}

fn free_port() -> u16 {
    std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port()
}

fn cfg(key: &SecretKey, peers: &[&SecretKey], interfaces: Vec<Iface>, roaming: bool) -> Config {
    Config {
        device: key.clone(),
        interfaces,
        peers: peers.iter().map(|k| (k.public(), Some(destination_for(k).unwrap()))).collect(),
        wifi_group: None,
        paths: vec!["/cache/index".into()],
        open_paths: vec![],
        max_bytes: 64 * 1024,
        blobs: None,
        pair_local_tcp: false,
        members: Vec::new(),
        transport: true,
        entry_mode_roaming: roaming, ingress_control: true, route_dir: None, route_bluetooth: false,
    }
}

#[derive(Clone, Copy, PartialEq)]
enum Scenario {
    /// X finds T from T's announce and asks it.
    Forward,
    /// T asks for X's path (Bluetooth does not carry announces to T) and asks X.
    Reverse,
    /// Z, a non-member on the same rnsd, and T: neither reaches the other (X, a member, still reaches T as the control).
    Stranger,
    /// X and T are group members (P lists both): X's LXMF message (a position) reaches T through P and X gets a receipt.
    Lxmf,
    /// P does not list T as a member (T is only its linked device): T's `lxmf.delivery` is not relayed, so X's message gets no receipt.
    LxmfNonMember,
}

async fn car(scenario: Scenario) {
    let (kt, kp, kx, kz, kr) = (SecretKey::generate(), SecretKey::generate(), SecretKey::generate(), SecretKey::generate(), SecretKey::generate());
    let port = free_port();
    // R stands in for rnsd: it relays between its connections (the test relay carriers keep the relaying policy).
    let r = Arc::new(RnsNode::start(cfg(&kr, &[], vec![Iface::TestRelayListen(format!("127.0.0.1:{port}"))], false), Arc::new(Echo)).await.unwrap());
    let x = Arc::new(RnsNode::start(cfg(&kx, &[&kt], vec![Iface::TcpConnect(format!("127.0.0.1:{port}"))], false), Arc::new(Echo)).await.unwrap());
    // Z knows T's key (so it can ask for it) but is not linked to it, and P has no idea of Z.
    let z = Arc::new(RnsNode::start(cfg(&kz, &[&kt], vec![Iface::TcpConnect(format!("127.0.0.1:{port}"))], false), Arc::new(Echo)).await.unwrap());
    let rec_t = Arc::new(Rec::default());
    let t = Arc::new(RnsNode::start(cfg(&kt, &[&kx], vec![], false), rec_t.clone()).await.unwrap());
    // P is linked to T and X: their destinations are the ones it relays for across its entry.
    let p = Arc::new(RnsNode::start(cfg(&kp, &[&kt, &kx], vec![], true), Arc::new(Echo)).await.unwrap());
    p.set_entry_points(&[EntryPoint { id: "r".into(), host: "127.0.0.1".into(), port, network_name: None, passphrase: None, on: true }]);

    if matches!(scenario, Scenario::Lxmf | Scenario::LxmfNonMember) {
        // Group positions are LXMF messages to the members' `lxmf.delivery` destinations: P relays those across its hub too.
        x.set_members(&[member_row(&kt)]);
        t.set_members(&[member_row(&kx)]);
        p.set_members(&if scenario == Scenario::Lxmf { vec![member_row(&kx), member_row(&kt)] } else { vec![member_row(&kx)] });
    }
    share_a_circle(&t, &p); // cache: group-only-links
    let st = AndroidSession::attach(&t, &kt).unwrap();
    let sp = AndroidSession::attach(&p, &kp).unwrap();
    let tb = android_bridge(st.handle()).unwrap();
    let pb = android_bridge(sp.handle()).unwrap();
    let start = Instant::now();
    while tb.radio_state() == 0 || pb.radio_state() == 0 {
        assert!(start.elapsed() < Duration::from_secs(10), "both supervisors ask the virtual platform for its radio");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    tb.set_psm(0);
    pb.set_psm(0);
    assert!(tb.link_up(1, [2, 0, 0, 0, 0, 2], None, false));
    assert!(see_advert(&pb, &tb, [2, 0, 0, 0, 0, 1])); // cache: group-only-links
    assert!(pb.link_up(1, [2, 0, 0, 0, 0, 1], None, true));
    let pump = tokio::spawn(async move {
        let mut bytes = vec![0; 4096];
        loop {
            for (from, to) in [(&tb, &pb), (&pb, &tb)] {
                let n = from.control_out(1, &mut bytes);
                if n > 0 && to.control_in(1, &bytes[..n]) == AndroidBleIngressAdmission::Accepted {
                    assert!(from.commit_control_out(1));
                }
                let n = from.data_out(1, &mut bytes);
                if n > 0 && to.data_in(1, &bytes[..n]) == AndroidBleIngressAdmission::Accepted {
                    assert!(from.commit_data_out(1));
                }
            }
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
    });
    let all = [&t, &p, &x, &z, &r];
    let announce_all = || async move {
        for n in all {
            let _ = n.announce().await;
        }
    };
    match scenario {
        Scenario::Reverse => {
            // X and P announce (P learns X over its entry); T announces nothing and asks for X's path itself.
            for _ in 0..10 {
                announce_all().await;
                tokio::time::sleep(Duration::from_millis(300)).await;
            }
            let reply = t.request(&kx.public(), "/cache/index", b"from T", Duration::from_secs(40)).await;
            assert_eq!(reply.expect("the request is answered through P"), b"from T");
            assert!(t.test_route_hops(destination_for(&kx).unwrap()).await.is_some_and(|h| h >= 2), "two hops or more");
        }
        Scenario::Lxmf | Scenario::LxmfNonMember => {
            // Every node announces both destinations (the test relay, like rnsd, does not forward path requests).
            for _ in 0..15 {
                announce_all().await;
                tokio::time::sleep(Duration::from_millis(300)).await;
            }
            let sent = tokio::time::timeout(Duration::from_secs(20), x.send_lxmf(&rid_of(&kt), b"position")).await;
            if scenario == Scenario::Lxmf {
                let receipt = sent.expect("the receipt arrives in time").expect("X's message to T is delivered through P");
                assert_eq!(receipt.message_id.len(), 32);
                let start = Instant::now();
                while rec_t.lxmf.lock().unwrap().is_empty() {
                    assert!(start.elapsed() < Duration::from_secs(10), "T's handler is given the message");
                    tokio::time::sleep(Duration::from_millis(50)).await;
                }
                assert_eq!(rec_t.lxmf.lock().unwrap()[0], b"position");
            } else {
                assert!(!matches!(sent, Ok(Ok(_))), "no receipt for a destination P does not list: {:?}", sent.as_ref().map(|r| r.is_ok()));
                tokio::time::sleep(Duration::from_secs(1)).await;
                assert!(rec_t.lxmf.lock().unwrap().is_empty(), "T's handler gets nothing");
            }
        }
        Scenario::Forward | Scenario::Stranger => {
            let start = Instant::now();
            while !x.reachable(&kt.public()) {
                assert!(start.elapsed() < Duration::from_secs(60), "X hears T's announce through P within 60 s");
                announce_all().await;
                tokio::time::sleep(Duration::from_millis(300)).await;
            }
            let reply = x.request(&kt.public(), "/cache/index", b"from X", Duration::from_secs(30)).await;
            assert_eq!(reply.expect("the request is answered through P"), b"from X");
            assert!(x.test_route_hops(destination_for(&kt).unwrap()).await.is_some_and(|h| h >= 2), "two hops or more");
            if scenario == Scenario::Stranger {
                for _ in 0..20 {
                    announce_all().await;
                    tokio::time::sleep(Duration::from_millis(300)).await;
                }
                // Z is not P's device: P never passes its announce to Bluetooth, so T holds no route to it, and a request fails.
                assert!(!t.reachable(&kz.public()), "T never hears Z's announce through P");
                assert!(!t.find_path_dest(destination_for(&kz).unwrap(), Duration::from_secs(10)).await, "P does not answer T's path request for a non-member");
                assert_eq!(t.test_route_hops(destination_for(&kz).unwrap()).await, None, "T holds no route to Z");
                // Z hears T's announce (T is P's device) and asks it, but T is not linked to Z: a closed path gets no answer.
                let to_t = z.request(&kt.public(), "/cache/index", b"from Z", Duration::from_secs(10)).await;
                assert!(to_t.is_err(), "a non-member on the hub gets no answer from T, got {to_t:?}");
            }
        }
    }
    pump.abort();
    let _ = pump.await;
    drop((st, sp));
    for n in [&t, &p, &x, &z, &r] {
        n.stop();
    }
}

/// Members only (group-only links): X, P's device on the rnsd, finds T over Bluetooth through P's entry, two hops.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_tablet_with_only_bluetooth_is_reached_through_a_phone_with_a_roaming_entry() {
    car(Scenario::Forward).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_tablet_with_only_bluetooth_reaches_a_device_on_the_phones_entry_by_path_request() {
    car(Scenario::Reverse).await;
}

/// A non-member on the hub does not reach the tablet through the phone, and the tablet does not reach it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_non_member_on_the_hub_does_not_reach_the_tablet_through_the_phone_nor_the_tablet_it() {
    car(Scenario::Stranger).await;
}

/// Group positions (LXMF to members' `lxmf.delivery`) cross the hub to a Bluetooth-only member tablet, with a receipt.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_member_reaches_the_bluetooth_only_tablet_with_an_lxmf_message_across_the_hub() {
    car(Scenario::Lxmf).await;
}

/// A destination the phone does not list as a member is not relayed an LXMF message: no receipt, nothing at the handler.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_lxmf_message_to_a_device_the_phone_does_not_list_is_not_relayed() {
    car(Scenario::LxmfNonMember).await;
}
