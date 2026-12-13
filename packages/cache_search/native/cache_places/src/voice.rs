//! Places near a point for the voice guidance landmarks (`cs_map_voice_notes`): the one reader the landmark selection
//! (cache_navigate::voice) uses, over the same packs and merged database as the map's search.

use crate::geo::{bbox_around, haversine_km};
use crate::pack::{Pack, PackSet, Result};
use rusqlite::params;
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

/// What the landmark selection reads of a place.
#[derive(Debug, Clone, PartialEq)]
pub struct VoicePlace {
    /// `place:<source id>`, the id the map's results carry.
    pub id: String,
    pub name: Option<String>,
    pub kind_id: Option<String>,
    pub lat: f64,
    pub lon: f64,
    /// The OSM `opening_hours` text, as stored.
    pub hours: Option<String>,
    /// Overture confidence (0 to 1); None for a source that has none.
    pub confidence: Option<f64>,
    /// The brand's Wikidata item: set for a chain place.
    pub brand_wikidata: Option<String>,
}

impl Pack {
    fn has_places_column(&self, col: &str) -> bool {
        let conn = self.conn();
        let Ok(mut st) = conn.prepare("PRAGMA table_info(places)") else { return false };
        let Ok(rows) = st.query_map([], |r| r.get::<_, String>(1)) else { return false };
        let names: Vec<String> = rows.flatten().collect();
        names.iter().any(|c| c == col)
    }

    /// The places within `radius_m` metres of the point, unsorted. A pack without kinds (format 1) gives no kind.
    pub fn voice_places(&self, lat: f64, lon: f64, radius_m: f64) -> Result<Vec<VoicePlace>> {
        let kind = if self.format >= 2 { "p.kind_id" } else { "NULL" };
        let brand = if self.has_places_column("brand_wikidata") { "p.brand_wikidata" } else { "NULL" };
        let conn = self.conn();
        let mut st = conn.prepare(&format!(
            "SELECT p.source_id, p.name, {kind}, p.lat, p.lon, p.hours, p.confidence, {brand} FROM places_rt r JOIN places p ON p.id = r.id \
             WHERE r.max_lat >= ?1 AND r.min_lat <= ?2 AND r.max_lon >= ?3 AND r.min_lon <= ?4"
        ))?;
        let (a, b, c, d) = bbox_around(lat, lon, radius_m / 1000.0);
        let rows = st.query_map(params![a, b, c, d], |r| {
            Ok(VoicePlace {
                id: format!("place:{}", r.get::<_, String>(0)?),
                name: r.get(1)?,
                kind_id: r.get(2)?,
                lat: r.get(3)?,
                lon: r.get(4)?,
                hours: r.get(5)?,
                confidence: r.get(6)?,
                brand_wikidata: r.get(7)?,
            })
        })?;
        let mut out = Vec::new();
        for p in rows {
            let p = p?;
            if haversine_km(lat, lon, p.lat, p.lon) * 1000.0 <= radius_m {
                out.push(p);
            }
        }
        Ok(out)
    }
}

impl PackSet {
    /// `Pack::voice_places` over every pack (the merged database first); a place two packs both hold is listed once.
    pub fn voice_places(&self, lat: f64, lon: f64, radius_m: f64) -> Vec<VoicePlace> {
        let mut seen: HashSet<String> = HashSet::new();
        let mut out = Vec::new();
        for pack in self.current() {
            if !pack.covers(lat, lon) {
                continue;
            }
            for p in pack.voice_places(lat, lon, radius_m).unwrap_or_default() {
                if seen.insert(p.id.clone()) {
                    out.push(p);
                }
            }
        }
        out
    }
}

// ---- the per-place landmark file ---------------------------------------------------------------------------------------

/// The file beside the places data (in the merged database's folder) that gives single places their own landmark scores and words.
pub const LANDMARK_FILE: &str = "landmark-places.tsv";

/// One row of `landmark-places.tsv` (columns `place_id`, `day`, `night`, `phrase`, `brand`; the first line is a header).
#[derive(Debug, Clone, PartialEq, Default)]
pub struct LandmarkRow {
    pub day: Option<i32>,
    pub night: Option<i32>,
    /// The spoken phrase; empty: never spoken (unless a brand is filled).
    pub phrase: String,
    pub brand: String,
}

/// The parsed file, by place id without the `place:` prefix.
#[derive(Debug, Default)]
pub struct LandmarkFile {
    rows: HashMap<String, LandmarkRow>,
}

fn bare(id: &str) -> &str {
    id.strip_prefix("place:").unwrap_or(id)
}

impl LandmarkFile {
    pub fn parse(text: &str) -> LandmarkFile {
        let mut rows = HashMap::new();
        for line in text.lines() {
            let c: Vec<&str> = line.split('\t').collect();
            if c.len() < 4 || c[0].trim().is_empty() || c[0] == "place_id" {
                continue;
            }
            rows.insert(
                bare(c[0].trim()).to_string(),
                LandmarkRow {
                    day: c[1].trim().parse().ok(),
                    night: c[2].trim().parse().ok(),
                    phrase: c[3].trim().to_string(),
                    brand: c.get(4).map(|b| b.trim().to_string()).unwrap_or_default(),
                },
            );
        }
        LandmarkFile { rows }
    }

    /// The row of a place id (`place:<source id>` or the bare source id).
    pub fn get(&self, id: &str) -> Option<&LandmarkRow> {
        self.rows.get(bare(id))
    }

    pub fn len(&self) -> usize {
        self.rows.len()
    }

    pub fn is_empty(&self) -> bool {
        self.rows.is_empty()
    }
}

/// What a pack set remembers of the file: where, its (length, modified time) when read, and what it held.
#[derive(Default)]
pub struct LandmarkSlot {
    path: Option<std::path::PathBuf>,
    stamp: Option<(u64, u128)>,
    file: Option<Arc<LandmarkFile>>,
}

impl PackSet {
    /// The per-place landmark file in the merged database's folder, or None when there is none. Read when first asked and again
    /// when the file changes on disk (one stat per call).
    pub fn landmark_file(&self) -> Option<Arc<LandmarkFile>> {
        let path = self.merged_dir()?.join(LANDMARK_FILE);
        let stamp = crate::pack::fine_stamp(&path);
        let mut slot = self.landmarks.lock().unwrap_or_else(|e| e.into_inner());
        if slot.path.as_ref() != Some(&path) || slot.stamp != stamp {
            slot.file = stamp.and_then(|_| std::fs::read_to_string(&path).ok()).map(|t| Arc::new(LandmarkFile::parse(&t)));
            slot.path = Some(path);
            slot.stamp = stamp;
        }
        slot.file.clone()
    }
}
