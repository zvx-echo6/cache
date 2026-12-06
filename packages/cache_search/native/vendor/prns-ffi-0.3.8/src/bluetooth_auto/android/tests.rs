use super::{
    AndroidBleBridge, AndroidBleIngressAdmission, RADIO_ADVERTISING, RADIO_ENABLED, RADIO_SCANNING,
};
use prns_core::interfaces::bluetooth_auto::{AdvertisingMode, RadioMode, ScanningMode};
use std::sync::mpsc;
use std::time::Duration;

async fn owned_link(
    bridge: &AndroidBleBridge,
    backend: &mut super::AndroidBleBackend,
    id: u32,
    address: [u8; 6],
) -> super::AndroidBleLink {
    use prns_core::interfaces::bluetooth_auto::{BleBackend, BleEvent};
    assert!(bridge.link_up(id, address, None, true));
    match backend.next_event().await {
        BleEvent::LinkReady { link, .. } => link,
        _ => panic!("expected owned dialed link"),
    }
}

// Exercise the shipping BleLink handoff, not a fixture which only drops a receiver.
// The pure Handshake is the same validator used by drive_handshake in the runtime.
async fn negotiated_native_link(
    listener: bool,
) -> (AndroidBleBridge, super::AndroidBleLink, prns_core::interfaces::bluetooth_auto::Control) {
    use prns_core::interfaces::bluetooth_auto::{
        AppleHost, BleBackend, BleEvent, BleIdentity, BleLink, Control, DiscoveryGroupSet,
        Endpoint, Handshake, HandshakeOutcome, HandshakeRole, LinkCapabilities, LocalPeer,
        CONTROL_MAX_LEN,
    };
    let bridge = AndroidBleBridge::new();
    let mut backend = super::AndroidBleBackend::new(bridge.clone());
    assert!(bridge.link_up(41, [4; 6], None, !listener));
    let mut link = match backend.next_event().await {
        BleEvent::Inbound(link) | BleEvent::LinkReady { link, .. } => link,
        _ => panic!("expected native link"),
    };
    let local = LocalPeer {
        identity: BleIdentity::new([1; 16]),
        endpoint: Endpoint::CoreBluetooth(AppleHost::Ios),
        capabilities: LinkCapabilities { l2cap: None, link_mtu: 512 },
        discovery_groups: DiscoveryGroupSet::reticulum().hashes(),
    };
    let remote = LocalPeer { identity: BleIdentity::new([2; 16]), ..local };
    let role = if listener { HandshakeRole::Listener } else { HandshakeRole::Dialer };
    let remote_role = if listener { HandshakeRole::Dialer } else { HandshakeRole::Listener };
    let (mut handshake, opening) = Handshake::begin(role, local, Some(-55));
    let (mut remote_handshake, remote_opening) = Handshake::begin(remote_role, remote, Some(-60));
    let incoming = if let Some(opening) = opening {
        link.control_send(&opening).await.unwrap();
        let mut encoded = [0; CONTROL_MAX_LEN];
        let len = bridge.control_out(41, &mut encoded);
        assert_eq!(Control::decode(&encoded[..len]), Some(opening));
        assert!(bridge.commit_control_out(41));
        remote_handshake.absorb(remote, opening).reply.unwrap()
    } else {
        remote_opening.unwrap()
    };
    let mut encoded = [0; CONTROL_MAX_LEN];
    let len = incoming.encode(&mut encoded).unwrap();
    assert_eq!(bridge.control_in(41, &encoded[..len]), AndroidBleIngressAdmission::Accepted);
    let reaction = handshake.absorb(local, link.control_recv().await.unwrap());
    assert!(matches!(reaction.outcome, HandshakeOutcome::Settled(_)));
    if let Some(reply) = reaction.reply {
        link.control_send(&reply).await.unwrap();
        let len = bridge.control_out(41, &mut encoded);
        assert_eq!(Control::decode(&encoded[..len]), Some(reply));
        assert!(bridge.commit_control_out(41));
        assert!(matches!(remote_handshake.absorb(remote, reply).outcome, HandshakeOutcome::Settled(_)));
    }
    (bridge, link, incoming)
}

async fn assert_owned_data_works(
    bridge: &AndroidBleBridge,
    source: &mut super::AndroidBleSource,
    sink: &mut super::AndroidBleSink,
) {
    use prns_core::interfaces::bluetooth_auto::{fragments_of, BleSink, BleSource};
    sink.send_frame(b"outbound-owned-data").await.unwrap();
    let mut encoded = [0; 256];
    assert!(bridge.data_out(41, &mut encoded) > 0);
    assert!(bridge.commit_data_out(41));
    let fragment = fragments_of(b"inbound-owned-data", 180).next().unwrap();
    let len = fragment.encode(&mut encoded).unwrap();
    assert_eq!(bridge.data_in(41, &encoded[..len]), AndroidBleIngressAdmission::Accepted);
    let mut frame = [0; 64];
    let len = tokio::time::timeout(Duration::from_secs(1), source.recv_frame(&mut frame))
        .await.unwrap().unwrap();
    assert_eq!(&frame[..len], b"inbound-owned-data");
    assert_eq!(bridge.next_close(), None);
}

#[tokio::test]
async fn settled_listener_replies_to_same_subscription_hello_without_replacing_data() {
    use prns_core::interfaces::bluetooth_auto::{BleLink, Control, CONTROL_MAX_LEN};
    let (bridge, link, hello) = negotiated_native_link(true).await;
    let (mut source, mut sink) = link.into_data();
    let mut encoded = [0; CONTROL_MAX_LEN];
    let len = hello.encode(&mut encoded).unwrap();
    assert_eq!(bridge.control_in(41, &encoded[..len]), AndroidBleIngressAdmission::Accepted,
        "settlement must retain CONTROL for a logical reconnect on the same subscription");
    let welcome = tokio::time::timeout(Duration::from_secs(1), async {
        loop {
            let len = bridge.control_out(41, &mut encoded);
            if len != 0 { break Control::decode(&encoded[..len]).unwrap(); }
            tokio::task::yield_now().await;
        }
    }).await.unwrap();
    assert!(matches!(welcome, Control::Welcome { .. }));
    assert!(bridge.commit_control_out(41));
    assert_owned_data_works(&bridge, &mut source, &mut sink).await;
}

#[tokio::test]
async fn settled_listener_revalidates_a_restarted_peers_new_l2cap_psm_without_changing_data() {
    use prns_core::interfaces::bluetooth_auto::{BleLink, Control, Psm, CONTROL_MAX_LEN};
    let (bridge, link, mut hello) = negotiated_native_link(true).await;
    let (mut source, mut sink) = link.into_data();
    // Android republishes its listener on a logical restart; the PSM is not a
    // stable peer/session identity and must not make a legitimate HELLO vanish.
    if let Control::Hello { capabilities, .. } = &mut hello { capabilities.l2cap = Psm::new(142); }
    let mut encoded = [0; CONTROL_MAX_LEN];
    let len = hello.encode(&mut encoded).unwrap();
    assert_eq!(bridge.control_in(41, &encoded[..len]), AndroidBleIngressAdmission::Accepted);
    let reply = tokio::time::timeout(Duration::from_secs(1), async {
        loop {
            let len = bridge.control_out(41, &mut encoded);
            if len != 0 { break Control::decode(&encoded[..len]).unwrap(); }
            tokio::task::yield_now().await;
        }
    }).await.expect("same admitted peer with a new valid PSM must receive a Welcome");
    assert!(matches!(reply, Control::Welcome { .. }));
    assert!(bridge.commit_control_out(41));
    assert_owned_data_works(&bridge, &mut source, &mut sink).await;
}

#[tokio::test]
async fn settled_dialer_consumes_late_welcome_without_closing_owned_data() {
    use prns_core::interfaces::bluetooth_auto::{BleLink, CONTROL_MAX_LEN};
    let (bridge, link, welcome) = negotiated_native_link(false).await;
    let (mut source, mut sink) = link.into_data();
    let mut encoded = [0; CONTROL_MAX_LEN];
    let len = welcome.encode(&mut encoded).unwrap();
    for _ in 0..24 {
        assert_eq!(bridge.control_in(41, &encoded[..len]), AndroidBleIngressAdmission::Accepted,
            "valid late CONTROL must not become Java ingressClosed and close DATA");
        tokio::task::yield_now().await;
    }
    assert_eq!(bridge.control_out(41, &mut encoded), 0);
    assert_owned_data_works(&bridge, &mut source, &mut sink).await;
    drop(source);
    assert_eq!(bridge.next_close(), None);
    drop(sink);
    assert_eq!(bridge.next_close(), Some(41));
    assert_eq!(bridge.control_in(41, &encoded[..len]), AndroidBleIngressAdmission::Closed);
}

#[tokio::test]
async fn settled_control_pressure_stays_bounded_and_does_not_block_data() {
    use prns_core::interfaces::bluetooth_auto::{BleLink, CONTROL_MAX_LEN, BLE_HW_MTU};
    let (bridge, link, hello) = negotiated_native_link(true).await;
    let outbound = link.control_out.clone();
    // Fill the real platform output budget so the responder must wait for commit.
    outbound.push(vec![vec![0xa5; 8 * BLE_HW_MTU]]).await.unwrap();
    let (mut source, mut sink) = link.into_data();
    let mut encoded = [0; CONTROL_MAX_LEN];
    let len = hello.encode(&mut encoded).unwrap();
    assert_eq!(bridge.control_in(41, &encoded[..len]), AndroidBleIngressAdmission::Accepted);
    tokio::task::yield_now().await; // responder now waits on the bounded output queue
    for _ in 0..8 {
        assert_eq!(bridge.control_in(41, &encoded[..len]), AndroidBleIngressAdmission::Accepted);
    }
    assert_eq!(bridge.control_in(41, &encoded[..len]), AndroidBleIngressAdmission::Full);
    assert_owned_data_works(&bridge, &mut source, &mut sink).await;
    assert!(bridge.commit_control_out(41));
    tokio::task::yield_now().await;
    assert!(bridge.control_out(41, &mut encoded) > 0, "the validated reply resumes after commit");
    // Cancelling a blocked responder cannot keep the connection or affect another ID.
    drop(source);
    drop(sink);
    assert_eq!(bridge.next_close(), Some(41));
    assert_eq!(bridge.control_in(41, &encoded[..len]), AndroidBleIngressAdmission::Closed);
}

#[tokio::test]
async fn settled_control_rejects_unrelated_greetings_without_eviction_or_reply() {
    use prns_core::interfaces::bluetooth_auto::{BleIdentity, BleLink, Control, DiscoveryGroupId, DiscoveryGroupSet, PeerDiscoveryGroups, CONTROL_MAX_LEN};
    let (bridge, link, hello) = negotiated_native_link(true).await;
    let (mut source, mut sink) = link.into_data();
    let mut unrelated = hello;
    if let Control::Hello { identity, .. } = &mut unrelated { *identity = BleIdentity::new([9; 16]); }
    let mut encoded = [0; CONTROL_MAX_LEN];
    let len = unrelated.encode(&mut encoded).unwrap();
    assert_eq!(bridge.control_in(41, &encoded[..len]), AndroidBleIngressAdmission::Accepted);
    assert_eq!(bridge.control_in(41, &[0xff]), AndroidBleIngressAdmission::Accepted);
    let mut unshared = hello;
    if let Control::Hello { discovery_groups, .. } = &mut unshared {
        *discovery_groups = PeerDiscoveryGroups::Explicit(
            DiscoveryGroupSet::from_singleton(DiscoveryGroupId::parse("unshared-test-group").unwrap()).hashes());
    }
    let len = unshared.encode(&mut encoded).unwrap();
    assert_eq!(bridge.control_in(41, &encoded[..len]), AndroidBleIngressAdmission::Accepted);
    tokio::task::yield_now().await;
    assert_eq!(bridge.control_out(41, &mut encoded), 0, "no welcome to an unadmitted identity");
    assert_owned_data_works(&bridge, &mut source, &mut sink).await;
    let mut repeated = hello;
    if let Control::Hello { peer_rssi, .. } = &mut repeated { *peer_rssi = Some(-70); }
    let len = repeated.encode(&mut encoded).unwrap();
    for _ in 0..24 {
        assert_eq!(bridge.control_in(41, &encoded[..len]), AndroidBleIngressAdmission::Accepted);
        tokio::task::yield_now().await;
        let reply_len = bridge.control_out(41, &mut encoded);
        assert!(matches!(Control::decode(&encoded[..reply_len]), Some(Control::Welcome { .. })));
        assert!(bridge.commit_control_out(41));
        repeated.encode(&mut encoded).unwrap();
    }
    assert_owned_data_works(&bridge, &mut source, &mut sink).await;
}

#[tokio::test]
async fn settled_control_retirement_and_late_data_drops_cannot_close_a_reused_id() {
    use prns_core::interfaces::bluetooth_auto::BleLink;
    let (bridge, link, _) = negotiated_native_link(false).await;
    let (old_source, old_sink) = link.into_data();
    bridge.disconnected(41);
    assert_eq!(bridge.control_in(41, &[1]), AndroidBleIngressAdmission::Closed);
    let mut backend = super::AndroidBleBackend::new(bridge.clone());
    let fresh = owned_link(&bridge, &mut backend, 41, [4; 6]).await;
    drop(old_source);
    drop(old_sink);
    tokio::task::yield_now().await;
    assert_eq!(bridge.next_close(), None);
    assert_eq!(bridge.control_in(41, &[1]), AndroidBleIngressAdmission::Accepted);
    drop(fresh);
    assert_eq!(bridge.next_close(), Some(41));
}

#[tokio::test]
async fn dropping_a_handshake_closes_only_its_incarnation_until_ack() {
    let bridge = AndroidBleBridge::new();
    let mut backend = super::AndroidBleBackend::new(bridge.clone());
    let address = [1, 2, 3, 4, 5, 6];
    let incumbent = owned_link(&bridge, &mut backend, 1, address).await;
    let challenger = owned_link(&bridge, &mut backend, 2, address).await;
    drop(challenger);
    assert_eq!(bridge.next_close(), Some(2));
    assert_eq!(bridge.next_close(), None);
    assert_eq!(bridge.control_in(1, &[1]), AndroidBleIngressAdmission::Accepted);
    assert!(!bridge.link_up(2, address, None, true), "closing owns the ID until ack");
    assert_eq!(bridge.shared.links.lock().unwrap().len(), 2);
    bridge.disconnected(2);
    assert!(bridge.link_up(2, address, None, true));
    drop(incumbent);
    assert_eq!(bridge.next_close(), Some(1));
}

#[tokio::test]
async fn both_data_halves_retain_physical_close_ownership() {
    use prns_core::interfaces::bluetooth_auto::BleLink;
    for source_first in [true, false] {
        let bridge = AndroidBleBridge::new();
        let mut backend = super::AndroidBleBackend::new(bridge.clone());
        let link = owned_link(&bridge, &mut backend, 3, [1; 6]).await;
        let (source, sink) = link.into_data();
        if source_first {
            drop(source);
            assert_eq!(bridge.next_close(), None, "sink still owns this connection");
            drop(sink);
        } else {
            drop(sink);
            assert_eq!(bridge.next_close(), None, "source still owns this connection");
            drop(source);
        }
        assert_eq!(bridge.next_close(), Some(3));
        assert_eq!(bridge.next_close(), None);
        assert_eq!(bridge.shared.links.lock().unwrap().len(), 1);
        bridge.disconnected(3);
        assert!(bridge.shared.links.lock().unwrap().is_empty());
    }
}

#[tokio::test]
async fn disconnect_and_radio_reset_fence_late_guards_from_reused_ids() {
    let bridge = AndroidBleBridge::new();
    let mut backend = super::AndroidBleBackend::new(bridge.clone());
    let address = [2; 6];
    let first = owned_link(&bridge, &mut backend, 4, address).await;
    bridge.disconnected(4);
    let second = owned_link(&bridge, &mut backend, 4, address).await;
    drop(first);
    assert_eq!(bridge.next_close(), None, "late guard after actual disconnect");
    assert_eq!(bridge.control_in(4, &[1]), AndroidBleIngressAdmission::Accepted);
    bridge.set_radio_mode(RadioMode::Off);
    bridge.set_radio_mode(RadioMode::On);
    let third = owned_link(&bridge, &mut backend, 4, address).await;
    drop(second);
    assert_eq!(bridge.next_close(), None, "old radio incarnation cannot close new one");
    assert_eq!(bridge.control_in(4, &[1]), AndroidBleIngressAdmission::Accepted);
    drop(third);
    assert_eq!(bridge.next_close(), Some(4));
    bridge.set_radio_mode(RadioMode::Off);
    assert_eq!(bridge.next_close(), None);
}

#[tokio::test]
async fn a_link_guard_does_not_keep_or_close_a_replacement_bridge() {
    let old = AndroidBleBridge::new();
    let mut backend = super::AndroidBleBackend::new(old.clone());
    let link = owned_link(&old, &mut backend, 5, [3; 6]).await;
    let weak = std::sync::Arc::downgrade(&old.shared);
    drop(backend);
    drop(old);
    assert!(weak.upgrade().is_none(), "guard must not retain the old session");
    let fresh = AndroidBleBridge::new();
    let mut backend = super::AndroidBleBackend::new(fresh.clone());
    let replacement = owned_link(&fresh, &mut backend, 5, [3; 6]).await;
    drop(link);
    assert_eq!(fresh.next_close(), None);
    assert_eq!(fresh.control_in(5, &[1]), AndroidBleIngressAdmission::Accepted);
    drop(replacement);
    assert_eq!(fresh.next_close(), Some(5));
}

#[test]
fn disabled_radio_exposes_no_android_ble_work() {
    let bridge = AndroidBleBridge::new();

    bridge.set_radio_mode(RadioMode::On);
    bridge.set_advertising(AdvertisingMode::On);
    bridge.set_scanning(ScanningMode::On);
    bridge.set_psm(0x0080);
    assert_eq!(
        bridge.radio_state(),
        RADIO_ENABLED | RADIO_ADVERTISING | RADIO_SCANNING
    );

    bridge.set_radio_mode(RadioMode::Off);

    assert_eq!(bridge.radio_state(), 0);
    assert!(bridge.shared.psm.lock().unwrap().is_none());
    assert!(bridge.shared.links.lock().unwrap().is_empty());
    assert!(bridge.shared.events.lock().unwrap().is_empty());
    assert!(bridge.shared.dial_requests.lock().unwrap().is_empty());
    assert!(bridge.shared.close_requests.lock().unwrap().is_empty());
    assert!(bridge.shared.l2cap_opens.lock().unwrap().is_empty());
}

#[test]
fn advertising_or_scanning_without_enabled_stays_invisible() {
    let bridge = AndroidBleBridge::new();

    bridge.set_advertising(AdvertisingMode::On);
    bridge.set_scanning(ScanningMode::On);

    assert_eq!(bridge.radio_state(), 0);
}

#[test]
fn inbound_link_queues_are_bounded() {
    let bridge = AndroidBleBridge::new();
    assert!(bridge.link_up(7, [1, 2, 3, 4, 5, 6], None, true));

    for _ in 0..8 {
        assert_eq!(
            bridge.control_in(7, &[1]),
            AndroidBleIngressAdmission::Accepted
        );
    }
    assert_eq!(bridge.control_in(7, &[1]), AndroidBleIngressAdmission::Full);

    for _ in 0..16 {
        assert_eq!(
            bridge.data_in(7, &[2]),
            AndroidBleIngressAdmission::Accepted
        );
    }
    assert_eq!(bridge.data_in(7, &[2]), AndroidBleIngressAdmission::Full);
    assert_eq!(bridge.ingress_pressure_events(), 2);
}

#[tokio::test]
async fn outbound_messages_remain_owned_until_commit() {
    let bridge = AndroidBleBridge::new();
    assert!(bridge.link_up(9, [1, 2, 3, 4, 5, 7], None, true));
    let (control, data) = {
        let links = bridge.shared.links.lock().unwrap();
        let endpoints = links.get(&9).unwrap().active().unwrap();
        (endpoints.control_out.clone(), endpoints.data_out.clone())
    };
    control.push(vec![vec![1, 2], vec![3, 4, 5]]).await.unwrap();
    data.push(vec![vec![6, 7], vec![8, 9, 10]]).await.unwrap();

    let mut out = [0u8; 8];
    assert_eq!(bridge.control_out(9, &mut out), 2);
    assert_eq!(&out[..2], &[1, 2]);
    assert_eq!(bridge.control_out(9, &mut out), 2);
    assert_eq!(&out[..2], &[1, 2]);
    assert!(bridge.commit_control_out(9));
    assert_eq!(bridge.control_out(9, &mut out), 3);
    assert_eq!(&out[..3], &[3, 4, 5]);

    assert_eq!(bridge.data_out(9, &mut out), 2);
    assert_eq!(&out[..2], &[6, 7]);
    assert_eq!(bridge.data_out(9, &mut out), 2);
    assert_eq!(&out[..2], &[6, 7]);
    assert!(bridge.commit_data_out(9));
    assert_eq!(bridge.data_out(9, &mut out), 3);
    assert_eq!(&out[..3], &[8, 9, 10]);
}

#[tokio::test]
async fn outbound_pressure_waits_for_commit_and_link_closure_wakes_waiters() {
    let bridge = AndroidBleBridge::new();
    assert!(bridge.link_up(10, [1, 2, 3, 4, 5, 8], None, true));
    let data = {
        let links = bridge.shared.links.lock().unwrap();
        links.get(&10).unwrap().active().unwrap().data_out.clone()
    };
    data.push((0..16).map(|byte| vec![byte]).collect())
        .await
        .unwrap();

    let waiting_data = data.clone();
    let mut waiting = tokio::spawn(async move { waiting_data.push(vec![vec![17]]).await });
    assert!(
        tokio::time::timeout(Duration::from_millis(20), &mut waiting)
            .await
            .is_err()
    );

    let mut out = [0u8; 8];
    assert_eq!(bridge.data_out(10, &mut out), 1);
    assert!(bridge.commit_data_out(10));
    assert!(tokio::time::timeout(Duration::from_secs(1), waiting)
        .await
        .unwrap()
        .unwrap()
        .is_ok());

    let waiting_data = data.clone();
    let mut waiting = tokio::spawn(async move { waiting_data.push(vec![vec![18]]).await });
    assert!(
        tokio::time::timeout(Duration::from_millis(20), &mut waiting)
            .await
            .is_err()
    );
    bridge.disconnected(10);
    assert!(matches!(
        tokio::time::timeout(Duration::from_secs(1), waiting)
            .await
            .unwrap()
            .unwrap(),
        Err(super::outbound::OutboundQueueError::Closed)
    ));
}

#[tokio::test]
async fn outbound_stream_pressure_waits_for_drain() {
    let queue = std::sync::Arc::new(super::outbound::BoundedByteQueue::new(2));
    queue.push(&[1, 2]).await.unwrap();

    let waiting_queue = queue.clone();
    let mut waiting = tokio::spawn(async move { waiting_queue.push(&[3]).await });
    assert!(
        tokio::time::timeout(Duration::from_millis(20), &mut waiting)
            .await
            .is_err()
    );

    let mut out = [0u8; 1];
    assert_eq!(queue.drain(&mut out), 1);
    assert_eq!(out, [1]);
    assert!(tokio::time::timeout(Duration::from_secs(1), waiting)
        .await
        .unwrap()
        .unwrap()
        .is_ok());
    assert_eq!(queue.drain(&mut out), 1);
    assert_eq!(out, [2]);
    assert_eq!(queue.drain(&mut out), 1);
    assert_eq!(out, [3]);
}

#[test]
fn lifecycle_and_dial_storage_are_coalesced_and_bounded() {
    let bridge = AndroidBleBridge::new();
    for rssi in -90..=-40 {
        bridge.sighting([1, 2, 3, 4, 5, 6], Some(rssi));
    }
    assert_eq!(bridge.shared.events.lock().unwrap().len(), 1);

    for suffix in 0..super::bridge::PEER_CAPACITY {
        assert!(bridge.push_dial([1, 2, 3, 4, 5, suffix as u8]));
    }
    assert!(bridge.push_dial([1, 2, 3, 4, 5, 0]));
    assert!(!bridge.push_dial([1, 2, 3, 4, 5, 99]));
    assert_eq!(
        bridge.shared.dial_requests.lock().unwrap().len(),
        super::bridge::PEER_CAPACITY
    );
}

#[test]
fn lifecycle_overflow_rejects_a_link_explicitly() {
    let bridge = AndroidBleBridge::new();
    for suffix in 0..21 {
        assert!(bridge.dial_failed([1, 2, 3, 4, suffix, 0]));
    }

    assert!(!bridge.link_up(77, [6, 5, 4, 3, 2, 1], None, false));
    assert!(!bridge.shared.links.lock().unwrap().contains_key(&77));
}

#[test]
fn policy_closes_stay_bounded_and_owned_until_kotlin_acknowledges() {
    let bridge = AndroidBleBridge::new();
    let address = [1, 2, 3, 4, 5, 6];
    let conn_ids = 1..=super::bridge::PEER_CAPACITY as u32;
    for conn_id in conn_ids.clone() {
        assert!(bridge.link_up(conn_id, address, None, false));
    }

    assert!(bridge.close_by_address(address));
    assert_eq!(
        bridge.shared.close_requests.lock().unwrap().len(),
        super::bridge::PEER_CAPACITY
    );
    assert_eq!(
        bridge.shared.links.lock().unwrap().len(),
        super::bridge::PEER_CAPACITY,
        "closing links must retain their bridge slots"
    );

    assert!(bridge.close_by_address(address));
    assert_eq!(
        bridge.shared.close_requests.lock().unwrap().len(),
        super::bridge::PEER_CAPACITY,
        "repeated policy cleanup must coalesce"
    );
    assert!(!bridge.link_up(99, [6, 5, 4, 3, 2, 1], None, false));

    let mut requested = std::vec::Vec::new();
    while let Some(conn_id) = bridge.next_close() {
        requested.push(conn_id);
    }
    requested.sort_unstable();
    assert_eq!(requested, conn_ids.clone().collect::<std::vec::Vec<_>>());
    assert_eq!(bridge.next_close(), None);
    assert_eq!(
        bridge.shared.links.lock().unwrap().len(),
        super::bridge::PEER_CAPACITY
    );

    for conn_id in conn_ids {
        bridge.disconnected(conn_id);
    }
    assert!(bridge.shared.links.lock().unwrap().is_empty());
    assert!(bridge.link_up(99, [6, 5, 4, 3, 2, 1], None, false));
}

#[test]
fn connection_ids_cannot_be_reused_before_disconnect_acknowledgement() {
    let bridge = AndroidBleBridge::new();
    let address = [1, 2, 3, 4, 5, 6];
    assert!(bridge.link_up(7, address, None, false));
    assert!(bridge.close_by_address(address));

    assert!(!bridge.link_up(7, [6, 5, 4, 3, 2, 1], None, true));
    bridge.disconnected(7);
    assert!(bridge.link_up(7, [6, 5, 4, 3, 2, 1], None, true));
}

#[test]
fn radio_reset_discards_pending_physical_closes() {
    let bridge = AndroidBleBridge::new();
    let address = [1, 2, 3, 4, 5, 6];
    assert!(bridge.link_up(7, address, None, false));
    assert!(bridge.close_by_address(address));
    assert_eq!(bridge.shared.close_requests.lock().unwrap().len(), 1);

    bridge.set_radio_mode(RadioMode::Off);

    assert!(bridge.shared.links.lock().unwrap().is_empty());
    assert!(bridge.shared.close_requests.lock().unwrap().is_empty());
    assert_eq!(bridge.next_close(), None);
}

#[test]
fn l2cap_ingress_blocks_until_bounded_capacity_returns() {
    let bridge = AndroidBleBridge::new();
    assert!(bridge.link_up(11, [1, 2, 3, 4, 5, 8], None, false));
    let mut inbound = {
        let mut events = bridge.shared.events.lock().unwrap();
        match events.pop_front().unwrap() {
            super::bridge::Event::Link(pending) => pending.l2cap_in,
            _ => panic!("expected link event"),
        }
    };
    for _ in 0..16 {
        assert!(bridge.l2cap_in(11, &[1]));
    }

    let (done_tx, done_rx) = mpsc::channel();
    let blocked_bridge = bridge.clone();
    let blocked = std::thread::spawn(move || {
        let _ = done_tx.send(blocked_bridge.l2cap_in(11, &[2]));
    });
    assert!(done_rx.recv_timeout(Duration::from_millis(20)).is_err());
    assert_eq!(inbound.try_recv().unwrap(), vec![1]);
    assert!(done_rx.recv_timeout(Duration::from_secs(1)).unwrap());
    blocked.join().unwrap();
}
