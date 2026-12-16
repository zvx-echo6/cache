//! Voice guidance landmarks (`cs_map_voice_notes`): for a route the core makes, the one place worth naming at each turn
//! ("after the Shell, turn left") and at the arrival ("just past the Shell"). The rules are code, not a model: see
//! `results/2026-12-12_10-40-00 - Landmarks design proposal/Report.html` section 3 and `Evidence/phase1/INTERFACE.md`.
//!
//! The selection is pure: it reads the route object (as `cs_map_route` writes it), the options, the kind table
//! supplied by the installed directions package and a [`NotePlaces`] (the places data; the search host plugs the places packs in).
//! It does no model work and no network.

use cache_offroad::grid::haversine_m;
use cache_offroad::valhalla::decode_polyline6;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};

/// Candidates for a turn: within this many metres of the junction, and within [`BIG_RADIUS_M`] for a kind that is seen from far.
pub const RADIUS_M: f64 = 60.0;
pub const BIG_RADIUS_M: f64 = 90.0;
/// A place must be within this of either road's line near the junction.
pub const ROAD_M: f64 = 35.0;
/// "At the corner": within this of the junction point, or of the road being turned onto near the junction (design 3.4).
pub const CORNER_M: f64 = 25.0;
/// How much of the road being turned onto counts as "near the junction" for "at".
const CORNER_SPAN_M: f64 = 60.0;
/// Two places spoken the same way within this of each other are not told apart.
pub const CLASH_M: f64 = 100.0;
/// A place needs this effective score.
pub const MIN_SCORE: i32 = 1;
/// Overture confidence needed.
pub const MIN_CONFIDENCE: f64 = 0.8;
/// How far back from the turn a note may be used (covers the near and the at-turn prompts of every travel mode).
const WINDOW_BEFORE_M: f64 = 400.0;
/// How much of each road is looked at around a junction.
const ROAD_SPAN_M: f64 = 120.0;
/// A place nearer to the route's end than this is the destination itself, not a landmark for it.
const DESTINATION_SELF_M: f64 = 15.0;
/// A place this close to the approach line has no side worth saying.
const SIDE_MIN_M: f64 = 4.0;

// ---- the kind table --------------------------------------------------------------------------------------------------

/// One row of the kind table (`data/kind-table.tsv`: kind_id, title, place_count, day, night, spoken, by_brand, own_name, check_place).
#[derive(Debug, Clone, PartialEq)]
pub struct Kind {
    pub title: String,
    pub day: i32,
    pub night: i32,
    /// The word said for the kind ("church"); empty when the kind has none.
    pub spoken: String,
    pub by_brand: bool,
    pub own_name: bool,
    pub check_place: bool,
}

pub fn parse_kinds(tsv: &str) -> HashMap<String, Kind> {
    let mut m = HashMap::new();
    for line in tsv.lines().skip(1) {
        let c: Vec<&str> = line.split('\t').collect();
        if c.len() < 9 || c[0].is_empty() {
            continue;
        }
        let (Ok(day), Ok(night)) = (c[3].trim().parse::<i32>(), c[4].trim().parse::<i32>()) else { continue };
        m.insert(
            c[0].to_string(),
            Kind { title: c[1].to_string(), day, night, spoken: c[5].trim().to_string(), by_brand: c[6].trim() == "true", own_name: c[7].trim() == "true", check_place: c[8].trim() == "true" },
        );
    }
    m
}

// ---- the places the selection reads ------------------------------------------------------------------------------------

/// A place as the selection sees it.
#[derive(Debug, Clone, PartialEq)]
pub struct NotePlace {
    /// `place:<source id>`.
    pub id: String,
    pub name: Option<String>,
    pub kind_id: Option<String>,
    pub lat: f64,
    pub lon: f64,
    pub confidence: Option<f64>,
    /// A chain place (the places data has the brand's item for it): spoken by its name alone.
    pub brand: bool,
    /// The OSM `opening_hours` text.
    pub hours: Option<String>,
    /// Elevation in metres when the data has one (the places data has none today).
    pub elevation_m: Option<f64>,
}

/// A town as the town notes see it: a point, with its kind (`city`, `town`, `village`, `hamlet`) and population when known.
#[derive(Debug, Clone, PartialEq)]
pub struct NoteTown {
    /// `loc:<source id>`.
    pub id: String,
    pub name: String,
    pub kind: String,
    pub lat: f64,
    pub lon: f64,
    pub population: Option<i64>,
}

/// What the per-place file (`landmark-places.tsv`, beside the places data) says about one place. It replaces the kind's way of
/// scoring and naming that place.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct PlaceOverride {
    /// Replaces the kind's day score; None keeps the kind's.
    pub day: Option<i32>,
    /// Replaces the kind's night score; None keeps the kind's.
    pub night: Option<i32>,
    /// The complete spoken phrase ("the church"). Empty: the place is never spoken, unless `brand` is set (then "the <brand>").
    pub phrase: String,
    /// A brand for a place the places data has none for; empty for none.
    pub brand: String,
}

/// The places data behind the selection.
pub trait NotePlaces {
    /// A kind's scores and spoken name from this device's directions package.
    fn kind(&self, _id: &str) -> Option<&Kind> {
        None
    }
    /// Every place within `radius_m` of the point.
    fn near(&self, lat: f64, lon: f64, radius_m: f64) -> Vec<NotePlace>;
    /// Whether a place with these hours is open at Unix time `t` (its own local time); None when that cannot be said exactly.
    fn open_at(&self, hours: &str, lat: f64, lon: f64, t: i64) -> Option<bool>;
    /// The per-place file's row for a place id (`place:<source id>`); None when the file is absent or has no row for it.
    fn landmark(&self, _place_id: &str) -> Option<PlaceOverride> {
        None
    }
    /// Every place of one of these kinds within `radius_m` of the point (the scenery notes: passes, peaks, water). The default
    /// filters [`NotePlaces::near`]; the places data answers it with a kind query, so a wide circle stays cheap.
    fn near_of_kinds(&self, lat: f64, lon: f64, radius_m: f64, kinds: &[&str]) -> Vec<NotePlace> {
        self.near(lat, lon, radius_m).into_iter().filter(|p| p.kind_id.as_deref().is_some_and(|k| kinds.contains(&k))).collect()
    }
    /// The towns, villages and hamlets within `radius_m` of the point (points: the data has no town areas). None by default.
    fn towns_near(&self, _lat: f64, _lon: f64, _radius_m: f64) -> Vec<NoteTown> {
        Vec::new()
    }
}

// ---- the sun -----------------------------------------------------------------------------------------------------------

/// The sun's height above the horizon in degrees at a position and Unix time (plain arithmetic: mean longitude and anomaly,
/// ecliptic longitude, right ascension and declination, sidereal time; good to a few hundredths of a degree).
pub fn sun_elevation_deg(lat: f64, lon: f64, t: i64) -> f64 {
    let n = t as f64 / 86_400.0 + 2_440_587.5 - 2_451_545.0;
    let l = (280.460 + 0.985_647_4 * n).rem_euclid(360.0);
    let g = (357.528 + 0.985_600_3 * n).rem_euclid(360.0).to_radians();
    let lam = (l + 1.915 * g.sin() + 0.020 * (2.0 * g).sin()).to_radians();
    let eps = (23.439 - 0.000_000_4 * n).to_radians();
    let ra = (eps.cos() * lam.sin()).atan2(lam.cos());
    let dec = (eps.sin() * lam.sin()).asin();
    let gmst = (18.697_374_558 + 24.065_709_824_419_08 * n).rem_euclid(24.0) * 15.0;
    let ha = (gmst + lon).to_radians() - ra;
    let phi = lat.to_radians();
    (phi.sin() * dec.sin() + phi.cos() * dec.cos() * ha.cos()).asin().to_degrees()
}

/// The sun is above the horizon (its upper edge, with refraction: -0.833 degrees).
pub fn is_daylight(lat: f64, lon: f64, t: i64) -> bool {
    sun_elevation_deg(lat, lon, t) > -0.833
}

// ---- plane geometry around a junction ----------------------------------------------------------------------------------

pub(crate) type P = (f64, f64);

/// Metres east and north of an origin.
pub(crate) struct Local {
    pub(crate) lat0: f64,
    pub(crate) lon0: f64,
    kx: f64,
}

impl Local {
    pub(crate) fn new(lat0: f64, lon0: f64) -> Local {
        Local { lat0, lon0, kx: lat0.to_radians().cos() }
    }
    pub(crate) fn xy(&self, lat: f64, lon: f64) -> P {
        const R: f64 = 6_371_008.8;
        ((lon - self.lon0).to_radians() * self.kx * R, (lat - self.lat0).to_radians() * R)
    }
}

fn seg_dist(p: P, a: P, b: P) -> f64 {
    let (dx, dy) = (b.0 - a.0, b.1 - a.1);
    let len2 = dx * dx + dy * dy;
    let t = if len2 <= 0.0 { 0.0 } else { (((p.0 - a.0) * dx + (p.1 - a.1) * dy) / len2).clamp(0.0, 1.0) };
    ((p.0 - a.0 - t * dx).hypot(p.1 - a.1 - t * dy)).abs()
}

/// The first `max_m` metres of a line.
fn first_metres(line: &[P], max_m: f64) -> Vec<P> {
    let mut out: Vec<P> = Vec::new();
    let mut used = 0.0;
    for p in line {
        if let Some(last) = out.last() {
            let seg = (p.0 - last.0).hypot(p.1 - last.1);
            if used + seg > max_m {
                let f = (max_m - used) / seg;
                out.push((last.0 + f * (p.0 - last.0), last.1 + f * (p.1 - last.1)));
                return out;
            }
            used += seg;
        }
        out.push(*p);
    }
    out
}

fn poly_dist(p: P, line: &[P]) -> f64 {
    match line.len() {
        0 => f64::INFINITY,
        1 => (p.0 - line[0].0).hypot(p.1 - line[0].1),
        _ => line.windows(2).map(|w| seg_dist(p, w[0], w[1])).fold(f64::INFINITY, f64::min),
    }
}

/// The point `d` metres along the route (`cum` is the distance of each point from the start).
fn point_at(pts: &[P], cum: &[f64], d: f64) -> P {
    let d = d.clamp(0.0, *cum.last().unwrap_or(&0.0));
    let i = cum.partition_point(|c| *c <= d).saturating_sub(1).min(pts.len().saturating_sub(2));
    let span = cum[i + 1] - cum[i];
    let f = if span <= 0.0 { 0.0 } else { (d - cum[i]) / span };
    (pts[i].0 + f * (pts[i + 1].0 - pts[i].0), pts[i].1 + f * (pts[i + 1].1 - pts[i].1))
}

// ---- the selection -----------------------------------------------------------------------------------------------------

/// How the place stands to the junction.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Rel {
    At,
    After,
    Before,
    Past,
}

impl Rel {
    fn name(self) -> &'static str {
        match self {
            Rel::At => "at",
            Rel::After => "after",
            Rel::Before => "before",
            Rel::Past => "past",
        }
    }
    fn rank(self) -> u8 {
        match self {
            Rel::At => 0,
            Rel::After => 1,
            Rel::Before => 2,
            Rel::Past => 3,
        }
    }
}

/// A place that can be spoken, with what it is worth at the time and place of the note.
struct Cand<'a> {
    place: &'a NotePlace,
    /// Seen from far (day score 3): looked for within [`BIG_RADIUS_M`].
    big: bool,
    phrase: String,
    /// The selected name within the phrase, as half-open UTF-16 offsets.
    spoken_name: Option<(usize, usize)>,
    branded: bool,
    /// The brand the per-place file filled in for a place that had none.
    brand_fill: Option<String>,
    score: i32,
    xy: P,
}

/// Words said for a name: "the Shell", not "the The Shell".
fn the(name: &str) -> String {
    let n = name.trim();
    let rest = if n.len() > 4 && n.get(..4).is_some_and(|prefix| prefix.eq_ignore_ascii_case("the ")) { n[4..].trim_start() } else { n };
    format!("the {rest}")
}

fn words(s: &str) -> usize {
    s.split_whitespace().count()
}

type Wording = (String, Option<(usize, usize)>);

fn named_phrase(name: &str) -> Wording {
    let phrase = the(name);
    let end = phrase.encode_utf16().count();
    (phrase, Some((4, end)))
}

/// An authored phrase can include an actual name or brand and ordinary words.
/// Attribute only a unique, whole occurrence of a value supplied for this place.
fn authored_name<'a>(phrase: &str, names: impl IntoIterator<Item = Option<&'a str>>) -> Option<(usize, usize)> {
    let word = |c: char| c.is_alphanumeric() || c == '_' || c == '\'' || c == '’';
    let mut matches = Vec::new();
    for name in names.into_iter().flatten() {
        let name = name.trim();
        if name.is_empty() {
            continue;
        }
        let mut occurrences = phrase.match_indices(name).filter(|(at, _)| {
            !phrase[..*at].chars().next_back().is_some_and(word) && !phrase[*at + name.len()..].chars().next().is_some_and(word)
        });
        if let Some((at, _)) = occurrences.next() {
            if occurrences.next().is_none() {
                matches.push((at, name.len()));
            }
        }
    }
    let (start, len) = matches.into_iter().max_by_key(|&(_, len)| len)?;
    Some((phrase[..start].encode_utf16().count(), phrase[..start + len].encode_utf16().count()))
}

/// What to say for a place: a chain by its name (up to 3 words), a kind that is known by its own name (up to 4 words) by
/// the name, anything else by the kind's word. A one-off business name is never said. None: nothing to say.
fn phrase_of(p: &NotePlace, k: &Kind) -> Option<Wording> {
    let name = p.name.as_deref().map(str::trim).filter(|n| !n.is_empty());
    if p.brand {
        if let Some(n) = name.filter(|n| words(n) <= 3) {
            return Some(named_phrase(n));
        }
    } else if k.own_name {
        if let Some(n) = name.filter(|n| words(n) <= 4) {
            return Some(named_phrase(n));
        }
    }
    if k.spoken.is_empty() {
        None
    } else {
        Some((format!("the {}", k.spoken), None))
    }
}

/// Everything a selection needs to know about the moment and the places.
struct Ctx<'a> {
    places: &'a dyn NotePlaces,
    /// Unix time the traveller reaches the point.
    t: i64,
    night: bool,
}

impl Ctx<'_> {
    /// The speakable form of a place now, or why it is not: no kind, no words, too little confidence. (The score is judged by
    /// the caller.) A place the per-place file has a row for takes its scores and words from the row.
    fn cand<'a>(&self, p: &'a NotePlace, local: &Local) -> Result<Cand<'a>, &'static str> {
        let kind = p.kind_id.as_deref().and_then(|k| self.places.kind(k));
        let ov = self.places.landmark(&p.id);
        let ((phrase, spoken_name), day, night, brand_fill) = match &ov {
            Some(o) => {
                let (day, night) = (o.day.or(kind.map(|k| k.day)), o.night.or(kind.map(|k| k.night)));
                let (Some(day), Some(night)) = (day, night) else { return Err("no kind") };
                if p.confidence.is_some_and(|c| c < MIN_CONFIDENCE) {
                    return Err("confidence below 0.8");
                }
                let fill = Some(o.brand.trim().to_string()).filter(|b| !b.is_empty() && !p.brand);
                let phrase = if !o.phrase.trim().is_empty() {
                    let text = o.phrase.trim();
                    (text.to_string(), authored_name(text, [p.name.as_deref(), fill.as_deref()]))
                } else {
                    match fill.as_deref().filter(|b| words(b) <= 3) {
                        Some(b) => named_phrase(b),
                        None => return Err("silenced by the per-place file"),
                    }
                };
                (phrase, day, night, fill)
            }
            None => {
                let kind = kind.ok_or("no kind")?;
                if p.confidence.is_some_and(|c| c < MIN_CONFIDENCE) {
                    return Err("confidence below 0.8");
                }
                (phrase_of(p, kind).ok_or("nothing to say")?, kind.day, kind.night, None)
            }
        };
        let mut score = if self.night { night } else { day };
        if self.night && p.hours.as_deref().is_some_and(|h| self.places.open_at(h, p.lat, p.lon, self.t) == Some(false)) {
            score -= 1;
        }
        Ok(Cand { place: p, big: day == 3, phrase, spoken_name, branded: p.brand || brand_fill.is_some(), brand_fill, score, xy: local.xy(p.lat, p.lon) })
    }
}

/// Another speakable place within [`CLASH_M`] of the candidate that is spoken with the same words, so the traveller could
/// not tell which is meant. A far-side candidate whose side is said is told apart from a place on the other side.
fn clashes(c: &Cand, all: &[Cand], side_said: &dyn Fn(P) -> Option<i32>) -> bool {
    all.iter().any(|o| {
        if std::ptr::eq(o.place, c.place) || !o.phrase.eq_ignore_ascii_case(&c.phrase) {
            return false;
        }
        if haversine_m(o.place.lat, o.place.lon, c.place.lat, c.place.lon) > CLASH_M {
            return false;
        }
        // "the Shell on your left" is told apart from a Shell on the turn side; any other pair is not
        !matches!((side_said(c.xy), side_said(o.xy)), (Some(_), None))
    })
}

fn is_turn(t: &str) -> bool {
    matches!(t, "left" | "right" | "sharp_left" | "sharp_right" | "slight_left" | "slight_right")
}

fn place_json(c: &Cand) -> Value {
    let p = c.place;
    let brand = if p.brand { p.name.clone() } else { c.brand_fill.clone() };
    json!({"id": p.id, "name": p.name, "kind_id": p.kind_id, "brand": brand, "lat": p.lat, "lon": p.lon})
}

fn num(v: &Value, k: &str) -> Option<f64> {
    v.get(k).and_then(Value::as_f64)
}

/// The route's points and distances, as the rest of the selection reads them.
pub(crate) struct Line {
    pub(crate) pts: Vec<(f64, f64)>,
    pub(crate) cum: Vec<f64>,
}

/// Why a turn got no landmark: the reason, and the nearest place that was turned down (debug).
struct NoLm {
    reason: String,
    nearest: Option<Value>,
}

impl NoLm {
    fn plain(reason: &str) -> NoLm {
        NoLm { reason: reason.to_string(), nearest: None }
    }
}

/// `map_voice_notes`: `{"route": <route object>, "options": {"depart_epoch_s", "travel", "hidden_place_ids"}}` to
/// `{"version": 1, "notes": [...], "no_landmark": [...]}` (INTERFACE.md, INTERFACE-2.md). A route that is not a road route, or
/// has no geometry, gets no notes. Without road attributes the road notes that need them (speed drops, pavement, bridges) are left out.
pub fn voice_notes(req: &Value, places: &dyn NotePlaces) -> Result<Value, String> {
    voice_notes_with(req, places, &crate::roadnotes::NoRoadAttrs)
}

/// [`voice_notes`] with the road attributes along the route (the route engine's own edges).
pub fn voice_notes_with(req: &Value, places: &dyn NotePlaces, roads: &dyn crate::roadnotes::RoadAttrs) -> Result<Value, String> {
    let route = req.get("route").filter(|r| r.is_object()).ok_or("route: required (the route object of the route operation)")?;
    let opt = req.get("options").cloned().unwrap_or(Value::Null);
    let depart = opt.get("depart_epoch_s").and_then(Value::as_i64).ok_or("options.depart_epoch_s: required (Unix seconds)")?;
    let travel = opt.get("travel").and_then(Value::as_str).unwrap_or("drive");
    let hidden: HashSet<String> = opt
        .get("hidden_place_ids")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(Value::as_str).map(|s| s.strip_prefix("place:").unwrap_or(s).to_string()).collect())
        .unwrap_or_default();
    let mut notes: Vec<Value> = Vec::new();
    let mut no_landmark: Vec<Value> = Vec::new();
    // Landmarks are for roads: an off-road route (and the legs of one) has other wording.
    let landmarks = !travel.starts_with("offroad");
    let geometry = route.get("geometry").and_then(Value::as_str);
    if landmarks && geometry.is_none() {
        return Err("route.geometry: required".into());
    }
    let mans: &[Value] = match route.get("maneuvers").and_then(Value::as_array) {
        Some(m) => m,
        None if landmarks => return Err("route.maneuvers: required".into()),
        None => &[],
    };
    let pts = geometry.map(decode_polyline6).unwrap_or_default();
    if pts.len() >= 2 {
        let mut cum = Vec::with_capacity(pts.len());
        let mut d = 0.0;
        for (i, p) in pts.iter().enumerate() {
            if i > 0 {
                d += haversine_m(pts[i - 1].0, pts[i - 1].1, p.0, p.1);
            }
            cum.push(d);
        }
        let line = Line { pts, cum };
        // when each maneuver is reached: the durations of the ones before it
        let mut at_s = Vec::with_capacity(mans.len());
        let mut acc = 0.0;
        for m in mans {
            at_s.push(acc);
            acc += num(m, "duration_s").unwrap_or(0.0);
        }
        if landmarks {
            let sel = Selector { line: &line, places, depart, hidden: &hidden };
            for (i, m) in mans.iter().enumerate() {
                let ty = m.get("type").and_then(Value::as_str).unwrap_or("");
                if m.get("kind").and_then(Value::as_str).is_some_and(|k| k != "road") {
                    continue;
                }
                let idx = m.get("index").and_then(Value::as_u64).unwrap_or(i as u64);
                let begin = m.get("begin_index").and_then(Value::as_u64).map(|b| b as usize).unwrap_or(usize::MAX);
                if begin >= line.pts.len() {
                    continue;
                }
                if is_turn(ty) {
                    match sel.turn(idx, begin, ty, at_s[i]) {
                        Ok(n) => notes.push(n),
                        Err(no) => {
                            let mut e = json!({"maneuver_index": idx, "reason": no.reason});
                            if let Some(n) = no.nearest {
                                e["nearest"] = n;
                            }
                            no_landmark.push(e);
                        }
                    }
                } else if ty.starts_with("destination") && i + 1 == mans.len() {
                    let to_id = route.get("to").and_then(|t| t.get("id")).and_then(Value::as_str).map(|s| s.strip_prefix("place:").unwrap_or(s).to_string());
                    if let Some(n) = sel.arrival(idx, begin, at_s[i], to_id.as_deref()) {
                        notes.push(n);
                    }
                }
            }
        }
        notes.extend(crate::roadnotes::road_notes(route, mans, &at_s, &line, places, roads, travel, &hidden));
    }
    Ok(json!({"version": 1, "notes": notes, "no_landmark": no_landmark}))
}

struct Selector<'a> {
    line: &'a Line,
    places: &'a dyn NotePlaces,
    depart: i64,
    hidden: &'a HashSet<String>,
}

impl Selector<'_> {
    fn hidden(&self, p: &NotePlace) -> bool {
        self.hidden.contains(p.id.strip_prefix("place:").unwrap_or(&p.id))
    }

    /// The road geometry at a route point: the road before it (up to [`ROAD_SPAN_M`]), the road after it, and the direction
    /// the traveller arrives in, all in metres around the point. None at the very start of the route.
    fn roads(&self, begin: usize, local: &Local) -> Option<(Vec<P>, Vec<P>, P)> {
        let (pts, cum) = (&self.line.pts, &self.line.cum);
        let at = cum[begin];
        if at < 3.0 {
            return None;
        }
        let xy = |i: usize| local.xy(pts[i].0, pts[i].1);
        let mut before: Vec<P> = Vec::new();
        let mut i = begin;
        loop {
            before.push(xy(i));
            if i == 0 || at - cum[i] >= ROAD_SPAN_M {
                break;
            }
            i -= 1;
        }
        before.reverse();
        let mut after: Vec<P> = Vec::new();
        let mut j = begin;
        loop {
            after.push(xy(j));
            if j + 1 >= pts.len() || cum[j] - at >= ROAD_SPAN_M {
                break;
            }
            j += 1;
        }
        // the direction of arrival, over the last 30 m
        let b = point_at(pts, cum, at - 30.0);
        let back = local.xy(b.0, b.1);
        let (ux, uy) = (-back.0, -back.1);
        let len = ux.hypot(uy);
        if len < 1.0 {
            return None;
        }
        Some((before, after, (ux / len, uy / len)))
    }

    fn ctx(&self, at_s: f64, lat: f64, lon: f64) -> Ctx<'_> {
        let t = self.depart + at_s.round() as i64;
        Ctx { places: self.places, t, night: !is_daylight(lat, lon, t) }
    }

    /// The landmark of a turn, or why there is none.
    fn turn(&self, idx: u64, begin: usize, ty: &str, at_s: f64) -> Result<Value, NoLm> {
        let (jlat, jlon) = self.line.pts[begin];
        let local = Local::new(jlat, jlon);
        let Some((before, after, u)) = self.roads(begin, &local) else { return Err(NoLm::plain("no road geometry at the junction")) };
        let ahead: Vec<P> = vec![(0.0, 0.0), (u.0 * 60.0, u.1 * 60.0)];
        let corner = first_metres(&after, CORNER_SPAN_M);
        let ctx = self.ctx(at_s, jlat, jlon);
        let turn_side = if ty.ends_with("left") { 1 } else { -1 };
        // left of the way of travel is positive
        let lateral = |p: P| u.0 * p.1 - u.1 * p.0;
        let side_of = |p: P| -> Option<i32> {
            let l = lateral(p);
            if l.abs() < SIDE_MIN_M {
                None
            } else if l > 0.0 {
                Some(1)
            } else {
                Some(-1)
            }
        };
        // a far-side place's side is said; a turn-side place's is not
        let said = |p: P| side_of(p).filter(|s| *s != turn_side);
        let all = self.places.near(jlat, jlon, BIG_RADIUS_M + CLASH_M);
        // every place turned down, with its distance from the junction and why (the nearest one is the debug reason)
        let mut rejected: Vec<(f64, &NotePlace, &'static str)> = Vec::new();
        let mut cands: Vec<Cand> = Vec::new();
        for p in &all {
            match ctx.cand(p, &local) {
                Ok(c) => cands.push(c),
                Err(why) => {
                    let xy = local.xy(p.lat, p.lon);
                    rejected.push((xy.0.hypot(xy.1), p, why));
                }
            }
        }
        let mut best: Option<(&Cand, Rel)> = None;
        let mut best_key: Option<(i32, bool, u8, i64, bool)> = None;
        for c in &cands {
            let dj = c.xy.0.hypot(c.xy.1);
            if self.hidden(c.place) {
                rejected.push((dj, c.place, "hidden"));
                continue;
            }
            if c.score < MIN_SCORE {
                rejected.push((dj, c.place, "below score 1"));
                continue;
            }
            let radius = if c.big { BIG_RADIUS_M } else { RADIUS_M };
            if dj > radius {
                rejected.push((dj, c.place, "outside radius"));
                continue;
            }
            let (d1, d2, d3) = (poly_dist(c.xy, &before), poly_dist(c.xy, &ahead), poly_dist(c.xy, &after));
            if d1.min(d2).min(d3) > ROAD_M {
                rejected.push((dj, c.place, "off the road"));
                continue;
            }
            let rel = if dj <= CORNER_M || poly_dist(c.xy, &corner) <= CORNER_M {
                Rel::At
            } else if d1 <= d2 && d1 <= d3 {
                Rel::After
            } else if d2 <= d3 {
                // just past the junction on the road being left: only a place that stands out
                if c.score < 3 {
                    rejected.push((dj, c.place, "before needs score 3"));
                    continue;
                }
                Rel::Before
            } else {
                // on the road being turned onto: seen only after the turn
                rejected.push((dj, c.place, "on the road turned onto"));
                continue;
            };
            if clashes(c, &cands, &said) {
                rejected.push((dj, c.place, "clash"));
                continue;
            }
            // highest score, then the turn side, then at / after / before, then nearer, then a chain
            let far = said(c.xy).is_some();
            let key = (-c.score, far, rel.rank(), (dj * 10.0).round() as i64, !c.branded);
            if best_key.as_ref().is_none_or(|b| key < *b) {
                best_key = Some(key);
                best = Some((c, rel));
            }
        }
        let Some((c, rel)) = best else {
            let near = rejected.iter().filter(|r| r.0 <= BIG_RADIUS_M).min_by(|a, b| a.0.total_cmp(&b.0));
            return Err(match near {
                None => NoLm::plain("no candidate within 60 m"),
                Some((d, p, why)) => NoLm {
                    reason: why.to_string(),
                    nearest: Some(json!({"id": p.id, "name": p.name, "kind_id": p.kind_id, "dist_m": (d * 10.0).round() / 10.0})),
                },
            });
        };
        let at_m = self.line.cum[begin];
        Ok(json!({
            "id": format!("lm:{idx}"),
            "kind": "turn_landmark",
            "maneuver_index": idx,
            "priority": 1,
            "from_m": (at_m - WINDOW_BEFORE_M).max(0.0).round(),
            "to_m": at_m.round(),
            "phrase": c.phrase,
            "spoken_name": c.spoken_name,
            "relation": rel.name(),
            "side": said(c.xy).map(|s| if s > 0 { "left" } else { "right" }),
            "daylight": !ctx.night,
            "place": place_json(c),
        }))
    }

    /// The landmark of the arrival ("just past the Shell"), or None: a place the traveller passes just before the end.
    fn arrival(&self, idx: u64, begin: usize, at_s: f64, to_id: Option<&str>) -> Option<Value> {
        let (dlat, dlon) = self.line.pts[begin];
        let local = Local::new(dlat, dlon);
        let (before, _after, u) = self.roads(begin, &local)?;
        let ctx = self.ctx(at_s, dlat, dlon);
        let all = self.places.near(dlat, dlon, BIG_RADIUS_M + CLASH_M);
        let cands: Vec<Cand> = all.iter().filter_map(|p| ctx.cand(p, &local).ok()).collect();
        let said = |_: P| -> Option<i32> { None };
        let mut best: Option<&Cand> = None;
        let mut best_key: Option<(i32, i64, bool)> = None;
        for c in &cands {
            if self.hidden(c.place) || c.score < MIN_SCORE || to_id.is_some_and(|t| c.place.id.strip_prefix("place:").unwrap_or(&c.place.id) == t) {
                continue;
            }
            let radius = if c.big { BIG_RADIUS_M } else { RADIUS_M };
            let dd = c.xy.0.hypot(c.xy.1);
            // the destination is just past it: it stands before the end, along the way the traveller came
            let along = c.xy.0 * u.0 + c.xy.1 * u.1;
            if dd > radius || dd < DESTINATION_SELF_M || along >= 0.0 || poly_dist(c.xy, &before) > ROAD_M {
                continue;
            }
            if clashes(c, &cands, &said) {
                continue;
            }
            let key = (-c.score, (dd * 10.0).round() as i64, !c.branded);
            if best_key.as_ref().is_none_or(|b| key < *b) {
                best_key = Some(key);
                best = Some(c);
            }
        }
        let c = best?;
        let at_m = self.line.cum[begin];
        Some(json!({
            "id": format!("lm:{idx}"),
            "kind": "arrival_landmark",
            "maneuver_index": idx,
            "priority": 2,
            "from_m": (at_m - WINDOW_BEFORE_M).max(0.0).round(),
            "to_m": at_m.round(),
            "phrase": c.phrase,
            "spoken_name": c.spoken_name,
            "relation": Rel::Past.name(),
            "side": Value::Null,
            "daylight": !ctx.night,
            "place": place_json(c),
        }))
    }
}
