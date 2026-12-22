//! Local identity and guarded writes for the group notebook projection.
//! These tables are additive so the linked protocol and older stores can
//! continue reading and writing their existing rows.

use super::*;

const VERSION: &str = "1";

pub(super) fn init(c: &Connection) -> Result<()> {
    c.execute_batch(
        "CREATE TABLE IF NOT EXISTS group_notebook_identity(
            local_id TEXT PRIMARY KEY, sync_id TEXT NOT NULL,
            origin_group TEXT, display_name TEXT, stored_name TEXT);
         CREATE TABLE IF NOT EXISTS group_notebook_identity_stage(
            local_id TEXT PRIMARY KEY, sync_id TEXT NOT NULL);
         CREATE TABLE IF NOT EXISTS group_notebook_entry_origin(
            local_id TEXT PRIMARY KEY, origin_group TEXT NOT NULL);
         CREATE TABLE IF NOT EXISTS group_notebook_applied(
            kind TEXT NOT NULL, local_id TEXT NOT NULL, rev INTEGER NOT NULL,
            receipt TEXT NOT NULL, PRIMARY KEY(kind,local_id));
         CREATE TRIGGER IF NOT EXISTS group_notebook_entry_deleted AFTER DELETE ON entries BEGIN
            DELETE FROM group_notebook_applied WHERE kind='entry' AND local_id=old.id;
         END;
         CREATE TRIGGER IF NOT EXISTS group_notebook_entry_changed AFTER UPDATE OF rev ON entries
         WHEN old.rev <> new.rev BEGIN
            DELETE FROM group_notebook_applied WHERE kind='entry' AND local_id=old.id;
         END;",
    )?;
    Ok(())
}

pub(super) fn origin(c: &Connection, id: &str) -> Result<Option<String>> {
    Ok(c.query_row(
        "SELECT origin_group FROM group_notebook_identity WHERE local_id=?1", [id],
        |r| r.get::<_, Option<String>>(0),
    ).optional()?.flatten())
}

pub(super) fn entry_origin(c: &Connection, id: &str) -> Result<Option<String>> {
    Ok(c.query_row("SELECT origin_group FROM group_notebook_entry_origin WHERE local_id=?1", [id], |r| r.get(0)).optional()?)
}

pub(crate) fn identities(c: &mut Connection) -> Result<Value> {
    // Commit the provisional UUIDs first. If promotion is interrupted, a
    // retry uses those same UUIDs and includes any notebooks added since.
    {
        let tx = c.transaction()?;
        let versions = ids_of(&tx,
            "SELECT value FROM meta WHERE key IN ('group_notebook_identity_version','group_notebook_identity_stage_version')", &[])?;
        if versions.iter().any(|version| version != VERSION) {
            return Err(Error { code: "unsupported", message: "unsupported group notebook identity version".into() });
        }
        tx.execute(
            "INSERT INTO meta VALUES('group_notebook_identity_stage_version',?1) ON CONFLICT DO NOTHING", [VERSION],
        )?;
        let missing = ids_of(&tx,
            "SELECT id FROM notebooks n WHERE NOT EXISTS
                (SELECT 1 FROM group_notebook_identity i WHERE i.local_id=n.id)
             AND NOT EXISTS
                (SELECT 1 FROM group_notebook_identity_stage s WHERE s.local_id=n.id)", &[])?;
        let namespace = share_inventory::namespace(&tx)?;
        for id in missing {
            let sync_id = share_inventory::portable_uuid(&namespace, &id);
            tx.execute("INSERT INTO group_notebook_identity_stage VALUES(?1,?2)", params![id, sync_id])?;
        }
        tx.commit()?;
    }
    let tx = c.transaction()?;
    tx.execute(
        "INSERT OR IGNORE INTO group_notebook_identity(local_id,sync_id)
         SELECT s.local_id,s.sync_id FROM group_notebook_identity_stage s JOIN notebooks n ON n.id=s.local_id",
        [],
    )?;
    tx.execute("DELETE FROM group_notebook_identity_stage", [])?;
    tx.execute("DELETE FROM meta WHERE key='group_notebook_identity_stage_version'", [])?;
    tx.execute(
        "INSERT INTO meta VALUES('group_notebook_identity_version',?1) ON CONFLICT DO NOTHING", [VERSION],
    )?;
    let rows = {
        let mut stmt = tx.prepare(
            "SELECT i.local_id,i.sync_id,i.origin_group,i.display_name,i.stored_name,l.key IS NOT NULL
             FROM group_notebook_identity i LEFT JOIN meta l ON l.key=?1 || i.local_id ORDER BY i.local_id",
        )?;
        let rows = stmt.query_map([LINKED_NOTEBOOK_ORIGIN], |r| Ok(json!({
            "local_id": r.get::<_, String>(0)?,
            "sync_id": r.get::<_, String>(1)?,
            "origin_group": r.get::<_, Option<String>>(2)?,
            "display_name": r.get::<_, Option<String>>(3)?,
            "stored_name": r.get::<_, Option<String>>(4)?,
            "linked_origin": r.get::<_, bool>(5)?,
        })))?.collect::<rusqlite::Result<Vec<_>>>()?;
        rows
    };
    let applied = {
        let mut stmt = tx.prepare("SELECT kind,local_id,rev,receipt FROM group_notebook_applied ORDER BY kind,local_id")?;
        let rows = stmt.query_map([], |r| Ok((
            r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, i64>(2)?, r.get::<_, String>(3)?,
        )))?.collect::<rusqlite::Result<Vec<_>>>()?;
        rows.into_iter().map(|(kind,id,rev,receipt)| Ok(json!({
            "kind": kind, "local_id": id, "rev": rev, "receipt": serde_json::from_str::<Value>(&receipt)?,
        }))).collect::<Result<Vec<_>>>()?
    };
    tx.commit()?;
    Ok(json!({"version": 1, "identities": rows, "applied": applied}))
}

fn remember(tx: &Connection, kind: &str, id: &str, rev: &Value, receipt: &Value) -> Result<()> {
    if receipt.is_null() {
        return Ok(());
    }
    check_keys(receipt, &["group", "author", "at", "restored", "wire"])?;
    str_arg(receipt, "group")?;
    str_arg(receipt, "author")?;
    receipt["at"].as_u64().ok_or_else(|| Error::bad("invalid group change clock"))?;
    if receipt.get("restored").is_some_and(|value| value != &Value::Bool(true)) {
        return Err(Error::bad("invalid group restoration flag"));
    }
    tx.execute(
        "INSERT INTO group_notebook_applied VALUES(?1,?2,?3,?4)
         ON CONFLICT(kind,local_id) DO UPDATE SET rev=excluded.rev,receipt=excluded.receipt",
        params![kind, id, rev.as_i64(), receipt.to_string()],
    )?;
    Ok(())
}

fn revision(args: &Value) -> Result<Option<i64>> {
    match args.get("expected_rev") {
        Some(Value::Null) => Ok(None),
        Some(v) => v.as_i64().filter(|v| *v > 0).map(Some).ok_or_else(|| Error::bad("invalid expected revision")),
        None => Err(Error::bad("expected revision is required")),
    }
}

fn changed() -> Error {
    Error { code: "conflict", message: "notebook changed while applying group sync".into() }
}

pub(crate) fn save_notebook(c: &mut Connection, args: &Value) -> Result<Value> {
    check_keys(args, &["book", "sync_id", "origin_group", "display_name", "expected_rev", "receipt"])?;
    let mut book = args["book"].clone();
    let id = str_arg(&book, "id")?.to_owned();
    let sync_id = str_arg(args, "sync_id")?;
    if !uuid::Uuid::parse_str(sync_id).is_ok_and(|id| id.to_string() == sync_id) {
        return Err(Error::bad("invalid notebook sync UUID"));
    }
    let origin = opt_text(args, "origin_group", 128)?;
    let name = str_arg(args, "display_name")?;
    let def = book.get_mut("def").and_then(Value::as_object_mut)
        .ok_or_else(|| Error::bad("a group notebook needs a definition"))?;
    def.insert("name".into(), json!(name));
    let display = NotebookDef::parse(&book["def"])?.name;
    let tx = c.transaction()?;
    let old = load_notebook(&tx, &id)?;
    if old.as_ref().map(|n| n.rev) != revision(args)? {
        return Err(changed());
    }
    let remembered: Option<String> = tx.query_row(
        "SELECT sync_id FROM group_notebook_identity WHERE local_id=?1", [&id],
        |r| r.get(0),
    ).optional()?;
    if remembered.as_deref().is_some_and(|sync| sync != sync_id) {
        return Err(changed());
    }
    let occupied = all_notebooks(&tx)?.into_iter().filter(|n| n.id != id)
        .map(|n| n.def.name.to_lowercase()).collect::<std::collections::HashSet<_>>();
    let stored = if occupied.contains(&display.to_lowercase()) {
        group_display_name(&display, sync_id, &occupied)
    } else {
        display.clone()
    };
    book["def"]["name"] = json!(stored);
    save_notebook_definition(&tx, &book, true)?;
    tx.execute(
        "INSERT INTO group_notebook_identity(local_id,sync_id,origin_group,display_name,stored_name)
         VALUES(?1,?2,?3,?4,?5) ON CONFLICT(local_id) DO UPDATE SET
            display_name=excluded.display_name, stored_name=excluded.stored_name",
        params![id, sync_id, origin, display, stored],
    )?;
    let saved = notebook_json(&tx, &load_notebook(&tx, &id)?.expect("saved above"))?;
    remember(&tx, "notebook", &id, &saved["rev"], &args["receipt"])?;
    tx.commit()?;
    Ok(saved)
}

fn group_display_name(display: &str, sync_id: &str, occupied: &std::collections::HashSet<String>) -> String {
    // Use the portable UUID to keep the suffix stable across replays. A
    // user-created notebook may already have that spelling.
    for i in 1.. {
        let suffix = if i == 1 { format!(" ({})", &sync_id[..8]) } else { format!(" ({}-{i})", &sync_id[..8]) };
        let prefix = display.chars().take(crate::def::MAX_NAME - suffix.len()).collect::<String>();
        let candidate = format!("{}{suffix}", prefix.trim_end());
        if !occupied.contains(&candidate.to_lowercase()) {
            return candidate;
        }
    }
    unreachable!()
}

pub(crate) fn save_entry(c: &mut Connection, media: &Path, args: &Value) -> Result<Value> {
    check_keys(args, &["entry", "expected_rev", "origin_group", "receipt"])?;
    let mut entry = args["entry"].clone();
    let id = str_arg(&entry, "id")?.to_owned();
    let parent = str_arg(&entry, "notebook_id")?.to_owned();
    let tx = c.transaction()?;
    if tracks::is_book(&tx, &parent)? {
        return Err(changed());
    }
    let actual: Option<(String, i64)> = tx.query_row(
        "SELECT notebook_id,rev FROM entries WHERE id=?1", [&id], |r| Ok((r.get(0)?, r.get(1)?)),
    ).optional()?;
    if actual.as_ref().map(|(_, rev)| *rev) != revision(args)?
        || actual.as_ref().is_some_and(|(book, _)| *book != parent) {
        return Err(changed());
    }
    if saved_places_id(&tx)?.as_deref() == Some(parent.as_str()) {
        if !entry["place"].is_object() {
            return Err(Error::bad("a saved place needs its coordinates"));
        }
        let existing: Option<String> = tx.query_row(
            "SELECT place_key FROM entries WHERE id=?1", [&id], |r| r.get(0),
        ).optional()?.flatten();
        // A portable entry carries its place's coordinates, not a key in
        // another device's saved-place index.
        entry["place"]["key"] = json!(existing.unwrap_or_else(|| format!("group-{id}")));
    }
    // Entry save's ordinary API also handles legacy imports. A group write
    // must never take ownership of a photo/file that belongs to another entry.
    let definition = load_notebook(&tx, &parent)?.ok_or_else(changed)?.def;
    let ordinary = ["photos", "files"].into_iter()
        .flat_map(|key| entry[key].as_array().into_iter().flatten())
        .filter_map(|attachment| attachment["id"].as_str());
    let fields = definition.fields.iter().filter(|f| f.kind == "photo")
        .flat_map(|field| entry["values"][&field.fid].as_array().into_iter().flatten())
        .filter_map(Value::as_str);
    let mut unique = std::collections::HashSet::new();
    for attachment in ordinary.chain(fields) {
        if !unique.insert(attachment) || tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM attachments WHERE id=?1 AND entry_id<>?2)",
            params![attachment, &id], |r| r.get::<_, bool>(0),
        )? {
            return Err(changed());
        }
    }
    if actual.is_none() {
        let origin = str_arg(args, "origin_group")?;
        tx.execute(
            "INSERT INTO group_notebook_entry_origin VALUES(?1,?2) ON CONFLICT(local_id) DO NOTHING",
            params![&id, origin],
        )?;
    }
    let (saved, gone) = entry_save_in(&tx, &entry)?;
    remember(&tx, "entry", &id, &saved["rev"], &args["receipt"])?;
    tx.commit()?;
    delete_files(media, &gone);
    Ok(saved)
}

pub(crate) fn photo_owners(c: &Connection, args: &Value) -> Result<Value> {
    check_keys(args, &["notebook_id"])?;
    let notebook = str_arg(args, "notebook_id")?;
    let mut stmt = c.prepare(
        "SELECT a.id,a.entry_id FROM attachments a JOIN entries e ON e.id=a.entry_id
         WHERE a.kind='photo' AND e.notebook_id=?1 ORDER BY a.id",
    )?;
    let owners = stmt.query_map([notebook], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?
        .collect::<rusqlite::Result<std::collections::BTreeMap<_, _>>>()?;
    Ok(json!({"owners": owners}))
}
