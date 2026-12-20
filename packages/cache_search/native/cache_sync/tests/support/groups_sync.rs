use super::*;
use cache_sync::{
    circles::{Circle, Kind, Selection},
    group_sync::{Asker, Compatibility, Operation, Refused, Request, Resource},
};

fn group_id(group: &str) -> [u8; 16] {
    data_encoding::HEXLOWER
        .decode(group.as_bytes())
        .unwrap()
        .try_into()
        .unwrap()
}

#[test]
fn negotiated_dual_member_keeps_access_until_removal_is_approved_and_committed() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, group, [a_id, b_id, c_id]) = family_on(tmp.path(), hub.clone());
    converged(&[(&a, "Desk"), (&b, "Phone"), (&c, "Tablet")], &group, 3, 3);
    a.close();
    let a = engine_with_exchange(&tmp.path().join("a"), "Desk", hub, true);
    let gid = group_id(&group);
    let circle = Circle::group(gid, Kind::Library);
    a.circles()
        .set_selection(
            circle,
            Selection {
                enabled: true,
                ..Default::default()
            },
        )
        .unwrap();
    let c_key = c_id.parse().unwrap();
    let a_key = a_id.parse().unwrap();
    let request = || Request {
        circle,
        head: a.group_sync_status(gid).unwrap().0,
        version: 1,
    };
    let discover = |bound| a.authorize_group_sync(Asker::Linked(c_key), request(), Operation::Discover, bound);
    wait("C negotiates on its authenticated Linked connection to A", 90, || {
        c.probe_group_sync(gid, a_key) == (Compatibility::Compatible { version: 1 }) && discover(None).is_ok()
    });
    let bound = discover(None).unwrap();
    let pending = call(&a, "group_remove", json!({"group":group, "dev":c_id}));
    assert_eq!(pending["pending"], true);
    let req = pending["request"].as_str().unwrap();
    wait("B can see the pending removal", 60, || {
        request_state(&b, req, "pending")
    });
    assert_eq!(discover(Some(bound)), Ok(bound));
    assert_eq!(
        a.authorize_group_sync(Asker::Linked(c_key), request(), Operation::Send(Resource::View), Some(bound)),
        Ok(bound),
        "an outstanding removal approval does not change the live sending policy"
    );

    call(&b, "group_join_answer", json!({"request":req, "approve":true}));
    converged(&[(&a, "Desk"), (&b, "Phone")], &group, 4, 2);
    wait("C learns it is no longer a member", 120, || {
        group_of(&c, &group).is_none()
    });
    assert_eq!(discover(Some(bound)), Err(Refused));
    assert_eq!(discover(None), Err(Refused));
    assert_eq!(peer_id(&c, "Desk"), a_id, "the separate linked identity still exists");
    let farewell = call(
        &c,
        "test_group_raw",
        json!({
            "peer":a_id, "path":"/cache/group/roster", "body":{"group":group, "group_sync_versions":[1]}
        }),
    );
    assert_eq!(farewell["ok"], true, "{farewell}");
    let farewell: Value = serde_json::from_str(farewell["reply"].as_str().unwrap()).unwrap();
    assert_eq!(farewell["rosters"].as_array().unwrap().last().unwrap()["version"], 4);
    assert!(farewell.get("group_sync_versions").is_none());
    assert!(farewell.get("key").is_none());
    wait("A still negotiates with B on the committed roster", 90, || {
        b.probe_group_sync(gid, a_key) == (Compatibility::Compatible { version: 1 })
            && a.authorize_group_sync(
                Asker::Linked(b_id.parse().unwrap()),
                request(),
                Operation::Discover,
                None,
            )
            .is_ok()
    });
    for engine in [a, b, c] {
        engine.close();
    }
}

#[test]
fn a_member_of_one_group_is_refused_at_another_groups_exact_head() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, first, [a_id, b_id, c_id]) = family_on(tmp.path(), hub.clone());
    let other = call(&a, "group_create", json!({"name":"Other"}));
    let other = other["group"].as_str().unwrap();
    add(&a, other, &b_id);
    converged(&[(&a, "Desk"), (&b, "Phone")], other, 2, 2);
    converged(&[(&a, "Desk"), (&c, "Tablet")], &first, 3, 3);
    a.close();
    let a = engine_with_exchange(&tmp.path().join("a"), "Desk", hub, true);
    let a_key = a_id.parse().unwrap();
    let outsider = Asker::Member(c_id.parse().unwrap());
    let request = |group: &str| {
        let gid = group_id(group);
        let circle = Circle::group(gid, Kind::Library);
        a.circles().set_selection(circle, Selection { enabled: true, ..Default::default() }).unwrap();
        Request { circle, head: a.group_sync_status(gid).unwrap().0, version: 1 }
    };
    let first_request = request(&first);
    let request = request(other);
    wait("both groups negotiate with their own current member", 90, || {
        c.probe_group_sync(group_id(&first), a_key) == (Compatibility::Compatible { version: 1 })
            && b.probe_group_sync(group_id(other), a_key) == (Compatibility::Compatible { version: 1 })
    });
    let operation = Operation::Send(Resource::View);
    assert!(a.authorize_group_sync(outsider, first_request, operation, None).is_ok());
    assert!(a.authorize_group_sync(Asker::Member(b_id.parse().unwrap()), request, operation, None).is_ok());
    assert_eq!(a.authorize_group_sync(outsider, request, operation, None), Err(Refused));
    for engine in [a, b, c] {
        engine.close();
    }
}

#[test]
fn malformed_and_oversized_offers_leave_the_roster_exchange_working() {
    let tmp = tempfile::tempdir().unwrap();
    let (a, b, c, group, [a_id, b_id, _]) = family_on(tmp.path(), private_hub());
    converged(&[(&a, "Desk"), (&b, "Phone"), (&c, "Tablet")], &group, 3, 3);
    let gid = group_id(&group);
    let (head, _) = a.group_sync_status(gid).unwrap();
    let have = json!({"version":head.version,"hash":data_encoding::HEXLOWER.encode(&head.hash)});
    let b_key = b_id.parse().unwrap();
    let status = || a.group_sync_status(gid).unwrap().1.into_iter().find(|row| row.device == b_key).unwrap().compatibility;
    let ask = |versions| {
        let result = call(&b, "test_group_raw", json!({
            "peer":a_id,"path":"/cache/group/roster",
            "body":{"group":group,"have":have,"page":true,"group_sync_versions":versions}
        }));
        assert_eq!(result["ok"], true, "{result}");
        let reply: Value = serde_json::from_str(result["reply"].as_str().unwrap()).unwrap();
        assert_eq!(reply["rosters"], json!([]));
        reply["group_sync_versions"].clone()
    };
    for invalid in [json!({"future":"shape"}), json!([1, "bad"]), json!(vec![1; 17])] {
        assert_eq!(ask(json!([1])), json!([1]));
        assert_eq!(status(), Compatibility::Compatible { version: 1 });
        assert_eq!(ask(invalid), Value::Null);
        assert_eq!(status(), Compatibility::Unknown);
    }
    let a_key = a_id.parse().unwrap();
    let compatible = Compatibility::Compatible { version: 1 };
    wait("B observes A's offer at the current head", 60, || b.probe_group_sync(gid, a_key) == compatible);
    let unavailable = tmp.path().join("b/group-roster-pull-unavailable");
    std::fs::write(&unavailable, b"local fetch failure").unwrap();
    assert!(b.call("test_group_fetch", &json!({"group":group,"from":a_id})).is_err());
    assert_eq!(b.probe_group_sync(gid, a_key), compatible);
    std::fs::remove_file(unavailable).unwrap();
    call(&a, "groups_set_enabled", json!({"on":false}));
    assert_eq!(ask(json!([1])), Value::Null);
    assert_eq!(b.probe_group_sync(gid, a_id.parse().unwrap()), Compatibility::Unknown);
    for engine in [a, b, c] {
        engine.close();
    }
}
