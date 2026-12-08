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
//! - Members that are not linked are reached as group members: the engine gives their identities to the node
//!   ([`crate::transport::Transport::group_set_members`]) whenever the rosters change.

use crate::{now_ms, Inner, SyncEngine, NO_RETICULUM};
use anyhow::{anyhow, bail, Context, Result};
use cache_groups::{apply, Chain, GroupId, GroupKey, GroupState, Member, Op, PendingOp, Precision, Roster, Saved, ShareState, NAME_MAX};
use cache_store::keys::PublicKey;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet, VecDeque};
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

/// How many rosters a device keeps back from the head.
const CHAIN_KEEP: usize = 16;
/// How many LXMF message ids are remembered, to take a retried message once.
const SEEN_MAX: usize = 512;
/// The waits before each try of a notice to one member, in seconds.
const NOTICE_RETRY_SECS: [u64; 6] = [0, 3, 10, 30, 60, 120];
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
    /// The file was damaged and could not be moved aside: nothing is saved over it.
    locked: AtomicBool,
}

impl Groups {
    /// Reads `groups.json` (a missing file is no groups). A file that does not read or check is moved aside, never deleted, and
    /// the device starts with no groups; the second value says so.
    pub(crate) fn open(dir: &Path) -> (Self, Option<String>) {
        let file = dir.join("groups.json");
        let mut note = None;
        let mut locked = false;
        let saved = match Saved::load(&file) {
            Ok(s) => s,
            Err(e) => {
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
        (Self { file, saved: Mutex::new(saved), seen: Mutex::new(SeenIds::new(SEEN_MAX)), fetching: Mutex::new(HashSet::new()), locked: AtomicBool::new(locked) }, note)
    }

    fn save(&self, saved: &Saved) -> Result<()> {
        if self.locked.load(Ordering::Relaxed) {
            bail!("the saved groups could not be read, so nothing is saved over them");
        }
        saved.save(&self.file).with_context(|| format!("could not save {}", self.file.display()))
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
}

#[derive(Serialize, Deserialize)]
struct Rosters {
    rosters: Vec<Roster>,
}

#[derive(Deserialize)]
struct Query {
    group: String,
}

#[derive(Serialize, Deserialize)]
struct Notice {
    group: String,
    version: u64,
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

/// The group calls (the call arms in `SyncEngine::call`).
pub(crate) fn call(e: &SyncEngine, method: &str, args: &Value) -> Result<Value> {
    let inner = &e.inner;
    // Every group call needs Reticulum.
    inner.net.group_rid().ok_or_else(|| anyhow!(NO_RETICULUM))?;
    match method {
        "group_create" => create(inner, args),
        "groups" => Ok(list(inner)),
        "group_members" => members(inner, args),
        "group_rename" => rename(inner, args),
        "group_add_linked" => add_linked(e, args),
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
            let body = serde_json::to_vec(args.get("body").unwrap_or(&Value::Null))?;
            let linked = inner.saved.lock().unwrap().peers.iter().any(|p| p.id == peer);
            let net = inner.net.clone();
            Ok(match e.rt.block_on(async move { net.group_request(&peer, linked, &path, body).await }) {
                Ok(r) => json!({"ok": true, "reply": String::from_utf8_lossy(&r)}),
                Err(err) => json!({"ok": false, "error": format!("{err:#}")}),
            })
        }
        #[cfg(feature = "test-hooks")]
        "test_group_chain" => {
            let gid = group_arg(args)?;
            let s = inner.groups.saved.lock().unwrap();
            let g = s.get(&gid).ok_or_else(|| anyhow!("no such group"))?;
            Ok(json!({"rosters": g.chain.rosters(), "key": g.keys.current()}))
        }
        _ => bail!("unknown method"),
    }
}

fn create(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    let name = name_arg(args)?;
    let rid = inner.group_rid()?;
    let id = cache_groups::new_group_id();
    let first = Roster::create(id, &name, &inner.device, rid, now_ms());
    let state = GroupState::new(first)?;
    {
        let mut s = inner.groups.saved.lock().unwrap();
        s.groups.push(state);
        inner.groups.save(&s)?;
    }
    inner.groups_members_changed();
    Ok(json!({"group": hex(&id)}))
}

fn list(inner: &Arc<Inner>) -> Value {
    let me = inner.device.public();
    let now = now_ms() / 1000;
    let s = inner.groups.saved.lock().unwrap();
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
            json!({
                "group": hex(&head.group), "name": head.name, "members": head.members.len(), "admin": head.is_admin(&me), "version": head.version,
                "location": {"state": state, "precision": precision, "paused_until": until},
            })
        })
        .collect();
    json!({"groups": groups})
}

fn members(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    let gid = group_arg(args)?;
    let me = inner.device.public();
    let head = inner.groups.saved.lock().unwrap().get(&gid).map(|g| g.chain.head().clone()).ok_or_else(|| anyhow!("no such group"))?;
    let saved = inner.saved.lock().unwrap();
    let rows: Vec<Value> = head
        .members
        .iter()
        .map(|m| {
            let id = m.dev.to_string();
            let name = if m.dev == me { Some(saved.name.clone()) } else { saved.peers.iter().find(|p| p.id == id).map(|p| p.name.clone()) };
            json!({"dev": id, "name": name, "admin": m.admin, "added_at": m.added_at, "this_device": m.dev == me})
        })
        .collect();
    Ok(json!({"members": rows}))
}

fn rename(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    let gid = group_arg(args)?;
    let name = name_arg(args)?;
    let me = inner.device.public();
    let version = {
        let mut s = inner.groups.saved.lock().unwrap();
        let g = s.get_mut(&gid).ok_or_else(|| anyhow!("no such group"))?;
        let head = g.chain.head().clone();
        if !head.is_admin(&me) {
            bail!("only an admin can rename a group");
        }
        if head.name == name {
            return Ok(json!({"ok": true, "version": head.version}));
        }
        let next = head.next(&name, head.epoch, head.members.clone(), &inner.device, now_ms());
        g.chain.push(next).map_err(|e| anyhow!("the new member list does not check out: {e}"))?;
        g.chain.trim(CHAIN_KEEP);
        let version = g.chain.head().version;
        inner.groups.save(&s)?;
        version
    };
    inner.groups_members_changed();
    inner.notify_members(gid, version, None);
    Ok(json!({"ok": true, "version": version}))
}

fn add_linked(e: &SyncEngine, args: &Value) -> Result<Value> {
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
            bail!("only an admin can add a device");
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
    let member = Member { dev: peer_key, rid, vouch, admin: false, added_at: now, seniority: 0 };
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
        (chain, g.keys.current().cloned().ok_or_else(|| anyhow!("the group has no key"))?)
    };
    // The device takes it at once, without being asked; only then is the new roster kept here.
    let body = serde_json::to_vec(&AddBody { rosters: chain.rosters().to_vec(), key })?;
    e.rt.block_on(net.group_request(&peer, true, PATH_GROUP_ADD, body)).map_err(|err| anyhow!("the device did not take the group: {err:#}"))?;
    let version = {
        let mut s = inner.groups.saved.lock().unwrap();
        let g = s.get_mut(&gid).ok_or_else(|| anyhow!("no such group"))?;
        if g.chain.head().hash() != head.hash() {
            bail!("the group changed while the device was being added; try again");
        }
        g.chain = chain;
        g.chain.trim(CHAIN_KEEP);
        let version = g.chain.head().version;
        inner.groups.save(&s)?;
        version
    };
    inner.groups_members_changed();
    inner.notify_members(gid, version, Some(&peer));
    Ok(json!({"ok": true, "group": hex(&gid), "version": version}))
}

impl Inner {
    /// This device's public Reticulum identity; [`NO_RETICULUM`] when Reticulum is not running.
    fn group_rid(&self) -> Result<[u8; 64]> {
        self.net.group_rid().ok_or_else(|| anyhow!(NO_RETICULUM))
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
                        rows.entry(m.dev).or_insert((m.rid, Vec::new())).1.push(g.id());
                    }
                }
            }
        }
        self.net.group_set_members(rows.into_iter().map(|(dev, (rid, groups))| (dev.to_string(), rid, groups)).collect());
    }

    /// Tells the other members of `group` (but `skip`) that its roster is at `version`; each fetches it. Best effort, in the
    /// background: a member that cannot be reached now learns of it at its next start, or from a bundle header.
    pub(crate) fn notify_members(self: &Arc<Self>, group: GroupId, version: u64, skip: Option<&str>) {
        let me = self.device.public();
        let devs: Vec<String> = {
            let s = self.groups.saved.lock().unwrap();
            s.get(&group).map(|g| g.chain.head().members.iter().filter(|m| m.dev != me).map(|m| m.dev.to_string()).collect()).unwrap_or_default()
        };
        let body = serde_json::to_vec(&Notice { group: hex(&group), version }).expect("a notice is JSON");
        for dev in devs.into_iter().filter(|d| Some(d.as_str()) != skip) {
            let linked = self.saved.lock().unwrap().peers.iter().any(|p| p.id == dev);
            let (inner, body) = (self.clone(), body.clone());
            self.runtime.spawn(async move {
                // Tried again a few times while the device is not reachable (a link still coming up, a phone asleep).
                for wait in NOTICE_RETRY_SECS {
                    tokio::time::sleep(std::time::Duration::from_secs(wait)).await;
                    if inner.stop.load(Ordering::Relaxed) || inner.net.group_request(&dev, linked, PATH_GROUP_NOTICE, body.clone()).await.is_ok() {
                        return;
                    }
                }
            });
        }
    }

    /// Asks `from` (a linked device or a member) for the rosters of `group`, checks them with the chain rules and adopts the winner.
    /// Whether this device's roster changed. A fetch for the group already running ends at once (`false`).
    pub(crate) async fn fetch_roster(self: &Arc<Self>, group: GroupId, from: &str) -> Result<bool> {
        if !self.groups.fetching.lock().unwrap().insert(group) {
            return Ok(false);
        }
        let _guard = FetchGuard(&self.groups, group);
        let linked = self.saved.lock().unwrap().peers.iter().any(|p| p.id == from);
        let body = serde_json::to_vec(&json!({"group": hex(&group)}))?;
        let reply = self.net.group_request(from, linked, PATH_GROUP_ROSTER, body).await?;
        let got: Rosters = serde_json::from_slice(&reply).map_err(|_| anyhow!("the member list could not be read"))?;
        self.adopt_rosters(group, &got.rosters)
    }

    /// Takes in rosters another device gave: a run that follows on from one held here, checked link by link. Whether the head changed.
    fn adopt_rosters(self: &Arc<Self>, group: GroupId, rosters: &[Roster]) -> Result<bool> {
        let me = self.device.public();
        let version = {
            let mut s = self.groups.saved.lock().unwrap();
            let g = s.get_mut(&group).ok_or_else(|| anyhow!("no such group"))?;
            let merged = g.chain.merge(rosters).map_err(|e| anyhow!("the member list does not check out: {e}"))?;
            if !merged.adopted {
                return Ok(false);
            }
            // What this device had done on the branch that lost waits to be applied on the winner.
            g.pending.extend(merged.lost_ops.into_iter().filter(|o| o.by == me));
            g.chain.trim(CHAIN_KEEP);
            let version = g.chain.head().version;
            self.groups.save(&s)?;
            version
        };
        self.groups_members_changed();
        self.note(format!("Group member list updated to version {version}"));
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
    }

    /// A request on a group path, from a linked device or from a member that is not linked.
    pub(crate) async fn groups_serve(self: &Arc<Self>, peer: &str, linked: bool, path: &str, body: &[u8]) -> Result<Vec<u8>> {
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
                self.take_group(body)?;
                Ok(b"ok".to_vec())
            }
            PATH_GROUP_ROSTER => {
                let q: Query = serde_json::from_slice(body).map_err(|_| anyhow!("not a roster request"))?;
                let gid = unhex::<16>(&q.group).map_err(|_| anyhow!("not a group id"))?;
                let s = self.groups.saved.lock().unwrap();
                let g = s.get(&gid).ok_or_else(|| anyhow!("unknown group"))?;
                if g.chain.head().member(&asker).is_none() {
                    bail!("not a member of that group");
                }
                Ok(serde_json::to_vec(&json!({"rosters": g.chain.rosters()}))?)
            }
            PATH_GROUP_NOTICE => {
                let n: Notice = serde_json::from_slice(body).map_err(|_| anyhow!("not a notice"))?;
                let gid = unhex::<16>(&n.group).map_err(|_| anyhow!("not a group id"))?;
                let newer = {
                    let s = self.groups.saved.lock().unwrap();
                    s.get(&gid).is_some_and(|g| g.chain.head().member(&asker).is_some() && n.version > g.chain.head().version)
                };
                if newer {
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

    /// A linked device hands over a group: its rosters and the key. The rosters are checked in full, this device must be in the
    /// head roster with the identity it has, and the key must be bound to one of the rosters.
    fn take_group(self: &Arc<Self>, body: &[u8]) -> Result<()> {
        let add: AddBody = serde_json::from_slice(body).map_err(|_| anyhow!("not a group"))?;
        let chain = Chain::load(add.rosters).map_err(|e| anyhow!("the member list does not check out: {e}"))?;
        let me = self.device.public();
        let head = chain.head();
        let mine = head.member(&me).ok_or_else(|| anyhow!("this device is not in that group"))?;
        if mine.rid != self.group_rid()? {
            bail!("the member list has another identity for this device");
        }
        if !add.key.bound_in(&chain) {
            bail!("the group key does not belong to that member list");
        }
        let group = head.group;
        {
            let mut s = self.groups.saved.lock().unwrap();
            match s.get_mut(&group) {
                Some(g) => {
                    g.chain.merge(chain.rosters()).map_err(|e| anyhow!("the member list does not check out: {e}"))?;
                    g.keys.accept(add.key, &g.chain).map_err(|e| anyhow!("the group key was refused: {e}"))?;
                    g.chain.trim(CHAIN_KEEP);
                }
                None => {
                    let keys = cache_groups::KeyRing::from_keys(group, vec![add.key]);
                    let mut chain = chain;
                    chain.trim(CHAIN_KEEP);
                    s.groups.push(GroupState { chain, keys, pending: Vec::new(), shares: Vec::new(), location: Default::default() });
                }
            }
            self.groups.save(&s)?;
        }
        self.groups_members_changed();
        self.note("Added to a group");
        Ok(())
    }

    /// A Cache message from a member came in as LXMF. A message id seen before (a retry) is dropped; a bundle whose header names a
    /// higher roster version than this device holds makes it fetch the rosters from the sender.
    pub(crate) fn groups_lxmf(self: &Arc<Self>, message_id: [u8; 32], from: &str, payload: &[u8]) {
        if !self.groups.seen.lock().unwrap().insert(message_id) {
            return;
        }
        let Ok((header, _)) = cache_groups::bundle::decode(payload) else { return };
        let Ok(sender) = from.parse::<PublicKey>() else { return };
        let behind = {
            let s = self.groups.saved.lock().unwrap();
            s.groups.iter().find(|g| cache_groups::tag(&g.id()) == header.group).filter(|g| g.chain.head().member(&sender).is_some() && (g.chain.head().version as u32) < header.roster_version).map(|g| g.id())
        };
        if let Some(group) = behind {
            self.fetch_in_background(group, from.to_string(), u64::from(header.roster_version));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use cache_store::keys::SecretKey;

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
