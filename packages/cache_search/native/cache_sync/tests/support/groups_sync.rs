use super::*;
use cache_sync::{
    circles::{Circle, Kind, Selection},
    group_sync::{Asker, Compatibility, Operation, Refused, Request},
};

#[test]
fn negotiated_dual_member_keeps_access_until_removal_is_approved_and_committed() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = private_hub();
    let (a, b, c, group, [a_id, b_id, c_id]) = family_on(tmp.path(), hub.clone());
    converged(&[(&a, "Desk"), (&b, "Phone"), (&c, "Tablet")], &group, 3, 3);
    a.close();
    let a = engine_with_exchange(&tmp.path().join("a"), "Desk", hub, true);
    let gid = data_encoding::HEXLOWER
        .decode(group.as_bytes())
        .unwrap()
        .try_into()
        .unwrap();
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
