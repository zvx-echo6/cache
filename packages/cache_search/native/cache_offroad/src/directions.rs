//! Turn-by-turn directions. Port of the reference server `directions.py` (`POST /api/directions`): one Valhalla road
//! route; when an end is too far from the road network the off-road router runs between that end's road
//! point and the requested point (last mile) and is stitched on; when Valhalla finds no edges the whole
//! trip is off-road. Off-road runs become decision-point legs (`offroad_legs`).
//!
//! Differences from the reference server are listed in DESIGN-OFFROAD.md: no reverse-geocode of the ends (`near` is null),
//! no PostGIS names for follow legs (null), and walk/bike use the same unified search with only that mode
//! seeded (the reference server sends them through its A/B/C scenario handlers).
use crate::cost::{Mode, Variant};
use crate::elevation::ElevationSource;
use crate::grid::haversine_m;
use crate::offroad_legs::*;
use crate::pack::PackSource;
use crate::router::{Boundary, RequestMode, RouteError, RouteOptions, RouteRequest, Router};
use crate::snap::{plan_end, route_planned_with, EndPlan};
use crate::valhalla::{decode_polyline6, encode_polyline6, CostingOpts, EndOptions, Maneuver, RouteEnd, Valhalla, ValhallaError};
use serde_json::{json, Value};

/// A road piece of a route: its steps, its points, its maneuvers and its length.
type RoadPiece = (Vec<Step>, Vec<(f64, f64)>, Vec<Maneuver>, f64);

/// An off-road piece of a route: its steps, its points and its length.
/// Steps, shape, km, and whether missing elevation data was routed around.
type OffroadPiece = (Vec<Step>, Vec<(f64, f64)>, f64, bool);

pub const DEFAULT_OFFROAD_SNAP_M: f64 = 150.0;
/// Drive, destination end: the trip is a plain road drive (no off-road tail) when a drivable road that is not a track lies within
/// this many metres of the destination. Otherwise it drives to the road end and goes on foot (vehicle on roads, then foot only).
/// One number for every destination: nothing about the kind of place is read.
pub const DRIVE_END_ROAD_M: f64 = 150.0;
pub const DEFAULT_MERGE_BEARING_DEG: f64 = 60.0;
pub const DEFAULT_MIN_LEG_M: f64 = 150.0;
/// Where the Valhalla tiles end, (S, W, N, E): the reference server's North America default.
/// The error message of an off-road mode where no off-road data covers an end (code `not_set_up`).
pub const OFFROAD_DATA_MISSING: &str = "Off-road directions need off-road data for this area (the off-road pack and the elevation file), and none is installed for it";
pub const COVERAGE_BBOX: (f64, f64, f64, f64) = (7.0, -169.0, 84.0, -52.0);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TravelMode {
    Drive,
    Walk,
    Bike,
    /// Off-road the whole way on foot: trails and open ground (the unified search with only foot seeded).
    OffroadFoot,
    /// Off-road the whole way by vehicle: the reference server's unified Auto search over 4x4, ATV, two-wheeler and foot, switching at
    /// parking lots, trailheads and road ends (on foot for the last part where no vehicle can go).
    OffroadVehicle,
    /// Off-road the whole way by dirt bike (Bike > Dirt bike on the screen): the 2w slot with the `moto` profile; roads by Valhalla
    /// `motorcycle` costing with `use_trails`. Only passes between the screen and the engine: the assistant's tool never names it.
    OffroadMoto,
    /// Off-road the whole way by quad (ATV > Quad): the 4w profile alone.
    OffroadFourW,
    /// Off-road the whole way by side-by-side (ATV > Side-by-side): the 4w slot with the `sxs` profile.
    OffroadSxs,
}
impl TravelMode {
    pub fn name(self) -> &'static str {
        match self {
            TravelMode::Drive => "drive",
            TravelMode::Walk => "walk",
            TravelMode::Bike => "bike",
            TravelMode::OffroadFoot => "offroad_foot",
            TravelMode::OffroadVehicle => "offroad_vehicle",
            TravelMode::OffroadMoto => "offroad_moto",
            TravelMode::OffroadFourW => "offroad_4w",
            TravelMode::OffroadSxs => "offroad_sxs",
        }
    }
    pub fn from_name(s: &str) -> Option<TravelMode> {
        match s {
            "drive" => Some(TravelMode::Drive),
            "walk" => Some(TravelMode::Walk),
            "bike" => Some(TravelMode::Bike),
            "offroad_foot" => Some(TravelMode::OffroadFoot),
            "offroad_vehicle" => Some(TravelMode::OffroadVehicle),
            "offroad_moto" => Some(TravelMode::OffroadMoto),
            "offroad_4w" => Some(TravelMode::OffroadFourW),
            "offroad_sxs" => Some(TravelMode::OffroadSxs),
            _ => None,
        }
    }
    pub fn costing(self) -> &'static str {
        match self {
            TravelMode::Drive => "auto",
            TravelMode::Walk => "pedestrian",
            TravelMode::Bike => "bicycle",
            TravelMode::OffroadFoot => "pedestrian",
            TravelMode::OffroadVehicle => "auto",
            TravelMode::OffroadMoto => "motorcycle",
            TravelMode::OffroadFourW | TravelMode::OffroadSxs => "auto",
        }
    }
    /// Off-road router request mode: drive and offroad_vehicle mix vehicle/4w/2w/foot; walk and offroad_foot = foot; bike = 2w.
    pub fn router_mode(self) -> RequestMode {
        match self {
            TravelMode::Drive | TravelMode::OffroadVehicle => RequestMode::Auto,
            TravelMode::Walk | TravelMode::OffroadFoot => RequestMode::Single(Mode::Foot),
            TravelMode::Bike | TravelMode::OffroadMoto => RequestMode::Single(Mode::TwoW),
            TravelMode::OffroadFourW | TravelMode::OffroadSxs => RequestMode::Single(Mode::FourW),
        }
    }
    /// Which profile fills the slot of the router mode: the dirt bike's or the side-by-side's, else the standard one.
    pub fn variant(self) -> Variant {
        match self {
            TravelMode::OffroadMoto => Variant::Moto,
            TravelMode::OffroadSxs => Variant::Sxs,
            _ => Variant::Standard,
        }
    }
    /// The off-road modes route the whole trip with the off-road router (no road route first), and only where the
    /// off-road data covers both ends.
    pub fn offroad_only(self) -> bool {
        matches!(
            self,
            TravelMode::OffroadFoot | TravelMode::OffroadVehicle | TravelMode::OffroadMoto | TravelMode::OffroadFourW | TravelMode::OffroadSxs
        )
    }
    /// The pieces of a router result: for the dirt bike, quad and side-by-side (one machine over the whole trip), the road stretches are
    /// Valhalla legs ([`pieces_with_road_legs`]); every other mode as the reference server does it.
    pub fn pieces(self, result: &crate::router::RouteResult) -> Vec<Piece> {
        match self {
            TravelMode::OffroadMoto | TravelMode::OffroadFourW | TravelMode::OffroadSxs => pieces_with_road_legs(result, ROAD_LEG_MIN_M),
            _ => pieces_from_result(result),
        }
    }
    /// The Valhalla costing and options for a road piece of an off-road route travelled in the router mode `piece_mode`
    /// ("foot", "2w", "4w", "vehicle"): the dirt bike rides roads with `motorcycle` costing preferring trails; the quad and the
    /// side-by-side drive with highways avoided and tracks preferred; the other off-road modes are as they always were.
    pub fn road_costing(self, piece_mode: &str) -> (&'static str, CostingOpts) {
        match (self, piece_mode) {
            (TravelMode::OffroadMoto, "vehicle" | "2w") => ("motorcycle", CostingOpts { use_trails: Some(1.0), ..Default::default() }),
            (TravelMode::OffroadFourW | TravelMode::OffroadSxs, "vehicle" | "4w") => ("auto", CostingOpts { use_highways: Some(0.0), use_tracks: Some(1.0), ..Default::default() }),
            (_, "vehicle" | "4w") => ("auto", CostingOpts::default()),
            (_, "foot") => ("pedestrian", CostingOpts::default()),
            (_, "2w") => ("bicycle", CostingOpts::default()),
            _ => ("auto", CostingOpts::default()),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OffroadChoice {
    Auto,
    Never,
    Always,
}
impl OffroadChoice {
    pub fn from_name(s: &str) -> Option<OffroadChoice> {
        match s {
            "auto" => Some(OffroadChoice::Auto),
            "never" => Some(OffroadChoice::Never),
            "always" => Some(OffroadChoice::Always),
            _ => None,
        }
    }
}

#[derive(Debug, Clone)]
pub struct DirectionsRequest {
    pub from: (f64, f64),
    pub to: (f64, f64),
    pub mode: TravelMode,
    pub offroad: OffroadChoice,
    pub offroad_snap_m: f64,
    pub merge_bearing_deg: f64,
    pub min_leg_m: f64,
    /// Land-access mode of the off-road search (the reference server's directions always use pragmatic).
    pub boundary: Boundary,
    /// Optional OSM category hints of the two ends (seed the unified search like the reference server's start/end_category).
    pub from_category: Option<String>,
    pub to_category: Option<String>,
    /// The end is a place's arrival point from the places data (a terminal, an entrance, a parking): it is where people go,
    /// so it snaps to its own nearest road and is never moved to a public road (`snap`).
    pub from_arrival: bool,
    pub to_arrival: bool,
    /// The way the vehicle is heading at `from`, degrees clockwise from north (a re-route from a moving vehicle): the route
    /// then starts forward, not with a U-turn.
    pub from_heading_deg: Option<f64>,
    /// Drive only: avoid highways / tolls where there is a reasonable alternative (Valhalla `use_highways` / `use_tolls` 0 on `auto`).
    pub avoid_highways: bool,
    pub avoid_tolls: bool,
}

impl DirectionsRequest {
    pub fn new(from: (f64, f64), to: (f64, f64), mode: TravelMode) -> Self {
        DirectionsRequest {
            from, to, mode, offroad: OffroadChoice::Auto, offroad_snap_m: DEFAULT_OFFROAD_SNAP_M,
            merge_bearing_deg: DEFAULT_MERGE_BEARING_DEG, min_leg_m: DEFAULT_MIN_LEG_M, boundary: Boundary::Pragmatic,
            from_category: None, to_category: None, from_arrival: false, to_arrival: false, from_heading_deg: None,
            avoid_highways: false, avoid_tolls: false,
        }
    }
}

#[derive(Debug, Clone)]
pub struct DirectionsError {
    pub code: String,
    pub message: String,
    pub valhalla_code: Option<i64>,
}
impl DirectionsError {
    fn new(code: &str, message: impl Into<String>) -> Self {
        DirectionsError { code: code.into(), message: message.into(), valhalla_code: None }
    }
    fn to_json(&self) -> Value {
        json!({"code": self.code, "message": self.message, "valhalla_code": self.valhalla_code})
    }
}

#[derive(Debug, Clone)]
pub struct Warning {
    pub message: String,
    pub reason: Option<String>,
    pub end: String,
    pub road_point: (f64, f64),
    pub gap_m: i64,
    /// Whether the off-road data covers the end away from the road (when it does, the router itself found no way).
    pub covered: bool,
}

#[derive(Debug, Clone)]
pub struct EndInfo {
    pub lat: f64,
    pub lon: f64,
    pub snap_distance_m: i64,
    /// The end was moved past service roads to a public road (`snap`): its snap distance is how people get to the car, not
    /// a gap to the road network. Not in the response.
    pub public_road: bool,
}

#[derive(Debug, Clone)]
pub struct Directions {
    pub ok: bool,
    pub route_id: String,
    pub mode: TravelMode,
    pub from: Option<EndInfo>,
    pub to: Option<EndInfo>,
    pub distance_km: f64,
    pub distance_mi: f64,
    pub duration_s: i64,
    pub major_roads: Vec<(String, f64)>,
    pub steps: Vec<Step>,
    /// polyline6
    pub shape: String,
    /// "road" | "offroad"
    pub routing: String,
    pub leg_params: (f64, f64, f64), // offroad_snap_m, merge_bearing_deg, min_leg_m
    pub warnings: Vec<Warning>,
    pub errors: Vec<DirectionsError>,
    /// Plain-words notes about how an off-road route was made (see `router::RouteResult::notes`). Not in [`Directions::to_json`]
    /// (the reference server's shape, and the assistant's); the map's route object carries them.
    pub notes: Vec<String>,
    /// Part of the off-road data the route needed was missing (see `router::RouteResult::data_gap`); the route went around it.
    pub data_gap: bool,
    /// Drive on tiles with track grade data: the route was cut before a track a car may not take (see [`RoughTrack`]).
    pub rough_track: Option<RoughTrack>,
    /// Drive on tiles with track grade data: km of the road route that are unpaved (compacted surface or worse).
    pub unpaved_km: f64,
}

/// The road route of a Drive stops at the last edge before a refused track: grade3 to grade5, `4wd_only=yes` on any road, or a
/// track with its own `sac_scale` above hiking (the track grade Lua marks them; docs in cache-packs recipes/routing-tiles.md).
#[derive(Debug, Clone)]
pub struct RoughTrack {
    /// Where the road route was cut (lat, lon).
    pub at: (f64, f64),
    /// An off-road piece was built from the cut to the destination, so no offer is needed.
    pub tail_built: bool,
}

/// The warning's wording, one for every refused-track stop (no separate 4WD-only state).
pub const ROUGH_TRACK_WARNING: &str = "rough track, may need 4WD";
/// Unpaved road below this many metres is not mentioned in the route note.
pub const UNPAVED_NOTE_MIN_M: f64 = 100.0;

/// Where a Drive route is cut and how much of what is kept is unpaved.
struct CarCheck {
    /// Shape index of the first refused edge's start: the route ends there.
    cut: Option<usize>,
    unpaved_km: f64,
}

/// `trip` ended at shape point `cut`: its maneuvers are clipped there and a destination maneuver is added.
fn cut_trip(trip: &crate::valhalla::Trip, cut: usize) -> crate::valhalla::Trip {
    let shape: Vec<(f64, f64)> = trip.shape[..=cut].to_vec();
    let len_km = |a: usize, b: usize| -> f64 { shape[a..=b].windows(2).map(|w| haversine_m(w[0].0, w[0].1, w[1].0, w[1].1)).sum::<f64>() / 1000.0 };
    let mut maneuvers: Vec<Maneuver> = Vec::new();
    for m in &trip.maneuvers {
        if m.begin_shape_index >= cut as i64 {
            break;
        }
        let mut m = m.clone();
        if m.end_shape_index > cut as i64 {
            let b = m.begin_shape_index.max(0) as usize;
            let whole = m.length_km;
            m.end_shape_index = cut as i64;
            m.length_km = len_km(b, cut);
            if whole > 0.0 {
                m.time_s *= (m.length_km / whole).min(1.0);
            }
        }
        maneuvers.push(m);
    }
    let mut arrive = maneuvers.last().cloned().unwrap_or_else(|| trip.maneuvers[0].clone());
    arrive.instruction = format!("Your route ends here: {ROUGH_TRACK_WARNING}.");
    arrive.kind = 4;
    arrive.length_km = 0.0;
    arrive.time_s = 0.0;
    arrive.begin_shape_index = cut as i64;
    arrive.end_shape_index = cut as i64;
    arrive.lanes = vec![];
    arrive.begin_streets = vec![];
    maneuvers.push(arrive);
    let length_km = maneuvers.iter().map(|m| m.length_km).sum();
    let time_s = maneuvers.iter().map(|m| m.time_s).sum();
    crate::valhalla::Trip { shape_encoded: encode_polyline6(&shape), shape, maneuvers, length_km, time_s }
}

impl DirectionsRequest {
    /// "" or what is avoided ("highways", "tolls", "highways+tolls"): part of the route id.
    fn avoid_key(&self) -> String {
        if self.mode != TravelMode::Drive {
            return String::new();
        }
        [(self.avoid_highways, "highways"), (self.avoid_tolls, "tolls")].iter().filter(|(on, _)| *on).map(|(_, n)| *n).collect::<Vec<_>>().join("+")
    }
    /// The Valhalla costing options of the road route of this request: Drive's avoid toggles.
    pub fn road_opts(&self) -> CostingOpts {
        if self.mode != TravelMode::Drive {
            return CostingOpts::default();
        }
        CostingOpts { use_highways: self.avoid_highways.then_some(0.0), use_tolls: self.avoid_tolls.then_some(0.0), ..Default::default() }
    }
}

impl Directions {
    /// The reference server's `/api/directions` response body.
    pub fn to_json(&self) -> Value {
        if !self.ok {
            return json!({"ok": false, "route_id": self.route_id, "mode": self.mode.name(), "costing": self.mode.costing(),
                          "errors": self.errors.iter().map(|e| e.to_json()).collect::<Vec<_>>()});
        }
        let end = |e: &Option<EndInfo>| e.as_ref().map(|e| json!({"lat": e.lat, "lon": e.lon, "snap_distance_m": e.snap_distance_m, "near": null}));
        let mut body = json!({
            "ok": true, "route_id": self.route_id, "mode": self.mode.name(), "costing": self.mode.costing(),
            "from": end(&self.from), "to": end(&self.to),
            "summary": {"distance_km": self.distance_km, "distance_mi": self.distance_mi, "duration_s": self.duration_s,
                        "step_count": self.steps.len(),
                        "major_roads": self.major_roads.iter().map(|(n, k)| json!({"name": n, "distance_km": k})).collect::<Vec<_>>()},
            "steps": self.steps.iter().map(|s| s.to_json()).collect::<Vec<_>>(),
            "shape": self.shape, "routing": self.routing,
            "leg_params": {"offroad_snap_m": self.leg_params.0, "merge_bearing_deg": self.leg_params.1, "min_leg_m": self.leg_params.2, "simplify_m": SIMPLIFY_M},
            "errors": [],
        });
        if !self.warnings.is_empty() {
            body["warnings"] = Value::Array(
                self.warnings
                    .iter()
                    .map(|w| json!({"code": "offroad_unavailable", "message": w.message, "reason": w.reason, "end": w.end,
                                    "road_point": {"lat": round_py(w.road_point.0, 6), "lon": round_py(w.road_point.1, 6)}, "gap_m": w.gap_m}))
                    .collect(),
            );
        }
        body
    }
}

fn in_coverage(lat: f64, lon: f64) -> bool {
    let (s, w, n, e) = COVERAGE_BBOX;
    s <= lat && lat <= n && w <= lon && lon <= e
}

/// The reference server's route id; a land access other than pragmatic (the reference server's only one) is part of the key, so the same trip under another
/// land access is another route.
fn route_id(frm: (f64, f64), to: (f64, f64), mode: &str, boundary: Boundary, version: &str, avoid: &str) -> String {
    use sha2::{Digest, Sha256};
    let mode = if boundary == Boundary::Pragmatic { mode.to_string() } else { format!("{mode}|{}", boundary.name()) };
    // the same trip with highways or tolls avoided is another route
    let mode = if avoid.is_empty() { mode } else { format!("{mode}|{avoid}") };
    let key = format!("{:.6},{:.6}|{:.6},{:.6}|{}|{}", frm.0, frm.1, to.0, to.1, mode, version);
    Sha256::digest(key.as_bytes()).iter().take(8).map(|b| format!("{:02x}", b)).collect()
}

fn valhalla_failure(e: &ValhallaError, frm: (f64, f64), to: (f64, f64)) -> DirectionsError {
    if e.timeout {
        return DirectionsError::new("upstream_timeout", "Valhalla did not answer in time");
    }
    let text = if e.message.is_empty() { "Valhalla error".to_string() } else { e.message.clone() };
    let mk = |code: &str| DirectionsError { code: code.into(), message: text.clone(), valhalla_code: e.code };
    match e.code {
        Some(442) | Some(443) => mk("no_route"),
        Some(170) | Some(171) => {
            if !(in_coverage(frm.0, frm.1) && in_coverage(to.0, to.1)) {
                mk("out_of_coverage")
            } else {
                mk("too_far")
            }
        }
        Some(154) => mk("too_far"),
        _ => mk("internal"),
    }
}

fn maneuver_type_name(t: i64) -> String {
    const N: [&str; 44] = [
        "none", "start", "start_right", "start_left", "destination", "destination_right", "destination_left", "becomes",
        "continue", "slight_right", "right", "sharp_right", "uturn_right", "uturn_left", "sharp_left", "left", "slight_left",
        "ramp_straight", "ramp_right", "ramp_left", "exit_right", "exit_left", "stay_straight", "stay_right", "stay_left",
        "merge", "roundabout_enter", "roundabout_exit", "ferry_enter", "ferry_exit", "transit", "transit_transfer",
        "transit_remain_on", "transit_connection_start", "transit_connection_transfer", "transit_connection_destination",
        "post_transit_connection_destination", "merge_right", "merge_left", "elevator_enter", "steps_enter", "escalator_enter",
        "building_enter", "building_exit",
    ];
    if (0..44).contains(&t) {
        N[t as usize].to_string()
    } else {
        format!("unknown_{t}")
    }
}

fn build_steps(maneuvers: &[Maneuver], shape: &[(f64, f64)]) -> Vec<Step> {
    let last = shape.len() as i64 - 1;
    let mut steps = Vec::new();
    for (i, m) in maneuvers.iter().enumerate() {
        let b = m.begin_shape_index.clamp(0, last.max(0));
        let e = m.end_shape_index.clamp(0, last.max(0));
        let (start, end) = (shape[b as usize], shape[e as usize]);
        let mut bearing = m.bearing_after;
        if bearing.is_none() && b < last {
            bearing = Some(bearing_deg(start, shape[b as usize + 1]));
        }
        if bearing.is_none() {
            bearing = m.bearing_before;
        }
        let km = m.length_km;
        steps.push(Step {
            index: i,
            kind: "road".into(),
            type_: maneuver_type_name(m.kind),
            mode: None,
            street_names: m.street_names.clone(),
            streets: m.streets.clone(),
            begin_streets: m.begin_streets.clone(),
            distance_m: None,
            distance_km: round_py(km, 2),
            distance_mi: round_py(km * KM_TO_MI, 2),
            duration_s: round_i(m.time_s),
            bearing_deg: bearing.map(|b| round_i(b).rem_euclid(360)),
            cardinal: bearing.map(|b| cardinal(b).to_string()),
            elev_gain_m: None,
            elev_loss_m: None,
            grade_class: None,
            terrain: None,
            start: pt(start),
            end: pt(end),
            instruction: Some(m.instruction.clone()),
            follow: None,
            lanes: m.lanes.clone(),
        });
    }
    steps
}

fn major_roads(maneuvers: &[Maneuver]) -> Vec<(String, f64)> {
    let mut totals: Vec<(String, f64)> = Vec::new();
    for m in maneuvers {
        let Some(n) = m.street_names.first() else { continue };
        if let Some(t) = totals.iter_mut().find(|t| &t.0 == n) {
            t.1 += m.length_km;
        } else {
            totals.push((n.clone(), m.length_km));
        }
    }
    // Python sorted(..., reverse=True) is stable w.r.t. the original order for ties
    totals.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap());
    totals.into_iter().take(3).map(|(n, k)| (n, round_py(k, 2))).collect()
}

/// Everything directions needs.
pub struct Env<'a> {
    pub pack: &'a dyn PackSource,
    pub elevation: &'a dyn ElevationSource,
    pub valhalla: &'a dyn Valhalla,
    pub options: RouteOptions,
    /// Names for follow legs (the reference server reads PostGIS entry_points; Cache has no such table, so None).
    pub namer: Option<Namer<'a>>,
    /// Mixed into route_id (the reference server: the git sha).
    pub version: String,
    /// The routing tiles carry the track grade marks (`track_grade: 1` in their current.json). Without it the Drive post-check is skipped.
    pub track_grade: bool,
}

pub struct Assembled {
    pub steps: Vec<Step>,
    pub shape: Vec<(f64, f64)>,
    pub maneuvers: Vec<Maneuver>,
    pub km: f64,
}

pub type ADirResult<T> = Result<T, DirectionsError>;

impl Env<'_> {
    fn valhalla_route(&self, frm: (f64, f64), to: (f64, f64), costing: &str, opts: &CostingOpts) -> ADirResult<crate::valhalla::Trip> {
        self.valhalla.route_with(&RouteEnd::at(frm), &RouteEnd::at(to), costing, opts).map_err(|e| valhalla_failure(&e, frm, to))
    }

    /// `drive_tail`: the tail past the road end of a Drive route: vehicle on roads, then foot only (no 2w, no 4w).
    fn run_offroad_router(&self, frm: (f64, f64), to: (f64, f64), req: &DirectionsRequest, from_cat: Option<&String>, to_cat: Option<&String>, drive_tail: bool) -> Result<crate::router::RouteResult, RouteError> {
        let mut rr = RouteRequest::new(frm, to, req.mode.router_mode(), req.boundary);
        if drive_tail && req.mode == TravelMode::Drive {
            rr.start_modes = Some(vec![Mode::Vehicle]);
            rr.end_modes = Some(vec![Mode::Foot]);
            rr.limit_modes = Some(vec![Mode::Vehicle, Mode::Foot]);
        }
        rr.collect_detail = true;
        rr.variant = req.mode.variant();
        rr.start_category = from_cat.cloned();
        rr.end_category = to_cat.cloned();
        Router { pack: self.pack, elevation: self.elevation, valhalla: self.valhalla, opts: self.options.clone() }.route(&rr)
    }

    pub fn assemble_offroad(&self, pieces: &[Piece], req: &DirectionsRequest) -> ADirResult<Assembled> {
        let mut steps: Vec<Step> = Vec::new();
        let mut shape: Vec<(f64, f64)> = Vec::new();
        let mut maneuvers: Vec<Maneuver> = Vec::new();
        let mut raw_m = 0.0;
        for (n, piece) in pieces.iter().enumerate() {
            let is_last = n == pieces.len() - 1;
            let mut got: Option<RoadPiece> = None;
            if let PieceKind::Road { start, end } = &piece.kind {
                let (costing, opts) = req.mode.road_costing(&piece.mode);
                match self.valhalla_route(*start, *end, costing, &opts) {
                    Ok(trip) => {
                        let pts = trip.shape.clone();
                        let mut new = build_steps(&trip.maneuvers, &pts);
                        if !is_last {
                            new.retain(|st| !(st.type_.starts_with("destination") && st.distance_km == 0.0));
                        }
                        if let Some(f) = new.first_mut() {
                            f.duration_s += round_i(piece.extra_s);
                        }
                        got = Some((new, pts, trip.maneuvers.clone(), trip.length_km * 1000.0));
                    }
                    Err(err) => {
                        if piece.cells.is_none() {
                            return Err(err);
                        }
                    }
                }
            }
            if got.is_none() {
                let cells = piece.cells.as_ref().unwrap();
                let after = match &piece.kind {
                    PieceKind::Offroad { after_switch } => *after_switch,
                    PieceKind::Road { .. } => false,
                };
                let (new, raw) = offroad_steps(cells, &piece.mode, req.merge_bearing_deg, req.min_leg_m, after, piece.extra_s, self.namer);
                let pts: Vec<(f64, f64)> = cells.lat.iter().cloned().zip(cells.lon.iter().cloned()).collect();
                got = Some((new, pts, vec![], raw.iter().map(|r| r.0).sum()));
            }
            let (new, pts, mans, m) = got.unwrap();
            steps.extend(new);
            for p in pts {
                if shape.last() != Some(&p) {
                    shape.push(p);
                }
            }
            maneuvers.extend(mans);
            raw_m += m;
        }
        for (i, st) in steps.iter_mut().enumerate() {
            st.index = i;
        }
        Ok(Assembled { steps, shape, maneuvers, km: raw_m / 1000.0 })
    }

    /// Drive: is there a drivable road that is not a track within [`DRIVE_END_ROAD_M`] of `p`? Reads every edge of the road
    /// router (auto costing) within that radius and ignores `use` = track. When the router lists none (it cannot say, or there is
    /// nothing within the radius) the distance of the route's own end, `road_end`, decides.
    fn drive_end_on_road(&self, p: (f64, f64), road_end: (f64, f64)) -> bool {
        let near = self.valhalla.candidates(p.0, p.1, "auto", &EndOptions { radius_m: Some(DRIVE_END_ROAD_M.ceil() as u32), ..Default::default() });
        if near.is_empty() {
            return haversine_m(p.0, p.1, road_end.0, road_end.1) <= DRIVE_END_ROAD_M;
        }
        near.iter().any(|c| c.distance_m <= DRIVE_END_ROAD_M && c.use_.as_deref() != Some("track"))
    }

    /// Drive on tiles with track grade data: walk the route's own edges (`trace_route`, edge_walk) and find the first edge a car may
    /// not take (`hov_type` "HOV-3" from the track grade Lua) and the unpaved km before it. The cut is at that edge's start, which is the
    /// end of the last allowed edge. None when the edges cannot be read (the route is then left as the router made it).
    fn car_check(&self, trip: &crate::valhalla::Trip) -> Option<CarCheck> {
        let trace = self.valhalla.trace_route(&trip.shape_encoded).ok()?;
        if trace.edges.is_empty() {
            return None;
        }
        let last = trip.shape.len().checked_sub(1)?;
        let mut cut = None;
        let mut unpaved_km = 0.0;
        for e in &trace.edges {
            if e.car_refused() {
                // an edge refused from the very start leaves nothing to stop before: the route stays as it is
                let b = e.begin_shape_index.unwrap_or(0).max(0) as usize;
                if b > 0 && b <= last {
                    cut = Some(b);
                }
                break;
            }
            if e.unpaved == Some(true) {
                unpaved_km += e.length_km.unwrap_or(0.0);
            }
        }
        Some(CarCheck { cut, unpaved_km })
    }

    fn offroad_error(e: &RouteError) -> DirectionsError {
        match e {
            RouteError::TooLong { .. } => DirectionsError::new("route_too_long", e.to_string()),
            _ => DirectionsError::new("no_route", e.to_string()),
        }
    }

    fn last_mile(&self, a: (f64, f64), b: (f64, f64), req: &DirectionsRequest, after_road: bool, from_cat: Option<&String>, to_cat: Option<&String>) -> ADirResult<OffroadPiece> {
        let result = self.run_offroad_router(a, b, req, from_cat, to_cat, after_road).map_err(|e| Self::offroad_error(&e))?;
        let mut pieces = req.mode.pieces(&result);
        if after_road {
            if let Some(p) = pieces.first_mut() {
                if let PieceKind::Offroad { after_switch } = &mut p.kind {
                    *after_switch = true;
                }
            }
        }
        let asm = self.assemble_offroad(&pieces, req)?;
        if asm.steps.is_empty() {
            return Err(DirectionsError::new("no_route", "Off-road router returned no usable path"));
        }
        Ok((asm.steps, asm.shape, asm.km, result.data_gap))
    }

    fn fail(&self, req: &DirectionsRequest, rid: &str, e: DirectionsError) -> Directions {
        Directions {
            ok: false, route_id: rid.into(), mode: req.mode, from: None, to: None, distance_km: 0.0, distance_mi: 0.0,
            duration_s: 0, major_roads: vec![], steps: vec![], shape: String::new(), routing: String::new(),
            leg_params: (req.offroad_snap_m, req.merge_bearing_deg, req.min_leg_m), warnings: vec![], errors: vec![e], notes: vec![], data_gap: false, rough_track: None, unpaved_km: 0.0,
        }
    }

    fn offroad_response(&self, req: &DirectionsRequest, rid: &str) -> Directions {
        let result = match self.run_offroad_router(req.from, req.to, req, req.from_category.as_ref(), req.to_category.as_ref(), false) {
            Ok(r) => r,
            Err(e) => return self.fail(req, rid, Self::offroad_error(&e)),
        };
        let pieces = req.mode.pieces(&result);
        let asm = match self.assemble_offroad(&pieces, req) {
            Ok(a) => a,
            Err(e) => return self.fail(req, rid, e),
        };
        if asm.steps.is_empty() {
            return self.fail(req, rid, DirectionsError::new("no_route", "Off-road router returned no usable path"));
        }
        let km = asm.km;
        let first = asm.steps.first().unwrap().start;
        let last = asm.steps.last().unwrap().end;
        Directions {
            ok: true,
            route_id: rid.into(),
            mode: req.mode,
            from: Some(end_info(req.from, first)),
            to: Some(end_info(req.to, last)),
            distance_km: round_py(km, 2),
            distance_mi: round_py(km * KM_TO_MI, 2),
            duration_s: asm.steps.iter().map(|s| s.duration_s).sum(),
            major_roads: major_roads(&asm.maneuvers),
            steps: asm.steps,
            shape: encode_polyline6(&asm.shape),
            routing: "offroad".into(),
            leg_params: (req.offroad_snap_m, req.merge_bearing_deg, req.min_leg_m),
            warnings: vec![],
            errors: vec![],
            notes: result.notes.clone(),
            data_gap: result.data_gap,
            rough_track: None,
            unpaved_km: 0.0,
        }
    }

    /// `POST /api/directions`.
    pub fn directions(&self, req: &DirectionsRequest) -> Directions {
        let rid = route_id(req.from, req.to, req.mode.name(), req.boundary, &self.version, &req.avoid_key());
        if req.mode.offroad_only() {
            if !(self.pack.covers(req.from.0, req.from.1) && self.pack.covers(req.to.0, req.to.1)) {
                return self.fail(req, &rid, DirectionsError::new("not_set_up", OFFROAD_DATA_MISSING));
            }
            return self.offroad_response(req, &rid);
        }
        if req.offroad == OffroadChoice::Always {
            return self.offroad_response(req, &rid);
        }
        let (from, to) = self.plan_ends(req);
        let (trip, from, to) = match route_planned_with(self.valhalla, &from, &to, req.mode.costing(), &req.road_opts()) {
            Ok(t) => t,
            Err(e) => {
                let e = valhalla_failure(&e, req.from, req.to);
                if req.offroad == OffroadChoice::Auto && e.code == "too_far" {
                    return self.offroad_response(req, &rid);
                }
                return self.fail(req, &rid, e);
            }
        };
        self.directions_for_trip(req, &rid, trip, (from.public_road, to.public_road))
    }

    /// How the two ends snap to the roads (`snap`: past service roads to a public road).
    fn plan_ends(&self, req: &DirectionsRequest) -> (EndPlan, EndPlan) {
        let c = req.mode.costing();
        let mut from = plan_end(self.valhalla, req.from, c, !req.from_arrival);
        if c == "auto" {
            from.end.opts.heading_deg = req.from_heading_deg;
        }
        (from, plan_end(self.valhalla, req.to, c, !req.to_arrival))
    }

    /// Alternative road routes between the same two points (Valhalla's `alternates`), best first, each as full directions
    /// with its own route id (`<id>-1`, `<id>-2`). Road only: an end away from the roads gets no off-road leg here, so callers
    /// offer these only for a route that has none. Empty when the router gives no alternatives.
    pub fn alternatives(&self, req: &DirectionsRequest, count: usize) -> Vec<Directions> {
        if req.offroad == OffroadChoice::Always || req.mode.offroad_only() || count == 0 {
            return vec![];
        }
        let rid = route_id(req.from, req.to, req.mode.name(), req.boundary, &self.version, &req.avoid_key());
        let mut road_only = req.clone();
        road_only.offroad = OffroadChoice::Never;
        let (from, to) = self.plan_ends(req);
        let public = (from.public_road, to.public_road);
        self.valhalla
            .alternatives_with(&from.end, &to.end, req.mode.costing(), count, &req.road_opts())
            .into_iter()
            .enumerate()
            .map(|(i, t)| self.directions_for_trip(&road_only, &format!("{rid}-{}", i + 1), t, public))
            .filter(|d| d.ok)
            .collect()
    }

    /// Directions from a Valhalla trip: the steps, and (for `Auto`) the off-road lead and tail when an end is away from the road.
    /// `public_road` says which ends (from, to) were moved past service roads to a public road: that gap is how people get to
    /// the car, so it gets no off-road leg and no warning (project decision, 2026-10-29).
    fn directions_for_trip(&self, req: &DirectionsRequest, rid: &str, mut trip: crate::valhalla::Trip, public_road: (bool, bool)) -> Directions {
        let rid = rid.to_string();
        if trip.shape.is_empty() || trip.maneuvers.is_empty() {
            return self.fail(req, &rid, DirectionsError::new("no_route", "No route found"));
        }
        // Drive on tiles with track grade data: stop before a track a car may not take, and count the unpaved road kept.
        let (mut rough_at, mut unpaved_km) = (None, 0.0);
        if req.mode == TravelMode::Drive && self.track_grade {
            if let Some(chk) = self.car_check(&trip) {
                unpaved_km = chk.unpaved_km;
                if let Some(cut) = chk.cut {
                    rough_at = Some(trip.shape[cut]);
                    trip = cut_trip(&trip, cut);
                }
            }
        }
        let shape = trip.shape.clone();
        let mut steps = build_steps(&trip.maneuvers, &shape);
        let mut km = trip.length_km;
        let mut distance_km = round_py(km, 2);
        let mut distance_mi = round_py(km * KM_TO_MI, 2);
        let mut duration_s = round_i(trip.time_s);
        let mut from_end = end_info(req.from, shape[0]);
        let mut to_end = end_info(req.to, *shape.last().unwrap());
        let mut warnings = Vec::new();
        let mut routing = "road".to_string();
        let mut data_gap = false;
        let mut tail_built = false;
        let mut out_shape = trip.shape_encoded.clone();
        if req.offroad == OffroadChoice::Auto {
            let (mut lead, mut tail) = (None, None);
            for (end, p, road, public) in [("from", req.from, shape[0], public_road.0), ("to", req.to, *shape.last().unwrap(), public_road.1)] {
                // Drive's destination: a drivable non-track road within DRIVE_END_ROAD_M makes it a plain road drive. Every other end
                // (the start, and the other modes) keeps the distance of the route's own road snap.
                let on_road = if end == "to" && req.mode == TravelMode::Drive {
                    self.drive_end_on_road(p, road)
                } else {
                    haversine_m(p.0, p.1, road.0, road.1) <= req.offroad_snap_m
                };
                if public || on_road {
                    continue;
                }
                let (a, b) = if end == "from" { (p, road) } else { (road, p) };
                let (fc, tc) = if end == "from" { (req.from_category.as_ref(), None) } else { (None, req.to_category.as_ref()) };
                match self.last_mile(a, b, req, end == "to", fc, tc) {
                    Err(e) => warnings.push(Warning {
                        message: e.message.clone(),
                        reason: if e.code == "no_route" { None } else { Some(e.code.clone()) },
                        end: end.into(),
                        road_point: road,
                        gap_m: round_i(haversine_m(p.0, p.1, road.0, road.1)),
                        covered: self.pack.covers(p.0, p.1),
                    }),
                    Ok(got) => {
                        if end == "from" {
                            lead = Some(got)
                        } else {
                            tail = Some(got)
                        }
                    }
                }
            }
            data_gap = lead.as_ref().is_some_and(|l| l.3) || tail.as_ref().is_some_and(|t| t.3);
            tail_built = tail.is_some();
            if lead.is_some() || tail.is_some() {
                routing = "offroad".into();
                if tail.is_some() {
                    steps.retain(|st| !(st.type_.starts_with("destination") && st.distance_km == 0.0));
                }
                let mut all: Vec<Step> = Vec::new();
                if let Some(l) = &lead {
                    all.extend(l.0.clone());
                }
                all.extend(steps);
                if let Some(t) = &tail {
                    all.extend(t.0.clone());
                }
                steps = all;
                for (i, st) in steps.iter_mut().enumerate() {
                    st.index = i;
                }
                let mut pts: Vec<(f64, f64)> = Vec::new();
                let parts: [&[(f64, f64)]; 3] = [lead.as_ref().map_or(&[][..], |l| &l.1[..]), &shape[..], tail.as_ref().map_or(&[][..], |t| &t.1[..])];
                for part in parts {
                    for p in part {
                        if pts.last() != Some(p) {
                            pts.push(*p);
                        }
                    }
                }
                out_shape = encode_polyline6(&pts);
                km += lead.as_ref().map_or(0.0, |l| l.2) + tail.as_ref().map_or(0.0, |t| t.2);
                distance_km = round_py(km, 2);
                distance_mi = round_py(km * KM_TO_MI, 2);
                duration_s = steps.iter().map(|s| s.duration_s).sum();
                from_end = end_info(req.from, steps.first().unwrap().start);
                to_end = end_info(req.to, steps.last().unwrap().end);
            }
        }
        from_end.public_road = public_road.0;
        to_end.public_road = public_road.1;
        Directions {
            ok: true,
            route_id: rid,
            mode: req.mode,
            from: Some(from_end),
            to: Some(to_end),
            distance_km,
            distance_mi,
            duration_s,
            major_roads: major_roads(&trip.maneuvers),
            steps,
            shape: out_shape,
            routing,
            leg_params: (req.offroad_snap_m, req.merge_bearing_deg, req.min_leg_m),
            warnings,
            errors: vec![],
            notes: vec![],
            data_gap,
            rough_track: rough_at.map(|at| RoughTrack { at, tail_built }),
            unpaved_km,
        }
    }
}

fn end_info(p: (f64, f64), snap: (f64, f64)) -> EndInfo {
    EndInfo { lat: round_py(p.0, 6), lon: round_py(p.1, 6), snap_distance_m: round_i(haversine_m(p.0, p.1, snap.0, snap.1)), public_road: false }
}

/// Used by tests: decode the response shape.
pub fn shape_points(d: &Directions) -> Vec<(f64, f64)> {
    decode_polyline6(&d.shape)
}
