use super::Geom;
use crate::Result;
use rusqlite::{params, Connection, OptionalExtension, Statement};
use std::collections::HashMap;
use std::sync::Arc;

/// Keep repeated descriptions once, and read unusually large sets of distinct descriptions as needed.
const MAX_CACHED_NOTES_BYTES: usize = 8 << 20;

/// The map position and stable key of a matched item. Shape bounds are south, west, north, east.
pub struct MapItemMatch {
    pub key: String,
    pub name: String,
    pub detail: String,
    pub kind: &'static str,
    pub hidden: bool,
    pub name_match: bool,
    pub lat: f64,
    pub lon: f64,
    pub bbox: Option<[f64; 4]>,
}

pub(super) struct MapItemSearch {
    db: Connection,
    index: Option<SearchIndex>,
}

struct SearchIndex {
    version: i64,
    items: Vec<SearchItem>,
}

struct SearchItem {
    list: i64,
    ord: u32,
    repeater: bool,
    detail: Arc<str>,
    hidden: bool,
    name: String,
    name_words: Vec<String>,
    name_key: String,
    notes: Option<Arc<[String]>>,
    position: Option<ItemPosition>,
}

#[derive(Clone, Copy)]
struct ItemPosition {
    kind: &'static str,
    lat: f64,
    lon: f64,
    bbox: Option<[f64; 4]>,
}

fn words(text: &str) -> impl Iterator<Item = &str> {
    text.split(|c: char| !c.is_alphanumeric()).filter(|word| !word.is_empty())
}

fn all_prefixes(terms: &[String], words: &[String]) -> bool {
    terms.iter().all(|term| words.iter().any(|word| word.starts_with(term)))
}

impl SearchIndex {
    fn read(db: &Connection, version: i64) -> Result<Self> {
        let mut stmt = db.prepare_cached(
            "SELECT l.id, l.kind, l.name, l.visible, i.ord, i.name, i.notes, i.lat, i.lon
             FROM map_items i JOIN map_lists l ON l.id=i.list_id
             WHERE (l.notebook_id IS NULL OR i.lat IS NULL) AND (l.kind='layer' OR i.lat IS NOT NULL)",
        )?;
        let mut rows = stmt.query([])?;
        let mut items = Vec::new();
        let mut list_names = HashMap::<i64, Arc<str>>::new();
        let mut notes_by_text: HashMap<String, Arc<[String]>> = HashMap::new();
        let mut note_bytes = 0usize;
        while let Some(row) = rows.next()? {
            let list = row.get(0)?;
            let detail = if let Some(name) = list_names.get(&list) {
                Arc::clone(name)
            } else {
                let name: Arc<str> = row.get::<_, String>(2)?.into();
                list_names.insert(list, Arc::clone(&name));
                name
            };
            let name: String = row.get(5)?;
            let name_words: Vec<_> = words(&name).map(str::to_lowercase).collect();
            let name_key = name_words.join(" ");
            let raw = row.get_ref(6)?.as_str().unwrap_or_default();
            let notes = if let Some(cached) = notes_by_text.get(raw) {
                Some(Arc::clone(cached))
            } else if raw.len() <= MAX_CACHED_NOTES_BYTES - note_bytes {
                let mut tokens: Vec<_> = words(raw).map(str::to_lowercase).collect();
                tokens.sort_unstable();
                tokens.dedup();
                let tokens: Arc<[String]> = tokens.into();
                note_bytes += raw.len();
                notes_by_text.insert(raw.to_owned(), Arc::clone(&tokens));
                Some(tokens)
            } else {
                None
            };
            let repeater = row.get_ref(1)?.as_str().unwrap_or_default() == "repeaters";
            let position = match (row.get(7)?, row.get(8)?) {
                (Some(lat), Some(lon)) => Some(ItemPosition {
                    kind: if repeater { "repeater" } else { "layer_pin" }, lat, lon, bbox: None,
                }),
                _ => None,
            };
            items.push(SearchItem {
                list, ord: row.get(4)?, repeater, detail, hidden: !row.get::<_, bool>(3)?,
                name, name_words, name_key, notes, position,
            });
        }
        Ok(Self { version, items })
    }
}

impl SearchItem {
    fn notes_match(&self, terms: &[String], stmt: &mut Statement<'_>) -> Result<bool> {
        if let Some(notes) = &self.notes {
            return Ok(terms.iter().all(|term| {
                let i = notes.partition_point(|word| word < term);
                notes.get(i).is_some_and(|word| word.starts_with(term))
            }));
        }
        let matched = stmt.query_row(params![self.list, self.ord], |row| {
            let note = row.get_ref(0)?.as_str().unwrap_or_default();
            Ok(terms.iter().all(|term| words(note).any(|word| word.to_lowercase().starts_with(term))))
        }).optional()?;
        Ok(matched.unwrap_or(false))
    }

    fn shape_position(&mut self, stmt: &mut Statement<'_>) -> Result<Option<ItemPosition>> {
        let raw: Option<String> = stmt.query_row(params![self.list, self.ord], |r| r.get(0)).optional()?;
        let (kind, coords) = match raw.as_deref().map(serde_json::from_str::<Geom>) {
            Some(Ok(Geom::Line(coords))) => ("line", coords),
            Some(Ok(Geom::Area(coords))) => ("area", coords),
            _ => return Ok(None),
        };
        let Some(&(lat, lon)) = coords.first() else { return Ok(None) };
        let [south, west, north, east] = coords.iter().fold([lat, lon, lat, lon], |[s, w, n, e], &(lat, lon)| {
            [s.min(lat), w.min(lon), n.max(lat), e.max(lon)]
        });
        // Use a point on a route as the directions target, even when the box centre is far from it.
        let (lat, lon) = if kind == "line" { coords[coords.len() / 2] } else { ((south + north) / 2.0, (west + east) / 2.0) };
        self.position = Some(ItemPosition { kind, lat, lon, bbox: Some([south, west, north, east]) });
        Ok(self.position)
    }
}

impl MapItemSearch {
    pub(super) fn new(db: Connection) -> Self {
        Self { db, index: None }
    }

    pub(super) fn search(
        &mut self, terms: &[String], score: impl Fn(bool, f64, f64) -> f64, limit: usize,
    ) -> Result<Vec<MapItemMatch>> {
        let before: i64 = self.db.pragma_query_value(None, "data_version", |r| r.get(0))?;
        let db = self.db.transaction()?;
        // Read the SQLite snapshot before testing the version. Map writes use other connections, including notebook sync.
        db.query_row("SELECT EXISTS(SELECT 1 FROM map_lists)", [], |_| Ok(()))?;
        let after: i64 = db.pragma_query_value(None, "data_version", |r| r.get(0))?;
        if before != after || self.index.as_ref().is_none_or(|index| index.version != after) {
            // If a writer raced the snapshot, rebuild now and compare again on the next lookup.
            self.index = Some(SearchIndex::read(&db, before)?);
        }
        let index = self.index.as_mut().expect("loaded above");
        let query_key = terms.join(" ");
        let mut raw_notes = db.prepare_cached("SELECT notes FROM map_items WHERE list_id=?1 AND ord=?2")?;
        let mut geometry = db.prepare_cached("SELECT geom FROM map_items WHERE list_id=?1 AND ord=?2")?;
        let mut found: Vec<(f64, MapItemMatch)> = Vec::new();
        for item in &mut index.items {
            let name_match = all_prefixes(terms, &item.name_words);
            if !name_match && !item.notes_match(terms, &mut raw_notes)? {
                continue;
            }
            let position = match item.position {
                Some(p) => p,
                None => match item.shape_position(&mut geometry)? {
                    Some(p) => p,
                    None => continue,
                },
            };
            let rank = score(name_match && item.name_key.starts_with(&query_key), position.lat, position.lon);
            let i = found.partition_point(|(s, _)| *s >= rank);
            if i >= limit {
                continue;
            }
            let prefix = if item.repeater { 'l' } else { 'y' };
            found.insert(i, (rank, MapItemMatch {
                key: format!("{prefix}{}/{}", item.list, item.ord), name: item.name.clone(), detail: item.detail.to_string(),
                kind: position.kind, hidden: item.hidden, name_match, lat: position.lat, lon: position.lon, bbox: position.bbox,
            }));
            found.truncate(limit);
        }
        Ok(found.into_iter().map(|(_, item)| item).collect())
    }
}
