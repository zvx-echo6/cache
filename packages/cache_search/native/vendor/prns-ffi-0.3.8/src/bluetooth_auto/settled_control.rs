//! CONTROL negotiation ends before the underlying GATT subscription does.
//! Keep only a validated greeting exchange; it cannot install or retire a DATA member.
use std::future::Future;
use std::sync::Arc;

use prns_core::interfaces::bluetooth_auto::{
    l2cap_arrangement, l2cap_plan, BleIdentity, Control, Endpoint, Handshake, HandshakeOutcome,
    HandshakeRole, LinkCapabilities, LocalPeer, PeerDiscoveryGroups,
};

#[derive(Default)]
pub(super) struct GreetingExchange {
    sent: Option<Control>,
    received: Option<Control>,
}

impl GreetingExchange {
    pub(super) fn sent(&mut self, control: Control) { self.sent = Some(control); }
    pub(super) fn received(&mut self, control: Control) { self.received = Some(control); }

    pub(super) fn settled(self) -> Option<SettledControl> {
        let sent = self.sent?;
        let received = self.received?;
        let (role, identity, endpoint, capabilities, peer_rssi, discovery_groups) = match sent {
            Control::Hello { identity, endpoint, capabilities, peer_rssi, discovery_groups } =>
                (HandshakeRole::Dialer, identity, endpoint, capabilities, peer_rssi, discovery_groups),
            Control::Welcome { identity, endpoint, capabilities, peer_rssi, discovery_groups } =>
                (HandshakeRole::Listener, identity, endpoint, capabilities, peer_rssi, discovery_groups),
            Control::Close { .. } => return None,
            Control::Meet(_) => return None, // cache: group-only-links (the circle proof is not a greeting; the phone backends come in a later step)
        };
        // Locally generated greetings carry the full configured group set. Never infer it
        // from an incoming peer or turn an incomplete/aborted handshake into a responder.
        let PeerDiscoveryGroups::Explicit(discovery_groups) = discovery_groups else { return None; };
        let local = LocalPeer { identity, endpoint, capabilities, discovery_groups };
        let (mut handshake, _) = Handshake::begin(role, local, peer_rssi);
        let reaction = handshake.absorb(local, received);
        if !matches!(reaction.outcome, HandshakeOutcome::Settled(_)) { return None; }
        Some(SettledControl { local, role, peer_rssi, remote: received })
    }
}

pub(super) struct SettledControl {
    local: LocalPeer,
    role: HandshakeRole,
    peer_rssi: Option<i8>,
    remote: Control,
}

impl SettledControl {
    pub(super) fn receive(&self, control: Control) -> Option<Control> {
        // A logical restart can republish an L2CAP PSM and measure a new RSSI.
        // Pin the admitted identity, endpoint, groups and DATA arrangement, then
        // re-run validation. This never renegotiates or replaces existing DATA.
        // A late Close/unrelated greeting cannot evict that DATA member.
        if !compatible_peer_greeting(self.local, self.role, control, self.remote) { return None; }
        let (mut handshake, _) = Handshake::begin(self.role, self.local, self.peer_rssi);
        let reaction = handshake.absorb(self.local, control);
        matches!(reaction.outcome, HandshakeOutcome::Settled(_)).then_some(reaction.reply).flatten()
    }
}

fn compatible_peer_greeting(local: LocalPeer, role: HandshakeRole, left: Control, right: Control) -> bool {
    if std::mem::discriminant(&left) != std::mem::discriminant(&right) { return false; }
    let (Some((identity, endpoint, capabilities, groups)),
        Some((old_identity, old_endpoint, old_capabilities, old_groups))) =
        (greeting_fields(left), greeting_fields(right)) else { return false; };
    if identity != old_identity || endpoint != old_endpoint || groups != old_groups
        || capabilities.link_mtu != old_capabilities.link_mtu { return false; }
    let arrangement = l2cap_arrangement(local.endpoint, endpoint);
    let peer_role = match role { HandshakeRole::Listener => HandshakeRole::Dialer, HandshakeRole::Dialer => HandshakeRole::Listener };
    // A new advertised PSM is harmless on an unchanged GATT floor, or when it
    // changes neither peer's selected lane. Never replay across a DATA mode change.
    l2cap_plan(arrangement, role, local.endpoint, &local.capabilities, &capabilities)
        == l2cap_plan(arrangement, role, local.endpoint, &local.capabilities, &old_capabilities)
        && l2cap_plan(arrangement, peer_role, endpoint, &capabilities, &local.capabilities)
            == l2cap_plan(arrangement, peer_role, endpoint, &old_capabilities, &local.capabilities)
}

fn greeting_fields(control: Control) -> Option<(BleIdentity, Endpoint, LinkCapabilities, PeerDiscoveryGroups)> {
    match control {
        Control::Hello { identity, endpoint, capabilities, discovery_groups, .. } |
        Control::Welcome { identity, endpoint, capabilities, discovery_groups, .. } =>
            Some((identity, endpoint, capabilities, discovery_groups)),
        Control::Close { .. } => None,
        Control::Meet(_) => None, // cache: group-only-links
    }
}

/// The task owns no DATA close guard. Both DATA halves own this handle, so their
/// final drop cancels a blocked receive/send without a task/connection ownership cycle.
pub(super) struct ControlTask(tokio::task::AbortHandle);

impl ControlTask {
    pub(super) fn spawn(future: impl Future<Output = ()> + Send + 'static) -> Arc<Self> {
        Arc::new(Self(tokio::spawn(future).abort_handle()))
    }
}

impl Drop for ControlTask {
    fn drop(&mut self) { self.0.abort(); }
}

#[cfg(test)]
mod tests {
    use super::*;
    use prns_core::interfaces::bluetooth_auto::{AndroidHost, AppleHost, DiscoveryGroupId, DiscoveryGroupSet, Psm};

    fn local() -> LocalPeer {
        LocalPeer {
            identity: BleIdentity::new([1; 16]),
            endpoint: Endpoint::CoreBluetooth(AppleHost::Ios),
            capabilities: LinkCapabilities { l2cap: None, link_mtu: 512 },
            discovery_groups: DiscoveryGroupSet::reticulum().hashes(),
        }
    }

    fn hello(local: LocalPeer) -> Control {
        Control::Hello {
            identity: BleIdentity::new([2; 16]), endpoint: local.endpoint,
            capabilities: LinkCapabilities { l2cap: None, link_mtu: 512 },
            peer_rssi: None, discovery_groups: PeerDiscoveryGroups::Explicit(local.discovery_groups),
        }
    }

    fn settled(local: LocalPeer, hello: Control) -> SettledControl {
        let (mut validator, _) = Handshake::begin(HandshakeRole::Listener, local, None);
        let reply = validator.absorb(local, hello).reply.unwrap();
        let mut exchange = GreetingExchange::default();
        exchange.received(hello);
        exchange.sent(reply);
        exchange.settled().unwrap()
    }

    #[test]
    fn replay_cannot_change_either_peers_admitted_data_mode_or_mtu() {
        let mut local = local();
        local.endpoint = Endpoint::CoreBluetooth(AppleHost::MacOs);
        local.capabilities.l2cap = Psm::new(128);
        let mut original = hello(local);
        if let Control::Hello { endpoint, .. } = &mut original { *endpoint = Endpoint::Android(AndroidHost::Android); }
        let settled = settled(local, original);
        let mut changed = original;
        if let Control::Hello { capabilities, .. } = &mut changed { capabilities.l2cap = Psm::new(142); }
        assert!(settled.receive(changed).is_none(), "GATT-only to L2CAP is a new DATA arrangement");
        let mut changed = original;
        if let Control::Hello { capabilities, .. } = &mut changed { capabilities.link_mtu = 256; }
        assert!(settled.receive(changed).is_none(), "do not silently change the admitted frame bound");
        assert!(matches!(settled.receive(original), Some(Control::Welcome { .. })));
    }

    #[test]
    fn a_still_shared_group_cannot_replace_the_admitted_discovery_context() {
        let mut local = local();
        let alpha = DiscoveryGroupId::parse("alpha").unwrap();
        let beta = DiscoveryGroupId::parse("beta").unwrap();
        local.discovery_groups = DiscoveryGroupSet::try_from_slice(&[alpha, beta]).unwrap().hashes();
        let original = hello(local);
        let settled = settled(local, original);
        let mut changed = original;
        if let Control::Hello { discovery_groups, .. } = &mut changed {
            *discovery_groups = PeerDiscoveryGroups::Explicit(DiscoveryGroupSet::from_singleton(beta).hashes());
        }
        let (mut validator, _) = Handshake::begin(HandshakeRole::Listener, local, None);
        assert!(matches!(validator.absorb(local, changed).outcome, HandshakeOutcome::Settled(_)),
            "this negative case still shares a group; ordinary compatibility alone is insufficient");
        assert!(settled.receive(changed).is_none());
        assert!(matches!(settled.receive(original), Some(Control::Welcome { .. })));
    }
}
