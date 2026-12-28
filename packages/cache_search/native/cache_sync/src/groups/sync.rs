//! Local admission and capability state for group data exchange.

use super::*;
use crate::circles::{Audience, Circle, ItemId};
use anyhow::ensure;
pub use cache_rns::Asker;
use std::time::{Duration, Instant};

pub(super) const VERSIONS: &[u16] = &[1];
pub(super) const MAX_VERSIONS: usize = 16;
const CAPABILITY_TTL: Duration = Duration::from_secs(15 * 60);
const PROBE_INTERVAL: Duration = Duration::from_secs(5 * 60);

/// The exact signed head required by a group data request.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct RosterHead {
    pub version: u64,
    pub hash: cache_groups::Hash,
    pub key_epoch: u32,
}

impl From<&Roster> for RosterHead {
    fn from(roster: &Roster) -> Self {
        Self {
            version: roster.version,
            hash: roster.hash(),
            key_epoch: roster.epoch,
        }
    }
}

/// Local binding for deferred work. Store it with a cursor, retry, delivery or import.
/// Each device issues its own binding after checking its policy.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScopeGeneration {
    local: PublicKey,
    peer: PublicKey,
    circle: Circle,
    version: u16,
    roster: RosterScope,
    selection: [u8; 16],
}

impl ScopeGeneration {
    pub(crate) fn request(self) -> Request {
        Request { circle: self.circle, head: self.roster.head, version: self.version }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct RosterScope {
    head: RosterHead,
    generation: [u8; 16],
}

impl From<&GroupState> for RosterScope {
    fn from(group: &GroupState) -> Self {
        Self {
            head: group.chain.head().into(),
            generation: group.sync_generation(),
        }
    }
}

impl ScopeGeneration {
    pub(crate) fn selection(self) -> [u8; 16] {
        self.selection
    }
}

impl RosterScope {
    pub(super) fn matches(self, cursor: &RosterCursor) -> bool {
        self.head.version == cursor.version && hex(&self.head.hash) == cursor.hash
    }
}

#[derive(Debug, Clone, Copy)]
pub struct Request {
    pub circle: Circle,
    pub head: RosterHead,
    pub version: u16,
}

/// A concrete item is required for item data, including inline bytes, metadata,
/// dependent files and ranges. Resolve its identity within the requested circle.
#[derive(Debug, Clone, Copy)]
pub enum Resource<'a> {
    View,
    /// An outgoing file view can still carry retirement markers after switch-off.
    History,
    Item(&'a ItemId),
    Tombstone(&'a ItemId),
    /// Incoming publication without a local item. Resolve known publications
    /// first so an existing item's exclusion also applies to its updates.
    NewItem,
    Setting(&'a str),
    Key(&'a str),
    /// Incoming value offered under the author's explicit tick.
    KeyDelivery,
}

#[derive(Debug, Clone, Copy)]
pub enum Operation<'a> {
    Discover,
    Send(Resource<'a>),
    Receive(Resource<'a>),
}

/// The same refusal covers every failed check, including missing and excluded items.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Refused;

impl std::fmt::Display for Refused {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("group sync refused")
    }
}

impl std::error::Error for Refused {}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum Compatibility {
    Compatible { version: u16 },
    UpdateRequired,
    Unknown,
}

#[derive(Debug, Serialize)]
pub struct MemberStatus {
    pub device: PublicKey,
    pub compatibility: Compatibility,
}

struct Observation {
    scope: RosterScope,
    compatibility: Compatibility,
    when: Instant,
}

#[derive(Default)]
pub(super) struct Capabilities(HashMap<(GroupId, PublicKey), Observation>);

impl Capabilities {
    fn get(&self, group: GroupId, peer: PublicKey, scope: RosterScope) -> Compatibility {
        self.0
            .get(&(group, peer))
            .filter(|known| known.scope == scope && known.when.elapsed() < CAPABILITY_TTL)
            .map_or(Compatibility::Unknown, |known| known.compatibility)
    }

    pub(super) fn observe(
        &mut self,
        group: GroupId,
        peer: PublicKey,
        scope: RosterScope,
        versions: Option<&[u16]>,
    ) -> bool {
        let key = (group, peer);
        let previous = self.get(group, peer, scope);
        // Retain the time of an unavailable observation so an earlier probe
        // cannot overwrite it. A complete legacy reply passes an empty slice.
        let compatibility = versions.map_or(Compatibility::Unknown, |versions| {
            VERSIONS.iter().rev().copied().find(|version| versions.contains(version))
                .map_or(Compatibility::UpdateRequired, |version| Compatibility::Compatible { version })
        });
        if self.0.len() >= notices::MAX_NOTICES && !self.0.contains_key(&key) {
            self.0.retain(|_, known| known.when.elapsed() < CAPABILITY_TTL);
            if self.0.len() >= notices::MAX_NOTICES {
                let oldest = self
                    .0
                    .iter()
                    .min_by_key(|(_, known)| known.when)
                    .map(|(key, _)| *key)
                    .expect("full cache");
                self.0.remove(&oldest);
            }
        }
        self.0.insert(
            key,
            Observation {
                scope,
                compatibility,
                when: Instant::now(),
            },
        );
        previous != compatibility
    }
}

pub(super) fn current_group<'a>(
    saved: &'a Saved,
    group: &GroupId,
    me: PublicKey,
    peer: PublicKey,
) -> Option<&'a GroupState> {
    let g = saved.get(group)?;
    let head = g.chain.head();
    (!saved.sharing_off() && me != peer && head.member(&me).is_some() && head.member(&peer).is_some()).then_some(g)
}

impl Inner {
    pub(super) fn sync_scope(&self, group: GroupId, peer: PublicKey) -> Option<RosterScope> {
        let saved = self.groups.saved.lock().unwrap();
        current_group(&saved, &group, self.device.public(), peer).map(RosterScope::from)
    }

    pub(super) fn observe_sync(
        &self,
        group: GroupId,
        peer: PublicKey,
        scope: RosterScope,
        started: Instant,
        versions: Option<&[u16]>,
    ) {
        let saved = self.groups.saved.lock().unwrap();
        if current_group(&saved, &group, self.device.public(), peer).map(RosterScope::from) != Some(scope) {
            return;
        }
        let mut caps = self.groups.sync_capabilities.lock().unwrap();
        // A response or timeout from this earlier probe cannot replace a
        // successful incoming offer observed while the probe was in flight.
        if caps.0.get(&(group, peer)).is_none_or(|known| known.when < started)
            && caps.observe(group, peer, scope, versions)
        {
            self.groups.bump();
            if self.group_exchange {
                self.circles.group_wake.notify_one();
            }
        }
    }

    pub(crate) async fn sync_discovery_loop(self: Arc<Self>) {
        while !self.stop.load(Ordering::Relaxed) {
            tokio::time::sleep(PROBE_INTERVAL).await;
            if self.net.group_rid().is_none() {
                continue;
            }
            let peers: Vec<_> = {
                let saved = self.groups.saved.lock().unwrap();
                let me = self.device.public();
                saved
                    .groups
                    .iter()
                    .filter(|g| !saved.sharing_off() && g.chain.head().member(&me).is_some())
                    .flat_map(|g| {
                        g.chain
                            .head()
                            .members
                            .iter()
                            .filter(move |m| m.dev != me)
                            .map(|m| (g.id(), m.dev))
                    })
                    .collect()
            };
            for (group, peer) in peers {
                if self.stop.load(Ordering::Relaxed) {
                    return;
                }
                self.probe_group_sync(group, peer).await;
            }
        }
    }

    pub(crate) async fn probe_group_sync(self: &Arc<Self>, group: GroupId, peer: PublicKey) -> Compatibility {
        if self.sync_scope(group, peer).is_none() {
            return Compatibility::Unknown;
        }
        let from = peer.to_string();
        let mut checked = self.fetch_roster_checked(group, &from, true).await;
        // A catch-up can establish a new local head. Advertise that exact
        // head in a fresh exchange before using the new scope.
        if matches!(checked, Ok(Some(true))) && self.sync_scope(group, peer).is_some() {
            checked = self.fetch_roster_checked(group, &from, true).await;
        }
        if checked.is_err_and(|err| err.is::<UnverifiedRosterHead>()) {
            return Compatibility::Unknown;
        }
        let saved = self.groups.saved.lock().unwrap();
        let Some(g) = current_group(&saved, &group, self.device.public(), peer) else {
            return Compatibility::Unknown;
        };
        self.groups.sync_capabilities.lock().unwrap().get(group, peer, g.into())
    }
}

impl SyncEngine {
    /// Open new group work with no prior binding. For existing work, pass its
    /// original generation and repeat the check after a wait or reconnect, and
    /// before releasing bytes or applying writes. Use the device authenticated
    /// by the transport, including when it is also Linked.
    pub fn authorize_group_sync(
        &self,
        asker: Asker,
        request: Request,
        operation: Operation<'_>,
        bound: Option<ScopeGeneration>,
    ) -> std::result::Result<ScopeGeneration, Refused> {
        self.inner.authorize_group_sync(asker, request, operation, bound)
    }

    /// Local status for the current roster. Observations expire and start
    /// unknown after reopening the engine.
    pub fn group_sync_status(&self, group: GroupId) -> Option<(RosterHead, Vec<MemberStatus>)> {
        self.inner.group_sync_status(group)
    }

    /// Reconcile the roster and re-probe a current peer, for example after an
    /// upgrade or before resuming work on a fresh connection.
    pub fn probe_group_sync(&self, group: GroupId, peer: PublicKey) -> Compatibility {
        self.rt.block_on(self.inner.probe_group_sync(group, peer))
    }
}

impl Inner {
    pub(crate) fn authorize_group_sync(
        &self,
        asker: Asker,
        request: Request,
        operation: Operation<'_>,
        bound: Option<ScopeGeneration>,
    ) -> std::result::Result<ScopeGeneration, Refused> {
        self.with_group_sync(asker, request, operation, bound, Ok)
    }

    /// Keep the signed roster stable through the final catalogue commit.
    pub(crate) fn with_group_sync<T, E>(
        &self,
        asker: Asker,
        request: Request,
        operation: Operation<'_>,
        bound: Option<ScopeGeneration>,
        commit: impl FnOnce(ScopeGeneration) -> std::result::Result<T, E>,
    ) -> std::result::Result<T, E>
    where E: From<Refused>,
    {
        if !self.group_exchange || self.stop.load(Ordering::Relaxed) {
            return Err(Refused.into());
        }
        let Audience::Group(group) = request.circle.audience else {
            return Err(Refused.into());
        };
        let (Asker::Linked(peer) | Asker::Member(peer)) = asker else {
            return Err(Refused.into());
        };
        // Hold the live roster through the policy check. The network's tables
        // can still describe the old membership during a roster commit.
        let saved = self.groups.saved.lock().unwrap();
        let local = self.device.public();
        let g = current_group(&saved, &group, local, peer).ok_or(Refused)?;
        let roster = RosterScope::from(g);
        let compatible = Compatibility::Compatible {
            version: request.version,
        };
        if roster.head != request.head
            || bound.is_some_and(|b| {
                b.local != local
                    || b.peer != peer
                    || b.circle != request.circle
                    || b.version != request.version
                    || b.roster != roster
            })
            || self.groups.sync_capabilities.lock().unwrap().get(group, peer, roster) != compatible
        {
            return Err(Refused.into());
        }
        let selection = self
            .circles
            .check_group_policy(request.circle, operation, bound.map(|b| b.selection))?;
        commit(ScopeGeneration {
            local,
            peer,
            circle: request.circle,
            version: request.version,
            roster,
            selection,
        })
    }

    pub(crate) fn reconcile_group_routes(&self) -> Result<crate::circles::CurrentMembers> {
        let saved = self.groups.saved.lock().unwrap();
        self.reconcile_group_routes_locked(&saved)
    }

    fn reconcile_group_routes_locked(&self, saved: &Saved) -> Result<crate::circles::CurrentMembers> {
        let me = self.device.public();
        // A temporary layout hold suspends routes without retiring their catalogue entries.
        let members = saved.groups.iter().filter(|group| !saved.off && group.chain.head().member(&me).is_some())
            .map(|group| (group.id(), group.chain.head().members.iter().filter(|member| member.dev != me)
                .map(|member| (member.dev.to_string(), (member.added_at, member.seniority))).collect()))
            .collect();
        self.circles.reconcile_group_members(&members, self.active_linked_folders())?;
        Ok(if saved.held { Default::default() } else { members })
    }

    pub(crate) fn group_bridge_snapshot(&self) -> Result<Value> {
        use crate::circles::bridge;
        if !self.circles.bridge_available() {
            return Ok(bridge::unavailable());
        }
        let saved = self.groups.saved.lock().unwrap();
        let members = self.reconcile_group_routes_locked(&saved)?;
        let me = self.device.public();
        let groups = {
            let caps = self.groups.sync_capabilities.lock().unwrap();
            saved.groups.iter().filter(|group| group.chain.head().member(&me).is_some()).map(|group| {
                let id = group.id();
                let scope = RosterScope::from(group);
                let update_required = group.chain.head().members.iter().any(|member| {
                    member.dev != me && members.contains_key(&id)
                        && caps.get(id, member.dev, scope) == Compatibility::UpdateRequired
                });
                bridge::Group { id, name: group.chain.head().name.clone(), on: !saved.sharing_off(), update_required }
            }).collect::<Vec<_>>()
        };
        Ok(self.circles.group_snapshot(&groups))
    }

    pub(crate) fn group_bridge_lookup(&self, args: &Value) -> Result<Value> {
        let saved = self.groups.saved.lock().unwrap();
        if saved.sharing_off() {
            return Ok(json!({"enabled":true,"item":null}));
        }
        ensure!(self.circles.bridge_available(), "circle catalogue unavailable");
        self.reconcile_group_routes_locked(&saved)?;
        match (args.get("path"), args.get("unit")) {
            (Some(path), None) => {
                let path = path.as_str().context("path must be text")?;
                self.circles.group_item_for_path(Path::new(path))
            }
            (None, Some(unit)) => {
                let folder = serde_json::from_value(unit["folder"].clone()).context("unit folder is required")?;
                let name = unit["name"].as_str().context("unit name is required")?;
                self.circles.group_item_for_unit(folder, name)
            }
            _ => bail!("provide exactly one item path or inventory unit"),
        }
    }

    /// Check whether a queued hold still belongs to this roster and selection, even while its author is offline.
    pub(crate) fn group_hold_binding_is_current(&self, peer: PublicKey, bound: ScopeGeneration) -> bool {
        let Audience::Group(group) = bound.circle.audience else { return false };
        let local = self.device.public();
        if !self.group_exchange || bound.local != local || bound.peer != peer || !VERSIONS.contains(&bound.version) {
            return false;
        }
        let saved = self.groups.saved.lock().unwrap();
        current_group(&saved, &group, local, peer).is_some_and(|g| RosterScope::from(g) == bound.roster)
            && self.circles.check_group_policy(bound.circle, Operation::Receive(Resource::View), Some(bound.selection)).is_ok()
    }

    /// Holds [id] for the groups that use it. False: no group uses it, nothing was held, and the caller deletes the file itself.
    pub(crate) fn record_local_group_delete(&self, id: &crate::circles::ItemId) -> Result<bool> {
        let unused = self.with_local_delete_authority(|current, _| Ok(self.circles.is_unused_by_groups(id, current)))?;
        if unused {
            return Ok(false);
        }
        let member = self.saved.lock().unwrap().name.clone();
        let pending = self.with_local_delete_authority(|current, shares| {
            self.circles.prepare_local_group_delete(id, current, member, shares)
        })?;
        let operation = pending.id().to_owned();
        let result = self.circles.verify_local_group_delete(pending).and_then(|verified| {
            self.with_local_delete_authority(|current, shares| {
                self.circles.commit_local_group_delete(verified, current, shares)
            })
        });
        match result {
            Ok(held) => {
                if let Some(held) = held {
                    if let Err(error) = self.announce_group_deletion(&held) {
                        self.note(format!("Could not confirm the deletion alert: {error:#}"));
                    }
                }
                self.wake.notify_one();
                Ok(true)
            }
            Err(error) => {
                if let Err(settle) = self.circles.cancel_local_group_delete(&operation) {
                    self.note(format!("Could not settle an interrupted local deletion: {settle:#}"));
                }
                Err(error)
            }
        }
    }

    fn with_local_delete_authority<T>(
        &self, act: impl FnOnce(&BTreeMap<GroupId, String>, &BTreeMap<String, PathBuf>) -> Result<T>,
    ) -> Result<T> {
        let saved = self.groups.saved.lock().unwrap();
        ensure!(self.group_exchange && !saved.sharing_off(), Refused);
        ensure!(self.circles.bridge_available(), "circle catalogue unavailable");
        let me = self.device.public();
        let current = saved.groups.iter().filter(|group| group.chain.head().member(&me).is_some())
            .map(|group| (group.id(), group.chain.head().name.clone())).collect();
        let _update = self.linked_offer_updates.lock().unwrap();
        act(&current, &self.canonical_shares())
    }

    pub(crate) fn group_sync_status(&self, group: GroupId) -> Option<(RosterHead, Vec<MemberStatus>)> {
        let saved = self.groups.saved.lock().unwrap();
        let g = saved.get(&group)?;
        let scope = RosterScope::from(g);
        let me = self.device.public();
        let caps = self.groups.sync_capabilities.lock().unwrap();
        let rows = g
            .chain
            .head()
            .members
            .iter()
            .filter(|m| m.dev != me)
            .map(|m| {
                let compatibility = if current_group(&saved, &group, me, m.dev).is_some() {
                    caps.get(group, m.dev, scope)
                } else {
                    Compatibility::Unknown
                };
                MemberStatus {
                    device: m.dev,
                    compatibility,
                }
            })
            .collect();
        Some((scope.head, rows))
    }
}
