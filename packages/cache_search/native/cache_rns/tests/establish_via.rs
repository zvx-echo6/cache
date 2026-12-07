//! The Prns patch that lets a link request be sent out on a chosen interface (`establish::via`): what is heard per interface, and an
//! arming that is used once. (Its use in a real link is in `preferred_interface.rs`.)

use prns_core::interfaces::{InterfaceId, InterfaceKind};
use prns_core::routing::links::establish::via::{cancel_via, establish_via, heard_on, record_heard};
use prns_core::routing::NextHop;
use prns_core::wire::DestinationHash;

fn iface(tag: &str) -> InterfaceId {
    InterfaceId::from_channel_tag(InterfaceKind::WifiPeer, tag.as_bytes())
}

#[test]
fn every_interface_keeps_its_latest_announce() {
    let d = DestinationHash::new([201; 16]);
    let (a, b) = (iface("via-test-a"), iface("via-test-b"));
    record_heard(&d, a, 1, NextHop::Direct, false);
    record_heard(&d, b, 2, NextHop::Direct, true);
    record_heard(&d, a, 3, NextHop::Direct, false);
    let heard = heard_on(&d);
    assert_eq!(heard.len(), 2, "one per interface");
    assert_eq!(heard[0].interface, a, "newest first");
    assert_eq!(heard[0].hops, 3, "the latest replaced the earlier on the same interface");
    assert!(heard[1].path_response);
    assert!(heard_on(&DestinationHash::new([202; 16])).is_empty(), "nothing heard of another destination");
}

#[test]
fn arming_and_disarming_do_not_fail_with_nothing_to_send() {
    let d = DestinationHash::new([203; 16]);
    establish_via(&d, iface("via-test-a"));
    cancel_via(&d);
    cancel_via(&d);
}
