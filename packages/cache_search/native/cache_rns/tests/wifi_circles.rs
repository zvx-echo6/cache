//! Wi-Fi discovery groups after group-only links (step 3): a device is never in Prns's default group; it joins one group per circle,
//! named from the circle's secret and the day (the day turns at midnight UTC, with a 10-minute overlap either side), and the fixed Nearby
//! group while its Nearby page is open. A stranger on the same network is never in a group with it.
//!
//! The group and clock tests run with no real network. The tests that need two nodes to find each other over this host's network
//! interfaces (link-local multicast) are `#[ignore]`; run them by hand with `-- --ignored`.
//!
//! Needs `--features test-hooks`.
#![cfg(feature = "test-hooks")]

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::Result;
use cache_rns::wifi_groups::{group_name, nearby_group_name, OVERLAP_SECS};
use cache_rns::{Asker, BoxFut, CircleId, Config, Handler, Iface, PairPageMode, PairSelf, RnsNode};
use cache_store::keys::{PublicKey, SecretKey};
use cache_store::meet::{day, group_circle_secret};

const DAY: u64 = 86_400;
/// Midnight UTC of some day.
const D: u64 = 20_450 * DAY;
/// Noon: far from the overlap either side of midnight, so a day has one group.
const NOON: u64 = 12 * 3600;

struct Quiet;
impl Handler for Quiet {
    fn request(&self, _: Asker, _: &str, _: Vec<u8>) -> BoxFut<Result<Vec<u8>>> {
        Box::pin(async { Ok(Vec::new()) })
    }
    fn notify(&self, _: PublicKey, _: Vec<u8>) {}
}

async fn wifi_node() -> Arc<RnsNode> {
    let cfg = Config {
        device: SecretKey::generate(),
        interfaces: vec![Iface::WifiAuto],
        peers: vec![],
        wifi_group: None,
        paths: vec![],
        open_paths: vec![],
        max_bytes: 1024 * 1024,
        blobs: None,
        pair_local_tcp: false,
        members: Vec::new(),
        transport: true,
        entry_mode_roaming: false,
        ingress_control: true,
        route_dir: None,
        route_bluetooth: false,
    };
    Arc::new(RnsNode::start(cfg, Arc::new(Quiet)).await.unwrap())
}

/// A node whose Wi-Fi clock a test holds.
async fn node_at(now: u64) -> (Arc<RnsNode>, Arc<AtomicU64>) {
    let node = wifi_node().await;
    let at = Arc::new(AtomicU64::new(now));
    let held = at.clone();
    node.test_set_wifi_clock(Arc::new(move || held.load(Ordering::SeqCst)));
    (node, at)
}

fn secret(n: u8) -> [u8; 32] {
    group_circle_secret(&[n; 32])
}

fn circle(n: u8) -> (CircleId, [u8; 32]) {
    (CircleId::Group([n; 16]), secret(n))
}

fn sorted(mut v: Vec<String>) -> Vec<String> {
    v.sort();
    v
}

async fn until(what: &str, secs: u64, mut f: impl FnMut() -> bool) {
    let end = Instant::now() + Duration::from_secs(secs);
    while !f() {
        assert!(Instant::now() < end, "{what} within {secs} s");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

fn me(name: &str) -> PairSelf {
    PairSelf { name: name.into(), kind: Some("test".into()) }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn with_no_circles_wifi_is_off_and_in_no_real_group_and_never_the_default_one() {
    let (node, _at) = node_at(D + NOON).await;
    assert!(!node.wifi_running(), "Wi-Fi discovery is off while there are no circles");
    let held = node.wifi_discovery_groups();
    assert_eq!(held.len(), 1, "one group nobody is in");
    assert_ne!(held[0], prns_core::interfaces::DEFAULT_DISCOVERY_GROUP_NAME);
    assert_ne!(held[0], nearby_group_name());
    node.set_circles(&[]);
    assert!(!node.wifi_running());
    node.stop();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_circle_joins_its_group_for_the_day_and_losing_the_last_circle_switches_wifi_off() {
    let (node, _at) = node_at(D + 12 * 3600).await;
    node.set_circles(&[circle(1)]);
    assert!(node.wifi_running());
    assert_eq!(node.wifi_discovery_groups(), vec![group_name(&secret(1), day(D))]);
    node.set_circles(&[circle(1), circle(2)]);
    assert_eq!(sorted(node.wifi_discovery_groups()), sorted(vec![group_name(&secret(1), day(D)), group_name(&secret(2), day(D))]));
    // A removed member's new epoch is a new secret, so a new group, and the old one is left.
    node.set_circles(&[(CircleId::Group([1; 16]), secret(9)), circle(2)]);
    let groups = node.wifi_discovery_groups();
    assert!(!groups.contains(&group_name(&secret(1), day(D))));
    assert!(groups.contains(&group_name(&secret(9), day(D))));
    node.set_circles(&[]);
    assert!(!node.wifi_running());
    assert!(!node.wifi_discovery_groups().contains(&group_name(&secret(9), day(D))));
    node.stop();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_clock_turns_the_day_with_an_overlap_either_side_of_midnight() {
    let (node, at) = node_at(D + 12 * 3600).await;
    node.set_circles(&[circle(1)]);
    let (d0, d1) = (group_name(&secret(1), day(D)), group_name(&secret(1), day(D) + 1));
    assert_eq!(node.wifi_discovery_groups(), vec![d0.clone()]);
    for (t, want) in [
        (D + DAY - OVERLAP_SECS - 1, vec![d0.clone()]),
        (D + DAY - OVERLAP_SECS, vec![d0.clone(), d1.clone()]),
        (D + DAY - 1, vec![d0.clone(), d1.clone()]),
        (D + DAY, vec![d0.clone(), d1.clone()]),
        (D + DAY + OVERLAP_SECS - 1, vec![d0.clone(), d1.clone()]),
        (D + DAY + OVERLAP_SECS, vec![d1.clone()]),
    ] {
        at.store(t, Ordering::SeqCst);
        node.refresh_wifi_groups();
        assert_eq!(sorted(node.wifi_discovery_groups()), sorted(want), "t = {}", t as i64 - D as i64);
    }
    node.stop();
}

/// The node works the groups out again on its own, every 15 seconds, so a day turns without anyone calling.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_node_turns_the_day_on_its_own() {
    let (node, at) = node_at(D + 12 * 3600).await;
    node.set_circles(&[circle(1)]);
    let d0 = group_name(&secret(1), day(D));
    let d1 = group_name(&secret(1), day(D) + 1);
    assert_eq!(node.wifi_discovery_groups(), vec![d0]);
    at.store(D + DAY + OVERLAP_SECS + 60, Ordering::SeqCst);
    until("the 15 s task has moved the group to the new day", 40, || node.wifi_discovery_groups() == vec![d1.clone()]).await;
    node.stop();
}

/// Two clocks a few minutes apart across midnight still share a group; two clocks half an hour apart do not.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn clocks_a_little_apart_across_midnight_share_a_group_and_far_apart_ones_do_not() {
    let (a, _ta) = node_at(D + DAY - 300).await;
    let (b, _tb) = node_at(D + DAY + 300).await;
    a.set_circles(&[circle(1)]);
    b.set_circles(&[circle(1)]);
    let (ga, gb) = (a.wifi_discovery_groups(), b.wifi_discovery_groups());
    assert!(ga.iter().any(|g| gb.contains(g)), "10 minutes apart across midnight: a group in common");
    let (c, _tc) = node_at(D + DAY - 1800).await;
    let (d, _td) = node_at(D + DAY + 1800).await;
    c.set_circles(&[circle(1)]);
    d.set_circles(&[circle(1)]);
    let (gc, gd) = (c.wifi_discovery_groups(), d.wifi_discovery_groups());
    assert!(!gc.iter().any(|g| gd.contains(g)), "an hour apart across midnight: none in common");
    for n in [a, b, c, d] {
        n.stop();
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn two_circles_with_different_secrets_never_share_a_group() {
    let (a, _ta) = node_at(D + NOON).await;
    let (b, _tb) = node_at(D + NOON).await;
    a.set_circles(&[circle(1)]);
    b.set_circles(&[circle(2)]);
    let gb = b.wifi_discovery_groups();
    assert!(!a.wifi_discovery_groups().iter().any(|g| gb.contains(g)), "a stranger is in no group with a member");
    a.stop();
    b.stop();
}

/// The Nearby page joins the Nearby group, even with no circles (Wi-Fi switches on for it), and closing it leaves again.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_nearby_page_joins_the_nearby_group_and_closing_it_leaves() {
    let (node, _at) = node_at(D + NOON).await;
    assert!(!node.wifi_running());
    node.nearby().open(me("a"), PairPageMode::Any).await.unwrap();
    assert!(node.wifi_running(), "Wi-Fi runs while the page is open, with no circle");
    assert_eq!(node.wifi_discovery_groups(), vec![nearby_group_name()], "in the Nearby group alone");
    node.nearby().close().await;
    assert!(!node.wifi_running(), "off again once the page closes");
    assert!(!node.wifi_discovery_groups().contains(&nearby_group_name()));
    // With a circle: both groups while the page is open, the circle's alone after.
    node.set_circles(&[circle(1)]);
    node.nearby().open(me("a"), PairPageMode::Any).await.unwrap();
    assert_eq!(sorted(node.wifi_discovery_groups()), sorted(vec![nearby_group_name(), group_name(&secret(1), day(D))]));
    node.nearby().close().await;
    assert_eq!(node.wifi_discovery_groups(), vec![group_name(&secret(1), day(D))]);
    node.stop();
}

// ---- Real network interfaces (not run by default) ----

/// Two members of one circle find each other over Wi-Fi auto. Uses Prns's fixed ports and the host's interfaces.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a real NIC with link-local multicast; run by hand with --ignored"]
async fn two_members_of_one_circle_peer_over_wifi() {
    let (a, _ta) = node_at(D + NOON).await;
    let (b, _tb) = node_at(D + NOON).await;
    a.set_circles(&[circle(1)]);
    b.set_circles(&[circle(1)]);
    until("the two members peer", 60, || a.wifi_members() > 0 && b.wifi_members() > 0).await;
    a.stop();
    b.stop();
}

/// A stranger (another circle) on the same network never becomes a peer.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a real NIC with link-local multicast; run by hand with --ignored"]
async fn a_stranger_on_the_same_network_never_peers() {
    let (a, _ta) = node_at(D + NOON).await;
    let (b, _tb) = node_at(D + NOON).await;
    a.set_circles(&[circle(1)]);
    b.set_circles(&[circle(2)]);
    tokio::time::sleep(Duration::from_secs(30)).await;
    assert_eq!(a.wifi_members(), 0, "A never peers with a device of another circle");
    assert_eq!(b.wifi_members(), 0);
    a.stop();
    b.stop();
}

/// Two devices with no circles peer over the Nearby group with both pages open, and stop peering after the pages close.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a real NIC with link-local multicast; run by hand with --ignored"]
async fn two_devices_with_no_circles_peer_over_the_nearby_group_while_both_pages_are_open() {
    let (a, _ta) = node_at(D + NOON).await;
    let (b, _tb) = node_at(D + NOON).await;
    assert_eq!((a.wifi_members(), b.wifi_members()), (0, 0));
    a.nearby().open(me("a"), PairPageMode::Any).await.unwrap();
    b.nearby().open(me("b"), PairPageMode::Any).await.unwrap();
    until("the two peer over the Nearby group", 60, || a.wifi_members() > 0 && b.wifi_members() > 0).await;
    a.nearby().close().await;
    b.nearby().close().await;
    until("they stop peering once the pages are closed", 60, || a.wifi_members() == 0 && b.wifi_members() == 0).await;
    a.stop();
    b.stop();
}

/// With only one page open the other never becomes a peer.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "needs a real NIC with link-local multicast; run by hand with --ignored"]
async fn a_device_with_its_page_closed_never_peers_with_one_that_has_it_open() {
    let (a, _ta) = node_at(D + NOON).await;
    let (b, _tb) = node_at(D + NOON).await;
    a.nearby().open(me("a"), PairPageMode::Any).await.unwrap();
    tokio::time::sleep(Duration::from_secs(30)).await;
    assert_eq!((a.wifi_members(), b.wifi_members()), (0, 0));
    a.stop();
    b.stop();
}
