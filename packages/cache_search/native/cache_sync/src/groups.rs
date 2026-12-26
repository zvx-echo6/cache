//! Groups in the sync engine (G5): `groups.json`, the group calls, adding an own linked device, and the roster sync.
//!
//! The model (rosters, keys, the saved state) is [`cache_groups`]; the network is [`crate::transport::Transport`]. Everything here
//! needs Reticulum: without it every group call says [`NO_RETICULUM`].
//!
//! - A device is added to a group from the admin's side with `group_add_linked`: the admin asks the device for its public Reticulum
//!   identity and its device key's vouch ([`PATH_GROUP_IDENTITY`], linked devices only), checks both, signs the next roster, and hands
//!   the group (the rosters and the current key) over on the same link ([`PATH_GROUP_ADD`]). The device takes it at once.
//! - A device that learns of a higher roster version (a notice from a member, or the header of a bundle) asks that member for the
//!   rosters ([`PATH_GROUP_ROSTER`]), checks them with the chain rules and adopts the winner.
//! - A device that is not linked joins from the other side (G6): with an invite code (`CACHE-` and 16 base32 characters: a 7 byte
//!   prefix of the admin's `cache.sync.v1` destination and a 3 byte secret, resolved against announces heard) or with a Nearby
//!   invite (the same three words as linking). Either way the joiner asks the admin on the open path [`PATH_GROUP_JOIN`] with a
//!   keyed MAC proof; the admin signs the next roster and answers with the rosters and the key on that encrypted link.
//! - A device leaves with a signed leave note given to an admin (`group_leave`); an admin removes a device with `group_remove`. Either way an
//!   admin signs the next roster without the device, which raises the epoch, makes a new group key and gives it only to the members
//!   left (with the rosters, over the same encrypted links, retried; a member that missed it asks another member for it). The removed
//!   device is told (a farewell with the rosters) and drops the group; the node stops treating it as a member at once.
//! - Everything a device owes another (a roster notice, the new key, the farewell to a removed device, a leave note) is kept in
//!   `group-notices.json` ([`cache_groups::notices`]) and tried at once and again with a growing wait for up to 7 days, across restarts,
//!   until the device takes it, it is no longer needed (the device is not, or again is, a member; the group is gone) or the device is on
//!   and does not list this one three times in a row. A removed device that was off through all of it learns of the removal from the
//!   first member that reaches it: every member that learns of a removal owes the farewell too, after a wait of its own.
//! - `group_make_admin` makes another member an admin (the only admin cannot leave before that).
//! - Members that are not linked are reached as group members: the engine gives their identities to the node
//!   ([`crate::transport::Transport::group_set_members`]) whenever the rosters change.

mod codes;
mod join_pages;
mod notebooks;
pub(crate) mod preferences;
mod place_events;
mod positions;
mod requests;
pub(crate) mod share_choices;
pub mod sync;
pub(crate) use requests::PATH_GROUP_REQ;
pub(crate) use notebooks::call as notebook_call;

use crate::transport::GroupInviteReady;
use crate::{ct_eq, now_ms, rns_dest_bytes, Inner, SyncEngine, NO_RETICULUM};
use anyhow::{anyhow, bail, Context, Result};
use cache_groups::notices::{self, Kind as NoticeKind, New as NewNotice, Target as NoticeTarget};
use cache_groups::{apply, Approval, ApprovalKind, Chain, JoinConsent, GroupId, GroupKey, GroupState, LeaveNote, Member, Op, PendingOp, Precision, Proofs, Roster, Saved, ShareState, NAME_MAX};
use cache_store::keys::PublicKey;
use serde::{Deserialize, Serialize};
use serde_json::value::{to_raw_value, RawValue};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

/// A linked device gives its public Reticulum identity and the device key's vouch for it (to be put in a group roster).
pub(crate) const PATH_GROUP_IDENTITY: &str = "/cache/group/identity";
/// A linked device hands over a group: its rosters and the key.
pub(crate) const PATH_GROUP_ADD: &str = "/cache/group/add";
/// A group member says a group's roster has a newer version.
pub(crate) const PATH_GROUP_NOTICE: &str = "/cache/group/notice";
/// A group member's rosters (the same path cache_rns names `GROUP_ROSTER_PATH`).
pub(crate) const PATH_GROUP_ROSTER: &str = "/cache/group/roster";

/// A device that is not linked asks to join: an invite code's or a Nearby invite's proof (an open path).
pub(crate) const PATH_GROUP_JOIN: &str = "/cache/group/join";

/// A member hands another the new group key (with the rosters it is bound to), or asks for the key of an epoch it lacks.
pub(crate) const PATH_GROUP_KEY: &str = "/cache/group/key";
/// The admin tells a device that was removed (the rosters without it); it drops the group.
pub(crate) const PATH_GROUP_GONE: &str = "/cache/group/gone";
/// A device that is leaving gives an admin its signed leave note.
pub(crate) const PATH_GROUP_LEAVE: &str = "/cache/group/leave";
/// A member tells another a location event of its own (arrived, landed, stop).
pub(crate) const PATH_GROUP_PLACE: &str = "/cache/group/place";
/// A member invites one of its linked devices to a group (`group_add_linked`); the device lists it and joins only if its person says yes.
pub(crate) const PATH_GROUP_INVITE: &str = "/cache/group/invite";
/// How long an invite sent to a linked device lasts (a day: the person may not be at that device).
const LINKED_INVITE_MS: u64 = 24 * 60 * 60 * 1000;

/// An invite code: `CACHE-` and this many base32 characters (a 7 byte destination prefix and a 3 byte secret).
const CODE_PREFIX: &str = "CACHE-";
const CODE_BODY_LEN: usize = 16;
/// How many bytes of the admin's destination a code holds.
const CODE_DEST_BYTES: usize = 7;
/// What a joiner is told when the roster its invite named is no longer among those the group keeps.
const STALE_INVITE: &str = "this invite is too old to check: ask for a fresh invite";

/// What an invite says, through the inviter's own channel, of the group it is for. The device that joins takes the group only if the
/// rosters it is given are that group's and descend from the roster named, every change after it with the approvals the members
/// require.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Anchor {
    /// A code's link or QR, Nearby, a linked device: the group and the hash of its roster when the invite was made.
    Full { group: GroupId, roster: cache_groups::roster::Hash },
    /// A Nearby or linked invite from an older inviter, which sends no roster hash: the group only. The rosters given must be that
    /// group's; nothing older than the roster that added this device is checked against the invite.
    Group(GroupId),
    /// A typed code: 20 bits of [`code_tag`] over the group and that roster's hash (the code's fifth group of four characters). It
    /// catches an answer from another group or a substituted list by accident; it is short to type, not proof against a forger.
    Tag(u32),
}

/// The 20 bits a typed code carries of the group and the roster it was made from ([`Anchor::Tag`]).
fn code_tag(group: &GroupId, roster: &cache_groups::roster::Hash) -> u32 {
    let mut h = blake3::Hasher::new_derive_key("cache group code anchor v1");
    h.update(group);
    h.update(roster);
    let d = h.finalize();
    let b = d.as_bytes();
    (u32::from(b[0]) << 12) | (u32::from(b[1]) << 4) | (u32::from(b[2]) >> 4)
}

impl Anchor {
    /// The group's anchor now: its head roster.
    #[cfg(test)]
    fn of(group: GroupId, head: &Roster) -> Self {
        Self::Full { group, roster: head.hash() }
    }

    /// The group it names (a typed code's tag names none by itself).
    pub fn group(&self) -> Option<GroupId> {
        match self {
            Self::Full { group, .. } => Some(*group),
            Self::Group(group) => Some(*group),
            Self::Tag(_) => None,
        }
    }

    /// The text form (`group_invite_code`'s `anchor`, kept with a request): the group id and the roster hash, in hex (96 characters);
    /// a typed code's tag is `tag:` and its four characters.
    pub fn text(&self) -> String {
        match self {
            Self::Full { group, roster } => format!("{}{}", hex(group), hex(roster)),
            Self::Group(group) => format!("group:{}", hex(group)),
            Self::Tag(t) => format!("tag:{}", tag_chars(*t)),
        }
    }

    pub fn parse(s: &str) -> Result<Self> {
        let s = s.trim();
        let bad = || anyhow!("that invite does not check out (its group is unreadable)");
        if let Some(t) = s.strip_prefix("tag:") {
            return tag_of_chars(t).map(Self::Tag).ok_or_else(bad);
        }
        if let Some(g) = s.strip_prefix("group:") {
            return unhex::<16>(g).map(Self::Group).map_err(|_| bad());
        }
        if s.len() != 96 || !s.is_ascii() {
            return Err(bad());
        }
        Ok(Self::Full { group: unhex::<16>(&s[..32]).map_err(|_| bad())?, roster: unhex::<32>(&s[32..]).map_err(|_| bad())? })
    }

    /// From a Nearby or linked invite's group id and roster hash (hex). An older inviter sends no roster: the group only
    /// ([`Anchor::Group`]). A group or a roster hash that does not read, or is not a full-length hash, fails: the invite is refused,
    /// never taken unchecked.
    fn of_invite(group: &str, roster: &str) -> Result<Self> {
        let bad = || anyhow!("that invite does not check out (its group is unreadable)");
        let group = unhex::<16>(group).map_err(|_| bad())?;
        if roster.is_empty() {
            return Ok(Self::Group(group));
        }
        Ok(Self::Full { group, roster: unhex::<32>(roster).map_err(|_| bad())? })
    }

    /// The roster of `chain` it names, when the chain still holds it; never a roster of another group.
    fn named_in(&self, chain: &Chain) -> Option<cache_groups::roster::Hash> {
        let group = chain.head().group;
        match *self {
            Self::Full { group: g, roster } => (g == group && chain.by_hash(&roster).is_some()).then_some(roster),
            // Names no roster ([`Inner::take_group_new`] checks only the group).
            Self::Group(_) => None,
            // The oldest that fits: every change after it is checked.
            Self::Tag(t) => chain.rosters().iter().map(|r| r.hash()).find(|h| code_tag(&group, h) == t),
        }
    }
}

const B32: &[u8; 32] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";

/// A code tag (20 bits) as four base32 characters.
fn tag_chars(t: u32) -> String {
    (0..4).rev().map(|i| B32[((t >> (5 * i)) & 31) as usize] as char).collect()
}

fn tag_of_chars(s: &str) -> Option<u32> {
    if s.len() != 4 {
        return None;
    }
    s.bytes().try_fold(0u32, |acc, c| B32.iter().position(|&x| x == c.to_ascii_uppercase()).map(|v| (acc << 5) | v as u32))
}

/// Group codes and Nearby exchanges have independent lifetimes.
const CODE_WINDOW_MS: u64 = 24 * 60 * 60 * 1000;
const NEARBY_INVITE_WINDOW_MS: u64 = 15 * 60 * 1000;
/// Wrong proofs one requesting device may send for one invite or code.
const INVITE_STRIKES: u8 = 3;
/// Wrong proofs in all, from any devices, before a code is dropped (its secret is only 24 bits).
const CODE_STRIKES: u8 = 10;
/// The one reply to any code that is wrong, not live, dropped or already tried out by that device.
const CODE_REFUSED: &str = "that code is not being shown any more";
/// While a code is live, the device announces itself at creation, again after each of these waits (seconds: a joiner that starts
/// listening a moment later, or a relay that is slow to pass it on, still hears one soon), and then every [`CODE_ANNOUNCE_SECS`].
const CODE_ANNOUNCE_EARLY: [u64; 3] = [5, 10, 15];
const CODE_ANNOUNCE_SECS: u64 = 60;
/// On slow links (Bluetooth, radio such as LoRa) the code is announced at creation, once about [`CODE_SLOW_FIRST_SECS`] later, and then
/// every [`CODE_SLOW_SECS`]: Reticulum's own limits on those links are not changed, so fewer announces are sent.
const CODE_SLOW_FIRST_SECS: u64 = 60;
const CODE_SLOW_SECS: u64 = 300;
/// How long a joiner listens for an announce that matches a code, in seconds.
const CODE_LISTEN_SECS: u64 = 60;
/// The same when every link up is slow: long enough to span one [`CODE_SLOW_SECS`] announce interval.
const CODE_LISTEN_SLOW_SECS: u64 = 330;

/// Seconds from the `round`th announce (0 is the first, at creation) of a link class to the next one: the fast class (TCP, Wi-Fi)
/// follows [`CODE_ANNOUNCE_EARLY`] then [`CODE_ANNOUNCE_SECS`]; the slow class [`CODE_SLOW_FIRST_SECS`] then [`CODE_SLOW_SECS`].
fn code_announce_gap(slow: bool, round: usize) -> u64 {
    if slow {
        if round == 0 { CODE_SLOW_FIRST_SECS } else { CODE_SLOW_SECS }
    } else {
        CODE_ANNOUNCE_EARLY.get(round).copied().unwrap_or(CODE_ANNOUNCE_SECS)
    }
}

/// How long a joiner listens for a code's announce: longer when every link it has up is slow. A `wait_secs` override only shortens it.
fn code_listen_secs(all_links_slow: bool, wait_override: Option<u64>) -> u64 {
    let full = if all_links_slow { CODE_LISTEN_SLOW_SECS } else { CODE_LISTEN_SECS };
    wait_override.map_or(full, |w| w.min(full))
}
/// How long a Nearby join waits for the inviter's tap, in seconds.
const INVITE_JOIN_WAIT_SECS: u64 = 90;
/// Most incoming Nearby invites kept; most events kept per group.
const INVITES_IN_MAX: usize = 8;
const EVENTS_MAX: usize = 50;
/// How many join hints (a joining device's name, told in a notice) are kept.
const HINTS_MAX: usize = 64;
/// What a person is told when no announce matching a code was heard.
const NO_MATCH: &str = "No device announcing that code was heard. Check the code, that the other device is on, and that you are on the same network or connected through the same relay.";

/// How many LXMF message ids are remembered, to take a retried message once.
const SEEN_MAX: usize = 512;
/// A member that is not the one who signed a removal waits this long (and up to as long again, by a hash of the two devices) before it
/// first tells the removed device, so the admin that signed it, which tells it at once, usually gets there first.
const GONE_PEER_DELAY_MS: u64 = 5 * 60 * 1000;
/// The most notices tried at the same time.
const NOTICE_PARALLEL: usize = 32;
/// A farewell or a leave note that reached devices that were on and did not list this device this many times in a row is dropped.
const UNLISTED_GIVE_UP: u32 = 3;
/// The waits before each try of a fetch started by a notice or a bundle header, in seconds.
const FETCH_RETRY_SECS: [u64; 6] = [0, 1, 3, 8, 20, 45];
/// How many members a device asks for a roster at start.
const START_ASK: usize = 5;

/// The LXMF message ids seen lately: a bounded set that forgets the oldest first.
pub(crate) struct SeenIds {
    order: VecDeque<[u8; 32]>,
    set: HashSet<[u8; 32]>,
    cap: usize,
}

impl SeenIds {
    pub(crate) fn new(cap: usize) -> Self {
        Self { order: VecDeque::new(), set: HashSet::new(), cap: cap.max(1) }
    }

    /// Remembers `id`; false when it was already remembered (a retry of a message already taken).
    pub(crate) fn insert(&mut self, id: [u8; 32]) -> bool {
        if !self.set.insert(id) {
            return false;
        }
        self.order.push_back(id);
        while self.order.len() > self.cap {
            if let Some(old) = self.order.pop_front() {
                self.set.remove(&old);
            }
        }
        true
    }
}

/// What this device holds of its groups: `groups.json` in the sync folder.
pub(crate) struct Groups {
    file: PathBuf,
    saved: Mutex<Saved>,
    seen: Mutex<SeenIds>,
    /// The groups a roster is being fetched for now (one fetch each).
    fetching: Mutex<HashSet<GroupId>>,
    /// Recently confirmed signed roster on a remote device. A cursorless request alone
    /// says nothing about its progress. These hints only suppress redundant recovery.
    peer_rosters: Mutex<HashMap<(GroupId, PublicKey), (RosterCursor, std::time::Instant)>>,
    sync_capabilities: Mutex<sync::Capabilities>,
    /// The file was damaged and could not be moved aside: nothing is saved over it.
    locked: AtomicBool,
    /// Live codes and their remaining proof budget, one per group in this device's private store.
    codes: codes::Codes,
    /// Counts up whenever what `groups`, `group_members` or `group_invites` give may have changed (shown in `status` as `groups_rev`).
    rev: std::sync::atomic::AtomicU64,
    /// Nearby invites this device made (waiting for the inviter's tap and the other device's answer), and ones it was given.
    invites_out: Mutex<Vec<InviteOut>>,
    invites_in: Mutex<Vec<InviteIn>>,
    /// What happened to each group's members lately (joined, left), newest last; kept in memory only.
    events: Mutex<HashMap<GroupId, VecDeque<Event>>>,
    /// The names devices that joined gave, as members told of it (device id to name); advisory, for events.
    hints: Mutex<HashMap<String, String>>,
    /// Removal hints keyed by group and device, for attribution when the corresponding roster arrives.
    removed_hints: Mutex<HashMap<String, String>>,
    /// Groups this device was taken out of (the group is gone with its log, so the fact is kept here, in memory, for the notification).
    gone: Mutex<Vec<(GroupId, String, u64, String)>>,
    /// Join requests this device holds (as the host or as a member asked), in `group-requests.json`, and the ones this device made.
    requests: Mutex<Vec<requests::Request>>,
    /// Serialize application of a held approval with another poll or a withdrawal while the roster is being saved.
    held_admission: Mutex<()>,
    requests_file: PathBuf,
    joining: Mutex<Vec<requests::Joining>>,
    /// Advances whenever a group is installed or a genuine join succeeds. Checked under the roster lock before a conditional leave.
    admitted: Mutex<HashMap<GroupId, u64>>,
    /// The saved groups did not read at start (the file was moved aside): work owed for groups this device does not hold is kept, not
    /// dropped as if those groups were gone.
    roster_unread: bool,
    /// `group-local.json`: the requests this device made, the groups it was taken out of, and who removed whom, kept across a restart.
    local_file: PathBuf,
    /// Removal attribution keyed by group and device, given only to members of that group.
    removed_log: Mutex<HashMap<String, String>>,
    /// What this device still owes other devices (a roster notice, a key, a farewell, a leave note), kept in `group-notices.json`
    /// and tried again for 7 days ([`cache_groups::notices`]). The devices a farewell or a leave note is owed to stay reachable for
    /// this device's own requests though they are on no roster ([`crate::transport::Transport::group_set_departing`]).
    notices: Mutex<notices::Queue>,
    notices_file: PathBuf,
    /// The notices being tried now (one try each), and how many may be at once.
    notices_busy: Mutex<HashSet<u64>>,
    notices_slots: Arc<tokio::sync::Semaphore>,
    notices_wake: tokio::sync::Notify,
    /// Why the last try of each notice failed (the text of the error), for the run log and tests.
    notices_err: Mutex<HashMap<u64, String>>,
    /// What this device holds of the groups' live positions, and the settings the beat task reads ([`positions`]).
    pos: positions::Positions,
    /// Location events: the detectors, the events kept and the events owed to members ([`place_events`]).
    places: place_events::PlaceWatch,
}

/// A Nearby invite this device made: the key it shares with the invited device, until when, and whether the person confirmed the words.
#[derive(Clone, Serialize, Deserialize)]
struct InviteOut {
    id: String,
    group: GroupId,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    roster: Option<cache_groups::roster::Hash>,
    invitee: PublicKey,
    key: [u8; 32],
    words: [String; 3],
    expires_ms: u64,
    confirmed: bool,
    strikes: u8,
    /// Made for a linked device (`group_add_linked`): kept across a restart ([`SavedInvites`]).
    #[serde(default)]
    linked: bool,
}

/// A Nearby invite this device was given.
#[derive(Clone, Serialize, Deserialize)]
struct InviteIn {
    id: String,
    group: String,
    /// The hash of the group's roster the invite was made from ([`Anchor`]; empty from an older Cache).
    #[serde(default)]
    roster: String,
    name: String,
    members: u32,
    from: String,
    words: [String; 3],
    admin_dest: String,
    key: [u8; 32],
    expires_ms: u64,
    /// Sent by a linked device over the link (`group_add_linked`), not met over Nearby: there are no words to compare.
    linked: bool,
}

/// `group-invites.json`: the invites made for and given by linked devices. They are good for a day, so they are kept across a restart
/// (Nearby invites last minutes and are not kept). A file that does not read is no invites.
#[derive(Serialize, Deserialize, Default)]
struct SavedInvites {
    #[serde(default)]
    out: Vec<InviteOut>,
    #[serde(default, rename = "in")]
    ins: Vec<InviteIn>,
}

/// The key for advisory removal attribution in memory and in group-local.json. Device IDs have no slash.
/// Legacy device-only keys carry no group and consequently cannot match a scoped lookup.
fn removal_key(group: &GroupId, dev: &str) -> String {
    format!("{}/{dev}", hex(group))
}

/// Something that happened to a group's members.
#[derive(Clone)]
struct Event {
    t: u64,
    kind: &'static str,
    dev: String,
    name: Option<String>,
}

/// The membership generation observed under the roster lock and whether this take installed the group.
struct Took {
    new: bool,
    admission: u64,
}

impl Groups {
    /// Reads `groups.json` (a missing file is no groups). A file that does not read or check is moved aside, never deleted, and
    /// the device starts with no groups; the second value says so.
    pub(crate) fn open(dir: &Path, me: PublicKey) -> (Self, Option<String>) {
        let file = dir.join("groups.json");
        let mut note = None;
        let mut locked = false;
        // A previous failed load may already have moved the file aside.
        let mut roster_unread = !file.exists() && file.with_extension("json.damaged").exists();
        let saved = match Saved::load(&file) {
            Ok(s) => s,
            Err(e) => {
                roster_unread = true;
                let mut aside = file.with_extension("json.damaged");
                if aside.exists() {
                    aside = file.with_extension(format!("json.damaged.{}", now_ms()));
                }
                match std::fs::rename(&file, &aside) {
                    Ok(()) => note = Some(format!("The saved groups could not be read ({e}): this device starts with no groups (the damaged file is kept as {})", aside.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default())),
                    Err(e2) => {
                        locked = true;
                        note = Some(format!("The saved groups could not be read ({e}) or moved aside ({e2}): groups are not saved until that is put right"));
                    }
                }
                Saved::default()
            }
        };
        let local_file = dir.join("group-local.json");
        let local = requests::Local::open(&local_file);
        let now = now_ms();
        let codes = codes::Codes::open(dir, &saved, me, now);
        let joining: Vec<requests::Joining> = local
            .joining
            .into_iter()
            .filter(|j| j.state == "waiting" || j.state == "cancelling" || now < j.asked.saturating_add(24 * 60 * 60 * 1000))
            .map(|j| {
                // A request whose invite no longer reads is never followed unchecked: a waiting one ends as one that ran out.
                let anchor = j.anchor.as_deref().map(Anchor::parse).transpose();
                let mut state = requests::joining_state(&j.state);
                if anchor.is_err() && state == "waiting" {
                    state = "expired";
                }
                requests::Joining { id: j.id, dest: j.dest, asked: j.asked, group_name: j.group_name, expires: j.expires, state, group: j.group, by_name: j.by_name, asks_in: None, anchor: anchor.ok().flatten() }
            })
            .collect();
        let mut hints: HashMap<String, String> = local.gone.iter().filter_map(|g| Some((g.by.clone(), g.by_name.clone()?))).collect();
        // The names members gave, kept with each group, so a member this device is not linked to is named in what it shows.
        for g in &saved.groups {
            for (d, n) in &g.names {
                hints.entry(d.clone()).or_insert_with(|| n.clone());
            }
        }
        let gone: Vec<(GroupId, String, u64, String)> = local.gone.into_iter().filter(|g| now < g.t.saturating_add(30 * 24 * 60 * 60 * 1000)).filter_map(|g| Some((unhex::<16>(&g.group).ok()?, g.name, g.t, g.by))).collect();
        let invites: SavedInvites = std::fs::read(dir.join("group-invites.json")).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
        // What is still owed to other devices. A file that does not read is set aside (never deleted) and the queue starts empty.
        let notices_file = dir.join("group-notices.json");
        let queue = match notices::Queue::load(&notices_file) {
            Ok(q) => q,
            Err(e) => {
                let aside = notices_file.with_extension(format!("json.damaged.{}", now_ms()));
                let _ = std::fs::rename(&notices_file, &aside);
                note.get_or_insert_with(|| format!("The saved group notices could not be read ({e}): the damaged file is kept as {}", aside.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()));
                notices::Queue::default()
            }
        };
        (
            Self {
                file,
                saved: Mutex::new(saved),
                seen: Mutex::new(SeenIds::new(SEEN_MAX)),
                fetching: Mutex::new(HashSet::new()),
                peer_rosters: Default::default(),
                sync_capabilities: Default::default(),
                locked: AtomicBool::new(locked),
                codes,
                rev: std::sync::atomic::AtomicU64::new(0),
                invites_out: Mutex::new(invites.out),
                invites_in: Mutex::new(invites.ins),
                events: Mutex::new(HashMap::new()),
                hints: Mutex::new(hints),
                removed_hints: Mutex::new(HashMap::new()),
                gone: Mutex::new(gone),
                local_file,
                removed_log: Mutex::new(local.removed),
                requests: Mutex::new(requests::open(&dir.join("group-requests.json"))),
                held_admission: Mutex::new(()),
                requests_file: dir.join("group-requests.json"),
                joining: Mutex::new(joining),
                admitted: Mutex::new(HashMap::new()),
                roster_unread,
                notices: Mutex::new(queue),
                notices_file,
                notices_busy: Mutex::new(HashSet::new()),
                notices_slots: Arc::new(tokio::sync::Semaphore::new(NOTICE_PARALLEL)),
                notices_wake: tokio::sync::Notify::new(),
                notices_err: Mutex::new(HashMap::new()),
                pos: Default::default(),
                places: Default::default(),
            },
            note,
        )
    }

    // A legacy device can restore an older store without changing its identity. Let
    // a later cursorless pull rediscover it, even when our own roster hasn't changed.
    const PEER_ROSTER_TTL: std::time::Duration = std::time::Duration::from_secs(15 * 60);

    fn peer_roster(&self, group: GroupId, dev: PublicKey) -> Option<RosterCursor> {
        self.peer_rosters.lock().unwrap().get(&(group, dev))
            .filter(|(_, when)| when.elapsed() < Self::PEER_ROSTER_TTL).map(|(cursor, _)| cursor.clone())
    }

    fn confirm_peer_roster(&self, group: GroupId, dev: PublicKey, cursor: RosterCursor) {
        let mut peers = self.peer_rosters.lock().unwrap();
        if peers.len() >= notices::MAX_NOTICES && !peers.contains_key(&(group, dev)) {
            peers.retain(|_, (_, when)| when.elapsed() < Self::PEER_ROSTER_TTL);
            if peers.len() >= notices::MAX_NOTICES {
                if let Some(oldest) = peers.iter().min_by_key(|(_, (_, when))| *when).map(|(key, _)| *key) {
                    peers.remove(&oldest);
                }
            }
        }
        peers.insert((group, dev), (cursor, std::time::Instant::now()));
    }

    /// Counts up whenever the positions a call would give change (shown in `status` as `positions_rev`).
    pub(crate) fn positions_rev(&self) -> u64 {
        self.pos.rev()
    }

    /// Counts up whenever the groups, their members or the invites a call would give change (shown in `status` as `groups_rev`).
    /// It counts every save, member event and Nearby invite coming or going; an invite running out of time does not count.
    pub(crate) fn groups_rev(&self) -> u64 {
        self.rev.load(Ordering::Relaxed)
    }

    /// Whether outgoing group sharing is disabled or temporarily held (shown in `status` as `groups_off`).
    pub(crate) fn is_off(&self) -> bool {
        self.saved.lock().unwrap().sharing_off()
    }

    pub(crate) fn hold_at_start(&self, hold: bool) {
        self.saved.lock().unwrap().set_hold(hold);
    }

    /// The Groups switch as the app holds it, given at start ([`crate::Config::groups_off`]): in effect before anything is shared, and
    /// saved. A save that fails leaves it in effect for this run (the app gives it again at the next start); the note says so.
    pub(crate) fn apply_off(&self, off: bool) -> Option<String> {
        let mut s = self.saved.lock().unwrap();
        if s.off == off {
            return None;
        }
        if s.off && !off {
            if let Err(e) = self.codes.clear() {
                return Some(format!("Could not retire old group invites: {e:#}"));
            }
        }
        s.set_off(off);
        if self.roster_unread && s.groups.is_empty() {
            return None;
        }
        self.save(&s).err().map(|e| format!("Could not save the Groups switch: {e:#}"))
    }

    fn bump(&self) {
        self.rev.fetch_add(1, Ordering::Relaxed);
    }

    fn save(&self, saved: &Saved) -> Result<()> {
        self.bump();
        if self.locked.load(Ordering::Relaxed) {
            bail!("the saved groups could not be read, so nothing is saved over them");
        }
        saved.save(&self.file).with_context(|| format!("could not save {}", self.file.display()))?;
        // The saved roster or Off switch still blocks stale codes if the separate code file cannot be rewritten.
        let _ = self.codes.prune(saved, now_ms());
        Ok(())
    }
}

/// Removes a group from the fetching set when the fetch ends, however it ends.
struct FetchGuard<'a>(&'a Groups, GroupId);

impl Drop for FetchGuard<'_> {
    fn drop(&mut self) {
        self.0.fetching.lock().unwrap().remove(&self.1);
    }
}

#[derive(Serialize, Deserialize)]
struct IdentityReply {
    rid: String,
    vouch: String,
}

#[derive(Serialize, Deserialize)]
struct AddBody {
    rosters: Vec<Roster>,
    key: GroupKey,
    /// The name of the member that said yes, for the log of the device that joined (none: not known).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    by: Option<String>,
    /// The approvals and leave notes of recent changes ([`cache_groups::approval`]).
    #[serde(default, skip_serializing_if = "Proofs::is_empty")]
    proofs: Proofs,
    /// The names the members gave (device id to name; [`names_to_give`]), so the device that joins shows them by name.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    names: BTreeMap<String, String>,
}

/// Pending requests and sent invites saved by origin/main did not keep the invite hash.
/// Its receiver could verify an anchor anywhere in its original 16-roster reply.
fn legacy_join_anchor(g: &GroupState, dev: &PublicKey) -> cache_groups::roster::Hash {
    let rs = g.chain.rosters();
    let adding = usize::from(g.chain.head().member(dev).is_none());
    rs[rs.len().saturating_sub(16 - adding)].hash()
}

#[derive(Clone, Copy, Default)]
struct JoinRange {
    anchor: Option<cache_groups::roster::Hash>,
    paged: bool,
}

fn join_anchor(g: &GroupState, anchor: Option<Anchor>) -> Result<Option<cache_groups::roster::Hash>> {
    match anchor {
        Some(a) if a.group().is_some_and(|id| id != g.chain.head().group) => bail!("that is not the group this device was invited to"),
        Some(Anchor::Group(_)) | None => Ok(None),
        Some(a) => Ok(Some(a.named_in(&g.chain).ok_or_else(|| anyhow!(STALE_INVITE))?)),
    }
}

/// The invitation supplies a trusted starting roster. Without one, include the parent of
/// the recipient's admission so the receiver can verify the change that added it.
fn join_start(g: &GroupState, dev: &PublicKey, anchor: Option<cache_groups::roster::Hash>) -> Result<usize> {
    let rs = g.chain.rosters();
    if let Some(hash) = anchor {
        return rs.iter().rposition(|r| r.hash() == hash).ok_or_else(|| anyhow!(STALE_INVITE));
    }
    let Some(mine) = g.chain.head().member(dev) else { return Ok(rs.len() - 1) };
    Ok(rs.iter().rposition(|r| !r.member(dev).is_some_and(|m| m.added_at == mine.added_at)).unwrap_or(0))
}

#[derive(Serialize, Deserialize)]
struct Rosters {
    rosters: Vec<Roster>,
    /// Who removed which device (device id to member id), when the answering member knows.
    #[serde(default)]
    removed: HashMap<String, String>,
    #[serde(default)]
    proofs: Proofs,
    /// The names the members gave ([`names_to_give`]).
    #[serde(default)]
    names: BTreeMap<String, String>,
    /// Another bounded page follows. Older responders omit both pagination fields.
    #[serde(default)]
    more: bool,
    #[serde(default)]
    bases: Vec<RosterCursor>,
    #[serde(default)]
    through: Option<RosterCursor>,
    #[serde(default, deserialize_with = "sync_offer", skip_serializing_if = "Option::is_none")]
    group_sync_versions: Option<Box<RawValue>>,
    #[serde(default, rename = "ov", deserialize_with = "sync_offer", skip_serializing_if = "Option::is_none")]
    offer_omitted: Option<Box<RawValue>>,
}

impl Rosters {
    fn observed_versions(&self) -> Option<Vec<u16>> {
        match self.group_sync_versions.as_deref() {
            Some(value) => sync_versions(value),
            None if self.offer_omitted.is_some() => None,
            None => Some(Vec::new()),
        }
    }
}

#[derive(Serialize, Deserialize)]
struct Query {
    group: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    have: Option<RosterCursor>,
    #[serde(default)]
    page: bool,
    /// Oldest trusted version on the asker, needed to locate overlapping partial histories on forks.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    oldest: Option<u64>,
    /// Pin a run to the head advertised on its first page, even while the group changes.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    through: Option<RosterCursor>,
    #[serde(default, deserialize_with = "sync_offer", skip_serializing_if = "Option::is_none")]
    group_sync_versions: Option<Box<RawValue>>,
}

// Preserve explicit null (an unavailable offer) separately from a legacy omission.
fn sync_offer<'de, D: serde::Deserializer<'de>>(d: D) -> std::result::Result<Option<Box<RawValue>>, D::Error> {
    Box::<RawValue>::deserialize(d).map(Some)
}

fn sync_versions(value: &RawValue) -> Option<Vec<u16>> {
    let versions: Vec<u16> = serde_json::from_str(value.get()).ok()?;
    (versions.len() <= sync::MAX_VERSIONS).then_some(versions)
}

#[derive(Debug)]
struct UnverifiedRosterHead;

impl std::fmt::Display for UnverifiedRosterHead {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("the roster reply did not reach the advertised head")
    }
}

impl std::error::Error for UnverifiedRosterHead {}

#[derive(Clone, Serialize, Deserialize, PartialEq, Eq)]
struct RosterCursor {
    version: u64,
    hash: String,
}

impl RosterCursor {
    fn of(r: &Roster) -> Self {
        Self { version: r.version, hash: hex(&r.hash()) }
    }

    fn successors<'a>(&self, rosters: &'a [Roster]) -> Option<&'a [Roster]> {
        let first = rosters.first()?;
        // The receiver can know the parent even if this responder already lost it before upgrading.
        if self.version.checked_add(1) == Some(first.version) && self.hash == hex(&first.parent) {
            return Some(rosters);
        }
        let i = usize::try_from(self.version.checked_sub(first.version)?).ok()?;
        (self.hash == hex(&rosters.get(i)?.hash())).then(|| &rosters[i + 1..])
    }
}

// Size of the actual JSON including proofs and advisory metadata. An individual signed
// roster is indivisible for legacy readers; allow one unusually populous version up to 4 MiB.
const ROSTER_PAGE_BYTES: usize = 64 * 1024;
const SINGLE_ROSTER_BYTES: usize = 4 * 1024 * 1024;
const LEGACY_ROSTER_WINDOW: usize = 16;

#[derive(Serialize)]
struct RosterPage<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    group: Option<&'a str>,
    rosters: &'a [Roster],
    proofs: Proofs,
    #[serde(skip_serializing_if = "Option::is_none")]
    removed: Option<&'a HashMap<String, String>>,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    names: &'a BTreeMap<String, String>,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    more: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    through: Option<&'a RosterCursor>,
    #[serde(skip_serializing_if = "Option::is_none")]
    group_sync_versions: Option<&'a RawValue>,
    #[serde(rename = "ov", skip_serializing_if = "std::ops::Not::not")]
    offer_omitted: bool,
}

impl Query {
    /// A receiver without pagination cannot request the remainder of a truncated reply.
    fn needs_reverse_delivery(&self, authorized: &[Roster], confirmed: Option<&RosterCursor>, reply: &[u8]) -> Result<bool> {
        if self.page { return Ok(false); }
        #[derive(Deserialize)]
        struct Count { rosters: Vec<serde::de::IgnoredAny> }
        let requested = self.have.as_ref().or(confirmed).and_then(|c| c.successors(authorized)).unwrap_or(authorized);
        Ok(serde_json::from_slice::<Count>(reply)?.rosters.len() < requested.len())
    }

    /// Offer only version/hash pairs on the authorized chain. Exponential steps find a common
    /// base in one round trip, including the oldest version the two devices might share.
    fn bases(&self, authorized: &[Roster], have: &RosterCursor) -> Vec<RosterCursor> {
        let first = &authorized[0];
        let low = self.oldest.unwrap_or(first.version).max(first.version);
        let high = have.version.min(authorized.last().expect("nonempty").version);
        let mut out = Vec::new();
        if low <= high {
            let mut version = high;
            let mut step = 1u64;
            loop {
                out.push(RosterCursor::of(&authorized[(version - first.version) as usize]));
                if version == low { break; }
                version = high.saturating_sub(step).max(low);
                step = step.saturating_mul(2);
            }
        }
        if first.version > 1 {
            out.push(RosterCursor { version: first.version - 1, hash: hex(&first.parent) });
        }
        out
    }

    fn reply(&self, g: &GroupState, authorized: &[Roster], former: bool, removed: &HashMap<String, String>, names: &BTreeMap<String, String>) -> Result<Vec<u8>> {
        self.reply_with(authorized, former, removed, names, None, |rows| {
            if former { farewell_proofs(g, authorized, rows) } else { g.proofs_for(rows) }
        })
    }

    fn reply_with(&self, authorized: &[Roster], former: bool, removed: &HashMap<String, String>, names: &BTreeMap<String, String>, group: Option<&str>, proofs_for: impl Fn(&[Roster]) -> Proofs) -> Result<Vec<u8>> {
        let authorized = if let Some(end) = &self.through {
            let remaining = end.successors(authorized).ok_or_else(|| anyhow!("the requested roster branch has changed"))?;
            let n = authorized.len() - remaining.len();
            if n == 0 { bail!("the requested roster head is unavailable"); }
            &authorized[..n]
        } else { authorized };
        let after = self.have.as_ref().and_then(|c| c.successors(authorized));
        if let Some(have) = self.have.as_ref().filter(|_| self.page && after.is_none()) {
            let bases = self.bases(authorized, have);
            if bases.is_empty() { bail!("the devices have no overlapping roster versions"); }
            let mut reply = json!({"rosters": [], "bases": bases});
            if let Some(versions) = self.group_sync_versions.as_ref().filter(|_| !former) {
                reply["group_sync_versions"] = json!(versions);
            }
            return Ok(serde_json::to_vec(&reply)?);
        }
        let missing = after.unwrap_or_else(|| if former { removal_suffix(authorized) } else { authorized });
        // A reader with no cursor cannot continue. Give it the newest suffix in the same
        // format as its old peer, or the entire retained run when that fits in a single reply.
        let newest = after.is_none() && !self.page;
        let end = RosterCursor::of(authorized.last().expect("nonempty"));
        // Advisory hints cannot crowd out signed changes, and are needed only on the final page.
        let no_names = BTreeMap::new();
        let no_removed = HashMap::new();
        let names = if serde_json::to_vec(names)?.len() <= ROSTER_PAGE_BYTES / 4 { names } else { &no_names };
        let removed = if serde_json::to_vec(removed)?.len() <= ROSTER_PAGE_BYTES / 4 { removed } else { &no_removed };
        let encode = |count: usize, buffer: &mut [u8], include_offer: bool| -> Result<Option<Vec<u8>>> {
            let rows = if newest { &missing[missing.len() - count..] } else { &missing[..count] };
            let proofs = proofs_for(rows);
            let more = !newest && count < missing.len();
            let offer = self.group_sync_versions.as_deref().filter(|_| !former);
            let offer_omitted = !include_offer && offer.is_some();
            let page = RosterPage {
                group, rosters: rows, proofs, more, through: more.then_some(&end),
                names: if more { &no_names } else { names },
                // At the transfer limit, the compact omission marker takes
                // less space than even an empty advisory removals field.
                removed: (!offer_omitted).then_some(if more { &no_removed } else { removed }),
                group_sync_versions: offer.filter(|_| include_offer),
                offer_omitted,
            };
            let mut output = std::io::Cursor::new(buffer);
            match serde_json::to_writer(&mut output, &page) {
                Ok(()) => {
                    let n = output.position() as usize;
                    Ok(Some(output.into_inner()[..n].to_vec()))
                }
                Err(e) if e.io_error_kind() == Some(std::io::ErrorKind::WriteZero) => Ok(None),
                Err(e) => Err(e.into()),
            }
        };
        // A failed size trial stops serialization at the byte budget, even if a later
        // roster on the page is much larger than the first.
        let mut buffer = vec![0; ROSTER_PAGE_BYTES];
        if missing.is_empty() { return encode(0, &mut buffer, true)?.ok_or_else(|| anyhow!("roster metadata exceeds the transfer limit")); }
        let Some(mut best) = encode(1, &mut buffer, true)? else {
            buffer.resize(SINGLE_ROSTER_BYTES, 0);
            if let Some(reply) = encode(1, &mut buffer, true)? {
                return Ok(reply);
            }
            return encode(1, &mut buffer, false)?.ok_or_else(|| anyhow!("one signed member list exceeds the transfer limit"));
        };
        let mut low: usize = 1;
        let mut high;
        loop {
            if low == missing.len() { return Ok(best); }
            high = low.saturating_mul(2).min(missing.len());
            let Some(trial) = encode(high, &mut buffer, true)? else { high -= 1; break; };
            best = trial;
            low = high;
        }
        while low < high {
            let n = low + (high - low).div_ceil(2);
            if let Some(trial) = encode(n, &mut buffer, true)? {
                best = trial;
                low = n;
            } else {
                high = n - 1;
            }
        }
        // A truncated cursorless reply must start within the sixteen versions
        // an unmodified receiver at the head kept, or even it rejects the run.
        if newest && low > LEGACY_ROSTER_WINDOW {
            if let Some(reply) = encode(LEGACY_ROSTER_WINDOW, &mut buffer, true)? {
                return Ok(reply);
            }
            return encode(LEGACY_ROSTER_WINDOW, &mut buffer, false)?
                .ok_or_else(|| anyhow!("legacy roster suffix exceeds the transfer limit"));
        }
        Ok(best)
    }
}

#[derive(Serialize, Deserialize)]
struct Notice {
    group: String,
    version: u64,
    /// A device that just joined, and the name it gave (advisory: the roster is what counts).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    joined: Option<Joined>,
}

/// Validate multi-page input against a trusted local parent before retaining the next page.
/// Compare a competing branch against the local head only after receiving its advertised endpoint.
struct RosterPages {
    history: Vec<Roster>,
    start: usize,
    proofs: Proofs,
    recent: Proofs,
}

impl RosterPages {
    fn new(g: &GroupState, first: &Roster) -> Result<Self> {
        let base = first.version.checked_sub(1).and_then(|v| g.chain.at_version(v))
            .filter(|base| base.hash() == first.parent).ok_or_else(|| anyhow!("the roster page has no trusted parent"))?;
        let history = g.chain.rosters();
        let start = history.partition_point(|r| r.version <= base.version);
        Ok(Self { history: history[..start].to_vec(), start, proofs: Proofs::default(),
            recent: g.proofs.clone() })
    }

    fn take(&mut self, page: &mut Rosters, held_prefix: usize, strict: bool) -> Result<()> {
        let mut available = self.recent.clone();
        available.append(std::mem::take(&mut page.proofs));
        for (i, child) in page.rosters.drain(..).enumerate() {
            let parent = self.history.last().expect("trusted parent");
            // Sparse fork negotiation may bring some already trusted links. An admin removed
            // later was authorized to sign those original rosters, including legacy proofless ones.
            if i < held_prefix {
                if child.parent != parent.hash() { bail!("a roster page skipped a trusted link"); }
                self.history.push(child);
                continue;
            }
            child.verify(Some(parent))?;
            match available.witnesses_in(&self.history, &child) {
                Ok(witnesses) => self.proofs.append(witnesses),
                Err(e) if strict => return Err(e.into()),
                _ => {}
            }
            self.history.push(child);
        }
        Ok(())
    }
}

#[derive(Serialize, Deserialize)]
struct Joined {
    dev: String,
    name: String,
}

/// A device that is not linked asks to join, or says no to an invite.
#[derive(Serialize, Deserialize)]
struct JoinReq {
    dev: String,
    rid: String,
    vouch: String,
    name: String,
    /// The keyed MAC over the other fields and the admin's destination, hex.
    proof: String,
    /// The Nearby invite this answers (none: an invite code).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    invite: Option<String>,
    #[serde(default)]
    decline: bool,
    /// A device that asked and was told to wait asks again with the request id it was given.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    request: Option<String>,
    /// The device key's signature over the original join fields and host's destination ([`join_sig_bytes`]), hex: proves that the device
    /// named in `dev` is the one asking. A host that takes signed requests refuses an unsigned poll or join (an older Cache); an older
    /// host ignores the field.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    sig: Option<String>,
    /// A device that asked, and no longer wants to join, withdraws the request it polls (`request`): the device key's signature over
    /// [`withdraw_sig_bytes`], hex. Signed apart from `sig`, so an older host, which ignores this field, still reads it as a poll.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    withdraw: Option<String>,
    /// A device that waits on a code request and was told the group signs its consent to joining it with that request
    /// ([`JoinConsent`]), hex: what lets the member that holds the request approve it itself. An older host ignores the field.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    consent: Option<String>,
    /// An optional hint about the suffix to return. The receiver verifies the actual reply
    /// against its locally held invite. This field grants no authority to join or poll.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    anchor: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pages: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    join_page: Option<join_pages::JoinPage>,
    /// A Nearby invite whose details were held back until the inviter confirmed the words: asks for them (the group, its roster hash,
    /// its name and size) in place of joining. Read only after the invite's proof checked and the inviter's tap.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    details: bool,
}

/// What the inviter tells an invited device once it tapped on the three words: the group the invite is for.
#[derive(Deserialize)]
struct InviteDetails {
    group: String,
    roster: String,
    name: String,
    members: u32,
    #[serde(default)]
    from: String,
}

/// What the signature of a withdrawal covers: a fixed prefix, the host's destination, the device and the request id.
fn withdraw_sig_bytes(dest: &[u8; 16], dev: &PublicKey, request: &str) -> Vec<u8> {
    let mut d = b"cache group withdraw v1".to_vec();
    for part in [&dest[..], dev.to_string().as_bytes(), request.as_bytes()] {
        d.extend_from_slice(&(part.len() as u32).to_be_bytes());
        d.extend_from_slice(part);
    }
    d
}

/// What a change is refused with when the approval it would carry does not fit the group as this device holds it now.
const NOT_FITTING: &str = "that approval does not fit the group as it is now (it is too old, or for another membership)";

/// What an older Cache that asks to join, or polls, without a signature is told.
pub(crate) const UPDATE_TO_JOIN: &str = "Update Cache on this device to join this group";

/// What the signature of a join request covers: a fixed prefix, the host's destination, every field of the request and the request id
/// being polled, each length-prefixed.
fn join_sig_bytes(dest: &[u8; 16], f: &JoinFields, request: Option<&str>) -> Vec<u8> {
    let mut d = b"cache group join sig v1".to_vec();
    for part in [&dest[..], &f.dev.as_bytes()[..], &f.rid[..], &f.vouch[..], f.name.as_bytes(), f.invite.unwrap_or("").as_bytes(), &[f.decline as u8, f.invite.is_some() as u8, request.is_some() as u8], request.unwrap_or("").as_bytes()] {
        d.extend_from_slice(&(part.len() as u32).to_be_bytes());
        d.extend_from_slice(part);
    }
    d
}

/// `CACHE-` and 16 base32 characters, in four groups of 4: the first 7 bytes of the admin's destination and the 3 byte secret; then,
/// when given, a fifth group: the [`code_tag`] of the group and its roster ([`Anchor::Tag`]).
fn encode_code(dest: &[u8; 16], secret: &[u8; 3], tag: Option<u32>) -> String {
    let mut raw = dest[..CODE_DEST_BYTES].to_vec();
    raw.extend_from_slice(secret);
    let mut body = data_encoding::BASE32_NOPAD.encode(&raw);
    if let Some(t) = tag {
        body.push_str(&tag_chars(t));
    }
    let groups: Vec<&str> = body.as_bytes().chunks(4).map(|c| std::str::from_utf8(c).unwrap_or("")).collect();
    format!("{CODE_PREFIX}{}", groups.join("-"))
}

/// Reads a group code: the destination prefix, the secret and the tag (a code from an older Cache has none). Case, spaces and dashes do
/// not matter.
fn decode_code(s: &str) -> Result<([u8; CODE_DEST_BYTES], [u8; 3], Option<u32>)> {
    let s: String = s.trim().chars().filter(|c| !c.is_whitespace() && *c != '-').collect::<String>().to_uppercase();
    let not = || anyhow!("that is not a group code");
    let body = s.strip_prefix("CACHE").ok_or_else(not)?;
    if body.len() == 34 {
        bail!("that is a link code, not a group code");
    }
    let (body, tag) = match body.len() {
        CODE_BODY_LEN => (body, None),
        n if n == CODE_BODY_LEN + 4 => (&body[..CODE_BODY_LEN], Some(tag_of_chars(&body[CODE_BODY_LEN..]).ok_or_else(not)?)),
        _ => return Err(not()),
    };
    let raw = data_encoding::BASE32_NOPAD.decode(body.as_bytes()).map_err(|_| not())?;
    let (Ok(prefix), Ok(secret)) = (<[u8; CODE_DEST_BYTES]>::try_from(&raw[..CODE_DEST_BYTES]), <[u8; 3]>::try_from(&raw[CODE_DEST_BYTES..])) else { return Err(not()) };
    Ok((prefix, secret, tag))
}

/// The key a code's secret gives, and the key a Nearby invite's exchange gives, for the join proof.
fn code_mac_key(secret: &[u8; 3]) -> [u8; 32] {
    blake3::derive_key("cache group join v1 code", secret)
}

fn invite_mac_key(key: &[u8; 32]) -> [u8; 32] {
    blake3::derive_key("cache group join v1 invite", key)
}

/// The proof of a join request: a keyed MAC (BLAKE3) over the admin's destination (so a proof for one device is no good at another)
/// and every field of the request, each length-prefixed.
/// What a join request says, as the proof covers it.
struct JoinFields<'a> {
    dev: &'a PublicKey,
    rid: &'a [u8; 64],
    vouch: &'a [u8; 64],
    name: &'a str,
    invite: Option<&'a str>,
    decline: bool,
}

fn join_proof(key: &[u8; 32], dest: &[u8; 16], f: &JoinFields) -> String {
    let mut d = Vec::new();
    for part in [&dest[..], &f.dev.as_bytes()[..], &f.rid[..], &f.vouch[..], f.name.as_bytes(), f.invite.unwrap_or("").as_bytes(), &[f.decline as u8, f.invite.is_some() as u8]] {
        d.extend_from_slice(&(part.len() as u32).to_be_bytes());
        d.extend_from_slice(part);
    }
    hex(blake3::keyed_hash(key, &d).as_bytes())
}

fn hex(b: &[u8]) -> String {
    data_encoding::HEXLOWER.encode(b)
}

fn unhex<const N: usize>(s: &str) -> Result<[u8; N]> {
    let b = data_encoding::HEXLOWER.decode(s.to_ascii_lowercase().as_bytes()).map_err(|_| anyhow!("not hex"))?;
    <[u8; N]>::try_from(b.as_slice()).map_err(|_| anyhow!("wrong length"))
}

fn group_arg(args: &Value) -> Result<GroupId> {
    let t = args.get("group").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("group is required"))?;
    unhex::<16>(t).map_err(|_| anyhow!("that is not a group id"))
}

fn name_arg(args: &Value) -> Result<String> {
    let n = args.get("name").and_then(|v| v.as_str()).map(|n| n.trim().to_string()).filter(|n| !n.is_empty()).ok_or_else(|| anyhow!("name is required"))?;
    if n.len() > NAME_MAX {
        bail!("the name is too long (at most {NAME_MAX} bytes)");
    }
    Ok(n)
}

/// Checks what a linked device answered to the identity request: its public Reticulum identity, and the device key's vouch for it.
/// Both must hold before it goes into a roster: the vouch must be `peer`'s own signature over the identity, and the identity must
/// be the one the stored Reticulum address `stored_dest` (hex) was made from (`dest_of`).
#[cfg(any(test, feature = "test-hooks"))]
pub(crate) fn check_identity(peer: &PublicKey, stored_dest: &str, reply: &[u8], dest_of: impl Fn(&[u8; 64]) -> Option<String>) -> Result<([u8; 64], [u8; 64])> {
    let r: IdentityReply = serde_json::from_slice(reply).map_err(|_| anyhow!("the device's identity answer could not be read"))?;
    let rid = unhex::<64>(&r.rid).map_err(|_| anyhow!("the device's identity answer could not be read"))?;
    let vouch = unhex::<64>(&r.vouch).map_err(|_| anyhow!("the device's identity answer could not be read"))?;
    let m = Member { dev: *peer, rid, vouch, admin: false, added_at: 0, seniority: 0 };
    if !m.vouch_ok() {
        bail!("the device's identity is not signed by its device key");
    }
    match dest_of(&rid) {
        Some(d) if d.eq_ignore_ascii_case(stored_dest) => Ok((rid, vouch)),
        _ => bail!("the device's identity does not match its Reticulum address"),
    }
}

/// The proofs for a change made with `approval` (and, for a join, the joiner's `consent`).
fn new_proofs(approval: Option<&Approval>, consent: Option<&JoinConsent>) -> Proofs {
    Proofs { approvals: approval.into_iter().cloned().collect(), consents: consent.into_iter().cloned().collect(), ..Default::default() }
}

/// The proofs `g` holds and those of the change about to be made ([`new_proofs`]).
fn proofs_with(g: &GroupState, approval: Option<&Approval>, consent: Option<&JoinConsent>) -> Proofs {
    let mut known = g.proofs.clone();
    known.extend(&new_proofs(approval, consent));
    known
}

/// The names to give with a group's rosters (to a member, or a device joining): the names this device holds for the head's members,
/// and its own. Never a name for a device the head does not list.
fn names_to_give(g: &GroupState, me: &PublicKey, my_name: &str) -> BTreeMap<String, String> {
    let head = g.chain.head();
    let mut out: BTreeMap<String, String> = g.names.iter().filter(|(d, _)| d.parse::<PublicKey>().is_ok_and(|d| d != *me && head.member(&d).is_some())).map(|(d, n)| (d.clone(), n.clone())).collect();
    if !my_name.trim().is_empty() && head.member(me).is_some() {
        out.insert(me.to_string(), my_name.to_string());
    }
    out
}

/// What a device that is no longer in a group is told of it (a farewell, or a reply to a device that asks for the rosters after it
/// was removed): the rosters up to the one that took it out, and only the proofs about the devices and names those show, never what
/// came after (later members, a later name). None when the rosters held no longer go back to the change (it is told nothing then).
fn farewell<'a>(g: &'a GroupState, dev: &PublicKey) -> Option<&'a [Roster]> {
    let rs = g.chain.rosters();
    let end = (1..rs.len()).rev().find(|&i| rs[i].member(dev).is_none() && rs[i - 1].member(dev).is_some())?;
    Some(&rs[..=end])
}

/// The removed device can verify this transition directly against its signed parent.
/// If its own roster is older, its catch-up request identifies the missing range.
fn removal_suffix(authorized: &[Roster]) -> &[Roster] {
    &authorized[authorized.len().saturating_sub(1)..]
}

const CATCHUP_REQUESTED: &str = "roster catch-up requested";
const MAX_ROSTER_BASE_HINTS: usize = 66;

/// An ordinary roster notice normally asks its reader to pull. A reader with no
/// pagination needs the sender to discover its cursor and deliver signed pages.
fn pushes_rosters(n: &notices::Notice) -> bool {
    n.kind == NoticeKind::Roster && n.info.as_ref().and_then(|v| v.get("push_rosters")).and_then(Value::as_bool) == Some(true)
}

/// Build one ordinary signed roster push, pinned to the first offered head. Each
/// subsequent page starts at the exact roster already delivered to this receiver.
fn notice_page(q: &mut Query, bases: &[RosterCursor], legacy_tip: Option<&Roster>, history: &[Roster], proofs: impl Fn(&[Roster]) -> Proofs) -> Result<Option<Vec<u8>>> {
    let competing = legacy_tip.filter(|r| q.have.is_none() && RosterCursor::of(r).successors(history).is_none());
    if q.have.is_none() {
        let base = bases.iter().find(|c| c.successors(history).is_some()).ok_or_else(|| anyhow!("no shared roster for this notice"))?;
        if competing.is_some_and(|r| r.version.saturating_sub(base.version) > MAX_ROSTER_BASE_HINTS as u64) {
            bail!("inconsistent legacy roster versions");
        }
        q.have = Some(base.clone());
        q.through = history.last().map(RosterCursor::of);
    }
    // An old receiver acknowledges a checked but losing prefix without adopting
    // it. Its first fork page must win on version or the normal equal-version tie.
    let wins = |candidate: &Roster, other: &Roster| candidate.version > other.version
        || (candidate.version == other.version && candidate.beats(other));
    if competing.is_some_and(|other| !history.last().is_some_and(|end| wins(end, other))) {
        bail!("the authorized roster cannot win against the receiver's signed tip");
    }
    if q.have == q.through { return Ok(None); }
    let page = q.reply_with(history, false, &HashMap::new(), &BTreeMap::new(), Some(&q.group), &proofs)?;
    let packet: Rosters2 = serde_json::from_slice(&page)?;
    let head = packet.rosters.last().ok_or_else(|| anyhow!("the roster branch changed before the notice finished"))?;
    if let Some(other) = competing.filter(|other| !wins(head, other)) {
        let missing = q.have.as_ref().and_then(|c| c.successors(history)).ok_or_else(|| anyhow!("no shared legacy roster"))?;
        let n = missing.iter().position(|r| wins(r, other)).ok_or_else(|| anyhow!("no winning roster for this notice"))?;
        let rows = &missing[..=n];
        let first = RosterPage { group: Some(&q.group), rosters: rows, proofs: proofs(rows),
            removed: Some(&HashMap::new()), names: &BTreeMap::new(), more: false, through: None,
            group_sync_versions: None, offer_omitted: false };
        let mut bytes = vec![0; SINGLE_ROSTER_BYTES];
        let mut output = std::io::Cursor::new(bytes.as_mut_slice());
        serde_json::to_writer(&mut output, &first).context("winning legacy roster prefix exceeds the transfer limit")?;
        let length = output.position() as usize;
        bytes.truncate(length);
        q.have = Some(RosterCursor::of(&rows[n]));
        return Ok(Some(bytes));
    }
    q.have = Some(RosterCursor::of(head));
    Ok(Some(page))
}

/// An upgraded partial chain can have unassigned proof candidates for its first roster.
/// Keep the original former-member disclosure filter for those candidates.
fn farewell_proofs(g: &GroupState, authorized: &[Roster], missing: &[Roster]) -> Proofs {
    let Some((first, rest)) = missing.split_first() else { return Proofs::default() };
    if first.version == 1 || first.version != g.chain.rosters()[0].version {
        return g.proofs_for(missing);
    }
    let mut out = g.proofs_for(rest);
    let prefix = g.proofs_for(std::slice::from_ref(first));
    let end = authorized.last().expect("farewell includes removal").version;
    let devs: HashSet<_> = authorized.iter().flat_map(|r| r.members.iter().map(|m| m.dev)).collect();
    let names: HashSet<_> = authorized.iter().map(|r| r.name.as_str()).collect();
    out.approvals.extend(prefix.approvals.into_iter().filter(|a| a.base < end && a.dev.map_or_else(|| names.contains(a.name.as_str()), |d| devs.contains(&d))));
    out.leaves.extend(prefix.leaves.into_iter().filter(|l| l.version < end && devs.contains(&l.dev)));
    out.consents.extend(prefix.consents.into_iter().filter(|c| out.approvals.iter().any(|a| a.req == c.req && a.dev == Some(c.dev))));
    out
}

/// The group calls (the call arms in `SyncEngine::call`).
pub(crate) fn call(e: &SyncEngine, method: &str, args: &Value) -> Result<Value> {
    let inner = &e.inner;
    // Turning Groups off or on works without Reticulum (it is what this device may share, kept for when Reticulum runs).
    if method == "groups_set_enabled" {
        return positions::set_enabled(inner, args);
    }
    if method == "groups_enable_for_join" {
        return positions::enable_for_join(inner);
    }
    if method == "groups_set_hold" {
        return positions::set_hold(inner, args);
    }
    if method == "groups" {
        return list(inner);
    }
    // A device can read or cancel its own pending request even when the network identity is unavailable.
    match method {
        "group_join_status" => return requests::join_status(inner, args),
        "group_joining" => return Ok(requests::joining(inner)),
        "group_join_dismiss" => return requests::join_dismiss(inner, args),
        _ => {}
    }
    if method == "group_sync_status" {
        let (head, members) = e.group_sync_status(group_arg(args)?).ok_or_else(|| anyhow!("no such group"))?;
        return Ok(json!({"head": {"version": head.version, "hash": hex(&head.hash), "key_epoch": head.key_epoch}, "members": members}));
    }
    if method == "group_sync_probe" {
        let group = group_arg(args)?;
        let peer = args.get("peer").and_then(Value::as_str).ok_or_else(|| anyhow!("peer is required"))?;
        let peer = peer.parse::<PublicKey>().map_err(|_| anyhow!("that is not a device id"))?;
        return Ok(serde_json::to_value(e.probe_group_sync(group, peer))?);
    }
    // Group operations that use the network identity need Reticulum.
    inner.net.group_rid().ok_or_else(|| anyhow!(NO_RETICULUM))?;
    match method {
        "group_create" => create(inner, args),
        "group_members" => members(inner, args),
        "group_rename" => change_rename(inner, args),
        // A linked device is invited: it says yes on its own screen, then another member approves (an add request).
        "group_add_linked" => invite_linked(e, args),
        // Test hooks: a change at once, with no approval (what the approval flow carries out), and a linked device added at once (also
        // as groups made before every member was equal had them, not an admin). Never in a release build.
        #[cfg(feature = "test-hooks")]
        "test_group_rename_now" => rename_now(inner, args, None),
        #[cfg(feature = "test-hooks")]
        "test_group_add_linked_now" => add_linked(e, args, true),
        #[cfg(feature = "test-hooks")]
        "test_group_add_plain" => add_linked(e, args, false),
        "group_invite_code" => invite_code(e, args),
        "group_join_code" => join_code(e, args),
        "group_invite_nearby" => invite_nearby(e, args),
        "group_invite_confirm" => invite_confirm(inner, args),
        "group_invites" => Ok(invites(inner)),
        "group_answer" => answer(e, args),
        "group_leave" => leave(inner, args),
        "group_remove" => change_remove(inner, args),
        #[cfg(feature = "test-hooks")]
        "test_group_remove_now" => remove_now(inner, args, None),
        // Test hooks: this device's group destination, and a poll of a join request at `dest` as this device signs it (any request id).
        #[cfg(feature = "test-hooks")]
        "test_group_dest" => Ok(json!({"dest": inner.rns_info().map(|(d, _)| d)})),
        #[cfg(feature = "test-hooks")]
        "test_group_join_poll" => {
            let dest = args.get("dest").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("dest is required"))?.to_string();
            let req = args.get("request").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("request is required"))?.to_string();
            let i2 = inner.clone();
            let reply = e.rt.block_on(async move { i2.join_request(&dest, [0; 32], None, false, Some(&req), false, None, None, false).await })?;
            Ok(serde_json::from_slice(&reply).unwrap_or_else(|_| json!({"bytes": reply.len()})))
        }
        "group_make_admin" => make_admin(inner, args),
        "group_join_requests" => Ok(requests::requests(inner)),
        "group_join_answer" => requests::answer_request(inner, args),
        "group_activity" => requests::activity(inner, args),
        "group_set_location" => positions::set_location(inner, args),
        "group_pause_all" => positions::pause_all(inner, args),
        "group_report_position" => positions::report_position(inner, args),
        "group_clear_position" => positions::clear_position(inner, args),
        "group_positions" => positions::positions(inner, args),
        "group_place_events" => place_events::events(inner, args),
        "group_place_settings" => place_events::settings(inner, args),
        #[cfg(feature = "test-hooks")]
        "test_group_beat" => positions::test_beat(inner, args),
        #[cfg(feature = "test-hooks")]
        "test_group_positions_stats" => Ok(positions::test_stats(inner)),
        #[cfg(feature = "test-hooks")]
        "test_group_take" => positions::test_take(inner, args),
        #[cfg(feature = "test-hooks")]
        "test_group_signed_record" => positions::test_signed_record(inner, args),
        #[cfg(feature = "test-hooks")]
        "test_group_notices" => {
            // What this device still owes: `{notices: [{kind, group, to: [dev..], tries, created_ms, next_ms}]}`.
            let q = inner.groups.notices.lock().unwrap();
            Ok(json!({"notices": q.items().iter().map(|n| json!({"kind": n.kind, "group": hex(&n.group), "to": n.targets.iter().map(|t| t.dev.to_string()).collect::<Vec<_>>(), "tries": n.tries, "unlisted": n.unlisted, "err": inner.groups.notices_err.lock().unwrap().get(&n.id), "created_ms": n.created_ms, "next_ms": n.next_ms})).collect::<Vec<_>>()}))
        }
        #[cfg(feature = "test-hooks")]
        "test_group_heard" => Ok(json!({"heard": inner.net.group_heard(&[])})),
        #[cfg(feature = "test-hooks")]
        "test_group_state" => {
            let code = !inner.groups.is_off() && inner.has_live_codes(inner.groups.codes.generation());
            Ok(json!({
                "invites_in": inner.groups.invites_in.lock().unwrap().len(),
                "invites_out": inner.groups.invites_out.lock().unwrap().len(),
                "code": code,
            }))
        }
        #[cfg(feature = "test-hooks")]
        "test_group_fetch" => {
            // Fetches the rosters of `group` from `from` now (a linked device or a member): whether they changed this device's.
            let gid = group_arg(args)?;
            let from = args.get("from").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("from is required"))?.to_string();
            let inner2 = inner.clone();
            let adopted = e.rt.block_on(async move { inner2.fetch_roster(gid, &from).await })?;
            Ok(json!({"ok": true, "adopted": adopted}))
        }
        #[cfg(feature = "test-hooks")]
        "test_group_raw" => {
            // A request on `path` to `peer` as written by the caller (to try what a real device would not send).
            let peer = args.get("peer").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("peer is required"))?.to_string();
            let path = args.get("path").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("path is required"))?.to_string();
            let body = match args.get("bytes") {
                Some(bytes) => serde_json::from_value::<Vec<u8>>(bytes.clone())?,
                None => serde_json::to_vec(args.get("body").unwrap_or(&Value::Null))?,
            };
            let linked = inner.saved.lock().unwrap().peers.iter().any(|p| p.id == peer);
            let net = inner.net.clone();
            Ok(match e.rt.block_on(async move { net.group_request(&peer, linked, &path, body).await }) {
                Ok(r) => json!({"ok": true, "reply": String::from_utf8_lossy(&r)}),
                Err(err) => json!({"ok": false, "error": format!("{err:#}")}),
            })
        }
        #[cfg(feature = "test-hooks")]
        "test_group_farewell" => {
            // What this device would tell `dev` of the group it is no longer in: `{rosters, proofs}`, or null.
            let gid = group_arg(args)?;
            let dev: PublicKey = args.get("dev").and_then(|v| v.as_str()).and_then(|d| d.parse().ok()).ok_or_else(|| anyhow!("dev is required"))?;
            let s = inner.groups.saved.lock().unwrap();
            let g = s.get(&gid).ok_or_else(|| anyhow!("no such group"))?;
            Ok(farewell(g, &dev).map_or(Value::Null, |rosters| json!({"rosters": rosters, "proofs": farewell_proofs(g, rosters, rosters)})))
        }
        #[cfg(feature = "test-hooks")]
        "test_group_chain" => {
            let gid = group_arg(args)?;
            let s = inner.groups.saved.lock().unwrap();
            let g = s.get(&gid).ok_or_else(|| anyhow!("no such group"))?;
            Ok(json!({"rosters": g.chain.rosters(), "key": g.keys.current(), "keys": g.keys.keys(), "pending": g.pending.len()}))
        }
        _ => bail!("unknown method"),
    }
}

fn create(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    let name = name_arg(args)?;
    let rid = inner.group_rid()?;
    let id = cache_groups::new_group_id();
    let first = Roster::create(id, &name, &inner.device, rid, now_ms());
    let mut state = GroupState::new(first)?;
    let me = inner.device.public().to_string();
    let who = inner.saved.lock().unwrap().name.clone();
    {
        let mut s = inner.groups.saved.lock().unwrap();
        state.record(now_ms(), "created", json!({"dev": me, "name": who, "self": true, "you": true}));
        s.groups.push(state);
        inner.groups.save(&s)?;
    }
    inner.groups_members_changed();
    Ok(json!({"group": hex(&id)}))
}

fn list(inner: &Arc<Inner>) -> Result<Value> {
    let me = inner.device.public();
    let now = inner.code_now() / 1000;
    let events = inner.groups.events.lock().unwrap().clone();
    let s = inner.groups.saved.lock().unwrap();
    if inner.groups.roster_unread && s.groups.is_empty() {
        bail!("The saved groups could not be read");
    }
    let groups: Vec<Value> = s
        .groups
        .iter()
        .map(|g| {
            let head = g.chain.head();
            let (state, until) = match s.share_state(&g.id(), now) {
                ShareState::Sharing => ("sharing", None),
                ShareState::Paused { until } => ("paused", Some(until)),
                ShareState::Off => ("off", None),
            };
            let precision = match g.location.precision {
                Precision::Exact => "exact",
                Precision::Approx => "approx",
            };
            let events: Vec<Value> = events
                .get(&g.id())
                .map(|q| q.iter().map(|e| json!({"t": e.t, "kind": e.kind, "dev": e.dev, "name": e.name})).collect())
                .unwrap_or_default();
            json!({
                "group": hex(&head.group), "name": head.name, "members": head.members.len(), "admin": head.is_admin(&me), "version": head.version,
                "location": {"state": state, "precision": precision, "paused_until": until, "background": g.location.background},
                "events": events,
            })
        })
        .collect();
    Ok(json!({"groups": groups, "off": s.sharing_off()}))
}

fn members(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    let gid = group_arg(args)?;
    let me = inner.device.public();
    let (head, names) = inner.groups.saved.lock().unwrap().get(&gid).map(|g| (g.chain.head().clone(), g.names.clone())).ok_or_else(|| anyhow!("no such group"))?;
    let saved = inner.saved.lock().unwrap();
    // A member's name: this device's own; a linked device's; else the name it gave when it joined (kept with the group).
    let named: Vec<(&Member, Option<String>)> = head
        .members
        .iter()
        .map(|m| {
            let id = m.dev.to_string();
            let name = if m.dev == me { Some(saved.name.clone()) } else { saved.peers.iter().find(|p| p.id == id).map(|p| p.name.clone()).or_else(|| names.get(&id).cloned()) };
            (m, name)
        })
        .collect();
    // `same_name`: another member has the same name, so the app tells them apart.
    let rows: Vec<Value> = named
        .iter()
        .map(|(m, name)| {
            let same = name.as_ref().is_some_and(|n| named.iter().filter(|(_, o)| o.as_ref().is_some_and(|o| o.trim().eq_ignore_ascii_case(n.trim()))).count() > 1);
            json!({"dev": m.dev.to_string(), "name": name, "same_name": same, "admin": m.admin, "added_at": m.added_at, "this_device": m.dev == me})
        })
        .collect();
    Ok(json!({"members": rows}))
}

/// `group_rename{group, name}`: a rename is a change every other member approves (see [`requests::ReqKind`]). Alone in the group, or
/// with no other member to ask, it is done at once: `{ok, direct: true}`; otherwise `{ok, pending: true, request}`.
fn change_rename(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    let gid = group_arg(args)?;
    let name = name_arg(args)?;
    inner.start_change(gid, requests::ReqKind::Rename, None, &name)
}

/// `group_remove{group, dev}`: a removal is a change another member (not the starter, not the device) approves. With no such member
/// it is done at once, with the key rotation: `{ok, direct: true, ...}`; otherwise `{ok, pending: true, request}`.
fn change_remove(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    let gid = group_arg(args)?;
    let dev: PublicKey = args.get("dev").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("dev is required"))?.parse().map_err(|_| anyhow!("that is not a device id"))?;
    inner.start_change(gid, requests::ReqKind::Remove, Some(dev), "")
}

/// Renames the group at once; `approval` is the other member's yes it carries out (kept with the group for the other members to check).
fn rename_now(inner: &Arc<Inner>, args: &Value, approval: Option<&Approval>) -> Result<Value> {
    let gid = group_arg(args)?;
    let name = name_arg(args)?;
    let me = inner.device.public();
    let (version, old_name) = {
        let mut s = inner.groups.saved.lock().unwrap();
        let g = s.get_mut(&gid).ok_or_else(|| anyhow!("no such group"))?;
        let head = g.chain.head().clone();
        if !head.is_admin(&me) {
            bail!("this device cannot rename this group yet; try again in a minute");
        }
        if head.name == name {
            return Ok(json!({"ok": true, "version": head.version}));
        }
        let next = head.next(&name, head.epoch, head.members.clone(), &inner.device, now_ms());
        // Checked here as every member will check it (see `cache_groups::approval`): a change they would refuse is not made.
        if approval.is_some() && !inner.approvals_lax() {
            proofs_with(g, approval, None).check_in(g.chain.rosters(), &next).map_err(|_| anyhow!(NOT_FITTING))?;
        }
        g.push_roster(next).map_err(|e| anyhow!("the new member list does not check out: {e}"))?;
        if let Some(a) = approval {
            g.record_proofs(Proofs::of_approval(a));
        }
        let version = g.chain.head().version;
        inner.groups.save(&s)?;
        (version, head.name.clone())
    };
    inner.groups_members_changed();
    inner.record_activity(gid, "renamed", json!({"old": old_name, "name": name, "by": me.to_string(), "by_name": inner.shown_name(&me.to_string()), "self": true}));
    inner.notify_members(gid, version, None, None);
    Ok(json!({"ok": true, "version": version}))
}

#[cfg(feature = "test-hooks")]
fn add_linked(e: &SyncEngine, args: &Value, admin: bool) -> Result<Value> {
    let inner = &e.inner;
    let gid = group_arg(args)?;
    let peer = args.get("peer").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("peer is required"))?.to_string();
    let me = inner.device.public();
    // Only an admin adds; a device already in the group is left as it is.
    let head = {
        let s = inner.groups.saved.lock().unwrap();
        let g = s.get(&gid).ok_or_else(|| anyhow!("no such group"))?;
        let head = g.chain.head();
        if !head.is_admin(&me) {
            bail!("this device cannot add people to this group yet; try again in a minute");
        }
        head.clone()
    };
    let peer_key: PublicKey = peer.parse().map_err(|_| anyhow!("that is not a device id"))?;
    if head.member(&peer_key).is_some() {
        return Ok(json!({"ok": true, "group": hex(&gid), "version": head.version}));
    }
    // It must be a linked device with a Reticulum address on record.
    let stored = {
        let saved = inner.saved.lock().unwrap();
        let p = saved.peers.iter().find(|p| p.id == peer).ok_or_else(|| anyhow!("that device is not linked"))?;
        p.rns.as_ref().map(|r| r.dest.clone()).ok_or_else(|| anyhow!("no Reticulum address is known for that device yet"))?
    };
    // Its identity and vouch come from the device itself, over the link; both are checked before the roster is signed.
    let net = inner.net.clone();
    let reply = e.rt.block_on(net.group_request(&peer, true, PATH_GROUP_IDENTITY, Vec::new())).map_err(|err| anyhow!("could not ask the device for its identity: {err:#}"))?;
    let (rid, vouch) = check_identity(&peer_key, &stored, &reply, |r| net.group_dest_of(r))?;
    let now = now_ms();
    let member = Member { dev: peer_key, rid, vouch, admin, added_at: now, seniority: 0 };
    let op = PendingOp { by: me, t: now, op: Op::Add(member) };
    let applied = apply(&head, &[op], &[], &inner.device, now).map_err(|err| anyhow!("could not make the new member list: {err}"))?.ok_or_else(|| anyhow!("nothing to add"))?;
    let (chain, key) = {
        let s = inner.groups.saved.lock().unwrap();
        let g = s.get(&gid).ok_or_else(|| anyhow!("no such group"))?;
        if g.chain.head().hash() != head.hash() {
            bail!("the group changed while the device was being added; try again");
        }
        let mut chain = g.chain.clone();
        chain.push(applied.roster).map_err(|err| anyhow!("the new member list does not check out: {err}"))?;
        (chain, g.keys.for_chain(head.epoch, &g.chain).ok_or_else(|| anyhow!("the group has no key for its current epoch"))?)
    };
    // The device takes it at once, without being asked; only then is the new roster kept here.
    let rs = chain.rosters();
    let body = AddBody::linked(&rs[rs.len() - 2..], key)?;
    e.rt.block_on(net.group_request(&peer, true, PATH_GROUP_ADD, body)).map_err(|err| anyhow!("the device did not take the group: {err:#}"))?;
    let version = {
        let mut s = inner.groups.saved.lock().unwrap();
        let g = s.get_mut(&gid).ok_or_else(|| anyhow!("no such group"))?;
        if g.chain.head().hash() != head.hash() {
            bail!("the group changed while the device was being added; try again");
        }
        g.push_roster(chain.head().clone()).map_err(|err| anyhow!("the new member list does not check out: {err}"))?;
        let version = g.chain.head().version;
        inner.groups.save(&s)?;
        version
    };
    inner.groups_members_changed();
    let name = inner.name_of(&peer);
    inner.push_event_by(gid, "joined", &peer, name.clone(), true);
    inner.notify_members(gid, version, Some(&peer), name.map(|name| Joined { dev: peer.clone(), name }));
    Ok(json!({"ok": true, "group": hex(&gid), "version": version}))
}

/// What a member sends a linked device it invites ([`PATH_GROUP_INVITE`]).
#[derive(Serialize, Deserialize)]
struct LinkedInvite {
    id: String,
    group: String,
    /// The hash of the group's roster when the invite was made ([`Anchor`]; absent from an older Cache).
    #[serde(default)]
    roster: String,
    name: String,
    members: u32,
    /// The inviting member's name and Reticulum destination (where the device asks to join).
    from: String,
    dest: String,
    /// The key the device's join request is proved with (the link it came over is encrypted).
    key: String,
    expires: u64,
}

/// `group_add_linked{group, peer}`: invites a linked device to the group. The device lists the invite (`group_invites`, `linked: true`)
/// and joins only if its person says yes there (`group_answer`); the join is then an add request that another member approves (or that
/// goes in at once when the inviting member is alone). `{ok, pending: true, invite, expires}`; a device in the group already: `{ok,
/// group, version}`. A device on an older Cache cannot take the invite: the call says to update it.
fn invite_linked(e: &SyncEngine, args: &Value) -> Result<Value> {
    let inner = &e.inner;
    let gid = group_arg(args)?;
    let peer = args.get("peer").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("peer is required"))?.to_string();
    let peer_key: PublicKey = peer.parse().map_err(|_| anyhow!("that is not a device id"))?;
    let me = inner.device.public();
    let head = {
        let s = inner.groups.saved.lock().unwrap();
        let g = s.get(&gid).ok_or_else(|| anyhow!("no such group"))?;
        if !g.chain.head().is_admin(&me) {
            bail!("this device cannot add people to this group yet; try again in a minute");
        }
        g.chain.head().clone()
    };
    if head.member(&peer_key).is_some() {
        return Ok(json!({"ok": true, "group": hex(&gid), "version": head.version}));
    }
    if !inner.saved.lock().unwrap().peers.iter().any(|p| p.id == peer) {
        bail!("that device is not linked");
    }
    let (dest, _) = inner.rns_info().ok_or_else(|| anyhow!(NO_RETICULUM))?;
    let id = hex(&rand::Rng::random::<[u8; 16]>(&mut rand::rng()));
    let key: [u8; 32] = rand::Rng::random(&mut rand::rng());
    let expires = inner.code_now() + LINKED_INVITE_MS;
    let from = inner.saved.lock().unwrap().name.clone();
    let body = serde_json::to_vec(&LinkedInvite { id: id.clone(), group: hex(&gid), roster: hex(&head.hash()), name: head.name.clone(), members: head.members.len() as u32, from, dest, key: hex(&key), expires })?;
    {
        // Kept before it is sent, so an answer that comes at once finds it. The words are not used: the link is the check.
        let mut outs = inner.groups.invites_out.lock().unwrap();
        outs.push(InviteOut { id: id.clone(), group: gid, roster: Some(head.hash()), invitee: peer_key, key, words: Default::default(), expires_ms: expires, confirmed: true, strikes: 0, linked: true });
        while outs.len() > INVITES_IN_MAX {
            outs.remove(0);
        }
    }
    inner.save_invites();
    let net = inner.net.clone();
    if let Err(err) = e.rt.block_on(net.group_request(&peer, true, PATH_GROUP_INVITE, body)) {
        inner.groups.invites_out.lock().unwrap().retain(|o| o.id != id);
        inner.save_invites();
        bail!("The invite did not reach that device. If it is on, update Cache on it to add it to a group ({err:#})");
    }
    Ok(json!({"ok": true, "pending": true, "invite": id, "expires": expires}))
}

impl Inner {
    /// A linked device invites this one to a group ([`PATH_GROUP_INVITE`]): listed with the Nearby invites, until the person answers.
    fn linked_invite_serve(&self, peer: &str, body: &[u8]) -> Result<Vec<u8>> {
        let i: LinkedInvite = serde_json::from_slice(body).map_err(|_| anyhow!("not an invite"))?;
        Anchor::of_invite(&i.group, &i.roster)?;
        let key = unhex::<32>(&i.key).map_err(|_| anyhow!("not an invite"))?;
        rns_dest_bytes(&i.dest).ok_or_else(|| anyhow!("not an invite"))?;
        if i.id.len() != 32 || i.name.len() > NAME_MAX || i.from.len() > NAME_MAX {
            bail!("not an invite");
        }
        let now = self.code_now();
        let from = self.name_of(peer).unwrap_or(i.from);
        let mut v = self.groups.invites_in.lock().unwrap();
        v.retain(|x| now < x.expires_ms && x.id != i.id);
        v.push(InviteIn { id: i.id, group: i.group, roster: i.roster, name: i.name, members: i.members, from, words: Default::default(), admin_dest: i.dest, key, expires_ms: i.expires.min(now + LINKED_INVITE_MS), linked: true });
        while v.len() > INVITES_IN_MAX {
            v.remove(0);
        }
        drop(v);
        self.save_invites();
        self.groups.bump();
        self.note("Invited to a group by a linked device");
        Ok(b"ok".to_vec())
    }

    /// Tests only: rosters are adopted without their approvals (`group-approvals-lax` in the sync folder), so tests of other things may
    /// make changes with the test hooks that change a group at once. Always false in a release build.
    fn approvals_lax(&self) -> bool {
        #[cfg(feature = "test-hooks")]
        if self.dir.join("group-approvals-lax").exists() {
            return true;
        }
        false
    }

    /// This device's public Reticulum identity; [`NO_RETICULUM`] when Reticulum is not running.
    fn group_rid(&self) -> Result<[u8; 64]> {
        self.net.group_rid().ok_or_else(|| anyhow!(NO_RETICULUM))
    }

    /// The circle of every group is given to the network again (after a change of the rosters or of a key). A group's circle comes from
    /// its current epoch's key only: a removed member never receives the next key, so its codes stop matching at once. A group with no
    /// key for its current epoch (a member that missed a rotation) has no circle until the key arrives.
    pub(crate) fn groups_circles_changed(&self) {
        let rows: Vec<([u8; 16], [u8; 32])> = {
            let s = self.groups.saved.lock().unwrap();
            s.groups
                .iter()
                .filter_map(|g| {
                    let key = g.keys.get(g.chain.head().epoch)?;
                    Some((g.id(), cache_store::meet::group_circle_secret(&key.key)))
                })
                .collect()
        };
        self.net.group_set_circles(rows);
    }

    /// The members of every group are given to the network again (after any change of the rosters).
    pub(crate) fn groups_members_changed(&self) {
        let me = self.device.public();
        let mut rows: HashMap<PublicKey, ([u8; 64], Vec<GroupId>)> = HashMap::new();
        {
            let s = self.groups.saved.lock().unwrap();
            for g in &s.groups {
                for m in &g.chain.head().members {
                    if m.dev != me {
                        let row = rows.entry(m.dev).or_insert_with(|| (m.rid, Vec::new()));
                        row.0 = m.rid;
                        row.1.push(g.id());
                    }
                }
                // Empty group lists authorize a former member for roster recovery only.
                for roster in g.chain.rosters().iter().rev().skip(1) {
                    for m in &roster.members {
                        if m.dev != me {
                            rows.entry(m.dev).or_insert_with(|| (m.rid, Vec::new()));
                        }
                    }
                }
            }
        }
        self.net.group_set_members(rows.into_iter().map(|(dev, (rid, groups))| (dev.to_string(), rid, groups)).collect());
        self.groups_circles_changed();
        if self.group_exchange {
            if let Err(error) = self.reconcile_group_routes() {
                self.note(format!("Could not retire group sync routes: {error:#}"));
            }
            self.circles.group_wake.notify_one();
        }
        // The position tables follow the rosters: a member that is gone loses its records at once.
        self.positions_sync();
        self.refresh_departing();
        // What members gone from a group were told of stops goes with them.
        self.place_told_prune();
    }

    /// Tells the other members of `group` (but `skip`) that its roster has a new version; each fetches it. Owed from now: each notice
    /// is tried at once and again with a growing wait for up to 7 days (also across a restart), until the member takes it. A member
    /// that cannot be reached meanwhile learns of it at its next start, or from a bundle header.
    fn notify_members(self: &Arc<Self>, group: GroupId, _version: u64, skip: Option<&str>, joined: Option<Joined>) {
        let me = self.device.public();
        let rows: Vec<NoticeTarget> = {
            let s = self.groups.saved.lock().unwrap();
            s.get(&group).map(|g| g.chain.head().members.iter().filter(|m| m.dev != me && Some(m.dev.to_string().as_str()) != skip).map(|m| NoticeTarget { dev: m.dev, rid: m.rid }).collect()).unwrap_or_default()
        };
        let joined = joined.map(|j| (j.dev, j.name));
        self.owe_notices(rows.into_iter().map(|t| NewNotice { kind: NoticeKind::Roster, group, targets: vec![t], delay_ms: 0, note: None, joined: joined.clone(), info: None }).collect());
    }

    /// Asks `from` (a linked device or a member) for the rosters of `group`, checks them with the chain rules and adopts the winner.
    /// Whether this device's roster changed. A fetch for the group already running ends at once (`false`).
    pub(crate) async fn fetch_roster(self: &Arc<Self>, group: GroupId, from: &str) -> Result<bool> {
        Ok(self.fetch_roster_checked(group, from, false).await?.unwrap_or(false))
    }

    /// The capability probe distinguishes a busy group from a completed fetch.
    async fn fetch_roster_checked(self: &Arc<Self>, group: GroupId, from: &str, explicit_probe: bool) -> Result<Option<bool>> {
        if !self.groups.fetching.lock().unwrap().insert(group) {
            return Ok(None);
        }
        let _guard = FetchGuard(&self.groups, group);
        let linked = self.saved.lock().unwrap().peers.iter().any(|p| p.id == from);
        let started = std::time::Instant::now();
        let probe = self.net.group_rid().and_then(|_| from.parse::<PublicKey>().ok())
            .and_then(|peer| self.sync_scope(group, peer).map(|scope| (peer, scope)));
        let fetched = self.reconcile_roster(group, from, linked).await;
        if let Some((peer, scope)) = probe {
            match &fetched {
                Ok((_, observed, versions)) if scope.matches(observed) => {
                    self.observe_sync(group, peer, scope, started, versions.as_deref());
                }
                Err(err) if explicit_probe && cache_rns::is_no_response(err) => {
                    self.observe_sync(group, peer, scope, started, None);
                }
                _ => {}
            }
        }
        fetched.map(|(changed, _, _)| Some(changed))
    }

    async fn reconcile_roster(self: &Arc<Self>, group: GroupId, from: &str, linked: bool) -> Result<(bool, RosterCursor, Option<Vec<u16>>)> {
        let (got, earlier_adopted, observed) = self.fetch_roster_pages(group, from, linked).await?;
        // What the member says about who removed whom (advisory, for the log): only from a member this device lists.
        let from_member = from.parse::<PublicKey>().ok().is_some_and(|f| self.groups.saved.lock().unwrap().get(&group).is_some_and(|g| g.chain.head().member(&f).is_some()));
        if from_member {
            let mut h = self.groups.removed_hints.lock().unwrap();
            for (d, b) in got.removed.iter().filter(|(d, b)| d.parse::<PublicKey>().is_ok() && b.parse::<PublicKey>().is_ok()) {
                if h.len() >= HINTS_MAX {
                    h.clear();
                }
                h.insert(removal_key(&group, d), b.clone());
            }
        }
        let adopted = !got.rosters.is_empty() && self.adopt_rosters(group, &got.rosters, &got.proofs)?;
        if from_member {
            self.learn_names(group, from.parse::<PublicKey>().ok().as_ref(), &got.names);
        }
        Ok((earlier_adopted || adopted, observed, got.observed_versions()))
    }

    async fn fetch_roster_pages(self: &Arc<Self>, group: GroupId, from: &str, linked: bool) -> Result<(Rosters, bool, RosterCursor)> {
        #[cfg(feature = "test-hooks")]
        if self.dir.join("group-roster-pull-unavailable").exists() {
            bail!("test: outbound roster request unavailable");
        }
        let mut query = {
            let saved = self.groups.saved.lock().unwrap();
            let g = saved.get(&group).ok_or_else(|| anyhow!("no such group"))?;
            let offer = from.parse::<PublicKey>().ok().and_then(|peer| sync::current_group(&saved, &group, self.device.public(), peer));
            Query { group: hex(&group), have: Some(RosterCursor::of(g.chain.head())), page: true,
                oldest: Some(g.chain.rosters()[0].version), through: None,
                group_sync_versions: offer.map(|_| to_raw_value(sync::VERSIONS)).transpose()? }
        };
        let mut negotiated = false;
        let mut pages: Option<RosterPages> = None;
        let mut earlier_adopted = false;
        loop {
            if self.stop.load(Ordering::Relaxed) { bail!("group sync stopped"); }
            let reply = self.net.group_request(from, linked, PATH_GROUP_ROSTER, serde_json::to_vec(&query)?).await?;
            if reply.len() > SINGLE_ROSTER_BYTES { bail!("the roster reply exceeds the transfer limit"); }
            let mut got: Rosters = serde_json::from_slice(&reply).context("the member list could not be read")?;
            if !got.bases.is_empty() {
                if negotiated || query.through.is_some() || got.more || !got.rosters.is_empty() || got.bases.len() > MAX_ROSTER_BASE_HINTS {
                    bail!("inconsistent roster base negotiation");
                }
                let saved = self.groups.saved.lock().unwrap();
                let g = saved.get(&group).ok_or_else(|| anyhow!("no such group"))?;
                let common = got.bases.into_iter().find(|c| g.chain.at_version(c.version).is_some_and(|r| hex(&r.hash()) == c.hash))
                    .ok_or_else(|| anyhow!("the devices have no shared roster"))?;
                query.have = Some(common);
                negotiated = true;
                continue;
            }
            if query.through.is_none() && !got.more {
                let observed = got.rosters.last().map(RosterCursor::of).or(query.have).expect("fetch has a cursor");
                if got.through.as_ref().is_some_and(|through| through != &observed) {
                    return Err(UnverifiedRosterHead.into());
                }
                return Ok((got, earlier_adopted, observed));
            }
            let first = got.rosters.first().ok_or_else(|| anyhow!("empty roster page"))?;
            if !query.have.as_ref().is_some_and(|c| c.version.checked_add(1) == Some(first.version) && c.hash == hex(&first.parent)) {
                bail!("the roster page did not continue the requested cursor");
            }
            let last = RosterCursor::of(got.rosters.last().expect("nonempty"));
            if got.more {
                let end = got.through.as_ref().ok_or(UnverifiedRosterHead)?;
                if last.version >= end.version || query.through.as_ref().is_some_and(|pinned| pinned != end) {
                    return Err(UnverifiedRosterHead.into());
                }
                query.through = Some(end.clone());
            } else if query.through.as_ref() != Some(&last)
                || got.through.as_ref().is_some_and(|through| through != &last)
            {
                return Err(UnverifiedRosterHead.into());
            }
            if pages.is_none() {
                if !got.more { return Ok((got, earlier_adopted, last)); }
                // A LoRa link may disappear between pages. Save a verified extension now if
                // it retains our membership, so the next fetch resumes at that durable head.
                if self.adopt_roster_run(group, &got.rosters, &got.proofs, true)? {
                    earlier_adopted = true;
                    query.have = Some(last);
                    continue;
                }
            }
            let held_prefix = {
                let saved = self.groups.saved.lock().unwrap();
                let g = saved.get(&group).ok_or_else(|| anyhow!("no such group"))?;
                if pages.is_none() { pages = Some(RosterPages::new(g, first)?); }
                got.rosters.iter().take_while(|r| g.chain.at_version(r.version).is_some_and(|held| held.hash() == r.hash())).count()
            };
            let staged = pages.as_mut().expect("started");
            staged.take(&mut got, held_prefix, !self.approvals_lax())?;
            if !got.more {
                got.rosters = staged.history.split_off(staged.start);
                got.proofs = std::mem::take(&mut staged.proofs);
                return Ok((got, earlier_adopted, last));
            }
            query.have = Some(last);
        }
    }

    /// Takes in rosters another device gave: a run that follows on from one held here, checked link by link. Whether the head changed.
    ///
    /// - If the new head does not list this device, it was removed: the group is dropped here (keys, rosters, positions, events).
    /// - Keys made for a roster that lost are dropped. An admin re-applies what it had done on the branch that lost (a removal always
    ///   wins, see [`cache_groups::Merge`]), which signs the next version and, if someone is removed, makes a new key.
    /// - Members that are no longer listed get a "left" event; a key held for the head's epoch is asked for when it is missing.
    pub(crate) fn adopt_rosters(self: &Arc<Self>, group: GroupId, rosters: &[Roster], proofs: &Proofs) -> Result<bool> {
        self.adopt_roster_run(group, rosters, proofs, false)
    }

    fn adopt_roster_run(self: &Arc<Self>, group: GroupId, rosters: &[Roster], proofs: &Proofs, partial: bool) -> Result<bool> {
        let me = self.device.public();
        struct Done {
            joined: Vec<PublicKey>,
            left: Vec<(PublicKey, [u8; 64])>,
            version: u64,
            reapplied: Option<(Vec<Member>, bool)>,
            renamed: Option<(String, PublicKey)>,
            need_key: bool,
        }
        let done = {
            let mut s = self.groups.saved.lock().unwrap();
            let g = s.get_mut(&group).ok_or_else(|| anyhow!("no such group"))?;
            if partial {
                let head = g.chain.head();
                let Some(member) = head.member(&me) else { return Ok(false) };
                if !rosters.first().is_some_and(|r| r.parent == head.hash())
                    || !rosters.iter().all(|r| r.member(&me).is_some_and(|m| m.added_at == member.added_at)) {
                    return Ok(false);
                }
            }
            let before: HashMap<PublicKey, [u8; 64]> = g.chain.head().members.iter().map(|m| (m.dev, m.rid)).collect();
            let before_name = g.chain.head().name.clone();
            // Every change that needs another member's yes is adopted only with its proof (what this device holds, and what came
            // with the rosters).
            let (merged, discarded) = g.merge_rosters(rosters, proofs, !self.approvals_lax()).map_err(|e| {
                let message = format!("the member list does not check out: {e}");
                anyhow!(e).context(message)
            })?;
            if !merged.adopted {
                return Ok(false);
            }
            if g.chain.head().member(&me).is_none() {
                // Removed: the group goes, and what was kept for it.
                // Who took this device out (the member that signed the roster without it), and from what group: kept for the notification.
                let (by, name) = (g.chain.head().by.to_string(), g.chain.head().name.clone());
                s.groups.retain(|x| x.id() != group);
                self.groups.save(&s)?;
                drop(s);
                self.forget_group(group);
                self.clear_joining(&group);
                self.groups_members_changed();
                {
                    let mut gone = self.groups.gone.lock().unwrap();
                    gone.push((group, name, now_ms(), by));
                    let n = gone.len();
                    if n > 20 {
                        gone.drain(..n - 20);
                    }
                }
                self.save_local();
                self.note("Removed from a group");
                return Ok(true);
            }
            g.keys.drop_unbound(&g.chain);
            let reapplied = self.reapply_local_ops(g, merged, discarded)?;
            let head = g.chain.head();
            let joined = head.members.iter().map(|m| m.dev).filter(|d| *d != me && !before.contains_key(d)).collect();
            let left = before.iter().filter(|(d, _)| **d != me && head.member(d).is_none()).map(|(d, r)| (*d, *r)).collect();
            let need_key = g.chain.head().epoch > 0 && g.keys.get(g.chain.head().epoch).is_none();
            let renamed = (g.chain.head().name != before_name).then(|| (before_name.clone(), g.chain.head().by));
            let done = Done { joined, left, version: g.chain.head().version, reapplied, need_key, renamed };
            self.groups.save(&s)?;
            done
        };
        // A device that is no longer listed may have missed the change (it was off while the admin that signed it told it). Every
        // member that learns of it owes the device the farewell too, after a wait that differs by member (the admin that signed it
        // tells it at once, and replaces this notice if it is this device), so the device learns from whichever member it meets first.
        let owed: Vec<NewNotice> = done
            .left
            .iter()
            .map(|(dev, rid)| {
                let mut h = blake3::Hasher::new();
                h.update(me.as_bytes());
                h.update(dev.as_bytes());
                let jitter = u64::from_be_bytes(h.finalize().as_bytes()[..8].try_into().expect("8 bytes")) % GONE_PEER_DELAY_MS;
                NewNotice { kind: NoticeKind::Gone, group, targets: vec![NoticeTarget { dev: *dev, rid: *rid }], delay_ms: GONE_PEER_DELAY_MS + jitter, note: None, joined: None, info: None }
            })
            .collect();
        self.owe_notices(owed);
        self.spend_admissions(&group, &done.left.iter().map(|(d, _)| *d).collect::<Vec<_>>());
        if let Some((gone, rotated)) = done.reapplied {
            self.finish_change(group, gone, rotated);
        } else {
            self.groups_members_changed();
        }
        // Every member is equal: an admin makes any member that is not one an admin too.
        if let Err(e) = self.equalize(group) {
            self.note(format!("Could not make every member equal: {e:#}"));
        }
        for dev in done.joined {
            let dev = dev.to_string();
            let name = self.name_of(&dev);
            self.push_event(group, "joined", &dev, name);
        }
        for (dev, _) in done.left {
            let dev = dev.to_string();
            let name = self.name_of(&dev);
            self.push_event(group, "left", &dev, name);
        }
        if let Some((old, by)) = done.renamed {
            let new = self.groups.saved.lock().unwrap().get(&group).map(|g| g.chain.head().name.clone()).unwrap_or_default();
            let by_s = by.to_string();
            self.record_activity(group, "renamed", json!({"old": old, "name": new, "by": by_s, "by_name": self.shown_name(&by_s), "self": by == me}));
        }
        if done.need_key {
            self.pull_key_in_background(group);
        }
        self.note(format!("Group member list updated to version {}", done.version));
        Ok(true)
    }

    /// At start: asks the other members of each group for their rosters (a few of them each), in case this device missed a change.
    pub(crate) async fn groups_fetch_all(self: Arc<Self>) {
        let me = self.device.public();
        let asks: Vec<(GroupId, Vec<String>)> = {
            let s = self.groups.saved.lock().unwrap();
            s.groups.iter().map(|g| (g.id(), g.chain.head().members.iter().filter(|m| m.dev != me).take(START_ASK).map(|m| m.dev.to_string()).collect())).collect()
        };
        for (group, devs) in asks {
            for dev in devs {
                if self.stop.load(Ordering::Relaxed) {
                    return;
                }
                let _ = self.fetch_roster(group, &dev).await;
            }
        }
        // A key for the head's epoch that was missed (the grant did not arrive while this device was off) is asked for.
        let lacking: Vec<GroupId> = self.groups.saved.lock().unwrap().groups.iter().filter(|g| g.chain.head().epoch > 0 && g.keys.get(g.chain.head().epoch).is_none()).map(|g| g.id()).collect();
        for group in lacking {
            self.pull_key_in_background(group);
        }
        // Groups made before every member was equal: an admin signs the next roster with every member an admin (once; nothing
        // changes when all are admins already).
        let all: Vec<GroupId> = self.groups.saved.lock().unwrap().groups.iter().map(|g| g.id()).collect();
        for group in all {
            if let Err(e) = self.equalize(group) {
                self.note(format!("Could not make every member equal: {e:#}"));
            }
        }
    }

    /// Every member of a group is equal: when this device is an admin and the head lists members that are not, signs the next roster
    /// making each of them an admin (through the same pending-operation path as `group_make_admin`, so two admins doing it at once
    /// converge). Does nothing when all are admins, or when this device is not one (an admin does it when it runs).
    pub(crate) fn equalize(self: &Arc<Self>, gid: GroupId) -> Result<()> {
        let me = self.device.public();
        let t = now_ms();
        let committed = {
            let mut s = self.groups.saved.lock().unwrap();
            let Some(g) = s.get_mut(&gid) else { return Ok(()) };
            let head = g.chain.head();
            if !head.is_admin(&me) {
                return Ok(());
            }
            let ops: Vec<PendingOp> = head.members.iter().filter(|m| !m.admin).map(|m| PendingOp { by: me, t, op: Op::MakeAdmin(m.dev) }).collect();
            if ops.is_empty() {
                return Ok(());
            }
            let done = self.commit_ops(g, &ops, &[], None)?;
            if done.is_some() {
                self.groups.save(&s)?;
            }
            done
        };
        if let Some((gone, rotated)) = committed {
            self.finish_change(gid, gone, rotated);
        }
        Ok(())
    }

    /// A request on a group path, from a linked device or from a member that is not linked.
    pub(crate) async fn groups_serve(self: &Arc<Self>, peer: &str, linked: bool, path: &str, body: &[u8]) -> Result<Vec<u8>> {
        if path == PATH_GROUP_JOIN {
            return self.join_serve(body);
        }
        let asker: PublicKey = peer.parse().map_err(|_| anyhow!("not a device id"))?;
        match path {
            PATH_GROUP_IDENTITY => {
                if !linked {
                    bail!("not a linked device");
                }
                #[allow(unused_mut)]
                let mut rid = self.group_rid()?;
                #[cfg(feature = "test-hooks")]
                if self.dir.join("group-identity-wrong").exists() {
                    // Test hook: an identity that is not the one this device's address was made from, but that its key vouches for.
                    for b in rid.iter_mut() {
                        *b = rand::random();
                    }
                }
                let vouch = self.device.sign(&rid).to_bytes();
                Ok(serde_json::to_vec(&IdentityReply { rid: hex(&rid), vouch: hex(&vouch) })?)
            }
            PATH_GROUP_ADD => {
                if !linked {
                    bail!("not a linked device");
                }
                // A device is not put in a group without saying yes on its own screen: an older Cache that adds it at once is refused
                // (the test hook that does the same is the only exception, and only in test builds).
                #[cfg(not(feature = "test-hooks"))]
                bail!("This device asks before it joins a group. Update Cache on your device to add it");
                #[cfg(feature = "test-hooks")]
                {
                    self.take_group_new(body, None, false)?;
                    Ok(b"ok".to_vec())
                }
            }
            PATH_GROUP_INVITE => {
                if !linked {
                    bail!("not a linked device");
                }
                self.linked_invite_serve(peer, body)
            }
            PATH_GROUP_ROSTER => {
                if body.len() > ROSTER_PAGE_BYTES { bail!("the roster request exceeds the transfer limit"); }
                let mut q: Query = serde_json::from_slice(body).map_err(|_| anyhow!("not a roster request"))?;
                let offer = q.group_sync_versions.take();
                let versions = offer.as_deref().and_then(sync_versions);
                let gid = unhex::<16>(&q.group).map_err(|_| anyhow!("not a group id"))?;
                let my_name = self.saved.lock().unwrap().name.clone();
                let s = self.groups.saved.lock().unwrap();
                let g = s.get(&gid).ok_or_else(|| anyhow!("unknown group"))?;
                if g.chain.head().member(&asker).is_none() {
                    // A device that was a member and was removed (or left) while it was away, and whose farewell no longer comes (it is
                    // given up after 7 days): it is told now, with the same farewell, so it drops the group instead of holding it on.
                    if let Some(authorized) = farewell(g, &asker) {
                        let reply = q.reply(g, authorized, true, &HashMap::new(), &BTreeMap::new())?;
                        // Old devices cannot ask for another page. If their head may precede
                        // this bounded reply, restore a single durable outgoing farewell:
                        // the sender can discover their cursor even after the old queue expired.
                        if q.needs_reverse_delivery(authorized, self.groups.peer_roster(gid, asker).as_ref(), &reply)? {
                            let parent = &authorized[authorized.len() - 2];
                            let member = parent.member(&asker).expect("farewell follows this membership");
                            let target = NoticeTarget { dev: asker, rid: member.rid };
                            drop(s);
                            self.restore_notice(gid, target, NoticeKind::Gone);
                        }
                        return Ok(reply);
                    }
                    bail!("not a member of that group");
                }
                let capability = if offer.is_some() {
                    q.group_sync_versions = Some(to_raw_value(&())?);
                    let head = RosterCursor::of(g.chain.head());
                    if let Some(group) = sync::current_group(&s, &gid, self.device.public(), asker)
                        .filter(|_| q.through.as_ref().is_none_or(|through| through == &head))
                    {
                        if versions.is_some() {
                            q.group_sync_versions = Some(to_raw_value(sync::VERSIONS)?);
                        }
                        (q.have.as_ref() == Some(&head)).then_some(sync::RosterScope::from(group))
                    } else {
                        None
                    }
                } else {
                    None
                };
                // Who removed the devices that were in this group and are not listed any more, as far as this device knows (advisory,
                // for the other's log): never a device removed from another group.
                let prefix = removal_key(&gid, "");
                let removed: HashMap<String, String> = self.groups.removed_log.lock().unwrap().iter().filter_map(|(key, by)| {
                    let dev = key.strip_prefix(&prefix)?;
                    let id = dev.parse::<PublicKey>().ok()?;
                    (g.chain.head().member(&id).is_none() && g.chain.rosters().iter().any(|r| r.member(&id).is_some()))
                        .then(|| (dev.to_string(), by.clone()))
                }).collect();
                let confirmed = self.groups.peer_roster(gid, asker);
                let rows = g.chain.rosters();
                let requested = if q.have.is_none() && !q.page && q.through.is_none() {
                    // The old receiver requires at least one signed row, even at the head.
                    confirmed.as_ref().and_then(|c| c.successors(rows)).map(|after| {
                        let count = after.len().clamp(1, LEGACY_ROSTER_WINDOW);
                        &rows[rows.len() - count..]
                    }).unwrap_or(rows)
                } else { rows };
                let reply = q.reply(g, requested, false, &removed, &names_to_give(g, &self.device.public(), &my_name))?;
                if let Some(scope) = capability {
                    if self.groups.sync_capabilities.lock().unwrap().observe(gid, asker, scope, versions.as_deref()) {
                        self.groups.bump();
                    }
                }
                if q.needs_reverse_delivery(rows, confirmed.as_ref(), &reply)? {
                    let member = g.chain.head().member(&asker).expect("current member");
                    let target = NoticeTarget { dev: asker, rid: member.rid };
                    drop(s);
                    self.restore_notice(gid, target, NoticeKind::Roster);
                }
                Ok(reply)
            }
            PATH_GROUP_KEY => self.key_serve(asker, body),
            PATH_GROUP_GONE => {
                // The admin that removed this device tells it, with the rosters: they are checked like any others, and a head that
                // does not list this device drops the group.
                let r: Rosters2 = serde_json::from_slice(body).map_err(|_| anyhow!("not a farewell"))?;
                let gid = unhex::<16>(&r.group).map_err(|_| anyhow!("not a group id"))?;
                if self.groups.saved.lock().unwrap().get(&gid).is_some() {
                    self.adopt_notice_rosters(gid, asker, &r.rosters, &r.proofs)?;
                }
                Ok(b"ok".to_vec())
            }
            PATH_GROUP_LEAVE => self.leave_serve(asker, body),
            PATH_GROUP_REQ => self.req_serve(asker, body),
            PATH_GROUP_PLACE => self.place_serve(asker, body),
            PATH_GROUP_NOTICE => {
                let n: Notice = serde_json::from_slice(body).map_err(|_| anyhow!("not a notice"))?;
                let gid = unhex::<16>(&n.group).map_err(|_| anyhow!("not a group id"))?;
                let newer = {
                    let s = self.groups.saved.lock().unwrap();
                    s.get(&gid).is_some_and(|g| g.chain.head().member(&asker).is_some() && n.version > g.chain.head().version)
                };
                if newer {
                    // A device that joined says who it is (advisory), for the event this device records when it has the roster.
                    if let Some(j) = n.joined.filter(|j| j.name.len() <= NAME_MAX && j.dev.parse::<PublicKey>().is_ok()) {
                        let mut h = self.groups.hints.lock().unwrap();
                        if h.len() >= HINTS_MAX {
                            h.clear();
                        }
                        h.insert(j.dev, j.name);
                    }
                    self.fetch_in_background(gid, peer.to_string(), n.version);
                }
                Ok(b"ok".to_vec())
            }
            _ => bail!("unknown path"),
        }
    }

    /// Fetches the rosters from `from` in the background until this device holds at least version `want` (a few tries, a growing wait
    /// between them): the member may be busy or the link not up yet.
    fn fetch_in_background(self: &Arc<Self>, group: GroupId, from: String, want: u64) {
        let inner = self.clone();
        self.runtime.spawn(async move {
            for wait in FETCH_RETRY_SECS {
                tokio::time::sleep(std::time::Duration::from_secs(wait)).await;
                if inner.stop.load(Ordering::Relaxed) {
                    return;
                }
                let held = inner.groups.saved.lock().unwrap().get(&group).map(|g| g.chain.head().version);
                match held {
                    Some(v) if v < want => {}
                    _ => return,
                }
                let _ = inner.fetch_roster(group, &from).await;
            }
        });
    }

    /// A rotation or farewell normally needs just one transition. If the parent is unknown,
    /// pull the missing signed history. Returning the error keeps the grant in the sender's
    /// durable retry queue until this receiver can verify it.
    fn adopt_notice_rosters(self: &Arc<Self>, group: GroupId, from: PublicKey, rosters: &[Roster], proofs: &Proofs) -> Result<bool> {
        let result = self.adopt_rosters(group, rosters, proofs);
        if let Err(e) = &result {
            if e.downcast_ref::<cache_groups::RosterError>() == Some(&cache_groups::RosterError::UnknownBase) {
                let known = self.groups.saved.lock().unwrap().get(&group).map(|g|
                    g.chain.head().members.iter().map(|m| m.dev).filter(|d| *d != self.device.public() && *d != from).collect::<Vec<_>>()
                ).unwrap_or_default();
                let inner = self.clone();
                self.runtime.spawn(async move {
                    // The authenticated sender may have joined since our last roster. The
                    // transport will use it only if linked or reachable as a group member.
                    for dev in std::iter::once(from).chain(known) {
                        if inner.stop.load(Ordering::Relaxed) { return; }
                        if matches!(inner.fetch_roster(group, &dev.to_string()).await, Ok(true)) { return; }
                    }
                });
                return result.map_err(|e| e.context(format!("UnknownBase: {CATCHUP_REQUESTED}")));
            }
        }
        result
    }

    /// [`Inner::take_group_new`] for a device that asked to join (a code, a Nearby invite): when the group is new here, its log starts with what
    /// happened to this device: that it asked (`asked_at`, Unix ms, when a member had to say yes), who said yes, and that it joined.
    /// `request`: the id of the request this device made and polled for it (none: a code or an invite answered at once).
    pub(super) fn take_joined(self: &Arc<Self>, body: &[u8], asked_at: Option<u64>, request: Option<&str>, anchor: Option<&Anchor>) -> Result<GroupId> {
        self.take_joined_new(body, asked_at, request, anchor).map(|(g, _)| g)
    }

    /// Also returns the generation this admission established for a conditional leave.
    fn take_joined_new(self: &Arc<Self>, body: &[u8], asked_at: Option<u64>, request: Option<&str>, anchor: Option<&Anchor>) -> Result<(GroupId, Took)> {
        let by = serde_json::from_slice::<AddBody>(body).ok().and_then(|a| a.by).filter(|b| !b.is_empty());
        let (gid, took) = self.take_group_new(body, anchor, false)?;
        self.settle_joining(&gid, request);
        let me = self.device.public().to_string();
        let name = self.saved.lock().unwrap().name.clone();
        let now = now_ms();
        {
            let mut s = self.groups.saved.lock().unwrap();
            if let Some(g) = s.get_mut(&gid).filter(|g| g.activity.is_empty()) {
                let mut t = now;
                if let Some(asked) = asked_at {
                    t = asked.min(now);
                    g.record(t, "join_requested", json!({"dev": me, "name": name, "kind": "join", "self": true, "you": true}));
                    t = now.max(t + 1);
                    g.record(t, "join_approved", json!({"dev": me, "name": name, "kind": "join", "by_name": by, "self": false, "you": true}));
                    t += 1;
                }
                g.record(t, "joined", json!({"dev": me, "name": name, "self": true, "you": true}));
                let _ = self.groups.save(&s);
            }
        }
        self.groups.bump();
        Ok((gid, took))
    }

    /// A linked device hands over a group: its rosters and the key. The rosters are checked in full, this device must be in the
    /// head roster with the identity it has, and the key must be bound to one of the rosters. Says whether the group is new here (it was not held before). With the invite's [`Anchor`], the group must be
    /// the one invited to and the rosters must reach back to the roster it named ([`STALE_INVITE`] when they no longer do).
    fn take_group_new(self: &Arc<Self>, body: &[u8], anchor: Option<&Anchor>, withdrawal: bool) -> Result<(GroupId, Took)> {
        let add: AddBody = serde_json::from_slice(body).map_err(|_| anyhow!("not a group"))?;
        let chain = Chain::load(add.rosters).map_err(|e| anyhow!("the member list does not check out: {e}"))?;
        let me = self.device.public();
        let head = chain.head();
        let mine = head.member(&me).ok_or_else(|| anyhow!("this device is not in that group"))?;
        if mine.rid != self.group_rid()? {
            bail!("the member list has another identity for this device");
        }
        // The roster the invite named, as this chain holds it.
        let named = match anchor {
            Some(a) => {
                if a.group().is_some_and(|g| g != head.group) {
                    bail!("that is not the group this device was invited to");
                }
                match a {
                    Anchor::Group(_) => None,
                    _ => Some(a.named_in(&chain).ok_or_else(|| anyhow!(STALE_INVITE))?),
                }
            }
            None => None,
        };
        if add.key.epoch != head.epoch || !add.key.bound_in(&chain) {
            bail!("the group key does not belong to that member list");
        }
        let group = head.group;
        let new;
        let took;
        let mut reapplied = None;
        {
            let mut s = self.groups.saved.lock().unwrap();
            new = s.get(&group).is_none();
            match s.get_mut(&group) {
                Some(g) => {
                    // Validate the entire admission before updating the held group: a
                    // key from a losing fork can be valid in that offer alone.
                    let mut candidate = g.clone();
                    let (merged, discarded) = candidate.merge_rosters(chain.rosters(), &add.proofs, !self.approvals_lax()).map_err(|e| anyhow!("the member list does not check out: {e}"))?;
                    if merged.adopted {
                        candidate.keys.drop_unbound(&candidate.chain);
                    }
                    candidate.keys.accept(add.key, &candidate.chain).map_err(|e| anyhow!("the group key was refused: {e}"))?;
                    if merged.adopted {
                        reapplied = self.reapply_local_ops(&mut candidate, merged, discarded)?;
                    }
                    *g = candidate;
                }
                None => {
                    // New to the group: the roster that added this device, and every one after it, is checked as every member checks a
                    // roster (see `Proofs::check_from_member`; what came before it this device has nothing older to check against).
                    if !self.approvals_lax() {
                        add.proofs.check_from_member(chain.rosters(), &me).map_err(|e| anyhow!("the member list does not check out: {e}"))?;
                        if let Some(roster) = named {
                            add.proofs.check_from_anchor(chain.rosters(), &roster).map_err(|e| anyhow!("the member list does not check out: {e}"))?;
                        }
                    }
                    let keys = cache_groups::KeyRing::from_keys(group, vec![add.key]);
                    let mut g = GroupState::from_verified_chain(chain, keys);
                    g.index_proofs(&add.proofs);
                    g.proofs.extend(&add.proofs);
                    s.groups.push(g);
                }
            }
            self.groups.save(&s)?;
            // A newly installed group gets its own generation, even when installed just to leave it.
            // Another withdrawal for that same membership leaves its generation and pending leave alone.
            let mut admissions = self.groups.admitted.lock().unwrap();
            let generation = admissions.entry(group).or_default();
            if new || !withdrawal {
                *generation += 1;
            }
            took = Took { new, admission: *generation };
        }
        self.learn_names(group, None, &add.names);
        if let Some((gone, rotated)) = reapplied {
            self.finish_change(group, gone, rotated);
        } else {
            self.groups_members_changed();
        }
        self.note("Added to a group");
        Ok((group, took))
    }

    /// A successful join to an already-held group supersedes any pending conditional leave.
    fn admit_held(&self, gid: &GroupId) -> Option<u64> {
        let s = self.groups.saved.lock().unwrap();
        s.get(gid)?;
        let mut a = self.groups.admitted.lock().unwrap();
        let n = a.entry(*gid).or_default();
        *n += 1;
        Some(*n)
    }

    /// A Cache message from a member came in as LXMF. A message id seen before (a retry) is dropped; a bundle whose header names a
    /// higher roster version than this device holds makes it fetch the rosters from the sender.
    pub(crate) fn groups_lxmf(self: &Arc<Self>, message_id: [u8; 32], from: &str, payload: &[u8]) {
        if !self.groups.seen.lock().unwrap().insert(message_id) {
            return;
        }
        let Ok(header) = cache_groups::bundle::peek_header(payload) else { return };
        let Ok(sender) = from.parse::<PublicKey>() else { return };
        let behind = {
            let s = self.groups.saved.lock().unwrap();
            s.groups.iter().find(|g| cache_groups::tag(&g.id()) == header.group).filter(|g| g.chain.head().member(&sender).is_some() && (g.chain.head().version as u32) < header.roster_version).map(|g| g.id())
        };
        if let Some(group) = behind {
            self.fetch_in_background(group, from.to_string(), u64::from(header.roster_version));
        }
        // The records: decoded, from a member of the group the header names only, merged newest-wins.
        self.positions_take(&sender, payload);
    }
}

// ---- invites (G6) ----

/// `group_invite_code{group}`: a code for a group, good for 24 hours for any number of devices; the device announces itself more
/// often while it is live so a joiner can hear it.
fn invite_code(e: &SyncEngine, args: &Value) -> Result<Value> {
    let inner = &e.inner;
    let gid = group_arg(args)?;
    let me = inner.device.public();
    let (dest_hex, _) = inner.rns_info().ok_or_else(|| anyhow!(NO_RETICULUM))?;
    let dest = rns_dest_bytes(&dest_hex).ok_or_else(|| anyhow!("bad Reticulum destination"))?;
    let code = {
        let s = inner.groups.saved.lock().unwrap();
        if s.sharing_off() {
            bail!("turn on Groups to make an invite");
        }
        let g = s.get(&gid).ok_or_else(|| anyhow!("no such group"))?;
        if !g.chain.head().is_admin(&me) {
            bail!("this device cannot invite people to this group yet; try again in a minute");
        }
        inner.groups.codes.issue(gid, g.chain.head().hash(), inner.code_now())?
    };
    inner.start_code_announcements(code.gen);
    Ok(json!({"code": encode_code(&dest, &code.secret, Some(code.tag())), "anchor": code.anchor().text(), "expires": code.expires_ms, "valid_secs": CODE_WINDOW_MS / 1000, "per_group": true}))
}

/// `group_join_code{code, anchor?, name?}`: finds the admin by listening for an announce whose destination starts with the code's
/// prefix, then asks it to join. The request may carry a chosen name without renaming this device.
fn join_code(e: &SyncEngine, args: &Value) -> Result<Value> {
    let inner = &e.inner;
    let code = args.get("code").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("code is required"))?;
    let (prefix, secret, tag) = decode_code(code)?;
    let name = args.get("name").map(|_| name_arg(args)).transpose()?;
    // The link or QR the code came in carries the group and its roster (`group_invite_code`'s `anchor`); a typed code carries their tag
    // (one from an older Cache, nothing).
    let anchor = match args.get("anchor").and_then(|v| v.as_str()).filter(|a| !a.trim().is_empty()) {
        Some(a) => Some(Anchor::parse(a)?),
        None => tag.map(Anchor::Tag),
    };
    // A link, QR or Nearby code for a group this device holds already: said so, and nothing is asked (the screen shows the group; it
    // never undoes a join that changed nothing).
    // Counted as an admission, so a withdrawal holding the group only to leave it keeps it.
    if let Some((g, n)) = anchor.and_then(|a| a.group()).and_then(|g| inner.admit_held(&g).map(|n| (g, n))) {
        return Ok(json!({"ok": true, "group": hex(&g), "already_member": true, "admission": n}));
    }
    // A shorter wait is for tests of the plain failure.
    let wait = code_listen_secs(inner.net.group_links_all_slow(), args.get("wait_secs").and_then(|v| v.as_u64()));
    let my_dest = inner.rns_info().map(|r| r.0);
    let i2 = inner.clone();
    e.rt.block_on(async move { i2.join_by_code(prefix, secret, my_dest, wait, anchor, name.as_deref()).await })
}

/// `group_invite_nearby{group, nearby_id}`: the exchange with the listed device; answers when both hold the same three words.
fn invite_nearby(e: &SyncEngine, args: &Value) -> Result<Value> {
    let inner = &e.inner;
    let gid = group_arg(args)?;
    let nearby = args.get("nearby_id").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("nearby_id is required"))?.to_string();
    let me = inner.device.public();
    let head = {
        let s = inner.groups.saved.lock().unwrap();
        let g = s.get(&gid).ok_or_else(|| anyhow!("no such group"))?;
        if !g.chain.head().is_admin(&me) {
            bail!("this device cannot invite people to this group yet; try again in a minute");
        }
        g.chain.head().clone()
    };
    let id = hex(&rand::Rng::random::<[u8; 16]>(&mut rand::rng()));
    let (from, kind) = inner.nearby_self();
    let info = json!({"id": id, "group": hex(&gid), "roster": hex(&head.hash()), "name": head.name, "members": head.members.len(), "from": from});
    let net = inner.net.clone();
    e.rt.block_on(async move { net.nearby_invite(nearby, from, kind, info).await })?;
    let start = std::time::Instant::now();
    loop {
        {
            let outs = inner.groups.invites_out.lock().unwrap();
            if let Some(o) = outs.iter().find(|o| o.id == id) {
                return Ok(json!({"invite": id, "words": o.words, "expires": o.expires_ms, "valid_secs": NEARBY_INVITE_WINDOW_MS / 1000}));
            }
        }
        let st = inner.net.nearby_state();
        if st["state"] == "dropped" {
            if st["reason"] == "update" {
                bail!("That phone needs to update Cache to join a group");
            }
            bail!("the invite did not go through ({})", st["reason"].as_str().unwrap_or("dropped"));
        }
        if start.elapsed() > std::time::Duration::from_secs(45) {
            bail!("the other device did not answer the invite in time");
        }
        std::thread::sleep(std::time::Duration::from_millis(250));
    }
}

/// `group_invite_confirm{invite}`: the inviter checked that the three words match on both phones; only now will the other device's
/// join be taken.
fn invite_confirm(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    let id = args.get("invite").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("invite is required"))?;
    let now = inner.code_now();
    let mut outs = inner.groups.invites_out.lock().unwrap();
    outs.retain(|o| now < o.expires_ms);
    let o = outs.iter_mut().find(|o| o.id == id).ok_or_else(|| anyhow!("that invite is not being offered any more"))?;
    o.confirmed = true;
    Ok(json!({"ok": true}))
}

/// `group_invites`: the Nearby invites this device was given.
fn invites(inner: &Arc<Inner>) -> Value {
    let now = inner.code_now();
    let mut v = inner.groups.invites_in.lock().unwrap();
    v.retain(|i| now < i.expires_ms);
    let rows: Vec<Value> = v
        .iter()
        .rev()
        .map(|i| json!({"invite": i.id, "group": i.group, "name": i.name, "members": i.members, "from": i.from, "words": if i.linked { json!([]) } else { json!(i.words) }, "linked": i.linked, "expires": i.expires_ms}))
        .collect();
    json!({"invites": rows})
}

/// `group_answer{invite, join}`: Join asks the inviter to take this device in (it waits for the inviter's tap on the words); Not now
/// drops the invite here and tells the inviter, leaving no trace.
fn answer(e: &SyncEngine, args: &Value) -> Result<Value> {
    let inner = &e.inner;
    let id = args.get("invite").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("invite is required"))?.to_string();
    let join = args.get("join").and_then(|v| v.as_bool()).ok_or_else(|| anyhow!("join is required"))?;
    let now = inner.code_now();
    let (admin_dest, key, anchor, held_back) = {
        let mut v = inner.groups.invites_in.lock().unwrap();
        v.retain(|i| now < i.expires_ms);
        let i = v.iter().find(|i| i.id == id).ok_or_else(|| anyhow!("that invite is not there any more"))?;
        // A Nearby invite whose details wait for the inviter's tap on the words has no group yet (see `join_serve`, `details`).
        let held_back = i.group.is_empty() && !i.linked;
        (i.admin_dest.clone(), i.key, if held_back { Ok(None) } else { Anchor::of_invite(&i.group, &i.roster).map(Some) }, held_back)
    };
    // A join is checked against what the invite named; an invite whose group or roster hash does not read is refused (declining it
    // needs neither).
    let mut anchor: Option<Anchor> = if join { anchor? } else { None };
    // Join, for a group this device holds already: said so, and nothing is asked; the invite is done with.
    if let Some((g, n)) = anchor.and_then(|a| a.group()).filter(|_| join).and_then(|g| inner.admit_held(&g).map(|n| (g, n))) {
        inner.groups.invites_in.lock().unwrap().retain(|i| i.id != id);
        inner.save_invites();
        inner.groups.bump();
        return Ok(json!({"ok": true, "group": hex(&g), "already_member": true, "admission": n}));
    }
    if !join {
        inner.groups.invites_in.lock().unwrap().retain(|i| i.id != id);
        inner.save_invites();
        inner.groups.bump();
        let (i2, id2) = (inner.clone(), id);
        inner.runtime.spawn(async move {
            let _ = i2.join_request(&admin_dest, invite_mac_key(&key), Some(&id2), true, None, false, None, None, false).await;
        });
        return Ok(json!({"ok": true}));
    }
    let i2 = inner.clone();
    let id2 = id.clone();
    let dest2 = admin_dest.clone();
    // Either the group (the inviting member was alone: in at once), or the request that waits for another member's yes.
    let got = e.rt.block_on(async move {
        let start = std::time::Instant::now();
        loop {
            let ask_details = held_back && anchor.is_none();
            let reply = i2.join_request(&dest2, invite_mac_key(&key), Some(&id2), false, None, false, anchor, None, ask_details).await?;
            if ask_details {
                // The inviter tapped: it gives the group now. What it named is what the join is checked against, as for any invite.
                if let Some(d) = serde_json::from_slice::<Value>(&reply).ok().and_then(|v| v.get("details").cloned()) {
                    let info: InviteDetails = serde_json::from_value(d).map_err(|_| anyhow!("not an invite"))?;
                    let a = Anchor::of_invite(&info.group, &info.roster)?;
                    if info.name.len() > NAME_MAX || info.from.len() > NAME_MAX {
                        bail!("not an invite");
                    }
                    {
                        let mut v = i2.groups.invites_in.lock().unwrap();
                        if let Some(i) = v.iter_mut().find(|i| i.id == id2) {
                            (i.group, i.roster, i.name, i.members) = (info.group, info.roster, info.name, info.members);
                            if !info.from.is_empty() {
                                i.from = info.from;
                            }
                        }
                    }
                    i2.groups.bump();
                    if let Some((g, n)) = a.group().and_then(|g| i2.admit_held(&g).map(|n| (g, n))) {
                        break Ok::<Value, anyhow::Error>(json!({"ok": true, "group": hex(&g), "already_member": true, "admission": n}));
                    }
                    anchor = Some(a);
                    continue;
                }
            }
            if let Some(v) = serde_json::from_slice::<Value>(&reply).ok().filter(|v| v.get("wait") == Some(&json!(true))) {
                if let Some(req) = v.get("request").and_then(|x| x.as_str()) {
                    let group_name = v.get("group_name").and_then(|x| x.as_str()).unwrap_or_default().to_string();
                    let expires = v.get("expires").and_then(|x| x.as_u64()).unwrap_or(0);
                    i2.start_joining(dest2.clone(), req.to_string(), group_name.clone(), expires, anchor);
                    break Ok::<Value, anyhow::Error>(json!({"ok": true, "pending": true, "request": req, "group_name": group_name, "expires": expires}));
                }
                if start.elapsed() > std::time::Duration::from_secs(INVITE_JOIN_WAIT_SECS) {
                    bail!("the other device has not confirmed the words yet");
                }
                tokio::time::sleep(std::time::Duration::from_secs(2)).await;
                continue;
            }
            // `already_member`: the group was held here before (the inviter gave it as it is): nothing changed by this join.
            let (g, took) = i2.take_joined_new(&reply, None, None, anchor.as_ref())?;
            break Ok(json!({"ok": true, "group": hex(&g), "already_member": !took.new, "admission": took.admission}));
        }
    })?;
    inner.groups.invites_in.lock().unwrap().retain(|i| i.id != id);
    inner.save_invites();
    inner.groups.bump();
    Ok(got)
}

impl Inner {
    /// Holding the outgoing-invites lock through rename keeps a delayed writer from restoring an older snapshot.
    fn write_invites(&self, out: &[InviteOut]) -> std::io::Result<()> {
        use std::io::Write;

        let file = self.groups.file.with_file_name("group-invites.json");
        let saved = SavedInvites {
            out: out.iter().filter(|o| o.linked).cloned().collect(),
            ins: self.groups.invites_in.lock().unwrap().iter().filter(|i| i.linked).cloned().collect(),
        };
        let bytes = serde_json::to_vec(&saved).map_err(std::io::Error::other)?;
        let guard = cache_temp::Writer::new(&file)?;
        guard.legacy("group-invites.", ".tmp", false)?;
        let tmp = guard.path().to_path_buf();
        let mut writer = std::fs::File::create_new(&tmp)?;
        let result = writer.write_all(&bytes);
        drop(writer);
        let result = result.and_then(|_| std::fs::rename(&tmp, file));
        if result.is_err() {
            let _ = std::fs::remove_file(tmp);
        }
        result
    }

    fn save_invites(&self) {
        let out = self.groups.invites_out.lock().unwrap();
        if let Err(e) = self.write_invites(&out) {
            self.note(format!("Could not save the invites to and from linked devices: {e}"));
        }
    }
}

impl Inner {
    pub(crate) fn group_delete_actor(&self, group: GroupId, author: &str) -> crate::circles::DeleteActor {
        let member = self.name_of(author).unwrap_or_else(|| author.chars().take(12).collect());
        let saved = self.groups.saved.lock().unwrap();
        let name = saved.get(&group).map(|g| g.chain.head().name.clone()).unwrap_or_else(|| hex(&group));
        crate::circles::DeleteActor { member, group: name }
    }

    pub(crate) fn group_delete_activity(&self, group: GroupId, id: &str, at: u64, data: Value) -> Result<()> {
        let mut saved = self.groups.saved.lock().unwrap();
        if let Some(group) = saved.get_mut(&group) {
            group.record_or_replace(at, "item_deleted", id, data);
            self.groups.save(&saved)?;
        }
        Ok(())
    }

    /// The name of a device as far as this one knows it: a name a member gave when it joined, or a linked device's name.
    fn name_of(&self, dev: &str) -> Option<String> {
        self.groups.hints.lock().unwrap().get(dev).cloned().or_else(|| self.saved.lock().unwrap().peers.iter().find(|p| p.id == dev).map(|p| p.name.clone()))
    }

    /// Keeps the names given for the members of `group` (each device's own name, when `from` is that device, replaces the one held).
    /// Names for devices the head does not list, or for this device, are not taken. Never call it with the groups lock held.
    pub(super) fn learn_names(&self, group: GroupId, from: Option<&PublicKey>, names: &BTreeMap<String, String>) {
        if names.is_empty() {
            return;
        }
        let me = self.device.public();
        let mut learned = Vec::new();
        {
            let mut s = self.groups.saved.lock().unwrap();
            let Some(g) = s.get_mut(&group) else { return };
            let head = g.chain.head().clone();
            for (d, n) in names {
                let Ok(dev) = d.parse::<PublicKey>() else { continue };
                if dev == me || head.member(&dev).is_none() {
                    continue;
                }
                if g.learn_name(d, n, from == Some(&dev)) {
                    learned.push((d.clone(), g.names[d].clone()));
                }
            }
            if !learned.is_empty() {
                let _ = self.groups.save(&s);
            }
        }
        let mut h = self.groups.hints.lock().unwrap();
        for (d, n) in learned {
            if h.len() >= HINTS_MAX {
                h.clear();
            }
            h.insert(d, n);
        }
    }

    /// Keeps who removed `dev` (kept across a restart), so a member that only learns of the removal from a roster can still say "removed".
    fn note_removed(&self, group: &GroupId, dev: &str, by: &str) {
        {
            let mut l = self.groups.removed_log.lock().unwrap();
            if l.len() >= 200 {
                l.clear();
            }
            l.insert(removal_key(group, dev), by.to_string());
        }
        self.save_local();
    }

    /// Adds to a group's list of what happened to its members (the newest last; the oldest go first), and to the group's activity log.
    fn push_event(&self, group: GroupId, kind: &'static str, dev: &str, name: Option<String>) {
        self.push_event_by(group, kind, dev, name, false);
    }

    /// [`Inner::push_event`], with whether this device did it (it added the device): the log says so, and no notification is made for it.
    fn push_event_by(&self, group: GroupId, kind: &'static str, dev: &str, name: Option<String>, by_me: bool) {
        // The name a device gave when it joined is kept with the group (and given to members that join later).
        if let ("joined", Some(n)) = (kind, &name) {
            self.learn_names(group, None, &BTreeMap::from([(dev.to_string(), n.clone())]));
        }
        {
            let mut ev = self.groups.events.lock().unwrap();
            let q = ev.entry(group).or_default();
            q.push_back(Event { t: now_ms(), kind, dev: dev.to_string(), name: name.clone() });
            self.groups.bump();
            while q.len() > EVENTS_MAX {
                q.pop_front();
            }
        }
        // A member that was removed (a member told this device so) is "removed", by that member; any other that is gone, "left".
        let removed_by = if kind == "left" { self.groups.removed_hints.lock().unwrap().remove(&removal_key(&group, dev)) } else { None };
        if let Some(by) = &removed_by {
            self.note_removed(&group, dev, by);
        }
        let me = self.device.public().to_string();
        let (logged, by_me) = match (&removed_by, kind) {
            (Some(_), _) => ("removed", removed_by.as_deref() == Some(me.as_str())),
            (None, "left") => ("left", false),
            (None, k) => (k, by_me),
        };
        let by_name = removed_by.as_deref().and_then(|b| self.shown_name(b));
        self.record_activity(group, logged, json!({"dev": dev, "name": name, "by": removed_by, "by_name": by_name, "self": by_me}));
    }

    pub(crate) fn resume_code_announcements(self: &Arc<Self>) {
        let gen = self.groups.codes.generation();
        if self.has_live_codes(gen) {
            self.start_code_announcements(gen);
        }
    }

    fn has_live_codes(&self, generation: u64) -> bool {
        let saved = self.groups.saved.lock().unwrap();
        self.groups.codes.announcing(generation, &saved, self.code_now())
    }

    fn start_code_announcements(self: &Arc<Self>, gen: u64) {
        let inner = self.clone();
        self.runtime.spawn(async move { inner.announce_while_code(gen).await });
    }

    /// One announcer for this device while any group code is live. Fast links (TCP, Wi-Fi) now, after each of
    /// [`CODE_ANNOUNCE_EARLY`] and then every [`CODE_ANNOUNCE_SECS`], the slow ones (Bluetooth, radio) now, after [`CODE_SLOW_FIRST_SECS`]
    /// and then every [`CODE_SLOW_SECS`] ([`code_announce_gap`]).
    async fn announce_while_code(self: Arc<Self>, gen: u64) {
        // Per class (fast, slow): the round it is at and the second (since the start) its next announce is due.
        let mut due = [(0usize, 0u64); 2];
        let mut elapsed = 0u64;
        while !self.stop.load(Ordering::Relaxed) && self.has_live_codes(gen) {
            // A temporary settings hold suspends traffic without discarding the codes.
            for (i, slow) in [false, true].into_iter().enumerate() {
                if elapsed >= due[i].1 && !self.groups.is_off() && self.has_live_codes(gen) {
                    let (tried, accepted) = self.net.group_announce(slow).await;
                    if !slow || tried > 0 {
                        self.note(format!("Announced for a group code on {accepted} of {tried} {}connections", if slow { "slow " } else { "" }));
                    }
                    due[i] = (due[i].0 + 1, elapsed + code_announce_gap(slow, due[i].0));
                }
            }
            tokio::time::sleep(std::time::Duration::from_secs(1)).await;
            elapsed += 1;
        }
    }

    /// Asks the admin at `dest_hex` (an open path) to take this device in, or to drop an invite.
    /// With `withdraw` (and `request`): withdraws that request instead (a host that does not know withdrawals reads it as a poll).
    #[allow(clippy::too_many_arguments)]
    pub(super) async fn join_request(self: &Arc<Self>, dest_hex: &str, mac_key: [u8; 32], invite: Option<&str>, decline: bool, request: Option<&str>, withdraw: bool, anchor: Option<Anchor>, name: Option<&str>, details: bool) -> Result<Vec<u8>> {
        let dest = rns_dest_bytes(dest_hex).ok_or_else(|| anyhow!("bad destination"))?;
        let rid = self.group_rid()?;
        let vouch = self.device.sign(&rid).to_bytes();
        let dev = self.device.public();
        let name = name.map(str::to_owned).unwrap_or_else(|| self.saved.lock().unwrap().name.clone());
        let fields = JoinFields { dev: &dev, rid: &rid, vouch: &vouch, name: &name, invite, decline };
        let proof = join_proof(&mac_key, &dest, &fields);
        #[allow(unused_mut)]
        let mut sig = Some(hex(&self.device.sign(&join_sig_bytes(&dest, &fields, request)).to_bytes()));
        #[cfg(feature = "test-hooks")]
        if self.dir.join("group-join-unsigned").exists() {
            // Test hook: asks as a Cache from before join requests were signed.
            sig = None;
        }
        let withdraw = request.filter(|_| withdraw).map(|id| hex(&self.device.sign(&withdraw_sig_bytes(&dest, &dev, id)).to_bytes()));
        // The group a waiting request is for, once the host said it: the consent to joining it with this request.
        let consent = request.and_then(|id| {
            let group = self.groups.joining.lock().unwrap().iter().find(|x| x.id == id).and_then(|x| x.asks_in)?;
            Some(hex(&JoinConsent::sign(&self.device, group, id).sig))
        });
        #[cfg(feature = "test-hooks")]
        let consent = consent.filter(|_| !self.dir.join("group-join-no-consent").exists());
        let req = JoinReq { dev: dev.to_string(), rid: hex(&rid), vouch: hex(&vouch), name, proof, invite: invite.map(String::from), decline, request: request.map(String::from), sig, withdraw, consent, anchor: anchor.map(|a| a.text()), pages: true, join_page: None, details };
        let bytes = self.net.group_open_request(dest_hex, PATH_GROUP_JOIN, serde_json::to_vec(&req)?).await?;
        self.complete_join_reply(dest_hex, req, bytes).await
    }

    /// Listens for announces that match a code's prefix and asks each (newest first) to take this device in.
    async fn join_by_code(self: &Arc<Self>, prefix: [u8; CODE_DEST_BYTES], secret: [u8; 3], my_dest: Option<String>, wait: u64, anchor: Option<Anchor>, name: Option<&str>) -> Result<Value> {
        let key = code_mac_key(&secret);
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(wait);
        let mut refused: HashSet<String> = HashSet::new();
        let mut last: Option<anyhow::Error> = None;
        loop {
            let heard: Vec<String> = self.net.group_heard(&prefix).into_iter().filter(|d| my_dest.as_deref() != Some(d.as_str())).collect();
            let todo: Vec<&String> = heard.iter().filter(|d| !refused.contains(*d)).collect();
            for dest in todo {
                match self.join_request(dest, key, None, false, None, false, anchor, name, false).await {
                    Ok(reply) => {
                        // "Wait": the members are asked; this device is polled for an answer in the background.
                        if let Some(v) = serde_json::from_slice::<Value>(&reply).ok().filter(|v| v.get("wait") == Some(&json!(true))) {
                            // A device that asks for another group than the invite named is not the inviter: not asked again.
                            let said = v.get("group").and_then(|g| g.as_str()).and_then(|g| unhex::<16>(g).ok());
                            if let (Some(a), Some(g)) = (anchor.and_then(|a| a.group()), said) {
                                if a != g {
                                    refused.insert(dest.clone());
                                    last = Some(anyhow!("that is not the group this device was invited to"));
                                    continue;
                                }
                            }
                            let id = v.get("request").and_then(|x| x.as_str()).unwrap_or_default().to_string();
                            let group_name = v.get("group_name").and_then(|x| x.as_str()).unwrap_or_default().to_string();
                            let expires = v.get("expires").and_then(|x| x.as_u64()).unwrap_or(0);
                            self.start_joining(dest.clone(), id.clone(), group_name.clone(), expires, anchor);
                            return Ok(json!({"ok": true, "pending": true, "request": id, "group_name": group_name, "expires": expires}));
                        }
                        // `already_member`: the group was held here before (the member gave it as it is): nothing changed by this join.
                        let (group, took) = self.take_joined_new(&reply, None, None, anchor.as_ref())?;
                        return Ok(json!({"ok": true, "group": hex(&group), "already_member": !took.new, "admission": took.admission}));
                    }
                    Err(err) => {
                        // A device that answered and said no is not asked again; one that could not be reached is.
                        if err.to_string() != crate::transport::NO_REACH {
                            refused.insert(dest.clone());
                        }
                        last = Some(err);
                    }
                }
            }
            if !heard.is_empty() && heard.iter().all(|d| refused.contains(d)) {
                break;
            }
            if std::time::Instant::now() >= deadline {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(500)).await;
        }
        Err(last.unwrap_or_else(|| anyhow!(NO_MATCH)))
    }

    /// A join request on the open path: checks the proof against the live code or the Nearby invite, then signs the next roster.
    fn join_serve(self: &Arc<Self>, body: &[u8]) -> Result<Vec<u8>> {
        let req: JoinReq = serde_json::from_slice(body).map_err(|_| anyhow!("not a join request"))?;
        let dev: PublicKey = req.dev.parse().map_err(|_| anyhow!("not a device id"))?;
        let rid = unhex::<64>(&req.rid)?;
        let vouch = unhex::<64>(&req.vouch)?;
        if req.name.len() > NAME_MAX {
            bail!("the name is too long");
        }
        let (dest_hex, _) = self.rns_info().ok_or_else(|| anyhow!(NO_RETICULUM))?;
        let my_dest = rns_dest_bytes(&dest_hex).ok_or_else(|| anyhow!("bad Reticulum destination"))?;
        let fields = JoinFields { dev: &dev, rid: &rid, vouch: &vouch, name: &req.name, invite: req.invite.as_deref(), decline: req.decline };
        // The device named in the request must be the one asking: its device key signs the request (the vouch alone is public, in
        // every roster that lists it). A signature that does not check is refused outright; a missing one is an older Cache.
        let signed = match req.sig.as_deref() {
            Some(sig) => {
                let sig = unhex::<64>(sig).map_err(|_| anyhow!("that request is not signed by the device it names"))?;
                dev.verify(&join_sig_bytes(&my_dest, &fields, req.request.as_deref()), &cache_store::keys::Signature::from_bytes(&sig)).map_err(|_| anyhow!("that request is not signed by the device it names"))?;
                true
            }
            None => false,
        };
        if let Some(page) = &req.join_page {
            if !signed { bail!(UPDATE_TO_JOIN); }
            return self.join_page(dev, rid, req.request.as_deref(), page);
        }
        // A device waiting for an answer asks again with its request id. Asking only reads: an approved request gives the group to the
        // device it was made for, signed by it, while the membership the approval made stands; nothing is added here.
        if let Some(poll) = req.request.as_deref() {
            if !signed {
                bail!(UPDATE_TO_JOIN);
            }
            // A withdrawal: the device no longer wants to join (it cancelled while waiting).
            if let Some(w) = req.withdraw.as_deref() {
                let w = unhex::<64>(w).map_err(|_| anyhow!("that request is not signed by the device it names"))?;
                dev.verify(&withdraw_sig_bytes(&my_dest, &dev, poll), &cache_store::keys::Signature::from_bytes(&w)).map_err(|_| anyhow!("that request is not signed by the device it names"))?;
                return self.withdraw_request(poll, dev, req.pages);
            }
            return self.join_poll(poll, dev, req.consent.as_deref(), req.anchor.as_deref().map(Anchor::parse).transpose()?, req.pages);
        }
        let proof = req.proof.to_ascii_lowercase();
        let right = |key: &[u8; 32]| ct_eq(join_proof(key, &my_dest, &fields).as_bytes(), proof.as_bytes());
        let now = self.code_now();
        let requested_anchor = if req.invite.is_none() {
            req.anchor.as_deref().map(Anchor::parse).transpose()?
        } else {
            None
        };
        let (gid, offered) = if let Some(inv) = &req.invite {
            let mut outs = self.groups.invites_out.lock().unwrap();
            outs.retain(|o| now < o.expires_ms);
            let pos = outs.iter().position(|o| &o.id == inv).ok_or_else(|| anyhow!("that invite is not being offered any more"))?;
            if !right(&invite_mac_key(&outs[pos].key)) {
                outs[pos].strikes += 1;
                if outs[pos].strikes >= INVITE_STRIKES {
                    outs.remove(pos);
                }
                bail!("that invite is not right");
            }
            if req.decline {
                let invite = outs.remove(pos);
                if invite.linked {
                    if let Err(e) = self.write_invites(&outs) {
                        outs.insert(pos, invite);
                        return Err(e.into());
                    }
                }
                return Ok(b"ok".to_vec());
            }
            if outs[pos].invitee != dev {
                bail!("that invite was made for another device");
            }
            if !outs[pos].confirmed {
                return Ok(br#"{"wait":true}"#.to_vec());
            }
            if req.details {
                // The inviter tapped on the words: now the invited device is told which group this is (held back until now). Nothing is
                // joined by this reply; the device asks again, with what it was told as its anchor.
                let (gid, roster) = (outs[pos].group, outs[pos].roster);
                drop(outs);
                let my_name = self.saved.lock().unwrap().name.clone();
                let saved = self.groups.saved.lock().unwrap();
                let g = saved.get(&gid).ok_or_else(|| anyhow!("no such group"))?;
                let head = g.chain.head();
                let roster = roster.unwrap_or_else(|| head.hash());
                return Ok(serde_json::to_vec(&json!({"details": {"group": hex(&gid), "roster": hex(&roster), "name": head.name, "members": head.members.len(), "from": my_name}}))?);
            }
            let out = &outs[pos];
            (out.group, out.roster.map(|roster| Anchor::Full { group: out.group, roster }))
        } else {
            if req.decline {
                bail!("not an invite");
            }
            // An unsigned request is refused before any code is looked at: it names a device it cannot prove, so it must cost no strike.
            if !signed {
                bail!(UPDATE_TO_JOIN);
            }
            let saved = self.groups.saved.lock().unwrap();
            let c = self.groups.codes.authorize(requested_anchor, &saved, now, &dev, |secret| right(&code_mac_key(secret)))?;
            (c.group, Some(c.anchor()))
        };
        // Joining is for the device itself to ask: an unsigned request (an older Cache) could never be given the group, so it is refused
        // now, with what to do.
        if !signed {
            bail!(UPDATE_TO_JOIN);
        }
        // A Nearby add is a change like any other: a member other than the one that invited approves it (nobody to ask: it goes in). A
        // code asks every member, the one that made it too.
        let kind = if req.invite.is_some() { requests::ReqKind::Add } else { requests::ReqKind::Join };
        let anchor = if req.invite.is_some() {
            req.anchor.as_deref().map(Anchor::parse).transpose()?
        } else {
            requested_anchor
        }.or(offered);
        let start = {
            let s = self.groups.saved.lock().unwrap();
            let g = s.get(&gid).ok_or_else(|| anyhow!("no such group"))?;
            Some(match anchor {
                None => legacy_join_anchor(g, &dev),
                Some(a) => join_anchor(g, Some(a))?.unwrap_or_else(|| g.chain.head().hash()),
            })
        };
        let reply = self.request_for_join(gid, dev, rid, vouch, req.name.trim(), kind, JoinRange { anchor: start, paged: req.pages })?;
        if let Some(inv) = &req.invite {
            self.groups.invites_out.lock().unwrap().retain(|o| &o.id != inv);
            self.save_invites();
        }
        Ok(reply)
    }

    /// The group as it is now for `dev`, when the head lists it (checked and built under one lock, so a removal made meanwhile is never
    /// undone: nothing is added here). None when it is not a member.
    fn group_for_member(&self, gid: GroupId, dev: &PublicKey, by: Option<String>, range: JoinRange) -> Result<Option<Vec<u8>>> {
        let me = self.device.public();
        let my_name = self.saved.lock().unwrap().name.clone();
        let s = self.groups.saved.lock().unwrap();
        let g = s.get(&gid).ok_or_else(|| anyhow!("no such group"))?;
        if g.chain.head().member(dev).is_none() {
            return Ok(None);
        }
        let key = g.keys.for_chain(g.chain.head().epoch, &g.chain).ok_or_else(|| anyhow!("the group has no key for its current epoch"))?;
        Ok(Some(join_pages::reply(g, dev, range, key, by, names_to_give(g, &me, &my_name), None)?))
    }

    /// Signs the next roster with `dev` in it (nothing changes when it is a member already) and gives back the rosters and the key, and
    /// when the membership the device has in the head began (its `added_at`: what an approved request's admission is bound to).
    #[allow(clippy::too_many_arguments)]
    fn admit(self: &Arc<Self>, gid: GroupId, dev: PublicKey, rid: [u8; 64], vouch: [u8; 64], name: &str, by: Option<String>, approval: Option<&Approval>, consent: Option<&JoinConsent>, range: JoinRange) -> Result<(Vec<u8>, u64)> {
        let me = self.device.public();
        let now = now_ms();
        let member = Member { dev, rid, vouch, admin: true, added_at: now, seniority: 0 };
        let my_name = self.saved.lock().unwrap().name.clone();
        if !member.vouch_ok() {
            bail!("the device's identity is not signed by its device key");
        }
        let (reply, version, added, since) = {
            let mut s = self.groups.saved.lock().unwrap();
            let g = s.get_mut(&gid).ok_or_else(|| anyhow!("no such group"))?;
            let head = g.chain.head().clone();
            if !head.is_admin(&me) {
                bail!("this device cannot add people to this group yet; try again in a minute");
            }
            let key = g.keys.for_chain(head.epoch, &g.chain).ok_or_else(|| anyhow!("the group has no key for its current epoch"))?;
            let added = head.member(&dev).is_none();
            let addition = if added {
                let op = PendingOp { by: me, t: now, op: Op::Add(member) };
                let applied = apply(&head, &[op], &[], &self.device, now).map_err(|err| anyhow!("could not make the new member list: {err}"))?.ok_or_else(|| anyhow!("nothing to add"))?;
                // Checked here as every member will check it (see `cache_groups::approval`): an add they would refuse is not made.
                if approval.is_some() && !self.approvals_lax() {
                    proofs_with(g, approval, consent).check_in(g.chain.rosters(), &applied.roster).map_err(|_| anyhow!(NOT_FITTING))?;
                }
                Some((applied.roster, new_proofs(approval, consent)))
            } else { None };
            // Prepare the bounded wire reply before committing the membership. A legacy
            // device that cannot receive its proof can retry with a fresh invitation.
            let reply = join_pages::reply(g, &dev, range, key, by, names_to_give(g, &me, &my_name), addition.as_ref())?;
            if let Some((roster, proofs)) = addition {
                g.push_roster(roster).map_err(|err| anyhow!("the new member list does not check out: {err}"))?;
                g.record_proofs(proofs);
            }
            let version = g.chain.head().version;
            let since = g.chain.head().member(&dev).map_or(0, |m| m.added_at);
            if added {
                self.groups.save(&s)?;
            }
            (reply, version, added, since)
        };
        if added {
            let dev_s = dev.to_string();
            let shown = (!name.is_empty()).then(|| name.to_string());
            self.groups_members_changed();
            self.push_event_by(gid, "joined", &dev_s, shown.clone(), true);
            self.note(format!("{} joined a group", shown.as_deref().unwrap_or("A device")));
            self.notify_members(gid, version, Some(&dev_s), shown.map(|name| Joined { dev: dev_s.clone(), name }));
        }
        Ok((reply, since))
    }

    /// A Nearby invite's exchange finished: the inviter keeps what it needs to check the join; the invited device lists the invite.
    pub(crate) fn invite_ready(&self, r: GroupInviteReady) {
        let expires = self.code_now() + NEARBY_INVITE_WINDOW_MS;
        if r.inviter {
            let Ok(group) = unhex::<16>(&r.group) else { return };
            let Ok(invitee) = r.peer.parse::<PublicKey>() else { return };
            let mut outs = self.groups.invites_out.lock().unwrap();
            outs.retain(|o| o.id != r.id);
            outs.push(InviteOut { id: r.id, group, roster: unhex::<32>(&r.roster).ok(), invitee, key: r.key, words: r.words, expires_ms: expires, confirmed: false, strikes: 0, linked: false });
            while outs.len() > INVITES_IN_MAX {
                outs.remove(0);
            }
        } else {
            let now = self.code_now();
            let mut v = self.groups.invites_in.lock().unwrap();
            v.retain(|i| now < i.expires_ms && i.id != r.id);
            self.groups.bump();
            v.push(InviteIn { id: r.id, group: r.group, roster: r.roster, name: r.name, members: r.members, from: if r.from.is_empty() { r.peer_name } else { r.from }, words: r.words, admin_dest: r.peer_dest, key: r.key, expires_ms: expires, linked: false });
            while v.len() > INVITES_IN_MAX {
                v.remove(0);
            }
        }
    }
}

// ---- leave, remove and the new key (G7) ----

/// The rosters of one group, named (a farewell to a removed device).
#[derive(Serialize, Deserialize)]
struct Rosters2 {
    group: String,
    rosters: Vec<Roster>,
    #[serde(default, skip_serializing_if = "Proofs::is_empty")]
    proofs: Proofs,
}

/// What one try of a notice came to.
#[derive(Clone, Copy, PartialEq, Eq)]
enum NoticeOutcome {
    /// The device took it.
    Taken,
    /// It is not needed any more.
    NotNeeded,
    /// Not delivered: tried again later.
    Failed,
    /// Not delivered: the device is on, and does not list this device as a member (so it answers nothing).
    Unlisted,
}

/// On [`PATH_GROUP_KEY`]: a grant (`key`, with the rosters it is bound to) or a request for the key of `epoch`.
#[derive(Serialize, Deserialize)]
struct KeyBody {
    group: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    rosters: Vec<Roster>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    epoch: Option<u32>,
    /// On a key pull, the contiguous history the receiver has already verified.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    held: Option<KeyRange>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    key: Option<GroupKey>,
    /// Devices the sender removed (advisory, for the log).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    removed: Vec<String>,
    #[serde(default, skip_serializing_if = "Proofs::is_empty")]
    proofs: Proofs,
}

#[derive(Serialize, Deserialize)]
struct KeyRange {
    first: u64,
    tip: RosterCursor,
}

/// `group_leave{group}`: this device gives an admin a signed leave note and drops the group here at once (keys, rosters, positions).
/// The note is owed from then on: tried at once and again with a growing wait for up to 7 days (across a restart too), admin by admin,
/// until one takes it. Every member is an admin (see `equalize`), so any member can leave. Alone in
/// the group, leaving just deletes it.
fn leave(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    // With `admission` (from the reply that joined), the leave undoes only that join: a newer admission to the group keeps it.
    let admission = args.get("admission").map(|v| v.as_u64().ok_or_else(|| anyhow!("invalid admission"))).transpose()?;
    leave_if(inner, group_arg(args)?, admission)
}

/// The recipient's signed membership through the roster that made it an admin. This
/// also reads leave notes queued by older builds, which kept the whole chain locally.
fn promotion_history<'a>(note: &'a LeaveNote, dev: &PublicKey) -> Option<&'a [Roster]> {
    let rs = &note.rosters;
    let membership = rs.last()?.member(dev)?;
    if !membership.admin { return None; }
    let same = |r: &Roster| r.member(dev).is_some_and(|m| m.added_at == membership.added_at);
    let start = rs.iter().rposition(|r| !same(r)).map_or(0, |i| i + 1);
    let tenure = &rs[start..];
    let promotion = tenure.iter().rposition(|r| !r.is_admin(dev)).map_or(0, |i| i + 1);
    // Joined as an admin. A previously trimmed prefix may start at a promotion
    // whose parent this device lost, so keep that first held roster in that case.
    if promotion == 0 && (start > 0 || tenure[0].version == 1) { return None; }
    Some(&tenure[..=promotion])
}

fn compact_leave(note: &LeaveNote, promotion: Option<&Roster>) -> Result<Vec<u8>> {
    Ok(serde_json::to_vec(&LeaveNote {
        group: note.group, dev: note.dev, version: note.version, t: note.t, sig: note.sig,
        rosters: promotion.into_iter().cloned().collect(),
    })?)
}

/// Leaves `gid` only while `admission` (from [`Inner::take_joined_new`]) is still the last time this device was let into it, checked
/// under the groups lock with the leave: a group another request, invite or linked device let it into meanwhile is kept. Says whether
/// it left.
pub(super) fn leave_unless_admitted(inner: &Arc<Inner>, gid: GroupId, admission: u64) -> Result<bool> {
    leave_if(inner, gid, Some(admission)).map(|v| v["ok"] == true && v.get("kept").is_none())
}

fn leave_if(inner: &Arc<Inner>, gid: GroupId, admission: Option<u64>) -> Result<Value> {
    let last = || admission.is_none_or(|n| inner.groups.admitted.lock().unwrap().get(&gid) == Some(&n));
    if !last() {
        return Ok(json!({"ok": true, "kept": true}));
    }
    let me = inner.device.public();
    // Every member is equal: a device that is the only admin of an older group makes the others admins first, then leaves.
    let promotion_needed = inner.groups.saved.lock().unwrap().get(&gid).is_some_and(|g| {
        let h = g.chain.head();
        h.is_admin(&me) && h.members.iter().any(|m| !m.admin)
    });
    let _ = inner.equalize(gid);
    let (note, admins, proof_archive) = {
        let mut s = inner.groups.saved.lock().unwrap();
        if !last() {
            return Ok(json!({"ok": true, "kept": true}));
        }
        let g = s.get(&gid).ok_or_else(|| anyhow!("no such group"))?;
        let head = g.chain.head();
        let admins: Vec<Member> = head.members.iter().filter(|m| m.admin && m.dev != me).cloned().collect();
        if head.is_admin(&me) && admins.is_empty() && head.members.len() > 1 {
            bail!("this device cannot leave yet: it is still being set up for this group; try again in a minute");
        }
        let mut note = LeaveNote::sign(&inner.device, gid, head.version, now_ms());
        // Legacy promotions may need a catch-up after the leaver has forgotten this
        // group. The local retry queue retains signed public history, without any keys.
        // Only the target's promotion or its missing pages are serialized for transport.
        let proof_archive = if promotion_needed {
            note.rosters.extend_from_slice(g.chain.rosters());
            Some(serde_json::to_value(&g.proof_history)?)
        } else { None };
        s.groups.retain(|x| x.id() != gid);
        inner.groups.save(&s)?;
        (note, admins, proof_archive)
    };
    inner.forget_group(gid);
    inner.clear_joining(&gid);
    inner.groups_members_changed();
    if !admins.is_empty() {
        // The admins stay reachable for this device's own requests until the note is taken (they may still list this device as a
        // member for a moment, but a device that dropped the group is not one for long).
        let targets = admins.iter().map(|m| NoticeTarget { dev: m.dev, rid: m.rid }).collect();
        inner.owe_notices(vec![NewNotice { kind: NoticeKind::Leave, group: gid, targets, delay_ms: 0, note: Some(note), joined: None, info: proof_archive }]);
    }
    inner.note("Left a group");
    Ok(json!({"ok": true}))
}

/// `group_remove{group, dev}` (admin only): signs the next roster without `dev`, which raises the epoch, and gives the new key to
/// the members that are left. A removal always wins a conflict with another admin's edits.
fn remove_now(inner: &Arc<Inner>, args: &Value, approval: Option<&Approval>) -> Result<Value> {
    let gid = group_arg(args)?;
    let dev: PublicKey = args.get("dev").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("dev is required"))?.parse().map_err(|_| anyhow!("that is not a device id"))?;
    let me = inner.device.public();
    let (version, epoch, gone, rotated) = {
        let mut s = inner.groups.saved.lock().unwrap();
        let g = s.get_mut(&gid).ok_or_else(|| anyhow!("no such group"))?;
        let head = g.chain.head().clone();
        if !head.is_admin(&me) {
            bail!("this device cannot remove people from this group yet; try again in a minute");
        }
        if dev == me {
            bail!("to take this device out of the group, leave it");
        }
        if head.member(&dev).is_none() {
            bail!("that device is not in the group");
        }
        let op = PendingOp { by: me, t: now_ms(), op: Op::Remove(dev) };
        // Checked here as every member will check it (see `cache_groups::approval`): a removal they would refuse (an approval too old,
        // or for another membership) is not made, so this device never rotates the key for a roster the others do not take.
        if approval.is_some() && !inner.approvals_lax() {
            if let Some(next) = apply(&head, std::slice::from_ref(&op), &[], &inner.device, now_ms()).map_err(|e| anyhow!("could not make the new member list: {e}"))? {
                proofs_with(g, approval, None).check_in(g.chain.rosters(), &next.roster).map_err(|_| anyhow!(NOT_FITTING))?;
            }
        }
        let (gone, rotated) = inner.commit_ops(g, &[op], &[], None)?.ok_or_else(|| anyhow!("nothing to remove"))?;
        if let Some(a) = approval {
            g.record_proofs(Proofs::of_approval(a));
        }
        let (version, epoch) = (g.chain.head().version, g.chain.head().epoch);
        inner.groups.save(&s)?;
        (version, epoch, gone, rotated)
    };
    inner.groups.removed_hints.lock().unwrap().insert(removal_key(&gid, &dev.to_string()), me.to_string());
    inner.note_removed(&gid, &dev.to_string(), &me.to_string());
    inner.finish_change(gid, gone, rotated);
    Ok(json!({"ok": true, "version": version, "epoch": epoch}))
}

/// `group_make_admin{group, dev}` (admin only): signs the next roster with `dev` as an admin too. The key does not change. Two admins
/// may do this at once (or one this and another a removal): the rosters meet by the conflict rules and the loser re-applies its change
/// (see [`cache_groups::Merge`]), so both end on one roster. An admin that wants to leave while it is the only one must call this
/// first.
fn make_admin(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    let gid = group_arg(args)?;
    let dev: PublicKey = args.get("dev").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("dev is required"))?.parse().map_err(|_| anyhow!("that is not a device id"))?;
    let me = inner.device.public();
    let version = {
        let mut s = inner.groups.saved.lock().unwrap();
        let g = s.get_mut(&gid).ok_or_else(|| anyhow!("no such group"))?;
        let head = g.chain.head();
        if !head.is_admin(&me) {
            bail!("only an admin can make a device an admin");
        }
        match head.member(&dev) {
            None => bail!("that device is not in the group"),
            Some(m) if m.admin => bail!("that device is already an admin"),
            Some(_) => {}
        }
        let op = PendingOp { by: me, t: now_ms(), op: Op::MakeAdmin(dev) };
        inner.commit_ops(g, &[op], &[], None)?.ok_or_else(|| anyhow!("nothing changed"))?;
        let version = g.chain.head().version;
        inner.groups.save(&s)?;
        version
    };
    inner.finish_change(gid, Vec::new(), false);
    Ok(json!({"ok": true, "version": version}))
}

impl Inner {
    /// Reapply this admin's losing operations on the verified winning parent.
    fn reapply_local_ops(&self, g: &mut GroupState, merged: cache_groups::Merge, mut discarded: Proofs) -> Result<Option<(Vec<Member>, bool)>> {
        let me = self.device.public();
        if !g.chain.head().is_admin(&me) {
            g.pending.clear();
            return Ok(None);
        }
        g.pending.extend(merged.lost_ops.into_iter().filter(|o| o.by == me));
        if g.pending.is_empty() { return Ok(None); }
        let ops = std::mem::take(&mut g.pending);
        discarded.append(g.proofs.clone());
        self.commit_ops(g, &ops, &merged.removed, Some(&discarded))
    }

    /// Signs the next roster on `g`'s head with `ops` (and what the winning branch removed), pushes it, and when someone left makes the
    /// key of the new epoch. Nothing changes on an error. The members that went, and whether the key was rotated; `None` when the
    /// operations change nothing (for instance, the only admin leaving).
    fn commit_ops(&self, g: &mut GroupState, ops: &[PendingOp], removed: &[PublicKey], replay_proofs: Option<&Proofs>) -> Result<Option<(Vec<Member>, bool)>> {
        let head = g.chain.head().clone();
        let Some(applied) = apply(&head, ops, removed, &self.device, now_ms()).map_err(|e| anyhow!("could not make the new member list: {e}"))? else {
            return Ok(None);
        };
        // apply() has checked the local operation against the winning parent. Preserve
        // any evidence that remote readers can use for this new transition.
        let witnesses = replay_proofs.and_then(|p| p.witnesses_in(g.chain.rosters(), &applied.roster).ok()).unwrap_or_default();
        let gone: Vec<Member> = head.members.iter().filter(|m| applied.roster.member(&m.dev).is_none()).cloned().collect();
        let mut keys = g.keys.clone();
        if applied.rotate {
            keys.rotate(&applied.roster).map_err(|e| anyhow!("could not make the new group key: {e}"))?;
        }
        g.push_roster(applied.roster).map_err(|e| anyhow!("the new member list does not check out: {e}"))?;
        g.keys = keys;
        g.record_proofs(witnesses);
        Ok(Some((gone, applied.rotate)))
    }

    /// What follows a new roster this device signed: the node is given the new member list (a device that went is no longer a member),
    /// the members that went are told (and get a "left" event here), and the others are given the new key (or just told, when nothing
    /// was removed). All of it is owed from now and retried for up to 7 days ([`Inner::owe_notices`]).
    fn finish_change(self: &Arc<Self>, gid: GroupId, gone: Vec<Member>, rotated: bool) {
        let me = self.device.public();
        let (key, version, rest) = {
            let s = self.groups.saved.lock().unwrap();
            let Some(g) = s.get(&gid) else { return };
            let head = g.chain.head();
            (g.keys.current().cloned(), head.version, head.members.iter().filter(|m| m.dev != me).map(|m| NoticeTarget { dev: m.dev, rid: m.rid }).collect::<Vec<_>>())
        };
        // The members this device removed (not the ones that left) are told to the others, so their log says "removed".
        let removed: Vec<String> = { let h = self.groups.removed_hints.lock().unwrap(); gone.iter().map(|m| m.dev.to_string()).filter(|d| h.get(&removal_key(&gid, d)).is_some_and(|by| *by == me.to_string())).collect() };
        let info = (!removed.is_empty()).then(|| json!({"removed": removed}));
        self.spend_admissions(&gid, &gone.iter().map(|m| m.dev).collect::<Vec<_>>());
        for m in &gone {
            let dev = m.dev.to_string();
            let name = self.name_of(&dev);
            self.push_event(gid, "left", &dev, name);
        }
        // The farewells and the keys are owed before the node is given the new members, so a device that went stays reachable.
        let mut owed: Vec<NewNotice> = gone.iter().map(|m| NewNotice { kind: NoticeKind::Gone, group: gid, targets: vec![NoticeTarget { dev: m.dev, rid: m.rid }], delay_ms: 0, note: None, joined: None, info: None }).collect();
        let key_out = rotated && key.is_some();
        if key_out {
            owed.extend(rest.into_iter().map(|t| NewNotice { kind: NoticeKind::Key, group: gid, targets: vec![t], delay_ms: 0, note: None, joined: None, info: info.clone() }));
        }
        self.owe_notices(owed);
        self.groups_members_changed();
        if !key_out {
            self.notify_members(gid, version, None, None);
        }
    }

    /// Owes notices: they are saved (`group-notices.json`) and the loop ([`Inner::group_notice_loop`]) tries them, at once or after
    /// their delay, and again with a growing wait until they are taken, no longer needed, or 7 days old. A newer notice of the same
    /// kind to the same device replaces the older.
    fn owe_notices(&self, items: Vec<NewNotice>) {
        if items.is_empty() {
            return;
        }
        let now = self.code_now();
        {
            let mut q = self.groups.notices.lock().unwrap();
            for mut n in items {
                if n.kind == NoticeKind::Roster && q.items().iter().any(|old| {
                    pushes_rosters(old) && old.group == n.group && old.targets.first() == n.targets.first()
                }) {
                    n.info = Some(json!({"push_rosters": true}));
                }
                q.add(n, now);
            }
            if let Err(e) = q.save(&self.groups.notices_file) {
                self.note(format!("Could not save the group notices: {e}"));
            }
        }
        self.refresh_departing();
        self.groups.notices_wake.notify_one();
    }

    /// Repeated cursorless pulls must keep the existing retry schedule and notice ID.
    fn restore_notice(&self, group: GroupId, target: NoticeTarget, kind: NoticeKind) {
        let mut q = self.groups.notices.lock().unwrap();
        let pending = q.items().iter().find(|n| n.group == group && n.kind == kind && n.targets.first() == Some(&target));
        if pending.is_some_and(|n| kind != NoticeKind::Roster || pushes_rosters(n)) {
            return;
        }
        let joined = pending.and_then(|n| n.joined.clone());
        let info = (kind == NoticeKind::Roster).then(|| json!({"push_rosters": true}));
        q.add(NewNotice { kind, group, targets: vec![target], delay_ms: 0,
            note: None, joined, info }, self.code_now());
        self.save_notices(&q);
        drop(q);
        self.refresh_departing();
        self.groups.notices_wake.notify_one();
    }

    /// Writes the notice queue after a change.
    fn save_notices(&self, q: &notices::Queue) {
        if let Err(e) = q.save(&self.groups.notices_file) {
            self.note(format!("Could not save the group notices: {e}"));
        }
    }

    /// The devices a farewell or a leave note is still owed to are given to the node: they may be asked by this device though they are
    /// on no roster. Called when the notices change, and when the members do (at start too).
    fn refresh_departing(&self) {
        let rows = self.groups.notices.lock().unwrap().departing();
        self.net.group_set_departing(rows.into_iter().map(|t| (t.dev.to_string(), t.rid, Vec::new())).collect());
    }

    /// The task that tries the notices owed. Wakes when one is added and at the next due time (at least every half second, so a clock
    /// moved on by a test is seen soon). Ends with the engine.
    pub(crate) async fn group_notice_loop(self: Arc<Self>) {
        self.refresh_departing();
        loop {
            if self.stop.load(Ordering::Relaxed) {
                return;
            }
            self.expire_requests();
            let now = self.code_now();
            let (due, expired) = {
                let mut q = self.groups.notices.lock().unwrap();
                let before = q.len();
                let due = q.due(now);
                let expired = before - q.len();
                if expired > 0 {
                    self.save_notices(&q);
                }
                (due, expired)
            };
            if expired > 0 {
                self.note(format!("{expired} group notice(s) could not be delivered in 7 days and were dropped"));
                self.refresh_departing();
            }
            for n in due {
                if !self.groups.notices_busy.lock().unwrap().insert(n.id) {
                    continue;
                }
                let inner = self.clone();
                self.runtime.spawn(async move { inner.try_notice(n).await });
            }
            let wait = self.groups.notices.lock().unwrap().next_due().map_or(500, |t| t.saturating_sub(self.code_now())).clamp(50, 500);
            tokio::select! {
                _ = tokio::time::sleep(std::time::Duration::from_millis(wait)) => {}
                _ = self.groups.notices_wake.notified() => {}
            }
        }
    }

    /// One try of one notice: sent, and then dropped from the queue if taken or no longer needed, or its next try put further off.
    async fn try_notice(self: Arc<Self>, n: notices::Notice) {
        let _slot = self.groups.notices_slots.clone().acquire_owned().await.ok();
        let outcome = if self.stop.load(Ordering::Relaxed) { NoticeOutcome::Failed } else { self.send_notice(&n).await };
        {
            let mut q = self.groups.notices.lock().unwrap();
            match outcome {
                NoticeOutcome::Taken | NoticeOutcome::NotNeeded => {
                    q.done(n.id);
                }
                // Closing the engine is not a failed try.
                NoticeOutcome::Failed if self.stop.load(Ordering::Relaxed) => {}
                NoticeOutcome::Failed => q.failed(n.id, self.code_now()),
                NoticeOutcome::Unlisted if self.stop.load(Ordering::Relaxed) => {}
                // The device is on and does not list this device: a farewell or a leave note has nobody to go to. After a few tries in
                // a row it is dropped (the device already dropped the group, or it never listed this device): this is what stops
                // every member that owes the farewell from asking for a week once one of them has told the device.
                NoticeOutcome::Unlisted => {
                    if q.failed_unlisted(n.id, self.code_now()) >= UNLISTED_GIVE_UP {
                        q.done(n.id);
                    }
                }
            }
            self.save_notices(&q);
        }
        self.groups.notices_busy.lock().unwrap().remove(&n.id);
        self.refresh_departing();
    }

    /// Builds the message of a notice from the group as it is now and sends it. Nothing is sent, and the notice is not needed any more,
    /// when the group is gone from this device, the device is no longer (or, for a farewell, again) a member, or there is no key.
    async fn send_notice(self: &Arc<Self>, n: &notices::Notice) -> NoticeOutcome {
        if matches!(n.kind, NoticeKind::JoinAsk | NoticeKind::JoinAnswer | NoticeKind::JoinDecided) {
            return self.send_join_notice(n).await;
        }
        let mut all_unlisted = !n.targets.is_empty();
        for target in &n.targets {
            if self.stop.load(Ordering::Relaxed) { return NoticeOutcome::Failed; }
            let peer = target.dev.to_string();
            let linked = self.saved.lock().unwrap().peers.iter().any(|p| p.id == peer);
            match self.send_notice_to(n, target, &peer, linked).await {
                Ok(true) => return NoticeOutcome::Taken,
                Ok(false) => return NoticeOutcome::NotNeeded,
                Err(e) => {
                    all_unlisted &= e.downcast_ref::<cache_rns::Unlisted>().is_some();
                    self.groups.notices_err.lock().unwrap().insert(n.id, format!("{e:#}"));
                }
            }
        }
        if all_unlisted && matches!(n.kind, NoticeKind::Gone | NoticeKind::Leave) {
            NoticeOutcome::Unlisted
        } else {
            NoticeOutcome::Failed
        }
    }

    async fn send_notice_to(&self, n: &notices::Notice, target: &NoticeTarget, peer: &str, linked: bool) -> Result<bool> {
        let Some((path, body)) = self.notice_body(n, target) else { return Ok(false) };
        if pushes_rosters(n) {
            self.push_notice_suffix(n, target, peer, linked).await?;
            return Ok(true);
        }
        if let Err(e) = self.deliver_notice(n.group, target.dev, peer, linked, path, body).await {
            // A new receiver pulls its own missing history. A legacy receiver reports
            // UnknownBase on a short push, and a promoted member cannot pull from a
            // leaver that has already discarded its group. Drive those transfers here.
            let why = e.to_string();
            if !why.contains("UnknownBase") || why.contains(CATCHUP_REQUESTED)
                || !matches!(n.kind, NoticeKind::Gone | NoticeKind::Key | NoticeKind::Leave) { return Err(e); }
            self.push_notice_suffix(n, target, peer, linked).await?;
            if n.kind != NoticeKind::Gone {
                let Some((path, body)) = self.notice_body(n, target) else { return Ok(false) };
                self.deliver_notice(n.group, target.dev, peer, linked, path, body).await?;
            }
        }
        Ok(true)
    }

    async fn deliver_notice(&self, group: GroupId, dev: PublicKey, peer: &str, linked: bool, path: &str, body: Vec<u8>) -> Result<()> {
        // A successful key grant proves the receiver held the key's exact binding,
        // including on old builds. Capture the sent binding before the head can change.
        let bound = if path == PATH_GROUP_KEY {
            #[derive(Deserialize)]
            struct Version { version: u64 }
            #[derive(Deserialize)]
            struct Grant { rosters: Vec<Version>, key: GroupKey }
            let grant: Grant = serde_json::from_slice(&body)?;
            grant.rosters.last().map(|r| RosterCursor { version: r.version, hash: hex(&grant.key.roster_hash) })
        } else { None };
        let reply = self.net.group_request(peer, linked, path, body).await?;
        if let Some(bound) = bound.filter(|_| reply == b"ok") { self.groups.confirm_peer_roster(group, dev, bound); }
        Ok(())
    }

    /// Ask a receiver for its own signed base before sending any history. Old builds
    /// return their last sixteen rosters. New ones return small version/hash hints.
    async fn push_notice_suffix(&self, n: &notices::Notice, target: &NoticeTarget, peer: &str, linked: bool) -> Result<()> {
        let mut q = Query { group: hex(&n.group), have: Some(RosterCursor { version: u64::MAX, hash: String::new() }),
            page: true, oldest: None, through: None, group_sync_versions: None };
        let reply = self.net.group_request(peer, linked, PATH_GROUP_ROSTER, serde_json::to_vec(&q)?).await?;
        if reply.len() > SINGLE_ROSTER_BYTES { bail!("the notice cursor reply exceeds the transfer limit"); }
        let known: Rosters = serde_json::from_slice(&reply)?;
        if known.more || known.bases.len() > MAX_ROSTER_BASE_HINTS || (!known.bases.is_empty() && !known.rosters.is_empty()) {
            bail!("inconsistent notice cursor reply");
        }
        let bases: Vec<_> = known.rosters.iter().rev().take(MAX_ROSTER_BASE_HINTS).map(RosterCursor::of).chain(known.bases).collect();
        let legacy_tip = known.rosters.last();
        if let Some(tip) = legacy_tip {
            if tip.group != n.group { bail!("legacy cursor names another group"); }
            tip.verify_alone().context("invalid legacy roster tip")?;
        }
        q.have = None;
        let archived: BTreeMap<u64, Proofs> = if n.kind == NoticeKind::Leave {
            n.info.as_ref().map(|v| serde_json::from_value(v.clone())).transpose()?.unwrap_or_default()
        } else { BTreeMap::new() };
        let mut name_hint = pushes_rosters(n) && n.joined.is_some();
        loop {
            if self.stop.load(Ordering::Relaxed) { bail!("closing"); }
            let page = if let Some(note) = n.note.as_ref().filter(|_| n.kind == NoticeKind::Leave) {
                let history = promotion_history(note, &target.dev).ok_or_else(|| anyhow!("no pending promotion for that device"))?;
                notice_page(&mut q, &bases, legacy_tip, history, |rows| {
                    let mut out = Proofs::default();
                    for row in rows {
                        if let Some(p) = archived.get(&row.version) { out.append(p.clone()); }
                    }
                    out
                })?
            } else {
                // Recheck authorization and the pinned branch for every page.
                let saved = self.groups.saved.lock().unwrap();
                let g = saved.get(&n.group).ok_or_else(|| anyhow!("no such group"))?;
                let listed = g.chain.head().member(&target.dev).is_some();
                match n.kind {
                    NoticeKind::Key | NoticeKind::Roster if listed => notice_page(&mut q, &bases, legacy_tip, g.chain.rosters(), |rows| g.proofs_for(rows))?,
                    NoticeKind::Gone if !listed => {
                        let run = farewell(g, &target.dev).ok_or_else(|| anyhow!("no such removal"))?;
                        notice_page(&mut q, &bases, legacy_tip, run, |rows| farewell_proofs(g, run, rows))?
                    }
                    _ => bail!("the target's membership changed"),
                }
            };
            let Some(page) = page else {
                // Either the authenticated peer listed the pinned endpoint in its
                // cursor reply, or it acknowledged every signed page through it.
                if let Some(end) = q.through.take() { self.groups.confirm_peer_roster(n.group, target.dev, end); }
                return Ok(());
            };
            if name_hint {
                if let Some((path, hint)) = self.notice_body(n, target) {
                    self.net.group_request(peer, linked, path, hint).await?;
                }
                name_hint = false;
            }
            // Original and new receivers both apply these signed Rosters2 pages
            // against their trusted parent, dropping a group only upon actual removal.
            self.net.group_request(peer, linked, PATH_GROUP_GONE, page).await?;
        }
    }

    fn notice_body(&self, n: &notices::Notice, target: &NoticeTarget) -> Option<(&'static str, Vec<u8>)> {
        if n.kind == NoticeKind::Leave {
            let note = n.note.as_ref()?;
            let promotion = promotion_history(note, &target.dev).and_then(|rs| rs.last());
            return compact_leave(note, promotion).ok().map(|body| (PATH_GROUP_LEAVE, body));
        }
        let s = self.groups.saved.lock().unwrap();
        s.get(&n.group).and_then(|g| {
            let head = g.chain.head();
            let listed = head.member(&target.dev).is_some();
            match n.kind {
                NoticeKind::Roster if listed => serde_json::to_vec(&Notice { group: hex(&n.group), version: head.version, joined: n.joined.clone().map(|(dev, name)| Joined { dev, name }) }).ok().map(|b| (PATH_GROUP_NOTICE, b)),
                NoticeKind::Key if listed => {
                    let mut key = g.keys.for_chain(head.epoch, &g.chain)?;
                    key.roster_hash = head.hash();
                    let rosters = std::slice::from_ref(head);
                    serde_json::to_vec(&KeyBody { group: hex(&n.group), rosters: rosters.to_vec(), epoch: None, held: None, key: Some(key), removed: n.info.as_ref().and_then(|i| i.get("removed")).and_then(|v| serde_json::from_value(v.clone()).ok()).unwrap_or_default(), proofs: g.proofs_for(rosters) }).ok().map(|b| (PATH_GROUP_KEY, b))
                }
                NoticeKind::Gone if !listed => {
                    let authorized = farewell(g, &target.dev)?;
                    let rosters = removal_suffix(authorized);
                    serde_json::to_vec(&Rosters2 { group: hex(&n.group), rosters: rosters.to_vec(), proofs: farewell_proofs(g, authorized, rosters) }).ok().map(|b| (PATH_GROUP_GONE, b))
                }
                _ => None,
            }
        })
    }

    /// Deletes what this device kept of a group that is gone from it: its positions folder, what happened to its members, and the
    /// invite code if it was for it. (The keys and the rosters are in `groups.json`, already saved without it.)
    fn forget_group(&self, gid: GroupId) {
        self.groups.pos.forget(&gid);
        self.place_forget(&gid);
        self.drop_requests(&gid);
        if let Some(dir) = self.groups.file.parent() {
            let _ = std::fs::remove_dir_all(dir.join("groups").join(hex(&gid)));
        }
        self.groups.events.lock().unwrap().remove(&gid);
        if self.groups.codes.forget(gid).is_err() {
            self.note("Could not update the saved group codes");
        }
        self.groups.invites_out.lock().unwrap().retain(|o| o.group != gid);
        self.save_invites();
        // What was owed to other devices about the group goes with it, but not a leave note (that is owed because the group is gone).
        let mut q = self.groups.notices.lock().unwrap();
        q.forget_group(&gid);
        self.save_notices(&q);
    }

    /// A member hands over a key (with the rosters it is bound to), or asks for the key of an epoch. Only a device that the head
    /// roster lists may do either, so a removed device is refused.
    fn key_serve(self: &Arc<Self>, asker: PublicKey, body: &[u8]) -> Result<Vec<u8>> {
        let b: KeyBody = serde_json::from_slice(body).map_err(|_| anyhow!("not a key request"))?;
        let gid = unhex::<16>(&b.group).map_err(|_| anyhow!("not a group id"))?;
        match b.key {
            Some(key) => {
                // What the sender says it removed (advisory, for the log): a sender this device lists as a member.
                if self.groups.saved.lock().unwrap().get(&gid).is_some_and(|g| g.chain.head().member(&asker).is_some()) {
                    let mut h = self.groups.removed_hints.lock().unwrap();
                    for d in b.removed.iter().filter(|d| d.parse::<PublicKey>().is_ok()) {
                        if h.len() >= HINTS_MAX {
                            h.clear();
                        }
                        h.insert(removal_key(&gid, d), asker.to_string());
                    }
                }
                // The rosters first: the key is bound to the newest, and the sender must be listed there.
                if !b.rosters.is_empty() && self.groups.saved.lock().unwrap().get(&gid).is_some() {
                    self.adopt_notice_rosters(gid, asker, &b.rosters, &b.proofs)?;
                }
                let mut s = self.groups.saved.lock().unwrap();
                let g = s.get_mut(&gid).ok_or_else(|| anyhow!("no such group"))?;
                if g.chain.head().member(&asker).is_none() {
                    bail!("not a member of that group");
                }
                if !g.member_in_epoch(&self.device.public(), key.epoch) {
                    bail!("not a member in that epoch");
                }
                g.keys.accept(key, &g.chain).map_err(|e| anyhow!("the group key was refused: {e}"))?;
                self.groups.save(&s)?;
                drop(s);
                self.groups_circles_changed();
                Ok(b"ok".to_vec())
            }
            None => {
                let epoch = b.epoch.ok_or_else(|| anyhow!("epoch is required"))?;
                let s = self.groups.saved.lock().unwrap();
                let g = s.get(&gid).ok_or_else(|| anyhow!("unknown group"))?;
                let head = g.chain.head();
                let member = head.member(&asker).ok_or_else(|| anyhow!("not a member of that group"))?;
                if !g.member_in_epoch(&asker, epoch) {
                    bail!("not a member in that epoch");
                }
                let mut key = g.keys.for_chain(epoch, &g.chain).ok_or_else(|| anyhow!("no key for that epoch"))?;
                if let Some(held) = b.held {
                    // A compact admission can begin after this key was made. Rebind only when
                    // both devices have the exact same roster in the requested epoch.
                    if let Some(tip) = g.chain.at_version(held.tip.version).filter(|r| {
                        r.epoch == epoch && held.first <= r.version && hex(&r.hash()) == held.tip.hash
                    }) {
                        let shared = held.first..=tip.version;
                        if !g.chain.by_hash(&key.roster_hash).is_some_and(|r| shared.contains(&r.version)) {
                            key.roster_hash = tip.hash();
                        }
                    }
                } else if head.epoch == epoch {
                    // An old receiver omits its cursor and retains sixteen versions. A
                    // recently confirmed canonical roster in that window binds the key
                    // whether the peer is still there or has advanced to our current head.
                    let shared = self.groups.peer_roster(gid, asker).and_then(|c| {
                        g.chain.at_version(c.version).filter(|r| r.epoch == epoch &&
                            head.version.saturating_sub(r.version) < LEGACY_ROSTER_WINDOW as u64 && hex(&r.hash()) == c.hash)
                    });
                    key.roster_hash = shared.unwrap_or(head).hash();
                    let rs = g.chain.rosters();
                    if shared.is_none() && head.version > 1 && rs.iter().rev().nth(1).is_none_or(|parent| parent.epoch == epoch) {
                        // An unknown reader may already hold the head. Discover its
                        // signed base first; send roster pages only when it is behind.
                        // A reader that needed the key retries its pull after adoption.
                        let target = NoticeTarget { dev: asker, rid: member.rid };
                        drop(s);
                        self.restore_notice(gid, target, NoticeKind::Roster);
                    }
                }
                Ok(serde_json::to_vec(&json!({"key": key}))?)
            }
        }
    }

    /// Asks the other members, in turn and a few times, for the key of the head's epoch until this device holds it: it missed the
    /// grant (it was away, or the admin stopped). Any member that holds it answers.
    pub(crate) fn pull_key_in_background(self: &Arc<Self>, gid: GroupId) {
        let inner = self.clone();
        self.runtime.spawn(async move {
            let me = inner.device.public();
            for wait in FETCH_RETRY_SECS {
                tokio::time::sleep(std::time::Duration::from_secs(wait)).await;
                let (epoch, devs, body) = {
                    let s = inner.groups.saved.lock().unwrap();
                    let Some(g) = s.get(&gid) else { return };
                    let h = g.chain.head();
                    if inner.stop.load(Ordering::Relaxed) || g.keys.get(h.epoch).is_some() {
                        return;
                    }
                    let held = KeyRange { first: g.chain.rosters()[0].version, tip: RosterCursor { version: h.version, hash: hex(&h.hash()) } };
                    let request = KeyBody { group: hex(&gid), rosters: Vec::new(), epoch: Some(h.epoch), held: Some(held), key: None, removed: Vec::new(), proofs: Proofs::default() };
                    let Ok(body) = serde_json::to_vec(&request) else { return };
                    (h.epoch, h.members.iter().filter(|m| m.dev != me).map(|m| m.dev).collect::<Vec<_>>(), body)
                };
                for peer in devs {
                    let dev = peer.to_string();
                    let linked = inner.saved.lock().unwrap().peers.iter().any(|p| p.id == dev);
                    let Ok(reply) = inner.net.group_request(&dev, linked, PATH_GROUP_KEY, body.clone()).await else { continue };
                    #[derive(Deserialize)]
                    struct Reply {
                        key: GroupKey,
                    }
                    let Ok(r) = serde_json::from_slice::<Reply>(&reply) else { continue };
                    let mut s = inner.groups.saved.lock().unwrap();
                    if let Some(g) = s.get_mut(&gid) {
                        let current = g.chain.head();
                        if r.key.epoch == epoch && current.epoch == epoch && current.member(&peer).is_some()
                            && g.keys.accept(r.key, &g.chain).is_ok() {
                            let _ = inner.groups.save(&s);
                            drop(s);
                            inner.groups_circles_changed();
                            return;
                        }
                    }
                }
            }
        });
    }

    /// A leave note from `asker`: an admin that holds it signs the next roster without the device (which makes the new key). The
    /// note must be the asker's own, signed by it, and the device must still be a member.
    fn leave_serve(self: &Arc<Self>, asker: PublicKey, body: &[u8]) -> Result<Vec<u8>> {
        let note: LeaveNote = serde_json::from_slice(body).map_err(|_| anyhow!("not a leave note"))?;
        if note.dev != asker || !note.verify() {
            bail!("that leave note is not signed by the device that sent it");
        }
        let me = self.device.public();
        // The leaver of an older group made every member an admin just before leaving: those rosters come first (checked like any).
        if !note.rosters.is_empty() && self.groups.saved.lock().unwrap().get(&note.group).is_some_and(|g| !g.chain.head().is_admin(&me)) {
            self.adopt_rosters(note.group, &note.rosters, &Proofs::default())?;
        }
        let (gone, rotated) = {
            let mut s = self.groups.saved.lock().unwrap();
            let g = s.get_mut(&note.group).ok_or_else(|| anyhow!("unknown group"))?;
            let head = g.chain.head();
            if !head.is_admin(&me) {
                bail!("this device is not an admin of that group");
            }
            if head.member(&note.dev).is_none() {
                // Already out (a retried note).
                return Ok(b"ok".to_vec());
            }
            let Some(change) = self.commit_ops(g, &[note.op()], &[], None)? else { bail!("the only admin of a group cannot leave it") };
            // The device's own note is the proof the other members check that it left.
            let mut note = note.clone();
            note.rosters.clear();
            g.record_proofs(Proofs { leaves: vec![note], ..Default::default() });
            self.groups.save(&s)?;
            change
        };
        self.finish_change(note.group, gone, rotated);
        Ok(b"ok".to_vec())
    }
}

#[cfg(all(test, any(target_os = "linux", target_os = "android")))]
mod key_history_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use cache_store::keys::SecretKey;

    /// The announce times (seconds after the code is made) of one link class, from the gap rule the announcer follows.
    fn announce_times(slow: bool, n: usize) -> Vec<u64> {
        let mut t = 0;
        (0..n)
            .map(|round| {
                let at = t;
                t += code_announce_gap(slow, round);
                at
            })
            .collect()
    }

    #[test]
    fn invite_announces_keep_the_fast_cadence_on_tcp_and_wifi() {
        assert_eq!(announce_times(false, 7), [0, 5, 15, 30, 90, 150, 210]);
    }

    #[test]
    fn invite_announces_on_slow_links_go_at_the_start_then_a_minute_later_then_every_five_minutes() {
        assert_eq!(announce_times(true, 5), [0, 60, 360, 660, 960]);
        // Count announcements that fall strictly within the 24-hour window.
        let within = |slow| announce_times(slow, 1500).into_iter().filter(|t| *t < CODE_WINDOW_MS / 1000).count();
        assert_eq!(within(true), 289);
        assert_eq!(within(false), 1443);
    }

    #[test]
    fn the_joiner_listens_330_seconds_only_when_every_link_up_is_slow() {
        assert_eq!(code_listen_secs(false, None), 60);
        assert_eq!(code_listen_secs(true, None), 330);
        // The slow wait spans one 300 s interval.
        assert!(code_listen_secs(true, None) > CODE_SLOW_SECS);
        // A `wait_secs` override only shortens it.
        assert_eq!(code_listen_secs(false, Some(2)), 2);
        assert_eq!(code_listen_secs(true, Some(2)), 2);
        assert_eq!(code_listen_secs(false, Some(500)), 60);
        assert_eq!(code_listen_secs(true, Some(500)), 330);
    }

    #[test]
    fn a_retried_message_is_taken_once_and_the_set_stays_bounded() {
        let mut seen = SeenIds::new(3);
        assert!(seen.insert([1; 32]));
        assert!(!seen.insert([1; 32]), "the retry of a message is dropped");
        assert!(seen.insert([2; 32]) && seen.insert([3; 32]) && seen.insert([4; 32]));
        assert_eq!(seen.order.len(), 3);
        assert_eq!(seen.set.len(), 3);
        // The oldest was forgotten; the newer ones are still known.
        assert!(!seen.insert([4; 32]));
        assert!(seen.insert([1; 32]));
    }

    #[test]
    fn a_code_holds_a_destination_prefix_and_a_secret_and_reads_back_loosely() {
        let dest: [u8; 16] = std::array::from_fn(|i| 0x30 + i as u8);
        let secret = [1u8, 2, 3];
        let code = encode_code(&dest, &secret, None);
        assert_eq!(code.len(), "CACHE-".len() + 16 + 3);
        let (prefix, got, tag) = decode_code(&code).unwrap();
        assert_eq!((&prefix[..], got, tag), (&dest[..CODE_DEST_BYTES], secret, None));
        // With the tag of the group and its roster: a fifth group of four.
        let t = code_tag(&[9; 16], &[7; 32]);
        let tagged = encode_code(&dest, &secret, Some(t));
        assert_eq!(tagged.len(), "CACHE-".len() + 20 + 4);
        assert_eq!(decode_code(&tagged).unwrap(), (prefix, secret, Some(t)));
        assert_eq!(decode_code(&tagged.to_lowercase()).unwrap().2, Some(t));
        assert!(t < 1 << 20);
        assert_eq!(Anchor::parse(&Anchor::Tag(t).text()).unwrap(), Anchor::Tag(t));
        assert_eq!(decode_code(&format!("  {}\n", code.to_lowercase().replace('-', " "))).unwrap().1, secret);
        for bad in ["", "CACHE", "CACHE-AAAA", &format!("{code}A"), "SOMETHING-AAAA-BBBB-CCCC-DDDD", "CACHE-AAAA-BBBB-CCCC-DDD", "CACHE-AAAA-BBBB-CCCC-DD11", &format!("{code}-AAA"), &format!("{code}-AAAAA"), &format!("{code}-AA1A")] {
            assert!(decode_code(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn a_join_proof_binds_the_key_the_destination_and_every_field() {
        let dev = SecretKey::generate().public();
        let key = code_mac_key(&[9, 9, 9]);
        let other_dev = SecretKey::generate().public();
        let p = |key: &[u8; 32], dest: u8, dev: &PublicKey, rid: u8, vouch: u8, name: &str, invite: Option<&str>, decline: bool| {
            join_proof(key, &[dest; 16], &JoinFields { dev, rid: &[rid; 64], vouch: &[vouch; 64], name, invite, decline })
        };
        let base = p(&key, 7, &dev, 1, 2, "Phone", None, false);
        assert_eq!(base, p(&key, 7, &dev, 1, 2, "Phone", None, false));
        let others = [
            p(&code_mac_key(&[9, 9, 8]), 7, &dev, 1, 2, "Phone", None, false),
            p(&key, 8, &dev, 1, 2, "Phone", None, false),
            p(&key, 7, &other_dev, 1, 2, "Phone", None, false),
            p(&key, 7, &dev, 3, 2, "Phone", None, false),
            p(&key, 7, &dev, 1, 3, "Phone", None, false),
            p(&key, 7, &dev, 1, 2, "Phon", None, false),
            p(&key, 7, &dev, 1, 2, "Phone", Some(""), false),
            p(&key, 7, &dev, 1, 2, "Phone", None, true),
        ];
        for o in &others {
            assert_ne!(&base, o);
        }
    }

    fn reply(rid: [u8; 64], vouch_by: &SecretKey) -> Vec<u8> {
        serde_json::to_vec(&IdentityReply { rid: hex(&rid), vouch: hex(&vouch_by.sign(&rid).to_bytes()) }).unwrap()
    }

    #[test]
    fn an_identity_must_match_the_stored_address_and_be_vouched_by_the_device() {
        let dev = SecretKey::generate();
        let rid = [7u8; 64];
        let dest_of = |r: &[u8; 64]| Some(format!("dest-{}", r[0]));
        let ok = reply(rid, &dev);
        assert_eq!(check_identity(&dev.public(), "dest-7", &ok, dest_of).unwrap().0, rid);
        // An identity that is not the one the stored address came from is refused.
        let err = check_identity(&dev.public(), "dest-8", &ok, dest_of).unwrap_err().to_string();
        assert!(err.contains("does not match"), "{err}");
        // A vouch from another key is refused.
        let other = SecretKey::generate();
        let err = check_identity(&dev.public(), "dest-7", &reply(rid, &other), dest_of).unwrap_err().to_string();
        assert!(err.contains("not signed"), "{err}");
        assert!(check_identity(&dev.public(), "dest-7", b"junk", dest_of).is_err());
    }
}
