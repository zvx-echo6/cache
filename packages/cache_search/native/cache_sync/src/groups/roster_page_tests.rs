use super::*;

#[test]
fn cursorless_active_member_recovers_a_thousand_renames_without_a_rotation() {
    let tmp = tempfile::tempdir().unwrap();
    let sd = tmp.path().join("member");
    let (host, member) = (engine(&tmp.path().join("host")), engine(&sd));
    let (id, approver, _) = stale_fixture(&host, &member);
    let dev = member.inner.device.public();
    let original = head(&member, id);
    let key = current_key(&member, id);
    let target = NoticeTarget { dev, rid: member.inner.group_rid().unwrap() };
    member.close();
    rename_many(&host, id, 1000, Some(&approver));
    let current = head(&host, id);
    assert_eq!((current.version, current.epoch), (original.version + 1000, original.epoch));
    host.inner.groups.notices.lock().unwrap().expire(host.inner.code_now() + notices::TTL_MS + 1);
    let mut paged = cursor(id, &original);
    paged["page"] = json!(true);
    let page: Value = serde_json::from_slice(&reply(&host, &dev, paged)).unwrap();
    assert_eq!(page["more"], true);
    assert!(host.inner.groups.notices.lock().unwrap().items().iter().all(|n| n.group != id || !n.targets.contains(&target)));

    let mut old = Saved::load(&sd.join("groups.json")).unwrap();
    let mut queued = None;
    for _ in 0..2 {
        // Actual cursorless request bytes from the old protocol and its trusted merge rule.
        let bytes = reply(&host, &dev, json!({"group":hex(&id)}));
        assert!(bytes.len() <= 64 * 1024);
        let response: Rosters = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(response.rosters.last(), Some(&current));
        assert_eq!(old.get_mut(&id).unwrap().chain.merge(&response.rosters).unwrap_err(), cache_groups::RosterError::UnknownBase);
        let disk = notices::Queue::load(&host.inner.groups.notices_file).unwrap();
        let matching: Vec<_> = disk.items().iter().filter(|n| n.group == id && n.targets.contains(&target)).collect();
        assert_eq!(matching.len(), 1, "a truncated legacy reply must arm exactly one durable recovery");
        assert_eq!(matching[0].kind, NoticeKind::Roster);
        assert_eq!(*queued.get_or_insert(matching[0].id), matching[0].id, "a repeat must preserve the retry schedule");
    }
    // A later ordinary roster notice can coalesce while the old reader is offline.
    host.inner.owe_notices(vec![NewNotice { kind: NoticeKind::Roster, group: id, targets: vec![target],
        delay_ms: 0, note: None, joined: None, info: None }]);
    // Disable this test receiver's outbound roster pulls. Only the host's authenticated
    // reverse probe and its real, signed forward pages can move this member to the head.
    std::fs::write(sd.join("group-roster-pull-unavailable"), b"").unwrap();
    let member = engine(&sd);
    common::wait("cursorless member receives every missing signed rename", 240, || head(&member, id) == current);
    assert_eq!(current_key(&member, id), key);
    assert_eq!(current_key(&host, id).key, key.key);
    member.close();
    host.close();
}

#[test]
fn interrupted_linear_catchup_resumes_at_its_last_verified_page_after_restart() {
    let tmp = tempfile::tempdir().unwrap();
    let (hd, sd) = (tmp.path().join("host"), tmp.path().join("stale"));
    let (host, stale) = (engine(&hd), engine(&sd));
    let (id, other, _) = stale_fixture(&host, &stale);
    let stale_id = stale.inner.device.public();
    let base = head(&stale, id);
    stale.close();
    rename_many(&host, id, 80, Some(&other));
    let end = head(&host, id);
    // Withhold the final change's signed approval. The fetch must refuse that page,
    // but all earlier verified extensions remain usable after closing the app.
    let proof = host.inner.groups.saved.lock().unwrap().get_mut(&id).unwrap().proof_history.remove(&end.version).unwrap();
    let stale = engine(&sd);
    common::wait("an earlier verified page persisted", 120, || head(&stale, id).version > base.version);
    stale.close();
    let disk = Saved::load(&sd.join("groups.json")).unwrap();
    let saved = disk.get(&id).unwrap().chain.head();
    assert!(saved.version > base.version && saved.version < end.version);
    let mut q = cursor(id, saved);
    q["page"] = json!(true);
    let resumed: Rosters = serde_json::from_slice(&reply(&host, &stale_id, q)).unwrap();
    assert_eq!(resumed.rosters[0].version, saved.version + 1);
    assert_eq!(resumed.rosters[0].parent, saved.hash());

    host.inner.groups.saved.lock().unwrap().get_mut(&id).unwrap().proof_history.insert(end.version, proof);
    let stale = engine(&sd);
    common::wait("resumed fetch reaches the verified head", 120, || head(&stale, id) == end);
    host.close();
    stale.close();
}

#[test]
fn fork_pages_keep_a_removed_admin_out_until_the_verified_replay_arrives() {
    let tmp = tempfile::tempdir().unwrap();
    let (hd, sd) = (tmp.path().join("host"), tmp.path().join("stale"));
    let (host, stale) = (engine(&hd), engine(&sd));
    let (id, other, leaver) = stale_fixture(&host, &stale);
    let base = head(&host, id);
    let stale_id = stale.inner.device.public();
    depart(&host, id, &leaver);
    let prior: Rosters = serde_json::from_slice(&reply(&host, &stale_id, cursor(id, &base))).unwrap();
    stale.inner.adopt_rosters(id, &prior.rosters, &prior.proofs).unwrap();
    let removed = head(&stale, id);
    stale.close();

    // An admin on a different branch changed the name while unaware of the departure.
    // The admin that signed the old removal verifies the winning branch and replays it at the end.
    let mut branch = Vec::new();
    let mut proofs = Proofs::default();
    for i in 0..100 {
        let parent = branch.last().unwrap_or(&base);
        let name = format!("Other branch {i}");
        proofs.approvals.push(Approval::sign(&host.inner.device, id, ApprovalKind::Rename, None, &name, 0, parent.version, &name));
        branch.push(parent.next(&name, parent.epoch, parent.members.clone(), &other, parent.t + 1));
    }
    host.inner.adopt_rosters(id, &branch, &proofs).unwrap();
    let resolved = head(&host, id);
    assert!(resolved.member(&leaver.public()).is_none());
    let mut q = cursor(id, &removed);
    q["page"] = json!(true);
    q["oldest"] = json!(base.version);
    let offered: Value = serde_json::from_slice(&reply(&host, &stale_id, q)).unwrap();
    assert!(offered["rosters"].as_array().unwrap().is_empty());
    assert!(offered["bases"].as_array().unwrap().contains(&cursor(id, &base)["have"]));
    let mut q = cursor(id, &base);
    q["page"] = json!(true);
    let first_bytes = reply(&host, &stale_id, q);
    let page: Value = serde_json::from_slice(&first_bytes).unwrap();
    let first: Rosters = serde_json::from_slice(&first_bytes).unwrap();
    assert_eq!(page["more"], true);
    assert!(first_bytes.len() <= 64 * 1024);
    assert!(first.rosters.last().unwrap().member(&leaver.public()).is_some());
    host.close();

    // Only the automatic network pull is available. A client that adopts the first page
    // on its own cannot pass the revocation guard and stalls before the final replay.
    let _ = std::fs::remove_file(hd.join("group-notices.json"));
    let host = engine(&hd);
    let stale = engine(&sd);
    common::wait("paged fork resolves without restoring the old membership", 180, || {
        let observed = head(&stale, id);
        assert!(observed.member(&leaver.public()).is_none());
        observed == resolved
    });
    host.close();
    stale.close();
}
