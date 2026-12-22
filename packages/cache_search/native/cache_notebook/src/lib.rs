//! Notebooks (docs: specs/notebook.md, and the project decision of 2026-10-30 that made them plural): the user keeps several
//! notebooks in one notebook.sqlite, each made of one kind of entry. An entry can have a title, text, a date, a place, photos,
//! attached files and fields. A notebook's template (`journal`, `log`, `notes`, `places`) only sets its starting shape and how
//! the app lists it; its definition is data (a name, fields of six types, how often it is due), and its entries hold values by
//! the field's stable id (`fid`), so a label can be renamed without touching them. A Journal notebook is made the first time
//! the database is opened. Photos and attached files are files the app writes under `media_dir` (`photos/`, `thumbs/`,
//! `files/`); recoverable deletions keep their references until restore or purge.
//!
//! Private (project decision, 2026-10-29) is a stored flag: it decides what sharing, sync and export leave out by default.
//! Nothing here encrypts or hides it; private rows are searched like the rest.
//!
//! Every call is `call(op, args_json)` and answers JSON; the ops are listed in `cache_search.h` under `cs_notebook`.

mod def;
mod store;
pub use store::share_inventory::{group_places_uuid, share_inventory, ShareEntry, ShareNotebook};
mod time;

pub use def::{validate_due_every, NotebookDef};
pub use store::{MapEntry, PlacePoint, PlacesBook};
use serde::Deserialize;
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

/// An error with one of the core's stable codes (`bad_json`, `not_found`, `io`).
#[derive(Debug, Clone)]
pub struct Error {
    pub code: &'static str,
    pub message: String,
}

pub type Result<T> = std::result::Result<T, Error>;

impl Error {
    pub(crate) fn bad(m: impl Into<String>) -> Error {
        Error { code: "bad_json", message: m.into() }
    }
    pub(crate) fn not_found(m: impl Into<String>) -> Error {
        Error { code: "not_found", message: m.into() }
    }

    pub(crate) fn conflict(m: impl Into<String>) -> Error {
        Error { code: "conflict", message: m.into() }
    }
}

impl From<rusqlite::Error> for Error {
    fn from(e: rusqlite::Error) -> Self {
        if e.sqlite_error_code() == Some(rusqlite::ErrorCode::DiskFull) {
            return Error { code: "no_space", message: "Not enough free space to save the notebook change".into() };
        }
        Error { code: "io", message: format!("sqlite: {e}") }
    }
}

impl From<serde_json::Error> for Error {
    fn from(e: serde_json::Error) -> Self {
        Error::bad(e.to_string())
    }
}

/// The `notebook` section of the `cs_open` config.
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NotebookCfg {
    /// `.../notebook/notebook.sqlite`
    pub db_path: String,
    /// `.../notebook`: photos in `photos/<id>.jpg`, thumbnails in `thumbs/<id>.jpg`, attached files in `files/<id>`.
    pub media_dir: String,
}

/// One notebook.sqlite. The database is opened on the first call, so a damaged or unreadable file is an error of that call
/// (the app shows "Notebook could not open" with Try again) and not of `cs_open`.
pub struct Notebook {
    cfg: NotebookCfg,
    conn: Mutex<Option<rusqlite::Connection>>,
}

impl Notebook {
    pub fn new(cfg: NotebookCfg) -> Notebook {
        Notebook { cfg, conn: Mutex::new(None) }
    }

    pub fn cfg(&self) -> &NotebookCfg {
        &self.cfg
    }

    fn media_dir(&self) -> PathBuf {
        PathBuf::from(&self.cfg.media_dir)
    }

    /// Runs `f` on the open database (opening it the first time).
    fn with_conn<T>(&self, f: impl FnOnce(&mut rusqlite::Connection) -> Result<T>) -> Result<T> {
        let mut guard = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        if guard.is_none() {
            let mut c = store::open(Path::new(&self.cfg.db_path))?;
            store::recovery::unlink(&mut c, &self.media_dir())?;
            *guard = Some(c);
        }
        f(guard.as_mut().expect("opened above"))
    }

    /// The notebooks made from the Places template, oldest first, each with its entries that have a place (oldest first):
    /// what the core keeps in step with the saved places (the saved-places notebook) and the map layers (the others).
    pub fn places_books(&self) -> Result<Vec<PlacesBook>> {
        self.with_conn(|c| store::places_books(c))
    }

    /// The FTS matches that can be picked on Maps, with a lightweight position projection.
    pub fn map_search(&self, query: &str) -> Result<Vec<MapEntry>> {
        self.with_conn(|c| store::map_search(c, query))
    }

    /// Saves all validated GPX tracks in one transaction, independently of waypoints and map layers.
    pub fn import_tracks(&self, tracks: Vec<cache_user::mapdata::gpx::GpxTrack>, when: &str) -> Result<Value> {
        self.with_conn(|c| store::tracks::exchange::import(c, tracks, when))
    }

    /// The saved-places notebook's id, made the first time (see the `saved_places` op).
    pub fn saved_places_id(&self) -> Result<String> {
        self.with_conn(|c| {
            let n = store::saved_places(c, &serde_json::json!({}))?;
            Ok(n["id"].as_str().unwrap_or_default().to_string())
        })
    }

    /// Test support, not used by the app: runs SQL on the notebook database (a trigger that fails an insert, a tamper), to
    /// simulate what a crash or damage leaves behind.
    #[doc(hidden)]
    pub fn raw_sql(&self, sql: &str) -> Result<()> {
        self.with_conn(|c| Ok(c.execute_batch(sql)?))
    }

    /// The notebooks of one template (see `store::books_by_template`), for tools that read them.
    pub fn books_by_template(&self, template: &str) -> Result<Vec<serde_json::Value>> {
        self.with_conn(|c| store::books_by_template(c, template))
    }

    /// Stages a deletion with data owned by the caller's second store.
    pub fn delete_with_external(&self, op: &str, args: &Value, external: &Value) -> Result<Value> {
        self.with_conn(|c| store::recovery::delete(c, &self.media_dir(), op, args, external))
    }

    pub fn pending_recovery(&self) -> Result<Vec<(String, String, String)>> {
        self.with_conn(|c| store::recovery::pending(c))
    }

    pub fn pending_layer_deletes(&self) -> Result<Vec<String>> {
        self.with_conn(|c| store::recovery::pending_layer_deletes(c))
    }

    pub fn previous_delete(&self, kind: &str, object_id: &str) -> Result<Option<Value>> {
        self.with_conn(|c| store::recovery::previous_delete(c, kind, object_id))
    }

    /// Check before a caller changes the saved-place row for an entry save.
    pub fn entry_reserved(&self, id: &str) -> Result<bool> {
        self.with_conn(|c| store::recovery::reserved(c, "entries", id))
    }

    pub fn recovery_deleted_external(&self, id: &str) -> Result<()> {
        self.with_conn(|c| store::recovery::deleted_external(c, id))
    }

    pub fn prepare_restore(&self, id: &str) -> Result<Option<Value>> {
        self.with_conn(|c| store::recovery::prepare_restore(c, &self.media_dir(), id))
    }

    pub fn cancel_restore(&self, id: &str) -> Result<()> {
        self.with_conn(|c| store::recovery::cancel_restore(c, id))
    }

    pub fn finish_restore(&self, id: &str, external: impl FnOnce() -> Result<()>) -> Result<Value> {
        self.with_conn(|c| store::recovery::restore(c, &self.media_dir(), id, external))
    }

    /// Runs `op` with `args_json` (an object; empty or absent = `{}`).
    pub fn call(&self, op: &str, args_json: Option<&str>) -> Result<String> {
        let args: serde_json::Value = match args_json.map(str::trim).filter(|a| !a.is_empty()) {
            Some(a) => serde_json::from_str(a)?,
            None => serde_json::json!({}),
        };
        if !args.is_object() {
            return Err(Error::bad("args must be a JSON object"));
        }
        let media = self.media_dir();
        let out = self.with_conn(|c| Ok(match op {
            "notebooks" => store::notebooks(c, &args)?,
            "notebook" => store::notebook_get(c, &args)?,
            "notebook_save" => store::notebook_save(c, &args)?,
            "notebook_delete" | "entry_delete" => store::recovery::delete(c, &media, op, &args, &Value::Null)?,
            "notebook_delete_permanent" => store::notebook_delete(c, &media, &args)?,
            "entries" => store::entries(c, &args)?,
            "entry" => store::entry_get(c, &args)?,
            "entry_save" => store::entry_save(c, &media, &args)?,
            "entry_delete_permanent" => store::entry_delete(c, &media, &args)?,
            "recovery_list" => store::recovery::list(c)?,
            "recovery_place_keys" => store::recovery::place_keys(c)?,
            "recovery_sync_ids" => store::recovery::sync_ids(c)?,
            "recovery_sync_entry" => store::recovery::sync_entry(c, &args)?,
            "recovery_ack_shared_photo" => store::recovery::ack_shared_photo(c, &args)?,
            "recovery_restore" => {
                let id = args["id"].as_str().ok_or_else(|| Error::bad("id is missing"))?;
                store::recovery::restore(c, &media, id, || Ok(()))?
            }
            "recovery_purge" | "recovery_purge_all" | "recovery_purge_expired" => store::recovery::purge(c, &media, op, &args)?,
            "recovery_effects" => store::recovery::effects(c)?,
            "recovery_ack_effect" => store::recovery::ack_effect(c, &args)?,
            "recovery_capture_effect" => store::recovery::capture_effect(c, &args)?,
            "search" => store::search(c, &args)?,
            "map_search" => store::map_search_op(c, &args)?,
            "pins" => store::pins(c, &args)?,
            op if op.starts_with("track_") => store::tracks::call(c, op, &args)?,
            "saved_places" => store::saved_places(c, &args)?,
            "group_sync_identities" => store::group_sync::identities(c)?,
            "group_sync_save_notebook" => store::group_sync::save_notebook(c, &args)?,
            "group_sync_save_entry" => store::group_sync::save_entry(c, &media, &args)?,
            "group_sync_photo_owners" => store::group_sync::photo_owners(c, &args)?,
            "source_merge" => store::source_merge(c, &args)?,
            "source_add_back" => store::source_add_back(c, &args)?,
            "source_rows" => store::source_rows(c, &args)?,
            "source_migrated" => store::source_migrated(c, &args)?,
            "source_rekey_by_title" => store::source_rekey_by_title(c, &args)?,
            _ => return Err(Error { code: "unsupported", message: format!("unknown notebook op {op:?}") }),
        }))?;
        Ok(out.to_string())
    }
}

#[cfg(test)]
mod tests;
