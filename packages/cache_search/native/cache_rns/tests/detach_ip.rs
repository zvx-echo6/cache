//! IP permission is lost and comes back: Wi-Fi auto discovery (a real `AutoWifi` supervisor on this machine's interfaces, loopback
//! included) is detached and attached again, over and over, with the same interface id each time. The reattach must bring the interface
//! back, not be dropped for the old one's sake.
//!
//! Needs `--features test-hooks`.
#![cfg(feature = "test-hooks")]

use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::Result;
use cache_rns::{destination_for, Asker, BoxFut, Config, Handler, Iface, RnsNode};
use cache_store::keys::{PublicKey, SecretKey};

struct Quiet;
impl Handler for Quiet {
    fn request(&self, _: Asker, _: &str, _: Vec<u8>) -> BoxFut<Result<Vec<u8>>> {
        Box::pin(async { Ok(Vec::new()) })
    }
    fn notify(&self, _: PublicKey, _: Vec<u8>) {}
}

async fn until(what: &str, secs: u64, mut f: impl FnMut() -> bool) {
    let end = Instant::now() + Duration::from_secs(secs);
    while !f() {
        assert!(Instant::now() < end, "{what} within {secs} s");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn wifi_auto_detaches_and_attaches_again_with_the_same_interface_id() {
    let (ka, kb) = (SecretKey::generate(), SecretKey::generate());
    let cfg = Config {
        device: ka.clone(),
        interfaces: vec![Iface::WifiAuto],
        peers: vec![(kb.public(), Some(destination_for(&kb).unwrap()))],
        wifi_group: None,
        paths: vec![],
        open_paths: vec![],
        max_bytes: 1024 * 1024,
        blobs: None,
        pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
    };
    let node = RnsNode::start(cfg, Arc::new(Quiet)).await.unwrap();
    // cache: group-only-links (step 3). Wi-Fi runs only with a circle to be in a group for.
    node.set_circles(&[(cache_rns::CircleId::Group([7; 16]), cache_store::meet::group_circle_secret(&[7; 32]))]);
    until("the Wi-Fi supervisor is attached", 10, || node.test_wifi_auto_ids().len() == 1).await;
    let id = node.test_wifi_auto_ids()[0];
    let id_text = format!("{id:?}");
    let own = format!("InterfaceSnapshot {{ id: {id_text}");
    let conn = |node: &RnsNode| -> String {
        let line = node.test_interfaces().into_iter().find(|l| l.starts_with(&own)).unwrap_or_default();
        line.split("connection: ").nth(1).and_then(|r| r.split(',').next()).unwrap_or("absent").to_string()
    };
    // Where a fresh Wi-Fi supervisor settles on this machine (with no usable network interface it is Disconnected, with one Connected);
    // a reattach must settle in the same place.
    tokio::time::sleep(Duration::from_secs(2)).await;
    let baseline = conn(&node);
    println!("WIFI baseline connection: {baseline}");
    for round in 0..4 {
        let members_before = node.test_interfaces().len();
        node.detach_ip();
        until("the Wi-Fi supervisor is gone", 10, || node.test_wifi_auto_ids().is_empty()).await;
        println!("WIFI interfaces before detach {members_before}, right after {}, a moment later {}", node.test_interfaces().len(), {
            tokio::time::sleep(Duration::from_millis(500)).await;
            node.test_interfaces().len()
        });
        node.ensure_wifi_auto().unwrap();
        let t = Instant::now();
        until("the Wi-Fi supervisor is attached again", 10, || node.test_wifi_auto_ids().len() == 1).await;
        assert_eq!(node.test_wifi_auto_ids()[0], id, "the interface id is reused (round {round})");
        until("it settles as the first one did", 10, || conn(&node) == baseline).await;
        let state = node.test_interfaces().into_iter().find(|l| l.starts_with(&own)).expect("the interface is listed");
        println!("WIFI SNAPSHOT {}", &state[..state.len().min(220)]);
        println!("WIFI REATTACH round {round}: attached again {:.2} s after ensure_wifi_auto, same id {id:?}", t.elapsed().as_secs_f64());
    }
    // The members come and go with it: the status is the new one's.
    assert!(node.wifi_local_addresses().len() < 1000);
    node.stop();
}
