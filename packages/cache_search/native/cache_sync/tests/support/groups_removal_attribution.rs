#[test]
fn unlinked_former_member_recovers_from_the_only_online_member_after_notices_expire() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, group, [_, _, c_id]) = family_on(tmp.path(), hub.clone());
    converged(&[(&a, "A"), (&b, "B"), (&c, "C")], &group, 3, 3);
    c.close();
    call(&a, "test_group_remove_now", json!({"group": group, "dev": c_id}));
    converged(&[(&a, "A"), (&b, "B")], &group, 4, 2);
    a.close(); // C's only linked peer stays offline.
    skew(&b, 8 * 24 * HOUR_MS);
    wait("B's farewell expires", 60, || owes(&b, "gone", &c_id).is_none());
    b.close(); // Discard transport state and any in-flight delivery.
    let b = engine_on(&tmp.path().join("b"), "Phone", hub.clone());
    assert!(owes(&b, "gone", &c_id).is_none());
    let c = engine_on(&tmp.path().join("c"), "Tablet", hub);
    wait("C recovers its removal from unlinked peer B", 120, || group_of(&c, &group).is_none());
    b.close();
    c.close();
}

#[test]
fn removal_from_family_does_not_change_a_voluntary_departure_from_work() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, family, [a_id, b_id, c_id]) = family_on(tmp.path(), hub.clone());
    let work = call(&a, "group_create", json!({"name": "Work"}))["group"].as_str().unwrap().to_string();
    add(&a, &work, &b_id);
    add(&a, &work, &c_id);
    converged(&[(&a, "A"), (&b, "B"), (&c, "C")], &work, 3, 3);
    call(&c, "group_leave", json!({"group": work}));
    converged(&[(&a, "A"), (&b, "B")], &work, 4, 2);
    call(&a, "test_group_remove_now", json!({"group": family, "dev": c_id}));
    converged(&[(&a, "A"), (&b, "B")], &family, 4, 2);

    a.close();
    let a = engine_on(&tmp.path().join("a"), "Desk", hub);
    let removed = |group: &str| {
        let mut answer = None;
        wait("A returns the roster", 60, || {
            let reply = call(&b, "test_group_raw", json!({"peer": a_id, "path": "/cache/group/roster", "body": {"group": group}}));
            answer = reply["reply"].as_str().and_then(|s| serde_json::from_str::<Value>(s).ok());
            answer.is_some()
        });
        answer.unwrap()["removed"].clone()
    };
    assert_eq!(removed(&family)[&c_id], a_id.as_str());
    assert!(removed(&work).get(&c_id).is_none(), "C chose to leave Work");
    for engine in [a, b, c] {
        engine.close();
    }
}
