//! Places near a point for the voice guidance landmarks (`cs_map_voice_notes`): the one reader the landmark selection
//! (cache_navigate::voice) uses, over the same packs and merged database as the map's search.

use crate::geo::{bbox_around, haversine_km};
use crate::pack::{Pack, PackSet, Result};
use rusqlite::params;
use std::collections::HashSet;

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

/// A town or village (a `localities` row) as the voice guidance town notes read it. Points only: the data has no town areas.
#[derive(Debug, Clone, PartialEq)]
pub struct VoiceTown {
    /// `loc:<source id>`.
    pub id: String,
    pub name: String,
    /// `city`, `town`, `village` or `hamlet`.
    pub kind: String,
    pub lat: f64,
    pub lon: f64,
    pub population: Option<i64>,
}

impl Pack {
    /// `voice_places`, only the places of these kinds (the scenery notes: passes, peaks, lakes). A pack without kinds gives none.
    pub fn voice_places_of_kinds(&self, lat: f64, lon: f64, radius_m: f64, kinds: &[&str]) -> Result<Vec<VoicePlace>> {
        if self.format < 2 || kinds.is_empty() {
            return Ok(Vec::new());
        }
        let brand = if self.has_places_column("brand_wikidata") { "p.brand_wikidata" } else { "NULL" };
        let marks = vec!["?"; kinds.len()].join(",");
        let conn = self.conn();
        let mut st = conn.prepare(&format!(
            "SELECT p.source_id, p.name, p.kind_id, p.lat, p.lon, p.hours, p.confidence, {brand} FROM places_rt r JOIN places p ON p.id = r.id \
             WHERE r.max_lat >= ? AND r.min_lat <= ? AND r.max_lon >= ? AND r.min_lon <= ? AND p.kind_id IN ({marks})"
        ))?;
        let (a, b, c, d) = bbox_around(lat, lon, radius_m / 1000.0);
        let mut args: Vec<rusqlite::types::Value> = vec![a.into(), b.into(), c.into(), d.into()];
        args.extend(kinds.iter().map(|k| rusqlite::types::Value::from(k.to_string())));
        let rows = st.query_map(rusqlite::params_from_iter(args), |r| {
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
    /// `Pack::voice_places_of_kinds` over every pack; a place two packs both hold is listed once.
    pub fn voice_places_of_kinds(&self, lat: f64, lon: f64, radius_m: f64, kinds: &[&str]) -> Vec<VoicePlace> {
        let mut seen: HashSet<String> = HashSet::new();
        let mut out = Vec::new();
        for pack in self.current() {
            if !pack.covers(lat, lon) {
                continue;
            }
            for p in pack.voice_places_of_kinds(lat, lon, radius_m, kinds).unwrap_or_default() {
                if seen.insert(p.id.clone()) {
                    out.push(p);
                }
            }
        }
        out
    }

    /// The towns and villages within `radius_m` of the point, over every pack (and the context towns beyond the tiles); a town
    /// two packs both hold is listed once.
    pub fn voice_towns(&self, lat: f64, lon: f64, radius_m: f64) -> Vec<VoiceTown> {
        let mut seen: HashSet<String> = HashSet::new();
        let mut out = Vec::new();
        for pack in self.current() {
            for (l, _km) in pack.localities_near(lat, lon, radius_m / 1000.0).unwrap_or_default() {
                if seen.insert(l.source_id.clone()) {
                    out.push(VoiceTown { id: format!("loc:{}", l.source_id), name: l.name, kind: l.kind, lat: l.lat, lon: l.lon, population: l.population });
                }
            }
        }
        out
    }
}
