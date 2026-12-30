//! `route()`: the unified Auto search. Port of the reference server `router.py::_route_auto` (+ `_auto_eligible_modes`,
//! `_spatial_eligible_modes`, `_eligible_modes_from_category`, `_auto_bbox`, `_check_cell_budget`,
//! `_fetch_auto_rasters`, `_build_mvum_by_mode`, `_render_unified_path`). Explicit single-mode requests use the same search
//! with only that mode seeded.
use crate::astar::{astar_multigoal_multimode, MultiModeInput};
use crate::cost::*;
use crate::grid::{self, haversine_m, GridMeta};
use crate::mvum;
use crate::pack::{Layer, PackSource};
use crate::transitions;
use crate::elevation::ElevationSource;
use crate::valhalla::{LocateSnap, NetworkRoute, Valhalla};
use serde_json::{json, Value};
use std::collections::{BTreeSet, HashMap};
use std::time::Instant;

pub const AUTO_SNAP_TIGHT_M: f64 = 5.0;
pub const AUTO_SNAP_RELAXED_M: f64 = 100.0;
pub const FLAT_TERRAIN_DELTA_M: f64 = 5.0;
pub const FLAT_SAMPLE_RADIUS_M: f64 = 50.0;
pub const CORRIDOR_PAD_KM: f64 = 10.0;
pub const CORRIDOR_ENDPOINT_PAD_KM: f64 = 5.0;
pub const DEFAULT_MAX_CELLS: usize = 20_000_000;

/// Notes a route can carry (plain words, shown with the route).
pub const NOTE_MOTO_FALLBACK: &str = "This off-road data has no dirt bike trail rules yet, so ATV trail rules were used.";
pub const NOTE_SXS_FALLBACK: &str = "No side-by-side trail rules yet, so roads open to full-size vehicles were used.";
pub const NOTE_NO_LAND_RULES: &str = "Cache has no land rules for this area. Check local access before you go.";

const PAVED: [&str; 9] = [
    "motorway", "trunk", "primary", "secondary", "tertiary", "unclassified", "residential", "service", "service_other",
];
const TRACK_USE: [&str; 1] = ["track"];
const PATH_USE: [&str; 6] = ["path", "footway", "cycleway", "bridleway", "steps", "pedestrian"];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Boundary {
    Strict,
    Pragmatic,
    Emergency,
}
impl Boundary {
    pub fn id(self) -> i64 {
        match self {
            Boundary::Strict => 0,
            Boundary::Pragmatic => 1,
            Boundary::Emergency => 2,
        }
    }
    pub fn name(self) -> &'static str {
        ["strict", "pragmatic", "emergency"][self.id() as usize]
    }
    pub fn from_name(s: &str) -> Option<Boundary> {
        match s {
            "strict" => Some(Boundary::Strict),
            "pragmatic" => Some(Boundary::Pragmatic),
            "emergency" => Some(Boundary::Emergency),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RequestMode {
    Auto,
    Single(Mode),
}

#[derive(Debug, Clone)]
pub struct RouteRequest {
    /// (lat, lon)
    pub start: (f64, f64),
    pub end: (f64, f64),
    pub mode: RequestMode,
    pub boundary: Boundary,
    /// per-mode multiplier on on-network cells; missing = 1.0
    pub network_affinity: Option<HashMap<Mode, f64>>,
    /// OSM "key:value" hints used to seed Auto (same table as the reference server); None = spatial probe via Valhalla.
    pub start_category: Option<String>,
    pub end_category: Option<String>,
    /// Explicit seed modes (foot is always added); override the category / spatial seeding when set.
    pub start_modes: Option<Vec<Mode>>,
    pub end_modes: Option<Vec<Mode>>,
    /// Auto only: the modes a route may use at all (foot is always added). Mode changes into any other mode are left out of the
    /// search, so a route seeded `[Vehicle]` to `[Foot]` cannot pass through 2w or 4w on the way. None = no limit (the faithful port).
    /// Drive's tail past the road end sets it to vehicle and foot.
    pub limit_modes: Option<Vec<Mode>>,
    /// (month, day) for seasonal MVUM checks; None = no seasonal check (what the reference server's API does).
    pub mvum_on_date: Option<(u32, u32)>,
    /// Record per-cell path detail (elevation, class, trail, step time) for directions.
    pub collect_detail: bool,
    /// Which profile fills the 2w or 4w slot of a single-mode search (dirt bike, side-by-side); standard everywhere else.
    pub variant: Variant,
}
impl RouteRequest {
    pub fn new(start: (f64, f64), end: (f64, f64), mode: RequestMode, boundary: Boundary) -> Self {
        RouteRequest { start, end, mode, boundary, network_affinity: None, start_category: None, end_category: None, start_modes: None, end_modes: None, limit_modes: None, mvum_on_date: None, collect_detail: false, variant: Variant::Standard }
    }
}

#[derive(Debug, Clone)]
pub struct RouteOptions {
    /// Grid cell cap (the reference server: 20M; the phone: about 8M).
    pub max_cells: usize,
    pub bbox_pad_deg: f64,
    pub bbox_max_span_deg: f64,
    pub corridor_pad_km: f64,
    pub corridor_endpoint_pad_km: f64,
    pub transition_buffer_m: f64,
}
impl Default for RouteOptions {
    fn default() -> Self {
        RouteOptions {
            max_cells: DEFAULT_MAX_CELLS,
            bbox_pad_deg: 0.02,
            bbox_max_span_deg: 2.0,
            corridor_pad_km: CORRIDOR_PAD_KM,
            corridor_endpoint_pad_km: CORRIDOR_ENDPOINT_PAD_KM,
            transition_buffer_m: 5000.0,
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum RouteError {
    #[error("Route is too long for Auto routing; choose closer start and end points")]
    TooLong { estimated: usize, max: usize },
    #[error("Failed to load terrain: {0}")]
    Terrain(String),
    #[error("Endpoint outside grid bounds")]
    OutsideGrid,
    #[error("No unified route found")]
    NoRoute,
}

#[derive(Debug, Clone)]
pub struct PathCell {
    pub row: i64,
    pub col: i64,
    pub mode: Mode,
    pub lat: f64,
    pub lon: f64,
}

#[derive(Debug, Clone)]
pub struct Segment {
    pub mode: Mode,
    /// (lon, lat)
    pub coords: Vec<(f64, f64)>,
}

#[derive(Debug, Clone)]
pub struct TransitionMark {
    pub lat: f64,
    pub lon: f64,
    pub from_mode: Mode,
    pub to_mode: Mode,
}

#[derive(Debug, Clone, Default)]
pub struct RouteStats {
    pub rows: usize,
    pub cols: usize,
    pub cells: usize,
    pub transition_cells: usize,
    pub expanded_states: u64,
    pub ms_rasters: u128,
    pub ms_layers: u128,
    pub ms_transitions: u128,
    pub ms_search: u128,
}

#[derive(Debug, Clone)]
pub struct RouteResult {
    /// "unified" (A* over cells) or "D" (the Valhalla road-to-road bypass).
    pub scenario: String,
    pub boundary: Boundary,
    pub selected_mode_set: Vec<String>,
    pub selected_mode: String,
    pub total_distance_km: f64,
    pub total_effort_minutes: f64,
    /// total effort in seconds exactly as the kernel accumulated it
    pub cost_s: f64,
    pub cells: Vec<PathCell>,
    pub segments: Vec<Segment>,
    pub transitions: Vec<TransitionMark>,
    /// full path (lon, lat), consecutive duplicates removed
    pub combined: Vec<(f64, f64)>,
    pub auto_bypass: bool,
    pub network: Option<NetworkRoute>,
    pub meta: Option<GridMeta>,
    /// per-cell detail of the travelled path (when requested): the reference server's `path_detail["unified"]`
    pub detail: Option<PathDetail>,
    pub stats: RouteStats,
    /// Plain-words notes for the person about how the route was made (data that was missing and what was used instead).
    pub notes: Vec<String>,
    /// Data the route needed was missing, so it was made without it: an elevation tile the search corridor needed (not stored,
    /// not streamed; its cells were left out of the search as if impassable, so the route goes around ground it could not see;
    /// not real terrain, and not "no tile here", sea), a pack raster tile that is in neither the pack's `tiles` nor its `covered`
    /// listing (packs that have `meta.covered_v`; in older packs an absent tile is real zeros, as the builder omits all-zero
    /// tiles), or an access-rules (MVUM) query that failed.
    pub data_gap: bool,
}

/// Per-cell detail of a travelled path (`OffrouteRouter._path_detail`).
#[derive(Debug, Clone)]
pub struct PathDetail {
    pub lat: Vec<f64>,
    pub lon: Vec<f64>,
    pub mode: Vec<Mode>,
    /// metres; None = no DEM value
    pub elev: Vec<Option<f64>>,
    /// WorldCover class (0 = unknown)
    pub terrain: Vec<u8>,
    /// trails value: 0 none, 5 road, 15 track, 25 foot trail
    pub trail: Vec<u8>,
    /// time (s) from cell k to k+1 (len n-1), from the kernel's own edge model
    pub step_s: Vec<f64>,
    pub cell_m: f64,
}

impl RouteResult {
    /// The reference server's `/api/offroute` response shape.
    pub fn to_json(&self) -> Value {
        if let Some(n) = &self.network {
            let coords: Vec<Value> = n.coords.iter().map(|&(x, y)| json!([x, y])).collect();
            let man: Vec<Value> = n
                .maneuvers
                .iter()
                .map(|m| json!({"instruction": m.instruction, "type": m.kind, "distance_km": m.length_km,
                                 "time_seconds": m.time_s, "street_names": m.street_names}))
                .collect();
            return json!({
                "status": "ok",
                "route": {"type": "FeatureCollection", "features": [
                    {"type": "Feature", "properties": {"segment_type": "network", "distance_km": n.distance_km,
                        "duration_minutes": n.duration_min, "maneuvers": man, "network_mode": "vehicle"},
                     "geometry": {"type": "LineString", "coordinates": coords.clone()}},
                    {"type": "Feature", "properties": {"segment_type": "combined", "network_mode": "vehicle"},
                     "geometry": {"type": "LineString", "coordinates": coords}}]},
                "summary": {"total_distance_km": n.distance_km, "total_effort_minutes": n.duration_min,
                            "scenario": "D", "network_mode": "vehicle", "auto_bypass": true},
                "selected_mode": "vehicle", "selected_mode_set": ["vehicle"],
            });
        }
        let mut features = Vec::new();
        for s in &self.segments {
            features.push(json!({"type": "Feature",
                "properties": {"segment_type": "unified", "mode": s.mode.name(), "network_mode": s.mode.name()},
                "geometry": {"type": "LineString", "coordinates": s.coords.iter().map(|&(x, y)| json!([x, y])).collect::<Vec<_>>()}}));
        }
        for t in &self.transitions {
            features.push(json!({"type": "Feature",
                "properties": {"segment_type": "transition", "kind": "transition", "lat": t.lat, "lon": t.lon,
                               "from_mode": t.from_mode.name(), "to_mode": t.to_mode.name()},
                "geometry": {"type": "Point", "coordinates": [t.lon, t.lat]}}));
        }
        if self.combined.len() >= 2 {
            features.push(json!({"type": "Feature",
                "properties": {"segment_type": "combined", "boundary_mode": self.boundary.name(), "scenario": "unified"},
                "geometry": {"type": "LineString", "coordinates": self.combined.iter().map(|&(x, y)| json!([x, y])).collect::<Vec<_>>()}}));
        }
        json!({
            "status": "ok",
            "route": {"type": "FeatureCollection", "features": features},
            "summary": {"total_distance_km": self.total_distance_km, "total_effort_minutes": self.total_effort_minutes,
                        "scenario": "unified", "boundary_mode": self.boundary.name(), "selected_mode_set": self.selected_mode_set},
            "selected_mode": self.selected_mode, "selected_mode_set": self.selected_mode_set, "scenario": "unified",
        })
    }
}

// ---- eligibility ------------------------------------------------------------------------------

const ALL: [Mode; 4] = [Mode::Vehicle, Mode::FourW, Mode::TwoW, Mode::Foot];
const TRACK: [Mode; 3] = [Mode::FourW, Mode::TwoW, Mode::Foot];
const PATH: [Mode; 2] = [Mode::TwoW, Mode::Foot];
const FOOT: [Mode; 1] = [Mode::Foot];

fn category_table(key: &str) -> Option<&'static [Mode]> {
    Some(match key {
        "highway:motorway" | "highway:trunk" | "highway:primary" | "highway:secondary" | "highway:tertiary"
        | "highway:unclassified" | "highway:residential" | "highway:service" | "building:*" | "amenity:*"
        | "shop:*" | "office:*" | "tourism:hotel" | "tourism:motel" | "tourism:guest_house" | "tourism:hostel"
        | "tourism:apartment" | "leisure:park" | "place:city" | "place:town" | "place:village" | "place:hamlet"
        | "place:suburb" | "place:neighbourhood" | "railway:station" => &ALL,
        "highway:track" | "highway:trailhead" => &TRACK,
        "highway:path" | "highway:bridleway" => &PATH,
        "highway:footway" | "highway:steps" | "highway:pedestrian" | "natural:*" | "place:roadless_area"
        | "place:protected_area" | "landuse:forest" | "landuse:nature_reserve" | "tourism:camp_site"
        | "tourism:picnic_site" | "tourism:viewpoint" => &FOOT,
        _ => return None,
    })
}

/// Eligible modes for an OSM "key:value" hint: exact match, then "key:*"; None if unknown.
pub fn eligible_modes_from_category(category: Option<&str>) -> Option<BTreeSet<usize>> {
    let c = category?;
    if c.is_empty() {
        return None;
    }
    let m = category_table(c).or_else(|| {
        let (k, _) = c.split_once(':')?;
        category_table(&format!("{k}:*"))
    })?;
    Some(m.iter().map(|m| m.idx()).collect())
}

fn is_terrain_flat(elev: &dyn ElevationSource, lat: f64, lon: f64) -> bool {
    let dlat = FLAT_SAMPLE_RADIUS_M / 111320.0;
    let dlon = FLAT_SAMPLE_RADIUS_M / (111320.0 * lat.to_radians().cos().max(0.01));
    let pts = [(lat, lon), (lat + dlat, lon), (lat - dlat, lon), (lat, lon + dlon), (lat, lon - dlon)];
    let mut el = Vec::new();
    for (la, lo) in pts {
        let Some((r, c)) = grid::global_pixel(la, lo) else { return false };
        match elev.read_elevation(r, c, 1, 1) {
            Ok(v) if v[0].is_finite() => el.push(v[0] as f64),
            _ => return false,
        }
    }
    let mx = el.iter().cloned().fold(f64::MIN, f64::max);
    let mn = el.iter().cloned().fold(f64::MAX, f64::min);
    (mx - mn) < FLAT_TERRAIN_DELTA_M
}

pub type SnapCache = HashMap<(u64, u64, &'static str), Option<LocateSnap>>;

fn snap<'a>(cache: &'a mut SnapCache, v: &dyn Valhalla, lat: f64, lon: f64, costing: &'static str) -> &'a Option<LocateSnap> {
    cache.entry((lat.to_bits(), lon.to_bits(), costing)).or_insert_with(|| v.locate(lat, lon, costing))
}

/// Eligible modes of an untagged endpoint from Valhalla snaps (the per-mode distance + road-class rules).
pub fn spatial_eligible_modes(elev: &dyn ElevationSource, v: &dyn Valhalla, lat: f64, lon: f64, cache: &mut SnapCache) -> BTreeSet<usize> {
    let a = snap(cache, v, lat, lon, "auto").clone();
    let b = snap(cache, v, lat, lon, "bicycle").clone();
    let d_auto = a.as_ref().map_or(f64::INFINITY, |s| s.snap_distance_m);
    let cls_auto = a.as_ref().and_then(|s| s.road_class.clone());
    let use_auto = a.as_ref().and_then(|s| s.use_.clone());
    let d_bike = b.as_ref().map_or(f64::INFINITY, |s| s.snap_distance_m);
    let cls_bike = b.as_ref().and_then(|s| s.road_class.clone());
    let use_bike = b.as_ref().and_then(|s| s.use_.clone());
    let paved = |c: &Option<String>| c.as_deref().is_some_and(|c| PAVED.contains(&c));
    let is_use = |u: &Option<String>, set: &[&str]| u.as_deref().is_some_and(|u| set.contains(&u));

    let mut modes = BTreeSet::new();
    modes.insert(Mode::Foot.idx());
    if (d_auto <= AUTO_SNAP_TIGHT_M && paved(&cls_auto))
        || (d_auto <= AUTO_SNAP_RELAXED_M && paved(&cls_auto) && is_terrain_flat(elev, lat, lon))
    {
        modes.insert(Mode::Vehicle.idx());
    }
    if d_auto <= AUTO_SNAP_RELAXED_M && (paved(&cls_auto) || is_use(&use_auto, &TRACK_USE)) {
        modes.insert(Mode::FourW.idx());
    }
    if d_bike <= AUTO_SNAP_RELAXED_M && (paved(&cls_bike) || is_use(&use_bike, &TRACK_USE) || is_use(&use_bike, &PATH_USE)) {
        modes.insert(Mode::TwoW.idx());
    }
    modes
}

fn auto_eligible_modes(elev: &dyn ElevationSource, v: &dyn Valhalla, lat: f64, lon: f64, cat: Option<&str>, cache: &mut SnapCache) -> BTreeSet<usize> {
    let mut s = match eligible_modes_from_category(cat) {
        Some(t) => t,
        None => spatial_eligible_modes(elev, v, lat, lon, cache),
    };
    s.insert(Mode::Foot.idx());
    s
}

// ---- the search --------------------------------------------------------------------------------

/// Bbox covering both endpoints + pad, clamped to a span (`_auto_bbox`). (south, north, west, east)
pub fn auto_bbox(s: (f64, f64), e: (f64, f64), pad: f64, max_span: f64) -> (f64, f64, f64, f64) {
    let (mut south, mut north) = (s.0.min(e.0) - pad, s.0.max(e.0) + pad);
    let (mut west, mut east) = (s.1.min(e.1) - pad, s.1.max(e.1) + pad);
    if north - south > max_span || east - west > max_span {
        let (clat, clon, h) = ((s.0 + e.0) / 2.0, (s.1 + e.1) / 2.0, max_span / 2.0);
        south = clat - h;
        north = clat + h;
        west = clon - h;
        east = clon + h;
    }
    (south, north, west, east)
}

pub struct Router<'a> {
    pub pack: &'a dyn PackSource,
    pub elevation: &'a dyn ElevationSource,
    pub valhalla: &'a dyn Valhalla,
    pub opts: RouteOptions,
}

pub fn route(pack: &dyn PackSource, elevation: &dyn ElevationSource, valhalla: &dyn Valhalla, req: &RouteRequest, opts: &RouteOptions) -> Result<RouteResult, RouteError> {
    Router { pack, elevation, valhalla, opts: opts.clone() }.route(req)
}

impl<'a> Router<'a> {
    pub fn route(&self, req: &RouteRequest) -> Result<RouteResult, RouteError> {
        let (start, end) = (req.start, req.end);
        let (origin_set, goal_set) = match req.mode {
            RequestMode::Auto => {
                let mut cache = SnapCache::new();
                let with_foot = |v: &Vec<Mode>| -> BTreeSet<usize> {
                    let mut s: BTreeSet<usize> = v.iter().map(|m| m.idx()).collect();
                    s.insert(Mode::Foot.idx());
                    s
                };
                let s = match &req.start_modes {
                    Some(v) => with_foot(v),
                    None => auto_eligible_modes(self.elevation, self.valhalla, start.0, start.1, req.start_category.as_deref(), &mut cache),
                };
                let e = match &req.end_modes {
                    Some(v) => with_foot(v),
                    None => auto_eligible_modes(self.elevation, self.valhalla, end.0, end.1, req.end_category.as_deref(), &mut cache),
                };
                (s, e)
            }
            RequestMode::Single(m) => {
                let one: BTreeSet<usize> = [m.idx()].into_iter().collect();
                (one.clone(), one)
            }
        };

        // Valhalla bypass: pure road <-> road skips the raster pipeline entirely.
        if req.mode == RequestMode::Auto && origin_set.contains(&Mode::Vehicle.idx()) && goal_set.contains(&Mode::Vehicle.idx()) {
            if let Ok(trip) = self.valhalla.route(start, end, "auto") {
                let n = NetworkRoute::from_trip(&trip);
                return Ok(RouteResult {
                    scenario: "D".into(),
                    boundary: req.boundary,
                    selected_mode_set: vec!["vehicle".into()],
                    selected_mode: "vehicle".into(),
                    total_distance_km: n.distance_km,
                    total_effort_minutes: n.duration_min,
                    cost_s: n.duration_min * 60.0,
                    cells: vec![],
                    segments: vec![],
                    transitions: vec![],
                    combined: n.coords.clone(),
                    auto_bypass: true,
                    network: Some(n),
                    meta: None,
                    detail: None,
                    stats: RouteStats::default(),
                    notes: vec![],
                    data_gap: false,
                });
            }
        }

        // bbox + cell budget
        let t0 = Instant::now();
        let (south, north, west, east) = auto_bbox(start, end, self.opts.bbox_pad_deg, self.opts.bbox_max_span_deg);
        let (er, ec) = GridMeta::estimate_shape(south, north, west, east);
        let max_cells = self.opts.max_cells.min((i32::MAX as usize) / N_MODES);
        if er * ec > max_cells {
            return Err(RouteError::TooLong { estimated: er * ec, max: max_cells });
        }
        let meta = GridMeta::from_bbox(south, north, west, east);
        self.search_on_grid(req, meta, &origin_set, &goal_set, t0)
    }

    /// Everything after the grid is known: read layers, build cost layers, transitions, search, render.
    /// Public so tests can run on synthetic grids (`GridMeta::synthetic` + `MemPack`).
    pub fn search_on_grid(
        &self, req: &RouteRequest, meta: GridMeta, origin_set: &BTreeSet<usize>, goal_set: &BTreeSet<usize>, t0: Instant,
    ) -> Result<RouteResult, RouteError> {
        let (start, end) = (req.start, req.end);
        let (south, north, west, east) = meta.bounds;
        let (rows, cols) = (meta.rows, meta.cols);
        let terr = |e: crate::pack::PackError| RouteError::Terrain(e.to_string());
        let elev_err = |e: crate::elevation::ElevError| RouteError::Terrain(e.to_string());
        let elevation = self.elevation.read_elevation(meta.global_row0, meta.global_col0, rows, cols).map_err(elev_err)?;
        let rd = |l: Layer| self.pack.read_u8(l, meta.global_row0, meta.global_col0, rows, cols);
        let friction_raw = rd(Layer::Friction).map_err(terr)?;
        let friction_mult = friction_to_multiplier(&friction_raw);
        drop(friction_raw);
        let class = if self.pack.has_layer(Layer::Class) { Some(rd(Layer::Class).map_err(terr)?) } else { None };
        let barriers = rd(Layer::Barriers).map_err(terr)?;
        let trails = rd(Layer::Trails).map_err(terr)?;
        let wilderness = if self.pack.has_layer(Layer::Wilderness) { Some(rd(Layer::Wilderness).map_err(terr)?) } else { None };
        // MVUM per mode: 2w=mtb, 4w=atv, vehicle=vehicle (best effort, like the reference server)
        // a failed query is not "no restrictions": the route is made without them and says so (`data_gap`)
        let mvum_result = self.pack.mvum_in_box(south, north, west, east);
        let mvum_failed = mvum_result.is_err();
        let mvum_feats = mvum_result.ok();
        let mvum_by_mode: Option<[Vec<u8>; 3]> = mvum_feats.as_ref().map(|f| mvum::access_grids(f, &meta, req.mvum_on_date));
        // the dirt bike and over-50-in columns of the rebuilt pack; None until the pack has them
        let mvum_ext: [Option<Vec<u8>>; 2] = match (&mvum_feats, req.variant) {
            (Some(f), Variant::Moto | Variant::Sxs) => mvum::access_grids_ext(f, &meta, req.mvum_on_date),
            _ => [None, None],
        };
        let ms_rasters = t0.elapsed().as_millis();

        let (s_row, s_col) = meta.latlon_to_pixel(start.0, start.1);
        let (g_row, g_col) = meta.latlon_to_pixel(end.0, end.1);
        let inb = |r: i64, c: i64| r >= 0 && r < rows as i64 && c >= 0 && c < cols as i64;
        if !(inb(s_row, s_col) && inb(g_row, g_col)) {
            return Err(RouteError::OutsideGrid);
        }

        // per-mode cost layers into one [rows, cols, n_modes] f32 stack
        let t1 = Instant::now();
        let aff = |m: Mode| req.network_affinity.as_ref().and_then(|a| a.get(&m).copied()).unwrap_or(1.0);
        let mut stack = vec![0f32; rows * cols * N_MODES];
        for (mi, mode) in Mode::ALL.iter().enumerate() {
            let mut m = compute_cost_multiplier_grid_with(&elevation, rows, cols, meta.cell_size_m, Some(&friction_mult),
                class.as_deref(), wilderness.as_deref(), *mode, req.variant.profile_for(*mode));
            if let Some(mv) = &mvum_by_mode {
                if *mode != Mode::Foot && req.boundary != Boundary::Emergency {
                    // the dirt bike reads the motorcycle column and the side-by-side the over-50-in one; without them (a pack from
                    // before the rebuild) the dirt bike reads the ATV rules and the side-by-side the high-clearance-vehicle rules
                    // (ATV trails are for vehicles 50 in wide or less, and most side-by-sides are wider)
                    let grid = match (req.variant, mode) {
                        (Variant::Moto, Mode::TwoW) => mvum_ext[0].as_ref().unwrap_or(&mv[1]),
                        (Variant::Sxs, Mode::FourW) => mvum_ext[1].as_ref().unwrap_or(&mv[2]),
                        (_, Mode::TwoW) => &mv[0],
                        (_, Mode::FourW) => &mv[1],
                        _ => &mv[2],
                    };
                    for (v, &g) in m.iter_mut().zip(grid) {
                        if g == 255 {
                            if req.boundary == Boundary::Strict {
                                *v = f32::INFINITY;
                            } else if v.is_finite() {
                                *v *= PRAGMATIC_BARRIER_MULTIPLIER;
                            }
                        }
                    }
                }
            }
            inflate_cost_multiplier(&mut m, rows, cols);
            let a = aff(*mode);
            if a != 1.0 {
                for (v, &t) in m.iter_mut().zip(&trails) {
                    if t != 0 && v.is_finite() {
                        *v = (*v as f64 * a) as f32;
                    }
                }
            }
            for (i, v) in m.iter().enumerate() {
                stack[i * N_MODES + mi] = *v;
            }
        }
        // corridor mask (after inflation)
        let cm = corridor_mask(rows, cols, meta.origin_lat, meta.origin_lon, meta.pixel_size_lat, meta.pixel_size_lon,
            (start, end), self.opts.corridor_pad_km, self.opts.corridor_endpoint_pad_km);
        for (i, &o) in cm.iter().enumerate() {
            if o {
                for mi in 0..N_MODES {
                    stack[i * N_MODES + mi] = f32::INFINITY;
                }
            }
        }
        // missing elevation data inside the corridor (the cells the search may use): the route is made without it
        let mut gap_rects = self.elevation.unavailable_rects(meta.global_row0, meta.global_col0, rows, cols);
        gap_rects.extend(self.pack.missing_rects(meta.global_row0, meta.global_col0, rows, cols));
        let data_gap = gap_rects.iter().any(|&(r0, c0, r1, c1)| {
            let (rs, re) = ((r0 - meta.global_row0).max(0), (r1 - meta.global_row0).min(rows as i64));
            let (cs, ce) = ((c0 - meta.global_col0).max(0), (c1 - meta.global_col0).min(cols as i64));
            (rs..re).any(|r| (cs..ce).any(|c| !cm[r as usize * cols + c as usize]))
        });
        drop(cm);
        drop(friction_mult);
        let ms_layers = t1.elapsed().as_millis();

        // kernel parameters
        let mut trail_friction_stack = vec![f64::INFINITY; N_MODES * 256];
        let mut max_grade = [0f64; N_MODES];
        let mut sfid = [0i64; N_MODES];
        let mut base = [0f64; N_MODES];
        for (mi, mode) in Mode::ALL.iter().enumerate() {
            let p = req.variant.profile_for(*mode);
            let a = aff(*mode);
            for &(tv, fr) in p.trail_friction {
                trail_friction_stack[mi * 256 + tv as usize] = fr.map_or(f64::INFINITY, |f| f * a);
            }
            max_grade[mi] = p.max_slope_deg.to_radians().tan();
            sfid[mi] = p.speed_function as i64;
            base[mi] = p.base_speed_kmh;
        }

        // transitions
        let t2 = Instant::now();
        let mut tc = transitions::gather_transition_cells(&meta, self.pack, self.valhalla, Some((start, end)),
            Some(&trails), Some(&elevation), self.opts.transition_buffer_m).map_err(RouteError::Terrain)?;
        if let RequestMode::Single(_) = req.mode {
            tc.retain(|t| origin_set.contains(&t.2) && origin_set.contains(&t.3));
        }
        if let (RequestMode::Auto, Some(limit)) = (req.mode, &req.limit_modes) {
            let allowed: BTreeSet<usize> = limit.iter().map(|m| m.idx()).chain([Mode::Foot.idx()]).collect();
            tc.retain(|t| allowed.contains(&t.2) && allowed.contains(&t.3));
        }
        let ms_transitions = t2.elapsed().as_millis();
        let trans_rows: Vec<i64> = tc.iter().map(|t| t.0).collect();
        let trans_cols: Vec<i64> = tc.iter().map(|t| t.1).collect();
        let trans_from: Vec<usize> = tc.iter().map(|t| t.2).collect();
        let trans_to: Vec<usize> = tc.iter().map(|t| t.3).collect();
        let trans_cost: Vec<f64> = tc.iter().map(|t| t.4).collect();

        let origin_modes: Vec<usize> = origin_set.iter().copied().collect();
        let goal_modes: Vec<usize> = goal_set.iter().copied().collect();
        // A quad (or side-by-side) may not ride a foot trail, and cannot step from one onto open ground, so a start or an end on a path
        // (the pack marks the paths of a town) had no way out. It starts and ends at the nearest cell it can leave by.
        let (mut s_row, mut s_col, mut g_row, mut g_col) = (s_row, s_col, g_row, g_col);
        if req.mode == RequestMode::Single(Mode::FourW) {
            let mi = Mode::FourW.idx();
            let mp = crate::astar::ModeParams {
                cost_mult: &stack, stride: N_MODES, mode: mi, trail_friction: &trail_friction_stack[mi * 256..(mi + 1) * 256],
                max_grade: max_grade[mi], speed_function_id: sfid[mi], base_speed_kmh: base[mi],
            };
            let open = |r: i64, c: i64| open_cell_near(r, c, rows, cols, &mp, &elevation, &trails, &barriers, req.boundary.id(), meta.cell_size_m);
            if let Some(p) = open(s_row, s_col) {
                (s_row, s_col) = p;
            }
            if let Some(p) = open(g_row, g_col) {
                (g_row, g_col) = p;
            }
        }
        let t3 = Instant::now();
        let res = astar_multigoal_multimode(&MultiModeInput {
            rows, cols, n_modes: N_MODES,
            cost_mult_stack: &stack, elevation: &elevation,
            cell_size_lat_m: meta.cell_size_m, cell_size_lon_m: meta.cell_size_m,
            max_grade: &max_grade, speed_function_ids: &sfid, base_speed_kmh: &base,
            trail_grid: &trails, trail_friction_stack: &trail_friction_stack, barrier_grid: &barriers,
            boundary_mode_id: req.boundary.id(),
            origin_row: s_row as usize, origin_col: s_col as usize, origin_modes: &origin_modes,
            goal_rows: &[g_row as usize], goal_cols: &[g_col as usize], goal_modes: &goal_modes,
            trans_rows: &trans_rows, trans_cols: &trans_cols, trans_from_mode: &trans_from, trans_to_mode: &trans_to,
            trans_cost_s: &trans_cost, disable_heuristic: false, initial_heap_cap: 0,
        })
        .map_err(RouteError::Terrain)?;
        let ms_search = t3.elapsed().as_millis();
        if res.goal_idx < 0 || res.path.is_empty() {
            return Err(RouteError::NoRoute);
        }
        let stats = RouteStats {
            rows, cols, cells: rows * cols, transition_cells: tc.len(), expanded_states: res.expanded,
            ms_rasters, ms_layers, ms_transitions, ms_search,
        };
        let mut out = render_unified_path(&res.path, res.cost, &meta, req.boundary, stats);
        out.data_gap = data_gap || mvum_failed;
        // what the person is told about the data this route was made from
        if req.boundary != Boundary::Emergency && mvum_by_mode.is_some() {
            if req.variant == Variant::Moto && mvum_ext[0].is_none() {
                out.notes.push(NOTE_MOTO_FALLBACK.into());
            }
            if req.variant == Variant::Sxs && mvum_ext[1].is_none() {
                out.notes.push(NOTE_SXS_FALLBACK.into());
            }
        }
        // only when the pack says outright that it has none; a pack that says nothing gets no note
        if self.pack.land_rules() == Some(false) {
            out.notes.push(NOTE_NO_LAND_RULES.into());
        }
        if req.collect_detail {
            let mp = |mi: usize| (max_grade[mi], sfid[mi], base[mi]);
            let trans_cost_map: HashMap<(i64, i64, usize, usize), f64> = tc.iter().map(|t| ((t.0, t.1, t.2, t.3), t.4)).collect();
            out.detail = Some(path_detail(
                &res.path, &elevation, class.as_deref(), &meta, &stack, &trail_friction_stack, &trails, &barriers,
                req.boundary.id(), &trans_cost_map, &mp,
            ));
        }
        Ok(out)
    }
}

/// How far (in cells, about 14 m each) a start or an end moves to reach a cell the mode can leave by.
pub const OPEN_CELL_SEARCH_RADIUS: i64 = 12;

/// The cell nearest to (row, col) that `mp`'s mode can step out of and back into (itself when it can), within
/// [`OPEN_CELL_SEARCH_RADIUS`] cells; `None` when there is none.
#[allow(clippy::too_many_arguments)]
fn open_cell_near(
    row: i64, col: i64, rows: usize, cols: usize, mp: &crate::astar::ModeParams, elevation: &[f32], trails: &[u8], barriers: &[u8],
    boundary_id: i64, cell_m: f64,
) -> Option<(i64, i64)> {
    let inb = |r: i64, c: i64| r >= 0 && r < rows as i64 && c >= 0 && c < cols as i64;
    let time = |r0: i64, c0: i64, r1: i64, c1: i64| {
        crate::astar::movement_edge_time(r0 as usize, c0 as usize, r1 as usize, c1 as usize, r1 - r0, c1 - c0, cols, elevation, mp, trails, barriers, boundary_id, cell_m, cell_m)
    };
    let can_leave = |r: i64, c: i64| {
        (-1i64..=1).any(|dr| {
            (-1i64..=1).any(|dc| {
                let (nr, nc) = (r + dr, c + dc);
                (dr != 0 || dc != 0) && inb(nr, nc) && time(r, c, nr, nc).is_finite() && time(nr, nc, r, c).is_finite()
            })
        })
    };
    let mut near: Vec<(i64, i64, i64)> = Vec::new();
    for dr in -OPEN_CELL_SEARCH_RADIUS..=OPEN_CELL_SEARCH_RADIUS {
        for dc in -OPEN_CELL_SEARCH_RADIUS..=OPEN_CELL_SEARCH_RADIUS {
            near.push((dr * dr + dc * dc, dr, dc));
        }
    }
    near.sort();
    near.into_iter()
        .take_while(|(d2, _, _)| *d2 <= OPEN_CELL_SEARCH_RADIUS * OPEN_CELL_SEARCH_RADIUS)
        .map(|(_, dr, dc)| (row + dr, col + dc))
        .find(|&(r, c)| inb(r, c) && can_leave(r, c))
}

/// `_render_unified_path`.
pub fn render_unified_path(path: &[[i64; 3]], total_cost: f64, meta: &GridMeta, boundary: Boundary, stats: RouteStats) -> RouteResult {
    let n = path.len();
    let cells: Vec<PathCell> = path
        .iter()
        .map(|p| {
            let (lat, lon) = meta.pixel_to_latlon(p[0], p[1]);
            PathCell { row: p[0], col: p[1], mode: Mode::from_idx(p[2] as usize), lat, lon }
        })
        .collect();
    let coords: Vec<(f64, f64)> = cells.iter().map(|c| (c.lon, c.lat)).collect();
    let mut segments = Vec::new();
    let mut transitions = Vec::new();
    let mut seg_start = 0;
    let push_seg = |segments: &mut Vec<Segment>, a: usize, b: usize, m: Mode| {
        if b - a >= 2 {
            segments.push(Segment { mode: m, coords: coords[a..b].to_vec() });
        }
    };
    for i in 1..n {
        if cells[i].mode != cells[i - 1].mode {
            push_seg(&mut segments, seg_start, i, cells[i - 1].mode);
            transitions.push(TransitionMark { lat: coords[i].1, lon: coords[i].0, from_mode: cells[i - 1].mode, to_mode: cells[i].mode });
            seg_start = i;
        }
    }
    push_seg(&mut segments, seg_start, n, cells[n - 1].mode);

    let mut combined: Vec<(f64, f64)> = Vec::new();
    for &xy in &coords {
        if combined.last() != Some(&xy) {
            combined.push(xy);
        }
    }
    let total_m: f64 = combined.windows(2).map(|w| haversine_m(w[0].1, w[0].0, w[1].1, w[1].0)).sum();
    let set: BTreeSet<&str> = cells.iter().map(|c| c.mode.name()).collect();
    let mut selected_mode_set: Vec<String> = set.iter().map(|s| s.to_string()).collect();
    selected_mode_set.sort();
    let selected_mode = if selected_mode_set.len() == 1 { selected_mode_set[0].clone() } else { "hybrid".into() };
    RouteResult {
        scenario: "unified".into(),
        boundary,
        selected_mode_set,
        selected_mode,
        total_distance_km: total_m / 1000.0,
        total_effort_minutes: total_cost / 60.0,
        cost_s: total_cost,
        cells,
        segments,
        transitions,
        combined,
        auto_bypass: false,
        network: None,
        meta: Some(meta.clone()),
        detail: None,
        stats,
        notes: vec![],
        data_gap: false,
    }
}

/// `OffrouteRouter._path_detail`: per-cell detail of a travelled path. step_s[k] is the time from cell k to
/// k+1 from the kernel's own edge model with the search's preferences left out (a trail's friction and a barrier's cost say where to go, not how
/// fast; the reference server counted them as time, which made a walk along roads about ten times too quick), or the flat transition cost for a same-cell mode change; a hop the
/// kernel would not take falls back to distance / mode base speed.
#[allow(clippy::too_many_arguments)]
pub fn path_detail(
    path: &[[i64; 3]], elevation: &[f32], terrain: Option<&[u8]>, meta: &GridMeta, stack: &[f32],
    trail_friction_stack: &[f64], trails: &[u8], barriers: &[u8], boundary_id: i64,
    trans_cost: &HashMap<(i64, i64, usize, usize), f64>, mode_params: &dyn Fn(usize) -> (f64, i64, f64),
) -> PathDetail {
    let cols = meta.cols;
    let cell_m = meta.cell_size_m;
    let (mut lat, mut lon, mut mode, mut elev, mut terr, mut trail) = (vec![], vec![], vec![], vec![], vec![], vec![]);
    for p in path {
        let (la, lo) = meta.pixel_to_latlon(p[0], p[1]);
        lat.push(la);
        lon.push(lo);
        mode.push(Mode::from_idx(p[2] as usize));
        let i = p[0] as usize * cols + p[1] as usize;
        let e = elevation[i] as f64;
        elev.push(if e.is_nan() { None } else { Some(e) });
        terr.push(terrain.map_or(0, |t| t[i]));
        trail.push(trails[i]);
    }
    let mut step_s = Vec::with_capacity(path.len().saturating_sub(1));
    for k in 0..path.len().saturating_sub(1) {
        let (r0, c0, m0) = (path[k][0], path[k][1], path[k][2] as usize);
        let (r1, c1, m1) = (path[k + 1][0], path[k + 1][1], path[k + 1][2] as usize);
        if (r0, c0) == (r1, c1) {
            step_s.push(*trans_cost.get(&(r0, c0, m0, m1)).unwrap_or(&0.0));
            continue;
        }
        let (mg, sf, bs) = mode_params(m0);
        let mut t = f64::INFINITY;
        if (r1 - r0).abs() <= 1 && (c1 - c0).abs() <= 1 {
            let mp = crate::astar::ModeParams {
                cost_mult: stack, stride: N_MODES, mode: m0, trail_friction: &trail_friction_stack[m0 * 256..(m0 + 1) * 256],
                max_grade: mg, speed_function_id: sf, base_speed_kmh: bs,
            };
            t = crate::astar::movement_travel_time(r0 as usize, c0 as usize, r1 as usize, c1 as usize, r1 - r0, c1 - c0, cols,
                elevation, &mp, trails, barriers, boundary_id, cell_m, cell_m);
        }
        if !t.is_finite() {
            t = haversine_m(lat[k], lon[k], lat[k + 1], lon[k + 1]) * 3.6 / bs.max(1.0);
        }
        step_s.push(t);
    }
    PathDetail { lat, lon, mode, elev, terrain: terr, trail, step_s, cell_m }
}
