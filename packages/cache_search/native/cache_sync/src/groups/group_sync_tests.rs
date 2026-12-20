use super::*;
use crate::{
    circles::{Circle, Folder, ItemId, Kind, Selection, SettingsMode},
    group_sync::{Asker, Compatibility, Operation, Refused, Request, Resource, ScopeGeneration},
};

fn open(dir: &Path, exchange: bool) -> SyncEngine {
    let cfg = serde_json::from_value(json!({"dir": dir, "reticulum": false, "group_exchange": exchange})).unwrap();
    SyncEngine::open(cfg).unwrap()
}

fn make_group(host: &SyncEngine, peer: &SecretKey) -> GroupId {
    let id = cache_groups::new_group_id();
    let first = Roster::create(id, "Group sync fixture", &host.inner.device, [1; 64], now_ms());
    {
        let mut saved = host.inner.groups.saved.lock().unwrap();
        saved.groups.push(GroupState::new(first).unwrap());
        host.inner.groups.save(&saved).unwrap();
    }
    admit(host, id, peer, [2; 64], None);
    id
}

fn choose(host: &SyncEngine, circle: Circle) {
    host.circles()
        .set_selection(
            circle,
            Selection {
                enabled: true,
                ..Default::default()
            },
        )
        .unwrap();
}

fn request(host: &SyncEngine, group: GroupId, kind: Kind) -> Request {
    Request {
        circle: Circle::group(group, kind),
        version: 1,
        head: (&head(host, group)).into(),
    }
}

fn negotiate(host: &SyncEngine, group: GroupId, peer: PublicKey) {
    let mut query = cursor(group, &head(host, group));
    query["group_sync_versions"] = json!([1]);
    let response: Rosters = serde_json::from_slice(&reply(host, &peer, query)).unwrap();
    assert_eq!(response.group_sync_versions.as_deref().and_then(sync_versions), Some(vec![1]));
}

fn discover(
    host: &SyncEngine,
    ask: Asker,
    request: Request,
    bound: Option<ScopeGeneration>,
) -> Result<ScopeGeneration, Refused> {
    host.authorize_group_sync(ask, request, Operation::Discover, bound)
}

#[test]
fn authorization_checks_the_requested_group_and_current_item_policy() {
    let tmp = tempfile::tempdir().unwrap();
    let host = open(tmp.path(), true);
    let (peer, other, outsider) = (SecretKey::generate(), SecretKey::generate(), SecretKey::generate());
    let group = make_group(&host, &peer);
    let elsewhere = make_group(&host, &other);
    let req = request(&host, group, Kind::Library);
    let linked = Asker::Linked(peer.public());
    let member = Asker::Member(peer.public());
    let initial = discover(&host, linked, req, None);
    assert_eq!(initial, Err(Refused));
    choose(&host, req.circle);

    // An authenticated member without a capability observation is unknown.
    assert_eq!(
        host.group_sync_status(group).unwrap().1[0].compatibility,
        Compatibility::Unknown
    );
    assert_eq!(discover(&host, linked, req, None), Err(Refused));
    let scope = host.inner.sync_scope(group, peer.public()).unwrap();
    host.inner.observe_sync(group, peer.public(), scope, std::time::Instant::now(), Some(&[99]));
    let snapshot = host.call("group_snapshot", &json!({})).unwrap();
    let group_snapshot = snapshot["groups"].as_array().unwrap().iter()
        .find(|row| row["group"] == hex(&group)).unwrap();
    let library = group_snapshot["kinds"].as_array().unwrap().iter().find(|row| row["kind"] == "library").unwrap();
    assert_eq!(library["status"], "update_required");
    negotiate(&host, group, peer.public());
    negotiate(&host, elsewhere, other.public());
    assert_eq!(discover(&host, linked, req, None), discover(&host, member, req, None));
    assert!(discover(&host, linked, req, None).is_ok());
    for inappropriate in [
        Asker::Unlinked,
        Asker::Member(other.public()),
        Asker::Linked(outsider.public()),
    ] {
        assert_eq!(discover(&host, inappropriate, req, None), Err(Refused));
    }
    assert_eq!(
        discover(&host, linked, Request { version: 2, ..req }, None),
        Err(Refused)
    );
    assert_eq!(
        discover(
            &host,
            linked,
            Request {
                circle: Circle::linked(Kind::Library),
                ..req
            },
            None
        ),
        Err(Refused)
    );

    let root = tmp.path().join("books");
    std::fs::create_dir(&root).unwrap();
    let path = root.join("book.zim");
    std::fs::write(&path, b"test book").unwrap();
    std::fs::File::open(&path)
        .unwrap()
        .set_times(
            std::fs::FileTimes::new()
                .set_modified(std::time::UNIX_EPOCH + std::time::Duration::from_secs(1_600_000_000)),
        )
        .unwrap();
    host.register_circle_root(Folder::Library, &root).unwrap();
    host.rescan_circle_items().unwrap();
    let id = host.circles().items(Kind::Library).into_keys().next().unwrap();
    let nonexistent: ItemId = serde_json::from_value(json!("missing-item")).unwrap();
    let send = |id| host.authorize_group_sync(linked, req, Operation::Send(Resource::Item(id)), None);
    let bound = send(&id).unwrap();
    let mut policy = host.circles().selection(req.circle);
    policy.items.insert(id.clone(), false);
    host.circles().set_selection(req.circle, policy).unwrap();
    assert_eq!(send(&id), send(&nonexistent));
    assert_eq!(send(&id).unwrap_err().to_string(), "group sync refused");
    assert_eq!(
        host.authorize_group_sync(linked, req, Operation::Receive(Resource::Item(&id)), None),
        Err(Refused)
    );
    assert_eq!(discover(&host, linked, req, Some(bound)), Err(Refused));
    host.close();
}

#[test]
fn signed_removal_approval_does_not_revoke_access_until_the_roster_changes() {
    let tmp = tempfile::tempdir().unwrap();
    let host = open(tmp.path(), true);
    let (member, approver) = (SecretKey::generate(), SecretKey::generate());
    let group = make_group(&host, &member);
    admit(&host, group, &approver, [3; 64], Some(&member));
    let request = request(&host, group, Kind::Library);
    choose(&host, request.circle);
    negotiate(&host, group, member.public());
    let ask = Asker::Member(member.public());
    let send = Operation::Send(Resource::View);
    let bound = host.authorize_group_sync(ask, request, send, None).unwrap();

    let approval = {
        let saved = host.inner.groups.saved.lock().unwrap();
        let rosters = saved.get(&group).unwrap().chain.rosters();
        let parent = rosters.last().unwrap();
        let since = parent.member(&member.public()).unwrap().added_at;
        let approval = Approval::sign(
            &approver, group, ApprovalKind::Remove, Some(member.public()), "", since, parent.version, "removal",
        );
        let now = now_ms();
        let remove = PendingOp { by: host.inner.device.public(), t: now, op: Op::Remove(member.public()) };
        let proposed = apply(parent, &[remove], &[], &host.inner.device, now).unwrap().unwrap();
        Proofs::of_approval(&approval).check_in(rosters, &proposed.roster).unwrap();
        approval
    };
    assert_eq!(host.authorize_group_sync(ask, request, send, Some(bound)), Ok(bound));
    remove_now(&host.inner, &json!({"group":hex(&group),"dev":member.public()}), Some(&approval)).unwrap();
    assert_eq!(host.authorize_group_sync(ask, request, send, Some(bound)), Err(Refused));
    host.close();
}

#[test]
fn choice_switch_and_settings_direction_invalidate_work_across_restart() {
    let tmp = tempfile::tempdir().unwrap();
    let host = open(tmp.path(), true);
    let peer = SecretKey::generate();
    let who = Asker::Member(peer.public());
    let group = make_group(&host, &peer);
    let req = request(&host, group, Kind::Library);
    choose(&host, req.circle);
    negotiate(&host, group, peer.public());
    let bound = discover(&host, who, req, None).unwrap();
    choose(&host, req.circle);
    assert_eq!(
        discover(&host, who, req, Some(bound)),
        Ok(bound),
        "a no-op changes no generation"
    );
    host.circles().set_selection(req.circle, Selection::default()).unwrap();
    assert_eq!(discover(&host, who, req, Some(bound)), Err(Refused));
    choose(&host, req.circle);
    let renewed = discover(&host, who, req, None).unwrap();
    assert_ne!(bound, renewed);

    let settings = request(&host, group, Kind::Settings);
    let keys = request(&host, group, Kind::ApiKeys);
    let mut mode = Selection {
        enabled: true,
        settings_mode: SettingsMode::SendMine,
        settings: ["included".into()].into(),
        ..Default::default()
    };
    host.circles().set_selection(settings.circle, mode.clone()).unwrap();
    host.circles()
        .set_selection(
            keys.circle,
            Selection {
                enabled: true,
                key_names: ["selected".into()].into(),
                ..Default::default()
            },
        )
        .unwrap();
    assert!(host
        .authorize_group_sync(who, settings, Operation::Send(Resource::Setting("included")), None)
        .is_ok());
    assert_eq!(
        host.authorize_group_sync(who, settings, Operation::Send(Resource::Setting("excluded")), None),
        Err(Refused)
    );
    let key = Resource::Key("selected");
    let delivery = host
        .authorize_group_sync(who, keys, Operation::Send(key), None)
        .unwrap();
    assert_eq!(
        host.authorize_group_sync(who, keys, Operation::Send(Resource::Key("new")), None),
        Err(Refused)
    );
    assert_eq!(
        host.authorize_group_sync(who, keys, Operation::Receive(key), None),
        Err(Refused)
    );
    mode.settings_mode = SettingsMode::Match;
    host.circles().set_selection(settings.circle, mode).unwrap();
    assert_eq!(
        host.authorize_group_sync(who, keys, Operation::Send(key), Some(delivery)),
        Err(Refused)
    );
    let new_delivery = host
        .authorize_group_sync(who, keys, Operation::Receive(key), None)
        .unwrap();
    // Round-trip a staged binding through its on-disk representation.
    let persisted = serde_json::from_slice(&serde_json::to_vec(&renewed).unwrap()).unwrap();
    host.close();

    let host = open(tmp.path(), true);
    assert_eq!(
        discover(&host, who, req, Some(persisted)),
        Err(Refused),
        "compatibility must be rediscovered"
    );
    negotiate(&host, group, peer.public());
    assert_eq!(discover(&host, who, req, Some(bound)), Err(Refused));
    assert_eq!(discover(&host, who, req, Some(persisted)), Ok(renewed));
    assert_eq!(
        host.authorize_group_sync(who, keys, Operation::Receive(key), Some(new_delivery)),
        Ok(new_delivery)
    );
    host.call("groups_set_enabled", &json!({"on": false})).unwrap();
    assert_eq!(discover(&host, who, req, Some(renewed)), Err(Refused));
    let mut query = cursor(group, &head(&host, group));
    query["group_sync_versions"] = json!([1]);
    let response: Rosters = serde_json::from_slice(&reply(&host, &peer.public(), query)).unwrap();
    assert_eq!(response.group_sync_versions.as_deref().map(serde_json::value::RawValue::get), Some("null"));
    host.close();

    let host = open(tmp.path(), true);
    assert_eq!(discover(&host, who, req, None), Err(Refused));
    host.call("groups_set_enabled", &json!({"on": true})).unwrap();
    negotiate(&host, group, peer.public());
    assert_eq!(discover(&host, who, req, Some(renewed)), Err(Refused));
    assert!(discover(&host, who, req, None).is_ok());
    host.close();

    let host = open(tmp.path(), false);
    negotiate(&host, group, peer.public());
    assert_eq!(
        host.group_sync_status(group).unwrap().1[0].compatibility,
        Compatibility::Compatible { version: 1 }
    );
    assert_eq!(
        discover(&host, who, req, None),
        Err(Refused),
        "capability never overrides the exchange flag"
    );
    host.close();
}

#[test]
fn joined_left_and_removed_members_invalidate_even_with_stale_network_identity_and_after_restart() {
    let tmp = tempfile::tempdir().unwrap();
    let mut host = open(tmp.path(), true);
    let (peer, third) = (SecretKey::generate(), SecretKey::generate());
    let who = Asker::Member(peer.public());
    let group = make_group(&host, &peer);
    choose(&host, Circle::group(group, Kind::Library));
    negotiate(&host, group, peer.public());
    let mut req = request(&host, group, Kind::Library);
    let mut bound = discover(&host, who, req, None).unwrap();
    let third_who = Asker::Member(third.public());

    for change in ["join", "leave", "rejoin", "remove"] {
        let prior = head(&host, group);
        let third_before = if prior.member(&third.public()).is_some() {
            negotiate(&host, group, third.public());
            Some(discover(&host, third_who, req, None).unwrap())
        } else {
            None
        };
        match change {
            "join" | "rejoin" => {
                admit(&host, group, &third, [3; 64], None);
            }
            "leave" => {
                let note = LeaveNote::sign(&third, group, prior.version, now_ms());
                host.inner
                    .leave_serve(third.public(), &serde_json::to_vec(&note).unwrap())
                    .unwrap();
            }
            "remove" => {
                let mut saved = host.inner.groups.saved.lock().unwrap();
                let group = saved.get_mut(&group).unwrap();
                let op = PendingOp {
                    by: host.inner.device.public(),
                    t: now_ms(),
                    op: Op::Remove(third.public()),
                };
                assert!(host.inner.commit_ops(group, &[op], &[], None).unwrap().unwrap().1);
                // Save without refreshing the network tables. Asker still describes its old authenticated link.
                host.inner.groups.save(&saved).unwrap();
            }
            _ => unreachable!(),
        }
        let now = request(&host, group, Kind::Library);
        assert!(now.head.version > req.head.version);
        assert_eq!(discover(&host, who, req, Some(bound)), Err(Refused));
        assert_eq!(
            discover(&host, who, now, None),
            Err(Refused),
            "new head needs negotiation"
        );
        if let Some(third_bound) = third_before {
            assert_eq!(now.head.key_epoch, req.head.key_epoch + 1);
            let saved = host.inner.groups.saved.lock().unwrap();
            let group = saved.get(&group).unwrap();
            assert!(group.member_in_epoch(&peer.public(), req.head.key_epoch));
            assert!(group.keys.get(req.head.key_epoch).is_some());
            drop(saved);
            assert_eq!(discover(&host, third_who, now, Some(third_bound)), Err(Refused));
        }
        negotiate(&host, group, peer.public());
        assert_eq!(discover(&host, who, now, Some(bound)), Err(Refused));
        let fresh = discover(&host, who, now, None).unwrap();
        let historical_epoch = Request {
            head: crate::group_sync::RosterHead {
                key_epoch: req.head.key_epoch,
                ..now.head
            },
            ..now
        };
        if historical_epoch.head != now.head {
            assert_eq!(discover(&host, who, historical_epoch, None), Err(Refused));
        }
        host.close();
        host = open(tmp.path(), true);
        negotiate(&host, group, peer.public());
        assert_eq!(
            discover(&host, who, now, Some(bound)),
            Err(Refused),
            "{change} persisted"
        );
        assert_eq!(discover(&host, who, now, Some(fresh)), Ok(fresh));
        req = now;
        bound = fresh;
    }
    host.close();
}

#[test]
fn same_version_fork_and_key_only_rotation_retire_the_previous_scope_after_restart() {
    let tmp = tempfile::tempdir().unwrap();
    let host = open(tmp.path(), true);
    let peer = SecretKey::generate();
    let who = Asker::Member(peer.public());
    let group = make_group(&host, &peer);
    choose(&host, Circle::group(group, Kind::Library));
    let base = head(&host, group);
    let loser = base.next("Losing branch", base.epoch, base.members.clone(), &peer, base.t + 1);
    let winner = base.next(
        "Winning branch",
        base.epoch,
        base.members.clone(),
        &host.inner.device,
        base.t + 2,
    );
    let loser_proof = Approval::sign(
        &host.inner.device,
        group,
        ApprovalKind::Rename,
        None,
        &loser.name,
        0,
        base.version,
        "loser",
    );
    let winner_proof = Approval::sign(
        &peer,
        group,
        ApprovalKind::Rename,
        None,
        &winner.name,
        0,
        base.version,
        "winner",
    );
    assert!(winner.beats(&loser));
    assert!(host
        .inner
        .adopt_rosters(group, &[loser], &Proofs::of_approval(&loser_proof))
        .unwrap());
    negotiate(&host, group, peer.public());
    let old = request(&host, group, Kind::Library);
    let old_bound = discover(&host, who, old, None).unwrap();
    assert!(host
        .inner
        .adopt_rosters(
            group,
            std::slice::from_ref(&winner),
            &Proofs::of_approval(&winner_proof)
        )
        .unwrap());
    let adopted = request(&host, group, Kind::Library);
    assert_eq!(old.head.version, adopted.head.version);
    assert_eq!(old.head.key_epoch, adopted.head.key_epoch);
    assert_ne!(old.head.hash, adopted.head.hash);
    assert_eq!(head(&host, group), winner);
    negotiate(&host, group, peer.public());
    assert_eq!(discover(&host, who, old, None), Err(Refused));
    assert_eq!(discover(&host, who, adopted, Some(old_bound)), Err(Refused));
    let adopted_bound = discover(&host, who, adopted, None).unwrap();
    host.close();

    let host = open(tmp.path(), true);
    negotiate(&host, group, peer.public());
    assert_eq!(discover(&host, who, adopted, Some(old_bound)), Err(Refused));
    assert_eq!(discover(&host, who, adopted, Some(adopted_bound)), Ok(adopted_bound));
    {
        let mut saved = host.inner.groups.saved.lock().unwrap();
        let g = saved.get_mut(&group).unwrap();
        let rotation = winner.next(
            &winner.name,
            winner.epoch + 1,
            winner.members.clone(),
            &host.inner.device,
            winner.t + 1,
        );
        g.push_roster(rotation).unwrap();
        g.keys.rotate(g.chain.head()).unwrap();
        host.inner.groups.save(&saved).unwrap();
    }
    let rotated = request(&host, group, Kind::Library);
    assert_eq!(head(&host, group).members, winner.members);
    assert_eq!(rotated.head.key_epoch, adopted.head.key_epoch + 1);
    negotiate(&host, group, peer.public());
    assert_eq!(discover(&host, who, rotated, Some(adopted_bound)), Err(Refused));
    host.close();
    let host = open(tmp.path(), true);
    negotiate(&host, group, peer.public());
    assert_eq!(discover(&host, who, rotated, Some(adopted_bound)), Err(Refused));
    assert!(discover(&host, who, rotated, None).is_ok());
    host.close();
}

fn preference_wire(request: Request, group: GroupId, operation: Value) -> Vec<u8> {
    let mut envelope = json!({
        "version": request.version, "group_id": hex(&group), "kind": request.circle.kind,
        "roster_version": request.head.version, "roster_hash": hex(&request.head.hash), "key_epoch": request.head.key_epoch,
    });
    envelope.as_object_mut().unwrap().extend(operation.as_object().unwrap().clone());
    serde_json::to_vec(&envelope).unwrap()
}

fn serve_preferences(
    host: &SyncEngine, who: Asker, path: &str, request: Request, group: GroupId, operation: Value,
) -> Result<cache_rns::GroupReply> {
    let route = cache_rns::GroupRoute { speed: cache_rns::Speed::Fast, byte_cap: None, bluetooth: false };
    host.rt.block_on(host.inner.clone().serve_group_data(who, route, path, &preference_wire(request, group, operation)))
}

fn publish_preferences(host: &SyncEngine, group: GroupId, events: Value, keys: Value) -> Result<Value> {
    let status = host.call("group_preference_status", &json!({}))?;
    let policy = status["circles"].as_array().unwrap().iter().find(|row| row["group"] == hex(&group)).unwrap();
    host.call("group_preference_publish", &json!({
        "group": hex(&group), "roster": policy["roster"],
        "settings_generation": policy["settings_generation"], "keys_generation": policy["keys_generation"],
        "events": events, "keys": keys,
    }))
}

#[test]
fn preference_direction_pairs_and_field_exclusions_use_only_current_group_paths() {
    const SETTINGS: &str = "/cache/group/sync/v1/settings";
    let tmp = tempfile::tempdir().unwrap();
    let host = open(&tmp.path().join("send"), true);
    let taker = open(&tmp.path().join("take"), true);
    let group = make_group(&host, &taker.inner.device);
    let saved = host.inner.groups.saved.lock().unwrap().clone();
    *taker.inner.groups.saved.lock().unwrap() = saved;
    negotiate(&host, group, taker.inner.device.public());
    negotiate(&taker, group, host.inner.device.public());
    let req = request(&host, group, Kind::Settings);
    let who = Asker::Member(taker.inner.device.public());
    let modes = [SettingsMode::Match, SettingsMode::SendMine, SettingsMode::TakeTheirs, SettingsMode::Off];
    for send in modes {
        host.circles().set_selection(req.circle, Selection {
            enabled: true, settings_mode: send, settings: ["appearance.theme".into(), "weather.watch_places".into()].into(),
            ..Selection::default()
        }).unwrap();
        if send.sends() {
            publish_preferences(&host, group, json!({"appearance.theme": {"revision": 10, "value": "dark"}}), json!({})).unwrap();
        }
        for take in modes {
            taker.circles().set_selection(req.circle, Selection {
                enabled: true, settings_mode: take, settings: ["appearance.theme".into()].into(), ..Selection::default()
            }).unwrap();
            let inbound = taker.authorize_group_sync(Asker::Member(host.inner.device.public()), req,
                Operation::Receive(Resource::Setting("appearance.theme")), None);
            let keys = taker.authorize_group_sync(Asker::Member(host.inner.device.public()),
                request(&taker, group, Kind::ApiKeys), Operation::Receive(Resource::KeyDelivery), None);
            assert_eq!(inbound.is_ok(), take.takes(), "{take:?}");
            assert_eq!(keys.is_ok(), take.takes(), "unticked import follows the Settings direction");
            let outgoing = serve_preferences(&host, who, SETTINGS, req, group, json!({
                "op":"settings", "fields":["appearance.theme", "weather.watch_places", "home.shortcuts"], "after":null
            }));
            assert_eq!(inbound.is_ok() && outgoing.is_ok(), send.sends() && take.takes(), "{send:?} to {take:?}");
            if let Ok(reply) = outgoing {
                assert!((reply.still_allowed)());
                let row: Value = serde_json::from_slice(&reply.body).unwrap();
                assert_eq!(row["direction"], json!(send));
                assert_eq!(row["writer"], json!(host.inner.device.public()));
                assert_eq!(row["included_fields"], json!(["appearance.theme"]));
                assert_eq!(row["events"]["appearance.theme"]["revision"], 10);
            }
        }
    }
    assert!(serve_preferences(&host, Asker::Linked(SecretKey::generate().public()), SETTINGS, req, group,
        json!({"op":"settings", "fields":["appearance.theme"], "after":null})).is_err());
    let disabled = open(&tmp.path().join("disabled"), false);
    assert_eq!(disabled.call("group_preference_status", &json!({})).unwrap(), json!({"enabled": false}));
    assert!(serve_preferences(&disabled, who, SETTINGS, req, group,
        json!({"op":"settings","fields":["appearance.theme"],"after":null})).is_err());
    disabled.close();
    taker.close();
    host.close();
}

#[test]
fn key_ticks_fence_a_prepared_value_and_a_removed_member() {
    const KEYS: &str = "/cache/group/sync/v1/keys";
    let tmp = tempfile::tempdir().unwrap();
    let host = open(tmp.path(), true);
    let peer = SecretKey::generate();
    let group = make_group(&host, &peer);
    let who = Asker::Member(peer.public());
    negotiate(&host, group, peer.public());
    let req = request(&host, group, Kind::ApiKeys);
    let settings = Circle::group(group, Kind::Settings);
    host.circles().set_selection(settings, Selection {
        enabled: true, settings_mode: SettingsMode::SendMine, ..Selection::default()
    }).unwrap();
    let tick = |on| host.circles().set_selection(req.circle, Selection {
        enabled: on, key_names: if on { ["search.kagi.key".into()].into() } else { Default::default() },
        ..Selection::default()
    }).unwrap();
    let dummy = concat!("e8-test-fixture-", "revocation-key");
    let publish = || {
        publish_preferences(&host, group, json!({}), json!({"search.kagi.key": {"revision": 12, "value": dummy}})).unwrap();
    };
    let offer = |scope| {
        let reply = serve_preferences(&host, who, KEYS, scope, group, json!({"op":"offer"})).unwrap();
        let row: Value = serde_json::from_slice(&reply.body).unwrap();
        assert_eq!(row["names"], json!({"search.kagi.key":12}));
        assert!(!row.to_string().contains(dummy), "the offer is names and revisions");
        row["generation"].clone()
    };
    tick(true);
    publish();
    let binding = offer(req);
    let query = |op: &str, generation: &Value| json!({"op":op,"name":"search.kagi.key","revision":12,"generation":generation});
    let prepared = serve_preferences(&host, who, KEYS, req, group, query("get", &binding)).unwrap();
    assert!((prepared.still_allowed)());
    tick(false);
    assert!(!(prepared.still_allowed)());
    assert!(serve_preferences(&host, who, KEYS, req, group, query("confirm", &binding)).is_err());
    tick(true);
    publish();
    let next_binding = offer(req);
    assert!(serve_preferences(&host, who, KEYS, req, group, query("get", &binding)).is_err());
    let prepared = serve_preferences(&host, who, KEYS, req, group, query("get", &next_binding)).unwrap();
    remove_now(&host.inner, &json!({"group": hex(&group), "dev": peer.public()}), None).unwrap();
    assert!(!(prepared.still_allowed)());
    assert!(serve_preferences(&host, who, KEYS, req, group, query("confirm", &next_binding)).is_err());
    let recovery = host.call("group_recovery_list", &json!({})).unwrap();
    let status = host.call("status", &json!({})).unwrap();
    assert!(!status.to_string().contains(dummy) && !recovery.to_string().contains(dummy), "public data contains no key value");
    host.close();
}

#[test]
fn saved_place_setting_waits_for_the_projected_places_circle_and_rechecks_its_selection() {
    const SETTINGS: &str = "/cache/group/sync/v1/settings";
    let tmp = tempfile::tempdir().unwrap();
    let host = open(tmp.path(), true);
    let peer = SecretKey::generate();
    let group = make_group(&host, &peer);
    let who = Asker::Member(peer.public());
    negotiate(&host, group, peer.public());
    let group_arg = hex(&group);
    let scope = request(&host, group, Kind::Settings);
    let field = "weather.watch_places";
    host.circles().set_selection(scope.circle, Selection {
        enabled: true, settings_mode: SettingsMode::SendMine, settings: [field.to_owned()].into(), ..Default::default()
    }).unwrap();
    let payload = || json!({field:{"revision":10,"value":["portable-place"],"added":{"portable-place":10}}});
    assert!(publish_preferences(&host, group, payload(), json!({})).is_err());
    let uuid = "91669323-48d9-8e04-8fdd-891f040087cb";
    host.call("group_notebook_select", &json!({"group":group_arg,"enabled":true,"choices":{}})).unwrap();
    let notebook = host.call("group_notebook_status", &json!({})).unwrap()["circles"][0].clone();
    host.call("group_notebook_publish", &json!({
        "group":group_arg, "generation":notebook["generation"], "roster":notebook["roster"], "uuid":uuid,
        "body":json!({"role":"saved_places","entries":{}}).to_string(),"media":{}
    })).unwrap();
    host.call("group_notebook_restrict", &json!({
        "group":group_arg, "generation":notebook["generation"], "roster":notebook["roster"], "keep":[uuid], "complete":true,
    })).unwrap();
    let policy = host.call("group_preference_status", &json!({})).unwrap()["circles"][0].clone();
    assert_eq!(policy["places"], true);
    host.call("group_preference_publish", &json!({
        "group":group_arg,"roster":policy["roster"],"settings_generation":policy["settings_generation"],
        "keys_generation":policy["keys_generation"],"places_generation":notebook["generation"],"events":payload(),"keys":{}
    })).unwrap();
    let ask = || serve_preferences(&host, who, SETTINGS, scope, group, json!({"op":"settings","fields":[field]})).unwrap();
    let prepared = ask();
    assert!((prepared.still_allowed)());
    let decoded: Value = serde_json::from_slice(&prepared.body).unwrap();
    assert_eq!(decoded["events"][field]["value"], json!(["portable-place"]));
    host.call("group_notebook_select", &json!({"group":group_arg,"enabled":true,"choices":{uuid:false}})).unwrap();
    assert!(!(prepared.still_allowed)());
    assert_eq!(serde_json::from_slice::<Value>(&ask().body).unwrap()["included_fields"], json!([]));
    host.close();
}
