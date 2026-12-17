//! Saved places, stored in user.sqlite. Tools and live data resolve a place name against these first. The user's map layers
//! and imported repeater lists live in the same file (`mapdata`).

pub mod mapdata;

use cache_tool::{SavedPlace, SavedPlaces};
use rusqlite::{params, Connection, OpenFlags, OptionalExtension, TransactionBehavior};
use serde::{Deserialize, Serialize};
use std::{collections::HashSet, path::{Path, PathBuf}};

/// An error with one of the core's stable codes (`bad_json`, `not_found`, `io`).
#[derive(Debug, Clone)]
pub struct Error {
    pub code: &'static str,
    pub message: String,
}

pub type Result<T> = std::result::Result<T, Error>;

impl Error {
    fn bad(m: impl Into<String>) -> Error {
        Error { code: "bad_json", message: m.into() }
    }
}

impl From<rusqlite::Error> for Error {
    fn from(e: rusqlite::Error) -> Self {
        Error { code: "io", message: format!("sqlite: {e}") }
    }
}

/// A place key is used inside addresses (`live:<source>/<place-key>/<item-key>`), so it has no `/`.
pub fn valid_key(k: &str) -> bool {
    !k.is_empty() && k.len() <= 100 && k.chars().all(|c| c.is_ascii_alphanumeric() || "_-.:,+".contains(c))
}

pub fn check_coords(lat: f64, lon: f64) -> Result<()> {
    if !(lat.is_finite() && lon.is_finite() && (-90.0..=90.0).contains(&lat) && (-180.0..=180.0).contains(&lon)) {
        return Err(Error::bad(format!("lat/lon out of range: {lat}, {lon}")));
    }
    Ok(())
}

/// The saved places of one user.sqlite.
#[derive(Clone)]
pub struct UserStore {
    path: PathBuf,
    notebook_db: Option<PathBuf>,
    /// Opened read-only ([UserStore::read_only]): no table is made, nothing is written, and a missing file or table reads as no
    /// places.
    read_only: bool,
}

/// The exact saved-place row, including timestamps used for its ordering.
#[derive(Serialize, Deserialize)]
pub struct PlaceSnapshot {
    pub key: String,
    pub name: String,
    pub lat: f64,
    pub lon: f64,
    pub label: Option<String>,
    created_at: i64,
    updated_at: i64,
}

impl PlaceSnapshot {
    pub fn from_entry(key: String, name: String, lat: f64, lon: f64, label: Option<String>) -> Self {
        let time = now();
        Self { key, name, lat, lon, label, created_at: time, updated_at: time }
    }
}

/// Kept in the same transaction as the external write. Notebook recovery
/// removes the receipt after committing its side of that write.
pub(crate) fn begin_recovery(c: &Connection, batch: &str, action: &str) -> Result<bool> {
    c.execute_batch("CREATE TABLE IF NOT EXISTS notebook_recovery_applied(
        batch_id TEXT NOT NULL, action TEXT NOT NULL, PRIMARY KEY(batch_id,action));")?;
    Ok(c.execute("INSERT OR IGNORE INTO notebook_recovery_applied VALUES(?1,?2)", params![batch, action])? != 0)
}

pub(crate) fn forget_recovery(c: &Connection, batch: &str, action: &str) -> Result<()> {
    c.execute("DELETE FROM notebook_recovery_applied WHERE batch_id=?1 AND action=?2", params![batch, action])?;
    Ok(())
}

#[derive(Serialize)]
struct PlaceOut<'a> {
    key: &'a str,
    name: &'a str,
    lat: f64,
    lon: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    label: &'a Option<String>,
}

fn out_json(p: &SavedPlace) -> serde_json::Value {
    serde_json::to_value(PlaceOut { key: &p.key, name: &p.name, lat: p.lat, lon: p.lon, label: &p.label }).expect("place json")
}

fn slug(name: &str) -> String {
    let mut s = String::new();
    for ch in name.trim().chars() {
        if ch.is_ascii_alphanumeric() {
            s.push(ch.to_ascii_lowercase());
        } else if !s.ends_with('-') && !s.is_empty() {
            s.push('-');
        }
    }
    let s = s.trim_end_matches('-').to_string();
    if s.is_empty() { "place".into() } else { s.chars().take(60).collect() }
}

fn now() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

impl UserStore {
    pub fn new(db_path: impl AsRef<Path>) -> UserStore {
        UserStore { path: db_path.as_ref().to_path_buf(), notebook_db: None, read_only: false }
    }

    /// A store that only reads (a second handle that lists the places, such as the car's): its connections are opened
    /// read-only, so it never takes the file's write lock; save and delete answer `unsupported`.
    pub fn read_only(db_path: impl AsRef<Path>) -> UserStore {
        UserStore { path: db_path.as_ref().to_path_buf(), notebook_db: None, read_only: true }
    }

    pub fn set_notebook_db(&mut self, db_path: Option<&str>) {
        self.notebook_db = db_path.map(PathBuf::from);
    }

    /// Filter an in-flight delete or restore even when this reader cannot replay it (for example a car handle).
    pub fn pending_place_keys(&self) -> Result<HashSet<String>> {
        let Some(path) = self.notebook_db.as_ref().filter(|p| p.exists()) else { return Ok(HashSet::new()) };
        let c = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX)?;
        c.busy_timeout(std::time::Duration::from_secs(5))?;
        let ready: bool = c.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE name='recovery_batches' AND type='table')", [], |r| r.get(0))?;
        if !ready {
            return Ok(HashSet::new());
        }
        let mut st = c.prepare(
            "SELECT CASE WHEN json_valid(external) THEN json_extract(external,'$.place.key') END
             FROM recovery_batches WHERE pending IS NOT NULL AND kind='place'",
        )?;
        let rows = st.query_map([], |r| r.get::<_, Option<String>>(0))?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?.into_iter().flatten().collect())
    }

    pub fn require_place_ready(&self, key: &str) -> Result<()> {
        if self.pending_place_keys()?.contains(key) {
            return Err(Error { code: "busy", message: format!("recovery for saved place {key:?} is still pending") });
        }
        Ok(())
    }

    fn writable(&self) -> Result<()> {
        if self.read_only {
            return Err(Error { code: "unsupported", message: "this store of saved places only reads".into() });
        }
        Ok(())
    }

    fn db(&self) -> Result<Connection> {
        if self.read_only {
            let c = Connection::open_with_flags(&self.path, OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX)?;
            c.busy_timeout(std::time::Duration::from_secs(5))?;
            return Ok(c);
        }
        if let Some(dir) = self.path.parent() {
            if !dir.as_os_str().is_empty() {
                let _ = std::fs::create_dir_all(dir);
            }
        }
        let c = Connection::open(&self.path)?;
        c.busy_timeout(std::time::Duration::from_secs(5))?;
        c.execute_batch(
            "CREATE TABLE IF NOT EXISTS places(
                key TEXT PRIMARY KEY, name TEXT NOT NULL, lat REAL NOT NULL, lon REAL NOT NULL, label TEXT,
                created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);",
        )?;
        Ok(c)
    }

    pub fn all(&self) -> Result<Vec<SavedPlace>> {
        if self.read_only && !self.path.exists() {
            return Ok(Vec::new());
        }
        let pending = match self.pending_place_keys() {
            Ok(keys) => keys,
            Err(e) => {
                eprintln!("cache_user: could not read pending place operations: {}", e.message);
                HashSet::new()
            }
        };
        let c = self.db()?;
        if self.read_only {
            let has: bool = c.query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'places')", [], |r| r.get(0))?;
            if !has {
                return Ok(Vec::new());
            }
        }
        let mut st = c.prepare("SELECT key,name,lat,lon,label FROM places ORDER BY created_at, rowid")?;
        let rows = st.query_map([], |r| Ok(SavedPlace { key: r.get(0)?, name: r.get(1)?, lat: r.get(2)?, lon: r.get(3)?, label: r.get(4)? }))?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?.into_iter().filter(|p| !pending.contains(&p.key)).collect())
    }

    /// `cs_places_list`: `{"places":[{"key","name","lat","lon","label"?}]}`, oldest first.
    pub fn list_json(&self) -> Result<String> {
        let v: Vec<_> = self.all()?.iter().map(out_json).collect();
        Ok(serde_json::json!({"places": v}).to_string())
    }

    pub fn recovery_snapshot(&self, key: &str) -> Result<Option<PlaceSnapshot>> {
        Ok(self.db()?.query_row(
            "SELECT key,name,lat,lon,label,created_at,updated_at FROM places WHERE key=?1", [key],
            |r| Ok(PlaceSnapshot {
                key: r.get(0)?, name: r.get(1)?, lat: r.get(2)?, lon: r.get(3)?, label: r.get(4)?,
                created_at: r.get(5)?, updated_at: r.get(6)?,
            }),
        ).optional()?)
    }

    pub fn apply_recovery(&self, batch: &str, restore: bool, p: &PlaceSnapshot) -> Result<()> {
        self.writable()?;
        let mut c = self.db()?;
        let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let action = if restore { "restore_place" } else { "delete_place" };
        if begin_recovery(&tx, batch, action)? {
            if restore {
                let inserted = tx.execute(
                    "INSERT INTO places(key,name,lat,lon,label,created_at,updated_at) VALUES(?1,?2,?3,?4,?5,?6,?7)
                     ON CONFLICT(key) DO NOTHING",
                    params![p.key, p.name, p.lat, p.lon, p.label, p.created_at, p.updated_at],
                )?;
                if inserted == 0 {
                    return Err(Error { code: "conflict", message: format!("the saved-place key {:?} is already in use", p.key) });
                }
            } else {
                tx.execute("DELETE FROM places WHERE key=?1", [&p.key])?;
            }
        }
        tx.commit()?;
        Ok(())
    }

    pub fn finish_recovery(&self, batch: &str, restore: bool) -> Result<()> {
        forget_recovery(&self.db()?, batch, if restore { "restore_place" } else { "delete_place" })
    }

    /// `cs_place_save`: `{key?, name, lat, lon, label?}`. Inserts, or updates when the key exists. Without a key one is
    /// made from the name (`home`, `home-2`, ...). Returns the saved place.
    pub fn save(&self, json: &str) -> Result<String> {
        #[derive(Deserialize)]
        #[serde(deny_unknown_fields)]
        struct In {
            #[serde(default)]
            key: Option<String>,
            name: String,
            lat: f64,
            lon: f64,
            #[serde(default)]
            label: Option<String>,
        }
        self.writable()?;
        let p: In = serde_json::from_str(json).map_err(|e| Error::bad(format!("place_json: {e}")))?;
        check_coords(p.lat, p.lon)?;
        let name = p.name.split_whitespace().collect::<Vec<_>>().join(" ");
        if name.is_empty() || name.chars().count() > 200 {
            return Err(Error::bad("name must be 1 to 200 characters"));
        }
        let label = p.label.map(|l| l.split_whitespace().collect::<Vec<_>>().join(" ")).filter(|l| !l.is_empty());
        let c = self.db()?;
        let pending = self.pending_place_keys()?;
        let key = match p.key {
            Some(k) => {
                if !valid_key(&k) {
                    return Err(Error::bad(format!("invalid key {k:?}: letters, digits and _ - . : , + only")));
                }
                if pending.contains(&k) {
                    return Err(Error { code: "busy", message: format!("recovery for saved place {k:?} is still pending") });
                }
                k
            }
            None => {
                let base = slug(&name);
                let (mut k, mut n) = (base.clone(), 2);
                while pending.contains(&k) || c.query_row("SELECT 1 FROM places WHERE key=?1", [&k], |_| Ok(())).optional()?.is_some() {
                    k = format!("{base}-{n}");
                    n += 1;
                }
                k
            }
        };
        c.execute(
            "INSERT INTO places(key,name,lat,lon,label,created_at,updated_at) VALUES(?1,?2,?3,?4,?5,?6,?6)
             ON CONFLICT(key) DO UPDATE SET name=?2, lat=?3, lon=?4, label=?5, updated_at=?6",
            params![key, name, p.lat, p.lon, label, now()],
        )?;
        Ok(out_json(&SavedPlace { key, name, lat: p.lat, lon: p.lon, label }).to_string())
    }

    /// `cs_place_delete`: `{"deleted":"<key>"}`, or `not_found`.
    pub fn delete(&self, key: &str) -> Result<String> {
        self.writable()?;
        let n = self.db()?.execute("DELETE FROM places WHERE key=?1", [key])?;
        if n == 0 {
            return Err(Error { code: "not_found", message: format!("no saved place with key {key:?}") });
        }
        Ok(serde_json::json!({"deleted": key}).to_string())
    }
}

impl SavedPlaces for UserStore {
    /// By key first, then by name (case-insensitive, whitespace trimmed).
    fn resolve(&self, name: &str) -> Option<SavedPlace> {
        let t = name.trim();
        let all = self.all().ok()?;
        if let Some(p) = all.iter().find(|p| p.key == t) {
            return Some(p.clone());
        }
        let lower = t.to_lowercase();
        all.into_iter().find(|p| p.name.to_lowercase() == lower)
    }

    fn list(&self) -> Vec<SavedPlace> {
        self.all().unwrap_or_default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn store(name: &str) -> (UserStore, PathBuf) {
        let p = std::env::temp_dir().join(format!("cache-user-test-{}-{}.sqlite", std::process::id(), name));
        let _ = std::fs::remove_file(&p);
        (UserStore::new(&p), p)
    }

    #[test]
    fn slugs_and_keys() {
        assert_eq!(slug("Home"), "home");
        assert_eq!(slug("  Mom & Dad's  cabin "), "mom-dad-s-cabin");
        assert_eq!(slug("!!!"), "place");
        assert!(valid_key("at:42.54,-113.79"));
        assert!(!valid_key("a/b"));
        assert!(!valid_key(""));
    }

    #[test]
    fn save_list_resolve_delete() {
        let (s, p) = store("crud");
        assert_eq!(s.list_json().unwrap(), r#"{"places":[]}"#);
        let a: serde_json::Value = serde_json::from_str(&s.save(r#"{"name":"Home","lat":42.536,"lon":-113.792}"#).unwrap()).unwrap();
        assert_eq!(a["key"], "home");
        let b: serde_json::Value = serde_json::from_str(&s.save(r#"{"name":"Home","lat":1,"lon":2,"label":"cabin"}"#).unwrap()).unwrap();
        assert_eq!(b["key"], "home-2");
        assert_eq!(b["label"], "cabin");
        // update by key
        s.save(r#"{"key":"home","name":"Home base","lat":43,"lon":-114}"#).unwrap();
        let l = s.all().unwrap();
        assert_eq!(l.len(), 2);
        assert_eq!((l[0].name.as_str(), l[0].lat), ("Home base", 43.0));
        assert_eq!(s.resolve("home").unwrap().key, "home");
        assert_eq!(s.resolve("  HOME BASE ").unwrap().key, "home");
        assert!(s.resolve("nowhere").is_none());
        assert_eq!(s.list().len(), 2);
        assert_eq!(s.delete("home").unwrap(), r#"{"deleted":"home"}"#);
        assert_eq!(s.delete("home").unwrap_err().code, "not_found");
        // order of fields in the output
        assert_eq!(b.as_object().unwrap().keys().collect::<Vec<_>>(), ["key", "name", "lat", "lon", "label"]);
        let _ = std::fs::remove_file(p);
    }

    #[test]
    fn read_only_lists_and_never_writes() {
        let (rw, p) = store("ro");
        let ro = UserStore::read_only(&p);
        // no file yet: no places, and the file is not made
        assert_eq!(ro.list_json().unwrap(), r#"{"places":[]}"#);
        assert!(!p.exists());
        // a file without the table: no places
        Connection::open(&p).unwrap().execute_batch("CREATE TABLE other(x);").unwrap();
        assert!(ro.all().unwrap().is_empty());
        // what the writing store saved, the reading one lists
        rw.save(r#"{"name":"Home","lat":42.5,"lon":-113.7}"#).unwrap();
        assert_eq!(ro.all().unwrap().iter().map(|p| p.key.as_str()).collect::<Vec<_>>(), ["home"]);
        assert_eq!(ro.resolve("home").unwrap().name, "Home");
        // it cannot write
        assert_eq!(ro.save(r#"{"name":"Cabin","lat":1,"lon":2}"#).unwrap_err().code, "unsupported");
        assert_eq!(ro.delete("home").unwrap_err().code, "unsupported");
        assert_eq!(rw.all().unwrap().len(), 1);
        // its connection is read-only at the SQLite level as well
        assert!(ro.db().unwrap().execute("DELETE FROM places", []).is_err());
        assert_eq!(rw.all().unwrap().len(), 1);
        let _ = std::fs::remove_file(p);
    }

    #[test]
    fn bad_input() {
        let (s, p) = store("bad");
        for bad in [r#"{"name":"","lat":1,"lon":2}"#, r#"{"name":"x","lat":91,"lon":2}"#, r#"{"name":"x","lat":1}"#, r#"{"name":"x","lat":1,"lon":2,"key":"a/b"}"#, r#"{"name":"x","lat":1,"lon":2,"zzz":1}"#, "{"] {
            assert_eq!(s.save(bad).unwrap_err().code, "bad_json", "{bad}");
        }
        let _ = std::fs::remove_file(p);
    }
}
