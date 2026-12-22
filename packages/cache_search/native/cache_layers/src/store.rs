//! The merged local tile store of one layer: every tile downloaded for offline use, once, in one SQLite file
//! (`<dir>/store/<layer>.sqlite`), plus the table of downloaded areas.
//!
//! Areas overlap (a city inside a county inside a state), so tiles are not kept per area: a tile is stored once, and
//! an area is a record of what was asked for (shape, zoom range, layer version). Which tiles an area needs is
//! computed from its shape, so deleting an area removes only the tiles no remaining area covers.

use crate::error::{Error, Result};
use rusqlite::{params, Connection, OptionalExtension};
use serde_json::Value;
use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;

pub struct Store {
    conn: Mutex<Connection>,
    // SQLite data_version changes for commits from other connections (such as download jobs).
    // total_changes covers writes through this connection.
    bytes: Mutex<Option<((i64, u64), u64)>>,
    /// Queries asked of the tile tables (see [`Store::queries`]).
    queries: AtomicU64,
}

/// What the store holds in one box of tiles at one zoom: (x, y) -> (size in bytes, stored at the version asked about).
pub type Held = HashMap<(u32, u32), (u64, bool)>;

/// What the store holds for one tile.
#[derive(Debug, Clone, PartialEq)]
pub enum Stored {
    /// The tile, as the source sent it.
    Tile(Vec<u8>),
    /// Downloaded, and the source has no tile here.
    Empty,
}

fn lock<T>(m: &Mutex<T>) -> Result<std::sync::MutexGuard<'_, T>> {
    m.lock().map_err(|_| Error::internal("poisoned"))
}

impl Store {
    pub fn open(path: &Path, create: bool) -> Result<Store> {
        if !create && !path.is_file() {
            return Err(Error::not_found("no store"));
        }
        if let Some(p) = path.parent() {
            std::fs::create_dir_all(p)?;
        }
        let fresh = !path.is_file();
        let c = Connection::open(path)?;
        if fresh {
            // must be set before the first table: lets deletes give disk space back (incremental_vacuum)
            let _ = c.pragma_update(None, "auto_vacuum", "INCREMENTAL");
        }
        let _ = c.pragma_update(None, "journal_mode", "WAL");
        let _ = c.pragma_update(None, "synchronous", "NORMAL");
        c.busy_timeout(std::time::Duration::from_secs(30))?;
        c.execute_batch(
            "CREATE TABLE IF NOT EXISTS tiles(z INTEGER NOT NULL, x INTEGER NOT NULL, y INTEGER NOT NULL,
               data BLOB NOT NULL, ver TEXT NOT NULL, PRIMARY KEY(z,x,y)) WITHOUT ROWID;
             CREATE TABLE IF NOT EXISTS staging(z INTEGER NOT NULL, x INTEGER NOT NULL, y INTEGER NOT NULL,
               data BLOB NOT NULL, ver TEXT NOT NULL, PRIMARY KEY(z,x,y)) WITHOUT ROWID;
             CREATE TABLE IF NOT EXISTS areas(id TEXT PRIMARY KEY, state TEXT NOT NULL, meta TEXT NOT NULL);",
        )?;
        Ok(Store { conn: Mutex::new(c), bytes: Mutex::new(None), queries: AtomicU64::new(0) })
    }

    /// A peer device's shared copy of its store (`store-share/<layer>/<device>.sqlite`), opened read-only: nothing here ever
    /// writes it, and it is never merged into this device's own store. `Err` when it is not a store (a file still arriving,
    /// something else with the name).
    pub fn open_peer(path: &Path) -> Result<Store> {
        let c = Connection::open_with_flags(path, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX)?;
        c.busy_timeout(std::time::Duration::from_secs(5))?;
        // the two tables a reader needs, else it is not one of ours
        c.query_row("SELECT COUNT(*) FROM tiles", [], |r| r.get::<_, i64>(0))?;
        c.query_row("SELECT COUNT(*) FROM areas", [], |r| r.get::<_, i64>(0))?;
        Ok(Store { conn: Mutex::new(c), bytes: Mutex::new(None), queries: AtomicU64::new(0) })
    }

    /// The tile's bytes; `None` if not stored or stored as "the source has no tile here" ([`Store::find`] tells the two apart).
    pub fn get(&self, z: u8, x: u32, y: u32) -> Result<Option<Vec<u8>>> {
        Ok(match self.find(z, x, y)? {
            Some(Stored::Tile(d)) => Some(d),
            Some(Stored::Empty) | None => None,
        })
    }

    /// What is stored for the tile: its bytes, "the source has no tile here" (a download asked, and the answer is kept so
    /// the tile is not asked for again), or `None` when no download fetched it.
    pub fn find(&self, z: u8, x: u32, y: u32) -> Result<Option<Stored>> {
        let c = lock(&self.conn)?;
        self.queries.fetch_add(1, Ordering::Relaxed);
        let d: Option<Vec<u8>> = c.query_row("SELECT data FROM tiles WHERE z=?1 AND x=?2 AND y=?3", params![z, x, y], |r| r.get(0)).optional()?;
        Ok(d.map(|d| if d.is_empty() { Stored::Empty } else { Stored::Tile(d) }))
    }

    /// (size in bytes, version) of a stored tile (size 0 = known to be empty at the source).
    pub fn info(&self, z: u8, x: u32, y: u32) -> Result<Option<(u64, String)>> {
        let c = lock(&self.conn)?;
        self.queries.fetch_add(1, Ordering::Relaxed);
        Ok(c.query_row("SELECT length(data), ver FROM tiles WHERE z=?1 AND x=?2 AND y=?3", params![z, x, y], |r| Ok((r.get::<_, i64>(0)? as u64, r.get(1)?))).optional()?)
    }

    /// Every tile stored at zoom `z` with x in `x0..=x1` and y in `y0..=y1`, in one range query: its size, and whether it is
    /// at version `ver`. From the staging table of an update with [`Table::Staging`]. A download plans with one of these per
    /// zoom where it asked about every tile on its own (about two million queries for a state).
    pub fn held(&self, table: Table, z: u8, (x0, x1): (u32, u32), (y0, y1): (u32, u32), ver: &str) -> Result<Held> {
        let c = lock(&self.conn)?;
        self.queries.fetch_add(1, Ordering::Relaxed);
        let mut st = c.prepare_cached(&format!("SELECT x, y, length(data), ver=?6 FROM {} WHERE z=?1 AND x BETWEEN ?2 AND ?3 AND y BETWEEN ?4 AND ?5", table.name()))?;
        let rows = st.query_map(params![z, x0, x1, y0, y1, ver], |r| Ok(((r.get::<_, u32>(0)?, r.get::<_, u32>(1)?), (r.get::<_, i64>(2)? as u64, r.get::<_, bool>(3)?))))?;
        let mut out = HashMap::new();
        for r in rows {
            let (k, v) = r?;
            out.insert(k, v);
        }
        Ok(out)
    }

    /// How many queries the tile tables were asked since the store was opened (lookups of one tile and range queries).
    pub fn queries(&self) -> u64 {
        self.queries.load(Ordering::Relaxed)
    }

    pub fn put_batch(&self, table: Table, tiles: &[(u8, u32, u32, Vec<u8>)], ver: &str) -> Result<()> {
        let mut c = lock(&self.conn)?;
        let tx = c.transaction()?;
        {
            let mut st = tx.prepare(&format!("INSERT OR REPLACE INTO {}(z,x,y,data,ver) VALUES(?1,?2,?3,?4,?5)", table.name()))?;
            for (z, x, y, d) in tiles {
                st.execute(params![z, x, y, d, ver])?;
            }
        }
        tx.commit()?;
        Ok(())
    }

    pub fn staging_has(&self, z: u8, x: u32, y: u32, ver: &str) -> Result<bool> {
        let c = lock(&self.conn)?;
        self.queries.fetch_add(1, Ordering::Relaxed);
        let v: Option<String> = c.query_row("SELECT ver FROM staging WHERE z=?1 AND x=?2 AND y=?3", params![z, x, y], |r| r.get(0)).optional()?;
        Ok(v.as_deref() == Some(ver))
    }

    /// Forget staged tiles of another version than `ver`.
    pub fn staging_keep_only(&self, ver: &str) -> Result<()> {
        lock(&self.conn)?.execute("DELETE FROM staging WHERE ver<>?1", [ver])?;
        Ok(())
    }

    pub fn staging_clear(&self) -> Result<()> {
        lock(&self.conn)?.execute("DELETE FROM staging", [])?;
        Ok(())
    }

    /// Payload of every staged row the next publish at this revision will copy into the live table.
    pub fn staging_bytes(&self, ver: &str) -> Result<u64> {
        Ok(lock(&self.conn)?.query_row("SELECT COALESCE(SUM(length(data)), 0) FROM staging WHERE ver=?1", [ver], |r| r.get(0))?)
    }

    /// Move the staged tiles into the store in one transaction, and record the area's new manifest in the same one.
    pub fn apply_staging(&self, area: &str, meta: &Value) -> Result<()> {
        let mut c = lock(&self.conn)?;
        let tx = c.transaction()?;
        tx.execute("INSERT OR REPLACE INTO tiles(z,x,y,data,ver) SELECT z,x,y,data,ver FROM staging", [])?;
        tx.execute("DELETE FROM staging", [])?;
        tx.execute("UPDATE areas SET state='complete', meta=?2 WHERE id=?1", params![area, meta.to_string()])?;
        tx.commit()?;
        Ok(())
    }

    pub fn delete_tiles(&self, ids: &[(u8, u32, u32)]) -> Result<u64> {
        let mut c = lock(&self.conn)?;
        let tx = c.transaction()?;
        let mut freed = 0u64;
        {
            let mut sel = tx.prepare("SELECT length(data) FROM tiles WHERE z=?1 AND x=?2 AND y=?3")?;
            let mut del = tx.prepare("DELETE FROM tiles WHERE z=?1 AND x=?2 AND y=?3")?;
            for (z, x, y) in ids {
                if let Some(n) = sel.query_row(params![z, x, y], |r| r.get::<_, i64>(0)).optional()? {
                    freed += n as u64;
                    del.execute(params![z, x, y])?;
                }
            }
        }
        tx.commit()?;
        Ok(freed)
    }

    /// Give freed pages back to the file system.
    pub fn compact(&self) {
        if let Ok(c) = self.conn.lock() {
            let _ = c.execute_batch("PRAGMA incremental_vacuum;");
            let _ = c.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
        }
    }

    /// Folds the write-ahead log into the database file (without waiting for readers), so the file alone holds what is committed.
    pub fn checkpoint(&self) -> bool {
        self.conn.lock().ok().and_then(|c| {
            c.query_row("PRAGMA wal_checkpoint(PASSIVE)", [], |r| Ok((r.get::<_, i64>(1)?, r.get::<_, i64>(2)?))).ok()
        }).is_some_and(|(frames, checkpointed)| frames == checkpointed)
    }

    pub fn total_bytes(&self) -> u64 {
        self.read_total_bytes().unwrap_or(0)
    }

    fn read_total_bytes(&self) -> Result<u64> {
        let c = lock(&self.conn)?;
        let generation = (c.pragma_query_value(None, "data_version", |r| r.get(0))?, c.total_changes());
        let mut cached = lock(&self.bytes)?;
        if let Some((seen, bytes)) = *cached {
            if seen == generation {
                return Ok(bytes);
            }
        }
        let bytes = c.query_row("SELECT COALESCE(SUM(length(data)),0) FROM tiles", [], |r| r.get(0))?;
        *cached = Some((generation, bytes));
        Ok(bytes)
    }

    pub fn tile_count(&self) -> u64 {
        self.conn.lock().ok().and_then(|c| c.query_row("SELECT COUNT(*) FROM tiles WHERE length(data)>0", [], |r| r.get::<_, i64>(0)).ok()).unwrap_or(0) as u64
    }

    pub fn staging_count(&self) -> u64 {
        self.conn.lock().ok().and_then(|c| c.query_row("SELECT COUNT(*) FROM staging", [], |r| r.get::<_, i64>(0)).ok()).unwrap_or(0) as u64
    }

    // ---- areas ----

    /// (id, state, manifest) of every area, newest first then by id.
    pub fn areas(&self) -> Result<Vec<(String, String, Value)>> {
        let c = lock(&self.conn)?;
        let mut st = c.prepare("SELECT id, state, meta FROM areas")?;
        let rows = st.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, String>(2)?)))?;
        let mut v: Vec<(String, String, Value)> = rows.filter_map(|r| r.ok()).filter_map(|(i, s, m)| serde_json::from_str(&m).ok().map(|m| (i, s, m))).collect();
        v.sort_by(|a, b| b.2["created"].as_i64().cmp(&a.2["created"].as_i64()).then(a.0.cmp(&b.0)));
        Ok(v)
    }

    pub fn area(&self, id: &str) -> Result<Option<(String, Value)>> {
        let c = lock(&self.conn)?;
        let r: Option<(String, String)> = c.query_row("SELECT state, meta FROM areas WHERE id=?1", [id], |r| Ok((r.get(0)?, r.get(1)?))).optional()?;
        Ok(r.and_then(|(s, m)| serde_json::from_str(&m).ok().map(|m| (s, m))))
    }

    pub fn put_area(&self, id: &str, state: &str, meta: &Value) -> Result<()> {
        lock(&self.conn)?.execute("INSERT OR REPLACE INTO areas(id,state,meta) VALUES(?1,?2,?3)", params![id, state, meta.to_string()])?;
        Ok(())
    }

    pub fn remove_area(&self, id: &str) -> Result<()> {
        lock(&self.conn)?.execute("DELETE FROM areas WHERE id=?1", [id])?;
        Ok(())
    }

    /// Writes a consistent copy of this store (tiles and areas, never the staging table) to a new SQLite file at `to`, which must
    /// not exist: the device's shared export. `source` is this store's file, read through a connection of its own so tile reads
    /// are not held up; `stamp` is written into the copy (`share.src`) so a later run can tell whether the store changed since.
    pub fn export_to(source: &Path, to: &Path, stamp: &str) -> Result<()> {
        let c = Connection::open(to)?;
        c.execute_batch(
            "PRAGMA journal_mode = DELETE;
             CREATE TABLE tiles(z INTEGER NOT NULL, x INTEGER NOT NULL, y INTEGER NOT NULL, data BLOB NOT NULL, ver TEXT NOT NULL, PRIMARY KEY(z,x,y)) WITHOUT ROWID;
             CREATE TABLE areas(id TEXT PRIMARY KEY, state TEXT NOT NULL, meta TEXT NOT NULL);
             CREATE TABLE share(key TEXT PRIMARY KEY, value TEXT NOT NULL);",
        )?;
        c.execute("ATTACH DATABASE ?1 AS s", [source.to_string_lossy().as_ref()])?;
        c.execute_batch("BEGIN; INSERT INTO main.tiles SELECT z,x,y,data,ver FROM s.tiles; INSERT INTO main.areas SELECT id,state,meta FROM s.areas;")?;
        #[cfg(feature = "test-hooks")]
        if let Some(marker) = std::env::var_os("CACHE_LAYER_EXPORT_PAUSE") {
            std::fs::write(&marker, b"transaction open")?;
            let release = std::path::Path::new(&marker).with_extension("continue");
            while !release.exists() {
                std::thread::sleep(std::time::Duration::from_millis(5));
            }
        }
        c.execute("INSERT INTO main.share(key,value) VALUES('src', ?1)", [stamp])?;
        c.execute_batch("COMMIT; DETACH DATABASE s;")?;
        Ok(())
    }

    /// Merges another store file into this one, as the device's own data: tiles it lacks (insert or ignore), areas by id (a
    /// complete one beats a partial one). The other file is only read. One transaction: a kill leaves this store as it was.
    pub fn merge_from(&self, other: &Path) -> Result<(u64, u64)> {
        let c = lock(&self.conn)?;
        c.execute("ATTACH DATABASE ?1 AS o", [other.to_string_lossy().as_ref()])?;
        let r = (|| -> Result<(u64, u64)> {
            c.execute_batch("BEGIN")?;
            let t = c.execute("INSERT OR IGNORE INTO main.tiles(z,x,y,data,ver) SELECT z,x,y,data,ver FROM o.tiles", [])? as u64;
            let a = c.execute("INSERT OR IGNORE INTO main.areas(id,state,meta) SELECT id,state,meta FROM o.areas", [])? as u64;
            c.execute("UPDATE main.areas SET state='complete', meta=(SELECT meta FROM o.areas WHERE o.areas.id=main.areas.id) WHERE state<>'complete' AND id IN (SELECT id FROM o.areas WHERE state='complete')", [])?;
            c.execute_batch("COMMIT")?;
            Ok((t, a))
        })();
        if r.is_err() {
            let _ = c.execute_batch("ROLLBACK");
        }
        let _ = c.execute_batch("DETACH DATABASE o");
        r
    }

    pub fn clear_all(&self) -> Result<u64> {
        let freed = self.total_bytes();
        let c = lock(&self.conn)?;
        c.execute_batch("DELETE FROM tiles; DELETE FROM staging; DELETE FROM areas;")?;
        Ok(freed)
    }
}

#[derive(Clone, Copy)]
pub enum Table {
    Tiles,
    Staging,
}

impl Table {
    fn name(self) -> &'static str {
        match self {
            Table::Tiles => "tiles",
            Table::Staging => "staging",
        }
    }
}
