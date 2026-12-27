//! Track grade advisories (2026-12-27). A Drive on tiles built with the track grade Lua (`track_grade: 1`) is never refused or cut at a
//! track. The route is kept whole and two totals are counted from its own edges: the unpaved km (Valhalla's `unpaved` flag) and the km
//! marked "may need 4WD or high clearance" (`hov_type` HOV-3: grade4-5, `4wd_only=yes`, smoothness very_bad or worse). Without the
//! marker nothing is counted.
//!
//! The road router here is a stand-in: one route of four points, and the edge walk says whatever the test lists.
use cache_offroad::directions::*;
use cache_offroad::grid::haversine_m;
use cache_offroad::pack::{MemPack, PointRec};
use cache_offroad::router::RouteOptions;
use cache_offroad::valhalla::*;

const FROM: (f64, f64) = (42.5558, -114.4701);
const STEP: f64 = 0.002; // about 222 m of latitude per edge
const M_PER_DEG: f64 = 111_320.0;

fn pt(i: usize) -> (f64, f64) {
    (FROM.0 + STEP * i as f64, FROM.1)
}

/// What an edge of the walk is: (unpaved, hov_type).
type E = (bool, &'static str);

struct Roads {
    /// the three edges of the route (points 0-1, 1-2, 2-3)
    edges: Vec<E>,
}
impl Valhalla for Roads {
    fn locate(&self, _: f64, _: f64, _: &str) -> Option<LocateSnap> {
        None
    }
    fn route(&self, f: (f64, f64), t: (f64, f64), c: &str) -> Result<Trip, ValhallaError> {
        self.route_with(&RouteEnd::at(f), &RouteEnd::at(t), c, &CostingOpts::default())
    }
    fn route_with(&self, _: &RouteEnd, _: &RouteEnd, _: &str, _: &CostingOpts) -> Result<Trip, ValhallaError> {
        let shape: Vec<(f64, f64)> = (0..4).map(pt).collect();
        let len = |a: usize, b: usize| haversine_m(pt(a).0, pt(a).1, pt(b).0, pt(b).1) / 1000.0;
        let m = |kind, a: usize, b: usize, text: &str| Maneuver { kind, instruction: text.into(), length_km: len(a, b), time_s: len(a, b) * 60.0, begin_shape_index: a as i64, end_shape_index: b as i64, ..Default::default() };
        let maneuvers = vec![m(1, 0, 2, "Drive north."), m(10, 2, 3, "Turn right."), m(4, 3, 3, "You have arrived.")];
        Ok(Trip { shape_encoded: encode_polyline6(&shape), shape, maneuvers, length_km: len(0, 3), time_s: len(0, 3) * 60.0 })
    }
    fn trace_attributes(&self, _: &str) -> Result<Trace, ValhallaError> {
        let edges = self
            .edges
            .iter()
            .enumerate()
            .map(|(i, (unpaved, hov))| TraceEdge {
                use_: Some("track".into()),
                begin_shape_index: Some(i as i64),
                end_shape_index: Some(i as i64 + 1),
                unpaved: Some(*unpaved),
                hov_type: Some((*hov).into()),
                length_km: Some(STEP * M_PER_DEG / 1000.0),
                ..Default::default()
            })
            .collect();
        Ok(Trace { edges, shape: None })
    }
}

/// Open ground with a car park at the route's end, so an off-road tail has somewhere to go.
fn world() -> MemPack {
    let (gr, gc) = cache_offroad::grid::global_pixel(pt(3).0, pt(3).1).unwrap();
    let mut p = MemPack::blank(600, 600, 1300.0);
    p.row0 = gr - 300;
    p.col0 = gc - 300;
    p.parking = vec![PointRec { lat: pt(2).0, lon: pt(2).1, name: "Road end".into(), kind: "surface".into(), access: "".into() }];
    p
}

fn drive(v: &Roads, mode: TravelMode, offroad: OffroadChoice, track_grade: bool, to: (f64, f64)) -> Directions {
    let w = world();
    let env = Env { pack: &w, elevation: &w, valhalla: v, options: RouteOptions::default(), namer: None, version: "t".into(), track_grade };
    let mut r = DirectionsRequest::new(FROM, to, mode);
    r.offroad = offroad;
    env.directions(&r)
}

const OK: E = (false, "HOV-2");
const GRAVEL: E = (true, "HOV-2");
const FOURWD: E = (true, "HOV-3");

fn edge_m(n: f64) -> f64 {
    n * STEP * M_PER_DEG
}

#[test]
fn a_4wd_track_is_never_refused_or_cut_and_both_totals_are_counted() {
    let v = Roads { edges: vec![OK, GRAVEL, FOURWD] };
    let d = drive(&v, TravelMode::Drive, OffroadChoice::Never, true, pt(3));
    assert!(d.ok, "{:?}", d.errors);
    // the route goes the whole way, to its own end
    assert_eq!(shape_points(&d).last().copied(), Some(pt(3)));
    assert_eq!(d.steps.last().unwrap().type_, "destination");
    assert!(!d.steps.last().unwrap().instruction.as_deref().unwrap_or("").contains("4WD"));
    let km = haversine_m(pt(0).0, pt(0).1, pt(3).0, pt(3).1) / 1000.0;
    assert!((d.distance_km - km).abs() < 0.02, "{} vs {km}", d.distance_km);
    // unpaved counts every unpaved edge (the gravel and the 4WD one), 4WD counts the HOV-3 edge only
    assert!((d.unpaved_km * 1000.0 - edge_m(2.0)).abs() < 1.0, "{}", d.unpaved_km);
    assert!((d.hov3_km * 1000.0 - edge_m(1.0)).abs() < 1.0, "{}", d.hov3_km);
}

#[test]
fn a_4wd_edge_first_or_in_the_middle_is_counted_wherever_it_is() {
    for edges in [vec![FOURWD, OK, OK], vec![OK, FOURWD, OK], vec![FOURWD, FOURWD, FOURWD]] {
        let n = edges.iter().filter(|e| e.1 == "HOV-3").count() as f64;
        let v = Roads { edges };
        let d = drive(&v, TravelMode::Drive, OffroadChoice::Never, true, pt(3));
        assert!(d.ok, "{:?}", d.errors);
        assert_eq!(shape_points(&d).last().copied(), Some(pt(3)));
        assert!((d.hov3_km * 1000.0 - edge_m(n)).abs() < 1.0, "{}", d.hov3_km);
    }
}

#[test]
fn a_route_of_plain_roads_counts_nothing() {
    let v = Roads { edges: vec![OK, OK, OK] };
    let d = drive(&v, TravelMode::Drive, OffroadChoice::Never, true, pt(3));
    assert_eq!(d.unpaved_km, 0.0);
    assert_eq!(d.hov3_km, 0.0);
}

#[test]
fn dirt_road_and_grade3_counts_only_as_unpaved() {
    let v = Roads { edges: vec![OK, GRAVEL, GRAVEL] };
    let d = drive(&v, TravelMode::Drive, OffroadChoice::Never, true, pt(3));
    assert_eq!(shape_points(&d).last().copied(), Some(pt(3)));
    assert!((d.unpaved_km * 1000.0 - edge_m(2.0)).abs() < 1.0, "{}", d.unpaved_km);
    assert_eq!(d.hov3_km, 0.0);
}

#[test]
fn without_the_marker_nothing_is_counted_and_nothing_changes() {
    let v = Roads { edges: vec![OK, GRAVEL, FOURWD] };
    let d = drive(&v, TravelMode::Drive, OffroadChoice::Never, false, pt(3));
    assert_eq!(d.unpaved_km, 0.0);
    assert_eq!(d.hov3_km, 0.0);
    assert_eq!(shape_points(&d).last().copied(), Some(pt(3)));
}

#[test]
fn only_drive_is_checked() {
    let v = Roads { edges: vec![OK, GRAVEL, FOURWD] };
    for m in [TravelMode::Walk, TravelMode::Bike] {
        let d = drive(&v, m, OffroadChoice::Never, true, pt(3));
        assert_eq!(d.unpaved_km, 0.0, "{m:?}");
        assert_eq!(d.hov3_km, 0.0, "{m:?}");
    }
}

#[test]
fn with_off_road_on_the_route_is_still_whole_and_has_no_warning() {
    let v = Roads { edges: vec![OK, GRAVEL, FOURWD] };
    let d = drive(&v, TravelMode::Drive, OffroadChoice::Auto, true, pt(3));
    assert!(d.ok, "{:?}", d.errors);
    assert_eq!(shape_points(&d).last().copied(), Some(pt(3)));
    assert!(d.warnings.is_empty(), "{:?}", d.warnings.iter().map(|w| w.message.clone()).collect::<Vec<_>>());
    assert!((d.hov3_km * 1000.0 - edge_m(1.0)).abs() < 1.0, "{}", d.hov3_km);
}
