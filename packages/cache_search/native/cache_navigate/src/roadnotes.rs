//! Road notes for voice guidance phases 2 and 3: curves and winding-road sections, speed-limit drops, road changes (a bridge,
//! the pavement ending), towns and scenery, all read from the route's own geometry, the road attributes along it and the places
//! data. The rules are code, not a model, and the module is pure: it writes JSON notes for `map_voice_notes` and decides only
//! WHAT is true along the road. What is said, when, and in what words stays in the app (see `Evidence/phase2/INTERFACE-2.md`).
//!
//! Where a number comes from: the curve method is the co-pilot sample's (`Evidence/copilot-sample/main.rs`, design 3.1): the
//! route line resampled every 10 m, a 3-point circle with 25 m arms (a 50 m window) for the radius and one with 15 m arms for the
//! fine radius, same-direction stretches tighter than 400 m joined into one curve, kept when they turn at least 10 degrees over
//! at least 20 m. Every threshold below is named, with the design section it comes from.

use crate::voice::{Line, Local, NotePlace, NotePlaces, NoteTown};
use cache_offroad::grid::haversine_m;
use cache_offroad::valhalla::{decode_polyline6, encode_polyline6, Valhalla};
use serde_json::{json, Map, Value};
use std::collections::HashSet;

// ---- the curve method (design 3.1, 3.2, 3A) -----------------------------------------------------------------------------

/// The route is resampled at this spacing.
pub const RESAMPLE_M: f64 = 10.0;
/// Arm of the 3-point circle for the radius (a 50 m window) and for the fine radius.
const ARM_M: f64 = 25.0;
const FINE_ARM_M: f64 = 15.0;
/// A stretch is a curve while its radius is under this (curvature over 1/400).
const CURVE_RADIUS_M: f64 = 400.0;
/// A curve turns at least this much, over at least [`MIN_LENGTH_M`].
const MIN_ANGLE_DEG: f64 = 10.0;
const MIN_LENGTH_M: f64 = 20.0;
/// Two curves of the same direction with at most this many resample steps between them are one.
const BRIDGE_STEPS: usize = 3;
/// A hairpin turns more than this.
pub const HAIRPIN_DEG: f64 = 150.0;
/// The next curve starts within this: chained (Co-pilot "then").
pub const CHAIN_M: f64 = 100.0;
/// The next curve starts within this of this one's end: "into" (Rally).
pub const INTO_M: f64 = 30.0;
/// Rally gives a distance call for a straight up to this long; past it the notes stand alone.
pub const LINK_MAX_M: f64 = 300.0;
/// A curve starting within this of a maneuver is part of the turn and is not a note (design 3.1).
pub const MANEUVER_CLEAR_M: f64 = 100.0;
/// "Long" (Rally): this length or longer, or this much turning or more.
const LONG_LENGTH_M: f64 = 200.0;
const LONG_ANGLE_DEG: f64 = 100.0;
/// Trend: last third of the curvature over the first third.
const TIGHTENS_RATIO: f64 = 1.25;
const OPENS_RATIO: f64 = 0.8;
/// Under this arc length the Rally number reads the tighter of the two radii (design 3A.1).
const SHORT_ARC_M: f64 = 100.0;
/// The comfortable speed for a radius is the square root of this times the radius (design 3.1).
const COMFORT_ACCEL_MPS2: f64 = 3.0;
/// A curve is called when its comfortable speed is this far under the limit (5 mph).
const CALL_MARGIN_KPH: f64 = 5.0 * 1.609_344;
/// Sections (design 3.2): this many hairpins, or this many called curves, within [`SECTION_SPAN_M`].
pub const HAIRPIN_SECTION_MIN: usize = 2;
pub const WINDING_SECTION_MIN: usize = 6;
pub const SECTION_SPAN_M: f64 = 3000.0;

// ---- the other notes ---------------------------------------------------------------------------------------------------

/// A speed-limit drop of this much or more is a note (decision 16: 10 mph, 16 km/h).
pub const SPEED_DROP_KPH: f64 = 16.0;
/// A town is called out after this much rural driving (design 3.4).
pub const RURAL_S: f64 = 900.0;
/// Speed used for the clock when a route says nothing about its time.
const FALLBACK_MPS: f64 = 25.0;
/// How far from the route a pass, a lake and a river count (Report 6.1); a peak's distance is [`PEAK_CAR_M`] and [`PEAK_FOOT_M`].
const PASS_M: f64 = 100.0;
const LAKE_M: f64 = 500.0;
const RIVER_M: f64 = 300.0;
pub const PEAK_CAR_M: f64 = 15_000.0;
pub const PEAK_FOOT_M: f64 = 8_000.0;
/// A peak is "ahead" within this of the direction of travel.
const AHEAD_DEG: f64 = 45.0;
/// A feature this close to the line has no side worth saying.
const SIDE_MIN_M: f64 = 4.0;
/// The same name of the same sort within this of each other along the route is one feature.
const SAME_FEATURE_M: f64 = 2000.0;
/// Until the places data has relief: at most this many peak candidates per [PEAK_BUCKET_M] of route, nearest first.
const PEAKS_PER_BUCKET: usize = 3;
const PEAK_BUCKET_M: f64 = 10_000.0;

const PASS_KINDS: &[&str] = &["mountain_pass", "saddle"];
const PEAK_KINDS: &[&str] = &["peak", "mountain", "volcano"];
const WATER_KINDS: &[&str] = &["lake", "water_body", "river"];

// ---- road attributes ---------------------------------------------------------------------------------------------------

/// What the route engine knows of one edge of the route. `begin` and `end` are indices into the route's geometry.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct EdgeAttr {
    pub begin: usize,
    pub end: usize,
    /// Posted limit in km/h; None where the tiles have none.
    pub speed_limit_kph: Option<f64>,
    pub road_class: Option<String>,
    pub surface: Option<String>,
    pub bridge: bool,
    pub tunnel: bool,
    /// Valhalla's lane count (lanes per direction on ordinary roads: it cannot tell a one-lane bridge from a two-lane one).
    pub lane_count: Option<i64>,
}

/// The road attributes along a route (the route engine's own edges).
pub trait RoadAttrs {
    /// The edges along the road stretches of a route: `pts` are the route's points, `ranges` the (first, last) point index of
    /// each road stretch, `cuts` the point indices where a long stretch may be split (the maneuvers). Empty when unknown.
    fn edges(&self, pts: &[(f64, f64)], ranges: &[(usize, usize)], cuts: &[usize]) -> Vec<EdgeAttr>;
}

/// No road attributes: the notes that need them are left out.
pub struct NoRoadAttrs;

impl RoadAttrs for NoRoadAttrs {
    fn edges(&self, _: &[(f64, f64)], _: &[(usize, usize)], _: &[usize]) -> Vec<EdgeAttr> {
        Vec::new()
    }
}

impl RoadAttrs for crate::NavCore {
    fn edges(&self, pts: &[(f64, f64)], ranges: &[(usize, usize)], cuts: &[usize]) -> Vec<EdgeAttr> {
        match self.valhalla() {
            Ok(v) => edges_with(&*v, pts, ranges, cuts),
            Err(_) => Vec::new(),
        }
    }
}

/// Most points one `trace_attributes` call is given.
const MAX_TRACE_POINTS: usize = 12_000;

/// The edges of the road stretches by `trace_attributes` on the route's own shape with `edge_walk`. A stretch whose answer does
/// not line up with the shape it was asked about (another point count) is left out, never guessed.
pub fn edges_with(v: &dyn Valhalla, pts: &[(f64, f64)], ranges: &[(usize, usize)], cuts: &[usize]) -> Vec<EdgeAttr> {
    let mut out: Vec<EdgeAttr> = Vec::new();
    for &(a, b) in ranges {
        let b = b.min(pts.len().saturating_sub(1));
        let mut start = a;
        while start < b {
            let mut end = b;
            if end - start + 1 > MAX_TRACE_POINTS {
                let limit = start + MAX_TRACE_POINTS - 1;
                end = cuts.iter().copied().filter(|&c| c > start && c <= limit).max().unwrap_or(limit);
            }
            let slice = &pts[start..=end];
            if let Ok(t) = v.trace_route(&encode_polyline6(slice)) {
                let lined_up = t.shape.as_deref().map(|s| decode_polyline6(s).len() == slice.len()).unwrap_or(false);
                if lined_up {
                    for e in &t.edges {
                        let (Some(bi), Some(ei)) = (e.begin_shape_index, e.end_shape_index) else { continue };
                        if bi < 0 || ei <= bi || ei as usize >= slice.len() {
                            continue;
                        }
                        out.push(EdgeAttr {
                            begin: start + bi as usize,
                            end: start + ei as usize,
                            speed_limit_kph: e.speed_limit_kph.filter(|k| *k > 0.0),
                            road_class: e.road_class.clone(),
                            surface: e.surface.clone(),
                            bridge: e.bridge.unwrap_or(false),
                            tunnel: e.tunnel.unwrap_or(false),
                            lane_count: e.lane_count,
                        });
                    }
                }
            }
            start = end;
        }
    }
    out.sort_by_key(|e| e.begin);
    out
}

/// The road class's default limit where none is posted (the co-pilot sample's table, km/h).
pub fn default_limit_kph(class: &str) -> Option<f64> {
    Some(match class {
        "motorway" => 105.0,
        "trunk" => 90.0,
        "primary" => 70.0,
        "secondary" => 60.0,
        "tertiary" => 50.0,
        "unclassified" | "residential" | "service_other" => 40.0,
        _ => return None,
    })
}

fn is_paved(surface: &str) -> bool {
    matches!(surface, "paved_smooth" | "paved" | "paved_rough")
}

fn is_unpaved(surface: &str) -> bool {
    matches!(surface, "compacted" | "dirt" | "gravel" | "path")
}

// ---- curves -------------------------------------------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Trend {
    Tightens,
    Opens,
    Constant,
}

/// One curve of the route.
#[derive(Debug, Clone, PartialEq)]
pub struct Curve {
    /// Start, in metres along the route, and length.
    pub s0: f64,
    pub len: f64,
    pub left: bool,
    /// Minimum radius from the 50 m window (exact for arcs of 50 m or more, too large for tighter short ones).
    pub radius_m: f64,
    /// Minimum radius from the 15 m-arm circle (noisier).
    pub fine_radius_m: Option<f64>,
    /// Net heading change.
    pub angle_deg: f64,
    pub trend: Trend,
}

impl Curve {
    pub fn hairpin(&self) -> bool {
        self.angle_deg > HAIRPIN_DEG
    }
    pub fn end(&self) -> f64 {
        self.s0 + self.len
    }
    /// The radius the Rally number reads: the 50 m radius, or for an arc under 100 m the tighter of the two (design 3A.1).
    pub fn min_radius_m(&self) -> f64 {
        match self.fine_radius_m {
            Some(f) if self.len < SHORT_ARC_M => self.radius_m.min(f),
            _ => self.radius_m,
        }
    }
}

/// The point `s` metres along the line, as (lat, lon), by linear interpolation.
fn lerp_at(pts: &[(f64, f64)], cum: &[f64], s: f64) -> (f64, f64) {
    let last = pts.len() - 1;
    if s <= 0.0 {
        return pts[0];
    }
    if s >= cum[last] {
        return pts[last];
    }
    let j = cum.partition_point(|c| *c < s).clamp(1, last);
    let seg = cum[j] - cum[j - 1];
    let t = if seg <= 0.0 { 0.0 } else { (s - cum[j - 1]) / seg };
    (pts[j - 1].0 + t * (pts[j].0 - pts[j - 1].0), pts[j - 1].1 + t * (pts[j].1 - pts[j - 1].1))
}

/// Signed curvature (1/m) of the circle through the points `arm` metres either side of `s`; positive is a left turn.
fn kappa(pts: &[(f64, f64)], cum: &[f64], s: f64, arm: f64) -> f64 {
    let b = lerp_at(pts, cum, s);
    let local = Local::new(b.0, b.1);
    let a = lerp_at(pts, cum, s - arm);
    let c = lerp_at(pts, cum, s + arm);
    let (a, c) = (local.xy(a.0, a.1), local.xy(c.0, c.1));
    // b is the origin
    let cross = -a.0 * c.1 + a.1 * c.0;
    let p = a.0.hypot(a.1) * c.0.hypot(c.1) * (a.0 - c.0).hypot(a.1 - c.1);
    if p < 1e-9 {
        0.0
    } else {
        2.0 * cross / p
    }
}

fn norm180(mut a: f64) -> f64 {
    while a > 180.0 {
        a -= 360.0;
    }
    while a <= -180.0 {
        a += 360.0;
    }
    a
}

/// Every curve of a line (design 3.1), before any exclusion: the sample's method.
pub fn detect_curves(pts: &[(f64, f64)], cum: &[f64]) -> Vec<Curve> {
    let total = *cum.last().unwrap_or(&0.0);
    if pts.len() < 2 {
        return Vec::new();
    }
    let ns = (total / RESAMPLE_M).floor() as usize;
    if ns < 2 {
        return Vec::new();
    }
    let samp: Vec<(f64, f64)> = (0..=ns).map(|i| lerp_at(pts, cum, i as f64 * RESAMPLE_M)).collect();
    let kap: Vec<f64> = (0..=ns)
        .map(|i| {
            let s = i as f64 * RESAMPLE_M;
            if s < ARM_M || s + ARM_M > total {
                0.0
            } else {
                kappa(pts, cum, s, ARM_M)
            }
        })
        .collect();
    let hd: Vec<f64> = (0..ns)
        .map(|j| {
            let l = Local::new(samp[j].0, samp[j].1);
            let v = l.xy(samp[j + 1].0, samp[j + 1].1);
            v.0.atan2(v.1).to_degrees()
        })
        .collect();
    let thr = 1.0 / CURVE_RADIUS_M;
    let mut runs: Vec<(usize, usize, i8)> = Vec::new();
    let mut i = 0;
    while i <= ns {
        if kap[i].abs() > thr {
            let mut j = i;
            while j < ns && kap[j + 1].abs() > thr && (kap[j + 1] > 0.0) == (kap[i] > 0.0) {
                j += 1;
            }
            runs.push((i, j, if kap[i] > 0.0 { 1 } else { -1 }));
            i = j + 1;
        } else {
            i += 1;
        }
    }
    let mut merged: Vec<(usize, usize, i8)> = Vec::new();
    for r in runs {
        if let Some(l) = merged.last_mut() {
            if l.2 == r.2 && r.0 - l.1 <= BRIDGE_STEPS {
                l.1 = r.1;
                continue;
            }
        }
        merged.push(r);
    }
    let mut out = Vec::new();
    for (i0, i1, sg) in merged {
        let a = i0.saturating_sub(3);
        let b = (i1 + 3).min(ns - 1);
        if a >= b {
            continue;
        }
        let angle = (a..b).map(|j| norm180(hd[j + 1] - hd[j])).sum::<f64>().abs();
        let len = (i1 - i0 + 1) as f64 * RESAMPLE_M;
        if angle < MIN_ANGLE_DEG || len < MIN_LENGTH_M {
            continue;
        }
        let ks: Vec<f64> = (i0..=i1).map(|q| kap[q].abs()).collect();
        let kmax = ks.iter().cloned().fold(0.0, f64::max);
        let mut kf = 0.0f64;
        for q in i0..=i1 {
            let s = q as f64 * RESAMPLE_M;
            if s >= FINE_ARM_M && s + FINE_ARM_M <= total {
                kf = kf.max(kappa(pts, cum, s, FINE_ARM_M).abs());
            }
        }
        let third = (ks.len() / 3).max(1);
        let first: f64 = ks[..third].iter().sum::<f64>() / third as f64;
        let last: f64 = ks[ks.len() - third..].iter().sum::<f64>() / third as f64;
        let trend = if ks.len() < 3 || first <= 0.0 {
            Trend::Constant
        } else if last / first > TIGHTENS_RATIO {
            Trend::Tightens
        } else if last / first < OPENS_RATIO {
            Trend::Opens
        } else {
            Trend::Constant
        };
        out.push(Curve {
            s0: i0 as f64 * RESAMPLE_M,
            len,
            left: sg > 0,
            radius_m: 1.0 / kmax,
            fine_radius_m: if kf > 0.0 { Some(1.0 / kf) } else { None },
            angle_deg: angle,
            trend,
        });
    }
    out
}

/// The Rally number (design 3A.1): 1 is the tightest, 6 the gentlest, a hairpin 0.
pub fn rally_number(radius_m: f64, hairpin: bool) -> u8 {
    if hairpin {
        0
    } else if radius_m < 30.0 {
        1
    } else if radius_m < 50.0 {
        2
    } else if radius_m < 80.0 {
        3
    } else if radius_m < 120.0 {
        4
    } else if radius_m < 200.0 {
        5
    } else {
        6
    }
}

/// The speed a radius is comfortable at, in km/h (design 3.1: never spoken, it only picks the curves worth a word).
pub fn comfortable_kph(radius_m: f64) -> f64 {
    (COMFORT_ACCEL_MPS2 * radius_m).sqrt() * 3.6
}

// ---- towns --------------------------------------------------------------------------------------------------------------

/// How far a town reaches from its point, for the places data that has no town areas (a stated fallback, design 3.4): by kind
/// and population. A city of 235,000 gets 6.9 km; a village of 100 gets its kind's 500 m. Never over 8 km.
pub fn town_radius_m(kind: &str, population: Option<i64>) -> f64 {
    let floor: f64 = match kind {
        "city" => 1000.0,
        "town" => 800.0,
        "village" => 500.0,
        "hamlet" => 250.0,
        _ => 500.0,
    };
    let by_population = population.map(|p| 450.0 * (p.max(0) as f64 / 1000.0).sqrt()).unwrap_or(0.0);
    floor.max(by_population).min(TOWN_MAX_M)
}

const TOWN_MAX_M: f64 = 8000.0;
/// Towns are asked for along the route at this spacing, and this far (the largest town plus half the spacing).
const TOWN_QUERY_STEP_M: f64 = 4000.0;
const TOWN_QUERY_M: f64 = TOWN_MAX_M + TOWN_QUERY_STEP_M / 2.0 + 500.0;
/// Where the route is looked at for entering a town.
const TOWN_SAMPLE_M: f64 = 100.0;

struct Zone {
    town: NoteTown,
    radius_m: f64,
}

struct Towns {
    zones: Vec<Zone>,
}

impl Towns {
    fn build(places: &dyn NotePlaces, line: &Line) -> Towns {
        let total = *line.cum.last().unwrap_or(&0.0);
        let mut seen: HashSet<String> = HashSet::new();
        let mut zones = Vec::new();
        let mut s = 0.0;
        loop {
            let (lat, lon) = lerp_at(&line.pts, &line.cum, s);
            for t in places.towns_near(lat, lon, TOWN_QUERY_M) {
                if seen.insert(t.id.clone()) {
                    let radius_m = town_radius_m(&t.kind, t.population);
                    zones.push(Zone { town: t, radius_m });
                }
            }
            if s >= total {
                break;
            }
            s = (s + TOWN_QUERY_STEP_M).min(total);
        }
        Towns { zones }
    }

    /// The town whose reach holds the point (the one the point is most inside of), as an index.
    fn at(&self, p: (f64, f64)) -> Option<usize> {
        let mut best: Option<(f64, usize)> = None;
        for (i, z) in self.zones.iter().enumerate() {
            let d = haversine_m(p.0, p.1, z.town.lat, z.town.lon);
            if d <= z.radius_m {
                let f = d / z.radius_m;
                if best.is_none_or(|b| f < b.0) {
                    best = Some((f, i));
                }
            }
        }
        best.map(|b| b.1)
    }

    fn contains(&self, p: (f64, f64)) -> bool {
        self.at(p).is_some()
    }
}

// ---- the clock ----------------------------------------------------------------------------------------------------------

/// Seconds from the start at a distance along the route, from the maneuvers' durations.
struct Timeline(Vec<(f64, f64)>);

impl Timeline {
    fn new(route: &Value, mans: &[Value], at_s: &[f64], line: &Line) -> Timeline {
        let total = *line.cum.last().unwrap_or(&0.0);
        let mut v: Vec<(f64, f64)> = Vec::new();
        for (i, m) in mans.iter().enumerate() {
            let Some(b) = m.get("begin_index").and_then(Value::as_u64).map(|b| b as usize).filter(|b| *b < line.pts.len()) else { continue };
            let d = line.cum[b];
            if v.last().is_none_or(|l| d > l.0 && at_s[i] >= l.1) {
                v.push((d, at_s[i]));
            }
        }
        let duration = route.get("duration_s").and_then(Value::as_f64).unwrap_or_else(|| {
            let last = mans.last();
            at_s.last().copied().unwrap_or(0.0) + last.and_then(|m| m.get("duration_s")).and_then(Value::as_f64).unwrap_or(0.0)
        });
        if v.first().is_none_or(|f| f.0 > 0.0) {
            v.insert(0, (0.0, 0.0));
        }
        if v.last().is_none_or(|l| total > l.0 && duration >= l.1) {
            v.push((total, duration));
        }
        if v.len() < 2 || v.last().map(|l| l.1).unwrap_or(0.0) <= 0.0 {
            return Timeline(vec![(0.0, 0.0), (total.max(1.0), total.max(1.0) / FALLBACK_MPS)]);
        }
        Timeline(v)
    }

    fn at(&self, s: f64) -> f64 {
        let v = &self.0;
        let j = v.partition_point(|p| p.0 <= s).clamp(1, v.len() - 1);
        let (a, b) = (v[j - 1], v[j]);
        let f = if b.0 > a.0 { (s - a.0) / (b.0 - a.0) } else { 0.0 };
        a.1 + f * (b.1 - a.1)
    }
}

// ---- the notes ---------------------------------------------------------------------------------------------------------

/// The windows (metres along the route) in which each kind of note may be started, as start values: the app's scheduler
/// narrows them with speed and spacing.
const CURVE_AHEAD_M: f64 = 300.0;
const SECTION_AHEAD_M: f64 = 1000.0;
const SPEED_DROP_BEFORE_M: f64 = 50.0;
const SPEED_DROP_AFTER_M: f64 = 300.0;
const ROAD_AHEAD_M: f64 = 1000.0;
const ROAD_LAST_M: f64 = 100.0;
const TOWN_BEFORE_M: f64 = 200.0;
const TOWN_AFTER_M: f64 = 500.0;
const PASS_AHEAD_CAR_M: f64 = 1500.0;
const PASS_LAST_CAR_M: f64 = 100.0;
const PASS_AHEAD_FOOT_M: f64 = 450.0;
const PASS_LAST_FOOT_M: f64 = 50.0;
const WATER_AHEAD_M: f64 = 500.0;

/// Priorities (design 1.5; 1 is the turn prompt).
const P_ROAD: u8 = 2;
const P_CURVE: u8 = 3;
const P_SPEED: u8 = 4;
const P_TOWN: u8 = 5;
const P_SCENERY: u8 = 6;

fn note(id: String, kind: &str, priority: u8, from_m: f64, to_m: f64, extra: Value) -> Value {
    let mut m = Map::new();
    m.insert("id".into(), json!(id));
    m.insert("kind".into(), json!(kind));
    m.insert("priority".into(), json!(priority));
    m.insert("from_m".into(), json!(from_m.max(0.0).round()));
    m.insert("to_m".into(), json!(to_m.max(from_m.max(0.0)).round()));
    if let Value::Object(e) = extra {
        m.extend(e);
    }
    Value::Object(m)
}

fn idx_at(cum: &[f64], s: f64) -> usize {
    cum.partition_point(|c| *c <= s).saturating_sub(1).min(cum.len() - 1)
}

fn edge_at(edges: &[EdgeAttr], i: usize) -> Option<&EdgeAttr> {
    let j = edges.partition_point(|e| e.begin <= i).checked_sub(1)?;
    Some(&edges[j]).filter(|e| i <= e.end)
}

/// The limit on an edge: the posted one, else the class default; and whether it is posted.
fn limit_of(e: Option<&EdgeAttr>) -> (Option<f64>, bool) {
    match e {
        Some(e) => match e.speed_limit_kph {
            Some(k) => (Some(k), true),
            None => (e.road_class.as_deref().and_then(default_limit_kph), false),
        },
        None => (None, false),
    }
}

/// The road and off-road stretches of a route: the (first, last) point index of each road one, and the distance range of each
/// off-road one (a leg's geometry is smoothed: no curves there).
type Stretches = (Vec<(usize, usize)>, Vec<(f64, f64)>);

fn stretches(route: &Value, line: &Line) -> Stretches {
    let n = line.pts.len();
    let mut road = Vec::new();
    let mut off = Vec::new();
    match route.get("segments").and_then(Value::as_array).filter(|s| !s.is_empty()) {
        Some(segs) => {
            for s in segs {
                let a = s.get("start_index").and_then(Value::as_u64).map(|v| v as usize).unwrap_or(0).min(n - 1);
                let b = s.get("end_index").and_then(Value::as_u64).map(|v| v as usize).unwrap_or(n - 1).min(n - 1);
                if s.get("kind").and_then(Value::as_str).is_some_and(|k| k != "road") {
                    off.push((line.cum[a], line.cum[b]));
                } else if b > a {
                    road.push((a, b));
                }
            }
        }
        None => road.push((0, n - 1)),
    }
    (road, off)
}

/// All the road notes of a route (INTERFACE-2.md): sections, curves, speed drops, road changes, towns and scenery.
#[allow(clippy::too_many_arguments)]
pub(crate) fn road_notes(
    route: &Value,
    mans: &[Value],
    at_s: &[f64],
    line: &Line,
    places: &dyn NotePlaces,
    roads: &dyn RoadAttrs,
    travel: &str,
    hidden: &HashSet<String>,
) -> Vec<Value> {
    let total = *line.cum.last().unwrap_or(&0.0);
    if line.pts.len() < 2 || total < 50.0 {
        return Vec::new();
    }
    let on_foot = matches!(travel, "walk" | "offroad_foot");
    let (road_ranges, off_ranges) = stretches(route, line);
    let maneuvers: Vec<f64> = mans
        .iter()
        .filter(|m| !m.get("type").and_then(Value::as_str).unwrap_or("").starts_with("start"))
        .filter_map(|m| m.get("begin_index").and_then(Value::as_u64).map(|b| b as usize).filter(|b| *b < line.pts.len()).map(|b| line.cum[b]))
        .collect();
    let cuts: Vec<usize> = mans.iter().filter_map(|m| m.get("begin_index").and_then(Value::as_u64).map(|b| b as usize)).collect();
    let towns = Towns::build(places, line);
    let timeline = Timeline::new(route, mans, at_s, line);
    let edges = roads.edges(&line.pts, &road_ranges, &cuts);
    let mut out: Vec<Value> = Vec::new();
    if !on_foot {
        out.extend(curve_notes(line, &edges, &maneuvers, &off_ranges, &towns));
        out.extend(speed_drops(line, &edges));
    }
    out.extend(road_changes(line, &edges));
    out.extend(town_notes(line, &towns, &timeline));
    out.extend(scenery_notes(line, places, &towns, on_foot, hidden));
    out.sort_by(|a, b| {
        let key = |v: &Value| (v["from_m"].as_f64().unwrap_or(0.0), v["id"].as_str().unwrap_or("").to_string());
        let (x, y) = (key(a), key(b));
        x.0.total_cmp(&y.0).then(x.1.cmp(&y.1))
    });
    out
}

// ---- curves and sections ------------------------------------------------------------------------------------------------

/// A curve with what the notes say of it.
struct Kept {
    c: Curve,
    min_radius: f64,
    hairpin: bool,
    called: bool,
    limit: Option<f64>,
    posted: bool,
}

fn curve_notes(line: &Line, edges: &[EdgeAttr], maneuvers: &[f64], off_ranges: &[(f64, f64)], towns: &Towns) -> Vec<Value> {
    let mut kept: Vec<Kept> = Vec::new();
    for c in detect_curves(&line.pts, &line.cum) {
        let (s0, s1) = (c.s0, c.end());
        // a maneuver's kinks are part of the turn
        if maneuvers.iter().any(|m| (s0 - m).abs() <= MANEUVER_CLEAR_M || (s0..=s1).contains(m)) {
            continue;
        }
        if off_ranges.iter().any(|(a, b)| s0 <= *b && s1 >= *a) {
            continue;
        }
        if [s0, (s0 + s1) / 2.0, s1].iter().any(|s| towns.contains(lerp_at(&line.pts, &line.cum, *s))) {
            continue;
        }
        let hairpin = c.hairpin();
        let (limit, posted) = limit_of(edge_at(edges, idx_at(&line.cum, (s0 + s1) / 2.0)));
        // called: tighter than the road's limit suggests, by the 50 m radius (design 3.1); hairpins always
        let called = hairpin || limit.is_some_and(|l| comfortable_kph(c.radius_m) <= l - CALL_MARGIN_KPH);
        kept.push(Kept { min_radius: c.min_radius_m(), c, hairpin, called, limit, posted });
    }
    let mut out = Vec::new();
    for (i, k) in kept.iter().enumerate() {
        let c = &k.c;
        let gap = kept.get(i + 1).map(|n| (n.c.s0 - c.end()).max(0.0));
        let tightens = c.trend == Trend::Tightens;
        let opens = c.trend == Trend::Opens;
        out.push(note(
            format!("cv:{i}"),
            "curve",
            P_CURVE,
            c.s0 - CURVE_AHEAD_M,
            c.s0,
            json!({
                "at_m": c.s0.round(), "end_m": c.end().round(),
                "direction": if c.left { "left" } else { "right" },
                "radius_m": c.radius_m.round(), "min_radius_m": k.min_radius.round(), "fine_radius_m": c.fine_radius_m.map(f64::round),
                "length_m": c.len.round(), "angle_deg": c.angle_deg.round(),
                "hairpin": k.hairpin, "tightens": tightens, "opens": opens,
                "long": c.len >= LONG_LENGTH_M || c.angle_deg >= LONG_ANGLE_DEG,
                "rally": rally_number(k.min_radius, k.hairpin),
                "into_next": gap.is_some_and(|g| g <= INTO_M),
                "chained_next": gap.is_some_and(|g| g < CHAIN_M),
                "gap_to_next_m": gap.filter(|g| *g <= LINK_MAX_M).map(f64::round),
                "over_crest": false,
                "called": k.called,
                "comfortable_kph": comfortable_kph(c.radius_m).round(),
                "limit_kph": k.limit.map(f64::round), "limit_posted": k.posted,
            }),
        ));
    }
    out.extend(sections(&kept));
    out
}

/// Hairpin sections (two or more hairpins, each within 3 km of the one before) and winding sections (six or more called
/// curves within 3 km), design 3.2. A winding stretch that holds a hairpin section is not said twice.
fn sections(kept: &[Kept]) -> Vec<Value> {
    let mut out = Vec::new();
    let mut spans: Vec<(f64, f64)> = Vec::new();
    // hairpins
    let hp: Vec<&Curve> = kept.iter().filter(|k| k.hairpin).map(|k| &k.c).collect();
    let mut i = 0;
    while i < hp.len() {
        let mut j = i;
        while j + 1 < hp.len() && hp[j + 1].s0 - hp[j].end() <= SECTION_SPAN_M {
            j += 1;
        }
        if j + 1 - i >= HAIRPIN_SECTION_MIN {
            let (a, b) = (hp[i].s0, hp[j].end());
            spans.push((a, b));
            out.push(note(
                format!("sec:{}", out.len()),
                "section",
                P_CURVE,
                a - SECTION_AHEAD_M,
                a,
                json!({"subtype": "hairpins", "at_m": a.round(), "end_m": b.round(), "count": j + 1 - i}),
            ));
        }
        i = j + 1;
    }
    // winding: the called curves
    let cc: Vec<&Curve> = kept.iter().filter(|k| k.called).map(|k| &k.c).collect();
    let mut covered: Vec<(usize, usize)> = Vec::new();
    for i in 0..cc.len() {
        let mut j = i;
        while j + 1 < cc.len() && cc[j + 1].end() - cc[i].s0 <= SECTION_SPAN_M {
            j += 1;
        }
        if j + 1 - i >= WINDING_SECTION_MIN {
            match covered.last_mut() {
                Some(l) if i <= l.1 + 1 => l.1 = l.1.max(j),
                _ => covered.push((i, j)),
            }
        }
    }
    for (i, j) in covered {
        let (a, b) = (cc[i].s0, cc[j].end());
        if spans.iter().any(|(x, y)| a <= *y && b >= *x) {
            continue;
        }
        out.push(note(
            format!("sec:{}", out.len()),
            "section",
            P_CURVE,
            a - SECTION_AHEAD_M,
            a,
            json!({"subtype": "winding", "at_m": a.round(), "end_m": b.round(), "count": j + 1 - i}),
        ));
    }
    out
}

// ---- road attributes: speed drops, bridges, the pavement ending ------------------------------------------------------

fn speed_drops(line: &Line, edges: &[EdgeAttr]) -> Vec<Value> {
    let mut out = Vec::new();
    for w in edges.windows(2) {
        let (a, b) = (&w[0], &w[1]);
        // both sides tagged: two edges that meet, each with a posted limit
        if a.end != b.begin || b.begin >= line.pts.len() {
            continue;
        }
        let (Some(x), Some(y)) = (a.speed_limit_kph, b.speed_limit_kph) else { continue };
        if x - y >= SPEED_DROP_KPH {
            let at = line.cum[b.begin];
            out.push(note(
                format!("sd:{}", out.len()),
                "speed_drop",
                P_SPEED,
                at - SPEED_DROP_BEFORE_M,
                at + SPEED_DROP_AFTER_M,
                json!({"at_m": at.round(), "from_kph": x.round(), "to_kph": y.round()}),
            ));
        }
    }
    out
}

/// `road` notes: every bridge, and where the pavement ends (a paved edge followed by an unpaved one, both tagged). A paved to
/// paved change is never a note. No narrow-road note: the tiles' lane count is lanes per direction and cannot say "one lane".
fn road_changes(line: &Line, edges: &[EdgeAttr]) -> Vec<Value> {
    let mut out: Vec<Value> = Vec::new();
    let n = edges.len();
    let mut i = 0;
    while i < n {
        if edges[i].bridge {
            let mut j = i;
            while j + 1 < n && edges[j + 1].bridge && edges[j + 1].begin == edges[j].end {
                j += 1;
            }
            let (a, b) = (line.cum[edges[i].begin.min(line.pts.len() - 1)], line.cum[edges[j].end.min(line.pts.len() - 1)]);
            out.push(note(
                format!("rd:{}", out.len()),
                "road",
                P_ROAD,
                a - ROAD_AHEAD_M,
                a - ROAD_LAST_M,
                json!({"at_m": a.round(), "end_m": b.round(), "subtype": "bridge", "detail": format!("bridge, {} m", (b - a).round())}),
            ));
            i = j + 1;
        } else {
            i += 1;
        }
    }
    for i in 1..n {
        let (p, e) = (&edges[i - 1], &edges[i]);
        let (Some(ps), Some(es)) = (p.surface.as_deref(), e.surface.as_deref()) else { continue };
        if p.end != e.begin || !is_paved(ps) || !is_unpaved(es) {
            continue;
        }
        let mut j = i;
        while j + 1 < n && edges[j + 1].begin == edges[j].end && edges[j + 1].surface.as_deref().is_some_and(is_unpaved) {
            j += 1;
        }
        let (a, b) = (line.cum[e.begin.min(line.pts.len() - 1)], line.cum[edges[j].end.min(line.pts.len() - 1)]);
        out.push(note(
            format!("rd:{}", out.len()),
            "road",
            P_ROAD,
            a - ROAD_AHEAD_M,
            a - ROAD_LAST_M,
            json!({"at_m": a.round(), "end_m": b.round(), "subtype": es, "detail": "pavement ends"}),
        ));
    }
    out
}

// ---- towns --------------------------------------------------------------------------------------------------------------

/// A town note where the route enters a town after 15 minutes or more outside any town. Never the town the route starts in, and
/// never the one it ends in.
fn town_notes(line: &Line, towns: &Towns, clock: &Timeline) -> Vec<Value> {
    if towns.zones.is_empty() {
        return Vec::new();
    }
    let total = *line.cum.last().unwrap_or(&0.0);
    let mut samples: Vec<f64> = Vec::new();
    let mut s = 0.0;
    while s < total {
        samples.push(s);
        s += TOWN_SAMPLE_M;
    }
    samples.push(total);
    let at: Vec<Option<usize>> = samples.iter().map(|s| towns.at(lerp_at(&line.pts, &line.cum, *s))).collect();
    let mut out: Vec<Value> = Vec::new();
    // the time the route was last in a town; None while in the first (the start's) town
    let mut rural_since: Option<f64> = if at[0].is_none() { Some(0.0) } else { None };
    let last = samples.len() - 1;
    for k in 1..samples.len() {
        match (at[k - 1], at[k]) {
            (None, Some(z)) => {
                // the span that reaches the end of the route is the destination's town
                let mut e = k;
                while e < last && at[e + 1].is_some() {
                    e += 1;
                }
                let to_end = e == last && at[last].is_some();
                // step back to the 10 m where the route crossed in
                let mut enter = samples[k];
                let mut t = samples[k - 1] + RESAMPLE_M;
                while t < samples[k] {
                    if towns.contains(lerp_at(&line.pts, &line.cum, t)) {
                        enter = t;
                        break;
                    }
                    t += RESAMPLE_M;
                }
                let rural = rural_since.map(|r| clock.at(enter) - r);
                if !to_end && rural.is_some_and(|r| r >= RURAL_S) {
                    let town = &towns.zones[z].town;
                    out.push(note(
                        format!("town:{}", town.id),
                        "town",
                        P_TOWN,
                        enter - TOWN_BEFORE_M,
                        enter + TOWN_AFTER_M,
                        json!({"at_m": enter.round(), "name": town.name, "place_id": town.id, "lat": town.lat, "lon": town.lon, "rural_s": rural.map(f64::round)}),
                    ));
                }
            }
            (Some(_), None) => rural_since = Some(clock.at(samples[k])),
            _ => {}
        }
    }
    out
}

// ---- scenery ------------------------------------------------------------------------------------------------------------

/// Nearest approach of a point to the route within a range of its segments: (distance, metres along the route, segment index).
fn closest(line: &Line, p: (f64, f64), from_seg: usize, to_seg: usize) -> (f64, f64, usize) {
    let kx = p.0.to_radians().cos() * 111_194.9;
    let ky = 111_194.9;
    let mut best = (f64::INFINITY, 0.0, 0usize);
    for i in from_seg..to_seg.min(line.pts.len() - 1) {
        let a = ((line.pts[i].1 - p.1) * kx, (line.pts[i].0 - p.0) * ky);
        let b = ((line.pts[i + 1].1 - p.1) * kx, (line.pts[i + 1].0 - p.0) * ky);
        let (dx, dy) = (b.0 - a.0, b.1 - a.1);
        let l2 = dx * dx + dy * dy;
        let t = if l2 <= 0.0 { 0.0 } else { ((-a.0 * dx - a.1 * dy) / l2).clamp(0.0, 1.0) };
        let d = (a.0 + t * dx).hypot(a.1 + t * dy);
        if d < best.0 {
            best = (d, line.cum[i] + t * (line.cum[i + 1] - line.cum[i]), i);
        }
    }
    best
}

/// Positive when `p` is to the left of the way of travel from `from` towards `ahead`.
fn lateral(from: (f64, f64), ahead: (f64, f64), p: (f64, f64)) -> f64 {
    let l = Local::new(from.0, from.1);
    let h = l.xy(ahead.0, ahead.1);
    let v = l.xy(p.0, p.1);
    let len = h.0.hypot(h.1).max(1e-9);
    (h.0 * v.1 - h.1 * v.0) / len
}

fn bearing_deg(from: (f64, f64), to: (f64, f64)) -> f64 {
    let l = Local::new(from.0, from.1);
    let v = l.xy(to.0, to.1);
    v.0.atan2(v.1).to_degrees()
}

fn side_name(lateral_m: f64) -> Value {
    if lateral_m.abs() < SIDE_MIN_M {
        Value::Null
    } else if lateral_m > 0.0 {
        json!("left")
    } else {
        json!("right")
    }
}

/// Passes, then peaks, then water, from the places of those kinds (no relief, size or line-of-sight filter yet: the places data
/// has none). Only named places, each once, never in town.
fn scenery_notes(line: &Line, places: &dyn NotePlaces, towns: &Towns, on_foot: bool, hidden: &HashSet<String>) -> Vec<Value> {
    let total = *line.cum.last().unwrap_or(&0.0);
    let peak_m = if on_foot { PEAK_FOOT_M } else { PEAK_CAR_M };
    let step = 5000.0;
    let reach = peak_m + step / 2.0 + 100.0;
    let kinds: Vec<&str> = PASS_KINDS.iter().chain(PEAK_KINDS).chain(WATER_KINDS).copied().collect();
    // the places of those kinds near the route, and the stretch of route each was found from
    let mut seen: HashSet<String> = HashSet::new();
    let mut found: Vec<(NotePlace, f64)> = Vec::new();
    let mut s = 0.0;
    loop {
        let (lat, lon) = lerp_at(&line.pts, &line.cum, s);
        for p in places.near_of_kinds(lat, lon, reach, &kinds) {
            if seen.insert(p.id.clone()) {
                found.push((p, s));
            }
        }
        if s >= total {
            break;
        }
        s = (s + step).min(total);
    }
    let mut out: Vec<(f64, Value)> = Vec::new();
    for (p, found_at) in found {
        let Some(name) = p.name.as_deref().map(str::trim).filter(|n| !n.is_empty()) else { continue };
        let Some(kind) = p.kind_id.as_deref() else { continue };
        if hidden.contains(p.id.strip_prefix("place:").unwrap_or(&p.id)) {
            continue;
        }
        // the part of the route that can be nearest to a place found from `found_at`
        let span = 2.0 * reach + step;
        let (i0, i1) = (idx_at(&line.cum, (found_at - span).max(0.0)), idx_at(&line.cum, found_at + span) + 1);
        let at_p = (p.lat, p.lon);
        let (dist, along, seg) = closest(line, at_p, i0, i1);
        let seg = seg.min(line.pts.len() - 2);
        let elevation = p.elevation_m.map(f64::round);
        let (subtype, from, to, at, side) = if PASS_KINDS.contains(&kind) {
            if dist > PASS_M {
                continue;
            }
            let (ahead, last) = if on_foot { (PASS_AHEAD_FOOT_M, PASS_LAST_FOOT_M) } else { (PASS_AHEAD_CAR_M, PASS_LAST_CAR_M) };
            ("pass", along - ahead, along - last, along, Value::Null)
        } else if WATER_KINDS.contains(&kind) {
            if dist > if kind == "river" { RIVER_M } else { LAKE_M } {
                continue;
            }
            let side = side_name(lateral(line.pts[seg], line.pts[seg + 1], at_p));
            ("water", along - WATER_AHEAD_M, along, along, side)
        } else {
            // a peak: the first point from which it is within reach and within 45 degrees of straight ahead
            if dist > peak_m {
                continue;
            }
            let mut said: Option<(f64, f64)> = None;
            let mut t = (along - 2.0 * peak_m).max(0.0);
            while t <= along {
                let here = lerp_at(&line.pts, &line.cum, t);
                if haversine_m(here.0, here.1, p.lat, p.lon) <= peak_m {
                    let ahead = lerp_at(&line.pts, &line.cum, t + 30.0);
                    let off = norm180(bearing_deg(here, at_p) - bearing_deg(here, ahead));
                    if off.abs() <= AHEAD_DEG {
                        said = Some((t, off));
                        break;
                    }
                }
                t += 250.0;
            }
            let Some((t, off)) = said else { continue };
            let here = lerp_at(&line.pts, &line.cum, t);
            let side = if off.abs() < 5.0 { Value::Null } else { side_name(lateral(here, lerp_at(&line.pts, &line.cum, t + 30.0), at_p)) };
            ("peak", t, along, t, side)
        };
        if towns.contains(lerp_at(&line.pts, &line.cum, at)) {
            continue;
        }
        let rank = match subtype {
            "pass" => 0,
            "peak" => 1,
            _ => 2,
        };
        out.push((
            at,
            note(
                format!("sc:{}", p.id),
                "scenery",
                P_SCENERY,
                from,
                to,
                json!({"subtype": subtype, "at_m": at.round(), "name": name, "elevation_m": elevation, "side": side,
                    "place_id": p.id, "lat": p.lat, "lon": p.lon, "kind_id": kind, "offset_m": dist.round(), "order": rank}),
            ),
        ));
    }
    out.sort_by(|a, b| a.0.total_cmp(&b.0));
    // one feature once: the same name and sort within 2 km along the route
    let mut kept: Vec<(f64, String, Value)> = Vec::new();
    for (at, n) in out {
        let key = format!("{}:{}", n["subtype"].as_str().unwrap_or(""), n["name"].as_str().unwrap_or("").to_lowercase());
        if kept.iter().rev().take(40).any(|(a, k, _)| *k == key && (at - a).abs() < SAME_FEATURE_M) {
            continue;
        }
        kept.push((at, key, n));
    }
    // peaks: until the places data has relief, at most 3 candidates per 10 km of route, nearest first, ranked by distance
    let mut peaks: Vec<(i64, f64, usize)> = kept.iter().enumerate().filter(|(_, k)| k.2["subtype"] == "peak").map(|(i, k)| ((k.0 / PEAK_BUCKET_M).floor() as i64, k.2["offset_m"].as_f64().unwrap_or(0.0), i)).collect();
    peaks.sort_by(|a, b| a.0.cmp(&b.0).then(a.1.total_cmp(&b.1)).then(a.2.cmp(&b.2)));
    let mut drop: HashSet<usize> = HashSet::new();
    let mut ranks: std::collections::HashMap<usize, usize> = std::collections::HashMap::new();
    let mut last_bucket = i64::MIN;
    let mut n = 0;
    for (b, _, i) in peaks {
        if b != last_bucket {
            last_bucket = b;
            n = 0;
        }
        n += 1;
        if n > PEAKS_PER_BUCKET {
            drop.insert(i);
        } else {
            ranks.insert(i, n);
        }
    }
    kept.into_iter()
        .enumerate()
        .filter(|(i, _)| !drop.contains(i))
        .map(|(i, k)| {
            let mut v = k.2;
            if let Some(r) = ranks.get(&i) {
                v["rank"] = json!(r);
            }
            v
        })
        .collect()
}
