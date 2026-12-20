use super::*;

/// The original wire protocol retains sixteen signed rosters, ignores cursor fields,
/// and acknowledges a key grant only if it names one of those exact rosters.
struct LegacyAtHead {
    chain: Chain,
    traffic: Mutex<(usize, usize, usize)>, // cursor discoveries, signed roster pushes, accepted key grants
    versions: Mutex<Option<Value>>,
    offered: Mutex<Option<Value>>,
    silent: AtomicBool,
    silent_seen: AtomicBool,
    wrong_through: AtomicBool,
}

impl LegacyAtHead {
    fn new(chain: Chain) -> Self {
        Self {
            chain, traffic: Default::default(), versions: Default::default(), offered: Default::default(),
            silent: AtomicBool::new(false), silent_seen: AtomicBool::new(false), wrong_through: AtomicBool::new(false),
        }
    }
}

impl cache_rns::Handler for LegacyAtHead {
    fn request(&self, _: cache_rns::Asker, path: &str, bytes: Vec<u8>) -> cache_rns::BoxFut<Result<Vec<u8>>> {
        if path == PATH_GROUP_ROSTER && self.silent.load(Ordering::Relaxed) {
            self.silent_seen.store(true, Ordering::Relaxed);
            return Box::pin(std::future::pending());
        }
        let reply = (|| -> Result<Vec<u8>> {
            match path {
                PATH_GROUP_ROSTER => {
                    let q: Value = serde_json::from_slice(&bytes)?;
                    if q.pointer("/have/version").and_then(Value::as_u64) == Some(u64::MAX) { self.traffic.lock().unwrap().0 += 1; }
                    *self.offered.lock().unwrap() = q.get("group_sync_versions").cloned();
                    let mut reply = json!({"rosters":self.chain.rosters(), "removed":{}});
                    if let Some(versions) = self.versions.lock().unwrap().as_ref() {
                        reply["group_sync_versions"] = versions.clone();
                    }
                    if self.wrong_through.load(Ordering::Relaxed) {
                        reply["through"] = json!({"version":u64::MAX,"hash":"wrong"});
                    }
                    Ok(serde_json::to_vec(&reply)?)
                }
                PATH_GROUP_GONE => {
                    self.traffic.lock().unwrap().1 += 1;
                    Ok(b"ok".to_vec())
                }
                PATH_GROUP_KEY => {
                    let grant: KeyBody = serde_json::from_slice(&bytes)?;
                    let key = grant.key.ok_or_else(|| anyhow!("expected a key grant"))?;
                    let mut held = self.chain.clone();
                    held.merge(&grant.rosters)?;
                    cache_groups::KeyRing::from_keys(held.head().group, vec![]).accept(key, &held)?;
                    self.traffic.lock().unwrap().2 += 1;
                    Ok(b"ok".to_vec())
                }
                _ => Ok(b"ok".to_vec()),
            }
        })();
        Box::pin(async move { reply })
    }
    fn notify(&self, _: PublicKey, _: Vec<u8>) {}
}

#[test]
fn repeated_cursorless_roster_and_key_pulls_at_head_send_no_reverse_updates() {
    let tmp = tempfile::tempdir().unwrap();
    let hd = tmp.path().join("host");
    let host = engine(&hd);
    let id = create(&host);
    let old = SecretKey::generate();
    let target = NoticeTarget { dev: old.public(), rid: cache_rns::rid_for(&old) };
    admit(&host, id, &old, target.rid, None);
    rename_many(&host, id, 90, Some(&old));
    let mut chain = host.inner.groups.saved.lock().unwrap().get(&id).unwrap().chain.clone();
    chain.trim(16);
    let tip = chain.head().clone();
    let recorder = Arc::new(LegacyAtHead::new(chain));
    let cfg = cache_rns::Config {
        device: old.clone(), interfaces: vec![cache_rns::Iface::TcpConnect(common::hub())], peers: vec![],
        wifi_group: None, paths: [PATH_GROUP_ROSTER, PATH_GROUP_KEY, PATH_GROUP_GONE, PATH_GROUP_NOTICE].map(str::to_owned).to_vec(),
        open_paths: vec![], max_bytes: 4 * 1024 * 1024, blobs: None, pair_local_tcp: false,
        members: vec![(host.inner.device.public(), host.inner.group_rid().unwrap(), vec![id])],
        transport: false, entry_mode_roaming: false, ingress_control: false, route_dir: None, route_bluetooth: false,
    };
    let runtime = tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build().unwrap();
    let node = runtime.block_on(cache_rns::RnsNode::start(cfg, recorder.clone())).unwrap();
    runtime.block_on(node.announce()).unwrap();
    let pending = |host: &SyncEngine| host.inner.groups.notices.lock().unwrap().items().iter()
        .any(|n| n.group == id && n.targets.contains(&target) && matches!(n.kind, NoticeKind::Roster | NoticeKind::Key));
    let key_pull = serde_json::to_vec(&json!({"group": hex(&id), "epoch":tip.epoch})).unwrap();
    let pulls = |host: &SyncEngine| {
        for _ in 0..3 {
            let rows: Rosters = serde_json::from_slice(&reply(host, &target.dev, json!({"group":hex(&id)}))).unwrap();
            let key: Value = serde_json::from_slice(&host.inner.key_serve(target.dev, &key_pull).unwrap()).unwrap();
            assert_eq!(rows.rosters.as_slice(), std::slice::from_ref(&tip));
            assert!(serde_json::from_value::<GroupKey>(key["key"].clone()).unwrap().bound_in(&recorder.chain));
            assert!(!pending(host), "repeated old-protocol pulls should not schedule another reverse transfer");
        }
    };
    // Cold, a cursorless asker at the head and a long-offline asker look identical.
    // Count the actual authenticated reverse requests, including any unnecessary key grant.
    host.inner.key_serve(target.dev, &key_pull).unwrap();
    common::wait("cold legacy peer answered discovery", 120, || *recorder.traffic.lock().unwrap() != (0, 0, 0) && !pending(&host));
    assert_eq!(*recorder.traffic.lock().unwrap(), (1, 0, 0));
    pulls(&host);
    assert_eq!(*recorder.traffic.lock().unwrap(), (1, 0, 0));

    // An acknowledged key grant is independent evidence of the exact roster held.
    // Clear the host's volatile observations by reopening it, then send a real grant.
    let mut queue = notices::Queue::default();
    queue.add(NewNotice { kind: NoticeKind::Key, group: id, targets: vec![target.clone()],
        delay_ms: 0, note: None, joined: None, info: None }, now_ms());
    host.close();
    let host = engine(&hd);
    assert!(host.rt.block_on(host.inner.send_notice_to(&queue.items()[0], &target, &target.dev.to_string(), false)).unwrap());
    assert_eq!(*recorder.traffic.lock().unwrap(), (1, 0, 1));
    pulls(&host);
    assert_eq!(*recorder.traffic.lock().unwrap(), (1, 0, 1));
    node.stop();
    // The peer could have advanced independently since the grant. It may now
    // hold any sixteen-row window between the last confirmation and the head.
    rename_many(&host, id, 17, Some(&old));
    let run: Rosters = serde_json::from_slice(&reply(&host, &target.dev, json!({"group":hex(&id)}))).unwrap();
    assert_eq!(run.rosters.len(), 16);
    assert_eq!(run.rosters.last(), Some(&head(&host, id)));
    assert!(pending(&host), "sixteen rows cannot bridge seventeen changes from the confirmed base");
    host.close();
}

#[test]
fn capability_offer_fits_paged_rosters_without_changing_signed_rows() {
    let tmp = tempfile::tempdir().unwrap();
    let host = engine(tmp.path());
    let id = create(&host);
    let member = SecretKey::generate();
    admit(&host, id, &member, [3; 64], None);
    let base = head(&host, id);
    rename_many(&host, id, 160, Some(&member));
    let current = head(&host, id);
    let expected = host.inner.groups.saved.lock().unwrap().get(&id).unwrap().chain.rosters().to_vec();
    let mut query = cursor(id, &base);
    query["page"] = json!(true);
    let legacy: Value = serde_json::from_slice(&reply(&host, &member.public(), query.clone())).unwrap();
    assert!(legacy.get("group_sync_versions").is_none());

    let mut pages = 0;
    let mut received = Vec::new();
    loop {
        query["group_sync_versions"] = json!([1]);
        let bytes = reply(&host, &member.public(), query);
        assert!(bytes.len() <= ROSTER_PAGE_BYTES);
        let page: Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(page["group_sync_versions"], json!([1]));
        let rows: Vec<Roster> = serde_json::from_value(page["rosters"].clone()).unwrap();
        assert!(!rows.is_empty());
        query = cursor(id, rows.last().unwrap());
        query["page"] = json!(true);
        query["through"] = page["through"].clone();
        received.extend(rows);
        pages += 1;
        if page["more"] != true { break; }
    }
    assert!(pages > 1);
    assert_eq!(received, expected[base.version as usize..]);
    assert_eq!(received.last(), Some(&current));

    depart(&host, id, &member);
    let mut recovery = cursor(id, &current);
    recovery["page"] = json!(true);
    recovery["group_sync_versions"] = json!([1]);
    let farewell: Value = serde_json::from_slice(&reply(&host, &member.public(), recovery)).unwrap();
    assert!(farewell.get("group_sync_versions").is_none());
    assert_eq!(farewell["rosters"], json!([head(&host, id)]));
    host.close();
}

#[test]
fn a_capability_offer_at_the_single_roster_limit_is_not_legacy() {
    let signer = SecretKey::generate();
    let base = Roster::create([12; 16], "Boundary", &signer, [0; 64], 1);
    let sample = Member::new(&SecretKey::generate(), [1; 64], false, 2, 10_000);
    let member_bytes = serde_json::to_vec(&sample).unwrap().len() + 1;
    // Leave room to reach the exact byte limit with the final advisory names.
    let count = (SINGLE_ROSTER_BYTES - 8192) / member_bytes;
    let mut members = base.members.clone();
    members.extend((0..count).map(|i| {
        Member::new(&SecretKey::generate(), [1; 64], false, 2, 10_000 + i as u32)
    }));
    let head = base.next("Boundary", 0, members, &signer, 2);
    let rows = [base.clone(), head.clone()];
    let mut query = Query {
        group: hex(&base.group), have: Some(RosterCursor::of(&base)), page: true,
        oldest: None, through: None, group_sync_versions: None,
    };
    let removed = HashMap::new();
    let mut names = BTreeMap::from([(signer.public().to_string(), String::new())]);
    let reply = |query: &Query, names: &BTreeMap<String, String>| {
        query.reply_with(&rows, false, &removed, names, None, |_| Proofs::default()).unwrap()
    };
    let padding = SINGLE_ROSTER_BYTES - reply(&query, &names).len();
    assert!(padding > 0 && padding < ROSTER_PAGE_BYTES / 4 - 128);
    *names.values_mut().next().unwrap() = "x".repeat(padding);
    let legacy = reply(&query, &names);
    assert_eq!(legacy.len(), SINGLE_ROSTER_BYTES);

    query.group_sync_versions = Some(to_raw_value(sync::VERSIONS).unwrap());
    let bytes = reply(&query, &names);
    assert!(bytes.len() <= SINGLE_ROSTER_BYTES);
    let wire: Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(wire["ov"], true, "a v1 responder must signal an omitted offer");
    let received: Rosters = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(received.rosters, [head]);
    assert!(!received.more);
    assert_eq!(received.observed_versions(), None);
}

#[test]
fn roster_probe_distinguishes_legacy_no_overlap_and_timeout_and_sees_an_upgrade() {
    use crate::group_sync::Compatibility;

    let tmp = tempfile::tempdir().unwrap();
    let address = format!("127.0.0.1:{}", common::free_port());
    let host = SyncEngine::open(serde_json::from_value(json!({
        "dir": tmp.path(), "name": "Capability probe", "reticulum": true,
        "rns_interfaces": {"tcp_listen": address, "ingress_control": false},
        "reserve_bytes": 0
    })).unwrap()).unwrap();
    let id = create(&host);
    let peer = SecretKey::generate();
    let dev = peer.public();
    admit(&host, id, &peer, cache_rns::rid_for(&peer), None);
    let chain = host.inner.groups.saved.lock().unwrap().get(&id).unwrap().chain.clone();
    let responder = Arc::new(LegacyAtHead::new(chain));
    let cfg = cache_rns::Config {
        device: peer, interfaces: vec![cache_rns::Iface::TcpConnect(address)], peers: vec![],
        wifi_group: None, paths: vec![PATH_GROUP_ROSTER.into()], open_paths: vec![],
        max_bytes: SINGLE_ROSTER_BYTES as u64, blobs: None, pair_local_tcp: false,
        members: vec![(host.inner.device.public(), host.inner.group_rid().unwrap(), vec![id])],
        transport: false, entry_mode_roaming: false, ingress_control: false, route_dir: None, route_bluetooth: false,
    };
    let runtime = tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build().unwrap();
    let node = runtime.block_on(cache_rns::RnsNode::start(cfg, responder.clone())).unwrap();
    runtime.block_on(node.announce()).unwrap();
    let status = || host.group_sync_status(id).unwrap().1[0].compatibility;
    assert_eq!(status(), Compatibility::Unknown);
    common::wait("legacy device answers its roster probe", 120, || host.probe_group_sync(id, dev) == Compatibility::UpdateRequired);
    assert_eq!(*responder.offered.lock().unwrap(), Some(json!([1])));
    assert_eq!(status(), Compatibility::UpdateRequired);
    *responder.versions.lock().unwrap() = Some(json!([9]));
    assert_eq!(host.probe_group_sync(id, dev), Compatibility::UpdateRequired);
    for invalid in [Value::Null, json!({"shape":"future"}), json!(vec![1; 17])] {
        *responder.versions.lock().unwrap() = Some(invalid);
        assert_eq!(host.probe_group_sync(id, dev), Compatibility::Unknown);
        assert_eq!(status(), Compatibility::Unknown);
    }
    *responder.versions.lock().unwrap() = Some(json!([1, 9]));
    assert_eq!(host.probe_group_sync(id, dev), Compatibility::Compatible { version: 1 });
    assert_eq!(status(), Compatibility::Compatible { version: 1 });
    *responder.versions.lock().unwrap() = None;
    responder.wrong_through.store(true, Ordering::Relaxed);
    assert_eq!(host.probe_group_sync(id, dev), Compatibility::Unknown);
    assert_eq!(status(), Compatibility::Compatible { version: 1 });
    responder.wrong_through.store(false, Ordering::Relaxed);
    responder.silent.store(true, Ordering::Relaxed);
    assert!((0..3).any(|_| {
        host.probe_group_sync(id, dev) == Compatibility::Unknown
            && responder.silent_seen.load(Ordering::Relaxed)
    }), "an answered hello followed by a silent roster probe expires compatibility");
    assert_eq!(status(), Compatibility::Unknown);
    node.stop();
    host.close();
}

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

    // Only the automatic network pull is available. The competing pages form one
    // offered history with an advertised endpoint that includes the replayed departure.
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
