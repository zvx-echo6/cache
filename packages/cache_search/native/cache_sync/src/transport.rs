//! The network under the sync engine (1.2 spike, B3): everything the engine needs from it, behind one interface, so a second
//! network (Reticulum) can sit beside iroh without the engine knowing which carried a request.
//!
//! - [`Transport`]: what the engine asks of the network (ask a linked device, pair, fetch a file by hash, the allow list).
//! - [`Serve`]: what the network asks of the engine (answer a linked device, answer a pairing hello).
//! - [`IrohTransport`]: today's iroh code, moved here unchanged: the same protocols, timeouts, messages and gate.

use std::collections::HashSet;
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::Duration;
use std::task::Poll;

use anyhow::{anyhow, Result};
use iroh::{
    endpoint::{AfterHandshakeOutcome, Connection, EndpointHooks, VarInt},
    protocol::{AcceptError, ProtocolHandler, Router},
    Endpoint, EndpointAddr, EndpointId,
};
use cache_store::{Hash, Store};
use iroh_blobs::{
    api::downloader::{DownloadOptions, DownloadProgressItem, Shuffled, SplitStrategy},
    HashAndFormat,
};
use n0_future::{Stream, StreamExt};

use crate::bridge::{theirs, Bridge, BlobsGate};
use crate::{closed_403, closed_code, is_no_space, now_ms, GateState, MAX_INDEX, NO_SPACE, PAIR_ALPN, SYNC_ALPN};

pub type BoxFut<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;
pub type BoxStream<T> = Pin<Box<dyn Stream<Item = T> + Send>>;

/// The three things one linked device asks another.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Ask {
    /// Its index (all shares).
    Index,
    /// The secrets it holds for the asking device.
    Secrets,
    /// Its entry points (the rnsds the person entered, with their passphrases), removals included. Only a linked device is answered.
    Entries,
}

impl Ask {
    fn wire(self) -> &'static [u8] {
        match self {
            Ask::Index => b"index",
            Ask::Secrets => b"secrets",
            Ask::Entries => b"entries",
        }
    }
}

/// The two requests that replace asking for a whole file list (Reticulum only; iroh's `SYNC_ALPN` is as it was).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Delta {
    /// Everything the file list says except the entries, and for each shared folder its epoch, counter and fingerprint.
    Summary,
    /// The changes of one folder after a cursor, in a page (the request is a [`crate::delta::DiffAsk`]).
    Diff,
}

/// The class of a link (design 2b): how fast the path to a linked device is, which decides what is sent over it. A path nothing
/// is known against, and every iroh path, is Fast. Kept apart from cache_rns's own type because cache_rns is not built on every
/// platform; the two agree on the numbers (a test in `rns_transport` says so).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Speed {
    Slow,
    Medium,
    Fast,
}

/// The largest file a Medium link carries.
pub const MEDIUM_MAX_FILE: u64 = 10 * 1024 * 1024;
/// The page of differences on a Slow link (the review of the step 3 plan, and design 2b: pages of 4 KB or less).
pub const SLOW_PAGE_BYTES: usize = 4 * 1024;
/// The page of differences on a Medium link by default (tunable with [`crate::Config::medium_page_bytes`]): about 3 s at the 20 KB/s floor.
pub const MEDIUM_PAGE_BYTES: usize = 64 * 1024;

impl Speed {
    pub fn as_str(self) -> &'static str {
        match self {
            Speed::Slow => "slow",
            Speed::Medium => "medium",
            Speed::Fast => "fast",
        }
    }

    /// A file of `size` bytes may go over a link of this class: any on Fast, up to 10 MiB on Medium, none on Slow (files go there
    /// only inline with their entry when they are 8 KB or less, [`crate::delta::INLINE_MAX`]).
    pub fn carries_file(self, size: u64) -> bool {
        match self {
            Speed::Fast => true,
            Speed::Medium => size <= MEDIUM_MAX_FILE,
            Speed::Slow => false,
        }
    }
}

/// What a link too slow for what was asked fails with: not a failure of the device, the item waits for a faster link.
pub const TOO_SLOW_TEXT: &str = "the connection is too slow for this";

#[derive(Debug)]
pub struct TooSlow;

impl std::fmt::Display for TooSlow {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(TOO_SLOW_TEXT)
    }
}

impl std::error::Error for TooSlow {}

/// Whether `e` is a [`TooSlow`].
pub fn is_too_slow(e: &anyhow::Error) -> bool {
    e.chain().any(|c| c.downcast_ref::<TooSlow>().is_some())
}

/// One step of a file fetch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FetchEvent {
    /// Verified bytes held so far.
    Progress(u64),
    /// A completed proof-verified RNS window, with the reply-bound carrier and completion clock.
    Verified {peer:String,bytes:u64,via:Option<String>,at:tokio::time::Instant,at_ms:u64,verified_at:tokio::time::Instant,verified_at_ms:u64},
    /// The fetch failed; [`NO_SPACE`] for a full disk.
    Failed(String),
    /// The link is too slow for this file (either end's judgment): not a failure, the file waits for a faster link.
    Waiting(String),
    /// The file is bigger than the cap of the entry point the link goes through (either end's judgment): not a failure, it waits
    /// for another way.
    OverCap(String),
}

/// Where a pairing hello goes: the iroh address from the link code, and the Reticulum destination (32 hex characters) when
/// the code carries one.
#[derive(Debug, Clone)]
pub struct PairTarget {
    pub iroh: EndpointAddr,
    pub rns: Option<String>,
}

/// Where one entry point stands, as the network says it ([`Transport::entry_status`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EntryStatus {
    pub id: String,
    /// `"off"`, `"connecting"`, `"connected"`, `"not_answering"` or `"nothing_heard"`.
    pub state: &'static str,
    /// When that was looked at, in ms since the Unix epoch.
    pub checked: u64,
}

/// Internal proposal only; no protocol/status serialization. Commit belongs to engine admission.
#[derive(Debug,Clone)]
pub struct ProbePromotion {pub(crate) ip:bool,pub(crate) epoch:Arc<()>,pub(crate) rns_owner:Option<Arc<()>>}
impl PartialEq for ProbePromotion {fn eq(&self,other:&Self)->bool {
    self.ip==other.ip && Arc::ptr_eq(&self.epoch,&other.epoch) && match (&self.rns_owner,&other.rns_owner){(None,None)=>true,(Some(a),Some(b))=>Arc::ptr_eq(a,b),_=>false}
}}
impl Eq for ProbePromotion {}

/// What the engine knows of the files it is fetching from one device, read when a route probe is decided.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct FileHold {
    /// A transfer from the device has verified nothing for [`crate::STALL`].
    pub stalled: bool,
    /// The device has a file in waiting (held back for the link's speed or an entry point's cap).
    pub waiting: bool,
}

/// A bounded authenticated check. Unknown includes deadlines and local admission failures.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RouteProbe { Connected(Option<String>), Authenticated {via:Option<String>,at:tokio::time::Instant,unix_ms:u64,file_changed:bool,promotion:Option<ProbePromotion>}, Failed, Unknown, Idle }
impl RouteProbe {
    pub(crate) fn succeeded(&self)->bool {matches!(self,Self::Connected(_)|Self::Authenticated{..})}
    pub(crate) fn observed(via:Option<String>)->Self {Self::Authenticated{via,at:tokio::time::Instant::now(),unix_ms:crate::now_ms(),file_changed:false,promotion:None}}
    pub(crate) fn file_change(mut self,changed:bool)->Self {if let Self::Authenticated{file_changed,..}=&mut self{*file_changed=changed;}self}
    pub(crate) fn propose(mut self,ip:bool,epoch:Arc<()>)->Self {if let Self::Authenticated{promotion,..}=&mut self{*promotion=Some(ProbePromotion{ip,epoch,rns_owner:None});}self}
    pub(crate) fn propose_rns(mut self,owner:Arc<()>,epoch:Arc<()>)->Self {if let Self::Authenticated{file_changed,promotion,..}=&mut self{*file_changed=true;*promotion=Some(ProbePromotion{ip:false,epoch,rns_owner:Some(owner)});}self}
    /// Called only after every eligible attempt finished; any uncertainty prevents unreachable.
    #[cfg(any(test,target_os="linux",target_os="android",target_os="ios"))]
    pub(crate) fn completed(a:Self,b:Self)->Self {
        match (a,b) {
            (a @ Self::Authenticated{..},_)|(_,a @ Self::Authenticated{..})=>a,
            (Self::Connected(v),_)|(_,Self::Connected(v))=>Self::Connected(v),
            (Self::Idle,Self::Idle)=>Self::Idle,
            (Self::Failed,Self::Failed|Self::Idle)|(Self::Idle,Self::Failed)=>Self::Failed,
            _=>Self::Unknown,
        }
    }
}


/// What the engine asks of the network.
pub trait Transport: Send + Sync + 'static {
    #[cfg(all(feature="internal-acceptance",any(target_os="linux",target_os="android",target_os="ios")))]
    fn internal_fault_targets(&self)->Vec<Arc<cache_rns::internal_fault::FaultGate>>{Vec::new()}
    /// This device's id (its iroh key), as the engine names devices.
    fn id(&self) -> String;
    /// Asks a linked device; the answer, and how it was reached ("direct", "relay"). If the other device's Gate closed the
    /// connection, `closed` is set to its close code (403 "not linked", 409, 503), whichever step met it.
    fn ask<'a>(&'a self, peer: &'a str, ask: Ask, closed: &'a AtomicU32) -> BoxFut<'a, Result<(Vec<u8>, String)>>;
    fn ask_fast<'a>(&'a self,peer:&'a str,ask:Ask,closed:&'a AtomicU32)->BoxFut<'a,Result<(Vec<u8>,String)>> {
        if self.speed(peer)==Speed::Slow {return Box::pin(async{Err(anyhow::Error::new(TooSlow))});}
        self.ask(peer,ask,closed)
    }
    fn probe_route<'a>(&'a self, _peer:&'a str)->BoxFut<'a,RouteProbe> {
        Box::pin(async { RouteProbe::Unknown })
    }
    fn probe_route_with<'a>(&'a self,peer:&'a str,_file_hold:Box<dyn Fn()->FileHold+Send+Sync+'a>)->BoxFut<'a,RouteProbe>{self.probe_route(peer)}
    fn accept_probe(&self,_peer:&str,_result:&RouteProbe)->bool{true}
    fn learn_contact(&self,_peer:&str,_supported:bool) {}
    /// Sends a pairing hello to the device at `to` (from its link code); its answer.
    fn pair(&self, to: PairTarget, hello: Vec<u8>) -> BoxFut<'_, Result<Vec<u8>>>;
    /// The addresses that go in this device's link code: the iroh address and, when Reticulum runs, its destination (hex).
    fn link_addr(&self) -> BoxFut<'_, (EndpointAddr, Option<String>)>;
    /// This device's Reticulum destination (hex) and the device key's signature over it (hex), when Reticulum runs. What
    /// a pairing and an index carry, so the other device learns where to reach this one.
    fn rns_info(&self) -> Option<(String, String)> {
        None
    }
    /// A linked device's Reticulum destination and signature, as it gave them: stored for use when the signature is the
    /// device's own. False when it is not (or Reticulum is not running on this device).
    fn learn_rns(&self, _peer: &str, _dest: &str, _sig: &str) -> bool {
        false
    }
    /// A summary or differences request to a linked device (`body`: empty for a summary); the answer and how it was reached. Only
    /// where the network can carry it (Reticulum): anywhere else it fails at once, and the engine asks for the whole list.
    fn ask_delta<'a>(&'a self, _peer: &'a str, _what: Delta, _body: Vec<u8>, _closed: &'a AtomicU32) -> BoxFut<'a, Result<(Vec<u8>, String)>> {
        Box::pin(async { Err(anyhow!("not carried on this network")) })
    }
    /// "Folder F is at counter N" (`body`) to a linked device, over Reticulum only: the device that gets it asks for a summary.
    /// Fails at once where the network cannot carry it (iroh: no notices) or the device is not reachable.
    fn send_notice<'a>(&'a self, _peer: &'a str, _body: Vec<u8>) -> BoxFut<'a, Result<()>> {
        Box::pin(async { Err(anyhow!("not carried on this network")) })
    }
    /// Whether the device was last reached over Reticulum and a path to it is known now.
    fn reached_over_rns(&self, _peer: &str) -> bool {
        false
    }
    /// The class of the link to a linked device, for what this device asks of it. iroh paths count as Fast.
    fn speed(&self, _peer: &str) -> Speed {
        Speed::Fast
    }
    /// Measures the link to a linked device now with a small request, and says whether a new link came up since the last call
    /// (a held back item resumes on that when its class now allows it). Nothing over iroh.
    fn measure(&self, _peer: &str) -> BoxFut<'_, bool> {
        Box::pin(async { false })
    }
    /// A number that changes when an interface of this device comes up or goes down (a held back item resumes on that). Nothing
    /// over iroh.
    fn interface_gen(&self) -> u64 {
        0
    }
    /// Tests only: the link to `peer` drops (the next request makes a new one).
    #[cfg(feature = "test-hooks")]
    fn test_relink(&self, _peer: &str) {}
    /// Tests only: another network interface comes up on this device.
    #[cfg(feature = "test-hooks")]
    fn test_attach_iface(&self) {}
    /// Tests only: the hops the routing table gives for the Reticulum destination `dest_hex` (none: no route, or no Reticulum).
    #[cfg(feature = "test-hooks")]
    fn test_route_hops(&self, _dest_hex: &str) -> BoxFut<'_, Option<u8>> {
        Box::pin(async { None })
    }
    /// Pairs with a short link code: finds a path to the Reticulum destination `dest_hex` (a routed path may take a while),
    /// opens a link and sends `body` to its pairing path; the answer. Over Reticulum only: a short code carries no iroh address.
    fn pair_short(&self, _dest_hex: &str, _body: Vec<u8>) -> BoxFut<'_, Result<Vec<u8>>> {
        Box::pin(async { Err(anyhow!(NO_REACH)) })
    }
    /// Whether `sig` (hex) is the device key `key`'s signature over the Reticulum destination `dest` (hex). Stores nothing.
    fn verify_rns(&self, _key: &str, _dest: &str, _sig: &str) -> bool {
        false
    }
    /// Lets iroh reach a device at the address it gave in a pairing (a short code carries none).
    fn learn_iroh(&self, _addr: EndpointAddr) {}
    /// Makes the entry points (rnsds the person entered) the ones listed: on the running network, never a restart. Only Reticulum
    /// has any; elsewhere this does nothing.
    fn set_entry_points(&self, _entries: Vec<crate::entries::EntryPoint>) {}
    /// Whether a file of `size` is more than the entry point `peer` is reached through takes (its cap): the file waits for another way.
    /// False where the device is not reached through an entry point (iroh, Wi-Fi, other Reticulum interfaces) or the entry has no cap.
    fn over_cap(&self, _peer: &str, _size: u64) -> bool {
        false
    }
    /// Where each entry point stands (none where there is no Reticulum).
    fn entry_status(&self) -> Vec<EntryStatus> {
        Vec::new()
    }
    /// Private local scheduling input; never included in a request or announce payload.
    fn announce_location(&self, _fix: Option<(f64, f64, f64, u64)>) {}
    /// Outbound IP permission is independent of whether a local carrier may keep syncing.
    fn ip_allowed(&self) -> bool { true }
    fn set_ip_allowed(&self, _on: bool) -> BoxFut<'_, Result<()>> {
        Box::pin(async { Ok(()) })
    }
    /// Whether this transport includes an actual or portable BLE backend. Availability is reported separately.
    fn bluetooth_supported(&self) -> bool { false }
    fn bluetooth_backend(&self) -> Option<&'static str> { None }
    /// Creates a BLE session. Android starts its GATT adapter separately; iOS/Linux own their backends in Rust.
    fn bluetooth_start(&self) -> Result<u64> {
        Err(anyhow!("Bluetooth peering is not available on this device"))
    }
    /// Revokes native callbacks and detaches the BLE fleet. Idempotent.
    fn bluetooth_stop(&self) {}
    /// The current session, so a platform adapter can notice a Reticulum restart and replace its old callback handle.
    fn bluetooth_handle(&self) -> Option<u64> {
        None
    }
    fn bluetooth_peers(&self) -> usize { 0 }
    fn bluetooth_ready(&self) -> Option<bool> { None }
    fn bluetooth_error(&self) -> Option<String> { None }
    /// Lets a device connect (linked, or about to be).
    fn allow(&self, peer: &str);
    /// Stops letting a device connect.
    fn disallow(&self, peer: &str);
    /// The devices this one used to be linked with and is not linked with now (ids): over Reticulum, one of them that asks is told
    /// "not linked" instead of not being answered at all. The whole list each time. iroh has its own Gate and ignores it.
    fn set_former(&self, _ids: &[String]) {}
    /// Fetches `hash` into `store` from any of `providers`. Dropping the stream ends the fetch; what arrived stays where the
    /// transport keeps partial data and resumes from there. When the stream ends without a failure the whole file is in `store`.
    fn fetch<'a>(&'a self, store: &'a Store, hash: Hash, providers: Vec<String>) -> BoxFut<'a, Result<BoxStream<FetchEvent>>>;
    /// The phone moved between networks: find new paths.
    fn network_change(&self) -> BoxFut<'_, ()>;
    /// For the status: the relay in use and the direct addresses.
    fn addresses(&self) -> (Option<String>, Vec<String>);
    /// The UDP port this device listens on (IPv4).
    fn port(&self) -> Option<u16>;
    /// Stops accepting and closes connections.
    fn shutdown(&self) -> BoxFut<'_, ()>;
    /// Nearby linking: the link-code page opened (this device's name and kind, as it tells a device that asks).
    fn pairing_open(&self, _name: String, _kind: Option<String>) -> BoxFut<'_, Result<()>> {
        Box::pin(async { Err(anyhow!("Nearby linking needs Reticulum, which is not running on this device")) })
    }
    /// Nearby linking: the page closed.
    fn pairing_close(&self) -> BoxFut<'_, ()> {
        Box::pin(async {})
    }
    /// Nearby linking: `{"devices": [{id, name, kind, via}]}`.
    fn nearby_list(&self) -> serde_json::Value {
        serde_json::json!({"devices": []})
    }
    /// Nearby linking: `{state, name, kind, words, reason}`.
    fn nearby_state(&self) -> serde_json::Value {
        serde_json::json!({"state": "idle", "name": null, "kind": null, "words": [], "reason": null})
    }
    /// Nearby linking: Link was tapped on a listed device.
    fn nearby_link(&self, _id: String, _name: String, _kind: Option<String>) -> BoxFut<'_, Result<()>> {
        Box::pin(async { Err(anyhow!("Nearby linking needs Reticulum, which is not running on this device")) })
    }
    /// Tests only: moves the clock Nearby's 60 second and one minute waits run on.
    fn skew_clock(&self, _ms: u64) {}
    /// Nearby linking: Link (`true`) or Cancel on the three words.
    fn nearby_answer(&self, _ok: bool) -> BoxFut<'_, Result<()>> {
        Box::pin(async { Err(anyhow!("Nearby linking needs Reticulum, which is not running on this device")) })
    }
}

/// What a person is told when a short code's other device cannot be reached.
pub const NO_REACH: &str = "Could not reach the other device. Check both are on the same network, or connected to the internet through the same hub.";

/// What the network asks of the engine.
pub trait Serve: Send + Sync + 'static {
    fn connector_changed(self:Arc<Self>,_observed:std::time::Instant) {}
    /// Already authenticated by the transport, never an announcement.
    fn contact_allowed(&self,_peer:&str)->bool{false}
    fn authenticated_contact(&self,_peer:&str,_via:Option<String>) {}
    fn authenticated_contact_at(&self,peer:&str,via:Option<String>,_observed:std::time::Instant){self.authenticated_contact(peer,via);}
    /// A pairing hello from `peer` (any device, not linked yet): the answer to send back.
    fn pair_hello(&self, peer: &str, hello: &[u8]) -> Vec<u8>;
    /// A pairing request over Reticulum with a short link code's secret (`{secret, hello}`): the answer to send back.
    fn pair_short(self: Arc<Self>, body: Vec<u8>) -> BoxFut<'static, Vec<u8>>;
    /// A linked device asks (it holds the link, so this confirms it): the answer to send back.
    fn answer(self: Arc<Self>, peer: String, ask: Ask) -> BoxFut<'static, Vec<u8>>;
    /// A linked device asks for a summary or differences: the answer to send back.
    fn answer_delta(self: Arc<Self>, peer: String, what: Delta, body: Vec<u8>) -> BoxFut<'static, Vec<u8>>;
    /// The most one page of differences may carry over a link of class `speed` (the asker may ask for less).
    fn page_cap(&self, speed: Speed) -> usize {
        match speed {
            Speed::Fast => crate::delta::PAGE_BYTES,
            Speed::Medium => MEDIUM_PAGE_BYTES,
            Speed::Slow => SLOW_PAGE_BYTES,
        }
    }
    /// A window of the file `hash` is about to be served to `peer` over a link of class `speed`: false when this file's kind may
    /// not go over it (the big kinds on a Medium link).
    fn blob_allowed(&self, _peer: &str, _hash: &str, _speed: Speed) -> bool {
        true
    }
    /// A window of the file `hash` was refused to `peer`: the file is bigger than the cap of the entry point its route comes in through.
    fn refused_over_cap(&self, _peer: &str, _hash: &str) {}
    /// Tests only: every window is refused as too slow.
    #[cfg(feature = "test-hooks")]
    fn test_refuse_blobs(&self) -> bool {
        false
    }
    /// After an index answer has been taken: the asking device may have changes too.
    fn asked(&self, peer: &str);
    /// A Reticulum link to or from a linked device closed (cache_rns says why): the app's log says it.
    fn link_closed(&self, _peer: &str, _reason: &str, _open_secs: Option<u64>, _rtt_ms: Option<u64>) {}
    /// A linked device's route over Reticulum now goes through another entry point or interface (`from`: what taught it).
    fn route_moved(&self, _peer: &str, _now: &str, _was: &str, _from: &str) {}
    /// A linked device says a folder changed (`body`: [`crate::delta::Notice`]); the answer to send back.
    fn notice(&self, _peer: &str, _body: &[u8]) -> Vec<u8> {
        b"ok".to_vec()
    }
    /// A linked device is reachable again over Reticulum.
    fn reachable(&self, _peer: &str) {}
    /// A linked device asked for a window of the blob `hash`: the byte just past the window.
    fn served(&self, _peer: &str, _hash: &str, _end: u64) {}
    /// Whether the file store may be served over Reticulum yet.
    fn blobs_ready(&self) -> bool {
        true
    }
    /// A Nearby link both people confirmed, with the other device's destination and signature (hex): keep it.
    fn nearby_linked(&self, peer: &str, name: &str, dest: &str, sig: &str);
}

/// Refuses every connection from a key that is not linked, except on the linking protocol (which wants the one-time code).
#[derive(Debug)]
struct Gate {
    allowed: Arc<RwLock<HashSet<EndpointId>>>,
    state: Arc<GateState>,
    #[cfg(all(feature="internal-acceptance",any(target_os="linux",target_os="android",target_os="ios")))]
    fault:Option<Arc<cache_rns::internal_fault::FaultGate>>,
}

impl EndpointHooks for Gate {
    #[cfg(all(feature="internal-acceptance",any(target_os="linux",target_os="android",target_os="ios")))]
    fn internal_datagram(&self,receive:bool,bytes:usize,accepted:bool)->bool{
        if let Some(gate)=&self.fault {if accepted{gate.observe_accepted(bytes);false}else{gate.drop_bytes(receive,bytes)}}else{false}
    }
    async fn after_handshake<'a>(&'a self, conn: &'a Connection) -> AfterHandshakeOutcome {
        if conn.alpn() == PAIR_ALPN || self.allowed.read().map(|a| a.contains(&conn.remote_id())).unwrap_or(false) {
            AfterHandshakeOutcome::accept()
        } else {
            let r = self.state.refusal(now_ms());
            AfterHandshakeOutcome::Reject { error_code: VarInt::from_u32(r.code()), reason: r.reason().to_vec() }
        }
    }
}

fn unambiguous_path(conn:&Connection)->Option<String> {
    let mut class=None;
    for path in conn.paths().iter() {
        let next=if path.is_relay(){"relay"}else{"direct"};
        if class.is_some_and(|old|old!=next){return None;}class=Some(next);
    }
    class.map(str::to_string)
}
async fn reply_path<T>(conn:&Connection,work:impl Future<Output=T>)->(T,Option<String>) {
    let mut changes=conn.path_events();
    let before=unambiguous_path(conn);
    tokio::pin!(work);
    let (answer,changed)=tokio::select! {biased;
        _=changes.next()=> (work.await,true),
        answer=&mut work=>(answer,false),
    };
    let after=unambiguous_path(conn);
    let queued=std::future::poll_fn(|cx|Poll::Ready(!matches!(Pin::new(&mut changes).poll_next(cx),Poll::Pending))).await;
    (answer,if !changed && !queued && before==after {after}else{None})
}

fn valid_contact_reply(body:&[u8])->bool {body==b"ok"}

fn failed_iroh_connection(error:&iroh::endpoint::ConnectionError)->RouteProbe {
    use iroh::endpoint::ConnectionError as E;
    match error {
        E::LocallyClosed|E::CidsExhausted=>RouteProbe::Unknown,
        E::VersionMismatch|E::TransportError(_)|E::ConnectionClosed(_)|E::ApplicationClosed(_)|E::Reset|E::TimedOut=>RouteProbe::Failed,
    }
}

/// iroh: the network Cache has used since 1.0.
pub struct IrohTransport {
    ip_policy: crate::ip_policy::IpPolicy,
    endpoint: Endpoint,
    /// Addresses given in a pairing (a short link code has none), for iroh to connect with later.
    known: iroh::address_lookup::MemoryLookup,
    allowed: Arc<RwLock<HashSet<EndpointId>>>,
    router: Mutex<Option<Router>>,
    contact_unsupported:Mutex<HashSet<String>>,
    #[cfg(all(feature="internal-acceptance",any(target_os="linux",target_os="android",target_os="ios")))]
    fault:Option<Arc<cache_rns::internal_fault::FaultGate>>,
    /// The iroh-blobs view that files are served from and downloaded into (see [`crate::bridge`]).
    bridge: Arc<Bridge>,
}

impl IrohTransport {
    /// Binds the endpoint from `builder` (its options set by the caller), with the gate fed by `allowed` and `gate`.
    pub(crate) async fn bind(
        builder: iroh::endpoint::Builder,
        allowed: impl IntoIterator<Item = String>,
        gate: Arc<GateState>,
        bridge: Arc<Bridge>,
    ) -> Result<Arc<IrohTransport>> {
        let allowed: Arc<RwLock<HashSet<EndpointId>>> =
            Arc::new(RwLock::new(allowed.into_iter().filter_map(|p| p.parse().ok()).collect()));
        #[cfg(all(feature="internal-acceptance",any(target_os="linux",target_os="android",target_os="ios")))]
        let fault=cache_rns::internal_fault::FaultGate::new(cache_rns::internal_fault::Kind::IrohIp);
        let endpoint = builder.hooks(Gate { allowed: allowed.clone(), state: gate,
            #[cfg(all(feature="internal-acceptance",any(target_os="linux",target_os="android",target_os="ios")))]
            fault:fault.clone(),
        }).bind().await.map_err(|e| anyhow!("could not start networking: {e}"))?;
        let known = iroh::address_lookup::MemoryLookup::new();
        if let Ok(l) = endpoint.address_lookup() {
            l.add(known.clone());
        }
        Ok(Arc::new(IrohTransport { ip_policy: Default::default(), endpoint, known, allowed, router: Mutex::new(None), contact_unsupported:Mutex::new(HashSet::new()),
            #[cfg(all(feature="internal-acceptance",any(target_os="linux",target_os="android",target_os="ios")))]
            fault,
            bridge }))
    }

    /// The iroh address for a link code (waits a few seconds for the endpoint to be online).
    pub(crate) async fn iroh_addr(&self) -> EndpointAddr {
        if self.ip_policy.allowed() {
            let _ = tokio::time::timeout(Duration::from_secs(5), self.endpoint.online()).await;
        }
        self.endpoint.addr()
    }

    /// Starts accepting: the blob protocol from `store`, pairing and sync answered by `serve`.
    pub fn serve(&self, store: &Store, serve: Arc<dyn Serve>) {
        self.bridge.set_store(store.clone());
        let router = Router::builder(self.endpoint.clone())
            .accept(iroh_blobs::ALPN, BlobsGate(self.bridge.clone()))
            .accept(PAIR_ALPN, PairProto(serve.clone()))
            .accept(SYNC_ALPN, SyncProto(serve))
            .spawn();
        *self.router.lock().unwrap() = Some(router);
    }
}

impl Transport for IrohTransport {
    #[cfg(all(feature="internal-acceptance",any(target_os="linux",target_os="android",target_os="ios")))]
    fn internal_fault_targets(&self)->Vec<Arc<cache_rns::internal_fault::FaultGate>>{self.fault.iter().cloned().collect()}
    fn learn_contact(&self,peer:&str,supported:bool) {
        let mut unsupported=self.contact_unsupported.lock().unwrap();
        if supported {unsupported.remove(peer);}else{unsupported.insert(peer.into());}
    }
    fn probe_route<'a>(&'a self,peer:&'a str)->BoxFut<'a,RouteProbe> {
        Box::pin(async move {
            if !self.ip_policy.allowed(){return RouteProbe::Idle;}
            if self.contact_unsupported.lock().unwrap().contains(peer){return RouteProbe::Unknown;}
            self.ip_policy.run(async move {
                let Ok(id)=peer.parse::<EndpointId>() else{return Ok(RouteProbe::Unknown);};
                let conn=match self.endpoint.connect(id,SYNC_ALPN).await {
                    Ok(conn)=>conn,
                    Err(iroh::endpoint::ConnectError::Connecting{source:iroh::endpoint::ConnectingError::ConnectionError{source,..},..})|Err(iroh::endpoint::ConnectError::Connection{source,..})=>return Ok(failed_iroh_connection(&source)),
                    Err(_)=>return Ok(RouteProbe::Unknown),
                };
                let (answer,via)=reply_path(&conn,async {
                    let (mut send,mut recv)=conn.open_bi().await.map_err(|_|())?;
                    send.write_all(b"contact").await.map_err(|_|())?;
                    send.finish().map_err(|_|())?;
                    // Exact bounded application-auth reply. Legacy unknown-verb Index is never accepted.
                    recv.read_to_end(2).await.map_err(|e|{if matches!(e,iroh::endpoint::ReadToEndError::TooLong){self.learn_contact(peer,false);}})
                }).await;
                let result=match answer {
                    Ok(body) if valid_contact_reply(&body)=>RouteProbe::observed(via),
                    Ok(_)=>{self.learn_contact(peer,false);RouteProbe::Unknown},
                    Err(_)=>conn.close_reason().as_ref().map(failed_iroh_connection).unwrap_or(RouteProbe::Unknown),
                };
                // Do not close a possibly pooled connection belonging to another metadata operation.
                Ok(result)
            }).await.unwrap_or(RouteProbe::Unknown)
        })
    }
    fn id(&self) -> String {
        self.endpoint.id().to_string()
    }

    fn ask<'a>(&'a self, peer: &'a str, ask: Ask, closed: &'a AtomicU32) -> BoxFut<'a, Result<(Vec<u8>, String)>> {
        Box::pin(self.ip_policy.run(async move {
            // The close code of the other device's Gate, whichever step meets it (at connect the text carries it; at write or read
            // only the error's source does).
            let seen = |e: &(dyn std::error::Error + 'static)| {
                // 403 is the one that can unlink; any other close code of the Gate only says why this try failed.
                let c = if closed_403(e) { Some(403) } else { closed_code(e) };
                if let Some(c) = c {
                    closed.store(c, Ordering::Relaxed);
                }
            };
            let id: EndpointId = peer.parse().map_err(|_| anyhow!("bad device key"))?;
            let conn = tokio::time::timeout(Duration::from_secs(30), self.endpoint.connect(id, SYNC_ALPN))
                .await
                .map_err(|_| anyhow!("not reachable"))?
                .map_err(|e| {
                    seen(&e);
                    anyhow!("not reachable: {e}")
                })?;
            let (answer,via)=reply_path(&conn,async {
            let (mut send, mut recv) = conn.open_bi().await.map_err(|e| {
                seen(&e);
                anyhow!("{e}")
            })?;
            send.write_all(ask.wire()).await.map_err(|e| {
                seen(&e);
                anyhow!("{e}")
            })?;
            send.finish().map_err(|e| anyhow!("{e}"))?;
            let (wait, limit, late) = match ask {
                Ask::Index => (120, MAX_INDEX, "timed out reading the file list"),
                Ask::Secrets => (30, 1024 * 1024, "timed out reading the keys"),
                Ask::Entries => (30, 4 * 1024 * 1024, "timed out reading the entry points"),
            };
            let bytes = tokio::time::timeout(Duration::from_secs(wait), recv.read_to_end(limit))
                .await
                .map_err(|_| anyhow!(late))?
                .map_err(|e| {
                    seen(&e);
                    anyhow!("{e}")
                })?;
            Ok::<_,anyhow::Error>(bytes)
            }).await;
            conn.close(0u32.into(), b"done");
            Ok((answer?,via.unwrap_or_default()))
        }))
    }

    fn pair(&self, to: PairTarget, hello: Vec<u8>) -> BoxFut<'_, Result<Vec<u8>>> {
        Box::pin(self.ip_policy.run(async move {
            let conn = tokio::time::timeout(Duration::from_secs(45), self.endpoint.connect(to.iroh, PAIR_ALPN))
                .await
                .map_err(|_| anyhow!("the other device did not answer"))?
                .map_err(|e| anyhow!("could not reach the other device: {e}"))?;
            let (mut send, mut recv) = conn.open_bi().await.map_err(|e| anyhow!("{e}"))?;
            send.write_all(&hello).await.map_err(|e| anyhow!("{e}"))?;
            send.finish().map_err(|e| anyhow!("{e}"))?;
            let bytes = recv.read_to_end(4096).await.map_err(|e| anyhow!("{e}"))?;
            conn.close(0u32.into(), b"done");
            Ok(bytes)
        }))
    }

    fn link_addr(&self) -> BoxFut<'_, (EndpointAddr, Option<String>)> {
        Box::pin(async move { (self.iroh_addr().await, None) })
    }

    fn learn_iroh(&self, addr: EndpointAddr) {
        self.known.add_endpoint_info(addr);
    }

    fn allow(&self, peer: &str) {
        if let Ok(k) = peer.parse::<EndpointId>() {
            self.allowed.write().unwrap().insert(k);
        }
    }

    fn disallow(&self, peer: &str) {
        if let Ok(k) = peer.parse::<EndpointId>() {
            self.allowed.write().unwrap().remove(&k);
        }
    }

    fn fetch<'a>(&'a self, store: &'a Store, hash: Hash, providers: Vec<String>) -> BoxFut<'a, Result<BoxStream<FetchEvent>>> {
        Box::pin(self.ip_policy.run(async move {
            let providers: Vec<EndpointId> = providers.iter().filter_map(|p| p.parse().ok()).collect();
            let strategy = if providers.len() > 1 { SplitStrategy::Split } else { SplitStrategy::None };
            // Downloads land in the bridge's view; when one is whole it is moved into `store`.
            self.bridge.set_store(store.clone());
            let view = self.bridge.view().await?;
            let dl = view.downloader(&self.endpoint);
            let stream = dl
                .download_with_opts(DownloadOptions::new(HashAndFormat::raw(theirs(&hash)), Shuffled::new(providers), strategy))
                .stream()
                .await
                .map_err(|e| anyhow!("{e}"))?;
            let failed = Arc::new(std::sync::atomic::AtomicBool::new(false));
            let failed2 = failed.clone();
            let events = stream.filter_map(move |item| match item {
                DownloadProgressItem::Progress(n) => Some(FetchEvent::Progress(n)),
                DownloadProgressItem::Error(e) => {
                    failed2.store(true, Ordering::Relaxed);
                    Some(FetchEvent::Failed(if is_no_space(&e) { NO_SPACE.to_string() } else { format!("{e}") }))
                }
                DownloadProgressItem::DownloadError => {
                    failed2.store(true, Ordering::Relaxed);
                    Some(FetchEvent::Failed("the transfer stopped".into()))
                }
                _ => None,
            });
            let bridge = self.bridge.clone();
            let land = n0_future::stream::once_future(async move {
                if failed.load(Ordering::Relaxed) {
                    return None;
                }
                match bridge.land(hash).await {
                    Ok(()) => None,
                    Err(e) => Some(FetchEvent::Failed(if is_no_space(e.as_ref()) { NO_SPACE.to_string() } else { format!("{e:#}") })),
                }
            })
            .filter_map(|x| x);
            Ok(self.ip_policy.stream(Box::pin(events.chain(land)) as BoxStream<FetchEvent>))
        }))
    }

    fn ip_allowed(&self) -> bool { self.ip_policy.allowed() }

    fn set_ip_allowed(&self, on: bool) -> BoxFut<'_, Result<()>> {
        self.ip_policy.set(on);
        Box::pin(async { Ok(()) })
    }

    fn network_change(&self) -> BoxFut<'_, ()> {
        Box::pin(async move { self.endpoint.network_change().await })
    }

    fn addresses(&self) -> (Option<String>, Vec<String>) {
        let addr = self.endpoint.addr();
        let relay = addr.relay_urls().next().map(|u| u.to_string());
        let direct = addr.ip_addrs().map(|a| a.to_string()).collect();
        (relay, direct)
    }

    fn port(&self) -> Option<u16> {
        self.endpoint.bound_sockets().into_iter().find(|a| a.is_ipv4()).map(|a| a.port())
    }

    fn shutdown(&self) -> BoxFut<'_, ()> {
        Box::pin(async move {
            let router = self.router.lock().unwrap().take();
            if let Some(r) = router {
                let _ = tokio::time::timeout(Duration::from_secs(5), r.shutdown()).await;
            }
            self.bridge.shutdown().await;
        })
    }
}

/// Linking: one hello with the one-time code, one answer.
#[derive(Clone)]
struct PairProto(Arc<dyn Serve>);

impl std::fmt::Debug for PairProto {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("PairProto")
    }
}

impl ProtocolHandler for PairProto {
    async fn accept(&self, conn: Connection) -> Result<(), AcceptError> {
        let (mut send, mut recv) = conn.accept_bi().await?;
        let bytes = recv.read_to_end(4096).await.map_err(AcceptError::from_err)?;
        let reply = self.0.pair_hello(&conn.remote_id().to_string(), &bytes);
        send.write_all(&reply).await.map_err(AcceptError::from_err)?;
        send.finish()?;
        conn.closed().await;
        Ok(())
    }
}

/// Sends a linked device this device's index, or its secrets for that device.
#[derive(Clone)]
struct SyncProto(Arc<dyn Serve>);

impl std::fmt::Debug for SyncProto {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("SyncProto")
    }
}

impl ProtocolHandler for SyncProto {
    async fn accept(&self, conn: Connection) -> Result<(), AcceptError> {
        let (mut send, mut recv) = conn.accept_bi().await?;
        let ask = recv.read_to_end(64).await.map_err(AcceptError::from_err)?;
        let peer = conn.remote_id().to_string();
        if ask==b"contact" {
            if !self.0.contact_allowed(&peer) {conn.close(403u32.into(),b"not linked");return Ok(());}
            self.0.authenticated_contact(&peer,None);
            send.write_all(b"ok").await.map_err(AcceptError::from_err)?;
            send.finish()?;
            // Keep the responder alive until this exact reply is acknowledged or stopped.
            let _=send.stopped().await;
            return Ok(());
        }
        let what = match ask.as_slice() {
            b"secrets" => Ask::Secrets,
            b"entries" => Ask::Entries,
            _ => Ask::Index,
        };
        // Iroh does not expose a reply/stream RX PathId here; never relabel from an outbound selected path.
        self.0.authenticated_contact(&peer,None);
        let body = self.0.clone().answer(peer.clone(), what).await;
        send.write_all(&body).await.map_err(AcceptError::from_err)?;
        send.finish()?;
        conn.closed().await;
        if what == Ask::Index {
            // A peer asking means it may have changes too: compare soon.
            self.0.asked(&peer);
        }
        Ok(())
    }
}

#[cfg(test)]
mod route_probe_tests {
    use super::*;
    #[test]
    fn exact_contact_reply_never_accepts_legacy_index_or_malformed_body(){
        assert!(valid_contact_reply(b"ok"));
        for body in [&b""[..],b"o",b"OK",b"ok\n",br#"{"shares":[]}"#,b"not linked"]{assert!(!valid_contact_reply(body));}
    }
    #[test]
    fn local_endpoint_shutdown_and_capacity_are_unknown_not_peer_failure() {
        use iroh::endpoint::ConnectionError as E;
        assert_eq!(failed_iroh_connection(&E::LocallyClosed),RouteProbe::Unknown);
        assert_eq!(failed_iroh_connection(&E::CidsExhausted),RouteProbe::Unknown);
        assert_eq!(failed_iroh_connection(&E::Reset),RouteProbe::Failed);
        assert_eq!(failed_iroh_connection(&E::TimedOut),RouteProbe::Failed);
    }
}
