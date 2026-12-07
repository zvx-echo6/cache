//! Keeps each linked device's link on the best interface that can reach it.
//!
//! Prns pins a link to the interface it was established on and never moves it, and `establish_link` takes only a destination (it
//! uses the route the node holds, and nothing names an interface). So a link changes interface only by a new link being made over
//! the better route, checked, switched to, and the old one closed after it (make before break). The better route comes from
//! announces: the freshest announce heard decides a route in Prns, and each device announces on an interface that comes up.
//! This task watches for a route that leaves by a better interface than the link's own and makes that switch.
//!
//! Best first: Wi-Fi (auto Wi-Fi and its peers), then TCP (an entry point to an rnsd, or any TCP link), then Bluetooth, then
//! anything else (radio). Never to a worse interface while the link is healthy, and at least [`SWITCH_FLOOR`] on a link before it
//! may be replaced, so the two ends cannot flap.

use super::*;

/// How often the supervisor looks.
const SUP_POLL: Duration = Duration::from_secs(1);
/// A link must be this old before a better interface replaces it, so a route that flaps between two interfaces cannot make links
/// without end.
pub(crate) const SWITCH_FLOOR: Duration = Duration::from_secs(10);
/// How long the link a device moved away from stays open for the requests still on it.
const DRAIN: Duration = Duration::from_secs(20);
/// The gap before another try to move a device's link up, after a try that failed: this, doubled for each failure in a row, to a minute.
const SWITCH_RETRY: Duration = Duration::from_secs(5);

/// How good an interface kind is for a link, higher is better: Wi-Fi, then TCP, then Bluetooth, then anything else.
pub(crate) fn kind_rank(kind: Option<InterfaceKind>) -> u8 {
    match kind {
        Some(InterfaceKind::AutoWifi | InterfaceKind::WifiPeer) => 3,
        Some(InterfaceKind::TcpClient | InterfaceKind::TcpServer | InterfaceKind::TcpServerPeer | InterfaceKind::BackboneClient | InterfaceKind::BackboneServerPeer) => 2,
        Some(InterfaceKind::BluetoothAuto | InterfaceKind::BluetoothPeer) => 1,
        _ => 0,
    }
}

/// The rank of `interface`: its kind's, unless a test has set an entry point's own.
#[cfg_attr(not(feature = "test-hooks"), allow(unused_variables))]
pub(crate) fn rank_of(s: &State, interface: InterfaceId) -> u8 {
    #[cfg(feature = "test-hooks")]
    if let Some(r) = s.iface_entry.get(&interface).and_then(|id| s.rank_override.get(id)) {
        return *r;
    }
    kind_rank(interface.kind())
}

/// Counts a request on a link while it lasts (see [`State::inflight`]).
pub(crate) struct Inflight {
    state: Arc<Mutex<State>>,
    link: LinkId,
}

impl Inflight {
    pub(crate) fn new(state: &Arc<Mutex<State>>, link: LinkId) -> Inflight {
        *state.lock().unwrap().inflight.entry(link).or_insert(0) += 1;
        Inflight { state: state.clone(), link }
    }
}

impl Drop for Inflight {
    fn drop(&mut self) {
        let mut s = self.state.lock().unwrap();
        if let Some(n) = s.inflight.get_mut(&self.link) {
            *n = n.saturating_sub(1);
            if *n == 0 {
                s.inflight.remove(&self.link);
            }
        }
    }
}

/// Where a device's tries to move its link up stand.
struct Attempt {
    at: std::time::Instant,
    failures: u32,
}

pub(crate) async fn run(linker: Linker, schedule: Arc<Mutex<Schedule>>, schedule_generation: u64) {
    let mut tick = tokio::time::interval(SUP_POLL);
    // The devices a move is being made for now, and how the last tries went.
    let working: Arc<Mutex<HashMap<[u8; 32], Attempt>>> = Arc::default();
    let busy: Arc<Mutex<HashSet<[u8; 32]>> > = Arc::default();
    loop {
        tick.tick().await;
        if !schedule.lock().unwrap().is_node(schedule_generation) {
            break;
        }
        upgrade_pass(&linker, &working, &busy).await;
    }
}

/// For each device whose link is on a worse interface than the one its route now leaves by, makes the move.
async fn upgrade_pass(linker: &Linker, working: &Arc<Mutex<HashMap<[u8; 32], Attempt>>>, busy: &Arc<Mutex<HashSet<[u8; 32]>>>) {
    let online: HashSet<InterfaceId> = linker
        .handle
        .interfaces()
        .iter()
        .filter(|i| matches!(i.connection, ConnectionState::Connected | ConnectionState::Degraded))
        .map(|i| i.id)
        .collect();
    let now = std::time::Instant::now();
    let links: Vec<([u8; 32], DestinationHash, LinkId, u8)> = {
        let s = linker.state.lock().unwrap();
        s.link_to
            .iter()
            .filter_map(|(peer, link)| {
                let destination = *s.destination_of.get(peer)?;
                let rank = rank_of(&s, *s.link_iface.get(link)?);
                let old_enough = s.link_info.get(link).is_some_and(|(up, _)| now.duration_since(*up) >= SWITCH_FLOOR);
                old_enough.then_some((*peer, destination, *link, rank))
            })
            .collect()
    };
    for (peer, destination, link, rank) in links {
        if busy.lock().unwrap().contains(&peer) {
            continue;
        }
        if working.lock().unwrap().get(&peer).is_some_and(|a| now.duration_since(a.at) < (SWITCH_RETRY * 2u32.saturating_pow(a.failures.min(4))).min(Duration::from_secs(60))) {
            continue;
        }
        let Some(route) = linker.handle.route(destination).await else { continue };
        let better = online.contains(&route.interface) && rank_of(&linker.state.lock().unwrap(), route.interface) > rank;
        if !better {
            working.lock().unwrap().remove(&peer);
            continue;
        }
        let Ok(peer_key) = PublicKey::from_bytes(&peer) else { continue };
        busy.lock().unwrap().insert(peer);
        let (linker, working, busy) = (linker.clone(), working.clone(), busy.clone());
        tokio::spawn(async move {
            let result = move_up(&linker, &peer_key, destination, link, rank).await;
            let mut w = working.lock().unwrap();
            match result {
                Ok(()) => {
                    w.remove(peer_key.as_bytes());
                }
                Err(_) => {
                    let failures = w.get(peer_key.as_bytes()).map_or(0, |a| a.failures) + 1;
                    w.insert(*peer_key.as_bytes(), Attempt { at: std::time::Instant::now(), failures });
                }
            }
            busy.lock().unwrap().remove(peer_key.as_bytes());
        });
    }
}

/// Makes a new link to `peer` over the route the node holds now, checks it with the signed hello, and moves the device's traffic to
/// it; the link it leaves is closed once its requests are done. Nothing changes if the new link is not on a better interface than
/// `old_rank`, or fails its hello, or the device's link is no longer `old`.
async fn move_up(linker: &Linker, peer: &PublicKey, destination: DestinationHash, old: LinkId, old_rank: u8) -> Result<()> {
    let established = tokio::time::timeout(Duration::from_secs(10), linker.handle.establish_link_with_rtt(destination))
        .await
        .map_err(|_| anyhow!("no link over the better route in 10 s"))?
        .map_err(|e| anyhow!("no link over the better route: {e:?}"))?;
    let new = established.link_id;
    let mut owned = NewSetupLink {
        handle: linker.handle.clone(),
        state: linker.state.clone(),
        link: new,
        committed: false,
        #[cfg(test)]
        closes: linker.closes.clone(),
    };
    let via = {
        let mut s = linker.state.lock().unwrap();
        if rank_of(&s, established.attached_interface) <= old_rank {
            // The route moved back to a worse interface while the link was made: keep the old link.
            bail!("the new link is not on a better interface");
        }
        let via = via_interface(&s, established.attached_interface);
        s.link_via.insert(new, via.clone());
        s.link_iface.insert(new, established.attached_interface);
        via
    };
    let context = linker.setup_context(Arc::new(()));
    linker.handle.identify(new, linker.my_identity).await.map_err(|e| anyhow!("could not identify on the new link: {e:?}"))?;
    let rtt = context.hello(new, Duration::from_secs(5)).await?;
    let first_hop = context.first_hop(destination).await;
    let first_hop_bluetooth = context.first_hop_is_bluetooth(destination).await;
    let (moved, handler) = {
        let mut s = linker.state.lock().unwrap();
        if !s.peers.contains(peer.as_bytes()) || s.link_to.get(peer.as_bytes()) != Some(&old) {
            bail!("the device's link changed while the new one was made");
        }
        apply_first_hop(&linker.speeds, peer, first_hop, first_hop_bluetooth);
        linker.speeds.set_opened_rtt(peer, rtt);
        s.link_to.insert(*peer.as_bytes(), new);
        s.link_info.insert(new, (std::time::Instant::now(), Some(rtt)));
        s.heard.insert(*peer.as_bytes(), via.clone());
        #[cfg(feature = "test-hooks")]
        {
            s.switches += 1;
        }
        owned.committed = true;
        (note_route(&mut s, *peer.as_bytes(), &via), s.handler.clone())
    };
    if let (Some((now, was)), Some(h)) = (moved, handler) {
        h.route_moved(*peer, &now, &was, RouteFrom::PathResponse);
    }
    // Make before break: the link left stays until the requests on it are done (or the drain time), then closes.
    let (handle, state) = (linker.handle.clone(), linker.state.clone());
    tokio::spawn(async move {
        let end = tokio::time::Instant::now() + DRAIN;
        while tokio::time::Instant::now() < end && state.lock().unwrap().inflight.get(&old).is_some_and(|n| *n > 0) {
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
        let _ = handle.close_link(old);
    });
    Ok(())
}
