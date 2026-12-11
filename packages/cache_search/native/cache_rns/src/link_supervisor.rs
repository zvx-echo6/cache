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
use std::collections::VecDeque;

/// How often the supervisor looks.
const SUP_POLL: Duration = Duration::from_secs(1);
/// A link must be this old before a better interface replaces it, so a route that flaps between two interfaces cannot make links
/// without end.
pub(crate) const SWITCH_FLOOR: Duration = Duration::from_secs(10);
/// The most the link a device moved away from stays open for the requests still on it: it closes as soon as they are done, or after
/// this (a Bluetooth request can take longer than 20 s).
const DRAIN: Duration = Duration::from_secs(60);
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

/// How many closed links are remembered as already reported.
const CLOSED_KEEP: usize = 1024;

/// The links whose closure was reported, newest last: a bounded record that drops its oldest entry when full (never all at once, so
/// a closure reported a moment ago is not reported again because the record filled up).
#[derive(Default)]
pub(crate) struct ClosedLog {
    seen: HashSet<LinkId>,
    order: VecDeque<LinkId>,
}

impl ClosedLog {
    /// Marks `link` reported; `false` when it already was.
    pub(crate) fn insert(&mut self, link: LinkId) -> bool {
        if !self.seen.insert(link) {
            return false;
        }
        self.order.push_back(link);
        while self.order.len() > CLOSED_KEEP {
            if let Some(oldest) = self.order.pop_front() {
                self.seen.remove(&oldest);
            }
        }
        true
    }

    /// Takes the mark off `link` (the node's own close event for it came); whether it was there.
    pub(crate) fn remove(&mut self, link: &LinkId) -> bool {
        let was = self.seen.remove(link);
        if was {
            self.order.retain(|l| l != link);
        }
        was
    }

    #[cfg(test)]
    pub(crate) fn len(&self) -> usize {
        self.seen.len()
    }
}

/// Counts a request on a link while it lasts (see [`State::inflight`]).
pub(crate) struct Inflight {
    state: Arc<Mutex<State>>,
    link: LinkId,
}

impl Inflight {
    pub(crate) fn new(state: &Arc<Mutex<State>>, link: LinkId) -> Inflight {
        {
            let mut s = state.lock().unwrap();
            *s.inflight.entry(link).or_insert(0) += 1;
            s.touch_link(link);
        }
        Inflight { state: state.clone(), link }
    }
}

impl Drop for Inflight {
    fn drop(&mut self) {
        let mut s = self.state.lock().unwrap();
        // The end of a request (its answer arrived, or it was served) is traffic on the link too.
        if s.link_active.contains_key(&self.link) || s.inflight.contains_key(&self.link) {
            s.touch_link(self.link);
        }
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
    /// The least gap before the next try, whatever the failures say (a link that came up no better than the one it was to replace).
    hold: Duration,
}

/// After a move whose new link came up on an interface no better than the old one (a route that flapped back while the link was
/// made), the device's upgrades wait at least this long, so a flapping route cannot cost a link at every turn.
const NOT_BETTER_HOLD: Duration = Duration::from_secs(60);

/// The new link of a move was not on a better interface than the old: the old one was kept.
#[derive(Debug)]
struct NotBetter;
impl std::fmt::Display for NotBetter {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("the new link is not on a better interface")
    }
}
impl std::error::Error for NotBetter {}

/// The gap after a failed try before another: [`SWITCH_RETRY`] doubled for each failure in a row, to a minute, and never less than
/// the attempt's hold.
fn upgrade_gap(a: &Attempt) -> Duration {
    (SWITCH_RETRY * 2u32.saturating_pow(a.failures.min(4))).min(Duration::from_secs(60)).max(a.hold)
}

/// The gaps between the tries to make a lost link again, in seconds: the first is at once, then these, the last repeating. After
/// [`RELINK_TRIES`] tries the supervisor stops, so a device that is gone for good is not tried for ever; an announce or path response
/// from the device, an interface coming up, or another loss of its link starts the tries again ([`State::wake_gave_up`]).
const RELINK_GAPS: [u64; 4] = [5, 10, 20, 30];
const RELINK_TRIES: u32 = 8;
/// At least this long between two announces made because an interface was lost, on one interface; an entry point (a TCP link to an
/// rnsd) is announced on at most this often, as the entry monitor's own announces are.
const LOSS_ANNOUNCE_FLOOR: Duration = Duration::from_secs(5);
const ENTRY_ANNOUNCE_FLOOR: Duration = Duration::from_secs(30);
/// After a better interface comes, the paths of the devices still on a worse one are asked for after this ([`reask_pass`]) ...
const REASK_FIRST: Duration = Duration::from_secs(2);

/// Where a device's asks for a path on a better interface stand: when the next is due, and how many have been made since the
/// device's link was last on the best interface (or the better one came).
struct Reask {
    next_at: std::time::Instant,
    asks: u32,
}

/// ... and then again for as long as the link sits on a worse interface than one that is online: the first two follow after 10 s (a
/// lost response, or an rnsd that answered with the worse interface's announce, must not cost more than a gap), the next three after
/// 15 s, then 30 s and a minute at most. A failed move (a path response cached for a device that has gone, a link that did not verify)
/// stretches the gap the same way: `failures` is the number in a row. Never closer than 10 s, so a device is never asked often.
fn reask_gap(asks: u32, failures: u32) -> Duration {
    let by_asks = match asks {
        0..=2 => 10,
        3..=5 => 15,
        n => (15u64 << (n - 5).min(2)).min(60),
    };
    let by_failures = if failures == 0 { 0 } else { (15u64 << failures.min(2)).min(60) };
    Duration::from_secs(by_asks.max(by_failures))
}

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
/// The most a probe is given however slow the link measured: past it the 30 s the owner asks for cannot be kept anyway.
const PROBE_TIMEOUT_MAX: Duration = Duration::from_secs(30);

/// How long a probe is given: 5 s, or four times the link's measured round trip time when that is more, and 15 s on a Bluetooth link
/// that has requests on it (the hello waits behind the data on a slow link); 30 s at the most.
pub(crate) fn probe_timeout(rtt_ms: Option<u64>, busy_bluetooth: bool) -> Duration {
    let base = PROBE_TIMEOUT.max(Duration::from_millis(rtt_ms.unwrap_or(0).saturating_mul(4)));
    (if busy_bluetooth { base.max(PROBE_TIMEOUT_BUSY_BLUETOOTH) } else { base }).min(PROBE_TIMEOUT_MAX)
}
/// At least this long between two rounds of probing every link.
const PROBE_FLOOR: Duration = Duration::from_secs(2);
/// A live link with no sign of inbound traffic for this long is probed on its own (the transports notice a dead peer only after 20 to
/// 24 s: Wi-Fi's peer timeout is 22 s, TCP's user timeout 24 s, and a Bluetooth supervision timeout is about 20 s). Two probes in a
/// row without an answer are a loss: 8 s and two probe times is under the 30 s the owner asks for.
pub(crate) const IDLE_PROBE_AFTER: Duration = Duration::from_secs(8);
const IDLE_PROBE_MISSES: u32 = 2;

/// When a link last showed it was alive (a probe answered, traffic of its own, or bytes arriving on its own interface) and the round
/// trip time of its last answered probe: [`idle_probe_pass`].
struct Alive {
    at: std::time::Instant,
    rtt_ms: Option<u64>,
}
type AliveMap = Arc<Mutex<HashMap<LinkId, Alive>>>;

/// What recovering from a lost link does, shared by the supervisor and the probes it starts.
#[derive(Clone)]
struct Recovery {
    linker: Linker,
    me: DestinationHash,
    /// The `lxmf.delivery` destination, announced alongside `me`.
    lxmf: DestinationHash,
    schedule: Arc<Mutex<Schedule>>,
    schedule_generation: u64,
    /// When the node last announced because a link was lost, on each interface (the floor between two).
    last_announce: Arc<Mutex<HashMap<InterfaceId, std::time::Instant>>>,
}

impl Recovery {
    /// The node announces on each interface that is up, best last (the freshest announce a device hears is then on the best
    /// interface), but on one it did less than [`LOSS_ANNOUNCE_FLOOR`] ago (an entry point: [`ENTRY_ANNOUNCE_FLOOR`]) not. The 30 s gap
    /// of the entry monitor's own announce does not apply to the others.
    async fn announce_remaining(&self) {
        let online: Vec<InterfaceId> = self
            .linker
            .handle
            .interfaces()
            .iter()
            .filter(|i| matches!(i.connection, ConnectionState::Connected | ConnectionState::Degraded) && !is_supervisor(i.id))
            .map(|i| i.id)
            .collect();
        let mut ids: Vec<(u8, InterfaceId)> = {
            let now = std::time::Instant::now();
            let s = self.linker.state.lock().unwrap();
            let mut last = self.last_announce.lock().unwrap();
            let due: Vec<InterfaceId> = online
                .iter()
                .filter(|i| {
                    let entry = s.iface_entry.contains_key(*i) || matches!(i.kind(), Some(InterfaceKind::TcpClient | InterfaceKind::BackboneClient));
                    announce_due(last.get(*i).copied(), now, entry)
                })
                .copied()
                .collect();
            for i in &due {
                last.insert(*i, now);
            }
            due.into_iter().map(|i| (rank_of(&s, i), i)).collect()
        };
        ids.sort();
        for (_, id) in ids {
            let accepted = crate::announce_both(&self.linker.handle, self.me, self.lxmf, AnnounceTarget::Interface(id)).await;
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
        let (current, destination, handler, info, report) = {
            let mut s = self.linker.state.lock().unwrap();
            let current = s.link_to.get(&peer) == Some(&link);
            let info = if current { s.link_info.remove(&link) } else { None };
            let mut report = false;
            if current {
                s.forget_failed_link(&peer, link);
                s.heard.remove(&peer);
                s.heard_iface.remove(&peer);
                s.arm_relink(peer);
                report = s.report_closed(link);
            }
            (current, s.destination_of.get(&peer).copied(), s.handler.clone(), info, report)
        };
        let _ = self.linker.handle.close_link(link);
        if !current {
            return;
        }
        if let Some(h) = handler {
            if let Some(device) = PublicKey::from_bytes(&peer).ok().filter(|_| report) {
                h.link_closed(device, "timeout: closed on this device (it did not answer a check)", info.map(|(t, _)| t.elapsed().as_secs()), info.and_then(|(_, r)| r));
            }
            h.links_lost();
        }
        self.announce_remaining().await;
        self.find_paths(destination.map(|d| (peer, d)).into_iter().collect());
    }
}

pub(crate) async fn run(linker: Linker, me: DestinationHash, lxmf: DestinationHash, schedule: Arc<Mutex<Schedule>>, schedule_generation: u64) {
    let mut tick = tokio::time::interval(SUP_POLL);
    // The devices a move is being made for now, and how the last tries went.
    let working: Arc<Mutex<HashMap<[u8; 32], Attempt>>> = Arc::default();
    let busy: Arc<Mutex<HashSet<[u8; 32]>>> = Arc::default();
    let probing: Arc<Mutex<HashSet<[u8; 32]>>> = Arc::default();
    let wake = linker.state.lock().unwrap().sup_wake.clone();
    let recovery = Recovery { linker: linker.clone(), me, lxmf, schedule: schedule.clone(), schedule_generation, last_announce: Arc::default() };
    let alive: AliveMap = Arc::default();
    let mut rx_seen: HashMap<InterfaceId, u64> = HashMap::new();
    // The interfaces that were online when last looked at, each with the epoch of its attachment (an entry point that reconnected
    // between two looks is the same id on a new socket: the links on the old one are lost).
    let mut before: Option<HashSet<(InterfaceId, u64)>> = None;
    // When the asks for a better interface's path start for the devices not yet asking (a better interface just came), and where each
    // device's asks stand.
    let mut reask_start = std::time::Instant::now();
    let mut reasks: HashMap<[u8; 32], Reask> = HashMap::new();
    let mut probe_wanted = false;
    let mut last_probe: Option<std::time::Instant> = None;
    loop {
        tokio::select! { _ = tick.tick() => {}, _ = wake.notified() => {} }
        if !schedule.lock().unwrap().is_node(schedule_generation) {
            break;
        }
        let inventory = linker.handle.interface_inventory();
        let online: HashSet<(InterfaceId, u64)> = inventory
            .iter()
            .filter(|i| matches!(i.snapshot.connection, ConnectionState::Connected | ConnectionState::Degraded))
            .map(|i| (i.snapshot.id, i.attachment_epoch))
            .collect();
        let present: HashSet<InterfaceId> = inventory.iter().map(|i| i.snapshot.id).collect();
        // The interfaces that took in bytes since the last look.
        let rx_moved: HashSet<InterfaceId> = inventory
            .iter()
            .filter(|i| rx_seen.insert(i.snapshot.id, i.snapshot.rx_bytes).is_some_and(|before| before != i.snapshot.rx_bytes))
            .map(|i| i.snapshot.id)
            .collect();
        rx_seen.retain(|id, _| present.contains(id));
        // Entry interfaces the entry monitor found lost that this loop never saw online are lost interfaces all the same.
        let unseen = std::mem::take(&mut linker.state.lock().unwrap().lost_unseen);
        if !unseen.is_empty() {
            interface_lost(&recovery, &unseen, &present).await;
            probe_wanted = true;
        }
        if let Some(was) = &before {
            let lost: Vec<(InterfaceId, u64)> = was.difference(&online).copied().collect();
            if !lost.is_empty() {
                interface_lost(&recovery, &lost, &present).await;
            }
            let came = online.difference(was).any(|(i, _)| !is_supervisor(*i));
            if came {
                reask_start = std::time::Instant::now() + REASK_FIRST;
                reasks.clear();
                // A device whose tries ran out may be reachable over what came.
                linker.state.lock().unwrap().wake_gave_up(None);
            }
            // Any change of the interfaces: the links that are left are checked.
            probe_wanted |= !lost.is_empty() || came;
        }
        before = Some(online);
        // A change of the network reported by the app ([`RnsNode::network_changed`]).
        probe_wanted |= std::mem::take(&mut linker.state.lock().unwrap().probe_links);
        let now = std::time::Instant::now();
        if probe_wanted && last_probe.is_none_or(|t| now.duration_since(t) >= PROBE_FLOOR) {
            probe_wanted = false;
            last_probe = Some(now);
            probe_links(&recovery, &probing, &alive);
        }
        idle_probe_pass(&recovery, &probing, &alive, &rx_moved);
        relink_pass(&linker);
        reask_pass(&linker, &working, &mut reasks, reask_start);
        upgrade_pass(&linker, &working, &busy).await;
    }
}

/// Every link a device has is checked with the signed hello, each in its own task; a link that does not answer is lost
/// ([`Recovery::link_failed`]). Prns's keepalives are left as they are (they are long, to spare the battery); this is for a change
/// of the network, when a link may have died without anything saying so.
fn probe_links(recovery: &Recovery, probing: &Arc<Mutex<HashSet<[u8; 32]>>>, alive: &AliveMap) {
    let links = {
        let s = recovery.linker.state.lock().unwrap();
        let seen = alive.lock().unwrap();
        probe_targets(&s, &seen, |_| true)
    };
    spawn_probes(recovery, probing, alive, links, 1);
}

/// Each link with its peer and the time its probe is given ([`probe_timeout`]: from the link's measured round trip time, longer on a
/// Bluetooth link that has requests on it). Only the links `pick` takes.
fn probe_targets(s: &State, alive: &HashMap<LinkId, Alive>, pick: impl Fn(&LinkId) -> bool) -> Vec<([u8; 32], LinkId, Duration)> {
    s.link_to
        .iter()
        .filter(|(_, link)| pick(link))
        .map(|(peer, link)| {
            let busy_bluetooth = s.link_iface.get(link).is_some_and(|i| rank_of(s, *i) <= 1) && s.inflight.get(link).is_some_and(|n| *n > 0);
            let rtt = alive.get(link).and_then(|a| a.rtt_ms).or_else(|| s.link_info.get(link).and_then(|(_, r)| *r));
            (*peer, *link, probe_timeout(rtt, busy_bluetooth))
        })
        .collect()
}

/// Each link with no sign of life for [`IDLE_PROBE_AFTER`] is probed (kept per link, one small hello): the transports find a dead peer
/// only after 20 to 24 s, which is most of the 30 s the owner asks for, and Prns's keepalives are minutes apart. A sign of life is a
/// probe answered; a request sent or answered on the link, one arriving on it, or a notice (the link's own traffic, noted in
/// [`State::link_active`]: Prns keeps no counters per link, so this is what Cache can see of one); or bytes arriving on a Wi-Fi or
/// Bluetooth peer's own interface, which is the device itself (a shared interface, a TCP link to an rnsd, says nothing of this one).
/// A link with a request on it, one it sent or one it is serving, is never probed: the transfer is the proof, and its own timeout
/// finds a dead link. Two probes in a row without an answer are a loss ([`Recovery::link_failed`]).
fn idle_probe_pass(recovery: &Recovery, probing: &Arc<Mutex<HashSet<[u8; 32]>>>, alive: &AliveMap, rx_moved: &HashSet<InterfaceId>) {
    let now = std::time::Instant::now();
    let links = {
        let s = recovery.linker.state.lock().unwrap();
        let mut seen = alive.lock().unwrap();
        seen.retain(|link, _| s.link_to.values().any(|l| l == link));
        for link in s.link_to.values() {
            let entry = seen.entry(*link).or_insert(Alive { at: now, rtt_ms: None });
            if let Some(t) = s.link_active.get(link).filter(|t| **t > entry.at) {
                entry.at = *t;
            }
            let busy = s.inflight.get(link).is_some_and(|n| *n > 0);
            if busy || s.link_iface.get(link).is_some_and(|i| rx_moved.contains(i) && is_direct_peer(*i)) {
                entry.at = now;
            }
        }
        probe_targets(&s, &seen, |link| seen.get(link).is_some_and(|a| now.duration_since(a.at) >= IDLE_PROBE_AFTER))
    };
    spawn_probes(recovery, probing, alive, links, IDLE_PROBE_MISSES);
}

/// An interface whose far end is the one device it was made for.
fn is_direct_peer(id: InterfaceId) -> bool {
    matches!(id.kind(), Some(InterfaceKind::WifiPeer | InterfaceKind::BluetoothPeer))
}

/// Probes each link in its own task, up to `attempts` times in a row; a link that never answers is lost.
fn spawn_probes(recovery: &Recovery, probing: &Arc<Mutex<HashSet<[u8; 32]>>>, alive: &AliveMap, links: Vec<([u8; 32], LinkId, Duration)>, attempts: u32) {
    for (peer, link, timeout) in links {
        if !probing.lock().unwrap().insert(peer) {
            continue;
        }
        let (recovery, probing, alive) = (recovery.clone(), probing.clone(), alive.clone());
        tokio::spawn(async move {
            let context = recovery.linker.setup_context(Arc::new(()));
            let mut answered = false;
            let mut rtt = None;
            for _ in 0..attempts {
                #[cfg(feature = "test-hooks")]
                {
                    recovery.linker.state.lock().unwrap().probes_sent += 1;
                }
                // A device that answers "not linked" is there; only a link that does not answer is lost.
                answered = match context.hello(link, timeout).await {
                    Ok(r) => {
                        rtt = Some(r);
                        true
                    }
                    Err(e) => is_not_linked(&e),
                };
                if answered {
                    break;
                }
            }
            if answered {
                let mut seen = alive.lock().unwrap();
                let entry = seen.entry(link).or_insert(Alive { at: std::time::Instant::now(), rtt_ms: None });
                entry.at = std::time::Instant::now();
                entry.rtt_ms = rtt.or(entry.rtt_ms);
            } else {
                recovery.link_failed(peer, link).await;
            }
            probing.lock().unwrap().remove(&peer);
        });
    }
}

/// Whether a link that came up on `iface` (on the attachment of epoch `link_epoch`, when that is known) is on one of the `lost`
/// attachments. An interface that reconnected keeps its id but not its epoch: a link on the old epoch is on a dead socket, one made
/// on the new epoch is not. A link whose epoch is not known counts as lost when its interface did; a lost entry with no epoch
/// stands for the interface whatever its epoch.
fn link_is_lost(link_epoch: Option<u64>, iface: InterfaceId, lost: &[(InterfaceId, Option<u64>)]) -> bool {
    lost.iter().any(|(id, epoch)| *id == iface && epoch.is_none_or(|e| link_epoch.is_none_or(|le| le == e)))
}

/// Whether the node may announce on an interface now: it did not do so within the floor (an entry point's is longer).
fn announce_due(last: Option<std::time::Instant>, now: std::time::Instant, entry: bool) -> bool {
    let floor = if entry { ENTRY_ANNOUNCE_FLOOR } else { LOSS_ANNOUNCE_FLOOR };
    last.is_none_or(|t| now.duration_since(t) >= floor)
}

/// Closes the links on `lost` (an interface, and the epoch of the attachment that went; `None` any epoch) at once, and forgets what
/// was heard only through them (so the next link makes a path request, and Prns's routes through a departed Wi-Fi or Bluetooth
/// peer, which it would keep warm for five minutes, are dropped). Each affected device is told as closed (once, however many ways
/// there are to learn of a closure) and is made a link again by [`relink_pass`]. Returns the affected devices, with their stored
/// destinations. Used by the supervisor's look and by [`RnsNode::detach_ip`], which must not wait for the next look.
pub(crate) fn drop_links_on(linker: &Linker, lost: &[(InterfaceId, Option<u64>)], reason: &str) -> HashMap<[u8; 32], DestinationHash> {
    let (closing, affected, handler, ended) = {
        let mut guard = linker.state.lock().unwrap();
        let s = &mut *guard;
        let on_lost: Vec<LinkId> = s
            .link_iface
            .iter()
            .filter(|(link, i)| link_is_lost(s.link_epoch.get(*link).copied(), **i, lost))
            .map(|(l, _)| *l)
            .collect();
        let mut affected: HashMap<[u8; 32], DestinationHash> = HashMap::new();
        let mut ended: Vec<([u8; 32], LinkId, Option<LinkInfo>)> = Vec::new();
        for link in &on_lost {
            let peer = s.link_to.iter().find(|(_, l)| *l == link).map(|(p, _)| *p);
            if let Some(peer) = peer {
                s.forget_failed_link(&peer, *link);
                ended.push((peer, *link, s.link_info.remove(link)));
                s.arm_relink(peer);
                affected.extend(s.destination_of.get(&peer).map(|d| (peer, *d)));
            }
        }
        let unheard: Vec<[u8; 32]> = s.heard_iface.iter().filter(|(_, i)| lost.iter().any(|(id, _)| id == *i)).map(|(p, _)| *p).collect();
        for peer in unheard {
            s.heard.remove(&peer);
            s.heard_iface.remove(&peer);
            affected.extend(s.destination_of.get(&peer).map(|d| (peer, *d)));
        }
        for (id, _) in lost {
            prns_core::routing::links::establish::via::forget_interface(s.scope, *id);
        }
        // One closure is reported once: those already reported (a probe, an earlier look) are not again.
        ended.retain(|(_, link, _)| s.report_closed(*link));
        (on_lost, affected, s.handler.clone(), ended)
    };
    let hit = !closing.is_empty() || !affected.is_empty();
    for link in closing {
        let _ = linker.handle.close_link(link);
    }
    if let Some(h) = handler.filter(|_| hit) {
        // The links a device was using are told as closed (the node's own close event no longer finds them under the device).
        for (peer, _, info) in ended {
            if let Ok(peer) = PublicKey::from_bytes(&peer) {
                h.link_closed(peer, reason, info.map(|(t, _)| t.elapsed().as_secs()), info.and_then(|(_, r)| r));
            }
        }
        h.links_lost();
    }
    affected
}

/// Interfaces went away: within a tick the links on them are closed ([`drop_links_on`]), the interfaces that are gone for good are
/// forgotten, the node announces on the interfaces left, and the affected devices are asked for a path.
async fn interface_lost(recovery: &Recovery, lost: &[(InterfaceId, u64)], present: &HashSet<InterfaceId>) {
    let linker = &recovery.linker;
    let epochs: Vec<(InterfaceId, Option<u64>)> = lost.iter().map(|(i, e)| (*i, Some(*e))).collect();
    {
        let s = linker.state.lock().unwrap();
        let labels: Vec<String> = lost.iter().map(|(i, _)| iface_label(&s, *i)).collect();
        let (links, handler) = (s.link_iface.iter().filter(|(l, i)| link_is_lost(s.link_epoch.get(*l).copied(), **i, &epochs)).count(), s.handler.clone());
        drop(s);
        link_event(&handler, None, "interface lost", &format!("{}, {links} link(s) on it closed", labels.join(", ")));
    }
    let affected = drop_links_on(linker, &epochs, "closed on this device (its interface went away)");
    let forget: Vec<InterfaceId> = {
        let s = linker.state.lock().unwrap();
        lost.iter()
            .map(|(i, _)| *i)
            .filter(|i| {
                !present.contains(i)
                    && !s.iface_entry.contains_key(i)
                    && matches!(i.kind(), Some(InterfaceKind::WifiPeer | InterfaceKind::BluetoothPeer | InterfaceKind::TcpServerPeer))
            })
            .collect()
    };
    for id in forget {
        linker.handle.forget_interface(id);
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
            let (tries, handler) = {
                let s = linker.state.lock().unwrap();
                (s.relink.get(&peer).map_or(0, |r| r.tries) + 1, s.handler.clone())
            };
            link_event(&handler, Some(&peer), "relink to", &format!("attempt {tries}"));
            let outcome = match PublicKey::from_bytes(&peer) {
                Ok(key) => linker.link_to(&key, Duration::from_secs(10)).await.map_err(|e| e.to_string()),
                Err(_) => Err("not a device key".to_string()),
            };
            let made = outcome.is_ok();
            {
                let s = linker.state.lock().unwrap();
                let tail = match &outcome {
                    Ok(link) => format!("made on {}", s.link_iface.get(link).map_or("an unknown interface".to_string(), |i| iface_label(&s, *i))),
                    Err(e) => format!("failed ({e})"),
                };
                drop(s);
                link_event(&handler, Some(&peer), "relink to", &tail);
            }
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
                    // Not for ever: an announce, a path response or an interface coming up starts the tries again.
                    s.relink.remove(&peer);
                    s.gave_up.insert(peer);
                }
            }
        });
    }
}

/// A device whose link is on a worse interface than one that is online is asked for its path again, and again for as long as that
/// stays so ([`reask_gap`]), so that an answer heard on the better interface (a path response from an rnsd, or from a nearer node)
/// can move the route, and the link, there. One response landing in one short window is not relied on: an rnsd may answer with the
/// worse interface's announce, a response may be lost, and the announces nearby devices make every few seconds keep the route on the
/// worse interface. A device already heard on a better interface within [`HEARD_FRESH`] is not asked (the move is on its way).
/// Devices already on the best interface are not asked. The asks are the node's ordinary path request ([`find_path`]), which is one
/// request per device at a time.
fn reask_pass(linker: &Linker, working: &Arc<Mutex<HashMap<[u8; 32], Attempt>>>, reasks: &mut HashMap<[u8; 32], Reask>, start: std::time::Instant) {
    let now = std::time::Instant::now();
    let candidates: Vec<([u8; 32], DestinationHash, bool)> = {
        let s = linker.state.lock().unwrap();
        let online: HashSet<InterfaceId> = linker
            .handle
            .interfaces()
            .iter()
            .filter(|i| matches!(i.connection, ConnectionState::Connected | ConnectionState::Degraded) && !is_supervisor(i.id))
            .map(|i| i.id)
            .collect();
        let best = online.iter().map(|i| rank_of(&s, *i)).max();
        #[cfg(feature = "test-hooks")]
        let lost = s.lose_responses_until.is_some_and(|n| s.supervisor_asks <= n);
        #[cfg(not(feature = "test-hooks"))]
        let lost = false;
        s.link_to
            .iter()
            .filter_map(|(peer, link)| {
                let rank = rank_of(&s, *s.link_iface.get(link)?);
                if Some(rank) >= best {
                    return None;
                }
                let destination = *s.destination_of.get(peer)?;
                let heard_better = !lost
                    && prns_core::routing::links::establish::via::heard_on(s.scope, &destination)
                    .iter()
                    .any(|h| h.at.elapsed() <= HEARD_FRESH && online.contains(&h.interface) && rank_of(&s, h.interface) > rank);
                Some((*peer, destination, heard_better))
            })
            .collect()
    };
    reasks.retain(|peer, _| candidates.iter().any(|(p, _, _)| p == peer));
    for (peer, destination, heard_better) in candidates {
        let r = reasks.entry(peer).or_insert(Reask { next_at: start.max(now), asks: 0 });
        if heard_better || r.next_at > now {
            continue;
        }
        let failures = working.lock().unwrap().get(&peer).map_or(0, |a| a.failures);
        r.asks += 1;
        r.next_at = now + reask_gap(r.asks, failures);
        #[cfg(feature = "test-hooks")]
        {
            let mut s = linker.state.lock().unwrap();
            s.supervisor_asks += 1;
        }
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
        if working.lock().unwrap().get(&peer).is_some_and(|a| now.duration_since(a.at) < upgrade_gap(a)) {
            continue;
        }
        let Some(route) = linker.handle.route(destination).await else { continue };
        let Some((target, armed)) = better_interface(linker, &online, route.interface, destination, rank) else {
            working.lock().unwrap().remove(&peer);
            continue;
        };
        let Ok(peer_key) = PublicKey::from_bytes(&peer) else { continue };
        {
            let s = linker.state.lock().unwrap();
            let from = s.link_iface.get(&link).map_or("an unknown interface".to_string(), |i| iface_label(&s, *i));
            let how = if armed { "named to the link request, route overridden" } else { "by the route" };
            let tail = format!("trying {from} -> {}, {how}", iface_label(&s, target));
            let handler = s.handler.clone();
            drop(s);
            link_event(&handler, Some(&peer), "move up to", &tail);
        }
        busy.lock().unwrap().insert(peer);
        let (linker, working, busy) = (linker.clone(), working.clone(), busy.clone());
        tokio::spawn(async move {
            let result = move_up(&linker, &peer_key, destination, link, rank, armed.then_some(target)).await;
            let mut w = working.lock().unwrap();
            match result {
                Ok(()) => {
                    w.remove(peer_key.as_bytes());
                }
                Err(e) => {
                    let handler = linker.state.lock().unwrap().handler.clone();
                    let tail = if e.is::<NotBetter>() {
                        "not better, staying on the current link (the new link came up on an interface no better than the old one)".to_string()
                    } else {
                        format!("failed ({e})")
                    };
                    link_event(&handler, Some(peer_key.as_bytes()), "move up to", &tail);
                    let failures = w.get(peer_key.as_bytes()).map_or(0, |a| a.failures) + 1;
                    let hold = if e.is::<NotBetter>() { NOT_BETTER_HOLD } else { Duration::ZERO };
                    w.insert(*peer_key.as_bytes(), Attempt { at: std::time::Instant::now(), failures, hold });
                }
            }
            busy.lock().unwrap().remove(peer_key.as_bytes());
        });
    }
}

/// How recently a device must have been heard on an interface for a link to be made over it. Longer than the gap between the asks
/// for its path ([`reask_gap`], 10 to 15 s at first), so that an answer is still good at the next look and through a move's own
/// backoff, and short of the minute a failed move waits: a path response an rnsd cached for a device that has gone is therefore
/// acted on at most once in a long while ([`upgrade_gap`]), and never twice from one response.
pub(crate) const HEARD_FRESH: Duration = Duration::from_secs(45);

/// The best interface a device's link could move to, and whether the route has to be overridden to use it (`true`: the link request
/// is sent out on that interface with Prns's `establish_via`, because the route leaves by another). Candidates are online interfaces
/// ranked above the link's own: the route's, and any a verified announce from the device (or its path response) came in on within
/// [`HEARD_FRESH`], even when that announce did not become the route (the freshest announce decides the route, and may be one that
/// came in on a worse interface). The route's own interface wins a tie of rank, as it needs no override.
fn better_interface(linker: &Linker, online: &HashSet<InterfaceId>, route_interface: InterfaceId, destination: DestinationHash, rank: u8) -> Option<(InterfaceId, bool)> {
    let s = linker.state.lock().unwrap();
    let mut best: Option<(u8, InterfaceId, bool)> = None;
    #[cfg(feature = "test-hooks")]
    let lost = s.lose_responses_until.is_some_and(|n| s.supervisor_asks <= n);
    #[cfg(not(feature = "test-hooks"))]
    let lost = false;
    let route_rank = rank_of(&s, route_interface);
    if !lost && online.contains(&route_interface) && route_rank > rank {
        best = Some((route_rank, route_interface, false));
    }
    for heard in prns_core::routing::links::establish::via::heard_on(s.scope, &destination) {
        if lost || heard.at.elapsed() > HEARD_FRESH || !online.contains(&heard.interface) || heard.interface == route_interface {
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
    // With `via` the link request goes out on that interface whatever the route is (Prns cache patch, `establish_via`). The arming
    // has a token and is disarmed by it alone, so a later move's arming is never taken away by this one ending.
    // One link request per destination at a time ([`State::establish_lock`]): an ordinary attempt (a relink, a request's link) clears the
    // arming and sends its own request under the same lock, so it can neither take this arming nor have its request sent out on the
    // interface named here, and this request is never one that was cleared in between.
    let (scope, establish_lock) = {
        let mut s = linker.state.lock().unwrap();
        (s.scope, s.establish_lock(&destination))
    };
    let (token, established) = {
        let _one_at_a_time = tokio::time::timeout(Duration::from_secs(10), establish_lock.lock())
            .await
            .map_err(|_| anyhow!("another link to the device was being made for 10 s"))?;
        let token = via.map(|interface| prns_core::routing::links::establish::via::establish_via(scope, &destination, interface));
        let established = tokio::time::timeout(Duration::from_secs(10), linker.handle.establish_link_with_rtt(destination)).await;
        if let Some(token) = token {
            prns_core::routing::links::establish::via::cancel_via(scope, &destination, token);
        }
        (token, established)
    };
    #[cfg(not(feature = "test-hooks"))]
    let _ = token;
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
    let epoch = epoch_of(&linker.handle, established.attached_interface);
    let via = {
        let mut s = linker.state.lock().unwrap();
        if rank_of(&s, established.attached_interface) <= old_rank {
            // The route moved back to a worse interface while the link was made: keep the old link.
            return Err(anyhow::Error::new(NotBetter));
        }
        let via = via_interface(&s, established.attached_interface);
        s.link_via.insert(new, via.clone());
        s.link_iface.insert(new, established.attached_interface);
        if let Some(epoch) = epoch {
            s.link_epoch.insert(new, epoch);
        }
        via
    };
    let context = linker.setup_context(Arc::new(()));
    linker.handle.identify(new, linker.my_identity).await.map_err(|e| anyhow!("could not identify on the new link: {e:?}"))?;
    let rtt = context.hello(new, Duration::from_secs(5)).await?;
    // The new link's own interface (the route may leave by another).
    let first_hop = linker.handle.interface_timing_inventory().into_iter().find(|i| i.id == established.attached_interface).map(|i| i.bitrate.get());
    let first_hop_bluetooth = Some(established.attached_interface.kind() == Some(InterfaceKind::BluetoothPeer));
    let moved_text;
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
        // The move is the route Cache follows now: later announces on a worse interface do not take it back.
        s.heard_iface.insert(*peer.as_bytes(), established.attached_interface);
        s.heard_at.insert(*peer.as_bytes(), std::time::Instant::now());
        let (from_label, to_label) = (s.link_iface.get(&old).map_or("an unknown interface".to_string(), |i| iface_label(&s, *i)), iface_label(&s, established.attached_interface));
        moved_text = format!("moved from {from_label} to {to_label}, rtt {rtt} ms");
        #[cfg(feature = "test-hooks")]
        {
            s.switches += 1;
            s.via_moves += u64::from(token.is_some());
        }
        owned.committed = true;
        (note_route(&mut s, *peer.as_bytes(), &via), s.handler.clone())
    };
    link_event(&handler, Some(peer.as_bytes()), "move up to", &moved_text);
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

#[cfg(test)]
mod tests {
    use super::*;

    fn iface(kind: InterfaceKind, tag: &str) -> InterfaceId {
        InterfaceId::from_channel_tag(kind, tag.as_bytes())
    }

    /// An entry point that reconnected between two looks is the same id on a new attachment: the old attachment counts as lost, and
    /// the links on it with it, but not a link made on the new one.
    #[test]
    fn a_tcp_entry_that_reconnects_between_ticks_is_lost_for_links_on_the_old_socket() {
        let tcp = iface(InterfaceKind::TcpClient, "sup-e6");
        let was: HashSet<(InterfaceId, u64)> = HashSet::from([(tcp, 1)]);
        let now: HashSet<(InterfaceId, u64)> = HashSet::from([(tcp, 2)]);
        // The set the supervisor keeps sees the old attachment go even though the id is online throughout.
        let lost: Vec<(InterfaceId, u64)> = was.difference(&now).copied().collect();
        assert_eq!(lost, vec![(tcp, 1)]);
        assert!(now.iter().all(|(i, _)| *i == tcp), "the id itself never left");
        let lost: Vec<(InterfaceId, Option<u64>)> = lost.into_iter().map(|(i, e)| (i, Some(e))).collect();
        assert!(link_is_lost(Some(1), tcp, &lost), "a link on the old socket is lost");
        assert!(!link_is_lost(Some(2), tcp, &lost), "a link on the new socket is not");
        assert!(link_is_lost(None, tcp, &lost), "a link of unknown epoch on that interface is");
        assert!(!link_is_lost(Some(1), iface(InterfaceKind::TcpClient, "other"), &lost), "another interface is not");
        assert!(link_is_lost(Some(7), tcp, &[(tcp, None)]), "no epoch named: any link on the interface");
    }

    /// One closure is reported once, whichever of the ways to learn of it comes first.
    #[test]
    fn a_closure_is_reported_once() {
        let mut s = State::default();
        let link = LinkId::new([4; 16]);
        assert!(s.report_closed(link));
        assert!(!s.report_closed(link), "a second report of the same link is not made");
        assert!(s.closed_reported.remove(&link), "the node's own close event consumes the mark");
        assert!(s.report_closed(link));
        // The record stays bounded.
        for i in 0..2000u32 {
            let mut b = [0u8; 16];
            b[..4].copy_from_slice(&i.to_le_bytes());
            s.report_closed(LinkId::new(b));
        }
        assert!(s.closed_reported.len() <= 1100);
    }

    fn link_n(i: u32) -> LinkId {
        let mut b = [0u8; 16];
        b[..4].copy_from_slice(&i.to_le_bytes());
        LinkId::new(b)
    }

    /// The record of reported closures drops its oldest one when full, never everything at once: a closure reported a moment ago is
    /// not reported again because 1024 others came after some older one.
    #[test]
    fn the_record_of_reported_closures_forgets_only_the_oldest() {
        let mut s = State::default();
        for i in 0..1500u32 {
            assert!(s.report_closed(link_n(i)));
        }
        assert_eq!(s.closed_reported.len(), CLOSED_KEEP);
        // The newest 1024 are still known: reporting them again is refused (it would have been allowed after a wholesale clear).
        for i in (1500 - CLOSED_KEEP as u32)..1500 {
            assert!(!s.report_closed(link_n(i)), "link {i} was reported again");
        }
        // The oldest were forgotten one by one.
        assert!(s.report_closed(link_n(0)));
        assert_eq!(s.closed_reported.len(), CLOSED_KEEP);
        // The node's own close event takes a mark off.
        assert!(s.closed_reported.remove(&link_n(1499)));
        assert!(!s.closed_reported.remove(&link_n(1499)));
        assert!(s.report_closed(link_n(1499)));
    }

    /// A link closed by the supervisor (a probe that failed, an interface lost) drops its attachment epoch with it, and the node's own
    /// close event drops the rest, so neither grows with the links made over a long run.
    #[test]
    fn a_closed_link_leaves_no_epoch_or_activity_behind() {
        let mut s = State::default();
        let (peer, a, b) = ([1u8; 32], link_n(1), link_n(2));
        s.link_to.insert(peer, a);
        s.link_epoch.insert(a, 3);
        s.link_epoch.insert(b, 4);
        s.touch_link(a);
        s.touch_link(b);
        s.forget_failed_link(&peer, a);
        assert!(!s.link_epoch.contains_key(&a), "the failed link's epoch is gone");
        s.forget_closed_link(a);
        s.forget_closed_link(b);
        assert!(s.link_epoch.is_empty() && s.link_active.is_empty());
        // Many links over a long run: nothing accumulates once each has closed.
        for i in 0..5000u32 {
            let l = link_n(i);
            s.link_epoch.insert(l, 1);
            s.touch_link(l);
            s.forget_closed_link(l);
        }
        assert!(s.link_epoch.is_empty() && s.link_active.is_empty());
    }

    /// A probe is given 5 s, or four times the measured round trip time when that is more, 15 s on a Bluetooth link with a request on
    /// it, and 30 s at the most.
    #[test]
    fn a_probe_is_given_four_round_trips_and_at_least_five_seconds() {
        assert_eq!(probe_timeout(None, false), Duration::from_secs(5));
        assert_eq!(probe_timeout(Some(40), false), Duration::from_secs(5));
        assert_eq!(probe_timeout(Some(1250), false), Duration::from_secs(5));
        assert_eq!(probe_timeout(Some(2000), false), Duration::from_secs(8));
        assert_eq!(probe_timeout(Some(2000), true), Duration::from_secs(15));
        assert_eq!(probe_timeout(Some(5000), true), Duration::from_secs(20));
        assert_eq!(probe_timeout(Some(60_000), false), Duration::from_secs(30));
    }

    /// The asks for a better interface's path: none closer than 10 s, the first two gaps 10 s (a lost response costs a gap), then
    /// 15 s, then backing off to a minute and no further; failed moves stretch it the same way.
    #[test]
    fn the_asks_for_a_better_path_are_10_to_15_s_apart_and_back_off_to_a_minute() {
        let gaps: Vec<u64> = (1..=10).map(|n| reask_gap(n, 0).as_secs()).collect();
        assert_eq!(gaps, vec![10, 10, 15, 15, 15, 30, 60, 60, 60, 60]);
        assert!((0..40).all(|n| (10..=60).contains(&reask_gap(n, 0).as_secs())));
        assert_eq!(reask_gap(1, 1).as_secs(), 30, "one failed move: 30 s");
        assert_eq!(reask_gap(1, 2).as_secs(), 60);
        assert_eq!(reask_gap(1, 9).as_secs(), 60, "a minute at most");
        // Longer than the gap: an answer is still good at the next look.
        assert!(HEARD_FRESH > Duration::from_secs(15) * 2, "HEARD_FRESH covers two ask gaps");
        assert!(HEARD_FRESH < Duration::from_secs(60), "and is short of the minute a failed move waits");
    }

    /// A move whose new link came up no better than the old one holds that device's upgrades for at least a minute; an ordinary
    /// failure backs off 10 s, 20 s, 40 s and a minute.
    #[test]
    fn a_new_link_no_better_than_the_old_holds_the_devices_upgrades_for_a_minute() {
        let at = std::time::Instant::now();
        let plain = |failures| Attempt { at, failures, hold: Duration::ZERO };
        let secs: Vec<u64> = (1..=6).map(|f| upgrade_gap(&plain(f)).as_secs()).collect();
        assert_eq!(secs, vec![10, 20, 40, 60, 60, 60]);
        let flapped = Attempt { at, failures: 1, hold: NOT_BETTER_HOLD };
        assert!(upgrade_gap(&flapped) >= Duration::from_secs(60), "a flap holds the upgrades for a minute");
        assert!(NOT_BETTER_HOLD >= Duration::from_secs(60));
        // The error that carries it is told apart from any other.
        let e = anyhow::Error::new(NotBetter);
        assert!(e.is::<NotBetter>() && !anyhow!("no link").is::<NotBetter>());
    }

    /// One link request per destination at a time: an arming a move made is never cleared by an ordinary attempt between its arming
    /// and its request. The two sides below are the two critical sections as the node runs them (the move arms, then sends; the
    /// ordinary attempt clears, then sends), each under the destination's lock, 300 times over on several threads.
    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn an_arming_is_only_ever_seen_by_the_attempt_that_made_it() {
        use prns_core::routing::links::establish::via;
        let scope = 90_001;
        let destination = DestinationHash::new([7; 16]);
        let other = DestinationHash::new([8; 16]);
        let better = iface(InterfaceKind::TcpClient, "armed-for");
        let state = Arc::new(Mutex::new(State::default()));
        let lock = state.lock().unwrap().establish_lock(&destination);
        assert!(Arc::ptr_eq(&lock, &state.lock().unwrap().establish_lock(&destination)), "one lock per destination");
        assert!(!Arc::ptr_eq(&lock, &state.lock().unwrap().establish_lock(&other)), "another destination has its own");
        let crossed = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let mut tasks = Vec::new();
        for _ in 0..300 {
            let (state_a, crossed) = (state.clone(), crossed.clone());
            tasks.push(tokio::spawn(async move {
                let lock = state_a.lock().unwrap().establish_lock(&destination);
                let _one = lock.lock().await;
                let token = via::establish_via(scope, &destination, better);
                tokio::task::yield_now().await;
                tokio::time::sleep(Duration::from_micros(200)).await;
                // The arming must still be there when the request is sent.
                if !via::cancel_via(scope, &destination, token) {
                    crossed.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                }
            }));
            let state = state.clone();
            tasks.push(tokio::spawn(async move {
                let lock = state.lock().unwrap().establish_lock(&destination);
                let _one = lock.lock().await;
                via::cancel_all_via(scope, &destination);
                tokio::task::yield_now().await;
            }));
        }
        for t in tasks {
            t.await.unwrap();
        }
        assert_eq!(crossed.load(std::sync::atomic::Ordering::SeqCst), 0, "no attempt cleared another's arming");
        via::clear_node(scope);
    }

    /// After the tries ran out, an announce (or path response) or an interface coming up starts them again; a device that is
    /// linked, or no longer a device, is not.
    #[test]
    fn a_device_whose_tries_ran_out_starts_again_on_an_announce_or_an_interface() {
        let mut s = State::default();
        let (a, b, c) = ([1u8; 32], [2u8; 32], [3u8; 32]);
        s.peers = HashSet::from([a, b]);
        s.gave_up = HashSet::from([a, b, c]);
        s.link_to.insert(b, LinkId::new([9; 16]));
        s.wake_gave_up(Some(&a));
        assert!(s.relink.contains_key(&a), "an announce from the device re-arms it");
        assert!(!s.relink.contains_key(&b) && s.gave_up.contains(&b), "another device's announce does not");
        s.wake_gave_up(None);
        assert!(!s.relink.contains_key(&b), "a device that is linked again needs nothing");
        assert!(!s.relink.contains_key(&c), "nor one that is not a linked device any more");
        assert!(s.gave_up.is_empty());
    }

    /// The first announce on an interface after a loss is made at once; another comes after 5 s, or 30 s on an entry point.
    #[test]
    fn announces_on_an_entry_point_are_30_s_apart_and_5_s_elsewhere() {
        let now = std::time::Instant::now();
        let at = |s: u64| now + Duration::from_secs(s);
        assert!(announce_due(None, now, true) && announce_due(None, now, false));
        assert!(!announce_due(Some(now), at(4), false));
        assert!(announce_due(Some(now), at(5), false));
        assert!(!announce_due(Some(now), at(29), true));
        assert!(announce_due(Some(now), at(30), true));
    }
}
