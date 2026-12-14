use super::*;
use cache_store::keys::SecretKey;
use std::path::Path;

#[path = "../../tests/common/mod.rs"]
mod common;

fn engine(dir: &Path) -> SyncEngine {
    let cfg = serde_json::from_value(json!({
        "dir": dir, "name": dir.file_name().unwrap().to_str().unwrap(), "reticulum": true,
        "rns_interfaces": {"tcp_connect": common::hub(), "ingress_control": false},
        "reserve_bytes": 0
    })).unwrap();
    SyncEngine::open(cfg).unwrap()
}

fn create(host: &SyncEngine) -> GroupId {
    let v = host.call("group_create", &json!({"name": "History"})).unwrap();
    unhex(v["group"].as_str().unwrap()).unwrap()
}

fn head(host: &SyncEngine, id: GroupId) -> Roster {
    host.inner.groups.saved.lock().unwrap().get(&id).unwrap().chain.head().clone()
}

fn current_key(host: &SyncEngine, id: GroupId) -> GroupKey {
    host.inner.groups.saved.lock().unwrap().get(&id).unwrap().keys.current().unwrap().clone()
}

/// Use actual signed changes. Feed them through the engine in batches smaller than both old
/// caps, so a failing test can reach the relevant join, removal or catch-up operation.
fn rename_many(host: &SyncEngine, id: GroupId, count: usize, approver: Option<&SecretKey>) {
    let mut parent = head(host, id);
    let mut batch = Vec::new();
    let mut proofs = Proofs::default();
    for i in 1..=count {
        let name = format!("Trip {}", parent.version + 1);
        if let Some(by) = approver {
            proofs.approvals.push(Approval::sign(by, id, ApprovalKind::Rename, None, &name, 0, parent.version, &name));
        }
        parent = parent.next(&name, parent.epoch, parent.members.clone(), &host.inner.device, parent.t + 1);
        batch.push(parent.clone());
        if batch.len() == 16 || i == count {
            assert!(host.inner.adopt_rosters(id, &batch, &proofs).unwrap());
            batch.clear();
            proofs = Proofs::default();
        }
    }
}

fn admit(host: &SyncEngine, id: GroupId, member: &SecretKey, rid: [u8; 64], approver: Option<&SecretKey>) -> Vec<u8> {
    let p = head(host, id);
    let approval = approver.map(|by| Approval::sign(by, id, ApprovalKind::Add, Some(member.public()), "", 0, p.version, "admission"));
    host.inner.admit(id, member.public(), rid, member.sign(&rid).to_bytes(), "", None, approval.as_ref(), None).unwrap().0
}

fn reply(host: &SyncEngine, asker: &PublicKey, body: Value) -> Vec<u8> {
    host.rt.block_on(host.inner.groups_serve(&asker.to_string(), false, PATH_GROUP_ROSTER, &serde_json::to_vec(&body).unwrap())).unwrap()
}

fn cursor(id: GroupId, at: &Roster) -> Value {
    json!({"group": hex(&id), "have": {"version": at.version, "hash": hex(&at.hash())}})
}

fn join(host: &SyncEngine, receiver: &SyncEngine, id: GroupId, link: bool) {
    let invite = host.call("group_invite_code", &json!({"group": hex(&id)})).unwrap();
    let mut args = json!({"code": invite["code"]});
    if link {
        args["anchor"] = invite["anchor"].clone();
    }
    let req = receiver.call("group_join_code", &args).unwrap()["request"].clone();
    host.call("group_join_answer", &json!({"request": req, "approve": true})).unwrap();
    common::wait_dbg("receiver joins and installs the current key", 120, || {
        receiver.inner.groups.saved.lock().unwrap().get(&id).is_some_and(|g| g.keys.current().is_some_and(|k| k.key == current_key(host, id).key))
    }, || format!("{:?}", receiver.call("group_join_status", &json!({"request": req}))));
}

#[test]
fn fresh_link_and_typed_code_after_a_thousand_changes_and_restart() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("host");
    let mut host = engine(&dir);
    let id = create(&host);
    rename_many(&host, id, 1000, None);
    for restart in [false, true] {
        if restart {
            host.close();
            host = engine(&dir);
        }
        for link in [true, false] {
            let receiver = engine(&tmp.path().join(format!("receiver-{restart}-{link}")));
            join(&host, &receiver, id, link);
            receiver.close();
        }
    }
    let file = cache_groups::Saved::load(&dir.join("groups.json")).unwrap();
    assert_eq!(file.get(&id).unwrap().chain.rosters().len(), 1005);
    host.close();
}

#[test]
fn join_after_removal_and_a_thousand_changes_installs_only_the_new_epoch() {
    let tmp = tempfile::tempdir().unwrap();
    let host = engine(&tmp.path().join("host"));
    let id = create(&host);
    let removed = SecretKey::generate();
    admit(&host, id, &removed, [3; 64], None);
    rename_many(&host, id, 10, Some(&removed));
    let old = current_key(&host, id);
    remove_now(&host.inner, &json!({"group": hex(&id), "dev": removed.public().to_string()}), None).unwrap();
    rename_many(&host, id, 1000, None);
    let receiver = engine(&tmp.path().join("new"));
    let bytes = admit(&host, id, &receiver.inner.device, receiver.inner.group_rid().unwrap(), None);
    receiver.inner.take_group_new(&bytes, None, false).unwrap();
    let new = current_key(&host, id);
    assert_eq!(new.epoch, old.epoch + 1);
    assert_ne!(new.key, old.key);
    assert_eq!(receiver.inner.groups.saved.lock().unwrap().get(&id).unwrap().keys.keys(), &[new]);
    let old_request = serde_json::to_vec(&json!({"group": hex(&id), "epoch": old.epoch})).unwrap();
    assert!(host.inner.key_serve(receiver.inner.device.public(), &old_request).is_err());
    receiver.close();
    host.close();
}

#[test]
fn old_exact_hash_joiner_accepts_an_upgraded_already_trimmed_store() {
    let tmp = tempfile::tempdir().unwrap();
    let host = engine(tmp.path());
    let id = create(&host);
    rename_many(&host, id, 20, None);
    let issued = current_key(&host, id);
    host.close();
    let path = tmp.path().join("groups.json");
    let mut legacy = Saved::load(&path).unwrap();
    legacy.get_mut(&id).unwrap().chain.trim(16);
    legacy.save(&path).unwrap();
    let host = engine(tmp.path());
    let bytes = admit(&host, id, &SecretKey::generate(), [4; 64], None);
    let add: AddBody = serde_json::from_slice(&bytes).unwrap();
    let chain = Chain::load(add.rosters).unwrap();
    assert_eq!(add.key.key, issued.key);
    assert_ne!(add.key.roster_hash, issued.roster_hash);
    // The old receive predicate, independent of any new binding/repair helper.
    assert!(chain.rosters().iter().any(|r| r.hash() == add.key.roster_hash && r.epoch == add.key.epoch));
    host.close();
}

#[test]
fn delta_is_three_versions_and_legacy_or_unknown_cursor_gets_full_history() {
    let tmp = tempfile::tempdir().unwrap();
    let host = engine(tmp.path());
    let id = create(&host);
    let member = SecretKey::generate();
    admit(&host, id, &member, [3; 64], None);
    rename_many(&host, id, 18, Some(&member));
    let base = head(&host, id);
    rename_many(&host, id, 3, Some(&member));
    let parse = |body| serde_json::from_slice::<Rosters>(&reply(&host, &member.public(), body)).unwrap();
    let got = parse(cursor(id, &base));
    assert_eq!(got.rosters.iter().map(|r| r.version).collect::<Vec<_>>(), [21, 22, 23]);
    assert_eq!(got.proofs.approvals.len(), 3);
    assert_eq!(got.rosters[0].parent, base.hash());
    assert!(parse(cursor(id, &head(&host, id))).rosters.is_empty());
    let mut unknown = cursor(id, &base);
    unknown["have"]["hash"] = json!(hex(&[0; 32]));
    for q in [json!({"group": hex(&id), "future_field": true}), unknown] {
        let full = parse(q);
        assert_eq!(full.rosters.len(), 23);
        assert_eq!(full.proofs.approvals.len(), 21);
    }
    host.close();
}

#[test]
fn former_member_can_fetch_its_removal_proof_a_thousand_changes_later() {
    let tmp = tempfile::tempdir().unwrap();
    let host = engine(&tmp.path().join("host"));
    let observer_dir = tmp.path().join("observer");
    let observer = engine(&observer_dir);
    let id = create(&host);
    let (leaver, other) = (SecretKey::generate(), SecretKey::generate());
    admit(&host, id, &leaver, [1; 64], None);
    admit(&host, id, &other, [2; 64], Some(&leaver));
    let admission = admit(&host, id, &observer.inner.device, observer.inner.group_rid().unwrap(), Some(&other));
    observer.inner.take_group_new(&admission, None, false).unwrap();
    let observer_id = observer.inner.device.public();
    observer.close();
    let parent = head(&host, id);
    let note = LeaveNote::sign(&leaver, id, parent.version, now_ms());
    host.inner.leave_serve(leaver.public(), &serde_json::to_vec(&note).unwrap()).unwrap();
    let original: Rosters = serde_json::from_slice(&reply(&host, &observer_id, cursor(id, &parent))).unwrap();
    // Another admin concurrently renamed the group twice. The host reapplies the
    // departure on that branch; its signed leave note must follow the new removal.
    let mut concurrent = Vec::new();
    let mut approvals = Proofs::default();
    for name in ["First trip", "Second trip"] {
        let prev = concurrent.last().unwrap_or(&parent);
        approvals.approvals.push(Approval::sign(&host.inner.device, id, ApprovalKind::Rename, None, name, 0, prev.version, name));
        concurrent.push(prev.next(name, prev.epoch, prev.members.clone(), &other, prev.t + 1));
    }
    host.inner.adopt_rosters(id, &concurrent, &approvals).unwrap();
    let removal = head(&host, id);
    assert_eq!(removal.parent, concurrent.last().unwrap().hash());
    assert!(removal.member(&leaver.public()).is_none());
    rename_many(&host, id, 1000, Some(&other));
    host.close();
    let host = engine(&tmp.path().join("host"));
    let bytes = reply(&host, &leaver.public(), cursor(id, &parent));
    let got: Rosters = serde_json::from_slice(&bytes).unwrap();
    let mut resolved = concurrent.clone();
    resolved.push(removal.clone());
    assert_eq!(got.rosters, resolved);
    assert_eq!(got.proofs.leaves, [note]);
    assert_eq!(got.proofs.approvals, approvals.approvals);
    assert!(got.names.is_empty() && got.removed.is_empty());
    assert!(serde_json::from_slice::<Value>(&bytes).unwrap().get("key").is_none());
    host.close();

    // A third member learns the removal first. It must wait for the resolved branch
    // instead of adopting an intermediate roster that gives back the old membership.
    let observer = engine(&observer_dir);
    observer.inner.adopt_rosters(id, &original.rosters, &original.proofs).unwrap();
    assert!(observer.inner.adopt_rosters(id, &concurrent, &approvals).is_err());
    assert_eq!(head(&observer, id), *original.rosters.last().unwrap());
    observer.inner.adopt_rosters(id, &got.rosters, &got.proofs).unwrap();
    assert_eq!(head(&observer, id), removal);
    observer.close();
}

/// A stale member knows the host and two other admins. One leaves and the other approves
/// subsequent renames. The stale member's private key is never used while it is away.
fn stale_fixture(host: &SyncEngine, stale: &SyncEngine) -> (GroupId, SecretKey, SecretKey) {
    let id = create(host);
    let (other, departing) = (SecretKey::generate(), SecretKey::generate());
    admit(host, id, &other, [2; 64], None);
    admit(host, id, &departing, [3; 64], Some(&other));
    let bytes = admit(host, id, &stale.inner.device, stale.inner.group_rid().unwrap(), Some(&other));
    stale.inner.take_group_new(&bytes, None, false).unwrap();
    (id, other, departing)
}

fn depart(host: &SyncEngine, id: GroupId, member: &SecretKey) {
    let note = LeaveNote::sign(member, id, head(host, id).version, now_ms());
    host.inner.leave_serve(member.public(), &serde_json::to_vec(&note).unwrap()).unwrap();
}

#[test]
fn startup_catches_up_a_thousand_changes_and_pulls_the_current_key() {
    let tmp = tempfile::tempdir().unwrap();
    let (hd, sd) = (tmp.path().join("host"), tmp.path().join("stale"));
    let (host, stale) = (engine(&hd), engine(&sd));
    let (id, other, departing) = stale_fixture(&host, &stale);
    let base = head(&stale, id);
    stale.close();
    depart(&host, id, &departing);
    rename_many(&host, id, 999, Some(&other));
    let target = head(&host, id);
    let key = current_key(&host, id);
    host.close();
    // Model a return after the notice queue has expired. Only startup's own pull can bridge the gap.
    std::fs::remove_file(hd.join("group-notices.json")).unwrap();
    let host = engine(&hd);
    let stale = engine(&sd);
    common::wait("automatic catch-up and key recovery", 180, || {
        let saved = stale.inner.groups.saved.lock().unwrap();
        let g = saved.get(&id).unwrap();
        g.chain.head() == &target && g.keys.get(key.epoch) == Some(&key)
    });
    assert_eq!(target.version, base.version + 1000);
    let disk = Saved::load(&sd.join("groups.json")).unwrap();
    let g = disk.get(&id).unwrap();
    assert_eq!(g.chain.rosters().len() as u64, target.version);
    assert!(g.chain.rosters()[base.version as usize].member(&departing.public()).is_none());
    // This device can in turn serve every missed approval and the actual leave proof.
    let got: Rosters = serde_json::from_slice(&reply(&stale, &host.inner.device.public(), cursor(id, &base))).unwrap();
    assert_eq!((got.proofs.leaves.len(), got.proofs.approvals.len()), (1, 999));
    host.close();
    stale.close();
}

#[test]
fn catch_up_includes_removal_and_rejects_a_roster_signed_by_the_former_admin() {
    let tmp = tempfile::tempdir().unwrap();
    let stale_dir = tmp.path().join("stale");
    let (host, stale) = (engine(&tmp.path().join("host")), engine(&stale_dir));
    let (id, other, departing) = stale_fixture(&host, &stale);
    let base = head(&stale, id);
    let stale_id = stale.inner.device.public();
    stale.close();
    // An old admin signed a concurrent list before hearing about the removal.
    let concurrent = base.next(&base.name, base.epoch, base.members.clone(), &departing, base.t + 1);
    depart(&host, id, &departing);
    rename_many(&host, id, 70, Some(&other));
    let got: Rosters = serde_json::from_slice(&reply(&host, &stale_id, cursor(id, &base))).unwrap();
    host.close();
    let stale = engine(&stale_dir);
    let first = &got.rosters[0];
    assert_eq!((first.version, first.parent), (base.version + 1, base.hash()));
    assert!(first.member(&departing.public()).is_none());
    stale.inner.adopt_rosters(id, &got.rosters, &got.proofs).unwrap();
    let current = head(&stale, id);
    let unauthorized = current.next(&current.name, current.epoch, current.members.clone(), &departing, current.t + 1);
    let error = stale.inner.adopt_rosters(id, &[unauthorized], &Proofs::default()).unwrap_err();
    assert!(error.to_string().contains("NotAdmin"), "{error}");
    assert!(stale.inner.adopt_rosters(id, &[concurrent], &Proofs::default()).unwrap_err().to_string().contains("NotAdmin"));
    assert_eq!(head(&stale, id), current);
    stale.close();
}

#[test]
fn measures_a_thousand_six_member_versions_on_disk_and_in_the_full_reply() {
    let tmp = tempfile::tempdir().unwrap();
    let host = engine(tmp.path());
    let id = create(&host);
    let other = SecretKey::generate();
    admit(&host, id, &other, [2; 64], None);
    for rid in 3..=6 {
        admit(&host, id, &SecretKey::generate(), [rid; 64], Some(&other));
    }
    // Begin at a trusted six-member roster, so every measured version lists exactly six.
    {
        let mut saved = host.inner.groups.saved.lock().unwrap();
        let g = saved.get_mut(&id).unwrap();
        *g = GroupState::new(g.chain.head().clone()).unwrap();
        host.inner.groups.save(&saved).unwrap();
    }
    rename_many(&host, id, 999, Some(&other));
    let raw = std::fs::read(tmp.path().join("groups.json")).unwrap();
    let disk: Value = serde_json::from_slice(&raw).unwrap();
    let chain = &disk["groups"][0]["chain"];
    assert_eq!(chain["rosters"].as_array().unwrap().len(), 1000);
    let wire = reply(&host, &other.public(), json!({"group": hex(&id)}));
    let got: Rosters = serde_json::from_slice(&wire).unwrap();
    assert_eq!(got.rosters.len(), 1000);
    assert!(got.rosters.iter().all(|r| r.members.len() == 6));
    assert_eq!(got.proofs.approvals.len(), 999);
    println!("six_member_history versions=1000 chain_bytes={} groups_json_bytes={} full_reply_bytes={}", serde_json::to_vec(chain).unwrap().len(), raw.len(), wire.len());
    host.close();
}
