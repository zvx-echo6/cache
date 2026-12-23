//! The `nearby` tool (docs/TOOLS.md): the nearest places of one kind, ranked by straight-line distance.
//!
//! The category enum and the one-line description of each category are filled at run time from the category tables
//! of the installed packs, then the user's own points: `repeater` while an imported repeater list has a repeater with a
//! position, and one `layer_<slug>` per map layer with points (at most 10, most recently used first). `schema()` is None
//! while there is none of these.

use crate::geo::{bearing_deg, compass8, haversine_km, km_to_mi, round_to, valid_elevation_m};
use crate::kind::{humanize, shown};
use crate::locate::{insert_elevation, mapped_elevation_source};
use crate::feed::{FeedSlot, TOOL_PREPARE_WAIT};
use crate::pack::{Pack, PackSet, PlaceRow};
use crate::{age_words, resolve_center, Geocoder};
use cache_tool::hours::{hours_note, open_status};
use cache_tool::user::{UserCategory, UserPoints, UserPointsSlot};
use cache_tool::{Tool, ToolCtx, ToolError, ToolOutput};
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

/// How far a search reaches. The nearest hospital may be a long way off in the backcountry; a far answer beats none.
pub const MAX_KM: f64 = 300.0;
const DEFAULT_LIMIT: usize = 5;
const DISTANCE_NOTE: &str = "Distances are straight-line to the nearest mapped point of each place, not travel distance.";
type NearbySeen<'a> = HashMap<(&'a str, &'a str, String), Vec<(usize, f64, f64)>>;

pub(crate) fn outdoor_category(category: &str) -> bool {
    matches!(category, "peak" | "river_stream" | "lake" | "trail" | "public_land")
}

pub(crate) struct OutdoorPoint<'a> {
    pub category: &'a str,
    pub kind: &'a str,
    pub name: &'a str,
    pub lat: f64,
    pub lon: f64,
}

/// One representative per connected set. Every point remains available to connect later points, even when another
/// point already represents it. The closest point represents a set, with the earlier row winning a distance tie.
pub(crate) fn outdoor_representatives<'a, T>(
    rows: &'a [T],
    point: impl Fn(&'a T) -> Option<OutdoorPoint<'a>>,
    distance: impl Fn(&T) -> f64,
) -> Vec<bool> {
    fn root(parent: &mut [usize], mut i: usize) -> usize {
        while i != parent[i] {
            parent[i] = parent[parent[i]];
            i = parent[i];
        }
        i
    }

    let mut parent: Vec<usize> = (0..rows.len()).collect();
    let distances: Vec<f64> = rows.iter().map(distance).collect();
    let mut seen: NearbySeen<'_> = HashMap::new();
    for (i, row) in rows.iter().enumerate() {
        let Some(OutdoorPoint { category, mut kind, name, lat, lon }) = point(row) else { continue };
        let radius_km = match category {
            "river_stream" | "trail" => 5.0,
            "lake" => 1.0,
            _ => continue, // Peaks are single points, even when they share a name.
        };
        let name = norm(name);
        if name.is_empty() {
            continue;
        }
        if category == "river_stream" && matches!(kind, "river" | "stream" | "waterway=river" | "waterway=stream") {
            kind = "river";
        }
        let same_name = seen.entry((category, kind, name)).or_default();
        for &(j, other_lat, other_lon) in same_name.iter() {
            if haversine_km(lat, lon, other_lat, other_lon) <= radius_km {
                let a = root(&mut parent, i);
                let b = root(&mut parent, j);
                if distances[a].total_cmp(&distances[b]).then(a.cmp(&b)).is_le() {
                    parent[b] = a;
                } else {
                    parent[a] = b;
                }
            }
        }
        same_name.push((i, lat, lon));
    }
    parent.into_iter().enumerate().map(|(i, representative)| i == representative).collect()
}

pub(crate) fn distinct_ranked_rows(mut rows: Vec<(PlaceRow, f64)>) -> Vec<(PlaceRow, f64)> {
    let mut ids = HashSet::new();
    rows.retain(|(row, _)| ids.insert(row.source_id.clone()));
    let representatives = outdoor_representatives(&rows, |(row, _)| Some(OutdoorPoint {
        category: row.category.as_deref()?,
        kind: row.kind_id.as_deref().or(row.kind.as_deref()).unwrap_or(""),
        name: row.name.as_deref()?,
        lat: row.lat,
        lon: row.lon,
    }), |(_, km)| *km);
    rows.into_iter().zip(representatives).filter_map(|(row, keep)| keep.then_some(row)).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_late_bridge_joins_two_groups_and_the_nearest_point_wins() {
        let rows = [
            (0.0, "river", 2.0),
            (0.08, "stream", 1.0),
            (0.16, "river", 3.0), // no connection to the chain
            (0.04, "river", 4.0), // connects the first two rows
            (0.04, "canal", 4.0), // different kind
        ];
        let kept = outdoor_representatives(&rows, |&(lon, kind, _)| Some(OutdoorPoint {
            category: "river_stream", kind, name: "Boise River", lat: 0.0, lon,
        }), |row| row.2);
        assert_eq!(kept, [false, true, true, false, true]);
    }
}

fn tool_categories(packs: &[Arc<Pack>]) -> Vec<(String, String, String)> {
    let mut categories = installed_categories(packs);
    if !packs.is_empty() {
        let before_outdoors = categories.iter().position(|(id, _, _)| outdoor_category(id)).unwrap_or(categories.len());
        categories.insert(before_outdoors, ("town".into(), "Town".into(), "cities, towns and villages".into()));
    }
    categories
}

pub struct NearbyTool {
    packs: Arc<PackSet>,
    geo: Arc<dyn Geocoder>,
    feed: FeedSlot,
    user: UserPointsSlot,
}

impl NearbyTool {
    pub fn new(packs: Arc<PackSet>, geo: Arc<dyn Geocoder>) -> NearbyTool {
        NearbyTool { packs, geo, feed: FeedSlot::default(), user: UserPointsSlot::default() }
    }

    /// The user's imported repeaters and map layers (the host's user store).
    pub fn with_user(mut self, user: UserPointsSlot) -> NearbyTool {
        self.user = user;
        self
    }

    /// The feed that fetches the places tiles around the centre before a search (the places core's).
    pub fn with_feed(mut self, feed: FeedSlot) -> NearbyTool {
        self.feed = feed;
        self
    }
}

/// (id, title, description) of every category that has places in at least one installed pack, in first-pack order.
pub(crate) fn installed_categories(packs: &[Arc<Pack>]) -> Vec<(String, String, String)> {
    let mut out: Vec<(String, String, String)> = Vec::new();
    for p in packs {
        for c in &p.categories {
            let offered = c.place_count > 0
                || c.fallback().is_some_and(|f| p.category(&f.category).is_some_and(|h| h.place_count > 0));
            if offered && !out.iter().any(|(id, _, _)| *id == c.id) {
                out.push((c.id.clone(), c.title.clone(), c.description.clone()));
            }
        }
    }
    out
}

/// One result of a category search.
pub(crate) struct Ranked {
    pub row: PlaceRow,
    pub km: f64,
    /// For categories with a fallback (emergency rooms): "confirmed" or "likely".
    pub tier: Option<String>,
    pub note: Option<String>,
}

/// The nearest places of a category across the packs, nearest first, deduplicated. A category with a fallback rule
/// (emergency_room: hospitals that probably have one) lists its own places as the primary tier, then the fallback
/// category's places (minus hospitals an emergency room row already stands for). They rank by distance, but a
/// fallback place goes ahead of a primary one only when it is nearer by the rule's margin (10 miles).
pub(crate) fn ranked(packs: &[Arc<Pack>], category: &str, lat: f64, lon: f64, limit: usize) -> Result<Vec<Ranked>, String> {
    let gather = |cat: &str, want: usize| -> Result<Vec<(PlaceRow, f64)>, String> {
        let mut found: Vec<(PlaceRow, f64)> = Vec::new();
        for p in packs {
            found.extend(p.nearby(cat, lat, lon, MAX_KM, want).map_err(|e| e.message)?);
        }
        found.sort_by(|a, b| a.1.partial_cmp(&b.1).unwrap_or(std::cmp::Ordering::Equal));
        if outdoor_category(cat) {
            return Ok(distinct_ranked_rows(found));
        }
        let mut kept: Vec<(PlaceRow, f64)> = Vec::new();
        for (r, km) in found {
            let dup = kept.iter().any(|(k, _)| {
                k.source_id == r.source_id
                    || (k.name.as_deref().map(norm) == r.name.as_deref().map(norm) && haversine_km(k.lat, k.lon, r.lat, r.lon) < 0.15)
            });
            if !dup {
                kept.push((r, km));
            }
        }
        Ok(kept)
    };
    let fallback = packs.iter().find_map(|p| p.category(category).and_then(|c| c.fallback()));
    let Some(f) = fallback else {
        let candidates = limit * if outdoor_category(category) { 12 } else { 3 };
        return Ok(gather(category, candidates)?
            .into_iter()
            .take(limit)
            .map(|(row, km)| Ranked { row, km, tier: None, note: None })
            .collect());
    };
    let mut primary: std::collections::VecDeque<(PlaceRow, f64)> = gather(category, limit * 3)?.into();
    let mut likely: std::collections::VecDeque<(PlaceRow, f64)> = gather(&f.category, limit * 6)?
        .into_iter()
        .filter(|(r, _)| !packs.iter().any(|p| p.matched.contains(&r.source_id)))
        .collect();
    let mut out = Vec::new();
    while out.len() < limit {
        let take_likely = match (primary.front(), likely.front()) {
            (None, None) => break,
            (Some(_), None) => false,
            (None, Some(_)) => true,
            (Some(p), Some(l)) => l.1 + f.advantage_km < p.1,
        };
        let (row, km) = if take_likely { likely.pop_front() } else { primary.pop_front() }.expect("checked above");
        let (tier, note) = if take_likely { (f.tier.clone(), f.note.clone()) } else { (f.primary_tier.clone(), None) };
        out.push(Ranked { row, km, tier: Some(tier), note });
    }
    Ok(out)
}

fn err(code: &str, detail: impl Into<String>) -> ToolError {
    ToolError::new(code, detail)
}

fn norm(s: &str) -> String {
    s.chars().filter(|c| c.is_alphanumeric()).flat_map(|c| c.to_lowercase()).collect()
}

impl Tool for NearbyTool {
    fn name(&self) -> &'static str {
        "nearby"
    }

    fn schema(&self) -> Option<Value> {
        let mut cats = tool_categories(&self.packs.current());
        if let Some(u) = cache_tool::user::current(&self.user) {
            cats.extend(u.categories().into_iter().map(|c| (c.id, String::new(), c.description)));
        }
        if cats.is_empty() {
            return None;
        }
        let ids: Vec<&str> = cats.iter().map(|(id, _, _)| id.as_str()).collect();
        let list: Vec<String> = cats.iter().map(|(id, _, d)| format!("{id} = {}", d.trim().trim_end_matches('.'))).collect();
        Some(json!({"type": "function", "function": {
            "name": "nearby",
            "description": "List the nearest places or natural features of one kind, with straight-line distance and compass direction. It gives no routes or travel times. A row may include elevation_ft, about (a short summary) and wikipedia (its article title); read its number to open the article.",
            "parameters": {"type": "object", "properties": {
                "category": {"type": "string", "enum": ids, "description": format!("Kind of place. {}.", list.join("; "))},
                "near": {"type": "string", "minLength": 1, "maxLength": 200,
                         "description": "Town and state, or a place name, to search around. Omit to search around the phone's current location."},
                "limit": {"type": "integer", "minimum": 1, "maximum": 10, "default": 5}},
                "required": ["category"], "additionalProperties": false}}}))
    }

    fn run(&self, ctx: &ToolCtx, args: &Value) -> Result<ToolOutput, ToolError> {
        let obj = args.as_object().ok_or_else(|| err(ToolError::BAD_ARGUMENTS, "arguments must be an object"))?;
        let category = obj
            .get("category")
            .and_then(Value::as_str)
            .ok_or_else(|| err(ToolError::BAD_ARGUMENTS, "\"category\" (string) is required"))?;
        let near = match obj.get("near") {
            None => None,
            Some(Value::String(s)) if !s.trim().is_empty() => Some(s.as_str()),
            Some(_) => return Err(err(ToolError::BAD_ARGUMENTS, "\"near\" must be a non-empty string")),
        };
        let limit = match obj.get("limit") {
            None => DEFAULT_LIMIT,
            Some(v) => v.as_u64().filter(|n| (1..=10).contains(n)).ok_or_else(|| err(ToolError::BAD_ARGUMENTS, "\"limit\" must be 1 to 10"))? as usize,
        };

        // The user's own points: an imported repeater list or a map layer.
        let user = cache_tool::user::current(&self.user);
        if let Some(u) = &user {
            if let Some(c) = u.categories().into_iter().find(|c| c.id == category) {
                return self.run_user(ctx, &**u, &c, near, limit);
            }
        }
        if category == "repeater" && !installed_categories(&self.packs.current()).iter().any(|(id, _, _)| id == category) {
            return Err(err(ToolError::NOT_SET_UP, "no repeater list is imported"));
        }
        if category.starts_with("layer_") && !installed_categories(&self.packs.current()).iter().any(|(id, _, _)| id == category) {
            return Err(err(ToolError::BAD_ARGUMENTS, format!("category: no such layer on this phone: {category:?}")));
        }

        // The places tiles around the centre first, when the host plugged in a feed (it fetches only online).
        if self.feed.get().is_some() {
            if let Ok(c) = resolve_center(ctx, &self.packs, &*self.geo, near) {
                self.feed.prepare(c.lat, c.lon, TOOL_PREPARE_WAIT);
            }
        }
        let packs = self.packs.current();
        let cats = tool_categories(&packs);
        if cats.is_empty() {
            return Err(err(ToolError::NOT_SET_UP, "no places data is installed"));
        }
        let Some((cat_id, cat_title, _)) = cats.iter().find(|(id, _, _)| id == category) else {
            return Err(err(ToolError::BAD_ARGUMENTS, format!("category: no places of kind {category:?} are installed")));
        };

        let center = resolve_center(ctx, &self.packs, &*self.geo, near)?;
        let covering = packs.iter().filter(|p| p.covers(center.lat, center.lon)).min_by(|a, b| {
            a.meta.area().partial_cmp(&b.meta.area()).unwrap_or(std::cmp::Ordering::Equal)
        });
        let Some(region) = covering else {
            return Err(err(ToolError::NOT_SET_UP, format!("no installed map region covers {}", center.label)));
        };

        let natural = outdoor_category(category);
        let places: Vec<Value> = if category == "town" {
            town_rows(&packs, &center, limit)?
        } else {
            let kept = ranked(&packs, cat_id, center.lat, center.lon, limit).map_err(|e| err(ToolError::INTERNAL, e))?;
            kept
                .iter()
                .map(|Ranked { row: r, km, tier, note }| {
                    let mut m = Map::new();
                    m.insert("address".into(), json!(format!("place:{}", r.source_id)));
                    // An unnamed place is called by its kind ("Drinking water tap", "Picnic shelter"), never by a bare generic word. In a
                    // pack without kinds it is called by its own category ("Hospital" for a likely emergency room), else the one asked for.
                    let own_title = r.category.as_deref().and_then(|c| packs.iter().find_map(|p| p.category(c)).map(|c| c.title.clone()));
                    let shown = shown(&packs, r, &own_title.unwrap_or_else(|| cat_title.clone()));
                    m.insert("name".into(), json!(shown.name));
                    shown.put_kind(&mut m);
                    for (k, v) in [("street", &r.street), ("locality", &r.locality), ("state", &r.state)] {
                        if let Some(v) = v {
                            m.insert(k.into(), json!(v));
                        }
                    }
                    m.insert("distance_mi".into(), json!(round_to(km_to_mi(*km), 1)));
                    m.insert("direction".into(), json!(compass8(bearing_deg(center.lat, center.lon, r.lat, r.lon))));
                    if let Some(ele) = r.ele_m.filter(|m| valid_elevation_m(*m)) {
                        insert_elevation(&mut m, ele);
                        m.insert("elevation_source".into(), json!(mapped_elevation_source(r.kind_id.as_deref())));
                    }
                    for (k, v) in [("phone", r.phone.as_ref()), ("website", r.website.as_ref()), ("hours", r.hours.as_ref().filter(|_| !natural))] {
                        if let Some(v) = v {
                            m.insert(k.into(), json!(v));
                        }
                    }
                    if !natural {
                        m.insert("open_status".into(), json!(open_status(r.hours.as_deref(), ctx.now)));
                    }
                    for (k, v) in [("er_tier", tier), ("note", note)] {
                        if let Some(v) = v {
                            m.insert(k.into(), json!(v));
                        }
                    }
                    // Spec S14: the last two keys, each left out when the place has none.
                    if let Some(a) = crate::about::about_of(r.about.as_deref(), r.summary.as_deref()) {
                        m.insert("about".into(), json!(a));
                    }
                    if let Some(w) = crate::about::wikipedia_of(r.wikipedia_title.as_deref()) {
                        m.insert("wikipedia".into(), json!(w));
                    }
                    Value::Object(m)
                })
                .collect()
        };
        if places.is_empty() {
            return Err(err("nearby_empty", format!("no {} within {} km of {}", cat_title.to_lowercase(), MAX_KM as u32, center.label))
                .with("category", category)
                .with("searched_within_km", MAX_KM as u32));
        }

        let mut elevation_sources = places.iter().filter_map(|row| row["elevation_source"].as_str());
        let elevation_source = elevation_sources.next().map(|first| {
            if elevation_sources.all(|source| source == first) { first } else { mapped_elevation_source(None) }
        }).map(str::to_owned);
        let has_hours = places.iter().any(|row| row.get("hours").is_some());
        let age = age_words(ctx.now, &region.meta.built_at);
        let mut out = Map::new();
        out.insert("category".into(), json!(category));
        out.insert("center".into(), json!(center.label));
        out.insert("ranked_by".into(), json!("distance"));
        out.insert("places".into(), Value::Array(places));
        out.insert("distance_note".into(), json!(DISTANCE_NOTE));
        if let Some(source) = elevation_source {
            out.insert("elevation_source".into(), json!(source));
        }
        if category == "lake" {
            out.insert("coverage_note".into(), json!("Very large lakes and reservoirs can be missing from this list."));
        }
        if has_hours {
            out.insert("hours_note".into(), json!(hours_note(age.as_deref())));
        }
        out.insert("map_region".into(), json!(region.meta.region_name));
        if let Some(age) = age {
            out.insert("map_region_age".into(), json!(age));
        }
        Ok(ToolOutput::Json(Value::Object(out)))
    }
}

fn town_rows(packs: &[Arc<Pack>], center: &crate::Center, limit: usize) -> Result<Vec<Value>, ToolError> {
    let mut towns = Vec::new();
    for pack in packs {
        let found = pack.localities_near(center.lat, center.lon, MAX_KM).map_err(|e| err(ToolError::INTERNAL, e.message))?;
        // Context rows have no stable place card until their tile arrives.
        towns.extend(found.into_iter().filter(|(town, _)| town.id > 0 && matches!(town.kind.as_str(), "city" | "town" | "village")));
    }
    towns.sort_by(|a, b| a.1.total_cmp(&b.1));
    let mut seen = HashSet::new();
    Ok(towns.into_iter().filter(|(town, _)| {
        center.origin_town.as_deref() != Some(town.source_id.as_str()) && seen.insert(town.source_id.clone())
    }).take(limit)
        .map(|(town, km)| {
            let mut row = Map::new();
            row.insert("address".into(), json!(format!("town:{}", town.source_id)));
            row.insert("name".into(), json!(town.name));
            row.insert("kind".into(), json!(town.kind));
            row.insert("kind_label".into(), json!(humanize(&town.kind)));
            if let Some(state) = town.state {
                row.insert("state".into(), json!(state));
            }
            if let Some(population) = town.population {
                row.insert("population".into(), json!(population));
            }
            row.insert("distance_mi".into(), json!(round_to(km_to_mi(km), 1)));
            row.insert("direction".into(), json!(compass8(bearing_deg(center.lat, center.lon, town.lat, town.lon))));
            if let Some(about) = crate::about::about_of(town.about.as_deref(), town.summary.as_deref()) {
                row.insert("about".into(), json!(about));
            }
            if let Some(wiki) = crate::about::wikipedia_of(town.wikipedia_title.as_deref()) {
                row.insert("wikipedia".into(), json!(wiki));
            }
            Value::Object(row)
        })
        .collect())
}

impl NearbyTool {
    /// `nearby` over one category of the user's points: the nearest within `MAX_KM`, nearest first (file order on a tie).
    /// The map region is named when an installed pack covers the centre; no pack is needed otherwise.
    fn run_user(&self, ctx: &ToolCtx, user: &dyn UserPoints, cat: &UserCategory, near: Option<&str>, limit: usize) -> Result<ToolOutput, ToolError> {
        let center = resolve_center(ctx, &self.packs, &*self.geo, near)?;
        let packs = self.packs.current();
        let region = packs
            .iter()
            .filter(|p| p.covers(center.lat, center.lon))
            .min_by(|a, b| a.meta.area().partial_cmp(&b.meta.area()).unwrap_or(std::cmp::Ordering::Equal));
        let mut found: Vec<(cache_tool::user::UserPoint, f64)> = user
            .points(&cat.id)
            .unwrap_or_default()
            .into_iter()
            .map(|p| {
                let km = haversine_km(center.lat, center.lon, p.lat, p.lon);
                (p, km)
            })
            .filter(|(_, km)| *km <= MAX_KM)
            .collect();
        found.sort_by(|a, b| a.1.partial_cmp(&b.1).unwrap_or(std::cmp::Ordering::Equal));
        found.truncate(limit);
        if found.is_empty() {
            return Err(err("nearby_empty", format!("no {} within {} km of {}", cat.plural, MAX_KM as u32, center.label))
                .with("category", cat.id.as_str())
                .with("searched_within_km", MAX_KM as u32));
        }
        let mut notes: Vec<(&'static str, &'static str)> = Vec::new();
        let places: Vec<Value> = found
            .into_iter()
            .map(|(p, km)| {
                let mut m = Map::new();
                m.insert("address".into(), json!(p.address));
                m.insert("name".into(), json!(p.name));
                m.insert("kind".into(), json!(p.kind));
                m.insert("kind_label".into(), json!(p.kind_label));
                if let Some(l) = p.locality.clone().or_else(|| self.geo.reverse(p.lat, p.lon).map(|t| t.name)) {
                    m.insert("locality".into(), json!(l));
                }
                m.insert("distance_mi".into(), json!(round_to(km_to_mi(km), 1)));
                m.insert("direction".into(), json!(compass8(bearing_deg(center.lat, center.lon, p.lat, p.lon))));
                for (k, v) in p.fields {
                    m.insert(k, v);
                }
                if let Some(n) = user.note(&p.kind) {
                    if !notes.contains(&n) {
                        notes.push(n);
                    }
                }
                Value::Object(m)
            })
            .collect();
        let mut out = Map::new();
        out.insert("category".into(), json!(cat.id));
        out.insert("center".into(), json!(center.label));
        out.insert("ranked_by".into(), json!("distance"));
        out.insert("places".into(), Value::Array(places));
        out.insert("distance_note".into(), json!(DISTANCE_NOTE));
        if let Some(region) = region {
            out.insert("map_region".into(), json!(region.meta.region_name));
            if let Some(age) = age_words(ctx.now, &region.meta.built_at) {
                out.insert("map_region_age".into(), json!(age));
            }
        }
        for (k, v) in notes {
            out.insert(k.into(), json!(v));
        }
        Ok(ToolOutput::Json(Value::Object(out)))
    }
}
