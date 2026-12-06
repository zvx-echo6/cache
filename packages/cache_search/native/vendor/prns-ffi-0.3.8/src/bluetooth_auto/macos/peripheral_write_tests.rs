use std::collections::HashMap;
use std::future::{poll_fn, Future};
use std::sync::Arc;
use std::task::Poll;
use std::time::Duration;

use prns_core::interfaces::bluetooth_auto::{
    AppleHost, BleIdentity, Control, DiscoveryGroupSet, Endpoint, Handshake, HandshakeOutcome,
    HandshakeRole, LinkCapabilities, LocalPeer, PeerDiscoveryGroups, PeerProtocol,
    CONTROL_MAX_LEN,
};
use tokio::sync::mpsc;

use super::gatt_link::{gatt_inbound_channel_with_budget, GattInboundReceiver};
use super::peripheral_write::{
    admit_write_batch, may_retire_subscription, reap_native_subscriptions,
    register_native_subscription, respond_to_write_batch, InboundProfile, NativeSubscription,
    WriteError, WriteRequest,
    WriteSession, WriteTarget,
};
use super::CoreBluetoothPeerId;

struct TestLink {
    peer: CoreBluetoothPeerId,
    context: u8,
    protocol: PeerProtocol,
    identity: Option<BleIdentity>,
    control: mpsc::Receiver<Control>,
    data: GattInboundReceiver,
}

struct Harness {
    sessions: HashMap<CoreBluetoothPeerId, WriteSession<u8>>,
    inbound: mpsc::Sender<TestLink>,
    links: mpsc::Receiver<TestLink>,
    capacity: usize,
}

impl Harness {
    fn new(capacity: usize, inbound_capacity: usize) -> Self {
        let (inbound, links) = mpsc::channel(inbound_capacity);
        Self {
            sessions: HashMap::new(),
            inbound,
            links,
            capacity,
        }
    }

    fn admit(
        &mut self,
        requests: impl IntoIterator<Item = Result<WriteRequest<u8>, WriteError>>,
    ) -> Result<(), WriteError> {
        admit_write_batch(
            true,
            requests,
            &mut self.sessions,
            self.capacity,
            &self.inbound,
            make_link,
        )
    }

    fn add_session(
        &mut self,
        peer: CoreBluetoothPeerId,
        profile: InboundProfile,
        control_capacity: usize,
        data_budget: usize,
    ) -> TestLink {
        let (control_tx, control) = mpsc::channel(control_capacity);
        let (data_tx, data) = gatt_inbound_channel_with_budget(data_budget);
        self.sessions.insert(
            peer,
            WriteSession {
                central: peer.0[15],
                protocol: profile.protocol(),
                subscription: None,
                control_tx,
                data_tx,
                #[cfg(feature = "cache-diagnostics")]
                diagnostic_id: super::peripheral_write::diagnostic_lifetime_id(),
                #[cfg(feature = "cache-diagnostics")]
                diagnostic_origin: tracing::Span::current(),
            },
        );
        TestLink {
            peer,
            context: peer.0[15],
            protocol: profile.protocol(),
            identity: profile.peer_identity(),
            control,
            data,
        }
    }

    fn assert_no_new_link(&mut self) {
        assert!(matches!(
            self.links.try_recv(),
            Err(mpsc::error::TryRecvError::Empty)
        ));
    }
}

fn make_link(
    request: &WriteRequest<u8>,
    profile: InboundProfile,
    control: mpsc::Receiver<Control>,
    data: GattInboundReceiver,
) -> TestLink {
    TestLink {
        peer: request.peer_id,
        context: request.central,
        protocol: profile.protocol(),
        identity: profile.peer_identity(),
        control,
        data,
    }
}

fn peer(value: u8) -> CoreBluetoothPeerId {
    let mut bytes = [0x5a; 16];
    bytes[15] = value;
    CoreBluetoothPeerId(bytes)
}

fn hello() -> Control {
    Control::Hello {
        identity: BleIdentity::new([0x11; 16]),
        endpoint: Endpoint::CoreBluetooth(AppleHost::Ios),
        capabilities: LinkCapabilities {
            l2cap: None,
            link_mtu: 512,
        },
        peer_rssi: None,
        discovery_groups: PeerDiscoveryGroups::LegacyReticulum,
    }
}

fn welcome() -> Control {
    Control::Welcome {
        identity: BleIdentity::new([0x22; 16]),
        endpoint: Endpoint::CoreBluetooth(AppleHost::MacOs),
        capabilities: LinkCapabilities {
            l2cap: None,
            link_mtu: 512,
        },
        peer_rssi: Some(-47),
        discovery_groups: PeerDiscoveryGroups::LegacyReticulum,
    }
}

fn request(peer_id: CoreBluetoothPeerId, target: WriteTarget, value: &[u8]) -> WriteRequest<u8> {
    WriteRequest {
        central: peer_id.0[15],
        peer_id,
        target,
        subscription: None,
        offset: 0,
        value: Some(Box::from(value)),
        #[cfg(feature = "cache-diagnostics")]
        diagnostic_selected_session: 0,
    }
}

fn control_request(peer_id: CoreBluetoothPeerId, control: Control) -> WriteRequest<u8> {
    let mut bytes = [0; CONTROL_MAX_LEN];
    let len = control.encode(&mut bytes).unwrap();
    request(peer_id, WriteTarget::Control, &bytes[..len])
}

async fn receive_data(receiver: &mut GattInboundReceiver) -> Box<[u8]> {
    tokio::time::timeout(Duration::from_secs(1), receiver.recv())
        .await
        .expect("committed data must already be queued")
        .expect("the session retains its data sender")
}

async fn assert_no_data(receiver: &mut GattInboundReceiver) {
    // Poll once: this detects an escaped prefix without relying on a timer or a sleeping reader.
    let mut receive = std::pin::pin!(receiver.recv());
    assert!(poll_fn(|cx| Poll::Ready(receive.as_mut().poll(cx)))
        .await
        .is_pending());
}

#[test]
fn response_seam_admits_once_and_answers_only_the_first_request() {
    let mut harness = Harness::new(1, 1);
    let identifiers = [41_u8, 42, 43];
    let mut admissions = 0;
    let mut replies = Vec::new();
    respond_to_write_batch(
        identifiers.first(),
        || {
            admissions += 1;
            harness.admit([
                Ok(control_request(peer(1), hello())),
                Ok(control_request(peer(1), welcome())),
                Ok(request(peer(1), WriteTarget::Data, &[7])),
            ])
        },
        |first, result| replies.push((*first, result)),
    );
    assert_eq!(admissions, 1);
    assert_eq!(replies, [(41, Ok(()))]);
    assert_eq!(harness.sessions.len(), 1);
    assert!(harness.links.try_recv().is_ok());
    harness.assert_no_new_link();
}

#[test]
fn empty_callback_neither_admits_nor_responds() {
    respond_to_write_batch::<u8>(
        None,
        || panic!("empty callback must not admit"),
        |_, _| panic!("empty callback has no request to answer"),
    );
}

#[test]
fn disabled_callback_rejects_once_without_evaluating_or_publishing_requests() {
    let mut harness = Harness::new(1, 1);
    let mut replies = Vec::new();
    respond_to_write_batch(
        Some(&17_u8),
        || {
            admit_write_batch(
                false,
                std::iter::once_with(|| panic!("disabled radio must not inspect values")),
                &mut harness.sessions,
                harness.capacity,
                &harness.inbound,
                make_link,
            )
        },
        |first, result| replies.push((*first, result)),
    );
    assert_eq!(replies, [(17, Err(WriteError::InsufficientResources))]);
    assert!(harness.sessions.is_empty());
    harness.assert_no_new_link();
}

#[test]
fn late_invalid_request_discards_every_staged_new_session_and_answers_first() {
    let mut invalid = control_request(peer(1), welcome());
    invalid.offset = 1;
    let mut harness = Harness::new(2, 2);
    let mut replies = Vec::new();
    respond_to_write_batch(
        Some(&31_u8),
        || {
            harness.admit([
                Ok(control_request(peer(1), hello())),
                Ok(control_request(peer(2), hello())),
                Ok(invalid),
            ])
        },
        |first, result| replies.push((*first, result)),
    );
    assert_eq!(replies, [(31, Err(WriteError::InvalidOffset))]);
    assert!(harness.sessions.is_empty());
    harness.assert_no_new_link();
    assert_eq!(harness.inbound.capacity(), 2);
    assert_eq!(
        harness.admit([Ok(control_request(peer(1), hello()))]),
        Ok(())
    );
}

#[tokio::test]
async fn late_decode_error_rolls_back_existing_control_and_data_reservations() {
    let mut harness = Harness::new(2, 2);
    let mut existing = harness.add_session(peer(1), InboundProfile::Native, 2, 5);
    let session = harness.sessions.get(&peer(1)).unwrap();
    session.control_tx.try_send(hello()).unwrap();
    session.data_tx.try_send(Box::from([9])).unwrap();
    assert_eq!(
        harness.admit([
            Ok(control_request(peer(1), welcome())),
            Ok(request(peer(1), WriteTarget::Data, &[1, 2, 3, 4])),
            Ok(control_request(peer(2), hello())),
            Err(WriteError::WriteNotPermitted),
        ]),
        Err(WriteError::WriteNotPermitted)
    );
    assert_eq!(harness.sessions.len(), 1);
    assert_eq!(harness.sessions.get(&peer(1)).unwrap().central, 1);
    assert_eq!(existing.control.try_recv(), Ok(hello()));
    assert_eq!(
        existing.control.try_recv(),
        Err(mpsc::error::TryRecvError::Empty)
    );
    assert_eq!(receive_data(&mut existing.data).await.as_ref(), &[9]);
    assert_no_data(&mut existing.data).await;
    harness.assert_no_new_link();
    let session = harness.sessions.get(&peer(1)).unwrap();
    assert_eq!(session.control_tx.capacity(), 2);
    assert!(session.data_tx.try_reserve(Box::from([0; 5])).is_ok());
    assert_eq!(harness.inbound.capacity(), 2);
}

#[test]
fn inbound_pressure_and_session_capacity_do_not_publish_partial_peers() {
    // The first peer reserves the only ingress slot; the second refuses the entire batch.
    let mut harness = Harness::new(2, 1);
    assert_eq!(
        harness.admit([
            Ok(control_request(peer(1), hello())),
            Ok(control_request(peer(2), hello())),
        ]),
        Err(WriteError::InsufficientResources)
    );
    assert!(harness.sessions.is_empty());
    harness.assert_no_new_link();
    assert_eq!(harness.inbound.capacity(), 1);

    let mut harness = Harness::new(1, 2);
    let _existing = harness.add_session(peer(1), InboundProfile::Native, 8, 10);
    assert_eq!(
        harness.admit([Ok(control_request(peer(2), hello()))]),
        Err(WriteError::InsufficientResources)
    );
    assert_eq!(harness.sessions.len(), 1);
    assert!(harness.sessions.contains_key(&peer(1)));
    harness.assert_no_new_link();
    assert_eq!(harness.inbound.capacity(), 2);
}

#[test]
fn closed_inbound_receiver_does_not_insert_a_session() {
    let (inbound, receiver) = mpsc::channel::<TestLink>(1);
    drop(receiver);
    let mut sessions = HashMap::new();
    assert_eq!(
        admit_write_batch(
            true,
            [Ok(control_request(peer(1), hello()))],
            &mut sessions,
            1,
            &inbound,
            make_link,
        ),
        Err(WriteError::InsufficientResources)
    );
    assert!(sessions.is_empty());
}

#[test]
fn new_sessions_control_overflow_releases_its_inbound_slot_and_all_input() {
    let mut harness = Harness::new(1, 1);
    assert_eq!(
        harness.admit((0..9).map(|_| Ok(control_request(peer(1), hello())))),
        Err(WriteError::InsufficientResources)
    );
    assert!(harness.sessions.is_empty());
    harness.assert_no_new_link();
    assert_eq!(harness.inbound.capacity(), 1);
    assert_eq!(
        harness.admit([Ok(control_request(peer(1), hello()))]),
        Ok(())
    );
}

#[tokio::test]
async fn receiver_closure_after_reservation_does_not_partially_reject_admitted_input() {
    let mut harness = Harness::new(2, 1);
    let existing = harness.add_session(peer(1), InboundProfile::Native, 1, 2);
    let mut old_data = Some(existing.data);
    let mut old_control = existing.control;
    let prefix = [
        Ok(control_request(peer(1), hello())),
        Ok(request(peer(1), WriteTarget::Data, &[1, 2])),
    ];
    // This iterator boundary runs only after both old-owner reservations succeed.
    let requests = prefix.into_iter().chain(std::iter::once_with(|| {
        old_control.close();
        drop(old_data.take());
        Ok(control_request(peer(2), welcome()))
    }));
    assert_eq!(harness.admit(requests), Ok(()));
    assert_eq!(old_control.try_recv(), Ok(hello()));
    let mut new_link = harness.links.try_recv().unwrap();
    assert!(new_link.peer == peer(2));
    assert_eq!(new_link.control.try_recv(), Ok(welcome()));
    assert_no_data(&mut new_link.data).await;
    assert!(harness.sessions.get(&peer(1)).unwrap().data_tx.is_closed());
    assert_eq!(harness.sessions.get(&peer(1)).unwrap().central, 1);
    harness.assert_no_new_link();
}

#[tokio::test]
async fn full_control_queue_refuses_reserved_data_without_changing_old_input() {
    let mut harness = Harness::new(1, 1);
    let mut existing = harness.add_session(peer(1), InboundProfile::Native, 1, 2);
    harness
        .sessions
        .get(&peer(1))
        .unwrap()
        .control_tx
        .try_send(hello())
        .unwrap();
    assert_eq!(
        harness.admit([
            Ok(request(peer(1), WriteTarget::Data, &[1, 2])),
            Ok(control_request(peer(1), welcome())),
        ]),
        Err(WriteError::InsufficientResources)
    );
    assert_no_data(&mut existing.data).await;
    assert_eq!(existing.control.try_recv(), Ok(hello()));
    assert_eq!(
        existing.control.try_recv(),
        Err(mpsc::error::TryRecvError::Empty)
    );
    assert!(harness
        .sessions
        .get(&peer(1))
        .unwrap()
        .data_tx
        .try_reserve(Box::from([0; 2]))
        .is_ok());
}

#[tokio::test]
async fn late_data_budget_failure_refunds_prior_data_and_control_reservations() {
    let mut harness = Harness::new(1, 1);
    let mut existing = harness.add_session(peer(1), InboundProfile::Native, 1, 2);
    assert_eq!(
        harness.admit([
            Ok(control_request(peer(1), hello())),
            Ok(request(peer(1), WriteTarget::Data, &[1, 2])),
            Ok(request(peer(1), WriteTarget::Data, &[3])),
        ]),
        Err(WriteError::InsufficientResources)
    );
    assert_no_data(&mut existing.data).await;
    assert_eq!(
        existing.control.try_recv(),
        Err(mpsc::error::TryRecvError::Empty)
    );
    let session = harness.sessions.get(&peer(1)).unwrap();
    assert_eq!(session.control_tx.capacity(), 1);
    assert!(session.data_tx.try_reserve(Box::from([0; 2])).is_ok());
}

#[tokio::test]
async fn closed_control_or_data_receiver_refuses_the_other_lanes_prefix() {
    let mut harness = Harness::new(1, 1);
    let mut existing = harness.add_session(peer(1), InboundProfile::Native, 1, 2);
    existing.control.close();
    assert_eq!(
        harness.admit([
            Ok(request(peer(1), WriteTarget::Data, &[1, 2])),
            Ok(control_request(peer(1), hello())),
        ]),
        Err(WriteError::InsufficientResources)
    );
    assert_no_data(&mut existing.data).await;
    assert!(harness
        .sessions
        .get(&peer(1))
        .unwrap()
        .data_tx
        .try_reserve(Box::from([0; 2]))
        .is_ok());

    let mut harness = Harness::new(1, 1);
    let mut existing = harness.add_session(peer(1), InboundProfile::Native, 1, 2);
    drop(existing.data);
    assert_eq!(
        harness.admit([
            Ok(control_request(peer(1), hello())),
            Ok(request(peer(1), WriteTarget::Data, &[1])),
        ]),
        Err(WriteError::InsufficientResources)
    );
    assert_eq!(
        existing.control.try_recv(),
        Err(mpsc::error::TryRecvError::Empty)
    );
    assert_eq!(
        harness
            .sessions
            .get(&peer(1))
            .unwrap()
            .control_tx
            .capacity(),
        1
    );
}

#[tokio::test]
async fn repeated_native_opening_and_mixed_input_publish_one_initialized_link() {
    let mut harness = Harness::new(1, 1);
    assert_eq!(
        harness.admit([
            Ok(control_request(peer(1), hello())),
            Ok(request(peer(1), WriteTarget::Data, &[1, 2])),
            Ok(control_request(peer(1), welcome())),
            Ok(request(peer(1), WriteTarget::Data, &[])),
            Ok(request(peer(1), WriteTarget::Data, &[3])),
        ]),
        Ok(())
    );
    assert_eq!(harness.sessions.len(), 1);
    let mut link = harness.links.try_recv().unwrap();
    assert!(link.peer == peer(1));
    assert_eq!(link.context, 1);
    assert_eq!(link.protocol, PeerProtocol::Native);
    assert_eq!(link.identity, None);
    assert_eq!(link.control.try_recv(), Ok(hello()));
    assert_eq!(link.control.try_recv(), Ok(welcome()));
    assert_eq!(receive_data(&mut link.data).await.as_ref(), &[1, 2]);
    assert!(receive_data(&mut link.data).await.is_empty());
    assert_eq!(receive_data(&mut link.data).await.as_ref(), &[3]);
    assert_no_data(&mut link.data).await;
    harness.assert_no_new_link();
}

#[tokio::test]
async fn columba_identity_is_consumed_once_and_following_data_keeps_order() {
    let mut harness = Harness::new(1, 1);
    assert_eq!(
        harness.admit([
            Ok(request(peer(1), WriteTarget::ColumbaRx, &[0x33; 16])),
            Ok(request(peer(1), WriteTarget::ColumbaRx, &[1, 2])),
            Ok(request(peer(1), WriteTarget::ColumbaRx, &[0x44; 16])),
        ]),
        Ok(())
    );
    let mut link = harness.links.try_recv().unwrap();
    assert_eq!(link.protocol, PeerProtocol::Columba);
    assert_eq!(link.identity, Some(BleIdentity::new([0x33; 16])));
    assert_eq!(
        link.control.try_recv(),
        Err(mpsc::error::TryRecvError::Empty)
    );
    assert_eq!(receive_data(&mut link.data).await.as_ref(), &[1, 2]);
    assert_eq!(receive_data(&mut link.data).await.as_ref(), &[0x44; 16]);
    assert_no_data(&mut link.data).await;
    assert_eq!(harness.sessions.len(), 1);
    harness.assert_no_new_link();
}

#[test]
fn invalid_shapes_and_protocol_mismatches_never_open_or_replace_sessions() {
    let mut nil = control_request(peer(1), hello());
    nil.value = None;
    let mut offset = control_request(peer(1), hello());
    offset.offset = 1;
    for (request, expected) in [
        (nil, WriteError::InvalidValueLength),
        (offset, WriteError::InvalidOffset),
        (
            request(peer(1), WriteTarget::Control, &[]),
            WriteError::InvalidValueLength,
        ),
        (
            request(peer(1), WriteTarget::Control, &[0xff]),
            WriteError::InvalidValueLength,
        ),
        (
            request(peer(1), WriteTarget::ColumbaRx, &[1; 15]),
            WriteError::InvalidValueLength,
        ),
        (
            request(peer(1), WriteTarget::Data, &[1]),
            WriteError::WriteNotPermitted,
        ),
        (
            request(peer(1), WriteTarget::Unsupported, &[1]),
            WriteError::WriteNotPermitted,
        ),
    ] {
        let mut harness = Harness::new(1, 1);
        assert_eq!(harness.admit([Ok(request)]), Err(expected));
        assert!(harness.sessions.is_empty());
        harness.assert_no_new_link();
    }
    for (profile, target) in [
        (InboundProfile::Native, WriteTarget::ColumbaRx),
        (
            InboundProfile::Columba(BleIdentity::new([3; 16])),
            WriteTarget::Control,
        ),
        (
            InboundProfile::Columba(BleIdentity::new([3; 16])),
            WriteTarget::Data,
        ),
    ] {
        let mut harness = Harness::new(1, 1);
        let _existing = harness.add_session(peer(1), profile, 8, 32);
        let mut wrong = control_request(peer(1), hello());
        wrong.target = target;
        assert_eq!(
            harness.admit([Ok(wrong)]),
            Err(WriteError::WriteNotPermitted)
        );
        assert_eq!(harness.sessions.len(), 1);
        assert_eq!(
            harness.sessions.get(&peer(1)).unwrap().protocol,
            profile.protocol()
        );
        harness.assert_no_new_link();
    }
}

#[tokio::test]
async fn peers_with_colliding_synthetic_addresses_keep_exact_session_and_input_owners() {
    assert_eq!(peer(1).address(), peer(2).address());
    let mut harness = Harness::new(2, 2);
    assert_eq!(
        harness.admit([
            Ok(control_request(peer(1), hello())),
            Ok(control_request(peer(2), welcome())),
            Ok(request(peer(1), WriteTarget::Data, &[1])),
            Ok(request(peer(2), WriteTarget::Data, &[2])),
        ]),
        Ok(())
    );
    assert_eq!(harness.sessions.len(), 2);
    let mut first = harness.links.try_recv().unwrap();
    let mut second = harness.links.try_recv().unwrap();
    assert!(first.peer == peer(1));
    assert!(second.peer == peer(2));
    assert_eq!(first.context, 1);
    assert_eq!(second.context, 2);
    assert_eq!(first.control.try_recv(), Ok(hello()));
    assert_eq!(second.control.try_recv(), Ok(welcome()));
    assert_eq!(receive_data(&mut first.data).await.as_ref(), &[1]);
    assert_eq!(receive_data(&mut second.data).await.as_ref(), &[2]);
    assert_no_data(&mut first.data).await;
    assert_no_data(&mut second.data).await;
    harness.assert_no_new_link();
}


fn subscribed_control(
    peer: CoreBluetoothPeerId,
    control: Control,
    subscription: &NativeSubscription,
) -> WriteRequest<u8> {
    let mut request = control_request(peer, control);
    request.subscription = Some(subscription.clone());
    request
}

// The production listener handshake uses these exact Handshake::begin/absorb functions;
// GattLink::into_data consumes the handshake receiver while retaining its DATA receiver.
// No Objective-C object is fabricated here: this fixture exercises that pure admission /
// handoff ownership boundary using the actual queued channels.
fn listener_welcome(control: Control) -> Control {
    let local = LocalPeer {
        identity: BleIdentity::new([0x22; 16]),
        endpoint: Endpoint::CoreBluetooth(AppleHost::Ios),
        capabilities: LinkCapabilities {
            l2cap: None,
            link_mtu: 512,
        },
        discovery_groups: DiscoveryGroupSet::reticulum().hashes(),
    };
    let (mut handshake, opening) = Handshake::begin(HandshakeRole::Listener, local, None);
    assert!(opening.is_none());
    let reaction = handshake.absorb(local, control);
    assert!(matches!(reaction.reply, Some(Control::Welcome { .. })));
    assert!(matches!(reaction.outcome, HandshakeOutcome::Settled(_)));
    reaction.reply.unwrap()
}

fn production_listener_link(
    request: &WriteRequest<u8>,
    profile: InboundProfile,
    control: mpsc::Receiver<Control>,
    data: GattInboundReceiver,
) -> (super::gatt_link::GattLink, mpsc::Receiver<Control>, mpsc::Receiver<Box<[u8]>>) {
    assert_eq!(profile.protocol(), PeerProtocol::Native);
    super::gatt_link::GattLink::test_listener(control, data, request.peer_id.address())
}

#[tokio::test]
async fn settled_listener_production_handoff_answers_same_subscription_hello_and_preserves_data() {
    use prns_core::interfaces::bluetooth_auto::{fragments_of, BleLink, BleSink, BleSource, Psm};
    let mut sessions = HashMap::new();
    let (incoming, mut links) = mpsc::channel(1);
    let subscription = NativeSubscription::new();
    admit_write_batch(true, [Ok(subscribed_control(peer(1), hello(), &subscription))],
        &mut sessions, 1, &incoming, production_listener_link).unwrap();
    let (mut link, mut replies, mut outbound) = links.recv().await.unwrap();
    let welcome = listener_welcome(link.control_recv().await.unwrap());
    link.control_send(&welcome).await.unwrap();
    assert_eq!(replies.recv().await, Some(welcome));
    let control_sender = sessions[&peer(1)].control_tx.clone();
    let notifications = sessions[&peer(1)].data_tx.notifications.clone();
    let (mut source, mut sink) = link.into_data();
    let mut reconnect = hello();
    if let Control::Hello { capabilities, .. } = &mut reconnect { capabilities.l2cap = Psm::new(142); }

    for _ in 0..24 {
        admit_write_batch(true, [Ok(subscribed_control(peer(1), reconnect, &subscription))],
            &mut sessions, 1, &incoming, production_listener_link)
            .expect("a settled DATA connection must still answer a same-subscription HELLO");
        assert_eq!(tokio::time::timeout(Duration::from_secs(1), replies.recv()).await.unwrap(), Some(welcome));
        assert!(control_sender.same_channel(&sessions[&peer(1)].control_tx));
        assert!(Arc::ptr_eq(&notifications, &sessions[&peer(1)].data_tx.notifications));
        assert!(!notifications.is_closed());
        assert!(matches!(links.try_recv(), Err(mpsc::error::TryRecvError::Empty)), "no replacement member");
    }

    sink.send_frame(b"still-owned-outbound").await.unwrap();
    assert_eq!(outbound.recv().await.unwrap().as_ref(), b"still-owned-outbound");
    let mut encoded = [0; 256];
    let fragment = fragments_of(b"still-owned-inbound", 180).next().unwrap();
    let len = fragment.encode(&mut encoded).unwrap();
    admit_write_batch(true, [Ok(request(peer(1), WriteTarget::Data, &encoded[..len]))],
        &mut sessions, 1, &incoming, production_listener_link).unwrap();
    let mut frame = [0; 64];
    let len = tokio::time::timeout(Duration::from_secs(1), source.recv_frame(&mut frame)).await.unwrap().unwrap();
    assert_eq!(&frame[..len], b"still-owned-inbound");

    // No executor turn: fill the actual 8-item admission queue, rather than
    // manufacturing a closed receiver and calling that pressure.
    for _ in 0..8 {
        admit_write_batch(true, [Ok(subscribed_control(peer(1), hello(), &subscription))],
            &mut sessions, 1, &incoming, production_listener_link).unwrap();
    }
    assert_eq!(admit_write_batch(true, [Ok(subscribed_control(peer(1), hello(), &subscription))],
        &mut sessions, 1, &incoming, production_listener_link), Err(WriteError::InsufficientResources));
    assert!(!notifications.is_closed());
    assert!(control_sender.same_channel(&sessions[&peer(1)].control_tx));
}

async fn settled_listener_data(mut link: TestLink) -> GattInboundReceiver {
    listener_welcome(link.control.recv().await.unwrap());
    drop(link.control);
    link.data
}

async fn established_native(harness: &mut Harness) -> (NativeSubscription, GattInboundReceiver) {
    let subscription = NativeSubscription::new();
    harness.admit([Ok(subscribed_control(peer(1), hello(), &subscription))]).unwrap();
    let link = harness.links.try_recv().unwrap();
    let data = settled_listener_data(link).await;
    assert!(harness.sessions[&peer(1)].control_tx.is_closed());
    assert!(!harness.sessions[&peer(1)].data_tx.is_closed());
    (subscription, data)
}

#[tokio::test]
async fn new_subscription_hello_restarts_settled_control_without_waiting_for_old_data() {
    let mut harness = Harness::new(1, 1);
    let (old_subscription, mut old_data) = established_native(&mut harness).await;
    let old_notifications = old_data.notifications.clone();
    let new_subscription = NativeSubscription::new();
    assert!(!old_subscription.same(&new_subscription));
    assert_eq!(harness.admit([Ok(subscribed_control(peer(1), hello(), &new_subscription))]), Ok(()));
    assert!(old_notifications.is_closed());
    assert!(old_data.recv().await.is_none());
    let link = harness.links.try_recv().unwrap();
    let mut new_data = settled_listener_data(link).await;
    let new_notifications = harness.sessions[&peer(1)].data_tx.notifications.clone();
    assert!(!new_notifications.is_closed());
    assert!(!Arc::ptr_eq(&old_notifications, &new_notifications));
    assert!(harness.sessions[&peer(1)].subscription.as_ref().unwrap().same(&new_subscription));
    harness.admit([Ok(request(peer(1), WriteTarget::Data, &[7, 8]))]).unwrap();
    assert_eq!(new_data.recv().await.unwrap().as_ref(), &[7, 8]);
    harness.assert_no_new_link();
}

#[tokio::test]
async fn no_new_subscription_or_non_hello_control_cannot_retire_healthy_data() {
    let mut harness = Harness::new(1, 1);
    let (old_subscription, mut old_data) = established_native(&mut harness).await;
    let notifications = old_data.notifications.clone();
    assert_eq!(harness.admit([Ok(subscribed_control(peer(1), hello(), &old_subscription))]), Err(WriteError::InsufficientResources));
    let new_subscription = NativeSubscription::new();
    assert_eq!(harness.admit([Ok(subscribed_control(peer(1), welcome(), &new_subscription))]), Err(WriteError::InsufficientResources));
    let mut malformed = request(peer(1), WriteTarget::Control, &[0xff]);
    malformed.subscription = Some(new_subscription);
    assert_eq!(harness.admit([Ok(malformed)]), Err(WriteError::InvalidValueLength));
    assert!(!notifications.is_closed());
    harness.admit([Ok(request(peer(1), WriteTarget::Data, &[3]))]).unwrap();
    assert_eq!(old_data.recv().await.unwrap().as_ref(), &[3]);
    harness.assert_no_new_link();
}

#[tokio::test]
async fn replacement_reservation_failure_preserves_old_session_and_notifications() {
    let mut harness = Harness::new(1, 1);
    let (old_subscription, mut old_data) = established_native(&mut harness).await;
    let notifications = old_data.notifications.clone();
    let new_subscription = NativeSubscription::new();
    assert_eq!(harness.admit([
        Ok(subscribed_control(peer(1), hello(), &new_subscription)),
        Ok(request(peer(2), WriteTarget::Unsupported, &[1])),
    ]), Err(WriteError::WriteNotPermitted));
    assert!(!notifications.is_closed());
    assert!(harness.sessions[&peer(1)].subscription.as_ref().unwrap().same(&old_subscription));
    harness.admit([Ok(request(peer(1), WriteTarget::Data, &[4]))]).unwrap();
    assert_eq!(old_data.recv().await.unwrap().as_ref(), &[4]);
    harness.assert_no_new_link();
}

#[tokio::test]
async fn old_retained_control_pdu_cannot_be_replayed_after_subscription_replacement() {
    use super::super::listener_notify::{send_control, SendError, Submission};
    let mut harness = Harness::new(1, 1);
    let (_, _old_data) = established_native(&mut harness).await;
    let old = harness.sessions[&peer(1)].data_tx.notifications.clone();
    let mut submissions = 0;
    let mut encoded = [0; CONTROL_MAX_LEN];
    let len = welcome().encode(&mut encoded).unwrap();
    {
        let send = send_control(&old, &encoded[..len], |_| {
            submissions += 1;
            Submission::Backpressure
        });
        tokio::pin!(send);
        assert!(matches!(poll_fn(|cx| Poll::Ready(send.as_mut().poll(cx))).await, Poll::Pending));
        let new_subscription = NativeSubscription::new();
        harness.admit([Ok(subscribed_control(peer(1), hello(), &new_subscription))]).unwrap();
        old.ready();
        assert_eq!(send.await, Err(SendError::Closed));
    }
    // The old PDU was never retried against the replacement after its first refused submission.
    assert_eq!(submissions, 1);
    assert!(!harness.sessions[&peer(1)].data_tx.notifications.is_closed());
}

#[test]
fn retirement_helper_requires_matching_token_and_no_current_platform_subscription() {
    let old = NativeSubscription::new();
    let new = NativeSubscription::new();
    assert!(!may_retire_subscription(&new, &old, false));
    assert!(!may_retire_subscription(&new, &new, true));
    assert!(may_retire_subscription(&old, &old, false));
}

// Mirror the production callback: the request gets the CURRENT queue-owned subscription
// map entry, not a fabricated physical-connection generation.
fn callback_request(
    subscriptions: &HashMap<CoreBluetoothPeerId, NativeSubscription>,
    target: WriteTarget,
    bytes: &[u8],
) -> WriteRequest<u8> {
    let mut request = request(peer(1), target, bytes);
    request.subscription = subscriptions.get(&peer(1)).cloned();
    request
}

fn callback_hello(
    subscriptions: &HashMap<CoreBluetoothPeerId, NativeSubscription>,
) -> WriteRequest<u8> {
    let mut bytes = [0; CONTROL_MAX_LEN];
    let len = hello().encode(&mut bytes).unwrap();
    callback_request(subscriptions, WriteTarget::Control, &bytes[..len])
}

#[tokio::test]
async fn fresh_subscription_replaces_blocked_welcome_and_current_callback_data_is_admitted() {
    use super::super::listener_notify::{send_control, SendError, Submission};
    use super::peripheral::reap_closed_sessions;

    let mut harness = Harness::new(1, 1);
    let mut subscriptions = HashMap::new();
    assert!(register_native_subscription(&mut subscriptions, peer(1), 1));
    let first = subscriptions[&peer(1)].clone();
    harness.admit([Ok(callback_hello(&subscriptions))]).unwrap();
    let mut old_link = harness.links.try_recv().unwrap();
    let old_notifications = old_link.data.notifications.clone();
    let reply = listener_welcome(old_link.control.recv().await.unwrap());
    let mut encoded = [0; CONTROL_MAX_LEN];
    let len = reply.encode(&mut encoded).unwrap();
    let mut submissions = 0;
    {
        // Production keeps control_rx open while the Welcome notification is backpressured.
        let send = send_control(&old_notifications, &encoded[..len], |bytes| {
            assert_eq!(bytes, &encoded[..len]);
            submissions += 1;
            Submission::Backpressure
        });
        tokio::pin!(send);
        assert!(poll_fn(|cx| Poll::Ready(send.as_mut().poll(cx))).await.is_pending());
        assert!(!harness.sessions[&peer(1)].control_tx.is_closed());

        assert!(register_native_subscription(&mut subscriptions, peer(1), 1));
        assert!(!first.same(&subscriptions[&peer(1)]));
        harness.admit([Ok(callback_hello(&subscriptions))]).unwrap();
        // The old implementation accepts HelloB into A, then rejects the real DATA callback
        // carrying current map token B. Assert this production-path defect before other checks.
        assert_eq!(harness.admit([Ok(callback_request(
            &subscriptions, WriteTarget::Data, &[7, 8],
        ))]), Ok(()));
        assert!(old_notifications.is_closed());
        assert_eq!(send.await, Err(SendError::Closed));
    }
    assert_eq!(submissions, 1); // No old Welcome replay after replacement/readiness.
    old_notifications.ready();
    let link = harness.links.try_recv().unwrap();
    let mut new_data = settled_listener_data(link).await;
    assert_eq!(receive_data(&mut new_data).await.as_ref(), &[7, 8]);
    assert_no_data(&mut new_data).await;
    assert!(harness.sessions[&peer(1)].subscription.as_ref().unwrap()
        .same(&subscriptions[&peer(1)]));

    // A's delayed handshake failure drops A, then on_link_closed reaps only the CURRENT
    // session's closed DATA receiver. Exercise that exact helper with B's receiver still alive.
    drop(old_link);
    let mut pending = HashMap::from([(peer(1), ())]);
    assert_eq!(reap_closed_sessions(
        &mut harness.sessions, &mut pending, Some(peer(1).address()),
        |session| session.data_tx.is_closed(),
    ), 0);
    assert!(pending.contains_key(&peer(1)));
    assert!(!new_data.notifications.is_closed());
    harness.admit([Ok(callback_request(&subscriptions, WriteTarget::Data, &[9]))]).unwrap();
    assert_eq!(receive_data(&mut new_data).await.as_ref(), &[9]);
    assert_no_data(&mut new_data).await;
    harness.assert_no_new_link();
}

#[tokio::test]
async fn unsettled_same_token_non_hello_and_malformed_do_not_replace_session() {
    let mut harness = Harness::new(1, 1);
    let mut subscriptions = HashMap::new();
    assert!(register_native_subscription(&mut subscriptions, peer(1), 1));
    harness.admit([Ok(callback_hello(&subscriptions))]).unwrap();
    let mut original = harness.links.try_recv().unwrap();
    let notifications = original.data.notifications.clone();
    harness.admit([Ok(callback_hello(&subscriptions))]).unwrap(); // repeated same-token Hello
    assert!(register_native_subscription(&mut subscriptions, peer(1), 1));
    harness.admit([Ok(subscribed_control(peer(1), welcome(), &subscriptions[&peer(1)]))]).unwrap();
    assert_eq!(harness.admit([Ok(callback_request(
        &subscriptions, WriteTarget::Control, &[0xff],
    ))]), Err(WriteError::InvalidValueLength));
    assert!(Arc::ptr_eq(&notifications, &harness.sessions[&peer(1)].data_tx.notifications));
    assert!(!notifications.is_closed());
    assert_eq!(original.control.recv().await, Some(hello()));
    assert_eq!(original.control.recv().await, Some(hello()));
    assert_eq!(original.control.recv().await, Some(welcome()));
    harness.assert_no_new_link();
}

#[tokio::test]
async fn unsettled_replacement_resource_failure_rolls_back_entire_batch() {
    let mut harness = Harness::new(2, 1);
    let mut subscriptions = HashMap::new();
    assert!(register_native_subscription(&mut subscriptions, peer(1), 2));
    harness.admit([Ok(callback_hello(&subscriptions))]).unwrap();
    let mut original = harness.links.try_recv().unwrap();
    let old_subscription = subscriptions[&peer(1)].clone();
    let notifications = original.data.notifications.clone();
    assert!(register_native_subscription(&mut subscriptions, peer(1), 2));
    // Occupy the delivery slot: failed replacement must not retire A or consume its Hello.
    harness.admit([Ok(control_request(peer(2), hello()))]).unwrap();
    assert_eq!(harness.admit([Ok(callback_hello(&subscriptions))]),
        Err(WriteError::InsufficientResources));
    assert!(harness.sessions[&peer(1)].subscription.as_ref().unwrap().same(&old_subscription));
    assert!(!notifications.is_closed());
    let _occupied = harness.links.try_recv().unwrap();
    // Even after reserving replacement B and its DATA, a later invalid request rolls all back.
    assert_eq!(harness.admit([
        Ok(callback_hello(&subscriptions)),
        Ok(callback_request(&subscriptions, WriteTarget::Data, &[5])),
        Ok(request(peer(2), WriteTarget::Unsupported, &[1])),
    ]), Err(WriteError::WriteNotPermitted));
    assert!(harness.sessions[&peer(1)].subscription.as_ref().unwrap().same(&old_subscription));
    assert!(!notifications.is_closed());
    assert_eq!(original.control.recv().await, Some(hello()));
    assert_no_data(&mut original.data).await;
    harness.assert_no_new_link();
}

#[tokio::test]
async fn fresh_native_subscription_cannot_replace_columba_session() {
    let mut harness = Harness::new(1, 1);
    let mut original = harness.add_session(
        peer(1), InboundProfile::Columba(BleIdentity::new([3; 16])), 8, 32,
    );
    let mut subscriptions = HashMap::new();
    assert!(register_native_subscription(&mut subscriptions, peer(1), 1));
    assert_eq!(harness.admit([Ok(callback_hello(&subscriptions))]),
        Err(WriteError::WriteNotPermitted));
    harness.admit([Ok(request(peer(1), WriteTarget::ColumbaRx, &[6]))]).unwrap();
    assert_eq!(receive_data(&mut original.data).await.as_ref(), &[6]);
    assert!(!original.data.notifications.is_closed());
    harness.assert_no_new_link();
}

#[tokio::test]
async fn full_inbound_queue_does_not_retire_a_reconnect_candidate() {
    let mut harness = Harness::new(2, 1);
    let (old, mut data) = established_native(&mut harness).await;
    harness.admit([Ok(control_request(peer(2), hello()))]).unwrap();
    let replacement = NativeSubscription::new();
    assert_eq!(harness.admit([Ok(subscribed_control(peer(1), hello(), &replacement))]), Err(WriteError::InsufficientResources));
    assert!(harness.sessions[&peer(1)].subscription.as_ref().unwrap().same(&old));
    assert!(!data.notifications.is_closed());
    harness.admit([Ok(request(peer(1), WriteTarget::Data, &[6]))]).unwrap();
    assert_eq!(data.recv().await.unwrap().as_ref(), &[6]);
}


#[tokio::test]
async fn a_request_tagged_with_retired_subscription_cannot_deliver_data_into_replacement() {
    let mut harness = Harness::new(1, 1);
    let (old, _old_data) = established_native(&mut harness).await;
    let new = NativeSubscription::new();
    harness.admit([Ok(subscribed_control(peer(1), hello(), &new))]).unwrap();
    let link = harness.links.try_recv().unwrap();
    let mut data = settled_listener_data(link).await;
    let mut stale = request(peer(1), WriteTarget::Data, &[1]);
    stale.subscription = Some(old);
    assert_eq!(harness.admit([Ok(stale)]), Err(WriteError::WriteNotPermitted));
    assert_no_data(&mut data).await;
    let mut current = request(peer(1), WriteTarget::Data, &[2]);
    current.subscription = Some(new);
    harness.admit([Ok(current)]).unwrap();
    assert_eq!(data.recv().await.unwrap().as_ref(), &[2]);
}


#[test]
fn missed_unsubscribe_reclaims_only_dead_tokens_without_increasing_quota() {
    let mut subscriptions = HashMap::new();
    assert!(register_native_subscription(&mut subscriptions, peer(1), 1));
    let old = subscriptions[&peer(1)].clone();
    assert!(!register_native_subscription(&mut subscriptions, peer(2), 1));
    // A session-close/ordinary reap observes the current native subscriber set even when
    // no unsubscribe callback arrived. The source of that set remains a platform boundary.
    assert_eq!(reap_native_subscriptions(&mut subscriptions, |_| false), 1);
    assert!(register_native_subscription(&mut subscriptions, peer(2), 1));
    let current = subscriptions[&peer(2)].clone();
    assert!(!current.same(&old));
    assert_eq!(reap_native_subscriptions(&mut subscriptions, |p| p == peer(2)), 0);
    assert!(subscriptions[&peer(2)].same(&current));
    assert!(!register_native_subscription(&mut subscriptions, peer(3), 1));
    assert_eq!(subscriptions.len(), 1);
}

#[tokio::test]
async fn missing_unsubscribe_cleanup_does_not_retire_healthy_data() {
    let mut harness = Harness::new(1, 1);
    let (old, mut data) = established_native(&mut harness).await;
    let mut subscriptions = HashMap::from([(peer(1), old)]);
    assert_eq!(reap_native_subscriptions(&mut subscriptions, |_| false), 1);
    assert!(!data.notifications.is_closed());
    harness.admit([Ok(request(peer(1), WriteTarget::Data, &[5]))]).unwrap();
    assert_eq!(data.recv().await.unwrap().as_ref(), &[5]);
    // A later genuine subscription can still supply a fresh token for the retained session.
    assert!(register_native_subscription(&mut subscriptions, peer(1), 1));
    harness.admit([Ok(subscribed_control(peer(1), hello(), &subscriptions[&peer(1)]))]).unwrap();
    assert!(data.notifications.is_closed());
    assert!(harness.links.try_recv().is_ok());
}

// A closed profile-admission vocabulary; these are not CoreBluetooth/ATT status values.
pub(super) fn profile_mismatch_cases() -> [(WriteTarget, Option<PeerProtocol>, u64); 7] {
    [
        (WriteTarget::Control, Some(PeerProtocol::Columba), 1001),
        (WriteTarget::Data, None, 1002),
        (WriteTarget::Data, Some(PeerProtocol::Columba), 1003),
        (WriteTarget::ColumbaRx, Some(PeerProtocol::Native), 1004),
        (WriteTarget::Unsupported, None, 1005),
        (WriteTarget::Unsupported, Some(PeerProtocol::Native), 1005),
        (WriteTarget::Unsupported, Some(PeerProtocol::Columba), 1005),
    ]
}

pub(super) fn profile_admission_attempt(
    target: WriteTarget,
    protocol: Option<PeerProtocol>,
) -> Result<(), WriteError> {
    let mut harness = Harness::new(2, 2);
    let _existing = protocol.map(|protocol| harness.add_session(
        peer(1),
        match protocol {
            PeerProtocol::Native => InboundProfile::Native,
            PeerProtocol::Columba => InboundProfile::Columba(BleIdentity::new([9; 16])),
        },
        8, 128,
    ));
    let request = if matches!(target, WriteTarget::Control) {
        control_request(peer(1), hello())
    } else {
        request(peer(1), target, &[7; 16])
    };
    let result = harness.admit([Ok(request)]);
    if result.is_err() {
        harness.assert_no_new_link();
        assert_eq!(harness.sessions.len(), usize::from(protocol.is_some()));
        if let Some(existing) = &_existing {
            assert!(!existing.data.notifications.is_closed());
        }
    }
    result
}

#[test]
fn every_profile_mismatch_keeps_att_write_not_permitted_and_existing_session() {
    for (target, protocol, _) in profile_mismatch_cases() {
        assert_eq!(profile_admission_attempt(target, protocol), Err(WriteError::WriteNotPermitted));
    }
}

#[test]
fn valid_profile_combinations_keep_existing_admission_result() {
    for (target, protocol) in [
        (WriteTarget::Control, None),
        (WriteTarget::Control, Some(PeerProtocol::Native)),
        (WriteTarget::Data, Some(PeerProtocol::Native)),
        (WriteTarget::ColumbaRx, None),
        (WriteTarget::ColumbaRx, Some(PeerProtocol::Columba)),
    ] {
        assert_eq!(profile_admission_attempt(target, protocol), Ok(()));
    }
}

#[cfg(feature = "cache-diagnostics")]
mod profile_diagnostics {
    use super::*;
    use std::collections::BTreeMap;
    use std::sync::Mutex;
    use tracing::{field::{Field, Visit}, span::{Attributes, Id, Record}, Event, Metadata, Subscriber};

    #[derive(Default, Debug)]
    struct Captured {
        numbers: BTreeMap<String, u64>,
        flags: BTreeMap<String, bool>,
        other: Vec<String>,
    }
    impl Visit for Captured {
        fn record_u64(&mut self, field: &Field, value: u64) {
            self.numbers.insert(field.name().to_owned(), value);
        }
        fn record_bool(&mut self, field: &Field, value: bool) {
            self.flags.insert(field.name().to_owned(), value);
        }
        fn record_debug(&mut self, field: &Field, _: &dyn std::fmt::Debug) {
            self.other.push(field.name().to_owned());
        }
    }
    struct Capture(Arc<Mutex<Vec<Captured>>>);
    impl Subscriber for Capture {
        fn enabled(&self, metadata: &Metadata<'_>) -> bool {
            metadata.target() == "cache::diagnostics"
        }
        fn new_span(&self, _: &Attributes<'_>) -> Id { Id::from_u64(1) }
        fn record(&self, _: &Id, _: &Record<'_>) {}
        fn record_follows_from(&self, _: &Id, _: &Id) {}
        fn event(&self, event: &Event<'_>) {
            let mut captured = Captured::default();
            event.record(&mut captured);
            self.0.lock().unwrap().push(captured);
        }
        fn enter(&self, _: &Id) {}
        fn exit(&self, _: &Id) {}
    }
    fn capture(action: impl FnOnce()) -> Vec<Captured> {
        let rows = Arc::new(Mutex::new(Vec::new()));
        tracing::subscriber::with_default(Capture(rows.clone()), action);
        Arc::try_unwrap(rows).ok().unwrap().into_inner().unwrap()
    }

    #[test]
    fn actual_profile_mismatch_events_distinguish_all_typed_cases_without_private_fields() {
        for (target, protocol, code) in profile_mismatch_cases() {
            let rows = capture(|| {
                assert_eq!(profile_admission_attempt(target, protocol), Err(WriteError::WriteNotPermitted));
            });
            assert_eq!(rows.len(), 1);
            let row = &rows[0];
            assert_eq!(row.numbers, BTreeMap::from([
                ("operationCode".into(), 5), ("phaseCode".into(), 6),
                ("outcomeCode".into(), 2), ("reasonCode".into(), 47),
                ("nativeStatusCode".into(), code),
            ]));
            assert_eq!(row.flags, BTreeMap::from([("inbound".into(), true)]));
            assert!(row.other.is_empty()); // No string/debug payload, peer, UUID or address.
        }
    }

    #[test]
    fn valid_profiles_and_nonprofile_errors_never_emit_profile_status() {
        let rows = capture(|| {
            for (target, protocol) in [
                (WriteTarget::Control, None), (WriteTarget::Control, Some(PeerProtocol::Native)),
                (WriteTarget::Data, Some(PeerProtocol::Native)), (WriteTarget::ColumbaRx, None),
                (WriteTarget::ColumbaRx, Some(PeerProtocol::Columba)),
            ] {
                assert_eq!(profile_admission_attempt(target, protocol), Ok(()));
            }
            let mut harness = Harness::new(1, 1);
            let mut offset = request(peer(1), WriteTarget::Data, &[1]);
            offset.offset = 1;
            assert_eq!(harness.admit([Ok(offset)]), Err(WriteError::InvalidOffset));
            let mut absent = request(peer(1), WriteTarget::Data, &[1]);
            absent.value = None;
            assert_eq!(harness.admit([Ok(absent)]), Err(WriteError::InvalidValueLength));
            assert_eq!(harness.admit([Ok(request(peer(1), WriteTarget::Control, &[0xff]))]),
                Err(WriteError::InvalidValueLength));
            let old = NativeSubscription::new();
            let new = NativeSubscription::new();
            let _link = harness.add_session(peer(1), InboundProfile::Native, 8, 128);
            harness.sessions.get_mut(&peer(1)).unwrap().subscription = Some(old);
            let mut stale = request(peer(1), WriteTarget::Data, &[1]);
            stale.subscription = Some(new);
            assert_eq!(harness.admit([Ok(stale)]), Err(WriteError::WriteNotPermitted));
        });
        assert!(rows.iter().all(|row| !row.numbers.contains_key("nativeStatusCode")));
        for reason in [45, 46, 20, 6] {
            assert!(rows.iter().any(|row| row.numbers.get("reasonCode") == Some(&reason)));
        }
    }

    #[tokio::test]
    async fn current_subscription_callback_reports_closed_control_without_retiring_live_data() {
        use tracing::instrument::WithSubscriber;
        let rows = Arc::new(Mutex::new(Vec::new()));
        let captured = rows.clone();
        let (session_id, subscription_id) = async {
            let mut harness = Harness::new(1, 1);
            let (subscription, mut data) = established_native(&mut harness).await;
            let subscriptions = HashMap::from([(peer(1), subscription.clone())]);
            let session_id = harness.sessions[&peer(1)].diagnostic_id;
            assert!(harness.sessions[&peer(1)].control_tx.is_closed());
            assert!(!harness.sessions[&peer(1)].data_tx.is_closed());
            // This is exactly production's current-map callback selection, not a fabricated
            // physical generation. A fresh wire HELLO alone does not establish a new token.
            assert_eq!(harness.admit([Ok(callback_hello(&subscriptions))]),
                Err(WriteError::InsufficientResources));
            assert_eq!(harness.sessions[&peer(1)].diagnostic_id, session_id);
            assert!(harness.sessions[&peer(1)].subscription.as_ref().unwrap().same(&subscription));
            harness.admit([Ok(callback_request(&subscriptions, WriteTarget::Data, &[41, 42]))]).unwrap();
            assert_eq!(receive_data(&mut data).await.as_ref(), &[41, 42]);
            harness.assert_no_new_link();
            (session_id, subscription.diagnostic_id())
        }.with_subscriber(Capture(captured)).await;
        let rows = rows.lock().unwrap();
        let refusals: Vec<_> = rows.iter().filter(|r| r.numbers.get("reasonCode") == Some(&43)).collect();
        assert_eq!(refusals.len(), 1);
        let row = refusals[0];
        assert_eq!(row.numbers.get("nativeStatusCode"), Some(&1102));
        assert_eq!(row.numbers.get("requestSubscriptionId"), Some(&subscription_id));
        assert_eq!(row.numbers.get("sessionSubscriptionId"), Some(&subscription_id));
        assert_eq!(row.numbers.get("selectedSessionId"), Some(&session_id));
        assert_eq!(row.flags.get("nativeDataOpen"), Some(&true));
        assert!(row.other.is_empty());
    }

    #[tokio::test]
    async fn genuinely_full_control_queue_reports_full_and_preserves_the_selected_session() {
        use tracing::instrument::WithSubscriber;
        let rows = Arc::new(Mutex::new(Vec::new()));
        let captured = rows.clone();
        let (session_id, subscription_id) = async {
            let mut harness = Harness::new(1, 1);
            let mut link = harness.add_session(peer(1), InboundProfile::Native, 1, 32);
            let subscription = NativeSubscription::new();
            harness.sessions.get_mut(&peer(1)).unwrap().subscription = Some(subscription.clone());
            let subscriptions = HashMap::from([(peer(1), subscription.clone())]);
            let session_id = harness.sessions[&peer(1)].diagnostic_id;
            harness.sessions[&peer(1)].control_tx.try_send(welcome()).unwrap();
            assert!(!harness.sessions[&peer(1)].control_tx.is_closed());
            assert_eq!(harness.admit([Ok(callback_hello(&subscriptions))]),
                Err(WriteError::InsufficientResources));
            // Admission did not consume old input, replace the session or close its DATA.
            assert_eq!(link.control.try_recv(), Ok(welcome()));
            assert_eq!(harness.sessions[&peer(1)].diagnostic_id, session_id);
            harness.admit([Ok(callback_hello(&subscriptions))]).unwrap();
            assert_eq!(link.control.try_recv(), Ok(hello()));
            harness.admit([Ok(callback_request(&subscriptions, WriteTarget::Data, &[43]))]).unwrap();
            assert_eq!(receive_data(&mut link.data).await.as_ref(), &[43]);
            harness.assert_no_new_link();
            (session_id, subscription.diagnostic_id())
        }.with_subscriber(Capture(captured)).await;
        let rows = rows.lock().unwrap();
        let refusals: Vec<_> = rows.iter().filter(|r| r.numbers.get("reasonCode") == Some(&43)).collect();
        assert_eq!(refusals.len(), 1);
        let row = refusals[0];
        assert_eq!(row.numbers.get("nativeStatusCode"), Some(&1101));
        assert_eq!(row.numbers.get("selectedSessionId"), Some(&session_id));
        assert_eq!(row.numbers.get("requestSubscriptionId"), Some(&subscription_id));
        assert_eq!(row.numbers.get("sessionSubscriptionId"), Some(&subscription_id));
        assert_eq!(row.flags.get("nativeDataOpen"), Some(&true));
        assert!(row.other.is_empty());
    }

    #[tokio::test]
    async fn replacement_and_late_callback_diagnostics_keep_current_subscription_and_data() {
        use tracing::instrument::WithSubscriber;
        let rows = Arc::new(Mutex::new(Vec::new()));
        let captured = rows.clone();
        let (old_session, new_session, old_subscription, new_subscription) = async {
            let mut harness = Harness::new(1, 1);
            let (old, mut old_data) = established_native(&mut harness).await;
            let old_session = harness.sessions[&peer(1)].diagnostic_id;
            let mut subscriptions = HashMap::from([(peer(1), old.clone())]);
            assert!(register_native_subscription(&mut subscriptions, peer(1), 1));
            let new = subscriptions[&peer(1)].clone();
            assert!(!old.same(&new));
            assert_ne!(old.diagnostic_id(), new.diagnostic_id());
            harness.admit([Ok(callback_hello(&subscriptions))]).unwrap();
            let new_session = harness.sessions[&peer(1)].diagnostic_id;
            assert_ne!(old_session, new_session);
            assert!(old_data.recv().await.is_none());
            let link = harness.links.try_recv().unwrap();
            let mut current_data = settled_listener_data(link).await;
            // A later callback is tagged from the CURRENT platform map, as production does.
            // Repeating HELLO cannot evict that now-settled healthy DATA session.
            assert_eq!(harness.admit([Ok(callback_hello(&subscriptions))]),
                Err(WriteError::InsufficientResources));
            assert_eq!(harness.sessions[&peer(1)].diagnostic_id, new_session);
            assert!(!current_data.notifications.is_closed());
            harness.admit([Ok(callback_request(&subscriptions, WriteTarget::Data, &[44]))]).unwrap();
            assert_eq!(receive_data(&mut current_data).await.as_ref(), &[44]);
            assert!(!may_retire_subscription(&new, &old, false));
            harness.assert_no_new_link();
            (old_session, new_session, old.diagnostic_id(), new.diagnostic_id())
        }.with_subscriber(Capture(captured)).await;
        let rows = rows.lock().unwrap();
        assert!(rows.iter().any(|r| r.numbers.get("selectedSessionId") == Some(&old_session)
            && r.numbers.get("sessionSubscriptionId") == Some(&old_subscription)));
        assert!(rows.iter().any(|r| r.numbers.get("selectedSessionId") == Some(&new_session)
            && r.numbers.get("requestSubscriptionId") == Some(&new_subscription)));
        let refusal = rows.iter().find(|r| r.numbers.get("reasonCode") == Some(&43)).unwrap();
        assert_eq!(refusal.numbers.get("nativeStatusCode"), Some(&1102));
        assert_eq!(refusal.numbers.get("selectedSessionId"), Some(&new_session));
        assert_eq!(refusal.numbers.get("sessionSubscriptionId"), Some(&new_subscription));
    }

}
