//! Places notebooks and the user's map data as one store (`cs_notebook` beside `cs_place_*` and `cs_userlayer*`).
//!
//! - The saved places (cache_user's `places`, what `act` places.list and places.save and every place name resolve against)
//!   are the entries of one Places notebook, the saved-places notebook: an entry is a saved place, its place's `key` the saved
//!   place's key. Saving or deleting such an entry saves or deletes the saved place; a place saved or deleted through
//!   `cs_place_save` / `cs_place_delete` (the map's place card, the assistant's places.save) makes, updates or deletes its entry.
//!   When the two disagree otherwise (the first open after an update, or a crash between the two writes), the entry wins: it
//!   holds what the user wrote (notes, photos), and a saved place with no entry gets one.
//! - Every other Places notebook is a map layer of cache_user's mapdata, named after the notebook, kept in step after each
//!   change (`MapStore::sync_notebook_layers`). The tools see those places exactly as they see an imported layer's points.
//! - `import` reads a map layer file (KML, KMZ, GPX, GeoJSON, layer JSON) into a Places notebook: its points become entries,
//!   its lines and areas stay with the notebook's layer.

use crate::error::{Error, ErrorCode, Result};
use crate::ext::Ext;
use cache_user::mapdata::{self, Feature, Geom, NotebookLayer, NotebookLayerSnapshot, NotebookPoint};
use cache_user::PlaceSnapshot;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::HashMap;
use std::sync::{atomic::Ordering, Mutex};

/// The ops that change notebooks or entries (after them the map layers are brought in step).
const CHANGES: &[&str] = &[
    "notebook_save", "notebook_delete", "entry_save", "entry_delete", "import",
    "entry_delete_permanent", "notebook_delete_permanent", "recovery_restore", "group_sync_save_notebook",
];

// The map, background work and notebook sync can have separate core handles in
// one process. Serialize operations that coordinate notebook and user storage.
static PLACE_OPERATIONS: Mutex<()> = Mutex::new(());

#[derive(Serialize, Deserialize)]
enum ExternalPart {
    #[serde(rename = "place")]
    Place(PlaceSnapshot),
    #[serde(rename = "layer")]
    Layer(NotebookLayerSnapshot),
}

fn nb_err(e: cache_notebook::Error) -> Error {
    Error::new(ErrorCode::from_str_code(e.code), e.message)
}

fn user_err(e: cache_user::Error) -> Error {
    Error::new(ErrorCode::from_str_code(e.code), e.message)
}

fn parse(text: &str) -> Result<Value> {
    serde_json::from_str(text).map_err(|e| Error::internal(format!("notebook answer: {e}")))
}

/// Unix seconds as `YYYY-MM-DDTHH:MM:SSZ` (the "When" of entries the core makes itself).
fn iso_utc(secs: i64) -> String {
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400);
    // civil from days (proleptic Gregorian)
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    format!("{y:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}Z", rem / 3600, rem % 3600 / 60, rem % 60)
}

pub(crate) fn now_iso() -> String {
    iso_utc(std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0))
}

/// A saved place's name from an entry: its title, else its place's label, else "Place" (a saved place always has a name).
fn place_name(title: Option<&str>, label: Option<&str>) -> String {
    let pick = |s: Option<&str>| s.map(mapdata::collapse).filter(|s| !s.is_empty());
    let n = pick(title).or_else(|| pick(label)).unwrap_or_else(|| "Place".to_string());
    n.chars().take(200).collect()
}

/// The arguments of `entry_save` that rewrite `entry` (an entry as `entry` answers it) unchanged.
fn resave_args(entry: &Value) -> Value {
    let mut m = Map::new();
    for k in ["id", "notebook_id", "occurred_at", "title", "body", "values", "place", "photos", "files", "draft", "private", "props"] {
        if let Some(v) = entry.get(k) {
            m.insert(k.into(), v.clone());
        }
    }
    Value::Object(m)
}

impl Ext {
    fn nb(&self) -> Result<&cache_notebook::Notebook> {
        self.notebook
            .as_deref()
            .ok_or_else(|| Error::new(ErrorCode::NotConfigured, "Notebooks need \"notebook\": {\"db_path\", \"media_dir\"} in the cs_open config"))
    }

    fn nb_call(&self, op: &str, args: &Value) -> Result<Value> {
        parse(&self.nb()?.call(op, Some(&args.to_string())).map_err(nb_err)?)
    }

    /// `cs_notebook`: one op of Notebooks (cache_search.h lists them), with the saved places and the map layers kept in step.
    pub fn notebook(&self, op: &str, args_json: Option<&str>) -> Result<String> {
        let nb = self.nb()?;
        if op.starts_with("track_") {
            return nb.call(op, args_json).map_err(nb_err);
        }
        let _guard = PLACE_OPERATIONS.lock().unwrap_or_else(|e| e.into_inner());
        self.ready_places();
        self.migrate_repeaters_once();
        let out = match op {
            "entry_save" | "entry_delete" | "entry_delete_permanent" | "notebook_delete" | "place_delete"
            | "recovery_restore" | "import" | "repeaters_import" | "repeaters_add_back" => {
                let args: Value = match args_json.map(str::trim).filter(|a| !a.is_empty()) {
                    Some(a) => serde_json::from_str(a).map_err(|e| Error::bad_json(format!("args: {e}")))?,
                    None => json!({}),
                };
                if !args.is_object() {
                    return Err(Error::bad_json("args must be a JSON object"));
                }
                match op {
                    "entry_save" => self.entry_save(&args)?.to_string(),
                    "entry_delete" => self.entry_delete(&args)?.to_string(),
                    "entry_delete_permanent" => self.entry_delete_permanent(&args)?.to_string(),
                    "notebook_delete" => self.notebook_delete(&args)?.to_string(),
                    "place_delete" => self.delete_place(&args)?.to_string(),
                    "recovery_restore" => self.restore_batch(&args)?.to_string(),
                    "repeaters_import" | "repeaters_add_back" => self.repeaters_op(op, &args)?.to_string(),
                    _ => self.import(&args)?.to_string(),
                }
            }
            _ => nb.call(op, args_json).map_err(nb_err)?,
        };
        if op == "group_sync_save_entry" {
            if let Err(e) = self.sync_places() {
                self.places_synced.store(false, Ordering::SeqCst);
                eprintln!("cache_search: group notebook places will retry: {}", e.message);
            }
        } else if CHANGES.contains(&op) {
            if let Err(e) = self.sync_layers() {
                eprintln!("cache_search: notebook map layers not in step: {}", e.message);
            }
        }
        Ok(out)
    }

    pub(crate) fn recover_at_open(&self) -> Result<()> {
        if self.notebook.as_ref().is_some_and(|n| std::path::Path::new(&n.cfg().db_path).exists()) {
            let _guard = PLACE_OPERATIONS.lock().unwrap_or_else(|e| e.into_inner());
            self.replay_recovery()?;
        }
        Ok(())
    }

    pub(crate) fn with_places<T>(&self, f: impl FnOnce() -> Result<T>) -> Result<T> {
        let _guard = PLACE_OPERATIONS.lock().unwrap_or_else(|e| e.into_inner());
        if self.notebook.is_some() {
            self.ready_places();
        }
        f()
    }

    fn ready_places(&self) {
        if let Err(e) = self.replay_recovery() {
            eprintln!("cache_search: could not read pending recovery: {}", e.message);
        }
        if !self.places_synced.load(Ordering::SeqCst) {
            match self.sync_places() {
                Ok(()) => self.places_synced.store(true, Ordering::SeqCst),
                Err(e) => eprintln!("cache_search: saved places and notebooks not in step: {}", e.message),
            }
        }
    }

    fn saved_id(&self) -> Result<String> {
        self.nb()?.saved_places_id().map_err(nb_err)
    }

    /// `entry_save`, and for the saved-places notebook the saved place first (an entry that is not a draft must have a place).
    fn entry_save(&self, args: &Value) -> Result<Value> {
        let (Some(user), Some(nb_id)) = (self.user.as_ref(), args.get("notebook_id").and_then(Value::as_str)) else {
            return self.nb_call("entry_save", args);
        };
        if nb_id != self.saved_id()? || args.get("draft").and_then(Value::as_bool) == Some(true) {
            return self.nb_call("entry_save", args);
        }
        if let Some(id) = args["id"].as_str() {
            if self.nb()?.entry_reserved(id).map_err(nb_err)? {
                return Err(Error::new(ErrorCode::Conflict, "this entry ID is held for recovery"));
            }
        }
        let place = args.get("place").filter(|p| p.is_object()).ok_or_else(|| Error::bad_json("a saved place needs its place (lat and lon)"))?;
        let (Some(lat), Some(lon)) = (place.get("lat").and_then(Value::as_f64), place.get("lon").and_then(Value::as_f64)) else {
            return Err(Error::bad_json("place: lat and lon are required"));
        };
        let label = place.get("label").and_then(Value::as_str);
        // The key the entry had (a moved pin comes back without it), else the one it names when that saved place exists.
        let old = match args.get("id").and_then(Value::as_str) {
            Some(id) => self.nb_call("entry", &json!({"id": id})).ok(),
            None => None,
        };
        let requested_key = old.as_ref().and_then(|e| e["place"]["key"].as_str())
            .or_else(|| place.get("key").and_then(Value::as_str));
        if let Some(k) = requested_key {
            user.require_place_ready(k).map_err(user_err)?;
        }
        let known: Vec<String> = user.all().map_err(user_err)?.into_iter().map(|p| p.key).collect();
        let key = requested_key
            .filter(|k| known.iter().any(|x| x.as_str() == *k))
            .map(str::to_string);
        let mut save = json!({"name": place_name(args.get("title").and_then(Value::as_str), label), "lat": lat, "lon": lon});
        if let Some(k) = &key {
            save["key"] = json!(k);
        }
        if let Some(l) = label.filter(|l| !l.trim().is_empty()) {
            save["label"] = json!(l);
        }
        let saved = parse(&user.save(&save.to_string()).map_err(user_err)?)?;
        let new_key = saved["key"].as_str().unwrap_or_default().to_string();
        let mut a = args.clone();
        a["place"]["key"] = json!(new_key);
        match self.nb_call("entry_save", &a) {
            Ok(e) => Ok(e),
            Err(e) => {
                if key.is_none() {
                    let _ = user.delete(&new_key);
                }
                Err(e)
            }
        }
    }

    /// `entry_delete`; an entry of the saved-places notebook takes its saved place (and the live data kept for it) along.
    fn entry_delete(&self, args: &Value) -> Result<Value> {
        let id = args["id"].as_str().ok_or_else(|| Error::bad_json("id is missing"))?;
        let entry = match self.nb_call("entry", &json!({"id": id})) {
            Err(error) if error.code == ErrorCode::NotFound => return self.previous_delete("entry", id, error),
            result => result?,
        };
        if let Some(user) = &self.user {
            if entry["notebook_id"].as_str() == Some(self.saved_id()?.as_str()) && entry["draft"] != true {
                if let Some(key) = entry["place"]["key"].as_str() {
                    user.require_place_ready(key).map_err(user_err)?;
                    let place = match user.recovery_snapshot(key).map_err(user_err)? {
                        Some(place) => place,
                        None => PlaceSnapshot::from_entry(
                            key.to_string(), place_name(entry["title"].as_str(), entry["place"]["label"].as_str()),
                            entry["place"]["lat"].as_f64().ok_or_else(|| Error::bad_json("place latitude is missing"))?,
                            entry["place"]["lon"].as_f64().ok_or_else(|| Error::bad_json("place longitude is missing"))?,
                            entry["place"]["label"].as_str().map(str::to_string),
                        ),
                    };
                    return self.delete_with_external("entry_delete", args, ExternalPart::Place(place));
                }
            }
        }
        self.nb_call("entry_delete", args)
    }

    fn notebook_delete(&self, args: &Value) -> Result<Value> {
        if let (Some(map), Some(id)) = (&self.map_data, args["id"].as_str()) {
            if let Some(layer) = map.recovery_snapshot(id).map_err(user_err)? {
                return self.delete_with_external("notebook_delete", args, ExternalPart::Layer(layer));
            }
        }
        match self.nb_call("notebook_delete", args) {
            Err(error) if error.code == ErrorCode::NotFound => {
                let id = args["id"].as_str().ok_or_else(|| Error::bad_json("id is missing"))?;
                self.previous_delete("notebook", id, error)
            }
            result => result,
        }
    }

    pub(crate) fn delete_place(&self, args: &Value) -> Result<Value> {
        let key = args["id"].as_str().ok_or_else(|| Error::bad_json("id is missing"))?;
        let user = self.user.as_ref().ok_or_else(|| Error::new(ErrorCode::NotConfigured, "saved places need a user database"))?;
        user.require_place_ready(key).map_err(user_err)?;
        if self.notebook.is_none() {
            let out = parse(&user.delete(key).map_err(user_err)?)?;
            if let Some(live) = &self.live {
                live.forget_place(key);
            }
            return Ok(out);
        }
        let Some(place) = user.recovery_snapshot(key).map_err(user_err)? else {
            return self.previous_delete("place", key, Error::not_found(format!("no saved place with key {key:?}")));
        };
        let saved_id = self.saved_id()?;
        let books = self.nb()?.places_books().map_err(nb_err)?;
        let entry = books.iter().find(|b| b.id == saved_id)
            .and_then(|b| b.points.iter().find(|p| p.key.as_deref() == Some(key)));
        let mut batch_args = args.clone();
        let op = if let Some(entry) = entry {
            batch_args["id"] = json!(entry.entry_id);
            "entry_delete"
        } else {
            "place_delete"
        };
        let mut out = self.delete_with_external(op, &batch_args, ExternalPart::Place(place))?;
        out["deleted"] = json!(key);
        Ok(out)
    }

    fn previous_delete(&self, kind: &str, id: &str, missing: Error) -> Result<Value> {
        let old = self.nb()?.previous_delete(kind, id).map_err(nb_err)?.ok_or(missing)?;
        if self.nb()?.pending_recovery().map_err(nb_err)?.iter().any(|(id, _, _)| old["batch"]["id"] == *id) {
            return Err(Error::busy("this recovery operation is still pending"));
        }
        Ok(old)
    }

    fn delete_with_external(&self, op: &str, args: &Value, external: ExternalPart) -> Result<Value> {
        let payload = serde_json::to_value(&external)?;
        let out = self.nb()?.delete_with_external(op, args, &payload).map_err(nb_err)?;
        let id = out["batch"]["id"].as_str().ok_or_else(|| Error::internal("missing recovery ID"))?;
        self.complete_delete(id, &external)?;
        Ok(out)
    }

    fn complete_delete(&self, id: &str, external: &ExternalPart) -> Result<()> {
        self.apply_external(id, false, external)?;
        self.nb()?.recovery_deleted_external(id).map_err(nb_err)?;
        self.clear_receipt(id, false, external);
        Ok(())
    }

    fn restore_batch(&self, args: &Value) -> Result<Value> {
        if args.as_object().is_some_and(|m| m.len() != 1) {
            return Err(Error::bad_json("recovery_restore requires only id"));
        }
        let id = args["id"].as_str().ok_or_else(|| Error::bad_json("id is missing"))?;
        match self.nb()?.prepare_restore(id).map_err(nb_err)? {
            Some(payload) => self.complete_restore(id, &serde_json::from_value(payload)?),
            None => self.nb()?.finish_restore(id, || Ok(())).map_err(nb_err),
        }
    }

    fn complete_restore(&self, id: &str, external: &ExternalPart) -> Result<Value> {
        let result = self.nb()?.finish_restore(id, || {
            self.apply_external(id, true, external).map_err(|e| cache_notebook::Error { code: e.code.as_str(), message: e.message })
        }).map_err(nb_err);
        match &result {
            Ok(out) => {
                self.clear_receipt(id, true, external);
                // A legacy saved-place row can exist without a corresponding
                // entry. Reconcile only that row when restoring such a batch.
                if out["restored"]["entry_count"] == 0 {
                    if let ExternalPart::Place(place) = external {
                        let result = self.saved_id().and_then(|book| {
                            self.entry_for_place(&book, &place.key, &place.name, place.lat, place.lon, place.label.as_deref())
                        });
                        if let Err(e) = result {
                            self.places_synced.store(false, Ordering::SeqCst);
                            eprintln!("cache_search: restored place entry will retry: {}", e.message);
                        }
                    }
                }
                if matches!(external, ExternalPart::Place(_)) && out["restored"]["with_later_edit"] == true {
                    if let Err(error) = self.sync_places() {
                        self.places_synced.store(false, Ordering::SeqCst);
                        eprintln!("cache_search: restored place will sync again: {}", error.message);
                    }
                }
            }
            Err(e) if e.code == ErrorCode::Conflict => self.nb()?.cancel_restore(id).map_err(nb_err)?,
            Err(_) => {}
        }
        result
    }

    fn apply_external(&self, id: &str, restore: bool, external: &ExternalPart) -> Result<()> {
        match external {
            ExternalPart::Place(place) => {
                self.user.as_ref().ok_or_else(|| Error::internal("saved-place recovery needs user.sqlite"))?
                    .apply_recovery(id, restore, place).map_err(user_err)?;
                if !restore {
                    if let Some(live) = &self.live {
                        live.forget_place(&place.key);
                    }
                }
            }
            ExternalPart::Layer(layer) => self.map_data.as_ref().ok_or_else(|| Error::internal("map recovery needs user.sqlite"))?
                .apply_recovery(id, restore, layer).map_err(user_err)?,
        }
        Ok(())
    }

    fn clear_receipt(&self, id: &str, restore: bool, external: &ExternalPart) {
        let result = match external {
            ExternalPart::Place(_) => self.user.as_ref().map(|u| u.finish_recovery(id, restore)),
            ExternalPart::Layer(_) => self.map_data.as_ref().map(|m| m.finish_recovery(id, restore)),
        };
        if let Some(Err(e)) = result {
            eprintln!("cache_search: could not clear a recovery receipt: {}", e.message);
        }
    }

    fn replay_recovery(&self) -> Result<()> {
        for (id, op, payload) in self.nb()?.pending_recovery().map_err(nb_err)? {
            let result = (|| {
                let external = serde_json::from_str(&payload)?;
                match op.as_str() {
                    "delete" => self.complete_delete(&id, &external),
                    "restore" => self.complete_restore(&id, &external).map(|_| ()),
                    _ => Err(Error::internal("unknown pending recovery action")),
                }
            })();
            if let Err(e) = result {
                eprintln!("cache_search: recovery batch {id}: {}", e.message);
            } else {
                self.places_synced.store(false, Ordering::SeqCst);
            }
        }
        Ok(())
    }

    fn entry_delete_permanent(&self, args: &Value) -> Result<Value> {
        let before = args.get("id").and_then(Value::as_str).and_then(|id| self.nb_call("entry", &json!({"id": id})).ok());
        let out = self.nb_call("entry_delete_permanent", args)?;
        if let (Some(e), Some(user)) = (before, self.user.as_ref()) {
            if e["notebook_id"].as_str() == Some(self.saved_id()?.as_str()) {
                if let Some(k) = e["place"]["key"].as_str() {
                    if user.delete(k).is_ok() {
                        if let Some(l) = &self.live {
                            l.forget_place(k);
                        }
                    }
                }
            }
        }
        Ok(out)
    }

    /// Brings the saved places and the saved-places notebook in step (the entry wins; a saved place without an entry gets one),
    /// then the map layers.
    pub(crate) fn sync_places(&self) -> Result<()> {
        if let Some(user) = &self.user {
            let pending = user.pending_place_keys().map_err(user_err)?;
            let id = self.saved_id()?;
            let books = self.nb()?.places_books().map_err(nb_err)?;
            let saved: Vec<_> = books.into_iter().find(|b| b.id == id).map(|b| b.points).unwrap_or_default();
            let places = user.all().map_err(user_err)?;
            for p in &saved {
                if p.key.as_ref().is_some_and(|k| pending.contains(k)) {
                    continue;
                }
                let row = p.key.as_ref().and_then(|k| places.iter().find(|x| &x.key == k));
                let name = place_name(p.title.as_deref(), p.label.as_deref());
                let label = p.label.clone().filter(|l| !l.trim().is_empty());
                let same = row.is_some_and(|r| r.name == name && r.lat == p.lat && r.lon == p.lon && r.label == label);
                if same {
                    continue;
                }
                let mut save = json!({"name": name, "lat": p.lat, "lon": p.lon});
                if let Some(k) = &p.key {
                    save["key"] = json!(k);
                }
                if let Some(l) = &label {
                    save["label"] = json!(l);
                }
                let out = parse(&user.save(&save.to_string()).map_err(user_err)?)?;
                if p.key.as_deref() != out["key"].as_str() {
                    let mut e = resave_args(&self.nb_call("entry", &json!({"id": p.entry_id}))?);
                    e["place"]["key"] = out["key"].clone();
                    self.nb_call("entry_save", &e)?;
                }
            }
            for p in places.iter().filter(|p| !saved.iter().any(|e| e.key.as_deref() == Some(p.key.as_str()))) {
                self.entry_for_place(&id, &p.key, &p.name, p.lat, p.lon, p.label.as_deref())?;
            }
        }
        self.sync_layers()
    }

    /// Makes the entry of a saved place, or gives an existing one the place's name and position (its notes and photos stay).
    fn entry_for_place(&self, nb_id: &str, key: &str, name: &str, lat: f64, lon: f64, label: Option<&str>) -> Result<()> {
        let books = self.nb()?.places_books().map_err(nb_err)?;
        let existing = books.iter().find(|b| b.id == nb_id).and_then(|b| b.points.iter().find(|p| p.key.as_deref() == Some(key)));
        let mut place = json!({"lat": lat, "lon": lon, "key": key});
        if let Some(l) = label {
            place["label"] = json!(l);
        }
        let args = match existing {
            Some(p) => {
                let mut e = resave_args(&self.nb_call("entry", &json!({"id": p.entry_id}))?);
                e["title"] = json!(name);
                e["place"] = place;
                e
            }
            None => json!({"notebook_id": nb_id, "occurred_at": now_iso(), "title": name, "place": place}),
        };
        self.nb_call("entry_save", &args)?;
        Ok(())
    }

    /// After `cs_place_save`: the saved place's entry follows it.
    pub(crate) fn place_saved(&self, saved_json: &str) {
        if self.notebook.is_none() {
            return;
        }
        let r = (|| -> Result<()> {
            let p = parse(saved_json)?;
            let id = self.saved_id()?;
            let key = p["key"].as_str().unwrap_or_default();
            self.entry_for_place(&id, key, p["name"].as_str().unwrap_or("Place"), p["lat"].as_f64().unwrap_or(0.0), p["lon"].as_f64().unwrap_or(0.0), p["label"].as_str())
        })();
        if let Err(e) = r {
            eprintln!("cache_search: the saved place's notebook entry was not updated: {}", e.message);
        }
    }

    /// Every Places notebook but the saved places' as a map layer.
    fn sync_layers(&self) -> Result<()> {
        let (Some(map), Some(nb)) = (self.map_data.as_deref(), self.notebook.as_ref()) else { return Ok(()) };
        let books = nb.places_books().map_err(nb_err)?;
        let layers: Vec<NotebookLayer> = books
            .into_iter()
            .filter(|b| !b.saved)
            .map(|b| NotebookLayer {
                notebook_id: b.id,
                name: b.name,
                private: b.private,
                visible: b.map,
                points: b
                    .points
                    .into_iter()
                    .map(|p| NotebookPoint { name: p.title.unwrap_or_default(), notes: p.body.unwrap_or_default(), lat: p.lat, lon: p.lon })
                    .collect(),
            })
            .collect();
        let pending = nb.pending_layer_deletes().map_err(nb_err)?;
        map.sync_notebook_layers_with_pending(&layers, &pending).map_err(user_err)
    }

    /// `import`: `{"path", "notebook_id"?, "name"?, "now"?}`. Reads a map layer file into a Places notebook (`notebook_id`, else a
    /// new one named `name`, else the file's own name for the layer, else the file name; " 2", " 3" when taken): each point
    /// becomes an entry (its name the title, its notes the text; a point with the name of an entry already there updates that entry
/// instead, see below), lines and areas stay with the notebook's map layer.
    /// `now` is the entries' "When" (local ISO 8601 with offset; default now in UTC). Returns
    /// `{"notebook", "places" (added), "updated", "lines", "areas", "skipped", "layer" (the name of the map layer the lines and areas became when the notebook has none of its own, else null)}` (skipped: lines and areas that could not be kept).
    fn import(&self, args: &Value) -> Result<Value> {
        for k in args.as_object().into_iter().flat_map(|o| o.keys()) {
            if !["path", "notebook_id", "name", "now"].contains(&k.as_str()) {
                return Err(Error::bad_json(format!("{k}: not allowed")));
            }
        }
        let path = args.get("path").and_then(Value::as_str).ok_or_else(|| Error::bad_json("path is missing"))?;
        let file = std::path::Path::new(path).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| path.to_string());
        use std::io::Read;
        let input = std::fs::File::open(path).map_err(|e| Error::io(format!("{path}: {e}")))?;
        let meta = input.metadata().map_err(|e| Error::io(format!("{path}: {e}")))?;
        if meta.len() > mapdata::MAX_FILE_BYTES {
            return Err(Error::bad_json(format!("{file}: larger than {} MB", mapdata::MAX_FILE_BYTES >> 20)));
        }
        let mut bytes = Vec::new();
        input.take(mapdata::MAX_FILE_BYTES + 1).read_to_end(&mut bytes).map_err(|e| Error::io(format!("{path}: {e}")))?;
        if bytes.len() as u64 > mapdata::MAX_FILE_BYTES {
            return Err(Error::bad_json(format!("{file}: larger than {} MB", mapdata::MAX_FILE_BYTES >> 20)));
        }
        let kind = mapdata::file_kind(&file, &bytes)
            .filter(|k| *k != mapdata::FileKind::ChirpCsv)
            .ok_or_else(|| Error::bad_json(format!("{file}: places come from a .kml, .kmz, .gpx, .geojson or .json file")))?;
        let parsed_error = |e: cache_user::Error| Error::bad_json(format!("{file}: {}", e.message));
        let (parsed, tracks, empty_tracks) = if kind == mapdata::FileKind::Gpx {
            let gpx = mapdata::gpx::parse_tracks(&bytes).map_err(parsed_error)?;
            (gpx.layer, gpx.tracks, gpx.empty_tracks)
        } else {
            (mapdata::parse_layer(kind, &bytes).map_err(parsed_error)?, Vec::new(), 0)
        };
        let when = args.get("now").and_then(Value::as_str).map(str::to_string).unwrap_or_else(now_iso);
        let nb_id = match args.get("notebook_id").and_then(Value::as_str) {
            Some(id) => {
                let n = self.nb_call("notebook", &json!({"id": id}))?;
                if n["template"] != "places" {
                    return Err(Error::bad_json("places are imported into a Places notebook"));
                }
                if n["tracks_book"] == true {
                    if !parsed.features.is_empty() {
                        return Err(Error::bad_json("choose an ordinary Places notebook for waypoints or routes"));
                    }
                    String::new()
                } else {
                    id.to_string()
                }
            }
            // A file with no points makes no empty notebook: its lines and areas become a map layer of their own (below).
            None if !parsed.features.iter().any(|f| matches!(f.geom, Geom::Point(..))) => String::new(),
            None => {
                let stem = std::path::Path::new(&file).file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default();
                let given = args.get("name").and_then(Value::as_str).map(mapdata::collapse).filter(|n| !n.is_empty());
                let base: String = given.or(parsed.name.clone().map(|n| mapdata::collapse(&n)).filter(|n| !n.is_empty())).unwrap_or_else(|| mapdata::collapse(&stem)).chars().take(70).collect();
                let base = if base.is_empty() { "Imported places".to_string() } else { base };
                let all = self.nb_call("notebooks", &json!({}))?;
                let taken: Vec<String> = all["notebooks"].as_array().into_iter().flatten().filter_map(|n| n["def"]["name"].as_str()).map(str::to_lowercase).collect();
                let (mut name, mut i) = (base.clone(), 2);
                while taken.contains(&name.to_lowercase()) {
                    name = format!("{base} {i}");
                    i += 1;
                }
                let def = json!({"name": name, "due_every": null, "shape": {"sort": "distance"}, "fields": []});
                let n = self.nb_call("notebook_save", &json!({"template": "places", "def": def, "private": parsed.private.unwrap_or(false)}))?;
                n["id"].as_str().unwrap_or_default().to_string()
            }
        };
        // The one rule of every import: a point whose NAME is the name of an entry of the notebook (trimmed, case-folded, spaces
        // collapsed) updates it, any other point is added. Of several entries with the name the oldest is updated: never a second.
        // A name twice in the file is one place, the later one's. An update moves the pin to the file's position and fills the
        // entry's notes when it has none; its title, date, photos, files and what the person wrote stay.
        let mut by_name: HashMap<String, String> = HashMap::new();
        let mut existing = if nb_id.is_empty() { Vec::new() } else { self.entries_of(&nb_id)? };
        existing.retain(|e| e["draft"] != true);
        existing.sort_by_key(|e| e["created"].as_i64().unwrap_or(0));
        for e in &existing {
            if let (Some(id), Some(t)) = (e["id"].as_str(), e["title"].as_str()) {
                let k = name_of(t);
                if !k.is_empty() {
                    by_name.entry(k).or_insert_with(|| id.to_string());
                }
            }
        }
        let (layer_name, layer_private) = (parsed.name.as_deref().map(mapdata::collapse), parsed.private);
        let (mut places, mut updated) = (0, 0);
        let mut shapes: Vec<Feature> = Vec::new();
        for f in parsed.features {
            match f.geom {
                Geom::Point(lat, lon) => {
                    let title: String = mapdata::collapse(&f.name).chars().take(200).collect();
                    let notes: String = f.notes.chars().take(100_000).collect();
                    let key = name_of(&title);
                    let target = if key.is_empty() { None } else { by_name.get(&key).cloned() };
                    if let Some(id) = target {
                        let cur = self.nb_call("entry", &json!({"id": id}))?;
                        let mut e = Map::new();
                        for k in ["id", "notebook_id", "occurred_at", "title", "body", "photos", "files", "draft", "private", "props", "values"] {
                            if let Some(v) = cur.get(k) {
                                e.insert(k.into(), v.clone());
                            }
                        }
                        let moved = cur["place"]["lat"].as_f64() != Some(lat) || cur["place"]["lon"].as_f64() != Some(lon);
                        let mut place = cur.get("place").cloned().filter(|p| p.is_object()).unwrap_or_else(|| json!({}));
                        place["lat"] = json!(lat);
                        place["lon"] = json!(lon);
                        e.insert("place".into(), place);
                        let blank = cur["body"].as_str().map(|b| b.trim().is_empty()).unwrap_or(true);
                        let fill = blank && !notes.trim().is_empty();
                        if fill {
                            e.insert("body".into(), json!(notes));
                        }
                        if moved || fill {
                            self.entry_save(&Value::Object(e))?;
                        }
                        updated += 1;
                        continue;
                    }
                    let mut e = json!({"notebook_id": nb_id, "occurred_at": when, "place": {"lat": lat, "lon": lon}});
                    if !title.is_empty() {
                        e["title"] = json!(title);
                    }
                    if !notes.trim().is_empty() {
                        e["body"] = json!(notes);
                    }
                    let saved = self.entry_save(&e)?;
                    if let (false, Some(id)) = (key.is_empty(), saved["id"].as_str()) {
                        by_name.insert(key, id.to_string());
                    }
                    places += 1;
                }
                _ => shapes.push(f),
            }
        }
        self.sync_layers()?;
        let (lines, areas) = (
            shapes.iter().filter(|f| matches!(f.geom, Geom::Line(..))).count(),
            shapes.iter().filter(|f| matches!(f.geom, Geom::Area(..))).count(),
        );
        let mut layer_made: Option<String> = None;
        let kept = match self.map_data.as_deref() {
            Some(m) => match m.add_notebook_shapes(&nb_id, &shapes).map_err(user_err)? {
                // A notebook with no layer of its own (the saved places) keeps them as a map layer named after the file.
                0 if !shapes.is_empty() => {
                    let stem = std::path::Path::new(&file).file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default();
                    let name = layer_name.filter(|n| !n.is_empty()).unwrap_or_else(|| mapdata::collapse(&stem));
                    let name = if name.is_empty() { "Imported lines".to_string() } else { name };
                    layer_made = Some(name.clone());
                    m.add_shape_layer(&name, &file, layer_private.unwrap_or(false), &shapes).map_err(user_err)?
                }
                n => n,
            },
            None => 0,
        };
        let notebook = if nb_id.is_empty() { Value::Null } else { self.nb_call("notebook", &json!({"id": nb_id}))? };
        let track_count = tracks.len();
        let added = if tracks.is_empty() {
            json!({"track_ids": [], "tracks_notebook_id": null})
        } else {
            self.nb()?.import_tracks(tracks, &when).map_err(nb_err)?
        };
        Ok(json!({
            "notebook": notebook, "places": places, "updated": updated, "lines": lines, "areas": areas,
            "skipped": shapes.len() - kept, "layer": layer_made, "tracks": track_count, "empty_tracks": empty_tracks,
            "track_ids": added["track_ids"], "tracks_notebook_id": added["tracks_notebook_id"],
        }))
    }
}

/// A name as an import compares it: trimmed, spaces collapsed, case-insensitive.
fn name_of(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ").to_lowercase()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn utc_times() {
        assert_eq!(iso_utc(0), "1970-01-01T00:00:00Z");
        assert_eq!(iso_utc(1_793_318_400), "2026-10-30T00:00:00Z");
        assert_eq!(iso_utc(951_782_400 + 3661), "2000-02-29T01:01:01Z");
    }

    #[test]
    fn names_of_saved_places() {
        assert_eq!(place_name(Some("  Home  base "), None), "Home base");
        assert_eq!(place_name(None, Some("12 Main St")), "12 Main St");
        assert_eq!(place_name(Some(" "), None), "Place");
    }
}
