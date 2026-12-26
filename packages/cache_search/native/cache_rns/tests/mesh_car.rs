//! A tablet in the car: T has only Bluetooth to the phone P. P has Bluetooth and an entry (Roaming, as a phone's) to rnsd R. X is
//! on R. X finds T's `cache.sync.v1` through P and a request from X to T is answered, over at least two hops.
//!
//! Needs `--features bluetooth` (the in-process Android bridge); the hop count is checked with `test-hooks` too.
#![cfg(feature = "bluetooth")]

use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::Result;
use cache_rns::bluetooth::{android_bridge, see_advert, share_a_circle, AndroidBleIngressAdmission, AndroidSession};
use cache_rns::{destination_for, Asker, BoxFut, Config, EntryPoint, Handler, Iface, RnsNode};
use cache_store::keys::{PublicKey, SecretKey};

struct Echo;
impl Handler for Echo {
    fn request(&self, _: Asker, _: &str, body: Vec<u8>) -> BoxFut<Result<Vec<u8>>> {
        Box::pin(async move { Ok(body) })
    }
    fn notify(&self, _: PublicKey, _: Vec<u8>) {}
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

/// `reverse`: false, X finds T from T's announce; true, T asks for X's path (Bluetooth does not carry announces to T) and asks X.
async fn car(reverse: bool) {
    let (kt, kp, kx, kr) = (SecretKey::generate(), SecretKey::generate(), SecretKey::generate(), SecretKey::generate());
    let port = free_port();
    let r = Arc::new(RnsNode::start(cfg(&kr, &[], vec![Iface::TcpListen(format!("127.0.0.1:{port}"))], false), Arc::new(Echo)).await.unwrap());
    let x = Arc::new(RnsNode::start(cfg(&kx, &[&kt], vec![Iface::TcpConnect(format!("127.0.0.1:{port}"))], false), Arc::new(Echo)).await.unwrap());
    let t = Arc::new(RnsNode::start(cfg(&kt, &[&kx], vec![], false), Arc::new(Echo)).await.unwrap());
    let p = Arc::new(RnsNode::start(cfg(&kp, &[], vec![], true), Arc::new(Echo)).await.unwrap());
    p.set_entry_points(&[EntryPoint { id: "r".into(), host: "127.0.0.1".into(), port, network_name: None, passphrase: None, on: true }]);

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
    let (reply, hops) = if reverse {
        // X and P announce (P learns X over its entry); T announces nothing and asks for X's path itself.
        for _ in 0..10 {
            let _ = (p.announce().await, x.announce().await);
            tokio::time::sleep(Duration::from_millis(300)).await;
        }
        let reply = t.request(&kx.public(), "/cache/index", b"from T", Duration::from_secs(40)).await;
        #[cfg(feature = "test-hooks")]
        let hops = t.test_route_hops(destination_for(&kx).unwrap()).await;
        #[cfg(not(feature = "test-hooks"))]
        let hops = None::<u8>;
        (reply, hops)
    } else {
        let start = Instant::now();
        while !x.reachable(&kt.public()) {
            assert!(start.elapsed() < Duration::from_secs(60), "X hears T's announce through P within 60 s");
            let _ = (t.announce().await, p.announce().await, x.announce().await);
            tokio::time::sleep(Duration::from_millis(300)).await;
        }
        let reply = x.request(&kt.public(), "/cache/index", b"from X", Duration::from_secs(30)).await;
        #[cfg(feature = "test-hooks")]
        let hops = x.test_route_hops(destination_for(&kt).unwrap()).await;
        #[cfg(not(feature = "test-hooks"))]
        let hops = None::<u8>;
        (reply, hops)
    };
    pump.abort();
    let _ = pump.await;
    drop((st, sp));
    for n in [&t, &p, &x, &r] {
        n.stop();
    }
    let want: &[u8] = if reverse { b"from T" } else { b"from X" };
    assert_eq!(reply.expect("the request is answered through P"), want);
    #[cfg(feature = "test-hooks")]
    assert!(hops.is_some_and(|h| h >= 2), "the route held to the far device is two hops or more, got {hops:?}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_tablet_with_only_bluetooth_is_reached_through_a_phone_with_a_roaming_entry() {
    car(false).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_tablet_with_only_bluetooth_reaches_a_device_on_the_phones_entry_by_path_request() {
    car(true).await;
}
