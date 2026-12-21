//! The cache of tiles viewed before: one SQLite file, size-capped, least recently used evicted first.

use crate::error::Result;
use rusqlite::{params, Connection, OptionalExtension};
use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, Mutex, atomic::{AtomicBool, Ordering}};

/// A tile the source said does not exist is remembered (as an empty row) for a day.
const EMPTY_TTL_SECS: i64 = 86_400;

#[derive(Clone)]
pub struct TileCache {
    conn: Arc<Mutex<Connection>>,
    max_bytes: u64,
    total: Arc<Mutex<Option<u64>>>,
    by_layer: Arc<Mutex<Option<LayerTotals>>>,
    sizing: Arc<AtomicBool>,
}

struct LayerTotals {
    version: i64,
    bytes: HashMap<String, u64>,
}

pub enum Cached {
    Tile(Vec<u8>),
    /// The source had no tile here when last asked.
    Empty,
}

fn now() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

impl TileCache {
    /// Opens the cache at `path`, or starts it again empty when the file there does not open as one (it is only a cache: a
    /// damaged file, or one an earlier version's sync copied from another device without the rest of it).
    pub fn open(path: &Path, max_bytes: u64) -> Result<TileCache> {
        if let Some(p) = path.parent() {
            std::fs::create_dir_all(p)?;
        }
        match Self::open_at(path, max_bytes) {
            Ok(t) => Ok(t),
            Err(_) => {
                for ext in ["", "-wal", "-shm", "-journal"] {
                    let _ = std::fs::remove_file(format!("{}{ext}", path.display()));
                }
                Self::open_at(path, max_bytes)
            }
        }
    }

    fn open_at(path: &Path, max_bytes: u64) -> Result<TileCache> {
        let c = Connection::open(path)?;
        let _ = c.pragma_update(None, "journal_mode", "WAL");
        let _ = c.pragma_update(None, "synchronous", "NORMAL");
        c.busy_timeout(std::time::Duration::from_secs(5))?;
        c.execute_batch(
            "CREATE TABLE IF NOT EXISTS tiles(layer TEXT NOT NULL, z INTEGER NOT NULL, x INTEGER NOT NULL, y INTEGER NOT NULL,
               data BLOB NOT NULL, size INTEGER NOT NULL, used INTEGER NOT NULL, fetched INTEGER NOT NULL,
               PRIMARY KEY(layer,z,x,y)) WITHOUT ROWID;
             CREATE INDEX IF NOT EXISTS tiles_used ON tiles(used);",
        )?;
        // Empty databases can be accounted for at once, without walking the tiles.
        let empty: bool = c.query_row("SELECT NOT EXISTS(SELECT 1 FROM tiles)", [], |r| r.get(0))?;
        Ok(TileCache {
            conn: Arc::new(Mutex::new(c)), max_bytes,
            total: Arc::new(Mutex::new(empty.then_some(0))),
            by_layer: Default::default(),
            sizing: Default::default(),
        })
    }

    pub fn get(&self, layer: &str, z: u8, x: u32, y: u32) -> Result<Option<Cached>> {
        let c = self.conn.lock().map_err(|_| crate::Error::internal("poisoned"))?;
        let row: Option<(Vec<u8>, i64)> = c
            .query_row("SELECT data, fetched FROM tiles WHERE layer=?1 AND z=?2 AND x=?3 AND y=?4", params![layer, z, x, y], |r| Ok((r.get(0)?, r.get(1)?)))
            .optional()?;
        let Some((data, fetched)) = row else { return Ok(None) };
        if data.is_empty() {
            if now() - fetched > EMPTY_TTL_SECS {
                return Ok(None);
            }
            return Ok(Some(Cached::Empty));
        }
        let _ = c.execute("UPDATE tiles SET used=?5 WHERE layer=?1 AND z=?2 AND x=?3 AND y=?4", params![layer, z, x, y, now()]);
        Ok(Some(Cached::Tile(data)))
    }

    pub fn put(&self, layer: &str, z: u8, x: u32, y: u32, data: &[u8]) -> Result<()> {
        let size = data.len() as i64 + 64;
        let total = {
            let c = self.conn.lock().map_err(|_| crate::Error::internal("poisoned"))?;
            let mut t = self.total.lock().map_err(|_| crate::Error::internal("poisoned"))?;
            let old: Option<i64> = c.query_row("SELECT size FROM tiles WHERE layer=?1 AND z=?2 AND x=?3 AND y=?4", params![layer, z, x, y], |r| r.get(0)).optional()?;
            c.execute(
                "INSERT OR REPLACE INTO tiles(layer,z,x,y,data,size,used,fetched) VALUES(?1,?2,?3,?4,?5,?6,?7,?7)",
                params![layer, z, x, y, data, size, now()],
            )?;
            if old != Some(size) {
                *self.by_layer.lock().map_err(|_| crate::Error::internal("poisoned"))? = None;
            }
            *t = t.map(|prior| (prior + size as u64).saturating_sub(old.unwrap_or(0) as u64));
            *t
        };
        match total {
            Some(bytes) if bytes > self.max_bytes => self.evict()?,
            None if !self.sizing.swap(true, Ordering::AcqRel) => {
                // A retained cache is sized once. Deliver the first new tile while sizing
                // starts; keep using the same LRU cap once the previous rows are counted.
                let cache = self.clone();
                if std::thread::Builder::new().name("cache-tile-size".into()).spawn(move || {
                    let _ = cache.evict();
                    cache.sizing.store(false, Ordering::Release);
                }).is_err() {
                    self.sizing.store(false, Ordering::Release);
                    self.evict()?;
                }
            }
            _ => {}
        }
        Ok(())
    }

    /// Delete the least recently used tiles until the cache is at 90% of its cap.
    fn evict(&self) -> Result<()> {
        let c = self.conn.lock().map_err(|_| crate::Error::internal("poisoned"))?;
        let mut total = self.total.lock().map_err(|_| crate::Error::internal("poisoned"))?;
        Self::total(&c, &mut total)?;
        let t = total.as_mut().unwrap();
        if *t <= self.max_bytes {
            return Ok(());
        }
        let target = self.max_bytes / 10 * 9;
        if *t > target {
            *self.by_layer.lock().map_err(|_| crate::Error::internal("poisoned"))? = None;
        }
        while *t > target {
            let mut stmt = c.prepare("SELECT layer,z,x,y,size FROM tiles ORDER BY used ASC LIMIT 200")?;
            let rows: Vec<(String, i64, i64, i64, i64)> = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)))?.collect::<std::result::Result<_, _>>()?;
            if rows.is_empty() {
                *t = 0;
                break;
            }
            for (l, z, x, y, s) in rows {
                c.execute("DELETE FROM tiles WHERE layer=?1 AND z=?2 AND x=?3 AND y=?4", params![l, z, x, y])?;
                *t = t.saturating_sub(s as u64);
                if *t <= target {
                    break;
                }
            }
        }
        Ok(())
    }

    pub fn clear(&self, layer: Option<&str>) -> Result<u64> {
        let c = self.conn.lock().map_err(|_| crate::Error::internal("poisoned"))?;
        let n = match layer {
            Some(l) => c.execute("DELETE FROM tiles WHERE layer=?1", [l])?,
            None => c.execute("DELETE FROM tiles", [])?,
        };
        *self.total.lock().map_err(|_| crate::Error::internal("poisoned"))? = if layer.is_none() { Some(0) } else { None };
        *self.by_layer.lock().map_err(|_| crate::Error::internal("poisoned"))? = None;
        Ok(n as u64)
    }

    pub fn bytes(&self) -> u64 {
        self.conn.lock().ok().and_then(|c| Self::total(&c, &mut *self.total.lock().ok()?).ok()).unwrap_or(0)
    }

    fn total(c: &Connection, cached: &mut Option<u64>) -> rusqlite::Result<u64> {
        if let Some(bytes) = *cached {
            return Ok(bytes);
        }
        let bytes = c.query_row("SELECT COALESCE(SUM(size),0) FROM tiles", [], |r| r.get(0))?;
        *cached = Some(bytes);
        Ok(bytes)
    }

    pub fn bytes_by_layer(&self) -> HashMap<String, u64> {
        self.layer_totals().unwrap_or_default()
    }

    fn layer_totals(&self) -> Result<HashMap<String, u64>> {
        let c = self.conn.lock().map_err(|_| crate::Error::internal("poisoned"))?;
        let version = c.pragma_query_value(None, "data_version", |r| r.get(0))?;
        // Size-changing writes invalidate this cache. Read hits only update the LRU rank.
        let mut saved = self.by_layer.lock().map_err(|_| crate::Error::internal("poisoned"))?;
        if let Some(saved) = saved.as_ref() {
            if saved.version == version {
                return Ok(saved.bytes.clone());
            }
        }
        let mut stmt = c.prepare("SELECT layer, SUM(size) FROM tiles GROUP BY layer")?;
        let bytes = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, u64>(1)?)))?.collect::<rusqlite::Result<HashMap<_, _>>>()?;
        *self.total.lock().map_err(|_| crate::Error::internal("poisoned"))? = Some(bytes.values().sum());
        *saved = Some(LayerTotals { version, bytes: bytes.clone() });
        Ok(bytes)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lru_eviction_keeps_recent_tiles() {
        let dir = std::env::temp_dir().join(format!("cl-tc-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let c = TileCache::open(&dir.join("t.sqlite"), 10_000).unwrap();
        let blob = vec![7u8; 1000];
        for x in 0..8 {
            c.put("l", 5, x, 0, &blob).unwrap();
        }
        // make tile 0 the most recently used (used has 1 s resolution: bump it past the others)
        {
            let conn = c.conn.lock().unwrap();
            conn.execute("UPDATE tiles SET used = used - 100", []).unwrap();
            conn.execute("UPDATE tiles SET used = used + 100 WHERE x = 0", []).unwrap();
        }
        for x in 8..14 {
            c.put("l", 5, x, 0, &blob).unwrap();
        }
        assert!(c.bytes() <= 10_000, "{}", c.bytes());
        assert!(matches!(c.get("l", 5, 0, 0).unwrap(), Some(Cached::Tile(_))), "recently used tile survived");
        assert!(c.get("l", 5, 1, 0).unwrap().is_none(), "old tile evicted");
        c.put("l", 6, 0, 0, &[]).unwrap();
        assert!(matches!(c.get("l", 6, 0, 0).unwrap(), Some(Cached::Empty)));
        assert!(c.clear(Some("l")).unwrap() > 0);
        assert_eq!(c.bytes(), 0);
        drop(c);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// A cache file that does not open (damaged, or copied from another device by an earlier version's sync) is started again
    /// empty instead of keeping the map from opening.
    #[test]
    fn a_damaged_cache_starts_again_empty() {
        let dir = std::env::temp_dir().join(format!("cl-tc-bad-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("tiles.sqlite");
        std::fs::write(&path, vec![0x5au8; 8192]).unwrap();
        std::fs::write(dir.join("tiles.sqlite-shm"), vec![1u8; 32768]).unwrap();
        let c = TileCache::open(&path, 10_000).unwrap();
        assert_eq!(c.bytes(), 0);
        c.put("l", 5, 1, 2, &[7u8; 100]).unwrap();
        assert!(matches!(c.get("l", 5, 1, 2).unwrap(), Some(Cached::Tile(_))));
        drop(c);
        // A good cache is opened as it is.
        let c = TileCache::open(&path, 10_000).unwrap();
        assert!(matches!(c.get("l", 5, 1, 2).unwrap(), Some(Cached::Tile(_))));
        drop(c);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
