//! Keeps each linked device's link on the best interface that can reach it.
//!
//! Prns pins a link to the interface it was established on and never moves it, and `EstablishLink` takes only a destination (the
//! link request leaves by the interface of the one route the node holds). So a link changes interface only by a new link being
//! made over the better interface, checked, switched to, and the old one closed after it (make before break). The better interface
//! is the route's when that is better; and when the freshest announce (which decides the route, even over more hops) came in on a
//! worse interface, it is one the device was heard on within [`HEARD_FRESH`], named to Prns's `establish_via` (Cache's patch of
//! the vendored prns-core) so the link request goes out on it whatever the route says.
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

/// When a link came up and the round trip time it opened with ([`State::link_info`]).
type LinkInfo = (std::time::Instant, Option<u64>);

/// Where a device's tries to move its link up stand.
struct Attempt {
    at: std::time::Instant,
    failures: u32,
}

/// The gaps between the tries to make a lost link again, in seconds: the first is at once, then these, the last repeating. After
/// [`RELINK_TRIES`] tries the supervisor stops (the next announce, request or loss starts it again), so a device that is gone for
/// good is not tried for ever.
const RELINK_GAPS: [u64; 4] = [5, 10, 20, 30];
const RELINK_TRIES: u32 = 8;
/// At least this long between two announces made because an interface was lost (node-wide).
const LOSS_ANNOUNCE_FLOOR: Duration = Duration::from_secs(5);
/// After a better interface comes, the paths of the devices still on a worse one are asked for again after these.
const NUDGES: [Duration; 2] = [Duration::from_secs(2), Duration::from_secs(10)];

/// A lost link being made again.
pub(crate) struct Relink {
    next_at: std::time::Instant,
    tries: u32,
    running: bool,
}

impl Relink {
    pub(crate) fn new() -> Relink {
        Relink { next_at: std::time::Instant::now(), tries: 0, running: false }
    }

    /// Lost again: starts over at once (a try that is running carries on).
    pub(crate) fn rearm(&mut self) {
        if !self.running {
            *self = Relink::new();
        }
    }
}

/// An interface a supervisor owns, not one that carries traffic of its own.
fn is_supervisor(id: InterfaceId) -> bool {
    matches!(id.kind(), Some(InterfaceKind::AutoWifi | InterfaceKind::BluetoothAuto | InterfaceKind::TcpServer))
}

/// How long a live link is given to answer a probe (the signed hello), and how long a Bluetooth link that has requests on it is given
/// (the hello waits behind the data on a slow link).
const PROBE_TIMEOUT: Duration = Duration::from_secs(5);
const PROBE_TIMEOUT_BUSY_BLUETOOTH: Duration = Duration::from_secs(15);
/// At least this long between two rounds of probing every link.
const PROBE_FLOOR: Duration = Duration::from_secs(2);

/// What recovering from a lost link does, shared by the supervisor and the probes it starts.
#[derive(Clone)]
struct Recovery {
    linker: Linker,
    me: DestinationHash,
    schedule: Arc<Mutex<Schedule>>,
    schedule_generation: u64,
    /// When the node last announced because a link was lost (the floor between two).
    last_announce: Arc<Mutex<Option<std::time::Instant>>>,
}

impl Recovery {
    /// The node announces on each interface that is up, best last (the freshest announce a device hears is then on the best
    /// interface), unless it did less than [`LOSS_ANNOUNCE_FLOOR`] ago. The 30 s gap of the entry monitor's own announce does not apply.
    async fn announce_remaining(&self) {
        let now = std::time::Instant::now();
        {
            let mut last = self.last_announce.lock().unwrap();
            if last.is_some_and(|t| now.duration_since(t) < LOSS_ANNOUNCE_FLOOR) {
                return;
            }
            *last = Some(now);
        }
        let online: Vec<InterfaceId> = self
            .linker
            .handle
            .interfaces()
            .iter()
            .filter(|i| matches!(i.connection, ConnectionState::Connected | ConnectionState::Degraded) && !is_supervisor(i.id))
            .map(|i| i.id)
            .collect();
        let mut ids: Vec<(u8, InterfaceId)> = {
            let s = self.linker.state.lock().unwrap();
            online.iter().map(|i| (rank_of(&s, *i), *i)).collect()
        };
        ids.sort();
        for (_, id) in ids {
            let accepted = self
                .linker
                .handle
                .announce_now(AnnounceNow { destination: self.me, target: AnnounceTarget::Interface(id), app_data: AnnounceAppData::Data(Default::default()) })
                .await
                .is_ok();
            let mut policy = self.schedule.lock().unwrap();
            if policy.is_node(self.schedule_generation) {
                policy.announced(id, std::time::Instant::now(), accepted, rand::random());
            }
        }
    }

    /// Each device is asked for a path now.
    fn find_paths(&self, devices: HashMap<[u8; 32], DestinationHash>) {
        for (peer, destination) in devices {
            let (handle, state, speeds) = (self.linker.handle.clone(), self.linker.state.clone(), self.linker.speeds.clone());
            tokio::spawn(async move {
                find_path(&handle, &state, &speeds, peer, destination).await;
            });
        }
    }

    /// `link` to `peer` did not answer a probe: it is closed and dropped from the device's entry, what was heard of the device is
    /// forgotten, and the device is linked again as after the loss of an interface.
    async fn link_failed(&self, peer: [u8; 32], link: LinkId) {
        let (current, destination, handler, info) = {
            let mut s = self.linker.state.lock().unwrap();
            let current = s.link_to.get(&peer) == Some(&link);
            let info = if current { s.link_info.remove(&link) } else { None };
            if current {
                s.forget_failed_link(&peer, link);
                s.heard.remove(&peer);
                s.heard_iface.remove(&peer);
                s.arm_relink(peer);
            }
            (current, s.destination_of.get(&peer).copied(), s.handler.clone(), info)
        };
        let _ = self.linker.handle.close_link(link);
        if !current {
            return;
        }
        if let Some(h) = handler {
            if let Ok(device) = PublicKey::from_bytes(&peer) {
                h.link_closed(device, "closed on this device (it did not answer a check)", info.map(|(t, _)| t.elapsed().as_secs()), info.and_then(|(_, r)| r));
            }
            h.links_lost();
        }
        self.announce_remaining().await;
        self.find_paths(destination.map(|d| (peer, d)).into_iter().collect());
    }
}

pub(crate) async fn run(linker: Linker, me: DestinationHash, schedule: Arc<Mutex<Schedule>>, schedule_generation: u64) {
    let mut tick = tokio::time::interval(SUP_POLL);
    // The devices a move is being made for now, and how the last tries went.
    let working: Arc<Mutex<HashMap<[u8; 32], Attempt>>> = Arc::default();
    let busy: Arc<Mutex<HashSet<[u8; 32]>>> = Arc::default();
    let probing: Arc<Mutex<HashSet<[u8; 32]>>> = Arc::default();
    let wake = linker.state.lock().unwrap().sup_wake.clone();
    let recovery = Recovery { linker: linker.clone(), me, schedule: schedule.clone(), schedule_generation, last_announce: Arc::default() };
    // The interfaces that were online when last looked at.
    let mut before: Option<HashSet<InterfaceId>> = None;
    let mut nudges: Vec<std::time::Instant> = Vec::new();
    let mut probe_wanted = false;
    let mut last_probe: Option<std::time::Instant> = None;
    loop {
        tokio::select! { _ = tick.tick() => {}, _ = wake.notified() => {} }
        if !schedule.lock().unwrap().is_node(schedule_generation) {
            break;
        }
        let snaps = linker.handle.interfaces();
        let online: HashSet<InterfaceId> = snaps
            .iter()
            .filter(|i| matches!(i.connection, ConnectionState::Connected | ConnectionState::Degraded))
            .map(|i| i.id)
            .collect();
        let present: HashSet<InterfaceId> = snaps.iter().map(|i| i.id).collect();
        if let Some(was) = &before {
            let lost: Vec<InterfaceId> = was.difference(&online).copied().collect();
            if !lost.is_empty() {
                interface_lost(&recovery, &lost, &present).await;
            }
            if online.difference(was).any(|i| !is_supervisor(*i)) {
                let now = std::time::Instant::now();
                nudges = NUDGES.iter().map(|d| now + *d).collect();
            }
            // Any change of the interfaces: the links that are left are checked.
            probe_wanted |= !lost.is_empty() || online.difference(was).any(|i| !is_supervisor(*i));
        }
        before = Some(online);
        // A change of the network reported by the app ([`RnsNode::network_changed`]).
        probe_wanted |= std::mem::take(&mut linker.state.lock().unwrap().probe_links);
        let now = std::time::Instant::now();
        if probe_wanted && last_probe.is_none_or(|t| now.duration_since(t) >= PROBE_FLOOR) {
            probe_wanted = false;
            last_probe = Some(now);
            probe_links(&recovery, &probing);
        }
        relink_pass(&linker);
        if nudges.iter().any(|t| *t <= now) {
            nudges.retain(|t| *t > now);
            nudge_paths(&linker);
        }
        upgrade_pass(&linker, &working, &busy).await;
    }
}

/// Every link a device has is checked with the signed hello, each in its own task; a link that does not answer is lost
/// ([`Recovery::link_failed`]). Prns's keepalives are left as they are (they are long, to spare the battery); this is for a change
/// of the network, when a link may have died without anything saying so.
fn probe_links(recovery: &Recovery, probing: &Arc<Mutex<HashSet<[u8; 32]>>>) {
    let links: Vec<([u8; 32], LinkId, Duration)> = {
        let s = recovery.linker.state.lock().unwrap();
        s.link_to
            .iter()
            .map(|(peer, link)| {
                let busy_bluetooth = s.link_iface.get(link).is_some_and(|i| rank_of(&s, *i) <= 1) && s.inflight.get(link).is_some_and(|n| *n > 0);
                (*peer, *link, if busy_bluetooth { PROBE_TIMEOUT_BUSY_BLUETOOTH } else { PROBE_TIMEOUT })
            })
            .collect()
    };
    for (peer, link, timeout) in links {
        if !probing.lock().unwrap().insert(peer) {
            continue;
        }
        let (recovery, probing) = (recovery.clone(), probing.clone());
        tokio::spawn(async move {
            let context = recovery.linker.setup_context(Arc::new(()));
            // A device that answers "not linked" is there; only a link that does not answer is lost.
            if context.hello(link, timeout).await.is_err_and(|e| !is_not_linked(&e)) {
                recovery.link_failed(peer, link).await;
            }
            probing.lock().unwrap().remove(&peer);
        });
    }
}

/// Interfaces went away: within a tick the links on them are closed, what was heard only through them is forgotten (so the next link
/// makes a path request, and Prns's routes through a departed Wi-Fi or Bluetooth peer, which it would keep warm for five minutes,
/// are dropped), the node announces on the interfaces left, the affected devices are asked for a path, and each is made a link again
/// by [`relink_pass`].
async fn interface_lost(recovery: &Recovery, lost: &[InterfaceId], present: &HashSet<InterfaceId>) {
    let linker = &recovery.linker;
    let (closing, affected, forget, handler, ended) = {
        let mut s = linker.state.lock().unwrap();
        let on_lost: Vec<LinkId> = s.link_iface.iter().filter(|(_, i)| lost.contains(i)).map(|(l, _)| *l).collect();
        let mut affected: HashMap<[u8; 32], DestinationHash> = HashMap::new();
        let mut ended: Vec<([u8; 32], Option<LinkInfo>)> = Vec::new();
        for link in &on_lost {
            let peer = s.link_to.iter().find(|(_, l)| *l == link).map(|(p, _)| *p);
            if let Some(peer) = peer {
                s.forget_failed_link(&peer, *link);
                ended.push((peer, s.link_info.remove(link)));
                s.arm_relink(peer);
                affected.extend(s.destination_of.get(&peer).map(|d| (peer, *d)));
            }
        }
        let unheard: Vec<[u8; 32]> = s.heard_iface.iter().filter(|(_, i)| lost.contains(i)).map(|(p, _)| *p).collect();
        for peer in unheard {
            s.heard.remove(&peer);
            s.heard_iface.remove(&peer);
            affected.extend(s.destination_of.get(&peer).map(|d| (peer, *d)));
        }
        let forget: Vec<InterfaceId> = lost
            .iter()
            .filter(|i| {
                !present.contains(i)
                    && !s.iface_entry.contains_key(i)
                    && matches!(i.kind(), Some(InterfaceKind::WifiPeer | InterfaceKind::BluetoothPeer | InterfaceKind::TcpServerPeer))
            })
            .copied()
            .collect();
        (on_lost, affected, forget, s.handler.clone(), ended)
    };
    let hit = !closing.is_empty() || !affected.is_empty();
    for link in closing {
        let _ = linker.handle.close_link(link);
    }
    for id in forget {
        linker.handle.forget_interface(id);
    }
    if let Some(h) = handler.filter(|_| hit) {
        // The links a device was using are told as closed (the node's own close event no longer finds them under the device).
        for (peer, info) in ended {
            if let Ok(peer) = PublicKey::from_bytes(&peer) {
                h.link_closed(peer, "closed on this device (its interface went away)", info.map(|(t, _)| t.elapsed().as_secs()), info.and_then(|(_, r)| r));
            }
        }
        h.links_lost();
    }
    // Only when a device was affected: an interface that drops with no linked device on it keeps the entry monitor's once-in-30-s announce.
    if !affected.is_empty() {
        recovery.announce_remaining().await;
    }
    recovery.find_paths(affected);
}
/// Starts the tries for each lost link that is due, one at a time per device; each is the node's ordinary link making (a path request
/// when the device is not heard, then the route's interface), and a failed one is tried again after the next gap.
fn relink_pass(linker: &Linker) {
    let now = std::time::Instant::now();
    let due: Vec<[u8; 32]> = {
        let mut s = linker.state.lock().unwrap();
        s.relink
            .iter_mut()
            .filter(|(_, r)| !r.running && r.next_at <= now)
            .map(|(p, r)| {
                r.running = true;
                *p
            })
            .collect()
    };
    for peer in due {
        let linker = linker.clone();
        tokio::spawn(async move {
            #[cfg(feature = "test-hooks")]
            {
                linker.state.lock().unwrap().relink_attempts += 1;
            }
            let made = match PublicKey::from_bytes(&peer) {
                Ok(key) => linker.link_to(&key, Duration::from_secs(10)).await.is_ok(),
                Err(_) => false,
            };
            let mut s = linker.state.lock().unwrap();
            if made {
                s.relink.remove(&peer);
                // The device is reachable again: what waits for it (a file that stopped with the link) is asked for now.
                let handler = s.down.remove(&peer).and_then(|_| s.handler.clone());
                drop(s);
                if let (Some(h), Ok(key)) = (handler, PublicKey::from_bytes(&peer)) {
                    h.reachable(key);
                }
            } else if let Some(r) = s.relink.get_mut(&peer) {
                r.running = false;
                r.tries += 1;
                r.next_at = std::time::Instant::now() + Duration::from_secs(RELINK_GAPS[(r.tries as usize - 1).min(RELINK_GAPS.len() - 1)]);
                if r.tries >= RELINK_TRIES {
                    s.relink.remove(&peer);
                }
            }
        });
    }
}

/// A better interface than some device's link is on came a moment ago: that device is asked for a path again, so its answer (heard on
/// the new interface) can move the route there. Devices already on the best interface are not asked.
fn nudge_paths(linker: &Linker) {
    let ask: Vec<([u8; 32], DestinationHash)> = {
        let s = linker.state.lock().unwrap();
        let best = linker.handle.interfaces().iter().filter(|i| matches!(i.connection, ConnectionState::Connected | ConnectionState::Degraded) && !is_supervisor(i.id)).map(|i| rank_of(&s, i.id)).max();
        s.link_to
            .iter()
            .filter(|(_, link)| s.link_iface.get(*link).is_some_and(|i| Some(rank_of(&s, *i)) < best))
            .filter_map(|(peer, _)| s.destination_of.get(peer).map(|d| (*peer, *d)))
            .collect()
    };
    for (peer, destination) in ask {
        let (handle, state, speeds) = (linker.handle.clone(), linker.state.clone(), linker.speeds.clone());
        tokio::spawn(async move {
            find_path(&handle, &state, &speeds, peer, destination).await;
        });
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
        let Some((target, armed)) = better_interface(linker, &online, route.interface, destination, rank) else {
            working.lock().unwrap().remove(&peer);
            continue;
        };
        let Ok(peer_key) = PublicKey::from_bytes(&peer) else { continue };
        busy.lock().unwrap().insert(peer);
        let (linker, working, busy) = (linker.clone(), working.clone(), busy.clone());
        tokio::spawn(async move {
            let result = move_up(&linker, &peer_key, destination, link, rank, armed.then_some(target)).await;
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

/// How recently a device must have been heard on an interface for a link to be made over it (cache_sync's `CONTACT_FRESH`).
const HEARD_FRESH: Duration = Duration::from_secs(26);

/// The best interface a device's link could move to, and whether the route has to be overridden to use it (`true`: the link request
/// is sent out on that interface with Prns's `establish_via`, because the route leaves by another). Candidates are online interfaces
/// ranked above the link's own: the route's, and any a verified announce from the device (or its path response) came in on within
/// [`HEARD_FRESH`], even when that announce did not become the route (the freshest announce decides the route, and may be one that
/// came in on a worse interface). The route's own interface wins a tie of rank, as it needs no override.
fn better_interface(linker: &Linker, online: &HashSet<InterfaceId>, route_interface: InterfaceId, destination: DestinationHash, rank: u8) -> Option<(InterfaceId, bool)> {
    let s = linker.state.lock().unwrap();
    let mut best: Option<(u8, InterfaceId, bool)> = None;
    let route_rank = rank_of(&s, route_interface);
    if online.contains(&route_interface) && route_rank > rank {
        best = Some((route_rank, route_interface, false));
    }
    for heard in prns_core::routing::links::establish::via::heard_on(&destination) {
        if heard.at.elapsed() > HEARD_FRESH || !online.contains(&heard.interface) || heard.interface == route_interface {
            continue;
        }
        let heard_rank = rank_of(&s, heard.interface);
        if heard_rank > rank && best.is_none_or(|(r, _, _)| heard_rank > r) {
            best = Some((heard_rank, heard.interface, true));
        }
    }
    best.map(|(_, interface, armed)| (interface, armed))
}

/// Makes a new link to `peer` over the better interface (the route's, or the one named by `via`), checks it with the signed hello,
/// and moves the device's traffic to it; the link it leaves is closed once its requests are done. Nothing changes if the new link is
/// not on a better interface than `old_rank`, or fails its hello, or the device's link is no longer `old`.
async fn move_up(linker: &Linker, peer: &PublicKey, destination: DestinationHash, old: LinkId, old_rank: u8, via: Option<InterfaceId>) -> Result<()> {
    // With `via` the link request goes out on that interface whatever the route is (Prns cache patch, `establish_via`).
    if let Some(interface) = via {
        prns_core::routing::links::establish::via::establish_via(&destination, interface);
    }
    let armed = via.is_some();
    let established = tokio::time::timeout(Duration::from_secs(10), linker.handle.establish_link_with_rtt(destination)).await;
    if armed {
        prns_core::routing::links::establish::via::cancel_via(&destination);
    }
    let established = established
        .map_err(|_| anyhow!("no link over the better interface in 10 s"))?
        .map_err(|e| anyhow!("no link over the better interface: {e:?}"))?;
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
    // The new link's own interface (the route may leave by another).
    let first_hop = linker.handle.interface_timing_inventory().into_iter().find(|i| i.id == established.attached_interface).map(|i| i.bitrate.get());
    let first_hop_bluetooth = Some(established.attached_interface.kind() == Some(InterfaceKind::BluetoothPeer));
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
            s.via_moves += u64::from(armed);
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
