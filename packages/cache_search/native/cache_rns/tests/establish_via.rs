//! The Prns patch that lets a link request be sent out on a chosen interface (`establish::via`): what is heard per interface (only for
//! destinations the node registered, per node), and an arming that is used once and disarmed only by its own token. (Its use in a real
//! link is in `preferred_interface.rs`; the engine's own side is tested in the vendored prns-core.)

use prns_core::interfaces::{InterfaceId, InterfaceKind};
use prns_core::routing::links::establish::via::{cancel_via, clear_node, establish_via, forget_interface, heard_destinations, heard_on, record_heard_in, register, unregister};
use prns_core::routing::NextHop;
use prns_core::wire::DestinationHash;

fn iface(tag: &str) -> InterfaceId {
    InterfaceId::from_channel_tag(InterfaceKind::WifiPeer, tag.as_bytes())
}

#[test]
fn every_interface_keeps_its_latest_announce() {
    let scope = 7001;
    let d = DestinationHash::new([201; 16]);
    let (a, b) = (iface("via-test-a"), iface("via-test-b"));
    register(scope, &d);
    record_heard_in(scope, &d, a, 1, NextHop::Direct, false);
    record_heard_in(scope, &d, b, 2, NextHop::Direct, true);
    record_heard_in(scope, &d, a, 3, NextHop::Direct, false);
    let heard = heard_on(scope, &d);
    assert_eq!(heard.len(), 2, "one per interface");
    assert_eq!(heard[0].interface, a, "newest first");
    assert_eq!(heard[0].hops, 3, "the latest replaced the earlier on the same interface");
    assert!(heard[1].path_response);
    assert!(heard_on(scope, &DestinationHash::new([202; 16])).is_empty(), "nothing heard of another destination");
    clear_node(scope);
}

#[test]
fn a_busy_network_does_not_fill_the_table_and_only_registered_destinations_are_kept() {
    let scope = 7002;
    let wanted = DestinationHash::new([210; 16]);
    let a = iface("via-busy");
    for i in 0..10_000u32 {
        let mut b = [0u8; 16];
        b[..4].copy_from_slice(&i.to_le_bytes());
        b[15] = 1;
        record_heard_in(scope, &DestinationHash::new(b), a, 1, NextHop::Direct, false);
    }
    assert_eq!(heard_destinations(scope), 0, "nothing registered, nothing kept");
    register(scope, &wanted);
    record_heard_in(scope, &wanted, a, 1, NextHop::Direct, false);
    assert_eq!(heard_on(scope, &wanted).len(), 1, "the registered peer is recorded however busy the network was");
    unregister(scope, &wanted);
    assert!(heard_on(scope, &wanted).is_empty());
    clear_node(scope);
}

#[test]
fn a_forgotten_interface_and_a_stopped_node_leave_nothing_heard() {
    let (one, two) = (7003, 7004);
    let d = DestinationHash::new([211; 16]);
    let (a, b) = (iface("via-forget-a"), iface("via-forget-b"));
    register(one, &d);
    register(two, &d);
    record_heard_in(one, &d, a, 1, NextHop::Direct, false);
    record_heard_in(one, &d, b, 1, NextHop::Direct, false);
    record_heard_in(two, &d, a, 1, NextHop::Direct, false);
    forget_interface(one, a);
    assert_eq!(heard_on(one, &d).len(), 1, "what was heard on the forgotten interface is gone");
    assert_eq!(heard_on(two, &d).len(), 1, "another node's is not touched");
    clear_node(one);
    assert!(heard_on(one, &d).is_empty(), "a stopped node's entries are cleared");
    assert_eq!(heard_on(two, &d).len(), 1);
    clear_node(two);
}

#[test]
fn arming_and_disarming_do_not_fail_with_nothing_to_send() {
    let scope = 7005;
    let d = DestinationHash::new([203; 16]);
    let first = establish_via(scope, &d, iface("via-test-a"));
    let second = establish_via(scope, &d, iface("via-test-b"));
    assert!(!cancel_via(scope, &d, first), "a token that was replaced no longer disarms anything");
    assert!(cancel_via(scope, &d, second));
    assert!(!cancel_via(scope, &d, second));
}
