//! Local recovery. Active queries only read the ordinary tables. A batch owns
//! copies of the original rows and references the existing files by attachment ID.

use super::*;
use rusqlite::TransactionBehavior;
use std::io::ErrorKind;
use std::path::PathBuf;

const BOOK: &str = "id,template,private,map,def_json,template_ref,last_used,created,updated,rev";
const ENTRY: &str = "id,notebook_id,occurred_at,occurred_day,occurred_ts,created,updated,rev,draft,private,title,body,
    values_json,lat,lon,place_label,place_key,extra_props,app_props";
const ATTACHMENT: &str = "id,entry_id,kind,field_id,ord,name,mime,width,height,bytes,created";
const SOURCE: &str = "notebook_id,key,entry_id,source,base,state";
const DAY_MS: i64 = 86_400_000;
const PURGED_RECORD_AGE_MS: i64 = 180 * DAY_MS;

pub(super) fn migrate(c: &Connection) -> Result<()> {
    let tx = c.unchecked_transaction()?;
    tx.execute_batch(&format!(
        "CREATE TABLE IF NOT EXISTS recovery_batches(
             id TEXT PRIMARY KEY, kind TEXT NOT NULL, object_id TEXT NOT NULL,
             parent_id TEXT, title TEXT NOT NULL, parent_title TEXT, private INTEGER NOT NULL,
             deleted_at INTEGER NOT NULL, expires_at INTEGER NOT NULL, entry_count INTEGER NOT NULL,
             bytes INTEGER NOT NULL DEFAULT 0, payload_version INTEGER NOT NULL DEFAULT 1,
             external TEXT, pending TEXT, effects TEXT, attribution TEXT);
         CREATE INDEX IF NOT EXISTS recovery_expiry ON recovery_batches(expires_at);
         CREATE INDEX IF NOT EXISTS recovery_object ON recovery_batches(object_id);
         CREATE INDEX IF NOT EXISTS recovery_pending ON recovery_batches(pending) WHERE pending IS NOT NULL;
         CREATE TABLE IF NOT EXISTS recovery_notebooks AS SELECT CAST('' AS TEXT) AS batch_id,{BOOK} FROM notebooks WHERE 0;
         CREATE TABLE IF NOT EXISTS recovery_entries AS SELECT CAST('' AS TEXT) AS batch_id,{ENTRY} FROM entries WHERE 0;
         CREATE TABLE IF NOT EXISTS recovery_attachments AS SELECT CAST('' AS TEXT) AS batch_id,{ATTACHMENT} FROM attachments WHERE 0;
         CREATE TABLE IF NOT EXISTS recovery_sources AS SELECT CAST('' AS TEXT) AS batch_id,{SOURCE} FROM source_rows WHERE 0;
         CREATE TABLE IF NOT EXISTS recovery_migrations(batch_id TEXT NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL);
         CREATE TABLE IF NOT EXISTS recovery_files(batch_id TEXT NOT NULL, path TEXT NOT NULL, PRIMARY KEY(batch_id,path));
         CREATE TABLE IF NOT EXISTS recovery_unlink(path TEXT PRIMARY KEY);
         CREATE TABLE IF NOT EXISTS recovery_effects(
             batch_id TEXT NOT NULL, action TEXT NOT NULL, payload TEXT NOT NULL, PRIMARY KEY(batch_id,action));
         CREATE INDEX IF NOT EXISTS recovery_notebooks_batch ON recovery_notebooks(batch_id);
         CREATE INDEX IF NOT EXISTS recovery_entries_batch ON recovery_entries(batch_id);
         CREATE INDEX IF NOT EXISTS recovery_entries_id ON recovery_entries(id);
         CREATE INDEX IF NOT EXISTS recovery_attachments_batch ON recovery_attachments(batch_id);
         CREATE INDEX IF NOT EXISTS recovery_attachments_id ON recovery_attachments(id);
         CREATE INDEX IF NOT EXISTS recovery_sources_batch ON recovery_sources(batch_id);
         CREATE INDEX IF NOT EXISTS recovery_sources_key ON recovery_sources(notebook_id,key);
         CREATE INDEX IF NOT EXISTS recovery_migrations_batch ON recovery_migrations(batch_id);"
    ))?;
    let has_attribution: bool = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('recovery_batches') WHERE name='attribution')", [], |r| r.get(0),
    )?;
    if !has_attribution {
        tx.execute_batch("ALTER TABLE recovery_batches ADD COLUMN attribution TEXT;")?;
    }
    tx.execute("INSERT OR REPLACE INTO meta(key,value) VALUES('schema_version',?1)", ["4"])?;
    tx.commit()?;
    Ok(())
}

fn retention_days(args: &Value) -> Result<i64> {
    match args.get("retention_days") {
        None => Ok(30),
        Some(v) => v.as_i64().filter(|n| matches!(n, 7 | 30 | 90)).ok_or_else(|| Error::bad("retention_days must be 7, 30 or 90")),
    }
}

fn media_paths(id: &str, kind: &str) -> Vec<String> {
    if !valid_id(id) {
        return Vec::new();
    }
    if kind == "file" {
        vec![format!("files/{id}")]
    } else {
        ["photos", "thumbs", "previews"].into_iter().map(|dir| format!("{dir}/{id}.jpg")).collect()
    }
}

pub(crate) fn reserved(c: &Connection, table: &str, id: &str) -> Result<bool> {
    let sql = match table {
        "notebooks" => "SELECT EXISTS(SELECT 1 FROM recovery_notebooks n JOIN recovery_batches b ON b.id=n.batch_id WHERE n.id=?1 AND b.kind='notebook')",
        "entries" => "SELECT EXISTS(SELECT 1 FROM recovery_entries WHERE id=?1)",
        "attachments" => "SELECT EXISTS(SELECT 1 FROM recovery_attachments WHERE id=?1)",
        _ => unreachable!("recovery reservation table"),
    };
    Ok(c.query_row(sql, [id], |r| r.get(0))?)
}

pub(crate) fn delete(
    c: &mut Connection, media: &Path, op: &str, args: &Value, external: &Value,
) -> Result<Value> {
    let whole = op == "notebook_delete";
    let place_only = op == "place_delete";
    check_keys(args, &["id", "retention_days", "effects", "attribution", "expected_entries"])?;
    let object_id = str_arg(args, "id")?;
    let days = retention_days(args)?;
    let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
    if let Some(expected) = args.get("expected_entries") {
        let expected = expected.as_object().filter(|_| !place_only).ok_or_else(|| Error::bad("expected_entries requires an entry or notebook delete"))?;
        let sql = if whole { "SELECT id,rev FROM entries WHERE notebook_id=?1" } else { "SELECT id,rev FROM entries WHERE id=?1" };
        let mut stmt = tx.prepare(sql)?;
        let actual = stmt.query_map([object_id], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        if actual.len() != expected.len() || actual.iter().any(|(id, rev)| expected.get(id).and_then(Value::as_i64) != Some(*rev)) {
            return Err(Error::conflict("the entries changed during sync"));
        }
    }
    let entry = if whole || place_only {
        None
    } else {
        Some(entry_json(&tx, object_id)?.ok_or_else(|| Error::not_found(format!("no entry with id {object_id:?}")))?)
    };
    let book_id = if whole { Some(object_id) } else { entry.as_ref().and_then(|e| e["notebook_id"].as_str()) };
    let book = book_id.map(|id| load_notebook(&tx, id)).transpose()?.flatten();
    if whole {
        if book.is_none() {
            return Err(Error::not_found(format!("no notebook with id {object_id:?}")));
        }
        if saved_places_id(&tx)?.as_deref() == Some(object_id) {
            return Err(Error::bad("the Places notebook holds the saved places and is not deleted; delete its places instead"));
        }
    }
    let kind = if whole { "notebook" } else if external["place"].is_object() { "place" } else { "entry" };
    let title = if whole {
        book.as_ref().map(|b| b.def.name.as_str())
    } else {
        entry.as_ref().and_then(|e| e["title"].as_str()).or_else(|| external["place"]["name"].as_str())
    };
    let title: String = title.unwrap_or("").chars().take(100).collect();
    let private = book.as_ref().is_some_and(|b| b.private) || entry.as_ref().is_some_and(|e| e["private"] == true);
    let parent_title = (!whole).then(|| book.as_ref().map(|b| b.def.name.as_str())).flatten();
    let batch = new_id();
    let deleted = now_ms();
    let expires = deleted + days * DAY_MS;
    let external = (!external.is_null()).then(|| external.to_string());
    let effects = args.get("effects").filter(|v| !v.is_null()).map(Value::to_string);
    let attribution = args.get("attribution").filter(|v| !v.is_null()).map(Value::to_string);
    tx.execute(
        "INSERT INTO recovery_batches(id,kind,object_id,parent_id,title,parent_title,private,deleted_at,expires_at,entry_count,external,pending,effects,attribution)
         VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,0,?10,CASE WHEN ?10 IS NOT NULL THEN 'delete' END,?11,?12)",
        params![batch, kind, object_id, book_id.filter(|_| !whole), title, parent_title, private, deleted, expires, external, effects, attribution],
    )?;
    if let Some(id) = book_id {
        tx.execute(&format!("INSERT INTO recovery_notebooks SELECT ?1,{BOOK} FROM notebooks WHERE id=?2"), params![batch, id])?;
        // A single entry can later recreate its notebook and needs the migration links as well as the definition.
        tx.execute("INSERT INTO recovery_migrations SELECT ?1,key,value FROM meta WHERE key LIKE 'migrated:%' AND value=?2", params![batch, id])?;
    }
    let mut count = 0;
    if !place_only {
        let (entry_filter, source_filter) = if whole { ("notebook_id", "notebook_id") } else { ("id", "entry_id") };
        count = tx.execute(
            &format!("INSERT INTO recovery_entries SELECT ?1,{ENTRY} FROM entries WHERE {entry_filter}=?2"),
            params![batch, object_id],
        )?;
        tx.execute(
            &format!("INSERT INTO recovery_attachments SELECT ?1,{ATTACHMENT} FROM attachments
                      WHERE entry_id IN (SELECT id FROM recovery_entries WHERE batch_id=?1)"),
            [&batch],
        )?;
        tx.execute(
            &format!("INSERT INTO recovery_sources SELECT ?1,{SOURCE} FROM source_rows WHERE {source_filter}=?2"),
            params![batch, object_id],
        )?;
        let attachments = {
            let mut stmt = tx.prepare("SELECT id,kind FROM recovery_attachments WHERE batch_id=?1")?;
            let rows = stmt.query_map([&batch], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
            rows.collect::<rusqlite::Result<Vec<_>>>()?
        };
        let mut bytes = 0u64;
        for (id, kind) in attachments {
            for path in media_paths(&id, &kind) {
                match std::fs::metadata(media.join(&path)) {
                    Ok(meta) => {
                        bytes = bytes.saturating_add(meta.len());
                        tx.execute("INSERT INTO recovery_files VALUES(?1,?2)", params![batch, path])?;
                    }
                    Err(e) if e.kind() == ErrorKind::NotFound => {}
                    Err(e) => return Err(Error { code: "io", message: format!("inspect attachment {path}: {e}") }),
                }
            }
        }
        tx.execute("UPDATE recovery_batches SET bytes=?2 WHERE id=?1", params![batch, bytes.min(i64::MAX as u64) as i64])?;
        tx.execute(&format!("DELETE FROM entries_fts WHERE rowid IN (SELECT rowid FROM entries WHERE {entry_filter}=?1)"), [object_id])?;
        tx.execute("DELETE FROM attachments WHERE entry_id IN (SELECT id FROM recovery_entries WHERE batch_id=?1)", [&batch])?;
        tx.execute("UPDATE tracks SET batch_id=?1 WHERE id IN (SELECT id FROM recovery_entries WHERE batch_id=?1)", [&batch])?;
        tx.execute(&format!("DELETE FROM entries WHERE {entry_filter}=?1"), [object_id])?;
        if whole {
            tx.execute("DELETE FROM source_rows WHERE notebook_id=?1", [object_id])?;
            tx.execute("DELETE FROM meta WHERE key LIKE 'migrated:%' AND value=?1", [object_id])?;
            tx.execute("DELETE FROM notebooks WHERE id=?1", [object_id])?;
        } else {
            tx.execute("UPDATE source_rows SET state='deleted' WHERE entry_id=?1", [object_id])?;
        }
    }
    tx.execute(
        "UPDATE recovery_batches SET entry_count=?2,bytes=bytes
          + COALESCE(length(CAST(external AS BLOB)),0) + COALESCE(length(CAST(effects AS BLOB)),0)
          + COALESCE((SELECT SUM(length(CAST(COALESCE(title,'')||COALESCE(body,'')||COALESCE(values_json,'') AS BLOB))) FROM recovery_entries WHERE batch_id=?1),0)
          + COALESCE((SELECT SUM(length(CAST(def_json AS BLOB))) FROM recovery_notebooks WHERE batch_id=?1),0)
          + COALESCE((SELECT SUM(length(CAST(source||base AS BLOB))) FROM recovery_sources WHERE batch_id=?1),0)
          + COALESCE((SELECT SUM(count*100) FROM tracks WHERE batch_id=?1),0)
         WHERE id=?1",
        params![batch, count],
    )?;
    if let Some(effects) = args.get("effects").filter(|v| v.is_object()) {
        let mut targets = json!({"notebook_id": effects["notebook_id"], "place_key": effects["place_key"]});
        if effects["capture_shortcuts"] == true {
            targets["capture_shortcuts"] = Value::Bool(true);
        }
        tx.execute("INSERT INTO recovery_effects VALUES(?1,'delete',?2)", params![batch, targets.to_string()])?;
    }
    let summary = summary(&tx, &batch)?;
    tx.commit()?;
    Ok(json!({"deleted": object_id, "entries": count, "batch": summary}))
}

const SUMMARY: &str = "id,kind,object_id,parent_id,title,
    CASE WHEN EXISTS(SELECT 1 FROM recovery_notebooks n WHERE n.batch_id=recovery_batches.id AND n.private=1)
           OR EXISTS(SELECT 1 FROM notebooks n WHERE n.id=recovery_batches.parent_id AND n.private=1)
         THEN NULL ELSE parent_title END,
    (private OR EXISTS(SELECT 1 FROM notebooks n WHERE n.id=recovery_batches.parent_id AND n.private=1)),
    deleted_at,expires_at,entry_count,bytes,attribution";

fn summary_row(r: &Row<'_>) -> rusqlite::Result<Value> {
    let private: bool = r.get(6)?;
    let title = if private { None } else { Some(r.get::<_, String>(4)?) };
    let mut summary = json!({
        "id": r.get::<_, String>(0)?, "kind": r.get::<_, String>(1)?, "object_id": r.get::<_, String>(2)?,
        "parent_id": r.get::<_, Option<String>>(3)?, "title": title, "parent_title": r.get::<_, Option<String>>(5)?,
        "private": private, "deleted_at": r.get::<_, i64>(7)?, "expires_at": r.get::<_, i64>(8)?,
        "entry_count": r.get::<_, i64>(9)?, "bytes": r.get::<_, i64>(10)?,
    });
    if let Some(attribution) = r.get::<_, Option<String>>(11)? {
        summary["attribution"] = serde_json::from_str(&attribution).map_err(|error|
            rusqlite::Error::FromSqlConversionFailure(11, rusqlite::types::Type::Text, Box::new(error)))?;
    }
    Ok(summary)
}

fn summary(c: &Connection, id: &str) -> Result<Value> {
    let sql = format!("SELECT {SUMMARY} FROM recovery_batches WHERE id=?1");
    if let Some(row) = c.query_row(&sql, [id], summary_row).optional()? {
        return Ok(row);
    }
    let retired: Option<(i64, i64)> = c.query_row(
        "SELECT expires_at,purged_at FROM recovery_retired WHERE id=?1", [id], |r| Ok((r.get(0)?, r.get(1)?)),
    ).optional()?;
    if retired.is_some_and(|(expires, purged)| expires <= purged) {
        return Err(Error { code: "expired", message: "the recovery deadline has passed".into() });
    }
    Err(Error::not_found("this recovery batch is gone"))
}

/// Consulted only when the live object is absent. A caller that lost its
/// original reply receives the existing batch, with the original deadline.
pub(crate) fn previous_delete(c: &Connection, kind: &str, object_id: &str) -> Result<Option<Value>> {
    let filter = match kind {
        "place" => "kind='place' AND json_extract(external,'$.place.key')=?1",
        "entry" => "kind IN ('entry','place') AND object_id=?1",
        _ => "kind='notebook' AND object_id=?1",
    };
    let sql = format!("SELECT {SUMMARY} FROM recovery_batches WHERE {filter} ORDER BY rowid DESC LIMIT 1");
    Ok(c.query_row(&sql, [object_id], summary_row).optional()?
        .map(|batch| json!({"deleted":object_id, "entries":batch["entry_count"], "batch":batch})))
}

pub(crate) fn list(c: &Connection) -> Result<Value> {
    prune_retired(c)?;
    let mut stmt = c.prepare(&format!("SELECT {SUMMARY} FROM recovery_batches ORDER BY deleted_at DESC,rowid DESC"))?;
    let batches = stmt.query_map([], summary_row)?.collect::<rusqlite::Result<Vec<_>>>()?;
    let files_pending: i64 = c.query_row("SELECT count(*) FROM recovery_unlink", [], |r| r.get(0))?;
    Ok(json!({"batches": batches, "files_pending": files_pending, "server_now": now_ms()}))
}

pub(crate) fn sync_ids(c: &Connection) -> Result<Value> {
    let mut photos = c.prepare("SELECT id,entry_id FROM recovery_shared_photos")?;
    let photos = photos.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?
        .collect::<rusqlite::Result<std::collections::BTreeMap<_, _>>>();
    let whole = ids_of(c, "SELECT id FROM recovery_batches WHERE kind='notebook' ORDER BY deleted_at", &[])?;
    let books = whole.iter().map(|batch| held_notebook(c, batch)).collect::<Result<Vec<_>>>()?;
    Ok(json!({
        "entries": ids_of(c, "SELECT DISTINCT id FROM recovery_entries", &[])?,
        "notebooks": ids_of(c, "SELECT DISTINCT n.id FROM recovery_notebooks n JOIN recovery_batches b ON n.batch_id=b.id WHERE b.kind='notebook'", &[])?,
        "attachments": ids_of(c, "SELECT DISTINCT id FROM recovery_attachments", &[])?,
        "shared_photos": photos?,
        "notebook_defs": books,
    }))
}

pub(super) fn prune_retired(c: &Connection) -> Result<()> {
    let cutoff = now_ms() - PURGED_RECORD_AGE_MS;
    c.execute("DELETE FROM recovery_retired WHERE purged_at<=?1", [cutoff])?;
    c.execute("DELETE FROM recovery_shared_photos WHERE purged_at<=?1", [cutoff])?;
    Ok(())
}

pub(crate) fn ack_shared_photo(c: &Connection, args: &Value) -> Result<Value> {
    check_keys(args, &["id"])?;
    c.execute("DELETE FROM recovery_shared_photos WHERE id=?1", [str_arg(args, "id")?])?;
    Ok(json!({}))
}

/// Only sync calls this, to distinguish a stale echo from a changed version.
pub(crate) fn sync_entry(c: &Connection, args: &Value) -> Result<Value> {
    check_keys(args, &["id"])?;
    let id = str_arg(args, "id")?;
    let held: Option<(String, i64)> = c.query_row(
        "SELECT e.batch_id,b.expires_at FROM recovery_entries e JOIN recovery_batches b ON b.id=e.batch_id
         WHERE e.id=?1 ORDER BY e.rowid DESC LIMIT 1", [id], |r| Ok((r.get(0)?, r.get(1)?)),
    ).optional()?;
    let Some((batch, expires_at)) = held else { return Ok(json!({})) };
    let entry = entry_json_for_batch(c, id, Some(&batch))?;
    Ok(json!({
        "entry": entry, "batch_id": batch, "expires_at": expires_at, "notebook": held_notebook(c, &batch)?,
    }))
}

fn held_notebook(c: &Connection, batch: &str) -> Result<Value> {
    let notebook = c.query_row(
        "SELECT id,template,def_json,private,map,template_ref,created FROM recovery_notebooks WHERE batch_id=?1",
        [batch], |r| Ok((
            r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, String>(2)?,
            r.get::<_, bool>(3)?, r.get::<_, bool>(4)?, r.get::<_, Option<String>>(5)?, r.get::<_, i64>(6)?,
        )),
    )?;
    let def: Value = serde_json::from_str(&notebook.2)?;
    Ok(json!({
        "id":notebook.0, "template":notebook.1, "def":def, "private":notebook.3, "map":notebook.4,
        "template_ref":notebook.5, "created":notebook.6, "saved_places":saved_places_id(c)?.as_deref() == Some(notebook.0.as_str()),
    }))
}

/// Commit the incoming content and its link to recovery together. A retry
/// returns the existing draft, including any edits the person has made to it.
pub(crate) fn save_sync_edit(c: &mut Connection, args: &Value) -> Result<Value> {
    let edit = &args["held_sync_edit"];
    check_keys(edit, &["id", "batch_id", "title", "full_content", "complete_photos"])?;
    let id = str_arg(edit, "id")?;
    let batch = str_arg(edit, "batch_id")?;
    let draft = str_arg(args, "id")?;
    if !valid_id(draft) || args["draft"] != true || args["private"] != true {
        return Err(Error::bad("the incoming sync edit must be a private draft with its own ID"));
    }
    let title = opt_text(edit, "title", MAX_TITLE)?;
    let full = opt_bool(edit, "full_content")?.unwrap_or(false);
    let photos = opt_bool(edit, "complete_photos")?.unwrap_or(false);
    let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let held: bool = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM recovery_entries WHERE batch_id=?1 AND id=?2)",
        params![batch, id], |r| r.get(0),
    )?;
    if !held {
        return Err(Error::conflict("the original entry is no longer held for recovery"));
    }
    if let Some(existing) = entry_json(&tx, draft)? {
        let linked: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM recovery_sync_edits WHERE batch_id=?1 AND entry_id=?2 AND draft_id=?3)",
            params![batch, id, draft], |r| r.get(0),
        )?;
        return if linked { Ok(existing) } else { Err(Error::conflict("the sync draft ID is already in use")) };
    }
    let mut entry = args.clone();
    entry.as_object_mut().expect("checked draft arguments").remove("held_sync_edit");
    let (saved, _) = entry_save_in(&tx, &entry)?;
    tx.execute(
        "INSERT OR REPLACE INTO recovery_sync_edits(batch_id,entry_id,draft_id,title,full_content,complete_photos)
         VALUES(?1,?2,?3,?4,?5,?6)",
        params![batch, id, draft, title, full, photos],
    )?;
    tx.commit()?;
    Ok(saved)
}

pub(crate) fn place_keys(c: &Connection) -> Result<Value> {
    let keys = ids_of(c,
        "SELECT DISTINCT json_extract(external,'$.place.key') FROM recovery_batches WHERE kind='place'",
        &[],
    )?;
    Ok(json!({"keys": keys}))
}

pub(crate) fn pending(c: &Connection) -> Result<Vec<(String, String, String)>> {
    let mut stmt = c.prepare("SELECT id,pending,external FROM recovery_batches WHERE pending IS NOT NULL ORDER BY rowid")?;
    let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, String>(2)?)))?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

pub(crate) fn pending_layer_deletes(c: &Connection) -> Result<Vec<String>> {
    ids_of(c, "SELECT object_id FROM recovery_batches WHERE kind='notebook' AND pending='delete'", &[])
}

pub(crate) fn deleted_external(c: &Connection, id: &str) -> Result<()> {
    c.execute("UPDATE recovery_batches SET pending=NULL WHERE id=?1 AND pending='delete'", [id])?;
    Ok(())
}

pub(crate) fn prepare_restore(c: &mut Connection, media: &Path, id: &str) -> Result<Option<Value>> {
    let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let batch = summary(&tx, id)?;
    if batch["expires_at"].as_i64().unwrap_or_default() <= now_ms() {
        return Err(Error { code: "expired", message: "the recovery deadline has passed".into() });
    }
    let (external, pending): (Option<String>, Option<String>) = tx.query_row(
        "SELECT external,pending FROM recovery_batches WHERE id=?1", [id], |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    if pending.is_some() {
        return Err(Error { code: "busy", message: "this recovery operation is still being completed".into() });
    }
    check_restore(&tx, media, id)?;
    if external.is_some() {
        tx.execute("UPDATE recovery_batches SET pending='restore' WHERE id=?1", [id])?;
    }
    tx.commit()?;
    external.map(|v| serde_json::from_str(&v).map_err(Into::into)).transpose()
}

fn parent(c: &Connection, id: &str) -> Result<Option<(String, String)>> {
    Ok(c.query_row("SELECT id,def_json FROM recovery_notebooks WHERE batch_id=?1", [id], |r| Ok((r.get(0)?, r.get(1)?))).optional()?)
}

fn check_restore(c: &Connection, media: &Path, id: &str) -> Result<()> {
    if let Some((book, def)) = parent(c, id)? {
        let current = load_notebook(c, &book)?;
        if let Some(current) = current {
            let original_created: i64 = c.query_row("SELECT created FROM recovery_notebooks WHERE batch_id=?1", [id], |r| r.get(0))?;
            if current.created != original_created {
                return Err(Error::conflict("the original notebook ID is already in use"));
            }
        } else {
            let name = NotebookDef::from_stored(&def)?.name;
            if all_notebooks(c)?.iter().any(|b| b.def.name.to_lowercase() == name.to_lowercase()) {
                return Err(Error::conflict(format!("a notebook named {name:?} already exists")));
            }
        }
    }
    for (active, held, label) in [
        ("entries", "recovery_entries", "entry"),
        ("attachments", "recovery_attachments", "attachment"),
    ] {
        let exists: bool = c.query_row(
            &format!("SELECT EXISTS(SELECT 1 FROM {active} a JOIN {held} r ON r.id=a.id WHERE r.batch_id=?1)"),
            [id], |r| r.get(0),
        )?;
        if exists {
            return Err(Error::conflict(format!("an original {label} ID is already in use")));
        }
    }
    let used_source: bool = c.query_row(
        "SELECT EXISTS(SELECT 1 FROM recovery_sources r JOIN source_rows s USING(notebook_id,key)
          WHERE r.batch_id=?1 AND s.entry_id IS NOT r.entry_id)",
        [id], |r| r.get(0),
    )?;
    if used_source {
        return Err(Error::conflict("a source row was reassigned to another entry"));
    }
    for path in ids_of(c, "SELECT path FROM recovery_files WHERE batch_id=?1", &[&id])? {
        if !media.join(&path).is_file() {
            return Err(Error::conflict(format!("a retained attachment is missing ({path})")));
        }
    }
    Ok(())
}

pub(crate) fn cancel_restore(c: &Connection, id: &str) -> Result<()> {
    c.execute("UPDATE recovery_batches SET pending=NULL WHERE id=?1 AND pending='restore'", [id])?;
    Ok(())
}

/// The external write, when required, occurs after all notebook SQL has succeeded
/// and before commit. Its intent was committed first, so startup can retry it.
pub(crate) fn restore(
    c: &mut Connection, media: &Path, id: &str, finish_external: impl FnOnce() -> Result<()>,
) -> Result<Value> {
    plan_copy_media(c, id)?;
    let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let mut batch = summary(&tx, id)?;
    let pending: Option<String> = tx.query_row("SELECT pending FROM recovery_batches WHERE id=?1", [id], |r| r.get(0))?;
    if pending.as_deref() != Some("restore") && batch["expires_at"].as_i64().unwrap_or_default() <= now_ms() {
        return Err(Error { code: "expired", message: "the recovery deadline has passed".into() });
    }
    check_restore(&tx, media, id)?;
    if let Some((book, _)) = parent(&tx, id)? {
        if load_notebook(&tx, &book)?.is_none() {
            tx.execute(&format!("INSERT INTO notebooks({BOOK}) SELECT {BOOK} FROM recovery_notebooks WHERE batch_id=?1"), [id])?;
        }
        tx.execute("INSERT OR IGNORE INTO meta(key,value) SELECT key,value FROM recovery_migrations WHERE batch_id=?1", [id])?;
    }
    tx.execute(&format!("INSERT INTO entries({ENTRY}) SELECT {ENTRY} FROM recovery_entries WHERE batch_id=?1"), [id])?;
    tx.execute(&format!("INSERT INTO attachments({ATTACHMENT}) SELECT {ATTACHMENT} FROM recovery_attachments WHERE batch_id=?1"), [id])?;
    tx.execute("UPDATE tracks SET batch_id=NULL WHERE batch_id=?1", [id])?;
    let mut copies = ConflictMedia::default();
    batch["with_later_edit"] = json!(apply_sync_edits(&tx, media, &mut copies, id, batch["kind"] == "place")?);
    if batch["kind"] == "notebook" {
        tx.execute(
            &format!("INSERT INTO source_rows({SOURCE}) SELECT {SOURCE} FROM recovery_sources WHERE batch_id=?1
                ON CONFLICT(notebook_id,key) DO UPDATE SET state=excluded.state,base=excluded.base
                WHERE source_rows.state='deleted' AND EXISTS(SELECT 1 FROM entries WHERE id=excluded.entry_id)"),
            [id],
        )?;
    } else {
        tx.execute(
            &format!("INSERT INTO source_rows({SOURCE}) SELECT {SOURCE} FROM recovery_sources WHERE batch_id=?1
                ON CONFLICT(notebook_id,key) DO UPDATE SET state=excluded.state,base=excluded.base"),
            [id],
        )?;
    }
    for entry in ids_of(&tx, "SELECT id FROM recovery_entries WHERE batch_id=?1", &[&id])? {
        index_entry(&tx, &entry)?;
    }
    let effects: Option<String> = tx.query_row("SELECT effects FROM recovery_batches WHERE id=?1", [id], |r| r.get(0))?;
    erase(&tx, id, false)?;
    if let Some(effects) = &effects {
        tx.execute("INSERT INTO recovery_effects VALUES(?1,'restore',?2)", params![id, effects])?;
    }
    finish_external()?;
    tx.commit()?;
    copies.0.clear();
    if let Err(error) = unlink(c, media) {
        eprintln!("notebook recovery: could not retry attachment cleanup: {error:?}");
    }
    let effects = effects.map(|s| serde_json::from_str::<Value>(&s)).transpose()?;
    Ok(json!({"restored": batch, "effects": effects}))
}

fn apply_sync_edits(c: &Connection, media: &Path, copies: &mut ConflictMedia, batch: &str, saved_place: bool) -> Result<bool> {
    type Edit = (String, String, Option<String>, bool, bool, bool, String);
    let mut stmt = c.prepare(
        "SELECT r.entry_id,r.draft_id,r.title,r.full_content,r.complete_photos,
                a.draft=1 AND a.private=1 AND a.rev=1,a.notebook_id
           FROM recovery_sync_edits r JOIN entries a ON a.id=r.draft_id
          WHERE r.batch_id=?1 AND r.rowid=(
              SELECT MAX(other.rowid) FROM recovery_sync_edits other JOIN entries d ON d.id=other.draft_id
               WHERE other.batch_id=r.batch_id AND other.entry_id=r.entry_id
          )",
    )?;
    let edits = stmt.query_map([batch], |r| Ok((
        r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?, r.get(6)?,
    )))?.collect::<rusqlite::Result<Vec<Edit>>>()?;
    let mut adopted = false;
    for (entry, draft, title, full, photos, untouched, draft_book) in edits {
        if !untouched {
            continue;
        }
        let original_book = keep_other_version(c, media, copies, batch, &entry, saved_place)?;
        adopted = true;
        c.execute(
            "UPDATE entries SET (title,body,updated,rev,occurred_at,occurred_day,occurred_ts,
                 lat,lon,place_label,app_props,extra_props) =
              (SELECT ?3,d.body,?4,entries.rev+1,
                 CASE WHEN ?5 THEN d.occurred_at ELSE entries.occurred_at END,
                 CASE WHEN ?5 THEN d.occurred_day ELSE entries.occurred_day END,
                 CASE WHEN ?5 THEN d.occurred_ts ELSE entries.occurred_ts END,
                 CASE WHEN ?5 AND (NOT ?6 OR d.lat IS NOT NULL AND d.lon IS NOT NULL) THEN d.lat ELSE entries.lat END,
                 CASE WHEN ?5 AND (NOT ?6 OR d.lat IS NOT NULL AND d.lon IS NOT NULL) THEN d.lon ELSE entries.lon END,
                 CASE WHEN ?5 AND (NOT ?6 OR d.lat IS NOT NULL AND d.lon IS NOT NULL) THEN d.place_label ELSE entries.place_label END,
                 CASE WHEN json_type(d.extra_props,'$.share') IS NOT NULL THEN d.app_props
                      ELSE COALESCE(d.app_props,entries.app_props) END,
                 CASE WHEN d.extra_props IS NULL THEN entries.extra_props
                      ELSE json_patch(COALESCE(entries.extra_props,'{}'),d.extra_props) END
                 FROM entries d WHERE d.id=?2) WHERE id=?1",
            params![entry, draft, title, now_ms(), full, saved_place],
        )?;
        if full {
            adopt_sync_fields(c, batch, &entry, &draft, photos)?;
        }
        // Other versions stay available. An independently edited file can
        // contain changes absent from the latest one that arrived.
        for (id, kind) in attached_of(c, "entry_id=?1", &draft)? {
            for path in media_paths(&id, &kind) {
                c.execute("INSERT OR IGNORE INTO recovery_unlink VALUES(?1)", [path])?;
            }
        }
        c.execute("DELETE FROM attachments WHERE entry_id=?1", [&draft])?;
        c.execute("DELETE FROM entries_fts WHERE rowid IN (SELECT rowid FROM entries WHERE id=?1)", [&draft])?;
        c.execute("DELETE FROM entries WHERE id=?1", [&draft])?;
        if draft_book != original_book && sync_edit_book_name(c, &draft_book, batch)? {
            c.execute(
                "DELETE FROM notebooks WHERE id=?1 AND private=1 AND map=0 AND last_used IS NULL
                 AND NOT EXISTS(SELECT 1 FROM entries WHERE notebook_id=?1)
                 AND NOT EXISTS(SELECT 1 FROM source_rows WHERE notebook_id=?1)",
                [&draft_book],
            )?;
        }
    }
    Ok(adopted)
}

fn sync_edit_book_name(c: &Connection, draft: &str, batch: &str) -> Result<bool> {
    let (Some(draft), Some((_, original))) = (load_notebook(c, draft)?, parent(c, batch)?) else {
        return Ok(false);
    };
    let base = format!("{} (sync edits)", NotebookDef::from_stored(&original)?.name.chars().take(50).collect::<String>());
    Ok(draft.def.name == base ||
        draft.def.name.strip_prefix(&base).and_then(|suffix| suffix.strip_prefix(' '))
            .and_then(|suffix| suffix.parse::<u32>().ok()).is_some_and(|n| n >= 2))
}

/// Conflict copies own their attachments, just as copies made during a
/// sync pass do. Drop the new paths if any part of restore rolls back.
#[derive(Default)]
struct ConflictMedia(Vec<PathBuf>);

impl Drop for ConflictMedia {
    fn drop(&mut self) {
        for path in &self.0 {
            let _ = std::fs::remove_file(path);
        }
    }
}

fn plan_copy_media(c: &mut Connection, batch: &str) -> Result<()> {
    let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let attachments = {
        let mut stmt = tx.prepare(
            "SELECT a.id,a.kind FROM recovery_attachments a WHERE a.batch_id=?1
             AND EXISTS(SELECT 1 FROM recovery_sync_edits e WHERE e.batch_id=a.batch_id AND e.entry_id=a.entry_id)
             AND NOT EXISTS(SELECT 1 FROM recovery_copy_media p WHERE p.batch_id=a.batch_id AND p.original_id=a.id)",
        )?;
        let rows = stmt.query_map([batch], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()?
    };
    // Commit each chosen destination before writing its bytes. A stopped
    // restore reuses the same destination on retry, and expiry can reclaim it.
    for (id, kind) in attachments {
        tx.execute("INSERT INTO recovery_copy_media VALUES(?1,?2,?3,?4)", params![batch, id, new_id(), kind])?;
    }
    tx.commit()?;
    Ok(())
}

fn keep_other_version(c: &Connection, media: &Path, copies: &mut ConflictMedia, batch: &str, entry: &str, saved_place: bool) -> Result<String> {
    let (book, title, values): (String, Option<String>, Option<String>) = c.query_row(
        "SELECT notebook_id,title,values_json FROM entries WHERE id=?1", [entry], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
    )?;
    let copy = new_id();
    let suffix = " (other version)";
    let title = title.map(|t| format!("{}{suffix}", t.chars().take(MAX_TITLE - suffix.len()).collect::<String>()));
    let mut values: Map<String, Value> = serde_json::from_str(values.as_deref().unwrap_or("{}"))?;
    c.execute(
        &format!("INSERT INTO entries({ENTRY})
         SELECT ?2,notebook_id,occurred_at,occurred_day,occurred_ts,?3,?3,1,draft,(private OR ?5),?4,body,
                NULL,lat,lon,place_label,NULL,extra_props,
                CASE WHEN ?5 THEN json_set(COALESCE(app_props,'{{}}'),'$.on_map',json('false'),'$.saved_place_copy',1)
                     ELSE app_props END
           FROM entries WHERE id=?1"),
        params![entry, copy, now_ms(), title, saved_place],
    )?;
    tracks::copy(c, entry, &copy)?;
    for (id, kind) in attached_of(c, "entry_id=?1", entry)? {
        let new_attachment: String = c.query_row(
            "SELECT copy_id FROM recovery_copy_media WHERE batch_id=?1 AND original_id=?2",
            params![batch, id], |r| r.get(0),
        )?;
        for (from, to) in media_paths(&id, &kind).into_iter().zip(media_paths(&new_attachment, &kind)) {
            let destination = media.join(to);
            let source = media.join(&from);
            match std::fs::metadata(&source) {
                Ok(_) => {
                    copies.0.push(destination.clone());
                    std::fs::copy(source, &destination)
                        .and_then(|_| std::fs::File::open(destination)?.sync_all())
                        .map_err(|e| Error { code: "io", message: format!("copy retained attachment {from}: {e}") })?;
                }
                Err(e) if e.kind() == ErrorKind::NotFound => {}
                Err(e) => return Err(Error { code: "io", message: format!("inspect retained attachment {from}: {e}") }),
            }
        }
        c.execute(
            &format!("INSERT INTO attachments({ATTACHMENT})
             SELECT ?2,?3,kind,field_id,ord,name,mime,width,height,bytes,created FROM attachments WHERE id=?1"),
            params![id, new_attachment, copy],
        )?;
        for photos in values.values_mut().filter_map(Value::as_array_mut) {
            for photo in photos.iter_mut().filter(|photo| photo.as_str() == Some(id.as_str())) {
                *photo = json!(new_attachment);
            }
        }
    }
    if !values.is_empty() {
        c.execute("UPDATE entries SET values_json=?2 WHERE id=?1", params![copy, Value::Object(values).to_string()])?;
    }
    index_entry(c, &copy)?;
    Ok(book)
}

fn adopt_sync_fields(c: &Connection, batch: &str, entry: &str, draft: &str, replace_photos: bool) -> Result<()> {
    let (held_id, held_def, old_values): (String, String, Option<String>) = c.query_row(
        "SELECT e.notebook_id,n.def_json,e.values_json FROM recovery_entries e
           JOIN recovery_notebooks n ON n.batch_id=e.batch_id AND n.id=e.notebook_id WHERE e.batch_id=?1 AND e.id=?2",
        params![batch, entry], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
    )?;
    let (draft_id, draft_def, new_values): (String, String, Option<String>) = c.query_row(
        "SELECT e.notebook_id,n.def_json,e.values_json FROM entries e JOIN notebooks n ON n.id=e.notebook_id WHERE e.id=?1",
        [draft], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
    )?;
    let held = NotebookDef::from_stored(&held_def)?;
    let source = NotebookDef::from_stored(&draft_def)?;
    let mut values: Map<String, Value> = serde_json::from_str(old_values.as_deref().unwrap_or("{}"))?;
    let incoming: Map<String, Value> = serde_json::from_str(new_values.as_deref().unwrap_or("{}"))?;
    move_sync_photos(c, entry, draft, None, None, replace_photos)?;
    for (idx, field) in source.fields.iter().enumerate() {
        // A draft kept in a separate notebook carries a copy of the original
        // field definitions in their original order, with locally assigned IDs.
        let target = if draft_id == held_id {
            held.field(&field.fid)
        } else {
            held.fields.get(idx).filter(|f| f.label == field.label && f.kind == field.kind)
        };
        let Some(target) = target else { continue };
        let value = incoming.get(&field.fid);
        if target.kind == "photo" {
            move_sync_photos(c, entry, draft, Some(&target.fid), Some(&field.fid), replace_photos)?;
            if !replace_photos {
                if let Some(photos) = value.and_then(Value::as_array) {
                    let current = values.entry(target.fid.clone()).or_insert_with(|| json!([]));
                    if let Some(current) = current.as_array_mut() {
                        current.extend(photos.iter().cloned());
                    }
                }
                continue;
            }
        }
        if let Some(value) = value {
            values.insert(target.fid.clone(), value.clone());
        } else {
            values.remove(&target.fid);
        }
    }
    let values = (!values.is_empty()).then(|| Value::Object(values).to_string());
    c.execute("UPDATE entries SET values_json=?2 WHERE id=?1", params![entry, values])?;
    Ok(())
}

fn move_sync_photos(
    c: &Connection, entry: &str, draft: &str, target_field: Option<&str>, draft_field: Option<&str>, replace: bool,
) -> Result<()> {
    if replace {
        let photos = ids_of(c, "SELECT id FROM attachments WHERE entry_id=?1 AND field_id IS ?2 AND kind='photo'", &[&entry, &target_field])?;
        for id in photos {
            for path in media_paths(&id, "photo") {
                c.execute("INSERT OR IGNORE INTO recovery_unlink VALUES(?1)", [path])?;
            }
        }
        c.execute("DELETE FROM attachments WHERE entry_id=?1 AND field_id IS ?2 AND kind='photo'", params![entry, target_field])?;
    }
    let offset: i64 = c.query_row(
        "SELECT COALESCE(MAX(ord)+1,0) FROM attachments WHERE entry_id=?1 AND field_id IS ?2 AND kind='photo'",
        params![entry, target_field], |r| r.get(0),
    )?;
    c.execute(
        "UPDATE attachments SET entry_id=?1,field_id=?2,ord=ord+?5 WHERE entry_id=?3 AND field_id IS ?4 AND kind='photo'",
        params![entry, target_field, draft, draft_field, offset],
    )?;
    Ok(())
}

fn erase(c: &Connection, id: &str, keep_delete_effect: bool) -> Result<()> {
    let mut stmt = c.prepare("SELECT copy_id,kind FROM recovery_copy_media WHERE batch_id=?1")?;
    let paths = stmt.query_map([id], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
    for row in paths {
        let (copy, kind) = row?;
        for path in media_paths(&copy, &kind) {
            c.execute("INSERT OR IGNORE INTO recovery_unlink VALUES(?1)", [path])?;
        }
    }
    drop(stmt);
    for table in ["recovery_notebooks", "recovery_entries", "recovery_attachments", "recovery_sources", "recovery_migrations", "recovery_files", "recovery_sync_edits", "recovery_copy_media"] {
        c.execute(&format!("DELETE FROM {table} WHERE batch_id=?1"), [id])?;
    }
    c.execute("DELETE FROM recovery_effects WHERE batch_id=?1 AND (NOT ?2 OR action<>'delete')", params![id, keep_delete_effect])?;
    c.execute("DELETE FROM recovery_batches WHERE id=?1", [id])?;
    Ok(())
}

pub(crate) fn purge(c: &mut Connection, media: &Path, op: &str, args: &Value) -> Result<Value> {
    let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
    prune_retired(&tx)?;
    let purged_at = now_ms();
    let batches = match op {
        "recovery_purge" => {
            check_keys(args, &["id"])?;
            let id = str_arg(args, "id")?;
            summary(&tx, id)?;
            let pending: bool = tx.query_row("SELECT pending IS NOT NULL FROM recovery_batches WHERE id=?1", [id], |r| r.get(0))?;
            if pending {
                return Err(Error { code: "busy", message: "this recovery operation is still being completed".into() });
            }
            vec![id.to_string()]
        }
        "recovery_purge_expired" => {
            check_keys(args, &[])?;
            ids_of(&tx, "SELECT id FROM recovery_batches WHERE pending IS NULL AND expires_at<=?1", &[&now_ms()])?
        }
        _ => {
            check_keys(args, &[])?;
            ids_of(&tx, "SELECT id FROM recovery_batches WHERE pending IS NULL", &[])?
        }
    };
    for id in &batches {
        tx.execute(
            "INSERT OR IGNORE INTO recovery_retired SELECT id,expires_at,?2 FROM recovery_batches WHERE id=?1",
            params![id, purged_at],
        )?;
        tx.execute(
            "INSERT OR IGNORE INTO recovery_shared_photos(id,entry_id,purged_at)
             SELECT a.id,a.entry_id,?2 FROM recovery_attachments a JOIN recovery_batches b ON b.id=a.batch_id
              WHERE a.batch_id=?1 AND a.kind='photo' AND b.attribution IS NULL",
            params![id, purged_at],
        )?;
        let mut stmt = tx.prepare("SELECT id,kind FROM recovery_attachments WHERE batch_id=?1")?;
        let files = stmt.query_map([id], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
        for row in files {
            let (attachment, kind) = row?;
            for path in media_paths(&attachment, &kind) {
                tx.execute("INSERT OR IGNORE INTO recovery_unlink VALUES(?1)", [path])?;
            }
        }
        erase(&tx, id, true)?;
    }
    tx.commit()?;
    Ok(json!({"purged": batches.len(), "files_pending": unlink(c, media)?}))
}

/// Unlinks are retried on open and after each purge. Keep the write lock while
/// checking references and unlinking so a concurrent save cannot attach a file.
pub(crate) fn unlink(c: &mut Connection, media: &Path) -> Result<usize> {
    let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let mut pending = 0;
    for path in ids_of(&tx, "SELECT path FROM recovery_unlink", &[])? {
        let Some(name) = Path::new(&path).file_stem().and_then(|s| s.to_str()) else { continue };
        let active: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM attachments WHERE id=?1)", [name], |r| r.get(0))?;
        if !active && !reserved(&tx, "attachments", name)? {
            let file: PathBuf = media.join(&path);
            if let Err(e) = std::fs::remove_file(file) {
                if e.kind() != ErrorKind::NotFound {
                    pending += 1;
                    continue;
                }
            }
        }
        tx.execute("DELETE FROM recovery_unlink WHERE path=?1", [path])?;
    }
    tx.commit()?;
    Ok(pending)
}

pub(crate) fn effects(c: &Connection) -> Result<Value> {
    let mut stmt = c.prepare("SELECT batch_id,action,payload FROM recovery_effects ORDER BY rowid")?;
    let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, String>(2)?)))?;
    let effects = rows.map(|r| {
        let (id, action, payload) = r?;
        Ok(json!({"id": id, "action": action, "payload": serde_json::from_str::<Value>(&payload)?}))
    }).collect::<Result<Vec<_>>>()?;
    Ok(json!({"effects": effects}))
}

pub(crate) fn ack_effect(c: &Connection, args: &Value) -> Result<Value> {
    check_keys(args, &["id", "action"])?;
    let count = c.execute("DELETE FROM recovery_effects WHERE batch_id=?1 AND action=?2", params![str_arg(args, "id")?, str_arg(args, "action")?])?;
    Ok(json!({"acknowledged": count != 0}))
}

pub(crate) fn capture_effect(c: &Connection, args: &Value) -> Result<Value> {
    check_keys(args, &["id", "payload"])?;
    let id = str_arg(args, "id")?;
    let payload = &args["payload"];
    let notebook = str_arg(payload, "notebook_id")?;
    if !payload["shortcuts"].is_array() {
        return Err(Error::bad("shortcuts must be a list"));
    }
    let tx = c.unchecked_transaction()?;
    let count = tx.execute(
        "UPDATE recovery_effects SET payload=?2 WHERE batch_id=?1 AND action='delete'
         AND json_extract(payload,'$.capture_shortcuts')=1 AND json_extract(payload,'$.notebook_id')=?3",
        params![id, json!({"notebook_id": notebook}).to_string(), notebook],
    )?;
    if count != 0 {
        tx.execute("UPDATE recovery_batches SET effects=?2 WHERE id=?1", params![id, payload.to_string()])?;
    }
    tx.commit()?;
    Ok(json!({"captured": count != 0}))
}
