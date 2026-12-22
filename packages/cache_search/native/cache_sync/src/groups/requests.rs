//! Join approval and the activity log.
//!
//! A device that uses an invite code does not go straight in. The device that made the code (the host) holds the request and sends it
//! to every other member over the group notice path ([`NoticeKind::JoinAsk`], owed and tried again like any notice). Every member sees
//! "let X join?"; the first answer the host receives wins. A member that is not the host sends its answer to the host
//! ([`NoticeKind::JoinAnswer`]); the host decides once, adds the device to the roster as an equal member when it is approved, and tells
//! the others who answered ([`NoticeKind::JoinDecided`]) so their cards show it. A request stays open for [`REQUEST_WINDOW_MS`]
//! (1 hour); then it expires on every device that holds it. The device that asked polls the host with its request id
//! ([`Inner::start_joining`]) and is given the rosters and the key when it is approved, or told it was not accepted or that the request
//! ran out. A Nearby invite or a linked device added by a member counts as that member approving: no request is made.
//!
//! Requests are kept in `group-requests.json` (next to `groups.json`) so a restart loses none. The activity log
//! ([`cache_groups::Activity`]) is kept with each group in `groups.json`, 500 lines at most.

use super::*;

/// How long a join request stays open (1 hour).
pub(super) const REQUEST_WINDOW_MS: u64 = 60 * 60 * 1000;
/// How long a decided request is still listed (so a card can show who answered).
const DECIDED_KEEP_MS: u64 = 60 * 60 * 1000;
/// How long any request is kept at all (a day), after which it is forgotten.
const FORGET_MS: u64 = 24 * 60 * 60 * 1000;
/// Seconds between a waiting device's questions to the host.
const POLL_SECS: u64 = 3;

/// How long a removal, rename or add-a-device request stays open (a day: the members may be offline).
pub(super) const LONG_WINDOW_MS: u64 = 24 * 60 * 60 * 1000;

/// What a request asks the members to approve. Every change to a group's members or settings is one of these, and one rule applies:
/// the member that starts it never approves it, and the device a removal is about never does either; any other member answers and the
/// first answer wins. A join by code is started by the joiner, so every member (the one that made the code too) answers it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum ReqKind {
    #[default]
    Join,
    /// A Nearby device picked by a member (the member that picked it is the starter).
    Add,
    Remove,
    Rename,
}

impl ReqKind {
    pub(super) fn window(self) -> u64 {
        match self {
            ReqKind::Join => REQUEST_WINDOW_MS,
            _ => LONG_WINDOW_MS,
        }
    }

    /// The first word of this kind's activity lines (`join_requested`, `remove_approved`, ...).
    pub(super) fn prefix(self) -> &'static str {
        match self {
            ReqKind::Join => "join",
            ReqKind::Add => "add",
            ReqKind::Remove => "remove",
            ReqKind::Rename => "rename",
        }
    }

    /// The kind a message names; a message with none is a join (the first requests had no kind). A kind this Cache does not know (a
    /// newer Cache's) is `None`, and the message is refused rather than read as something else.
    fn from_text(s: &str) -> Option<Self> {
        match s {
            "" | "join" => Some(ReqKind::Join),
            "add" => Some(ReqKind::Add),
            "remove" => Some(ReqKind::Remove),
            "rename" => Some(ReqKind::Rename),
            _ => None,
        }
    }

    /// What a member's yes to this kind approves.
    fn approval_kind(self) -> ApprovalKind {
        match self {
            ReqKind::Join => ApprovalKind::Join,
            ReqKind::Add => ApprovalKind::Add,
            ReqKind::Remove => ApprovalKind::Remove,
            ReqKind::Rename => ApprovalKind::Rename,
        }
    }

    /// Whether `by` may answer a request of this kind that `host` holds about `dev` (the device added or removed; empty for a rename).
    fn may_answer(self, host: &str, dev: &str, by: &str) -> bool {
        match self {
            ReqKind::Join => true,
            ReqKind::Add | ReqKind::Rename => by != host,
            ReqKind::Remove => by != host && by != dev,
        }
    }
}

/// Whether `a` is `by`'s signed yes to the request `r` of the group `gid`: the same group, kind, request, device (or new name).
fn approval_fits(gid: GroupId, r: &Request, by: PublicKey, a: &Approval) -> bool {
    let target_ok = match r.kind {
        ReqKind::Rename => a.dev.is_none() && a.name == r.name,
        _ => a.dev.map(|d| d.to_string()).as_deref() == Some(r.dev.as_str()),
    };
    a.by == by && a.group == gid && a.kind == r.kind.approval_kind() && a.req == r.id && target_ok && a.verify()
}

/// A member asks, answers or reports the answer of a join request (the one path they all use).
pub(crate) const PATH_GROUP_REQ: &str = "/cache/group/req";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum ReqState {
    Pending,
    Approved,
    Rejected,
    Expired,
}

impl ReqState {
    fn text(self) -> &'static str {
        match self {
            ReqState::Pending => "pending",
            ReqState::Approved => "approved",
            ReqState::Rejected => "rejected",
            ReqState::Expired => "expired",
        }
    }
}

/// A device asks to join a group, as a member holds it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct Request {
    /// What is asked (a join by code when missing, as the first requests were).
    #[serde(default)]
    pub kind: ReqKind,
    /// The name of the member that started it, as that member gave it (a device met only over Nearby has no other name here).
    #[serde(default)]
    pub host_name: String,
    /// A rename: the name the group had.
    #[serde(default)]
    pub old: String,
    pub id: String,
    /// The group id, hex.
    pub group: String,
    /// The member that made the code and holds the request.
    pub host: String,
    /// The device that asks, its Reticulum identity and the vouch (only the host needs these to add it).
    pub dev: String,
    #[serde(default)]
    pub rid: String,
    #[serde(default)]
    pub vouch: String,
    /// The name the device gave.
    pub name: String,
    pub created: u64,
    pub expires: u64,
    pub state: ReqState,
    /// Who answered, and when.
    #[serde(default)]
    pub by: Option<String>,
    #[serde(default)]
    pub by_name: Option<String>,
    #[serde(default)]
    pub decided: Option<u64>,
    /// This device sent its answer to the host (true: approve) and waits for the host's word.
    #[serde(default)]
    pub answered: Option<bool>,
    /// A join or an add this device approved and carried out: when the membership it made began (the member's `added_at`). The
    /// device that asked is given the group only while that same membership stands; none when no admission was made.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub admitted: Option<u64>,
    /// The admission is spent: the device left or was removed after it, so the request never gives the group again.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub spent: bool,
    /// A code request: the device's signed consent to joining with it ([`JoinConsent`]'s signature, hex), from its polls.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub consent: Option<String>,
    /// A yes this device gave its own code request before the device's consent came: held, and carried out when it comes.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub held: Option<Approval>,
    /// A removal: the membership it is about (the member's `added_at` when it was asked). A yes is signed for that membership only, and
    /// the removal is made only while it stands: a member that left and came back since is not removed by it. None from an older Cache.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub member_since: Option<u64>,
    /// Roster named by the invite, so a legacy poll after a restart gets its exact proof.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub roster: Option<cache_groups::roster::Hash>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub pages: bool,
}

/// What a device keeps of its own side of the groups across a restart (`group-local.json`): the requests it made and waits on, the groups it
/// was taken out of (for the notice and the activity list), and who removed whom (told to a member that learns of it by its roster).
#[derive(Serialize, Deserialize, Default)]
pub(super) struct Local {
    #[serde(default)]
    pub joining: Vec<SavedJoining>,
    #[serde(default)]
    pub gone: Vec<SavedGone>,
    #[serde(default)]
    pub removed: HashMap<String, String>,
}

#[derive(Serialize, Deserialize, Clone)]
pub(super) struct SavedJoining {
    pub id: String,
    pub dest: String,
    pub group_name: String,
    pub expires: u64,
    pub state: String,
    pub group: Option<String>,
    pub by_name: Option<String>,
    pub asked: u64,
    /// [`Joining::anchor`] in its text form (absent: a request made without one, or by an older Cache).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub anchor: Option<String>,
}

#[derive(Serialize, Deserialize, Clone)]
pub(super) struct SavedGone {
    pub group: String,
    pub name: String,
    pub t: u64,
    pub by: String,
    /// The name of the member that took this device out, as far as it was known then (so it still reads after a restart).
    #[serde(default)]
    pub by_name: Option<String>,
}

/// How long a finished request of this device is kept (a day; a removal notice is kept 30 days, see `Groups::open`).
const JOINING_KEEP_MS: u64 = 24 * 60 * 60 * 1000;

pub(super) fn joining_state(s: &str) -> &'static str {
    match s {
        "joined" => "joined",
        "rejected" => "rejected",
        "expired" => "expired",
        "cancelling" => "cancelling",
        _ => "waiting",
    }
}

impl Local {
    /// Reads the file; a file that does not read is set aside and the device starts with nothing kept.
    pub(super) fn open(file: &Path) -> Self {
        match std::fs::read(file) {
            Ok(b) => serde_json::from_slice(&b).unwrap_or_else(|_| {
                let _ = std::fs::rename(file, file.with_extension(format!("json.damaged.{}", now_ms())));
                Local::default()
            }),
            Err(_) => Local::default(),
        }
    }
}

/// A device that asked to join and waits for the answer.
pub(super) struct Joining {
    pub id: String,
    /// The member that holds the request (the destination the polls go to), kept so a restart can go on asking.
    pub dest: String,
    /// When this device asked (Unix ms).
    pub asked: u64,
    pub group_name: String,
    pub expires: u64,
    pub state: &'static str,
    pub group: Option<String>,
    pub by_name: Option<String>,
    /// The group the host said the request is for (not kept across a restart: the next answer says it again).
    pub asks_in: Option<GroupId>,
    /// What the invite said of the group ([`super::Anchor`]), kept across a restart: the group taken in must be that one and descend from
    /// that roster, and consent is given to no other group.
    pub anchor: Option<super::Anchor>,
}

fn load(p: &Path) -> std::io::Result<Vec<Request>> {
    match std::fs::read(p) {
        Ok(b) => serde_json::from_slice(&b).map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(e) => Err(e),
    }
}

/// Reads the requests; a file that does not read is set aside and the list starts empty.
pub(super) fn open(file: &Path) -> Vec<Request> {
    match load(file) {
        Ok(v) => v,
        Err(_) => {
            let _ = std::fs::rename(file, file.with_extension(format!("json.damaged.{}", now_ms())));
            Vec::new()
        }
    }
}

impl Inner {
    fn save_requests(&self, v: &[Request]) {
        let file = &self.groups.requests_file;
        let tmp = file.with_extension("tmp");
        let ok = serde_json::to_vec(v).ok().is_some_and(|b| std::fs::write(&tmp, b).is_ok() && std::fs::rename(&tmp, file).is_ok());
        if !ok {
            self.note("Could not save the group join requests");
        }
        self.groups.bump();
    }

    /// The name this device shows for `dev`: its own name for itself, else what it knows.
    pub(super) fn shown_name(&self, dev: &str) -> Option<String> {
        if dev == self.device.public().to_string() {
            return Some(self.saved.lock().unwrap().name.clone());
        }
        self.name_of(dev)
    }

    /// Adds a line to a group's activity log (kept with the group, 500 lines at most). Never call it with the groups lock held.
    pub(super) fn record_activity(&self, gid: GroupId, kind: &str, data: Value) {
        let mut s = self.groups.saved.lock().unwrap();
        if let Some(g) = s.get_mut(&gid) {
            g.record(now_ms(), kind, data);
            let _ = self.groups.save(&s);
        }
    }

    /// This device's signed yes to the request `r` (see [`cache_groups::approval`]): made against the roster it holds now, and for a
    /// removal bound to the membership being removed. None when the group or the device is not held here.
    fn sign_approval(&self, gid: GroupId, r: &Request) -> Option<Approval> {
        let s = self.groups.saved.lock().unwrap();
        let head = s.get(&gid)?.chain.head();
        let dev: Option<PublicKey> = r.dev.parse().ok();
        let (dev, name, since) = match r.kind {
            ReqKind::Rename => (None, r.name.as_str(), 0),
            // For the membership the removal was asked about, and only while it stands (one that left and came back is another).
            ReqKind::Remove => (dev, "", head.member(&dev?).map(|m| m.added_at).filter(|a| r.member_since == Some(*a))?),
            _ => (dev, "", 0),
        };
        #[allow(unused_mut)]
        let mut base = head.version;
        #[cfg(feature = "test-hooks")]
        if self.dir.join("group-approval-base-off").exists() {
            // Test hook: an approval made against a roster far from this one (too far for any member to take).
            base += 100;
        }
        Some(Approval::sign(&self.device, gid, r.kind.approval_kind(), dev, name, since, base, &r.id))
    }

    /// The members that are not `skip`, as targets for a notice.
    fn others(&self, gid: GroupId, skip: &[PublicKey]) -> Vec<NoticeTarget> {
        let s = self.groups.saved.lock().unwrap();
        s.get(&gid).map(|g| g.chain.head().members.iter().filter(|m| !skip.contains(&m.dev)).map(|m| NoticeTarget { dev: m.dev, rid: m.rid }).collect()).unwrap_or_default()
    }

    /// Requests past their window become expired on this device (each records it in the log); decided ones older than a day are forgotten.
    pub(crate) fn expire_requests(&self) {
        let now = self.code_now();
        let mut done: Vec<Request> = Vec::new();
        {
            let mut reqs = self.groups.requests.lock().unwrap();
            let before = reqs.len();
            for r in reqs.iter_mut() {
                // A removal card that does not say which membership it is about (saved, or sent, by a Cache from before removals said it)
                // could otherwise remove a member that left and came back: it ends as expired, and the removal is asked again.
                let unbound = r.kind == ReqKind::Remove && r.member_since.is_none();
                if r.state == ReqState::Pending && (now >= r.expires || unbound) {
                    r.state = ReqState::Expired;
                    r.decided = Some(now);
                    done.push(r.clone());
                }
            }
            reqs.retain(|r| r.decided.is_none_or(|d| now < d.saturating_add(FORGET_MS)));
            if !done.is_empty() || reqs.len() != before {
                self.save_requests(&reqs);
            }
        }
        for r in done {
            if let Ok(gid) = unhex::<16>(&r.group) {
                self.record_activity(gid, &format!("{}_expired", r.kind.prefix()), self.request_data(&r));
            }
        }
    }

    /// What a request's activity lines carry about it: the request, the device it is about, the name, who started it.
    fn request_data(&self, r: &Request) -> Value {
        let me = self.device.public().to_string();
        let mut d = json!({"req": r.id, "dev": r.dev, "name": r.name, "kind": r.kind.prefix()});
        if r.kind != ReqKind::Join {
            d["by"] = json!(r.host);
            d["by_name"] = json!(self.shown_name(&r.host).or_else(|| (!r.host_name.is_empty()).then(|| r.host_name.clone())));
            d["self"] = json!(r.host == me);
        }
        if r.kind == ReqKind::Rename {
            d["old"] = json!(r.old);
        }
        d
    }

    /// The members that could answer a change that `starter` starts about `target`: every member but those two.
    fn approvers(&self, gid: GroupId, starter: PublicKey, target: Option<PublicKey>) -> Vec<NoticeTarget> {
        let s = self.groups.saved.lock().unwrap();
        s.get(&gid)
            .map(|g| g.chain.head().members.iter().filter(|m| m.dev != starter && Some(m.dev) != target).map(|m| NoticeTarget { dev: m.dev, rid: m.rid }).collect())
            .unwrap_or_default()
    }

    /// Sends a new request to the members that can answer it.
    fn send_ask(&self, gid: GroupId, r: &Request, targets: Vec<NoticeTarget>) {
        let info = json!({"req": r.id, "kind": r.kind.prefix(), "dev": r.dev, "name": r.name, "old": r.old, "host": r.host, "host_name": r.host_name, "created": r.created, "expires": r.expires, "since": r.member_since});
        self.owe_notices(targets.into_iter().map(|t| NewNotice { kind: NoticeKind::JoinAsk, group: gid, targets: vec![t], delay_ms: 0, note: None, joined: None, info: Some(info.clone()) }).collect());
    }

    fn new_request(&self, gid: GroupId, kind: ReqKind, dev: &str, name: &str, old: &str) -> Request {
        let now = self.code_now();
        Request {
            id: hex(&rand::Rng::random::<[u8; 16]>(&mut rand::rng())),
            kind,
            old: old.to_string(),
            host_name: self.saved.lock().unwrap().name.clone(),
            group: hex(&gid),
            host: self.device.public().to_string(),
            dev: dev.to_string(),
            rid: String::new(),
            vouch: String::new(),
            name: name.to_string(),
            created: now,
            expires: now + kind.window(),
            state: ReqState::Pending,
            by: None,
            by_name: None,
            decided: None,
            answered: None,
            admitted: None,
            spent: false,
            consent: None,
            held: None,
            member_since: None,
            roster: None,
            pages: false,
        }
    }

    /// A member starts a removal or a rename. When no other member could answer it (the starter is alone, or the only other member is
    /// the one a removal is about), it goes through at once; otherwise a request goes to every member that can answer.
    pub(super) fn start_change(self: &Arc<Self>, gid: GroupId, kind: ReqKind, dev: Option<PublicKey>, name: &str) -> Result<Value> {
        let me = self.device.public();
        self.expire_requests();
        let head = {
            let s = self.groups.saved.lock().unwrap();
            let head = s.get(&gid).ok_or_else(|| anyhow!("no such group"))?.chain.head();
            if kind == ReqKind::Join && (s.sharing_off() || !head.is_admin(&me)) {
                bail!("that code is not being shown any more");
            }
            head.clone()
        };
        if !head.is_admin(&me) {
            bail!("this device cannot change this group yet; try again in a minute");
        }
        match (kind, dev) {
            (ReqKind::Remove, Some(d)) => {
                if d == me {
                    bail!("to take this device out of the group, leave it");
                }
                if head.member(&d).is_none() {
                    bail!("that device is not in the group");
                }
            }
            (ReqKind::Rename, None) => {
                if head.name == name {
                    return Ok(json!({"ok": true, "version": head.version}));
                }
            }
            _ => bail!("not a change that can be asked for"),
        }
        let targets = self.approvers(gid, me, dev);
        if targets.is_empty() {
            let mut a = json!({"group": hex(&gid)});
            match dev {
                Some(d) => a["dev"] = json!(d.to_string()),
                None => a["name"] = json!(name),
            }
            let mut r = if kind == ReqKind::Remove { remove_now(self, &a, None)? } else { rename_now(self, &a, None)? };
            r["direct"] = json!(true);
            return Ok(r);
        }
        let dev_s = dev.map(|d| d.to_string()).unwrap_or_default();
        let shown = match dev {
            Some(d) => head.member(&d).and_then(|_| self.name_of(&d.to_string())).unwrap_or_default(),
            None => name.to_string(),
        };
        let old = if kind == ReqKind::Rename { head.name.as_str() } else { "" };
        // The same change asked for again while it is open is the same request.
        let same = self.groups.requests.lock().unwrap().iter().find(|r| r.kind == kind && r.host == me.to_string() && r.group == hex(&gid) && r.dev == dev_s && r.state == ReqState::Pending && (kind != ReqKind::Rename || r.name == name)).cloned();
        if let Some(r) = same {
            return Ok(json!({"ok": true, "pending": true, "request": r.id, "expires": r.expires}));
        }
        let mut r = self.new_request(gid, kind, &dev_s, &shown, old);
        r.member_since = dev.filter(|_| kind == ReqKind::Remove).and_then(|d| head.member(&d)).map(|m| m.added_at);
        {
            let mut reqs = self.groups.requests.lock().unwrap();
            reqs.push(r.clone());
            self.save_requests(&reqs);
        }
        self.record_activity(gid, &format!("{}_requested", kind.prefix()), self.request_data(&r));
        self.send_ask(gid, &r, targets);
        Ok(json!({"ok": true, "pending": true, "request": r.id, "expires": r.expires}))
    }

    /// The host side of a join by code or of a Nearby add: a new request (sent to every member that can answer), or the state of the
    /// one asked about. Gives the answer the joiner is polled with: `wait`, `rejected`, `expired`, or (approved) the rosters and the key.
    /// A Nearby add that no other member could answer (the inviting member is alone) goes straight in.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn request_for_join(self: &Arc<Self>, gid: GroupId, dev: PublicKey, rid: [u8; 64], vouch: [u8; 64], name: &str, kind: ReqKind, range: JoinRange) -> Result<Vec<u8>> {
        let me = self.device.public();
        self.expire_requests();
        let head = {
            let s = self.groups.saved.lock().unwrap();
            s.get(&gid).ok_or_else(|| anyhow!("no such group"))?.chain.head().clone()
        };
        if head.member(&dev).is_some() {
            #[cfg(feature = "test-hooks")]
            if let Ok(d) = std::fs::read_to_string(self.dir.join("group-remove-during-ask")) {
                // Test hook: the device is removed between the look above and the answer.
                let _ = remove_now(self, &json!({"group": hex(&gid), "dev": d.trim()}), None);
            }
            // In already: the group as it is now. The caller checked the device's own signature, so this is the member asking; nothing
            // changes. Looked at again under the lock the answer is made under: a device removed meanwhile is not added back, it asks
            // like any other.
            let by = self.groups.requests.lock().unwrap().iter().rfind(|r| r.host == me.to_string() && r.dev == dev.to_string() && r.group == hex(&gid) && r.state == ReqState::Approved).and_then(|r| r.by_name.clone());
            if let Some(reply) = self.group_for_member(gid, &dev, by, range)? {
                return Ok(reply);
            }
        }
        if head.member(&me).is_none() {
            bail!("this device is not in that group");
        }
        let dev_s = dev.to_string();
        // Its own open request to join (never another kind about it, such as a removal asked before it left).
        let found = self.groups.requests.lock().unwrap().iter().find(|r| r.host == me.to_string() && r.dev == dev_s && r.group == hex(&gid) && r.state == ReqState::Pending && matches!(r.kind, ReqKind::Join | ReqKind::Add)).cloned();
        let reply = |r: &Request| json!({"wait": true, "request": r.id, "group": hex(&gid), "group_name": head.name, "expires": r.expires});
        if let Some(r) = found {
            return Ok(serde_json::to_vec(&reply(&r))?);
        }
        let targets = if kind == ReqKind::Join { self.others(gid, &[me, dev]) } else { self.approvers(gid, me, None) };
        if kind != ReqKind::Join && targets.is_empty() {
            return self.admit(gid, dev, rid, vouch, name, None, None, None, range).map(|r| r.0);
        }
        let mut r = self.new_request(gid, kind, &dev_s, name, "");
        r.roster = range.anchor;
        r.pages = range.paged;
        r.rid = hex(&rid);
        r.vouch = hex(&vouch);
        {
            // An Off switch or roster change after the proof must win before the request is queued.
            let saved = (kind == ReqKind::Join).then(|| self.groups.saved.lock().unwrap());
            if saved.as_ref().is_some_and(|s| s.sharing_off() || !s.get(&gid).is_some_and(|g| g.chain.head().is_admin(&me))) {
                bail!("that code is not being shown any more");
            }
            let mut reqs = self.groups.requests.lock().unwrap();
            reqs.push(r.clone());
            drop(saved);
            self.save_requests(&reqs);
        }
        self.record_activity(gid, &format!("{}_requested", kind.prefix()), self.request_data(&r));
        self.note(format!("{name} asks to join a group"));
        self.send_ask(gid, &r, targets);
        Ok(serde_json::to_vec(&reply(&r))?)
    }

    /// A device that asked to join polls with its request id (signed by it; the caller checked). Only reads: `wait`, `rejected`, `expired`,
    /// or, for an approved request, the group as it is now. The group is given only to the device the request was made for, and only
    /// while the membership the approval made stands (the same `added_at` and identity) and the admission is not spent: a device that was
    /// removed or left after it is told `expired`, and joining again needs a new request and a new approval.
    pub(super) fn join_poll(self: &Arc<Self>, id: &str, dev: PublicKey, consent: Option<&str>, anchor: Option<Anchor>, paged: bool) -> Result<Vec<u8>> {
        let me = self.device.public().to_string();
        self.expire_requests();
        let dev_s = dev.to_string();
        if let Some(c) = consent {
            self.take_consent(id, dev, c);
        }
        let expired = || Ok(br#"{"expired":true}"#.to_vec());
        let my_name = self.saved.lock().unwrap().name.clone();
        let found = self.groups.requests.lock().unwrap().iter().find(|r| r.id == id && r.dev == dev_s && r.host == me && matches!(r.kind, ReqKind::Join | ReqKind::Add)).cloned();
        let Some(mut r) = found else { return expired() };
        let Ok(gid) = unhex::<16>(&r.group) else { return expired() };
        // A yes an older Cache carried out (before admissions were marked) has no mark: the membership it made stands for it, when the
        // device is in the group with the identity it asked with (it is given only what a member is given).
        if r.state == ReqState::Approved && r.admitted.is_none() && !r.spent && r.held.is_none() {
            let since = self.groups.saved.lock().unwrap().get(&gid).and_then(|g| g.chain.head().member(&dev).filter(|m| hex(&m.rid) == r.rid).map(|m| m.added_at));
            if let Some(since) = since {
                let mut reqs = self.groups.requests.lock().unwrap();
                if let Some(x) = reqs.iter_mut().find(|x| x.id == r.id && x.admitted.is_none()) {
                    x.admitted = Some(since);
                }
                self.save_requests(&reqs);
                r.admitted = Some(since);
            }
        }
        let s = self.groups.saved.lock().unwrap();
        let Some(g) = s.get(&gid) else { return expired() };
        let head = g.chain.head();
        match r.state {
            ReqState::Pending => Ok(serde_json::to_vec(&json!({"wait": true, "request": r.id, "group": r.group, "group_name": head.name, "expires": r.expires}))?),
            ReqState::Rejected => Ok(serde_json::to_vec(&json!({"rejected": true, "by": r.by_name}))?),
            ReqState::Expired => expired(),
            // Approved a moment ago and still being carried out (or the change could not be made): nothing to give yet.
            ReqState::Approved if r.admitted.is_none() && !r.spent => Ok(serde_json::to_vec(&json!({"wait": true, "request": r.id, "group": r.group, "group_name": head.name, "expires": r.expires}))?),
            ReqState::Approved => {
                let holds = !r.spent && r.admitted.is_some_and(|since| head.member(&dev).is_some_and(|m| m.added_at == since && hex(&m.rid) == r.rid));
                if !holds {
                    return expired();
                }
                let key = g.keys.for_chain(head.epoch, &g.chain).ok_or_else(|| anyhow!("the group has no key"))?;
                let roster = if anchor.is_none() && r.roster.is_none() {
                    Some(legacy_join_anchor(g, &dev))
                } else {
                    join_anchor(g, anchor)?.or(r.roster)
                };
                join_pages::reply(g, &dev, JoinRange { anchor: roster, paged }, key, r.by_name.clone(), names_to_give(g, &self.device.public(), &my_name), None)
            }
        }
    }

    /// A waiting device's consent to joining with request `id` (signed by it, checked here against the request's group): kept with the
    /// request, and a yes held for it ([`Request::held`]) is carried out now.
    fn take_consent(self: &Arc<Self>, id: &str, dev: PublicKey, c: &str) {
        let me = self.device.public().to_string();
        let _admission = self.groups.held_admission.lock().unwrap();
        let held = {
            let mut reqs = self.groups.requests.lock().unwrap();
            let Some(r) = reqs.iter_mut().find(|r| r.id == id && r.dev == dev.to_string() && r.host == me && r.kind == ReqKind::Join) else { return };
            let waiting = r.state == ReqState::Approved && r.held.is_some() && r.admitted.is_none() && !r.spent;
            if !waiting && (r.state != ReqState::Pending || r.consent.is_some() || r.spent) {
                return;
            }
            let (Ok(gid), Ok(sig)) = (unhex::<16>(&r.group), unhex::<64>(c)) else { return };
            let consent = JoinConsent { group: gid, dev, req: id.to_string(), sig };
            if !consent.verify() {
                return;
            }
            let new_consent = r.consent.is_none();
            if new_consent {
                r.consent = Some(hex(&sig));
            }
            let held = r.held.clone().filter(|_| waiting).map(|a| (gid, a, consent, r.clone()));
            if new_consent {
                self.save_requests(&reqs);
            }
            held
        };
        let Some((gid, a, consent, r)) = held else { return };
        let done = match (unhex::<64>(&r.rid), unhex::<64>(&r.vouch)) {
            (Ok(rid), Ok(vouch)) => self.admit(gid, dev, rid, vouch, &r.name, None, Some(&a), Some(&consent), JoinRange { anchor: r.roster, paged: r.pages }).map(|(_, since)| since),
            _ => Err(anyhow!("the request does not say who the device is")),
        };
        let mut reqs = self.groups.requests.lock().unwrap();
        if let Some(x) = reqs.iter_mut().find(|x| x.id == id) {
            match &done {
                Ok(since) => {
                    x.admitted = Some(*since);
                    x.held = None;
                }
                Err(_) => {
                    (x.state, x.by, x.by_name, x.decided, x.held) = (ReqState::Pending, None, None, None, None);
                }
            }
        }
        self.save_requests(&reqs);
        drop(reqs);
        if let Err(e) = done {
            let mut data = self.request_data(&r);
            data["error"] = json!(format!("{e:#}"));
            self.record_activity(gid, "join_failed", data);
            self.note(format!("Could not carry out the approved change (join): {e:#}"));
        }
    }

    /// Devices that went from a group (left or removed): every admission made for them there is spent, so an old approval never brings
    /// them back.
    pub(super) fn spend_admissions(&self, gid: &GroupId, devs: &[PublicKey]) {
        if devs.is_empty() {
            return;
        }
        let g = hex(gid);
        let ds: Vec<String> = devs.iter().map(|d| d.to_string()).collect();
        let mut reqs = self.groups.requests.lock().unwrap();
        let mut changed = false;
        for r in reqs.iter_mut().filter(|r| r.group == g && ds.contains(&r.dev) && matches!(r.kind, ReqKind::Join | ReqKind::Add) && !r.spent) {
            r.spent = true;
            changed = true;
        }
        if changed {
            self.save_requests(&reqs);
        }
    }

    /// A group is gone from this device (left, removed): the requests it held for it go too.
    pub(super) fn drop_requests(&self, gid: &GroupId) {
        let g = hex(gid);
        let mut reqs = self.groups.requests.lock().unwrap();
        let before = reqs.len();
        reqs.retain(|r| r.group != g);
        if reqs.len() != before {
            self.save_requests(&reqs);
        }
    }

    /// The device that asked withdraws its request (signed by it; see `join_serve`). An open request is closed (`{"withdrawn": true}`),
    /// and the members are told so their cards go. A request answered already is answered as a poll would be: a yes gives the device the
    /// group (which it then leaves), a no or a time-out says so.
    pub(super) fn withdraw_request(self: &Arc<Self>, id: &str, dev: PublicKey, paged: bool) -> Result<Vec<u8>> {
        let me = self.device.public();
        self.expire_requests();
        let dev_s = dev.to_string();
        let closed = {
            let _admission = self.groups.held_admission.lock().unwrap();
            let mut reqs = self.groups.requests.lock().unwrap();
            let Some(r) = reqs.iter_mut().find(|r| r.id == id && r.dev == dev_s && r.host == me.to_string() && matches!(r.kind, ReqKind::Join | ReqKind::Add)) else {
                return Ok(br#"{"expired":true}"#.to_vec());
            };
            let held = r.state == ReqState::Approved && r.held.is_some() && r.admitted.is_none();
            if r.state != ReqState::Pending && !held {
                None
            } else {
                r.held = None;
                r.spent = true;
                r.state = ReqState::Expired;
                r.decided = Some(self.code_now());
                let r = r.clone();
                self.save_requests(&reqs);
                Some(r)
            }
        };
        let Some(r) = closed else { return self.join_poll(id, dev, None, None, paged) };
        let Ok(gid) = unhex::<16>(&r.group) else { return Ok(br#"{"withdrawn":true}"#.to_vec()) };
        self.record_activity(gid, &format!("{}_withdrawn", r.kind.prefix()), self.request_data(&r));
        let info = json!({"req": r.id, "kind": r.kind.prefix(), "approve": false, "withdrawn": true, "by": "", "dev": r.dev, "name": r.name, "old": r.old, "host": r.host, "group_name": self.groups.saved.lock().unwrap().get(&gid).map(|g| g.chain.head().name.clone())});
        let targets = self.others(gid, &[me]);
        self.owe_notices(targets.into_iter().map(|t| NewNotice { kind: NoticeKind::JoinDecided, group: gid, targets: vec![t], delay_ms: 0, note: None, joined: None, info: Some(info.clone()) }).collect());
        Ok(br#"{"withdrawn":true}"#.to_vec())
    }

    /// The host decides a request, once: the first answer it gets counts (`Ok(false)`: it was decided already). An approval does the
    /// change (adds the device, removes it, renames the group); either way the other members are told who answered. An answer from a
    /// member that may not answer (the starter of a change, or the device a removal is about) is refused.
    pub(super) fn decide_request(self: &Arc<Self>, gid: GroupId, id: &str, approve: bool, by: PublicKey, approval: Option<Approval>) -> Result<bool> {
        let me = self.device.public();
        self.expire_requests();
        let r = {
            let mut reqs = self.groups.requests.lock().unwrap();
            let r = reqs.iter_mut().find(|r| r.id == id).ok_or_else(|| anyhow!("that request is not there any more"))?;
            if r.host != me.to_string() {
                bail!("this device does not hold that request");
            }
            // The answer is for the group the request is in: a member of another group cannot answer it by naming its own group.
            if r.group != hex(&gid) {
                bail!("that request is not in that group");
            }
            if !r.kind.may_answer(&r.host, &r.dev, &by.to_string()) {
                bail!("the member that asked for a change does not answer it, and neither does the device it is about");
            }
            if r.state != ReqState::Pending {
                return Ok(false);
            }
            // The device left or was removed after the request was made: the request no longer stands (joining again needs a new one).
            if r.spent && matches!(r.kind, ReqKind::Join | ReqKind::Add) {
                r.state = ReqState::Expired;
                r.decided = Some(self.code_now());
                self.save_requests(&reqs);
                bail!("that request no longer stands: the device left or was removed after it asked");
            }
            // A yes carries the member's signed approval, which goes with the change so every member can check it. A yes without one (an
            // older Cache) cannot be used: the request stays open for another member.
            if approve && !approval.as_ref().is_some_and(|a| approval_fits(gid, r, by, a)) {
                bail!("an approval from an older Cache cannot be used; update Cache on that device, or another member can answer");
            }
            r.state = if approve { ReqState::Approved } else { ReqState::Rejected };
            if approve && r.kind == ReqKind::Join && by == me && r.consent.is_none() {
                // A polling applicant must see the signed vote as soon as it sees Approved.
                r.held = approval.clone();
            }
            r.by = Some(by.to_string());
            r.by_name = self.shown_name(&by.to_string());
            r.decided = Some(self.code_now());
            let r = r.clone();
            self.save_requests(&reqs);
            r
        };
        let dev: Option<PublicKey> = r.dev.parse().ok();
        let mut data = self.request_data(&r);
        data["by"] = json!(by.to_string());
        data["by_name"] = json!(r.by_name);
        data["self"] = json!(by == me);
        self.record_activity(gid, &format!("{}_{}", r.kind.prefix(), if approve { "approved" } else { "rejected" }), data);
        if approve {
            let done: Result<()> = match (r.kind, dev) {
                // This device's own yes to a code request is good only with the device's consent to it: until that comes (with its next
                // poll) the yes is held, and carried out then ([`Self::take_consent`]).
                (ReqKind::Join, Some(_)) if r.held.is_some() => Ok(()),
                (ReqKind::Join | ReqKind::Add, Some(dev)) => match (unhex::<64>(&r.rid), unhex::<64>(&r.vouch)) {
                    (Ok(rid), Ok(vouch)) => {
                        let consent = r.consent.as_deref().and_then(|c| unhex::<64>(c).ok()).map(|sig| JoinConsent { group: gid, dev, req: r.id.clone(), sig });
                        self.admit(gid, dev, rid, vouch, &r.name, None, approval.as_ref(), consent.as_ref(), JoinRange { anchor: r.roster, paged: r.pages }).map(|(_, since)| {
                        // The admission is bound to the membership just made: the device is given the group only while it stands.
                        #[cfg(feature = "test-hooks")]
                        if self.dir.join("group-no-admission-mark").exists() {
                            // Test hook: carried out as an older Cache did, without marking the admission.
                            return;
                        }
                        let mut reqs = self.groups.requests.lock().unwrap();
                        if let Some(x) = reqs.iter_mut().find(|x| x.id == r.id) {
                            x.admitted = Some(since);
                        }
                        self.save_requests(&reqs);
                    })
                    }
                    _ => Err(anyhow!("the request does not say who the device is")),
                },
                (ReqKind::Remove, Some(dev)) => {
                    // Only the membership the removal was asked about: one that left and came back since is not removed by it.
                    let now_since = self.groups.saved.lock().unwrap().get(&gid).and_then(|g| g.chain.head().member(&dev).map(|m| m.added_at));
                    if r.member_since.is_none() || now_since != r.member_since {
                        Err(anyhow!("that member left and came back since the removal was asked; ask again"))
                    } else {
                        remove_now(self, &json!({"group": r.group, "dev": dev.to_string()}), approval.as_ref()).map(|_| ())
                    }
                }
                (ReqKind::Rename, _) => rename_now(self, &json!({"group": r.group, "name": r.name}), approval.as_ref()).map(|_| ()),
                _ => Err(anyhow!("not a change that can be made")),
            };
            if let Err(e) = done {
                // The decision stands only with its change: the request is open again (another answer, or this one again, can make it),
                // nobody is told it was approved, and the log says the change was not made.
                {
                    let mut reqs = self.groups.requests.lock().unwrap();
                    if let Some(x) = reqs.iter_mut().find(|x| x.id == r.id && x.state == ReqState::Approved && x.admitted.is_none()) {
                        x.state = ReqState::Pending;
                        x.by = None;
                        x.by_name = None;
                        x.decided = None;
                    }
                    self.save_requests(&reqs);
                }
                let mut data = self.request_data(&r);
                data["by"] = json!(by.to_string());
                data["by_name"] = json!(r.by_name);
                data["self"] = json!(by == me);
                data["error"] = json!(format!("{e:#}"));
                self.record_activity(gid, &format!("{}_failed", r.kind.prefix()), data);
                self.note(format!("Could not carry out the approved change ({}): {e:#}", r.kind.prefix()));
                bail!("the change could not be made ({e:#}); the request is still open");
            }
        }
        let info = json!({"req": r.id, "kind": r.kind.prefix(), "approve": approve, "by": by.to_string(), "by_name": r.by_name, "dev": r.dev, "name": r.name, "old": r.old, "host": r.host, "group_name": self.groups.saved.lock().unwrap().get(&gid).map(|g| g.chain.head().name.clone())});
        // The device a removal is about is not told of the request, and a joiner learns by polling; everyone else hears who answered.
        let mut skip = vec![me];
        skip.extend(dev);
        let targets = self.others(gid, &skip);
        self.owe_notices(targets.into_iter().map(|t| NewNotice { kind: NoticeKind::JoinDecided, group: gid, targets: vec![t], delay_ms: 0, note: None, joined: None, info: Some(info.clone()) }).collect());
        Ok(true)
    }

    /// A message of the request path from a member (`ask`, `answer`, `decided`).
    pub(super) fn req_serve(self: &Arc<Self>, asker: PublicKey, body: &[u8]) -> Result<Vec<u8>> {
        let v: Value = serde_json::from_slice(body).map_err(|_| anyhow!("not a request message"))?;
        let gid = unhex::<16>(v.get("group").and_then(|g| g.as_str()).unwrap_or(""))?;
        let id = v.get("req").and_then(|g| g.as_str()).ok_or_else(|| anyhow!("no request"))?.to_string();
        let me = self.device.public();
        let group_name = {
            let s = self.groups.saved.lock().unwrap();
            let g = s.get(&gid).ok_or_else(|| anyhow!("no such group"))?;
            if g.chain.head().member(&asker).is_none() {
                bail!("not a member of that group");
            }
            g.chain.head().name.clone()
        };
        let text = |k: &str| v.get(k).and_then(|x| x.as_str()).unwrap_or("").to_string();
        let op = v.get("op").and_then(|o| o.as_str()).unwrap_or("");
        // An answer names no kind (the request held here has it); a question or a decision of a kind this Cache does not know is refused.
        let kind = match ReqKind::from_text(&text("kind")) {
            Some(k) => k,
            None if op == "answer" => ReqKind::Join,
            None => bail!("Update Cache to review this request"),
        };
        match op {
            "ask" => {
                let dev_ok = kind == ReqKind::Rename || text("dev").parse::<PublicKey>().is_ok();
                if text("host") != asker.to_string() || !dev_ok || text("name").len() > NAME_MAX {
                    bail!("not a request");
                }
                // A removal is not shown to the device it is about, even if it were sent there by mistake.
                if kind == ReqKind::Remove && text("dev") == me.to_string() {
                    return Ok(b"ok".to_vec());
                }
                let fresh = {
                    let mut reqs = self.groups.requests.lock().unwrap();
                    if reqs.iter().any(|r| r.id == id) {
                        None
                    } else {
                        let created = v.get("created").and_then(|x| x.as_u64()).unwrap_or_else(|| self.code_now());
                        let expires = v.get("expires").and_then(|x| x.as_u64()).unwrap_or(created + kind.window()).min(self.code_now() + kind.window());
                        let state = if self.code_now() >= expires { ReqState::Expired } else { ReqState::Pending };
                        let r = Request { id: id.clone(), kind, old: text("old"), host_name: text("host_name"), group: hex(&gid), host: asker.to_string(), dev: text("dev"), rid: String::new(), vouch: String::new(), name: text("name"), created, expires, state, by: None, by_name: None, decided: (state == ReqState::Expired).then_some(expires), answered: None, admitted: None, spent: false, consent: None, held: None, roster: None, pages: false, member_since: v.get("since").and_then(|x| x.as_u64()).filter(|_| kind == ReqKind::Remove) };
                        reqs.push(r.clone());
                        self.save_requests(&reqs);
                        (state == ReqState::Pending).then_some(r)
                    }
                };
                if let Some(r) = fresh {
                    self.record_activity(gid, &format!("{}_requested", kind.prefix()), self.request_data(&r));
                    self.note(format!("A request in {group_name}: {} ({})", r.name, kind.prefix()));
                }
                Ok(b"ok".to_vec())
            }
            "answer" => {
                let approve = v.get("approve").and_then(|x| x.as_bool()).unwrap_or(false);
                let approval = v.get("approval").and_then(|a| serde_json::from_value::<Approval>(a.clone()).ok());
                if let Err(e) = self.decide_request(gid, &id, approve, asker, approval) {
                    // Not held here any more, or not allowed to answer: nothing to do, and nothing to try again.
                    self.note(format!("A request answer could not be used: {e:#}"));
                }
                Ok(b"ok".to_vec())
            }
            "decided" => {
                let approve = v.get("approve").and_then(|x| x.as_bool()).unwrap_or(false);
                // The device withdrew its request (it no longer wants to join): the card goes, and the log says so.
                let withdrawn = v.get("withdrawn").and_then(|x| x.as_bool()).unwrap_or(false);
                let by = text("by");
                let changed = {
                    let mut reqs = self.groups.requests.lock().unwrap();
                    match reqs.iter_mut().find(|r| r.id == id) {
                        Some(r) => {
                            if r.host != asker.to_string() || r.group != hex(&gid) {
                                bail!("not the device that holds that request");
                            }
                            if r.spent || r.state == ReqState::Rejected || (r.state == ReqState::Approved && !withdrawn) {
                                None
                            } else {
                                if withdrawn {
                                    r.spent = true;
                                }
                                r.state = if withdrawn { ReqState::Expired } else if approve { ReqState::Approved } else { ReqState::Rejected };
                                r.by = Some(by.clone());
                                r.by_name = self.shown_name(&by).or_else(|| v.get("by_name").and_then(|x| x.as_str()).map(String::from));
                                r.decided = Some(self.code_now());
                                Some(r.clone())
                            }
                        }
                        None if withdrawn => None,
                        None => {
                            // The question never arrived here: the answer still tells who answered.
                            let now = self.code_now();
                            let r = Request { id: id.clone(), kind, old: text("old"), host_name: text("host_name"), group: hex(&gid), host: asker.to_string(), dev: text("dev"), rid: String::new(), vouch: String::new(), name: text("name"), created: now, expires: now, state: if approve { ReqState::Approved } else { ReqState::Rejected }, by: Some(by.clone()), by_name: self.shown_name(&by).or_else(|| v.get("by_name").and_then(|x| x.as_str()).map(String::from)), decided: Some(now), answered: None, admitted: None, spent: false, consent: None, held: None, roster: None, pages: false, member_since: None };
                            reqs.push(r.clone());
                            Some(r)
                        }
                    }
                };
                if let Some(r) = changed {
                    self.save_requests(&self.groups.requests.lock().unwrap());
                    if withdrawn {
                        self.record_activity(gid, &format!("{}_withdrawn", kind.prefix()), self.request_data(&r));
                        return Ok(b"ok".to_vec());
                    }
                    let mut data = self.request_data(&r);
                    data["by"] = json!(by);
                    data["by_name"] = json!(r.by_name);
                    data["self"] = json!(by == me.to_string());
                    self.record_activity(gid, &format!("{}_{}", kind.prefix(), if approve { "approved" } else { "rejected" }), data);
                }
                Ok(b"ok".to_vec())
            }
            _ => bail!("unknown request message"),
        }
    }

    /// Builds and sends a join notice. Not needed any more when the group is gone, the target is not a member, or (for a question or an
    /// answer) the request was decided or ran out.
    pub(super) async fn send_join_notice(self: &Arc<Self>, n: &notices::Notice) -> NoticeOutcome {
        let Some(target) = n.targets.first() else { return NoticeOutcome::NotNeeded };
        let Some(info) = n.info.clone() else { return NoticeOutcome::NotNeeded };
        let listed = self.groups.saved.lock().unwrap().get(&n.group).is_some_and(|g| g.chain.head().member(&target.dev).is_some());
        if !listed {
            return NoticeOutcome::NotNeeded;
        }
        let id = info.get("req").and_then(|v| v.as_str()).unwrap_or("").to_string();
        self.expire_requests();
        if n.kind != NoticeKind::JoinDecided {
            let pending = self.groups.requests.lock().unwrap().iter().any(|r| r.id == id && r.state == ReqState::Pending);
            if !pending {
                return NoticeOutcome::NotNeeded;
            }
        }
        let op = match n.kind {
            NoticeKind::JoinAsk => "ask",
            NoticeKind::JoinAnswer => "answer",
            _ => "decided",
        };
        let mut body = info;
        if let Some(o) = body.as_object_mut() {
            o.insert("op".into(), json!(op));
            o.insert("group".into(), json!(hex(&n.group)));
        }
        let Ok(bytes) = serde_json::to_vec(&body) else { return NoticeOutcome::NotNeeded };
        let d = target.dev.to_string();
        let linked = self.saved.lock().unwrap().peers.iter().any(|p| p.id == d);
        match self.net.group_request(&d, linked, PATH_GROUP_REQ, bytes).await {
            Ok(_) => NoticeOutcome::Taken,
            Err(e) => {
                self.groups.notices_err.lock().unwrap().insert(n.id, format!("{e:#}"));
                NoticeOutcome::Failed
            }
        }
    }

    /// The device that asked to join, after the host said "wait": polls the host with the request id until it is answered.
    pub(super) fn start_joining(self: &Arc<Self>, dest: String, id: String, group_name: String, expires: u64, anchor: Option<super::Anchor>) {
        let asked = now_ms();
        self.groups.joining.lock().unwrap().push(Joining { id: id.clone(), dest: dest.clone(), asked, group_name, expires, state: "waiting", group: None, by_name: None, asks_in: None, anchor });
        self.groups.bump();
        self.save_local();
        self.spawn_join_poll(dest, id, expires, asked);
    }

    /// At start: a device that was still waiting for a yes when it was closed goes on asking (a request lasts up to a day).
    pub(crate) fn resume_joining(self: &Arc<Self>) {
        let waiting: Vec<(String, String, u64, u64)> = self.groups.joining.lock().unwrap().iter().filter(|j| j.state == "waiting" || j.state == "cancelling").map(|j| (j.dest.clone(), j.id.clone(), j.expires, j.asked)).collect();
        for (dest, id, expires, asked) in waiting {
            self.spawn_join_poll(dest, id, expires, asked);
        }
    }

    /// A group was taken in by this device: the requests it made for it are settled (`joined`): the one it was polled for (`request`),
    /// and any other whose group id is known to be this one. Never by the group's name: two groups can have the same name.
    pub(super) fn settle_joining(&self, gid: &GroupId, request: Option<&str>) {
        let hexed = hex(gid);
        {
            let mut j = self.groups.joining.lock().unwrap();
            for x in j.iter_mut().filter(|x| x.state == "waiting" && (x.group.as_deref() == Some(hexed.as_str()) || Some(x.id.as_str()) == request)) {
                x.state = "joined";
                x.group = Some(hexed.clone());
            }
        }
        self.groups.bump();
        self.save_local();
    }

    /// A group is gone from this device (left, removed, or dropped): no request for it is kept, and none waits for it any more.
    pub(super) fn clear_joining(&self, gid: &GroupId) {
        let hexed = hex(gid);
        self.groups.joining.lock().unwrap().retain(|x| x.group.as_deref() != Some(hexed.as_str()));
        self.groups.bump();
        self.save_local();
    }

    /// Writes `group-local.json`: what this device keeps of its own side (see [`Local`]).
    pub(super) fn save_local(&self) {
        let now = now_ms();
        let local = Local {
            joining: self.groups.joining.lock().unwrap().iter().filter(|j| j.state == "waiting" || j.state == "cancelling" || now < j.asked.saturating_add(JOINING_KEEP_MS)).map(|j| SavedJoining { id: j.id.clone(), dest: j.dest.clone(), group_name: j.group_name.clone(), expires: j.expires, state: j.state.to_string(), group: j.group.clone(), by_name: j.by_name.clone(), asked: j.asked, anchor: j.anchor.map(|a| a.text()) }).collect(),
            gone: self.groups.gone.lock().unwrap().iter().map(|(g, name, t, by)| SavedGone { group: hex(g), name: name.clone(), t: *t, by: by.clone(), by_name: self.shown_name(by) }).collect(),
            removed: self.groups.removed_log.lock().unwrap().clone(),
        };
        let file = &self.groups.local_file;
        let tmp = file.with_extension("tmp");
        let ok = serde_json::to_vec(&local).ok().is_some_and(|b| std::fs::write(&tmp, b).is_ok() && std::fs::rename(&tmp, file).is_ok());
        if !ok {
            self.note("Could not save what this device keeps of its groups");
        }
    }

    fn spawn_join_poll(self: &Arc<Self>, dest: String, id: String, expires: u64, asked: u64) {
        let inner = self.clone();
        self.runtime.spawn(async move {
            // The key is only used to build the proof, which a poll does not need: the request id is what the host checks.
            let key = [0u8; 32];
            let set = |state: &'static str, group: Option<String>, by: Option<String>| {
                let mut j = inner.groups.joining.lock().unwrap();
                if let Some(x) = j.iter_mut().find(|x| x.id == id && x.state == "waiting") {
                    x.state = state;
                    x.group = group;
                    x.by_name = by;
                }
                drop(j);
                inner.groups.bump();
                inner.save_local();
            };
            // The request is still followed: waiting for an answer, or being withdrawn (`Some(true)`); none: finished.
            let following = || inner.groups.joining.lock().unwrap().iter().find(|x| x.id == id).and_then(|x| match x.state {
                "waiting" => Some(false),
                "cancelling" => Some(true),
                _ => None,
            });
            // What the invite said of the group ([`Joining::anchor`]).
            let anchor = || inner.groups.joining.lock().unwrap().iter().find(|x| x.id == id).and_then(|x| x.anchor);
            // A withdrawn request is done with: it is forgotten.
            let forget = || {
                inner.groups.joining.lock().unwrap().retain(|x| x.id != id);
                inner.groups.bump();
                inner.save_local();
            };
            loop {
                if inner.stop.load(Ordering::Relaxed) {
                    return;
                }
                // Settled another way (the group was taken in, or this device left it): no more asking.
                let Some(withdrawing) = following() else { return };
                if inner.code_now() >= expires + 60_000 {
                    if withdrawing {
                        forget();
                    } else {
                        set("expired", None, None);
                    }
                    return;
                }
                tokio::time::sleep(std::time::Duration::from_secs(POLL_SECS)).await;
                let withdrawing = following() == Some(true);
                let reply = match inner.join_request(&dest, key, None, false, Some(&id), withdrawing, anchor(), None).await {
                    Ok(reply) => reply,
                    Err(e) if !withdrawing && e.to_string() == STALE_INVITE => {
                        inner.note(format!("The group could not be taken in: {e:#}"));
                        set("expired", None, None);
                        return;
                    }
                    Err(_) => continue,
                };
                // Cancelled while the poll was out: the next round withdraws it.
                let Some(withdrawing_now) = following() else { return };
                if withdrawing_now && !withdrawing {
                    continue;
                }
                let v: Option<Value> = serde_json::from_slice(&reply).ok();
                let flag = |k: &str| v.as_ref().and_then(|v| v.get(k)).cloned();
                if flag("wait") == Some(json!(true)) {
                    // The group the request is for, once the host says it: the next poll carries this device's consent to it.
                    // Never a group other than the one the invite named.
                    if let Some(g) = flag("group").and_then(|g| g.as_str().and_then(|g| unhex::<16>(g).ok())) {
                        if let Some(x) = inner.groups.joining.lock().unwrap().iter_mut().find(|x| x.id == id && x.anchor.is_none_or(|a| a.group().is_none_or(|ag| ag == g))) {
                            x.asks_in = Some(g);
                        }
                    }
                    // (A host that does not know withdrawals reads one as a poll: the request runs out there by itself.)
                    continue;
                }
                if withdrawing {
                    // Withdrawn, or answered no, or run out: nothing more to do. A yes that came first: the device takes the group and
                    // leaves it at once, so it is not left listed in a group it does not hold. Only a group this admission brought: one this
                    // device already held (through another admission, another request) is kept as it is, never left.
                    if flag("withdrawn") != Some(json!(true)) && flag("rejected") != Some(json!(true)) && flag("expired") != Some(json!(true)) {
                        match inner.take_group_new(&reply, anchor().as_ref(), true) {
                            Ok((_, took)) if !took.new => {}
                            Ok((g, took)) => {
                                #[cfg(feature = "test-hooks")]
                                if let Some(ms) = std::fs::read_to_string(inner.dir.join("group-cancel-leave-delay")).ok().and_then(|m| m.trim().parse::<u64>().ok()) {
                                    // Test hook: the group was taken in for a cancelled request; it is left after this wait, and the hook
                                    // says it waits.
                                    let _ = std::fs::write(inner.dir.join("group-cancel-leave-waiting"), "");
                                    tokio::time::sleep(std::time::Duration::from_millis(ms)).await;
                                }
                                // Left only while this is still the last admission, checked with the leave: a yes to another request
                                // (or an invite, or a linked device) that came meanwhile keeps the group.
                                if let Err(e) = super::leave_unless_admitted(&inner, g, took.admission) {
                                    inner.note(format!("Could not leave the group after the request was cancelled: {e:#}"));
                                }
                            }
                            Err(e) => {
                                inner.note(format!("The group could not be taken in to leave it: {e:#}"));
                                continue;
                            }
                        }
                    }
                    forget();
                    return;
                }
                if flag("rejected") == Some(json!(true)) {
                    set("rejected", None, flag("by").and_then(|b| b.as_str().map(String::from)));
                    return;
                }
                if flag("expired") == Some(json!(true)) {
                    set("expired", None, None);
                    return;
                }
                match inner.take_joined(&reply, Some(asked), Some(&id), anchor().as_ref()) {
                    Ok(g) => {
                        set("joined", Some(hex(&g)), None);
                        return;
                    }
                    // The rosters no longer reach back to the roster the invite named: the request ends as one that ran out (the person asks
                    // for a fresh invite).
                    Err(e) if e.to_string() == super::STALE_INVITE => {
                        inner.note(format!("The group could not be taken in: {e:#}"));
                        set("expired", None, None);
                        return;
                    }
                    Err(e) => inner.note(format!("The group could not be taken in: {e:#}")),
                }
            }
        });
    }
}

/// `group_join_requests`: the requests this device holds: open ones, and decided ones for an hour (so the card shows who answered).
pub(super) fn requests(inner: &Arc<Inner>) -> Value {
    inner.expire_requests();
    let me = inner.device.public().to_string();
    let now = inner.code_now();
    let reqs = inner.groups.requests.lock().unwrap().clone();
    let s = inner.groups.saved.lock().unwrap();
    let rows: Vec<Value> = reqs
        .iter()
        .filter(|r| match r.state {
            ReqState::Pending => true,
            ReqState::Approved | ReqState::Rejected => r.decided.is_some_and(|d| now < d.saturating_add(DECIDED_KEEP_MS)),
            ReqState::Expired => false,
        })
        .filter_map(|r| {
            let gid = unhex::<16>(&r.group).ok()?;
            let g = s.get(&gid)?;
            // A removal is never shown to the device it is about.
            if r.kind == ReqKind::Remove && r.dev == me {
                return None;
            }
            let host_name = if r.host == me { None } else { inner.shown_name(&r.host).or_else(|| (!r.host_name.is_empty()).then(|| r.host_name.clone())) };
            Some(json!({
                "request": r.id, "group": r.group, "group_name": g.chain.head().name, "dev": r.dev, "name": r.name, "state": r.state.text(),
                "by": r.by, "by_name": r.by_name, "by_me": r.by.as_deref() == Some(me.as_str()), "host_is_me": r.host == me,
                "answered": r.answered, "created": r.created, "expires": r.expires, "decided": r.decided,
                "kind": r.kind.prefix(), "old": r.old, "host": r.host, "host_name": host_name,
            }))
        })
        .collect();
    json!({"requests": rows})
}

/// `group_join_answer{request, approve}`: this device's answer. The host decides at once; any other member sends it to the host.
pub(super) fn answer_request(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    let id = args.get("request").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("request is required"))?.to_string();
    let approve = args.get("approve").and_then(|v| v.as_bool()).ok_or_else(|| anyhow!("approve is required"))?;
    let me = inner.device.public();
    inner.expire_requests();
    let r = inner.groups.requests.lock().unwrap().iter().find(|r| r.id == id).cloned().ok_or_else(|| anyhow!("that request is not there any more"))?;
    if r.state != ReqState::Pending {
        return Ok(json!({"ok": true, "state": r.state.text(), "by_name": r.by_name}));
    }
    if !r.kind.may_answer(&r.host, &r.dev, &me.to_string()) {
        bail!("the member that asked for a change does not answer it, and neither does the device it is about");
    }
    if r.host == me.to_string() {
        let gid = unhex::<16>(&r.group)?;
        let approval = if approve { inner.sign_approval(gid, &r) } else { None };
        inner.decide_request(gid, &id, approve, me, approval)?;
        let now = inner.groups.requests.lock().unwrap().iter().find(|x| x.id == id).map(|x| (x.state.text(), x.by_name.clone()));
        let (state, by_name) = now.unwrap_or(("expired", None));
        return Ok(json!({"ok": true, "state": state, "by_name": by_name}));
    }
    let gid = unhex::<16>(&r.group)?;
    let host: PublicKey = r.host.parse().map_err(|_| anyhow!("not a device id"))?;
    let target = {
        let s = inner.groups.saved.lock().unwrap();
        let g = s.get(&gid).ok_or_else(|| anyhow!("no such group"))?;
        g.chain.head().member(&host).map(|m| NoticeTarget { dev: m.dev, rid: m.rid }).ok_or_else(|| anyhow!("the device that holds that request is not in the group any more"))?
    };
    // A yes goes with this device's signed approval, which the host keeps with the change for every member to check. Made before the
    // answer is noted: a removal whose member left and came back since has none (it is not that membership).
    let approval = match approve {
        true => Some(inner.sign_approval(gid, &r).ok_or_else(|| {
            let moot = r.kind == ReqKind::Remove && r.member_since.is_some() && inner.groups.saved.lock().unwrap().get(&gid).is_some();
            anyhow!(if moot { "that member left and came back since the removal was asked; ask again to remove them" } else { "no such group" })
        })?),
        false => None,
    };
    {
        let mut reqs = inner.groups.requests.lock().unwrap();
        if let Some(x) = reqs.iter_mut().find(|x| x.id == id) {
            x.answered = Some(approve);
        }
        inner.save_requests(&reqs);
    }
    let mut info = json!({"req": id, "approve": approve});
    if let Some(a) = approval {
        info["approval"] = json!(a);
    }
    inner.owe_notices(vec![NewNotice { kind: NoticeKind::JoinAnswer, group: gid, targets: vec![target], delay_ms: 0, note: None, joined: None, info: Some(info) }]);
    Ok(json!({"ok": true, "state": "sent"}))
}

/// `group_join_status{request}`: how the request this device made stands (`waiting`, `joined`, `rejected`, `expired`).
pub(super) fn join_status(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    let id = args.get("request").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("request is required"))?;
    let j = inner.groups.joining.lock().unwrap();
    let x = j.iter().find(|x| x.id == id).ok_or_else(|| anyhow!("no such request"))?;
    Ok(json!({"state": x.state, "group": x.group, "group_name": x.group_name, "by_name": x.by_name, "expires": x.expires}))
}

/// `group_activity{group?, since?}`: the activity log, newest first: of one group, or of every group (the lines after `since`, Unix ms).
pub(super) fn activity(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    inner.expire_requests();
    let only = match args.get("group").and_then(|v| v.as_str()) {
        Some(g) => Some(unhex::<16>(g).map_err(|_| anyhow!("that is not a group id"))?),
        None => None,
    };
    let since = args.get("since").and_then(|v| v.as_u64()).unwrap_or(0);
    let s = inner.groups.saved.lock().unwrap();
    let mut rows: Vec<(u64, u64, Value)> = Vec::new();
    for g in s.groups.iter().filter(|g| only.is_none_or(|o| o == g.id())) {
        for a in g.activity.iter().filter(|a| a.t > since) {
            rows.push((a.t, a.n, json!({"group": hex(&g.id()), "group_name": g.chain.head().name, "n": a.n, "t": a.t, "kind": a.kind, "data": a.data})));
        }
    }
    drop(s);
    // The groups this device was taken out of: the group and its log are gone, so these lines come from what was kept for them.
    for (gid, name, t, by) in inner.groups.gone.lock().unwrap().iter().filter(|(g, _, t, _)| *t > since && only.is_none_or(|o| o == *g)) {
        let by_name = inner.shown_name(by);
        rows.push((*t, *t, json!({"group": hex(gid), "group_name": name, "n": t, "t": t, "kind": "you_removed", "data": {"by": by, "by_name": by_name, "name": name}})));
    }
    rows.sort_by_key(|r| std::cmp::Reverse((r.0, r.1)));
    Ok(json!({"activity": rows.into_iter().map(|r| r.2).collect::<Vec<_>>()}))
}

/// `group_joining`: the requests this device made and has not finished with: waiting, or answered (a yes whose group is not taken in
/// yet, a no, a time-out), so the screen can show them again after a restart. A request that let this device in is listed as `joined`
/// with its group (while the group is held here, for a day, across a restart, until dismissed), so a screen that never saw it waiting
/// still learns it succeeded; any other request whose group is held here is not listed.
pub(super) fn joining(inner: &Arc<Inner>) -> Value {
    let s = inner.groups.saved.lock().unwrap();
    let rows: Vec<Value> = inner
        .groups
        .joining
        .lock()
        .unwrap()
        .iter()
        .filter(|j| j.state != "cancelling")
        .filter(|j| j.group.as_deref().and_then(|g| unhex::<16>(g).ok()).is_some_and(|g| s.get(&g).is_some()) == (j.state == "joined"))
        .map(|j| json!({"request": j.id, "group_name": j.group_name, "state": j.state, "group": j.group, "by_name": j.by_name, "expires": j.expires, "asked": j.asked}))
        .collect();
    json!({"joining": rows})
}

/// `group_join_dismiss{request}`: this device is done with a request it made: the "not accepted" or "nobody answered" card is closed, or
/// a request that still waits is cancelled: it is no longer listed, and is withdrawn at the host (in the background, until the request runs
/// out), so no member can still let the device in. A yes that came first is undone: the device takes the group and leaves it.
pub(super) fn join_dismiss(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    let id = args.get("request").and_then(|v| v.as_str()).ok_or_else(|| anyhow!("request is required"))?;
    {
        let mut j = inner.groups.joining.lock().unwrap();
        if let Some(x) = j.iter_mut().find(|j| j.id == id && j.state == "waiting") {
            x.state = "cancelling";
        } else {
            j.retain(|j| j.id != id);
        }
    }
    inner.groups.bump();
    inner.save_local();
    Ok(json!({"ok": true}))
}
