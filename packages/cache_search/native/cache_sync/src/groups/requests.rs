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
}

/// A device that asked to join and waits for the answer.
pub(super) struct Joining {
    pub id: String,
    pub group_name: String,
    pub expires: u64,
    pub state: &'static str,
    pub group: Option<String>,
    pub by_name: Option<String>,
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

    /// The members that are not `skip`, as targets for a notice.
    fn others(&self, gid: GroupId, skip: &[PublicKey]) -> Vec<NoticeTarget> {
        let s = self.groups.saved.lock().unwrap();
        s.get(&gid).map(|g| g.chain.head().members.iter().filter(|m| !skip.contains(&m.dev)).map(|m| NoticeTarget { dev: m.dev, rid: m.rid }).collect()).unwrap_or_default()
    }

    /// Requests past their hour become expired on this device (each records it in the log); decided ones older than a day are forgotten.
    pub(crate) fn expire_requests(&self) {
        let now = self.code_now();
        let mut done: Vec<Request> = Vec::new();
        {
            let mut reqs = self.groups.requests.lock().unwrap();
            let before = reqs.len();
            for r in reqs.iter_mut() {
                if r.state == ReqState::Pending && now >= r.expires {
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
                self.record_activity(gid, "join_expired", json!({"req": r.id, "dev": r.dev, "name": r.name}));
            }
        }
    }

    /// The host side of a join by code: a new request (sent to every other member), or the state of the one asked about. Gives the
    /// answer the joiner is polled with: `wait`, `rejected`, `expired`, or (approved) the rosters and the key.
    pub(super) fn request_for_join(self: &Arc<Self>, gid: GroupId, dev: PublicKey, rid: [u8; 64], vouch: [u8; 64], name: &str, poll: Option<&str>) -> Result<Vec<u8>> {
        let me = self.device.public();
        self.expire_requests();
        let head = {
            let s = self.groups.saved.lock().unwrap();
            s.get(&gid).ok_or_else(|| anyhow!("no such group"))?.chain.head().clone()
        };
        if head.member(&dev).is_some() {
            // In already (approved, or a retry): the same reply as ever.
            return self.admit(gid, dev, rid, vouch, name);
        }
        if head.member(&me).is_none() {
            bail!("this device is not in that group");
        }
        let now = self.code_now();
        let dev_s = dev.to_string();
        let found = {
            let reqs = self.groups.requests.lock().unwrap();
            reqs.iter().find(|r| r.host == me.to_string() && r.dev == dev_s && r.group == hex(&gid) && match poll {
                Some(id) => r.id == id,
                None => r.state == ReqState::Pending,
            }).cloned()
        };
        let reply = |r: &Request| json!({"wait": true, "request": r.id, "group_name": head.name, "expires": r.expires});
        match found {
            Some(r) => match r.state {
                ReqState::Pending => Ok(serde_json::to_vec(&reply(&r))?),
                ReqState::Approved => self.admit(gid, dev, rid, vouch, name),
                ReqState::Rejected => Ok(serde_json::to_vec(&json!({"rejected": true, "by": r.by_name}))?),
                ReqState::Expired => Ok(serde_json::to_vec(&json!({"expired": true}))?),
            },
            None if poll.is_some() => Ok(serde_json::to_vec(&json!({"expired": true}))?),
            None => {
                let id = hex(&rand::Rng::random::<[u8; 16]>(&mut rand::rng()));
                let r = Request {
                    id: id.clone(),
                    group: hex(&gid),
                    host: me.to_string(),
                    dev: dev_s.clone(),
                    rid: hex(&rid),
                    vouch: hex(&vouch),
                    name: name.to_string(),
                    created: now,
                    expires: now + REQUEST_WINDOW_MS,
                    state: ReqState::Pending,
                    by: None,
                    by_name: None,
                    decided: None,
                    answered: None,
                };
                {
                    let mut reqs = self.groups.requests.lock().unwrap();
                    reqs.push(r.clone());
                    self.save_requests(&reqs);
                }
                self.record_activity(gid, "join_requested", json!({"req": id, "dev": dev_s, "name": name}));
                self.note(format!("{name} asks to join a group"));
                let targets = self.others(gid, &[me, dev]);
                let info = json!({"req": id, "dev": dev_s, "name": name, "host": me.to_string(), "created": now, "expires": r.expires});
                self.owe_notices(targets.into_iter().map(|t| NewNotice { kind: NoticeKind::JoinAsk, group: gid, targets: vec![t], delay_ms: 0, note: None, joined: None, info: Some(info.clone()) }).collect());
                Ok(serde_json::to_vec(&reply(&r))?)
            }
        }
    }

    /// The host decides a request, once: the first answer it gets counts (`Ok(false)`: it was decided already). An approval adds the
    /// device to the roster as an equal member; either way the other members are told who answered.
    pub(super) fn decide_request(self: &Arc<Self>, id: &str, approve: bool, by: PublicKey) -> Result<bool> {
        let me = self.device.public();
        self.expire_requests();
        let r = {
            let mut reqs = self.groups.requests.lock().unwrap();
            let r = reqs.iter_mut().find(|r| r.id == id).ok_or_else(|| anyhow!("that request is not there any more"))?;
            if r.host != me.to_string() {
                bail!("this device does not hold that request");
            }
            if r.state != ReqState::Pending {
                return Ok(false);
            }
            r.state = if approve { ReqState::Approved } else { ReqState::Rejected };
            r.by = Some(by.to_string());
            r.by_name = self.shown_name(&by.to_string());
            r.decided = Some(self.code_now());
            let r = r.clone();
            self.save_requests(&reqs);
            r
        };
        let gid = unhex::<16>(&r.group)?;
        let dev: PublicKey = r.dev.parse().map_err(|_| anyhow!("not a device id"))?;
        self.record_activity(
            gid,
            if approve { "join_approved" } else { "join_rejected" },
            json!({"req": r.id, "dev": r.dev, "name": r.name, "by": by.to_string(), "by_name": r.by_name, "self": by == me}),
        );
        if approve {
            if let (Ok(rid), Ok(vouch)) = (unhex::<64>(&r.rid), unhex::<64>(&r.vouch)) {
                if let Err(e) = self.admit(gid, dev, rid, vouch, &r.name) {
                    self.note(format!("Could not add {} to the group: {e:#}", r.name));
                }
            }
        }
        let info = json!({"req": r.id, "approve": approve, "by": by.to_string(), "by_name": r.by_name, "dev": r.dev, "name": r.name, "host": r.host, "group_name": self.groups.saved.lock().unwrap().get(&gid).map(|g| g.chain.head().name.clone())});
        let targets = self.others(gid, &[me, dev]);
        self.owe_notices(targets.into_iter().map(|t| NewNotice { kind: NoticeKind::JoinDecided, group: gid, targets: vec![t], delay_ms: 0, note: None, joined: None, info: Some(info.clone()) }).collect());
        Ok(true)
    }

    /// A message of the join path from a member (`ask`, `answer`, `decided`).
    pub(super) fn req_serve(self: &Arc<Self>, asker: PublicKey, body: &[u8]) -> Result<Vec<u8>> {
        let v: Value = serde_json::from_slice(body).map_err(|_| anyhow!("not a join message"))?;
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
        match v.get("op").and_then(|o| o.as_str()).unwrap_or("") {
            "ask" => {
                if text("host") != asker.to_string() || text("dev").parse::<PublicKey>().is_err() || text("name").len() > NAME_MAX {
                    bail!("not a join request");
                }
                let fresh = {
                    let mut reqs = self.groups.requests.lock().unwrap();
                    if reqs.iter().any(|r| r.id == id) {
                        false
                    } else {
                        let created = v.get("created").and_then(|x| x.as_u64()).unwrap_or_else(|| self.code_now());
                        let expires = v.get("expires").and_then(|x| x.as_u64()).unwrap_or(created + REQUEST_WINDOW_MS).min(self.code_now() + REQUEST_WINDOW_MS);
                        let state = if self.code_now() >= expires { ReqState::Expired } else { ReqState::Pending };
                        reqs.push(Request { id: id.clone(), group: hex(&gid), host: asker.to_string(), dev: text("dev"), rid: String::new(), vouch: String::new(), name: text("name"), created, expires, state, by: None, by_name: None, decided: (state == ReqState::Expired).then_some(expires), answered: None });
                        self.save_requests(&reqs);
                        state == ReqState::Pending
                    }
                };
                if fresh {
                    self.record_activity(gid, "join_requested", json!({"req": id, "dev": text("dev"), "name": text("name")}));
                    self.note(format!("{} asks to join {group_name}", text("name")));
                }
                Ok(b"ok".to_vec())
            }
            "answer" => {
                let approve = v.get("approve").and_then(|x| x.as_bool()).unwrap_or(false);
                if let Err(e) = self.decide_request(&id, approve, asker) {
                    // Not held here any more: nothing to do, and nothing to try again.
                    self.note(format!("A join answer could not be used: {e:#}"));
                }
                let _ = me;
                Ok(b"ok".to_vec())
            }
            "decided" => {
                let approve = v.get("approve").and_then(|x| x.as_bool()).unwrap_or(false);
                let by = text("by");
                let changed = {
                    let mut reqs = self.groups.requests.lock().unwrap();
                    match reqs.iter_mut().find(|r| r.id == id) {
                        Some(r) => {
                            if r.host != asker.to_string() {
                                bail!("not the device that holds that request");
                            }
                            let was = r.state;
                            if was == ReqState::Approved || was == ReqState::Rejected {
                                false
                            } else {
                                r.state = if approve { ReqState::Approved } else { ReqState::Rejected };
                                r.by = Some(by.clone());
                                r.by_name = self.shown_name(&by).or_else(|| v.get("by_name").and_then(|x| x.as_str()).map(String::from));
                                r.decided = Some(self.code_now());
                                true
                            }
                        }
                        None => {
                            // The question never arrived here: the answer still tells who let the device in, or said no.
                            let now = self.code_now();
                            reqs.push(Request { id: id.clone(), group: hex(&gid), host: asker.to_string(), dev: text("dev"), rid: String::new(), vouch: String::new(), name: text("name"), created: now, expires: now, state: if approve { ReqState::Approved } else { ReqState::Rejected }, by: Some(by.clone()), by_name: self.shown_name(&by).or_else(|| v.get("by_name").and_then(|x| x.as_str()).map(String::from)), decided: Some(now), answered: None });
                            true
                        }
                    }
                };
                if changed {
                    let by_name = self.groups.requests.lock().unwrap().iter().find(|r| r.id == id).and_then(|r| r.by_name.clone());
                    self.save_requests(&self.groups.requests.lock().unwrap());
                    self.record_activity(gid, if approve { "join_approved" } else { "join_rejected" }, json!({"req": id, "dev": text("dev"), "name": text("name"), "by": by, "by_name": by_name, "self": by == me.to_string()}));
                }
                Ok(b"ok".to_vec())
            }
            _ => bail!("unknown join message"),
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
    pub(super) fn start_joining(self: &Arc<Self>, dest: String, id: String, group_name: String, expires: u64) {
        self.groups.joining.lock().unwrap().push(Joining { id: id.clone(), group_name, expires, state: "waiting", group: None, by_name: None });
        self.groups.bump();
        let inner = self.clone();
        self.runtime.spawn(async move {
            // The key is only used to build the proof, which a poll does not need: the request id is what the host checks.
            let key = [0u8; 32];
            let set = |state: &'static str, group: Option<String>, by: Option<String>| {
                let mut j = inner.groups.joining.lock().unwrap();
                if let Some(x) = j.iter_mut().find(|x| x.id == id) {
                    x.state = state;
                    x.group = group;
                    x.by_name = by;
                }
                inner.groups.bump();
            };
            loop {
                if inner.stop.load(Ordering::Relaxed) {
                    return;
                }
                if inner.code_now() >= expires + 60_000 {
                    set("expired", None, None);
                    return;
                }
                tokio::time::sleep(std::time::Duration::from_secs(POLL_SECS)).await;
                let Ok(reply) = inner.join_request(&dest, key, None, false, Some(&id)).await else { continue };
                let v: Option<Value> = serde_json::from_slice(&reply).ok();
                let flag = |k: &str| v.as_ref().and_then(|v| v.get(k)).cloned();
                if flag("wait") == Some(json!(true)) {
                    continue;
                }
                if flag("rejected") == Some(json!(true)) {
                    set("rejected", None, flag("by").and_then(|b| b.as_str().map(String::from)));
                    return;
                }
                if flag("expired") == Some(json!(true)) {
                    set("expired", None, None);
                    return;
                }
                match inner.take_group(&reply) {
                    Ok(g) => {
                        set("joined", Some(hex(&g)), None);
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
            Some(json!({
                "request": r.id, "group": r.group, "group_name": g.chain.head().name, "dev": r.dev, "name": r.name, "state": r.state.text(),
                "by": r.by, "by_name": r.by_name, "by_me": r.by.as_deref() == Some(me.as_str()), "host_is_me": r.host == me,
                "answered": r.answered, "created": r.created, "expires": r.expires, "decided": r.decided,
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
    if r.host == me.to_string() {
        inner.decide_request(&id, approve, me)?;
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
    {
        let mut reqs = inner.groups.requests.lock().unwrap();
        if let Some(x) = reqs.iter_mut().find(|x| x.id == id) {
            x.answered = Some(approve);
        }
        inner.save_requests(&reqs);
    }
    inner.owe_notices(vec![NewNotice { kind: NoticeKind::JoinAnswer, group: gid, targets: vec![target], delay_ms: 0, note: None, joined: None, info: Some(json!({"req": id, "approve": approve})) }]);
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
    let mut rows: Vec<(u64, Value)> = Vec::new();
    for g in s.groups.iter().filter(|g| only.is_none_or(|o| o == g.id())) {
        for a in g.activity.iter().filter(|a| a.t > since) {
            rows.push((a.t, json!({"group": hex(&g.id()), "group_name": g.chain.head().name, "n": a.n, "t": a.t, "kind": a.kind, "data": a.data})));
        }
    }
    rows.sort_by_key(|r| std::cmp::Reverse(r.0));
    Ok(json!({"activity": rows.into_iter().map(|r| r.1).collect::<Vec<_>>()}))
}
