use super::*;

fn rotation_wire(host: &SyncEngine, id: GroupId, target: &Member, kind: NoticeKind) -> Vec<u8> {
    let to = NoticeTarget { dev: target.dev, rid: target.rid };
    let mut queue = notices::Queue::default();
    queue.add(NewNotice {
        kind, group: id, targets: vec![to.clone()], delay_ms: 0, note: None, joined: None, info: None,
    }, now_ms());
    let (path, body) = host.inner.notice_body(&queue.items()[0], &to).unwrap();
    assert_eq!(path, if kind == NoticeKind::Gone { PATH_GROUP_GONE } else { PATH_GROUP_KEY });
    body
}

#[test]
fn a_thousand_changes_fit_one_rotation_and_one_farewell_in_four_kib_each() {
    let tmp = tempfile::tempdir().unwrap();
    let host = engine(tmp.path());
    let id = create(&host);
    let other = SecretKey::generate();
    let departing = SecretKey::generate();
    admit(&host, id, &other, [2; 64], None);
    admit(&host, id, &departing, [3; 64], Some(&other));
    for rid in 4..=7 {
        admit(&host, id, &SecretKey::generate(), [rid; 64], Some(&other));
    }
    rename_many(&host, id, 1000, Some(&other));
    let before = head(&host, id);
    let gone = before.member(&departing.public()).unwrap();
    let remaining = before.member(&other.public()).unwrap();
    depart(&host, id, &departing);
    let removal = head(&host, id);

    // A queued notice might be tried after another roster change. Test both the original
    // rotation and a delayed retry, whose key was first issued at an earlier roster.
    for delayed in [false, true] {
        if delayed {
            rename_many(&host, id, 1, Some(&other));
        }
        let key = rotation_wire(&host, id, remaining, NoticeKind::Key);
        let gone = rotation_wire(&host, id, gone, NoticeKind::Gone);
        let pulled = reply(&host, &departing.public(), json!({"group":hex(&id)}));
        println!("six_member_notices delayed={delayed} key_bytes={} farewell_bytes={} pulled_farewell_bytes={}", key.len(), gone.len(), pulled.len());
        // Six members, one signed transition and its proof fit in 4 KiB including JSON.
        // The budget is independent of the age of the group.
        assert!(key.len() <= 4096 && gone.len() <= 4096 && pulled.len() <= 4096);
        let grant: KeyBody = serde_json::from_slice(&key).unwrap();
        let farewell: Rosters2 = serde_json::from_slice(&gone).unwrap();
        let pulled: Rosters = serde_json::from_slice(&pulled).unwrap();
        assert_eq!(pulled.rosters, farewell.rosters);
        assert_eq!(pulled.proofs.leaves, farewell.proofs.leaves);
        assert_eq!(farewell.rosters.as_slice(), std::slice::from_ref(&removal));
        assert_eq!(farewell.proofs.leaves.len(), 1);
        assert_eq!(grant.rosters, [head(&host, id)]);
        let issued = current_key(&host, id);
        let received = grant.key.unwrap();
        assert_eq!((received.key, received.epoch), (issued.key, issued.epoch));
        assert_eq!(received.roster_hash, grant.rosters[0].hash());
    }
    host.close();
}

#[test]
fn a_key_notice_twenty_versions_ahead_triggers_delta_and_recovers_the_rotated_key() {
    let tmp = tempfile::tempdir().unwrap();
    let (host, stale) = (engine(&tmp.path().join("host")), engine(&tmp.path().join("stale")));
    let (id, approver, departing) = stale_fixture(&host, &stale);
    let base = head(&stale, id);
    let stale_member = base.member(&stale.inner.device.public()).unwrap();
    let old_key = current_key(&stale, id);
    rename_many(&host, id, 19, Some(&approver));

    // Commit the genuine signed leave and rotation without dispatching the queue.
    // The single key notice below is the only signal this running receiver sees.
    {
        let mut saved = host.inner.groups.saved.lock().unwrap();
        let g = saved.get_mut(&id).unwrap();
        let note = LeaveNote::sign(&departing, id, g.chain.head().version, now_ms());
        let (_, rotated) = host.inner.commit_ops(g, &[note.op()], &[], None).unwrap().unwrap();
        assert!(rotated);
        g.record_proofs(Proofs { leaves: vec![note], ..Proofs::default() });
        host.inner.groups.save(&saved).unwrap();
    }
    let goal = head(&host, id);
    assert_eq!(goal.version, base.version + 20);
    assert_eq!(head(&stale, id), base);
    let key = current_key(&host, id);
    assert_ne!(key.key, old_key.key);
    let body = rotation_wire(&host, id, stale_member, NoticeKind::Key);
    let error = stale.inner.key_serve(host.inner.device.public(), &body).unwrap_err();
    assert!(error.to_string().contains("UnknownBase"), "{error:#}");
    common::wait("receipt of just the key notice recovers the signed list and key", 120, || {
        let state = stale.inner.groups.saved.lock().unwrap();
        let g = state.get(&id).unwrap();
        g.chain.head() == &goal && g.keys.get(goal.epoch) == Some(&key)
    });
    stale.inner.key_serve(host.inner.device.public(), &body).unwrap(); // durable retry is acknowledged
    stale.close();
    host.close();
}

#[test]
fn a_key_pull_can_bind_to_the_requesters_verified_compact_history() {
    let tmp = tempfile::tempdir().unwrap();
    let host = engine(tmp.path());
    let id = create(&host);
    let member = SecretKey::generate();
    admit(&host, id, &member, [2; 64], None);
    rename_many(&host, id, 20, Some(&member));
    let at = head(&host, id);
    let original = current_key(&host, id);
    assert_ne!(original.roster_hash, at.hash());
    let ask = |hash: String| {
        let body = serde_json::to_vec(&json!({"group":hex(&id), "epoch":at.epoch,
            "held":{"first":at.version, "tip":{"version":at.version, "hash":hash}}})).unwrap();
        let reply: Value = serde_json::from_slice(&host.inner.key_serve(member.public(), &body).unwrap()).unwrap();
        serde_json::from_value::<GroupKey>(reply["key"].clone()).unwrap()
    };
    let bound = ask(hex(&at.hash()));
    assert_eq!((bound.key, bound.epoch, bound.roster_hash), (original.key, original.epoch, at.hash()));
    assert_eq!(ask(hex(&[0u8; 32])), original);
    host.close();
}

#[test]
fn legacy_current_epoch_key_pull_survives_a_trimmed_issuing_roster() {
    let tmp = tempfile::tempdir().unwrap();
    let host = engine(tmp.path());
    let id = create(&host);
    let member = SecretKey::generate();
    let departing = SecretKey::generate();
    admit(&host, id, &member, [2; 64], None);
    admit(&host, id, &departing, [3; 64], Some(&member));
    depart(&host, id, &departing);
    let issuing = current_key(&host, id);
    rename_many(&host, id, 20, Some(&member));
    // The old device has caught up its list, but the grant itself and the roster
    // that issued it are both gone. Its key request names only the epoch.
    let mut held = host.inner.groups.saved.lock().unwrap().get(&id).unwrap().chain.clone();
    held.trim(16);
    assert!(!issuing.bound_in(&held));
    host.inner.groups.notices.lock().unwrap().expire(host.inner.code_now() + notices::TTL_MS + 1);
    let request = serde_json::to_vec(&json!({"group": hex(&id), "epoch": issuing.epoch})).unwrap();
    let mut receiver = cache_groups::KeyRing::from_keys(id, vec![]);
    let mut discovery_id = None;
    for _ in 0..2 {
        let bytes = host.inner.key_serve(member.public(), &request).unwrap();
        let response: Value = serde_json::from_slice(&bytes).unwrap();
        let key: GroupKey = serde_json::from_value(response["key"].clone()).unwrap();
        assert_eq!((key.key, key.epoch), (issuing.key, issuing.epoch));
        assert_eq!(key.roster_hash, held.head().hash());
        receiver.accept(key, &held).unwrap(); // unchanged origin/main exact-version rule
        let q = host.inner.groups.notices.lock().unwrap();
        let ids: Vec<_> = q.items().iter().filter(|n| n.kind == NoticeKind::Roster && n.group == id
            && n.targets.first().is_some_and(|t| t.dev == member.public())).map(|n| n.id).collect();
        assert_eq!(ids.len(), 1);
        assert_eq!(*discovery_id.get_or_insert(ids[0]), ids[0]);
    }
    assert_eq!(current_key(&host, id), issuing);
    host.close();
}

#[test]
fn the_only_legacy_admin_can_leave_a_lagging_second_member_across_a_restart() {
    let tmp = tempfile::tempdir().unwrap();
    let hd = tmp.path().join("legacy-host");
    let sd = tmp.path().join("legacy-member");
    let (host, stale) = (engine(&hd), engine(&sd));
    let id = create(&host);
    let me = host.inner.device.public();
    let other = stale.inner.device.public();
    // In a group made before all members were admins, the second member needs a
    // verified promotion before it can act on the sole admin's leave note.
    let parent = head(&host, id);
    let member = Member::new(&stale.inner.device, stale.inner.group_rid().unwrap(), false, parent.t + 1, 1);
    let mut members = parent.members.clone();
    members.push(member);
    let added = parent.next(&parent.name, parent.epoch, members, &host.inner.device, parent.t + 1);
    {
        let mut saved = host.inner.groups.saved.lock().unwrap();
        saved.get_mut(&id).unwrap().chain.push(added.clone()).unwrap();
        host.inner.groups.save(&saved).unwrap();
    }
    host.inner.groups_members_changed();
    let admission = serde_json::to_vec(&AddBody { rosters: vec![parent, added.clone()], key: current_key(&host, id),
        by: None, proofs: Proofs::default(), names: BTreeMap::new() }).unwrap();
    stale.inner.take_group_new(&admission, None, false).unwrap();

    // The signatures are valid, but this member never received the changed lists
    // or their proofs. These transitions span more than a normal reply page.
    {
        let mut saved = host.inner.groups.saved.lock().unwrap();
        let g = saved.get_mut(&id).unwrap();
        for _ in 0..80 {
            let prev = g.chain.head();
            let name = format!("Legacy trip {}", prev.version + 1);
            let approval = Approval::sign(&stale.inner.device, id, ApprovalKind::Rename, None, &name, 0, prev.version, &name);
            let next = prev.next(&name, prev.epoch, prev.members.clone(), &host.inner.device, prev.t + 1);
            g.chain.push(next).unwrap();
            g.record_proofs(Proofs { approvals: vec![approval], ..Default::default() });
        }
        host.inner.groups.save(&saved).unwrap();
    }
    assert_eq!(head(&stale, id), added);
    stale.close();
    host.call("group_leave", &json!({"group": hex(&id)})).unwrap();
    assert!(host.inner.groups.saved.lock().unwrap().get(&id).is_none());
    host.close();
    // This is the on-disk note shape that older builds also wrote. Only the one
    // signed promotion goes on the first transmission, even if the queue is old.
    let queue = notices::Queue::load(&hd.join("group-notices.json")).unwrap();
    let note = queue.items().iter().find_map(|n| n.note.as_ref()).unwrap();
    let wire = compact_leave(note, promotion_history(note, &other).and_then(|rs| rs.last())).unwrap();
    let short: LeaveNote = serde_json::from_slice(&wire).unwrap();
    assert!(short.verify());
    assert_eq!(short.rosters.len(), 1);
    assert!(wire.len() <= 4096);
    println!("two_member_legacy_leave queued_versions={} first_notice_bytes={}", note.rosters.len(), wire.len());
    let host = engine(&hd);
    let stale = engine(&sd);
    common::wait("only remaining member verifies all missed changes, promotion and leave", 180, || {
        let saved = stale.inner.groups.saved.lock().unwrap();
        let g = saved.get(&id).unwrap();
        let r = g.chain.head();
        r.version == added.version + 82 && r.name == "Legacy trip 82" && r.is_admin(&other)
            && r.member(&me).is_none() && g.keys.get(r.epoch).is_some()
    });
    stale.close();
    host.close();
}

#[test]
fn an_older_removed_receiver_can_verify_only_the_twenty_versions_missing_from_its_cursor() {
    let tmp = tempfile::tempdir().unwrap();
    let sd = tmp.path().join("original");
    let (host, receiver) = (engine(&tmp.path().join("sender")), engine(&sd));
    let (id, approver, _) = stale_fixture(&host, &receiver);
    let device = receiver.inner.device.public();
    let held = head(&receiver, id);
    receiver.close();
    rename_many(&host, id, 19, Some(&approver));
    let parent = head(&host, id);
    let since = parent.member(&device).unwrap().added_at;
    let approve = Approval::sign(&approver, id, ApprovalKind::Remove, Some(device), "", since, parent.version, "remove");
    remove_now(&host.inner, &json!({"group":hex(&id), "dev":device.to_string()}), Some(&approve)).unwrap();
    rename_many(&host, id, 1, Some(&approver)); // never disclose the name after removal
    host.inner.groups.notices.lock().unwrap().expire(host.inner.code_now() + notices::TTL_MS + 1);
    // A cursorless pull gets just the signed removal. Repeated pulls rearm one
    // delivery of the missing signed history without resetting its backoff.
    let mut notice_id = None;
    for _ in 0..2 {
        let bytes = reply(&host, &device, json!({"group":hex(&id)}));
        let response: Rosters = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(response.rosters.len(), 1);
        assert_eq!(response.proofs.approvals.as_slice(), std::slice::from_ref(&approve));
        assert!(bytes.len() <= 4096, "the cursorless farewell was {} bytes", bytes.len());
        assert_eq!(response.rosters.last().unwrap().version, held.version + 20);
        let queue = host.inner.groups.notices.lock().unwrap();
        let ids: Vec<_> = queue.items().iter().filter(|n| n.kind == NoticeKind::Gone && n.group == id
            && n.targets.iter().any(|t| t.dev == device)).map(|n| n.id).collect();
        assert_eq!(ids.len(), 1);
        assert_eq!(*notice_id.get_or_insert(ids[0]), ids[0]);
    }
    let mut old = Saved::load(&sd.join("groups.json")).unwrap();
    let receiving = old.get_mut(&id).unwrap();
    let held_chain = receiving.chain.rosters();
    // An origin/main requester ignores the reverse probe fields and returns up to
    // sixteen recent signed rosters. Use the exact version/hash hints the sender
    // extracts from that response, most recent first.
    let bases: Vec<RosterCursor> = held_chain.iter().rev().take(16)
        .map(|r| RosterCursor { version: r.version, hash: hex(&r.hash()) }).collect();
    let mut q: Query = serde_json::from_value(json!({"group":hex(&id)})).unwrap();
    let saved = host.inner.groups.saved.lock().unwrap();
    let g = saved.get(&id).unwrap();
    let run = farewell(g, &device).unwrap();
    let removal = run.last().unwrap();
    assert_eq!(removal.version, held.version + 20);
    let mut n = 0;
    while let Some(bytes) = notice_page(&mut q, &bases, Some(&held), run, |rows| farewell_proofs(g, run, rows)).unwrap() {
        let page: Rosters2 = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(page.rosters[0].version, held.version + n + 1);
        n += page.rosters.len() as u64;
        receiving.chain.merge_checked(&page.rosters, |history, child| page.proofs.check_in(history, child)).unwrap();
    }
    assert_eq!(n, 20);
    assert_eq!(receiving.chain.head(), removal);
    assert!(receiving.chain.head().member(&device).is_none());
    drop(saved);
    host.close();
}

#[test]
fn legacy_fork_notice_starts_with_the_shortest_prefix_the_old_receiver_will_adopt() {
    let signer = SecretKey::generate();
    let id = [44u8; 16];
    let genesis = Roster::create(id, "Fork", &signer, [1; 64], 1);
    let mut members = genesis.members.clone();
    for i in 2..=20 {
        members.push(Member::new(&SecretKey::generate(), [i; 64], true, 2, u32::from(i)));
    }
    let base = genesis.next("Fork", 0, members, &signer, 2);
    let branch = |len, offset| {
        let mut chain = Chain::new(base.clone()).unwrap();
        for _ in 0..len {
            let prev = chain.head();
            let next = prev.next(&prev.name, prev.epoch, prev.members.clone(), &signer, offset + prev.version);
            chain.push(next).unwrap();
        }
        chain
    };
    let mut receiver = branch(15, 10);
    let legacy_tip = receiver.head().clone();
    let sender = branch(22, 100);
    let bases: Vec<_> = receiver.rosters().iter().rev().map(|r| RosterCursor { version: r.version, hash: hex(&r.hash()) }).collect();
    let query = || serde_json::from_value::<Query>(json!({"group":hex(&id), "page":true})).unwrap();

    let mut cannot_win = query();
    assert!(notice_page(&mut cannot_win, &bases, Some(&legacy_tip), &sender.rosters()[..10], |_| Proofs::default()).is_err());
    let winning = sender.rosters().iter().find(|r| r.version > legacy_tip.version
        || (r.version == legacy_tip.version && r.beats(&legacy_tip))).unwrap();
    let mut q = query();
    let mut first = true;
    while let Some(bytes) = notice_page(&mut q, &bases, Some(&legacy_tip), sender.rosters(), |_| Proofs::default()).unwrap() {
        let page: Rosters2 = serde_json::from_slice(&bytes).unwrap();
        if first {
            assert!(bytes.len() > 64 * 1024 && bytes.len() <= 4 * 1024 * 1024);
            assert_eq!(page.rosters.last(), Some(winning));
            first = false;
        } else {
            assert!(bytes.len() <= 64 * 1024);
        }
        assert!(receiver.merge(&page.rosters).unwrap().adopted, "a legacy success must actually advance");
    }
    assert_eq!(receiver.head(), sender.head());
}
