use super::*;

#[test]
fn fresh_six_member_join_stays_under_eight_kib_after_a_thousand_changes() {
    let tmp = tempfile::tempdir().unwrap();
    let host = engine(&tmp.path().join("host"));
    let receiver = engine(&tmp.path().join("joiner"));
    let id = create(&host);
    let other = SecretKey::generate();
    admit(&host, id, &other, [2; 64], None);
    for rid in 3..=6 {
        admit(&host, id, &SecretKey::generate(), [rid; 64], Some(&other));
    }
    rename_many(&host, id, 1000, Some(&other));
    let trusted = head(&host, id);
    let bytes = admit(&host, id, &receiver.inner.device, receiver.inner.group_rid().unwrap(), Some(&other));
    println!("six_member_join after_changes=1000 bytes={}", bytes.len());
    // Two signed member lists (six members, then seven), the new member's approval,
    // the epoch key and names fit within 8 KiB without relying on compression.
    assert!(bytes.len() < 8 * 1024, "fresh join was {} bytes", bytes.len());
    let add: AddBody = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(add.rosters, [trusted.clone(), head(&host, id)]);
    assert_eq!(add.proofs.approvals.len(), 1);
    let anchor = Anchor::of(id, &trusted);
    receiver.inner.take_group_new(&bytes, Some(&anchor), false).unwrap();
    assert_eq!(current_key(&host, id).key, current_key(&receiver, id).key);
    host.close();
    receiver.close();
}

#[test]
fn an_old_invite_joins_over_bounded_pages_and_keeps_its_original_anchor() {
    let tmp = tempfile::tempdir().unwrap();
    let host = engine(&tmp.path().join("host"));
    let receiver = engine(&tmp.path().join("joiner"));
    let id = create(&host);
    let other = SecretKey::generate();
    admit(&host, id, &other, [2; 64], None);
    let first = head(&host, id);
    let invite = host.call("group_invite_code", &json!({"group": hex(&id)})).unwrap();
    rename_many(&host, id, 80, Some(&other));
    let asked = receiver.call("group_join_code", &json!({"code": invite["code"], "anchor": invite["anchor"]})).unwrap();
    host.call("group_join_answer", &json!({"request": asked["request"], "approve": true})).unwrap();
    common::wait_dbg("join pages complete and the original anchor verifies", 180, || {
        receiver.inner.groups.saved.lock().unwrap().get(&id).is_some()
    }, || format!("{:?}", receiver.call("group_join_status", &json!({"request": asked["request"]}))));
    let dst = receiver.inner.device.public();
    let range = JoinRange { anchor: Some(first.hash()), paged: true };
    let wire = host.inner.group_for_member(id, &dst, None, range).unwrap().unwrap();
    let marker: Value = serde_json::from_slice(&wire).unwrap();
    assert!(wire.len() < 4096 && marker["join_pages"].is_object());
    assert!(marker["rosters"].as_array().unwrap().is_empty());
    let last = head(&host, id);
    {
        let saved = receiver.inner.groups.saved.lock().unwrap();
        let g = saved.get(&id).unwrap();
        assert_eq!(g.chain.rosters().first(), Some(&first));
        assert_eq!(g.chain.head(), &last);
        assert_eq!(g.proofs_for(&g.chain.rosters()[1..]).approvals.len(), 81);
    }
    let old = host.inner.group_for_member(id, &dst, None, JoinRange { paged: false, ..range }).unwrap().unwrap();
    assert!(old.len() > ROSTER_PAGE_BYTES && old.len() < SINGLE_ROSTER_BYTES);
    println!("anchored_join changes=80 first_message_bytes={} legacy_single_bytes={}", wire.len(), old.len());
    host.close();
    receiver.close();
}

#[test]
fn a_typed_rejoin_pulls_the_gap_before_its_fresh_invite() {
    let tmp = tempfile::tempdir().unwrap();
    let host = engine(&tmp.path().join("host"));
    let returning = engine(&tmp.path().join("returning"));
    let id = create(&host);
    let other = SecretKey::generate();
    admit(&host, id, &other, [2; 64], None);
    let original = admit(&host, id, &returning.inner.device, returning.inner.group_rid().unwrap(), Some(&other));
    rename_many(&host, id, 20, Some(&other));
    let current = head(&host, id);
    let invite = host.call("group_invite_code", &json!({"group": hex(&id)})).unwrap();
    returning.inner.take_group_new(&original, None, false).unwrap();
    assert_eq!(head(&returning, id).version + 20, current.version);
    let result = returning.call("group_join_code", &json!({"code": invite["code"]})).unwrap();
    assert_eq!(result["already_member"], true);
    assert_eq!(head(&returning, id), current);
    host.close();
    returning.close();
}

#[test]
fn a_typed_rejoin_negotiates_a_common_ancestor_for_a_losing_local_fork() {
    let tmp = tempfile::tempdir().unwrap();
    let host = engine(&tmp.path().join("host"));
    let returning = engine(&tmp.path().join("returning"));
    let id = create(&host);
    let other = SecretKey::generate();
    admit(&host, id, &other, [2; 64], None);
    let old = admit(&host, id, &returning.inner.device, returning.inner.group_rid().unwrap(), Some(&other));
    let common = head(&host, id);
    // The host has the winning branch. The returning device still knows only a valid,
    // independently authorized sibling. It must establish which earlier hash both hold.
    rename_many(&host, id, 21, Some(&other));
    let expected = head(&host, id);
    let invite = host.call("group_invite_code", &json!({"group": hex(&id)})).unwrap();
    returning.inner.take_group_new(&old, None, false).unwrap();
    let name = "Different trail";
    let lost = common.next(name, common.epoch, common.members.clone(), &other, common.t + 1);
    let proof = Approval::sign(&host.inner.device, id, ApprovalKind::Rename, None, name, 0, common.version, "local fork");
    returning.inner.adopt_rosters(id, std::slice::from_ref(&lost), &Proofs::of_approval(&proof)).unwrap();
    assert_eq!(head(&returning, id), lost);
    assert_ne!(host.inner.groups.saved.lock().unwrap().get(&id).unwrap().chain.at_version(lost.version), Some(&lost));
    let joined = returning.call("group_join_code", &json!({"code": invite["code"]})).unwrap();
    assert_eq!(joined["already_member"], true);
    assert_eq!(head(&returning, id), expected);
    assert_eq!(current_key(&returning, id).key, current_key(&host, id).key);
    let stored = Saved::load(&tmp.path().join("returning/groups.json")).unwrap();
    let g = stored.get(&id).unwrap();
    assert_eq!(g.chain.at_version(common.version), Some(&common));
    assert_eq!(g.chain.head(), &expected);
    assert_eq!(g.proofs_for(&g.chain.rosters()[g.chain.rosters().partition_point(|r| r.version <= common.version)..]).approvals.len(), 21);
    host.close();
    returning.close();
}

#[test]
fn a_restarted_trimmed_member_rejoins_from_an_invite_before_its_oldest_roster() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("returning");
    let host = engine(&tmp.path().join("host"));
    let returning = engine(&dir);
    let id = create(&host);
    let other = SecretKey::generate();
    admit(&host, id, &other, [2; 64], None);
    let member = returning.inner.device.public();
    let admission = admit(&host, id, &returning.inner.device, returning.inner.group_rid().unwrap(), Some(&other));
    returning.inner.take_group_new(&admission, None, false).unwrap();
    let invited = head(&host, id);
    let code = host.call("group_invite_code", &json!({"group": hex(&id)})).unwrap()["code"].clone();
    rename_many(&host, id, 20, Some(&other));
    let (rows, proofs, _) = read_pages(&host, &member, id, cursor(id, &invited));
    returning.inner.adopt_rosters(id, &rows, &proofs).unwrap();
    returning.close();

    // Write the on-disk state an old build left, including its bounded recent proofs.
    // An actual engine restart must load this file and verify the join against it.
    let path = dir.join("groups.json");
    let mut old_file = Saved::load(&path).unwrap();
    let group = old_file.get_mut(&id).unwrap();
    group.chain.trim(16);
    group.proof_history.clear();
    let oldest = group.chain.rosters()[0].clone();
    assert!(oldest.version > invited.version);
    old_file.save(&path).unwrap();
    let old_json: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(old_json["groups"][0]["chain"]["rosters"].as_array().unwrap().len(), 16);
    assert!(old_json["groups"][0].get("proof_history").is_none());
    let returning = engine(&dir);

    // First receive the old anchor inline, then receive it again as a paged admission.
    // In both cases the sender's verified proof starts before this device's oldest row.
    for (later, paged) in [(2, false), (65, true)] {
        rename_many(&host, id, later, Some(&other));
        let target = head(&host, id);
        let range = JoinRange { anchor: Some(invited.hash()), paged: true };
        let wire = host.inner.group_for_member(id, &member, None, range).unwrap().unwrap();
        let body: Value = serde_json::from_slice(&wire).unwrap();
        assert_eq!(body.get("join_pages").is_some(), paged);
        let result = returning.call("group_join_code", &json!({"code": code})).unwrap();
        assert_eq!(result["already_member"], true);
        assert_eq!(head(&returning, id), target);
        assert_eq!(current_key(&returning, id).key, current_key(&host, id).key);
        let persisted = Saved::load(&path).unwrap();
        let chain = &persisted.get(&id).unwrap().chain;
        assert_eq!(chain.rosters().first(), Some(&oldest));
        assert_eq!(chain.head(), &target);
    }
    returning.close();
    host.close();
}

#[test]
fn an_oversize_legacy_admission_leaves_the_roster_untouched() {
    let tmp = tempfile::tempdir().unwrap();
    let host = engine(tmp.path());
    let id = create(&host);
    let other = SecretKey::generate();
    admit(&host, id, &other, [2; 64], None);
    for rid in 3..=6 {
        admit(&host, id, &SecretKey::generate(), [rid; 64], Some(&other));
    }
    let anchor = head(&host, id).hash();
    rename_many(&host, id, 1500, Some(&other));
    let before = head(&host, id);
    let receiver = SecretKey::generate();
    let approval = Approval::sign(&other, id, ApprovalKind::Add, Some(receiver.public()), "", 0, before.version, "old");
    let result = host.inner.admit(id, receiver.public(), [7; 64], receiver.sign(&[7; 64]).to_bytes(), "", None, Some(&approval), None,
        JoinRange { anchor: Some(anchor), paged: false });
    assert!(result.unwrap_err().to_string().contains("fresh invite"));
    assert_eq!(head(&host, id), before);
    assert!(head(&host, id).member(&receiver.public()).is_none());
    host.close();
}
