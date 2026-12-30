//! The Valhalla seam. [`Valhalla`] is what the router and the directions code need from a network
//! router: `/locate` (verbose edge classification), `/route`, and `/trace_attributes` (map matching, for the
//! surface-change transitions). [`shim::ShimValhalla`] implements it on the C shim (packages/valhalla);
//! [`StubValhalla`] finds nothing (tests, and builds without the library).
//!
//! This module also carries the polyline6 codec (`mvum_surface_change.encode_polyline6/decode_polyline6`).

/// Result of a `/locate` snap for one costing.
#[derive(Debug, Clone)]
pub struct LocateSnap {
    pub snap_distance_m: f64,
    /// `edge.classification.classification` (road grade), e.g. "residential".
    pub road_class: Option<String>,
    /// `edge.classification.use`, e.g. "track".
    pub use_: Option<String>,
}

/// One Valhalla maneuver, with the fields the reference server's directions code reads.
#[derive(Debug, Clone, Default)]
pub struct Maneuver {
    pub instruction: String,
    /// Valhalla maneuver type enum
    pub kind: i64,
    pub length_km: f64,
    pub time_s: f64,
    pub street_names: Vec<String>,
    /// The same names with the map's own word on which are route numbers (Valhalla's `StreetName.is_route_number`, which the
    /// shim adds to the reply as `street_name_is_route_number`). Empty when the reply did not carry them.
    pub streets: Vec<StreetName>,
    /// Valhalla's `begin_street_names` (the names at the start of the maneuver, when they differ), with the same flag.
    pub begin_streets: Vec<StreetName>,
    pub begin_shape_index: i64,
    pub end_shape_index: i64,
    pub bearing_after: Option<f64>,
    pub bearing_before: Option<f64>,
    /// Turn lanes at the maneuver (Valhalla `turn_lanes`); empty when the tiles or the costing have none.
    pub lanes: Vec<Lane>,
}

/// One name of a road as the map gives it: the text and whether the map says it is a route number (a highway's ref) rather
/// than the road's name. Valhalla's `StreetName` (`value`, `is_route_number`).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct StreetName {
    pub text: String,
    pub is_route_number: bool,
}

impl StreetName {
    pub fn name(text: impl Into<String>) -> Self {
        StreetName { text: text.into(), is_route_number: false }
    }
    pub fn route_number(text: impl Into<String>) -> Self {
        StreetName { text: text.into(), is_route_number: true }
    }
    /// `{"text": ..., "is_route_number": ...}`.
    pub fn to_json(&self) -> serde_json::Value {
        serde_json::json!({"text": self.text, "is_route_number": self.is_route_number})
    }
    /// A list of names as JSON.
    pub fn list_json(names: &[StreetName]) -> serde_json::Value {
        serde_json::Value::Array(names.iter().map(StreetName::to_json).collect())
    }
}

/// One lane of a maneuver. `directions` is Valhalla's `kTurnLane*` bitmask (baldr/turnlanes.h); `active` is the one bit the
/// route takes when the lane is the one to be in, `valid` the bit a lane that also works carries.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Lane {
    pub directions: u16,
    pub active: Option<u16>,
    pub valid: Option<u16>,
}

impl Lane {
    /// The guidance JSON of the lane: `{"directions": n}` with `active` or `valid` only when the reply had one.
    pub fn to_json(&self) -> serde_json::Value {
        let mut o = serde_json::Map::new();
        o.insert("directions".into(), self.directions.into());
        if let Some(a) = self.active {
            o.insert("active".into(), a.into());
        }
        if let Some(v) = self.valid {
            o.insert("valid".into(), v.into());
        }
        serde_json::Value::Object(o)
    }
}

/// First leg of a `/route` reply (the reference server only ever uses `legs[0]` of a two-location request).
#[derive(Debug, Clone)]
pub struct Trip {
    /// (lat, lon)
    pub shape: Vec<(f64, f64)>,
    pub shape_encoded: String,
    pub maneuvers: Vec<Maneuver>,
    pub length_km: f64,
    pub time_s: f64,
}

#[derive(Debug, Clone)]
pub struct ValhallaError {
    /// Valhalla's `error_code` when it gave one.
    pub code: Option<i64>,
    pub message: String,
    pub timeout: bool,
}
impl ValhallaError {
    pub fn msg(m: impl Into<String>) -> Self {
        ValhallaError { code: None, message: m.into(), timeout: false }
    }
}

/// One `trace_attributes` edge (the attributes the reference server asks for).
#[derive(Debug, Clone, Default)]
pub struct TraceEdge {
    pub use_: Option<String>,
    pub road_class: Option<String>,
    pub surface: Option<String>,
    pub begin_shape_index: Option<i64>,
    pub end_shape_index: Option<i64>,
    /// Posted speed limit in km/h (absent where the tiles have none).
    pub speed_limit_kph: Option<f64>,
    pub bridge: Option<bool>,
    pub tunnel: Option<bool>,
    pub lane_count: Option<i64>,
    /// Valhalla's `hov_type` as `trace_attributes` writes it: "HOV-2" on ordinary edges. Tiles built with the track grade Lua carry a way that may need 4WD or high clearance as "HOV-3".
    pub hov_type: Option<String>,
    /// Surface compacted or worse.
    pub unpaved: Option<bool>,
    /// The edge's length in km.
    pub length_km: Option<f64>,
}

impl TraceEdge {
    /// The track grade Lua marked this edge "may need 4WD or high clearance" (grade4-5 track, `4wd_only=yes`, or smoothness very_bad or worse).
    /// An advisory only. The marks `hov_type` writes as HOV-3 are the same ones Valhalla writes for a real 3-person HOV lane (rare),
    /// so an HOV-3 edge counts only when it is also unpaved or a track; a paved, non-track HOV-3 edge is a real HOV lane.
    pub fn may_need_4wd(&self) -> bool {
        let hov3 = self.hov_type.as_deref().is_some_and(|h| h.replace('-', "").eq_ignore_ascii_case("HOV3"));
        hov3 && (self.unpaved == Some(true) || self.use_.as_deref() == Some("track"))
    }
}

#[derive(Debug, Clone)]
pub struct Trace {
    pub edges: Vec<TraceEdge>,
    /// matched shape, polyline6 (the edge indices refer to it)
    pub shape: Option<String>,
}

/// A pure network route (scenario D / the bypass).
#[derive(Debug, Clone)]
pub struct NetworkRoute {
    /// (lon, lat)
    pub coords: Vec<(f64, f64)>,
    pub distance_km: f64,
    pub duration_min: f64,
    pub maneuvers: Vec<Maneuver>,
}

impl NetworkRoute {
    pub fn from_trip(t: &Trip) -> NetworkRoute {
        NetworkRoute {
            coords: t.shape.iter().map(|&(la, lo)| (lo, la)).collect(),
            distance_km: t.length_km,
            duration_min: t.time_s / 60.0,
            maneuvers: t.maneuvers.clone(),
        }
    }
}

/// How a route end snaps to the road network (Valhalla location options).
#[derive(Debug, Clone, Default, PartialEq)]
pub struct EndOptions {
    /// `search_filter.min_road_class`: the lowest road class the end may snap to ("residential" leaves out service roads).
    pub min_road_class: Option<String>,
    /// `radius` in metres: every edge within it is a candidate, not only the nearest.
    pub radius_m: Option<u32>,
    /// `heading` in degrees (0 north, clockwise): the way the vehicle is going, so the end snaps to the edge that goes that way
    /// and a route from a moving vehicle carries on forward instead of starting with a U-turn.
    pub heading_deg: Option<f64>,
}

/// A route end: the point, and how it snaps.
#[derive(Debug, Clone, PartialEq)]
pub struct RouteEnd {
    pub lat: f64,
    pub lon: f64,
    pub opts: EndOptions,
}

impl RouteEnd {
    /// The point with Valhalla's own snapping.
    pub fn at(p: (f64, f64)) -> RouteEnd {
        RouteEnd { lat: p.0, lon: p.1, opts: EndOptions::default() }
    }
    pub fn point(&self) -> (f64, f64) {
        (self.lat, self.lon)
    }
}

/// One edge a route end could snap to (`/locate`, verbose).
#[derive(Debug, Clone, PartialEq)]
pub struct EdgeCandidate {
    /// The point on the edge nearest the asked-for point.
    pub lat: f64,
    pub lon: f64,
    /// Metres from the asked-for point.
    pub distance_m: f64,
    /// `edge.classification.classification`, e.g. "service_other".
    pub road_class: Option<String>,
    /// `edge.classification.use`, e.g. "service_road".
    pub use_: Option<String>,
}

/// Costing options of a `/route` call (Valhalla `costing_options`): preferences from 0 (avoid) to 1 (prefer). `None` leaves
/// Valhalla's default.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct CostingOpts {
    /// `use_highways` (auto): 0 avoids highways where there is a reasonable alternative; it does not forbid them.
    pub use_highways: Option<f64>,
    /// `use_tolls` (auto): 0 avoids tolls where there is a reasonable alternative.
    pub use_tolls: Option<f64>,
    /// `use_trails` (motorcycle): 1 prefers dirt and rough roads.
    pub use_trails: Option<f64>,
    /// `use_tracks` (auto): 1 prefers track roads.
    pub use_tracks: Option<f64>,
}

impl CostingOpts {
    pub fn is_empty(&self) -> bool {
        *self == CostingOpts::default()
    }
    /// The `costing_options` object for `costing`, or None when nothing is set.
    pub fn to_json(&self, costing: &str) -> Option<serde_json::Value> {
        if self.is_empty() {
            return None;
        }
        let mut o = serde_json::Map::new();
        for (k, v) in [("use_highways", self.use_highways), ("use_tolls", self.use_tolls), ("use_trails", self.use_trails), ("use_tracks", self.use_tracks)] {
            if let Some(v) = v {
                o.insert(k.into(), serde_json::json!(v));
            }
        }
        Some(serde_json::json!({ costing: o }))
    }
}

pub trait Valhalla: Send + Sync {
    /// `costing` is "auto", "pedestrian" or "bicycle". None = the call failed (the reference server: snap distance inf).
    fn locate(&self, lat: f64, lon: f64, costing: &str) -> Option<LocateSnap>;
    /// Two-location `/route` with distances in km.
    fn route(&self, from: (f64, f64), to: (f64, f64), costing: &str) -> Result<Trip, ValhallaError>;
    /// The edges an end at the point could snap to under `opts`, nearest first; empty when none, or when the router cannot
    /// say (the ends then snap as `route` snaps them).
    fn candidates(&self, _lat: f64, _lon: f64, _costing: &str, _opts: &EndOptions) -> Vec<EdgeCandidate> {
        Vec::new()
    }
    /// `route` with snapping options per end. The default ignores the options.
    fn route_ends(&self, from: &RouteEnd, to: &RouteEnd, costing: &str) -> Result<Trip, ValhallaError> {
        self.route(from.point(), to.point(), costing)
    }
    /// `route_ends` with costing options. The default ignores the options.
    fn route_with(&self, from: &RouteEnd, to: &RouteEnd, costing: &str, _opts: &CostingOpts) -> Result<Trip, ValhallaError> {
        self.route_ends(from, to, costing)
    }
    /// `/trace_attributes` of a polyline6 shape with auto costing and the attributes the reference server filters for.
    fn trace_attributes(&self, encoded_polyline6: &str) -> Result<Trace, ValhallaError>;
    /// `trace_attributes` of a route's OWN shape with `shape_match: edge_walk`: the edges are the ones the route runs on and their
    /// shape indices are indices into that shape (voice guidance road notes). The default is the map-matching call.
    fn trace_route(&self, encoded_polyline6: &str) -> Result<Trace, ValhallaError> {
        self.trace_attributes(encoded_polyline6)
    }
    /// Up to `count` alternative routes besides the best one (Valhalla's `alternates`), best first; none when the router gives
    /// none or cannot ask. Only the map's route preview uses this.
    fn alternatives(&self, _from: (f64, f64), _to: (f64, f64), _costing: &str, _count: usize) -> Vec<Trip> {
        Vec::new()
    }
    /// `alternatives` with snapping options per end. The default ignores the options.
    fn alternatives_ends(&self, from: &RouteEnd, to: &RouteEnd, costing: &str, count: usize) -> Vec<Trip> {
        self.alternatives(from.point(), to.point(), costing, count)
    }
    /// `alternatives_ends` with costing options. The default ignores the options.
    fn alternatives_with(&self, from: &RouteEnd, to: &RouteEnd, costing: &str, count: usize, _opts: &CostingOpts) -> Vec<Trip> {
        self.alternatives_ends(from, to, costing, count)
    }
}

/// STUB. Not a real Valhalla: every call reports "nothing found".
pub struct StubValhalla;

impl Valhalla for StubValhalla {
    fn locate(&self, _lat: f64, _lon: f64, _costing: &str) -> Option<LocateSnap> {
        None
    }
    fn route(&self, _f: (f64, f64), _t: (f64, f64), _c: &str) -> Result<Trip, ValhallaError> {
        Err(ValhallaError::msg("StubValhalla: no network router wired"))
    }
    fn trace_attributes(&self, _p: &str) -> Result<Trace, ValhallaError> {
        Err(ValhallaError::msg("StubValhalla: no network router wired"))
    }
}

// ---- polyline6 ----------------------------------------------------------------------------------

pub fn encode_polyline6(coords: &[(f64, f64)]) -> String {
    let factor = 1e6;
    let mut out = String::new();
    let (mut plat, mut plon) = (0i64, 0i64);
    for &(lat, lon) in coords {
        let la = (lat * factor).round_ties_even() as i64;
        let lo = (lon * factor).round_ties_even() as i64;
        for delta in [la - plat, lo - plon] {
            let mut v: i64 = if delta < 0 { !(delta << 1) } else { delta << 1 };
            while v >= 0x20 {
                out.push((((0x20 | (v & 0x1f)) + 63) as u8) as char);
                v >>= 5;
            }
            out.push(((v + 63) as u8) as char);
        }
        plat = la;
        plon = lo;
    }
    out
}

/// Decode a polyline6 string to (lat, lon).
pub fn decode_polyline6(enc: &str) -> Vec<(f64, f64)> {
    let b = enc.as_bytes();
    let (mut idx, mut lat, mut lon) = (0usize, 0i64, 0i64);
    let mut out = Vec::new();
    while idx < b.len() {
        for axis in 0..2 {
            let (mut shift, mut result) = (0u32, 0i64);
            loop {
                if idx >= b.len() {
                    return out;
                }
                let c = b[idx] as i64 - 63;
                idx += 1;
                result |= (c & 0x1f) << shift;
                shift += 5;
                if c < 0x20 {
                    break;
                }
            }
            let delta = if result & 1 != 0 { !(result >> 1) } else { result >> 1 };
            if axis == 0 {
                lat += delta;
            } else {
                lon += delta;
            }
        }
        out.push((lat as f64 / 1e6, lon as f64 / 1e6));
    }
    out
}

#[cfg(test)]
mod hov_tests {
    use super::TraceEdge;

    fn edge(use_: &str, unpaved: bool, hov: &str) -> TraceEdge {
        TraceEdge { use_: Some(use_.into()), unpaved: Some(unpaved), hov_type: Some(hov.into()), ..Default::default() }
    }

    #[test]
    fn a_paved_non_track_hov3_edge_is_a_real_hov_lane_and_does_not_count() {
        assert!(!edge("road", false, "HOV-3").may_need_4wd());
    }

    #[test]
    fn an_unpaved_hov3_edge_counts() {
        assert!(edge("road", true, "HOV-3").may_need_4wd());
    }

    #[test]
    fn a_track_hov3_edge_counts_even_when_paved() {
        assert!(edge("track", false, "HOV-3").may_need_4wd());
    }

    #[test]
    fn an_ordinary_hov2_edge_never_counts() {
        assert!(!edge("track", true, "HOV-2").may_need_4wd());
    }
}
