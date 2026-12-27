//! Drive ends by geometry (2026-12-27). One rule for every destination, from numbers only: a drivable road that is not a track within
//! `DRIVE_END_ROAD_M` (150 m) of the destination makes the trip a plain road drive; otherwise it drives to the road end and goes on foot
//! (vehicle on roads, then foot only: no 2w, no 4w). The start keeps its old rule; Bike and the off-road modes are untouched.
//!
//! The road router here is a stand-in: its route ends `gap` metres south of the asked-for end, and the edges it lists within a radius
//! are whatever the test says.
use cache_offroad::directions::*;
use cache_offroad::pack::{MemPack, PointRec};
use cache_offroad::router::{RequestMode, RouteOptions, RouteRequest};
use cache_offroad::valhalla::*;
use cache_offroad::grid::haversine_m;
use std::sync::Mutex;

const FROM: (f64, f64) = (42.5558, -114.4701);
const TO: (f64, f64) = (42.565, -114.46);
const M_PER_DEG: f64 = 111_320.0;

/// A road router whose route ends `end_gap_m` south of the end and starts `start_gap_m` south of the start. `edges` are the (distance in
/// metres, `use`) of the edges it lists for a locate with a radius; locates without a radius (the public-road check) find nothing.
struct Roads {
    start_gap_m: f64,
    end_gap_m: f64,
    edges: Vec<(f64, &'static str)>,
    radius_asks: Mutex<Vec<(u32, String)>>,
}
impl Roads {
    fn new(end_gap_m: f64, edges: Vec<(f64, &'static str)>) -> Roads {
        Roads { start_gap_m: 0.0, end_gap_m, edges, radius_asks: Mutex::new(vec![]) }
    }
}
impl Valhalla for Roads {
    fn locate(&self, _: f64, _: f64, _: &str) -> Option<LocateSnap> {
        None
    }
    fn route(&self, f: (f64, f64), t: (f64, f64), c: &str) -> Result<Trip, ValhallaError> {
        self.route_with(&RouteEnd::at(f), &RouteEnd::at(t), c, &CostingOpts::default())
    }
    fn candidates(&self, lat: f64, lon: f64, costing: &str, o: &EndOptions) -> Vec<EdgeCandidate> {
        let Some(r) = o.radius_m else { return vec![] };
        self.radius_asks.lock().unwrap().push((r, costing.to_string()));
        self.edges
            .iter()
            .filter(|(d, _)| *d <= r as f64)
            .map(|(d, u)| EdgeCandidate { lat, lon, distance_m: *d, road_class: Some("residential".into()), use_: Some((*u).into()) })
            .collect()
    }
    fn route_with(&self, f: &RouteEnd, t: &RouteEnd, _: &str, _: &CostingOpts) -> Result<Trip, ValhallaError> {
        let a = (f.lat - self.start_gap_m / M_PER_DEG, f.lon);
        let b = (t.lat - self.end_gap_m / M_PER_DEG, t.lon);
        let shape = vec![a, b];
        let km = haversine_m(a.0, a.1, b.0, b.1) / 1000.0;
        let m = Maneuver { kind: 1, instruction: "Drive.".into(), length_km: km, time_s: km * 60.0, end_shape_index: 1, ..Default::default() };
        Ok(Trip { shape_encoded: encode_polyline6(&shape), shape, maneuvers: vec![m], length_km: km, time_s: km * 60.0 })
    }
    fn trace_attributes(&self, _: &str) -> Result<Trace, ValhallaError> {
        Err(ValhallaError::msg("none"))
    }
}

/// Open ground around the trip, with a car park where the road ends (so there is a vehicle-to-foot change, and the 4w and 2w ones too).
fn world(end_gap_m: f64) -> MemPack {
    let (gr, gc) = cache_offroad::grid::global_pixel((FROM.0 + TO.0) / 2.0, (FROM.1 + TO.1) / 2.0).unwrap();
    let mut p = MemPack::blank(600, 600, 1300.0);
    p.row0 = gr - 300;
    p.col0 = gc - 300;
    p.parking = vec![PointRec { lat: TO.0 - end_gap_m / M_PER_DEG, lon: TO.1, name: "Road end".into(), kind: "surface".into(), access: "".into() }];
    p
}

fn drive(v: &Roads, mode: TravelMode, offroad: OffroadChoice) -> Directions {
    let w = world(v.end_gap_m);
    let env = Env { pack: &w, elevation: &w, valhalla: v, options: RouteOptions::default(), namer: None, version: "t".into(), track_grade: false };
    let mut r = DirectionsRequest::new(FROM, TO, mode);
    r.offroad = offroad;
    env.directions(&r)
}

fn modes_of(d: &Directions) -> Vec<String> {
    d.steps.iter().filter(|s| s.kind != "road").map(|s| s.mode.clone().unwrap_or_default()).collect()
}

#[test]
fn the_distance_is_one_named_constant_of_150_m() {
    assert_eq!(DRIVE_END_ROAD_M, 150.0);
}

#[test]
fn an_end_30_m_from_a_drivable_road_is_a_plain_road_drive() {
    let v = Roads::new(30.0, vec![(30.0, "road")]);
    let d = drive(&v, TravelMode::Drive, OffroadChoice::Auto);
    assert!(d.ok, "{:?}", d.errors);
    assert_eq!(d.routing, "road");
    assert!(d.steps.iter().all(|s| s.kind == "road"), "no off-road tail: {:?}", modes_of(&d));
    assert!(d.warnings.is_empty());
    assert_eq!(d.to.as_ref().unwrap().snap_distance_m, 30);
    // the radius it asked the road router about is the constant, in auto costing
    assert!(v.radius_asks.lock().unwrap().iter().any(|a| *a == (150, "auto".to_string())));
}

#[test]
fn an_end_with_no_road_in_reach_goes_on_foot_after_the_road_end_with_no_2w_or_4w() {
    // the nearest drivable road is the route's own end, 400 m away; nothing drivable lies within 150 m
    let v = Roads::new(400.0, vec![]);
    let d = drive(&v, TravelMode::Drive, OffroadChoice::Auto);
    assert!(d.ok, "{:?}", d.errors);
    assert_eq!(d.routing, "offroad", "a tail was added: {:?}", d.warnings.iter().map(|w| w.message.clone()).collect::<Vec<_>>());
    let tail = modes_of(&d);
    assert!(!tail.is_empty());
    for m in &tail {
        assert!(m == "foot" || m == "vehicle", "no 2w or 4w in Drive's tail, got {tail:?}");
    }
    assert_eq!(tail.last().map(String::as_str), Some("foot"), "it ends on foot: {tail:?}");
    let foot_m: f64 = d.steps.iter().filter(|s| s.kind != "road" && s.mode.as_deref() == Some("foot")).map(|s| s.distance_km * 1000.0).sum();
    assert!(foot_m > 300.0 && foot_m < 550.0, "about the 400 m past the road end: {foot_m}");
    // the road part is still the road router's, ending at the road end
    assert_eq!(d.steps[0].kind, "road");
}

#[test]
fn only_tracks_in_reach_do_not_count_as_a_road() {
    // a track 100 m away is not a drivable road; the road 140 m away is
    let tracks_only = Roads::new(400.0, vec![(100.0, "track")]);
    assert_eq!(drive(&tracks_only, TravelMode::Drive, OffroadChoice::Auto).routing, "offroad");
    let road_too = Roads::new(400.0, vec![(100.0, "track"), (140.0, "road")]);
    let d = drive(&road_too, TravelMode::Drive, OffroadChoice::Auto);
    assert_eq!(d.routing, "road");
    // a road just past the constant does not count either
    let far = Roads::new(400.0, vec![(151.0, "road")]);
    assert_eq!(drive(&far, TravelMode::Drive, OffroadChoice::Auto).routing, "offroad");
}

#[test]
fn a_road_to_road_drive_is_what_it_was() {
    // both ends on the road: the answer is exactly the road-only one (what the Never choice gives, which skips every tail rule)
    let v = Roads::new(0.0, vec![(0.0, "road")]);
    let auto = drive(&v, TravelMode::Drive, OffroadChoice::Auto);
    let never = drive(&v, TravelMode::Drive, OffroadChoice::Never);
    assert!(auto.ok);
    assert_eq!(auto.to_json(), never.to_json());
    assert_eq!(auto.routing, "road");
}

#[test]
fn bike_and_the_off_road_modes_do_not_use_the_drive_rule() {
    // what the road router lists near the end changes nothing for them: Drive's rule reads it, theirs do not
    for mode in [TravelMode::Bike, TravelMode::Walk, TravelMode::OffroadVehicle, TravelMode::OffroadFoot, TravelMode::OffroadMoto] {
        let near = Roads::new(400.0, vec![(10.0, "road")]);
        let none = Roads::new(400.0, vec![]);
        let a = drive(&near, mode, OffroadChoice::Auto);
        let b = drive(&none, mode, OffroadChoice::Auto);
        assert_eq!(a.ok, b.ok, "{mode:?}");
        assert_eq!(a.to_json(), b.to_json(), "{mode:?}");
        assert!(near.radius_asks.lock().unwrap().is_empty(), "{mode:?} must not ask for the edges within 150 m");
    }
    // and their router requests carry no mode limit
    let r = RouteRequest::new(FROM, TO, RequestMode::Auto, cache_offroad::router::Boundary::Pragmatic);
    assert!(r.limit_modes.is_none() && r.start_modes.is_none() && r.end_modes.is_none());
    assert_eq!(TravelMode::OffroadVehicle.router_mode(), RequestMode::Auto);
    assert_eq!(TravelMode::Drive.router_mode(), RequestMode::Auto);
}

#[test]
fn the_start_keeps_its_old_rule() {
    // a start 400 m from the road snap still gets an off-road lead (the route's own snap, `offroad_snap_m`), and 100 m does not
    let mut v = Roads::new(0.0, vec![(0.0, "road")]);
    v.start_gap_m = 400.0;
    let d = drive(&v, TravelMode::Drive, OffroadChoice::Auto);
    assert!(d.ok, "{:?}", d.errors);
    assert_eq!(d.routing, "offroad");
    assert_eq!(d.steps[0].kind, "offroad", "the lead comes first");
    v.start_gap_m = 100.0;
    assert_eq!(drive(&v, TravelMode::Drive, OffroadChoice::Auto).routing, "road");
}
