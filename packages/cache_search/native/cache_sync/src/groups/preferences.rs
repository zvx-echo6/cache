//! Private group settings projections and API key exchanges. Key values live
//! in the host keystore and in memory for the duration of an exchange.

use super::*;
use crate::{
    circles::{Audience, Circle, Kind, SettingsMode},
    group_serving::Binding,
    group_sync::{Asker, Compatibility, Operation, Refused, Request, Resource, RosterHead, ScopeGeneration},
};
use anyhow::ensure;
use cache_rns::{GroupReply, GroupRequestPolicy, GroupRoute};
use std::{collections::{BTreeMap, BTreeSet}, time::Duration};
use tokio::sync::Notify;

const SETTINGS: &str = "/cache/group/sync/v1/settings";
const KEYS: &str = "/cache/group/sync/v1/keys";
pub(crate) const PATHS: &[&str] = &[SETTINGS, KEYS];
const WATCH_PLACES: &str = "weather.watch_places";
const SHORTCUTS: &str = "home.shortcuts";
const MAX_NAMES: usize = 128;
const MAX_REQUEST: usize = 24 * 1024;
const MAX_REPLY: usize = 512 * 1024;
const MAX_FIELD: usize = MAX_REPLY - 2048;
const MAX_PARALLEL: usize = 4;

// Keep secret-bearing types free of Debug. Every wire decode error is mapped
// to the same refusal before it can reach diagnostics or an RPC response.
#[derive(Clone, PartialEq, Serialize, Deserialize)]
struct Event {
    revision: u64,
    value: Value,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    removed: BTreeMap<String, u64>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    added: BTreeMap<String, u64>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    places: bool,
}

#[derive(Clone, PartialEq, Serialize, Deserialize)]
struct Key {
    revision: u64,
    value: Option<String>,
}

#[derive(Default, PartialEq, Deserialize)]
struct Projection {
    settings_generation: Option<[u8; 16]>,
    keys_generation: Option<[u8; 16]>,
    roster: [u8; 16],
    places_generation: Option<String>,
    events: BTreeMap<String, Event>,
    keys: BTreeMap<String, Key>,
}

#[derive(Default)]
struct State {
    fields: BTreeSet<String>,
    key_names: BTreeSet<String>,
    places: BTreeMap<GroupId, String>,
    projections: BTreeMap<GroupId, Arc<Projection>>,
    inbox: BTreeMap<Slot, Receipt>,
    accepted: BTreeMap<Slot, Accepted>,
}

struct Accepted {
    revision: u64,
    selection: [u8; 16],
}

impl State {
    fn accepted_in(&self, slot: &Slot, bound: ScopeGeneration) -> Option<u64> {
        self.accepted.get(slot).filter(|seen| seen.selection == bound.selection()).map(|seen| seen.revision)
    }
}

#[derive(Default)]
pub(crate) struct Preferences {
    state: Mutex<State>,
    wake: Notify,
}

impl Preferences {
    pub(crate) fn wake(&self) {
        self.wake.notify_one();
    }

    pub(super) fn mark_places(&self, group: GroupId, book: &str) {
        self.state.lock().unwrap().places.insert(group, book.to_owned());
    }
}

#[derive(Clone, PartialEq, Eq, PartialOrd, Ord)]
struct Slot {
    circle: Circle,
    writer: PublicKey,
    name: String,
}

#[derive(Clone)]
struct Receipt {
    id: [u8; 16],
    binding: ScopeGeneration,
    body: Delivery,
}

#[derive(Clone, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum Delivery {
    Setting(Event),
    Key(Key),
}

impl Delivery {
    fn revision(&self) -> u64 {
        match self {
            Self::Setting(event) => event.revision,
            Self::Key(key) => key.revision,
        }
    }
}

#[derive(Serialize)]
struct Policy {
    group: String,
    membership: String,
    roster: [u8; 16],
    mode: SettingsMode,
    settings_generation: Option<[u8; 16]>,
    keys_generation: Option<[u8; 16]>,
    fields: BTreeSet<String>,
    key_names: BTreeSet<String>,
    places: bool,
    places_generation: Option<String>,
}

#[derive(Serialize, Deserialize)]
struct Wire {
    version: u16,
    group_id: String,
    roster_version: u64,
    roster_hash: String,
    key_epoch: u32,
    kind: Kind,
    #[serde(flatten)]
    query: Query,
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum Query {
    Settings {
        fields: BTreeSet<String>,
        #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
        since: BTreeMap<String, u64>,
        after: Option<String>,
    },
    Offer { after: Option<String> },
    Get { name: String, revision: u64, generation: ScopeGeneration },
    Confirm { name: String, revision: u64, generation: ScopeGeneration },
}

#[derive(Serialize, Deserialize)]
struct Envelope {
    binding: Binding,
    #[serde(flatten)]
    response: Response,
}

#[derive(Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum Response {
    Settings {
        writer: PublicKey,
        direction: SettingsMode,
        included_fields: BTreeSet<String>,
        events: BTreeMap<String, Event>,
        next: Option<String>,
    },
    Offer { generation: ScopeGeneration, names: BTreeMap<String, u64>, next: Option<String> },
    Key { key: Key },
    Confirmed,
}

fn decode<T: serde::de::DeserializeOwned>(value: Value) -> Result<T, Refused> {
    serde_json::from_value(value).map_err(|_| Refused)
}

fn field_name(name: &str) -> bool {
    (1..=100).contains(&name.len()) && name.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
}

fn key_name(name: &str) -> bool {
    name == "search.kagi.key" || name.strip_prefix("live.key.").is_some_and(|alias|
        !alias.is_empty() && name.len() <= 480 && alias.chars().all(|c| !c.is_control()))
}

fn valid_revision(revision: u64) -> bool {
    revision > 0 && revision <= crate::now_ms().saturating_add(24 * 60 * 60 * 1000)
}

fn valid_event(name: &str, event: &Event) -> bool {
    valid_revision(event.revision)
        && serde_json::to_vec(event).is_ok_and(|bytes| bytes.len() <= MAX_FIELD)
        && ((event.added.is_empty() && event.removed.is_empty()) || (name == WATCH_PLACES && event.value.is_array()))
        && (!event.places || name == SHORTCUTS)
        && (name != SHORTCUTS || event.value.is_array())
        && event.added.iter().chain(&event.removed).all(|(id, &at)| id.len() <= 128 && at > 0 && at <= event.revision)
}

fn filter_shortcuts(event: &mut Event, places: bool) {
    event.places &= places;
    if !event.places {
        if let Some(shortcuts) = event.value.as_array_mut() {
            shortcuts.retain(|shortcut| shortcut["kind"] != "place");
        }
    }
}

fn valid_key(key: &Key) -> bool {
    valid_revision(key.revision) && key.value.as_ref().is_none_or(|value|
        !value.is_empty() && value.chars().count() <= 65_536 && !value.starts_with("keystore://"))
}

fn group_for(circle: Circle) -> Result<GroupId, Refused> {
    match circle.audience {
        Audience::Group(group) => Ok(group),
        Audience::Linked => Err(Refused),
    }
}

impl Inner {
    fn places_in_preferences(&self, group: GroupId) -> bool {
        let book = self.group_preferences.state.lock().unwrap().places.get(&group).cloned();
        book.is_some_and(|book| self.circles.shares_group_places(Circle::group(group, Kind::Notebooks), &book))
    }

    fn preference_policy(&self, member: &GroupState) -> Option<Policy> {
        let me = self.device.public();
        let local = member.chain.head().member(&me)?;
        let group = member.id();
        let settings = self.circles.active_selection(Circle::group(group, Kind::Settings));
        let mode = settings.as_ref().map_or(SettingsMode::Off, |(_, selection)| selection.settings_mode);
        let places = self.places_in_preferences(group);
        let places_generation = self.places_preference_generation(group);
        let (settings_generation, mut fields) = settings.map_or((None, BTreeSet::new()), |(generation, selection)| {
            (Some(generation), selection.settings)
        });
        if !places {
            fields.remove(WATCH_PLACES);
        }
        let keys = self.circles.active_selection(Circle::group(group, Kind::ApiKeys));
        let (keys_generation, key_names) = keys.map_or((None, BTreeSet::new()), |(generation, selection)| {
            (Some(generation), selection.key_names)
        });
        Some(Policy {
            group: hex(&group), membership: format!("{}:{}", local.added_at, local.seniority),
            roster: member.sync_generation(), mode, settings_generation, keys_generation, fields, key_names, places, places_generation,
        })
    }

    fn places_preference_generation(&self, group: GroupId) -> Option<String> {
        self.circles.notebook_policy(Circle::group(group, Kind::Notebooks)).map(|policy| hex(&policy.generation))
    }

    fn local_preference_policies(&self) -> (bool, Vec<Policy>) {
        let saved = self.groups.saved.lock().unwrap();
        if saved.sharing_off() {
            return (false, Vec::new());
        }
        (true, saved.groups.iter().filter_map(|member| self.preference_policy(member)).collect())
    }

    fn preference_projection(&self, group: GroupId) -> Option<Arc<Projection>> {
        self.group_preferences.state.lock().unwrap().projections.get(&group).cloned()
    }

    fn preference_roster_matches(&self, group: GroupId, roster: [u8; 16]) -> bool {
        let saved = self.groups.saved.lock().unwrap();
        !saved.sharing_off() && saved.get(&group).is_some_and(|member| member.sync_generation() == roster)
    }

    fn receipt_current(&self, slot: &Slot, receipt: &Receipt) -> bool {
        let resource = match receipt.body {
            Delivery::Setting(_) => Resource::Setting(&slot.name),
            Delivery::Key(_) => Resource::KeyDelivery,
        };
        self.authorize_group_sync(Asker::Member(slot.writer), receipt.binding.request(), Operation::Receive(resource),
            Some(receipt.binding)).is_ok()
            && match &receipt.body {
                Delivery::Setting(event) if slot.name == WATCH_PLACES || event.places =>
                    group_for(slot.circle).is_ok_and(|group| self.places_in_preferences(group)),
                _ => true,
            }
    }

    pub(crate) fn serve_group_preferences(
        self: Arc<Self>, asker: Asker, route: GroupRoute, path: &str, body: &[u8],
    ) -> Result<GroupReply> {
        ensure!(self.may_use_network() && body.len() <= MAX_REQUEST, Refused);
        let wire: Wire = serde_json::from_slice(body).map_err(|_| Refused)?;
        let group = unhex::<16>(&wire.group_id).map_err(|_| Refused)?;
        let request = Request {
            circle: Circle::group(group, wire.kind), version: wire.version,
            head: RosterHead { version: wire.roster_version, hash: unhex(&wire.roster_hash).map_err(|_| Refused)?, key_epoch: wire.key_epoch },
        };
        let (Asker::Linked(peer) | Asker::Member(peer)) = asker else { return Err(Refused.into()); };
        let binding = Binding::new(path, body, peer, self.device.public());
        let operation = Operation::Send(Resource::View);
        let generation = self.authorize_group_sync(asker, request, operation, None)?;
        let projection = self.preference_projection(group).ok_or(Refused)?;
        ensure!(self.preference_roster_matches(group, projection.roster), Refused);
        let reply_cap = route.byte_cap.unwrap_or(MAX_REPLY as u64).min(MAX_REPLY as u64) as usize;
        let permitted = |resource| self.authorize_group_sync(asker, request, Operation::Send(resource), Some(generation)).is_ok();
        let (response, required_names, carries_places) = match (path, wire.kind, wire.query) {
            (SETTINGS, Kind::Settings, Query::Settings { fields, since, after }) => {
                ensure!(projection.settings_generation == Some(generation.selection())
                    && fields.len() <= MAX_NAMES && fields.iter().all(|name| field_name(name))
                    && since.keys().all(|name| fields.contains(name))
                    && after.as_ref().is_none_or(|name| fields.contains(name)), Refused);
                let direction = self.circles.selection(request.circle).settings_mode;
                let places = projection.places_generation.is_some()
                    && projection.places_generation == self.places_preference_generation(group)
                    && self.places_in_preferences(group);
                let mut events = BTreeMap::new();
                let mut next = None;
                let mut size = 1200;
                for name in &fields {
                    if after.as_ref().is_some_and(|after| name <= after) || !permitted(Resource::Setting(name))
                        || (name == WATCH_PLACES && !places) {
                        continue;
                    }
                    let Some(mut event) = projection.events.get(name).cloned() else { continue; };
                    if since.get(name).is_some_and(|&seen| event.revision <= seen) {
                        continue;
                    }
                    if name == SHORTCUTS {
                        filter_shortcuts(&mut event, places);
                    }
                    let bytes = serde_json::to_vec(&event).map_err(|_| Refused)?.len() + name.len() * 2 + 12;
                    if bytes + 1200 > reply_cap {
                        continue;
                    }
                    if size + bytes > reply_cap {
                        next = events.last_key_value().map(|(name, _): (&String, &Event)| name.clone());
                        break;
                    }
                    size += bytes;
                    events.insert(name.clone(), event);
                }
                let included_fields: BTreeSet<_> = events.keys().cloned().collect();
                let carries_places = events.contains_key(WATCH_PLACES) || events.get(SHORTCUTS).is_some_and(|event| event.places);
                (Response::Settings { writer: self.device.public(), direction, included_fields: included_fields.clone(), events, next },
                    included_fields, carries_places)
            }
            (KEYS, Kind::ApiKeys, Query::Offer { after }) => {
                ensure!(projection.keys_generation == Some(generation.selection()), Refused);
                ensure!(after.as_ref().is_none_or(|name| key_name(name)), Refused);
                let mut names: BTreeMap<String, u64> = BTreeMap::new();
                let mut next = None;
                let mut size = 1200;
                for (name, value) in &projection.keys {
                    if after.as_ref().is_some_and(|after| name <= after) || !permitted(Resource::Key(name)) {
                        continue;
                    }
                    let bytes = serde_json::to_vec(name).map_err(|_| Refused)?.len() * 2 + 32;
                    if bytes + 1200 > reply_cap {
                        continue;
                    }
                    if size + bytes > reply_cap || names.len() == MAX_NAMES {
                        next = names.last_key_value().map(|(name, _)| name.clone());
                        break;
                    }
                    size += bytes;
                    names.insert(name.clone(), value.revision);
                }
                let required_names = names.keys().cloned().collect();
                (Response::Offer { generation, names, next }, required_names, false)
            }
            (KEYS, Kind::ApiKeys, query @ (Query::Get { .. } | Query::Confirm { .. })) => {
                let confirm = matches!(query, Query::Confirm { .. });
                let (Query::Get { name, revision, generation: offered } | Query::Confirm { name, revision, generation: offered }) = query
                    else { unreachable!() };
                ensure!(key_name(&name) && offered == generation && projection.keys_generation == Some(generation.selection())
                    && permitted(Resource::Key(&name)), Refused);
                let key = projection.keys.get(&name).filter(|key| key.revision == revision).ok_or(Refused)?;
                let response = if confirm { Response::Confirmed } else { Response::Key { key: key.clone() } };
                (response, BTreeSet::from([name]), false)
            }
            _ => return Err(Refused.into()),
        };
        let body = serde_json::to_vec(&Envelope { binding, response }).map_err(|_| Refused)?;
        ensure!(body.len() <= reply_cap, Refused);
        let still_allowed = Box::new(move || {
            let allowed = |resource| self.authorize_group_sync(asker, request, Operation::Send(resource), Some(generation)).is_ok();
            if !self.may_use_network() || !allowed(Resource::View) || !self.preference_roster_matches(group, projection.roster) {
                return false;
            }
            let Some(current) = self.preference_projection(group) else { return false; };
            match request.circle.kind {
                Kind::Settings => current.settings_generation == Some(generation.selection())
                    && (!carries_places || (projection.places_generation == self.places_preference_generation(group)
                        && self.places_in_preferences(group)))
                    && required_names.iter().all(|name| allowed(Resource::Setting(name))
                        && current.events.get(name) == projection.events.get(name)),
                Kind::ApiKeys => current.keys_generation == Some(generation.selection())
                    && required_names.iter().all(|name| allowed(Resource::Key(name)) && current.keys.get(name) == projection.keys.get(name)),
                _ => false,
            }
        });
        Ok(GroupReply { body, still_allowed })
    }

    async fn ask_group_preference(
        &self, peer: PublicKey, bound: ScopeGeneration, query: Query,
    ) -> Result<Response> {
        let request = bound.request();
        let kind = request.circle.kind;
        let path = if kind == Kind::Settings { SETTINGS } else { KEYS };
        let resource = if kind == Kind::Settings { Resource::View } else { Resource::KeyDelivery };
        let current = || self.may_use_network()
            && self.authorize_group_sync(Asker::Member(peer), request, Operation::Receive(resource), Some(bound)).is_ok();
        ensure!(current(), Refused);
        let wire = Wire {
            version: request.version, group_id: hex(&group_for(request.circle)?),
            roster_version: request.head.version, roster_hash: hex(&request.head.hash), key_epoch: request.head.key_epoch, kind, query,
        };
        let body = serde_json::to_vec(&wire).map_err(|_| Refused)?;
        ensure!(body.len() <= MAX_REQUEST, Refused);
        let binding = Binding::new(path, &body, self.device.public(), peer);
        let policy = GroupRequestPolicy { current: &current, carries: &|_| true, pace: true };
        let (bytes, route) = self.net.group_data_request(peer, path, body, policy).await.map_err(|_| Refused)?;
        ensure!(current() && bytes.len() <= MAX_REPLY && route.byte_cap.is_none_or(|cap| bytes.len() as u64 <= cap), Refused);
        let reply: Envelope = serde_json::from_slice(&bytes).map_err(|_| Refused)?;
        ensure!(reply.binding == binding, Refused);
        Ok(reply.response)
    }

    fn wants_preference(&self, slot: &Slot, revision: u64, bound: ScopeGeneration) -> bool {
        let state = self.group_preferences.state.lock().unwrap();
        state.accepted_in(slot, bound).is_none_or(|known| revision > known)
            && state.inbox.get(slot).is_none_or(|receipt| revision > receipt.body.revision() || receipt.binding != bound)
    }

    fn enqueue_preference(&self, slot: Slot, body: Delivery, binding: ScopeGeneration) {
        let receipt = Receipt { id: rand::random(), binding, body };
        if !self.receipt_current(&slot, &receipt) {
            return;
        }
        let mut state = self.group_preferences.state.lock().unwrap();
        if state.accepted_in(&slot, binding).is_none_or(|known| receipt.body.revision() > known)
            && state.inbox.get(&slot).is_none_or(|known|
                (receipt.body.revision(), receipt.binding != known.binding) > (known.body.revision(), false))
        {
            state.inbox.insert(slot, receipt);
        }
    }

    async fn pull_settings(&self, peer: PublicKey, bound: ScopeGeneration, fields: BTreeSet<String>) -> Result<()> {
        let since = {
            let state = self.group_preferences.state.lock().unwrap();
            fields.iter().filter_map(|name| {
                let slot = Slot { circle: bound.request().circle, writer: peer, name: name.clone() };
                state.accepted_in(&slot, bound).map(|revision| (name.clone(), revision))
            }).collect::<BTreeMap<_, _>>()
        };
        let mut after = None;
        for _ in 0..fields.len() {
            let response = self.ask_group_preference(peer, bound, Query::Settings {
                fields: fields.clone(), since: since.clone(), after: after.clone(),
            }).await?;
            let Response::Settings { writer, direction, included_fields, events, next } = response else { return Err(Refused.into()); };
            ensure!(writer == peer && direction.sends() && included_fields.is_subset(&fields)
                && included_fields.len() == events.len()
                && next.as_ref().is_none_or(|next| events.last_key_value().is_some_and(|(last, _)| last == next)), Refused);
            for (name, mut event) in events {
                ensure!(included_fields.contains(&name) && after.as_ref().is_none_or(|after| &name > after)
                    && valid_event(&name, &event), Refused);
                if name == SHORTCUTS {
                    filter_shortcuts(&mut event, self.places_in_preferences(group_for(bound.request().circle)?));
                }
                let slot = Slot { circle: bound.request().circle, writer: peer, name };
                self.enqueue_preference(slot, Delivery::Setting(event), bound);
            }
            if next.is_none() {
                break;
            }
            after = next;
        }
        Ok(())
    }

    async fn pull_keys(&self, peer: PublicKey, bound: ScopeGeneration) -> Result<()> {
        let mut after = None;
        for _ in 0..MAX_NAMES {
            let Response::Offer { generation, names, next } = self.ask_group_preference(peer, bound, Query::Offer { after: after.clone() }).await?
                else { return Err(Refused.into()); };
            ensure!(names.len() <= MAX_NAMES && names.first_key_value().is_none_or(|(first, _)|
                after.as_ref().is_none_or(|after| first > after))
                && next.as_ref().is_none_or(|next| names.last_key_value().is_some_and(|(last, _)| last == next)), Refused);
            self.pull_key_page(peer, bound, generation, names).await?;
            if next.is_none() {
                return Ok(());
            }
            after = next;
        }
        Err(Refused.into())
    }

    async fn pull_key_page(&self, peer: PublicKey, bound: ScopeGeneration, generation: ScopeGeneration, names: BTreeMap<String, u64>) -> Result<()> {
        for (name, revision) in names {
            ensure!(key_name(&name) && valid_revision(revision), Refused);
            let slot = Slot { circle: bound.request().circle, writer: peer, name: name.clone() };
            if !self.wants_preference(&slot, revision, bound) {
                continue;
            }
            let Ok(Response::Key { key }) = self.ask_group_preference(peer, bound,
                Query::Get { name: name.clone(), revision, generation }).await else { continue; };
            ensure!(key.revision == revision && valid_key(&key), Refused);
            // A sender withdrawing after it prepared a reply invalidates the
            // generation before the recipient hands the pending value to storage.
            if matches!(self.ask_group_preference(peer, bound, Query::Confirm { name, revision, generation }).await,
                Ok(Response::Confirmed))
            {
                self.enqueue_preference(slot, Delivery::Key(key), bound);
            }
        }
        Ok(())
    }

    pub(crate) async fn group_preferences_loop(self: Arc<Self>) {
        let delay = self.every.min(Duration::from_secs(20));
        while !self.stop.load(Ordering::Relaxed) {
            self.clone().group_preferences_round().await;
            tokio::select! {
                _ = tokio::time::sleep(delay) => (),
                _ = self.group_preferences.wake.notified() => (),
            }
        }
    }

    async fn group_preferences_round(self: Arc<Self>) {
        let (_, policies) = self.local_preference_policies();
        let groups: BTreeMap<_, _> = policies.into_iter().filter_map(|policy| {
            unhex::<16>(&policy.group).ok().map(|group| (group, policy))
        }).collect();
        {
            let mut state = self.group_preferences.state.lock().unwrap();
            state.projections.retain(|group, projection| groups.get(group).is_some_and(|policy|
                policy.mode.sends() && policy.roster == projection.roster
                    && policy.settings_generation == projection.settings_generation
                    && policy.keys_generation == projection.keys_generation));
        }
        self.prune_preference_inbox();
        if !self.may_use_network() || self.net.group_rid().is_none() {
            return;
        }
        let mut jobs = Vec::new();
        for (&group, policy) in &groups {
            if !policy.mode.takes() {
                continue;
            }
            let Some((head, peers)) = self.group_sync_status(group) else { continue; };
            for row in peers {
                jobs.push((group, head, row, policy.fields.clone()));
            }
        }
        let mut waiting = jobs.into_iter();
        let mut tasks = tokio::task::JoinSet::new();
        loop {
            while tasks.len() < MAX_PARALLEL {
                let Some((group, head, peer, fields)) = waiting.next() else { break; };
                let engine = self.clone();
                tasks.spawn(async move {
                    let version = match peer.compatibility {
                        Compatibility::Unknown => engine.probe_group_sync(group, peer.device).await,
                        known => known,
                    };
                    let Compatibility::Compatible { version } = version else { return; };
                    let admit = |kind, resource| engine.authorize_group_sync(Asker::Member(peer.device),
                        Request { circle: Circle::group(group, kind), head, version }, Operation::Receive(resource), None);
                    if !fields.is_empty() {
                        if let Ok(bound) = admit(Kind::Settings, Resource::View) {
                            let _ = engine.pull_settings(peer.device, bound, fields).await;
                        }
                    }
                    if let Ok(bound) = admit(Kind::ApiKeys, Resource::KeyDelivery) {
                        let _ = engine.pull_keys(peer.device, bound).await;
                    }
                });
            }
            if tasks.join_next().await.is_none() {
                break;
            }
        }
        self.prune_preference_inbox();
    }

    fn prune_preference_inbox(&self) {
        for (slot, receipt) in self.preference_inbox() {
            if !self.receipt_current(&slot, &receipt) {
                self.remove_preference(&slot, &receipt, false);
            }
        }
    }

    fn preference_inbox(&self) -> Vec<(Slot, Receipt)> {
        self.group_preferences.state.lock().unwrap().inbox.iter().map(|(slot, receipt)| (slot.clone(), receipt.clone())).collect()
    }

    fn remove_preference(&self, slot: &Slot, receipt: &Receipt, accepted: bool) {
        let mut state = self.group_preferences.state.lock().unwrap();
        if state.inbox.get(slot).is_some_and(|current| current.id == receipt.id) {
            state.inbox.remove(slot);
            if accepted {
                state.accepted.insert(slot.clone(), Accepted {
                    revision: receipt.body.revision(), selection: receipt.binding.selection(),
                });
            }
        }
    }
}

pub(crate) fn call(inner: &Inner, method: &str, args: &Value) -> Result<Value> {
    if !inner.group_exchange || inner.stop.load(Ordering::Relaxed) {
        return Ok(json!({"enabled": false}));
    }
    let preferences = &inner.group_preferences;
    match method {
        "group_preference_status" => {
            let (groups_on, policies) = inner.local_preference_policies();
            Ok(json!({"enabled": true, "groups_on": groups_on, "writer": inner.device.public(), "circles": policies}))
        }
        "group_preference_inventory" => {
            let fields: BTreeSet<String> = decode(args["fields"].clone())?;
            let names: BTreeSet<String> = decode(args["key_names"].clone())?;
            ensure!(fields.len() <= MAX_NAMES && fields.iter().all(|name| field_name(name))
                && names.iter().all(|name| key_name(name)), Refused);
            let mut state = preferences.state.lock().unwrap();
            state.fields = fields;
            state.key_names = names;
            Ok(json!({"ok": true}))
        }
        "group_settings_preview" => {
            let group = group_arg(args)?;
            let saved = inner.groups.saved.lock().unwrap();
            let member = saved.get(&group).ok_or(Refused)?;
            let policy = inner.preference_policy(member).ok_or(Refused)?;
            let mode: SettingsMode = args.get("mode").cloned().map(decode).transpose()?.unwrap_or(policy.mode);
            let fields: BTreeSet<String> = args.get("fields").cloned().map(decode).transpose()?.unwrap_or(policy.fields);
            let names: BTreeSet<String> = args.get("key_names").cloned().map(decode).transpose()?.unwrap_or(policy.key_names);
            let state = preferences.state.lock().unwrap();
            let available_fields: BTreeSet<_> = state.fields.iter().filter(|name| name.as_str() != WATCH_PLACES || policy.places).collect();
            let sends = !saved.sharing_off() && mode.sends();
            let fields: Vec<_> = available_fields.iter().filter(|name| sends && fields.contains(**name)).collect();
            let names: Vec<_> = state.key_names.iter().filter(|name| sends && names.contains(*name)).collect();
            Ok(json!({"enabled": true, "mode": policy.mode, "preview_mode": mode,
                "available_fields": available_fields, "available_key_names": state.key_names,
                "fields": fields, "key_names": names}))
        }
        "group_preference_publish" => {
            let group = group_arg(args)?;
            let mut proposed: Projection = decode(args.clone())?;
            let saved = inner.groups.saved.lock().unwrap();
            let member = saved.get(&group).filter(|_| !saved.sharing_off()).ok_or(Refused)?;
            let policy = inner.preference_policy(member).ok_or(Refused)?;
            ensure!(policy.mode.sends() && proposed.roster == policy.roster
                && proposed.settings_generation == policy.settings_generation && proposed.keys_generation == policy.keys_generation
                && proposed.events.len() <= MAX_NAMES && proposed.events.keys().all(|name| policy.fields.contains(name))
                && proposed.keys.keys().all(|name| policy.key_names.contains(name) && key_name(name)),
                Refused);
            let unavailable_fields: Vec<_> = proposed.events.iter().filter(|(name, event)| !valid_event(name, event))
                .map(|(name, _)| name.clone()).collect();
            for name in &unavailable_fields {
                proposed.events.remove(name);
            }
            proposed.keys.retain(|_, key| valid_key(key));
            let mut state = preferences.state.lock().unwrap();
            if state.projections.get(&group).is_none_or(|prior| **prior != proposed) {
                state.projections.insert(group, Arc::new(proposed));
                preferences.wake.notify_one();
            }
            Ok(json!({"ok": true, "unavailable_fields": unavailable_fields}))
        }
        "group_preference_inbox" => {
            let mut deliveries = Vec::new();
            let key_values = args["keys"].as_bool() == Some(true);
            for (slot, receipt) in inner.preference_inbox() {
                if matches!(receipt.body, Delivery::Key(_)) != key_values || !inner.receipt_current(&slot, &receipt) {
                    continue;
                }
                let group = group_for(slot.circle)?;
                deliveries.push(json!({
                    "group": hex(&group), "writer": slot.writer, "name": slot.name, "id": hex(&receipt.id), "delivery": receipt.body,
                }));
            }
            Ok(json!({"deliveries": deliveries}))
        }
        "group_preference_check" | "group_preference_ack" | "group_preference_hold" => {
            let id: [u8; 16] = unhex(args["id"].as_str().ok_or(Refused)?).map_err(|_| Refused)?;
            let mut current = false;
            if let Some((slot, receipt)) = inner.preference_inbox().into_iter().find(|(_, receipt)| receipt.id == id) {
                current = inner.receipt_current(&slot, &receipt);
                if current && method == "group_preference_hold" {
                    ensure!(matches!(receipt.body, Delivery::Key(_)), Refused);
                    let days = args["days"].as_u64().ok_or(Refused)?;
                    inner.circles.prepare_key_hold(&hex(&id), &slot.name, crate::now_ms(), days)?;
                }
                if method == "group_preference_ack" {
                    inner.remove_preference(&slot, &receipt, current || matches!(receipt.body, Delivery::Setting(_)));
                }
            }
            Ok(json!({"allowed": current}))
        }
        "group_preference_hold_ids" => Ok(json!({"ids": inner.circles.key_hold_ids()?})),
        "group_preference_hold_local" | "group_preference_hold_commit" | "group_preference_hold_remove" => {
            let id: [u8; 16] = unhex(args["id"].as_str().ok_or(Refused)?).map_err(|_| Refused)?;
            let id = hex(&id);
            if method == "group_preference_hold_local" {
                let name = args["name"].as_str().filter(|name| key_name(name)).ok_or(Refused)?;
                let days = args["days"].as_u64().ok_or(Refused)?;
                inner.circles.prepare_key_hold(&id, name, crate::now_ms(), days)?;
                return Ok(json!({"allowed": true}));
            }
            if method == "group_preference_hold_commit" {
                let row = inner.circles.commit_key_hold(&id)?;
                if let Some((name, true)) = &row {
                    inner.run.lock().unwrap().push_note(format!("API key {name} · Restore it from Recently deleted"),
                        Some(format!("api_key:{id}")));
                    crate::say(&format!("API key held: {name}"));
                }
                return Ok(json!({"present": row.is_some()}));
            } else {
                inner.circles.remove_key_hold(&id)?;
            }
            Ok(json!({"ok": true}))
        }
        _ => Err(Refused.into()),
    }
}
