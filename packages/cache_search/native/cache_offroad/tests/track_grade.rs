//! Track grade post-check (2026-12-27). A Drive on tiles built with the track grade Lua (`track_grade: 1`) stops at the last allowed
//! edge before the first edge marked refused for cars (`hov_type` HOV3: grade3-5, `4wd_only=yes` on any road, a track with its own
//! `sac_scale` above hiking), says "rough track, may need 4WD", and counts the unpaved km it keeps. Without the marks nothing changes.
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
const REFUSED: E = (true, "HOV-3");

#[test]
fn the_warning_has_one_wording() {
    assert_eq!(ROUGH_TRACK_WARNING, "rough track, may need 4WD");
}

#[test]
fn drive_stops_at_the_last_allowed_edge_before_the_first_refused_one() {
    let v = Roads { edges: vec![OK, GRAVEL, REFUSED] };
    let d = drive(&v, TravelMode::Drive, OffroadChoice::Never, true, pt(3));
    assert!(d.ok, "{:?}", d.errors);
    let r = d.rough_track.as_ref().expect("a rough track stop");
    assert_eq!(r.at, pt(2), "cut where the refused edge begins");
    assert!(!r.tail_built);
    // the route ends there, and its last step is a destination
    let pts = shape_points(&d);
    let end = pts.last().copied().unwrap();
    assert!((end.0 - pt(2).0).abs() < 1e-5 && (end.1 - pt(2).1).abs() < 1e-5, "{end:?}");
    assert_eq!(d.steps.last().unwrap().type_, "destination");
    assert!(d.steps.last().unwrap().instruction.as_deref().unwrap().contains("rough track, may need 4WD"));
    let km = haversine_m(pt(0).0, pt(0).1, pt(2).0, pt(2).1) / 1000.0;
    assert!((d.distance_km - km).abs() < 0.02, "{} vs {km}", d.distance_km);
    // the unpaved km are the kept gravel edge only (not the refused one)
    assert!((d.unpaved_km * 1000.0 - STEP * M_PER_DEG).abs() < 1.0, "{}", d.unpaved_km);
}

#[test]
fn a_route_with_no_refused_edge_is_whole_and_counts_its_unpaved_km() {
    let v = Roads { edges: vec![OK, GRAVEL, GRAVEL] };
    let d = drive(&v, TravelMode::Drive, OffroadChoice::Never, true, pt(3));
    assert!(d.rough_track.is_none());
    assert_eq!(shape_points(&d).last().copied(), Some(pt(3)));
    assert!((d.unpaved_km * 1000.0 - 2.0 * STEP * M_PER_DEG).abs() < 1.0, "{}", d.unpaved_km);
}

#[test]
fn without_the_marks_nothing_changes() {
    let v = Roads { edges: vec![OK, GRAVEL, REFUSED] };
    let d = drive(&v, TravelMode::Drive, OffroadChoice::Never, false, pt(3));
    assert!(d.rough_track.is_none());
    assert_eq!(d.unpaved_km, 0.0);
    assert_eq!(shape_points(&d).last().copied(), Some(pt(3)));
}

#[test]
fn a_refused_first_edge_leaves_nothing_to_stop_before_so_the_route_stays() {
    let v = Roads { edges: vec![REFUSED, OK, OK] };
    let d = drive(&v, TravelMode::Drive, OffroadChoice::Never, true, pt(3));
    assert!(d.rough_track.is_none());
    assert_eq!(shape_points(&d).last().copied(), Some(pt(3)));
}

#[test]
fn only_drive_is_checked() {
    let v = Roads { edges: vec![OK, GRAVEL, REFUSED] };
    for m in [TravelMode::Walk, TravelMode::Bike] {
        let d = drive(&v, m, OffroadChoice::Never, true, pt(3));
        assert!(d.rough_track.is_none(), "{m:?}");
        assert_eq!(d.unpaved_km, 0.0);
    }
}

#[test]
fn with_off_road_on_the_route_goes_on_from_the_stop_and_needs_no_offer() {
    let v = Roads { edges: vec![OK, GRAVEL, REFUSED] };
    let d = drive(&v, TravelMode::Drive, OffroadChoice::Auto, true, pt(3));
    assert!(d.ok, "{:?}", d.errors);
    let r = d.rough_track.as_ref().expect("a rough track stop");
    assert_eq!(r.at, pt(2));
    assert!(r.tail_built, "an off-road piece carries on from the stop: {:?}", d.warnings.iter().map(|w| w.message.clone()).collect::<Vec<_>>());
    assert_eq!(d.routing, "offroad");
}
