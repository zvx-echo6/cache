//! [`Valhalla`] on the C shim (packages/valhalla: `valhalla_shim.dll` on Windows, `libvalhalla_shim.so` on
//! Android). iOS uses statically linked symbols. Other platforms load at run time (`dlopen`/`LoadLibrary`), so non-iOS builds and tests
//! can run without the library. Enable the `shim` cargo feature.
use crate::valhalla::*;
#[cfg(not(target_os = "ios"))]
use libloading::Library;
use serde_json::{json, Value};
use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::path::Path;

#[cfg(not(target_os = "ios"))]
type InitFn = unsafe extern "C" fn(*const c_char) -> *mut c_void;
type CallFn = unsafe extern "C" fn(*mut c_void, *const c_char) -> *mut c_char;
type FreeFn = unsafe extern "C" fn(*mut c_char);
type DestroyFn = unsafe extern "C" fn(*mut c_void);
type ErrFn = unsafe extern "C" fn(*mut c_void) -> *const c_char;
type CodeFn = unsafe extern "C" fn(*mut c_void) -> c_int;

pub struct ShimValhalla {
    #[cfg(not(target_os = "ios"))]
    _lib: Library,
    h: *mut c_void,
    route: CallFn,
    locate: CallFn,
    trace: CallFn,
    free: FreeFn,
    destroy: DestroyFn,
    err: ErrFn,
    code: CodeFn,
}

// The C side serialises calls on a handle with a mutex.
unsafe impl Send for ShimValhalla {}
unsafe impl Sync for ShimValhalla {}

/// Valhalla config for a local `tile_extract` tar (the reference server's settings, minus the files a phone does not ship).
pub fn config_for_tiles(tile_extract: &Path) -> String {
    let mut c: Value = serde_json::from_str(include_str!("valhalla_config.json")).expect("config template");
    c["mjolnir"]["tile_extract"] = Value::String(tile_extract.to_string_lossy().into_owned());
    c.to_string()
}

/// Valhalla config for a folder of tiles laid out `<level>/<aaa>/<bbb>/<ccc>.gph` (`mjolnir.tile_dir`): the downloaded
/// regions. There is no tile_extract, so Valhalla reads each tile from the folder when a route first needs it, and a tile
/// that arrives later can be read by a later route. `loki.use_connectivity` is off: Valhalla builds its connectivity map once,
/// when the router starts, from the tiles then present, and it also colours by tile adjacency, so with it on a route between
/// tiles fetched later, or between two separate islands of tiles, fails with 170 before any search. The search itself reads
/// tiles from the folder on each miss and needs no such pre-check.
pub fn config_for_tile_dir(tile_dir: &Path) -> String {
    let mut c: Value = serde_json::from_str(include_str!("valhalla_config.json")).expect("config template");
    if let Some(m) = c["mjolnir"].as_object_mut() {
        m.remove("tile_extract");
    }
    c["mjolnir"]["tile_dir"] = Value::String(tile_dir.to_string_lossy().into_owned());
    c["loki"]["use_connectivity"] = Value::Bool(false);
    c.to_string()
}

impl ShimValhalla {
    /// `lib_path`: the shim library; `config`: a Valhalla config (JSON text or a file path).
    #[cfg(not(target_os = "ios"))]
    pub fn load(lib_path: &Path, config: &str) -> Result<ShimValhalla, String> {
        unsafe {
            let lib = Library::new(lib_path).map_err(|e| format!("{}: {e}", lib_path.display()))?;
            macro_rules! sym {
                ($t:ty, $n:expr) => {
                    *lib.get::<$t>($n).map_err(|e| format!("symbol {}: {e}", String::from_utf8_lossy($n)))?
                };
            }
            let init: InitFn = sym!(InitFn, b"valhalla_shim_init\0");
            let route = sym!(CallFn, b"valhalla_shim_route\0");
            let locate = sym!(CallFn, b"valhalla_shim_locate\0");
            let trace = sym!(CallFn, b"valhalla_shim_trace_attributes\0");
            let free = sym!(FreeFn, b"valhalla_shim_string_free\0");
            let destroy = sym!(DestroyFn, b"valhalla_shim_destroy\0");
            let err = sym!(ErrFn, b"valhalla_shim_last_error\0");
            let code = sym!(CodeFn, b"valhalla_shim_last_error_code\0");
            let cfg = CString::new(config).map_err(|e| e.to_string())?;
            let h = init(cfg.as_ptr());
            if h.is_null() {
                let m = err(std::ptr::null_mut());
                let m = if m.is_null() { String::new() } else { CStr::from_ptr(m).to_string_lossy().into_owned() };
                return Err(format!("valhalla_shim_init failed: {m}"));
            }
            Ok(ShimValhalla { _lib: lib, h, route, locate, trace, free, destroy, err, code })
        }
    }

    /// iOS uses the engine linked into the signed app, never executable code in app storage.
    #[cfg(target_os = "ios")]
    pub fn load(_lib_path: &Path, config: &str) -> Result<ShimValhalla, String> {
        extern "C" {
            fn valhalla_shim_init(config: *const c_char) -> *mut c_void;
            fn valhalla_shim_route(h: *mut c_void, request: *const c_char) -> *mut c_char;
            fn valhalla_shim_locate(h: *mut c_void, request: *const c_char) -> *mut c_char;
            fn valhalla_shim_trace_attributes(h: *mut c_void, request: *const c_char) -> *mut c_char;
            fn valhalla_shim_string_free(s: *mut c_char);
            fn valhalla_shim_destroy(h: *mut c_void);
            fn valhalla_shim_last_error(h: *mut c_void) -> *const c_char;
            fn valhalla_shim_last_error_code(h: *mut c_void) -> c_int;
        }
        let cfg = CString::new(config).map_err(|e| e.to_string())?;
        unsafe {
            let h = valhalla_shim_init(cfg.as_ptr());
            if h.is_null() {
                let message = valhalla_shim_last_error(std::ptr::null_mut());
                let message = if message.is_null() { String::new() } else { CStr::from_ptr(message).to_string_lossy().into_owned() };
                return Err(format!("valhalla_shim_init failed: {message}"));
            }
            Ok(ShimValhalla {
                h, route: valhalla_shim_route, locate: valhalla_shim_locate,
                trace: valhalla_shim_trace_attributes, free: valhalla_shim_string_free,
                destroy: valhalla_shim_destroy, err: valhalla_shim_last_error,
                code: valhalla_shim_last_error_code,
            })
        }
    }

    fn call(&self, f: CallFn, req: &Value) -> Result<Value, ValhallaError> {
        let body = CString::new(req.to_string()).map_err(|e| ValhallaError::msg(e.to_string()))?;
        unsafe {
            let out = f(self.h, body.as_ptr());
            if out.is_null() {
                let m = (self.err)(self.h);
                let message = if m.is_null() { String::new() } else { CStr::from_ptr(m).to_string_lossy().into_owned() };
                let code = (self.code)(self.h);
                return Err(ValhallaError { code: if code == 0 { None } else { Some(code as i64) }, message, timeout: false });
            }
            let s = CStr::from_ptr(out).to_string_lossy().into_owned();
            (self.free)(out);
            serde_json::from_str(&s).map_err(|e| ValhallaError::msg(format!("bad Valhalla JSON: {e}")))
        }
    }
}

impl Drop for ShimValhalla {
    fn drop(&mut self) {
        unsafe { (self.destroy)(self.h) }
    }
}

fn s(v: &Value) -> Option<String> {
    v.as_str().map(String::from)
}

impl Valhalla for ShimValhalla {
    fn locate(&self, lat: f64, lon: f64, costing: &str) -> Option<LocateSnap> {
        let r = self.call(self.locate, &json!({"locations": [{"lat": lat, "lon": lon}], "costing": costing, "verbose": true})).ok()?;
        let edge = r.get(0)?.get("edges")?.get(0)?;
        let snap_lat = edge.get("correlated_lat").and_then(|v| v.as_f64()).unwrap_or(lat);
        let snap_lon = edge.get("correlated_lon").and_then(|v| v.as_f64()).unwrap_or(lon);
        let cls = edge.get("edge").and_then(|e| e.get("classification"));
        Some(LocateSnap {
            snap_distance_m: crate::grid::haversine_m(lat, lon, snap_lat, snap_lon),
            road_class: cls.and_then(|c| c.get("classification")).and_then(s),
            use_: cls.and_then(|c| c.get("use")).and_then(s),
        })
    }

    fn route(&self, from: (f64, f64), to: (f64, f64), costing: &str) -> Result<Trip, ValhallaError> {
        self.route_ends(&RouteEnd::at(from), &RouteEnd::at(to), costing)
    }

    fn candidates(&self, lat: f64, lon: f64, costing: &str, opts: &EndOptions) -> Vec<EdgeCandidate> {
        let Ok(r) = self.call(self.locate, &json!({"locations": [location(&RouteEnd { lat, lon, opts: opts.clone() })], "costing": costing, "verbose": true})) else {
            return Vec::new();
        };
        let mut out: Vec<EdgeCandidate> = r
            .get(0)
            .and_then(|l| l.get("edges"))
            .and_then(|e| e.as_array())
            .map(|a| {
                a.iter()
                    .filter_map(|e| {
                        let (clat, clon) = (e.get("correlated_lat")?.as_f64()?, e.get("correlated_lon")?.as_f64()?);
                        let cls = e.get("edge").and_then(|x| x.get("classification"));
                        Some(EdgeCandidate {
                            lat: clat,
                            lon: clon,
                            distance_m: e.get("distance").and_then(|v| v.as_f64()).unwrap_or_else(|| crate::grid::haversine_m(lat, lon, clat, clon)),
                            road_class: cls.and_then(|c| c.get("classification")).and_then(s),
                            use_: cls.and_then(|c| c.get("use")).and_then(s),
                        })
                    })
                    .collect()
            })
            .unwrap_or_default();
        out.sort_by(|a, b| a.distance_m.total_cmp(&b.distance_m));
        out
    }

    fn route_ends(&self, from: &RouteEnd, to: &RouteEnd, costing: &str) -> Result<Trip, ValhallaError> {
        self.route_with(from, to, costing, &CostingOpts::default())
    }

    fn route_with(&self, from: &RouteEnd, to: &RouteEnd, costing: &str, opts: &CostingOpts) -> Result<Trip, ValhallaError> {
        let r = self.call(self.route, &route_request_with(from, to, costing, None, opts))?;
        let trip = r.get("trip").ok_or_else(|| ValhallaError::msg("no trip in reply"))?;
        parse_trip(trip)
    }

    fn alternatives(&self, from: (f64, f64), to: (f64, f64), costing: &str, count: usize) -> Vec<Trip> {
        self.alternatives_ends(&RouteEnd::at(from), &RouteEnd::at(to), costing, count)
    }

    fn alternatives_ends(&self, from: &RouteEnd, to: &RouteEnd, costing: &str, count: usize) -> Vec<Trip> {
        self.alternatives_with(from, to, costing, count, &CostingOpts::default())
    }

    fn alternatives_with(&self, from: &RouteEnd, to: &RouteEnd, costing: &str, count: usize, opts: &CostingOpts) -> Vec<Trip> {
        let Ok(r) = self.call(self.route, &route_request_with(from, to, costing, Some(count), opts)) else {
            return Vec::new();
        };
        r.get("alternates")
            .and_then(|a| a.as_array())
            .map(|a| a.iter().filter_map(|alt| alt.get("trip").and_then(|t| parse_trip(t).ok())).collect())
            .unwrap_or_default()
    }

    fn trace_attributes(&self, enc: &str) -> Result<Trace, ValhallaError> {
        self.trace_with(enc, false)
    }

    fn trace_route(&self, enc: &str) -> Result<Trace, ValhallaError> {
        self.trace_with(enc, true)
    }
}

impl ShimValhalla {
    /// `/trace_attributes` with the edge attributes the surface-change candidates and the voice guidance road notes read.
    /// `edge_walk`: the shape is the route's own, so Valhalla walks its exact edges and the shape indices stay the route's.
    fn trace_with(&self, enc: &str, edge_walk: bool) -> Result<Trace, ValhallaError> {
        let mut req = json!({
            "encoded_polyline": enc, "costing": "auto",
            "filters": {"attributes": ["edge.surface", "edge.road_class", "edge.use", "edge.begin_shape_index",
                                       "edge.end_shape_index", "edge.speed_limit", "edge.bridge", "edge.tunnel",
                                       "edge.lane_count", "edge.sac_scale", "edge.hov_type", "edge.unpaved", "edge.length", "shape"], "action": "include"}
        });
        if edge_walk {
            req["shape_match"] = json!("edge_walk");
        }
        let r = self.call(self.trace, &req)?;
        let edges = r
            .get("edges")
            .and_then(|v| v.as_array())
            .map(|a| {
                a.iter()
                    .map(|e| TraceEdge {
                        use_: e.get("use").and_then(s),
                        road_class: e.get("road_class").and_then(s),
                        surface: e.get("surface").and_then(s),
                        begin_shape_index: e.get("begin_shape_index").and_then(|v| v.as_i64()),
                        end_shape_index: e.get("end_shape_index").and_then(|v| v.as_i64()),
                        speed_limit_kph: e.get("speed_limit").and_then(|v| v.as_f64()),
                        bridge: e.get("bridge").and_then(|v| v.as_bool()),
                        tunnel: e.get("tunnel").and_then(|v| v.as_bool()),
                        lane_count: e.get("lane_count").and_then(|v| v.as_i64()),
                        sac_scale: e.get("sac_scale").and_then(|v| v.as_i64()),
                        hov_type: e.get("hov_type").and_then(s),
                        unpaved: e.get("unpaved").and_then(|v| v.as_bool()),
                        length_km: e.get("length").and_then(|v| v.as_f64()),
                    })
                    .collect()
            })
            .unwrap_or_default();
        Ok(Trace { edges, shape: r.get("shape").and_then(s) })
    }
}

/// The `/route` request. Driving asks for turn lanes (`turn_lanes`, off by default in Valhalla); walking and cycling have none.
#[cfg(test)]
fn route_request(from: &RouteEnd, to: &RouteEnd, costing: &str, alternates: Option<usize>) -> Value {
    route_request_with(from, to, costing, alternates, &CostingOpts::default())
}

/// [`route_request`] with `costing_options` (highways, tolls, trails, tracks) when any is set.
fn route_request_with(from: &RouteEnd, to: &RouteEnd, costing: &str, alternates: Option<usize>, opts: &CostingOpts) -> Value {
    let mut r = json!({"locations": [location(from), location(to)], "costing": costing, "units": "km"});
    if let Some(n) = alternates {
        r["alternates"] = json!(n);
    }
    if costing == "auto" {
        r["turn_lanes"] = json!(true);
    }
    if let Some(o) = opts.to_json(costing) {
        r["costing_options"] = o;
    }
    r
}

/// How far from the vehicle's heading an edge's direction may be for the start to snap to it (Valhalla's default is 60).
const HEADING_TOLERANCE_DEG: u32 = 60;

/// A Valhalla location: the point and its snapping options.
fn location(e: &RouteEnd) -> Value {
    let mut l = json!({"lat": e.lat, "lon": e.lon});
    if let Some(c) = &e.opts.min_road_class {
        l["search_filter"] = json!({"min_road_class": c});
    }
    if let Some(r) = e.opts.radius_m {
        l["radius"] = json!(r);
    }
    if let Some(h) = e.opts.heading_deg {
        l["heading"] = json!((h.rem_euclid(360.0).round() as u32) % 360);
        l["heading_tolerance"] = json!(HEADING_TOLERANCE_DEG);
    }
    l
}

/// The `lanes` of a maneuver; missing, or not an array, is none.
fn parse_lanes(m: &Value) -> Vec<Lane> {
    let bit = |l: &Value, k: &str| l.get(k).and_then(|v| v.as_u64()).and_then(|v| u16::try_from(v).ok());
    m.get("lanes")
        .and_then(|v| v.as_array())
        .map(|a| a.iter().map(|l| Lane { directions: bit(l, "directions").unwrap_or(0), active: bit(l, "active"), valid: bit(l, "valid") }).collect())
        .unwrap_or_default()
}

/// A maneuver's names (`names`, Valhalla's array of strings) with the flag the shim adds beside it (`flags`, one bool per name:
/// Valhalla's `StreetName.is_route_number`, which its JSON leaves out). A name with no flag (a reply from a shim without the
/// flags) is taken as a name, so the first name leads as it did before.
fn parse_streets(m: &Value, names: &str, flags: &str) -> Vec<StreetName> {
    let flags = m.get(flags).and_then(|v| v.as_array());
    m.get(names)
        .and_then(|v| v.as_array())
        .map(|a| {
            a.iter()
                .enumerate()
                .filter_map(|(i, v)| {
                    let text = s(v)?;
                    let is_route_number = flags.and_then(|f| f.get(i)).and_then(|f| f.as_bool()).unwrap_or(false);
                    Some(StreetName { text, is_route_number })
                })
                .collect()
        })
        .unwrap_or_default()
}

/// A Valhalla `trip` object (first leg) as a [`Trip`].
fn parse_trip(trip: &Value) -> Result<Trip, ValhallaError> {
    let leg = trip.get("legs").and_then(|l| l.get(0)).ok_or_else(|| ValhallaError::msg("No route found"))?;
    let enc = leg.get("shape").and_then(|v| v.as_str()).unwrap_or("").to_string();
    let f = |m: &Value, k: &str| m.get(k).and_then(|v| v.as_f64());
    let maneuvers = leg
        .get("maneuvers")
        .and_then(|v| v.as_array())
        .map(|a| {
            a.iter()
                .map(|m| Maneuver {
                    instruction: m.get("instruction").and_then(|v| v.as_str()).unwrap_or("").to_string(),
                    kind: m.get("type").and_then(|v| v.as_i64()).unwrap_or(0),
                    length_km: f(m, "length").unwrap_or(0.0),
                    time_s: f(m, "time").unwrap_or(0.0),
                    street_names: m.get("street_names").and_then(|v| v.as_array()).map(|a| a.iter().filter_map(s).collect()).unwrap_or_default(),
                    streets: parse_streets(m, "street_names", "street_name_is_route_number"),
                    begin_streets: parse_streets(m, "begin_street_names", "begin_street_name_is_route_number"),
                    begin_shape_index: m.get("begin_shape_index").and_then(|v| v.as_i64()).unwrap_or(0),
                    end_shape_index: m.get("end_shape_index").and_then(|v| v.as_i64()).unwrap_or(0),
                    bearing_after: f(m, "bearing_after"),
                    bearing_before: f(m, "bearing_before"),
                    lanes: parse_lanes(m),
                })
                .collect()
        })
        .unwrap_or_default();
    let sum = trip.get("summary");
    Ok(Trip {
        shape: decode_polyline6(&enc),
        shape_encoded: enc,
        maneuvers,
        length_km: sum.and_then(|x| f(x, "length")).unwrap_or(0.0),
        time_s: sum.and_then(|x| f(x, "time")).unwrap_or(0.0),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn end(lat: f64, lon: f64) -> RouteEnd {
        RouteEnd::at((lat, lon))
    }

    #[test]
    fn only_driving_asks_for_turn_lanes() {
        let (a, b) = (end(42.5, -113.8), end(42.6, -113.7));
        let auto = route_request(&a, &b, "auto", None);
        assert_eq!(auto["turn_lanes"], json!(true));
        assert_eq!(auto["costing"], "auto");
        assert_eq!(route_request(&a, &b, "auto", Some(2))["turn_lanes"], json!(true));
        assert_eq!(route_request(&a, &b, "auto", Some(2))["alternates"], 2);
        for c in ["pedestrian", "bicycle"] {
            assert!(route_request(&a, &b, c, None).get("turn_lanes").is_none(), "{c}");
        }
        assert!(route_request(&a, &b, "auto", None).get("alternates").is_none());
    }

    #[test]
    fn costing_options_ride_the_request_only_when_set() {
        let (a, b) = (end(42.5, -113.8), end(42.6, -113.7));
        assert!(route_request(&a, &b, "auto", None).get("costing_options").is_none());
        let o = CostingOpts { use_highways: Some(0.0), use_tolls: Some(0.0), ..Default::default() };
        let r = route_request_with(&a, &b, "auto", None, &o);
        assert_eq!(r["costing_options"], json!({"auto": {"use_highways": 0.0, "use_tolls": 0.0}}));
        let m = CostingOpts { use_trails: Some(1.0), ..Default::default() };
        let r = route_request_with(&a, &b, "motorcycle", None, &m);
        assert_eq!(r["costing"], "motorcycle");
        assert!(r.get("turn_lanes").is_none());
        assert_eq!(r["costing_options"], json!({"motorcycle": {"use_trails": 1.0}}));
    }

    #[test]
    fn street_names_carry_the_route_number_flag_the_shim_adds() {
        let trip = json!({"legs": [{"shape": "", "maneuvers": [
            {"type": 15, "street_names": ["US 99 Bus", "Lakeside Boulevard"], "street_name_is_route_number": [true, false],
             "begin_street_names": ["SH 99"], "begin_street_name_is_route_number": [true]},
            {"type": 15, "street_names": ["Lakeside Boulevard"]},
            {"type": 4}
        ]}], "summary": {"length": 1.0, "time": 1.0}});
        let m = parse_trip(&trip).unwrap().maneuvers;
        assert_eq!(m[0].streets, vec![StreetName::route_number("US 99 Bus"), StreetName::name("Lakeside Boulevard")]);
        assert_eq!(m[0].begin_streets, vec![StreetName::route_number("SH 99")]);
        assert_eq!(m[0].street_names, vec!["US 99 Bus".to_string(), "Lakeside Boulevard".to_string()]);
        // No flags in the reply: names, in the map's order.
        assert_eq!(m[1].streets, vec![StreetName::name("Lakeside Boulevard")]);
        assert!(m[2].streets.is_empty() && m[2].begin_streets.is_empty());
        assert_eq!(StreetName::list_json(&m[0].begin_streets), json!([{"text": "SH 99", "is_route_number": true}]));
    }

    #[test]
    fn lanes_parse_from_the_live_samples_and_missing_means_none() {
        let trip = json!({"legs": [{"shape": "", "maneuvers": [
            {"type": 9, "lanes": [{"directions": 8, "active": 8}, {"directions": 2}, {"directions": 66}]},
            {"type": 10, "lanes": [{"directions": 16}, {"directions": 48, "active": 32}, {"directions": 32, "valid": 32}]},
            {"type": 4},
            {"type": 4, "lanes": "x"}
        ]}], "summary": {"length": 1.0, "time": 1.0}});
        let m = parse_trip(&trip).unwrap().maneuvers;
        assert_eq!(m[0].lanes, vec![Lane { directions: 8, active: Some(8), valid: None }, Lane { directions: 2, active: None, valid: None }, Lane { directions: 66, active: None, valid: None }]);
        assert_eq!(m[1].lanes[1], Lane { directions: 48, active: Some(32), valid: None });
        assert_eq!(m[1].lanes[2], Lane { directions: 32, active: None, valid: Some(32) });
        assert!(m[2].lanes.is_empty() && m[3].lanes.is_empty());
        assert_eq!(m[1].lanes[2].to_json(), json!({"directions": 32, "valid": 32}));
        assert_eq!(m[0].lanes[1].to_json(), json!({"directions": 2}));
    }

    #[test]
    fn a_start_with_a_heading_asks_valhalla_for_the_edge_that_goes_that_way() {
        let mut a = end(42.5, -113.8);
        a.opts.heading_deg = Some(370.4);
        let r = route_request(&a, &end(42.6, -113.7), "auto", None);
        assert_eq!(r["locations"][0]["heading"], json!(10));
        assert_eq!(r["locations"][0]["heading_tolerance"], json!(HEADING_TOLERANCE_DEG));
        assert!(r["locations"][1].get("heading").is_none(), "the end has none");
        assert!(route_request(&end(42.5, -113.8), &end(42.6, -113.7), "auto", None)["locations"][0].get("heading").is_none());
    }
}
