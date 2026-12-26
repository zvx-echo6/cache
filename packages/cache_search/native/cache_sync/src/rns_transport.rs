//! Reticulum, the one network under the sync engine: [`MultiTransport`] is the [`Transport`] that asks linked devices, serves the
//! same requests, and fetches files, all over Reticulum.
//!
//! Everything here rides standard Reticulum: announces, path requests, links, requests and resources, routed through ordinary
//! transport nodes. Nothing works only direct, and nothing here routes by itself.

use std::collections::HashMap;
use std::pin::Pin;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::task::{Context, Poll};
use std::time::Duration;

use anyhow::{anyhow, bail, Result};
use cache_rns::{blobs, Asker, BoxFut as RnsFut, Config as RnsConfig, Handler, Iface, RnsNode, Via};
use cache_store::keys::{PublicKey, SecretKey};
use cache_store::{Hash, Store};
use n0_future::Stream;
use serde_json::{json, Value};
use tokio::sync::mpsc;

use crate::entries::EntryPoint;
use crate::transport::{Ask, BoxFut, BoxStream, Delta, EntryStatus, FetchEvent, Serve, Speed, TooSlow, Transport, NO_REACH};
use crate::LinkFailure;
use crate::groups::{PATH_GROUP_ADD, PATH_GROUP_GONE, PATH_GROUP_IDENTITY, PATH_GROUP_INVITE, PATH_GROUP_JOIN, PATH_GROUP_KEY, PATH_GROUP_LEAVE, PATH_GROUP_NOTICE, PATH_GROUP_REQ, PATH_GROUP_PLACE};
use crate::MAX_INDEX;
#[cfg(feature="diagnostics")]
use tracing::Instrument;

/// How long a short code's pairing waits for a path to its destination (a routed answer may be slow).
const SHORT_PATH_WAIT: Duration = Duration::from_secs(20);
/// The longest one 16 MiB window of a file may take over Reticulum (the Reticulum fetch's own stall timeout; see
/// [`MultiTransport::fetch`]).
const WINDOW_TIMEOUT: Duration = Duration::from_secs(120);
/// How long a notice waits for the other device's answer.
const NOTICE_TIMEOUT: Duration = Duration::from_secs(8);
/// While a window is on its way, the fetch says so this often.
const HEARTBEAT: Duration = Duration::from_secs(5);
/// One shared health deadline, including Reticulum's owned cleanup and optional refresh.
const ROUTE_PROBE_TIMEOUT: Duration = Duration::from_secs(10);

const PATH_INDEX: &str = "/cache/index";
const PATH_SECRETS: &str = "/cache/secrets";
/// A summary of the file list, and the changes of one folder since a cursor (step 3). A build without them does not answer these
/// paths at all, so the engine asks only a device whose file list said it does.
const PATH_SUMMARY: &str = "/cache/summary";
const PATH_DIFF: &str = "/cache/diff";
/// "Folder F is at counter N", from a linked device that changed it (step 3 part 2); never open to an unlinked device.
const PATH_NOTICE: &str = "/cache/notice";
/// The entry points (with their passphrases), answered to a linked device only.
const PATH_ENTRIES: &str = "/cache/entries";
const PATH_PAIR: &str = "/cache/pair";

/// The network that last answered a device.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Net {
    Reticulum,
}

#[derive(Clone)]
struct StartArgs {
    device: SecretKey,
    blobs: Store,
    serve: Option<Arc<dyn Serve>>,
    interfaces: Vec<Iface>,
    pair_local_tcp: bool,
}

struct Rns {
    node: Arc<RnsNode>,
    dest_hex: String,
    sig_hex: String,
    // Includes dynamically enabled entry interfaces; false policy must fence every IP-capable node.
    may_have_ip: bool,
}

#[cfg(any(target_os = "android", target_os = "ios", feature = "bluetooth"))]
#[derive(Default)]
struct MobileBluetooth {
    wanted: bool,
    session: Option<cache_rns::bluetooth::MobileSession>,
}

/// Start reuses any live session, including while a control-plane operation is retrying.
#[cfg(any(target_os = "android", target_os = "ios", feature = "bluetooth"))]
fn reuse_or_open_session<S>(
    slot: &mut Option<S>,
    terminal: impl Fn(&S) -> bool,
    handle: impl Fn(&S) -> u64,
    open: impl FnOnce() -> Result<S>,
) -> Result<u64> {
    if slot.as_ref().is_some_and(terminal) {
        slot.take();
    }
    if let Some(session) = slot.as_ref() {
        return Ok(handle(session));
    }
    let session = open()?;
    let id = handle(&session);
    *slot = Some(session);
    Ok(id)
}

/// Separate authenticated contact from the affinity used to schedule bulk files.
fn choose_probe(current:Option<Net>,a:crate::transport::RouteProbe)->(crate::transport::RouteProbe,Option<Net>){
    if a.succeeded(){
        let changed=current!=Some(Net::Reticulum);
        return (a.file_change(changed),changed.then_some(Net::Reticulum));
    }
    (a,None)
}

/// A candidate decision is not an ordinary request winner or proof of file delivery.
/// Keep the typed legacy Connected state distinct from authenticated contact success.
#[cfg(feature="diagnostics")]
pub(crate) fn diagnostic_probe_candidate(parent:&tracing::Span,transport:u64,result:&crate::transport::RouteProbe) {
    use crate::transport::RouteProbe;
    // A probe admitted before the collector was installed has no owning span.
    if parent.is_disabled() {return;}
    let (outcome,reason)=match result {
        RouteProbe::Authenticated{..}=>(1u64,0u64),
        RouteProbe::Failed=>(2,1),
        RouteProbe::Idle=>(5,0),
        RouteProbe::Unknown=>(9,1),
        RouteProbe::Connected(_)=>(9,0),
    };
    tracing::info!(target:"cache::diagnostics",parent:parent,operationCode=12u64,phaseCode=5u64,
        outcomeCode=outcome,reasonCode=reason,transportKindCode=transport);
}

/// The active fetch binding fences replies from an older, cancelled RNS stream.
struct RnsFileOwner {owner:Option<Arc<()>>,binding:Arc<()>,active:std::sync::Weak<()>}
type RnsFileOwners=Arc<Mutex<HashMap<String,RnsFileOwner>>>;

pub struct MultiTransport {
    /// This device's id (its key), as the engine names devices.
    id: String,
    /// Whether outbound IP work (Wi-Fi auto, entry points) is permitted ([`Transport::set_ip_allowed`]).
    ip_allowed: std::sync::atomic::AtomicBool,
    /// Mobile data with downloads not allowed ([`Transport::set_metered`]): given to every node that starts.
    metered: std::sync::atomic::AtomicBool,
    /// Relay for others ([`Transport::set_relay`]): given to every node that starts.
    relay: std::sync::atomic::AtomicBool,
    /// Entry points in Reticulum's Roaming mode (a phone's): given to every node that starts ([`MultiTransport::set_entry_roaming`]).
    entry_roaming: std::sync::atomic::AtomicBool,
    /// Reticulum ingress control on the configured TCP clients; on unless a test turns it off ([`MultiTransport::set_ingress_control`]).
    ingress_control: std::sync::atomic::AtomicBool,
    rns: RwLock<Option<Rns>>,
    restart_gate: tokio::sync::Mutex<()>,
    ip_policy_gate: tokio::sync::Mutex<()>,
    schedule: Arc<Mutex<cache_rns::announce_policy::Schedule>>,
    /// What the node was started with, to start it again (a used-up Nearby pairing pool).
    start_args: Mutex<Option<StartArgs>>,
    /// Linked devices (device ids) and the Reticulum destination of each, when known (hex).
    peers: Mutex<HashMap<String, Option<String>>>,
    last_via: Mutex<(Arc<()>,HashMap<String, Net>)>,
    /// The devices of the groups this device is in ([`Transport::group_set_members`]), kept to start the node again.
    group_members: Mutex<Vec<crate::transport::GroupMemberRow>>,
    /// The circle secret of each group this device is in ([`Transport::group_set_circles`]), kept to start the node again.
    group_circles: Mutex<Vec<([u8; 16], [u8; 32])>>,
    rns_files:RnsFileOwners,
    /// Devices that used to be linked (device ids), for the node to answer "not linked" to.
    former: Mutex<Vec<String>>,
    /// Tests only: how long without an announce makes a device reachable again, in ms (0: the node's own).
    reach_gap_ms: AtomicU64,
    /// The entry points (on and off) the node is to have, kept to start it again.
    entries: Mutex<Vec<cache_rns::EntryPoint>>,
    /// The cap of each entry point (id, bytes), kept to give a node that starts again.
    entry_caps: Mutex<Vec<(String, u64)>>,
    /// How long a link may go without a measurement before the next request is preceded by a small one, in ms (u64::MAX: the node's own).
    probe_ms: AtomicU64,
    #[cfg(any(target_os = "android", target_os = "ios", feature = "bluetooth"))]
    bluetooth: Mutex<MobileBluetooth>,
}

/// An entry point as the node takes it (the passphrase in a string that is wiped when dropped).
pub(crate) fn to_rns(e: &EntryPoint) -> cache_rns::EntryPoint {
    cache_rns::EntryPoint {
        id: e.id.clone(),
        host: e.host.clone(),
        port: e.port,
        network_name: e.network_name.clone(),
        passphrase: e.passphrase.clone().map(cache_rns::Zeroizing::new),
        on: e.on,
    }
}

/// How a route comes in, as the status says it: "wifi", "entry:<id>" through an entry point, or "reticulum".
fn receipt_via(via: Option<&Via>) -> String {
    match via {
        Some(Via::Wifi) => "wifi".into(),
        Some(Via::Bluetooth) => "bluetooth".into(),
        Some(Via::Entry(id)) => format!("entry:{id}"),
        Some(Via::Other) => "reticulum".into(),
        None => String::new(),
    }
}

/// The engine's class for cache_rns's.
pub(crate) fn speed_of(s: cache_rns::Speed) -> Speed {
    match s {
        cache_rns::Speed::Slow => Speed::Slow,
        cache_rns::Speed::Medium => Speed::Medium,
        cache_rns::Speed::Fast => Speed::Fast,
    }
}

#[cfg(test)]
fn rns_speed_of(s: Speed) -> cache_rns::Speed {
    match s {
        Speed::Slow => cache_rns::Speed::Slow,
        Speed::Medium => cache_rns::Speed::Medium,
        Speed::Fast => cache_rns::Speed::Fast,
    }
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn unhex(s: &str) -> Option<Vec<u8>> {
    if !s.len().is_multiple_of(2) || !s.is_ascii() {
        return None;
    }
    (0..s.len() / 2).map(|i| u8::from_str_radix(&s[2 * i..2 * i + 2], 16).ok()).collect()
}

impl MultiTransport {
    /// `peers`: the linked devices with the Reticulum destination saved for each.
    pub fn new(id: String, peers: impl IntoIterator<Item = (String, Option<String>)>) -> Arc<MultiTransport> {
        Arc::new(MultiTransport {
            id, ip_allowed: std::sync::atomic::AtomicBool::new(true), metered: std::sync::atomic::AtomicBool::new(false), relay: std::sync::atomic::AtomicBool::new(true), entry_roaming: std::sync::atomic::AtomicBool::new(cfg!(any(target_os = "android", target_os = "ios"))), ingress_control: std::sync::atomic::AtomicBool::new(true), rns: RwLock::new(None), restart_gate: tokio::sync::Mutex::new(()), ip_policy_gate: tokio::sync::Mutex::new(()),
            schedule: Arc::new(Mutex::new(cache_rns::announce_policy::Schedule::default())),
            start_args: Mutex::new(None), peers: Mutex::new(peers.into_iter().collect()),
            group_members: Mutex::default(), group_circles: Mutex::default(), last_via: Mutex::default(), rns_files:Arc::default(), former: Mutex::default(), reach_gap_ms: AtomicU64::new(0), entries: Mutex::default(),
            entry_caps: Mutex::default(), probe_ms: AtomicU64::new(u64::MAX),
            #[cfg(any(target_os = "android", target_os = "ios", feature = "bluetooth"))]
            bluetooth: Mutex::default(),
        })
    }

    /// Starts the Reticulum node (after the store has opened): the linked devices and their saved destinations, then the
    /// requests answered by `serve`. `interfaces` are the test block's; none means Wi-Fi auto.
    pub async fn start_rns(&self, device: SecretKey, store: &Store, serve: Arc<dyn Serve>, interfaces: Vec<Iface>, pair_local_tcp: bool) -> Result<()> {
        let _one = self.restart_gate.lock().await;
        // The entry points among the interfaces are kept apart: a start again (a used-up Nearby pool) uses the list as it is then.
        let (entries, interfaces): (Vec<Iface>, Vec<Iface>) = interfaces.into_iter().partition(|i| matches!(i, Iface::Entry(_)));
        *self.entries.lock().unwrap() = entries.into_iter().filter_map(|i| if let Iface::Entry(e) = i { Some(e) } else { None }).collect();
        *self.start_args.lock().unwrap() = Some(StartArgs { device, blobs: store.clone(), serve: Some(serve), interfaces, pair_local_tcp });
        self.launch().await
    }

    async fn launch(&self) -> Result<()> {
        let a = self.start_args.lock().unwrap().clone().ok_or_else(|| anyhow!("Reticulum was not set up"))?;
        let serve = a.serve.ok_or_else(|| anyhow!("Reticulum is stopped"))?;
        let ip_at_launch = self.ip_allowed.load(Ordering::Relaxed);
        let linked_sync = serve.linked_sync();
        let mut cfg = RnsConfig {
            device: a.device.clone(),
            interfaces: a.interfaces.iter().filter(|i| ip_at_launch || !i.uses_ip()).cloned()
                .chain(self.entries.lock().unwrap().iter().filter(|e| e.on && ip_at_launch).cloned().map(Iface::Entry)).collect(),
            peers: self.peer_list(),
            wifi_group: None,
            paths: vec![PATH_INDEX.into(), PATH_SECRETS.into(), PATH_PAIR.into(), PATH_SUMMARY.into(), PATH_DIFF.into(), PATH_NOTICE.into(), PATH_ENTRIES.into(), PATH_GROUP_IDENTITY.into(), PATH_GROUP_ADD.into(), PATH_GROUP_NOTICE.into(), PATH_GROUP_JOIN.into(), PATH_GROUP_KEY.into(), PATH_GROUP_GONE.into(), PATH_GROUP_LEAVE.into(), PATH_GROUP_REQ.into(), PATH_GROUP_PLACE.into(), PATH_GROUP_INVITE.into(), cache_rns::GROUP_ROSTER_PATH.into()],
            open_paths: vec![PATH_PAIR.into(), PATH_GROUP_JOIN.into()],
            max_bytes: MAX_INDEX as u64,
            blobs: linked_sync.then(|| a.blobs.clone()),
            pair_local_tcp: a.pair_local_tcp, members: self.member_rows(), transport: self.relay.load(Ordering::Relaxed), entry_mode_roaming: self.entry_roaming.load(Ordering::Relaxed), ingress_control: self.ingress_control.load(Ordering::Relaxed), route_dir: None, route_bluetooth: false,
        };
        if serve.group_exchange() {
            cfg.paths.extend(crate::group_serving::PATHS.iter().map(|path| (*path).to_owned()));
            cfg.paths.extend(crate::groups::preferences::PATHS.iter().map(|path| (*path).to_owned()));
        }
        let node = Arc::new(RnsNode::start_with_schedule(cfg, Arc::new(Serving { serve }), self.schedule.clone()).await?);
        let dest = node.destination();
        node.set_former(&self.former_keys());
        // cache: group-only-links. The circles are set before the Bluetooth backend attaches, so it never runs without them.
        if let Some(circles) = self.circles() {
            node.set_circles(&circles);
        }
        node.set_entry_caps(&self.entry_caps.lock().unwrap());
        node.set_metered(self.metered.load(Ordering::Relaxed));
        if let Some(ms) = Some(self.reach_gap_ms.load(Ordering::Relaxed)).filter(|ms| *ms > 0) {
            node.set_reach_gap(Duration::from_millis(ms));
        }
        if let Some(ms) = Some(self.probe_ms.load(Ordering::Relaxed)).filter(|ms| *ms != u64::MAX) {
            node.speeds().set_probe_every(Duration::from_millis(ms));
        }
        let sig = cache_rns::vouch_destination(&a.device, &dest);
        *self.rns.write().unwrap() = Some(Rns { node, dest_hex: cache_rns::dest_hex(&dest), sig_hex: hex(&sig), may_have_ip:ip_at_launch });
        Ok(())
    }

    /// Builds the Reticulum node again with a fresh pairing pool. Sync links drop
    /// and come back once the old reactor has released its listeners.
    async fn restart(&self) -> Result<()> {
        let _one = self.restart_gate.lock().await;
        if self.rns.read().unwrap().is_none() {
            bail!("Reticulum is not running");
        }
        self.restart_locked().await
    }

    /// The caller holds restart_gate and has checked the current node under that gate.
    async fn restart_locked(&self) -> Result<()> {
        // Revoke old callbacks without changing the person's requested state. Stop during the await below must win.
        #[cfg(any(target_os = "android", target_os = "ios", feature = "bluetooth"))]
        self.bluetooth.lock().unwrap_or_else(std::sync::PoisonError::into_inner).session.take();
        let old = self.rns.write().unwrap().take();
        if let Some(old) = old {
            tokio::task::spawn_blocking(move || old.node.stop_and_join()).await?;
        }
        let mut last = anyhow!("not started");
        for _ in 0..30 {
            tokio::time::sleep(Duration::from_millis(200)).await;
            match self.launch().await {
                Ok(()) => {
                    #[cfg(any(target_os = "android", target_os = "ios", feature = "bluetooth"))]
                    {
                        let mut state = self.bluetooth.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                        if state.wanted {
                            self.ensure_bluetooth(&mut state)?;
                        }
                    }
                    return Ok(());
                }
                Err(e) => last = e,
            }
        }
        Err(last.context("could not start Reticulum again"))
    }

    /// The group members as the node takes them (a row whose id is not a device key is left out).
    fn member_rows(&self) -> Vec<cache_rns::MemberRow> {
        self.group_members.lock().unwrap().iter().filter_map(|(id, rid, groups)| Some((id.parse::<PublicKey>().ok()?, *rid, groups.clone()))).collect()
    }

    /// Tests only: how long without an announce makes a device reachable again.
    #[cfg(feature = "test-hooks")]
    pub fn set_reach_gap(&self, d: Duration) {
        self.reach_gap_ms.store(d.as_millis() as u64, Ordering::Relaxed);
    }

    /// How long a link may go without a measurement before a small request measures it (the node's own default, 10 s, unless set;
    /// tests make it short). Set before [`MultiTransport::start_rns`].
    pub fn set_probe_every(&self, d: Duration) {
        self.probe_ms.store(d.as_millis() as u64, Ordering::Relaxed);
    }

    #[cfg(feature="diagnostics")]
    fn diagnostic_request(&self,peer:&str,kind:u64)->tracing::Span {
        let span=tracing::info_span!(target:"cache::diagnostics","transport_request",operationCode=12u64,requestKindCode=kind,
            policyIpAllowed=self.ip_allowed.load(Ordering::Relaxed),eligibleNode=tracing::field::Empty,runtimeBindingPresent=tracing::field::Empty);
        if let Ok(rns)=self.rns.try_read() {span.record("eligibleNode",rns.as_ref().is_some_and(|r|!r.may_have_ip||self.ip_allowed.load(Ordering::Relaxed)));}
        if let Ok(peers)=self.peers.try_lock() {span.record("runtimeBindingPresent",peers.get(peer).is_some_and(Option::is_some));}
        span
    }

    fn node(&self) -> Option<Arc<RnsNode>> {
        // Immediately stop new requests using a node that still owns IP interfaces, including while its replacement waits
        // for the serialized restart. A local-only replacement becomes usable before permission is restored.
        self.rns.read().unwrap().as_ref().filter(|r| !r.may_have_ip || self.ip_allowed.load(Ordering::Relaxed)).map(|r| r.node.clone())
    }

    fn current_measurement(&self, node: &Arc<RnsNode>, fresh: bool) -> bool {
        fresh && self.node().is_some_and(|current| Arc::ptr_eq(&current, node))
    }

    #[cfg(any(target_os = "android", target_os = "ios", feature = "bluetooth"))]
    fn ensure_bluetooth(&self, state: &mut MobileBluetooth) -> Result<u64> {
        reuse_or_open_session(
            &mut state.session,
            #[cfg(all(target_os = "linux", feature = "linux-bluetooth"))]
            |s| s.health().terminal,
            #[cfg(not(all(target_os = "linux", feature = "linux-bluetooth")))]
            |_| false,
            |s| s.handle(),
            || {
                let node = self.node().ok_or_else(|| anyhow!("Reticulum is not running"))?;
                let device = self.start_args.lock().unwrap().as_ref().ok_or_else(|| anyhow!("Reticulum was not set up"))?.device.clone();
                cache_rns::bluetooth::MobileSession::attach(&node, &device)
            },
        )
    }

    fn peer_list(&self) -> Vec<(PublicKey, Option<cache_rns::DestinationHash>)> {
        self.peers
            .lock()
            .unwrap()
            .iter()
            .filter_map(|(id, d)| Some((id.parse::<PublicKey>().ok()?, d.as_deref().and_then(cache_rns::dest_from_hex))))
            .collect()
    }

    fn former_keys(&self) -> Vec<PublicKey> {
        self.former.lock().unwrap().iter().filter_map(|id| id.parse().ok()).collect()
    }

    fn push_peers(&self) {
        if let Some(n) = self.node() {
            n.set_peers(&self.peer_list());
        }
        self.push_circles();
    }

    /// The circles of this device, given to the node: one per group (the secret the engine computed from the group's current
    /// epoch key) and one per linked device (an X25519 exchange between the two device keys, the same on both sides).
    fn circles(&self) -> Option<Vec<(cache_rns::CircleId, [u8; 32])>> {
        let device = self.start_args.lock().unwrap().as_ref()?.device.clone();
        let mut circles: Vec<(cache_rns::CircleId, [u8; 32])> =
            self.group_circles.lock().unwrap().iter().map(|(id, secret)| (cache_rns::CircleId::Group(*id), *secret)).collect();
        for (peer, _) in self.peer_list() {
            // A key that gives no shared secret (a point of small order) gives no circle.
            if let Ok(secret) = cache_store::meet::peer_circle_secret(&device, &peer) {
                circles.push((cache_rns::CircleId::Peer(*peer.as_bytes()), secret));
            }
        }
        Some(circles)
    }

    fn push_circles(&self) {
        if let (Some(n), Some(circles)) = (self.node(), self.circles()) {
            n.set_circles(&circles);
        }
    }

    fn note(&self, peer: &str, net: Net, epoch:&Arc<()>) {
        let mut routes=self.last_via.lock().unwrap();
        if Arc::ptr_eq(&routes.0,epoch) {routes.1.insert(peer.to_string(), net);}
    }
}

impl Transport for MultiTransport {
    #[cfg(feature="internal-acceptance")]
    fn internal_fault_targets(&self)->Vec<Arc<cache_rns::internal_fault::FaultGate>>{
        #[allow(unused_mut)]
        let mut targets=Vec::new();
        #[cfg(any(target_os="android",target_os="ios",feature="bluetooth"))]
        {if let Some(gate)=self.bluetooth.lock().unwrap_or_else(std::sync::PoisonError::into_inner).session.as_ref().and_then(|s|s.internal_target()){targets.push(gate);}}
        targets}
    fn probe_route<'a>(&'a self,peer:&'a str)->BoxFut<'a,crate::transport::RouteProbe>{self.probe_route_with(peer,Box::new(||false))}
    fn probe_route_with<'a>(&'a self,peer:&'a str,_file_stalled:Box<dyn Fn()->bool+Send+Sync+'a>)->BoxFut<'a,crate::transport::RouteProbe> {
        use crate::transport::RouteProbe;
        // Capture the owning source before the first await, including recording OFF.
        #[cfg(feature="diagnostics")]
        let diagnostic=self.diagnostic_request(peer,0);
        #[cfg(feature="diagnostics")]
        let decision_parent=diagnostic.clone();
        let work=async move {
            let epoch=self.last_via.lock().unwrap().0.clone();
            let bound=tokio::time::Instant::now()+ROUTE_PROBE_TIMEOUT;
            let rns=async {
                if !self.peers.lock().unwrap().get(peer).is_some_and(Option::is_some){return (RouteProbe::Idle,None);}
                let Some((node,key))=self.node().zip(peer.parse::<PublicKey>().ok()) else {return (RouteProbe::Unknown,None);};
                match node.contact_with_owner_until(&key,bound).await {
                    Ok(receipt)=>(RouteProbe::observed(receipt.via.as_ref().map(|v|receipt_via(Some(v))).filter(|v|!v.is_empty())),Some(receipt.owner)),
                    Err(e) if self.is_contact_failure(&e)=>(RouteProbe::Failed,None),
                    Err(_)=>(RouteProbe::Unknown,None),
                }
            };
            // Reticulum owns its deadline so expired hellos retire only their cached LinkId before returning. An outer
            // timeout here used to cancel that cleanup at 10 s.
            let (a,rns_owner)=rns.await;
            #[cfg(feature="diagnostics")]
            diagnostic_probe_candidate(&decision_parent,1,&a);
            let current=self.last_via.lock().unwrap().1.get(peer).copied();
            let (result,promote)=choose_probe(current,a);
            match (promote,rns_owner) {
                (Some(Net::Reticulum),Some(owner))=>result.propose_rns(owner,epoch),
                (None,Some(owner)) if current==Some(Net::Reticulum)=>{
                    let changed=self.rns_files.lock().unwrap().get(peer).is_none_or(|binding|binding.owner.as_ref().is_some_and(|old|!Arc::ptr_eq(old,&owner)));
                    if changed {result.propose_rns(owner,epoch)} else {result}
                },
                _=>result,
            }
        };
        #[cfg(feature="diagnostics")]
        {Box::pin(work.instrument(diagnostic))}
        #[cfg(not(feature="diagnostics"))]
        {Box::pin(work)}
    }

    fn accept_probe(&self,peer:&str,result:&crate::transport::RouteProbe)->bool{
        let crate::transport::RouteProbe::Authenticated{promotion:Some(proposal),..}=result else{return false;};
        if let Some(owner)=&proposal.rns_owner {
            let Some((node,key))=self.node().zip(peer.parse::<PublicKey>().ok()) else{return false;};
            if !node.contact_owner_is_current(&key,owner){return false;}
        }
        let mut routes=self.last_via.lock().unwrap();
        if !Arc::ptr_eq(&routes.0,&proposal.epoch){return false;}
        let mut files=self.rns_files.lock().unwrap();
        if let Some(owner)=&proposal.rns_owner {
            // A first verified reply may have caught up while the other candidate was pending.
            // Do not cancel a healthy window already using the proposed exact link.
            // Without a file there is no old file attachment to supersede. Initial
            // contact must not invalidate ordinary in-flight metadata/retry affinity.
            if routes.1.get(peer)==Some(&Net::Reticulum) && files.get(peer).is_none_or(|binding|binding.active.strong_count()==0 || binding.owner.as_ref().is_none_or(|old|Arc::ptr_eq(old,owner))) {return false;}
            let active=files.get(peer).map(|claim|claim.active.clone()).unwrap_or_default();
            files.insert(peer.into(),RnsFileOwner{owner:Some(owner.clone()),binding:Arc::new(()),active});
        } else {files.remove(peer);}
        routes.1.insert(peer.into(),Net::Reticulum);
        // Fence outstanding ordinary metadata winners too, before cancelling their futures.
        routes.0=Arc::new(());true
    }

    fn id(&self) -> String {
        self.id.clone()
    }

    fn is_contact_failure(&self, error: &anyhow::Error) -> bool {
        cache_rns::is_contact_failure(error)
    }

    fn ask<'a>(&'a self, peer: &'a str, ask: Ask, closed: &'a AtomicU32) -> BoxFut<'a, Result<(Vec<u8>, String)>> {
        #[cfg(feature="diagnostics")]
        let diagnostic=self.diagnostic_request(peer,match ask {Ask::Index=>1,Ask::Secrets=>4,Ask::Entries=>5});
        let work=async move {
            let epoch=self.last_via.lock().unwrap().0.clone();
            let key: Option<PublicKey> = peer.parse().ok();
            // A newly linked or restarted device may have its destination saved before a path is cached. Let request()
            // discover that path now instead of waiting for the periodic path finder.
            let node = self.node().zip(key).filter(|_| self.peers.lock().unwrap().get(peer).is_some_and(Option::is_some));
            let Some((node, key)) = node else {
                #[cfg(feature="diagnostics")]
                tracing::info!(target:"cache::diagnostics",operationCode=12u64,phaseCode=6u64,outcomeCode=2u64,reasonCode=1u64,transportKindCode=1u64);
                bail!("not reachable");
            };
            let (path, wait) = match ask {
                Ask::Index => (PATH_INDEX, Duration::from_secs(120)),
                Ask::Secrets => (PATH_SECRETS, Duration::from_secs(30)),
                Ask::Entries => (PATH_ENTRIES, Duration::from_secs(30)),
            };
            #[cfg(feature="diagnostics")]
            let rns_span=tracing::info_span!(target:"cache::diagnostics","reticulum_attempt",operationCode=12u64,transportKindCode=1u64);
            let over_rns = async {
                let receipt = node.request_with_receipt(&key, path, b"ask", wait).await?;
                let via=receipt_via(receipt.via.as_ref());
                let body=receipt.body;
                // The other end's class for this link does not allow what was asked: the slower judgment wins from now on.
                if cache_rns::speed::is_refusal(&body) {
                    node.speeds().note_refused(&key);
                    return Err(anyhow::Error::new(TooSlow));
                }
                // "wifi" is what the app's Same Wi-Fi row keys on: the route comes in on a Wi-Fi interface.
                Ok::<_, anyhow::Error>((body, via))
            };
            #[cfg(feature="diagnostics")]
            let over_rns=over_rns.instrument(rns_span.clone());
            // `closed` (the 403 that can unlink) is set by the other device answering the hello "not linked" (the engine still
            // waits for two, 10 minutes apart).
            match over_rns.await {
                Ok(v) => {
                    #[cfg(feature="diagnostics")]
                    tracing::info!(target:"cache::diagnostics",parent:&rns_span,operationCode=12u64,phaseCode=6u64,outcomeCode=1u64,reasonCode=96u64,transportKindCode=1u64,resultApplied=true);
                    self.note(peer, Net::Reticulum,&epoch);
                    Ok(v)
                }
                Err(e) => {
                    #[cfg(feature="diagnostics")]
                    tracing::info!(target:"cache::diagnostics",parent:&rns_span,operationCode=12u64,phaseCode=6u64,outcomeCode=2u64,reasonCode=1u64,transportKindCode=1u64);
                    if cache_rns::is_not_linked(&e) {
                        closed.store(403, Ordering::Relaxed);
                    }
                    Err(e)
                }
            }
        };
        #[cfg(feature="diagnostics")]
        { Box::pin(work.instrument(diagnostic)) }
        #[cfg(not(feature="diagnostics"))]
        { Box::pin(work) }
    }

    fn ask_delta<'a>(&'a self, peer: &'a str, what: Delta, body: Vec<u8>, closed: &'a AtomicU32) -> BoxFut<'a, Result<(Vec<u8>, String)>> {
        #[cfg(feature="diagnostics")]
        let diagnostic=self.diagnostic_request(peer,match what{Delta::Summary=>2,Delta::Diff=>3});
        let work=async move {
            let epoch=self.last_via.lock().unwrap().0.clone();
            let key: Option<PublicKey> = peer.parse().ok();
            let Some((node, key)) = self.node().zip(key).filter(|(n, k)| n.reachable(k)) else {
                #[cfg(feature="diagnostics")]
                tracing::info!(target:"cache::diagnostics",operationCode=12u64,phaseCode=6u64,outcomeCode=5u64,reasonCode=64u64,transportKindCode=1u64);
                bail!("no Reticulum path to the device");
            };
            let (path, wait) = match what {
                Delta::Summary => (PATH_SUMMARY, Duration::from_secs(30)),
                Delta::Diff => (PATH_DIFF, Duration::from_secs(60)),
            };
            match node.request_with_receipt(&key, path, &body, wait).await {
                Ok(receipt) if cache_rns::speed::is_refusal(&receipt.body) => {
                    node.speeds().note_refused(&key);
                    Err(anyhow::Error::new(TooSlow))
                }
                Ok(receipt) => {
                    self.note(peer, Net::Reticulum,&epoch);
                    let via=receipt_via(receipt.via.as_ref());
                    Ok((receipt.body, via))
                }
                Err(e) => {
                    #[cfg(feature="diagnostics")]
                    tracing::info!(target:"cache::diagnostics",operationCode=12u64,phaseCode=6u64,outcomeCode=2u64,reasonCode=1u64,transportKindCode=1u64);
                    if cache_rns::is_not_linked(&e) {
                        closed.store(403, Ordering::Relaxed);
                    }
                    Err(e)
                }
            }
        };
        #[cfg(feature="diagnostics")]
        {Box::pin(work.instrument(diagnostic))}
        #[cfg(not(feature="diagnostics"))]
        {Box::pin(work)}
    }

    fn send_notice<'a>(&'a self, peer: &'a str, body: Vec<u8>) -> BoxFut<'a, Result<()>> {
        Box::pin(async move {
            let key: Option<PublicKey> = peer.parse().ok();
            let Some((node, key)) = self.node().zip(key).filter(|(n, k)| n.reachable(k)) else {
                bail!("no Reticulum path to the device");
            };
            // A short wait: a notice that does not arrive is covered by the reconnect round and the safety round.
            let reply = node.request(&key, PATH_NOTICE, &body, NOTICE_TIMEOUT).await?;
            if reply != b"ok" {
                bail!("the device did not take the notice");
            }
            Ok(())
        })
    }

    fn speed(&self, peer: &str) -> Speed {
        if !self.reached_over_rns(peer) {
            return Speed::Fast;
        }
        peer.parse::<PublicKey>().ok().zip(self.node()).map_or(Speed::Fast, |(k, n)| speed_of(n.ask_speed(&k)))
    }

    fn measure(&self, peer: &str) -> BoxFut<'_, bool> {
        let key = peer.parse::<PublicKey>().ok().zip(self.node()).filter(|_| self.reached_over_rns(peer));
        Box::pin(async move {
            match key {
                Some((k, n)) => {
                    let fresh = n.measure(&k, Duration::from_secs(30)).await.unwrap_or(false);
                    self.current_measurement(&n, fresh)
                }
                None => false,
            }
        })
    }

    fn interface_gen(&self) -> u64 {
        self.node().map_or(0, |n| n.interface_gen())
    }

    #[cfg(feature = "test-hooks")]
    fn test_relink(&self, peer: &str) {
        if let Some((k, n)) = peer.parse::<PublicKey>().ok().zip(self.node()) {
            n.relink(&k);
        }
    }

    #[cfg(feature = "test-hooks")]
    fn test_set_rank(&self, id: &str, rank: u8) {
        if let Some(n) = self.node() {
            n.test_set_rank(id, rank);
        }
    }

    #[cfg(feature = "test-hooks")]
    fn test_attach_iface(&self) {
        if let Some(n) = self.node() {
            // Nothing listens there: the interface exists (and is trying to connect), which is all a test needs.
            n.attach_tcp_client("127.0.0.1:9");
        }
    }

    #[cfg(feature = "test-hooks")]
    fn test_route_hops(&self, dest_hex: &str) -> BoxFut<'_, Option<u8>> {
        let dest = cache_rns::dest_from_hex(dest_hex);
        Box::pin(async move {
            let (node, dest) = self.node().zip(dest)?;
            node.test_route_hops(dest).await
        })
    }

    fn current_via(&self, peer: &str) -> Option<String> {
        let (k, n) = peer.parse::<PublicKey>().ok().zip(self.node())?;
        n.link_via_now(&k).map(|v| receipt_via(Some(&v)))
    }

    fn reached_over_rns(&self, peer: &str) -> bool {
        let reached = self.last_via.lock().unwrap().1.get(peer) == Some(&Net::Reticulum);
        reached && peer.parse::<PublicKey>().ok().zip(self.node()).is_some_and(|(k, n)| n.reachable(&k))
    }

    fn pair_short(&self, dest_hex: &str, body: Vec<u8>) -> BoxFut<'_, Result<Vec<u8>>> {
        let dest_hex = dest_hex.to_string();
        Box::pin(async move {
            let node = self.node().ok_or(LinkFailure::NoReach)?;
            let dest = cache_rns::dest_from_hex(&dest_hex).ok_or(LinkFailure::NoReach)?;
            // A standard path request, answered through however many transport nodes lie between. Only when the node holds no route
            // yet: a repeated request for the same destination (a second try at the code) is not answered at once.
            if node.route_via(dest).await.is_none() && !node.find_path_dest(dest, SHORT_PATH_WAIT).await {
                return Err(LinkFailure::NoReach.into());
            }
            node.request_unlinked(dest, PATH_PAIR, &body, Duration::from_secs(30)).await.map_err(|_| anyhow::Error::new(LinkFailure::NoReach))
        })
    }

    fn group_heard(&self, prefix: &[u8]) -> Vec<String> {
        self.node().map(|n| n.heard_sync(prefix).into_iter().map(|d| cache_rns::dest_hex(&d)).collect()).unwrap_or_default()
    }

    fn group_links_all_slow(&self) -> bool {
        self.node().is_some_and(|n| n.all_links_slow())
    }

    fn group_announce(&self, slow: bool) -> BoxFut<'_, (usize, usize)> {
        Box::pin(async move {
            match self.node() {
                Some(n) => n.announce_everywhere(if slow { cache_rns::LinkSpeed::Slow } else { cache_rns::LinkSpeed::Fast }).await,
                None => (0, 0),
            }
        })
    }

    fn group_open_request(&self, dest_hex: &str, path: &str, body: Vec<u8>) -> BoxFut<'_, Result<Vec<u8>>> {
        let (dest_hex, path) = (dest_hex.to_string(), path.to_string());
        Box::pin(async move {
            let node = self.node().ok_or_else(|| anyhow!(NO_REACH))?;
            let dest = cache_rns::dest_from_hex(&dest_hex).ok_or_else(|| anyhow!(NO_REACH))?;
            if node.route_via(dest).await.is_none() && !node.find_path_dest(dest, SHORT_PATH_WAIT).await {
                bail!(NO_REACH);
            }
            let reply = node.request_unlinked(dest, &path, &body, Duration::from_secs(30)).await.map_err(|_| anyhow!(NO_REACH))?;
            // The other end's handler said no: its error comes back as the reply's text.
            if let Some(why) = reply.strip_prefix(b"error: ") {
                bail!("{}", String::from_utf8_lossy(why));
            }
            Ok(reply)
        })
    }

    fn nearby_invite(&self, id: String, name: String, kind: Option<String>, info: Value) -> BoxFut<'_, Result<()>> {
        Box::pin(async move {
            let node = self.node().ok_or_else(|| anyhow!("Nearby linking needs Reticulum, which is not running on this device"))?;
            let info: cache_rns::InviteInfo = serde_json::from_value(info)?;
            node.pair_invite(&id, cache_rns::PairSelf { name, kind }, info).await
        })
    }

    fn group_rid(&self) -> Option<[u8; 64]> {
        self.rns.read().unwrap().as_ref()?;
        let device = self.start_args.lock().unwrap().as_ref()?.device.clone();
        Some(cache_rns::rid_for(&device))
    }

    fn group_dest_of(&self, rid: &[u8; 64]) -> Option<String> {
        cache_rns::destination_of_rid(rid).ok().map(|d| cache_rns::dest_hex(&d))
    }

    fn group_set_members(&self, rows: Vec<crate::transport::GroupMemberRow>) {
        *self.group_members.lock().unwrap() = rows;
        if let Some(n) = self.rns.read().unwrap().as_ref() {
            n.node.set_members(&self.member_rows());
        }
    }

    fn group_set_circles(&self, circles: Vec<([u8; 16], [u8; 32])>) {
        *self.group_circles.lock().unwrap() = circles;
        self.push_circles();
    }

    fn group_set_departing(&self, rows: Vec<crate::transport::GroupMemberRow>) {
        if let Some(n) = self.rns.read().unwrap().as_ref() {
            let rows: Vec<cache_rns::MemberRow> = rows.iter().filter_map(|(id, rid, groups)| Some((id.parse::<PublicKey>().ok()?, *rid, groups.clone()))).collect();
            n.node.set_departing(&rows);
        }
    }

    fn group_request<'a>(&'a self, peer: &'a str, linked: bool, path: &'a str, body: Vec<u8>) -> BoxFut<'a, Result<Vec<u8>>> {
        Box::pin(async move {
            let node = self.node().ok_or_else(|| anyhow!(crate::NO_RETICULUM))?;
            let key: PublicKey = peer.parse().map_err(|_| anyhow!("not a device id"))?;
            let wait = Duration::from_secs(30);
            let reply = if linked { node.request(&key, path, &body, wait).await? } else { node.request_member(&key, path, &body, wait).await? };
            // The other end's handler said no: its error comes back as the reply's text.
            if let Some(why) = reply.strip_prefix(b"error: ") {
                bail!("{}", String::from_utf8_lossy(why));
            }
            Ok(reply)
        })
    }

    fn group_data_request<'a>(&'a self, peer: PublicKey, path: &'a str, body: Vec<u8>, policy: cache_rns::GroupRequestPolicy<'a>) -> BoxFut<'a, Result<(Vec<u8>, cache_rns::GroupRoute)>> {
        Box::pin(async move {
            let node = self.node().ok_or_else(|| anyhow!(crate::NO_RETICULUM))?;
            let wait = if path == crate::group_serving::WINDOW { WINDOW_TIMEOUT } else { Duration::from_secs(30) };
            let (reply, route) = node.request_group_data(&peer, path, &body, wait, policy).await?;
            if let Some(why) = reply.strip_prefix(b"error: ") {
                if crate::groups::preferences::PATHS.contains(&path) {
                    return Err(crate::group_sync::Refused.into());
                }
                bail!("{}", String::from_utf8_lossy(why));
            }
            Ok((reply, route))
        })
    }

    fn verified_group_window(&self, peer: PublicKey, bytes: u64, elapsed: Duration) {
        if let Some(node) = self.node() {
            node.speeds().note_transfer(&peer, bytes, elapsed);
        }
    }

    fn group_send<'a>(&'a self, rid: [u8; 64], payload: Vec<u8>) -> BoxFut<'a, Result<()>> {
        Box::pin(async move {
            let node = self.node().ok_or_else(|| anyhow!(crate::NO_RETICULUM))?;
            node.send_lxmf(&rid, &payload).await.map(|_| ())
        })
    }

    fn group_request_checked<'a>(&'a self, peer: &'a str, linked: bool, path: &'a str, body: Vec<u8>, still: Arc<dyn Fn() -> bool + Send + Sync>) -> BoxFut<'a, Result<Vec<u8>>> {
        Box::pin(async move {
            let node = self.node().ok_or_else(|| anyhow!(crate::NO_RETICULUM))?;
            let key: PublicKey = peer.parse().map_err(|_| anyhow!("not a device id"))?;
            let wait = if path == crate::group_serving::WINDOW { WINDOW_TIMEOUT } else { Duration::from_secs(30) };
            let still = &*still;
            let reply = if linked { node.request_checked(&key, path, &body, wait, still).await? } else { node.request_member_checked(&key, path, &body, wait, still).await? };
            if let Some(why) = reply.strip_prefix(b"error: ") {
                bail!("{}", String::from_utf8_lossy(why));
            }
            Ok(reply)
        })
    }

    fn group_send_checked<'a>(&'a self, rid: [u8; 64], payload: Vec<u8>, still: Arc<dyn Fn() -> bool + Send + Sync>) -> BoxFut<'a, Result<()>> {
        Box::pin(async move {
            let node = self.node().ok_or_else(|| anyhow!(crate::NO_RETICULUM))?;
            node.send_lxmf_checked(&rid, &payload, &*still).await.map(|_| ())
        })
    }

    fn group_hops<'a>(&'a self, rid: [u8; 64]) -> BoxFut<'a, Option<u8>> {
        Box::pin(async move { self.node()?.member_hops(&rid).await })
    }

    fn verify_rns(&self, key: &str, dest: &str, sig: &str) -> bool {
        match (key.parse::<PublicKey>(), cache_rns::dest_from_hex(dest), unhex(sig)) {
            (Ok(k), Some(d), Some(s)) => cache_rns::check_vouch_destination(&k, &d, &s),
            _ => false,
        }
    }

    fn rns_info(&self) -> Option<(String, String)> {
        self.rns.read().unwrap().as_ref().map(|r| (r.dest_hex.clone(), r.sig_hex.clone()))
    }

    fn learn_rns(&self, peer: &str, dest: &str, sig: &str) -> bool {
        let (Ok(key), Some(d), Some(sig)) = (peer.parse::<PublicKey>(), cache_rns::dest_from_hex(dest), unhex(sig)) else {
            return false;
        };
        if self.rns.read().unwrap().is_none() || !cache_rns::check_vouch_destination(&key, &d, &sig) {
            return false;
        }
        self.peers.lock().unwrap().insert(peer.to_string(), Some(cache_rns::dest_hex(&d)));
        self.push_peers();
        true
    }

    fn set_entry_points(&self, entries: Vec<EntryPoint>) {
        let all: Vec<cache_rns::EntryPoint> = entries.iter().map(to_rns).collect();
        *self.entries.lock().unwrap() = all.clone();
        let caps: Vec<(String, u64)> = entries.iter().map(|e| (e.id.clone(), e.cap_bytes)).collect();
        *self.entry_caps.lock().unwrap() = caps.clone();
        if let Some(n) = self.node() {
            n.set_entry_points(if self.ip_allowed.load(Ordering::Relaxed) { &all } else { &[] });
            n.set_entry_caps(&caps);
        }
    }

    fn over_cap(&self, peer: &str, size: u64) -> bool {
        if !self.reached_over_rns(peer) {
            return false;
        }
        let Some((k, n)) = peer.parse::<PublicKey>().ok().zip(self.node()) else { return false };
        match n.via(&k) {
            Some(Via::Entry(id)) => n.entry_cap(&id).is_some_and(|c| size > c),
            _ => false,
        }
    }

    fn entry_status(&self) -> Vec<EntryStatus> {
        let Some(n) = self.node() else { return Vec::new() };
        n.entry_status()
            .into_iter()
            .map(|(id, st, checked)| {
                let state = match st {
                    cache_rns::EntryState::Off => "off",
                    cache_rns::EntryState::Connecting => "connecting",
                    cache_rns::EntryState::Connected => "connected",
                    cache_rns::EntryState::NotAnswering => "not_answering",
                    cache_rns::EntryState::NothingHeard => "nothing_heard",
                };
                EntryStatus { id, state, checked }
            })
            .collect()
    }

    fn announce_location(&self, fix: Option<(f64, f64, f64, u64)>) {
        let fix = fix.map(|(lat, lon, accuracy_m, at_ms)| cache_rns::announce_policy::LocationFix { lat, lon, accuracy_m, at_ms });
        self.schedule.lock().unwrap().location(fix, std::time::Instant::now(), crate::now_ms());
    }

    fn ip_allowed(&self) -> bool { self.ip_allowed.load(Ordering::Relaxed) }

    fn set_metered(&self, on: bool) {
        self.metered.store(on, Ordering::Relaxed);
        if let Some(r) = self.rns.read().unwrap().as_ref() {
            r.node.set_metered(on);
        }
    }

    fn set_ingress_control(&self, on: bool) {
        self.ingress_control.store(on, Ordering::Relaxed);
    }

    fn set_entry_roaming(&self, on: bool) {
        self.entry_roaming.store(on, Ordering::Relaxed);
    }

    fn set_relay(&self, on: bool) -> BoxFut<'_, Result<()>> {
        Box::pin(async move {
            let _one = self.restart_gate.lock().await;
            if self.relay.swap(on, Ordering::Relaxed) == on || self.rns.read().unwrap().is_none() {
                return Ok(());
            }
            // The transport identity is part of how the node is built: it starts again with or without it.
            self.restart_locked().await
        })
    }

    fn set_ip_allowed(&self, on: bool) -> BoxFut<'_, Result<()>> {
        Box::pin(async move {
            // Serialize policy requests, but apply a denial before waiting for an unrelated
            // node restart. node() must fence a retained IP-capable node immediately.
            let _policy = self.ip_policy_gate.lock().await;
            self.ip_allowed.store(on, Ordering::Relaxed);
            let _one = self.restart_gate.lock().await;
            if on {
                // Enabling IP must not break a healthy Bluetooth carrier before candidate auth.
                // Restore configured discovery and entries on the same node, including a node
                // initially launched while IP was denied. Repeated enables are idempotent.
                let wifi=self.start_args.lock().unwrap().as_ref()
                    .is_some_and(|a|a.interfaces.iter().any(|i|matches!(i,Iface::WifiAuto)));
                let node={let mut rns=self.rns.write().unwrap();rns.as_mut().map(|r|{r.may_have_ip=true;r.node.clone()})};
                if let Some(node)=node {
                    if wifi {node.ensure_wifi_auto()?;}
                    node.set_entry_points(&self.entries.lock().unwrap());
                }
            } else {
                // Permission loss still revokes IP links/routes and old callbacks immediately.
                // Recheck after the gate: a launch may have published since denial, or shutdown
                // may have taken the node. Retained start_args alone must never resurrect it.
                let needs_restart=self.rns.read().unwrap().as_ref().is_some_and(|r|r.may_have_ip);
                // The test block's TCP listeners and connections are not detached one by one: a node that has them starts again.
                // Otherwise only the IP interfaces (Wi-Fi auto, entry points) leave the running node, which keeps its Bluetooth links.
                let test_tcp=self.start_args.lock().unwrap().as_ref()
                    .is_some_and(|a|a.interfaces.iter().any(|i|matches!(i,Iface::TcpListen(_)|Iface::TcpConnect(_))));
                if needs_restart && test_tcp {self.restart_locked().await?;}
                else if needs_restart {
                    let node={let mut rns=self.rns.write().unwrap();rns.as_mut().map(|r|{r.may_have_ip=false;r.node.clone()})};
                    if let Some(node)=node {node.detach_ip();}
                }
            }
            Ok(())
        })
    }

    #[cfg(any(target_os = "android", target_os = "ios", feature = "bluetooth"))]
    fn bluetooth_status(&self) -> Result<crate::transport::BluetoothStatus> {
        let state = self.bluetooth.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut status = crate::transport::BluetoothStatus {
            supported: true,
            backend: Some(cache_rns::bluetooth::backend_name()),
            ..Default::default()
        };
        if let Some(session) = &state.session {
            status.handle = Some(session.handle());
            #[cfg(all(target_os = "linux", feature = "linux-bluetooth"))]
            {
                let health = session.health();
                status.peers = health.peers;
                status.ready = Some(health.ready);
                status.terminal = health.terminal;
                status.health_message = health.message;
                status.gatt = Some(health.gatt);
                status.advertising = Some(health.advertising);
                status.discovery = Some(health.discovery);
                status.l2cap = Some(health.l2cap);
            }
            #[cfg(not(all(target_os = "linux", feature = "linux-bluetooth")))]
            {
                status.peers = session.peers();
                status.ready = session.ready();
                status.health_message = session.error();
                status.terminal = status.health_message.is_some();
            }
        }
        Ok(status)
    }

    #[cfg(any(target_os = "android", target_os = "ios", feature = "bluetooth"))]
    fn bluetooth_start(&self) -> Result<u64> {
        let mut state = self.bluetooth.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        state.wanted = true;
        self.ensure_bluetooth(&mut state)
    }

    #[cfg(any(target_os = "android", target_os = "ios", feature = "bluetooth"))]
    fn bluetooth_stop(&self) {
        let mut state = self.bluetooth.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        state.wanted = false;
        state.session.take();
    }

    fn allow(&self, peer: &str) {
        self.peers.lock().unwrap().entry(peer.to_string()).or_insert(None);
        self.push_peers();
    }

    fn set_former(&self, ids: &[String]) {
        *self.former.lock().unwrap() = ids.to_vec();
        if let Some(n) = self.node() {
            n.set_former(&self.former_keys());
        }
    }

    fn disallow(&self, peer: &str) {
        self.peers.lock().unwrap().remove(peer);
        self.last_via.lock().unwrap().1.remove(peer);
        self.rns_files.lock().unwrap().remove(peer);
        self.push_peers();
    }

    /// A file is fetched over Reticulum ([`cache_rns::blobs`]), from the providers in turn, into the store; a transfer cut
    /// resumes from the windows already verified.
    ///
    /// Stall: the engine drops a transfer that reports no progress for 20 s, but over Reticulum progress comes once per 16 MiB
    /// window. So Reticulum gets its own stall timeout rather than finer progress (which would need a change to the window
    /// protocol): a window may take up to [`WINDOW_TIMEOUT`] (120 s, which a 16 MiB window needs about 140 KB/s to meet), and
    /// while it is in flight the stream repeats the verified byte count every few seconds so the engine's 20 s rule does not
    /// fire. A dead link ends the window with an error at the timeout at the latest; the next round resumes from what the
    /// store holds.
    fn fetch<'a>(&'a self, store: &'a Store, hash: Hash, providers: Vec<String>) -> BoxFut<'a, Result<BoxStream<FetchEvent>>> {
        Box::pin(async move {
            let node = self.node().ok_or_else(|| anyhow!("Reticulum is not running"))?;
            let keys: Vec<PublicKey> = providers.iter().filter_map(|p| p.parse().ok()).collect();
            Ok(Box::pin(RnsFetch::start(node, store.clone(), hash, keys, self.rns_files.clone())) as BoxStream<FetchEvent>)
        })
    }

    fn pairing_open(&self, name: String, kind: Option<String>, single_link: bool, group_invites_only: bool) -> BoxFut<'_, Result<()>> {
        Box::pin(async move {
            let mut node = self.node().ok_or_else(|| anyhow!("Nearby linking needs Reticulum, which is not running on this device"))?;
            if node.nearby().pool_used_up() {
                self.restart().await?;
                node = self.node().ok_or_else(|| anyhow!("Reticulum did not come back"))?;
            }
            let mode = if group_invites_only {
                cache_rns::PairPageMode::GroupInvites
            } else if single_link {
                cache_rns::PairPageMode::SingleLink
            } else {
                cache_rns::PairPageMode::Any
            };
            node.pair_open_scoped(cache_rns::PairSelf { name, kind }, mode).await
        })
    }

    fn skew_clock(&self, ms: u64) {
        if let Some(n) = self.node() {
            n.nearby().skew_clock(ms);
        }
    }

    fn pairing_close(&self) -> BoxFut<'_, ()> {
        Box::pin(async move {
            if let Some(n) = self.node() {
                n.pair_close().await;
            }
        })
    }

    fn nearby_list(&self) -> Value {
        let devices: Vec<Value> = self
            .node()
            .map(|n| n.pair_list())
            .unwrap_or_default()
            .into_iter()
            .map(|d| json!({"id": d.id, "name": d.name, "kind": d.kind, "via": match d.via {
                Via::Wifi => "wifi", Via::Bluetooth => "bluetooth", _ => "reticulum",
            }}))
            .collect();
        json!({"devices": devices})
    }

    fn nearby_state(&self) -> Value {
        let Some(n) = self.node() else {
            return json!({"state": "idle", "name": null, "kind": null, "words": [], "reason": null});
        };
        let s = n.pair_status();
        json!({"state": s.state, "name": s.name, "kind": s.kind, "words": s.words.map(|w| w.to_vec()).unwrap_or_default(), "reason": s.reason})
    }

    fn nearby_link(&self, id: String, name: String, kind: Option<String>) -> BoxFut<'_, Result<()>> {
        Box::pin(async move {
            let node = self.node().ok_or_else(|| anyhow!("Nearby linking needs Reticulum, which is not running on this device"))?;
            node.pair_link(&id, cache_rns::PairSelf { name, kind }).await
        })
    }

    fn nearby_answer(&self, ok: bool) -> BoxFut<'_, Result<()>> {
        Box::pin(async move {
            let node = self.node().ok_or_else(|| anyhow!("Nearby linking needs Reticulum, which is not running on this device"))?;
            node.pair_answer(ok).await
        })
    }

    fn network_change(&self) -> BoxFut<'_, ()> {
        {let mut routes=self.last_via.lock().unwrap();routes.0=Arc::new(());}
        self.rns_files.lock().unwrap().clear();
        Box::pin(async move {
            if let Some(n) = self.node() {n.network_changed();let _=n.announce().await;}
        })
    }

    fn shutdown(&self) -> BoxFut<'_, ()> {
        Box::pin(async move {
            let _one = self.restart_gate.lock().await;
            self.bluetooth_stop();
            let rns = self.rns.write().unwrap().take();
            if let Some(rns) = rns {
                let _ = tokio::task::spawn_blocking(move || rns.node.stop_and_join()).await;
            }
            if let Some(args) = self.start_args.lock().unwrap().as_mut() {
                // Keep the carrier settings for queued policy changes, but
                // give up the callback that holds the sync engine alive.
                args.serve.take();
            }
        })
    }
}

/// A file fetched over Reticulum: a task running [`blobs::fetch`] (each provider in turn), reporting into a channel. Dropping
/// the stream ends the task; the windows verified so far stay in the store.
struct RnsFetch {
    rx: mpsc::Receiver<FetchEvent>,
    task: tokio::task::JoinHandle<()>,
}

// A process-wide bound shared by engines: two terminal failure records per minute,
// no per-frame logs, identifiers, error text, peer maps, callbacks or extra drain.
#[derive(Default)]
struct FailureLimit { since: Option<std::time::Instant>, used: u8 }
impl FailureLimit {
    fn admit(&mut self, now: std::time::Instant) -> bool {
        if self.since.is_none_or(|t| now.duration_since(t) >= Duration::from_secs(60)) {
            self.since = Some(now);
            self.used = 0;
        }
        if self.used >= 2 { return false; }
        self.used += 1;
        true
    }
}
static FAILURE_LIMIT: Mutex<FailureLimit> = Mutex::new(FailureLimit { since: None, used: 0 });
static FAILURE_SUPPRESSED: AtomicU64 = AtomicU64::new(0);

fn failure_line(f: blobs::WindowFailure, suppressed: u64) -> String {
    let ask = match f.ask_class { None => 0, Some(cache_rns::Speed::Slow) => 1, Some(cache_rns::Speed::Medium) => 2, Some(cache_rns::Speed::Fast) => 3 };
    // Remote serve class is absent from the wire: unknown, never inferred from local ask class.
    format!("rns_file_failure reason={} phase={} ask_class={ask} serve_class=0 start_chunk={} end_chunk={} verified_bytes={} elapsed_ms={} suppressed={suppressed}",
        f.kind as u8, f.phase as u8, f.start_chunk, f.end_chunk, f.verified_bytes, f.elapsed_ms)
}

fn say_fetch_failure(f: blobs::WindowFailure) {
    let admitted = FAILURE_LIMIT.try_lock().ok().is_some_and(|mut l| l.admit(std::time::Instant::now()));
    if admitted {
        crate::say(&failure_line(f, FAILURE_SUPPRESSED.swap(0, Ordering::Relaxed)));
    } else {
        FAILURE_SUPPRESSED.fetch_add(1, Ordering::Relaxed);
    }
}

/// Store skips may advance `have` without any transport response. Only a new
/// imported window with its carried reply clocks is fresh authenticated progress.
fn rns_window_progress(peer:&str,completed:&mut u64,f:&blobs::Fetched)->FetchEvent {
    let new_window=f.windows>*completed;
    *completed=(*completed).max(f.windows);
    match (new_window,f.reply_at,f.reply_wall_ms) {
        (true,Some(at),Some(at_ms))=>FetchEvent::Verified {
            peer:peer.into(),bytes:f.have,at,at_ms,
            verified_at:tokio::time::Instant::now(),verified_at_ms:crate::now_ms(),
            via:f.via.as_ref().map(|v|receipt_via(Some(v))).filter(|v|!v.is_empty()),
        },
        _=>FetchEvent::Progress(f.have),
    }
}

impl RnsFetch {
    fn start(node: Arc<RnsNode>, store: Store, hash: Hash, providers: Vec<PublicKey>,owners:RnsFileOwners) -> RnsFetch {
        let (tx, rx) = mpsc::channel(32);
        let task = tokio::spawn(async move {
            let have = Arc::new(AtomicU64::new(0));
            let mut last = String::from("no linked device could be reached over Reticulum");
            let mut slow = false;
            let mut over = false;
            for peer in providers {
                let (h, t2) = (have.clone(), tx.clone());
                let source_peer=peer.to_string();
                let binding=Arc::new(());
                // Only this provider future owns the live claim. The map and
                // reply callback retain no strong lifetime after it ends.
                let active=Arc::new(());
                {let mut owners=owners.lock().unwrap();owners.insert(source_peer.clone(),RnsFileOwner{owner:node.cached_contact_owner(&peer),binding:binding.clone(),active:Arc::downgrade(&active)});}
                let reply_owners=owners.clone();
                let mut completed_windows=0;
                let mut failure = None;
                let res = {
                    let fetch = blobs::fetch_diagnosed(&node, &peer, &store, hash, WINDOW_TIMEOUT, move |f| {
                        if f.windows>completed_windows {
                            if let Some(owner)=&f.reply_owner {
                                let mut owners=reply_owners.lock().unwrap();
                                if let Some(current)=owners.get_mut(&source_peer).filter(|current|Arc::ptr_eq(&current.binding,&binding)) {current.owner=Some(owner.clone());}
                            }
                        }
                        h.store(f.have, Ordering::Relaxed);
                        let _ = t2.try_send(rns_window_progress(&source_peer,&mut completed_windows,f));
                    }, &mut failure);
                    tokio::pin!(fetch);
                    let mut beat = tokio::time::interval(HEARTBEAT);
                    loop {
                        tokio::select! {
                            r = &mut fetch => break r,
                            _ = beat.tick() => {
                                let _ = tx.try_send(FetchEvent::Progress(have.load(Ordering::Relaxed)));
                            }
                        }
                    }
                };
                drop(active);
                match res {
                    Ok(f) => {
                        let _ = tx.send(FetchEvent::Progress(f.size)).await;
                        return;
                    }
                    Err(e) => {
                        let not_found = blobs::is_not_found(&e);
                        // The failure fields are filled on this path too (kind NotFound, the window asked).
                        say_fetch_failure(failure.unwrap_or(blobs::WindowFailure { verified_bytes: have.load(Ordering::Relaxed), ..Default::default() }));
                        if not_found {
                            let _ = tx.send(FetchEvent::NotFound { peer: peer.to_string() }).await;
                        }
                        slow |= blobs::is_too_slow(&e);
                        over |= blobs::is_over_cap(&e);
                        last = format!("{e:#}");
                    }
                }
            }
            // Every device that could not carry it said the link is too slow (or this end did): the file waits, it did not fail.
            // A device that holds it back for the entry point's cap says so (the file waits for Wi-Fi), whatever else was said.
            let _ = tx.send(if over { FetchEvent::OverCap(last) } else if slow { FetchEvent::Waiting(last) } else { FetchEvent::Failed(last) }).await;
        });
        RnsFetch { rx, task }
    }
}

impl Stream for RnsFetch {
    type Item = FetchEvent;
    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<FetchEvent>> {
        self.rx.poll_recv(cx)
    }
}

impl Drop for RnsFetch {
    fn drop(&mut self) {
        self.task.abort();
    }
}

/// A differences request ([`crate::delta::DiffAsk`]) whose page is held to `cap` bytes: its `max` is the smaller of what the asker
/// asked for and the cap. A body that is not that JSON is left as it is (the engine answers it "full").
fn cap_page(body: &[u8], cap: usize) -> Vec<u8> {
    let Ok(mut v) = serde_json::from_slice::<Value>(body) else { return body.to_vec() };
    let Some(o) = v.as_object_mut() else { return body.to_vec() };
    let max = o.get("max").and_then(|m| m.as_u64()).map_or(cap, |m| (m as usize).min(cap));
    o.insert("max".into(), json!(max));
    serde_json::to_vec(&v).unwrap_or_else(|_| body.to_vec())
}

/// What the Reticulum node asks of the engine.
struct Serving {
    serve: Arc<dyn Serve>,
}

impl Handler for Serving {
    fn connector_changed(&self,observed:std::time::Instant){self.serve.clone().connector_changed(observed);}
    fn group_reachable(&self) {
        self.serve.group_reachable();
    }
    fn authenticated_contact(&self,peer:PublicKey,via:Option<Via>,observed:std::time::Instant) {
        self.serve.authenticated_contact_at(&peer.to_string(),via.as_ref().map(|v|receipt_via(Some(v))).filter(|v|!v.is_empty()),observed);
    }
    fn request(&self, asker: Asker, path: &str, body: Vec<u8>) -> RnsFut<Result<Vec<u8>>> {
        let serve = self.serve.clone();
        let path = path.to_string();
        Box::pin(async move {
            if matches!(path.as_str(), PATH_INDEX | PATH_SUMMARY | PATH_DIFF | PATH_NOTICE | PATH_SECRETS | PATH_ENTRIES)
                && !serve.linked_sync()
            {
                bail!("Linked sync is disabled for this run");
            }
            match path.as_str() {
                PATH_INDEX | PATH_SECRETS => {
                    let Asker::Linked(peer) = asker else { bail!("not a linked device") };
                    let peer = peer.to_string();
                    let ask = if path == PATH_SECRETS { Ask::Secrets } else { Ask::Index };
                    let reply = serve.clone().answer(peer.clone(), ask).await;
                    if ask == Ask::Index {
                        // A peer asking means it may have changes too: compare soon.
                        serve.asked(&peer);
                    }
                    Ok(reply)
                }
                PATH_ENTRIES => {
                    // The list holds passphrases: a linked device only, and asking for it does not start a round.
                    let Asker::Linked(peer) = asker else { bail!("not a linked device") };
                    Ok(serve.clone().answer(peer.to_string(), Ask::Entries).await)
                }
                PATH_SUMMARY | PATH_DIFF => {
                    let Asker::Linked(peer) = asker else { bail!("not a linked device") };
                    let peer = peer.to_string();
                    let what = if path == PATH_SUMMARY { Delta::Summary } else { Delta::Diff };
                    let reply = serve.clone().answer_delta(peer.clone(), what, body).await;
                    if what == Delta::Summary {
                        // Asking means it may have changes too, as with the whole list.
                        serve.asked(&peer);
                    }
                    Ok(reply)
                }
                PATH_NOTICE => {
                    let Asker::Linked(peer) = asker else { bail!("not a linked device") };
                    Ok(serve.notice(&peer.to_string(), &body))
                }
                PATH_GROUP_JOIN => {
                    // An open path: the joiner is not linked and is not yet a member. The engine checks the code or the invite.
                    let peer = match asker {
                        Asker::Linked(p) | Asker::Member(p) => p.to_string(),
                        Asker::Unlinked => String::new(),
                    };
                    serve.clone().group_request(peer, false, path, body).await
                }
                PATH_GROUP_IDENTITY | PATH_GROUP_ADD | PATH_GROUP_INVITE | PATH_GROUP_NOTICE | PATH_GROUP_KEY | PATH_GROUP_GONE | PATH_GROUP_LEAVE | PATH_GROUP_REQ | PATH_GROUP_PLACE | cache_rns::GROUP_ROSTER_PATH => {
                    // A linked device, or a member of a group that is not linked (the node lets only these through, and members only
                    // on the group paths; the identity and add paths are for linked devices alone, which the engine checks).
                    let (peer, linked) = match asker {
                        Asker::Linked(p) => (p, true),
                        Asker::Member(p) => (p, false),
                        Asker::Unlinked => bail!("not a linked device"),
                    };
                    serve.clone().group_request(peer.to_string(), linked, path, body).await
                }
                PATH_PAIR => {
                    // Not a linked device yet: a short link code's pairing; the hello names its device key and carries that key's signature over the
                    // Reticulum destination it comes from, so what is stored for it is its own.
                    let refuse = |why: &str| Ok(json!({"ok": false, "error": why}).to_string().into_bytes());
                    let Ok(v) = serde_json::from_slice::<Value>(&body) else { return refuse("not a pairing hello") };
                    // A short link code's pairing: `{secret, hello}`, every check made by the engine (the code being shown, the
                    // secret, the signature).
                    if v.get("secret").is_some() {
                        return Ok(serve.clone().pair_short(body).await);
                    }
                    // A hello with no secret is the old pairing of a CACHE1- link code, which this Cache no longer takes.
                    refuse("This link code is from an older Cache; ask for a new one")
                }
                _ => bail!("unknown path"),
            }
        })
    }

    /// What this end's class for the asker's link allows ([`cache_rns::Speed`]), on top of what [`Handler::request`] answers: the
    /// whole file list is not given over a Slow link (it waits for a faster one), and a page of differences is no bigger than the
    /// class carries. The asker is told so even if it is a build that does not check its own class.
    fn request_at(&self, asker: Asker, speed: cache_rns::Speed, path: &str, body: Vec<u8>) -> RnsFut<Result<Vec<u8>>> {
        let linked = matches!(asker, Asker::Linked(_));
        if linked && path == PATH_INDEX && speed == cache_rns::Speed::Slow {
            return Box::pin(async { Err(anyhow::Error::new(TooSlow)) });
        }
        let body = if linked && path == PATH_DIFF { cap_page(&body, self.serve.page_cap(speed_of(speed))) } else { body };
        self.request(asker, path, body)
    }

    #[cfg(feature = "test-hooks")]
    fn refuse_blobs(&self) -> bool {
        self.serve.test_refuse_blobs()
    }

    fn refused_over_cap(&self, peer: PublicKey, hash: Hash) {
        self.serve.refused_over_cap(&peer.to_string(), &hash.to_string());
    }

    fn answered_missing(&self, peer: PublicKey, hash: Hash) {
        self.serve.clone().answered_missing(&peer.to_string(), &hash.to_string());
    }

    fn blob_access(&self, peer: PublicKey, hash: Hash, speed: cache_rns::Speed) -> blobs::Access {
        self.serve.blob_access(&peer.to_string(), &hash.to_string(), speed_of(speed))
    }

    fn group_data(&self, asker: Asker, route: cache_rns::GroupRoute, path: &str, body: Vec<u8>) -> RnsFut<Result<cache_rns::GroupReply>> {
        self.serve.clone().group_data(asker, route, path.to_owned(), body)
    }

    #[cfg(feature = "test-hooks")]
    fn test_serve_speed(&self, speed: cache_rns::Speed) -> cache_rns::Speed {
        self.serve.test_serve_speed(speed)
    }

    fn lxmf_message(&self, message_id: [u8; 32], _from_rid: cache_rns::Rid, from_dev: PublicKey, payload: Vec<u8>) {
        self.serve.clone().group_lxmf(message_id, from_dev.to_string(), payload);
    }

    fn notify(&self, from: PublicKey, _body: Vec<u8>) {
        self.serve.asked(&from.to_string());
    }

    fn reachable(&self, peer: PublicKey) {
        self.serve.reachable(&peer.to_string());
    }

    fn link_closed(&self, peer: PublicKey, reason: &str, open_secs: Option<u64>, rtt_ms: Option<u64>) {
        self.serve.link_closed(&peer.to_string(), reason, open_secs, rtt_ms);
    }

    fn links_lost(&self) {
        self.serve.links_lost();
    }

    fn link_event(&self, peer: Option<PublicKey>, head: &str, tail: &str) {
        self.serve.link_event(peer.map(|p| p.to_string()).as_deref(), head, tail);
    }

    fn route_moved(&self, peer: PublicKey, now: &str, was: &str, from: cache_rns::RouteFrom) {
        self.serve.route_moved(&peer.to_string(), now, was, from.text());
    }

    fn blobs_ready(&self) -> bool {
        self.serve.blobs_ready()
    }

    fn served(&self, peer: PublicKey, hash: Hash, end: u64) {
        self.serve.served(&peer.to_string(), &hash.to_string(), end);
    }

    fn pair_linked(&self, peer: PublicKey, name: String, destination: cache_rns::DestinationHash, sig: Vec<u8>) {
        self.serve.nearby_linked(&peer.to_string(), &name, &cache_rns::dest_hex(&destination), &hex(&sig));
    }

    fn group_invite_ready(&self, r: cache_rns::InviteReady) {
        self.serve.group_invite_ready(crate::transport::GroupInviteReady {
            inviter: r.inviter,
            id: r.info.id,
            group: r.info.group,
            roster: r.info.roster,
            name: r.info.name,
            members: r.info.members,
            from: r.info.from,
            words: r.words,
            peer: r.peer.to_string(),
            peer_dest: cache_rns::dest_hex(&r.peer_dest),
            peer_name: r.peer_name,
            key: r.key,
        });
    }
}

#[cfg(test)]
#[path = "../tests/support/transport_route_health.rs"]
mod route_health_tests;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_status_words_for_a_links_interface() {
        assert_eq!(receipt_via(Some(&Via::Bluetooth)), "bluetooth");
        assert_eq!(receipt_via(Some(&Via::Wifi)), "wifi");
        assert_eq!(receipt_via(Some(&Via::Entry("e1".into()))), "entry:e1");
        assert_eq!(receipt_via(Some(&Via::Other)), "reticulum");
    }

    #[test]
    fn file_failure_log_has_only_fixed_codes_and_counts() {
        let f = blobs::WindowFailure { kind: blobs::WindowFailureKind::ProviderRefusal,
            phase: blobs::RequestPhase::Unknown, ask_class: Some(cache_rns::Speed::Medium),
            start_chunk: 0, end_chunk: 1024, verified_bytes: 0, elapsed_ms: 45 };
        assert_eq!(failure_line(f, 3), "rns_file_failure reason=5 phase=0 ask_class=2 serve_class=0 start_chunk=0 end_chunk=1024 verified_bytes=0 elapsed_ms=45 suppressed=3");
        let largest = blobs::WindowFailure { start_chunk: u64::MAX, end_chunk: u64::MAX,
            verified_bytes: u64::MAX, elapsed_ms: u64::MAX, ..f };
        assert!(failure_line(largest, u64::MAX).len() <= 384);
        assert!(failure_line(Default::default(), 0).contains("reason=0 phase=0 ask_class=0 serve_class=0"));
    }

    #[test]
    fn file_failure_log_allows_two_records_per_minute_without_waiting() {
        let mut limit = FailureLimit::default();
        let now = std::time::Instant::now();
        assert!(limit.admit(now));
        assert!(limit.admit(now));
        assert!(!limit.admit(now));
        assert!(!limit.admit(now + Duration::from_secs(59)));
        assert!(limit.admit(now + Duration::from_secs(60)));
        assert!(limit.admit(now + Duration::from_secs(61)));
        assert!(!limit.admit(now + Duration::from_secs(61)));
    }

    #[cfg(any(target_os = "android", target_os = "ios", feature = "bluetooth"))]
    #[test]
    fn start_reopens_a_failed_session_but_keeps_a_healthy_one() {
        // (handle, failed)
        let mut slot: Option<(u64, bool)> = None;
        let mut next = 0u64;
        let mut start = |slot: &mut Option<(u64, bool)>| {
            reuse_or_open_session(slot, |s| s.1, |s| s.0, || { next += 1; Ok((next, false)) }).unwrap()
        };
        let first = start(&mut slot);
        assert_eq!(start(&mut slot), first, "a healthy or still-starting session is reused");
        slot.as_mut().unwrap().1 = true; // BlueZ went away: the session's open or adapter failed
        let second = start(&mut slot);
        assert_ne!(second, first, "a failed session is replaced by a fresh one");
        assert_eq!(slot, Some((second, false)));
        assert_eq!(start(&mut slot), second);
        // A failing reopen leaves no stale session to be handed out again.
        slot.as_mut().unwrap().1 = true;
        assert!(reuse_or_open_session(&mut slot, |s| s.1, |s| s.0, || Err(anyhow!("no adapter"))).is_err());
        assert!(slot.is_none());
    }

    #[cfg(all(feature = "bluetooth", not(all(target_os = "linux", feature = "linux-bluetooth"))))]
    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn bluetooth_restart_replaces_callbacks_but_an_explicit_stop_wins() {
        use std::future::Future;
        let dir = tempfile::tempdir().unwrap();
        let key = SecretKey::generate();
        let client = MultiTransport::new(key.public().to_string(), []);
        let store = Store::open(&dir.path().join("store"), cache_store::Options::default()).unwrap();
        client.start_rns(key, &store, Arc::new(Unreached), vec![], false).await.unwrap();
        let first = client.bluetooth_start().unwrap();
        client.restart().await.unwrap();
        let second = client.bluetooth_status().unwrap().handle.expect("requested Bluetooth is restored after the node restarts");
        assert_ne!(first, second);
        assert!(cache_rns::bluetooth::android_bridge(first).is_none());

        let mut restarting = Box::pin(client.restart());
        {
            let mut context = std::task::Context::from_waker(std::task::Waker::noop());
            assert!(restarting.as_mut().poll(&mut context).is_pending());
        }
        assert!(cache_rns::bluetooth::android_bridge(second).is_none(), "old callbacks revoked before restart's delay");
        client.bluetooth_stop();
        restarting.await.unwrap();
        assert!(client.bluetooth_status().unwrap().handle.is_none(), "an explicit stop during restart must not be undone");
        client.shutdown().await;
    }

    /// The engine's class and cache_rns's are two types (cache_rns is not built everywhere); they must say the same.
    #[test]
    fn the_two_classes_agree() {
        for (mine, theirs) in [(Speed::Slow, cache_rns::Speed::Slow), (Speed::Medium, cache_rns::Speed::Medium), (Speed::Fast, cache_rns::Speed::Fast)] {
            assert_eq!(speed_of(theirs), mine);
            assert_eq!(rns_speed_of(mine), theirs);
            assert_eq!(mine.as_str(), theirs.as_str());
            for size in [0, 1, 4096, 8 * 1024 + 1, 10 * 1024 * 1024, 10 * 1024 * 1024 + 1, 1 << 40] {
                assert_eq!(mine.carries_file(size), theirs.carries_file(size), "{mine:?} {size}");
            }
        }
        assert_eq!(crate::transport::TOO_SLOW_TEXT, cache_rns::speed::TOO_SLOW_TEXT);
    }

    #[test]
    fn a_page_is_held_to_the_cap_and_never_raised() {
        let body = serde_json::to_vec(&json!({"share": "s", "c": 1})).unwrap();
        let v: Value = serde_json::from_slice(&cap_page(&body, 4096)).unwrap();
        assert_eq!(v["max"], 4096);
        let body = serde_json::to_vec(&json!({"share": "s", "c": 1, "max": 1000})).unwrap();
        let v: Value = serde_json::from_slice(&cap_page(&body, 4096)).unwrap();
        assert_eq!(v["max"], 1000, "an asker may ask for less");
        let body = serde_json::to_vec(&json!({"share": "s", "c": 1, "max": 9_999_999})).unwrap();
        let v: Value = serde_json::from_slice(&cap_page(&body, 4096)).unwrap();
        assert_eq!(v["max"], 4096);
        assert_eq!(cap_page(b"not json", 4096), b"not json");
    }

    /// A Serve that must never be reached: an unknown path has to be refused before the engine is asked anything.
    struct Unreached;

    impl Serve for Unreached {
        fn pair_short(self: Arc<Self>, _: Vec<u8>) -> BoxFut<'static, Vec<u8>> {
            panic!("pair_short reached")
        }
        fn answer(self: Arc<Self>, _: String, _: Ask) -> BoxFut<'static, Vec<u8>> {
            panic!("answer reached")
        }
        fn answer_delta(self: Arc<Self>, _: String, _: Delta, _: Vec<u8>) -> BoxFut<'static, Vec<u8>> {
            panic!("answer_delta reached")
        }
        fn asked(&self, _: &str) {
            panic!("asked reached")
        }
        fn nearby_linked(&self, _: &str, _: &str, _: &str, _: &str) {
            panic!("nearby_linked reached")
        }
    }

    /// The node hands the app Handler any path it has no store for (such as the blob path); the Handler must answer a path it
    /// does not know with an error, which cache_rns sends to the asker as an `error: ...` reply.
    #[tokio::test]
    async fn unknown_path_is_refused() {
        let serving = Serving { serve: Arc::new(Unreached) };
        let linked = Asker::Linked(SecretKey::generate().public());
        for asker in [linked, Asker::Unlinked] {
            for path in [blobs::BLOB_PATH, "/no/such/path", ""] {
                let r = serving.request(asker, path, b"body".to_vec()).await;
                let e = r.expect_err(&format!("path {path:?} must be refused"));
                assert_eq!(e.to_string(), "unknown path");
            }
        }
    }

    /// A Serve that answers a linked device's `cache.entries` with a marker.
    struct Lists;

    impl Serve for Lists {
        fn pair_short(self: Arc<Self>, _: Vec<u8>) -> BoxFut<'static, Vec<u8>> {
            panic!("pair_short reached")
        }
        fn answer(self: Arc<Self>, _: String, ask: Ask) -> BoxFut<'static, Vec<u8>> {
            assert_eq!(ask, Ask::Entries);
            Box::pin(async { b"the list".to_vec() })
        }
        fn answer_delta(self: Arc<Self>, _: String, _: Delta, _: Vec<u8>) -> BoxFut<'static, Vec<u8>> {
            panic!("answer_delta reached")
        }
        fn asked(&self, _: &str) {
            panic!("asking for the entry points is not asking for the file list: no round is woken")
        }
        fn nearby_linked(&self, _: &str, _: &str, _: &str, _: &str) {
            panic!("nearby_linked reached")
        }
    }

    /// `cache.entries` is answered to a linked device only: a device that is not linked is refused before the engine is asked
    /// anything (the list holds passphrases).
    #[tokio::test]
    async fn the_entry_points_are_answered_only_to_a_linked_device() {
        let unreached = Serving { serve: Arc::new(Unreached) };
        let e = unreached.request(Asker::Unlinked, PATH_ENTRIES, b"ask".to_vec()).await.expect_err("an unlinked device is refused");
        assert_eq!(e.to_string(), "not a linked device");
        let lists = Serving { serve: Arc::new(Lists) };
        let linked = Asker::Linked(SecretKey::generate().public());
        assert_eq!(lists.request(linked, PATH_ENTRIES, b"ask".to_vec()).await.unwrap(), b"the list");
    }

    /// A new link can be saved before the periodic path finder runs. Its first sync must discover the stored destination,
    /// rather than failing and waiting for a later timer or manual retry.
    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn first_request_finds_an_uncached_reticulum_path() {
        let dir = tempfile::tempdir().unwrap();
        let (ka, kb) = (SecretKey::generate(), SecretKey::generate());
        let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        let server = RnsNode::start(RnsConfig {
            device: kb.clone(),
            interfaces: vec![Iface::TcpListen(format!("127.0.0.1:{port}"))],
            peers: vec![(ka.public(), Some(cache_rns::destination_for(&ka).unwrap()))],
            wifi_group: None,
            paths: vec![PATH_ENTRIES.into()],
            open_paths: vec![],
            max_bytes: MAX_INDEX as u64,
            blobs: None,
            pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
        }, Arc::new(Serving { serve: Arc::new(Lists) })).await.unwrap();
        let client = MultiTransport::new(ka.public().to_string(), []);
        let store = Store::open(&dir.path().join("store"), cache_store::Options::default()).unwrap();
        client.start_rns(ka, &store, Arc::new(Unreached), vec![Iface::TcpConnect(format!("127.0.0.1:{port}"))], false).await.unwrap();
        let node = client.node().unwrap();
        node.set_path_every(Duration::from_secs(3600));
        // Let the empty peer list's initial path scan complete before adding the peer. No periodic scan can satisfy the test.
        tokio::time::sleep(Duration::from_millis(500)).await;
        let dest = server.destination();
        client.allow(&kb.public().to_string());
        assert!(client.learn_rns(&kb.public().to_string(), &cache_rns::dest_hex(&dest), &hex(&cache_rns::vouch_destination(&kb, &dest))));
        assert!(!node.reachable(&kb.public()), "the first request starts without a cached path");
        let closed = AtomicU32::new(0);
        let result = tokio::time::timeout(Duration::from_secs(15), client.ask(&kb.public().to_string(), Ask::Entries, &closed)).await;
        node.stop();
        server.stop();
        let (body, via) = result.expect("the first request discovers a path without a timer or Sync now").unwrap();
        assert_eq!(body, b"the list");
        assert_eq!(via, "reticulum");
    }

    /// Losing IP permission takes the entry points off the running node and leaves the node (and a link over any other interface)
    /// alone: the same node answers afterwards, and the entry point is attached again when IP returns.
    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn losing_ip_detaches_the_entry_points_without_restarting_the_node() {
        let dir = tempfile::tempdir().unwrap();
        let (ka, kb, kc) = (SecretKey::generate(), SecretKey::generate(), SecretKey::generate());
        let free = || std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        let (port_entry, port_other) = (free(), free());
        let server = |key: &SecretKey, port: u16| {
            let cfg = RnsConfig {
                device: key.clone(),
                interfaces: vec![Iface::TcpListen(format!("127.0.0.1:{port}"))],
                peers: vec![(ka.public(), Some(cache_rns::destination_for(&ka).unwrap()))],
                wifi_group: None,
                paths: vec![PATH_ENTRIES.into()],
                open_paths: vec![],
                max_bytes: MAX_INDEX as u64,
                blobs: None,
                pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
            };
            async move { RnsNode::start(cfg, Arc::new(Serving { serve: Arc::new(Lists) })).await.unwrap() }
        };
        let (via_entry, via_other) = (server(&kb, port_entry).await, server(&kc, port_other).await);
        let client = MultiTransport::new(ka.public().to_string(), []);
        let store = Store::open(&dir.path().join("store"), cache_store::Options::default()).unwrap();
        let entry = cache_rns::EntryPoint { id: "e1".into(), host: "127.0.0.1".into(), port: port_entry, network_name: None, passphrase: None, on: true };
        client.start_rns(ka, &store, Arc::new(Unreached), vec![Iface::Entry(entry)], false).await.unwrap();
        let node = client.node().unwrap();
        // A second carrier the node does not count as IP (a stand-in for Bluetooth): attached by the test hook, not as an entry point.
        node.attach_tcp_client(&format!("127.0.0.1:{port_other}"));
        for (key, server) in [(&kb, &via_entry), (&kc, &via_other)] {
            client.allow(&key.public().to_string());
            let dest = server.destination();
            assert!(client.learn_rns(&key.public().to_string(), &cache_rns::dest_hex(&dest), &hex(&cache_rns::vouch_destination(key, &dest))));
        }
        let closed = AtomicU32::new(0);
        let (entry_peer, other_peer) = (kb.public().to_string(), kc.public().to_string());
        for peer in [&entry_peer, &other_peer] {
            let r = tokio::time::timeout(Duration::from_secs(20), client.ask(peer, Ask::Entries, &closed)).await.expect("linked before IP is lost").unwrap();
            assert_eq!(r.0, b"the list");
        }

        client.set_ip_allowed(false).await.unwrap();
        let now = client.node().expect("the node still answers with IP denied");
        assert!(Arc::ptr_eq(&node, &now), "losing IP does not start the node again");
        assert!(client.entry_status().is_empty(), "the entry point is detached");
        let r = tokio::time::timeout(Duration::from_secs(20), client.ask(&other_peer, Ask::Entries, &closed)).await.expect("the other link carries on").unwrap();
        assert_eq!(r.0, b"the list");

        client.set_ip_allowed(true).await.unwrap();
        assert!(Arc::ptr_eq(&node, &client.node().unwrap()), "regaining IP does not start the node again");
        assert_eq!(client.entry_status().len(), 1, "the entry point is attached again");
        node.stop();
        via_entry.stop();
        via_other.stop();
    }
}

#[cfg(test)]
mod rns_fetch_progress_tests {
    use super::*;
    use n0_future::StreamExt;
    use std::sync::Condvar;
    struct HeldProvider {entered:tokio::sync::Notify,gate:(Mutex<bool>,Condvar)}
    impl HeldProvider {
        fn release(&self){*self.gate.0.lock().unwrap()=true;self.gate.1.notify_all();}
    }
    impl Handler for HeldProvider {
        fn request(&self,_:Asker,_:&str,_:Vec<u8>)->RnsFut<Result<Vec<u8>>>{Box::pin(async{bail!("unexpected fixture path")})}
        fn notify(&self,_:PublicKey,_:Vec<u8>){}
        fn blobs_ready(&self)->bool {
            self.entered.notify_one();
            let open=self.gate.0.lock().unwrap();drop(self.gate.1.wait_while(open,|open|!*open).unwrap());true
        }
    }
    struct Pair {server:Arc<RnsNode>,client:Arc<RnsNode>,provider:Arc<HeldProvider>}
    impl Drop for Pair {fn drop(&mut self){self.provider.release();self.server.stop();self.client.stop();}}

    #[test]
    fn repeated_windows_and_missing_reply_clocks_never_fabricate_verified_progress() {
        let mut completed=0;let mut f=blobs::Fetched{have:16384,..Default::default()};
        assert!(matches!(rns_window_progress("peer",&mut completed,&f),FetchEvent::Progress(16384)));
        f.windows=1;f.have=32768;f.reply_wall_ms=Some(7);
        assert!(matches!(rns_window_progress("peer",&mut completed,&f),FetchEvent::Progress(32768)));
        f.reply_at=Some(tokio::time::Instant::now());
        assert!(matches!(rns_window_progress("peer",&mut completed,&f),FetchEvent::Progress(32768)),"late clock on a repeated callback is not a new window");
        f.windows=2;f.have=49152;
        assert!(matches!(rns_window_progress("peer",&mut completed,&f),FetchEvent::Verified{bytes:49152,at_ms:7,..}));
        f.skipped+=1;f.have=65536;
        for _ in 0..2 {assert!(matches!(rns_window_progress("peer",&mut completed,&f),FetchEvent::Progress(65536)),"cached skip retains old reply metadata");}
        f.windows=3;f.reply_wall_ms=None;
        assert!(matches!(rns_window_progress("peer",&mut completed,&f),FetchEvent::Progress(65536)),"missing wall clock is never replaced with now");
    }

    #[tokio::test(flavor="multi_thread",worker_threads=4)]
    async fn cached_verified_ranges_are_progress_until_a_real_authenticated_window_reply() {
        let dirs=(tempfile::tempdir().unwrap(),tempfile::tempdir().unwrap());
        let source=Store::open(dirs.0.path(),Default::default()).unwrap();let target=Store::open(dirs.1.path(),Default::default()).unwrap();
        let data:Vec<u8>=(0..48*1024).map(|n|(n%251) as u8).collect();let hash=source.add_bytes(&data).unwrap().hash;
        for (start,end) in [(0,16),(32,48)] {
            let ranges=cache_store::ChunkRanges::from(cache_store::ChunkNum(start)..cache_store::ChunkNum(end));
            let proof=source.encode_ranges_to_vec(&hash,&ranges).unwrap();target.import_ranges(&hash,&ranges,&proof).unwrap();
        }
        let (ka,kb)=(SecretKey::generate(),SecretKey::generate());
        let port=std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        let cfg=|key:&SecretKey,other:&SecretKey,interface:Iface,store:&Store|RnsConfig {
            device:key.clone(),interfaces:vec![interface],peers:vec![(other.public(),Some(cache_rns::destination_for(other).unwrap()))],
            wifi_group:None,paths:vec![],open_paths:vec![],max_bytes:4*1024*1024,blobs:Some(store.clone()),pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
        };
        let provider=Arc::new(HeldProvider{entered:tokio::sync::Notify::new(),gate:(Mutex::new(false),Condvar::new())});
        let server=Arc::new(RnsNode::start(cfg(&ka,&kb,Iface::TcpListen(format!("127.0.0.1:{port}")),&source),provider.clone()).await.unwrap());
        let client=Arc::new(RnsNode::start(cfg(&kb,&ka,Iface::TcpConnect(format!("127.0.0.1:{port}")),&target),provider.clone()).await.unwrap());
        let pair=Pair{server,client,provider};
        tokio::time::timeout(Duration::from_secs(20),async {
            while !pair.client.reachable(&ka.public()) {pair.server.announce().await.unwrap();tokio::time::sleep(Duration::from_millis(50)).await;}
        }).await.unwrap();
        let mut stream=RnsFetch::start(pair.client.clone(),target.clone(),hash,vec![ka.public()],Arc::default());
        let first=tokio::time::timeout(Duration::from_secs(5),async {
            loop {let event=stream.next().await.unwrap();if matches!(&event,FetchEvent::Progress(n)|FetchEvent::Verified{bytes:n,..} if *n>0){break event;}}
        }).await.unwrap();
        tokio::time::timeout(Duration::from_secs(20),pair.provider.entered.notified()).await.unwrap();
        let mut while_held=vec![first];while let Ok(event)=stream.rx.try_recv(){while_held.push(event);}
        let released=tokio::time::Instant::now();pair.provider.release();
        let mut after=Vec::new();tokio::time::timeout(Duration::from_secs(10),async {while let Some(event)=stream.next().await {after.push(event);}}).await.unwrap();
        assert_eq!(target.get_bytes(&hash).unwrap(),data);assert!(matches!(target.status(&hash).unwrap(),cache_store::Status::Complete{..}));
        assert!(matches!(while_held.first(),Some(FetchEvent::Progress(16384))),"local prefix must not claim an authenticated reply: {while_held:?}");
        assert!(!while_held.iter().any(|e|matches!(e,FetchEvent::Verified{..})));
        let verified:Vec<_>=after.iter().filter_map(|e|if let FetchEvent::Verified{bytes,at,verified_at,..}=e {Some((*bytes,*at,*verified_at))}else{None}).collect();
        assert_eq!(verified.len(),1,"only the newly imported middle window is a fresh reply: {after:?}");
        assert_eq!(verified[0].0,32768);assert!(verified[0].1>=released);assert!(verified[0].2>=verified[0].1);
        assert!(after.iter().any(|e|matches!(e,FetchEvent::Progress(49152))),"cached tail retains old reply metadata but must stay plain progress");
    }
}

#[cfg(test)]
mod measurement_owner_tests {
    use super::*;
    use n0_future::StreamExt;

    struct MeasurementAnswer {refuse:bool}
    impl Serve for MeasurementAnswer {
        fn pair_short(self:Arc<Self>,_:Vec<u8>)->BoxFut<'static,Vec<u8>>{panic!("no pairing in node-owner control")}
        fn answer(self:Arc<Self>,_:String,what:Ask)->BoxFut<'static,Vec<u8>>{assert!(matches!(what,Ask::Entries));Box::pin(async{b"answer".to_vec()})}
        fn answer_delta(self:Arc<Self>,_:String,_:Delta,_:Vec<u8>)->BoxFut<'static,Vec<u8>>{panic!("no request in node-owner control")}
        fn asked(&self,_:&str){}
        #[cfg(feature="test-hooks")]
        fn test_refuse_blobs(&self)->bool{self.refuse}
        fn nearby_linked(&self,_:&str,_:&str,_:&str,_:&str){panic!("no pairing in node-owner control")}
    }

    #[tokio::test(flavor="multi_thread",worker_threads=4)]
    async fn a_completed_refused_file_cannot_promote_a_historical_attachment() {
        async fn transport(_dir:&std::path::Path,key:&SecretKey)->Arc<MultiTransport> {
            MultiTransport::new(key.public().to_string(),[])
        }
        let a=tempfile::tempdir().unwrap();let b=tempfile::tempdir().unwrap();let ka=SecretKey::generate();let kb=SecretKey::generate();
        let client=transport(a.path(),&ka).await;let server=transport(b.path(),&kb).await;
        let destination=Store::open(&a.path().join("store"),Default::default()).unwrap();let source=Store::open(&b.path().join("store"),Default::default()).unwrap();
        let hash=source.add_bytes(&vec![0x42;1024*1024]).unwrap().hash;
        let peer=kb.public().to_string();let other=ka.public().to_string();
        client.allow(&peer);server.allow(&other);
        server.start_rns(kb.clone(),&source,Arc::new(MeasurementAnswer{refuse:true}),vec![Iface::TcpListen("127.0.0.1:0".into())],false).await.unwrap();
        let address=server.node().unwrap().tcp_listen_addresses()[0];
        client.start_rns(ka.clone(),&destination,Arc::new(MeasurementAnswer{refuse:false}),vec![Iface::TcpConnect(address.to_string())],false).await.unwrap();
        for (node,who,key) in [(&client,&peer,&kb),(&server,&other,&ka)] {
            node.allow(who);let dest=cache_rns::destination_for(key).unwrap();
            assert!(node.learn_rns(who,&cache_rns::dest_hex(&dest),&hex(&cache_rns::vouch_destination(key,&dest))));
        }
        client.set_probe_every(Duration::from_secs(3600));let node=client.node().unwrap();
        tokio::time::timeout(Duration::from_secs(10),async {while !node.reachable(&kb.public()) {server.node().unwrap().announce().await.unwrap();tokio::time::sleep(Duration::from_millis(25)).await;}}).await.unwrap();
        assert_eq!(client.ask(&peer,Ask::Entries,&AtomicU32::new(0)).await.unwrap().0,b"answer");
        let mut fetch=RnsFetch::start(node.clone(),destination,hash,vec![kb.public()],client.rns_files.clone());
        let refused=tokio::time::timeout(Duration::from_secs(10),async {
            loop {match fetch.next().await {Some(FetchEvent::Waiting(_))=>break true,None=>break false,_=>{}}}
        }).await.unwrap();assert!(refused,"actual provider refused the real blob window");
        drop(fetch);tokio::task::yield_now().await;
        assert!(client.rns_files.lock().unwrap().get(&peer).is_some_and(|claim|claim.owner.is_some()),"retain actual historical attachment to test its lifetime, not an empty map");
        // The real refused transfer remade its link to refresh the answering
        // end's measurement. There is no longer an active file on its old owner.
        assert!(node.measure(&kb.public(),Duration::from_secs(5)).await.is_ok());
        let before=client.last_via.lock().unwrap().0.clone();let probe=client.probe_route(&peer).await;
        assert!(probe.succeeded(),"real authenticated current contact remains useful: {probe:?}");
        assert!(!client.accept_probe(&peer,&probe),"completed refused file is not an active attachment to supersede");
        assert!(Arc::ptr_eq(&before,&client.last_via.lock().unwrap().0),"historical file claim cannot rotate ordinary metadata/retry affinity");
        client.shutdown().await;server.shutdown().await;
    }

    #[tokio::test]
    async fn a_completed_retired_node_measurement_cannot_reset_the_replacement() {
        let dir=tempfile::tempdir().unwrap();let key=SecretKey::generate();
        let client=MultiTransport::new(key.public().to_string(),[]);let store=Store::open(&dir.path().join("store"),Default::default()).unwrap();
        client.start_rns(key,&store,Arc::new(MeasurementAnswer{refuse:false}),vec![],false).await.unwrap();
        let old=client.node().unwrap();
        assert!(client.current_measurement(&old,true));
        assert!(!client.current_measurement(&old,false));
        // The completed bool carries the original Arc, not just a node-local
        // interface generation (which can be identical on the replacement).
        let old_generation=old.interface_gen();client.restart().await.unwrap();
        let current=client.node().unwrap();assert_eq!(current.interface_gen(),old_generation);
        assert!(!Arc::ptr_eq(&old,&current));
        assert!(!client.current_measurement(&old,true),"a late successful old-node result cannot reset current backoff");
        assert!(client.current_measurement(&current,true));
        client.shutdown().await;
        assert!(!client.current_measurement(&current,true),"stopped node result is not fresh either");
    }
}

#[cfg(test)]
mod contact_affinity_tests {
    use super::*;
    use crate::transport::RouteProbe;
    fn proof(via:&str)->RouteProbe{RouteProbe::observed(Some(via.into()))}
    #[test]
    fn a_first_authenticated_contact_promotes_once_and_a_repeat_keeps_the_file_owner(){
        let (contact,promote)=choose_probe(None,proof("wifi"));
        assert_eq!(promote,Some(Net::Reticulum));assert!(matches!(contact,RouteProbe::Authenticated{file_changed:true,..}));
        let (contact,promote)=choose_probe(Some(Net::Reticulum),proof("wifi"));
        assert_eq!(promote,None);assert!(matches!(contact,RouteProbe::Authenticated{file_changed:false,..}));
    }
    #[test]
    fn a_failed_or_unknown_contact_is_passed_through_untouched(){
        for r in [RouteProbe::Failed,RouteProbe::Unknown,RouteProbe::Idle]{
            let (out,promote)=choose_probe(Some(Net::Reticulum),r.clone());
            assert_eq!(promote,None);assert_eq!(out,r);
        }
    }
}
