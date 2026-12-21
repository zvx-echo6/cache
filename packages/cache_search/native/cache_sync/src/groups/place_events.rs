//! Location events in groups: "arrived in", "landed in" and stops ([`cache_groups::places`]).
//!
//! - `group_report_position` hands every fix to [`Inner::place_feed`], which feeds one detector per group, and only for a group this device
//!   is sharing its location with now (a group that is off or paused has no detector and no saved state: nothing is worked out for it).
//! - An event is kept by this device ([`EventLog`], `groups/<id>/place-events.json`), handed to the activity sinks
//!   ([`SyncEngine::add_activity_sink`]), and told to every other member on [`PATH_GROUP_PLACE`] (the same member-to-member requests the
//!   group notices use: encrypted to the member and signed by this device). What a member cannot be told now is kept in
//!   `group-place-outbox.json` and tried again with a growing wait for 24 hours.
//! - A member takes an event only from a device on the group's roster, as that device's own (the device is the sender's, whatever the
//!   event says), keeps it, and hands it to the sinks.
//! - `group_place_events{group?, since?, baseline?}` gives what the app (and the activity list) reads; `group_place_settings{group,
//!   arrival_notices?}` reads and sets this phone's "Arrival notifications" switch for a group (on by default).
//!
//! The detector's constants are all in [`cache_groups::places`].

use super::*;
use cache_groups::places::{self, ActivitySink, Ctx, EventLog, LocationEvent, Tracker};
use std::sync::atomic::AtomicU64;

/// The body of [`PATH_GROUP_PLACE`].
#[derive(Serialize, Deserialize)]
struct PlaceBody {
    group: String,
    event: LocationEvent,
}

/// An event owed to one member.
#[derive(Clone, Serialize, Deserialize, PartialEq)]
struct Owed {
    id: u64,
    /// Shared by successive pending updates of this member's stop. Purging the entry invalidates
    /// its outstanding receipts, even if the same member and group return before the answer.
    #[serde(skip)]
    receipt: Arc<()>,
    group: String,
    to: NoticeTarget,
    event: LocationEvent,
    /// Unix seconds.
    created: u64,
    next: u64,
    tries: u32,
    /// Made from fixes taken while Cache was closed: told only while the group is given sharing while Cache is closed. Always written;
    /// missing (queued by an older Cache, which did not say), it is taken as made while Cache was closed: never told more widely than
    /// that allows.
    #[serde(default = "made_closed")]
    background: bool,
}

fn made_closed() -> bool {
    true
}

#[derive(Default)]
pub(super) struct PlaceWatch {
    trackers: Mutex<HashMap<GroupId, Tracker>>,
    logs: Mutex<HashMap<GroupId, EventLog>>,
    outbox: Mutex<Vec<Owed>>,
    next_id: AtomicU64,
    /// Addresses of receipt tokens kept alive by the corresponding attempts.
    busy: Mutex<HashSet<usize>>,
    wake: tokio::sync::Notify,
    last_seq: AtomicU64,
    sinks: Mutex<Vec<Arc<dyn ActivitySink>>>,
    /// What each member was last told of each stop, as it was sent ([`Told`]).
    told: Mutex<Vec<Told>>,
}

/// A stop as a member was told it. The close of a stop after sharing stopped is said with this place (the member learns nothing new;
/// an older Cache, which shows the point it is given, keeps the pin it had), and is not sent to a member never told the stop.
#[derive(Clone, Serialize, Deserialize)]
struct Told {
    group: String,
    to: String,
    event: LocationEvent,
}

/// How many [`Told`] are kept (the newest).
const TOLD_KEPT: usize = 1024;

impl SyncEngine {
    /// Adds a place for location events to go: the group's activity list takes them through this. It is called for each new event
    /// (made here or told by a member) and again for each update of a stop (same id).
    pub fn add_activity_sink(&self, sink: Arc<dyn ActivitySink>) {
        self.inner.groups.places.sinks.lock().unwrap().push(sink);
    }
}

impl PlaceWatch {
    /// A number that only grows, also across restarts (it starts from the clock).
    fn seq(&self) -> u64 {
        let now = now_ms();
        let mut cur = self.last_seq.load(Ordering::Relaxed);
        loop {
            let next = now.max(cur + 1);
            match self.last_seq.compare_exchange(cur, next, Ordering::Relaxed, Ordering::Relaxed) {
                Ok(_) => return next,
                Err(c) => cur = c,
            }
        }
    }
}

impl Inner {
    fn place_group_dir(&self, gid: &GroupId) -> Option<PathBuf> {
        self.groups.file.parent().map(|d| d.join("groups").join(hex(gid)))
    }

    fn place_outbox_file(&self) -> Option<PathBuf> {
        self.groups.file.parent().map(|d| d.join("group-place-outbox.json"))
    }

    fn place_told_file(&self) -> Option<PathBuf> {
        self.groups.file.parent().map(|d| d.join("group-place-told.json"))
    }

    /// What `to` was last told of the stop `id` in `group`.
    fn place_told(&self, group: &str, to: &str, id: &str) -> Option<LocationEvent> {
        self.groups.places.told.lock().unwrap().iter().rfind(|t| t.group == group && t.to == to && t.event.id == id).map(|t| t.event.clone())
    }

    fn place_memberships(&self, group: &str, to: &PublicKey) -> Option<(u64, u64)> {
        let gid = unhex::<16>(group).ok()?;
        let saved = self.groups.saved.lock().unwrap();
        let roster = saved.get(&gid)?.chain.head();
        Some((roster.member(&self.device.public())?.added_at, roster.member(to)?.added_at))
    }

    /// Keep a stop acknowledgment only for the two memberships that exchanged it.
    fn place_note_told(&self, group: &str, member: &PublicKey, memberships: (u64, u64), event: &LocationEvent) {
        let mut told = self.groups.places.told.lock().unwrap();
        // Only for a member of a group this device holds, read under the lock: an answer that comes after the group was left or the
        // member went (and what it was told was cleared) writes nothing back.
        if self.place_memberships(group, member) != Some(memberships) {
            return;
        }
        let to = member.to_string();
        told.retain(|t| !(t.group == group && t.to == to && t.event.id == event.id));
        told.push(Told { group: group.to_string(), to, event: event.clone() });
        let n = told.len().saturating_sub(TOLD_KEPT);
        told.drain(..n);
        self.place_save_told(&told);
    }

    /// Saves what each member was told ([`Told`]).
    fn place_save_told(&self, told: &[Told]) {
        let Some(f) = self.place_told_file() else { return };
        let tmp = f.with_extension("tmp");
        let write = || -> std::io::Result<()> {
            std::fs::write(&tmp, serde_json::to_vec(told).map_err(std::io::Error::other)?)?;
            std::fs::rename(&tmp, &f)
        };
        if let Err(e) = write() {
            self.note(format!("Could not save the stops told: {e}"));
        }
    }

    /// What members were told of stops, and what is owed to them, is kept only for the groups this device holds and the members they list
    /// now: a group left or cleaned up, or a member gone from one, takes its stops (and their addresses) with it, in memory and on disk.
    /// Called whenever the rosters change.
    pub(super) fn place_told_prune(&self) {
        // The members are read under each lock (told, then the outbox), never before it: an entry made meanwhile for a member just
        // added is judged by the rosters that list it.
        let roster = || -> HashMap<String, HashSet<String>> {
            let s = self.groups.saved.lock().unwrap();
            s.groups.iter().map(|g| (hex(&g.id()), g.chain.head().members.iter().map(|m| m.dev.to_string()).collect())).collect()
        };
        let keep = |listed: &HashMap<String, HashSet<String>>, group: &str, dev: &str| {
            listed.get(group).map_or(self.groups.roster_unread, |members| members.contains(dev))
        };
        let mut told = self.groups.places.told.lock().unwrap();
        let listed_now = roster();
        let n = told.len();
        told.retain(|t| keep(&listed_now, &t.group, &t.to));
        if told.len() != n {
            self.place_save_told(&told);
        }
        drop(told);
        let mut out = self.groups.places.outbox.lock().unwrap();
        let listed_now = roster();
        let n = out.len();
        out.retain(|o| keep(&listed_now, &o.group, &o.to.dev.to_string()));
        if out.len() != n {
            self.place_save_outbox(&out);
        }
    }

    fn place_save_outbox(&self, rows: &[Owed]) {
        let Some(f) = self.place_outbox_file() else { return };
        let write = || -> std::io::Result<()> {
            let tmp = f.with_extension("tmp");
            std::fs::write(&tmp, serde_json::to_vec(rows).map_err(std::io::Error::other)?)?;
            std::fs::rename(&tmp, &f)
        };
        if let Err(e) = write() {
            self.note(format!("Could not save the location events owed: {e}"));
        }
    }

    /// The phone is at `(lat, lon)` now: the detector of every group this device is sharing its location with works on it; the events
    /// that result are published. A group that is not being shared with loses its detector and what it had saved. A `background` fix
    /// (Cache is closed) is used only for the groups given sharing while Cache is closed; the others keep their detector as it was.
    pub(super) fn place_feed(&self, lat: f64, lon: f64, acc_m: f64, background: bool, at: u64) {
        self.place_unshared();
        let now = self.code_now() / 1000;
        let me = self.device.public().to_string();
        let name = self.saved.lock().unwrap().name.clone();
        let rows: Vec<(GroupId, ShareState, Precision, bool)> = {
            let s = self.groups.saved.lock().unwrap();
            s.groups.iter().map(|g| (g.id(), s.share_state(&g.id(), now), g.location.precision, g.location.background)).collect()
        };
        let lookup = places::lookup();
        let mut made: Vec<(GroupId, LocationEvent, bool)> = Vec::new();
        {
            let mut ts = self.groups.places.trackers.lock().unwrap();
            ts.retain(|id, _| rows.iter().any(|(g, st, _, _)| g == id && *st == ShareState::Sharing));
            for (gid, share, precision, bg_ok) in &rows {
                let file = self.place_group_dir(gid).map(|d| d.join("place-tracker.json"));
                if *share != ShareState::Sharing {
                    if let Some(f) = file {
                        let _ = std::fs::remove_file(f);
                    }
                    continue;
                }
                if background && !bg_ok {
                    continue;
                }
                let t = ts.entry(*gid).or_insert_with(|| file.as_deref().map(Tracker::load).unwrap_or_default());
                let ctx = Ctx { dev: &me, name: &name, precision: *precision, places: lookup.as_deref() };
                // Each event says whether it was made from fixes taken while Cache was closed (a stop closed by this fix was made by the
                // fixes before it).
                for (ev, bg) in t.feed_from(&ctx, at, lat, lon, acc_m, background) {
                    made.push((*gid, ev, bg));
                }
                if let Some(f) = file {
                    if let Err(e) = t.save(&f) {
                        self.note(format!("Could not save where a group's location events stand: {e}"));
                    }
                }
            }
        }
        for (gid, ev, bg) in made {
            self.place_publish(gid, ev, bg);
        }
    }

    /// A group this device no longer shares with (off, paused, or a pause that has run out the other way): a stop that is open there is
    /// closed for everyone as "stopped sharing", and its detector and saved state go. Called when the setting changes and with each fix.
    pub(super) fn place_unshared(&self) {
        self.place_end(false);
    }

    /// This device no longer has a location (it was cleared): every group's tracker is closed as when sharing stops (an open stop is
    /// closed by its id, without its place) and forgotten.
    pub(super) fn place_cleared(&self) {
        self.place_end(true);
    }

    /// Closes the trackers of the groups not sharing (or of every group, `all`).
    fn place_end(&self, all: bool) {
        let now = self.code_now() / 1000;
        let me = self.device.public().to_string();
        let name = self.saved.lock().unwrap().name.clone();
        let rows: Vec<(GroupId, ShareState, Precision)> = {
            let s = self.groups.saved.lock().unwrap();
            if s.held {
                return;
            }
            s.groups.iter().map(|g| (g.id(), s.share_state(&g.id(), now), g.location.precision)).collect()
        };
        let lookup = places::lookup();
        let mut made: Vec<(GroupId, LocationEvent)> = Vec::new();
        {
            let mut ts = self.groups.places.trackers.lock().unwrap();
            for (gid, share, precision) in &rows {
                if *share == ShareState::Sharing && !all {
                    continue;
                }
                let file = self.place_group_dir(gid).map(|d| d.join("place-tracker.json"));
                let t = match ts.remove(gid) {
                    Some(t) => Some(t),
                    None => file.as_deref().filter(|f| f.exists()).map(Tracker::load),
                };
                if let Some(mut t) = t {
                    let ctx = Ctx { dev: &me, name: &name, precision: *precision, places: lookup.as_deref() };
                    if let Some(ev) = t.stop_sharing(&ctx) {
                        made.push((*gid, ev));
                    }
                }
                if let Some(f) = file {
                    let _ = std::fs::remove_file(f);
                }
            }
        }
        for (gid, ev) in made {
            self.place_publish(gid, ev, false);
        }
        self.place_owed_follow();
    }

    /// The events still owed follow this device's choice now, for good: a later choice never gives back what an earlier one held back
    /// (switching back to Exact does not release exact history queued while Approximate; sharing again does not release what was queued
    /// before it stopped). For a group shared Approximately now, an owed event becomes what an Approximate sharer tells; for a group not
    /// shared now (or an event made while Cache was closed, for a group no longer given that), an ended stop is kept only as its close
    /// (by its id, said with the place each member was told, see [`Told`]) and anything else is dropped. Called after every change of
    /// the choice and with each fix (through [`Self::place_unshared`]).
    fn place_owed_follow(&self) {
        let now = self.code_now() / 1000;
        let mut out = self.groups.places.outbox.lock().unwrap();
        let saved = self.groups.saved.lock().unwrap();
        if saved.held {
            return;
        }
        let off = saved.off;
        let rows: HashMap<String, (bool, Precision, bool)> = saved.groups.iter().map(|g| (hex(&g.id()), (saved.share_state(&g.id(), now) == ShareState::Sharing, g.location.precision, g.location.background))).collect();
        drop(saved);
        let before = out.clone();
        out.retain_mut(|o| {
            let (sharing, precision, bg_ok) = match rows.get(&o.group) {
                Some(&policy) => policy,
                // The group may still exist. Hold its deliveries unless the device explicitly stopped sharing.
                None if self.groups.roster_unread && off => (false, Precision::Approx, false),
                None => return self.groups.roster_unread,
            };
            if !sharing || (o.background && !bg_ok) {
                if o.event.kind == places::Kind::Stop && o.event.closed {
                    o.event = o.event.clone().place_left_out();
                    return true;
                }
                return false;
            }
            if precision == Precision::Approx {
                o.event = o.event.clone().coarsened();
            }
            true
        });
        if *out != before {
            self.place_save_outbox(&out);
        }
    }

    /// The event as a line of the group's activity list: one line for each event (a stop updates its line); the list keeps 500 lines.
    /// The line's data is the event itself (its `id` is the sender's device and the event id), and `self` says this device made it.
    fn place_activity(&self, gid: &GroupId, ev: &LocationEvent, mine: bool) {
        let Ok(mut data) = serde_json::to_value(ev) else { return };
        let key = format!("{}/{}", ev.dev, ev.id);
        data["self"] = json!(mine);
        data["id"] = json!(key);
        let mut s = self.groups.saved.lock().unwrap();
        if let Some(g) = s.get_mut(gid) {
            g.record_or_replace(ev.t.saturating_mul(1000), "place", &key, data);
            let _ = self.groups.save(&s);
        }
    }

    /// Keeps an event this device made, hands it to the sinks, and owes it to every other member.
    fn place_publish(&self, gid: GroupId, ev: LocationEvent, background: bool) {
        self.place_record(gid, ev.clone(), true);
        let me = self.device.public();
        let now = self.code_now() / 1000;
        let targets: Vec<NoticeTarget> = {
            let s = self.groups.saved.lock().unwrap();
            let Some(g) = s.get(&gid) else { return };
            g.chain.head().members.iter().filter(|m| m.dev != me).map(|m| NoticeTarget { dev: m.dev, rid: m.rid }).collect()
        };
        if targets.is_empty() {
            return;
        }
        let w = &self.groups.places;
        let rows = {
            let mut out = w.outbox.lock().unwrap();
            for to in targets {
                // A newer entry of the same stop for the same member replaces the older (it says what the older did).
                let group = hex(&gid);
                let previous = out.iter().position(|o| o.group == group && o.event.id == ev.id && o.to.dev == to.dev);
                let receipt = previous.map(|i| out.remove(i).receipt).unwrap_or_default();
                out.push(Owed { id: w.next_id.fetch_add(1, Ordering::Relaxed), receipt, group, to, event: ev.clone(), created: now, next: now, tries: 0, background });
            }
            out.clone()
        };
        self.place_save_outbox(&rows);
        w.wake.notify_one();
    }

    /// Stores an event in the group's log and gives it to the sinks (a change only).
    fn place_record(&self, gid: GroupId, ev: LocationEvent, mine: bool) {
        let w = &self.groups.places;
        let changed = {
            let mut logs = w.logs.lock().unwrap();
            let file = self.place_group_dir(&gid).map(|d| d.join("place-events.json"));
            let log = logs.entry(gid).or_insert_with(|| file.as_deref().map(EventLog::load).unwrap_or_default());
            let changed = log.upsert(ev.clone(), mine, w.seq()).then(|| log.find(&ev.id, &ev.dev).cloned().unwrap_or_else(|| ev.clone()));
            if changed.is_some() {
                if let Some(f) = &file {
                    if self.groups.saved.lock().unwrap().get(&gid).is_some() {
                        if let Err(e) = log.save(f) {
                            self.note(format!("Could not save a group's location events: {e}"));
                        }
                    }
                }
            }
            changed
        };
        // What is held (a close for stopped sharing keeps the place told before).
        if let Some(ev) = changed {
            self.place_activity(&gid, &ev, mine);
            for s in w.sinks.lock().unwrap().iter() {
                s.place_event(&gid, &ev, mine);
            }
            self.groups.bump();
        }
    }

    /// A member tells this device an event ([`PATH_GROUP_PLACE`]).
    pub(super) fn place_serve(&self, asker: PublicKey, body: &[u8]) -> Result<Vec<u8>> {
        let b: PlaceBody = serde_json::from_slice(body).map_err(|_| anyhow!("not a location event"))?;
        #[cfg(feature = "test-hooks")]
        if let Some(d) = self.groups.file.parent().filter(|d| d.join("group-place-raw").exists()) {
            // Test hook: every event told, as it came.
            use std::io::Write;
            if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(d.join("group-place-raw.jsonl")) {
                let _ = writeln!(f, "{}", serde_json::to_string(&b.event).unwrap_or_default());
            }
        }
        let gid = unhex::<16>(&b.group).map_err(|_| anyhow!("not a group id"))?;
        {
            let s = self.groups.saved.lock().unwrap();
            let g = s.get(&gid).ok_or_else(|| anyhow!("unknown group"))?;
            if g.chain.head().member(&asker).is_none() {
                bail!("not a member of that group");
            }
        }
        let ev = b.event.checked(&asker.to_string()).ok_or_else(|| anyhow!("not a location event"))?;
        self.place_record(gid, ev, false);
        Ok(b"ok".to_vec())
    }

    /// Restore the queue and stop history before opening the engine to callers or starting the network.
    pub(crate) fn place_restore(&self) {
        if let Some(f) = self.place_outbox_file() {
            if let Some(rows) = std::fs::read(&f).ok().and_then(|b| serde_json::from_slice::<Vec<Owed>>(&b).ok()) {
                let w = &self.groups.places;
                w.next_id.store(rows.iter().map(|o| o.id + 1).max().unwrap_or(0), Ordering::Relaxed);
                *w.outbox.lock().unwrap() = rows;
            }
        }
        if let Some(f) = self.place_told_file() {
            if let Some(rows) = std::fs::read(&f).ok().and_then(|b| serde_json::from_slice::<Vec<Told>>(&b).ok()) {
                *self.groups.places.told.lock().unwrap() = rows;
            }
        }
        // Finish any open stops under the startup policy. This also applies that policy to all saved retries.
        self.place_unshared();
    }

    /// The task that tells members the events owed to them. Ends with the engine.
    pub(crate) async fn place_out_loop(self: Arc<Self>) {
        loop {
            if self.stop.load(Ordering::Relaxed) {
                return;
            }
            let now = self.code_now() / 1000;
            let w = &self.groups.places;
            if self.groups.saved.lock().unwrap().held {
                tokio::select! {
                    _ = tokio::time::sleep(std::time::Duration::from_millis(500)) => {}
                    _ = w.wake.notified() => {}
                }
                continue;
            }
            let due: Vec<Owed> = {
                let mut out = w.outbox.lock().unwrap();
                let before = out.len();
                out.retain(|o| now < o.created + places::EVENT_TTL_S);
                if out.len() != before {
                    self.place_save_outbox(&out);
                }
                out.iter().filter(|o| o.next <= now).cloned().collect()
            };
            for o in due {
                // A replacement close has a new row id but needs the receipt from the
                // in-flight open before deciding whether the recipient can see it.
                let receipt = Arc::as_ptr(&o.receipt) as usize;
                if !w.busy.lock().unwrap().insert(receipt) {
                    continue;
                }
                let inner = self.clone();
                self.runtime.spawn(async move { inner.place_try(o, receipt).await });
            }
            let wait = {
                let out = w.outbox.lock().unwrap();
                out.iter().map(|o| o.next.saturating_sub(now) * 1000).min().unwrap_or(500).clamp(50, 500)
            };
            tokio::select! {
                _ = tokio::time::sleep(std::time::Duration::from_millis(wait)) => {}
                _ = w.wake.notified() => {}
            }
        }
    }

    /// One try of one owed event: sent; dropped when taken or no longer wanted, or its next try put further off.
    async fn place_try(self: Arc<Self>, o: Owed, receipt: usize) {
        let _slot = self.groups.notices_slots.clone().acquire_owned().await.ok();
        #[cfg(feature = "test-hooks")]
        if let Some(ms) = std::fs::read_to_string(self.dir.join("group-place-delay")).ok().and_then(|m| m.trim().parse::<u64>().ok()) {
            // Test hook: the send waits here (as for a slot or a path) and says so.
            let _ = std::fs::write(self.dir.join("group-place-waiting"), "");
            tokio::time::sleep(std::time::Duration::from_millis(ms)).await;
        }
        // The entry as it is now, read again just before it is sent: a change of the choice since it was due rewrote it (coarser) or
        // dropped it, and the copy taken when it was due is never what goes.
        let current = self.groups.places.outbox.lock().unwrap().iter().find(|x| x.id == o.id).cloned();
        let Some(o) = current else {
            self.groups.places.busy.lock().unwrap().remove(&receipt);
            return;
        };
        // Check before selecting the event: if the missing roster is recovered concurrently, defer once and
        // evaluate the recipient and sharing policy together on the next attempt.
        let roster_missing = self.groups.roster_unread && unhex::<16>(&o.group).is_ok_and(|g| self.groups.saved.lock().unwrap().get(&g).is_none());
        let (held, event) = self.place_event_now(&o);
        let told = event.clone().filter(|e| e.kind == places::Kind::Stop && !e.is_stop_close())
            .and_then(|event| self.place_memberships(&o.group, &o.to.dev).map(|memberships| (event, memberships)));
        let sent = if held {
            None
        } else if roster_missing {
            Some(false)
        } else if event.is_none() {
            Some(true)
        } else if self.stop.load(Ordering::Relaxed) {
            None
        } else {
            let want = event.clone();
            let body = event.and_then(|event| serde_json::to_vec(&PlaceBody { group: o.group.clone(), event }).ok());
            match (body, want) {
                (Some(body), Some(want)) => {
                    let d = o.to.dev.to_string();
                    let linked = self.saved.lock().unwrap().peers.iter().any(|p| p.id == d);
                    let (inner, id) = (self.clone(), o.id);
                    let still: Arc<dyn Fn() -> bool + Send + Sync> = Arc::new(move || inner.place_still(id, &want));
#[cfg(feature = "test-hooks")]
                    if let Some(ms) = std::fs::read_to_string(self.dir.join("group-send-delay")).ok().and_then(|m| m.trim().parse::<u64>().ok()) {
                        // Test hook: the send is held here, after it was checked and before it goes (as while a link comes up), and says so.
                        let _ = std::fs::write(self.dir.join("group-send-waiting"), "");
                        tokio::time::sleep(std::time::Duration::from_millis(ms)).await;
                    }
                                        Some(self.net.group_request_checked(&d, linked, PATH_GROUP_PLACE, body, still).await.is_ok())
                }
                _ => Some(true),
            }
        };
        #[cfg(feature = "test-hooks")]
        let held_receipt = sent == Some(true) && told.is_some() && self.dir.join(format!("group-told-hold-{}", o.to.dev)).exists();
        #[cfg(feature = "test-hooks")]
        if held_receipt {
            let _ = std::fs::write(self.dir.join("group-told-held"), "");
            while self.dir.join(format!("group-told-hold-{}", o.to.dev)).exists() && !self.stop.load(Ordering::Relaxed) {
                tokio::time::sleep(std::time::Duration::from_millis(50)).await;
            }
        }
        #[cfg(feature = "test-hooks")]
        if sent == Some(true) {
            if let Some(ms) = std::fs::read_to_string(self.dir.join("group-told-delay")).ok().and_then(|m| m.trim().parse::<u64>().ok()) {
                // Test hook: the member took the event; what it was told is noted after this wait, and the hook says it waits.
                let _ = std::fs::write(self.dir.join("group-told-waiting"), "");
                tokio::time::sleep(std::time::Duration::from_millis(ms)).await;
            }
        }
        {
            let mut out = self.groups.places.outbox.lock().unwrap();
            if let (Some(true), Some((ev, memberships))) = (sent, &told) {
                if out.iter().any(|row| Arc::ptr_eq(&row.receipt, &o.receipt)) {
                    self.place_note_told(&o.group, &o.to.dev, *memberships, ev);
                }
            }
            match sent {
                Some(true) => out.retain(|x| x.id != o.id),
                Some(false) => {
                    let now = self.code_now() / 1000;
                    if let Some(x) = out.iter_mut().find(|x| x.id == o.id) {
                        x.tries += 1;
                        x.next = now + notices::gap_ms(x.tries).max(3000) / 1000;
                    }
                }
                None => {}
            }
            self.place_save_outbox(&out);
        }
        self.groups.places.busy.lock().unwrap().remove(&receipt);
        #[cfg(feature = "test-hooks")]
        if held_receipt {
            let _ = std::fs::write(self.dir.join("group-told-finished"), "");
        }
    }

    /// What the outbox entry `o` tells its member now. It follows this device's choice now, not when the event was made: nothing while it
    /// is not sharing with the group (only the close of a stop, which says no place), and no more than the grid when it shares
    /// Approximately now.
    fn place_event_now(&self, o: &Owed) -> (bool, Option<LocationEvent>) {
        let now = self.code_now() / 1000;
        let s = self.groups.saved.lock().unwrap();
        if s.held {
            return (true, None);
        }
        let event = unhex::<16>(&o.group).ok().and_then(|gid| {
            let g = s.get(&gid).filter(|g| g.chain.head().member(&o.to.dev).is_some())?;
            let sharing = s.share_state(&gid, now) == ShareState::Sharing && (!o.background || g.location.background);
            if o.event.is_stop_close() || (!sharing && o.event.kind == places::Kind::Stop && o.event.closed) {
                // A stop that ended after sharing stopped (or while it is stopped) is still closed for the member, by its id, with the
                // place it was told of the stop (never 0,0, which an older Cache would show as a pin; never a place it was not told).
                // A member never told the stop is not told its close. A close kept from an older Cache is told the same way.
                drop(s);
                return self.place_told(&o.group, &o.to.dev.to_string(), &o.event.id).map(|t| o.event.clone().place_left_out().with_place_of(&t));
            }
            if !sharing {
                return None;
            }
            Some(if g.location.precision == Precision::Approx { o.event.clone().coarsened() } else { o.event.clone() })
        });
        (false, event)
    }

    /// Whether the outbox entry `id`, as it is now, still tells its member `want`: checked again at the moment a send goes out (after a
    /// link came up), so a change of the choice while it waited never lets out what was made before it.
    fn place_still(&self, id: u64, want: &LocationEvent) -> bool {
        let current = self.groups.places.outbox.lock().unwrap().iter().find(|x| x.id == id).cloned();
        current.is_some_and(|o| self.place_event_now(&o).1.as_ref() == Some(want))
    }

    /// What a group had of events is gone with the group.
    pub(super) fn place_forget(&self, gid: &GroupId) {
        let w = &self.groups.places;
        w.trackers.lock().unwrap().remove(gid);
        w.logs.lock().unwrap().remove(gid);
        let mut out = w.outbox.lock().unwrap();
        out.retain(|o| o.group != hex(gid));
        self.place_save_outbox(&out);
        drop(out);
        // What each member was told of its stops (their places and addresses) goes too.
        let mut told = w.told.lock().unwrap();
        told.retain(|t| t.group != hex(gid));
        self.place_save_told(&told);
    }

    /// The group's log, loaded if need be (the closure reads or changes it).
    fn with_log<T>(&self, gid: &GroupId, f: impl FnOnce(&mut EventLog, Option<&Path>) -> T) -> T {
        let mut logs = self.groups.places.logs.lock().unwrap();
        let file = self.place_group_dir(gid).map(|d| d.join("place-events.json"));
        let log = logs.entry(*gid).or_insert_with(|| file.as_deref().map(EventLog::load).unwrap_or_default());
        f(log, file.as_deref())
    }
}

/// `group_place_events{group?, since?, baseline?}` -> `{seq, groups: [{group, arrival_notices}], events: [{group, seq, mine, ...}]}`:
/// the events of one group (or of every group), those changed after `since` when it is given. `seq` is the newest number held now; with
/// `baseline: true` no events are given, only the number (what a reader that wants only what comes later asks first). An event is
/// `{id, kind: arrived|landed|stop, dev, name, t, until, closed, town, region, near, place, lat, lon, precision, radius_m}`; a stop with
/// the same `id` as one given before is its update.
pub(super) fn events(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    let only = match args.get("group") {
        None | Some(Value::Null) => None,
        Some(_) => Some(group_arg(args)?),
    };
    let since = args.get("since").and_then(|v| v.as_u64()).unwrap_or(0);
    let baseline = args.get("baseline").and_then(|v| v.as_bool()).unwrap_or(false);
    let ids: Vec<GroupId> = inner.groups.saved.lock().unwrap().groups.iter().map(|g| g.id()).filter(|id| only.is_none_or(|o| o == *id)).collect();
    if let Some(o) = only {
        if !ids.contains(&o) {
            bail!("no such group");
        }
    }
    let mut groups = Vec::new();
    let mut events: Vec<(u64, Value)> = Vec::new();
    for gid in ids {
        inner.with_log(&gid, |log, _| {
            groups.push(json!({"group": hex(&gid), "arrival_notices": log.arrival_notices}));
            if !baseline {
                for s in log.since(since) {
                    let mut v = serde_json::to_value(&s.event).unwrap_or(Value::Null);
                    if let Some(o) = v.as_object_mut() {
                        o.insert("group".into(), json!(hex(&gid)));
                        o.insert("seq".into(), json!(s.seq));
                        o.insert("mine".into(), json!(s.mine));
                    }
                    events.push((s.seq, v));
                }
            }
        });
    }
    events.sort_by_key(|e| e.0);
    Ok(json!({"seq": inner.groups.places.last_seq.load(Ordering::Relaxed), "groups": groups, "events": events.into_iter().map(|e| e.1).collect::<Vec<_>>()}))
}

/// `group_place_settings{group, arrival_notices?}` -> `{group, arrival_notices}`: this phone's switch for notifying about arrivals and
/// landings in a group (on until turned off).
pub(super) fn settings(inner: &Arc<Inner>, args: &Value) -> Result<Value> {
    let gid = group_arg(args)?;
    if inner.groups.saved.lock().unwrap().get(&gid).is_none() {
        bail!("no such group");
    }
    let set = match args.get("arrival_notices") {
        None => None,
        Some(v) => Some(v.as_bool().ok_or_else(|| anyhow!("arrival_notices must be true or false"))?),
    };
    let on = inner.with_log(&gid, |log, file| {
        if let Some(on) = set {
            log.arrival_notices = on;
            if let Some(f) = file {
                if let Err(e) = log.save(f) {
                    inner.note(format!("Could not save a group's location events: {e}"));
                }
            }
        }
        log.arrival_notices
    });
    if set.is_some() {
        inner.groups.bump();
    }
    Ok(json!({"group": hex(&gid), "arrival_notices": on}))
}
