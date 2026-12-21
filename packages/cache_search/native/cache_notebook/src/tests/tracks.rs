use super::*;

fn start(nb: &Notebook) -> Value {
    call(nb, "track_start", json!({
        "started_local": "2026-12-21T15:00:00-07:00", "checkpoint_ms": 1797890400000_i64, "sampling": "balanced"
    }))
}

fn point(lat: f64, lon: f64, secs: i64) -> Value {
    json!({"lat": lat, "lon": lon, "time_ms": 1797890400000_i64 + secs * 1000, "elapsed_ms": secs * 1000})
}

fn pause(id: &Value, epoch: i64, count: i64, points: Vec<Value>, secs: i64) -> Value {
    json!({"id": id, "epoch":epoch, "count":count, "write":format!("write-{epoch}"), "reason":"paused",
        "active_ms":secs * 1000, "checkpoint_ms":1797890400000_i64 + secs * 1000, "points":points})
}

fn saved(nb: &Notebook) -> Value {
    let track = start(nb);
    let id = &track["id"];
    call(nb, "track_pause", pause(id, 0, 0, vec![point(0.0, 0.0, 1), point(0.0, 0.001, 2)], 5));
    call(nb, "track_finalize", json!({"id": id}))
}

#[test]
fn checkpoint_failure_and_restart_recover_only_durable_segments() {
    let (nb, temp) = notebook("track-checkpoint");
    let track = start(&nb);
    let id = &track["id"];
    assert_eq!(start(&nb)["id"], *id);
    assert_eq!(call(&nb, "track_visible", json!({}))["entries"], json!([]));
    assert_eq!(err(&nb, "entry", json!({"id": id})).code, "not_found");
    let first = pause(id, 0, 0, vec![point(0.0, 179.9995, 1), point(0.0, -179.9996, 60)], 60);
    nb.raw_sql("CREATE TRIGGER simulate_full BEFORE INSERT ON track_points WHEN NEW.seq=1
                BEGIN SELECT RAISE(ABORT,'disk full'); END;").unwrap();
    assert_eq!(err(&nb, "track_checkpoint", first.clone()).code, "io");
    assert_eq!(call(&nb, "track_geometry", json!({"id": id}))["segments"], json!([]));
    nb.raw_sql("DROP TRIGGER simulate_full").unwrap();
    let appended = call(&nb, "track_checkpoint", first.clone());
    assert_eq!(appended["count"], 2);
    assert_eq!(appended, call(&nb, "track_checkpoint", first.clone()));
    drop(nb);

    let nb = Notebook::new(cfg(&temp.0));
    let recovered = call(&nb, "track_recover", json!({}));
    assert_eq!(recovered["state"], "paused");
    assert_eq!(recovered["reason"], "interrupted");
    assert_eq!(recovered["active_ms"], 60000);
    assert_eq!(recovered["checkpoint_ms"], appended["checkpoint_ms"]);
    assert_eq!(recovered, call(&nb, "track_recover", json!({})));
    assert_eq!(err(&nb, "track_checkpoint", first).code, "conflict");
    let resumed = call(&nb, "track_resume", json!({"id":id,"epoch":recovered["epoch"],"sampling":"detail"}));
    let epoch = resumed["epoch"].as_i64().unwrap();
    let last = call(&nb, "track_pause", pause(id, epoch, 2, vec![point(0.0, -179.995, 61), point(0.0, -179.9941, 120)], 120));
    assert!((last["metres"].as_f64().unwrap() - 200.15).abs() < 0.2);
    assert_eq!(last["lines"], 2);
    let geometry = call(&nb, "track_geometry", json!({"id":id}));
    assert_eq!(geometry["segments"][0]["reason"], "start");
    assert_eq!(geometry["segments"][1]["reason"], "resume");
    assert_eq!(geometry["segments"][1]["points"].as_array().unwrap().len(), 2);
}

#[test]
fn finalize_rolls_back_atomically_then_retries_without_duplication() {
    let (nb, temp) = notebook("track-finalize");
    let track = start(&nb);
    let id = &track["id"];
    call(&nb, "track_pause", pause(id, 0, 0, vec![point(0.0, 0.0, 1), point(0.0, 0.001, 2)], 5));
    nb.raw_sql("CREATE TRIGGER interrupt_final_save BEFORE INSERT ON entries
                BEGIN SELECT RAISE(ABORT,'interrupted'); END;").unwrap();
    assert_eq!(err(&nb, "track_finalize", json!({"id": id})).code, "io");
    assert_eq!(call(&nb, "track_recover", json!({}))["id"], *id);
    assert!(!names(&nb).iter().any(|name| name == "Tracks"));
    nb.raw_sql("DROP TRIGGER interrupt_final_save").unwrap();
    let saved = call(&nb, "track_finalize", json!({"id":id}));
    assert_eq!(saved["private"], true);
    assert!(saved["place"].is_null());
    assert_eq!(saved["track"]["count"], 2);
    assert_eq!(call(&nb, "notebook", json!({"id":saved["notebook_id"]}))["tracks_book"], true);
    assert!(nb.places_books().unwrap().iter().all(|book| json!(book.id) != saved["notebook_id"]));
    assert!(share_inventory(&temp.0.join("notebook.sqlite")).unwrap().iter().all(|book| book.name != "Tracks"));
    drop(nb);
    let nb = Notebook::new(cfg(&temp.0));
    assert_eq!(call(&nb, "track_finalize", json!({"id":id})), saved);
    assert_eq!(call(&nb, "track_recover", json!({})), json!({}));
    let second = self::saved(&nb);
    assert_eq!(second["notebook_id"], saved["notebook_id"]);
    assert_ne!(second["title"], saved["title"]);
}

#[test]
fn track_geometry_survives_edits_and_recovery_while_purge_removes_points() {
    let (nb, _temp) = notebook("track-trash");
    let entry = saved(&nb);
    let id = &entry["id"];
    let book = &entry["notebook_id"];
    let args = json!({"id": id});
    let geometry = call(&nb, "track_geometry", args.clone());
    let mut edit = json!({"id":id,"notebook_id":book,"occurred_at":entry["occurred_at"],
        "title":"Renamed", "body":"Creek crossing", "private":true, "props":{"on_map":false}});
    let updated = call(&nb, "entry_save", edit.clone());
    assert_eq!(updated["title"], "Renamed");
    assert_eq!(call(&nb, "track_geometry", args.clone()), geometry);
    assert_eq!(call(&nb, "track_visible", json!({}))["entries"], json!([]));
    edit["private"] = json!(false);
    assert_eq!(err(&nb, "entry_save", edit).code, "bad_json");
    let deletion = call(&nb, "entry_delete", args.clone());
    assert_eq!(err(&nb, "track_geometry", args.clone()).code, "not_found");
    call(&nb, "recovery_restore", json!({"id":deletion["batch"]["id"]}));
    assert_eq!(call(&nb, "track_geometry", args.clone()), geometry);
    let deletion = call(&nb, "notebook_delete", json!({"id":book}));
    call(&nb, "recovery_restore", json!({"id":deletion["batch"]["id"]}));
    assert_eq!(call(&nb, "track_geometry", args.clone()), geometry);
    let deletion = call(&nb, "entry_delete", args.clone());
    call(&nb, "recovery_purge", json!({"id":deletion["batch"]["id"]}));
    nb.with_conn(|c| {
        for table in ["tracks", "track_points", "track_segments"] {
            let count: i64 = c.query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |r| r.get(0))?;
            assert_eq!(count, 0, "{table}");
        }
        Ok(())
    }).unwrap();
}

#[test]
fn migration_keeps_existing_notebooks_and_empty_recordings_remain_recoverable() {
    let (nb, temp) = notebook("track-migrate");
    let book = journal_id(&nb);
    let entry = add(&nb, &book, "2026-12-20T18:00:00-07:00", json!({}));
    nb.raw_sql("DROP TRIGGER track_entry_purge; DROP TRIGGER track_recovery_purge;
        DROP TABLE track_walk; DROP TABLE track_calibration; DROP TABLE track_points; DROP TABLE track_segments; DROP TABLE tracks;
        UPDATE meta SET value='4' WHERE key='schema_version';").unwrap();
    drop(nb);
    let nb = Notebook::new(cfg(&temp.0));
    assert_eq!(call(&nb, "entry", json!({"id":entry["id"]})), entry);
    let track = start(&nb);
    let id = &track["id"];
    call(&nb, "track_pause", pause(id, 0, 0, vec![point(1.0, 2.0, 5)], 10));
    assert_eq!(err(&nb, "track_finalize", json!({"id":id})).message, "No path recorded");
    assert_eq!(call(&nb, "track_recover", json!({}))["count"], 1);
    call(&nb, "track_discard", json!({"id":id}));
    assert_eq!(call(&nb, "track_recover", json!({})), json!({}));
}


#[test]
fn walking_checkpoints_replace_counts_and_never_enter_portable_geometry() {
    let (nb, _temp) = notebook("track-walking");
    let saved = saved(&nb);
    let id = &saved["id"];
    let original = call(&nb, "track_geometry", json!({"id":id}));
    let calibration = call(&nb, "track_calibration", json!({"metres":100,"steps":130}));
    assert_eq!(calibration["steps"], 130);
    assert_eq!(err(&nb, "track_calibration", json!({"metres":0,"steps":130})).code, "bad_json");
    assert_eq!(call(&nb, "track_calibration", json!({})), calibration);
    let mut interval = json!({"id":id,"interval":"sensor-1","from_ms":1000,"to_ms":2000,"steps":80,"approximate":true});
    assert_eq!(call(&nb, "track_walk", interval.clone())["steps"], 80);
    interval["steps"] = json!(78);
    interval["approximate"] = json!(false);
    assert_eq!(call(&nb, "track_walk", interval.clone()), json!({"steps":78,"approximate":false}));
    assert_eq!(call(&nb, "track_walk", interval)["steps"], 78);
    assert_eq!(call(&nb, "track_geometry", json!({"id":id})), original);
    let b = call(&nb, "entry_delete", json!({"id":id}));
    call(&nb, "recovery_restore", json!({"id":b["batch"]["id"]}));
    assert_eq!(call(&nb, "track_walk", json!({"id":id}))["steps"], 78);
    call(&nb, "entry_delete_permanent", json!({"id":id}));
    nb.with_conn(|c| {
        let count: i64 = c.query_row("SELECT count(*) FROM track_walk", [], |r| r.get(0))?;
        assert_eq!(count, 0);
        Ok(())
    }).unwrap();
}
