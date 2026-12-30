//! Sharing and sync between Cache devices, peer to peer over Reticulum.
//!
//! A device has an identity (an Ed25519 key pair kept in its sync folder). Two devices link once: one shows a link code (a QR code
//! in the app), the other reads it, and from then on each knows the other's key; requests from any key that is not linked are
//! refused. A device shares folders; a linked device sees them offered and joins the ones it wants into a folder of its own. From
//! then on the two keep that folder the same: each sends the other its index (file, hash, size, version) and fetches what is newer,
//! as BLAKE3-verified windows, from every linked device that has it, so a third device adds a third source. An interrupted transfer
//! resumes from the verified windows already stored. Files are kept in place (the store references them rather than copying), so
//! sharing a folder does not double its size.
//!
//! Every connection is Reticulum (Android, Linux and iOS): over Wi-Fi or Bluetooth, or through the entry points a person adds.
//! Other platforms have no network under the engine yet; it runs and says so ([`NO_RETICULUM`]).
//!
//! The engine runs on its own Tokio runtime; [`SyncEngine::call`] is the whole interface (JSON in, JSON out), the same one the C
//! ABI (`cs_sync_*` in cache_search) and the `cache-sync` desktop binary use.

pub mod blobs;
pub mod circles;
pub mod delta;
mod diagnostics;
pub mod entries;
pub mod group_serving;
mod group_transfer;
pub mod identity;
pub mod index;
pub mod missing;
pub mod transport;
#[cfg(all(feature="internal-acceptance",any(target_os="linux",target_os="android",target_os="ios")))]
mod internal_fault;
#[cfg(test)]
mod runtime_tests;
#[cfg(test)]
mod linked_offer_tests;
#[cfg(test)]
mod route_health_tests;
#[cfg(all(feature = "test-hooks", debug_assertions))]
pub mod test_round_trace;
mod groups;
pub use groups::sync as group_sync;
pub use circles::bridge::ContainsGroupItems;
#[cfg(any(target_os = "linux", target_os = "android", target_os = "ios"))]
mod rns_transport;
mod space;
#[cfg(target_os = "android")]
pub use cache_rns::bluetooth::{android_bridge, AndroidBleBridge, AndroidBleIngressAdmission, ANDROID_BLE_PEER_CAPACITY};
pub use cache_rns::set_device_bluetooth_audio;
/// Location events in groups: the app plugs the offline places data in through this (`group_places::set_lookup`).
pub use cache_groups::places as group_places;

use anyhow::{anyhow, bail, Context, Result};
use cache_store::keys::{PublicKey, SecretKey, Signature};
use index::{Action, Entry, Index, Ver};
use blobs::Blobs;
use cache_store::{Hash, Options as StoreOptions, Store};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap, HashSet},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering},
        Arc, Mutex, Weak,
    },
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use n0_future::StreamExt;
use tokio::sync::Notify;
#[cfg(feature="diagnostics")]
use tracing::Instrument as _;
use transport::{Ask, Delta, FetchEvent, Serve, Speed, Transport};

/// A file of `size` in folder `share` goes over a link of `class`: a Medium link carries files up to 10 MiB and not the big kinds
/// (`bulk`), a Slow link none as a window, a Fast link any.
fn class_carries(class: Speed, bulk: &HashSet<String>, share: &str, size: u64) -> bool {
    class.carries_file(size) && !(class == Speed::Medium && bulk.contains(share))
}

/// What a person is told where no network runs under the engine: Reticulum is off, or the platform has none yet.
pub const NO_RETICULUM: &str = "Sync needs Reticulum, which is not running on this device";

/// A transfer with no new data for this long is dropped and retried in the next round (from its verified chunks).
const STALL: Duration = Duration::from_secs(20);
// 26s proof age + at most2s detector cadence +2s UI poll fits the30s display envelope.
const CONTACT_FRESH:Duration=Duration::from_secs(26);
/// A file changed less than this long ago is still being written and waits for a later round.
const SETTLE: Duration = Duration::from_secs(5);
/// How long a shown link code stays valid.
const LINK_WINDOW: Duration = Duration::from_secs(15 * 60);
/// Two refusals of "not linked" from the same device must be at least this far apart before this device drops the link.
const UNLINK_INTERVAL: Duration = Duration::from_secs(10 * 60);
/// How long a link made by showing a code may wait for the other device to show that it holds the link too, before it is
/// removed here ([`Peer::unconfirmed`]). A slow clean-up, not a time limit: removing a real link is worse than keeping a
/// dead entry, and the other device may be put away for days right after linking. Counted from the time saved with the
/// link, so a restart does not start the wait again. A clock that is behind never removes anything; a clock wrongly far
/// ahead could remove such a link early, which is accepted because only links never confirmed are ever touched.
const CONFIRM_WINDOW: Duration = Duration::from_secs(7 * 24 * 60 * 60);
/// An index larger than this is refused (about a million files).
const MAX_INDEX: usize = 256 * 1024 * 1024;

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

/// `true`, for serde defaults.
fn t() -> bool {
    true
}

/// The lines the open has said and nobody has taken yet, oldest first. Nothing calls out to the app: a callback into Dart from an
/// engine thread aborted the process in a background (WorkManager) isolate ("Cannot invoke native callback from a leaf call"), so the
/// app asks for the lines instead ([`take_log`]).
static LOG_BUF: Mutex<Vec<String>> = Mutex::new(Vec::new());

/// The most lines kept: an app that never asks must not grow it without end (the oldest go first).
const LOG_KEEP: usize = 2000;

/// Returns the lines said since the last call, oldest first, and clears them.
pub fn take_log() -> Vec<String> {
    std::mem::take(&mut *LOG_BUF.lock().unwrap_or_else(|l| l.into_inner()))
}

/// The cache.log line for a Reticulum link that closed. Prns's close event carries the reason only (not the keepalive or the
/// time of the last packet), so the line has the reason, how long the link was open and the round trip time it opened with.
fn link_closed_line(name: &str, reason: &str, open_secs: Option<u64>, rtt_ms: Option<u64>) -> String {
    let after = open_secs.map(|s| format!(" after {s} s")).unwrap_or_default();
    let rtt = rtt_ms.map(|r| format!(" (rtt {r} ms)")).unwrap_or_default();
    format!("reticulum link to {name} closed: {reason}{after}{rtt}")
}

/// The cache.log line for a link that opened, a move up or relink that was tried, or an interface that went (cache_rns says what).
/// With a device: `reticulum link to Pixel: opened on Wi-Fi, rtt 40 ms, opened by this device`; without one:
/// `reticulum interface lost: Bluetooth, 1 link(s) on it closed`.
fn link_event_line(name: Option<&str>, head: &str, tail: &str) -> String {
    match name {
        Some(n) => format!("reticulum {head} {n}: {tail}"),
        None => format!("reticulum {head}: {tail}"),
    }
}

/// The cache.log line for a linked device's route that moved to another entry point or interface. `from` is what taught it
/// (cache_rns says "an announce" or "a path response"; Prns's announce event does not tell the two apart, so a heard announce
/// is always "an announce").
fn route_moved_line(name: &str, now: &str, was: &str, from: &str) -> String {
    format!("reticulum route to {name} now through {now} (was {was}), from {from}")
}

/// The steps of one open, each said with the milliseconds since the open began (into [`take_log`]'s buffer).
struct OpenSteps(Instant);

/// Says a line into [`take_log`]'s buffer, so it reaches the app's own log (cache.log) as well as the Activity.
fn say(line: &str) {
    let mut b = LOG_BUF.lock().unwrap_or_else(|l| l.into_inner());
    if b.len() >= LOG_KEEP {
        b.remove(0);
    }
    b.push(line.to_string());
}

impl OpenSteps {
    fn step(&self, name: &str) {
        say(&format!("sync open: {name} +{} ms", self.0.elapsed().as_millis()));
    }
}

/// Everything the view of a share that a linked device gets depends on, read at one moment ([`Inner::offered_with`]): the patterns
/// that never sync, what is switched off (the kinds and items the person turned off, the private items, which the app sends as
/// patterns), the photos held back, the waiting deletes (`again`, which change the view while they wait) and the deletes that
/// stay on this device. What a device does not fetch (`only`, `never_fetch`) is its own and is applied to the mirror, not here.
#[derive(Debug, Clone, Default)]
struct ViewInputs {
    skip: Vec<String>,
    off: Vec<String>,
    gate: Option<SendGate>,
    again: HashSet<String>,
    local_deletes: Vec<String>,
    /// Hashes whose file this device cannot read (a reference whose source moved, changed or is out of reach): not advertised,
    /// so no device asks for what this one cannot send ([`Inner::check_unreadable`]).
    unreadable: HashSet<String>,
    publishing_libraries: BTreeSet<String>,
    group_units: Option<(circles::Folder, Arc<BTreeSet<String>>)>,
}

fn linked_group_path(units: Option<&(circles::Folder, Arc<BTreeSet<String>>)>, path: &str) -> bool {
    units.is_some_and(|(_, paths)| paths.contains(path))
}

impl ViewInputs {
    fn holds_delete(&self, path: &str) -> bool {
        self.again.contains(path) || excluded(&self.local_deletes, path)
    }

    fn admits(&self, path: &str, e: &Entry) -> bool {
        !excluded(&self.skip, path)
            && !linked_group_path(self.group_units.as_ref(), path)
            && !excluded(&self.off, path)
            && !self.gate.as_ref().is_some_and(|g| g.holds_back(path))
            && !(e.deleted && self.holds_delete(path))
            && !(!e.deleted && self.unreadable.contains(&e.hash))
            && (self.publishing_libraries.is_empty()
                || !path.split_once('/').is_some_and(|(library, _)| self.publishing_libraries.contains(library)))
    }

    /// A hash of the inputs, each part sorted so the same inputs always give the same fingerprint.
    fn fingerprint(&self) -> String {
        let sorted = |v: &[String]| {
            let mut v = v.to_vec();
            v.sort();
            v.dedup();
            v
        };
        let gate = match &self.gate {
            Some(g) => {
                let mut v = vec![g.dir.trim_matches('/').to_string()];
                v.extend(sorted(&g.allow));
                v
            }
            None => Vec::new(),
        };
        let again: Vec<String> = self.again.iter().cloned().collect();
        let unreadable: Vec<String> = self.unreadable.iter().cloned().collect();
        let mut parts = vec![
            ("skip", sorted(&self.skip)),
            ("off", sorted(&self.off)),
            ("gate", gate),
            ("again", sorted(&again)),
            ("local_deletes", sorted(&self.local_deletes)),
        ];
        // Only when there are some, so a device with nothing unreadable keeps the fingerprint it always had.
        if !unreadable.is_empty() {
            parts.push(("unreadable", sorted(&unreadable)));
        }
        if !self.publishing_libraries.is_empty() {
            parts.push(("publishing_libraries", self.publishing_libraries.iter().cloned().collect()));
        }
        if let Some((_, units)) = &self.group_units {
            parts.push(("group_units", units.iter().cloned().collect()));
        }
        delta::fingerprint(&parts)
    }
}

// Keep every admitted path for a hash so an excluded copy cannot shadow one
// that is offered.
type OffersByHash = HashMap<String, Vec<(String, Entry)>>;

struct LinkedOffers {
    files: OffersByHash,
    modes: Option<Vec<String>>,
}

fn linked_offers(index: &Index, inputs: &ViewInputs) -> OffersByHash {
    let mut offers = OffersByHash::new();
    for (path, entry) in &index.files {
        if !entry.deleted && inputs.admits(path, entry) {
            offers.entry(entry.hash.clone()).or_default().push((path.clone(), entry.clone()));
        }
    }
    offers
}

/// A send-only allow list for one folder of a share ([`Config::send_gate`]).
#[derive(Debug, Clone, Default, Deserialize)]
pub struct SendGate {
    /// The folder, relative to the share's root ("photos").
    #[serde(default)]
    pub dir: String,
    /// The files under it that may be offered, as paths relative to the share's root.
    #[serde(default)]
    pub allow: Vec<String>,
}

impl SendGate {
    /// `rel` is held back: it is under the folder and not in the allow list.
    fn holds_back(&self, rel: &str) -> bool {
        let dir = self.dir.trim_matches('/');
        !dir.is_empty() && rel.strip_prefix(dir).is_some_and(|r| r.starts_with('/')) && !self.allow.iter().any(|a| a == rel)
    }
}

#[cfg(feature = "test-hooks")]
fn group_exchange_for_test_default() -> bool {
    true
}

/// The `cs_sync_open` config.
#[derive(Debug, Clone, Deserialize)]
pub struct Config {
    /// Where the identity, the store and the indexes live (the app's private storage).
    pub dir: PathBuf,
    /// Lets protocol tests simulate a peer from before group exchange shipped.
    #[cfg(feature = "test-hooks")]
    #[serde(default = "group_exchange_for_test_default")]
    group_exchange: bool,
    /// Run group sync without starting or serving Linked sync on this engine.
    #[serde(default)]
    pub group_only: bool,
    /// The app's own inventory directories, fixed when this engine opens.
    #[serde(default)]
    pub group_inventory_roots: BTreeMap<circles::Folder, PathBuf>,
    /// Foreground UI bootstrap can hold package work while the authenticated roster opens.
    #[serde(default)]
    defer_group_inventory: bool,
    /// Open local state first. The background job admits networking with set_policy after checking foreground intent.
    #[serde(default)]
    defer_network_start: bool,
    /// Bounds local open and deferred carrier startup together, from native open.
    #[serde(default)]
    startup_timeout_ms: Option<u64>,
    /// The name other devices see (the app passes the device's name until the person changes it).
    #[serde(default)]
    pub name: Option<String>,
    /// Never fill the disk past this many free bytes; transfers pause with the reason instead.
    #[serde(default)]
    pub reserve_bytes: Option<u64>,
    /// Seconds between sync rounds (a change or Sync now starts one at once).
    #[serde(default)]
    pub interval_secs: Option<u64>,
    /// Seconds between safety rounds: a device that answers summaries and is reached over Reticulum has no timer round (a notice,
    /// being reachable again, or Sync now starts one), but is asked for a summary this often in case a notice was lost. Default
    /// 900 (15 minutes).
    #[serde(default)]
    pub safety_secs: Option<u64>,
    /// What never syncs in a shared folder, by share id: things each device builds or caches for itself (a library's search index,
    /// a viewed-tile cache, SQLite's shared-memory files). Each pattern is a path of segments: `*` within a segment matches any run
    /// of characters (`*` alone is any one segment, `*-shm` any name ending so), and a `**` segment any number of segments
    /// (`**/*-shm` is such a file at any depth). A pattern covers what it names and everything in it (`*/index` is the `index`
    /// folder of every top-level folder, with its files). Such a path is not listed, sent, fetched or deleted; a copy already here
    /// stays (it is this device's now), and entries for it that an earlier version listed are forgotten, not deleted, so no other
    /// device loses its own copy.
    #[serde(default)]
    pub exclude: BTreeMap<String, Vec<String>>,
    /// Paths whose deletion stays on this device, by share id (patterns as for `exclude`): when such a file goes here, the other
    /// devices are not told (they keep theirs), and a delete of one from another device is not done here. This device remembers
    /// what it deleted, so it does not fetch it back. For things each device replaces on its own (sealed search index snapshots).
    #[serde(default)]
    pub local_deletes: BTreeMap<String, Vec<String>>,
    /// What this device fetches from the others, by share id (patterns as for `exclude`): a share listed here takes only the paths
    /// its patterns cover (an empty list: nothing), until `set_only` replaces the list. Its own files are offered to the others
    /// all the same. A share not listed fetches everything.
    #[serde(default)]
    pub only: BTreeMap<String, Vec<String>>,
    /// Fetched after everything else that comes in the same round, by share id (patterns as for `exclude`): a file whose arrival
    /// says the rest is there (a snapshot's manifest).
    #[serde(default)]
    pub last: BTreeMap<String, Vec<String>>,
    /// What this device never fetches, by share id (patterns as for `exclude`), on top of `only`: snapshots its own core found
    /// unusable and removed. `set_never_fetch` replaces a share's list later. Its own files are offered all the same.
    #[serde(default)]
    pub never_fetch: BTreeMap<String, Vec<String>>,
    /// Hidden files that do sync, by share id (patterns as for `exclude`, naming the hidden part): a name starting with "." is
    /// otherwise never listed, sent or fetched (the folders' own working files). Tantivy keeps `.managed.json` in every index
    /// and a snapshot's manifest lists it, so the indexes folder lets it, and the empty `.tantivy-meta.lock` beside it, travel.
    #[serde(default)]
    pub hidden: BTreeMap<String, Vec<String>>,
    /// Shares whose files the Activity does not list one by one (share ids): the app says what arrived in its own words (the
    /// notebooks: "3 entries arrived from your other devices"), and a file line would name the person's notebook files. Only the
    /// lines that announce a normal change to a file (got, deleted by a device, kept, conflict copy) are left out; a failure or a
    /// stop of the share is still said.
    #[serde(default)]
    pub quiet: Vec<String>,
    /// What this device has switched off in a shared folder, by share id (patterns as for `exclude`): the person's choice of
    /// items in one share (a library, a map layer, a model). Such a path is neither fetched here nor offered to the others, and
    /// its deletes stay here, but this device keeps listing it with its history, so switching it on again carries on where it
    /// left off (and a copy deleted here meanwhile comes back from the devices that kept theirs). `set_off` replaces a share's
    /// list later.
    #[serde(default)]
    pub off: BTreeMap<String, Vec<String>>,
    /// Folders of a share whose files are OFFERED only when listed, by share id: `{"dir": "photos", "allow": ["photos/a.jpg"]}`
    /// offers a file under `photos/` only if it is in `allow` (every other path of the share is unaffected). Unlike `off` it
    /// governs sending only: a file under `dir` is still fetched from the other devices, so what arrives is never held back.
    /// Nothing already sent is recalled. `set_gate` replaces a share's gate later.
    #[serde(default)]
    #[serde(rename = "gate")]
    pub send_gate: BTreeMap<String, SendGate>,
    /// Shares kept only with some linked devices, by share id: the link kinds ([`Link`]'s `mode`) a device must have for the share
    /// to be offered to it and taken from it. A link starts `"off"` until the person answers ([`new_link`]); links made before
    /// that were given `"match"` once ([`migrate_links`]). A link with no mode at all counts as `"match"`. A share not listed goes to every linked device. The person's
    /// Bookshelves log is `["match"]` (their own devices only), the settings log `["match", "send"]`. `set_share_with` replaces a
    /// share's list later.
    #[serde(default)]
    pub with: BTreeMap<String, Vec<String>>,
    /// The engine stops itself this many seconds after it opened, whether or not it was closed: no more rounds, the router and
    /// the store shut down (so another engine can open the folder). For a background run, whose process may be stopped by the
    /// system before it can close the engine; absent: no limit (the app's own engine).
    #[serde(default)]
    pub lifetime_secs: Option<u64>,
    /// The Groups switch (`groups_set_enabled`) as the app holds it: `true` when the person turned Groups off, also while the engine was
    /// not running. Applied and saved at start, before anything is shared (no position or Activity goes out under an older setting
    /// before the app reconciles). Absent: the engine keeps what it saved.
    #[serde(default)]
    pub groups_off: Option<bool>,
    /// Temporarily holds group sharing while the app's layout is unreadable.
    #[serde(default)]
    pub groups_hold: bool,
    /// The device starts on mobile data with downloads over it not allowed (the person's "Mobile data downloads" is off): the same as
    /// `set_policy` `metered` true, but in effect from the start (the app and the background run), not after the first `set_policy`.
    #[serde(default)]
    pub metered: bool,
    /// "Relay for others" (Ways to connect): this device is a Reticulum transport node, passing announces, path requests and links for
    /// other devices. On unless the person turns it off (`set_relay` changes it later).
    #[serde(default = "t")]
    pub relay_for_others: bool,
    /// Entry points (rnsds the person entered) use Reticulum's Roaming interface mode, so this device does not carry announces from one
    /// entry to another. Absent: Roaming on Android and iOS, the native default (all-pass) elsewhere, as for Cache for Linux.
    #[serde(default)]
    pub entry_roaming: Option<bool>,
    /// Run Reticulum (Android, Linux and iOS; ignored elsewhere): `true`, `false`, or `"entries"`. Off unless asked, and then nothing
    /// connects (links, sync and Nearby need it). With no
    /// `rns_interfaces`, it listens and finds devices on the local network (Wi-Fi auto) and connects to the entry points that
    /// are on. `"entries"` is Reticulum with the entry points only and no Wi-Fi auto (what the background-sync service runs,
    /// which holds no multicast lock).
    #[serde(default)]
    pub reticulum: Reticulum,
    /// For tests: the Reticulum interfaces to use instead of Wi-Fi auto.
    #[serde(default)]
    pub rns_interfaces: Option<RnsInterfaces>,
    /// What kind of device this is, as Nearby linking tells a device that asks: `"phone"`, `"tablet"` or `"computer"` (anything
    /// else counts as not set).
    #[serde(default)]
    pub device_kind: Option<String>,
    /// The shared folders of the big kinds, by share id (maps, libraries, ZIMs, models, videos): their files wait on a Medium link
    /// whatever their size (design 2b). Default: the ids the app gives those kinds (`library`, `libraries`, `models`, `maps`,
    /// `regions`, `videos`).
    #[serde(default = "default_bulk")]
    pub bulk: Vec<String>,
    /// The page of differences asked for on a Medium link, in bytes (default 64 KB, about 3 s at the 20 KB/s floor).
    #[serde(default)]
    pub medium_page_bytes: Option<usize>,
    /// Tests only: how long a Reticulum link may go without a measurement before the next request is preceded by a small one that
    /// measures it, in ms (default 10 s).
    #[serde(default)]
    pub speed_probe_ms: Option<u64>,
    /// How often the link of a device this device holds files back from is measured, in ms (default 5 s).
    #[serde(default)]
    pub resume_check_ms: Option<u64>,
    /// How long a link must allow what was held back before a round for that device is started, in ms (default 30 s, design 2b).
    #[serde(default)]
    pub resume_hold_ms: Option<u64>,
    /// The most that hold grows to after repeated slow cancels, in ms (default 10 min).
    #[serde(default)]
    pub resume_backoff_max_ms: Option<u64>,
    /// A second copy of the device's key, in a folder outside `dir` (Cache on Linux: `<data>/identity-keep`): written at every open,
    /// and the key comes back from it when the one in `dir` is missing or the wrong length (see [`identity::load`]). Absent on a
    /// phone, whose app keeps its own copy beside the install marker.
    #[serde(default)]
    pub identity_keep: Option<PathBuf>,
    /// Whether this open may make a new identity when none can be found (default true). A phone's background round passes false:
    /// the open then fails, and the app's own start restores the key or makes the new one.
    #[serde(default = "t")]
    pub make_identity: bool,
    /// Offer the entry point Cache ships with (`prns.cached.info` port 4242, open, on) once on this device: added to the list at the
    /// first open that asks, then never again, whatever the person does with it ([`entries::offer_default`]). The app asks at every
    /// open; tests leave it off.
    #[serde(default)]
    pub default_entry: bool,
}

fn default_bulk() -> Vec<String> {
    ["library", "libraries", "models", "maps", "regions", "videos"].into_iter().map(String::from).collect()
}

/// How much of Reticulum to run ([`Config::reticulum`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Reticulum {
    #[default]
    Off,
    /// With Wi-Fi auto (or the test block's interfaces) and the entry points.
    On,
    /// With the entry points only.
    Entries,
}

impl<'de> Deserialize<'de> for Reticulum {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        match Option::<Value>::deserialize(d)? {
            None | Some(Value::Null) | Some(Value::Bool(false)) => Ok(Reticulum::Off),
            Some(Value::Bool(true)) => Ok(Reticulum::On),
            Some(Value::String(s)) if s == "entries" => Ok(Reticulum::Entries),
            Some(_) => Err(serde::de::Error::custom("reticulum must be true, false or \"entries\"")),
        }
    }
}

/// The Reticulum interfaces a test asks for ([`Config::rns_interfaces`]).
#[derive(Debug, Clone, Deserialize)]
pub struct RnsInterfaces {
    /// Accept TCP connections on this address.
    #[serde(default)]
    pub tcp_listen: Option<String>,
    /// Connect to a TCP listener at this address.
    #[serde(default)]
    pub tcp_connect: Option<String>,
    /// Wi-Fi/LAN auto discovery as well.
    #[serde(default)]
    pub wifi: bool,
    /// Test only: Nearby pairing announces go out on, and are listed from, TCP interfaces too (loopback has no Wi-Fi). Off in
    /// production, where a pairing announce is only ever sent on local Wi-Fi/LAN interfaces.
    #[serde(default)]
    pub pair_local_tcp: bool,
    /// Reticulum's ingress control (held announces on a busy interface) on the TCP client. Always on in production; tests that put
    /// many engines on one shared hub turn it off. Not a user setting.
    #[serde(default = "ingress_control_default")]
    pub ingress_control: bool,
    /// Entry points to connect to besides those in `entry_points.json` (never saved there).
    #[serde(default)]
    pub entries: Vec<entries::EntryPoint>,
}

fn ingress_control_default() -> bool {
    true
}

impl Default for RnsInterfaces {
    fn default() -> Self {
        Self { tcp_listen: None, tcp_connect: None, wifi: false, pair_local_tcp: false, ingress_control: true, entries: Vec::new() }
    }
}

/// A linked device's Reticulum address, as saved in `sync.json` (absent for links with no Reticulum address yet, and in files
/// saved by builds 48 to 54).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct RnsPeer {
    /// The destination, 32 hex characters.
    dest: String,
}

/// A device's Reticulum destination and its device key's signature over it (both hex): what a pairing and an index carry.
#[derive(Debug, Clone, Serialize, Deserialize)]
struct RnsProof {
    dest: String,
    sig: String,
}


/// Whether `rel` (a path in a shared folder) is one of `patterns` or inside one (see [`Config::exclude`]).
pub fn excluded(patterns: &[String], rel: &str) -> bool {
    matches_exclusion(patterns.iter().map(String::as_str), rel)
}

fn matches_exclusion<'a>(mut patterns: impl Iterator<Item = &'a str>, rel: &str) -> bool {
    let parts: Vec<&str> = rel.split('/').collect();
    patterns.any(|pat| {
        let segs: Vec<&str> = pat.split('/').filter(|s| !s.is_empty()).collect();
        !segs.is_empty() && covers(&segs, &parts)
    })
}

/// Whether the pattern segments `pat` match the start of `parts` (what follows is inside what they name).
fn covers(pat: &[&str], parts: &[&str]) -> bool {
    match pat.split_first() {
        None => true,
        Some((&"**", rest)) => covers(rest, parts) || (!parts.is_empty() && covers(pat, &parts[1..])),
        Some((seg, rest)) => parts.split_first().map(|(p, more)| glob(seg, p) && covers(rest, more)).unwrap_or(false),
    }
}

/// One segment against its pattern, where `*` matches any run of characters.
fn glob(pat: &str, name: &str) -> bool {
    let Some((head, tail)) = pat.split_once('*') else { return pat == name };
    let Some(mut rest) = name.strip_prefix(head) else { return false };
    let pieces: Vec<&str> = tail.split('*').collect();
    let (last, middle) = pieces.split_last().expect("split gives one piece at least");
    for piece in middle {
        match rest.find(piece) {
            Some(i) => rest = &rest[i + piece.len()..],
            None => return false,
        }
    }
    rest.len() >= last.len() && rest.ends_with(last)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Peer {
    id: String,
    name: String,
    linked: u64,
    /// What the two devices agreed about this link, as last set on either ([`Link`]).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    link: Option<Link>,
    /// When the device last answered (ms since 1970) and how (`direct` or `relay`), so a start does not forget it. Written at most
    /// about once a minute ([`Peer::seen`]). Absent in files saved by older versions, and until the device has answered.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    last_seen: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    via: Option<String>,
    /// The name the device last called itself. `name` follows it when it changes, and stays as the person set it ("Rename") until
    /// the device announces a different one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    announced: Option<String>,
    /// Set on the device that showed the link code, until the other device has shown that it holds the link too: its answer to
    /// the code may never have reached it, and then it does not know it is linked. Absent once confirmed, on the device that
    /// read the code, and in files saved by older versions.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    unconfirmed: bool,
    /// Where the device is on Reticulum, once known (from its link code, its pairing or its file list).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    rns: Option<RnsPeer>,
}

/// The least time between two writes of a device's last seen time.
const SEEN_SAVE_EVERY_MS: u64 = 60_000;

impl Peer {
    /// Notes that the device answered at `now` through `via`. True when that changed what is saved (the first time, and then at
    /// most once in [`SEEN_SAVE_EVERY_MS`]), so the caller writes the file.
    fn seen(&mut self, now: u64, via: &str) -> bool {
        let due = match self.last_seen {
            None => true,
            Some(t) => now < t || now - t >= SEEN_SAVE_EVERY_MS,
        };
        if due {
            self.last_seen = Some(now);
            self.via = Some(via.to_string());
        }
        due
    }

    /// Takes the name the device now calls itself. True when it was new (the caller writes the file). A name the person gave this
    /// device here stays until the device announces a different one.
    fn adopt_name(&mut self, announced: &str) -> bool {
        let announced = announced.trim();
        if announced.is_empty() || self.announced.as_deref() == Some(announced) {
            return false;
        }
        self.announced = Some(announced.to_string());
        self.name = announced.to_string();
        true
    }
}

/// What two linked devices keep about their link, the same on both: the app's value (for Cache, how settings go between them:
/// `{"mode": "match" | "send" | "off", "from": <the device the settings come from>, ...}`) and when it was last set. Each
/// device sends its copy with its file list; the one set later is taken by the other (`set_link`), so the device the person
/// chooses it on is where it comes from. The engine itself reads only `mode`, for [`Config::with`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct Link {
    v: Value,
    t: u64,
}

/// Who answered a link's first question and when (`by`, `at` in the app's value), if anyone has.
fn link_answer(l: &Link) -> Option<(&str, u64)> {
    let by = l.v.get("by")?.as_str()?;
    Some((by, l.v.get("at").and_then(|a| a.as_u64()).unwrap_or(u64::MAX)))
}

/// Whether `theirs` (the copy `peer` sent) replaces `mine`, so both devices end up with the same one. The first answer to the
/// link's question is the pair's: a record with an answer beats one without; of two answers the earlier `at` wins, then the
/// lower device id. The same answer on both: the later `t` wins (a change made since on the device's page), and on the same
/// `t` the device with the greater key, so both still agree.
fn link_replaces(mine: &Link, theirs: &Link, peer: &str, me: &str) -> bool {
    match (link_answer(mine), link_answer(theirs)) {
        (None, Some(_)) => return true,
        (Some(_), None) => return false,
        (Some(a), Some(b)) if a != b => return (b.1, b.0) < (a.1, a.0),
        _ => {}
    }
    theirs.t > mine.t || (theirs.t == mine.t && theirs.v != mine.v && peer > me)
}

/// A link's kind for [`Config::with`]: its `mode`, or `"match"` while it has none (a link only an older version of the other
/// device knows about; every link here has one, see [`new_link`] and [`migrate_links`]).
fn link_mode(link: Option<&Link>) -> &str {
    link.and_then(|l| l.v.get("mode")).and_then(|m| m.as_str()).unwrap_or("match")
}

/// Names a set of secrets for one device without saying what they are (blake3 of their JSON), so it can tell when they change.
fn secrets_digest(m: &BTreeMap<String, String>) -> String {
    blake3::hash(&serde_json::to_vec(m).unwrap_or_default()).to_hex().to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Share {
    id: String,
    name: String,
    path: PathBuf,
    /// Clones from a round stop being current if this folder is removed, added again, or re-pointed.
    #[serde(skip)]
    generation: Arc<()>,
}

impl Share {
    fn new(id: String, name: String, path: PathBuf) -> Self {
        Self { id, name, path, generation: Arc::new(()) }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct Saved {
    name: String,
    #[serde(default)]
    peers: Vec<Peer>,
    #[serde(default)]
    shares: Vec<Share>,
    /// The links made before new links started Off have been given `"match"` ([`migrate_links`]); done once, never again.
    #[serde(default)]
    links_migrated: bool,
    /// The devices this one has unlinked, signed, kept [`REMOVAL_KEEP_MS`] and offered to every linked device in its file list
    /// ([`Removal`]). Absent in files saved by builds before this one.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    removals: Vec<Removal>,
    /// The devices this one was linked with and no longer is (it unlinked them, or was told to, or the other device unlinked
    /// this one), with when, kept [`REMOVAL_KEEP_MS`]. Over Reticulum a hello from one of them is answered "not linked"
    /// ([`Transport::set_former`]), which is how it learns it was unlinked. Absent in files saved by builds before this one.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    former: Vec<Former>,
}

/// A device that used to be linked, and when it was dropped (ms since 1970).
#[derive(Debug, Clone, Serialize, Deserialize)]
struct Former {
    id: String,
    t: u64,
}

/// How long an unlink is kept and offered to the other linked devices: 30 days.
const REMOVAL_KEEP_MS: u64 = 30 * 24 * 60 * 60 * 1000;

/// The start of what a Removal signs.
const REMOVAL_PREFIX: &[u8] = b"cache remove v1";

/// "`by` unlinked `target` at `t`", signed with `by`'s device key. A device that unlinks another hands this to the devices it is
/// still linked with, in its file list, so they unlink it too. Older builds do not know the field and ignore it.
#[derive(Debug, Clone, Serialize, Deserialize)]
struct Removal {
    /// The unlinked device's id.
    target: String,
    /// The id of the device that unlinked it (and signed).
    by: String,
    /// When (ms since 1970, on `by`'s clock).
    t: u64,
    /// `by`'s signature over [`removal_message`], hex.
    sig: String,
}

/// What a Removal's signature covers: the prefix, the target's id and the time (8 bytes, big endian).
fn removal_message(target: &str, t: u64) -> Vec<u8> {
    let mut m = REMOVAL_PREFIX.to_vec();
    m.extend_from_slice(target.as_bytes());
    m.extend_from_slice(&t.to_be_bytes());
    m
}

fn sign_removal(key: &SecretKey, target: &str, t: u64) -> Removal {
    let sig = data_encoding::HEXLOWER.encode(&key.sign(&removal_message(target, t)).to_bytes());
    Removal { target: target.to_string(), by: key.public().to_string(), t, sig }
}

/// Whether `r.sig` is `r.by`'s signature over the removal.
fn removal_checks_out(r: &Removal) -> bool {
    let Ok(by) = r.by.parse::<PublicKey>() else { return false };
    let Ok(bytes) = data_encoding::HEXLOWER.decode(r.sig.as_bytes()) else { return false };
    let Ok(bytes) = <[u8; 64]>::try_from(bytes.as_slice()) else { return false };
    by.verify(&removal_message(&r.target, r.t), &Signature::from_bytes(&bytes)).is_ok()
}

/// A link as it is made: Off, waiting for the person's answer (`ask`), until either device sets it. Its time is 0, so any
/// link set later on either device wins, and both devices start with the same one.
fn new_link() -> Link {
    Link { v: json!({"mode": "off", "ask": true}), t: 0 }
}

/// Once, the first time this version opens: every link made before new links started Off, still with no kind, becomes
/// `"match"` (what it counted as), so only links made from now on start Off. Returns whether anything changed.
fn migrate_links(saved: &mut Saved) -> bool {
    if saved.links_migrated {
        return false;
    }
    for p in saved.peers.iter_mut().filter(|p| p.link.is_none()) {
        p.link = Some(Link { v: json!({"mode": "match"}), t: 0 });
    }
    saved.links_migrated = true;
    true
}

/// Local-only facts about a file in a shared folder: the size and modification time it had when it was last hashed.
type Seen = BTreeMap<String, (u64, i64)>;

/// Files this device is writing into a shared folder, by path, recorded before the first byte goes in. Copying a finished file
/// into place is not instant (on a phone the store and the shared folders are on different file systems, so a big file takes
/// seconds), and if Cache is stopped meanwhile the next start finds a half-written file here: it is replaced, never taken for an
/// edit and sent to the other devices. While a path is listed, its file being missing is not a delete either.
type Writes = BTreeMap<String, Entry>;

/// What [`Inner::relocate`] calls the original while the store hands the same content back.
const ASIDE_SUFFIX: &str = ".cache-sync-old";

/// One shared folder as a peer describes it.
#[derive(Debug, Clone, Serialize, Deserialize)]
struct RemoteShare {
    id: String,
    name: String,
    index: Index,
    /// The fingerprint of what decides the view of this folder the sender gives the device it sends this to
    /// ([`ViewInputs::fingerprint`]); older versions do not say.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    fp: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct RemoteIndex {
    /// Additive bounded contact RPC capability; old peers omit it.
    #[serde(default)]
    contact:bool,
    name: String,
    shares: Vec<RemoteShare>,
    /// The free space on the device that sent it (older versions do not say).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    free_bytes: Option<u64>,
    /// The sender's copy of its link with the device it sends this to ([`Link`]).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    link: Option<Link>,
    /// The sender keeps links (older versions do not).
    #[serde(default)]
    links: bool,
    /// The sender holds secrets for the device it sends this to ([`secrets_digest`]); the device asks for them when it changes.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    secrets: Option<String>,
    /// The sender's Reticulum destination and its device key's signature over it (older versions do not say), so a link made
    /// before Reticulum learns where to reach the sender.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    rns: Option<RnsProof>,
    /// The devices the sender has unlinked, signed by it, so this one unlinks them too (older versions do not say).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    removed: Vec<Removal>,
    /// The sender answers the summary and differences requests ([`Delta`]); older versions do not say. A summary is this same
    /// structure with no entries in its shares (only each share's id, name, epoch, counter and fingerprint).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    summary: bool,
    /// In a summary: the file the sender is fetching right now (from this device or another): the shared folder's id and how far it
    /// has got, no path. It is how a device that only sends sees a transfer to the other one (older versions do not say).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    fetching: Option<Fetching>,
    /// A hash of the sender's entry points, removals included ([`entries::version`]); the device that sees another one than its own
    /// asks for the list (`cache.entries`). Older versions do not say, and are not asked.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    entries_v: Option<String>,
    /// Summaries we received but could not expand over this link. Local round information, never sent to a peer.
    #[serde(skip)]
    held_shares: Vec<String>,
}

/// What a device says of the file it is fetching at the moment: no path, only the folder and the progress.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct Fetching {
    share: String,
    size: u64,
    done: u64,
}

/// What a device last served of one file to a linked device that fetches it from this one ([`Inner::serving`]).
#[derive(Debug, Clone)]
struct Serving {
    hash: String,
    /// The folder holding the file, and its size there; none when no folder of this device lists the hash.
    share: Option<String>,
    size: u64,
    /// The highest byte offset a window served reached.
    high: u64,
    at: Instant,
}

/// What the status says an item that a link's class holds back is waiting for.
const WAITING_FOR_FASTER: &str = "Waiting for Wi-Fi or a hotspot";
/// What the status says a file waits for when the entry point its device is reached through takes no file that big (its cap).
const WAITING_FOR_WIFI: &str = "Bigger files wait for Wi-Fi";

/// An item the link's class does not allow now: a file too big for it (or of a big kind), or a folder's whole list. Not a
/// failure: it stays wanted and goes when the link allows it.
#[derive(Debug)]
struct Waiting;

impl std::fmt::Display for Waiting {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(WAITING_FOR_FASTER)
    }
}

impl std::error::Error for Waiting {}

/// A file bigger than the cap of the entry point its device is reached through: like [`Waiting`], not a failure; it goes when the
/// route is no longer through a capped entry (Wi-Fi is back, another way is up) or the cap is raised.
#[derive(Debug)]
struct WaitingCap;

impl std::fmt::Display for WaitingCap {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(WAITING_FOR_WIFI)
    }
}

impl std::error::Error for WaitingCap {}

/// What a fetch fails with when every device that lists the file has said it cannot supply it, and none has changed its list of
/// files since: the file stays wanted, nothing is asked, and nothing more is logged (the first answer was).
#[derive(Debug)]
struct Unavailable;

impl std::fmt::Display for Unavailable {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("no device that lists it can supply it right now")
    }
}

impl std::error::Error for Unavailable {}

fn is_unavailable(e: &anyhow::Error) -> bool {
    e.chain().any(|c| c.downcast_ref::<Unavailable>().is_some())
}

fn is_waiting(e: &anyhow::Error) -> bool {
    e.chain().any(|c| c.downcast_ref::<Waiting>().is_some() || c.downcast_ref::<WaitingCap>().is_some())
}

fn is_waiting_cap(e: &anyhow::Error) -> bool {
    e.chain().any(|c| c.downcast_ref::<WaitingCap>().is_some())
}

/// A held back item as the status lists it: (device, folder id, path; empty for a folder's whole list).
type WaitKey = (String, String, String);

/// How long a link must allow what is held back before a retry, after `cancels` slow cancels in a row: the base, doubled for each
/// one, up to `cap`.
fn backoff_hold(base: Duration, cancels: u32, cap: Duration) -> Duration {
    base.saturating_mul(1u32.checked_shl(cancels).unwrap_or(u32::MAX)).min(cap)
}

/// A device that is served windows is "fetching from this one" until this long after the last window.
const SERVING_FOR: Duration = Duration::from_secs(10);
/// What a summary says of the other device's fetch is a look at one moment, so it is shown only this long after that look (or
/// twice the interval, when that is shorter): a fetch that stopped since (it ended, failed or was cancelled) is not kept on show
/// until the next look, which can be hours away.
const SUMMARY_FETCHING_FOR: Duration = Duration::from_secs(20);
/// The key in the notice queues for "this device's entry points changed" (not a folder's id: those are never empty or start with NUL).
const ENTRIES_NOTICE: &str = "\u{0}entries";
/// Notices to one device are sent at most this often (a burst of writes makes one, with the latest counter).
const NOTICE_EVERY: Duration = Duration::from_millis(800);
/// A device heard reachable again is asked this long after: a round at that very instant can ask before the link can be made.
const REACHABLE_DELAY: Duration = Duration::from_secs(2);

/// What one round covers: everything (the rounds on their own, and `sync_now` with no scope), or, for `sync_now` with a scope,
/// one linked device, some shared folders, and within them the paths `paths` covers (patterns as for [`Config::exclude`]).
#[derive(Debug, Clone, Default)]
struct Scope {
    peer: Option<String>,
    shares: Option<Vec<String>>,
    paths: Option<Vec<String>>,
    /// The rounds of the loop between Sync nows: only these devices (those that are due), the rest left alone.
    peers: Option<Vec<String>>,
}

impl Scope {
    fn whole(&self) -> bool {
        self.peer.is_none() && self.shares.is_none() && self.paths.is_none() && self.peers.is_none()
    }

    fn has_share(&self, id: &str) -> bool {
        self.shares.as_ref().map(|s| s.iter().any(|x| x == id)).unwrap_or(true)
    }

    fn has_peer(&self, id: &str) -> bool {
        self.peer.as_deref().map(|p| p == id).unwrap_or(true) && self.peers.as_ref().map(|l| l.iter().any(|p| p == id)).unwrap_or(true)
    }

    fn covers(&self, requested: &Self) -> bool {
        let peers = match &requested.peer {
            Some(peer) => self.has_peer(peer),
            None => self.peer.is_none() && self.peers.is_none(),
        };
        let shares = match &requested.shares {
            Some(shares) => shares.iter().all(|id| self.has_share(id)),
            None => self.shares.is_none(),
        };
        peers && shares && (self.paths.is_none() || self.paths == requested.paths)
    }

    /// A round of the loop that asked at least one device counts as a round; one that only rescanned does not.
    fn counts(&self) -> bool {
        self.whole() || (self.peer.is_none() && self.shares.is_none() && self.paths.is_none() && self.peers.as_ref().is_some_and(|l| !l.is_empty()))
    }

    /// `remote` narrowed to the paths of the scope.
    fn narrow(&self, remote: &Index) -> Index {
        match &self.paths {
            None => remote.clone(),
            Some(p) => Index { files: remote.files.iter().filter(|(rel, _)| excluded(p, rel)).map(|(k, v)| (k.clone(), v.clone())).collect(), ..Index::default() },
        }
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all="snake_case")]
enum ConnectionState { #[default] Idle, Checking, Connected, Unreachable }

mod sync_request;

tokio::task_local! { static CONTACT_EPOCH: Arc<()>; static CONTACT_PEER_EPOCH:Arc<()>; }

#[derive(Debug, Clone)]
struct ContactTicket { epoch:Arc<()>, proof:Option<Arc<()>>,peer:String,peer_epoch:Arc<()> }

struct MetadataResult {
    ticket: ContactTicket,
    response: Result<(RemoteIndex, String)>,
    contact_failed: bool,
}

#[derive(Debug, Clone, Default)]
struct PeerState {
    connection_state:ConnectionState,
    contact:Option<Arc<()>>,
    contact_observed:Option<tokio::time::Instant>,
    inbound_at:Option<tokio::time::Instant>,
    inbound_seen:Option<u64>,
    inbound_via:Option<String>,
    metadata_epoch:Arc<()>,
    file_epoch:Arc<()>,
    recovery_origin:Option<tokio::time::Instant>,
    recovery_late:bool,
    recovery_elapsed_ms:Option<u64>,
    last_seen: Option<u64>,
    via: Option<String>,
    error: Option<String>,
    index: Option<RemoteIndex>,
    /// Metadata freshness is not renewed by lightweight authenticated liveness.
    index_received_at: Option<u64>,
}

#[derive(Debug, Clone, Serialize)]
struct Transfer {
    /// The shared folder's id (`share` is its name).
    share_id: String,
    share: String,
    path: String,
    size: u64,
    done: u64,
    from: Vec<String>,
    #[serde(skip)]
    provider_ids:Vec<String>,
    #[serde(skip)]
    progress_observed:tokio::time::Instant,
    verified_at_ms:Option<u64>,
    via:Option<String>,
}

#[derive(Default)]
struct Run {
    connector:Arc<()>,
    connector_started:Option<tokio::time::Instant>,
    peers: HashMap<String, PeerState>,
    transfer: Option<Transfer>,
    paused: Option<String>,
    log: Vec<ActivityNote>,
    rounds: u64,
    last_round: Option<u64>,
}

struct ActivityNote {
    at: u64,
    text: String,
    recovery_key: Option<String>,
    restored_locally: bool,
}

impl Run {
    fn note(&mut self, msg: impl Into<String>) {
        self.push_note(msg.into(), None);
    }

    fn push_note(&mut self, text: String, recovery_key: Option<String>) {
        self.push_activity(text, recovery_key, false);
    }

    fn push_activity(&mut self, text: String, recovery_key: Option<String>, restored_locally: bool) {
        self.log.push(ActivityNote { at: now_ms(), text, recovery_key, restored_locally });
        if self.log.len() > 200 {
            self.log.drain(..self.log.len() - 200);
        }
    }
}

/// What one linked device last sent of its secrets: their digest, and the secrets until the app takes them.
type Received = (String, Option<BTreeMap<String, String>>);

struct InventoryRoot {
    configured: PathBuf,
    canonical: Option<PathBuf>,
}

fn inventory_root_path(path: &Path, device: &Path) -> Result<PathBuf> {
    anyhow::ensure!(path.is_absolute(), "an absolute inventory path is required");
    let path = path.canonicalize().with_context(|| format!("could not resolve inventory root {}", path.display()))?;
    anyhow::ensure!(path.is_dir(), "inventory root is not a directory");
    anyhow::ensure!(!path.starts_with(device) && !device.starts_with(&path), "sync storage cannot be a group inventory root");
    Ok(path)
}

struct Inner {
    startup_stop: Notify,
    #[cfg(any(target_os = "linux", target_os = "android", target_os = "ios"))]
    deferred_carrier: Mutex<Option<StartupCarrier>>,
    #[cfg(feature = "diagnostics")]
    diagnostic_generation: u64,
    dir: PathBuf,
    me: String,
    /// This device's key: signs rosters and vouches for its Reticulum identity ([`groups`]).
    device: SecretKey,
    /// The groups this device is in ([`groups`]).
    groups: groups::Groups,
    /// Local group-sync choices and item provenance.
    circles: circles::Catalogue,
    group_preferences: groups::preferences::Preferences,
    group_exchange: bool,
    group_only: bool,
    group_inventory_roots: Mutex<BTreeMap<circles::Folder, InventoryRoot>>,
    group_inventory_ready: AtomicBool,
    group_inventory_start: tokio::sync::Notify,
    /// The network: Reticulum ([`transport`]).
    net: Arc<dyn Transport>,
    store: Blobs,
    saved: Mutex<Saved>,
    /// Live hash offers per share. The peer and share modes are checked at lookup time.
    linked_offers: Mutex<HashMap<String, LinkedOffers>>,
    /// Serializes index and offer-policy writers without making window requests
    /// wait for index I/O or for a map to be built.
    linked_offer_updates: Mutex<()>,
    /// The same fence serves one ID across every generation, including removal and re-addition.
    share_writes: Mutex<HashMap<String, Weak<Mutex<()>>>>,
    /// Devices whose Gate refused the last check-in with 403 "not linked", and when the first of those was (see
    /// [`Inner::refused_by`]). In memory only: a restart starts the count again, which can only keep a link longer.
    refused: Mutex<HashMap<String, Instant>>,
    /// The unlinks refused as older than their link (target, by, time), so the line is said once ([`Inner::apply_removals`]).
    refused_removals: Mutex<std::collections::HashSet<(String, String, u64)>>,
    /// The code being shown, and until when.
    /// The short code being shown (only one code is live at a time: showing one ends the other kind).
    short: Mutex<Option<ShortCode>>,
    /// Tests only: how far the short code's clock is moved on.
    code_skew_ms: AtomicU64,
    run: Mutex<Run>,
    #[cfg(all(feature="internal-acceptance",any(target_os="linux",target_os="android",target_os="ios")))]
    internal_fault:internal_fault::Control,
    connector_changed:Notify,
    connector_pending:Mutex<Option<Instant>>,
    connector_wake:Notify,
    route_task:Mutex<Option<tokio::task::JoinHandle<()>>>,
    runtime:tokio::runtime::Handle,
    /// Hashes being fetched or about to be: kept from garbage collection so an interrupted transfer resumes.
    wanted: Arc<Mutex<HashSet<Hash>>>,
    group_wanted: Arc<Mutex<HashMap<Hash, usize>>>,
    group_space: space::Ledger,
    wake: Notify,
    wake_sync: Notify,
    /// The round interval, and when each asking device last woke a round: a device that asks may have changes, so a round comes
    /// soon, but at most once per interval per device (two idle devices asking each other must not keep each other awake).
    every: Duration,
    asked_at: Mutex<HashMap<String, Instant>>,
    /// Per device: the files (share id, path) a round wanted from it and could not get whole. While any is left the device is not
    /// quiet ([`Inner::quiet_peer`]): the timer round retries them.
    held_from: Mutex<HashMap<String, HashSet<(String, String)>>>,
    network: AtomicBool,
    /// The phone is on mobile data and the person has not allowed it for downloads (`set_policy` `metered`, or [`Config::metered`]):
    /// a link that uses mobile data counts as no faster than Medium, so only notes and files up to 10 MiB go and the big kinds wait
    /// for Wi-Fi ([`Transport::set_metered`]; Wi-Fi, hotspot and Bluetooth links are not affected). Kept here for the status.
    metered: AtomicBool,
    /// Relay for others ([`Config::relay_for_others`], `set_relay`), kept here for the status.
    relay_for_others: AtomicBool,
    reserve: AtomicU64,
    round: tokio::sync::Mutex<()>,
    round_reports: Mutex<sync_request::Reports>,
    stop: AtomicBool,
    /// A rescan left a file that was still being written: the next round comes after [`SETTLE`], not the full interval.
    settle_again: Arc<AtomicBool>,
    /// Files dated in the future (a device with a wrong clock), by share then path: the size and modification time each was
    /// last seen with, and since when. Their date cannot say whether they are still being written, so they count as settled
    /// once they have stayed the same for [`SETTLE`]. In memory only; an entry goes when its file settles, changes or goes.
    settling: Mutex<HashMap<String, HashMap<String, Settling>>>,
    /// The first round has put right what an interrupted write left (see [`Writes`]).
    recovered: AtomicBool,
    /// What never syncs, by share id ([`Config::exclude`]).
    exclude: BTreeMap<String, Vec<String>>,
    /// [`Config::local_deletes`].
    local_deletes: BTreeMap<String, Vec<String>>,
    /// [`Config::only`], as `set_only` last left it.
    only: Mutex<BTreeMap<String, Vec<String>>>,
    /// [`Config::last`].
    last: BTreeMap<String, Vec<String>>,
    /// [`Config::hidden`].
    hidden: BTreeMap<String, Vec<String>>,
    /// [`Config::quiet`].
    quiet: HashSet<String>,
    /// [`Config::never_fetch`], as `set_never_fetch` last left it.
    never_fetch: Mutex<BTreeMap<String, Vec<String>>>,
    /// [`Config::off`], as `set_off` last left it.
    off: Mutex<BTreeMap<String, Vec<String>>>,
    /// [`Config::send_gate`], as `set_gate` last left it.
    send_gate: Mutex<BTreeMap<String, SendGate>>,
    /// Deletes kept here that `set_only` made fetchable again, by share: forgotten by the next rescan of the share, inside its
    /// round, so a round already running cannot write them back (set_only does not wait for the round).
    refetch: Mutex<HashMap<String, Vec<String>>>,
    /// [`Config::with`], as `set_share_with` last left it.
    with: Mutex<BTreeMap<String, Vec<String>>>,
    /// Secrets for one linked device each (the app's API keys the person ticked for it), by device: in memory only, never
    /// written anywhere by the engine, and sent only to that device over its own end-to-end encrypted connection when it asks.
    secrets: Mutex<HashMap<String, BTreeMap<String, String>>>,
    /// [`Config::device_kind`], when valid.
    device_kind: Option<String>,
    /// The secrets each linked device last sent here, by device: their digest (so they are asked for once per change) and,
    /// until the app takes them (`take_secrets`), the secrets themselves. In memory only.
    received: Mutex<HashMap<String, Received>>,
    /// Linked devices whose file list said they answer summaries and differences ([`RemoteIndex::summary`]); in memory only
    /// (a saved mirror also says so, see [`Inner::peer_has_summary`]).
    summary_peers: Mutex<HashSet<String>>,
    /// This device's entry points (the rnsds the person entered) and the removals still remembered: `entry_points.json`.
    entries: Mutex<Vec<entries::Record>>,
    /// Entry points the test block gave, always on the node beside the list (never saved).
    extra_entries: Vec<entries::EntryPoint>,
    /// The `entries_v` each linked device had when its list was last taken, so a list is not asked for twice.
    entries_seen: Mutex<HashMap<String, String>>,
    /// How many times another device has been asked for its entry points: for the tests.
    asked_entries: AtomicU64,
    /// How many summary, differences and whole-list requests this device has made: for the tests.
    asked_summary: AtomicU64,
    asked_diff: AtomicU64,
    asked_full: AtomicU64,
    /// Step 3 part 2. How often a device that answers summaries and is reached over Reticulum is asked for a summary when nothing
    /// else asked (the safety round).
    safety: Duration,
    /// Linked devices a round is due with (a notice came, or they are reachable again), and the wake that says so.
    due: Mutex<HashSet<String>>,
    wake_due: Notify,
    /// Why each due device is due, for the line a round says ("notice from <name>"); and why the loop was woken for a whole round
    /// (the first cause that woke it since it last ran).
    due_why: Mutex<HashMap<String, String>>,
    wake_why: Mutex<Option<String>>,
    #[cfg(all(feature = "test-hooks", debug_assertions))]
    test_round_trace: std::sync::OnceLock<test_round_trace::Target>,
    /// When each linked device was last asked in a round (the safety round counts from it).
    last_contact: Mutex<HashMap<String, Instant>>,
    /// Folders whose counter or epoch moved and whose linked devices have not been told yet, and the wake that says so.
    notice_dirty: Mutex<HashSet<String>>,
    /// Files other devices said they do not have, per (device, hash): what stops this device asking again ([`missing`]).
    missing: Mutex<missing::Memo>,
    /// Hashes of files whose source this device cannot read: left out of the list it gives out ([`ViewInputs::unreadable`]).
    unreadable: Mutex<HashSet<String>>,
    publishing_libraries: Mutex<BTreeSet<String>>,
    /// Hashes being re-checked now, so a burst of asks for one file is one check.
    unreadable_checking: Mutex<HashSet<String>>,
    /// How many "not found" answers this device took from other devices (the tests count asks by it).
    not_found_taken: AtomicU64,
    notice_wake: Notify,
    /// Per linked device, the folders a notice is waiting to be sent for, and whether a task is sending to it now.
    notice_out: Mutex<HashMap<String, (HashSet<String>, bool)>>,
    notice_sent: AtomicU64,
    notice_got: AtomicU64,
    /// Small files taken from a device's page of differences, and ones whose bytes did not match the entry's hash.
    inline_ok: AtomicU64,
    inline_bad: AtomicU64,
    /// What each linked device is being served from this device's files (the windows it asks for), by device.
    serving: Mutex<HashMap<String, Serving>>,
    /// Linked devices that have asked this device something since it started: they can reach it, so they can send it notices.
    /// (A device only this one can reach has to be polled, as before.)
    heard_from: Mutex<HashSet<String>>,
    /// Linked devices heard reachable again, and when a round with each becomes due ([`REACHABLE_DELAY`]).
    reach_pending: Mutex<HashMap<String, Instant>>,
    /// [`Config::resume_check_ms`] and [`Config::resume_hold_ms`].
    resume_check: Duration,
    resume_hold: Duration,
    /// Per device: since when its link has allowed what was held back from it.
    resume_since: Mutex<HashMap<String, Instant>>,
    /// [`Config::resume_backoff_max_ms`].
    resume_cap: Duration,
    /// Per device: how many retries the watcher started ended as a slow cancel, one after the other (the hold doubles for each).
    resume_cancels: Mutex<HashMap<String, u32>>,
    /// Devices the watcher started a round for whose result is not known yet: the next item of one that goes back to waiting is a
    /// slow cancel.
    resume_trial: Mutex<HashSet<String>>,
    /// Per device: the node's interface count of changes when the watcher last looked.
    resume_gen: Mutex<HashMap<String, u64>>,
    /// Per device: the count of changes of the usable network ([`Inner::note_network_change`]) when the watcher last looked.
    resume_net_gen: Mutex<HashMap<String, u64>>,
    /// Counts changes of the network this device may use (Wi-Fi or data up or down: the policy, `network_changed`).
    net_gen: AtomicU64,
    /// Wakes the resume watcher when the network changes.
    resume_wake: Notify,
    /// Tests only: when (ms since 1970) a round was started by the resume watcher.
    #[cfg(feature = "test-hooks")]
    resume_fires: Mutex<Vec<(u64, &'static str, u32)>>,
    /// What each link's class holds back now, per item ([`WaitKey`]) and its size. Kept in step with `held_from`.
    waiting: Mutex<BTreeMap<WaitKey, u64>>,
    /// The files of `waiting` that wait for an entry point's cap (their reason is [`WAITING_FOR_WIFI`], not the link's speed).
    waiting_cap: Mutex<BTreeSet<WaitKey>>,
    /// Windows this device refused because the file was bigger than the cap of the entry point the asker came in through.
    refused_cap: AtomicU64,
    /// [`Config::bulk`].
    bulk: HashSet<String>,
    /// [`Config::medium_page_bytes`].
    medium_page: usize,
    /// The one-time move of an older store into the new one has finished (or there was none); rounds wait for it.
    store_ready: AtomicBool,
    /// While that move runs: bytes done and bytes in all.
    store_move: Mutex<Option<(u64, u64)>>,
}

/// A file dated in the future as a rescan last saw it: its size and modification time, and since when they have not changed.
type Settling = ((u64, i64), Instant);

pub struct SyncEngine {
    rt: tokio::runtime::Runtime,
    inner: Arc<Inner>,
    /// Drop after the runtime and its workers have finished with the store.
    _folder: SyncFolderLease,
    _diagnostic: diagnostics::EngineGuard,
    deferred_workers: Mutex<Option<Duration>>,
    network_start_deadline: Option<Instant>,
    network_start_pending: AtomicBool,
}

#[derive(Debug)]
enum StartupFailure {
    TimedOut,
    Cancelled,
}

impl std::fmt::Display for StartupFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::TimedOut => "sync session expired while opening",
            Self::Cancelled => "sync startup was cancelled",
        })
    }
}

impl std::error::Error for StartupFailure {}

fn check_startup_deadline(deadline: Option<Instant>) -> std::result::Result<(), StartupFailure> {
    if deadline.is_some_and(|end| Instant::now() >= end) {
        return Err(StartupFailure::TimedOut);
    }
    Ok(())
}

#[cfg(any(target_os = "linux", target_os = "android", target_os = "ios"))]
struct StartupCarrier {
    transport: Arc<rns_transport::MultiTransport>,
    interfaces: Vec<cache_rns::Iface>,
    pair_local_tcp: bool,
}

#[cfg(any(target_os = "linux", target_os = "android", target_os = "ios"))]
impl StartupCarrier {
    async fn start(self, inner: &Arc<Inner>, deadline: Option<Instant>) -> Result<()> {
        let start = async {
            #[cfg(all(feature = "test-hooks", debug_assertions))]
            {
                let hold = inner.dir.join("test-hold-carrier");
                if hold.exists() {
                    std::fs::write(inner.dir.join("test-carrier-admitting"), b"waiting")?;
                    while hold.exists() {
                        tokio::time::sleep(Duration::from_millis(20)).await;
                    }
                }
            }
            self.transport.start_rns(
                inner.device.clone(), inner.store.raw(), inner.clone(), self.interfaces, self.pair_local_tcp,
            ).await
        };
        // Dropping startup joins any reactor it had already spawned.
        tokio::select! {
            biased;
            _ = inner.startup_stop.notified() => {
                check_startup_deadline(deadline)?;
                Err(StartupFailure::Cancelled.into())
            }
            result = async {
                if let Some(end) = deadline {
                    tokio::time::timeout_at(end.into(), start).await.map_err(|_| StartupFailure::TimedOut)?
                } else {
                    start.await
                }
            } => result,
        }
    }
}

mod folder_lease;
pub use folder_lease::SyncFolderLease;

/// Why a link code cannot be read. The text is what the person may be shown; [`LinkCodeError::kind`] is the stable name the app
/// tells the cases apart by (the answer's `kind`, never the text).
#[derive(Debug, PartialEq, Eq)]
pub enum LinkCodeError {
    /// Not a Cache link code at all.
    NotACode,
    /// A `CACHE1-` code: made by a Cache that linked over iroh, which this Cache no longer speaks.
    Older,
    /// `CACHE<n>-` with n above 1: made by a newer Cache.
    Newer,
}

impl LinkCodeError {
    pub fn kind(&self) -> &'static str {
        match self {
            Self::NotACode => "link_code_not_a_code",
            Self::Older => "link_code_older",
            Self::Newer => "link_code_newer",
        }
    }
}

impl std::fmt::Display for LinkCodeError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::NotACode => "this is not a Cache link code",
            Self::Older => "This link code is from an older Cache; ask for a new one",
            Self::Newer => "this link code is from a newer version of Cache",
        })
    }
}

impl std::error::Error for LinkCodeError {}

/// Stable kinds for link failures that the app can explain without relying on engine wording.
#[derive(Debug, PartialEq, Eq)]
pub enum LinkFailure {
    NoReach,
    NoReticulum,
    CodeUsed,
    CodeWrong,
}

impl LinkFailure {
    pub fn kind(&self) -> &'static str {
        match self {
            Self::NoReach => "link_no_reach",
            Self::NoReticulum => "link_no_reticulum",
            Self::CodeUsed => "link_code_used",
            Self::CodeWrong => "link_code_wrong",
        }
    }

    fn from_kind(kind: &str) -> Option<Self> {
        match kind {
            "link_no_reach" => Some(Self::NoReach),
            "link_no_reticulum" => Some(Self::NoReticulum),
            "link_code_used" => Some(Self::CodeUsed),
            "link_code_wrong" => Some(Self::CodeWrong),
            _ => None,
        }
    }
}

impl std::fmt::Display for LinkFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::NoReach => crate::transport::NO_REACH,
            Self::NoReticulum => NO_RETICULUM,
            Self::CodeUsed => "that code is not being shown any more",
            Self::CodeWrong => "that code is not right",
        })
    }
}

impl std::error::Error for LinkFailure {}

/// The kind of a failure that is a [`LinkCodeError`], for the answer to the app.
pub fn error_kind(e: &anyhow::Error) -> Option<&'static str> {
    e.downcast_ref::<LinkCodeError>().map(LinkCodeError::kind)
        .or_else(|| e.downcast_ref::<LinkFailure>().map(LinkFailure::kind))
        .or_else(|| e.is::<folder_lease::Busy>().then_some("sync_busy"))
        .or_else(|| e.downcast_ref::<StartupFailure>().map(|failure| match failure {
            StartupFailure::TimedOut => "startup_timeout",
            StartupFailure::Cancelled => "cancelled",
        }))
}

/// The short code's prefix, and how long its base32 body is (21 bytes: the 16 byte destination, the 5 byte secret).
const SHORT_PREFIX: &str = "CACHE";
const SHORT_LEN: usize = 34;

/// `CACHE-` then base32 of the destination and the secret, in groups of four.
fn encode_short(dest: &[u8; 16], secret: &[u8; 5]) -> String {
    let mut raw = dest.to_vec();
    raw.extend_from_slice(secret);
    let body = data_encoding::BASE32_NOPAD.encode(&raw);
    let groups: Vec<&str> = body.as_bytes().chunks(4).map(|c| std::str::from_utf8(c).unwrap_or("")).collect();
    format!("{SHORT_PREFIX}-{}", groups.join("-"))
}

/// Reads a short code: its Reticulum destination and its one-time secret. Case, spaces and dashes do not matter; the prefix may
/// come with or without its dash. A `CACHE1-` code is an older Cache's, a higher number a newer one's.
fn decode_any(s: &str) -> Result<([u8; 16], [u8; 5])> {
    let s: String = s.trim().chars().filter(|c| !c.is_whitespace()).collect::<String>().to_uppercase();
    if s.starts_with("CACHE1-") {
        return Err(LinkCodeError::Older.into());
    }
    if made_by_newer(&s) {
        return Err(LinkCodeError::Newer.into());
    }
    let Some(rest) = s.strip_prefix(SHORT_PREFIX) else { return Err(LinkCodeError::NotACode.into()) };
    let body: String = rest.chars().filter(|c| *c != '-').collect();
    if body.len() != SHORT_LEN {
        return Err(LinkCodeError::NotACode.into());
    }
    let raw = data_encoding::BASE32_NOPAD.decode(body.as_bytes()).map_err(|_| LinkCodeError::NotACode)?;
    let (Ok(dest), Ok(secret)) = (<[u8; 16]>::try_from(&raw[..16]), <[u8; 5]>::try_from(&raw[16..])) else {
        return Err(LinkCodeError::NotACode.into());
    };
    Ok((dest, secret))
}

/// Equal bytes, taking the same time whatever they hold.
fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |d, (x, y)| d | (x ^ y)) == 0
}

/// The short code being shown: its secret, until when, and how many wrong secrets it has met.
struct ShortCode {
    secret: [u8; 5],
    expires_ms: u64,
    strikes: u8,
}

/// Wrong secrets a short code takes before it is burned.
const SHORT_STRIKES: u8 = 3;

/// A short code's pairing request.
#[derive(Serialize, Deserialize)]
struct ShortPair {
    /// The one-time secret, base32.
    secret: String,
    hello: ShortHello,
}

/// What each side tells the other in a short code's pairing: who it is and its Reticulum destination.
#[derive(Serialize, Deserialize)]
struct ShortHello {
    key: String,
    name: String,
    rns: RnsProof,
}

/// `CACHE<n>-` (already upper-cased) with n above 1: a code from a later format. A number too big to read is later too.
fn made_by_newer(s: &str) -> bool {
    let Some(rest) = s.strip_prefix("CACHE") else { return false };
    let Some((n, _)) = rest.split_once('-') else { return false };
    !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()) && n.parse::<u64>().map_or(true, |n| n > 1)
}

/// A Reticulum destination (32 hex characters) as bytes.
fn rns_dest_bytes(hex: &str) -> Option<[u8; 16]> {
    if hex.len() != 32 || !hex.is_ascii() {
        return None;
    }
    let mut out = [0u8; 16];
    for (i, b) in out.iter_mut().enumerate() {
        *b = u8::from_str_radix(&hex[2 * i..2 * i + 2], 16).ok()?;
    }
    Some(out)
}

fn dest_hex_of(d: &[u8; 16]) -> String {
    d.iter().map(|b| format!("{b:02x}")).collect()
}

fn token() -> String {
    use rand::Rng;
    let b: [u8; 16] = rand::rng().random();
    data_encoding::BASE32_NOPAD.encode(&b)
}

fn rel_path(root: &Path, p: &Path) -> Option<String> {
    rel_path_with(root, p, &[])
}

/// [`rel_path`], where a hidden path that `hidden` covers ([`Config::hidden`]) counts too.
fn rel_path_with(root: &Path, p: &Path, hidden: &[String]) -> Option<String> {
    let r = p.strip_prefix(root).ok()?;
    let parts: Vec<String> = r.components().map(|c| c.as_os_str().to_string_lossy().into_owned()).collect();
    let rel = parts.join("/");
    if parts.iter().any(|c| matches!(c.as_str(), circles::PRIVATE_ITEMS | circles::HELD_ITEMS | circles::ROOT_STAGING))
        || (parts.iter().any(|c| c.starts_with('.')) && !excluded(hidden, &rel))
    {
        return None;
    }
    Some(rel)
}

/// A path from a peer, made safe to join under a shared folder (no parent steps, no absolute paths, no hidden parts).
fn safe_join(root: &Path, rel: &str) -> Option<PathBuf> {
    safe_join_with(root, rel, &[])
}

/// [`safe_join`], where a hidden path that `hidden` covers ([`Config::hidden`]) is allowed.
fn safe_join_with(root: &Path, rel: &str, hidden: &[String]) -> Option<PathBuf> {
    let mut p = root.to_path_buf();
    let hidden_ok = excluded(hidden, rel);
    for c in rel.split('/') {
        if c.is_empty() || c == "." || c == ".." || matches!(c, circles::PRIVATE_ITEMS | circles::HELD_ITEMS | circles::ROOT_STAGING) || (c.starts_with('.') && !hidden_ok) || c.contains('\\') || c.contains(':') {
            return None;
        }
        p.push(c);
    }
    Some(p)
}

fn mtime_ms(m: &std::fs::Metadata) -> i64 {
    m.modified().ok().and_then(|t| t.duration_since(UNIX_EPOCH).ok()).map(|d| d.as_millis() as i64).unwrap_or(0)
}

const LIBRARY_DELETE_PREFIX: &str = ".delete-library-";

/// Record an explicit library removal. An absent directory by itself cannot
/// distinguish a delete from a missing mount or an interrupted replacement.
pub fn mark_library_removed(path: &Path) -> std::io::Result<()> {
    let dir = path.parent().ok_or_else(|| std::io::Error::other("library parent is missing"))?;
    let name = path.file_name().ok_or_else(|| std::io::Error::other("library name is missing"))?;
    let mut marker = std::ffi::OsString::from(LIBRARY_DELETE_PREFIX);
    marker.push(name);
    std::fs::File::create(dir.join(marker))?.sync_all()?;
    #[cfg(unix)]
    std::fs::File::open(dir)?.sync_all()?;
    Ok(())
}

#[derive(PartialEq, Eq)]
struct LibraryRoot {
    #[cfg(unix)]
    identity: (u64, u64),
    modified: Option<std::time::SystemTime>,
}

fn library_unavailable(root: &Path, name: &str) -> std::io::Result<bool> {
    let library = root.join(name);
    // The journal is outside the live library. It protects peers even when
    // recovery rejects the generation and cannot create its quarantine.
    Ok(root.join(format!(".{name}.publish-pending.json")).try_exists()?
        || library.join(".publish.pending.json").try_exists()?
        || library.join(".local/publish-unavailable").try_exists()?)
}

fn library_units(files: &BTreeMap<String, Entry>) -> BTreeSet<&str> {
    files.keys().filter_map(|path| path.split_once('/').map(|(library, _)| library)).collect()
}

fn publishing_libraries(root: &Path, files: &BTreeMap<String, Entry>) -> std::io::Result<BTreeSet<String>> {
    let mut pending = BTreeSet::new();
    for name in library_units(files) {
        if library_unavailable(root, name)? {
            pending.insert(name.to_owned());
        }
    }
    Ok(pending)
}

fn library_roots(root: &Path) -> std::io::Result<BTreeMap<String, LibraryRoot>> {
    #[cfg(unix)]
    use std::os::unix::fs::MetadataExt;
    let mut roots = BTreeMap::new();
    for child in std::fs::read_dir(root)? {
        let child = child?;
        let name = child.file_name().to_string_lossy().into_owned();
        if name.starts_with('.') || !child.file_type()?.is_dir() || library_unavailable(root, &name)? {
            continue;
        }
        let metadata = child.metadata()?;
        roots.insert(name, LibraryRoot {
            #[cfg(unix)]
            identity: (metadata.dev(), metadata.ino()),
            modified: metadata.modified().ok(),
        });
    }
    Ok(roots)
}

///
/// `complete` is cleared when anything could not be read (a folder that cannot be listed, a file whose details cannot be
/// read): what is missing from `out` then may only be unreadable, so a scan must not take it as gone.
fn walk(root: &Path, dir: &Path, skip: &[String], hidden: &[String], stop: &AtomicBool, out: &mut Vec<(String, PathBuf, std::fs::Metadata)>, complete: &mut bool) {
    let Ok(rd) = std::fs::read_dir(dir) else {
        *complete = false;
        return;
    };
    for e in rd {
        if stop.load(Ordering::Relaxed) {
            *complete = false;
            return;
        }
        let Ok(e) = e else {
            *complete = false;
            continue;
        };
        let p = e.path();
        let Ok(m) = std::fs::symlink_metadata(&p) else {
            *complete = false;
            continue;
        };
        if m.file_type().is_symlink() {
            continue;
        }
        let Some(rel) = rel_path_with(root, &p, hidden) else { continue };
        if excluded(skip, &rel) {
            continue;
        }
        if m.is_dir() {
            walk(root, &p, skip, hidden, stop, out, complete);
        } else if m.is_file() {
            out.push((rel, p, m));
        }
    }
}

/// The originals [`Inner::relocate`] left renamed aside under `dir` (hidden files, which [`walk`] skips).
fn find_asides(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(rd) = std::fs::read_dir(dir) else { return };
    for e in rd.flatten() {
        let p = e.path();
        let Ok(m) = std::fs::symlink_metadata(&p) else { continue };
        let name = e.file_name().to_string_lossy().into_owned();
        if m.is_dir() && !name.starts_with('.') {
            find_asides(&p, out);
        } else if m.is_file() && name.starts_with('.') && name.ends_with(ASIDE_SUFFIX) {
            out.push(p);
        }
    }
}

/// Folders a delete left empty go too, up to (not including) the shared folder itself. A folder left holding only what never
/// syncs (`skip`: a removed library's search index, built here from files that are now gone) counts as empty.
fn prune_empty(root: &Path, removed: &Path, skip: &[String]) {
    let mut d = removed.parent();
    while let Some(dir) = d {
        if dir == root || !dir.starts_with(root) {
            break;
        }
        if std::fs::remove_dir(dir).is_err() && !remove_if_only_excluded(root, dir, skip) {
            break;
        }
        d = dir.parent();
    }
}

/// Removes `dir` when everything in it is excluded from sync (and there is something); false when anything else is there or a
/// removal fails.
fn remove_if_only_excluded(root: &Path, dir: &Path, skip: &[String]) -> bool {
    let Ok(rd) = std::fs::read_dir(dir) else { return false };
    let mut derived = Vec::new();
    for e in rd.flatten() {
        let p = e.path();
        match rel_path(root, &p) {
            Some(rel) if excluded(skip, &rel) => derived.push(p),
            _ => return false,
        }
    }
    if derived.is_empty() {
        return false;
    }
    for p in derived {
        let gone = if p.is_dir() { std::fs::remove_dir_all(&p) } else { std::fs::remove_file(&p) };
        if gone.is_err() {
            return false;
        }
    }
    std::fs::remove_dir(dir).is_ok()
}

/// The BLAKE3 hash of a file's content, as the store names it.
fn hash_file(p: &Path) -> std::io::Result<String> {
    let mut h = blake3::Hasher::new();
    h.update_reader(std::fs::File::open(p)?)?;
    Ok(Hash::from(h.finalize()).to_hex().to_string())
}

fn human(n: u64) -> String {
    const U: [&str; 5] = ["B", "KB", "MB", "GB", "TB"];
    let mut v = n as f64;
    let mut i = 0;
    while v >= 1024.0 && i < U.len() - 1 {
        v /= 1024.0;
        i += 1;
    }
    if i == 0 {
        format!("{n} B")
    } else {
        format!("{v:.1} {}", U[i])
    }
}

/// Diagnostics observe verified consumer progress, never transport heartbeats or payloads.
#[cfg(feature="diagnostics")]
fn diagnostic_verified_progress(parent:&tracing::Span,high:&mut u64,bytes:u64,via:Option<&str>,owned:bool) {
    if bytes<=*high {return;}
    *high=bytes;
    if parent.is_disabled() || parent.metadata().is_none_or(|metadata|metadata.name()!="file_publish") {return;}
    let transport=match via {
        Some("bluetooth"|"wifi"|"reticulum")=>1u64,
        Some(value) if value.starts_with("entry:")=>1,
        Some("direct"|"relay")=>2,
        _=>0,
    };
    tracing::info!(target:"cache::diagnostics",parent:parent,operationCode=15u64,phaseCode=4u64,
        outcomeCode=1u64,reasonCode=0u64,verifiedBytes=bytes,requestKindCode=7u64,
        transportKindCode=transport,resultApplied=owned);
}

impl Inner {
    async fn liveness_loop(self:Arc<Self>){
        let mut tick=tokio::time::interval(Duration::from_secs(2));
        loop {
            tokio::select!{_=tick.tick()=>{},_=self.connector_wake.notified()=>{}}
            if self.stop.load(Ordering::Relaxed){break;}
            if !self.network.load(Ordering::Relaxed){continue;}
            {
                let mut run=self.run.lock().unwrap();
                for peer in run.peers.values_mut(){
                    if peer.connection_state==ConnectionState::Connected && peer.contact_observed.is_some_and(|at|at.elapsed()>=CONTACT_FRESH){
                        peer.recovery_origin.get_or_insert(peer.contact_observed.unwrap());peer.connection_state=ConnectionState::Checking;peer.via=None;
                    }
                }
            }
            let observed=self.connector_pending.lock().unwrap().take();
            if let Some(observed)=observed {
                // Native callback time, not callback consumption, is the admission anchor.
                let at=tokio::time::Instant::from_std(observed);
                let mut run=self.run.lock().unwrap();
                for state in run.peers.values_mut(){state.recovery_origin.get_or_insert(at);}
            }
            if self.route_task.lock().unwrap().as_ref().is_none_or(|t|t.is_finished()) {
                let epoch=self.run.lock().unwrap().connector.clone();
                // A single attempt is <=12s. Retries retain each peer's original outage anchor.
                self.launch_route_check(epoch,tokio::time::Instant::now()+Duration::from_secs(12),false);
            }
        }
    }
    fn contact_ticket(&self,peer:&str)->ContactTicket {
        let mut run=self.run.lock().unwrap();let epoch=run.connector.clone();let state=run.peers.entry(peer.into()).or_default();
        ContactTicket{epoch,proof:state.contact.clone(),peer:peer.into(),peer_epoch:state.metadata_epoch.clone()}
    }
    fn ticket_current(run:&Run,ticket:&ContactTicket)->bool {Arc::ptr_eq(&run.connector,&ticket.epoch)&&run.peers.get(&ticket.peer).is_some_and(|p|Arc::ptr_eq(&p.metadata_epoch,&ticket.peer_epoch))}
    fn same_contact(st: &PeerState, ticket: &ContactTicket) -> bool {
        match (&st.contact, &ticket.proof) {
            (None, None) => true,
            (Some(a), Some(b)) => Arc::ptr_eq(a, b),
            _ => false,
        }
    }
    fn contact_is_fresh(st: &PeerState, now: tokio::time::Instant) -> bool {
        st.contact_observed.is_some_and(|at| now.saturating_duration_since(at) < CONTACT_FRESH)
    }
    fn contact(&self,peer:&str,via:Option<String>) {self.contact_at(peer,via,tokio::time::Instant::now().into_std());}
    fn contact_at(&self,peer:&str,via:Option<String>,observed:Instant) {
        let observed=tokio::time::Instant::from_std(observed);
        let mut run=self.run.lock().unwrap();
        if run.connector_started.is_some_and(|start|observed<start){return;}
        if CONTACT_EPOCH.try_with(|epoch|!Arc::ptr_eq(epoch,&run.connector)).unwrap_or(false){return;}
        let st=run.peers.entry(peer.into()).or_default();
        if CONTACT_PEER_EPOCH.try_with(|epoch|!Arc::ptr_eq(epoch,&st.metadata_epoch)).unwrap_or(false){return;}
        if st.contact_observed.is_some_and(|newer|observed<newer){return;}
        st.contact_observed=Some(observed);
        if let Some(origin)=st.recovery_origin.take(){st.recovery_elapsed_ms=Some(observed.saturating_duration_since(origin).as_millis() as u64);st.recovery_late=observed.saturating_duration_since(origin)>Duration::from_secs(28);}
        st.last_seen=Some(now_ms());st.via=via.filter(|v|!v.is_empty());
        st.connection_state=ConnectionState::Connected;st.contact=Some(Arc::new(()));
    }
    fn inbound_contact(&self,peer:&str,via:Option<String>,observed:Instant){
        let at=tokio::time::Instant::from_std(observed);let mut run=self.run.lock().unwrap();
        if run.connector_started.is_some_and(|started|at<started){return;}
        let st=run.peers.entry(peer.into()).or_default();if st.inbound_at.is_some_and(|old|at<old){return;}
        st.inbound_at=Some(at);st.inbound_seen=Some(now_ms());st.inbound_via=via.filter(|v|!v.is_empty());
        // Receipt/local response submission is NOT a completed outgoing authenticated roundtrip.
    }
    fn apply_probe(&self,peer:&str,ticket:&ContactTicket,result:transport::RouteProbe) {
        let now=tokio::time::Instant::now();let mut changed=false;let mut recovered=false;
        {
            let mut run=self.run.lock().unwrap();
            if !Self::ticket_current(&run,ticket){return;}
            let active_file=run.transfer.as_ref().is_some_and(|t|t.provider_ids.iter().any(|p|p==peer));
            let st=run.peers.entry(peer.into()).or_default();
            let same_proof = Self::same_contact(st, ticket);
            let promoted=matches!(result,transport::RouteProbe::Authenticated{file_changed:true,..})&&self.net.accept_probe(peer,&result);
            if promoted {
                st.file_epoch=Arc::new(());changed=true;
                // Initial/same-carrier affinity does not supersede an index already in flight.
                // A genuine carrier replacement still fences its older metadata completion.
                if let transport::RouteProbe::Authenticated{via,..}=&result {
                    if st.via.is_some() && st.via!=*via {st.metadata_epoch=Arc::new(());}
                }
            }
            let proof=match result.clone() {
                transport::RouteProbe::Connected(via)=>Some((via,now,now_ms())),
                transport::RouteProbe::Authenticated{via,at,unix_ms,..}=>Some((via,at,unix_ms)),
                _=>None,
            };
            if let Some((via,at,unix_ms))=proof {
                if st.contact_observed.is_none_or(|old|at>=old){
                let via=via.filter(|v|!v.is_empty());
                let superseded=st.via.is_some() && st.via!=via;
                changed|=st.via!=via;recovered=st.recovery_origin.is_some();
                if let Some(origin)=st.recovery_origin.take(){let elapsed=at.saturating_duration_since(origin);st.recovery_elapsed_ms=Some(elapsed.as_millis() as u64);st.recovery_late=elapsed>Duration::from_secs(28);}
                st.contact_observed=Some(at);st.last_seen=Some(unix_ms);st.via=via;
                st.connection_state=ConnectionState::Connected;st.contact=Some(Arc::new(()));
                if superseded{st.metadata_epoch=Arc::new(());}
                }else if !promoted{return;}
            } else {
                if !same_proof{return;}
                // A failed candidate must not hide a still-fresh authenticated working carrier.
                let origin=*st.recovery_origin.get_or_insert(st.contact_observed.unwrap_or(now));
                let fresh = Self::contact_is_fresh(st, now);
                if !fresh {
                    st.connection_state=match result {transport::RouteProbe::Failed if active_file=>ConnectionState::Checking,transport::RouteProbe::Failed=>ConnectionState::Unreachable,transport::RouteProbe::Idle=>ConnectionState::Idle,_=>ConnectionState::Checking};
                    st.via=None;
                    if now.saturating_duration_since(origin)>=Duration::from_secs(28){st.recovery_late=true;}
                }
            }
        }
        if changed {self.connector_changed.notify_waiters();}
        if changed||recovered {self.make_due(peer);}
    }
    fn prepare_route_check(&self,connector_change:bool)->Arc<()> {
        let peers:Vec<String>=self.saved.lock().unwrap().peers.iter().map(|p|p.id.clone()).collect();
        let mut run=self.run.lock().unwrap();
        if connector_change {run.connector=Arc::new(());run.connector_started=Some(tokio::time::Instant::now());}
        for peer in &peers {let st=run.peers.entry(peer.clone()).or_default();if st.connection_state!=ConnectionState::Connected {st.connection_state=if self.network.load(Ordering::Relaxed){ConnectionState::Checking}else{ConnectionState::Idle};st.via=None;}}
        if connector_change {self.connector_changed.notify_waiters();}
        if let Some(old)=self.route_task.lock().unwrap().take(){old.abort();}
        run.connector.clone()
    }
    fn recheck_failed_peer(self:&Arc<Self>,peer:&str,ticket:&ContactTicket) {
        let deadline=tokio::time::Instant::now()+Duration::from_secs(12);
        let epoch={let mut run=self.run.lock().unwrap();
            if !Self::ticket_current(&run,ticket){return;}
            let st=run.peers.entry(peer.into()).or_default();
            let same = Self::same_contact(st, ticket);
            if !same{return;}
            st.recovery_origin.get_or_insert(st.contact_observed.unwrap_or_else(tokio::time::Instant::now));
            if st.contact_observed.is_none_or(|at|at.elapsed()>=CONTACT_FRESH){st.connection_state=ConnectionState::Checking;st.via=None;}
            if self.route_task.lock().unwrap().as_ref().is_some_and(|t|!t.is_finished()){return;}
            run.connector.clone()
        };
        self.launch_route_check(epoch,deadline,false);
    }
    /// Independent of serialized file work. Deadline includes policy/network-change admission.
    /// The network this device may use changed (Wi-Fi or mobile data up or down, or the app reports a change): what waits for a
    /// faster connection is tried again now.
    fn note_network_change(&self) {
        self.net_gen.fetch_add(1, Ordering::Relaxed);
        self.resume_wake.notify_one();
        if self.group_exchange {
            self.circles.group_wake.notify_one();
        }
    }

    fn recheck_routes(self:&Arc<Self>,connector_change:bool) {
        let deadline=tokio::time::Instant::now()+Duration::from_secs(28);
        let epoch=self.prepare_route_check(connector_change);
        self.launch_route_check(epoch,deadline,connector_change);
    }
    fn launch_route_check(self:&Arc<Self>,epoch:Arc<()>,deadline:tokio::time::Instant,connector_change:bool) {
        if self.group_only || !self.network.load(Ordering::Relaxed) || tokio::time::Instant::now()>=deadline{return;}
        let peers:Vec<String>=self.saved.lock().unwrap().peers.iter().filter(|p|!p.unconfirmed || p.rns.is_none()).map(|p|p.id.clone()).collect();
        let run=self.run.lock().unwrap();
        if !Arc::ptr_eq(&run.connector,&epoch) || tokio::time::Instant::now()>=deadline{return;}
        let mut task=self.route_task.lock().unwrap();
        // Admission is atomic with the current owner check: a periodic tick that observed
        // idle earlier must not cancel/replace a check admitted in the meantime.
        if task.as_ref().is_some_and(|old|!old.is_finished()){return;}
        task.take();
        let this=self.clone();
        let work=async move {
            // Endpoint refresh/announce must not serialize authentication behind a stalled
            // reconfiguration future. Both are bounded by the same ingress deadline.
            let change=async {if connector_change{let _=tokio::time::timeout_at(deadline,this.net.network_change()).await;}else{std::future::pending::<()>().await;}};
            let checks=async {
            let mut pending=peers.into_iter();let mut jobs=tokio::task::JoinSet::new();
            loop {
                if tokio::time::Instant::now()>=deadline {break;}
                while jobs.len()<4 {let Some(peer)=pending.next() else {break;};
                    let this=this.clone();let ticket=this.contact_ticket(&peer);
                    if !Arc::ptr_eq(&ticket.epoch,&epoch){return;}
                    let check=async move {
                        if tokio::time::Instant::now()>=deadline{return;}
                        let owner=Arc::downgrade(&this);let provider=peer.clone();
                        // Sample the current verified-byte clock AFTER candidate auth, not a stale
                        // boolean captured before up to10s of network work.
                        let stalled=Box::new(move||{
                            let Some(inner)=owner.upgrade() else{return false;};
                            let run=inner.run.lock().unwrap();
                            run.transfer.as_ref().is_some_and(|t|t.provider_ids.contains(&provider)&&t.progress_observed.elapsed()>=STALL)
                        });
                        let mut result=tokio::time::timeout_at(deadline,this.net.probe_route_with(&peer,stalled)).await.unwrap_or(transport::RouteProbe::Unknown);
                        if tokio::time::Instant::now()>deadline && !result.succeeded(){result=transport::RouteProbe::Unknown;}
                        this.apply_probe(&peer,&ticket,result);
                    };
                    #[cfg(feature="diagnostics")]
                    let check=check.instrument(tracing::Span::current());
                    jobs.spawn(check);
                }
                if jobs.is_empty(){break;}
                if tokio::time::timeout_at(deadline,jobs.join_next()).await.is_err(){break;}
            }
            };
            tokio::pin!(change,checks);
            tokio::select!{_=&mut checks=>{},_=&mut change=>checks.await}
        };
        #[cfg(feature="diagnostics")]
        let work=work.instrument(tracing::Span::current());
        *task=Some(self.runtime.spawn(work));
    }

    fn saved_path(&self) -> PathBuf {
        self.dir.join("sync.json")
    }

    fn index_path(&self, share: &str) -> PathBuf {
        self.dir.join("index").join(format!("{share}.json"))
    }

    fn seen_path(&self, share: &str) -> PathBuf {
        self.dir.join("index").join(format!("{share}.seen.json"))
    }

    /// Set (holding the new path) while a share re-pointed to a new folder has not yet had its first, reconciling scan. A mark
    /// naming a folder the share does not have (the app stopped between writing it and changing the path) is ignored.
    fn moved_path(&self, share: &str) -> PathBuf {
        self.dir.join("index").join(format!("{share}.moved"))
    }

    fn moved_marker(&self, share: &str) -> Option<PathBuf> {
        std::fs::read_to_string(self.moved_path(share)).ok().map(PathBuf::from)
    }

    fn share_write_lock(&self, id: &str) -> Arc<Mutex<()>> {
        let mut locks = self.share_writes.lock().unwrap();
        if let Some(lock) = locks.get(id).and_then(Weak::upgrade) {
            return lock;
        }
        locks.retain(|_, lock| lock.strong_count() != 0);
        let lock = Arc::new(Mutex::new(()));
        locks.insert(id.into(), Arc::downgrade(&lock));
        lock
    }

    /// Take the share fence before checking saved state. Release `saved` before doing any file or store I/O.
    fn with_share_write<T>(&self, share: &Share, write: impl FnOnce() -> Result<T>) -> Result<Option<T>> {
        let lock = self.share_write_lock(&share.id);
        let _write = lock.lock().unwrap();
        let current = self.saved.lock().unwrap().shares.iter()
            .any(|s| s.id == share.id && Arc::ptr_eq(&s.generation, &share.generation));
        if current { write().map(Some) } else { Ok(None) }
    }

    /// Adds a share, or re-points one this device already has (same id) at `path`: the folder's absolute path changes when the
    /// app's container moves (an iOS update). The name stays; the share is marked so its first scan never records deletes.
    /// The same folder under another id is refused. Returns whether the share was already there.
    fn upsert_share(&self, id: &str, name: String, path: PathBuf) -> Result<bool> {
        self.circles.protect_root(&path)?;
        let lock = self.share_write_lock(id);
        let _write = lock.lock().unwrap();
        let update = self.linked_offer_updates.lock().unwrap();
        let pending = (id == "libraries").then(|| publishing_libraries(&path, &self.load_index(id).files)).transpose()?;
        let existed;
        let moved;
        let share_name;
        {
            let mut sv = self.saved.lock().unwrap();
            if sv.shares.iter().any(|x| x.id != id && x.path == path) {
                bail!("that folder is already shared");
            }
            if let Some(x) = sv.shares.iter_mut().find(|x| x.id == id) {
                existed = true;
                moved = x.path != path;
                if moved {
                    // The mark is on disk before the path changes, and both happen under the lock a round copies the shares
                    // under: no round can scan the new folder as an ordinary one and record what it lacks as deleted, and
                    // two re-points of one share at once cannot leave the mark naming one folder and the share the other.
                    // If it cannot be written the re-point fails with nothing changed.
                    std::fs::create_dir_all(self.dir.join("index"))?;
                    std::fs::write(self.moved_path(id), path.to_string_lossy().as_bytes())?;
                    x.generation = Arc::new(());
                }
                x.path = path.clone();
                share_name = x.name.clone();
            } else {
                existed = false;
                moved = false;
                share_name = name.clone();
                sv.shares.push(Share::new(id.to_string(), name, path.clone()));
            }
        }
        if let Some(pending) = pending {
            *self.publishing_libraries.lock().unwrap() = pending;
        }
        if !existed || id == "libraries" {
            self.refresh_linked_offers(id);
        }
        drop(update);
        if moved {
            self.save()?;
            self.note(format!("{share_name}: folder moved after an update; checking files"));
        } else if !existed {
            self.save()?;
        }
        Ok(existed)
    }

    /// Writes the links and shares to disk. The lock is held through the write: one save at a time, and what is on disk is
    /// never older than what a later save wrote (two saves at once would share the temporary file and could land out of order).
    fn save(&self) -> Result<()> {
        let s = self.saved.lock().unwrap();
        write_saved(&self.saved_path(), &s)
    }

    /// Hidden paths that do sync in `share` ([`Config::hidden`]).
    fn hidden_ok(&self, share: &str) -> &[String] {
        self.hidden.get(share).map(|v| v.as_slice()).unwrap_or(&[])
    }

    /// The patterns that never sync in `share`.
    fn skip(&self, share: &str) -> &[String] {
        self.exclude.get(share).map(|v| v.as_slice()).unwrap_or(&[])
    }

    /// `idx` without the paths that never sync in `share` (what a peer lists for them is not looked at).
    fn without_excluded(&self, share: &str, idx: &Index) -> Index {
        let skip = self.skip(share);
        if skip.is_empty() {
            return idx.clone();
        }
        Index { files: idx.files.iter().filter(|(p, _)| !excluded(skip, p)).map(|(p, e)| (p.clone(), e.clone())).collect(), ..Index::default() }
    }

    /// A deletion of `rel` in `share` stays on this device ([`Config::local_deletes`]).
    fn delete_stays_here(&self, share: &str, rel: &str) -> bool {
        self.local_deletes.get(share).map(|p| excluded(p, rel)).unwrap_or(false)
    }

    /// This device fetches `rel` in `share` from the others ([`Config::only`], [`Config::never_fetch`]).
    fn wants(&self, share: &str, rel: &str) -> bool {
        let only = self.only.lock().unwrap().get(share).map(|p| excluded(p, rel)).unwrap_or(true);
        only && !self.never_fetch.lock().unwrap().get(share).map(|p| excluded(p, rel)).unwrap_or(false) && !self.is_off(share, rel)
    }

    /// `rel` in `share` is switched off on this device ([`Config::off`]): neither fetched nor offered.
    fn is_off(&self, share: &str, rel: &str) -> bool {
        self.off.lock().unwrap().get(share).map(|p| excluded(p, rel)).unwrap_or(false)
    }

    /// What this device takes from a peer's list of `share`: not what never syncs, not what it does not fetch, and not a delete
    /// that stays on the device it was made on.
    fn remote_view(&self, share: &str, remote: &Index) -> Index {
        let skip = self.skip(share);
        let group_units = self.linked_group_units(share);
        Index {
            files: remote
                .files
                .iter()
                .filter(|(p, e)| !excluded(skip, p) && !linked_group_path(group_units.as_ref(), p)
                    && self.wants(share, p) && !(e.deleted && self.delete_stays_here(share, p)))
                .map(|(p, e)| (p.clone(), e.clone()))
                .collect(),
            ..Index::default()
        }
    }

    /// What this device offers the others of `share`: not what never syncs, not what is switched off here, and not its deletes
    /// that stay here.
    /// A delete waiting to be forgotten because its item was switched on again ([`Inner::refetch`]) is not offered either, so
    /// the other devices never take it meanwhile. The waiting deletes are read before the index: a rescan stores the index
    /// without them first and only then stops holding them back, so whichever index is read here, a delete in it that is
    /// waiting to be forgotten is in `again`.
    /// Everything that decides what this device offers of `share`, read once (the waiting deletes first, see [`Inner::offered_with`]).
    fn view_inputs(&self, share: &str) -> ViewInputs {
        ViewInputs {
            skip: self.skip(share).to_vec(),
            off: self.off.lock().unwrap().get(share).cloned().unwrap_or_default(),
            gate: self.send_gate.lock().unwrap().get(share).cloned(),
            again: self.refetch.lock().unwrap().get(share).map(|v| v.iter().cloned().collect()).unwrap_or_default(),
            local_deletes: self.local_deletes.get(share).cloned().unwrap_or_default(),
            unreadable: self.unreadable.lock().unwrap().clone(),
            publishing_libraries: if share == "libraries" { self.publishing_libraries.lock().unwrap().clone() } else { BTreeSet::new() },
            group_units: self.linked_group_units(share),
        }
    }

    fn linked_group_units(&self, share: &str) -> Option<(circles::Folder, Arc<BTreeSet<String>>)> {
        let folder = circles::Folder::from_share(share)?;
        Some((folder, self.circles.linked_group_units(folder)?))
    }

    /// [`Inner::offered_with`], and the fingerprint of the inputs it was made with. The index carries the epoch and counter it was
    /// read at.
    fn offered_with(&self, share: &str) -> (Index, String) {
        let inputs = self.view_inputs(share);
        let idx = self.load_index(share);
        let view = Index {
            files: idx.files.iter().filter(|(p, e)| inputs.admits(p, e)).map(|(p, e)| (p.clone(), e.clone())).collect(),
            epoch: idx.epoch.clone(),
            counter: idx.counter,
        };
        (view, inputs.fingerprint())
    }

    fn load_index(&self, share: &str) -> Index {
        read_json(&self.index_path(share)).unwrap_or_default()
    }

    fn refresh_linked_offers(&self, share: &str) {
        if self.group_only { return; }
        let index = self.load_index(share);
        let files = linked_offers(&index, &self.view_inputs(share));
        let modes = self.with.lock().unwrap().get(share).cloned();
        let previous = self.linked_offers.lock().unwrap().insert(share.to_owned(), LinkedOffers { files, modes });
        drop(previous);
    }

    fn update_linked_library_availability(&self, pending: &BTreeSet<String>, complete: bool) {
        let _update = self.linked_offer_updates.lock().unwrap();
        let mut old = self.publishing_libraries.lock().unwrap();
        let next = if complete { pending.clone() } else { old.union(pending).cloned().collect() };
        if *old == next { return; }
        *old = next;
        drop(old);
        if self.linked_offers.lock().unwrap().contains_key("libraries") {
            self.refresh_linked_offers("libraries");
            self.notice_dirty.lock().unwrap().insert("libraries".into());
            self.notice_wake.notify_one();
        }
    }

    fn load_seen(&self, share: &str) -> Seen {
        read_json(&self.seen_path(share)).unwrap_or_default()
    }

    /// The only writer of the index, and so the one place that counts changes: every entry that differs from the saved one
    /// takes the folder's next counter, and an entry gone from the index starts a new epoch ([`delta::stamp`]).
    fn store_index(&self, share: &Share, idx: &Index, seen: &Seen) -> Result<()> {
        self.store_index_with_removals(share, idx, seen, HashSet::new())
    }

    fn store_index_with_removals(&self, share: &Share, idx: &Index, seen: &Seen, markers: HashSet<PathBuf>) -> Result<()> {
        self.with_share_write(share, || {
            #[cfg(test)]
            self.hold_index_write();
            let update = self.linked_offer_updates.lock().unwrap();
            self.store_index_locked(&update, &share.id, idx, seen)?;
            // Consume explicit library deletions only after this share generation saved their tombstones.
            for marker in markers {
                let _ = std::fs::remove_file(marker);
            }
            Ok(())
        })?;
        Ok(())
    }

    fn store_index_locked(&self, _update: &std::sync::MutexGuard<'_, ()>, share: &str, idx: &Index, seen: &Seen) -> Result<()> {
        let old = self.load_index(share);
        let stamped = delta::stamp(&old, idx);
        let changed = (stamped.epoch.as_str(), stamped.counter) != (old.epoch.as_str(), old.counter);
        let active = self.linked_offers.lock().unwrap().contains_key(share);
        let files = (changed && active).then(|| linked_offers(&stamped, &self.view_inputs(share)));
        let path = self.index_path(share);
        let tmp = stage_json(&path, &stamped)?;
        let previous = if let Some(files) = files {
            let mut offers = self.linked_offers.lock().unwrap();
            // Commit the index and the lookup together. The serialization
            // and write to the temporary file have already finished.
            std::fs::rename(tmp, path)?;
            offers.get_mut(share).map(|view| std::mem::replace(&mut view.files, files))
        } else {
            std::fs::rename(tmp, path)?;
            None
        };
        drop(previous);
        write_json(&self.seen_path(share), seen)?;
        if changed {
            // Never blocks or fails the write: the linked devices are told by a task of their own.
            self.notice_dirty.lock().unwrap().insert(share.to_owned());
            self.notice_wake.notify_one();
        }
        Ok(())
    }

    #[cfg(test)]
    fn hold_index_write(&self) {
        let hold = self.dir.join("hold-index-write");
        if hold.exists() {
            let held = self.dir.join("hold-index-write.held");
            let _ = std::fs::write(&held, b"");
            while hold.exists() {
                std::thread::sleep(Duration::from_millis(10));
            }
            let _ = std::fs::remove_file(held);
        }
    }

    /// Hashing can run while a folder is removed. Only the tag publication needs the fence.
    async fn tag_scanned_file(self: &Arc<Self>, share: &Share, path: &str, full: PathBuf) -> Result<Option<Hash>> {
        let (inner, share, tag) = (self.clone(), share.clone(), Self::tag_name(&share.id, path));
        tokio::task::spawn_blocking(move || {
            let store = inner.store.raw();
            let added = store.add_path(&full, cache_store::ImportMode::Reference)
                .map_err(|e| anyhow!("could not read {}: {e}", full.display()))?;
            inner.with_share_write(&share, || {
                store.set_tag(tag.as_bytes(), &added.hash)?;
                Ok(added.hash)
            })
        }).await?
    }

    /// Fence tag mutations on the blocking worker itself so cancellation cannot release the fence early.
    async fn change_file_tag(self: &Arc<Self>, share: &Share, path: &str, hash: Option<Hash>) -> Result<bool> {
        let (inner, share, tag) = (self.clone(), share.clone(), Self::tag_name(&share.id, path));
        tokio::task::spawn_blocking(move || {
            inner.with_share_write(&share, || {
                let store = inner.store.raw();
                match hash {
                    Some(hash) => store.set_tag(tag.as_bytes(), &hash)?,
                    None => { store.delete_tag(tag.as_bytes())?; }
                }
                Ok(())
            }).map(|applied| applied.is_some())
        }).await?
    }

    fn writes_path(&self, share: &str) -> PathBuf {
        self.dir.join("index").join(format!("{share}.writing.json"))
    }

    fn load_writes(&self, share: &str) -> Writes {
        read_json(&self.writes_path(share)).unwrap_or_default()
    }

    /// Save the write journal under the share fence.
    fn store_writes(&self, share: &str, w: &Writes) -> Result<()> {
        if w.is_empty() {
            let _ = std::fs::remove_file(self.writes_path(share));
            return Ok(());
        }
        write_json(&self.writes_path(share), w)
    }

    fn mark_writing(&self, share: &Share, path: &str, entry: &Entry) -> Result<bool> {
        let saved = self.with_share_write(share, || {
            let mut w = self.load_writes(&share.id);
            w.insert(path.to_string(), entry.clone());
            self.store_writes(&share.id, &w)
        })?;
        Ok(saved.is_some())
    }

    fn unmark_writing(&self, share: &Share, path: &str) -> Result<()> {
        self.with_share_write(share, || {
            let mut w = self.load_writes(&share.id);
            if w.remove(path).is_some() {
                self.store_writes(&share.id, &w)?;
            }
            Ok(())
        })?;
        Ok(())
    }

    /// A file now whole at `full`: the store keeps it under its name, the index takes `entry`, and it is no longer being written.
    async fn written(self: &Arc<Self>, sh: &Share, path: &str, full: &Path, entry: Entry) -> Result<()> {
        let hash: Hash = entry.hash.parse().map_err(|_| anyhow!("bad hash for {path}"))?;
        if !self.change_file_tag(sh, path, Some(hash)).await? {
            return Ok(());
        }
        let mut idx = self.load_index(&sh.id);
        let mut seen = self.load_seen(&sh.id);
        match std::fs::metadata(full) {
            Ok(m) => {
                seen.insert(path.to_string(), (m.len(), mtime_ms(&m)));
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                // A complete file can move before this bookkeeping runs. Keep its received
                // version so the next scan can record the rename or deletion against it.
                seen.remove(path);
            }
            Err(e) => return Err(e.into()),
        }
        idx.files.insert(path.to_string(), entry);
        self.store_index(sh, &idx, &seen)?;
        self.unmark_writing(sh, path)
    }

    /// After a start, before anything scans a shared folder: puts right what a write that was cut off left there.
    async fn recover(self: &Arc<Self>, sh: &Share) {
        if !sh.path.is_dir() {
            return;
        }
        // An original renamed aside by `relocate`: it goes back, over whatever part of the copy got written.
        let root = sh.path.clone();
        let asides = tokio::task::spawn_blocking(move || {
            let mut v = Vec::new();
            find_asides(&root, &mut v);
            v
        })
        .await
        .unwrap_or_default();
        let group_units = self.linked_group_units(&sh.id);
        let mut again = Vec::new();
        for aside in asides {
            let Some(name) = aside.file_name().and_then(|n| n.to_str()).and_then(|n| n.strip_prefix('.')).and_then(|n| n.strip_suffix(ASIDE_SUFFIX)) else {
                continue;
            };
            let target = aside.with_file_name(name);
            if rel_path(&sh.path, &target).is_some_and(|path| linked_group_path(group_units.as_ref(), &path)) {
                continue;
            }
            let _ = std::fs::remove_file(&target);
            match std::fs::rename(&aside, &target) {
                Ok(()) => {
                    if let Some(rel) = rel_path(&sh.path, &target) {
                        if let Some(e) = self.load_index(&sh.id).files.get(&rel).filter(|e| !e.deleted) {
                            again.push(e.hash.clone());
                        }
                    }
                }
                Err(e) => self.note(format!("{}: could not put back {}: {e}", sh.name, target.display())),
            }
        }
        // The store may still hold a copy of what was put back: handing it over again drops that copy.
        for h in again {
            self.repoint(&h, None).await;
        }
        // A file being fetched: kept if it is whole, else replaced from the store, or left for the next fetch.
        for (path, entry) in self.load_writes(&sh.id) {
            // A write an earlier version started into what never syncs now: whatever is there stays, and it is not finished.
            if excluded(self.skip(&sh.id), &path) || linked_group_path(group_units.as_ref(), &path) {
                let _ = self.unmark_writing(sh, &path);
                continue;
            }
            let Some(full) = safe_join_with(&sh.path, &path, self.hidden_ok(&sh.id)) else {
                let _ = self.unmark_writing(sh, &path);
                continue;
            };
            let f2 = full.clone();
            let want = entry.hash.clone();
            let size = entry.size;
            let whole = tokio::task::spawn_blocking(move || {
                std::fs::metadata(&f2).map(|m| m.len() == size).unwrap_or(false) && hash_file(&f2).map(|h| h == want).unwrap_or(false)
            })
            .await
            .unwrap_or(false);
            if whole {
                if let Err(e) = self.written(sh, &path, &full, entry.clone()).await {
                    self.note(format!("{}: {path}: {e:#}", sh.name));
                }
                self.repoint(&entry.hash, None).await;
                continue;
            }
            if full.exists() {
                if let Err(e) = std::fs::remove_file(&full) {
                    self.note(format!("{}: could not remove the half-written {path}: {e}", sh.name));
                    continue;
                }
            }
            let Ok(hash) = entry.hash.parse::<Hash>() else { continue };
            let have = self.store.is_complete(hash).await;
            let put = have && self.store.export_move(hash, full.clone()).await.is_ok();
            if put {
                let _ = self.written(sh, &path, &full, entry).await;
                self.note(format!("{}: {path} was cut off while being written; written again", sh.name));
            } else {
                let _ = std::fs::remove_file(&full);
                // If the index already names this content as here, it would never be asked for again: forget it, so the next
                // comparison with a device that has it fetches it.
                let mut idx = self.load_index(&sh.id);
                if idx.files.get(&path) == Some(&entry) {
                    let mut seen = self.load_seen(&sh.id);
                    idx.files.remove(&path);
                    seen.remove(&path);
                    let _ = self.store_index(sh, &idx, &seen);
                }
                self.note(format!("{}: {path} was cut off while being written; it comes again with the next sync", sh.name));
            }
        }
    }

    fn note(&self, msg: impl Into<String>) {
        self.run.lock().unwrap().note(msg);
    }

    fn announce_held_delete(&self, held: &circles::AppliedDeletion) -> Result<()> {
        self.run.lock().unwrap().push_note(held.notice(), Some(held.key()));
        say(&held.log_line());
        self.circles.recovery_announced(held.id())
    }

    /// A line that announces a normal change to one file of share `share_id`: left out when the share is [`Config::quiet`].
    fn note_file(&self, share_id: &str, msg: impl Into<String>) {
        if !self.quiet.contains(share_id) {
            self.note(msg);
        }
    }

    fn peer_name(&self, id: &str) -> String {
        self.saved.lock().unwrap().peers.iter().find(|p| p.id == id).map(|p| p.name.clone()).unwrap_or_else(|| id[..8.min(id.len())].to_string())
    }

    /// Network use stops the moment the policy says so: before each file and during every transfer, not only between rounds.
    fn may_use_network(&self) -> bool {
        self.network.load(Ordering::Relaxed) && !self.stop.load(Ordering::Relaxed)
    }

    /// Every file on this device (in any shared folder) whose current content is `hash`, by its index.
    fn live_paths(&self, hash: &str) -> Vec<PathBuf> {
        let shares = self.saved.lock().unwrap().shares.clone();
        let mut out = Vec::new();
        for sh in shares {
            let group_units = self.linked_group_units(&sh.id);
            for (rel, e) in self.load_index(&sh.id).files {
                if !e.deleted && e.hash == hash && !linked_group_path(group_units.as_ref(), &rel) {
                    if let Some(p) = safe_join_with(&sh.path, &rel, self.hidden_ok(&sh.id)) {
                        if p.is_file() {
                            out.push(p);
                        }
                    }
                }
            }
        }
        out
    }

    /// The store keeps files in place and reads a hash from the first path it was given. When that file moved, changed or
    /// became a conflict copy while the same content still lives at another path, the store would read the wrong place and
    /// every device asking for it would get data that fails verification. So the content is taken into the store once (owned
    /// data replaces every outside path) and handed back to the live path, which the store then references alone. The file
    /// is briefly stored twice; nothing is lost if a step fails (the original is renamed aside first and put back).
    async fn repoint(&self, hash: &str, except: Option<&Path>) {
        let Some(target) = self.live_paths(hash).into_iter().find(|p| Some(p.as_path()) != except) else { return };
        if let Err(e) = self.relocate(hash, &target).await {
            self.note(format!("could not refresh {}: {e:#}", target.display()));
        }
    }

    async fn relocate(&self, hash: &str, target: &Path) -> Result<()> {
        let h: Hash = hash.parse().map_err(|_| anyhow!("bad hash"))?;
        let added = self.store.add_path_copy_held(target).await.map_err(|e| anyhow!("{e}"))?;
        if added.hash() != h {
            bail!("{} changed meanwhile", target.display());
        }
        let name = target.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        let aside = target.with_file_name(format!(".{name}{ASIDE_SUFFIX}"));
        std::fs::rename(target, &aside)?;
        match self.store.export_move(h, target.to_path_buf()).await {
            Ok(_) => {
                let _ = std::fs::remove_file(&aside);
            }
            Err(e) => {
                let _ = std::fs::remove_file(target);
                std::fs::rename(&aside, target)?;
                bail!("{e}");
            }
        }
        drop(added);
        Ok(())
    }

    fn tag_name(share: &str, path: &str) -> String {
        format!("f/{share}/{path}")
    }

    /// Sweep tags for a retired share while its write fence is held.
    fn remove_share_tags(&self, id: &str) {
        let store = self.store.raw();
        let prefix = format!("f/{id}/");
        let tags = match store.tags_with_prefix(prefix.as_bytes()) {
            Ok(tags) => tags,
            Err(e) => {
                self.note(format!("Could not list store tags for removed share {id}: {e}"));
                return;
            }
        };
        #[cfg(test)]
        let fail_tag = std::fs::read(self.dir.join("fail-share-tag-delete")).ok();
        for (tag, _) in tags {
            let delete = || -> Result<()> {
                #[cfg(test)]
                if fail_tag.as_ref() == Some(&tag) {
                    bail!("injected tag delete failure");
                }
                store.delete_tag(&tag)?;
                Ok(())
            };
            if let Err(e) = delete() {
                self.note(format!("Could not delete store tag {}: {e:#}", String::from_utf8_lossy(&tag)));
            }
        }
    }

    /// Brings a shared folder's index up to date with what is on disk: new and changed files are hashed (and referenced by the
    /// store, not copied), vanished files become deletes. Returns whether the scan finished with no files held back.
    async fn rescan(self: &Arc<Self>, share: &Share) -> Result<bool> {
        if self.stop.load(Ordering::Relaxed) {
            return Ok(false);
        }
        let mut idx = self.load_index(&share.id);
        let mut seen = self.load_seen(&share.id);
        // Deletes made fetchable again since the last round ([`Inner::refetch`]): forgotten, so the merge below fetches them.
        let again = self.refetch.lock().unwrap().get(&share.id).cloned().unwrap_or_default();
        let mut refetched = false;
        for p in &again {
            if idx.files.get(p).map(|e| e.deleted).unwrap_or(false) {
                idx.files.remove(p);
                seen.remove(p);
                refetched = true;
            }
        }
        // Stored at once, and only then no longer held back from what is offered ([`Inner::offered_with`]): until the index without
        // them is on disk, an answer to another device reads the one with them, and must still leave them out.
        if refetched {
            self.store_index(share, &idx, &seen)?;
        }
        if !again.is_empty() {
            let mut refetch = self.refetch.lock().unwrap();
            if let Some(v) = refetch.get_mut(&share.id) {
                v.retain(|p| !again.contains(p));
                if v.is_empty() {
                    refetch.remove(&share.id);
                }
            }
        }
        if !share.path.is_dir() {
            bail!("{} is missing", share.path.display());
        }
        let root = share.path.clone();
        let roots = (share.id == "libraries").then(|| library_roots(&root)).transpose()?;
        let pending = roots.as_ref().map(|_| publishing_libraries(&root, &idx.files)).transpose()?;
        if let Some(pending) = &pending {
            // Hide a publication as soon as it is fenced. Only a settled scan
            // may offer the new generation after the journal clears.
            self.update_linked_library_availability(pending, false);
            self.circles.mark_libraries_publishing(&root, pending)?;
        }
        let skip = self.skip(&share.id).to_vec();
        let hidden = self.hidden_ok(&share.id).to_vec();
        let engine = self.clone();
        let (files, mut complete) = tokio::task::spawn_blocking(move || {
            let mut v = Vec::new();
            let mut complete = true;
            walk(&root, &root, &skip, &hidden, &engine.stop, &mut v, &mut complete);
            (v, complete)
        })
        .await?;
        if self.stop.load(Ordering::Relaxed) {
            return Ok(false);
        }
        if let Some(before) = &roots {
            if *before != library_roots(&share.path)? {
                bail!("library directories changed during the scan");
            }
        }
        // The first scan after the folder was re-pointed ([`Inner::repoint_share`]) only reconciles: what the index lists and the
        // folder lacks is forgotten (the other devices bring it back if they have it), never recorded as a delete. A scan that
        // could not read everything records no deletes either.
        let moved = self.moved_marker(&share.id).as_deref() == Some(share.path.as_path());
        #[cfg(feature = "test-hooks")]
        {
            // A rescan caught between reading the index and storing it: held while `<dir>/hold-rescan` exists (it says so with
            // `<dir>/hold-rescan.held`), so a test can call in meanwhile.
            let hold = self.dir.join("hold-rescan");
            if hold.exists() {
                let _ = std::fs::write(self.dir.join("hold-rescan.held"), b"");
                while hold.exists() {
                    tokio::time::sleep(Duration::from_millis(50)).await;
                }
                let _ = std::fs::remove_file(self.dir.join("hold-rescan.held"));
            }
        }
        let protected = circles::Folder::from_share(&share.id).map_or_else(BTreeSet::new, |folder| self.circles.pending_linked_paths(folder, &share.path));
        let group_units = self.linked_group_units(&share.id);
        // What an earlier version listed under a path that never syncs now is forgotten, not marked deleted: a delete would go to
        // the other devices and remove their own copies.
        let forget: Vec<String> = idx.files.keys().filter(|p| excluded(self.skip(&share.id), p)
            || linked_group_path(group_units.as_ref(), p)).cloned().collect();
        for p in forget {
            idx.files.remove(&p);
            seen.remove(&p);
            let _ = self.change_file_tag(share, &p, None).await;
        }
        // Whether this scan holds back a file as still being written: then its deletes wait too (below).
        let mut unsettled = false;
        // The files dated in the future that the last rescan held back, and the ones this rescan holds back ([`Inner::settling`]).
        let watched = self.settling.lock().unwrap().get(&share.id).cloned().unwrap_or_default();
        let mut watching: HashMap<String, Settling> = HashMap::new();
        let mut writes = self.load_writes(&share.id);
        let writes_before = writes.len();
        // Content whose file here moved, changed or went: if it lives on at another path, the store must read it from there.
        let mut stale: Vec<String> = Vec::new();
        let mut present = HashSet::new();
        for (rel, full, m) in files {
            if self.stop.load(Ordering::Relaxed) {
                // Commit only the completed files. Unvisited paths cannot
                // imply a delete or finish reconciling a moved share.
                complete = false;
                break;
            }
            if linked_group_path(group_units.as_ref(), &rel) {
                continue;
            }
            if let (Some(roots), Some((library, _))) = (&roots, rel.split_once('/')) {
                if !roots.contains_key(library) {
                    continue;
                }
            }
            present.insert(rel.clone());
            if protected.contains(&rel) { continue; }
            // After the start-up recovery a file at a path still waiting to be written is a new one put there by someone.
            writes.remove(&rel);
            let key = (m.len(), mtime_ms(&m));
            if seen.get(&rel) == Some(&key) && idx.files.get(&rel).map(|e| !e.deleted).unwrap_or(false) {
                continue;
            }
            // Still being written (a copy or a download in progress): left for a later round, so half a file never goes out.
            let age = (now_ms() as i64).saturating_sub(key.1);
            if age < SETTLE.as_millis() as i64 {
                // A date in the future says nothing about when the file was last written (a wrong clock on the device that
                // made it): such a file waits until it has been seen unchanged for as long, and no longer.
                let since = match watched.get(&rel) {
                    Some(&(k, since)) if k == key => since,
                    _ => Instant::now(),
                };
                if age >= 0 || since.elapsed() < SETTLE {
                    if age < 0 {
                        watching.insert(rel.clone(), (key, since));
                    }
                    unsettled = true;
                    continue;
                }
            }
            let Some(added) = self.tag_scanned_file(share, &rel, full).await? else {
                return Ok(true); // This generation was removed or re-pointed while the file was being read.
            };
            let hash = added.to_hex().to_string();
            let entry = match idx.files.get(&rel) {
                Some(old) if !old.deleted && old.hash == hash => None,
                Some(old) => {
                    if !old.deleted {
                        stale.push(old.hash.clone());
                    }
                    Some(old.next(&self.me, now_ms(), hash, m.len(), false))
                }
                None => Some(Entry { hash, size: m.len(), deleted: false, ver: Ver { at: now_ms(), by: self.me.clone() }, hist: vec![], ctr: 0 }),
            };
            if let Some(e) = entry {
                idx.files.insert(rel.clone(), e);
            }
            seen.insert(rel, key);
        }
        // Only what is still held back stays watched: a file that settled, changed or went is dropped.
        if watching.is_empty() {
            self.settling.lock().unwrap().remove(&share.id);
        } else {
            self.settling.lock().unwrap().insert(share.id.clone(), watching);
        }
        // A file still waiting to be written (cut off, to come again) has not gone.
        if let Some(before) = &roots {
            if *before != library_roots(&share.path)? {
                bail!("library directories changed while reading files");
            }
        }
        let mut removal_markers = HashSet::new();
        let gone: Vec<String> = if complete {
            let mut gone = Vec::new();
            for (path, entry) in &idx.files {
                if entry.deleted || present.contains(path) || writes.contains_key(path) || protected.contains(path) {
                    continue;
                }
                if !moved {
                    if let (Some(roots), Some((library, _))) = (&roots, path.split_once('/')) {
                        if !roots.contains_key(library) {
                            let marker = share.path.join(format!("{LIBRARY_DELETE_PREFIX}{library}"));
                            if !marker.try_exists()? || share.path.join(library).try_exists()? || library_unavailable(&share.path, library)? {
                                continue;
                            }
                            removal_markers.insert(marker);
                        }
                    }
                }
                gone.push(path.clone());
            }
            gone
        } else {
            Vec::new()
        };
        for p in gone {
            if moved {
                stale.push(idx.files[&p].hash.clone());
                idx.files.remove(&p);
                seen.remove(&p);
                let _ = self.change_file_tag(share, &p, None).await;
                continue;
            }
            let old = idx.files[&p].clone();
            // While any file of the share is held back as still being written, its deletes wait for the scan that lists it, so
            // the other devices never take a delete ahead of a change made before it:
            // - a rename of a file that arrived moments ago (it keeps that file's time): they learn the new path in the same
            //   list and write it before they delete the old one, while their store can still read the content from it;
            // - R1: a notebook delete writes `_deleted/<id>.json` and then removes the entry's file. A device that took the
            //   removal without the marker wrote the file back from its notebook, and the delete was undone on every device.
            if unsettled {
                continue;
            }
            stale.push(old.hash.clone());
            idx.files.insert(p.clone(), old.next(&self.me, now_ms(), old.hash.clone(), old.size, true));
            seen.remove(&p);
            let _ = self.change_file_tag(share, &p, None).await;
        }
        if unsettled {
            removal_markers.clear();
        }
        self.store_index_with_removals(share, &idx, &seen, removal_markers)?;
        // Files this device stopped offering because it could not read them come back once they can be read.
        self.recheck_unreadable().await;
        if complete && !unsettled {
            let observed = self.with_share_write(share, || {
                if let Some(pending) = &pending {
                    self.update_linked_library_availability(pending, true);
                }
                if let Some(folder) = circles::Folder::from_share(&share.id) {
                    self.circles.observe_linked(folder, &share.path, &idx, &self.view_inputs(&share.id))?;
                }
                Ok(())
            });
            if let Err(e) = observed {
                self.note(format!("{}: could not update the item catalogue: {e:#}", share.name));
            }
        }
        // Reconciled: normal delete detection resumes (unless the scan was cut short, then the next scan reconciles too).
        if (moved && complete) || writes.len() != writes_before {
            self.with_share_write(share, || {
                if moved && complete && self.moved_marker(&share.id).as_deref() == Some(share.path.as_path()) {
                    let _ = std::fs::remove_file(self.moved_path(&share.id));
                }
                if writes.len() != writes_before {
                    self.store_writes(&share.id, &writes)?;
                }
                Ok(())
            })?;
        }
        for h in stale {
            self.repoint(&h, None).await;
        }
        if unsettled {
            // Look again soon rather than at the next full interval.
            self.settle_again.store(true, Ordering::Relaxed);
        }
        Ok(complete && !unsettled)
    }

    /// This device's file list as `peer` gets it: only the shares kept with it ([`Config::with`]), with this device's copy of
    /// their link and whether there are secrets for it.
    fn our_index_for(&self, peer: &str) -> RemoteIndex {
        self.index_for(peer, true)
    }

    /// [`Inner::our_index_for`] (`full`), or its summary: the same, with the shares carrying no entries, only their epoch,
    /// counter and fingerprint.
    fn index_for(&self, peer: &str, full: bool) -> RemoteIndex {
        let s = self.saved.lock().unwrap().clone();
        let link = s.peers.iter().find(|p| p.id == peer).and_then(|p| p.link.clone());
        let secrets = self.secrets.lock().unwrap().get(peer).filter(|m| !m.is_empty()).map(secrets_digest);
        let mut out = RemoteIndex {
            contact:true,
            free_bytes: Self::free_bytes(&self.dir),
            name: s.name.clone(),
            shares: s
                .shares
                .iter()
                .filter(|sh| self.shares_with(&sh.id, peer))
                .map(|sh| {
                    let (index, fp) = if full {
                        self.offered_with(&sh.id)
                    } else {
                        let idx = self.load_index(&sh.id);
                        (Index { epoch: idx.epoch, counter: idx.counter, ..Index::default() }, self.view_inputs(&sh.id).fingerprint())
                    };
                    RemoteShare { id: sh.id.clone(), name: sh.name.clone(), index, fp: Some(fp) }
                })
                .collect(),
            link,
            links: true,
            secrets,
            rns: self.rns_info().map(|(dest, sig)| RnsProof { dest, sig }),
            removed: self.removals_to_offer(&s),
            summary: true,
            fetching: None,
            entries_v: Some(self.entries_version()),
            held_shares: Vec::new(),
        };
        if !full {
            out.fetching = self.run.lock().unwrap().transfer.as_ref().map(|t| Fetching { share: t.share_id.clone(), size: t.size, done: t.done });
            #[cfg(feature = "test-hooks")]
            if self.dir.join("no-summary-fetching").exists() {
                out.fetching = None;
            }
        }
        #[cfg(feature = "test-hooks")]
        if self.dir.join("no-entries-v").exists() {
            // Acts as a build from before entry points.
            out.entries_v = None;
        }
        #[cfg(feature = "test-hooks")]
        if self.dir.join("no-summary").exists() {
            // Acts as an older build: no counters, no fingerprints, and it does not say it answers summaries.
            out.summary = false;
            for sh in &mut out.shares {
                sh.fp = None;
                sh.index.epoch.clear();
                sh.index.counter = 0;
                for e in sh.index.files.values_mut() {
                    e.ctr = 0;
                }
            }
        }
        out
    }

    /// The answer to a request for differences from `peer` ([`delta::DiffAsk`]): a page, or "full" when it cannot follow.
    fn diff_answer(&self, peer: &str, body: &[u8]) -> Vec<u8> {
        let full = || serde_json::to_vec(&delta::Page { full: true, ..delta::Page::default() }).unwrap_or_default();
        let Ok(ask) = serde_json::from_slice::<delta::DiffAsk>(body) else { return full() };
        if !self.shares_with(&ask.share, peer) || !self.saved.lock().unwrap().shares.iter().any(|x| x.id == ask.share) {
            return full();
        }
        let inputs = self.view_inputs(&ask.share);
        // Another filter than the one the asking device was told: it asks for the whole list.
        if inputs.fingerprint() != ask.fp {
            return full();
        }
        #[allow(unused_mut)]
        let mut cap = delta::PAGE_BYTES;
        #[cfg(feature = "test-hooks")]
        if let Some(n) = std::fs::read_to_string(self.dir.join("diff-page-bytes")).ok().and_then(|t| t.trim().parse::<usize>().ok()) {
            cap = n;
        }
        // The asker may ask for less than the class carries (the answering end's cap is put in `max` before it gets here).
        if let Some(m) = ask.max {
            cap = cap.min(m.max(1));
        }
        // A Slow asker gets the bytes of its small files (8 KB or less) with their entries; they come from this device's own store.
        let store = self.store.raw().clone();
        #[cfg(feature = "test-hooks")]
        let corrupt = self.dir.join("corrupt-inline").exists();
        let inline = |_: &str, e: &Entry| -> Option<Vec<u8>> {
            if !ask.inl {
                return None;
            }
            let hash: Hash = e.hash.parse().ok()?;
            #[allow(unused_mut)]
            let mut bytes = store.get_bytes(&hash).ok().filter(|b| b.len() as u64 == e.size)?;
            #[cfg(feature = "test-hooks")]
            if corrupt {
                // Acts as a build that sends wrong bytes: one byte flipped.
                if let Some(b) = bytes.first_mut() {
                    *b ^= 0xff;
                }
            }
            Some(bytes)
        };
        let index = self.load_index(&ask.share);
        // A held-back delete can drop a live row out of the view under the
        // same fingerprint. Rebuild the mirror without naming the deleted path.
        if (!inputs.local_deletes.is_empty() || !inputs.again.is_empty()) && index.files.iter().any(|(path, entry)| {
            if !entry.deleted || !delta::after_cursor(path, entry.ctr, ask.c, ask.p.as_deref())
                || !inputs.holds_delete(path)
            {
                return false;
            }
            let mut live = entry.clone();
            live.deleted = false;
            inputs.admits(path, &live)
        }) {
            return full();
        }
        let page = delta::diff_page_with(&index, &ask.epoch, ask.c, ask.p.as_deref(), &|p, e| inputs.admits(p, e), cap, &inline);
        serde_json::to_vec(&page).unwrap_or_default()
    }

    fn mirror_path(&self, peer: &str, share: &str) -> PathBuf {
        let clean = |s: &str| s.chars().map(|c| if c.is_ascii_alphanumeric() || c == '_' { c } else { '_' }).collect::<String>();
        self.dir.join("mirror").join(format!("{}-{}.json", clean(peer), clean(share)))
    }

    fn load_mirror(&self, peer: &str, share: &str) -> Option<delta::Mirror> {
        read_json(&self.mirror_path(peer, share))
    }

    /// The saved mirror files of `peer`, except those of the shares in `keep`.
    fn mirror_files(&self, peer: &str, keep: &[String]) -> Vec<PathBuf> {
        let prefix = self.mirror_path(peer, "").file_name().and_then(|n| n.to_str()).map(|n| n.trim_end_matches(".json").to_string()).unwrap_or_default();
        let Ok(rd) = std::fs::read_dir(self.dir.join("mirror")) else { return Vec::new() };
        rd.flatten()
            .map(|e| e.path())
            .filter(|p| p.extension().is_some_and(|x| x == "json") && p.file_name().and_then(|n| n.to_str()).is_some_and(|n| n.starts_with(&prefix)))
            .filter(|p| !keep.iter().any(|k| *p == self.mirror_path(peer, k)))
            .collect()
    }

    /// Whether `peer` is known to answer summaries: its file list said so, or a mirror of it was saved.
    fn peer_has_summary(&self, peer: &str) -> bool {
        self.summary_peers.lock().unwrap().contains(peer) || !self.mirror_files(peer, &[]).is_empty()
    }

    #[cfg(all(feature = "test-hooks", debug_assertions))]
    fn trace_round_phase(&self, phase: test_round_trace::Phase, counts: bool) {
        if let Some(target) = self.test_round_trace.get() { target.record(phase, test_round_trace::Cause::None, counts); }
    }

    /// Whether `peer` needs no timer round: it answers summaries, was last reached over Reticulum (so it sends notices and is
    /// found again when reachable), and its last round was good. Any other device keeps today's round every interval.
    fn quiet_peer(&self, peer: &str) -> bool {
        if !self.peer_has_summary(peer) || !self.net.reached_over_rns(peer) || !self.heard_from.lock().unwrap().contains(peer) {
            return false;
        }
        if self.held_from.lock().unwrap().get(peer).is_some_and(|s| !s.is_empty()) {
            // Still has files to get from it: the timer round retries them until a round leaves nothing held.
            return false;
        }
        self.run.lock().unwrap().peers.get(peer).is_some_and(|s| s.error.is_none() && s.last_seen.is_some())
    }

    /// A device that asked for our list may have changes too, so a round comes soon, at most once per interval per device. Not for
    /// a [`Inner::quiet_peer`]: its notice replaces this. Whether a round was woken.
    fn asked_wakes(&self, peer: &str) -> bool {
        if self.quiet_peer(peer) {
            return false;
        }
        let now = Instant::now();
        let mut at = self.asked_at.lock().unwrap();
        if at.get(peer).is_none_or(|t| now.duration_since(*t) >= self.every) {
            at.insert(peer.to_string(), now);
            drop(at);
            self.wake_for(&format!("asked by {}", self.peer_name(peer)));
            true
        } else {
            false
        }
    }

    /// A round with `peer` is due (a notice from it came, or it is reachable again).
    fn make_due(&self, peer: &str) {
        self.due.lock().unwrap().insert(peer.to_string());
        self.due_why.lock().unwrap().entry(peer.to_string()).or_insert_with(|| format!("notice from {}", self.peer_name(peer)));
        self.wake_due.notify_one();
    }

    /// A shared folder's name for the log (its id when no name is known).
    fn share_name(&self, id: &str) -> String {
        if let Some(s) = self.saved.lock().unwrap().shares.iter().find(|s| s.id == id) {
            return s.name.clone();
        }
        self.run.lock().unwrap().peers.values().filter_map(|p| p.index.as_ref()).flat_map(|i| i.shares.iter()).find(|x| x.id == id).map(|x| x.name.clone()).unwrap_or_else(|| id.to_string())
    }

    /// Wakes the loop for a whole round, remembering the first cause that did so (it is said when the round runs).
    fn wake_for(&self, why: &str) {
        if why == "Sync now" {
            // A whole round may adopt the request before the loop sees its wake. Keep that wake separate from other changes.
            self.wake_sync.notify_one();
        } else {
            self.wake_why.lock().unwrap().get_or_insert_with(|| why.to_string());
            self.wake.notify_one();
        }
    }

    /// Says why a round that asks `n` devices runs (nothing when it asks none: a loop tick that only rescans is silent).
    fn say_round(&self, causes: &[String], n: usize) {
        if n == 0 || !self.network.load(Ordering::Relaxed) {
            return;
        }
        let mut list: Vec<&str> = Vec::new();
        for c in causes {
            if !list.contains(&c.as_str()) {
                list.push(c);
            }
        }
        say(&format!("sync round: {} ({n} device{})", list.join(", "), if n == 1 { "" } else { "s" }));
    }

    /// What the loop's next round covers when no one asked for a round: the devices that are due, the quiet ones not asked for a
    /// safety interval, and every other device not asked for an interval. All of them: a whole round, as before.
    fn loop_scope(&self) -> (Scope, Vec<String>, usize) {
        let ids: Vec<String> = self.saved.lock().unwrap().peers.iter().map(|p| p.id.clone()).collect();
        let mut due = std::mem::take(&mut *self.due.lock().unwrap());
        let mut why = std::mem::take(&mut *self.due_why.lock().unwrap());
        let now = Instant::now();
        self.reach_pending.lock().unwrap().retain(|p, t| {
            if *t <= now {
                due.insert(p.clone());
                why.entry(p.clone()).or_insert_with(|| format!("{} reachable again", self.peer_name(p)));
                false
            } else {
                true
            }
        });
        let list: Vec<String> = ids
            .iter()
            .filter(|id| {
                let since = self.last_contact.lock().unwrap().get(*id).map(|t| now.duration_since(*t));
                due.contains(*id) || since.is_none_or(|d| d >= if self.quiet_peer(id) { self.safety } else { self.every })
            })
            .cloned()
            .collect();
        let causes: Vec<String> = list
            .iter()
            .map(|id| {
                why.get(id).cloned().unwrap_or_else(|| if self.quiet_peer(id) { "safety round".to_string() } else { "timer".to_string() })
            })
            .collect();
        let n = list.len();
        if n == ids.len() {
            (Scope::default(), causes, n)
        } else {
            (Scope { peers: Some(list), ..Scope::default() }, causes, n)
        }
    }

    /// How long until a quiet device is next due its safety round (the loop wakes for it).
    fn next_safety_in(&self) -> Option<Duration> {
        if !self.network.load(Ordering::Relaxed) {
            return None;
        }
        let now = Instant::now();
        let pending = self.reach_pending.lock().unwrap().values().map(|t| t.saturating_duration_since(now)).min();
        let ids: Vec<String> = self.saved.lock().unwrap().peers.iter().map(|p| p.id.clone()).collect();
        let safety = ids
            .iter()
            .filter(|id| self.quiet_peer(id))
            .filter_map(|id| self.last_contact.lock().unwrap().get(id).map(|t| (*t + self.safety).saturating_duration_since(now)))
            .min();
        [pending, safety].into_iter().flatten().min().map(|d| d.max(Duration::from_millis(500)))
    }

    /// Watches the devices this device holds files or lists back from because their link was too slow (design 2b, "It speeds up"):
    /// each is measured every few seconds, and when its class allows what waits, a round for it is started at once if a new link
    /// came up, or once the class has allowed it for 30 seconds. The rate cannot be measured while nothing flows, so the round
    /// that follows is the measurement: a link that is not fast after all gives the item back to waiting.
    async fn resume_loop(self: Arc<Self>) {
        // A signed measurement keeps its full operation budget, but cannot own
        // the retry timer. Keep one task per waiting peer rather than cancelling
        // and restarting link/authentication work whenever a hold expires.
        let mut measurements: HashMap<String, tokio::task::JoinSet<bool>> = HashMap::new();
        let mut measurement_epoch = self.run.lock().unwrap().connector.clone();
        let mut measurement_gen = self.net.interface_gen();
        loop {
            // A change of the network this device may use (Wi-Fi or data up or down) wakes the watcher at once.
            tokio::select! { _ = tokio::time::sleep(self.resume_check) => {}, _ = self.resume_wake.notified() => {} }
            if self.stop.load(Ordering::Relaxed) {
                break;
            }
            if !self.network.load(Ordering::Relaxed) {
                measurements.clear();
                continue;
            }
            let epoch = self.run.lock().unwrap().connector.clone();
            let iface_gen = self.net.interface_gen();
            let net_gen = self.net_gen.load(Ordering::Relaxed);
            if !Arc::ptr_eq(&measurement_epoch, &epoch) || measurement_gen != iface_gen {
                // Results from the retired connector/interface cannot reset a
                // current peer's backoff. Dropping JoinSet cancels its owned work.
                measurements.clear();
                measurement_epoch = epoch;
                measurement_gen = iface_gen;
            }
            let mut held: BTreeMap<String, Vec<(String, String, u64)>> = BTreeMap::new();
            for ((peer, share, path), size) in self.waiting.lock().unwrap().iter() {
                held.entry(peer.clone()).or_default().push((share.clone(), path.clone(), *size));
            }
            self.resume_since.lock().unwrap().retain(|p, _| held.contains_key(p));
            self.resume_net_gen.lock().unwrap().retain(|p, _| held.contains_key(p));
            measurements.retain(|p, _| held.contains_key(p));
            // Nothing held from a device any more (it all came, or went): its backoff is over.
            let gone: Vec<String> = self.resume_cancels.lock().unwrap().keys().chain(self.resume_trial.lock().unwrap().iter()).filter(|p| !held.contains_key(*p)).cloned().collect();
            for p in gone {
                self.end_backoff(&p);
            }
            for (peer, items) in held {
                let since = *self.resume_since.lock().unwrap().entry(peer.clone()).or_insert_with(Instant::now);
                let new_link = match measurements.entry(peer.clone()) {
                    std::collections::hash_map::Entry::Vacant(slot) => {
                        let net = self.net.clone();
                        let measuring = peer.clone();
                        let mut task = tokio::task::JoinSet::new();
                        task.spawn(async move { net.measure(&measuring).await });
                        slot.insert(task);
                        false
                    }
                    std::collections::hash_map::Entry::Occupied(mut slot) => {
                        if let Some(result) = slot.get_mut().try_join_next() {
                            slot.remove();
                            result.unwrap_or(false)
                        } else {
                            false
                        }
                    }
                };
                // An interface of this device came up or went down since the watcher last looked: the path may be faster.
                let iface_changed = self.resume_gen.lock().unwrap().insert(peer.clone(), iface_gen).is_some_and(|g| g != iface_gen);
                // The network this device may use changed (Wi-Fi or mobile data up or down, or the app said so): a waiting file is
                // tried again now, and its backoff is over.
                let net_changed = self.resume_net_gen.lock().unwrap().insert(peer.clone(), net_gen).is_some_and(|g| g != net_gen);
                let fresh = new_link || iface_changed || net_changed;
                if fresh {
                    // A new link or a change of interface ends the backoff at once, so a real speed-up is caught right away.
                    self.end_backoff(&peer);
                }
                let class = self.class_of(&peer);
                let allowed = items.iter().any(|(share, path, size)| if path.is_empty() { class != Speed::Slow } else { self.class_allows(class, share, *size) && !self.over_cap(&peer, *size) });
                if !allowed {
                    self.resume_since.lock().unwrap().remove(&peer);
                    continue;
                }
                if fresh || since.elapsed() >= self.resume_hold_for(&peer) {
                    self.resume_since.lock().unwrap().remove(&peer);
                    self.resume_trial.lock().unwrap().insert(peer.clone());
                    #[cfg(feature = "test-hooks")]
                    self.resume_fires.lock().unwrap().push((std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64), if new_link { "new link" } else if iface_changed || net_changed { "interface" } else { "hold" }, self.resume_cancels.lock().unwrap().get(&peer).copied().unwrap_or(0)));
                    self.due.lock().unwrap().insert(peer.clone());
                    self.due_why.lock().unwrap().insert(peer.clone(), format!("faster connection to {}", self.peer_name(&peer)));
                    self.wake_due.notify_one();
                }
            }
        }
    }

    /// How long the link of `peer` must allow what is held back before a round for it is started.
    fn resume_hold_for(&self, peer: &str) -> Duration {
        let cancels = self.resume_cancels.lock().unwrap().get(peer).copied().unwrap_or(0);
        backoff_hold(self.resume_hold, cancels, self.resume_cap)
    }

    /// A round the watcher started for `peer` gave an item back to waiting: a slow cancel, the next retry waits twice as long.
    fn note_slow_cancel(&self, peer: &str) {
        if self.resume_trial.lock().unwrap().remove(peer) {
            *self.resume_cancels.lock().unwrap().entry(peer.to_string()).or_insert(0) += 1;
        }
    }

    /// What the watcher held against `peer` is over: the backoff starts again.
    fn end_backoff(&self, peer: &str) {
        self.resume_trial.lock().unwrap().remove(peer);
        self.resume_cancels.lock().unwrap().remove(peer);
    }

    /// Tells the linked devices that keep a folder when its counter or epoch moves ([`Inner::store_index`]): one notice per device
    /// and folder for a burst of writes, carrying the latest counter. Runs for as long as the engine does.
    async fn notice_loop(self: Arc<Self>) {
        loop {
            self.notice_wake.notified().await;
            if self.stop.load(Ordering::Relaxed) {
                break;
            }
            tokio::time::sleep(NOTICE_EVERY).await;
            let mut dirty: Vec<String> = std::mem::take(&mut *self.notice_dirty.lock().unwrap()).into_iter().collect();
            // A change of the entry points goes to every linked device (whatever it shares), coalesced like a folder's.
            let entries = dirty.iter().any(|d| d == ENTRIES_NOTICE);
            dirty.retain(|d| d != ENTRIES_NOTICE);
            // A Reticulum pairing reply may still be on its way to the reader of the code. It does not admit this device
            // until that reply checks out, so an early hello would be silently ignored and hold its link gate until timeout.
            let peers: Vec<String> = self.saved.lock().unwrap().peers.iter().filter(|p| !p.unconfirmed || p.rns.is_none()).map(|p| p.id.clone()).collect();
            for peer in peers {
                let mut wanted: Vec<String> = if self.peer_has_summary(&peer) { dirty.iter().filter(|sh| self.shares_with(sh, &peer)).cloned().collect() } else { Vec::new() };
                if entries {
                    wanted.push(ENTRIES_NOTICE.to_string());
                }
                if !wanted.is_empty() {
                    self.queue_notices(&peer, wanted);
                }
            }
        }
    }

    fn queue_notices(self: &Arc<Self>, peer: &str, shares: Vec<String>) {
        let start = {
            let mut out = self.notice_out.lock().unwrap();
            let e = out.entry(peer.to_string()).or_default();
            e.0.extend(shares);
            !std::mem::replace(&mut e.1, true)
        };
        if start {
            let (me, peer) = (self.clone(), peer.to_string());
            tokio::spawn(async move { me.send_notices(&peer).await });
        }
    }

    /// Sends what is queued for `peer`, folder by folder, until nothing is. A notice that fails is let go: the round when the
    /// device is reachable again, and the safety round, cover it.
    async fn send_notices(self: Arc<Self>, peer: &str) {
        loop {
            let batch: Vec<String> = {
                let mut out = self.notice_out.lock().unwrap();
                let Some(e) = out.get_mut(peer) else { return };
                if e.0.is_empty() || self.stop.load(Ordering::Relaxed) {
                    e.1 = false;
                    return;
                }
                e.0.drain().collect()
            };
            for share in batch {
                #[cfg(feature = "test-hooks")]
                if self.dir.join("no-notice").exists() {
                    continue;
                }
                if share == ENTRIES_NOTICE {
                    let Ok(body) = serde_json::to_vec(&delta::Notice { s: String::new(), e: String::new(), c: 0, v: Some(self.entries_version()) }) else { continue };
                    self.notice_sent.fetch_add(1, Ordering::Relaxed);
                    let name = self.peer_name(peer);
                    if self.net.send_notice(peer, body).await.is_ok() {
                        say(&format!("notice sent to {name}: entry points"));
                    }
                    continue;
                }
                let idx = self.load_index(&share);
                if idx.epoch.is_empty() {
                    continue;
                }
                let Ok(body) = serde_json::to_vec(&delta::Notice { s: share.clone(), e: idx.epoch, c: idx.counter, v: None }) else { continue };
                self.notice_sent.fetch_add(1, Ordering::Relaxed);
                let (name, sh, c) = (self.peer_name(peer), self.share_name(&share), idx.counter);
                if self.net.send_notice(peer, body).await.is_ok() {
                    say(&format!("notice sent to {name}: {sh} at {c}"));
                }
            }
        }
    }

    /// What `peer` is doing with this device's files, for the status: what this device serves it (the windows it asks for, until
    /// [`SERVING_FOR`] after the last one), else what its last summary said it fetches (while that summary is fresh).
    /// The class of the link to `peer` for what this device asks of it ([`Transport::speed`]). Tests only: a
    /// device with `<dir>/ignore-class` acts as a build that does not check its own class (the answering end still does).
    fn class_of(&self, peer: &str) -> Speed {
        #[cfg(feature = "test-hooks")]
        if self.dir.join("ignore-class").exists() {
            return Speed::Fast;
        }
        // On mobile data with downloads not allowed ([`Transport::set_metered`]) the network layer has already held a link that
        // uses the cellular connection to Medium; a Wi-Fi, hotspot or Bluetooth link keeps its own class.
        self.net.speed(peer)
    }

    /// A file of `size` in folder `share` may be asked for over a link of class `class`: a Medium link carries files up to 10 MiB
    /// and not the big kinds ([`Config::bulk`]); a Slow link carries none as a window (a file of 8 KB or less
    /// comes inline with its entry and is then in the store already).
    fn class_allows(&self, class: Speed, share: &str, size: u64) -> bool {
        class_carries(class, &self.bulk, share, size)
    }

    /// A file of `size` is more than the entry point `peer` is reached through takes (its cap). Tests only: a device with
    /// `<dir>/ignore-cap` acts as a build that does not check the cap (the answering end still does).
    fn over_cap(&self, peer: &str, size: u64) -> bool {
        #[cfg(feature = "test-hooks")]
        if self.dir.join("ignore-cap").exists() {
            return false;
        }
        self.net.over_cap(peer, size)
    }

    /// The page of differences to ask for over a link of class `class` (none: the answering end's own, 1 MB).
    fn page_ask(&self, class: Speed) -> Option<usize> {
        match class {
            Speed::Fast => None,
            Speed::Medium => Some(self.medium_page),
            Speed::Slow => Some(transport::SLOW_PAGE_BYTES),
        }
    }

    fn fetching_by(&self, peer: &str, summary: Option<&RemoteIndex>, received_at: Option<u64>) -> Option<Value> {
        let served = {
            let mut sv = self.serving.lock().unwrap();
            sv.retain(|_, s| s.at.elapsed() < SERVING_FOR * 6);
            sv.get(peer).filter(|s| s.at.elapsed() < SERVING_FOR).and_then(|s| s.share.as_ref().map(|sh| json!({"share": sh, "size": s.size, "done": s.high})))
        };
        served.or_else(|| {
            let bound = (2 * self.every).min(SUMMARY_FETCHING_FOR).as_millis() as u64;
            let fresh = received_at.is_some_and(|t| now_ms().saturating_sub(t) < bound);
            summary.filter(|_| fresh).and_then(|i| i.fetching.as_ref()).map(|f| json!({"share": f.share, "size": f.size, "done": f.done}))
        })
    }

    /// What `peer` last offered, as a file list: its summary, and for each shared folder the mirror brought up to what the summary
    /// says (nothing asked when all is equal; the differences when only the counter moved; the folder's whole list otherwise).
    /// Any failure ends in [`Inner::fetch_index`], today's request, which also replaces the mirrors.
    /// Only metadata is superseded. Active file windows retain their existing lifetime and budgets.
    async fn current_metadata_step<T>(&self,ticket:&ContactTicket,work:impl std::future::Future<Output=T>)->Option<T> {
        let work=CONTACT_EPOCH.scope(ticket.epoch.clone(),CONTACT_PEER_EPOCH.scope(ticket.peer_epoch.clone(),work));tokio::pin!(work);
        loop {
            let changed=self.connector_changed.notified();tokio::pin!(changed);changed.as_mut().enable();
            if !Self::ticket_current(&self.run.lock().unwrap(),ticket){return None;}
            tokio::select!{biased;
                _=&mut changed=>continue,
                result=&mut work=>return Self::ticket_current(&self.run.lock().unwrap(),ticket).then_some(result),
            }
        }
    }
    async fn fetch_current_metadata(&self, peer: &str, closed: &AtomicU32) -> Option<MetadataResult> {
        let ticket = self.contact_ticket(peer);
        let mut only_contact_errors = true;
        let response = self.current_metadata_step(&ticket, self.fetch_remote(peer, closed, &mut only_contact_errors)).await?;
        let contact_failed = only_contact_errors && response.as_ref().is_err_and(|e| self.net.is_contact_failure(e));
        Some(MetadataResult { ticket, response, contact_failed })
    }

    async fn fetch_remote(&self, peer: &str, closed: &AtomicU32, only_contact_errors: &mut bool) -> Result<(RemoteIndex, String)> {
        if self.peer_has_summary(peer) {
            match self.fetch_by_summary(peer, closed).await {
                Ok(v) => return Ok(v),
                #[cfg(feature = "test-hooks")]
                Err(e) if format!("{e:#}").starts_with("test: killed") => return Err(e),
                // Not the whole list over a slow link, which is what a failed summary would fall back to.
                Err(e) if self.class_of(peer) == Speed::Slow => return Err(e),
                // A fallback may then lose its link. It cannot turn an earlier work/protocol error into proof of no contact.
                Err(e) => *only_contact_errors = self.net.is_contact_failure(&e),
            }
        }
        if self.class_of(peer) == Speed::Slow {
            // A device that cannot give a summary, over a slow link: its whole list waits for a faster one.
            return Err(anyhow::Error::new(Waiting));
        }
        let (idx, via) = self.fetch_index(peer, closed).await?;
        self.take_full(peer, &idx);
        Ok((idx, via))
    }

    /// A whole file list was taken from `peer`: what it says of summaries is noted, and each folder's list becomes its mirror.
    fn take_full(&self, peer: &str, idx: &RemoteIndex) {
        if !idx.summary {
            self.summary_peers.lock().unwrap().remove(peer);
            for f in self.mirror_files(peer, &[]) {
                let _ = std::fs::remove_file(f);
            }
            return;
        }
        self.summary_peers.lock().unwrap().insert(peer.to_string());
        let mut keep = Vec::new();
        for rs in &idx.shares {
            keep.push(rs.id.clone());
            if let Some(fp) = rs.fp.as_deref().filter(|_| !rs.index.epoch.is_empty()) {
                if let Err(e) = write_json(&self.mirror_path(peer, &rs.id), &delta::Mirror::from_full(&rs.index, fp)) {
                    self.note(format!("{}: {e:#}", rs.name));
                }
            }
        }
        for f in self.mirror_files(peer, &keep) {
            let _ = std::fs::remove_file(f);
        }
    }

    async fn fetch_by_summary(&self, peer: &str, closed: &AtomicU32) -> Result<(RemoteIndex, String)> {
        let (bytes, via) = self.net.ask_delta(peer, Delta::Summary, Vec::new(), closed).await?;
        self.contact(peer,Some(via.clone()));
        self.asked_summary.fetch_add(1, Ordering::Relaxed);
        let mut sum: RemoteIndex = serde_json::from_slice(&bytes).context("the summary from the device is not valid")?;
        if !sum.summary {
            bail!("the device did not send a summary");
        }
        let mut full = None;
        let mut held_back = Vec::new();
        for rs in sum.shares.iter_mut() {
            match self.catch_up(peer, rs, closed, &mut full).await? {
                Some(idx) => {
                    rs.index = idx;
                    self.waiting.lock().unwrap().remove(&(peer.to_string(), rs.id.clone(), String::new()));
                }
                None => held_back.push(rs.id.clone()),
            }
        }
        let ids: Vec<String> = sum.shares.iter().map(|x| x.id.clone()).collect();
        // A folder this device keeps, whose whole list a slow link does not carry: it waits for a faster one, and nothing of it is
        // compared meanwhile (what is known of it stays as it was).
        if !held_back.is_empty() {
            let joined: HashSet<String> = self.saved.lock().unwrap().shares.iter().map(|s| s.id.clone()).collect();
            for id in &held_back {
                if joined.contains(id) {
                    self.waiting.lock().unwrap().insert((peer.to_string(), id.clone(), String::new()), 0);
                }
            }
            sum.shares.retain(|x| !held_back.contains(&x.id));
            sum.held_shares = held_back;
        }
        for f in self.mirror_files(peer, &ids) {
            let _ = std::fs::remove_file(f);
        }
        Ok((sum, via))
    }

    /// The bytes of small files that came inline with their entries (Slow link): each is checked against its entry's BLAKE3 hash and
    /// size, and only then put in the store, where the ordinary fetch finds it complete. Bytes that do not match are dropped: the file
    /// stays wanted and waits like any file a slow link does not carry. They are held against clean-up until the file is written.
    async fn take_inline(&self, page: &delta::Page) {
        for ch in &page.changes {
            let (Some(e), Some(bytes)) = (ch.e.as_ref().filter(|e| !e.deleted), delta::inline_bytes(ch)) else { continue };
            let Ok(hash) = e.hash.parse::<Hash>() else { continue };
            if bytes.len() as u64 != e.size || e.size > delta::INLINE_MAX || Hash::new(&bytes) != hash {
                self.inline_bad.fetch_add(1, Ordering::Relaxed);
                say(&format!("a small file's bytes from a device did not match its hash, so {} was not taken that way", ch.p));
                continue;
            }
            if self.store.is_complete(hash).await {
                continue;
            }
            let st = self.store.raw().clone();
            let added = tokio::task::spawn_blocking(move || st.add_bytes(&bytes).map(|a| a.hash())).await;
            if matches!(added, Ok(Ok(h)) if h == hash) {
                self.wanted.lock().unwrap().insert(hash);
                self.inline_ok.fetch_add(1, Ordering::Relaxed);
            }
        }
    }

    /// The view `peer` has of the folder `rs` summarises: the mirror when it already is at the summary's counter, the mirror
    /// followed to it page by page (each page applied and saved in one write before the next is asked for), or the folder's
    /// whole list (asked once for all the folders that need it, in `full`), which replaces the mirror.
    async fn catch_up(&self, peer: &str, rs: &RemoteShare, closed: &AtomicU32, full: &mut Option<RemoteIndex>) -> Result<Option<Index>> {
        let fp = rs.fp.clone().ok_or_else(|| anyhow!("the summary has no fingerprint for {}", rs.name))?;
        let (epoch, counter) = (rs.index.epoch.clone(), rs.index.counter);
        let class = self.class_of(peer);
        let mut start = self.load_mirror(peer, &rs.id).filter(|m| m.follows(&epoch, &fp, counter));
        if start.is_none() && class == Speed::Medium && !epoch.is_empty() {
            // The whole comparison on a medium link goes in pages: the differences since nothing, from an empty mirror.
            start = Some(delta::Mirror { epoch: epoch.clone(), fp: fp.clone(), ..Default::default() });
        }
        if let Some(mut m) = start {
          loop {
            if m.is_at(counter) {
                return Ok(Some(m.index()));
            }
            let ask = delta::DiffAsk { share: rs.id.clone(), epoch: epoch.clone(), fp: fp.clone(), c: m.ctr, p: m.after.clone(), max: self.page_ask(class), inl: class == Speed::Slow };
            let (bytes, via) = self.net.ask_delta(peer, Delta::Diff, serde_json::to_vec(&ask)?, closed).await?;
            self.contact(peer,Some(via));
            self.asked_diff.fetch_add(1, Ordering::Relaxed);
            let page: delta::Page = serde_json::from_slice(&bytes).context("the differences from the device are not valid")?;
            if page.full {
                break;
            }
            if class == Speed::Slow {
                self.take_inline(&page).await;
            }
            let before = (m.ctr, m.after.clone());
            m.take(&page);
            if page.more && (m.ctr, m.after.clone()) == before {
                bail!("the differences from the device do not move on");
            }
            #[cfg(feature = "test-hooks")]
            {
                // The process is stopped after the page was taken and before it was saved (for as long as `<dir>/kill-before-mirror-save`
                // exists): half the file reaches the temporary name, and the saved mirror stays as it was.
                if self.dir.join("kill-before-mirror-save").exists() {
                    let path = self.mirror_path(peer, &rs.id);
                    let bytes = serde_json::to_vec(&m)?;
                    std::fs::create_dir_all(path.parent().unwrap())?;
                    std::fs::write(path.with_extension("tmp"), &bytes[..bytes.len() / 2])?;
                    bail!("test: killed before the mirror was saved");
                }
            }
            write_json(&self.mirror_path(peer, &rs.id), &m)?;
          }
        }
        // The requests above have measured the link again: a slow one does not carry the whole list.
        if self.class_of(peer) == Speed::Slow {
            return Ok(None);
        }
        if full.is_none() {
            *full = Some(self.fetch_index(peer, closed).await?.0);
        }
        let f = full.as_ref().and_then(|f| f.shares.iter().find(|x| x.id == rs.id)).ok_or_else(|| anyhow!("{} is not in the device's file list", rs.name))?;
        if let Some(fp) = f.fp.as_deref().filter(|_| !f.index.epoch.is_empty()) {
            write_json(&self.mirror_path(peer, &rs.id), &delta::Mirror::from_full(&f.index, fp))?;
        }
        Ok(Some(f.index.clone()))
    }

    /// The unlinks this device offers in its file list: the kept ones, newer than [`REMOVAL_KEEP_MS`].
    fn removals_to_offer(&self, s: &Saved) -> Vec<Removal> {
        #[cfg(feature = "test-hooks")]
        {
            if self.dir.join("no-removed-field").exists() {
                // Acts as build 54, which says nothing about unlinks.
                return Vec::new();
            }
            if let Some(v) = read_json::<Vec<Removal>>(&self.dir.join("inject-removals.json")) {
                // Exactly these, signed or not as the test made them.
                return v;
            }
        }
        let now = now_ms();
        s.removals.iter().filter(|r| now.saturating_sub(r.t) < REMOVAL_KEEP_MS).cloned().collect()
    }

    /// `share` is kept with the linked device `peer` ([`Config::with`]).
    fn shares_with(&self, share: &str, peer: &str) -> bool {
        let Some(modes) = self.with.lock().unwrap().get(share).cloned() else { return true };
        let saved = self.saved.lock().unwrap();
        let mode = link_mode(saved.peers.iter().find(|p| p.id == peer).and_then(|p| p.link.as_ref()));
        modes.iter().any(|m| m == mode)
    }

    /// The linked view used for file access and the serving status.
    fn linked_blob_offer<T>(&self, peer: &str, hash: &str, mut take: impl FnMut(&str, u64) -> Option<T>) -> Option<T> {
        let saved = self.saved.lock().unwrap();
        let mode = link_mode(saved.peers.iter().find(|p| p.id == peer)?.link.as_ref());
        let offers = self.linked_offers.lock().unwrap();
        for share in &saved.shares {
            let group_units = self.linked_group_units(&share.id);
            if let Some(result) = offers.get(&share.id)
                .filter(|view| view.modes.as_ref().is_none_or(|modes| modes.iter().any(|m| m == mode)))
                .and_then(|view| view.files.get(hash))
                .and_then(|entries| entries.iter().find_map(|(path, entry)| {
                    (!linked_group_path(group_units.as_ref(), path)).then(|| take(&share.id, entry.size)).flatten()
                }))
            {
                return Some(result);
            }
        }
        None
    }

    /// What to do with `remote` (a linked device's view of `share`, [`Inner::remote_view`]): [`index::merge`] with this device's
    /// index. Everything a linked device changes, replaces or deletes arrives here as it is.
    fn merge_from(&self, share: &str, remote: &Index, _peer: &str) -> Vec<Action> {
        index::merge(&self.load_index(share), remote)
    }

    /// The linked device `peer` has shown that it holds the link too: the link is no longer waiting ([`Peer::unconfirmed`]).
    fn confirm_peer(&self, peer: &str) {
        let changed = {
            let mut sv = self.saved.lock().unwrap();
            sv.peers.iter_mut().find(|p| p.id == peer).map(|p| std::mem::take(&mut p.unconfirmed)).unwrap_or(false)
        };
        if changed {
            let _ = self.save();
        }
    }

    /// How long a link may stay unconfirmed ([`CONFIRM_WINDOW`]).
    fn confirm_window(&self) -> Duration {
        #[cfg(feature = "test-hooks")]
        if let Some(ms) = std::fs::read_to_string(self.dir.join("confirm-window-ms")).ok().and_then(|v| v.trim().parse().ok()) {
            // A test's own, shorter wait: the milliseconds in `<dir>/confirm-window-ms`.
            return Duration::from_millis(ms);
        }
        CONFIRM_WINDOW
    }

    /// How long two refusals of "not linked" must be apart before the link is dropped ([`UNLINK_INTERVAL`]).
    fn unlink_interval(&self) -> Duration {
        #[cfg(feature = "test-hooks")]
        if let Some(ms) = std::fs::read_to_string(self.dir.join("unlink-interval-ms")).ok().and_then(|v| v.trim().parse().ok()) {
            return Duration::from_millis(ms);
        }
        UNLINK_INTERVAL
    }

    /// Takes the link to `id` out of everything this device holds about it: the saved links, who may connect, what was learned and
    /// received. The same for a link taken off here and for one the other device unlinked. Files already here stay.
    fn remove_peer(&self, id: &str) -> Result<()> {
        {
            let mut sv = self.saved.lock().unwrap();
            let was_linked = sv.peers.iter().any(|p| p.id == id);
            sv.peers.retain(|p| p.id != id);
            let now = now_ms();
            sv.former.retain(|f| f.id != id && now.saturating_sub(f.t) < REMOVAL_KEEP_MS);
            if was_linked && id != self.me {
                sv.former.push(Former { id: id.to_string(), t: now });
            }
        }
        self.push_former();
        self.net.disallow(id);
        self.run.lock().unwrap().peers.remove(id);
        self.waiting.lock().unwrap().retain(|(p, _, _), _| p != id);
        self.waiting_cap.lock().unwrap().retain(|(p, _, _)| p != id);
        self.summary_peers.lock().unwrap().remove(id);
        for f in self.mirror_files(id, &[]) {
            let _ = std::fs::remove_file(f);
        }
        self.due.lock().unwrap().remove(id);
        self.heard_from.lock().unwrap().remove(id);
        self.reach_pending.lock().unwrap().remove(id);
        self.last_contact.lock().unwrap().remove(id);
        self.serving.lock().unwrap().remove(id);
        self.notice_out.lock().unwrap().remove(id);
        self.secrets.lock().unwrap().remove(id);
        self.received.lock().unwrap().remove(id);
        self.refused.lock().unwrap().remove(id);
        self.save()
    }

    /// Tells the transport which devices used to be linked and are not now (the kept ones, newer than [`REMOVAL_KEEP_MS`]).
    fn push_former(&self) {
        let now = now_ms();
        let ids: Vec<String> = self.saved.lock().unwrap().former.iter().filter(|f| now.saturating_sub(f.t) < REMOVAL_KEEP_MS).map(|f| f.id.clone()).collect();
        self.net.set_former(&ids);
    }

    /// The person unlinks `id` here: [`Inner::remove_peer`], then a signed [`Removal`] kept for the other linked devices
    /// ([`REMOVAL_KEEP_MS`]), which unlink it too when they next see this device's file list. A device that is not linked is only
    /// cleaned up, and nothing is offered.
    fn remove_device(&self, id: &str) -> Result<()> {
        let linked = self.saved.lock().unwrap().peers.iter().any(|p| p.id == id);
        if linked && id != self.me {
            let (key, _) = identity::load_or_create(&self.dir)?;
            let now = now_ms();
            let mut sv = self.saved.lock().unwrap();
            sv.removals.retain(|r| r.target != id && now.saturating_sub(r.t) < REMOVAL_KEEP_MS);
            sv.removals.push(sign_removal(&key, id, now));
        }
        self.remove_peer(id)
    }

    /// A linked device's file list carries unlinks: applies each that holds up, as a local unlink without a new Removal (so
    /// nothing echoes). It holds up when `by` is linked here, the signature is `by`'s, the target is linked here and is not this
    /// device, and `t` is after this device linked with the target (a link with no time saved counts as older).
    fn apply_removals(&self, list: &[Removal]) {
        for r in list {
            if r.target == self.me || r.by == self.me {
                continue;
            }
            let (by, target) = {
                let sv = self.saved.lock().unwrap();
                (sv.peers.iter().find(|p| p.id == r.by).cloned(), sv.peers.iter().find(|p| p.id == r.target).cloned())
            };
            let (Some(by), Some(target)) = (by, target) else { continue };
            if !removal_checks_out(r) {
                continue;
            }
            if r.t <= target.linked {
                // Said once for each, not on every round: the sender keeps offering it.
                if self.refused_removals.lock().unwrap().insert((r.target.clone(), r.by.clone(), r.t)) {
                    self.note(format!(
                        "Not unlinked {}: the request from {} is older than this link (check the clocks on both devices)",
                        target.name, by.name
                    ));
                }
                continue;
            }
            if self.remove_peer(&target.id).is_ok() {
                self.note(format!("{} unlinked {}", by.name, target.name));
            }
        }
    }

    /// Notes how a check-in with `peer` ended, and drops the link when the other device has refused it as "not linked" (403) in
    /// two rounds at least [`UNLINK_INTERVAL`] apart. `closed` is the close code of the other device's Gate, if that is what ended
    /// it, and `answered` that it answered. Only 403 ever counts: a 409 (its links were reset), a 503 (busy), a timeout or any other
    /// error is never an unlink, and a 409 or an answer forgets the 403 seen before. Nothing is sent and nothing is said: the other
    /// device does not list this one, and this one stops listing it. True when the link was dropped.
    fn check_in_ended(&self, peer: &str, closed: Option<u32>, answered: bool) -> bool {
        #[cfg(feature = "test-hooks")]
        if self.dir.join("no-unlink-on-403").exists() {
            // A device that acts as an older build, which does not know this rule.
            return false;
        }
        let drop_it = {
            let mut m = self.refused.lock().unwrap();
            if closed == Some(403) {
                let first = *m.entry(peer.to_string()).or_insert_with(Instant::now);
                first.elapsed() >= self.unlink_interval()
            } else {
                if answered || closed == Some(409) {
                    m.remove(peer);
                }
                false
            }
        };
        if !drop_it {
            return false;
        }
        // The name this device had saved for it, read before the entry goes.
        let name = self.peer_name(peer);
        if self.remove_peer(peer).is_err() {
            return false;
        }
        let line = format!("{name} unlinked this device");
        self.note(line.clone());
        say(&line);
        true
    }

    /// Removes the links made here by showing a code that the other device still has not confirmed [`CONFIRM_WINDOW`] after
    /// they were made: it never learned it was linked, so the entry here would stay for ever as a device that never answers.
    /// A confirmed link is never touched.
    fn drop_unconfirmed(&self) {
        let window = self.confirm_window().as_millis() as u64;
        let now = now_ms();
        let mut gone: Vec<Peer> = Vec::new();
        // Saturating: a link dated after now (the clock went back) has waited no time at all.
        self.saved.lock().unwrap().peers.retain(|p| {
            if !p.unconfirmed || now.saturating_sub(p.linked) < window {
                return true;
            }
            gone.push(p.clone());
            false
        });
        if gone.is_empty() {
            return;
        }
        for p in &gone {
            self.net.disallow(&p.id);
            self.run.lock().unwrap().peers.remove(&p.id);
            self.secrets.lock().unwrap().remove(&p.id);
            self.received.lock().unwrap().remove(&p.id);
            self.note(format!("{} did not finish linking with this device, so the link was removed. Link the two again to connect them.", p.name));
        }
        let _ = self.save();
    }

    /// The link as `peer` last set it, when it should replace the copy here (see [`link_replaces`]).
    fn adopt_link(&self, peer: &str, theirs: Link) {
        let changed = {
            let mut sv = self.saved.lock().unwrap();
            let Some(p) = sv.peers.iter_mut().find(|p| p.id == peer) else { return };
            let newer = match &p.link {
                None => true,
                Some(l) => link_replaces(l, &theirs, peer, self.me.as_str()),
            };
            if newer {
                p.link = Some(theirs);
            }
            newer
        };
        if changed {
            let _ = self.save();
        }
    }

    /// Asks `peer` for the secrets it holds for this device.
    async fn fetch_secrets(&self, peer: &str) -> Result<BTreeMap<String, String>> {
        let (bytes, via) = self.net.ask(peer, Ask::Secrets, &AtomicU32::new(0)).await?;
        self.contact(peer,Some(via));
        serde_json::from_slice(&bytes).context("the keys from the device are not valid")
    }

    /// The hash of this device's entry points ([`entries::version`]).
    fn entries_version(&self) -> String {
        entries::version(&self.entries.lock().unwrap())
    }

    /// Tells the network the entry points it is to have: this device's list (without removals) and the test block's.
    fn push_entries(&self) {
        let mut points: Vec<entries::EntryPoint> = self.entries.lock().unwrap().iter().filter(|r| !r.removed).map(|r| r.point()).collect();
        points.extend(self.extra_entries.iter().cloned());
        self.net.set_entry_points(points);
    }

    /// Tells the linked devices (a notice with the new `entries_v`, coalesced with others to the same device) that this device's
    /// list changed.
    fn entries_changed(&self) {
        self.notice_dirty.lock().unwrap().insert(ENTRIES_NOTICE.to_string());
        self.notice_wake.notify_one();
    }

    /// Changes the list under its lock, saves it (a temporary file, then a rename) and tells the network. What `f` returns, or its
    /// refusal (then nothing is changed or saved).
    fn change_entries<R>(&self, f: impl FnOnce(&mut Vec<entries::Record>) -> Result<R>) -> Result<R> {
        let out = {
            let mut list = self.entries.lock().unwrap();
            let mut next = list.clone();
            let out = f(&mut next)?;
            let next = entries::tidied(next, now_ms());
            if next != *list {
                entries::save(&self.dir, &next)?;
                *list = next;
                self.entries_changed();
            }
            out
        };
        self.push_entries();
        self.wake.notify_one();
        Ok(out)
    }

    /// Asks `peer` for its entry points.
    async fn fetch_entries(&self, peer: &str) -> Result<Vec<entries::Record>> {
        let (bytes, via) = self.net.ask(peer, Ask::Entries, &AtomicU32::new(0)).await?;
        self.contact(peer,Some(via));
        self.asked_entries.fetch_add(1, Ordering::Relaxed);
        let list: Vec<entries::Record> = serde_json::from_slice(&bytes).context("the entry points from the device are not valid")?;
        Ok(list.into_iter().filter(|r| entries::id_ok(&r.id)).collect())
    }

    /// Takes what another device's list adds to this one's: per entry the newer change, a removal over an older entry. Saved, and
    /// the network told, when it changed anything. `v` is the hash the device said, noted so the same list is not asked for again.
    fn take_entries(&self, peer: &str, name: &str, theirs: Vec<entries::Record>, v: String) {
        let changed = {
            let mut list = self.entries.lock().unwrap();
            let next = entries::merge(&list, &theirs, now_ms());
            if next == *list {
                false
            } else if let Err(e) = entries::save(&self.dir, &next) {
                drop(list);
                self.note(format!("Entry points from {name}: could not save them: {e:#}"));
                return;
            } else {
                *list = next;
                true
            }
        };
        if changed {
            self.entries_changed();
        }
        self.entries_seen.lock().unwrap().insert(peer.to_string(), v);
        if changed {
            self.push_entries();
            self.note(format!("Entry points updated from {name}"));
        }
    }

    /// Free bytes now on the volume holding `path` (or its nearest existing parent): the figure shown on screen.
    fn free_bytes(path: &Path) -> Option<u64> {
        Self::volume_free(&Self::existing(path)?, false)
    }

    /// What a transfer may count on before the reserve: [`Inner::free_bytes`] everywhere except iPhone, where it also counts half
    /// of the space iOS can purge. Every space check uses this, so the reserve is the only margin.
    fn allowed_bytes(path: &Path) -> Option<u64> {
        Self::volume_free(&Self::existing(path)?, true)
    }

    fn existing(path: &Path) -> Option<PathBuf> {
        let mut p = path.to_path_buf();
        while !p.exists() {
            if !p.pop() {
                return None;
            }
        }
        Some(p)
    }

    /// Free bytes on the volume holding the existing path `p` (fs4, statvfs on unix); `allowance` makes no difference here.
    #[cfg(not(target_os = "ios"))]
    fn volume_free(p: &Path, _allowance: bool) -> Option<u64> {
        fs4::available_space(p).ok()
    }

    /// iPhone: the app's `cache_free_now_bytes_on_disk` (statvfs, same binary) for the figure shown, and its
    /// `cache_free_bytes_on_disk` (free now plus half of what iOS can purge) for the checks.
    #[cfg(target_os = "ios")]
    fn volume_free(p: &Path, allowance: bool) -> Option<u64> {
        use std::os::unix::ffi::OsStrExt;
        extern "C" {
            fn cache_free_bytes_on_disk(path: *const std::ffi::c_char) -> i64;
            fn cache_free_now_bytes_on_disk(path: *const std::ffi::c_char) -> i64;
        }
        let c = std::ffi::CString::new(p.as_os_str().as_bytes()).ok()?;
        // SAFETY: `c` is a valid NUL-terminated path; the helpers only read it.
        let n = unsafe { if allowance { cache_free_bytes_on_disk(c.as_ptr()) } else { cache_free_now_bytes_on_disk(c.as_ptr()) } };
        u64::try_from(n).ok()
    }

    /// Look for file work in both directions using the indexes exchanged in this round.
    fn pending_round_shares(&self, scope: &Scope, shares: &[Share], peer: &str, remote: &RemoteIndex) -> std::collections::BTreeSet<String> {
        shares.iter().filter(|sh| {
            if !self.shares_with(&sh.id, peer) {
                return false;
            }
            if remote.held_shares.contains(&sh.id) || remote.fetching.as_ref().is_some_and(|f| f.share == sh.id) {
                return true;
            }
            let peer_index = remote.shares.iter().find(|rs| rs.id == sh.id)
                .map(|rs| scope.narrow(&rs.index)).unwrap_or_default();
            let ours = scope.narrow(&self.load_index(&sh.id));
            let inputs = self.view_inputs(&sh.id);
            let mut offered = ours.clone();
            offered.files.retain(|path, entry| inputs.admits(path, entry));
            let incoming = self.remote_view(&sh.id, &peer_index);
            let needs_file_work = |action| !matches!(action, Action::Adopt { .. });
            index::merge(&ours, &incoming).into_iter().any(needs_file_work)
                || index::merge(&peer_index, &offered).into_iter().any(needs_file_work)
        }).map(|sh| sh.id.clone()).collect()
    }

    async fn rescan_circle_items(self: &Arc<Self>) -> Result<()> {
        if !self.group_inventory_ready.load(Ordering::Acquire) || self.stop.load(Ordering::Relaxed) {
            return Ok(());
        }
        let active = if self.group_only {
            BTreeSet::new()
        } else {
            self.saved.lock().unwrap().shares.iter()
                .filter_map(|share| circles::Folder::from_share(&share.id)).collect()
        };
        let inner = self.clone();
        tokio::task::spawn_blocking(move || {
            if inner.group_exchange {
                let _update = inner.linked_offer_updates.lock().unwrap();
                inner.circles.recover_root_installs();
                inner.circles.migrate_root_installs(&inner.group_space);
            }
            let result = inner.circles.rescan(&active, &inner.exclude, &inner.stop, |folder| inner.load_index(folder.name()));
            for note in inner.circles.take_root_notes() { inner.note(note); }
            result
        }).await?
    }

    /// Scan the requested shares, exchange metadata, then apply file work. Publish the contact result before file transfers.
    #[cfg_attr(feature="diagnostics", tracing::instrument(target="cache::diagnostics", name="sync_round", skip_all, fields(operationCode=17u64, engineGeneration=self.diagnostic_generation,objectKindCode=1u64,objectGeneration=self.diagnostic_generation)))]
    async fn round_with(self: &Arc<Self>, scope: &Scope, requested: Option<Arc<sync_request::RoundReport>>, from_loop: bool) {
        use sync_request::{Blocked, Contact};
        if self.group_only { return; }
        #[cfg(all(feature = "test-hooks", debug_assertions))]
        self.trace_round_phase(test_round_trace::Phase::Queued, scope.counts());
        let _one = self.round.lock().await;
        #[cfg(all(feature = "test-hooks", debug_assertions))]
        self.trace_round_phase(test_round_trace::Phase::Acquired, scope.counts());
        let active = sync_request::Active::start(&self.round_reports, scope, requested, from_loop);
        let report = &active.report;
        if self.stop.load(Ordering::Relaxed) {
            report.blocked(Blocked::Stopping);
            return;
        }
        if !self.store_ready.load(Ordering::SeqCst) {
            // The file store is being moved to its new format; nothing is scanned or fetched until it is done.
            #[cfg(feature="diagnostics")]
            tracing::info!(target:"cache::diagnostics",operationCode=17u64,phaseCode=6u64,outcomeCode=6u64,reasonCode=94u64);
            report.blocked(Blocked::StoreConverting);
            return;
        }
        let all = self.saved.lock().unwrap().shares.clone();
        self.recover_linked_deletes();
        if self.group_exchange {
            self.finish_group_root_writes().await;
        }
        if !self.recovered.swap(true, Ordering::Relaxed) {
            for sh in &all {
                self.recover(sh).await;
            }
        }
        let shares: Vec<Share> = all.into_iter().filter(|s| scope.has_share(&s.id)).collect();
        let mut scan_pending = std::collections::BTreeSet::new();
        for sh in &shares {
            match self.rescan(sh).await {
                Ok(true) => {}
                Ok(false) => { scan_pending.insert(sh.id.clone()); }
                Err(e) => {
                    self.note(format!("{}: {e}", sh.name));
                    scan_pending.insert(sh.id.clone());
                }
            }
        }
        if scope.whole() {
            if let Err(e) = self.rescan_circle_items().await {
                self.note(format!("Could not rescan circle items: {e:#}"));
            }
        }
        report.scanned(scan_pending);
        if self.stop.load(Ordering::Relaxed) {
            report.blocked(Blocked::Stopping);
            return;
        }
        if !self.network.load(Ordering::Relaxed) {
            self.run.lock().unwrap().paused = Some("Sync is paused: no network it may use".into());
            #[cfg(feature="diagnostics")]
            tracing::info!(target:"cache::diagnostics",operationCode=17u64,phaseCode=6u64,outcomeCode=6u64,reasonCode=95u64);
            report.blocked(Blocked::NoNetwork);
            return;
        }
        self.drop_unconfirmed();
        // Also lets a former device that is past its 30 days go.
        self.push_former();
        let candidates: Vec<Peer> = self.saved.lock().unwrap().peers.iter().filter(|p| scope.has_peer(&p.id)).cloned().collect();
        report.start(&candidates);
        // The reader of a Reticulum code starts the first round after saving the verified reply. Its authenticated request
        // confirms our waiting link in answer/answer_delta; starting this direction earlier races that save and stalls here.
        let peers: Vec<Peer> = candidates.into_iter().filter(|p| {
            let eligible = !p.unconfirmed || p.rns.is_none();
            if !eligible {
                report.contact(&p.id, Contact::Skipped, Default::default());
            }
            eligible
        }).collect();
        {
            // Every device this round covers has been asked as of now (the safety round counts from it).
            let (mut lc, now) = (self.last_contact.lock().unwrap(), Instant::now());
            for p in &peers {
                lc.insert(p.id.clone(), now);
            }
        }
        // First every reachable peer's index, so each file can be fetched from every peer that has it.
        let mut asked = false;
        for p in &peers {
            if !self.may_use_network() {
                if !asked {
                    report.blocked(if self.stop.load(Ordering::Relaxed) { Blocked::Stopping } else { Blocked::NoNetwork });
                    return;
                }
                break;
            }
            if !self.saved.lock().unwrap().peers.iter().any(|x| x.id == p.id) {
                // Unlinked meanwhile (a linked device's unlink of it, in this round).
                report.contact(&p.id, Contact::Skipped, Default::default());
                continue;
            }
            let closed = AtomicU32::new(0);
            asked = true;
            let Some(MetadataResult { ticket, response: res, contact_failed }) = self.fetch_current_metadata(&p.id, &closed).await else {
                report.contact(&p.id, Contact::Skipped, Default::default());
                continue;
            };
            // Whether the other device has unlinked this one (see check_in_ended): then there is nothing more to do with it.
            let code = Some(closed.load(Ordering::Relaxed)).filter(|c| *c != 0);
            if self.check_in_ended(&p.id, code, res.is_ok()) {
                report.contact(&p.id, Contact::Skipped, Default::default());
                continue;
            }
            let mut asks = None;
            let mut learned = None;
            let mut needs_check=false;
            let mut unreachable = false;
            // The device unlinked others and says so (signed): this one unlinks them too.
            if let Some(list) = res.as_ref().ok().map(|(idx, _)| idx.removed.clone()).filter(|l| !l.is_empty()) {
                self.apply_removals(&list);
            }
            // A file list from a device linked before Reticulum (or from build 54) tells where to reach it.
            if let Some(r) = res.as_ref().ok().and_then(|(idx, _)| idx.rns.clone()) {
                if p.rns.as_ref().map(|x| x.dest.as_str()) != Some(r.dest.as_str()) {
                    self.learn_rns(&p.id, &r);
                }
            }
            // A file list that carries the device's own copy of the link shows it holds the link too. (That it answered is not
            // enough: a device still waiting for the answer to a code already lets this one in.)
            if p.unconfirmed && res.as_ref().map(|(idx, _)| idx.link.is_some()).unwrap_or(false) {
                self.confirm_peer(&p.id);
            }
            {
                let mut run = self.run.lock().unwrap();
                if !Self::ticket_current(&run, &ticket) {
                    report.contact(&p.id, Contact::Skipped, Default::default());
                    continue;
                }
                let active_file = run.transfer.as_ref().is_some_and(|t| t.provider_ids.contains(&p.id));
                let st = run.peers.entry(p.id.clone()).or_default();
                match res {
                    Ok((idx, via)) => {
                        // Health was stamped at authenticated receipt, before parsing/storage. Do not
                        // replace a newer inbound contact with this older metadata completion.
                        learned = Some((idx.name.clone(), via.clone()));
                        st.error = None;
                        asks = Some((idx.link.clone(), idx.secrets.clone(), idx.entries_v.clone()));
                        st.index = Some(idx);
                        st.index_received_at = Some(now_ms());
                    }
                    Err(e) => {
                        // Work failure does not undo transport-authenticated contact.
                        st.error = Some(format!("{e:#}"));
                        needs_check = Self::same_contact(st, &ticket);
                        unreachable = contact_failed && needs_check && !active_file &&
                            !Self::contact_is_fresh(st, tokio::time::Instant::now());
                    }
                }
            }
            if needs_check {self.recheck_failed_peer(&p.id,&ticket);}
            if let Some((name, via)) = learned {
                // Saved with the time and the name the device gave itself, so "last seen" survives a restart and a rename shows.
                let changed = {
                    let mut sv = self.saved.lock().unwrap();
                    sv.peers.iter_mut().find(|x| x.id == p.id).map(|sp| sp.seen(now_ms(), &via) | sp.adopt_name(&name)).unwrap_or(false)
                };
                if changed {
                    let _ = self.save();
                }
            }
            let Some((link, secrets, entries_v)) = asks else {
                report.contact(&p.id, if unreachable { Contact::Unreachable } else { Contact::Failed }, Default::default());
                continue;
            };
            if let Some(l) = link {
                self.adopt_link(&p.id, l);
            }
            let mut metadata_failed = false;
            if let Some(d) = secrets {
                let have = self.received.lock().unwrap().get(&p.id).map(|(x, _)| x.clone());
                if have.as_deref() != Some(d.as_str()) {
                    match self.current_metadata_step(&ticket,self.fetch_secrets(&p.id)).await {
                        None => {
                            report.contact(&p.id, Contact::Skipped, Default::default());
                            continue;
                        }
                        Some(Ok(m)) => {
                            self.received.lock().unwrap().insert(p.id.clone(), (secrets_digest(&m), Some(m)));
                        }
                        Some(Err(e)) => {
                            self.note(format!("Keys from {}: {e:#}", p.name));
                            report.contact(&p.id, Contact::Failed, Default::default());
                            metadata_failed = true;
                        }
                    }
                }
            }
            // A device that says its entry points are not the same as these (an older one says nothing and is not asked).
            if let Some(v) = entries_v {
                if v != self.entries_version() && self.entries_seen.lock().unwrap().get(&p.id) != Some(&v) {
                    match self.current_metadata_step(&ticket,self.fetch_entries(&p.id)).await {
                        None => {
                            report.contact(&p.id, Contact::Skipped, Default::default());
                            continue;
                        }
                        Some(Ok(list)) => self.take_entries(&p.id, &p.name, list, v),
                        Some(Err(e)) => {
                            self.note(format!("Entry points from {}: {e:#}", p.name));
                            report.contact(&p.id, Contact::Failed, Default::default());
                            continue;
                        }
                    }
                }
            }
            let index = {
                let run = self.run.lock().unwrap();
                if Self::ticket_current(&run, &ticket) {
                    run.peers.get(&p.id).and_then(|p| p.index.clone())
                } else {
                    None
                }
            };
            if metadata_failed {
                continue;
            } else if let Some(index) = index {
                report.contact(&p.id, Contact::Answered, self.pending_round_shares(scope, &shares, &p.id, &index));
            } else {
                report.contact(&p.id, Contact::Skipped, Default::default());
            }
        }
        report.finish();
        let mut paused = None;
        for p in &peers {
            let Some(remote) = self.run.lock().unwrap().peers.get(&p.id).filter(|s| s.error.is_none()).and_then(|s| s.index.clone()) else {
                continue;
            };
            for rs in &remote.shares {
                let Some(sh) = shares.iter().find(|s| s.id == rs.id) else { continue };
                if !self.shares_with(&sh.id, &p.id) {
                    continue;
                }
                match self.apply(sh, &scope.narrow(&rs.index), &p.id).await {
                    Ok(()) => {}
                    Err(e) => {
                        let msg = format!("{e:#}");
                        if msg.starts_with("Paused:") || msg.contains("paused, no network") {
                            paused = Some(msg);
                        } else {
                            self.note(format!("{} from {}: {msg}", sh.name, p.name));
                        }
                    }
                }
            }
        }
        #[cfg(feature="diagnostics")]
        tracing::info!(target:"cache::diagnostics",operationCode=17u64,phaseCode=6u64,outcomeCode=9u64,reasonCode=0u64);
        let mut run = self.run.lock().unwrap();
        run.paused = if self.network.load(Ordering::Relaxed) { paused } else { Some("Sync is paused: no network it may use".into()) };
        if scope.counts() {
            run.rounds += 1;
            run.last_round = Some(now_ms());
        }
        #[cfg(all(feature = "test-hooks", debug_assertions))]
        {
            let rounds = run.rounds;
            drop(run);
            if let Some(target) = self.test_round_trace.get() { target.completed(scope.counts(), rounds); }
        }
    }

    async fn fetch_index(&self, peer: &str, closed: &AtomicU32) -> Result<(RemoteIndex, String)> {
        let (bytes, via) = self.net.ask(peer, Ask::Index, closed).await?;
        self.contact(peer,Some(via.clone()));
        self.asked_full.fetch_add(1, Ordering::Relaxed);
        let index:RemoteIndex=serde_json::from_slice(&bytes).context("the file list from the device is not valid")?;
        Ok((index,via))
    }

    /// Who has `hash` (by their last index), us excluded, among the devices `share` is kept with.
    fn providers(&self, share: &str, hash: &str) -> Vec<String> {
        let found: Vec<String> = {
            let run = self.run.lock().unwrap();
            run.peers
                .iter()
                .filter(|(_, s)| s.error.is_none())
                .filter(|(_, s)| s.index.as_ref().map(|i| i.shares.iter().any(|sh| sh.index.files.values().any(|e| !e.deleted && e.hash == hash))).unwrap_or(false))
                .map(|(id, _)| id.clone())
                .collect()
        };
        found.into_iter().filter(|id| self.shares_with(share, id)).collect()
    }

    /// A signature of `peer`'s list of files as it bears on `hash`: each folder's epoch and counter (they move with every change
    /// there), the view fingerprint it gave, and what it lists under that hash (so a list without counters still shows a change).
    /// Equal signatures mean the device has not changed anything about this file since.
    fn peer_sig(&self, peer: &str, hash: &str) -> String {
        let run = self.run.lock().unwrap();
        let mut h = blake3::Hasher::new();
        if let Some(i) = run.peers.get(peer).and_then(|s| s.index.as_ref()) {
            let mut shares: Vec<&RemoteShare> = i.shares.iter().collect();
            shares.sort_by(|a, b| a.id.cmp(&b.id));
            for s in shares {
                h.update(s.id.as_bytes());
                h.update(s.index.epoch.as_bytes());
                h.update(&s.index.counter.to_le_bytes());
                h.update(s.fp.as_deref().unwrap_or("").as_bytes());
                for (p, e) in s.index.files.iter().filter(|(_, e)| e.hash == hash) {
                    h.update(p.as_bytes());
                    h.update(&e.ver.at.to_le_bytes());
                    h.update(&[e.deleted as u8]);
                }
            }
        }
        h.finalize().to_hex().to_string()
    }

    /// `peer` said it cannot supply `hash` (a file of `share`). Remembered, and logged once per device and file: the folder's name,
    /// a short hash prefix, the device and why.
    fn note_not_found(&self, share: &str, peer: &str, hash: &str) {
        self.not_found_taken.fetch_add(1, Ordering::Relaxed);
        let sig = self.peer_sig(peer, hash);
        let first = self.missing.lock().unwrap().note(peer, hash, sig, Instant::now());
        if first {
            say(&format!(
                "fetch from {} skipped: {share} file {}: the other device's copy can't be read; not asking it again until its list of files changes",
                self.peer_name(peer),
                &hash[..hash.len().min(8)]
            ));
        }
    }

    /// Whether `peer` may be asked for `hash` now ([`missing`]).
    fn may_ask(&self, peer: &str, hash: &str) -> bool {
        if self.missing.lock().unwrap().is_empty() {
            return true;
        }
        let sig = self.peer_sig(peer, hash);
        self.missing.lock().unwrap().may_ask(peer, hash, &sig, Instant::now())
    }

    /// A window of `hash` was answered "missing" to another device: this device's store could not give it. If one of our folders
    /// lists it, the source is looked at once more. Still unreadable after that, the file is left out of the list this device gives
    /// out (so the others stop asking), and it comes back when it can be read; if the source only moved (the file lives on at a path
    /// the folder lists, with the same content) the store is pointed at it again and nothing is dropped.
    async fn check_unreadable(self: &Arc<Self>, hash: &str) {
        let Ok(h) = hash.parse::<Hash>() else { return };
        let shares = self.saved.lock().unwrap().shares.clone();
        let mut listed: Vec<(Share, String)> = Vec::new();
        for sh in &shares {
            for (p, _) in self.load_index(&sh.id).files.iter().filter(|(_, e)| !e.deleted && e.hash == hash) {
                listed.push((sh.clone(), p.clone()));
            }
        }
        // Not listed here: a file this device never offered (or is still fetching), nothing to leave out.
        if listed.is_empty() {
            return;
        }
        if self.store.readable(h).await {
            return;
        }
        for (sh, p) in &listed {
            let Some(full) = safe_join_with(&sh.path, p, self.hidden_ok(&sh.id)) else { continue };
            if let Ok(added) = self.store.add_path_ref_held(&full).await {
                if added.hash() == h && self.store.readable(h).await {
                    return;
                }
            }
        }
        let hidden = {
            let _update = self.linked_offer_updates.lock().unwrap();
            let mut offers = self.linked_offers.lock().unwrap();
            let hidden = self.unreadable.lock().unwrap().insert(hash.to_string());
            if hidden {
                for share in offers.values_mut() {
                    share.files.remove(hash);
                }
            }
            hidden
        };
        if hidden {
            for (sh, _) in &listed {
                self.notice_dirty.lock().unwrap().insert(sh.id.clone());
            }
            self.notice_wake.notify_one();
            let (sh, _) = &listed[0];
            say(&format!("{}: a file ({}) can't be read here any more, so it is no longer offered to other devices", sh.name, &hash[..hash.len().min(8)]));
        }
    }

    /// Takes back into the list the files that can be read again (and forgets the ones no folder lists any more). True when
    /// anything came back.
    async fn recheck_unreadable(&self) -> bool {
        let hashes: Vec<String> = self.unreadable.lock().unwrap().iter().cloned().collect();
        if hashes.is_empty() {
            return false;
        }
        let shares = self.saved.lock().unwrap().shares.clone();
        let mut listed: HashSet<String> = HashSet::new();
        for sh in &shares {
            listed.extend(self.load_index(&sh.id).files.values().filter(|e| !e.deleted).map(|e| e.hash.clone()));
        }
        let mut back = Vec::new();
        for hash in hashes {
            let ok = match hash.parse::<Hash>() {
                Ok(h) => !listed.contains(&hash) || self.store.readable(h).await,
                Err(_) => true,
            };
            if ok {
                back.push(hash);
            }
        }
        if back.is_empty() {
            return false;
        }
        let _update = self.linked_offer_updates.lock().unwrap();
        {
            let mut unreadable = self.unreadable.lock().unwrap();
            for hash in back {
                unreadable.remove(&hash);
            }
        }
        let shares = self.saved.lock().unwrap().shares.clone();
        for sh in &shares {
            self.refresh_linked_offers(&sh.id);
            self.notice_dirty.lock().unwrap().insert(sh.id.clone());
        }
        self.notice_wake.notify_one();
        true
    }

    /// Takes from `from` what is newer there. A file that cannot be fetched or deleted is noted and the rest goes on, so one
    /// bad file does not hold up its share; only losing the network stops it. A file with no room for it is passed over and
    /// comes back as the error at the end, so the status still says sync is paused.
    async fn apply(self: &Arc<Self>, sh: &Share, remote: &Index, from: &str) -> Result<()> {
        let remote = &self.remote_view(&sh.id, remote);
        let mut actions = self.merge_from(&sh.id, remote, from);
        // Deletes come after what is fetched: a rename here is a delete of the old path and a fetch of the new one, and the store
        // may read that content from the old path, so it must still be there when the new one is written (the store is pointed
        // at the new path once the old one goes, below). What says the rest has come comes after the rest ([`Config::last`]),
        // deletes included. The sort keeps the order otherwise.
        let last: &[String] = self.last.get(&sh.id).map(|v| v.as_slice()).unwrap_or(&[]);
        actions.sort_by_key(|a| match a {
            Action::Fetch { path, .. } if excluded(last, path) => 2,
            Action::Delete { .. } => 1,
            _ => 0,
        });
        // Something did not come or go in this call (it failed, or was put off): what says the rest has come must wait too.
        let mut held = false;
        // A fetch failed, stalled or was put off in this call: the share's deletes wait for a later round (R1). A delete can
        // depend on a file that comes with it, such as a notebook's `_deleted/<id>.json` with the removal of the entry's file:
        // taken alone, the notebook writes the file back. Not for a file with no room for it: a delete may be what makes room.
        let mut deletes_wait = false;
        let mut no_room: Option<anyhow::Error> = None;
        let fetch_paths: HashSet<String> = actions.iter().filter_map(|a| if let Action::Fetch { path, .. } = a { Some(path.clone()) } else { None }).collect();
        for a in actions {
            if self.stop.load(Ordering::Relaxed) {
                break;
            }
            match a {
                Action::Adopt { path, entry } => {
                    let mut idx = self.load_index(&sh.id);
                    let seen = self.load_seen(&sh.id);
                    idx.files.insert(path, entry);
                    self.store_index(sh, &idx, &seen)?;
                }
                Action::Keep { path } => {
                    let mut idx = self.load_index(&sh.id);
                    let seen = self.load_seen(&sh.id);
                    if let (Some(l), Some(r)) = (idx.files.get(&path).cloned(), remote.files.get(&path)) {
                        // A version newer than the delete that still names our edit: the peer will fetch it back.
                        let mut keep = l.next(&self.me, now_ms().max(r.ver.at + 1), l.hash.clone(), l.size, false);
                        keep.hist.push(r.ver.clone());
                        idx.files.insert(path.clone(), keep);
                        self.store_index(sh, &idx, &seen)?;
                        self.note_file(&sh.id, format!("{}: kept {path}, changed here after {} deleted it", sh.name, self.peer_name(from)));
                    }
                }
                Action::Delete { path, entry } => {
                    if deletes_wait {
                        continue;
                    }
                    let Some(full) = safe_join_with(&sh.path, &path, self.hidden_ok(&sh.id)) else { continue };
                    let done: Result<()> = async {
                        let mut idx = self.load_index(&sh.id);
                        let mut seen = self.load_seen(&sh.id);
                        let mut held_delete = None;
                        // Only what is still exactly the version the peer deleted (a newer local change shows up as a newer version).
                        if let Ok(m) = std::fs::metadata(&full) {
                            if seen.get(&path) != Some(&(m.len(), mtime_ms(&m))) {
                                return Ok(());
                            }
                            if self.with_share_write(sh, || {
                                let _update = self.linked_offer_updates.lock().unwrap();
                                if self.hold_linked_deletes() {
                                    held_delete = Some(self.hold_linked_delete(sh, &path, &entry, &idx)?);
                                } else {
                                    std::fs::remove_file(&full).with_context(|| format!("could not delete {path}"))?;
                                }
                                prune_empty(&sh.path, &full, self.skip(&sh.id));
                                Ok(())
                            })?.is_none() {
                                return Ok(());
                            }
                        }
                        let _ = self.change_file_tag(sh, &path, None).await;
                        seen.remove(&path);
                        let gone = idx.files.get(&path).filter(|e| !e.deleted).map(|e| e.hash.clone());
                        idx.files.insert(path.clone(), entry);
                        self.store_index(sh, &idx, &seen)?;
                        self.unmark_writing(sh, &path)?;
                        if let Some(held) = held_delete {
                            self.announce_held_delete(&held)?;
                        } else {
                            self.note_file(&sh.id, format!("{}: {} deleted {path}", sh.name, self.peer_name(from)));
                        }
                        // The content that was here may live on at another path (a rename): the store reads it from there now.
                        if let Some(h) = gone {
                            self.repoint(&h, None).await;
                        }
                        Ok(())
                    }
                    .await;
                    if let Err(e) = done {
                        held = true;
                        self.note(format!("{} from {}: {e:#}", sh.name, self.peer_name(from)));
                    }
                }
                Action::Fetch { path, entry, conflict } => {
                    // Not while anything before it is missing: it stays for a later round.
                    if held && excluded(last, &path) {
                        continue;
                    }
                    let size = entry.size;
                    let key = (sh.id.clone(), path.clone());
                    let wkey = (from.to_string(), sh.id.clone(), path.clone());
                    match self.fetch(sh, &path, entry, conflict, from).await {
                        Ok(true) => {
                            self.waiting.lock().unwrap().remove(&wkey);
                            self.waiting_cap.lock().unwrap().remove(&wkey);
                            self.end_backoff(from);
                            if self.held_from.lock().unwrap().get_mut(from).is_some_and(|s| s.remove(&key)) {
                                say(&format!("fetch from {} resumed and finished ({} MB)", self.peer_name(from), size / 1_048_576));
                            }
                        }
                        Ok(false) => {
                            held = true;
                            self.waiting.lock().unwrap().remove(&wkey);
                            self.waiting_cap.lock().unwrap().remove(&wkey);
                            deletes_wait = true;
                            if let Some(s) = self.held_from.lock().unwrap().get_mut(from) {
                                s.remove(&key);
                            }
                        }
                        // Every device that lists it said it cannot supply it and none has changed its list since: still wanted, not
                        // asked, not an error (the first answer was logged).
                        Err(e) if is_unavailable(&e) => {
                            held = true;
                            deletes_wait = true;
                            self.held_from.lock().unwrap().entry(from.to_string()).or_default().insert(key);
                        }
                        // The link's class holds it back: listed as waiting, still wanted (held like a file not yet fetched, so
                        // the next round asks again), and not an error.
                        Err(e) if is_waiting(&e) => {
                            held = true;
                            self.note_slow_cancel(from);
                            self.held_from.lock().unwrap().entry(from.to_string()).or_default().insert(key);
                            if is_waiting_cap(&e) {
                                self.waiting_cap.lock().unwrap().insert(wkey.clone());
                            } else {
                                self.waiting_cap.lock().unwrap().remove(&wkey);
                            }
                            self.waiting.lock().unwrap().insert(wkey, size);
                        }
                        Err(e) => {
                            held = true;
                            self.held_from.lock().unwrap().entry(from.to_string()).or_default().insert(key);
                            let msg = format!("{e:#}");
                            if !msg.starts_with("Paused:") {
                                deletes_wait = true;
                            }
                            // With no network it may use nothing else can come either: the round says sync is paused.
                            if !self.may_use_network() || msg.starts_with("Paused: no network") || msg.contains("paused, no network") {
                                return Err(e);
                            }
                            if msg.starts_with("Paused:") {
                                // No room for this one; a smaller file after it may still fit.
                                if no_room.is_none() {
                                    no_room = Some(e);
                                }
                            } else {
                                self.note(format!("{} from {}: {msg}", sh.name, self.peer_name(from)));
                            }
                        }
                    }
                }
            }
        }
        if !self.stop.load(Ordering::Relaxed) {
            // What this device no longer wants from `from` (gone or replaced there) is not held.
            if let Some(s) = self.held_from.lock().unwrap().get_mut(from) {
                s.retain(|(id, p)| *id != sh.id || fetch_paths.contains(p));
            }
            self.waiting.lock().unwrap().retain(|(f, id, p), _| p.is_empty() || f != from || *id != sh.id || fetch_paths.contains(p));
            self.waiting_cap.lock().unwrap().retain(|(f, id, p)| f != from || *id != sh.id || fetch_paths.contains(p));
        }
        match no_room {
            Some(e) => Err(e),
            None => Ok(()),
        }
    }

    fn hold_linked_deletes(&self) -> bool {
        #[cfg(feature = "test-hooks")]
        if self.dir.join("test-hard-linked-deletes").exists() { return false; }
        true
    }

    fn hold_linked_delete(&self, sh: &Share, path: &str, delete: &Entry, index: &Index) -> Result<circles::AppliedDeletion> {
        let folder = circles::Folder::from_share(&sh.id).unwrap_or(circles::Folder::Indexes);
        let previous = index.files.get(path).filter(|file| !file.deleted).context("linked file version is unavailable")?;
        let actor = circles::DeleteActor { member: self.peer_name(&delete.ver.by), group: sh.name.clone() };
        let file = circles::ManifestFile { folder, path: path.to_owned(), entry: previous.clone() };
        let shares = self.canonical_shares();
        let root = shares.get(&sh.id).context("linked share root is unavailable")?;
        self.circles.hold_linked_file((&sh.id, root), file, delete, actor, &shares, self.quiet.contains(&sh.id))
    }

    /// Resume after a hold moved the file but the linked index and activity still need the original operation.
    fn recover_linked_deletes(&self) {
        for held in self.circles.recovered_deletions_to_announce(false) {
            let result = (|| -> Result<()> {
                if let Some((share, root, path, delete)) = held.linked_target() {
                    let current = self.saved.lock().unwrap().shares.iter().find(|s| s.id == share).cloned();
                    if let Some(current) = current {
                        self.with_share_write(&current, || {
                            let update = self.linked_offer_updates.lock().unwrap();
                            let attached = self.canonical_shares().get(share).is_some_and(|path| path == root);
                            if attached && safe_join_with(root, path, self.hidden_ok(share)).is_some_and(|full| !full.exists()) {
                                let mut index = self.load_index(share);
                                if index.files.get(path).is_some_and(|old| old.ver < delete.ver) {
                                    let mut seen = self.load_seen(share);
                                    seen.remove(path);
                                    index.files.insert(path.to_owned(), delete.clone());
                                    self.store_index_locked(&update, share, &index, &seen)?;
                                }
                            }
                            Ok(())
                        })?;
                    }
                }
                self.announce_held_delete(&held)
            })();
            if let Err(error) = result {
                self.note(format!("Could not finish a linked deletion: {error:#}"));
            }
        }
    }

    /// Makes sure the store holds `entry`'s content (fetched from the devices that have it), to be written at `full` (`path` in
    /// `sh`): the room needed is checked where the store is and where `full` is.
    async fn ensure_blob(self: &Arc<Self>, sh: &Share, path: &str, full: &Path, entry: &Entry) -> Result<Hash> {
        #[cfg(feature="diagnostics")]
        let diagnostic_parent=tracing::Span::current();
        let hash: Hash = entry.hash.parse().map_err(|_| anyhow!("bad hash for {path}"))?;
        let have = self.store.is_complete(hash).await;
        if !have {
            if !self.may_use_network() {
                bail!("Paused: no network it may use");
            }
            let reserve = self.reserve.load(Ordering::Relaxed);
            let need = entry.size;
            // The store takes it first; where the shared folder is on another file system (a phone's internal and shared
            // storage) the copy into place needs the room there too.
            for at in [self.dir.as_path(), full] {
                if let Some(free) = Self::allowed_bytes(at) {
                    if free < need.saturating_add(reserve) {
                        bail!(
                            "Paused: {} needs {}, {} is free and {} is kept free",
                            path,
                            human(need),
                            human(Self::free_bytes(at).unwrap_or(free)),
                            human(reserve)
                        );
                    }
                }
            }
            let providers = self.providers(&sh.id, &entry.hash);
            if providers.is_empty() {
                bail!("no linked device has {path} right now");
            }
            self.wanted.lock().unwrap().insert(hash);
            // A device that said it cannot supply this file, and has not changed its list since, is not asked again; the others are.
            let providers: Vec<String> = providers.into_iter().filter(|p| self.may_ask(p, &entry.hash)).collect();
            if providers.is_empty() {
                return Err(anyhow::Error::new(Unavailable));
            }
            // Only from the devices whose route and link carry it: the others hold it back, and it waits (for Wi-Fi, or a faster link).
            // Not through an entry point whose cap is less than the file: that waits for another way (Wi-Fi). This is looked at first,
            // since a faster connection through the same entry point would not change it.
            let by_cap: Vec<String> = providers.into_iter().filter(|p| !self.over_cap(p, entry.size)).collect();
            if by_cap.is_empty() {
                return Err(anyhow::Error::new(WaitingCap));
            }
            let providers: Vec<String> = by_cap.into_iter().filter(|p| self.class_allows(self.class_of(p), &sh.id, entry.size)).collect();
            if providers.is_empty() {
                return Err(anyhow::Error::new(Waiting));
            }
            self.run.lock().unwrap().transfer = Some(Transfer {
                share_id: sh.id.clone(),
                share: sh.name.clone(),
                path: path.to_string(),
                size: entry.size,
                done: 0,
                from: providers.iter().map(|p| self.peer_name(p)).collect(),
                provider_ids:providers.clone(),progress_observed:tokio::time::Instant::now(),verified_at_ms:None,via:None,
            });
            let epochs=|run:&Run|run.transfer.as_ref().map(|t|t.provider_ids.as_slice()).unwrap_or(&providers).iter().map(|id|run.peers.get(id).map(|p|p.file_epoch.clone())).collect::<Vec<_>>();
            let mut transfer_epochs=epochs(&self.run.lock().unwrap());
            let mut stream = self.net.fetch(self.store.raw(), hash, providers.clone()).await?;
            let mut failed = None;
            let mut too_slow = false;
            let mut not_found: Vec<String> = Vec::new();
            let mut over_cap = false;
            let mut last_progress = tokio::time::Instant::now();
            let mut last_verified=0;
            #[cfg(feature="diagnostics")]
            let mut diagnostic_verified=0;
            loop {
                // Woken every second even when nothing arrives, so a pause or a stalled path is noticed.
                match tokio::time::timeout(Duration::from_secs(1), stream.next()).await {
                    Ok(None) => break,
                    Ok(Some(item)) => {
                        if let FetchEvent::Verified{peer,bytes,via,at,at_ms,verified_at,verified_at_ms}=&item {
                            // Proof-verified file responses are authenticated roundtrips too. Only the
                            // still-owned file epoch may renew health; retired carrier completions
                            // retain their chunks without relabelling a promoted successor.
                            let owned=providers.iter().position(|id|id==peer).is_some_and(|i|{
                                let run=self.run.lock().unwrap();run.peers.get(peer).zip(transfer_epochs[i].as_ref()).is_some_and(|(p,epoch)|Arc::ptr_eq(&p.file_epoch,epoch))
                            });
                            #[cfg(feature="diagnostics")]
                            diagnostic_verified_progress(&diagnostic_parent,&mut diagnostic_verified,*bytes,via.as_deref(),owned);
                            if owned {let ticket=self.contact_ticket(peer);self.apply_probe(peer,&ticket,transport::RouteProbe::Authenticated{via:via.clone(),at:*at,unix_ms:*at_ms,file_changed:false,promotion:None});}
                            // A window has verified: the class of this link is read again. If it no longer carries this file (mobile data
                            // turned on for a big kind), the fetch stops here and waits for Wi-Fi; what verified stays for the resume.
                            if !self.class_allows(self.class_of(peer), &sh.id, entry.size) {
                                if let Some(t)=self.run.lock().unwrap().transfer.as_mut(){if *bytes > t.done { t.done = *bytes; }}
                                failed = Some("waiting for a link that carries it".to_string());
                                too_slow = true;
                                break;
                            }
                            if let Some(t)=self.run.lock().unwrap().transfer.as_mut(){if *bytes>t.done {t.verified_at_ms=Some(*verified_at_ms);t.via=via.clone();t.progress_observed= *verified_at;}}
                        }
                        let verified=matches!(item,FetchEvent::Verified{..});
                        match item {
                        FetchEvent::Progress(n)|FetchEvent::Verified{bytes:n,..} => {
                            if n>last_verified {last_verified=n;last_progress=tokio::time::Instant::now();}
                            if let Some(t) = self.run.lock().unwrap().transfer.as_mut() {
                                if n>t.done {t.done=n;if !verified{t.progress_observed=tokio::time::Instant::now();}}
                            }
                            #[cfg(feature = "test-hooks")]
                            if n > 0 && self.dir.join("drop-fetch-mid").exists() {
                                // A link that drops part way: while `<dir>/drop-fetch-mid` exists a fetch fails after its first window.
                                failed = Some("test: link dropped".to_string());
                                break;
                            }
                            #[cfg(feature = "test-hooks")]
                            {
                                // A fetch caught part way (after its first window): held while `<dir>/hold-fetch-mid` exists, and
                                // it says so with `<dir>/hold-fetch.held`.
                                let hold = self.dir.join("hold-fetch-mid");
                                if n > 0 && hold.exists() {
                                    let _ = std::fs::write(self.dir.join("hold-fetch.held"), b"");
                                    while hold.exists() {
                                        tokio::time::sleep(Duration::from_millis(50)).await;
                                    }
                                    let _ = std::fs::remove_file(self.dir.join("hold-fetch.held"));
                                    last_progress = tokio::time::Instant::now();
                                }
                            }
                        }
                        FetchEvent::Failed(m) => failed = Some(m),
                        FetchEvent::Waiting(m) => {
                            failed = Some(m);
                            too_slow = true;
                        }
                        FetchEvent::OverCap(m) => {
                            failed = Some(m);
                            over_cap = true;
                        }
                        FetchEvent::NotFound { peer } => {
                            self.note_not_found(&sh.name, &peer, &entry.hash);
                            not_found.push(peer);
                        }
                    }},
                    Err(_) => {}
                }
                if !self.may_use_network() {
                    // Dropping the stream ends the transfer; the verified chunks stay in the store for the resume.
                    failed = Some("paused, no network it may use".into());
                    break;
                }
                let next_epochs=epochs(&self.run.lock().unwrap());
                let changed=next_epochs.iter().zip(&transfer_epochs).any(|(a,b)|match(a,b){(Some(a),Some(b))=>!Arc::ptr_eq(a,b),(None,None)=>false,_=>true});
                if changed {
                    // Cancel only this stale fetch future. Store-verified chunks survive and the next
                    // fetch chooses the authenticated replacement affinity, with a small first window.
                    drop(stream);
                    let eligible=providers.iter().filter(|p|!not_found.contains(p)&&!self.over_cap(p,entry.size)&&self.class_allows(self.class_of(p),&sh.id,entry.size)).cloned().collect::<Vec<_>>();
                    if eligible.is_empty(){failed=Some("waiting for an eligible file route".into());too_slow=true;break;}
                    stream=self.net.fetch(self.store.raw(),hash,eligible).await?;
                    transfer_epochs=next_epochs;
                }
                // Heartbeats never renew verified progress. A healthy authenticated carrier can
                // carry a legitimate large window longer than 20s without losing that window.
                let authenticated_provider=self.run.lock().unwrap().peers.iter().any(|(id,p)|providers.contains(id)&&p.contact_observed.is_some_and(|at|at.elapsed()<Duration::from_secs(28)));
                if last_progress.elapsed()>STALL && !authenticated_provider {
                    for peer in &providers{let ticket=self.contact_ticket(peer);self.recheck_failed_peer(peer,&ticket);}
                }
            }
            let done = self.run.lock().unwrap().transfer.as_ref().map(|t| t.done).unwrap_or(0);
            self.run.lock().unwrap().transfer = None;
            if let Some(f) = failed {
                if over_cap {
                    // The other end says the entry point this goes through takes no file that big: held back, not failed.
                    return Err(anyhow::Error::new(WaitingCap));
                }
                if too_slow {
                    // Either end says the link is too slow for it: held back, not failed. What arrived stays in the store.
                    return Err(anyhow::Error::new(Waiting));
                }
                let names: Vec<String> = providers.iter().filter(|p| !not_found.contains(p)).map(|p| self.peer_name(p)).collect();
                if names.is_empty() {
                    // Every device said it cannot supply it (each was logged once, when it said so): nothing more to say.
                    return Err(anyhow::Error::new(Unavailable));
                }
                say(&format!("fetch from {} stopped at {}/{} MB: {f} (will retry)", names.join(", "), done / 1_048_576, need / 1_048_576));
                // What arrived stays in the store (still wanted), so the next round carries on from there.
                if f == NO_SPACE {
                    bail!("Paused: no room to keep {path} ({} needed). Free up space and it carries on.", human(need));
                }
                bail!("{path}: {f} (will resume)");
            }
            self.missing.lock().unwrap().forget_hash(&entry.hash);
        }
        Ok(hash)
    }

    /// Fetches one file and writes it in place. False when it was put off (the file here is not what was last indexed), so
    /// the caller knows it has not come yet.
    #[cfg_attr(feature="diagnostics",tracing::instrument(target="cache::diagnostics",name="file_publish",skip_all,fields(operationCode=16u64,engineGeneration=self.diagnostic_generation)))]
    async fn fetch(self: &Arc<Self>, sh: &Share, path: &str, entry: Entry, conflict: bool, from: &str) -> Result<bool> {
        #[cfg(feature = "test-hooks")]
        if std::fs::read_to_string(self.dir.join("fail-fetch")).map(|v| v.trim() == path).unwrap_or(false) {
            // A file that cannot be fetched: the one `<dir>/fail-fetch` names, for as long as it names it.
            bail!("test: could not fetch {path}");
        }
        let Some(full) = safe_join_with(&sh.path, path, self.hidden_ok(&sh.id)) else {
            self.note(format!("{}: skipped an unsafe name from {}", sh.name, self.peer_name(from)));
            return Ok(true);
        };
        // A file here that is not what this device last indexed (an edit still settling, or a new file of the same name not
        // scanned yet) is never written over: the next scan indexes it, and the comparison after that keeps both if they differ.
        if let Ok(m) = std::fs::metadata(&full) {
            if self.load_seen(&sh.id).get(path) != Some(&(m.len(), mtime_ms(&m))) {
                self.settle_again.store(true, Ordering::Relaxed);
                return Ok(false);
            }
        }
        let hash = self.ensure_blob(sh, path, &full, &entry).await?;
        // In place: a conflicting local file first becomes a copy beside it.
        if let Some(parent) = full.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let old_hash = self.load_index(&sh.id).files.get(path).filter(|e| !e.deleted).map(|e| e.hash.clone());
        if !self.mark_writing(sh, path, &entry)? {
            return Ok(false);
        }
        let mut conflict_copy = None;
        if conflict && full.exists() {
            let stamp = chrono_stamp();
            let copy = index::conflict_name(path, &self.saved.lock().unwrap().name, &stamp);
            if let Some(cfull) = safe_join(&sh.path, &copy) {
                std::fs::rename(&full, &cfull)?;
                self.note_file(&sh.id, format!("{}: {path} was changed here and on {}; kept ours as {copy}", sh.name, self.peer_name(from)));
                // Picked up as a new file by the next scan; the store is pointed at it below.
                conflict_copy = Some(cfull);
            }
        }
        if full.exists() {
            std::fs::remove_file(&full).with_context(|| format!("could not replace {path}"))?;
        }
        #[cfg(feature = "test-hooks")]
        if std::env::var("CACHE_SYNC_CUT_WRITE").map(|v| v == path).unwrap_or(false) {
            // As if Cache were stopped half way through writing this file: half of it at the real path, nothing cleaned up.
            let bytes = self.store.get_bytes(hash).await.map_err(|e| anyhow!("{e}"))?;
            std::fs::write(&full, &bytes[..bytes.len() / 2])?;
            self.stop.store(true, Ordering::Relaxed);
            bail!("test: cut off writing {path}");
        }
        let size_of_entry = entry.size;
        #[cfg(feature="diagnostics")]
        tracing::info!(target:"cache::diagnostics",operationCode=16u64,phaseCode=1u64,outcomeCode=0u64,reasonCode=0u64,bytes=size_of_entry);
        if let Err(e) = self.store.export_move(hash, full.clone()).await {
            #[cfg(feature="diagnostics")]
            tracing::info!(target:"cache::diagnostics",operationCode=16u64,phaseCode=6u64,outcomeCode=2u64,reasonCode=76u64);
            // Whatever part got written goes; the content stays in the store and the next round writes it again.
            if std::fs::remove_file(&full).is_err() && full.exists() {
                // Left for the recovery a start does, before the next scan could take it for an edit.
                self.recovered.store(false, Ordering::Relaxed);
            }
            if is_no_space(e.as_ref()) {
                bail!("Paused: no room to write {path} ({} needed). Free up space and it carries on.", human(size_of_entry));
            }
            bail!("could not write {path}: {e}");
        }
        self.wanted.lock().unwrap().remove(&hash);
        let entry_hash = entry.hash.clone();
        let size = entry.size;
        #[cfg(feature = "test-hooks")]
        {
            let hold = self.dir.join("hold-linked-finalize");
            if std::fs::read_to_string(&hold).is_ok_and(|name| name.trim() == path) {
                let held = self.dir.join("hold-linked-finalize.held");
                let _ = std::fs::write(&held, b"");
                while hold.exists() && !self.stop.load(Ordering::Relaxed) {
                    tokio::time::sleep(Duration::from_millis(50)).await;
                }
                let _ = std::fs::remove_file(held);
            }
        }
        self.written(sh, path, &full, entry).await?;
        #[cfg(feature="diagnostics")]
        tracing::info!(target:"cache::diagnostics",operationCode=16u64,phaseCode=6u64,outcomeCode=1u64,reasonCode=0u64,publishedBytes=size);
        self.note_file(&sh.id, format!("{}: got {path} ({})", sh.name, human(size)));
        // The content that was here: kept as a conflict copy, or still in use at another path.
        if let Some(c) = conflict_copy {
            if let Some(h) = &old_hash {
                if let Err(e) = self.relocate(h, &c).await {
                    self.note(format!("could not refresh {}: {e:#}", c.display()));
                }
            }
        } else if let Some(h) = old_hash.filter(|h| *h != entry_hash) {
            self.repoint(&h, Some(&full)).await;
        }
        Ok(true)
    }
}

/// The failure text that stands for a full disk while a transfer is fetched (so it is not shown as a raw error).
const NO_SPACE: &str = "no space left on the device";

/// True when `e` (or an error it wraps) is the operating system's "disk full" (ENOSPC, 28 on iOS, Android and Linux).
fn is_no_space(e: &(dyn std::error::Error + 'static)) -> bool {
    let mut cur: Option<&(dyn std::error::Error + 'static)> = Some(e);
    while let Some(err) = cur {
        if let Some(io) = err.downcast_ref::<std::io::Error>() {
            if io.raw_os_error() == Some(28) {
                return true;
            }
        }
        cur = err.source();
    }
    false
}

fn chrono_stamp() -> String {
    // UTC, minute resolution, without pulling in a date crate: days since 1970 to a civil date.
    let s = (now_ms() / 1000) as i64;
    let (days, rem) = (s.div_euclid(86400), s.rem_euclid(86400));
    let z = days + 719468;
    let era = z.div_euclid(146097);
    let doe = z - era * 146097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = if m <= 2 { y + 1 } else { y };
    format!("{y:04}-{m:02}-{d:02} {:02}{:02} UTC", rem / 3600, (rem % 3600) / 60)
}

fn read_json<T: for<'de> Deserialize<'de>>(p: &Path) -> Option<T> {
    serde_json::from_slice(&std::fs::read(p).ok()?).ok()
}

fn write_json<T: Serialize>(p: &Path, v: &T) -> Result<()> {
    std::fs::rename(stage_json(p, v)?, p)?;
    Ok(())
}

fn stage_json<T: Serialize>(p: &Path, v: &T) -> Result<PathBuf> {
    if let Some(d) = p.parent() {
        std::fs::create_dir_all(d)?;
    }
    let tmp = p.with_extension("tmp");
    std::fs::write(&tmp, serde_json::to_vec(v)?)?;
    Ok(tmp)
}

/// Reads the links and shares (`sync.json`), and what to say in the activity if they were not simply read. A missing file is a
/// fresh start. A file that is there but cannot be read is an error, so nothing is saved over it and the app can try again. A
/// file that does not parse is moved aside (never deleted) and the last good copy (`sync.json.bak`) is used; with no good copy
/// the device starts with no links.
fn load_saved(p: &Path) -> Result<(Saved, Option<String>)> {
    let bytes = match std::fs::read(p) {
        Ok(b) => b,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok((Saved::default(), None)),
        Err(e) => bail!("could not read {}: {e}", p.display()),
    };
    if let Ok(saved) = serde_json::from_slice::<Saved>(&bytes) {
        return Ok((saved, None));
    }
    // An earlier damaged file is kept too.
    let mut aside = p.with_extension("json.damaged");
    if aside.exists() {
        aside = p.with_extension(format!("json.damaged.{}", now_ms()));
    }
    std::fs::rename(p, &aside).with_context(|| format!("could not move the damaged {} aside", p.display()))?;
    let bak = p.with_extension("json.bak");
    match read_json::<Saved>(&bak) {
        Some(saved) => {
            // Put back at once, so a start that fails further on does not leave the next one with no links file at all.
            std::fs::copy(&bak, p).with_context(|| format!("could not restore {}", p.display()))?;
            Ok((saved, Some("The saved links could not be read; they were restored from the last good copy".into())))
        }
        None => Ok((
            Saved::default(),
            Some(format!(
                "The saved links could not be read and there was no good copy: this device starts with no links (the damaged file is kept as {})",
                aside.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()
            )),
        )),
    }
}

/// Writes the links and shares (`sync.json`): flushed to disk before it replaces the file, and the file it replaces is kept as
/// `sync.json.bak` when it is a good one, so a damaged file can be put right at the next start ([`load_saved`]).
fn write_saved(p: &Path, v: &Saved) -> Result<()> {
    use std::io::Write as _;
    if let Some(d) = p.parent() {
        std::fs::create_dir_all(d)?;
    }
    let tmp = p.with_extension("tmp");
    let mut f = std::fs::File::create(&tmp)?;
    f.write_all(&serde_json::to_vec(v)?)?;
    f.sync_all()?;
    drop(f);
    #[cfg(feature = "test-hooks")]
    if let Some(d) = p.parent() {
        // A rewrite caught part way: held while `<dir>/hold-write` exists (it says so with `<dir>/hold-write.held`).
        let hold = d.join("hold-write");
        if hold.exists() {
            let _ = std::fs::write(d.join("hold-write.held"), b"");
            while hold.exists() {
                std::thread::sleep(Duration::from_millis(50));
            }
            let _ = std::fs::remove_file(d.join("hold-write.held"));
        }
    }
    // Only a file that still parses is worth keeping; failing to keep it does not stop the save.
    if let Ok(old) = std::fs::read(p) {
        if serde_json::from_slice::<Saved>(&old).is_ok() {
            let bak_tmp = p.with_extension("bak.tmp");
            if std::fs::write(&bak_tmp, &old).is_ok() {
                let _ = std::fs::rename(&bak_tmp, p.with_extension("json.bak"));
            }
        }
    }
    std::fs::rename(&tmp, p)?;
    Ok(())
}

/// The Reticulum interfaces to start with: the test block's (or Wi-Fi auto, unless the mode is `"entries"`), and every entry point that
/// is on (this device's, and the test block's own).
#[cfg(any(target_os = "linux", target_os = "android", target_os = "ios"))]
fn rns_ifaces(cfg: &Config, entries: &[entries::EntryPoint]) -> Vec<cache_rns::Iface> {
    let mut v = Vec::new();
    match &cfg.rns_interfaces {
        Some(t) => {
            v.extend(t.tcp_listen.iter().map(|a| cache_rns::Iface::TcpListen(a.clone())));
            v.extend(t.tcp_connect.iter().map(|a| cache_rns::Iface::TcpConnect(a.clone())));
            if t.wifi {
                v.push(cache_rns::Iface::WifiAuto);
            }
        }
        None if cfg.reticulum == Reticulum::Entries => {}
        None => v.push(cache_rns::Iface::WifiAuto),
    }
    let block = cfg.rns_interfaces.iter().flat_map(|t| t.entries.iter());
    v.extend(entries.iter().chain(block).filter(|e| e.on).map(|e| cache_rns::Iface::Entry(rns_transport::to_rns(e))));
    v
}

/// What the network asks of the engine: answers linking requests that carry the code being shown, and the questions of linked devices.
impl Serve for Inner {
    fn connector_changed(self:Arc<Self>,observed:Instant){let mut pending=self.connector_pending.lock().unwrap();*pending=Some(pending.map_or(observed,|old|old.min(observed)));drop(pending);self.connector_wake.notify_one();if self.group_exchange {self.circles.group_wake.notify_one();}}
    fn group_reachable(&self) {
        if self.group_exchange {
            self.circles.group_wake.notify_one();
            self.group_preferences.wake();
        }
    }
    fn contact_allowed(&self,peer:&str)->bool{self.saved.lock().unwrap().peers.iter().any(|p|p.id==peer)}
    fn linked_sync(&self) -> bool {
        !self.group_only
    }
    fn group_exchange(&self) -> bool {
        self.group_exchange
    }
    fn group_data(self: Arc<Self>, asker: cache_rns::Asker, route: cache_rns::GroupRoute, path: String, body: Vec<u8>) -> transport::BoxFut<'static, Result<cache_rns::GroupReply>> {
        Box::pin(async move {
            anyhow::ensure!(self.group_inventory_ready.load(Ordering::Acquire), group_sync::Refused);
            self.serve_group_data(asker, route, &path, &body).await
        })
    }
    #[cfg(feature = "test-hooks")]
    fn test_serve_speed(&self, speed: cache_rns::Speed) -> cache_rns::Speed {
        match std::fs::read_to_string(self.dir.join("serve-speed")).as_deref().map(str::trim) {
            Ok("fast") => cache_rns::Speed::Fast,
            Ok("medium") => cache_rns::Speed::Medium,
            Ok("slow") => cache_rns::Speed::Slow,
            _ => speed,
        }
    }
    fn group_request(self: Arc<Self>, peer: String, linked: bool, path: String, body: Vec<u8>) -> transport::BoxFut<'static, Result<Vec<u8>>> {
        Box::pin(async move { self.groups_serve(&peer, linked, &path, &body).await })
    }
    fn group_lxmf(self: Arc<Self>, message_id: [u8; 32], from: String, payload: Vec<u8>) {
        self.groups_lxmf(message_id, &from, &payload);
    }
    fn group_invite_ready(&self, ready: transport::GroupInviteReady) {
        self.invite_ready(ready);
    }
    fn authenticated_contact(&self,peer:&str,via:Option<String>){self.inbound_contact(peer,via,Instant::now());}
    fn authenticated_contact_at(&self,peer:&str,via:Option<String>,observed:Instant){self.inbound_contact(peer,via,observed);}

    fn pair_short(self: Arc<Self>, body: Vec<u8>) -> transport::BoxFut<'static, Vec<u8>> {
        Box::pin(async move {
            let refuse = |why: &str| json!({"ok": false, "error": why}).to_string().into_bytes();
            let refuse_kind = |failure: LinkFailure| json!({"ok": false, "error": failure.to_string(), "kind": failure.kind()}).to_string().into_bytes();
            let Ok(req) = serde_json::from_slice::<ShortPair>(&body) else { return refuse("not a pairing request") };
            let secret = data_encoding::BASE32_NOPAD.decode(req.secret.as_bytes()).unwrap_or_default();
            // The checks, in order: a code is being shown and has not run out; the secret is right (three wrong ones burn the
            // code); the requester's signature checks out. Only a good one uses the code up.
            {
                let mut live = self.short.lock().unwrap();
                let now = self.code_now();
                match live.as_mut() {
                    Some(c) if now < c.expires_ms => {
                        if !ct_eq(&c.secret, &secret) {
                            c.strikes += 1;
                            if c.strikes >= SHORT_STRIKES {
                                *live = None;
                            }
                            return refuse_kind(LinkFailure::CodeWrong);
                        }
                    }
                    _ => {
                        *live = None;
                        return refuse_kind(LinkFailure::CodeUsed);
                    }
                }
                if !self.net.verify_rns(&req.hello.key, &req.hello.rns.dest, &req.hello.rns.sig) {
                    return refuse("the hello's signature does not check out");
                }
                *live = None; // one use
            }
            let h = req.hello;
            // Not confirmed until the other device comes back: this answer may never reach it.
            add_peer(&self, &h.key, &h.name, true);
            self.learn_rns(&h.key, &h.rns);
            self.note(format!("Linked with {}", h.name));
            self.wake.notify_one();
            let Some((dest, sig)) = self.rns_info() else { return refuse_kind(LinkFailure::NoReticulum) };
            let hello = ShortHello { key: self.me.clone(), name: self.saved.lock().unwrap().name.clone(), rns: RnsProof { dest, sig } };
            json!({"ok": true, "hello": hello}).to_string().into_bytes()
        })
    }

    fn answer(self: Arc<Self>, peer: String, ask: Ask) -> transport::BoxFut<'static, Vec<u8>> {
        Box::pin(async move {
            // The entry points hold passphrases: only a device that is linked is answered, and nothing else happens for one that is not.
            if ask == Ask::Entries && !self.saved.lock().unwrap().peers.iter().any(|p| p.id == peer) {
                say("entry points asked for by a device that is not linked: refused");
                return b"not linked".to_vec();
            }
            // Only a device that holds the link asks: a link made here by showing a code is confirmed by it.
            self.confirm_peer(&peer);
            self.heard_from.lock().unwrap().insert(peer.clone());
            match ask {
                Ask::Secrets => {
                    // Only the secrets set for the device asking, over its own connection (end to end encrypted to its key).
                    let mine = self.secrets.lock().unwrap().get(&peer).cloned().unwrap_or_default();
                    serde_json::to_vec(&mine).unwrap_or_default()
                }
                Ask::Entries => serde_json::to_vec(&*self.entries.lock().unwrap()).unwrap_or_default(),
                Ask::Index => tokio::task::spawn_blocking(move || serde_json::to_vec(&self.our_index_for(&peer)).unwrap_or_default())
                    .await
                    .unwrap_or_default(),
            }
        })
    }

    fn answer_delta(self: Arc<Self>, peer: String, what: Delta, body: Vec<u8>) -> transport::BoxFut<'static, Vec<u8>> {
        Box::pin(async move {
            self.confirm_peer(&peer);
            self.heard_from.lock().unwrap().insert(peer.clone());
            #[cfg(feature = "test-hooks")]
            if self.dir.join("no-delta").exists() {
                return b"error: test: not answered".to_vec();
            }
            tokio::task::spawn_blocking(move || match what {
                Delta::Summary => serde_json::to_vec(&self.index_for(&peer, false)).unwrap_or_default(),
                Delta::Diff => self.diff_answer(&peer, &body),
            })
            .await
            .unwrap_or_default()
        })
    }

    fn asked(&self, peer: &str) {
        self.asked_wakes(peer);
    }

    fn page_cap(&self, speed: Speed) -> usize {
        match speed {
            Speed::Fast => delta::PAGE_BYTES,
            Speed::Medium => self.medium_page,
            Speed::Slow => transport::SLOW_PAGE_BYTES,
        }
    }

    fn refused_over_cap(&self, _peer: &str, _hash: &str) {
        self.refused_cap.fetch_add(1, Ordering::Relaxed);
    }

    fn answered_missing(self: Arc<Self>, _peer: &str, hash: &str) {
        #[cfg(feature = "test-hooks")]
        if self.dir.join("no-unreadable-check").exists() {
            // Tests: this device does not look at its own source, so the other end's memory of the answer shows alone.
            return;
        }
        if self.unreadable.lock().unwrap().contains(hash) || !self.unreadable_checking.lock().unwrap().insert(hash.to_string()) {
            return;
        }
        let hash = hash.to_string();
        tokio::spawn(async move {
            self.check_unreadable(&hash).await;
            self.unreadable_checking.lock().unwrap().remove(&hash);
        });
    }

    #[cfg(feature = "test-hooks")]
    fn test_refuse_blobs(&self) -> bool {
        // A device with `<dir>/refuse-blobs` refuses every window as too slow (a link that turned out slow at the answering end).
        self.dir.join("refuse-blobs").exists()
    }

    fn blob_access(&self, peer: &str, hash: &str, speed: Speed) -> cache_rns::blobs::Access {
        use cache_rns::blobs::Access;
        let mut has_offer = false;
        let matching = self.linked_blob_offer(peer, hash, |share, size| {
            has_offer = true;
            class_carries(speed, &self.bulk, share, size).then_some(())
        });
        if matching.is_some() {
            Access::Offered
        } else if has_offer {
            Access::TooSlow
        } else {
            Access::Missing
        }
    }

    fn link_closed(&self, peer: &str, reason: &str, open_secs: Option<u64>, rtt_ms: Option<u64>) {
        say(&link_closed_line(&self.peer_name(peer), reason, open_secs, rtt_ms));
    }

    fn link_event(&self, peer: Option<&str>, head: &str, tail: &str) {
        say(&link_event_line(peer.map(|p| self.peer_name(p)).as_deref(), head, tail));
    }

    fn route_moved(&self, peer: &str, now: &str, was: &str, from: &str) {
        say(&route_moved_line(&self.peer_name(peer), now, was, from));
    }

    /// A link was lost: what waits for one is tried again now, as for a change of the network.
    fn links_lost(&self) {
        self.note_network_change();
    }

    fn notice(&self, peer: &str, body: &[u8]) -> Vec<u8> {
        // The network lets only a linked device's notice through; the engine checks again, since a notice starts a round.
        if !self.saved.lock().unwrap().peers.iter().any(|p| p.id == peer) {
            say("notice from a device that is no longer linked: refused");
            return b"not linked".to_vec();
        }
        let Ok(n) = serde_json::from_slice::<delta::Notice>(body) else { return b"not a notice".to_vec() };
        self.notice_got.fetch_add(1, Ordering::Relaxed);
        self.heard_from.lock().unwrap().insert(peer.to_string());
        if let Some(v) = &n.v {
            // Its entry points changed: when its list is not the one this device has, nor the one last taken from it, a round with
            // it is due now (it asks `cache.entries`), so a quiet device does not wait for its safety round.
            let differs = *v != self.entries_version() && self.entries_seen.lock().unwrap().get(peer) != Some(v);
            say(&format!("notice from {}: entry points{}", self.peer_name(peer), if differs { "" } else { " (already up to date)" }));
            if differs {
                self.make_due(peer);
            }
            if n.s.is_empty() {
                return b"ok".to_vec();
            }
        }
        // Caught up already (the saved mirror is at this epoch and counter or past it): nothing to ask.
        let behind = self.load_mirror(peer, &n.s).is_none_or(|m| m.epoch != n.e || n.c > m.ctr || m.after.is_some());
        say(&format!("notice from {}: {} at {}{}", self.peer_name(peer), self.share_name(&n.s), n.c, if behind { "" } else { " (already up to date)" }));
        if behind {
            self.make_due(peer);
        }
        b"ok".to_vec()
    }

    fn reachable(&self, peer: &str) {
        if self.saved.lock().unwrap().peers.iter().any(|p| p.id == peer) {
            // A moment later: a round the instant an announce is heard can ask before the link to the device can be made.
            self.reach_pending.lock().unwrap().insert(peer.to_string(), Instant::now() + REACHABLE_DELAY);
            self.wake_due.notify_one();
        }
    }

    fn blobs_ready(&self) -> bool {
        #[cfg(feature = "test-hooks")]
        if self.dir.join("hold-store-ready").exists() {
            return false;
        }
        self.store_ready.load(Ordering::SeqCst)
    }

    fn served(&self, peer: &str, hash: &str, end: u64) {
        #[cfg(feature = "test-hooks")]
        if self.dir.join("no-serve-signal").exists() {
            return;
        }
        let now = Instant::now();
        {
            let mut sv = self.serving.lock().unwrap();
            if let Some(s) = sv.get_mut(peer).filter(|s| s.hash == hash) {
                s.high = s.high.max(if s.size > 0 { end.min(s.size) } else { end });
                s.at = now;
                return;
            }
        }
        // The first window of a file: which folder of ours lists it, and its size there (our own index).
        let Some((share, size)) = self.linked_blob_offer(peer, hash, |share, size| Some((share.to_owned(), size))) else { return };
        let high = if size > 0 { end.min(size) } else { end };
        self.serving.lock().unwrap().insert(peer.to_string(), Serving { hash: hash.to_string(), share: Some(share), size, high, at: now });
    }

    fn nearby_linked(&self, peer: &str, name: &str, dest: &str, sig: &str) {
        // Both people confirmed and the signature checked out: stored exactly as a link made with a code is (the same
        // add_peer, the Reticulum address learned the same way), and confirmed on both sides, since both were present.
        add_peer(self, peer, name, false);
        self.learn_rns(peer, &RnsProof { dest: dest.to_string(), sig: sig.to_string() });
        self.note(format!("Linked with {name}"));
        self.wake.notify_one();
    }
}

impl Inner {
    /// The clock a short code runs on (tests move it on).
    fn code_now(&self) -> u64 {
        now_ms() + self.code_skew_ms.load(Ordering::Relaxed)
    }

    /// The name and kind this device gives a device that asks over Nearby.
    fn nearby_self(&self) -> (String, Option<String>) {
        (self.saved.lock().unwrap().name.clone(), self.device_kind.clone())
    }

    /// This device's Reticulum destination and signature, for what it sends other devices. With `<dir>/no-rns-fields` present
    /// (test hook) it says nothing, like a build before Reticulum.
    fn rns_info(&self) -> Option<(String, String)> {
        #[cfg(feature = "test-hooks")]
        if self.dir.join("no-rns-fields").exists() {
            return None;
        }
        self.net.rns_info()
    }

    /// Stores the Reticulum address `proof` gives for the linked device `peer`, when the device's own signature is on it.
    fn learn_rns(&self, peer: &str, proof: &RnsProof) {
        if !self.net.learn_rns(peer, &proof.dest, &proof.sig) {
            return;
        }
        let changed = {
            let mut s = self.saved.lock().unwrap();
            match s.peers.iter_mut().find(|p| p.id == peer) {
                Some(p) if p.rns.as_ref().map(|x| x.dest.as_str()) != Some(proof.dest.as_str()) => {
                    p.rns = Some(RnsPeer { dest: proof.dest.clone() });
                    true
                }
                _ => false,
            }
        };
        if changed {
            let _ = self.save();
        }
    }
}

fn add_peer(inner: &Inner, id: &str, name: &str, unconfirmed: bool) {
    {
        let mut s = inner.saved.lock().unwrap();
        s.peers.retain(|p| p.id != id);
        // Linked again: an unlink offered before no longer holds.
        s.removals.retain(|r| r.target != id);
        s.former.retain(|f| f.id != id);
        s.peers.push(Peer { id: id.to_string(), name: name.to_string(), linked: now_ms(), link: Some(new_link()), last_seen: None, via: None, announced: Some(name.to_string()), unconfirmed, rns: None });
    }
    inner.net.allow(id);
    inner.push_former();
    let _ = inner.save();
}

impl SyncEngine {
    /// Opens (or creates) the identity, store and settings in `cfg.dir`, binds the endpoint and starts the sync rounds.
    pub fn open(cfg: Config) -> Result<SyncEngine> {
        Self::open_with_lease(cfg, None)
    }

    /// A caller preparing an install marker or restoring an identity can acquire
    /// the lease before touching the folder and transfer it here for the round.
    pub fn open_with_lease(cfg: Config, lease: Option<SyncFolderLease>) -> Result<SyncEngine> {
        Self::open_with_lease_until(cfg, lease, None)
    }

    /// Keep ownership through startup, including cancellation after an open
    /// deadline. A late open shuts down before it can start automatic rounds.
    pub fn open_with_lease_until(cfg: Config, lease: Option<SyncFolderLease>, deadline: Option<Instant>) -> Result<SyncEngine> {
        Self::open_using(cfg, lease, deadline, || {
            Ok(tokio::runtime::Builder::new_multi_thread().worker_threads(2).thread_name("cache-sync").enable_all().build()?)
        })
    }

    fn open_using(cfg: Config, lease: Option<SyncFolderLease>, deadline: Option<Instant>, runtime: impl FnOnce() -> Result<tokio::runtime::Runtime>) -> Result<SyncEngine> {
        let startup_deadline = cfg.startup_timeout_ms.map(|ms| {
            Instant::now().checked_add(Duration::from_millis(ms)).context("sync startup timeout is out of range")
        }).transpose()?;
        let deadline = deadline.into_iter().chain(startup_deadline).min();
        check_startup_deadline(deadline)?;
        let diagnostic = diagnostics::EngineGuard::new();
        let steps = OpenSteps(Instant::now());
        steps.step("started");
        let folder = match lease {
            Some(lease) => {
                lease.check(&cfg.dir)?;
                lease
            }
            None => match SyncFolderLease::acquire(&cfg.dir) {
                Ok(lease) => lease,
                Err(error) => {
                    if error.is::<folder_lease::Busy>() {
                        steps.step("folder already open by another engine");
                    }
                    return Err(error);
                }
            },
        };
        std::fs::create_dir_all(&cfg.dir)?;
        let rt = runtime()?;
        check_startup_deadline(deadline)?;
        let inner = match rt.block_on(Self::start(cfg.clone(), &steps, diagnostic.generation(), deadline)) {
            Ok(v) => v,
            Err(e) => {
                steps.step("failed");
                return Err(e);
            }
        };
        let every = Duration::from_secs(cfg.interval_secs.unwrap_or(30).max(5));
        let engine = SyncEngine {
            rt, inner, _folder: folder, _diagnostic: diagnostic,
            deferred_workers: Mutex::new(cfg.defer_network_start.then_some(every)),
            network_start_deadline: deadline.filter(|_| cfg.defer_network_start),
            network_start_pending: AtomicBool::new(cfg.defer_network_start),
        };
        if let Err(error) = check_startup_deadline(deadline) {
            engine.close();
            return Err(error.into());
        }
        if !cfg.defer_network_start {
            engine.start_sync_workers(every);
        }
        if let Some(secs) = cfg.lifetime_secs {
            let inner4 = engine.inner.clone();
            let net4 = engine.inner.net.clone();
            engine.rt.spawn(async move {
                tokio::time::sleep(Duration::from_secs(secs)).await;
                // Closed already (close sets `stop` first): nothing left to do.
                if inner4.stop.swap(true, Ordering::Relaxed) {
                    return;
                }
                inner4.startup_stop.notify_one();
                inner4.round_reports.lock().unwrap().stopped();
                inner4.note("Stopped: the time limit of this run was reached");
                inner4.wake.notify_one();
                let _ = tokio::time::timeout(Duration::from_secs(5), net4.shutdown()).await;
                let _ = inner4.store.shutdown().await;
            });
        }
        steps.step("done");
        Ok(engine)
    }

    pub fn network_start_deadline(&self) -> Option<Instant> {
        self.network_start_deadline
    }

    pub fn network_start_pending(&self) -> bool {
        self.network_start_pending.load(Ordering::Acquire)
    }

    fn start_sync_workers(&self, every: Duration) {
        let rt = &self.rt;
        let inner = &self.inner;
        let inner2 = inner.clone();
        rt.spawn(async move {
            if inner2.group_only { return; }
            // What woke the loop: a round asked for (the first, a change, Sync now, a device that asked) covers every device; the
            // timer and a due device cover those that need a round ([`Inner::loop_scope`]).
            let mut asked_for = true;
            let mut sync_requested = false;
            let mut first = true;
            loop {
                if inner2.stop.load(Ordering::Relaxed) {
                    break;
                }
                let (scope, causes, asks) = if asked_for {
                    inner2.due.lock().unwrap().clear();
                    inner2.due_why.lock().unwrap().clear();
                    let mut why = Vec::new();
                    if sync_requested {
                        why.push("Sync now".into());
                    }
                    if let Some(cause) = inner2.wake_why.lock().unwrap().take() {
                        why.push(cause);
                    }
                    if why.is_empty() {
                        why.push(if first { "start".into() } else { "a change here".into() });
                    }
                    (Scope::default(), why, inner2.saved.lock().unwrap().peers.len())
                } else {
                    inner2.loop_scope()
                };
                first = false;
                #[cfg(all(feature = "test-hooks", debug_assertions))]
                if let Some(target) = inner2.test_round_trace.get() {
                    target.record(test_round_trace::Phase::Selected, test_round_trace::Cause::reasons(&causes), scope.counts());
                }
                inner2.say_round(&causes, asks);
                // The round runs as a task of its own: if it panics, only that round ends, and the next one comes after the usual
                // wait (in the loop itself a panic would end every later round until the app is started again).
                let inner3 = inner2.clone();
                let one = tokio::spawn(async move {
                    #[cfg(feature = "test-hooks")]
                    {
                        // One round that panics: when `<dir>/panic-round` exists (taken away first, so only one does).
                        let marker = inner3.dir.join("panic-round");
                        if marker.exists() {
                            let _ = std::fs::remove_file(&marker);
                            panic!("test: a round panicked");
                        }
                    }
                    inner3.round_with(&scope, None, true).await
                });
                if let Err(e) = one.await {
                    if e.is_panic() {
                        let p = e.into_panic();
                        let msg = p.downcast_ref::<&str>().map(|m| m.to_string()).or_else(|| p.downcast_ref::<String>().cloned()).unwrap_or_else(|| "no details".into());
                        // Said even if the panic left the run log's lock poisoned: this line must not end the loop too.
                        inner2.run.lock().unwrap_or_else(|l| l.into_inner()).note(format!("Sync stopped on an internal error and started again: {msg}"));
                    }
                }
                let wait = if inner2.settle_again.swap(false, Ordering::Relaxed) { SETTLE + Duration::from_secs(1) } else { every };
                // Also never longer than the safety interval: which devices are quiet can change while the loop sleeps (a device that
                // asks this one becomes quiet), and the safety round must not wait on a wake-up computed before that.
                let wait = inner2.next_safety_in().map(|d| d.min(wait)).unwrap_or(wait).min(inner2.safety);
                let timer = tokio::time::sleep(wait);
                tokio::pin!(timer);
                (asked_for, sync_requested) = loop {
                    tokio::select! {
                        _ = &mut timer => break (false, false),
                        _ = inner2.wake.notified() => break (true, false),
                        _ = inner2.wake_due.notified() => break (false, false),
                        _ = inner2.wake_sync.notified() => {
                            if inner2.round_reports.lock().unwrap().has_whole_request() {
                                break (true, true);
                            }
                        }
                    }
                };
            }
        });
        let groups_start = inner.clone();
        rt.spawn(async move { groups_start.groups_fetch_all().await });
        if inner.group_exchange {
            let discovery = inner.clone();
            rt.spawn(async move { discovery.sync_discovery_loop().await });
            let transfer = inner.clone();
            rt.spawn(async move { transfer.group_transfer_loop().await });
            let preferences = inner.clone();
            rt.spawn(preferences.group_preferences_loop());
        }
        if inner.group_exchange || inner.circles.has_recovery() || inner.hold_linked_deletes() {
            rt.spawn(inner.clone().sweep_sync_recovery());
        }
        inner.resume_joining();
        let beat_start = inner.clone();
        rt.spawn(async move { beat_start.beat_loop().await });
        let notices_start = inner.clone();
        rt.spawn(async move { notices_start.group_notice_loop().await });
        let places_start = inner.clone();
        rt.spawn(async move { places_start.place_out_loop().await });
        if !inner.group_only {
            rt.spawn(inner.clone().notice_loop());
            rt.spawn(inner.clone().resume_loop());
            rt.spawn(inner.clone().liveness_loop());
        }
    }

    async fn start(cfg: Config, steps: &OpenSteps, _diagnostic_generation: u64, deadline: Option<Instant>) -> Result<Arc<Inner>> {
        std::fs::create_dir_all(&cfg.dir)?;
        // Read before anything is written: if the links cannot be read now, nothing here may be changed.
        let (mut saved, saved_note) = load_saved(&cfg.dir.join("sync.json"))?;
        steps.step("links loaded");
        let (secret, _) = identity::load(&cfg.dir, cfg.identity_keep.as_deref(), cfg.make_identity)?;
        steps.step("identity loaded");
        #[cfg(feature = "test-hooks")]
        let group_exchange = cfg.group_exchange;
        #[cfg(not(feature = "test-hooks"))]
        let group_exchange = true;
        let (circles, mut catalogue_note) = circles::Catalogue::open(&cfg.dir, secret.public().to_string(), group_exchange);
        let mut inventory_notes = Vec::new();
        let mut group_inventory_roots = BTreeMap::new();
        let mut allowed_roots = BTreeMap::new();
        if group_exchange {
            let device = cfg.dir.canonicalize()?;
            for (&folder, path) in &cfg.group_inventory_roots {
                let checked = if circles::bridge::inventory_folder(folder) || folder == circles::Folder::Indexes {
                    inventory_root_path(path, &device).and_then(|path| {
                        circles.protect_root(&path)?;
                        Ok(path)
                    })
                } else {
                    Err(anyhow!("unsupported group inventory folder"))
                };
                let canonical = match checked {
                    Ok(path) => {
                        allowed_roots.insert(folder, path.clone());
                        Some(path)
                    }
                    Err(error) => {
                        inventory_notes.push(format!("Ignored {} group inventory root: {error:#}", folder.name()));
                        None
                    }
                };
                group_inventory_roots.insert(folder, InventoryRoot { configured: path.clone(), canonical });
            }
        }
        for share in &saved.shares {
            circles.protect_root(&share.path)?;
        }
        let linked_roots = saved.shares.iter().filter_map(|share| {
            let folder = circles::Folder::from_share(&share.id)?;
            let path = if group_exchange {
                share.path.canonicalize().unwrap_or_else(|_| share.path.clone())
            } else {
                share.path.clone()
            };
            Some((folder, path))
        }).collect();
        if let Err(error) = circles.restore_roots(&linked_roots, &allowed_roots) {
            catalogue_note = Some(format!("Could not restore linked catalogue selections: {error:#}"));
        }
        if saved.name.is_empty() {
            saved.name = cfg.name.clone().unwrap_or_else(|| "Cache device".into());
        }
        if migrate_links(&mut saved) {
            write_saved(&cfg.dir.join("sync.json"), &saved)?;
        }

        // This device's entry points, from their file (the network is told after it starts).
        let mut entry_list = entries::tidied(entries::load(&cfg.dir), now_ms());
        if cfg.default_entry && entries::offer_default(&cfg.dir, &mut entry_list) {
            entry_list = entries::tidied(entry_list, now_ms());
            if let Err(e) = entries::save(&cfg.dir, &entry_list) {
                // Not kept: offer it again at the next open.
                let _ = std::fs::remove_file(cfg.dir.join(entries::DEFAULT_SEEDED_FILE));
                say(&format!("The default entry point could not be saved: {e:#}"));
            }
        }
        let wanted: Arc<Mutex<HashSet<Hash>>> = Arc::default();
        let group_wanted = Arc::new(Mutex::new(HashMap::new()));
        // Reticulum (Android, Linux and iOS), when asked: the saved links with the destination saved for each. Where it is off, or
        // the platform has none, the engine runs with a network that carries nothing and says why.
        #[cfg(any(target_os = "linux", target_os = "android", target_os = "ios"))]
        let multi = (cfg.reticulum != Reticulum::Off).then(|| {
            rns_transport::MultiTransport::new(secret.public().to_string(), saved.peers.iter().map(|p| (p.id.clone(), p.rns.as_ref().map(|r| r.dest.clone()))))
        });
        #[cfg(any(target_os = "linux", target_os = "android", target_os = "ios"))]
        let net: Arc<dyn Transport> = match &multi {
            Some(m) => m.clone(),
            None => Arc::new(transport::NoNetwork::new(secret.public().to_string())),
        };
        #[cfg(not(any(target_os = "linux", target_os = "android", target_os = "ios")))]
        let net: Arc<dyn Transport> = Arc::new(transport::NoNetwork::new(secret.public().to_string()));
        #[cfg(test)]
        let net = runtime_tests::inject(net);
        steps.step("network ready");

        let w2 = wanted.clone();
        let group_protect = group_wanted.clone();
        let opts = StoreOptions {
            protect: Some(Arc::new(move || {
                let mut keep = w2.lock().unwrap().clone();
                keep.extend(group_protect.lock().unwrap().keys().copied());
                keep
            })),
            ..StoreOptions::default()
        };
        let store_dir = cfg.dir.join("store");
        let raw = {
            let dir = store_dir.clone();
            tokio::task::spawn_blocking(move || Store::open(&dir, opts)).await?.map_err(|e| anyhow!("could not open the store: {e}"))?
        };
        let store = Blobs::new(raw);
        steps.step("blob store opened");

        let (groups_state, groups_note) = groups::Groups::open(&cfg.dir, secret.public());
        groups_state.hold_at_start(cfg.groups_hold);
        // The Groups switch the app holds, in effect before any loop that shares starts below.
        let off_note = cfg.groups_off.and_then(|off| groups_state.apply_off(off));
        let inner = Arc::new(Inner {
            #[cfg(feature = "diagnostics")]
            diagnostic_generation: _diagnostic_generation,
            dir: cfg.dir.clone(),
            me: net.id(),
            device: secret.clone(),
            groups: groups_state,
            circles,
            group_preferences: Default::default(),
            group_exchange,
            group_only: cfg.group_only,
            group_inventory_roots: Mutex::new(group_inventory_roots),
            group_inventory_ready: AtomicBool::new(!cfg.defer_group_inventory),
            group_inventory_start: Default::default(),
            net,
            store: store.clone(),
            saved: Mutex::new(saved),
            linked_offers: Mutex::new(HashMap::new()),
            linked_offer_updates: Mutex::new(()),
            share_writes: Mutex::new(HashMap::new()),
            refused: Mutex::new(HashMap::new()),
            refused_removals: Mutex::new(Default::default()),
            short: Mutex::new(None),
            code_skew_ms: AtomicU64::new(0),
            run: Mutex::new(Run::default()),
            #[cfg(all(feature="internal-acceptance",any(target_os="linux",target_os="android",target_os="ios")))]
            internal_fault:internal_fault::Control::default(),
            connector_changed:Notify::new(),
            connector_pending:Mutex::new(None),
            connector_wake:Notify::new(),
            route_task:Mutex::new(None),
            runtime:tokio::runtime::Handle::current(),
            wanted,
            group_wanted,
            group_space: space::Ledger::default(),
            wake: Notify::new(),
            wake_sync: Notify::new(),
            every: Duration::from_secs(cfg.interval_secs.unwrap_or(30).max(5)),
            asked_at: Mutex::new(HashMap::new()),
            held_from: Mutex::new(HashMap::new()),
            network: AtomicBool::new(!cfg.defer_network_start),
            #[cfg(any(target_os = "linux", target_os = "android", target_os = "ios"))]
            deferred_carrier: Mutex::default(),
            metered: AtomicBool::new(cfg.metered),
            relay_for_others: AtomicBool::new(cfg.relay_for_others),
            reserve: AtomicU64::new(cfg.reserve_bytes.unwrap_or(1024 * 1024 * 1024)),
            round: tokio::sync::Mutex::new(()),
            round_reports: Mutex::new(sync_request::Reports::default()),
            stop: AtomicBool::new(false),
            startup_stop: Notify::new(),
            settle_again: Arc::default(),
            settling: Mutex::new(HashMap::new()),
            recovered: AtomicBool::new(false),
            exclude: cfg.exclude.clone(),
            local_deletes: cfg.local_deletes.clone(),
            only: Mutex::new(cfg.only.clone()),
            last: cfg.last.clone(),
            never_fetch: Mutex::new(cfg.never_fetch.clone()),
            hidden: cfg.hidden.clone(),
            quiet: cfg.quiet.iter().cloned().collect(),
            off: Mutex::new(cfg.off.clone()),
            send_gate: Mutex::new(cfg.send_gate.clone()),
            refetch: Mutex::new(HashMap::new()),
            with: Mutex::new(cfg.with.clone()),
            secrets: Mutex::new(HashMap::new()),
            device_kind: cfg.device_kind.clone().filter(|k| matches!(k.as_str(), "phone" | "tablet" | "computer")),
            received: Mutex::new(HashMap::new()),
            summary_peers: Mutex::new(HashSet::new()),
            entries: Mutex::new(entry_list),
            extra_entries: cfg.rns_interfaces.as_ref().map(|t| t.entries.clone()).unwrap_or_default(),
            entries_seen: Mutex::new(HashMap::new()),
            asked_entries: AtomicU64::new(0),
            asked_summary: AtomicU64::new(0),
            asked_diff: AtomicU64::new(0),
            asked_full: AtomicU64::new(0),
            safety: Duration::from_secs(cfg.safety_secs.unwrap_or(900).max(1)),
            due: Mutex::new(HashSet::new()),
            wake_due: Notify::new(),
            due_why: Mutex::new(HashMap::new()),
            wake_why: Mutex::new(None),
            #[cfg(all(feature = "test-hooks", debug_assertions))]
            test_round_trace: std::sync::OnceLock::new(),
            last_contact: Mutex::new(HashMap::new()),
            notice_dirty: Mutex::new(HashSet::new()),
            missing: Mutex::new(missing::Memo::default()),
            unreadable: Mutex::new(HashSet::new()),
            publishing_libraries: Mutex::new(BTreeSet::new()),
            unreadable_checking: Mutex::new(HashSet::new()),
            not_found_taken: AtomicU64::new(0),
            notice_wake: Notify::new(),
            notice_out: Mutex::new(HashMap::new()),
            notice_sent: AtomicU64::new(0),
            notice_got: AtomicU64::new(0),
            inline_ok: AtomicU64::new(0),
            inline_bad: AtomicU64::new(0),
            serving: Mutex::new(HashMap::new()),
            heard_from: Mutex::new(HashSet::new()),
            reach_pending: Mutex::new(HashMap::new()),
            waiting: Mutex::new(BTreeMap::new()),
            waiting_cap: Mutex::new(BTreeSet::new()),
            refused_cap: AtomicU64::new(0),
            resume_check: Duration::from_millis(cfg.resume_check_ms.unwrap_or(5_000).max(50)),
            resume_hold: Duration::from_millis(cfg.resume_hold_ms.unwrap_or(30_000)),
            resume_since: Mutex::new(HashMap::new()),
            resume_cap: Duration::from_millis(cfg.resume_backoff_max_ms.unwrap_or(600_000)),
            resume_cancels: Mutex::new(HashMap::new()),
            resume_trial: Mutex::new(HashSet::new()),
            resume_gen: Mutex::new(HashMap::new()),
            resume_net_gen: Mutex::new(HashMap::new()),
            net_gen: AtomicU64::new(0),
            resume_wake: Notify::new(),
            #[cfg(feature = "test-hooks")]
            resume_fires: Mutex::new(Vec::new()),
            bulk: cfg.bulk.iter().cloned().collect(),
            medium_page: cfg.medium_page_bytes.unwrap_or(transport::MEDIUM_PAGE_BYTES).max(512),
            store_ready: AtomicBool::new(false),
            store_move: Mutex::new(None),
        });
        if let Err(error) = inner.circles.configure_root_installs(&allowed_roots, &inner.group_space) {
            catalogue_note = Some(format!("Group inventory install recovery could not complete: {error:#}"));
        }
        for note in inner.circles.take_root_notes() { inner.note(note); }
        let shares = inner.saved.lock().unwrap().shares.clone();
        for share in &shares {
            if share.id == "libraries" {
                // An unreadable marker is unavailable until a successful scan can check it.
                let index = inner.load_index(&share.id);
                let units = library_units(&index.files);
                let pending = units.into_iter().filter(|name| library_unavailable(&share.path, name).unwrap_or(true))
                    .map(str::to_owned).collect();
                *inner.publishing_libraries.lock().unwrap() = pending;
            }
            inner.refresh_linked_offers(&share.id);
        }
        inner.save()?;
        if let Some(n) = groups_note {
            inner.note(n);
        }
        if let Some(n) = catalogue_note {
            inner.note(n);
        }
        for note in inventory_notes {
            inner.note(note);
        }
        if let Some(n) = off_note {
            inner.note(n);
        }
        inner.place_restore();
        inner.groups_members_changed();
        steps.step("state saved");
        if deadline.is_some_and(|end| Instant::now() >= end) {
            // Let open close the store and join its workers before releasing
            // ownership. There is no need to start a carrier for this run.
            return Ok(inner);
        }
        // The network layer holds the metered rule (it caps the class of the links that use mobile data): it starts with it.
        inner.net.set_metered(cfg.metered);
        // Seed the saved route caps before opening a carrier. Waiting for the
        // next entry edit would leave the first automatic downloads uncapped.
        inner.push_entries();
        inner.net.set_ingress_control(cfg.rns_interfaces.as_ref().is_none_or(|t| t.ingress_control));
        inner.net.set_entry_roaming(cfg.entry_roaming.unwrap_or(cfg!(any(target_os = "android", target_os = "ios"))));
        // Set before the node starts: a node that is not running only keeps the setting.
        if let Err(e) = inner.net.set_relay(cfg.relay_for_others).await { inner.note(format!("Relay for others: {e:#}")); }
        #[cfg(any(target_os = "linux", target_os = "android", target_os = "ios"))]
        if let Some(m) = &multi {
            // After the store has opened: the node serves from it.
            let ifaces = rns_ifaces(&cfg, &inner.entries.lock().unwrap().iter().filter(|r| !r.removed).map(|r| r.point()).collect::<Vec<_>>());
            let pair_local_tcp = cfg.rns_interfaces.as_ref().is_some_and(|t| t.pair_local_tcp);
            inner.push_former();
            #[cfg(feature = "test-hooks")]
            if let Some(ms) = std::fs::read_to_string(cfg.dir.join("reach-gap-ms")).ok().and_then(|v| v.trim().parse::<u64>().ok()) {
                m.set_reach_gap(Duration::from_millis(ms));
            }
            if let Some(ms) = cfg.speed_probe_ms {
                m.set_probe_every(Duration::from_millis(ms));
            }
            let carrier = StartupCarrier { transport: m.clone(), interfaces: ifaces, pair_local_tcp };
            if cfg.defer_network_start {
                *inner.deferred_carrier.lock().unwrap() = Some(carrier);
            } else if let Err(e) = carrier.start(&inner, deadline).await {
                inner.note(format!("Reticulum did not start: {e:#}"));
            }
        }
        if deadline.is_some_and(|end| Instant::now() >= end) {
            return Ok(inner);
        }
        if !cfg.defer_network_start {
            inner.resume_code_announcements();
        }
        // An older (iroh-blobs) store is moved into the new one first, in the background; rounds and serving wait for it.
        let old_dir = cfg.dir.join("blobs");
        if Store::has_old_store(&old_dir) {
            say("store move: moving the file store to its new format");
            inner.note("Moving the file store to its new format");
            let inner2 = inner.clone();
            tokio::spawn(async move {
                let (store, i3) = (inner2.store.raw().clone(), inner2.clone());
                let moved = tokio::task::spawn_blocking(move || {
                    store.move_old_store(&old_dir, &mut |done, total| {
                        *i3.store_move.lock().unwrap() = Some((done, total));
                    })
                })
                .await;
                match moved {
                    Ok(Ok(Some(report))) => {
                        // The summary, each file left out and each tag dropped: to the Activity and to cache.log.
                        for l in report.log_lines() {
                            say(&l);
                            inner2.note(l);
                        }
                    }
                    Ok(Ok(None)) => {}
                    Ok(Err(e)) => {
                        let l = format!("store move: stopped: {e} (it resumes at the next start)");
                        say(&l);
                        inner2.note(l);
                    }
                    Err(e) => {
                        let l = format!("store move: stopped: {e} (it resumes at the next start)");
                        say(&l);
                        inner2.note(l);
                    }
                }
                *inner2.store_move.lock().unwrap() = None;
                inner2.store_ready.store(true, Ordering::SeqCst);
                inner2.wake.notify_one();
                if inner2.group_exchange {
                    inner2.circles.group_wake.notify_one();
                }
            });
        } else {
            inner.store_ready.store(true, Ordering::SeqCst);
        }
        inner.note("Started");
        if let Some(n) = saved_note {
            inner.note(n);
        }
        Ok(inner)
    }

    /// Entering a short code: a path request to its destination, a link, and the pairing request with the secret and this
    /// device's hello; the shower's hello comes back and is checked the same way.
    fn link_short(&self, dest: [u8; 16], secret: [u8; 5]) -> Result<Value> {
        let inner = &self.inner;
        let dest_hex = dest_hex_of(&dest);
        let Some((my_dest, my_sig)) = inner.rns_info() else { return Err(LinkFailure::NoReticulum.into()) };
        if my_dest == dest_hex {
            bail!("that is this device's own code");
        }
        let name = inner.saved.lock().unwrap().name.clone();
        let net = inner.net.clone();
        let me = net.id();
        let to = dest_hex.clone();
        let reply: Result<Value> = self.rt.block_on(async move {
            let body = ShortPair {
                secret: data_encoding::BASE32_NOPAD.encode(&secret),
                hello: ShortHello { key: me, name, rns: RnsProof { dest: my_dest, sig: my_sig } },
            };
            let bytes = net.pair_short(&to, serde_json::to_vec(&body)?).await?;
            Ok(serde_json::from_slice(&bytes)?)
        });
        let reply = reply?;
        if reply.get("ok").and_then(|v| v.as_bool()) != Some(true) {
            if let Some(kind) = reply.get("kind").and_then(Value::as_str) {
                if let Some(failure) = LinkFailure::from_kind(kind) {
                    return Err(failure.into());
                }
            }
            bail!("{}", reply.get("error").and_then(|v| v.as_str()).unwrap_or("the other device refused the link"));
        }
        let hello: ShortHello = serde_json::from_value(reply.get("hello").cloned().unwrap_or(Value::Null)).map_err(|_| anyhow!("the other device's answer could not be read"))?;
        // Its hello must be signed by the key it names, over the destination the code named.
        if hello.rns.dest.to_lowercase() != dest_hex || !inner.net.verify_rns(&hello.key, &hello.rns.dest, &hello.rns.sig) {
            bail!("the other device's answer did not check out");
        }
        if hello.key == inner.me {
            bail!("that is this device's own code");
        }
        add_peer(inner, &hello.key, &hello.name, false);
        inner.learn_rns(&hello.key, &hello.rns);
        inner.note(format!("Linked with {}", hello.name));
        inner.wake.notify_one();
        Ok(json!({"ok": true, "peer": hello.key, "name": hello.name}))
    }

    /// Debug test hook only: one fixture-owned, bounded sink; no client method or release symbol.
    #[cfg(all(feature = "test-hooks", debug_assertions))]
    pub fn test_set_round_trace(&self, endpoint: test_round_trace::Endpoint, trace: Arc<test_round_trace::RoundTrace>) -> bool {
        let run = self.inner.run.lock().unwrap();
        self.inner.test_round_trace.set(test_round_trace::Target { trace, endpoint, rounds: AtomicU64::new(run.rounds) }).is_ok()
    }

    /// The local native catalogue. It has no network dispatch.
    pub fn circles(&self) -> &circles::Catalogue {
        &self.inner.circles
    }

    pub fn register_circle_root(&self, folder: circles::Folder, path: &Path) -> Result<()> {
        let saved = self.inner.saved.lock().unwrap();
        let path = std::fs::canonicalize(path)?;
        for share in &saved.shares {
            if share.id == folder.name() && std::fs::canonicalize(&share.path)? != path {
                bail!("registered inventory and linked share use different paths");
            }
            if share.id != folder.name() && std::fs::canonicalize(&share.path).is_ok_and(|other| {
                path.starts_with(&other) || other.starts_with(&path)
            }) {
                bail!("group inventory overlaps another linked root");
            }
        }
        self.inner.circles.register_root(folder, &path)?;
        drop(saved);
        self.inner.wake.notify_one();
        Ok(())
    }

    /// Reconcile the standalone roots and private imports without a network round.
    pub fn rescan_circle_items(&self) -> Result<()> {
        self.rt.block_on(async {
            let _guard = self.inner.round.lock().await;
            self.inner.rescan_circle_items().await
        })
    }

    fn request_sync(&self, scope: &Scope, wait: Duration) -> Value {
        let deadline = tokio::time::Instant::now() + wait;
        let inner = &self.inner;
        let expected: Vec<String> = inner.saved.lock().unwrap().peers.iter()
            .filter(|p| scope.has_peer(&p.id)).map(|p| p.id.clone()).collect();
        if inner.group_only {
            inner.circles.group_wake.notify_one();
            inner.group_preferences.wake();
            let report = sync_request::RoundReport::new(scope.clone());
            report.blocked(sync_request::Blocked::GroupOnly);
            return self.rt.block_on(report.reply(scope, expected, deadline));
        }
        let (report, start) = {
            // Check stop while admitting the request so shutdown cannot drain the queue just before this request enters it.
            let mut reports = inner.round_reports.lock().unwrap();
            if inner.stop.load(Ordering::Relaxed) {
                let report = sync_request::RoundReport::new(scope.clone());
                report.blocked(sync_request::Blocked::Stopping);
                (report, false)
            } else {
                reports.request(scope)
            }
        };
        if start {
            if scope.whole() {
                inner.wake_for("Sync now");
            } else {
                inner.say_round(&["Sync now".into()], expected.len());
                let (inner, scope, report) = (inner.clone(), scope.clone(), report.clone());
                self.rt.spawn(async move { inner.round_with(&scope, Some(report), false).await });
            }
        }
        self.rt.block_on(report.reply(scope, expected, deadline))
    }

    #[cfg(all(feature = "test-hooks", debug_assertions))]
    pub fn test_scan_share(&self, id: &str, path: &Path) -> Result<Value> {
        let _round = self.rt.block_on(self.inner.round.lock());
        self.inner.upsert_share(id, id.to_string(), path.to_path_buf())?;
        let share = self.inner.saved.lock().unwrap().shares.iter().find(|share| share.id == id).cloned()
            .ok_or_else(|| anyhow!("share {id} was removed"))?;
        self.rt.block_on(self.inner.rescan(&share))?;
        Ok(serde_json::to_value(self.inner.load_index(id))?)
    }

    /// The whole interface: `method` with JSON `args`, a JSON answer. Errors come back as `{"error": "..."}` from the C ABI.
    pub fn call(&self, method: &str, args: &Value) -> Result<Value> {
        // Control/drain must not observe itself: especially a stale request must not
        // create spans or counters in the current recording before its source fence.
        if method == "diagnostics" { return Ok(diagnostics::control(args)); }
        #[cfg(feature = "diagnostics")]
        let diagnostic_span = tracing::info_span!(target: "cache::diagnostics", "sync_call", operationCode=18u64, engineGeneration=self._diagnostic.generation(),objectKindCode=1u64,objectGeneration=self._diagnostic.generation());
        #[cfg(feature = "diagnostics")]
        let _diagnostic_enter = diagnostic_span.enter();
        let inner = &self.inner;
        let s = |k: &str| args.get(k).and_then(|v| v.as_str()).map(|s| s.to_string());
        match method {
            "status" => Ok(self.status()),
            "start_group_inventory" => {
                if !inner.group_inventory_ready.swap(true, Ordering::AcqRel) {
                    inner.group_inventory_start.notify_one();
                    inner.wake.notify_one();
                }
                Ok(json!({"ok": true}))
            }
            "group_share_state" | "group_share_preview" | "group_share_commit" | "group_share_narrow" =>
                groups::share_choices::call(inner, method, args),
            "group_notebook_exclude_import" => groups::share_choices::exclude_notebook_import(inner, args),
            "group_set_package_indexes" => {
                if !inner.group_exchange { return Ok(json!({"enabled": false, "ok": false})); }
                let root = s("path").context("an index root path is required")?;
                let root = Path::new(&root);
                anyhow::ensure!(root.is_absolute(), "an absolute index root is required");
                let root = root.canonicalize()?;
                let device = inner.dir.canonicalize()?;
                anyhow::ensure!(!root.starts_with(&device) && !device.starts_with(&root),
                    "sync storage cannot be a package index root");
                let sources = serde_json::from_value(args["sources"].clone())?;
                let rejected = serde_json::from_value(args["rejected"].clone())?;
                let worker = inner.clone();
                // Root validation shares the linked-offer fence with share_add.
                // The catalogue serializes projection publication independently
                // of a round's scans, peer contact, and transfers.
                self.rt.block_on(async {
                    tokio::task::spawn_blocking(move || -> Result<()> {
                        let _update = worker.linked_offer_updates.lock().unwrap();
                        if let Some(configured) = worker.group_inventory_roots.lock().unwrap().get(&circles::Folder::Indexes) {
                            anyhow::ensure!(configured.canonical.as_ref() == Some(&root),
                                "package indexes must use the app's configured root");
                        }
                        if let Some(share) = worker.canonical_shares().get("indexes") {
                            anyhow::ensure!(*share == root, "package and linked indexes use different roots");
                        }
                        worker.circles.set_package_indexes(&root, sources, rejected)
                    }).await??;
                    Ok(json!({"enabled": true, "ok": true}))
                })
            }
            "group_snapshot" => {
                if !inner.group_exchange { return Ok(circles::bridge::snapshot_off()); }
                inner.group_bridge_snapshot()
            }
            "group_changes_since" => {
                if !inner.group_exchange { return Ok(circles::bridge::changes_off()); }
                if !inner.circles.bridge_available() { return Ok(circles::bridge::unavailable()); }
                let epoch = args["epoch"].as_str().context("a group change epoch is required")?;
                let cursor = args["cursor"].as_u64().context("a group change cursor is required")?;
                inner.reconcile_group_routes()?;
                Ok(inner.circles.group_changes_since(epoch, cursor))
            }
            "group_item_for_path" => {
                if !inner.group_exchange { return Ok(json!({"enabled": false, "item": null})); }
                inner.group_bridge_lookup(args)
            }
            "register_circle_root" => {
                if !inner.group_exchange { return Ok(json!({"enabled": false, "ok": false})); }
                anyhow::ensure!(inner.circles.bridge_available(), "circle catalogue unavailable");
                let folder = serde_json::from_value(args["folder"].clone()).context("inventory folder is required")?;
                anyhow::ensure!(circles::bridge::inventory_folder(folder), "unsupported group inventory folder");
                let path = s("path").context("inventory path is required")?;
                let device = inner.dir.canonicalize()?;
                let mut roots = inner.group_inventory_roots.lock().unwrap();
                let allowed = roots.get_mut(&folder).context("inventory folder was not configured at start-up")?;
                let canonical = inventory_root_path(Path::new(&path), &device)?;
                let configured = match &allowed.canonical {
                    Some(path) => path.clone(),
                    None => inventory_root_path(&allowed.configured, &device)?,
                };
                anyhow::ensure!(canonical == configured, "inventory path does not match the app's configured root");
                self.register_circle_root(folder, &canonical)?;
                inner.circles.allow_registered_root(folder, &canonical);
                allowed.canonical = Some(canonical.clone());
                Ok(json!({"enabled": true, "ok": true, "folder": folder, "path": canonical}))
            }
            m if m.starts_with("group_notebook_") => groups::notebook_call(inner, m, args),
            m if m.starts_with("group_preference_") || m == "group_settings_preview" => groups::preferences::call(inner, m, args),
            "group_item_status" => {
                if !inner.group_exchange {
                    return Ok(json!({"items": {}}));
                }
                if !inner.circles.bridge_available() { return Ok(circles::bridge::unavailable()); }
                inner.reconcile_group_routes()?;
                Ok(inner.circles.group_item_status())
            }
            "group_delete_item" => {
                let id = serde_json::from_value(args["id"].clone()).context("item id is required")?;
                self.rt.block_on(async {
                    let _one = inner.round.lock().await;
                    let worker = inner.clone();
                    let held = tokio::task::spawn_blocking(move || worker.record_local_group_delete(&id)).await??;
                    Ok(if held { json!({"ok":true}) } else { json!({"ok":true, "held":false}) })
                })
            }
            "group_recovery_list" => {
                let key = s("id").or_else(|| s("key"));
                let attached = inner.canonical_shares();
                Ok(inner.circles.recovery_list(args["includeExpired"].as_bool().unwrap_or(false), now_ms(), key.as_deref(), &attached))
            }
            "group_early_expiry_status" => Ok(inner.circles.early_expiry_status()),
            "group_early_expiry_mark_seen" => inner.circles.mark_early_expiry_seen(),
            "group_recovery_restore" => {
                let reshare = match args.get("reshare") {
                    None => false,
                    Some(Value::Bool(reshare)) => *reshare,
                    Some(_) => return Ok(json!({"ok":false,"error":"bad_args"})),
                };
                let id = s("id").or_else(|| s("key")).context("id is required")?;
                self.rt.block_on(async {
                    let _one = inner.round.lock().await;
                    let _update = inner.linked_offer_updates.lock().unwrap();
                    let attached = inner.canonical_shares();
                    let key = inner.circles.held_recovery_key(&id);
                    let result = inner.circles.restore_held(&id, now_ms(), &attached, reshare)?;
                    if result["ok"] == true {
                        let text = if result["files_retained"] == true {
                            "Restore rollback abandoned. Files were kept."
                        } else { "Restored a retained item" };
                        inner.run.lock().unwrap().push_activity(
                            text.into(), key, result["restored_locally"] == true,
                        );
                        inner.circles.group_wake.notify_one();
                        inner.wake.notify_one();
                    }
                    Ok(result)
                })
            }
            "group_recovery_purge" | "group_recovery_purge_expired" | "group_recovery_purge_all" => {
                let id = if method == "group_recovery_purge" { Some(s("id").or_else(|| s("key")).context("id is required")?) } else { None };
                let expired = method == "group_recovery_purge_expired";
                let now = if expired { args["now"].as_u64().unwrap_or_else(now_ms) } else { now_ms() };
                self.rt.block_on(async {
                    let _one = inner.round.lock().await;
                    let result = inner.circles.purge_held(id.as_deref(), now, expired)?;
                    inner.note_abandoned_recovery_rollbacks(&result);
                    if result["count"].as_u64().unwrap_or_default() > 0 || result["rollback_abandoned"].as_u64().unwrap_or_default() > 0 {
                        inner.circles.group_wake.notify_one();
                        inner.wake.notify_one();
                    }
                    Ok(result)
                })
            }
            "internal_fault"=>{
                #[cfg(all(feature="internal-acceptance",any(target_os="linux",target_os="android",target_os="ios")))]
                {Ok(inner.internal_fault.call(args,inner.net.internal_fault_targets()))}
                #[cfg(not(all(feature="internal-acceptance",any(target_os="linux",target_os="android",target_os="ios"))))]
                {Ok(json!({"schemaVersion":1,"enabled":false,"ok":false,"code":"not_compiled"}))}
            },
            "bluetooth_start" => {
                // FFI callers have no Tokio context. CoreBluetooth prepares asynchronously, and that task must belong to
                // this engine's long-lived runtime rather than an absent or unrelated caller runtime.
                let _context = self.rt.enter();
                Ok(json!({"ok": true, "handle": inner.net.bluetooth_start()?}))
            }
            "bluetooth_stop" => {
                inner.net.bluetooth_stop();
                Ok(json!({"ok": true}))
            }
            "bluetooth_status" => Ok(serde_json::to_value(inner.net.bluetooth_status()?)?),
            "set_name" => {
                let name = s("name").filter(|n| !n.trim().is_empty()).ok_or_else(|| anyhow!("name is required"))?;
                inner.saved.lock().unwrap().name = name.trim().to_string();
                inner.save()?;
                Ok(json!({"ok": true}))
            }
            "group_create" | "groups" | "groups_set_enabled" | "groups_enable_for_join" | "groups_set_hold" | "group_members" | "group_rename" | "group_add_linked" | "group_invite_code" | "group_join_code" | "group_invite_nearby" | "group_invite_confirm" | "group_invites" | "group_answer" | "group_leave" | "group_remove" | "group_make_admin" | "group_join_requests" | "group_join_answer" | "group_join_status" | "group_activity" | "group_joining" | "group_join_dismiss" | "group_set_location" | "group_pause_all" | "group_report_position" | "group_clear_position" | "group_positions" | "group_place_events" | "group_place_settings" | "group_sync_status" | "group_sync_probe" => groups::call(self, method, args),
            #[cfg(feature = "test-hooks")]
            "test_group_add_plain" | "test_group_signed_record" | "test_group_farewell" | "test_group_dest" | "test_group_join_poll" | "test_group_add_linked_now" | "test_group_remove_now" | "test_group_rename_now" | "test_group_fetch" | "test_group_raw" | "test_group_chain" | "test_group_state" | "test_group_heard" | "test_group_notices" | "test_group_beat" | "test_group_positions_stats" | "test_group_take" => groups::call(self, method, args),
            "link_code" if inner.rns_info().is_some() => {
                // The short code: this device's Reticulum destination and a one-time secret. Its
                // name and its signature travel inside the pairing, never in the code.
                let (dest, _) = inner.rns_info().ok_or_else(|| anyhow!("Reticulum is not running"))?;
                let dest = rns_dest_bytes(&dest).ok_or_else(|| anyhow!("bad Reticulum destination"))?;
                let secret: [u8; 5] = rand::Rng::random(&mut rand::rng());
                *inner.short.lock().unwrap() = Some(ShortCode { secret, expires_ms: inner.code_now() + LINK_WINDOW.as_millis() as u64, strikes: 0 });
                Ok(json!({"code": encode_short(&dest, &secret), "valid_secs": LINK_WINDOW.as_secs()}))
            }
            #[cfg(feature = "test-hooks")]
            "test_round" => {
                // One whole round now, and back when it is over.
                let inner2 = inner.clone();
                let scope = Scope { peer: s("peer"), ..Scope::default() };
                #[cfg(all(feature = "test-hooks", debug_assertions))]
                if let Some(target) = inner2.test_round_trace.get() {
                    target.record(test_round_trace::Phase::Selected, test_round_trace::Cause::Manual, scope.counts());
                }
                self.rt.block_on(async move { inner2.round_with(&scope, None, false).await });
                Ok(json!({}))
            }
            #[cfg(feature = "test-hooks")]
            "test_file_tags" => {
                let id = s("id").ok_or_else(|| anyhow!("id is required"))?;
                let tags = inner.store.raw().tags_with_prefix(format!("f/{id}/").as_bytes())?;
                Ok(json!({"count": tags.len()}))
            }
            #[cfg(feature = "test-hooks")]
            "test_view" => {
                // What `peer` gets as this device's whole file list (today's request), without counters on its entries.
                let peer = s("peer").ok_or_else(|| anyhow!("peer is required"))?;
                Ok(serde_json::to_value(inner.our_index_for(&peer))?)
            }
            #[cfg(feature = "test-hooks")]
            "test_summary" => {
                let peer = s("peer").ok_or_else(|| anyhow!("peer is required"))?;
                Ok(serde_json::to_value(inner.index_for(&peer, false))?)
            }
            #[cfg(feature = "test-hooks")]
            "test_diff" => {
                let peer = s("peer").ok_or_else(|| anyhow!("peer is required"))?;
                let bytes = serde_json::to_vec(&args["ask"])?;
                Ok(serde_json::from_slice(&inner.diff_answer(&peer, &bytes))?)
            }
            #[cfg(feature = "test-hooks")]
            "test_group_exchange" => Ok(json!(inner.group_exchange)),
            #[cfg(feature = "test-hooks")]
            "test_linked_wire" => {
                let peer = s("peer").ok_or_else(|| anyhow!("peer is required"))?;
                match s("what").as_deref() {
                    Some("list" | "summary") => {
                        let mut reply = inner.index_for(&peer, args["what"] == "list");
                        // Pin the environment-dependent field, preserving its wire representation.
                        reply.free_bytes = Some(123_456);
                        Ok(Value::String(serde_json::to_string(&reply)?))
                    }
                    Some("diff") => {
                        let ask = serde_json::to_vec(&args["ask"])?;
                        Ok(Value::String(String::from_utf8(inner.diff_answer(&peer, &ask))?))
                    }
                    Some("secrets") => {
                        let bytes = self.rt.block_on(inner.clone().answer(peer, Ask::Secrets));
                        Ok(Value::String(String::from_utf8(bytes)?))
                    }
                    _ => bail!("expected list, summary, diff or secrets"),
                }
            }
            #[cfg(feature = "test-hooks")]
            "test_mirror" => {
                let (peer, share) = (s("peer").ok_or_else(|| anyhow!("peer is required"))?, s("share").ok_or_else(|| anyhow!("share is required"))?);
                Ok(serde_json::to_value(inner.load_mirror(&peer, &share))?)
            }
            #[cfg(feature = "test-hooks")]
            "test_asked" => Ok(json!({
                "summary": inner.asked_summary.load(Ordering::Relaxed),
                "diff": inner.asked_diff.load(Ordering::Relaxed),
                "full": inner.asked_full.load(Ordering::Relaxed),
                "notice_sent": inner.notice_sent.load(Ordering::Relaxed),
                "notice_got": inner.notice_got.load(Ordering::Relaxed),
                "entries": inner.asked_entries.load(Ordering::Relaxed),
                "refused_cap": inner.refused_cap.load(Ordering::Relaxed),
                "inline_ok": inner.inline_ok.load(Ordering::Relaxed),
                "inline_bad": inner.inline_bad.load(Ordering::Relaxed),
            })),
            #[cfg(feature = "test-hooks")]
            "test_resume" => {
                // The resume watcher: when it started rounds (ms since 1970), and the hold it now waits for `peer`.
                let peer = s("peer").unwrap_or_default();
                let fires = inner.resume_fires.lock().unwrap().clone();
                Ok(json!({"fires": fires.iter().map(|f| f.0).collect::<Vec<_>>(), "why": fires.iter().map(|f| f.1).collect::<Vec<_>>(), "cancels": fires.iter().map(|f| f.2).collect::<Vec<_>>(), "hold_ms": inner.resume_hold_for(&peer).as_millis() as u64}))
            }
            #[cfg(feature = "test-hooks")]
            "test_relink" => {
                // The link to `peer` drops; the next request makes a new one.
                inner.net.test_relink(&s("peer").ok_or_else(|| anyhow!("peer is required"))?);
                Ok(json!({}))
            }
            #[cfg(feature = "test-hooks")]
            "test_set_rank" => {
                // The entry point `entry` counts as `rank` (Wi-Fi 3, TCP 2, Bluetooth 1) for which interface a link should be on.
                let entry = s("entry").ok_or_else(|| anyhow!("entry is required"))?;
                let rank = args.get("rank").and_then(|v| v.as_u64()).ok_or_else(|| anyhow!("rank is required"))?;
                inner.net.test_set_rank(&entry, rank as u8);
                Ok(json!({}))
            }
            #[cfg(feature = "test-hooks")]
            "test_attach_iface" => {
                inner.net.test_attach_iface();
                Ok(json!({}))
            }
            #[cfg(feature = "test-hooks")]
            "test_route_hops" => {
                // The hops the routing table gives for a Reticulum destination (hex); null when there is no route.
                let dest = s("dest").ok_or_else(|| anyhow!("dest is required"))?;
                let net = inner.net.clone();
                Ok(json!({"hops": self.rt.block_on(async move { net.test_route_hops(&dest).await })}))
            }
            #[cfg(feature = "test-hooks")]
            "test_not_found" => {
                // The "not found" answers this device has taken, the (device, file) answers it remembers, and the files it no longer offers.
                Ok(json!({"taken": inner.not_found_taken.load(Ordering::Relaxed), "remembered": inner.missing.lock().unwrap().len(), "unreadable": inner.unreadable.lock().unwrap().len()}))
            }
            #[cfg(feature = "test-hooks")]
            "test_quiet" => {
                let peer = s("peer").ok_or_else(|| anyhow!("peer is required"))?;
                Ok(json!({"quiet": inner.quiet_peer(&peer)}))
            }
            #[cfg(feature = "test-hooks")]
            "test_ask" => {
                // `peer` asked for this device's list: whether that woke a round (the rate limit counts as it does for a real ask).
                let peer = s("peer").ok_or_else(|| anyhow!("peer is required"))?;
                Ok(json!({"wakes": inner.asked_wakes(&peer)}))
            }
            #[cfg(feature = "test-hooks")]
            "test_skew_code_clock" => {
                inner.code_skew_ms.store(args.get("ms").and_then(|v| v.as_u64()).unwrap_or(0), Ordering::Relaxed);
                Ok(json!({}))
            }
            #[cfg(feature = "test-hooks")]
            "test_pair_short_raw" => {
                // A short pairing request as written by the caller (to try what a real device would not send).
                let body = serde_json::to_vec(args.get("body").unwrap_or(&Value::Null))?;
                let inner2 = inner.clone();
                let reply = self.rt.block_on(async move { Serve::pair_short(inner2, body).await });
                Ok(serde_json::from_slice(&reply)?)
            }
            "link_code" => Err(LinkFailure::NoReticulum.into()),
            "link" => {
                let (dest, secret) = decode_any(&s("code").ok_or_else(|| anyhow!("code is required"))?)?;
                self.link_short(dest, secret)
            }
            // Nearby linking (Android, Linux and iOS, with Reticulum on): the app drives it with these five calls and polls the
            // list and the state while its link-code page is open.
            "pairing_open" => {
                let (name, kind) = inner.nearby_self();
                let net = inner.net.clone();
                let single_link = args["single_link"] == true;
                let group_invites_only = args["group_invites_only"] == true;
                self.rt.block_on(async move { net.pairing_open(name, kind, single_link, group_invites_only).await })?;
                Ok(json!({}))
            }
            #[cfg(feature = "test-hooks")]
            "test_skew_clock" => {
                inner.net.skew_clock(args.get("ms").and_then(|v| v.as_u64()).unwrap_or(0));
                Ok(json!({}))
            }
            "pairing_close" => {
                let net = inner.net.clone();
                self.rt.block_on(async move { net.pairing_close().await });
                Ok(json!({}))
            }
            "nearby_list" => Ok(inner.net.nearby_list()),
            "nearby_state" => Ok(inner.net.nearby_state()),
            "nearby_link" => {
                let id = s("id").ok_or_else(|| anyhow!("id is required"))?;
                let (name, kind) = inner.nearby_self();
                let net = inner.net.clone();
                self.rt.block_on(async move { net.nearby_link(id, name, kind).await })?;
                Ok(json!({}))
            }
            "nearby_answer" => {
                let ok = args.get("ok").and_then(|v| v.as_bool()).ok_or_else(|| anyhow!("ok is required"))?;
                let net = inner.net.clone();
                self.rt.block_on(async move { net.nearby_answer(ok).await })?;
                Ok(json!({}))
            }
            "unlink" => {
                let id = s("peer").ok_or_else(|| anyhow!("peer is required"))?;
                inner.remove_device(&id)?;
                Ok(json!({"ok": true}))
            }
            "set_link" => {
                // What the two devices keep about their link (see Link), set here now: the other device takes it from the next
                // file list it gets, so both end up the same.
                let id = s("peer").ok_or_else(|| anyhow!("peer is required"))?;
                let v = args.get("link").cloned().filter(|v| v.is_object()).ok_or_else(|| anyhow!("link must be an object"))?;
                let t = {
                    let mut sv = inner.saved.lock().unwrap();
                    let p = sv.peers.iter_mut().find(|p| p.id == id).ok_or_else(|| anyhow!("that device is not linked"))?;
                    if args.get("if_link").is_some_and(|expected| {
                        expected["linked"] != json!(p.linked)
                            || expected["link_t"] != json!(p.link.as_ref().map(|l| l.t))
                            || expected["link"] != json!(p.link.as_ref().map(|l| &l.v))
                    }) {
                        bail!("the link changed; reload its settings and try again");
                    }
                    let t = now_ms().max(p.link.as_ref().map(|l| l.t + 1).unwrap_or(0));
                    p.link = Some(Link { v, t });
                    t
                };
                inner.save()?;
                inner.wake.notify_one();
                Ok(json!({"ok": true, "t": t}))
            }
            "set_share_with" => {
                // Which link kinds a share is kept with from now on (null: every linked device). See Config::with.
                let id = s("id").ok_or_else(|| anyhow!("id is required"))?;
                let modes = match args.get("with") {
                    None | Some(Value::Null) => None,
                    Some(Value::Array(a)) => Some(a.iter().filter_map(|v| v.as_str().map(String::from)).collect::<Vec<_>>()),
                    Some(_) => bail!("with must be a list of link kinds or null"),
                };
                let _update = inner.linked_offer_updates.lock().unwrap();
                {
                    let mut offers = inner.linked_offers.lock().unwrap();
                    let mut with = inner.with.lock().unwrap();
                    match &modes {
                        Some(modes) => { with.insert(id.clone(), modes.clone()); }
                        None => { with.remove(&id); }
                    }
                    if let Some(view) = offers.get_mut(&id) {
                        view.modes = modes;
                    }
                }
                inner.wake.notify_one();
                Ok(json!({"ok": true}))
            }
            "set_secrets" => {
                // The secrets for one linked device ({name: value}; empty: none). Kept in memory only, never written by the
                // engine, and sent only to that device when it asks (it is told they changed with this device's file list).
                let id = s("peer").ok_or_else(|| anyhow!("peer is required"))?;
                if !inner.saved.lock().unwrap().peers.iter().any(|p| p.id == id) {
                    bail!("that device is not linked");
                }
                let mut m = BTreeMap::new();
                match args.get("secrets") {
                    None | Some(Value::Null) => {}
                    Some(Value::Object(o)) => {
                        for (k, v) in o {
                            let v = v.as_str().ok_or_else(|| anyhow!("each secret must be a string"))?;
                            m.insert(k.clone(), v.to_string());
                        }
                    }
                    Some(_) => bail!("secrets must be an object"),
                }
                let changed = {
                    let mut sec = inner.secrets.lock().unwrap();
                    let was = sec.get(&id).cloned().unwrap_or_default();
                    if m.is_empty() {
                        sec.remove(&id);
                    } else {
                        sec.insert(id, m.clone());
                    }
                    was != m
                };
                if changed {
                    inner.wake.notify_one();
                }
                Ok(json!({"ok": true}))
            }
            "take_secrets" => {
                // The secrets linked devices sent since the last call, by device, handed over once (the app keeps them in the
                // phone's secure storage); the engine keeps only their digest.
                let mut out = serde_json::Map::new();
                for (peer, (_, m)) in inner.received.lock().unwrap().iter_mut() {
                    if let Some(m) = m.take() {
                        out.insert(peer.clone(), json!(m));
                    }
                }
                Ok(json!({"secrets": out}))
            }
            "share_add" => {
                let path = PathBuf::from(s("path").ok_or_else(|| anyhow!("path is required"))?);
                if !path.is_dir() {
                    bail!("{} is not a folder", path.display());
                }
                let name = s("name").unwrap_or_else(|| path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| "Shared".into()));
                let id = s("id").unwrap_or_else(|| token()[..13].to_lowercase());
                inner.upsert_share(&id, name, path)?;
                inner.wake.notify_one();
                Ok(json!({"ok": true, "id": id}))
            }
            "share_join" => {
                // An offered share: same id, into a folder of this device's choosing.
                let id = s("id").ok_or_else(|| anyhow!("id is required"))?;
                let path = PathBuf::from(s("path").ok_or_else(|| anyhow!("path is required"))?);
                inner.circles.protect_root(&path)?;
                std::fs::create_dir_all(&path)?;
                let name = s("name")
                    .or_else(|| {
                        let run = inner.run.lock().unwrap();
                        run.peers.values().filter_map(|p| p.index.as_ref()).flat_map(|i| i.shares.iter()).find(|x| x.id == id).map(|x| x.name.clone())
                    })
                    .unwrap_or_else(|| "Shared".into());
                inner.upsert_share(&id, name, path)?;
                inner.wake.notify_one();
                Ok(json!({"ok": true}))
            }
            "set_only" => {
                // What this device fetches of a share from now on (null: everything). Deletes kept here under paths it starts
                // fetching again are forgotten, so what it lists comes back (a source added again gets its snapshots again).
                let id = s("id").ok_or_else(|| anyhow!("id is required"))?;
                let new: Option<Vec<String>> = match args.get("only") {
                    None | Some(Value::Null) => None,
                    Some(Value::Array(a)) => Some(a.iter().filter_map(|v| v.as_str().map(String::from)).collect()),
                    Some(_) => bail!("only must be a list of patterns or null"),
                };
                let was = inner.only.lock().unwrap().get(&id).cloned();
                let now_wanted = |p: &str| new.as_ref().map(|n| excluded(n, p)).unwrap_or(true);
                let was_wanted = |p: &str| was.as_ref().map(|n| excluded(n, p)).unwrap_or(true);
                // The index is only read here: the next round forgets these deletes inside its own rescan, so a round that is
                // running now cannot store its copy of the index over the change (it did, now and then, and they never came back).
                let idx = inner.load_index(&id);
                let back: Vec<String> = idx
                    .files
                    .iter()
                    .filter(|(p, e)| e.deleted && inner.delete_stays_here(&id, p) && now_wanted(p) && !was_wanted(p))
                    .map(|(p, _)| p.clone())
                    .collect();
                if !back.is_empty() {
                    inner.refetch.lock().unwrap().entry(id.clone()).or_default().extend(back.iter().cloned());
                }
                {
                    let mut only = inner.only.lock().unwrap();
                    match new {
                        Some(n) => only.insert(id.clone(), n),
                        None => only.remove(&id),
                    };
                }
                inner.wake.notify_one();
                Ok(json!({"ok": true, "fetchable_again": back.len()}))
            }
            "set_never_fetch" => {
                // What this device never fetches of a share from now on, on top of what it fetches (null or []: nothing more).
                let id = s("id").ok_or_else(|| anyhow!("id is required"))?;
                let list: Vec<String> = match args.get("never_fetch") {
                    None | Some(Value::Null) => Vec::new(),
                    Some(Value::Array(a)) => a.iter().filter_map(|v| v.as_str().map(String::from)).collect(),
                    Some(_) => bail!("never_fetch must be a list of patterns or null"),
                };
                {
                    let mut nf = inner.never_fetch.lock().unwrap();
                    if list.is_empty() {
                        nf.remove(&id);
                    } else {
                        nf.insert(id.clone(), list);
                    }
                }
                inner.wake.notify_one();
                Ok(json!({"ok": true}))
            }
            "share_remove" => {
                // Stops sharing; the files stay where they are. `keep_history` (bool, default false) keeps the share's index, its
                // seen file and its store tags, so adding the same id again later picks its history up: a kind switched off and
                // on again then tells an edit or a delete made meanwhile from a file it never had. Without it (a share retired
                // for good) all of that is deleted.
                let id = s("id").ok_or_else(|| anyhow!("id is required"))?;
                let keep = args.get("keep_history").and_then(|v| v.as_bool()).unwrap_or(false);
                let lock = inner.share_write_lock(&id);
                let _write = lock.lock().unwrap();
                let update = inner.linked_offer_updates.lock().unwrap();
                let (detached, reconciled) = {
                    let mut saved = inner.saved.lock().unwrap();
                    let folder = circles::Folder::from_share(&id);
                    let mut reconciled = Ok(());
                    if inner.group_exchange {
                        if let Some(folder) = folder.filter(|folder| inner.circles.has_linked_group_items(*folder)) {
                            if let Some(share) = saved.shares.iter().find(|share| share.id == id) {
                                // Preserve the last accepted linked version of
                                // overlapping items before removing the index.
                                reconciled = inner.circles.observe_linked(
                                    folder, &share.path, &inner.load_index(&id), &inner.view_inputs(&id),
                                );
                            }
                        }
                    }
                    saved.shares.retain(|x| x.id != id);
                    write_saved(&inner.saved_path(), &saved)?;
                    (folder.map(|folder| inner.circles.detach_linked(folder)), reconciled)
                };
                if let Err(error) = reconciled {
                    inner.note(format!("Could not reconcile the linked copy of {id}: {error:#}"));
                }
                if let Some(Err(e)) = detached {
                    inner.note(format!("Could not turn off the linked catalogue view of {id}: {e:#}"));
                }
                inner.linked_offers.lock().unwrap().remove(&id);
                if keep {
                    return Ok(json!({"ok": true}));
                }
                let _ = std::fs::remove_file(inner.index_path(&id));
                let _ = std::fs::remove_file(inner.seen_path(&id));
                let _ = std::fs::remove_file(inner.writes_path(&id));
                let _ = std::fs::remove_file(inner.moved_path(&id));
                drop(update);
                inner.remove_share_tags(&id);
                Ok(json!({"ok": true}))
            }
            "sync_now" => {
                // Join an equivalent or broader round already in progress. A new request for all shares wakes the regular
                // loop. Wait only for metadata and only until the contact deadline.
                let list = |k: &str| -> Result<Option<Vec<String>>> {
                    match args.get(k) {
                        None | Some(Value::Null) => Ok(None),
                        Some(Value::Array(a)) => Ok(Some(a.iter().filter_map(|v| v.as_str().map(String::from)).collect())),
                        Some(_) => bail!("{k} must be a list"),
                    }
                };
                let scope = Scope { peer: s("peer"), shares: list("shares")?.or_else(|| s("share").map(|x| vec![x])), paths: list("paths")?, ..Scope::default() };
                {
                    let sv = inner.saved.lock().unwrap();
                    if let Some(p) = &scope.peer {
                        if !sv.peers.iter().any(|x| x.id == *p) {
                            bail!("that device is not linked");
                        }
                    }
                    for id in scope.shares.iter().flatten() {
                        if !sv.shares.iter().any(|x| x.id == *id) {
                            bail!("{id} is not shared");
                        }
                    }
                }
                Ok(self.request_sync(&scope, sync_request::WAIT))
            }
            "set_off" => {
                // What this device has switched off in a share from now on (null or []: nothing). Deletes made here under paths
                // switched on again are forgotten, so the copies the other devices kept come back.
                let id = s("id").ok_or_else(|| anyhow!("id is required"))?;
                let list: Vec<String> = match args.get("off") {
                    None | Some(Value::Null) => Vec::new(),
                    Some(Value::Array(a)) => a.iter().filter_map(|v| v.as_str().map(String::from)).collect(),
                    Some(_) => bail!("off must be a list of patterns or null"),
                };
                let _update = inner.linked_offer_updates.lock().unwrap();
                let mut inputs = inner.view_inputs(&id);
                let index = inner.load_index(&id);
                let back: Vec<String> = index.files
                    .iter()
                    .filter(|(p, e)| e.deleted && excluded(&inputs.off, p) && !excluded(&list, p))
                    .map(|(p, _)| p.clone())
                    .collect();
                if !back.is_empty() {
                    inner.refetch.lock().unwrap().entry(id.clone()).or_default().extend(back.iter().cloned());
                }
                inputs.off = list;
                let rebuilt = linked_offers(&index, &inputs);
                let previous = {
                    let mut offers = inner.linked_offers.lock().unwrap();
                    let mut off = inner.off.lock().unwrap();
                    if inputs.off.is_empty() {
                        off.remove(&id);
                    } else {
                        off.insert(id.clone(), inputs.off);
                    }
                    offers.get_mut(&id).map(|view| std::mem::replace(&mut view.files, rebuilt))
                };
                drop(previous);
                inner.wake.notify_one();
                Ok(json!({"ok": true, "fetchable_again": back.len()}))
            }
            "set_gate" => {
                // What a share offers from one folder, from now on: only the files in `allow` (see [`Config::send_gate`]); no `dir`
                // (or null) removes the gate. Receiving is never affected.
                let id = s("id").ok_or_else(|| anyhow!("id is required"))?;
                let dir = s("dir").unwrap_or_default();
                let allow: Vec<String> = match args.get("allow") {
                    None | Some(Value::Null) => Vec::new(),
                    Some(Value::Array(a)) => a.iter().filter_map(|v| v.as_str().map(String::from)).collect(),
                    Some(_) => bail!("allow must be a list of paths or null"),
                };
                let _update = inner.linked_offer_updates.lock().unwrap();
                let mut inputs = inner.view_inputs(&id);
                inputs.gate = (!dir.is_empty()).then_some(SendGate { dir, allow });
                let rebuilt = linked_offers(&inner.load_index(&id), &inputs);
                let previous = {
                    let mut offers = inner.linked_offers.lock().unwrap();
                    let mut g = inner.send_gate.lock().unwrap();
                    match inputs.gate {
                        Some(gate) => { g.insert(id.clone(), gate); }
                        None => { g.remove(&id); }
                    }
                    offers.get_mut(&id).map(|view| std::mem::replace(&mut view.files, rebuilt))
                };
                drop(previous);
                inner.wake.notify_one();
                Ok(json!({"ok": true}))
            }
            "share_file_versions" => {
                // Compare these times with the caller's current directory
                // listing. A received file's local mtime is its arrival time.
                let id = s("id").ok_or_else(|| anyhow!("id is required"))?;
                // Read the index, its local times and its write journal from the same share generation.
                let (linked, seen, writing, index) = {
                    let lock = inner.share_write_lock(&id);
                    let _read = lock.lock().unwrap();
                    let linked = {
                        let saved = inner.saved.lock().unwrap();
                        if !saved.shares.iter().any(|share| share.id == id) {
                            return Ok(json!({"files": {}, "writers": {}}));
                        }
                        saved.peers.iter().map(|peer| (peer.id.clone(), peer.name.clone())).collect::<BTreeMap<_, _>>()
                    };
                    (linked, inner.load_seen(&id), inner.load_writes(&id), inner.load_index(&id))
                };
                let mut writers = BTreeMap::new();
                let files: BTreeMap<_, _> = index.files.into_iter().filter_map(|(path, entry)| {
                    let (size, mtime) = *seen.get(&path)?;
                    if entry.deleted || size != entry.size || writing.contains_key(&path) {
                        return None;
                    }
                    if let Some(name) = linked.get(&entry.ver.by).filter(|_| path.starts_with("_deleted/")) {
                        writers.insert(path.clone(), (entry.ver.by, name));
                    }
                    Some((path, (entry.ver.at, mtime, size)))
                }).collect();
                Ok(json!({"files": files, "writers": writers}))
            }
            "share_items" => {
                // A share's items: its paths grouped by their first `depth` segments (a library's folder, a ZIM, a map layer's
                // file), with what this device holds of each and what each linked device offers, so the person can choose items
                // a device has not fetched yet.
                let id = s("id").ok_or_else(|| anyhow!("id is required"))?;
                let depth = args.get("depth").and_then(|v| v.as_u64()).unwrap_or(1).clamp(1, 16) as usize;
                let key = |p: &str| p.split('/').take(depth).collect::<Vec<_>>().join("/");
                #[derive(Default)]
                struct Item {
                    files: u64,
                    bytes: u64,
                    peers: BTreeMap<String, (u64, u64)>,
                }
                let saved = inner.saved.lock().unwrap().clone();
                let mut items: BTreeMap<String, Item> = BTreeMap::new();
                if saved.shares.iter().any(|x| x.id == id) {
                    for (p, e) in inner.load_index(&id).files.iter().filter(|(p, e)| !e.deleted && !excluded(inner.skip(&id), p)) {
                        let it = items.entry(key(p)).or_default();
                        it.files += 1;
                        it.bytes += e.size;
                    }
                }
                {
                    let run = inner.run.lock().unwrap();
                    for p in &saved.peers {
                        if !inner.shares_with(&id, &p.id) {
                            continue;
                        }
                        let Some(rs) = run.peers.get(&p.id).and_then(|st| st.index.as_ref()).and_then(|i| i.shares.iter().find(|x| x.id == id)) else {
                            continue;
                        };
                        for (path, e) in inner.without_excluded(&id, &rs.index).files.iter().filter(|(_, e)| !e.deleted) {
                            let c = items.entry(key(path)).or_default().peers.entry(p.id.clone()).or_default();
                            c.0 += 1;
                            c.1 += e.size;
                        }
                    }
                }
                let peer_name = |id: &str| saved.peers.iter().find(|p| p.id == id).map(|p| p.name.clone()).unwrap_or_default();
                let out: Vec<Value> = items
                    .iter()
                    .map(|(name, it)| {
                        let peers: Vec<Value> =
                            it.peers.iter().map(|(pid, (n, b))| json!({"peer": pid, "peer_name": peer_name(pid), "files": n, "bytes": b})).collect();
                        json!({"name": name, "files": it.files, "bytes": it.bytes, "peers": peers})
                    })
                    .collect();
                Ok(json!({"items": out}))
            }
            "set_peer_name" => {
                // What this device calls a linked device (its own name for itself stays its own).
                let id = s("peer").ok_or_else(|| anyhow!("peer is required"))?;
                let name = s("name").map(|n| n.trim().to_string()).filter(|n| !n.is_empty()).ok_or_else(|| anyhow!("name is required"))?;
                {
                    let mut sv = inner.saved.lock().unwrap();
                    let p = sv.peers.iter_mut().find(|p| p.id == id).ok_or_else(|| anyhow!("that device is not linked"))?;
                    p.name = name;
                }
                inner.save()?;
                Ok(json!({"ok": true}))
            }
            "entry_points" => {
                // The entry points (the rnsds the person entered), each with where it stands now. Never the passphrase: only whether
                // there is one.
                let status: HashMap<String, (&'static str, u64)> = inner.net.entry_status().into_iter().map(|e| (e.id, (e.state, e.checked))).collect();
                let mut list: Vec<entries::Record> = inner.entries.lock().unwrap().iter().filter(|r| !r.removed).cloned().collect();
                list.sort_by(|a, b| (a.host.to_lowercase(), a.port, &a.id).cmp(&(b.host.to_lowercase(), b.port, &b.id)));
                let out: Vec<Value> = list
                    .iter()
                    .map(|r| {
                        let (state, checked) = match (r.on, status.get(&r.id)) {
                            (false, _) => ("off", now_ms()),
                            (true, Some(s)) => *s,
                            (true, None) => ("not_running", now_ms()),
                        };
                        json!({
                            "id": r.id, "host": r.host, "port": r.port, "private": r.private, "network_name": r.network_name,
                            "has_passphrase": r.passphrase.is_some(), "builtin": r.id == entries::DEFAULT_ID, "on": r.on, "cap_bytes": r.cap_bytes, "t": r.t, "dev": r.dev,
                            "status": state, "checked": checked,
                        })
                    })
                    .collect();
                Ok(json!({"entries": out}))
            }
            "entry_point_set" => {
                // Adds an entry point (no `id`), or edits one (its `id`). Every field may be given; one left out stays as it was (a new
                // entry: on, no name, no passphrase, the default cap). A passphrase left out keeps the one saved.
                let id = s("id");
                if id.as_deref() == Some(entries::DEFAULT_ID) && ["host", "port", "private", "network_name", "passphrase"].iter().any(|k| args.get(*k).is_some_and(|v| !v.is_null())) {
                    bail!("The Cache relay can be turned off, but its address cannot be changed.");
                }
                let me = inner.me.clone();
                let id = inner.change_entries(|list| {
                    let have = match &id {
                        Some(i) => Some(list.iter().find(|r| r.id == *i && !r.removed).cloned().ok_or_else(|| anyhow!("There is no such entry point."))?),
                        None => None,
                    };
                    let text = |k: &str| -> Result<Option<Option<String>>> {
                        match args.get(k) {
                            None | Some(Value::Null) => Ok(None),
                            Some(Value::String(v)) => Ok(Some(Some(v.clone()).filter(|v| !v.is_empty()))),
                            Some(_) => bail!("{k} must be text"),
                        }
                    };
                    let host = match args.get("host") {
                        None | Some(Value::Null) => have.as_ref().map(|h| h.host.clone()).unwrap_or_default(),
                        Some(Value::String(h)) => h.trim().to_string(),
                        Some(_) => bail!("host must be text"),
                    };
                    let port: u32 = match args.get("port") {
                        None | Some(Value::Null) => have.as_ref().map(|h| h.port as u32).unwrap_or(0),
                        Some(v) => v.as_u64().map(|n| n.min(u32::MAX as u64) as u32).ok_or_else(|| anyhow!("The port has to be a number from 1 to 65535."))?,
                    };
                    let private = match args.get("private") {
                        None | Some(Value::Null) => have.as_ref().is_some_and(|h| h.private),
                        Some(Value::Bool(b)) => *b,
                        Some(_) => bail!("private must be true or false"),
                    };
                    let name = text("network_name")?.unwrap_or_else(|| have.as_ref().and_then(|h| h.network_name.clone()));
                    let pass = text("passphrase")?.unwrap_or_else(|| have.as_ref().and_then(|h| h.passphrase.clone()));
                    let (name, pass) = if private { (name, pass) } else { (None, None) };
                    entries::validate(&host, port, private, name.as_deref(), pass.as_deref()).map_err(|e| anyhow!(e))?;
                    let on = match args.get("on") {
                        None | Some(Value::Null) => have.as_ref().is_none_or(|h| h.on),
                        Some(Value::Bool(b)) => *b,
                        Some(_) => bail!("on must be true or false"),
                    };
                    let cap_bytes = match args.get("cap_bytes") {
                        None | Some(Value::Null) => have.as_ref().map(|h| h.cap_bytes).unwrap_or(entries::DEFAULT_CAP_BYTES),
                        Some(v) => v.as_u64().filter(|n| *n > 0).ok_or_else(|| anyhow!("The file limit has to be a number of bytes above zero."))?,
                    };
                    let new_id = have.as_ref().map(|h| h.id.clone()).unwrap_or_else(entries::new_id);
                    let same = |r: &entries::Record| !r.removed && r.id != new_id && r.port as u32 == port && r.host.eq_ignore_ascii_case(&host);
                    if list.iter().any(same) {
                        bail!("That entry point is already in your list.");
                    }
                    // Later than anything this id has had here, so the change always wins over the one it follows.
                    let t = list.iter().find(|r| r.id == new_id).map(|r| r.t + 1).unwrap_or(0).max(now_ms());
                    let rec = entries::Record { id: new_id.clone(), removed: false, host, port: port as u16, private, network_name: name, passphrase: pass, on, cap_bytes, t, dev: me };
                    list.retain(|r| r.id != new_id);
                    list.push(rec);
                    Ok(new_id)
                })?;
                Ok(json!({"ok": true, "id": id}))
            }
            "entry_point_on" => {
                let id = s("id").ok_or_else(|| anyhow!("id is required"))?;
                let on = args.get("on").and_then(|v| v.as_bool()).ok_or_else(|| anyhow!("on is required"))?;
                let me = inner.me.clone();
                inner.change_entries(|list| {
                    let r = list.iter_mut().find(|r| r.id == id && !r.removed).ok_or_else(|| anyhow!("There is no such entry point."))?;
                    if r.on != on {
                        r.on = on;
                        r.t = (r.t + 1).max(now_ms());
                        r.dev = me;
                    }
                    Ok(())
                })?;
                Ok(json!({"ok": true}))
            }
            "entry_point_remove" => {
                // A removal is kept (60 days) so the devices that were away learn of it.
                let id = s("id").ok_or_else(|| anyhow!("id is required"))?;
                // The one Cache ships with is turned off, not removed: a removal would be forgotten after 60 days and a device
                // that still held it would bring it back.
                if id == entries::DEFAULT_ID {
                    bail!("The Cache relay can be turned off, but not removed.");
                }
                let me = inner.me.clone();
                inner.change_entries(|list| {
                    let r = list.iter_mut().find(|r| r.id == id && !r.removed).ok_or_else(|| anyhow!("There is no such entry point."))?;
                    *r = entries::Record::tombstone(&id, (r.t + 1).max(now_ms()), &me);
                    Ok(())
                })?;
                Ok(json!({"ok": true}))
            }
            #[cfg(feature = "test-hooks")]
            "test_answer_entries" => {
                // What this device answers when `peer` asks for its entry points.
                let peer = s("peer").ok_or_else(|| anyhow!("peer is required"))?;
                let inner2 = inner.clone();
                let reply = self.rt.block_on(async move { Serve::answer(inner2, peer, Ask::Entries).await });
                Ok(match serde_json::from_slice::<Value>(&reply) {
                    Ok(list) => json!({"refused": false, "list": list}),
                    Err(_) => json!({"refused": true}),
                })
            }
            "set_announce_location" => {
                let fix = match args.get("fix") {
                    Some(Value::Null) => None,
                    Some(Value::Object(f)) => {
                        let get = |key: &str| f.get(key).and_then(Value::as_f64).ok_or_else(|| anyhow!("invalid announcement location"));
                        let (lat, lon, accuracy) = (get("lat")?, get("lon")?, get("accuracy_m")?);
                        let at = f.get("at_ms").and_then(Value::as_u64).ok_or_else(|| anyhow!("invalid announcement location time"))?;
                        let now = now_ms();
                        if !lat.is_finite() || !lon.is_finite() || lat.abs() > 90.0 || lon.abs() > 180.0
                            || !accuracy.is_finite() || !(0.0..=50.0).contains(&accuracy) || at > now || now - at > 120_000 {
                            bail!("invalid announcement location");
                        }
                        Some((lat, lon, accuracy, at))
                    }
                    _ => bail!("announcement location fix is required"),
                };
                inner.net.announce_location(fix);
                Ok(json!({"ok": true}))
            }
            "set_relay" => {
                let on = args.get("on").and_then(|v| v.as_bool()).ok_or_else(|| anyhow!("on is required"))?;
                if inner.relay_for_others.load(Ordering::Relaxed) != on {
                    // The node starts again with or without its transport identity; links drop and come back.
                    self.rt.block_on(inner.net.set_relay(on))?;
                    inner.relay_for_others.store(on, Ordering::Relaxed);
                }
                Ok(json!({"ok": true, "relay": on}))
            }
            "cancel_startup" => {
                self.request_stop();
                Ok(json!({"ok": true}))
            }
            "set_policy" => {
                let mut deferred = self.deferred_workers.lock().unwrap();
                let network = args.get("network").and_then(|v| v.as_bool());
                if let Some(n) = network.filter(|_| deferred.is_none()) {
                    if inner.network.swap(n,Ordering::Relaxed)!=n {inner.note_network_change();inner.recheck_routes(true);}
                }
                if let Some(m) = args.get("metered").and_then(|v| v.as_bool()) {
                    // The network layer is told first, so a `network_changed` or a round that follows sees the new class.
                    inner.net.set_metered(m);
                    if inner.metered.swap(m, Ordering::Relaxed) != m {
                        // What was held (or let through) for the old class is looked at again now.
                        inner.note_network_change();
                    }
                }
                if let Some(ip) = args.get("ip_network").and_then(|v| v.as_bool()) {
                    if inner.net.ip_allowed()!=ip {
                        inner.note_network_change();
                        let deadline=tokio::time::Instant::now()+Duration::from_secs(28);
                        let epoch=inner.prepare_route_check(true);
                        self.rt.block_on(inner.net.set_ip_allowed(ip))?;
                        inner.launch_route_check(epoch,deadline,true);
                    }
                }
                if let Some(r) = args.get("reserve_bytes").and_then(|v| v.as_u64()) {
                    inner.reserve.store(r, Ordering::Relaxed);
                }
                if let Some(every) = *deferred {
                    if network == Some(true) {
                        let deadline = self.network_start_deadline;
                        let check = || {
                            check_startup_deadline(deadline)?;
                            if inner.stop.load(Ordering::Relaxed) {
                                return Err(StartupFailure::Cancelled);
                            }
                            Ok(())
                        };
                        check()?;
                        #[cfg(any(target_os = "linux", target_os = "android", target_os = "ios"))]
                        {
                            let carrier = inner.deferred_carrier.lock().unwrap().take();
                            if let Some(carrier) = carrier {
                                if let Err(e) = self.rt.block_on(carrier.start(inner, deadline)) {
                                    if e.is::<StartupFailure>() {
                                        self.rt.block_on(inner.net.shutdown());
                                        return Err(e);
                                    }
                                    inner.note(format!("Reticulum did not start: {e:#}"));
                                }
                            }
                        }
                        if let Err(e) = check() {
                            self.rt.block_on(inner.net.shutdown());
                            return Err(e.into());
                        }
                        inner.network.store(true, Ordering::Relaxed);
                        inner.resume_code_announcements();
                        self.start_sync_workers(every);
                        *deferred = None;
                        self.network_start_pending.store(false, Ordering::Release);
                    }
                    return Ok(json!({"ok": true}));
                }
                inner.wake.notify_one();
                Ok(json!({"ok": true}))
            }
            "network_changed" => {
                // The phone moved between Wi-Fi and mobile data: find new paths at once.
                inner.note_network_change();
                inner.recheck_routes(true);
                inner.wake.notify_one();
                Ok(json!({"ok": true}))
            }
            _ => bail!("unknown method {method}"),
        }
    }

    fn status(&self) -> Value {
        let inner = &self.inner;
        let saved = inner.saved.lock().unwrap().clone();
        let run = inner.run.lock().unwrap();
        let joined: HashSet<&str> = saved.shares.iter().map(|s| s.id.as_str()).collect();
        let mut offers = Vec::new();
        let peers: Vec<Value> = saved
            .peers
            .iter()
            .map(|p| {
                let st = run.peers.get(&p.id).cloned().unwrap_or_default();
                if let Some(idx) = &st.index {
                    for sh in &idx.shares {
                        if !joined.contains(sh.id.as_str()) && inner.shares_with(&sh.id, &p.id) {
                            let offered = inner.without_excluded(&sh.id, &sh.index);
                            let live = offered.files.values().filter(|e| !e.deleted);
                            let (n, b) = live.fold((0u64, 0u64), |(n, b), e| (n + 1, b + e.size));
                            offers.push(json!({"peer": p.id, "peer_name": p.name, "id": sh.id, "name": sh.name, "files": n, "bytes": b}));
                        }
                    }
                }
                let free = st.index.as_ref().and_then(|i| i.free_bytes);
                json!({
                    "id": p.id, "name": p.name, "linked": p.linked, "last_seen": st.last_seen.or(p.last_seen), "via": inner.net.current_via(&p.id).or_else(|| if st.connection_state==ConnectionState::Idle {st.via.clone().or(p.via.clone())} else {st.via.clone()}), "live": st.connection_state==ConnectionState::Connected && st.last_seen.is_some(), "error": st.error,
                    "rns_dest": p.rns.as_ref().map(|rns| rns.dest.as_str()),
                    "connection_state":st.connection_state,
                    "last_inbound_ms":st.inbound_seen,"inbound_via":st.inbound_via,
                    "recovery_late":st.recovery_late,"recovery_elapsed_ms":st.recovery_elapsed_ms,
                    "free_bytes": free,
                    "link": p.link.as_ref().map(|l| l.v.clone()), "link_t": p.link.as_ref().map(|l| l.t),
                    "link_known": st.index.as_ref().map(|i| i.links).unwrap_or(false),
                    "unconfirmed": p.unconfirmed,
                    "fetching": inner.fetching_by(&p.id, st.index.as_ref(), st.index_received_at),
                    // How the link to it is judged now (fast, medium or slow).
                    "speed": inner.net.speed(&p.id).as_str(),
                })
            })
            .collect();
        let shares: Vec<Value> = saved
            .shares
            .iter()
            .map(|sh| {
                let idx = inner.load_index(&sh.id);
                let live: Vec<&Entry> = idx.files.values().filter(|e| !e.deleted).collect();
                // What linked devices have that this one does not yet.
                let mut pending = 0u64;
                let mut pending_bytes = 0u64;
                for (pid, st) in run.peers.iter() {
                    if !inner.shares_with(&sh.id, pid) {
                        continue;
                    }
                    if let Some(rs) = st.index.as_ref().and_then(|i| i.shares.iter().find(|x| x.id == sh.id)) {
                        for a in inner.merge_from(&sh.id, &inner.remote_view(&sh.id, &rs.index), pid) {
                            if let Action::Fetch { entry, .. } = a {
                                pending += 1;
                                pending_bytes += entry.size;
                            }
                        }
                    }
                }
                json!({
                    "id": sh.id, "name": sh.name, "path": sh.path,
                    "files": live.len(), "bytes": live.iter().map(|e| e.size).sum::<u64>(),
                    // A same-size edit or rename changes the index without changing its totals. Keep the epoch too:
                    // counters can repeat after a share is removed/recreated. A string preserves the full u64 in browsers.
                    "revision": format!("{}:{}", idx.epoch, idx.counter),
                    "pending_files": pending, "pending_bytes": pending_bytes,
                    "only": inner.only.lock().unwrap().get(&sh.id).cloned(),
                    "never_fetch": inner.never_fetch.lock().unwrap().get(&sh.id).cloned(),
                    "off": inner.off.lock().unwrap().get(&sh.id).cloned(),
                    "with": inner.with.lock().unwrap().get(&sh.id).cloned(),
                })
            })
            .collect();
        // What a link's class holds back (engine field only; the wording on the device row is part 4): files and whole lists.
        let waiting_cap = inner.waiting_cap.lock().unwrap().clone();
        let waiting: Vec<Value> = inner
            .waiting
            .lock()
            .unwrap()
            .iter()
            .map(|((peer, share, path), size)| {
                let reason = if waiting_cap.contains(&(peer.clone(), share.clone(), path.clone())) { WAITING_FOR_WIFI } else { WAITING_FOR_FASTER };
                let peer_name = saved.peers.iter().find(|p| p.id == *peer).map(|p| p.name.clone());
                let share_name = saved.shares.iter().find(|s| s.id == *share).map(|s| s.name.clone());
                json!({
                    "peer": peer, "peer_name": peer_name, "share_id": share, "share": share_name, "path": path,
                    "what": if path.is_empty() { "list" } else { "file" }, "size": size, "reason": reason,
                })
            })
            .collect();
        let showing_code = {
            let now = inner.code_now();
            inner.short.lock().unwrap().as_ref().filter(|c| c.expires_ms > now).map(|c| (c.expires_ms - now) / 1000)
        };
        let mut status = json!({
            "id": inner.me,
            "name": saved.name,
            "network": inner.network.load(Ordering::Relaxed),
            "ip_network": inner.net.ip_allowed(),
            "metered": inner.metered.load(Ordering::Relaxed),
            "relay": inner.relay_for_others.load(Ordering::Relaxed),
            "reserve_bytes": inner.reserve.load(Ordering::Relaxed),
            "free_bytes": Inner::free_bytes(&inner.dir),
            "showing_code": showing_code,
            "peers": peers,
            "shares": shares,
            "offers": offers,
            "groups_rev": inner.groups.groups_rev(),
            "groups_off": inner.groups.is_off(),
            "positions_rev": inner.groups.positions_rev(),
            "transfer": run.transfer,
            "waiting": waiting,
            "paused": run.paused,
            "store_move": inner.store_move.lock().unwrap().map(|(done, total)| json!({"done": done, "total": total})),
            "rounds": run.rounds,
            "last_round": run.last_round,
            "log": run.log.iter().rev().take(50).map(|note| {
                let mut row = json!({"at": note.at, "text": note.text});
                if let Some(key) = &note.recovery_key { row["recoveryKey"] = json!(key); }
                if note.restored_locally { row["restored_locally"] = json!(true); }
                row
            }).collect::<Vec<_>>(),
        });
        if inner.group_exchange {
            let revision = inner.circles.notebook_revision.load(Ordering::Relaxed);
            status["group_notebooks_rev"] = json!(format!("{}:{revision}", inner.groups.groups_rev()));
        }
        status
    }

    /// Stop new work and wake admitted calls so an owner can drain them.
    pub fn request_stop(&self) {
        self.inner.stop.store(true, Ordering::Relaxed);
        self.inner.startup_stop.notify_one();
        self.inner.round_reports.lock().unwrap_or_else(|e| e.into_inner()).stopped();
        if let Some(task) = self.inner.route_task.lock().unwrap_or_else(|e| e.into_inner()).take() {
            task.abort();
        }
        self.inner.connector_changed.notify_waiters();
        self.inner.connector_wake.notify_one();
        self.inner.wake.notify_one();
        self.inner.notice_wake.notify_one();
        self.inner.circles.group_wake.notify_one();
    }

    /// Stops the rounds, closes connections and flushes the store.
    pub fn close(self) {
        self.inner.positions_flush(true);
        self.request_stop();
        let net = self.inner.net.clone();
        let store = self.inner.store.clone();
        self.rt.block_on(async move {
            net.shutdown().await;
            let _ = store.shutdown().await;
        });
    }
}


#[cfg(test)]
mod resume_backoff_tests {
    use super::*;

    const S: fn(u64) -> Duration = Duration::from_secs;

    /// The test clock is the schedule itself: each retry's gap is the hold after the slow cancels so far (the real constants: a 30 s
    /// hold and a 5 s look, so the gaps are about 35 s, 65 s, 125 s ... up to 10 min and a look).
    #[test]
    fn the_hold_doubles_with_each_slow_cancel_and_stops_at_the_cap() {
        let holds: Vec<Duration> = (0..8).map(|n| backoff_hold(S(30), n, S(600))).collect();
        assert_eq!(holds, [S(30), S(60), S(120), S(240), S(480), S(600), S(600), S(600)]);
        // No overflow however many in a row, and a base over the cap is held to it.
        assert_eq!(backoff_hold(S(30), 1000, S(600)), S(600));
        assert_eq!(backoff_hold(S(30), u32::MAX, S(600)), S(600));
        assert_eq!(backoff_hold(S(900), 0, S(600)), S(600));
    }
}

#[cfg(test)]
mod space_tests {
    use super::*;

    #[derive(Debug)]
    struct Wrapped(std::io::Error);
    impl std::fmt::Display for Wrapped {
        fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("could not export")
        }
    }
    impl std::error::Error for Wrapped {
        fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
            Some(&self.0)
        }
    }

    #[test]
    fn a_full_disk_is_told_from_other_errors() {
        assert!(is_no_space(&std::io::Error::from_raw_os_error(28)));
        assert!(is_no_space(&Wrapped(std::io::Error::from_raw_os_error(28))));
        assert!(!is_no_space(&std::io::Error::from_raw_os_error(13)));
        assert!(!is_no_space(&std::io::Error::new(std::io::ErrorKind::NotFound, "gone")));
    }

    #[test]
    fn checks_use_the_allowance_and_screens_the_free_figure() {
        // Off iPhone the two are the same statvfs figure; on iPhone the allowance can be larger, never smaller.
        let d = std::env::temp_dir();
        let (now, allowed) = (Inner::free_bytes(&d).unwrap(), Inner::allowed_bytes(&d).unwrap());
        assert!(allowed >= now.saturating_sub(1 << 20));
    }
}

#[cfg(test)]
mod link_merge_tests {
    use super::*;

    fn l(v: Value, t: u64) -> Link {
        Link { v, t }
    }
    fn answered(mode: &str, by: &str, at: u64, t: u64) -> Link {
        l(json!({"mode": mode, "from": by, "by": by, "at": at}), t)
    }

    #[test]
    fn an_answer_beats_the_pending_question() {
        let pending = new_link();
        let a = answered("send", "a", 100, 100);
        assert!(link_replaces(&pending, &a, "a", "b"));
        assert!(!link_replaces(&a, &pending, "b", "a"));
    }

    #[test]
    fn the_earlier_answer_wins_whatever_the_stamp() {
        let first = answered("send", "a", 100, 100);
        // b answered Off later but its record was stamped later too.
        let late = answered("off", "b", 200, 205);
        assert!(!link_replaces(&first, &late, "b", "a"));
        assert!(link_replaces(&late, &first, "a", "b"));
    }

    #[test]
    fn the_same_moment_goes_to_the_lower_id_and_both_agree() {
        let a = answered("send", "a", 100, 100);
        let b = answered("off", "b", 100, 101);
        assert!(!link_replaces(&a, &b, "b", "a"));
        assert!(link_replaces(&b, &a, "a", "b"));
    }

    #[test]
    fn a_later_change_to_the_same_answer_wins() {
        let a = answered("send", "a", 100, 100);
        let mut changed = answered("match", "a", 100, 300);
        changed.v["from"] = json!("b");
        assert!(link_replaces(&a, &changed, "a", "b"));
        assert!(!link_replaces(&changed, &a, "a", "b"));
    }

    #[test]
    fn records_with_no_answer_keep_the_later_stamp_rule() {
        let old = l(json!({"mode": "match"}), 5);
        let newer = l(json!({"mode": "off"}), 9);
        assert!(link_replaces(&old, &newer, "p", "m"));
        assert!(!link_replaces(&newer, &old, "p", "m"));
    }
}

#[cfg(test)]
mod peer_tests {
    use super::*;

    fn peer() -> Peer {
        Peer { id: "p".into(), name: "Android device".into(), linked: 1, link: None, last_seen: None, via: None, announced: Some("Android device".into()), unconfirmed: false, rns: None }
    }

    #[test]
    fn peer_status_reports_the_saved_reticulum_destination() {
        let dir = tempfile::tempdir().unwrap();
        let dest = "faa0566ae37f2cd8fe603ed22afb0187";
        let saved = json!({
            "name": "Desk",
            "peers": [
                {"id": "phone", "name": "Phone", "linked": 1, "rns": {"dest": dest}},
                {"id": "tablet", "name": "Tablet", "linked": 2},
            ],
        });
        std::fs::write(dir.path().join("sync.json"), serde_json::to_vec(&saved).unwrap()).unwrap();
        let cfg = serde_json::from_value(json!({"dir": dir.path(), "reticulum": false})).unwrap();
        let engine = SyncEngine::open(cfg).unwrap();
        let status = engine.call("status", &json!({})).unwrap();
        let peers = status["peers"].as_array().unwrap();
        let phone = peers.iter().find(|p| p["id"] == "phone").unwrap();
        let tablet = peers.iter().find(|p| p["id"] == "tablet").unwrap();
        assert_eq!(phone["rns_dest"], dest);
        assert_eq!(tablet.get("rns_dest"), Some(&Value::Null));
        engine.close();
    }

    #[test]
    fn last_seen_and_via_survive_a_save() {
        let mut p = peer();
        assert!(p.seen(1_000_000, "relay"));
        let back: Peer = serde_json::from_slice(&serde_json::to_vec(&p).unwrap()).unwrap();
        assert_eq!((back.last_seen, back.via.as_deref()), (Some(1_000_000), Some("relay")));
    }

    #[test]
    fn a_file_saved_before_last_seen_existed_loads_with_none() {
        let old = r#"{"name":"Me","peers":[{"id":"p","name":"Desk","linked":5}],"shares":[]}"#;
        let saved: Saved = serde_json::from_str(old).unwrap();
        let p = &saved.peers[0];
        assert_eq!((p.last_seen, p.via.clone(), p.announced.clone()), (None, None, None));
        // Nothing new is written for a device that never answered.
        assert!(!serde_json::to_string(p).unwrap().contains("last_seen"));
    }

    #[test]
    fn the_time_is_written_at_most_about_once_a_minute() {
        let mut p = peer();
        assert!(p.seen(1_000_000, "direct"), "the first time is written");
        assert!(!p.seen(1_000_000 + 59_999, "relay"), "not again within the minute");
        assert_eq!((p.last_seen, p.via.as_deref()), (Some(1_000_000), Some("direct")));
        assert!(p.seen(1_000_000 + 60_000, "relay"), "after the minute it is");
        assert_eq!((p.last_seen, p.via.as_deref()), (Some(1_060_000), Some("relay")));
        assert!(p.seen(500_000, "direct"), "a clock that went back does not stop it");
    }

    #[test]
    fn a_rename_on_the_other_device_is_taken() {
        let mut p = peer();
        assert!(!p.adopt_name("Android device"), "same name: nothing to write");
        assert!(p.adopt_name("Pixel nine"));
        assert_eq!(p.name, "Pixel nine");
        assert!(!p.adopt_name("Pixel nine"));
        assert!(!p.adopt_name("  "), "an empty name is ignored");
        assert_eq!(p.name, "Pixel nine");
    }

    #[test]
    fn a_name_set_here_stays_until_the_device_renames_itself() {
        let mut p = peer();
        p.name = "Kitchen tablet".into(); // Rename on this device
        assert!(!p.adopt_name("Android device"), "the device still calls itself what it did");
        assert_eq!(p.name, "Kitchen tablet");
        assert!(p.adopt_name("Pixel 9"));
        assert_eq!(p.name, "Pixel 9");
    }

    #[test]
    fn an_old_file_takes_the_name_the_device_announces() {
        let old = r#"{"id":"p","name":"Android device","linked":5}"#;
        let mut p: Peer = serde_json::from_str(old).unwrap();
        assert!(p.adopt_name("Pixel nine"));
        assert_eq!(p.name, "Pixel nine");
    }
}

#[cfg(test)]
mod link_code_tests {
    use super::*;

    fn kind(s: &str) -> Option<&'static str> {
        decode_any(s).err().as_ref().and_then(error_kind)
    }

    #[test]
    fn a_code_from_a_newer_cache_is_told_apart() {
        for s in ["CACHE2-ABCDEF", "cache3-abcdef", "  CACHE12-\nAB CD ", "CACHE2-", "CACHE99999999999999999999999-X"] {
            assert_eq!(kind(s), Some("link_code_newer"), "{s}");
        }
        assert_eq!(decode_any("CACHE2-ABC").unwrap_err().to_string(), "this link code is from a newer version of Cache");
    }

    #[test]
    fn a_cache1_code_is_from_an_older_cache() {
        for s in ["CACHE1-", "CACHE1-!!!!", "cache1-TESTCODE", "  CACHE1-\nAB CD "] {
            assert_eq!(kind(s), Some("link_code_older"), "{s}");
        }
        assert_eq!(decode_any("CACHE1-ABC").unwrap_err().to_string(), "This link code is from an older Cache; ask for a new one");
    }

    #[test]
    fn the_other_cases_keep_their_kinds() {
        for s in ["HELLO", "", "CACHE-ABC", "CACHE0-ABC", "CACHEX-ABC", "CACHE2ABC"] {
            assert_eq!(kind(s), Some("link_code_not_a_code"), "{s}");
        }
        assert_eq!(decode_any("HELLO").unwrap_err().to_string(), "this is not a Cache link code");
    }
}

#[cfg(test)]
mod startup_inventory_tests {
    use super::*;

    #[test]
    fn package_inventory_is_admitted_separately_from_the_roster() {
        let dir = tempfile::tempdir().unwrap();
        let cfg = serde_json::from_value(json!({
            "dir": dir.path(), "reticulum": false, "network": false, "defer_group_inventory": true
        })).unwrap();
        let engine = SyncEngine::open(cfg).unwrap();
        assert!(!engine.inner.group_inventory_ready.load(Ordering::Acquire));
        assert!(engine.call("groups", &json!({})).unwrap()["groups"].is_array());
        engine.call("start_group_inventory", &json!({})).unwrap();
        assert!(engine.inner.group_inventory_ready.load(Ordering::Acquire));
        engine.close();
    }

    #[test]
    fn package_index_registration_does_not_wait_for_the_linked_round() {
        let tmp = tempfile::tempdir().unwrap();
        let indexes = tmp.path().join("indexes");
        std::fs::create_dir(&indexes).unwrap();
        let engine = SyncEngine::open(serde_json::from_value(json!({
            "dir": tmp.path().join("sync"), "reticulum": false, "network": false,
            "group_only": true, "defer_group_inventory": true
        })).unwrap()).unwrap();
        let round = engine.rt.block_on(engine.inner.round.lock());
        let (sent, result) = std::sync::mpsc::channel();
        let response = std::thread::scope(|scope| {
            let engine = &engine;
            scope.spawn(move || {
                let reply = engine.call("group_set_package_indexes", &json!({"path": indexes, "sources": [], "rejected": []}));
                sent.send(reply).unwrap();
            });
            let response = result.recv_timeout(Duration::from_secs(5));
            drop(round);
            response
        });
        assert_eq!(response.unwrap().unwrap(), json!({"enabled": true, "ok": true}));
        assert!(!engine.inner.group_inventory_ready.load(Ordering::Acquire));
        assert!(engine.call("groups", &json!({})).unwrap()["groups"].is_array());
        engine.close();
    }
}

#[cfg(test)]
mod link_failure_tests {
    use super::*;

    #[test]
    fn link_failures_have_stable_kinds_and_keep_engine_messages() {
        for (failure, kind) in [
            (LinkFailure::NoReach, "link_no_reach"),
            (LinkFailure::NoReticulum, "link_no_reticulum"),
            (LinkFailure::CodeUsed, "link_code_used"),
            (LinkFailure::CodeWrong, "link_code_wrong"),
        ] {
            let error = anyhow::Error::new(failure);
            assert_eq!(error_kind(&error), Some(kind));
        }
        assert_eq!(LinkFailure::NoReticulum.to_string(), NO_RETICULUM);
        assert!(LinkFailure::NoReach.to_string().contains("Could not reach the other device"));
    }
}

#[cfg(test)]
mod short_code_tests {
    use super::*;

    #[test]
    fn a_short_code_reads_back_with_any_spelling() {
        let (dest, secret) = ([0xA5u8; 16], [1u8, 2, 3, 4, 5]);
        let code = encode_short(&dest, &secret);
        assert!(code.starts_with("CACHE-"));
        assert_eq!(code.matches('-').count(), 9);
        assert_eq!(code.replace('-', "").len(), "CACHE".len() + SHORT_LEN);
        for s in [code.clone(), code.to_lowercase(), format!("  {} ", code.replace('-', " ")), code.replace("CACHE-", "CACHE"), code.replace('-', "")] {
            assert_eq!(decode_any(&s).unwrap(), (dest, secret), "{s}");
        }
    }

    #[test]
    fn a_short_code_of_the_wrong_length_or_alphabet_is_not_a_code() {
        let code = encode_short(&[9; 16], &[7; 5]);
        for s in [code[..code.len() - 1].to_string(), format!("{code}A"), format!("CACHE-1{}", &code[7..]), "CACHE-".to_string(), "CACHE-!!!!".to_string()] {
            assert_eq!(decode_any(&s).err().as_ref().and_then(error_kind), Some("link_code_not_a_code"), "{s}");
        }
    }

    #[test]
    fn the_secret_compare() {
        assert!(ct_eq(&[1, 2, 3, 4, 5], &[1, 2, 3, 4, 5]));
        assert!(!ct_eq(&[1, 2, 3, 4, 5], &[1, 2, 3, 4, 6]));
        assert!(!ct_eq(&[1, 2, 3, 4, 5], &[1, 2, 3, 4]));
    }
}

#[cfg(test)]
mod former_tests {
    use super::*;

    #[test]
    fn a_closed_link_line_names_the_device_the_reason_and_what_is_known() {
        assert_eq!(
            link_closed_line("Pixel", "timeout (nothing heard on it for too long)", Some(44), Some(90)),
            "reticulum link to Pixel closed: timeout (nothing heard on it for too long) after 44 s (rtt 90 ms)"
        );
        assert_eq!(link_closed_line("Pixel", "closed by the other device", None, None), "reticulum link to Pixel closed: closed by the other device");
    }

    #[test]
    fn a_route_move_line_names_the_device_both_routes_and_what_taught_it() {
        assert_eq!(
            route_moved_line("Pixel", "rns2.example.org:4242", "rns1.example.org:4242", "an announce"),
            "reticulum route to Pixel now through rns2.example.org:4242 (was rns1.example.org:4242), from an announce"
        );
        assert_eq!(
            route_moved_line("Pixel", "Wi-Fi", "other", "a path response"),
            "reticulum route to Pixel now through Wi-Fi (was other), from a path response"
        );
    }

    #[test]
    fn the_link_event_lines_say_the_device_or_nothing() {
        assert_eq!(
            link_event_line(Some("Pixel"), "link to", "opened on Bluetooth, rtt 240 ms, opened by the other device"),
            "reticulum link to Pixel: opened on Bluetooth, rtt 240 ms, opened by the other device"
        );
        assert_eq!(
            link_event_line(Some("iPhone"), "move up to", "moved from Bluetooth to prns.cached.info:4242, rtt 80 ms"),
            "reticulum move up to iPhone: moved from Bluetooth to prns.cached.info:4242, rtt 80 ms"
        );
        assert_eq!(link_event_line(None, "interface lost", "Bluetooth, 1 link(s) on it closed"), "reticulum interface lost: Bluetooth, 1 link(s) on it closed");
    }

    #[test]
    fn a_saved_file_without_former_devices_loads_and_does_not_write_the_field() {
        let old = r#"{"name":"Desk","peers":[],"shares":[]}"#;
        let s: Saved = serde_json::from_str(old).unwrap();
        assert!(s.former.is_empty());
        assert!(!serde_json::to_string(&s).unwrap().contains("former"));
        let with: Saved = serde_json::from_str(r#"{"name":"Desk","former":[{"id":"x","t":5}]}"#).unwrap();
        assert_eq!(with.former.len(), 1);
    }

    #[cfg(any(target_os = "linux", target_os = "android", target_os = "ios"))]
    fn plan_entry(id: &str, on: bool) -> entries::EntryPoint {
        entries::EntryPoint { id: id.into(), host: "rt.example.net".into(), port: 4965, network_name: None, passphrase: None, on, cap_bytes: entries::DEFAULT_CAP_BYTES }
    }

    /// The background mode (`"reticulum": "entries"`) starts the entry points that are on and no Wi-Fi auto (the background service
    /// holds no multicast lock); the plain mode keeps Wi-Fi auto beside them; the test block still replaces Wi-Fi auto.
    #[cfg(any(target_os = "linux", target_os = "android", target_os = "ios"))]
    #[test]
    fn ingress_control_stays_on_unless_a_test_turns_it_off() {
        let cfg = |v: Value| -> Config { serde_json::from_value(json!({"dir": "/x", "reticulum": true, "rns_interfaces": v})).unwrap() };
        let none: Config = serde_json::from_value(json!({"dir": "/x"})).unwrap();
        assert!(none.rns_interfaces.is_none(), "no block (the product): the node starts with ingress control on ([`set_ingress_control`] gets true)");
        assert!(RnsInterfaces::default().ingress_control);
        assert!(cfg(json!({})).rns_interfaces.unwrap().ingress_control);
        assert!(cfg(json!({"tcp_connect": "127.0.0.1:1"})).rns_interfaces.unwrap().ingress_control);
        assert!(!cfg(json!({"tcp_connect": "127.0.0.1:1", "ingress_control": false})).rns_interfaces.unwrap().ingress_control);
    }

    #[test]
    fn the_entries_mode_has_the_entries_that_are_on_and_no_wifi_auto() {
        let cfg = |v: Value| -> Config { serde_json::from_value(json!({"dir": "/x", "reticulum": v})).unwrap() };
        let list = [plan_entry("aa", true), plan_entry("bb", false)];
        let wifi = |p: &[cache_rns::Iface]| p.iter().filter(|i| matches!(i, cache_rns::Iface::WifiAuto)).count();
        let ents = |p: &[cache_rns::Iface]| p.iter().filter(|i| matches!(i, cache_rns::Iface::Entry(_))).count();
        let p = rns_ifaces(&cfg(json!("entries")), &list);
        assert_eq!((wifi(&p), ents(&p)), (0, 1), "{p:?}");
        let p = rns_ifaces(&cfg(json!(true)), &list);
        assert_eq!((wifi(&p), ents(&p)), (1, 1), "{p:?}");
        let mut with_block = cfg(json!(true));
        with_block.rns_interfaces = Some(RnsInterfaces { tcp_connect: Some("127.0.0.1:1".into()), ..RnsInterfaces::default() });
        let p = rns_ifaces(&with_block, &list);
        assert_eq!((wifi(&p), ents(&p)), (0, 1), "{p:?}");
        // The test block's own entries come with the file's.
        with_block.rns_interfaces = Some(RnsInterfaces { entries: vec![plan_entry("cc", true)], ..RnsInterfaces::default() });
        assert_eq!(ents(&rns_ifaces(&with_block, &list)), 2);
        // Every spelling the app may send for the plain modes still works: absent, false, true.
        assert!(matches!(cfg(json!(false)).reticulum, Reticulum::Off));
        assert!(matches!(cfg(json!(true)).reticulum, Reticulum::On));
        assert!(matches!(cfg(json!("entries")).reticulum, Reticulum::Entries));
        let none: Config = serde_json::from_value(json!({"dir": "/x"})).unwrap();
        assert!(matches!(none.reticulum, Reticulum::Off));
    }

    /// An entry's passphrase is never in what a log line or a failed assert prints of the config.
    #[cfg(any(target_os = "linux", target_os = "android", target_os = "ios"))]
    #[test]
    fn an_entry_point_prints_without_its_passphrase() {
        let mut e = plan_entry("aa", true);
        e.passphrase = Some("sekret-in-debug".into());
        assert!(!format!("{e:?}").contains("sekret-in-debug"));
        assert!(format!("{e:?}").contains("has_passphrase: true"));
    }
}

#[cfg(test)]
mod metered_tests {
    use super::*;

    const MB: u64 = 1_000_000;

    fn bulk() -> HashSet<String> {
        default_bulk().into_iter().collect()
    }

    /// What a Medium class (the class a metered, cellular link counts as; [`cache_rns`] holds the link to it) carries: a 12 MB file
    /// and a maps-kind file wait, a 1 MB file and a note go; a Fast class passes all.
    #[test]
    fn medium_holds_big_files_and_big_kinds_and_passes_small_ones_and_notes() {
        let b = bulk();
        let c = Speed::Medium;
        assert!(!class_carries(c, &b, "notes", 12 * MB), "12 MB waits");
        assert!(!class_carries(c, &b, "maps", MB), "a maps-kind file waits");
        assert!(class_carries(c, &b, "notes", MB), "1 MB goes");
        assert!(class_carries(c, &b, "notes", 0), "a note goes");
        let c = Speed::Fast;
        assert!(class_carries(c, &b, "notes", 12 * MB) && class_carries(c, &b, "maps", 12 * MB) && class_carries(c, &b, "notes", MB));
    }
}
