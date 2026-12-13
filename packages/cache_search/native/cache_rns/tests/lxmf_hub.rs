//! G3: the groups transport. Nodes meet on a local hub (a Prns transport node standing in for rnsd, as in `cache_sync`'s tests):
//! opportunistic LXMF messages and their receipts, and what a group member who is not linked may and may not ask.

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::Result;
use cache_rns::{
    blobs, destination_for, identity_secret_for, lxmf, Asker, BoxFut, Config, Handler, Iface, MemberRow, RnsNode,
    GROUP_ROSTER_PATH, GROUP_SNAPSHOT_PATH, MAX_SNAPSHOT,
};
use cache_store::keys::{PublicKey, SecretKey};
use cache_store::{Hash, Options, Store};
use personal_rns::identity::PrivateIdentityMaterial;
use personal_rns::prelude::*;

const GROUP: [u8; 16] = [7; 16];

fn free_port() -> u16 {
    std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port()
}

/// The address of a stand-in rnsd every node of this test process connects to, started on first use.
fn hub() -> String {
    static HUB: std::sync::OnceLock<u16> = std::sync::OnceLock::new();
    let port = *HUB.get_or_init(|| {
        let port = free_port();
        let (ready_tx, ready_rx) = std::sync::mpsc::channel();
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
                    // The hub is as an rnsd on a default interface: it does not search for a destination it has never heard announced
                    // (path requests are not forwarded), so a device is found only because it announces both of its destinations.
                    let handle = node.handle();
                    let server = TcpServer::bind(format!("127.0.0.1:{port}")).await.unwrap();
                    let _guard = handle.supervise(server);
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
                    ready_tx.send(()).unwrap();
                    node.run().await.ok();
                });
            })
            .unwrap();
        ready_rx.recv().unwrap();
        port
    });
    format!("127.0.0.1:{port}")
}

/// A device's Reticulum identity: the 64 bytes a roster carries as its `rid`.
fn rid_of(k: &SecretKey) -> [u8; 64] {
    *PrivateIdentityMaterial::from_bytes(identity_secret_for(k)).public().as_bytes()
}

fn row(k: &SecretKey) -> MemberRow {
    (k.public(), rid_of(k), vec![GROUP])
}

fn pattern(n: usize, seed: u8) -> Vec<u8> {
    (0..n).map(|i| (i as u8).wrapping_mul(31).wrapping_add(seed)).collect()
}

type Heard = ([u8; 64], PublicKey, Vec<u8>);

#[derive(Default)]
struct Rec {
    requests: Mutex<Vec<(Asker, String, Vec<u8>)>>,
    lxmf: Mutex<Vec<Heard>>,
    served: Mutex<usize>,
}

impl Rec {
    fn asked(&self, path: &str) -> usize {
        self.requests.lock().unwrap().iter().filter(|(_, p, _)| p == path).count()
    }
}

impl Handler for Rec {
    fn request(&self, asker: Asker, path: &str, body: Vec<u8>) -> BoxFut<Result<Vec<u8>>> {
        self.requests.lock().unwrap().push((asker, path.to_string(), body));
        let reply = match path {
            // Longer than a link packet: it travels as a Resource.
            GROUP_ROSTER_PATH => pattern(3000, 1),
            GROUP_SNAPSHOT_PATH => pattern(30_000, 2),
            _ => b"index".to_vec(),
        };
        Box::pin(async move { Ok(reply) })
    }
    fn notify(&self, _: PublicKey, _: Vec<u8>) {}
    fn lxmf(&self, from_rid: [u8; 64], from_dev: PublicKey, payload: Vec<u8>) {
        self.lxmf.lock().unwrap().push((from_rid, from_dev, payload));
    }
    fn served(&self, _: PublicKey, _: Hash, _: u64) {
        *self.served.lock().unwrap() += 1;
    }
}

struct Dev {
    key: SecretKey,
    node: RnsNode,
    rec: Arc<Rec>,
    _dir: tempfile::TempDir,
}

async fn start(key: SecretKey, linked: &[&SecretKey], members: Vec<MemberRow>) -> Dev {
    let dir = tempfile::tempdir().unwrap();
    let store = Store::open(&dir.path().join("store"), Options::default()).unwrap();
    let rec = Arc::new(Rec::default());
    let cfg = Config {
        device: key.clone(),
        interfaces: vec![Iface::TcpConnect(hub())],
        peers: linked.iter().map(|k| (k.public(), Some(destination_for(k).unwrap()))).collect(),
        wifi_group: None,
        paths: vec!["/cache/index".into(), GROUP_ROSTER_PATH.into(), GROUP_SNAPSHOT_PATH.into()],
        open_paths: vec![],
        max_bytes: 64 * 1024 * 1024,
        blobs: Some(store),
        pair_local_tcp: false,
        members,
        transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
    };
    let node = RnsNode::start(cfg, rec.clone()).await.unwrap();
    Dev { key, node, rec, _dir: dir }
}

async fn until(what: &str, secs: u64, mut f: impl FnMut() -> bool) {
    let end = Instant::now() + Duration::from_secs(secs);
    while !f() {
        assert!(Instant::now() < end, "{what} within {secs} s");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

/// Two devices that list each other as group members and are not linked.
async fn members_pair() -> (Dev, Dev) {
    let (ka, kb) = (SecretKey::generate(), SecretKey::generate());
    let a = start(ka.clone(), &[], vec![row(&kb)]).await;
    let b = start(kb.clone(), &[], vec![row(&ka)]).await;
    // `cache.sync.v1` and `lxmf.delivery` are both announced, which is how the hub (it does not forward path requests) knows both.
    let _ = a.node.announce().await;
    let _ = b.node.announce().await;
    (a, b)
}

const T: Duration = Duration::from_secs(30);

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn opportunistic_delivery_and_receipt() {
    let (a, b) = members_pair().await;
    let payload = pattern(lxmf::MAX_OPPORTUNISTIC_PAYLOAD, 9);
    let receipt = b.node.send_lxmf(&rid_of(&a.key), &payload).await.expect("delivered with a receipt");
    assert_eq!(receipt.message_id.len(), 32);
    until("the message is handed to the handler", 10, || !a.rec.lxmf.lock().unwrap().is_empty()).await;
    let got = a.rec.lxmf.lock().unwrap().clone();
    assert_eq!(got.len(), 1);
    assert_eq!(got[0].0, rid_of(&b.key), "from B's identity");
    assert_eq!(got[0].1, b.key.public(), "from B's device key");
    assert_eq!(got[0].2, payload);
    // And the other way, a short one.
    b.rec.lxmf.lock().unwrap().clear();
    a.node.send_lxmf(&rid_of(&b.key), b"hello").await.expect("delivered");
    until("B hears A", 10, || !b.rec.lxmf.lock().unwrap().is_empty()).await;
    assert_eq!(b.rec.lxmf.lock().unwrap()[0].2, b"hello");
    // One packet carries no more than the budget.
    let too_big = pattern(lxmf::MAX_OPPORTUNISTIC_PAYLOAD + 1, 0);
    assert!(b.node.send_lxmf(&rid_of(&a.key), &too_big).await.is_err());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_bad_signature_or_an_unknown_sender_is_dropped() {
    let (a, b) = members_pair().await;
    // B's message with one signature byte changed: it arrives (the packet is proven) and is dropped.
    let me = PrivateIdentityMaterial::from_bytes(identity_secret_for(&b.key));
    let dest = lxmf::delivery_hash(&PrivateIdentityMaterial::from_bytes(identity_secret_for(&a.key)).public());
    let mut bad = lxmf::pack_cache(&me, dest, 1.0, b"forged");
    bad.bytes[16 + 16 + 3] ^= 0x01;
    b.node.send_lxmf_packed(&rid_of(&a.key), &bad).await.expect("the packet itself is delivered");
    // A device A does not list sends a perfectly good message.
    let stranger = start(SecretKey::generate(), &[], vec![row(&a.key)]).await;
    stranger.node.send_lxmf(&rid_of(&a.key), b"who am i").await.expect("the packet itself is delivered");
    // A good one after both: when it is through, the others had their chance.
    b.node.send_lxmf(&rid_of(&a.key), b"genuine").await.expect("delivered");
    until("the genuine message", 10, || !a.rec.lxmf.lock().unwrap().is_empty()).await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    let got = a.rec.lxmf.lock().unwrap().clone();
    assert_eq!(got.len(), 1, "only the genuine message reached the handler: {got:?}");
    assert_eq!(got[0].2, b"genuine");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_member_who_is_not_linked_gets_the_group_paths() {
    let (a, b) = members_pair().await;
    // The roster: longer than a link packet, so it comes back as a Resource.
    let roster = b.node.request_member(&a.key.public(), GROUP_ROSTER_PATH, b"which?", T).await.expect("the roster");
    assert_eq!(roster, pattern(3000, 1));
    {
        let seen = a.rec.requests.lock().unwrap();
        let (asker, path, body) = &seen[0];
        assert_eq!(*asker, Asker::Member(b.key.public()));
        assert_eq!(path, GROUP_ROSTER_PATH);
        assert_eq!(body, b"which?");
    }
    // The snapshot swap: up to 40 KB each way.
    let mine = pattern(MAX_SNAPSHOT, 5);
    let theirs = b.node.send_snapshot(&a.key.public(), &mine, T).await.expect("the other table");
    assert_eq!(theirs, pattern(30_000, 2));
    {
        let seen = a.rec.requests.lock().unwrap();
        let (asker, path, body) = seen.iter().find(|(_, p, _)| p == GROUP_SNAPSHOT_PATH).expect("the snapshot reached the handler");
        assert_eq!(*asker, Asker::Member(b.key.public()));
        assert_eq!(path, GROUP_SNAPSHOT_PATH);
        assert_eq!(body, &mine, "all 40 KB arrived intact");
    }
    assert!(b.node.send_snapshot(&a.key.public(), &pattern(MAX_SNAPSHOT + 1, 0), T).await.is_err(), "over the cap is refused here");
    assert_eq!(b.node.member_groups(&a.key.public()), vec![GROUP]);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn unlink_preserves_current_group_membership_and_later_roster_recovery() {
    let (a, b) = members_pair().await;
    a.node.set_former(&[b.key.public()]);
    b.node.send_snapshot(&a.key.public(), b"current", T).await.expect("current group access survives unlink");
    let mut former = row(&b.key);
    former.2.clear();
    a.node.set_members(&[former]);
    let roster = b.node.request_member(&a.key.public(), GROUP_ROSTER_PATH, b"recovery", T).await.expect("roster recovery");
    assert_eq!(roster, pattern(3000, 1));
    assert!(a.node.member_groups(&b.key.public()).is_empty());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_member_is_refused_in_silence_off_the_group_paths() {
    let (ka, kb, kl) = (SecretKey::generate(), SecretKey::generate(), SecretKey::generate());
    // A: B is a member, L is linked. L lists A as linked too.
    let a = start(ka.clone(), &[&kl], vec![row(&kb)]).await;
    let b = start(kb.clone(), &[], vec![row(&ka)]).await;
    let l = start(kl.clone(), &[&ka], vec![]).await;
    for d in [&a, &b, &l] {
        let _ = d.node.announce().await;
    }
    until("A and its linked device hear each other", 30, || l.node.reachable(&ka.public()) && a.node.reachable(&kl.public())).await;

    // Control: the linked device is answered on the index and on a blob window (the file is not there: "missing", an answer).
    let index = l.node.request(&ka.public(), "/cache/index", b"", T).await.expect("a linked device is answered");
    assert_eq!(index, b"index");
    let want = blobs::encode_want(&Hash::from_bytes([3; 32]), 0, 16);
    let window = l.node.request(&ka.public(), blobs::BLOB_PATH, &want, T).await.expect("a linked device gets an answer for a window");
    assert!(!window.is_empty());

    // The member: group path answered; the index and a blob window get no answer at all.
    b.node.request_member(&ka.public(), GROUP_ROSTER_PATH, b"", T).await.expect("the roster");
    let short = Duration::from_secs(4);
    let served_before = *a.rec.served.lock().unwrap();
    let e = b.node.request_member(&ka.public(), "/cache/index", b"", short).await.expect_err("no answer on the index");
    assert!(format!("{e:#}").contains("timed out") || format!("{e:#}").contains("failed"), "{e:#}");
    b.node.request_member(&ka.public(), blobs::BLOB_PATH, &want, short).await.expect_err("no answer on a blob window");
    assert_eq!(a.rec.asked("/cache/index"), 1, "the handler saw the linked device's index request and not the member's");
    assert_eq!(*a.rec.served.lock().unwrap(), served_before, "no window was served to the member");
    assert_eq!(a.rec.asked(GROUP_ROSTER_PATH), 1);

    // The member leaves every roster on A: the group path goes quiet too.
    a.node.set_members(&[]);
    b.node.request_member(&ka.public(), GROUP_ROSTER_PATH, b"", short).await.expect_err("a device that left is not answered");
    assert_eq!(a.rec.asked(GROUP_ROSTER_PATH), 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_unknown_device_is_refused_on_the_group_paths() {
    let (a, _b) = members_pair().await;
    // C is in nobody's roster; it knows A's destination (a link code, say) and tries its luck.
    let c = start(SecretKey::generate(), &[], vec![]).await;
    let dest = destination_for(&a.key).unwrap();
    assert!(c.node.find_path_dest(dest, Duration::from_secs(10)).await, "C finds the path");
    for path in [GROUP_ROSTER_PATH, GROUP_SNAPSHOT_PATH] {
        c.node.request_unlinked(dest, path, b"let me in", Duration::from_secs(4)).await.expect_err("an unknown device gets no answer");
    }
    assert_eq!(a.rec.asked(GROUP_ROSTER_PATH) + a.rec.asked(GROUP_SNAPSHOT_PATH), 0, "the handler never saw C");
}


/// The hub does not forward path requests (an rnsd's default), so a device's `lxmf.delivery` can be found only because the device
/// announced it: B finds A's path, and an opportunistic message is delivered and acknowledged.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn lxmf_delivery_is_found_through_a_hub_that_does_not_forward_path_requests() {
    let (a, b) = members_pair().await;
    let dest = a.node.lxmf_destination();
    assert!(b.node.find_path_dest(dest, Duration::from_secs(20)).await, "B finds a path to A's lxmf.delivery");
    let receipt = b.node.send_lxmf(&rid_of(&a.key), b"found by its announce").await.expect("delivered with a receipt");
    assert_eq!(receipt.message_id.len(), 32);
    until("A hears B", 10, || !a.rec.lxmf.lock().unwrap().is_empty()).await;
    assert_eq!(a.rec.lxmf.lock().unwrap()[0].2, b"found by its announce");
}
