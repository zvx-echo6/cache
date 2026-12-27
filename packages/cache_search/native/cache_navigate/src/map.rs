//! The map's routing (`cs_map_route`, `cs_map_progress`): the complete route for drawing and guiding, built on the same
//! [`NavCore`](crate::NavCore) the `navigate` tool uses.
//!
//! The tool gives the language model a route summary. The map needs all of it: the full geometry as a
//! polyline with the kind of each stretch (road, off-road, or following a trail), every maneuver with its position, the
//! totals, the warnings, and the alternatives Valhalla gives. `cs_map_progress` then tells where a GPS fix is on that route.
//!
//! Geometry is a polyline6 string (Google's polyline algorithm at 1e-6 degrees, as Valhalla writes it). Maneuvers and segments
//! refer to it by point index, so a screen can colour a stretch or find a turn without matching coordinates.

use crate::build;
use crate::{NavCore, ToolError};
use cache_offroad::directions::{Directions, TravelMode, DEFAULT_OFFROAD_SNAP_M};
use cache_offroad::grid::haversine_m;
use cache_offroad::navigate::{NavigateRequest, Waypoint};
use cache_offroad::offroad_legs::{bearing_deg, cardinal, round_py, Step};
use cache_offroad::router::Boundary;
use cache_offroad::valhalla::{decode_polyline6, encode_polyline6, StreetName};
use serde_json::{json, Map, Value};
use std::collections::VecDeque;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

/// How many routes the handle keeps for `cs_map_progress` (the active one, its alternatives, the one before).
const KEEP_ROUTES: usize = 8;
static NEXT_DRIVE_CHOICE: AtomicU64 = AtomicU64::new(0);
/// Defaults of `cs_map_progress`.
pub const OFF_ROUTE_M: f64 = 50.0;
pub const OFF_ROUTE_FIXES: usize = 3;
pub const ARRIVE_M: f64 = 25.0;
/// An off-road leg is a straight line between turn points over a ~15 m grid (the global z12 pixel grid): its tolerance is this many times wider.
const OFFROAD_TOLERANCE: f64 = 2.0;
/// The window around the last matched position that a fix is matched in first, so a route that comes back past itself
/// is not mistaken for the other pass.
const WINDOW_BACK_M: f64 = 300.0;
const WINDOW_AHEAD_M: f64 = 3000.0;
/// Two passes of the route this close to a fix (within this of the nearest one, or the GPS accuracy if that is larger) cannot be
/// told apart by distance: a street driven to a stop and back out again is the same line twice. Which pass the fix is on is then
/// decided by where the last fix was, not by which is nearer by a metre.
const PASS_MARGIN_M: f64 = 10.0;
/// How far behind the furthest point reached a fix may still be matched while a pass further on is as near (GPS wobble at a
/// stand). Past that the route is not gone back along: once a stop is passed, the way in to it is behind.
const BACK_SLACK_M: f64 = 15.0;
/// The most the two measures above grow to with a poor GPS accuracy.
const PASS_MARGIN_MAX_M: f64 = 25.0;
const BACK_SLACK_MAX_M: f64 = 30.0;
/// Places where the route comes near a fix that are closer together than this along the route are one pass (the two sides of
/// a bend), and the nearer of them is where the fix is.
const PASS_APART_M: f64 = 40.0;
/// Going back along the route counts this many times as far as going on, when choosing between two passes.
const BACK_COST: f64 = 3.0;

/// An end of a route, resolved: where it is, what it is called, and the OSM category that seeds the off-road modes there.
#[derive(Debug, Clone)]
pub struct MapEnd {
    pub id: Option<String>,
    pub name: Option<String>,
    pub lat: f64,
    pub lon: f64,
    pub osm_category: Option<String>,
    /// Where a route to the place goes, when the places data says it is not its point (see `Waypoint`).
    pub arrival: Option<(f64, f64)>,
}

impl MapEnd {
    fn waypoint(&self) -> Waypoint {
        match (&self.name, &self.osm_category) {
            (Some(n), Some(c)) => Waypoint::place_with_category(n, self.lat, self.lon, c).with_arrival(self.arrival),
            (Some(n), None) => Waypoint::place(n, self.lat, self.lon).with_arrival(self.arrival),
            _ => Waypoint::point(self.lat, self.lon),
        }
    }

    fn json(&self, snap_m: Option<i64>) -> Value {
        json!({"id": self.id, "name": self.name, "lat": round_py(self.lat, 6), "lon": round_py(self.lon, 6), "snap_distance_m": snap_m})
    }
}

pub struct MapRouteReq {
    pub from: MapEnd,
    pub via: Vec<MapEnd>,
    pub to: MapEnd,
    pub mode: TravelMode,
    pub land_access: Boundary,
    /// How many alternatives to ask for (0 for none).
    pub alternatives: usize,
    /// Probe on installed roads and vary only the first leg. The snapshots are not stored for progress.
    pub drive_choice: bool,
    pub base_route_id: Option<String>,
    /// The vehicle's heading at `from` when it is moving (a re-route), degrees clockwise from north.
    pub from_heading_deg: Option<f64>,
    /// Drive only: avoid highways / tolls.
    pub avoid_highways: bool,
    pub avoid_tolls: bool,
}

/// The mode, land access and alternatives of a route request (the ends are resolved by the caller).
pub fn parse_opts(v: &Value) -> Result<(TravelMode, Boundary, usize), ToolError> {
    let bad = |m: String| ToolError::new(ToolError::BAD_ARGUMENTS, m);
    let mode = match v.get("mode") {
        None | Some(Value::Null) => TravelMode::Drive,
        Some(m) => m.as_str().and_then(TravelMode::from_name).ok_or_else(|| bad("mode: must be one of drive, walk, bike, offroad_foot, offroad_vehicle, offroad_moto, offroad_4w, offroad_sxs".into()))?,
    };
    let land = match v.get("land_access") {
        None | Some(Value::Null) => Boundary::Pragmatic,
        Some(m) => m.as_str().and_then(Boundary::from_name).ok_or_else(|| bad("land_access: must be one of strict, pragmatic, emergency".into()))?,
    };
    let alts = match v.get("alternatives") {
        None | Some(Value::Null) => 2,
        Some(Value::Bool(b)) => *b as usize * 2,
        Some(n) => n.as_u64().filter(|n| *n <= 3).ok_or_else(|| bad("alternatives: must be true, false or 0 to 3".into()))? as usize,
    };
    Ok((mode, land, alts))
}

// ---- building the route ----------------------------------------------------------------------------------------------

fn cumulative(pts: &[(f64, f64)]) -> Vec<f64> {
    let mut c = Vec::with_capacity(pts.len());
    let mut d = 0.0;
    for (i, p) in pts.iter().enumerate() {
        if i > 0 {
            d += haversine_m(pts[i - 1].0, pts[i - 1].1, p.0, p.1);
        }
        c.push(d);
    }
    c
}

/// The first point at or after `from` that is at `p` (the steps carry their points rounded to 6 decimals, the geometry
/// carries the same values), or else the nearest one after it.
fn find_from(pts: &[(f64, f64)], from: usize, p: (f64, f64)) -> usize {
    let from = from.min(pts.len().saturating_sub(1));
    for (i, q) in pts.iter().enumerate().skip(from) {
        if (q.0 - p.0).abs() < 4e-6 && (q.1 - p.1).abs() < 4e-6 {
            return i;
        }
    }
    let mut best = (f64::MAX, from);
    for (i, q) in pts.iter().enumerate().skip(from) {
        let d = haversine_m(q.0, q.1, p.0, p.1);
        if d < best.0 {
            best = (d, i);
        }
    }
    best.1
}

fn kind_class(s: &Step) -> &'static str {
    match s.kind.as_str() {
        "offroad" => "offroad",
        "offroad_follow" => "follow",
        _ => "road",
    }
}

fn travel_of(s: &Step, trip_mode: TravelMode) -> String {
    match s.mode.as_deref() {
        Some(m) => m.to_string(),
        None => trip_mode.name().to_string(),
    }
}

fn fnv(s: &str) -> u32 {
    let mut h: u32 = 2166136261;
    for b in s.bytes() {
        h = (h ^ b as u32).wrapping_mul(16777619);
    }
    h
}

/// One route object from the legs of a trip (one leg, or one per via point): geometry, segments, maneuvers, totals and warnings.
/// The flagged names of a major road ([`Directions::major_roads`] goes by a maneuver's first name): those of the first road
/// maneuver it names, so the app words it as it words the turns.
fn major_road_streets(steps: &[Step], name: &str) -> Value {
    let streets = steps.iter().find(|s| s.street_names.first().map(String::as_str) == Some(name)).map(|s| s.streets.as_slice()).unwrap_or(&[]);
    StreetName::list_json(streets)
}

fn route_object(legs: &[impl std::borrow::Borrow<Directions>], ends: &[&MapEnd], mode: TravelMode, land: Boundary, have_offroad: bool) -> Value {
    let mut pts: Vec<(f64, f64)> = Vec::new();
    // (step, begin index, end index in the combined geometry, leg)
    let mut placed: Vec<(Step, usize, usize)> = Vec::new();
    for (li, d) in legs.iter().enumerate() {
        let d = d.borrow();
        let leg_pts = decode_polyline6(&d.shape);
        let base = if pts.is_empty() { 0 } else { pts.len() - 1 };
        let mut cursor = 0usize;
        let skip_first = !pts.is_empty();
        for (i, p) in leg_pts.iter().enumerate() {
            if skip_first && i == 0 {
                continue;
            }
            pts.push(*p);
        }
        for s in &d.steps {
            let b = find_from(&leg_pts, cursor, s.start);
            let e = find_from(&leg_pts, b, s.end);
            cursor = b;
            let mut s = s.clone();
            // a via point is an arrival that is not the end
            if li + 1 < legs.len() && s.type_.starts_with("destination") {
                s.type_ = "via".into();
                let name = ends.get(li + 1).and_then(|e| e.name.clone()).unwrap_or_else(|| format!("stop {}", li + 1));
                s.instruction = Some(format!("Stop {} reached: {name}", li + 1));
            }
            placed.push((s, base + b, base + e));
        }
    }
    let cum = cumulative(&pts);
    let at = |i: usize| cum.get(i).copied().unwrap_or(0.0);

    let mut maneuvers: Vec<Value> = Vec::new();
    let mut segments: Vec<Value> = Vec::new();
    let (mut ascent, mut descent) = (0i64, 0i64);
    let mut seg: Option<(&'static str, String, usize, usize)> = None;
    let flush = |seg: &mut Option<(&'static str, String, usize, usize)>, segments: &mut Vec<Value>, cum_at: &dyn Fn(usize) -> f64| {
        if let Some((kind, travel, a, b)) = seg.take() {
            segments.push(json!({"kind": kind, "travel": travel, "start_index": a, "end_index": b, "distance_m": round_py(cum_at(b) - cum_at(a), 1)}));
        }
    };
    for (i, (s, b, e)) in placed.iter().enumerate() {
        let (b, e) = (*b, (*e).max(*b));
        let class = kind_class(s);
        let travel = travel_of(s, mode);
        ascent += s.elev_gain_m.unwrap_or(0);
        descent += s.elev_loss_m.unwrap_or(0);
        let extend = matches!(&seg, Some((k, t, _, _)) if *k == class && *t == travel);
        if extend {
            if let Some(cur) = seg.as_mut() {
                cur.3 = e;
            }
        } else {
            let start = seg.as_ref().map(|x| x.3).unwrap_or(b);
            flush(&mut seg, &mut segments, &at);
            seg = Some((class, travel.clone(), start.min(b), e));
        }
        let mut m = Map::new();
        m.insert("index".into(), json!(i));
        m.insert("kind".into(), json!(s.kind));
        m.insert("type".into(), json!(s.type_));
        m.insert("instruction".into(), json!(build::step_text(s, mode.name())));
        m.insert("street_names".into(), json!(s.street_names));
        // The same names with the map's word on which is a route number: the app shows the name first and speaks it.
        m.insert("streets".into(), StreetName::list_json(&s.streets));
        m.insert("begin_streets".into(), StreetName::list_json(&s.begin_streets));
        m.insert("distance_m".into(), json!(round_py(at(e) - at(b), 1)));
        m.insert("duration_s".into(), json!(s.duration_s));
        let start = pts.get(b).copied().unwrap_or(s.start);
        m.insert("lat".into(), json!(round_py(start.0, 6)));
        m.insert("lon".into(), json!(round_py(start.1, 6)));
        m.insert("begin_index".into(), json!(b));
        m.insert("end_index".into(), json!(e));
        m.insert("bearing_deg".into(), json!(s.bearing_deg));
        m.insert("cardinal".into(), json!(s.cardinal));
        m.insert("travel".into(), json!(travel));
        if !s.lanes.is_empty() {
            m.insert("lanes".into(), Value::Array(s.lanes.iter().map(|l| l.to_json()).collect()));
        }
        if class != "road" {
            m.insert("grade_class".into(), json!(s.grade_class));
            m.insert("elev_gain_m".into(), json!(s.elev_gain_m));
            m.insert("elev_loss_m".into(), json!(s.elev_loss_m));
            if let Some(t) = s.terrain.as_deref().filter(|t| !t.is_empty() && *t != "unknown") {
                m.insert("terrain".into(), json!(t.replace('_', " ")));
            }
            if let Some(f) = &s.follow {
                m.insert("follow".into(), json!({"name": f.name, "trail_kind": f.trail_kind}));
            }
        }
        maneuvers.push(Value::Object(m));
    }
    flush(&mut seg, &mut segments, &at);
    // the segments cover the line without gaps
    for i in 1..segments.len() {
        let prev_end = segments[i - 1]["end_index"].clone();
        segments[i]["start_index"] = prev_end;
    }
    if let (Some(first), Some(last)) = (segments.first_mut(), pts.len().checked_sub(1)) {
        first["start_index"] = json!(0);
        let n = segments.len();
        segments[n - 1]["end_index"] = json!(last);
    }
    let seg_len = |kind_road: bool| -> f64 {
        segments
            .iter()
            .filter(|s| (s["kind"] == "road") == kind_road)
            .map(|s| s["distance_m"].as_f64().unwrap_or(0.0))
            .sum()
    };
    // (+ 0.0 turns the -0.0 that an empty sum gives into 0.0)
    let (road_m, offroad_m) = (seg_len(true) + 0.0, seg_len(false) + 0.0);
    let total_m = pts.len().checked_sub(1).map(at).unwrap_or(0.0);
    let duration_s: i64 = legs.iter().map(|d| d.borrow().duration_s).sum();

    let first = legs[0].borrow();
    let last = legs[legs.len() - 1].borrow();
    let id = if legs.len() == 1 {
        first.route_id.clone()
    } else {
        format!("{}+{:08x}", first.route_id, fnv(&legs.iter().map(|d| d.borrow().route_id.as_str()).collect::<String>()))
    };
    let mut o = Map::new();
    o.insert("route_id".into(), json!(id));
    o.insert("mode".into(), json!(mode.name()));
    o.insert("land_access".into(), json!(land.name()));
    o.insert("routing".into(), json!(if offroad_m > 0.0 { "offroad" } else { "road" }));
    o.insert("from".into(), ends[0].json(first.from.as_ref().map(|e| e.snap_distance_m)));
    o.insert("via".into(), Value::Array(ends[1..ends.len() - 1].iter().map(|e| e.json(None)).collect()));
    o.insert("to".into(), ends[ends.len() - 1].json(last.to.as_ref().map(|e| e.snap_distance_m)));
    o.insert("distance_m".into(), json!(round_py(total_m, 1)));
    o.insert("duration_s".into(), json!(duration_s));
    o.insert(
        "totals".into(),
        json!({"distance_m": round_py(total_m, 1), "duration_s": duration_s, "road_m": round_py(road_m, 1), "offroad_m": round_py(offroad_m, 1), "ascent_m": ascent, "descent_m": descent}),
    );
    // A Drive route that goes on foot past the road end: how far, for the route preview's "N mi on foot" (the app words it in its units).
    if mode == TravelMode::Drive {
        let foot_m: f64 = segments.iter().filter(|s| s["travel"] == "foot").map(|s| s["distance_m"].as_f64().unwrap_or(0.0)).sum();
        if foot_m > 0.0 {
            o["totals"]["foot_m"] = json!(round_py(foot_m, 1));
        }
        // The unpaved road, and the track that may need 4WD or high clearance, of a Drive on tiles with track grade data, for the
        // route note's "Includes N mi of unpaved road." and "Includes N mi of track that may need 4WD or high clearance." (the app
        // words them in its units). Each total is given from UNPAVED_NOTE_MIN_M (100 m) up; without the track grade marker neither is.
        let unpaved_m: f64 = legs.iter().map(|d| d.borrow().unpaved_km * 1000.0).sum();
        if unpaved_m >= cache_offroad::directions::UNPAVED_NOTE_MIN_M {
            o["totals"]["unpaved_m"] = json!(round_py(unpaved_m, 1));
        }
        let hov3_m: f64 = legs.iter().map(|d| d.borrow().hov3_km * 1000.0).sum();
        if hov3_m >= cache_offroad::directions::UNPAVED_NOTE_MIN_M {
            o["totals"]["hov3_m"] = json!(round_py(hov3_m, 1));
        }
    }
    o.insert("geometry".into(), json!(encode_polyline6(&pts)));
    o.insert("point_count".into(), json!(pts.len()));
    o.insert("segments".into(), Value::Array(segments));
    o.insert("maneuvers".into(), Value::Array(maneuvers));
    o.insert("major_roads".into(), Value::Array(first.major_roads.iter().map(|(n, k)| json!({"name": n, "distance_km": k, "streets": major_road_streets(&first.steps, n)})).collect()));
    let mut warnings: Vec<Value> = Vec::new();
    for d in legs {
        warnings.extend(build::warnings(d.borrow(), have_offroad, DEFAULT_OFFROAD_SNAP_M));
    }
    o.insert("warnings".into(), Value::Array(warnings));
    // how the route was made, in plain words (data missing and what was used): only when there is something to say
    let mut notes: Vec<String> = Vec::new();
    for n in legs.iter().flat_map(|d| d.borrow().notes.iter()) {
        if !notes.contains(n) {
            notes.push(n.clone());
        }
    }
    if !notes.is_empty() {
        o.insert("notes".into(), json!(notes));
    }
    Value::Object(o)
}

/// What the app is told about a failed leg, as `(code, end)`. The router's own codes (the model reads those, from `build::route_error`,
/// unchanged) are re-read here for the people: 154 stays `too_far`; 170, 171, 442 and 443 never are. They are `no_road_data` (with
/// the end, `from`, `via` or `to`) when a stop of the leg still has no road tile on the device after the fetch, `no_road_data`
/// without an end when tiles are missing between the stops, else `no_route`. `out_of_coverage` (the router said so, outside the
/// maps' area) always stands: no connection fixes it. `leg` is the leg's stops' positions, `last` the end's.
pub fn app_error(e: &cache_offroad::directions::DirectionsError, prep: &crate::TilePrep, leg: (usize, usize), last: usize) -> (String, Option<&'static str>) {
    match e.valhalla_code {
        Some(170) | Some(171) | Some(442) | Some(443) => {
            if e.code == "out_of_coverage" {
                return ("out_of_coverage".into(), None);
            }
            if let Some(i) = [leg.0, leg.1].into_iter().find(|i| prep.lacking.contains(i)) {
                let end = if i == 0 { "from" } else if i == last { "to" } else { "via" };
                return ("no_road_data".into(), Some(end));
            }
            // tiles missing between the stops; or the fetch did not finish and the index is not known, so nothing is known
            // about them
            if prep.missing > 0 || (prep.state != crate::FetchState::Done && !prep.index_known) {
                return ("no_road_data".into(), None);
            }
            ("no_route".into(), None)
        }
        _ => (e.code.clone(), None),
    }
}

/// A failed route is a result, not a crash: `{"ok": false, "errors": [{code, message}]}` (no_route, no_road_data with its `end`,
/// too_far, out_of_coverage, route_too_long, upstream_timeout, internal), with the ends that were asked for.
fn failure(d: &Directions, req: &MapRouteReq, prep: &crate::TilePrep, leg: (usize, usize), last: usize) -> Value {
    json!({
        "ok": false,
        "route_id": d.route_id,
        "mode": req.mode.name(),
        "from": req.from.json(None),
        "to": req.to.json(None),
        "errors": d.errors.iter().map(|e| {
            let (code, end) = app_error(e, prep, leg, last);
            let mut o = json!({"code": code, "message": e.message});
            if let Some(end) = end {
                o["end"] = json!(end);
            }
            o
        }).collect::<Vec<_>>(),
    })
}

fn leg_request(req: &MapRouteReq, from: &MapEnd, to: &MapEnd, first: bool) -> NavigateRequest {
    let mut leg = NavigateRequest::new(from.waypoint(), to.waypoint(), req.mode, req.land_access);
    leg.avoid_highways = req.avoid_highways;
    leg.avoid_tolls = req.avoid_tolls;
    if first {
        leg.from_heading_deg = req.from_heading_deg;
    }
    leg
}

fn road_leg_ends(leg: &Directions) -> Option<[(f64, f64); 2]> {
    if leg.routing != "road" {
        return None;
    }
    match decode_polyline6(&leg.shape).as_slice() {
        [start, .., end] => Some([*start, *end]),
        _ => None,
    }
}

fn no_drive_choice(req: &MapRouteReq, message: &str) -> Value {
    json!({
        "ok": false,
        "mode": req.mode.name(),
        "from": req.from.json(None),
        "to": req.to.json(None),
        "errors": [{"code": "no_choice", "message": message}],
    })
}

/// The complete route: `{"ok": true, ...route object..., "alternatives": [route objects]}`, or `{"ok": false, "errors": [...]}`.
/// Also returns the routes (best first, then alternatives) in the form `cs_map_progress` follows. A drive-choice probe
/// returns only snapshots. An accepted snapshot can later be loaded with a fresh ID using `cs_map_progress`.
pub fn route(core: &NavCore, req: &MapRouteReq, store: &RouteStore) -> Result<(Value, Vec<Arc<ActiveRoute>>), ToolError> {
    if req.drive_choice {
        let base = req.base_route_id.as_deref().and_then(|id| store.get(id));
        return drive_choice(core, req, base.as_deref(), &|| false).map(|out| (out, vec![]));
    }
    let mut stops: Vec<&MapEnd> = vec![&req.from];
    stops.extend(req.via.iter());
    stops.push(&req.to);
    let prep = core.prepare_tiles(&stops.iter().map(|e| (e.lat, e.lon)).collect::<Vec<_>>());
    let mut legs: Vec<Directions> = Vec::new();
    let mut have_offroad = false;
    for (i, pair) in stops.windows(2).enumerate() {
        let (d, h) = core.navigate(leg_request(req, pair[0], pair[1], i == 0))?;
        have_offroad = h;
        if !d.ok {
            return Ok((failure(&d, req, &prep, (i, i + 1), stops.len() - 1), vec![]));
        }
        legs.push(d);
    }
    let mut main = route_object(&legs, &stops, req.mode, req.land_access, have_offroad);
    let mut alternatives: Vec<Value> = Vec::new();
    if req.alternatives > 0 && legs.len() == 1 && main["routing"] == "road" {
        let nr = leg_request(req, stops[0], stops[1], true);
        for d in core.alternatives(&nr, req.alternatives)? {
            let o = route_object(&[d], &stops, req.mode, req.land_access, have_offroad);
            if o["geometry"] != main["geometry"] && !alternatives.iter().any(|a| a["geometry"] == o["geometry"]) {
                alternatives.push(o);
            }
        }
    }
    let mut active = Vec::new();
    for snapshot in std::iter::once(&main).chain(&alternatives) {
        active.push(ActiveRoute::from_json(snapshot).map_err(|e| ToolError::new(ToolError::INTERNAL, e))?);
    }
    if legs.len() > 1 {
        if let Some(base) = &mut active[0].choice_base {
            base.tail = ChoiceTail::from_legs(legs.into_iter().skip(1), have_offroad);
        }
    }
    Ok((route_reply(&mut main, alternatives), active.into_iter().map(Arc::new).collect()))
}

fn route_reply(main: &mut Value, alternatives: Vec<Value>) -> Value {
    let m = main.as_object_mut().expect("object");
    m.insert("alternatives".into(), Value::Array(alternatives));
    let mut out = Map::new();
    out.insert("ok".into(), json!(true));
    out.extend(std::mem::take(m));
    Value::Object(out)
}

/// Read-only probe using the retained route and the caller's router. Check for cancellation between router calls.
pub fn drive_choice(core: &NavCore, req: &MapRouteReq, base: Option<&ActiveRoute>, cancelled: &dyn Fn() -> bool) -> Result<Value, ToolError> {
    if req.mode != TravelMode::Drive {
        return Ok(no_drive_choice(req, "Route choices are available for driving on roads"));
    }
    let Some(base) = base else {
        return Ok(no_drive_choice(req, "The active route is no longer available"));
    };
    let reached = base.state.lock().unwrap_or_else(|e| e.into_inner()).reached;
    let Some(suffix) = base.choice_suffix(req, reached) else {
        return Ok(no_drive_choice(req, "The active route does not match the remaining stops and destination"));
    };
    let cancelled_reply = || no_drive_choice(req, "The route choice was cancelled");
    if cancelled() {
        return Ok(cancelled_reply());
    }
    let mut stops: Vec<&MapEnd> = vec![&req.from];
    stops.extend(req.via.iter());
    stops.push(&req.to);
    let nr = leg_request(req, stops[0], stops[1], true);
    let (first, have_offroad) = core.navigate(nr.clone())?;
    if cancelled() {
        return Ok(cancelled_reply());
    }
    if !first.ok {
        let prep = crate::TilePrep { state: crate::FetchState::Offline, ..Default::default() };
        return Ok(failure(&first, req, &prep, (0, 1), stops.len() - 1));
    }
    let Some(ends) = road_leg_ends(&first) else {
        return Ok(no_drive_choice(req, "Route choices require a complete road route"));
    };
    if ends[1] != suffix.join {
        return Ok(no_drive_choice(req, "The next stop snaps to a different point on the active route"));
    }
    let assemble = |leg: &Directions| {
        let legs = std::iter::once(leg).chain(suffix.legs.iter().map(|l| l.directions.as_ref())).collect::<Vec<_>>();
        route_object(&legs, &stops, req.mode, req.land_access, suffix.have_offroad.unwrap_or(have_offroad))
    };
    let mut main = assemble(&first);
    let mut alternatives: Vec<Value> = Vec::new();
    if req.alternatives > 0 {
        let alternatives_found = core.alternatives(&nr, req.alternatives)?;
        if cancelled() {
            return Ok(cancelled_reply());
        }
        for mut d in alternatives_found {
            if road_leg_ends(&d) != Some(ends) {
                continue;
            }
            // The road-only alternatives call does not compute last-mile warnings for these same snaps.
            d.warnings.clone_from(&first.warnings);
            let alternative = assemble(&d);
            if alternative["geometry"] != main["geometry"] && !alternatives.iter().any(|a| a["geometry"] == alternative["geometry"]) {
                alternatives.push(alternative);
            }
        }
    }
    let check = NEXT_DRIVE_CHOICE.fetch_add(1, Ordering::Relaxed);
    for (i, snapshot) in std::iter::once(&mut main).chain(&mut alternatives).enumerate() {
        snapshot["route_id"] = json!(format!("choice:{check}:{i}"));
        if !suffix.legs.is_empty() {
            // Progress can attach these same native legs when it loads a candidate snapshot.
            snapshot["base_route_id"] = json!(base.id);
        }
    }
    Ok(route_reply(&mut main, alternatives))
}

// ---- following the route ---------------------------------------------------------------------------------------------

struct Man {
    json: Value,
    begin_m: f64,
    end_m: f64,
    duration_s: f64,
    class: &'static str,
    elev_gain: Option<i64>,
    elev_loss: Option<i64>,
    end_pt: (f64, f64),
}

struct ProgState {
    last_m: f64,
    /// The furthest along the route a fix has matched (set back when the route is really driven back along).
    max_m: f64,
    /// How many of the route's stops (its via points, in order) have been reached.
    reached: usize,
    off_count: usize,
    fixes: usize,
}

/// A segment's closest point to a fix: (segment, distance along the route, offset in metres, the point).
type Hit = (usize, f64, f64, (f64, f64));

#[derive(Clone)]
struct ChoiceLeg {
    directions: Arc<Directions>,
    ends: [(f64, f64); 2],
}

struct ChoiceTail {
    legs: Vec<ChoiceLeg>,
    have_offroad: bool,
}

impl ChoiceTail {
    fn from_legs(legs: impl Iterator<Item = Directions>, have_offroad: bool) -> Option<Self> {
        let legs = legs.map(|d| Some(ChoiceLeg { ends: road_leg_ends(&d)?, directions: Arc::new(d) })).collect::<Option<Vec<_>>>()?;
        if legs.windows(2).any(|pair| pair[0].ends[1] != pair[1].ends[0]) {
            return None;
        }
        Some(Self { legs, have_offroad })
    }
}

struct ChoiceBase {
    to: Value,
    via: Vec<Value>,
    tail: Option<ChoiceTail>,
}

struct ChoiceSuffix<'a> {
    join: (f64, f64),
    legs: &'a [ChoiceLeg],
    have_offroad: Option<bool>,
}

/// A route held for `cs_map_progress`: its points, distances along it, maneuvers, and the fix-to-fix state (where the last fix
/// matched, how many fixes in a row were off the route).
pub struct ActiveRoute {
    pub id: String,
    pts: Vec<(f64, f64)>,
    cum: Vec<f64>,
    mans: Vec<Man>,
    total_m: f64,
    total_s: f64,
    /// Where along the route each stop (via point) is, in order.
    vias: Vec<f64>,
    choice_base: Option<ChoiceBase>,
    state: Mutex<ProgState>,
}

impl ActiveRoute {
    /// From a route object as `route()` returns it (also how a route from an earlier session is loaded again).
    pub fn from_json(r: &Value) -> Result<ActiveRoute, String> {
        let id = r["route_id"].as_str().ok_or("the route has no route_id")?.to_string();
        let pts = decode_polyline6(r["geometry"].as_str().ok_or("the route has no geometry")?);
        if pts.len() < 2 {
            return Err("the route geometry has fewer than two points".into());
        }
        let cum = cumulative(&pts);
        let at = |i: usize| cum.get(i).copied().unwrap_or_else(|| *cum.last().unwrap());
        let mut mans = Vec::new();
        for m in r["maneuvers"].as_array().ok_or("the route has no maneuvers")? {
            let b = m["begin_index"].as_u64().ok_or("a maneuver has no begin_index")? as usize;
            let e = m["end_index"].as_u64().ok_or("a maneuver has no end_index")? as usize;
            let class = match m["kind"].as_str() {
                Some("offroad") => "offroad",
                Some("offroad_follow") => "follow",
                _ => "road",
            };
            mans.push(Man {
                json: m.clone(),
                begin_m: at(b),
                end_m: at(e),
                duration_s: m["duration_s"].as_f64().unwrap_or(0.0),
                class,
                elev_gain: m["elev_gain_m"].as_i64(),
                elev_loss: m["elev_loss_m"].as_i64(),
                end_pt: pts.get(e).copied().unwrap_or(pts[pts.len() - 1]),
            });
        }
        if mans.is_empty() {
            return Err("the route has no maneuvers".into());
        }
        let total_m = *cum.last().unwrap();
        let total_s = r["duration_s"].as_f64().unwrap_or_else(|| mans.iter().map(|m| m.duration_s).sum());
        let vias: Vec<_> = mans.iter().filter(|m| m.json["type"] == "via").map(|m| m.begin_m).collect();
        let choice_base = r["via"].as_array()
            .filter(|via| r["mode"] == "drive" && r["routing"] == "road" && via.len() == vias.len() && r["to"].is_object())
            .map(|via| ChoiceBase { to: r["to"].clone(), via: via.clone(), tail: None });
        Ok(ActiveRoute { id, pts, cum, mans, total_m, total_s, vias, choice_base, state: Mutex::new(ProgState { last_m: 0.0, max_m: 0.0, reached: 0, off_count: 0, fixes: 0 }) })
    }

    fn via_index(&self, via: usize) -> Option<usize> {
        let index = self.mans.iter().filter(|m| m.json["type"] == "via").nth(via)?.json["begin_index"].as_u64()? as usize;
        (index < self.pts.len()).then_some(index)
    }

    fn choice_suffix(&self, req: &MapRouteReq, reached: usize) -> Option<ChoiceSuffix<'_>> {
        let base = self.choice_base.as_ref()?;
        let via = base.via.get(reached..)?;
        let same_end = |end: &MapEnd, saved: &Value| {
            let json = end.json(None);
            ["id", "name", "lat", "lon"].into_iter().all(|k| saved[k] == json[k])
        };
        if !same_end(&req.to, &base.to) || via.len() != req.via.len() || !req.via.iter().zip(via).all(|(end, saved)| same_end(end, saved)) {
            return None;
        }
        if via.is_empty() {
            return Some(ChoiceSuffix { join: *self.pts.last()?, legs: &[], have_offroad: None });
        }
        let tail = base.tail.as_ref()?;
        let legs = tail.legs.get(reached..)?;
        let join = self.pts[self.via_index(reached)?];
        // The combined geometry shares the incoming stop point with the unchanged outgoing leg.
        if legs.len() != via.len() || legs.first()?.ends[0] != join {
            return None;
        }
        Some(ChoiceSuffix { join, legs, have_offroad: Some(tail.have_offroad) })
    }

    /// The maneuver a distance along the route falls in: the last one that has begun, leaving the final arrival (a point, not a
    /// stretch) to be the "next" one.
    fn man_at(&self, m: f64) -> usize {
        let n = self.mans.len();
        let limit = if n > 1 && self.mans[n - 1].end_m <= self.mans[n - 1].begin_m + 1e-6 { n - 1 } else { n };
        let mut ix = 0;
        for i in 0..limit {
            if self.mans[i].begin_m <= m + 1e-6 {
                ix = i;
            }
        }
        ix
    }

    /// The closest point to `p` of each segment whose start lies in `[lo_m, hi_m]` along the route, in route order, and
    /// whether that point is inside the segment (not one of its ends). A closest point further along than `hi_m` is left out.
    fn hits(&self, p: (f64, f64), lo_m: f64, hi_m: f64) -> Vec<(Hit, bool)> {
        let k = p.0.to_radians().cos();
        let xy = |q: (f64, f64)| ((q.1 - p.1) * k * 111_320.0, (q.0 - p.0) * 110_574.0);
        let first = self.cum.partition_point(|c| *c < lo_m).saturating_sub(1);
        let mut out = Vec::new();
        for i in first..self.pts.len() - 1 {
            if self.cum[i] > hi_m {
                break;
            }
            let (a, b) = (xy(self.pts[i]), xy(self.pts[i + 1]));
            let (dx, dy) = (b.0 - a.0, b.1 - a.1);
            let n = dx * dx + dy * dy;
            let t = if n == 0.0 { 0.0 } else { (((0.0 - a.0) * dx + (0.0 - a.1) * dy) / n).clamp(0.0, 1.0) };
            let off = (a.0 + t * dx).hypot(a.1 + t * dy);
            let along = self.cum[i] + t * (self.cum[i + 1] - self.cum[i]);
            if along > hi_m {
                continue;
            }
            let pt = (self.pts[i].0 + t * (self.pts[i + 1].0 - self.pts[i].0), self.pts[i].1 + t * (self.pts[i + 1].1 - self.pts[i].1));
            out.push(((i, along, off, pt), t > 0.0 && t < 1.0));
        }
        out
    }

    /// The closest point of the route to `p` among the segments whose start lies in `[lo_m, hi_m]` along it (the first of them
    /// along the route when several are as close).
    fn nearest(&self, p: (f64, f64), lo_m: f64, hi_m: f64) -> Option<Hit> {
        let mut best: Option<Hit> = None;
        for (h, _) in self.hits(p, lo_m, hi_m) {
            if best.is_none_or(|x| h.2 < x.2) {
                best = Some(h);
            }
        }
        best
    }

    /// Where `p` is on the route in `[lo_m, hi_m]`, going on from the last fix. Every pass of the route by `p` (a segment
    /// whose closest point is inside it, or that is closer than the segments before and after it) that is about as near as
    /// the nearest one (within `margin`) is a candidate, unless it lies more than `slack` behind the furthest point reached;
    /// candidates less than [`PASS_APART_M`] apart are one pass, the nearer of them. Of the passes the one the least far on
    /// from the last fix is taken (going back counts [`BACK_COST`] times as far). So on a street the route uses both ways (in
    /// to a stop and out again) the fix stays on the pass it was on, moves to the way out at the stop, and does not go back
    /// to the way in. None when there is no candidate.
    fn continuing(&self, p: (f64, f64), lo_m: f64, hi_m: f64, st: &ProgState, margin: f64, slack: f64) -> Option<Hit> {
        let hits = self.hits(p, lo_m, hi_m);
        let best = hits.iter().map(|h| h.0 .2).fold(f64::INFINITY, f64::min);
        let mut passes: Vec<Hit> = Vec::new();
        for (j, (h, inside)) in hits.iter().enumerate() {
            let lowest = (j == 0 || h.2 <= hits[j - 1].0 .2) && (j + 1 == hits.len() || h.2 <= hits[j + 1].0 .2);
            if !(*inside || lowest) || h.2 > best + margin || h.1 < st.max_m - slack {
                continue;
            }
            match passes.last_mut() {
                Some(prev) if h.1 - prev.1 < PASS_APART_M => {
                    if h.2 < prev.2 {
                        *prev = *h;
                    }
                }
                _ => passes.push(*h),
            }
        }
        let mut pick: Option<(f64, Hit)> = None;
        for h in passes {
            let step = h.1 - st.last_m;
            let cost = if step >= 0.0 { step } else { -step * BACK_COST };
            if pick.is_none_or(|x| cost < x.0) {
                pick = Some((cost, h));
            }
        }
        pick.map(|x| x.1)
    }

    /// Where a fix is on the route. See [`ProgressReq`].
    pub fn progress(&self, q: &ProgressReq) -> Value {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if q.reset {
            *st = ProgState { last_m: 0.0, max_m: 0.0, reached: 0, off_count: 0, fixes: 0 };
        }
        let p = (q.lat, q.lon);
        let acc = q.accuracy_m.unwrap_or(0.0).max(0.0);
        // near the last match first; the whole route only when that finds nothing on it
        let tol_for = |m: f64, base: f64| -> f64 {
            let i = self.man_at(m);
            let t = if self.mans[i].class == "road" { base } else { base * OFFROAD_TOLERANCE };
            t.max(acc)
        };
        // then anywhere on the route, still going on from the last fix (for the first fix of a route that is from its start:
        // where the route goes out and comes back along one road, a drive that begins there is on the way out, with the stop
        // at the far end still ahead); and with nothing on the route that way (a fix off the route, a route driven back
        // along), the nearest point of the whole route
        let (margin, slack) = (PASS_MARGIN_M.max(acc).min(PASS_MARGIN_MAX_M), BACK_SLACK_M.max(acc).min(BACK_SLACK_MAX_M));
        // Stops are visited in order: nothing is matched beyond the next stop that has not been reached (but for the
        // arrival distance past it, where reaching it is seen). A fix that is only near a later part of the route is off the
        // route, and the app's new route from there goes through every stop still ahead.
        let cap = self.vias.get(st.reached).map_or(f64::MAX, |v| *v + q.arrive_m.max(0.0));
        let mut hit = None;
        if st.fixes > 0 {
            let windowed = self.continuing(p, st.last_m - WINDOW_BACK_M, (st.last_m + WINDOW_AHEAD_M).min(cap), &st, margin, slack);
            hit = windowed.filter(|w| w.2 <= tol_for(w.1, q.off_route_m));
        }
        if hit.is_none() {
            hit = self.continuing(p, 0.0, cap, &st, margin, slack).filter(|w| w.2 <= tol_for(w.1, q.off_route_m));
        }
        if hit.is_none() {
            hit = self.nearest(p, 0.0, cap);
        }
        if hit.is_none() {
            // nothing of the route lies before the stop (the stop is where the route begins)
            hit = self.nearest(p, 0.0, f64::MAX);
        }
        let (seg, along, offset, matched) = hit.expect("a route has segments");
        let on_route = offset <= tol_for(along, q.off_route_m);
        st.fixes += 1;
        if on_route {
            st.off_count = 0;
            st.last_m = along;
            st.max_m = if along + slack < st.max_m { along } else { st.max_m.max(along) };
            while st.reached < self.vias.len() && along >= self.vias[st.reached] - q.arrive_m.max(0.0) {
                st.reached += 1;
            }
        } else {
            st.off_count += 1;
        }
        let off_route = st.off_count >= q.off_route_fixes;
        let off_count = st.off_count;
        let fix_no = st.fixes;
        let stops_reached = st.reached;
        drop(st);

        let remaining_m = (self.total_m - along).max(0.0);
        let ci = self.man_at(along);
        let cur = &self.mans[ci];
        let span = cur.end_m - cur.begin_m;
        let frac_left = if span > 0.0 { ((cur.end_m - along) / span).clamp(0.0, 1.0) } else { 0.0 };
        let remaining_s = cur.duration_s * frac_left + self.mans[ci + 1..].iter().map(|m| m.duration_s).sum::<f64>();
        let arrived = on_route && remaining_m <= q.arrive_m;

        let man_view = |i: usize, dist: f64| -> Value {
            let m = &self.mans[i].json;
            let mut v = json!({
                "index": m["index"], "kind": m["kind"], "type": m["type"], "instruction": m["instruction"], "street_names": m["street_names"],
                "streets": m["streets"], "begin_streets": m["begin_streets"],
                "travel": m["travel"], "lat": m["lat"], "lon": m["lon"], "distance_m": round_py(dist.max(0.0), 1),
                "length_m": m["distance_m"], "cardinal": m["cardinal"], "bearing_deg": m["bearing_deg"],
            });
            if self.mans[i].class != "road" {
                v["follow"] = m["follow"].clone();
                v["elev_gain_m"] = m["elev_gain_m"].clone();
                v["elev_loss_m"] = m["elev_loss_m"].clone();
                v["grade_class"] = m["grade_class"].clone();
            }
            if let Some(l) = m.get("lanes") {
                v["lanes"] = l.clone();
            }
            v
        };
        let next = if ci + 1 < self.mans.len() { Some(man_view(ci + 1, self.mans[ci + 1].begin_m - along)) } else { None };
        let then = if ci + 2 < self.mans.len() { Some(man_view(ci + 2, self.mans[ci + 2].begin_m - self.mans[ci + 1].begin_m)) } else { None };

        // off-road: where to head, how far, and the climb on the way
        let leg = if cur.class != "road" {
            let t = cur.end_pt;
            Some(json!({
                "kind": cur.json["kind"],
                "target": {"lat": round_py(t.0, 6), "lon": round_py(t.1, 6)},
                "bearing_deg": bearing_deg(p, t).round() as i64 % 360,
                "cardinal": cardinal(bearing_deg(p, t)),
                "distance_m": round_py(haversine_m(p.0, p.1, t.0, t.1), 1),
                "climb_m": cur.elev_gain,
                "descent_m": cur.elev_loss,
                "grade_class": cur.json["grade_class"],
                "travel": cur.json["travel"],
            }))
        } else {
            None
        };

        let route_bearing = bearing_deg(self.pts[seg], self.pts[seg + 1]);
        let mut remaining = Map::new();
        remaining.insert("distance_m".into(), json!(round_py(remaining_m, 1)));
        remaining.insert("duration_s".into(), json!(remaining_s.round() as i64));
        if let Some(eta) = q.now.as_deref().and_then(|n| chrono::DateTime::parse_from_rfc3339(n.trim()).ok()) {
            let at = eta + chrono::Duration::seconds(remaining_s.round() as i64);
            remaining.insert("eta".into(), json!(at.to_rfc3339_opts(chrono::SecondsFormat::Secs, false)));
        }
        json!({
            "route_id": self.id,
            "fix": fix_no,
            "matched": {
                "lat": round_py(matched.0, 6), "lon": round_py(matched.1, 6), "distance_along_m": round_py(along, 1),
                "offset_m": round_py(offset, 1), "segment": seg, "route_bearing_deg": route_bearing.round() as i64 % 360,
            },
            "on_route": on_route,
            "off_route": off_route,
            "off_route_count": off_count,
            "arrived": arrived,
            "stops_reached": stops_reached,
            "progress": round_py(if self.total_m > 0.0 { along / self.total_m } else { 1.0 }, 4),
            "remaining": Value::Object(remaining),
            "total": {"distance_m": round_py(self.total_m, 1), "duration_s": self.total_s.round() as i64},
            "current": man_view(ci, 0.0),
            "next": next,
            "then": then,
            "leg": leg,
        })
    }
}

/// A fix and the thresholds. `route` is read by the caller (the active route is found by `route_id`, or loaded from the `route` object).
pub struct ProgressReq {
    pub lat: f64,
    pub lon: f64,
    pub accuracy_m: Option<f64>,
    pub now: Option<String>,
    pub reset: bool,
    /// More than this far from the route (metres; the GPS accuracy if that is larger; twice as much on an off-road leg).
    pub off_route_m: f64,
    /// ... for this many fixes in a row is `off_route`.
    pub off_route_fixes: usize,
    /// Within this of the end is `arrived`.
    pub arrive_m: f64,
}

impl ProgressReq {
    pub fn from_json(v: &Value) -> Result<ProgressReq, ToolError> {
        let bad = |m: String| ToolError::new(ToolError::BAD_ARGUMENTS, m);
        let o = v.as_object().ok_or_else(|| bad("the request must be a JSON object".into()))?;
        for k in o.keys() {
            if !["route_id", "route", "lat", "lon", "accuracy_m", "heading_deg", "speed_mps", "now", "reset", "off_route_m", "off_route_fixes", "arrive_m"].contains(&k.as_str()) {
                return Err(bad(format!("{k}: not allowed")));
            }
        }
        let num = |k: &str| -> Result<Option<f64>, ToolError> {
            match o.get(k) {
                None | Some(Value::Null) => Ok(None),
                Some(x) => x.as_f64().filter(|f| f.is_finite()).map(Some).ok_or_else(|| bad(format!("{k}: must be a number"))),
            }
        };
        let lat = num("lat")?.filter(|x| x.abs() <= 90.0).ok_or_else(|| bad("lat: a number from -90 to 90 is required".into()))?;
        let lon = num("lon")?.filter(|x| x.abs() <= 180.0).ok_or_else(|| bad("lon: a number from -180 to 180 is required".into()))?;
        let off_route_m = num("off_route_m")?.unwrap_or(OFF_ROUTE_M);
        if off_route_m <= 0.0 {
            return Err(bad("off_route_m: must be above 0".into()));
        }
        let fixes = match o.get("off_route_fixes") {
            None | Some(Value::Null) => OFF_ROUTE_FIXES,
            Some(n) => n.as_u64().filter(|n| (1..=20).contains(n)).ok_or_else(|| bad("off_route_fixes: must be 1 to 20".into()))? as usize,
        };
        Ok(ProgressReq {
            lat,
            lon,
            accuracy_m: num("accuracy_m")?,
            now: o.get("now").and_then(Value::as_str).map(str::to_string),
            reset: o.get("reset").and_then(Value::as_bool).unwrap_or(false),
            off_route_m,
            off_route_fixes: fixes,
            arrive_m: num("arrive_m")?.unwrap_or(ARRIVE_M),
        })
    }
}

/// The routes the handle keeps for `cs_map_progress`, newest last.
#[derive(Default)]
pub struct RouteStore {
    routes: Mutex<VecDeque<Arc<ActiveRoute>>>,
}

impl RouteStore {
    /// Load the full progress snapshot. A candidate can inherit its unchanged native legs
    /// while the source route is still stored and the remaining stops and geometry agree.
    pub fn load_snapshot(&self, snapshot: &Value) -> Result<Arc<ActiveRoute>, String> {
        let mut route = ActiveRoute::from_json(snapshot)?;
        if let Some(tail) = snapshot["base_route_id"].as_str().and_then(|id| self.get(id)).and_then(|source| {
            let base = source.choice_base.as_ref()?;
            let target = route.choice_base.as_ref()?;
            let tail = base.tail.as_ref()?;
            let passed = base.via.len().checked_sub(target.via.len())?;
            if target.via.is_empty() || target.to != base.to || target.via != base.via[passed..]
                || route.pts[route.via_index(0)?..] != source.pts[source.via_index(passed)?..]
            {
                return None;
            }
            Some(ChoiceTail { legs: tail.legs.get(passed..)?.to_vec(), have_offroad: tail.have_offroad })
        }) {
            if let Some(base) = &mut route.choice_base {
                base.tail = Some(tail);
            }
        }
        let route = Arc::new(route);
        self.add(std::slice::from_ref(&route));
        Ok(route)
    }

    pub fn add(&self, routes: &[Arc<ActiveRoute>]) {
        let mut g = self.routes.lock().unwrap_or_else(|e| e.into_inner());
        for r in routes {
            g.retain(|x| x.id != r.id);
            g.push_back(r.clone());
        }
        while g.len() > KEEP_ROUTES {
            g.pop_front();
        }
    }

    pub fn get(&self, id: &str) -> Option<Arc<ActiveRoute>> {
        self.routes.lock().unwrap_or_else(|e| e.into_inner()).iter().find(|r| r.id == id).cloned()
    }
}

/// The full already-computed tool route for the navigation page, never sent to the language model.
pub(crate) fn tool_snapshot(d: &Directions, from: MapEnd, to: MapEnd, mode: TravelMode, land: Boundary, have_offroad: bool) -> Value {
    let mut route = route_object(std::slice::from_ref(d), &[&from, &to], mode, land, have_offroad);
    route.as_object_mut().expect("route object").insert("ok".into(), json!(true));
    route.as_object_mut().expect("route object").insert("alternatives".into(), json!([]));
    route
}

#[cfg(test)]
mod foot_tests {
    use super::*;
    use cache_offroad::directions::EndInfo;

    fn step(kind: &str, mode: Option<&str>, start: (f64, f64), end: (f64, f64), km: f64) -> Step {
        Step {
            index: 0, kind: kind.into(), type_: if kind == "road" { "continue".into() } else { "offroad".into() }, mode: mode.map(String::from),
            street_names: vec![], streets: vec![], begin_streets: vec![], distance_m: None, distance_km: km, distance_mi: km * 0.621371,
            duration_s: 60, bearing_deg: Some(90), cardinal: Some("E".into()), elev_gain_m: None, elev_loss_m: None, grade_class: None,
            terrain: None, start, end, instruction: None, follow: None, lanes: vec![],
        }
    }

    fn directions(mode: TravelMode, tail_mode: &str) -> Directions {
        let pts = [(42.5, -113.8), (42.5, -113.79), (42.5, -113.78)];
        let steps = vec![step("road", None, pts[0], pts[1], 0.82), step("offroad", Some(tail_mode), pts[1], pts[2], 0.82)];
        let e = |p: (f64, f64)| EndInfo { lat: p.0, lon: p.1, snap_distance_m: 0, public_road: false };
        Directions {
            ok: true, route_id: "t".into(), mode, from: Some(e(pts[0])), to: Some(e(pts[2])), distance_km: 1.64, distance_mi: 1.02, duration_s: 120,
            major_roads: vec![], steps, shape: encode_polyline6(&pts), routing: "offroad".into(), leg_params: (150.0, 60.0, 150.0),
            warnings: vec![], errors: vec![], notes: vec![], data_gap: false, unpaved_km: 0.0, hov3_km: 0.0,
        }
    }

    fn end(lat: f64, lon: f64) -> MapEnd {
        MapEnd { id: None, name: None, lat, lon, osm_category: None, arrival: None }
    }

    #[test]
    fn a_drive_with_a_foot_tail_reports_the_foot_distance_and_other_routes_do_not() {
        let (a, b) = (end(42.5, -113.8), end(42.5, -113.78));
        let drive = route_object(&[directions(TravelMode::Drive, "foot")], &[&a, &b], TravelMode::Drive, Boundary::Pragmatic, true);
        let foot = drive["totals"]["foot_m"].as_f64().expect("foot_m on a drive with a foot tail");
        assert!((foot - drive["totals"]["offroad_m"].as_f64().unwrap()).abs() < 1.0, "{foot}");
        assert!(foot > 800.0, "{foot}");
        // a road-only drive has none
        let mut road = directions(TravelMode::Drive, "foot");
        road.steps.truncate(1);
        let road = route_object(&[road], &[&a, &b], TravelMode::Drive, Boundary::Pragmatic, true);
        assert!(road["totals"].get("foot_m").is_none());
        // a tail that is not on foot, and the other modes, say nothing
        let moto = route_object(&[directions(TravelMode::Drive, "4w")], &[&a, &b], TravelMode::Drive, Boundary::Pragmatic, true);
        assert!(moto["totals"].get("foot_m").is_none());
        let bike = route_object(&[directions(TravelMode::Bike, "foot")], &[&a, &b], TravelMode::Bike, Boundary::Pragmatic, true);
        assert!(bike["totals"].get("foot_m").is_none());
    }
}
