use super::*;

// Give each device its own loopback interface. Delivery order is controlled by the
// test, while the engine signs and verifies through its normal production paths.
fn partitioned(dir: &Path) -> SyncEngine {
    let cfg = serde_json::from_value(json!({
        "dir":dir, "name":dir.file_name().unwrap().to_str().unwrap(), "reticulum":true, "reserve_bytes":0,
        "rns_interfaces":{"tcp_listen":format!("127.0.0.1:{}", common::free_port()), "ingress_control":false}
    })).unwrap();
    SyncEngine::open(cfg).unwrap()
}

fn three_at_nine(a: &SyncEngine, b: &SyncEngine, c: &SyncEngine) -> (GroupId, Roster) {
    let id = create(a);
    admit(a, id, &b.inner.device, b.inner.group_rid().unwrap(), None);
    admit(a, id, &c.inner.device, c.inner.group_rid().unwrap(), Some(&b.inner.device));
    rename_many(a, id, 6, Some(&c.inner.device));
    let shared = a.inner.groups.saved.lock().unwrap().get(&id).unwrap().clone();
    for peer in [b, c] {
        assert!(!peer.inner.approvals_lax());
        let mut saved = peer.inner.groups.saved.lock().unwrap();
        saved.groups.push(shared.clone());
        peer.inner.groups.save(&saved).unwrap();
    }
    assert!(!a.inner.approvals_lax());
    assert_eq!(shared.chain.head().version, 9);
    (id, shared.chain.head().clone())
}

fn remove_b(a: &SyncEngine, b: &SyncEngine, c: &SyncEngine, base: &Roster) -> Approval {
    let dev = b.inner.device.public();
    let since = base.member(&dev).unwrap().added_at;
    let proof = Approval::sign(&c.inner.device, base.group, ApprovalKind::Remove, Some(dev), "", since, base.version, "remove B");
    remove_now(&a.inner, &json!({"group":hex(&base.group), "dev":dev.to_string()}), Some(&proof)).unwrap();
    proof
}

fn rename_from(signer: &SyncEngine, approver: &SyncEngine, base: &Roster, name: &str) -> Approval {
    let proof = Approval::sign(&approver.inner.device, base.group, ApprovalKind::Rename, None, name, 0, base.version, name);
    rename_now(&signer.inner, &json!({"group":hex(&base.group), "name":name}), Some(&proof)).unwrap();
    proof
}

#[derive(Clone, Copy, PartialEq)]
enum Order { AFirst, CFirstRejoin, ThreeWay }

fn removal_race(order: Order) {
    let tmp = tempfile::tempdir().unwrap();
    let (a,b,c) = (partitioned(&tmp.path().join("A")), partitioned(&tmp.path().join("B")), partitioned(&tmp.path().join("C")));
    let (id, base) = three_at_nine(&a, &b, &c);
    let old_epoch = current_key(&a, id);
    let b_dev = b.inner.device.public();
    let removal_proof = remove_b(&a, &b, &c, &base);
    let a10 = head(&a, id);
    let losing_key = current_key(&a, id);
    let b_proof = rename_from(&b, &c, &base, "Camp");
    let b10 = head(&b, id);
    assert_eq!((a10.version, b10.version), (10, 10));
    assert!(a10.beats(&b10)); // creator A is senior to B
    let mut notes = Proofs::of_approval(&b_proof);

    if order == Order::ThreeWay {
        // C saw A's removal and its first epoch key before B's competing branch.
        c.inner.adopt_rosters(id, std::slice::from_ref(&a10), &Proofs::of_approval(&removal_proof)).unwrap();
        c.inner.key_serve(a.inner.device.public(), &serde_json::to_vec(&json!({"group":hex(&id), "key":losing_key})).unwrap()).unwrap();
        assert!(!c.inner.adopt_rosters(id, std::slice::from_ref(&b10), &notes).unwrap());
    } else {
        c.inner.adopt_rosters(id, std::slice::from_ref(&b10), &notes).unwrap();
    }
    if order == Order::AFirst {
        assert!(!a.inner.adopt_rosters(id, std::slice::from_ref(&b10), &notes).unwrap());
    }

    // This second change was signed by a member of the competing parent. B can
    // continue a branch it has not yet learned it lost, including after C saw A10.
    let (writer, cosigner) = if order == Order::ThreeWay { (&b, &c) } else { (&c, &b) };
    let second_proof = rename_from(writer, cosigner, &b10, "Trail");
    let v11 = head(writer, id);
    notes.approvals.push(second_proof);
    let fork = [b10.clone(), v11.clone()];
    if order == Order::CFirstRejoin {
        assert!(!c.inner.adopt_rosters(id, std::slice::from_ref(&a10), &Proofs::of_approval(&removal_proof)).unwrap());
        // A stale rejoin offering a valid key bound only to the losing roster
        // is refused; A's held state (including the removal and keys) is intact.
        let before = a.inner.groups.saved.lock().unwrap().get(&id).unwrap().clone();
        let offer = |rows: Vec<Roster>, bind: &Roster| serde_json::to_vec(&AddBody {
            rosters: rows, key: GroupKey { roster_hash: bind.hash(), ..old_epoch.clone() },
            by: None, proofs: notes.clone(), names: BTreeMap::new(),
        }).unwrap();
        assert!(a.inner.take_group_new(&offer(vec![base.clone(), b10.clone()], &b10), None, false).is_err());
        assert_eq!(&before, a.inner.groups.saved.lock().unwrap().get(&id).unwrap());
        // A valid held-group rejoin adopts the longer branch and replays A's
        // local removal using the exact same operation path as a roster pull.
        a.inner.take_group_new(&offer(vec![base.clone(), b10.clone(), v11.clone()], &v11), None, false).unwrap();
    } else {
        if order == Order::ThreeWay {
            assert!(c.inner.adopt_rosters(id, &fork, &notes).unwrap());
            assert_eq!(head(&c, id), v11);
            assert!(c.inner.groups.saved.lock().unwrap().get(&id).unwrap().keys.get(losing_key.epoch).is_none());
        }
        assert!(a.inner.adopt_rosters(id, &fork, &notes).unwrap());
    }
    let replay = head(&a, id);
    let fresh = current_key(&a, id);
    assert_eq!((replay.version, replay.parent, replay.epoch), (12, v11.hash(), old_epoch.epoch + 1));
    assert!(replay.member(&b_dev).is_none());
    assert_eq!(fresh.roster_hash, replay.hash());
    assert_ne!(fresh.key, old_epoch.key);
    assert_ne!(fresh.key, losing_key.key);
    // A third-party reader receives exactly the evidence archived at the replay,
    // not an out-of-band approval the test supplies directly.
    let stored = a.inner.groups.saved.lock().unwrap().get(&id).unwrap().proofs_for(std::slice::from_ref(&replay));
    assert_eq!(stored.approvals, [removal_proof]);
    c.inner.adopt_rosters(id, std::slice::from_ref(&replay), &stored).unwrap();
    let grant = serde_json::to_vec(&json!({"group":hex(&id), "key":fresh})).unwrap();
    c.inner.key_serve(a.inner.device.public(), &grant).unwrap();
    assert_eq!(head(&c, id), replay);
    assert_eq!(current_key(&c, id), fresh);
    notes.append(stored);
    b.inner.adopt_rosters(id, &[v11, replay], &notes).unwrap();
    assert!(b.inner.groups.saved.lock().unwrap().get(&id).is_none());
    let request = serde_json::to_vec(&json!({"group":hex(&id), "epoch":fresh.epoch})).unwrap();
    assert!(a.inner.key_serve(b_dev, &request).is_err());
    for peer in [a,b,c] { peer.close(); }
}

#[test]
fn a_receives_the_competing_removal_race_first() { removal_race(Order::AFirst); }

#[test]
fn c_receives_the_removal_first_and_a_reconciles_via_rejoin() { removal_race(Order::CFirstRejoin); }

#[test]
fn three_way_delivery_converges_after_c_saw_the_losing_removal() { removal_race(Order::ThreeWay); }

#[test]
fn expired_replay_approval_preserves_local_removal_and_the_receivers_approval_window() {
    let tmp = tempfile::tempdir().unwrap();
    let (a,b,c) = (partitioned(&tmp.path().join("A")), partitioned(&tmp.path().join("B")), partitioned(&tmp.path().join("C")));
    let (id, base) = three_at_nine(&a, &b, &c);
    let original = remove_b(&a, &b, &c, &base);
    let first_key = current_key(&a, id);
    rename_many(&c, id, 20, Some(&b.inner.device));
    let (fork, evidence) = {
        let saved = c.inner.groups.saved.lock().unwrap();
        let g = saved.get(&id).unwrap();
        let rows = &g.chain.rosters()[9..];
        (rows.to_vec(), g.proofs_for(rows))
    };
    a.inner.adopt_rosters(id, &fork, &evidence).unwrap();
    let replay = head(&a, id);
    assert_eq!(replay.version, 30);
    assert!(replay.member(&b.inner.device.public()).is_none());
    assert_ne!(current_key(&a, id).key, first_key.key);
    // The old cosignature authorizes the original v10 change. Even if sent
    // explicitly, it cannot authorize a new v30 change on an independent reader.
    let error = c.inner.adopt_rosters(id, std::slice::from_ref(&replay), &Proofs::of_approval(&original)).unwrap_err();
    assert!(error.to_string().contains("NotApproved"), "{error:#}");
    assert_eq!(head(&c, id).version, 29);
    for peer in [a,b,c] { peer.close(); }
}
