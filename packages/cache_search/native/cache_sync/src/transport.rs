//! The network under the sync engine: everything the engine needs from it, behind one interface. Reticulum ([`crate::rns_transport`])
//! is the only network.
//!
//! - [`Transport`]: what the engine asks of the network (ask a linked device, pair, fetch a file by hash, the allow list).
//! - [`Serve`]: what the network asks of the engine (answer a linked device, answer a pairing hello).

use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::AtomicU32;
use std::sync::Arc;

use anyhow::{anyhow, Result};
use cache_store::{Hash, Store};
use n0_future::Stream;


pub type BoxFut<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;
pub type BoxStream<T> = Pin<Box<dyn Stream<Item = T> + Send>>;

#[derive(Default, serde::Serialize)]
pub struct BluetoothStatus {
    pub supported: bool,
    pub backend: Option<&'static str>,
    pub handle: Option<u64>,
    pub peers: usize,
    pub ready: Option<bool>,
    pub terminal: bool,
    pub health_message: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub gatt: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub advertising: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub discovery: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub l2cap: Option<&'static str>,
}

/// One device of the groups this one is in: its id, its public Reticulum identity and the groups (ids) it is in.
pub type GroupMemberRow = (String, [u8; 64], Vec<[u8; 16]>);

/// A Nearby group invite whose exchange finished: both devices hold the same three words and the same key.
#[derive(Clone, Debug)]
pub struct GroupInviteReady {
    /// This device is the inviter.
    pub inviter: bool,
    pub id: String,
    pub group: String,
    /// The hash of the group's roster the invite was made from (hex; empty from an older Cache).
    pub roster: String,
    pub name: String,
    pub members: u32,
    /// The inviting device's name.
    pub from: String,
    pub words: [String; 3],
    /// The other device: its device key (text form), its `cache.sync.v1` destination (hex) and its name.
    pub peer: String,
    pub peer_dest: String,
    pub peer_name: String,
    pub key: [u8; 32],
}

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

/// The two requests that replace asking for a whole file list (Reticulum only).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Delta {
    /// Everything the file list says except the entries, and for each shared folder its epoch, counter and fingerprint.
    Summary,
    /// The changes of one folder after a cursor, in a page (the request is a [`crate::delta::DiffAsk`]).
    Diff,
}

/// The class of a link (design 2b): how fast the path to a linked device is, which decides what is sent over it. A path nothing
/// is known against, is Fast. Kept apart from cache_rns's own type because cache_rns is not built on every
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
    /// A provider answered that it cannot supply the file (its store lacks it, or its file cannot be read). The fetch goes on with
    /// the other providers; the engine remembers it so that provider is not asked again until its list of files changes.
    NotFound { peer: String },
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
pub struct ProbePromotion {pub(crate) epoch:Arc<()>,pub(crate) rns_owner:Option<Arc<()>>}
impl PartialEq for ProbePromotion {fn eq(&self,other:&Self)->bool {
    Arc::ptr_eq(&self.epoch,&other.epoch) && match (&self.rns_owner,&other.rns_owner){(None,None)=>true,(Some(a),Some(b))=>Arc::ptr_eq(a,b),_=>false}
}}
impl Eq for ProbePromotion {}

/// A bounded authenticated check. Unknown includes deadlines and local admission failures.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RouteProbe { Connected(Option<String>), Authenticated {via:Option<String>,at:tokio::time::Instant,unix_ms:u64,file_changed:bool,promotion:Option<ProbePromotion>}, Failed, Unknown, Idle }
impl RouteProbe {
    pub(crate) fn succeeded(&self)->bool {matches!(self,Self::Connected(_)|Self::Authenticated{..})}
    pub(crate) fn observed(via:Option<String>)->Self {Self::Authenticated{via,at:tokio::time::Instant::now(),unix_ms:crate::now_ms(),file_changed:false,promotion:None}}
    pub(crate) fn file_change(mut self,changed:bool)->Self {if let Self::Authenticated{file_changed,..}=&mut self{*file_changed=changed;}self}
    pub(crate) fn propose_rns(mut self,owner:Arc<()>,epoch:Arc<()>)->Self {if let Self::Authenticated{file_changed,promotion,..}=&mut self{*file_changed=true;*promotion=Some(ProbePromotion{epoch,rns_owner:Some(owner)});}self}
}


/// What the engine asks of the network.
pub trait Transport: Send + Sync + 'static {
    #[cfg(all(feature="internal-acceptance",any(target_os="linux",target_os="android",target_os="ios")))]
    fn internal_fault_targets(&self)->Vec<Arc<cache_rns::internal_fault::FaultGate>>{Vec::new()}
    /// This device's id (its key), as the engine names devices.
    fn id(&self) -> String;
    /// Asks a linked device; the answer, and how it was reached ("direct", "relay"). If the other device's Gate closed the
    /// connection, `closed` is set to its close code (403 "not linked", 409, 503), whichever step met it.
    fn ask<'a>(&'a self, peer: &'a str, ask: Ask, closed: &'a AtomicU32) -> BoxFut<'a, Result<(Vec<u8>, String)>>;
    /// A confirmed loss of contact, using the same transport error as the peer's route check.
    fn is_contact_failure(&self, _error: &anyhow::Error) -> bool {
        false
    }
    fn probe_route<'a>(&'a self, _peer:&'a str)->BoxFut<'a,RouteProbe> {
        Box::pin(async { RouteProbe::Unknown })
    }
    fn probe_route_with<'a>(&'a self,peer:&'a str,_file_stalled:Box<dyn Fn()->bool+Send+Sync+'a>)->BoxFut<'a,RouteProbe>{self.probe_route(peer)}
    fn accept_probe(&self,_peer:&str,_result:&RouteProbe)->bool{true}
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
    /// Fails at once where the network cannot carry it or the device is not reachable.
    fn send_notice<'a>(&'a self, _peer: &'a str, _body: Vec<u8>) -> BoxFut<'a, Result<()>> {
        Box::pin(async { Err(anyhow!("not carried on this network")) })
    }
    /// Whether the device was last reached over Reticulum and a path to it is known now.
    fn reached_over_rns(&self, _peer: &str) -> bool {
        false
    }
    /// What the open link to a linked device is on, as the status says it ("wifi", "bluetooth", "entry:<id>", "reticulum"); `None`
    /// when no link is open (the status then falls back to the last contact proof).
    fn current_via(&self, _peer: &str) -> Option<String> {
        None
    }
    /// The class of the link to a linked device, for what this device asks of it. A path nothing is known against counts as Fast.
    fn speed(&self, _peer: &str) -> Speed {
        Speed::Fast
    }
    /// Measures the link to a linked device now with a small request, and says whether a new link came up since the last call
    /// (a held back item resumes on that when its class now allows it).
    fn measure(&self, _peer: &str) -> BoxFut<'_, bool> {
        Box::pin(async { false })
    }
    /// A number that changes when an interface of this device comes up or goes down (a held back item resumes on that). Nothing
    /// where no Reticulum runs.
    fn interface_gen(&self) -> u64 {
        0
    }
    /// Tests only: the link to `peer` drops (the next request makes a new one).
    #[cfg(feature = "test-hooks")]
    fn test_relink(&self, _peer: &str) {}
    /// Tests only: ranks the entry point `id` as `rank` (Wi-Fi 3, TCP 2, Bluetooth 1) in place of its kind's, so one of two rnsds on loopback is the better interface.
    #[cfg(feature = "test-hooks")]
    fn test_set_rank(&self, _id: &str, _rank: u8) {}
    /// Tests only: another network interface comes up on this device.
    #[cfg(feature = "test-hooks")]
    fn test_attach_iface(&self) {}
    /// Tests only: the hops the routing table gives for the Reticulum destination `dest_hex` (none: no route, or no Reticulum).
    #[cfg(feature = "test-hooks")]
    fn test_route_hops(&self, _dest_hex: &str) -> BoxFut<'_, Option<u8>> {
        Box::pin(async { None })
    }
    /// Pairs with a short link code: finds a path to the Reticulum destination `dest_hex` (a routed path may take a while),
    /// opens a link and sends `body` to its pairing path; the answer. Over Reticulum only.
    fn pair_short(&self, _dest_hex: &str, _body: Vec<u8>) -> BoxFut<'_, Result<Vec<u8>>> {
        Box::pin(async { Err(crate::LinkFailure::NoReach.into()) })
    }
    /// Whether `sig` (hex) is the device key `key`'s signature over the Reticulum destination `dest` (hex). Stores nothing.
    fn verify_rns(&self, _key: &str, _dest: &str, _sig: &str) -> bool {
        false
    }
    /// Makes the entry points (rnsds the person entered) the ones listed: on the running network, never a restart. Only Reticulum
    /// has any; elsewhere this does nothing.
    fn set_entry_points(&self, _entries: Vec<crate::entries::EntryPoint>) {}
    /// Whether a file of `size` is more than the entry point `peer` is reached through takes (its cap): the file waits for another way.
    /// False where the device is not reached through an entry point (Wi-Fi, other Reticulum interfaces) or the entry has no cap.
    fn over_cap(&self, _peer: &str, _size: u64) -> bool {
        false
    }
    /// Where each entry point stands (none where there is no Reticulum).
    fn entry_status(&self) -> Vec<EntryStatus> {
        Vec::new()
    }
    /// Private local scheduling input; never included in a request or announce payload.
    fn announce_location(&self, _fix: Option<(f64, f64, f64, u64)>) {}
    /// This device is on mobile data with downloads over it not allowed (or no longer is): a link that uses the cellular connection is
    /// held to Medium while it is. Where no Reticulum runs there is nothing to hold.
    fn set_metered(&self, _on: bool) {}
    /// Relay for others ([`cache_rns::Config::transport`]): this device acts as a Reticulum transport node. Takes effect by starting the
    /// node again (the transport identity is set when it is built). Where no Reticulum runs there is nothing to change.
    /// Entry points use Reticulum's Roaming interface mode (a phone's) for nodes started after this. Where no Reticulum runs there is nothing to set.
    fn set_entry_roaming(&self, _on: bool) {}
    /// Reticulum ingress control on the configured TCP clients, for nodes started after this (on by default; only tests turn it off).
    fn set_ingress_control(&self, _on: bool) {}
    fn set_relay(&self, _on: bool) -> BoxFut<'_, Result<()>> {
        Box::pin(async { Ok(()) })
    }
    /// Outbound IP permission is independent of whether a local carrier may keep syncing.
    fn ip_allowed(&self) -> bool { true }
    fn set_ip_allowed(&self, _on: bool) -> BoxFut<'_, Result<()>> {
        Box::pin(async { Ok(()) })
    }
    /// Whether this transport includes an actual or portable BLE backend. Availability is reported separately.
    fn bluetooth_status(&self) -> Result<BluetoothStatus> { Ok(BluetoothStatus::default()) }
    /// Creates a BLE session. Android starts its GATT adapter separately; iOS/Linux own their backends in Rust.
    fn bluetooth_start(&self) -> Result<u64> {
        Err(anyhow!("Bluetooth peering is not available on this device"))
    }
    /// Revokes native callbacks and detaches the BLE fleet. Idempotent.
    fn bluetooth_stop(&self) {}
    /// The current session handle. It changes when a Reticulum restart replaces the adapter.
    fn bluetooth_handle(&self) -> Option<u64> {
        self.bluetooth_status().ok()?.handle
    }
    /// This device's public Reticulum identity (64 bytes), when Reticulum runs: what a group roster holds for it.
    fn group_rid(&self) -> Option<[u8; 64]> {
        None
    }
    /// The Reticulum destination (hex) of the device whose public identity is `rid` (none where there is no Reticulum).
    fn group_dest_of(&self, _rid: &[u8; 64]) -> Option<String> {
        None
    }
    /// The devices of the groups this device is in, each with its public identity and its groups: who may use the group paths
    /// without being linked. An empty group list means roster recovery only for a former member in retained history.
    fn group_set_members(&self, _rows: Vec<GroupMemberRow>) {}
    /// The circle of every group this device is in: the group id and the circle secret from the group's current epoch key (the whole
    /// list each time). With the circle of each linked device (which the transport computes itself) these are what a Bluetooth link may
    /// be made with ([`cache_rns::RnsNode::set_circles`]).
    fn group_set_circles(&self, _circles: Vec<([u8; 16], [u8; 32])>) {}
    /// Devices that just left a roster and must still be reached by this device's own requests (told they were removed, or handed a
    /// leave note): not members, so nothing they send is answered. The whole list each time.
    fn group_set_departing(&self, _rows: Vec<GroupMemberRow>) {}
    /// A request on a group path to a device: over its link when `linked`, otherwise as a group member that is not linked.
    fn group_request<'a>(&'a self, _peer: &'a str, _linked: bool, _path: &'a str, _body: Vec<u8>) -> BoxFut<'a, Result<Vec<u8>>> {
        Box::pin(async { Err(anyhow!(crate::NO_RETICULUM)) })
    }
    fn group_data_request<'a>(&'a self, _peer: cache_store::keys::PublicKey, _path: &'a str, _body: Vec<u8>, _policy: cache_rns::GroupRequestPolicy<'a>) -> BoxFut<'a, Result<(Vec<u8>, cache_rns::GroupRoute)>> {
        Box::pin(async { Err(anyhow!(crate::NO_RETICULUM)) })
    }
    fn verified_group_window(&self, _peer: cache_store::keys::PublicKey, _bytes: u64, _elapsed: std::time::Duration) {}
    /// Sends a Cache message (a position bundle, at most 271 bytes) to a group member as one opportunistic LXMF packet; done when its
    /// delivery receipt comes. Best effort: an error is the member being out of reach for now.
    fn group_send<'a>(&'a self, _rid: [u8; 64], _payload: Vec<u8>) -> BoxFut<'a, Result<()>> {
        Box::pin(async { Err(anyhow!(crate::NO_RETICULUM)) })
    }
    /// [`Transport::group_request`], sent only if `still` says so at the moment it goes out (after a link has come up): otherwise an error
    /// and nothing sent. A transport that cannot ask late asks once, before.
    fn group_request_checked<'a>(&'a self, peer: &'a str, linked: bool, path: &'a str, body: Vec<u8>, still: Arc<dyn Fn() -> bool + Send + Sync>) -> BoxFut<'a, Result<Vec<u8>>> {
        Box::pin(async move {
            if !still() {
                return Err(anyhow!("not sent: no longer due"));
            }
            self.group_request(peer, linked, path, body).await
        })
    }
    /// [`Transport::group_send`], each try sent only if `still` says so then (the first, and one after a route was found).
    fn group_send_checked<'a>(&'a self, rid: [u8; 64], payload: Vec<u8>, still: Arc<dyn Fn() -> bool + Send + Sync>) -> BoxFut<'a, Result<()>> {
        Box::pin(async move {
            if !still() {
                return Err(anyhow!("not sent: no longer due"));
            }
            self.group_send(rid, payload).await
        })
    }
    /// How many hops away a group member's identity is, when a route is held (0 or 1 is "nearby").
    fn group_hops<'a>(&'a self, _rid: [u8; 64]) -> BoxFut<'a, Option<u8>> {
        Box::pin(async { None })
    }
    /// Whether every link this device has up is a slow one (Bluetooth, radio); false when none is up.
    fn group_links_all_slow(&self) -> bool {
        false
    }
    /// The `cache.sync.v1` destinations (hex) heard announced lately whose hash starts with `prefix`, newest first.
    fn group_heard(&self, _prefix: &[u8]) -> Vec<String> {
        Vec::new()
    }
    /// Announces this device now on every announce site of the fast links (`slow` false: TCP, Wi-Fi) or of the slow ones (`slow` true: Bluetooth, radio), saying on how many interfaces it was tried and accepted (while a group invite code is live, so a joiner can hear it).
    fn group_announce(&self, _slow: bool) -> BoxFut<'_, (usize, usize)> {
        Box::pin(async { (0, 0) })
    }
    /// A request on an open path to a device that is not linked, at a destination (hex) learned from a code or an invite: finds a
    /// path, opens a link and asks. Over Reticulum only.
    fn group_open_request(&self, _dest_hex: &str, _path: &str, _body: Vec<u8>) -> BoxFut<'_, Result<Vec<u8>>> {
        Box::pin(async { Err(anyhow!(NO_REACH)) })
    }
    /// A group invite over Nearby: the exchange with the listed device `id` (the engine hears of its end through the Serve side).
    fn nearby_invite(&self, _id: String, _name: String, _kind: Option<String>, _info: serde_json::Value) -> BoxFut<'_, Result<()>> {
        Box::pin(async { Err(anyhow!("Nearby linking needs Reticulum, which is not running on this device")) })
    }
    /// Lets a device connect (linked, or about to be).
    fn allow(&self, peer: &str);
    /// Stops letting a device connect.
    fn disallow(&self, peer: &str);
    /// The devices this one used to be linked with and is not linked with now (ids): over Reticulum, one of them that asks is told
    /// "not linked" instead of not being answered at all. The whole list each time.
    fn set_former(&self, _ids: &[String]) {}
    /// Fetches `hash` into `store` from any of `providers`. Dropping the stream ends the fetch; what arrived stays where the
    /// transport keeps partial data and resumes from there. When the stream ends without a failure the whole file is in `store`.
    fn fetch<'a>(&'a self, store: &'a Store, hash: Hash, providers: Vec<String>) -> BoxFut<'a, Result<BoxStream<FetchEvent>>>;
    /// The phone moved between networks: find new paths.
    fn network_change(&self) -> BoxFut<'_, ()>;
    /// Stops the network and closes its links.
    fn shutdown(&self) -> BoxFut<'_, ()>;
    /// Nearby linking: the link-code page opened (this device's name and kind, as it tells a device that asks).
    fn pairing_open(&self, _name: String, _kind: Option<String>, _single_link: bool, _group_invites_only: bool) -> BoxFut<'_, Result<()>> {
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
    fn group_reachable(&self) {}
    /// Already authenticated by the transport, never an announcement.
    fn contact_allowed(&self,_peer:&str)->bool{false}
    fn authenticated_contact(&self,_peer:&str,_via:Option<String>) {}
    fn authenticated_contact_at(&self,peer:&str,via:Option<String>,_observed:std::time::Instant){self.authenticated_contact(peer,via);}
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
    fn blob_access(&self, _peer: &str, _hash: &str, _speed: Speed) -> cache_rns::blobs::Access {
        cache_rns::blobs::Access::Missing
    }
    fn linked_sync(&self) -> bool {
        true
    }
    fn group_exchange(&self) -> bool {
        false
    }
    fn group_data(self: Arc<Self>, _asker: cache_rns::Asker, _route: cache_rns::GroupRoute, _path: String, _body: Vec<u8>) -> BoxFut<'static, Result<cache_rns::GroupReply>> {
        Box::pin(async { Err(anyhow!("unknown path")) })
    }
    #[cfg(feature = "test-hooks")]
    fn test_serve_speed(&self, speed: cache_rns::Speed) -> cache_rns::Speed {
        speed
    }
    /// A window of the file `hash` was refused to `peer`: the file is bigger than the cap of the entry point its route comes in through.
    fn refused_over_cap(&self, _peer: &str, _hash: &str) {}
    /// A window of the file `hash` was answered "missing" to `peer`: this device cannot supply it (never held, or the file it keeps
    /// only a reference to cannot be read). Called per answer, on the runtime; do not block.
    fn answered_missing(self: Arc<Self>, _peer: &str, _hash: &str) {}
    /// Tests only: every window is refused as too slow.
    #[cfg(feature = "test-hooks")]
    fn test_refuse_blobs(&self) -> bool {
        false
    }
    /// After an index answer has been taken: the asking device may have changes too.
    fn asked(&self, peer: &str);
    /// A Reticulum link to or from a linked device closed (cache_rns says why): the app's log says it.
    fn link_closed(&self, _peer: &str, _reason: &str, _open_secs: Option<u64>, _rtt_ms: Option<u64>) {}
    /// A link opened, a move up or relink was tried, or an interface went (cache_rns): the app's log says it. The line is
    /// `reticulum {head} {name}: {tail}`.
    fn link_event(&self, _peer: Option<&str>, _head: &str, _tail: &str) {}
    /// A linked device's route over Reticulum now goes through another entry point or interface (`from`: what taught it).
    fn route_moved(&self, _peer: &str, _now: &str, _was: &str, _from: &str) {}
    /// A Reticulum link was lost (an interface went, or a link closed or failed a check): what waits for a link may try again now.
    fn links_lost(&self) {}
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
    /// A request on a `/cache/group/` path from a linked device (`linked`) or from a group member that is not linked.
    fn group_request(self: Arc<Self>, _peer: String, _linked: bool, _path: String, _body: Vec<u8>) -> BoxFut<'static, Result<Vec<u8>>> {
        Box::pin(async { Err(anyhow!("unknown path")) })
    }
    /// A Cache message from a group member came in as LXMF (already checked against the member's identity), with the message's id.
    fn group_lxmf(self: Arc<Self>, _message_id: [u8; 32], _from: String, _payload: Vec<u8>) {}
    /// A Nearby link both people confirmed, with the other device's destination and signature (hex): keep it.
    fn nearby_linked(&self, peer: &str, name: &str, dest: &str, sig: &str);
    /// A Nearby group invite's exchange finished on this device.
    fn group_invite_ready(&self, _ready: GroupInviteReady) {}
}


/// The network of a device where Reticulum is off or the platform has none: it carries nothing, every request says why, and the
/// engine still runs (its files, shares and settings work as before).
pub struct NoNetwork {
    id: String,
}

impl NoNetwork {
    pub fn new(id: String) -> NoNetwork {
        NoNetwork { id }
    }
}

impl Transport for NoNetwork {
    fn id(&self) -> String {
        self.id.clone()
    }
    fn ask<'a>(&'a self, _peer: &'a str, _ask: Ask, _closed: &'a AtomicU32) -> BoxFut<'a, Result<(Vec<u8>, String)>> {
        Box::pin(async { Err(anyhow!(crate::NO_RETICULUM)) })
    }
    fn allow(&self, _peer: &str) {}
    fn disallow(&self, _peer: &str) {}
    fn fetch<'a>(&'a self, _store: &'a Store, _hash: Hash, _providers: Vec<String>) -> BoxFut<'a, Result<BoxStream<FetchEvent>>> {
        Box::pin(async { Err(anyhow!(crate::NO_RETICULUM)) })
    }
    fn network_change(&self) -> BoxFut<'_, ()> {
        Box::pin(async {})
    }
    fn shutdown(&self) -> BoxFut<'_, ()> {
        Box::pin(async {})
    }
}
