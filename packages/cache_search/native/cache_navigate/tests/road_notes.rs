//! Road notes for voice guidance phases 2 and 3 (`cache_navigate::roadnotes` through `voice::voice_notes_with`): each rule on a
//! small synthetic route, then the ID-21 geometry of the co-pilot sample (`tests/data/id21.json`) against the sample's numbers.
//!
//! Synthetic routes are built in metres east (x) and north (y) from a start point: straights and arcs, 5 m apart.

use cache_navigate::roadnotes::{self, EdgeAttr, RoadAttrs};
use cache_navigate::voice::{self, NotePlace, NotePlaces, NoteTown};
use cache_offroad::valhalla::{decode_polyline6, encode_polyline6, LocateSnap, Trace, TraceEdge, Trip, Valhalla, ValhallaError};
use serde_json::{json, Value};
use std::sync::Mutex;

const LAT0: f64 = 43.6;
const LON0: f64 = -116.2;
const M_PER_DEG: f64 = 111_194.9;
const NOON: i64 = 1_797_274_800;

fn ll(x: f64, y: f64) -> (f64, f64) {
    (LAT0 + y / M_PER_DEG, LON0 + x / (M_PER_DEG * LAT0.to_radians().cos()))
}

/// A path of straights and arcs.
struct Path {
    xy: Vec<(f64, f64)>,
    heading: f64,
}

impl Path {
    fn new() -> Path {
        Path { xy: vec![(0.0, 0.0)], heading: 0.0 }
    }
    fn last(&self) -> (f64, f64) {
        *self.xy.last().unwrap()
    }
    fn straight_step(&mut self, len: f64, step: f64) -> &mut Path {
        let n = (len / step).ceil().max(1.0) as usize;
        let ds = len / n as f64;
        for _ in 0..n {
            let (x, y) = self.last();
            self.xy.push((x + ds * self.heading.sin(), y + ds * self.heading.cos()));
        }
        self
    }
    fn straight(&mut self, len: f64) -> &mut Path {
        self.straight_step(len, 5.0)
    }
    /// A left or right arc of `radius` metres turning `angle` degrees.
    fn arc(&mut self, radius: f64, angle: f64, left: bool) -> &mut Path {
        let total = angle.to_radians();
        let n = (radius * total / 2.0).ceil().max(2.0) as usize;
        let dth = total / n as f64;
        let sgn = if left { -1.0 } else { 1.0 };
        for _ in 0..n {
            let mid = self.heading + sgn * dth / 2.0;
            let chord = 2.0 * radius * (dth / 2.0).sin();
            let (x, y) = self.last();
            self.xy.push((x + chord * mid.sin(), y + chord * mid.cos()));
            self.heading += sgn * dth;
        }
        self
    }
    fn dist(&self) -> Vec<f64> {
        let mut d = vec![0.0];
        for w in self.xy.windows(2) {
            d.push(d.last().unwrap() + (w[1].0 - w[0].0).hypot(w[1].1 - w[0].1));
        }
        d
    }
    #[allow(dead_code)]
    fn total(&self) -> f64 {
        *self.dist().last().unwrap()
    }
    /// The index of the first point at or after `m` metres.
    fn at(&self, m: f64) -> usize {
        self.dist().iter().position(|d| *d >= m).unwrap_or(self.xy.len() - 1)
    }
    fn latlon(&self) -> Vec<(f64, f64)> {
        self.xy.iter().map(|p| ll(p.0, p.1)).collect()
    }
}

#[derive(Default, Clone)]
struct Fake {
    places: Vec<NotePlace>,
    towns: Vec<NoteTown>,
}

impl NotePlaces for Fake {
    fn near(&self, lat: f64, lon: f64, radius_m: f64) -> Vec<NotePlace> {
        self.places.iter().filter(|p| cache_offroad::grid::haversine_m(lat, lon, p.lat, p.lon) <= radius_m).cloned().collect()
    }
    fn open_at(&self, _: &str, _: f64, _: f64, _: i64) -> Option<bool> {
        None
    }
    fn towns_near(&self, lat: f64, lon: f64, radius_m: f64) -> Vec<NoteTown> {
        self.towns.iter().filter(|t| cache_offroad::grid::haversine_m(lat, lon, t.lat, t.lon) <= radius_m).cloned().collect()
    }
}

struct Edges(Vec<EdgeAttr>);

impl RoadAttrs for Edges {
    fn edges(&self, _: &[(f64, f64)], _: &[(usize, usize)], _: &[usize]) -> Vec<EdgeAttr> {
        self.0.clone()
    }
}

fn edge(begin: usize, end: usize, kph: Option<f64>, surface: &str, bridge: bool) -> EdgeAttr {
    EdgeAttr { begin, end, speed_limit_kph: kph, road_class: Some("secondary".into()), surface: Some(surface.into()), bridge, tunnel: false, lane_count: Some(1) }
}

fn man(index: usize, ty: &str, begin: usize, duration: f64) -> Value {
    json!({"index": index, "type": ty, "kind": "road", "begin_index": begin, "end_index": begin, "duration_s": duration})
}

/// A route object over the points; `duration` spread over a start and a destination maneuver.
fn route(pts: &[(f64, f64)], mans: Vec<Value>, segments: Option<Value>, duration: f64) -> Value {
    let mut r = json!({"route_id": "t", "to": {"id": "place:dest"}, "geometry": encode_polyline6(pts), "maneuvers": mans, "duration_s": duration});
    if let Some(s) = segments {
        r["segments"] = s;
    }
    r
}

fn plain_route(p: &Path, duration: f64) -> Value {
    let last = p.xy.len() - 1;
    route(&p.latlon(), vec![man(0, "start", 0, duration), man(1, "destination", last, 0.0)], None, duration)
}

fn notes_with(route: &Value, fake: &Fake, roads: &dyn RoadAttrs, travel: &str, hidden: &[&str]) -> Vec<Value> {
    let req = json!({"route": route, "options": {"depart_epoch_s": NOON, "travel": travel, "hidden_place_ids": hidden}});
    let out = voice::voice_notes_with(&req, fake, roads).expect("notes");
    assert_eq!(out["version"], 1);
    out["notes"].as_array().unwrap().clone()
}

fn run(route: &Value, edges: Vec<EdgeAttr>) -> Vec<Value> {
    notes_with(route, &Fake::default(), &Edges(edges), "drive", &[])
}

fn of_kind<'a>(notes: &'a [Value], kind: &str) -> Vec<&'a Value> {
    notes.iter().filter(|n| n["kind"] == kind).collect()
}

fn f(v: &Value, k: &str) -> f64 {
    v[k].as_f64().unwrap_or_else(|| panic!("{k} in {v}"))
}

fn approx(a: f64, b: f64, tol: f64) {
    assert!((a - b).abs() <= tol, "{a} is not within {tol} of {b}");
}

// ---- curves ----------------------------------------------------------------------------------------------------------

#[test]
fn radius_bands_give_the_rally_numbers_and_directions() {
    // six arcs, 400 m of straight between: radius 25 to 300, each long enough that the 50 m window sees the true radius
    let mut p = Path::new();
    let cases = [(25.0, 120.0, true), (40.0, 90.0, false), (65.0, 90.0, true), (100.0, 90.0, false), (150.0, 90.0, true), (300.0, 90.0, false)];
    p.straight(300.0);
    for (r, a, left) in cases {
        p.arc(r, a, left).straight(400.0);
    }
    let notes = run(&plain_route(&p, 600.0), vec![]);
    let curves = of_kind(&notes, "curve");
    assert_eq!(curves.len(), 6, "{curves:?}");
    let rally: Vec<i64> = curves.iter().map(|c| c["rally"].as_i64().unwrap()).collect();
    assert_eq!(rally, vec![1, 2, 3, 4, 5, 6]);
    let dirs: Vec<&str> = curves.iter().map(|c| c["direction"].as_str().unwrap()).collect();
    assert_eq!(dirs, vec!["left", "right", "left", "right", "left", "right"]);
    for (c, (r, _, _)) in curves.iter().zip(cases) {
        assert!((f(c, "radius_m") - r).abs() <= r * 0.12 + 2.0, "radius {} for {r}", f(c, "radius_m"));
        assert_eq!(c["hairpin"], false);
        assert_eq!(c["kind"], "curve");
        assert_eq!(c["priority"], 3);
        assert_eq!(c["over_crest"], false);
    }
    // the first starts about where the straight ends
    approx(f(curves[0], "at_m"), 300.0, 30.0);
    // a window that ends at the curve
    assert!(f(curves[0], "from_m") < f(curves[0], "to_m"));
    approx(f(curves[0], "to_m"), f(curves[0], "at_m"), 1.0);
}

#[test]
fn a_hairpin_turns_more_than_150_degrees_with_rally_zero() {
    let mut p = Path::new();
    p.straight(300.0).arc(30.0, 180.0, true).straight(300.0).arc(30.0, 140.0, false).straight(300.0);
    let notes = run(&plain_route(&p, 300.0), vec![]);
    let curves = of_kind(&notes, "curve");
    assert_eq!(curves.len(), 2);
    assert_eq!(curves[0]["hairpin"], true);
    assert_eq!(curves[0]["rally"], 0);
    approx(f(curves[0], "angle_deg"), 180.0, 12.0);
    assert_eq!(curves[1]["hairpin"], false);
    assert_ne!(curves[1]["rally"], 0);
}

#[test]
fn tightens_and_opens_follow_the_curvature_of_the_last_third_against_the_first() {
    let mut p = Path::new();
    p.straight(300.0).arc(200.0, 30.0, true).arc(100.0, 30.0, true).arc(50.0, 45.0, true).straight(300.0);
    p.arc(50.0, 45.0, false).arc(100.0, 30.0, false).arc(200.0, 30.0, false).straight(300.0);
    p.arc(100.0, 80.0, true).straight(300.0);
    let notes = run(&plain_route(&p, 300.0), vec![]);
    let curves = of_kind(&notes, "curve");
    assert_eq!(curves.len(), 3, "{curves:?}");
    assert_eq!((curves[0]["tightens"].as_bool(), curves[0]["opens"].as_bool()), (Some(true), Some(false)));
    assert_eq!((curves[1]["tightens"].as_bool(), curves[1]["opens"].as_bool()), (Some(false), Some(true)));
    assert_eq!((curves[2]["tightens"].as_bool(), curves[2]["opens"].as_bool()), (Some(false), Some(false)));
}

#[test]
fn a_kink_under_ten_degrees_is_not_a_curve() {
    let mut p = Path::new();
    p.straight(300.0).arc(150.0, 8.0, true).straight(300.0);
    assert!(of_kind(&run(&plain_route(&p, 60.0), vec![]), "curve").is_empty());
}

#[test]
fn chains_into_and_the_gap_to_the_next_curve() {
    let mut p = Path::new();
    // an S with 10 m between (chained), then 200 m (a distance call, not chained), then 600 m (no link)
    p.straight(300.0).arc(60.0, 90.0, true).straight(10.0).arc(60.0, 90.0, false).straight(200.0).arc(60.0, 90.0, true).straight(600.0).arc(60.0, 90.0, false).straight(300.0);
    let notes = run(&plain_route(&p, 300.0), vec![]);
    let c = of_kind(&notes, "curve");
    assert_eq!(c.len(), 4, "{c:?}");
    assert_eq!(c[0]["chained_next"], true);
    assert!(f(c[0], "gap_to_next_m") < 100.0);
    assert_eq!(c[1]["chained_next"], false);
    assert!(c[1]["gap_to_next_m"].as_f64().is_some_and(|g| (100.0..=300.0).contains(&g)), "{}", c[1]);
    assert_eq!(c[2]["chained_next"], false);
    assert!(c[2]["gap_to_next_m"].is_null());
    assert_eq!(c[3]["gap_to_next_m"], Value::Null);
    assert_eq!(c[3]["into_next"], false);
}

#[test]
fn a_curve_is_called_when_it_is_tighter_than_the_limit_suggests() {
    // radius 60: comfortable speed sqrt(3 * 60) m/s = 48 km/h
    let mut p = Path::new();
    p.straight(300.0).arc(60.0, 90.0, true).straight(300.0);
    let r = plain_route(&p, 60.0);
    let last = p.xy.len() - 1;
    let on = |kph: f64| run(&r, vec![edge(0, last, Some(kph), "paved_smooth", false)]);
    let fast = on(89.0);
    let c = of_kind(&fast, "curve")[0].clone();
    assert_eq!(c["called"], true);
    approx(f(&c, "comfortable_kph"), 48.0, 4.0);
    assert_eq!(c["limit_kph"], 89.0);
    assert_eq!(c["limit_posted"], true);
    // at 50 km/h the road asks no more than the curve does
    assert_eq!(of_kind(&on(50.0), "curve")[0]["called"], false);
    // no posted limit: the class default (secondary, 60 km/h), and it says so
    let none = run(&r, vec![edge(0, last, None, "paved_smooth", false)]);
    let d = of_kind(&none, "curve")[0];
    assert_eq!((d["limit_kph"].as_f64(), d["limit_posted"].as_bool()), (Some(60.0), Some(false)));
    // no attributes at all: not called (nothing to compare with)
    let bare = run(&r, vec![]);
    assert_eq!(of_kind(&bare, "curve")[0]["called"], false);
    assert!(of_kind(&bare, "curve")[0]["limit_kph"].is_null());
}

// ---- sections --------------------------------------------------------------------------------------------------------

fn hairpins(p: &mut Path, n: usize, gap: f64) {
    for i in 0..n {
        p.arc(30.0, 180.0, i % 2 == 0).straight(gap);
    }
}

#[test]
fn two_or_more_hairpins_within_3_km_make_a_hairpin_section() {
    let mut p = Path::new();
    p.straight(500.0);
    hairpins(&mut p, 3, 500.0);
    p.straight(4000.0);
    // one hairpin alone, 4 km on: no section
    p.arc(30.0, 180.0, true).straight(500.0);
    let notes = run(&plain_route(&p, 600.0), vec![]);
    let s = of_kind(&notes, "section");
    assert_eq!(s.len(), 1, "{s:?}");
    assert_eq!(s[0]["subtype"], "hairpins");
    assert_eq!(s[0]["count"], 3);
    assert_eq!(s[0]["priority"], 3);
    approx(f(s[0], "at_m"), 500.0, 40.0);
    // to the end of the last of the three: three arcs of about 94 m with 500 m between
    approx(f(s[0], "end_m"), 500.0 + 3.0 * 94.0 + 2.0 * 500.0, 60.0);
    // said before the first curve
    assert!(f(s[0], "from_m") < f(s[0], "at_m"));
    // the hairpins themselves are curve notes with rally 0
    assert_eq!(of_kind(&notes, "curve").iter().filter(|c| c["hairpin"] == true).count(), 4);
}

#[test]
fn hairpins_more_than_3_km_apart_are_not_a_section() {
    let mut p = Path::new();
    p.straight(500.0).arc(30.0, 180.0, true).straight(3500.0).arc(30.0, 180.0, false).straight(500.0);
    assert!(of_kind(&run(&plain_route(&p, 600.0), vec![]), "section").is_empty());
}

fn six_bends(p: &mut Path, n: usize) {
    for i in 0..n {
        p.arc(60.0, 90.0, i % 2 == 0).straight(200.0);
    }
}

#[test]
fn six_called_curves_within_3_km_make_a_winding_section() {
    let mut p = Path::new();
    p.straight(500.0);
    six_bends(&mut p, 6);
    p.straight(500.0);
    let r = plain_route(&p, 300.0);
    let last = p.xy.len() - 1;
    let fast = vec![edge(0, last, Some(89.0), "paved_smooth", false)];
    let notes = run(&r, fast);
    let s = of_kind(&notes, "section");
    assert_eq!(s.len(), 1, "{s:?}");
    assert_eq!((s[0]["subtype"].as_str(), s[0]["count"].as_i64()), (Some("winding"), Some(6)));
    approx(f(s[0], "at_m"), 500.0, 40.0);
    // no limits known: no curve is called, so no winding section
    assert!(of_kind(&run(&r, vec![]), "section").is_empty());
    // five are not enough
    let mut q = Path::new();
    q.straight(500.0);
    six_bends(&mut q, 5);
    q.straight(500.0);
    let last = q.xy.len() - 1;
    assert!(of_kind(&run(&plain_route(&q, 300.0), vec![edge(0, last, Some(89.0), "paved_smooth", false)]), "section").is_empty());
}

// ---- exclusions ------------------------------------------------------------------------------------------------------

fn one_curve_path() -> Path {
    let mut p = Path::new();
    p.straight(500.0).arc(60.0, 90.0, true).straight(500.0);
    p
}

#[test]
fn no_curve_note_starts_within_100_m_of_a_maneuver() {
    let p = one_curve_path();
    let last = p.xy.len() - 1;
    let with = |m: f64| {
        let r = route(&p.latlon(), vec![man(0, "start", 0, 100.0), man(1, "left", p.at(m), 10.0), man(2, "destination", last, 0.0)], None, 110.0);
        of_kind(&run(&r, vec![]), "curve").len()
    };
    // the curve starts at about 500 m: a maneuver at 560 m (60 m on) and at 430 m (70 m before) take it
    assert_eq!(with(560.0), 0);
    assert_eq!(with(430.0), 0);
    // 200 m away: it stays
    assert_eq!(with(700.0), 1);
    assert_eq!(with(300.0), 1);
}

#[test]
fn no_curve_note_in_town() {
    let p = one_curve_path();
    let r = plain_route(&p, 100.0);
    let (lat, lon) = ll(0.0, 600.0);
    let town = NoteTown { id: "loc:t".into(), name: "Curveton".into(), kind: "town".into(), lat, lon, population: None };
    let fake = Fake { towns: vec![town], ..Fake::default() };
    assert!(of_kind(&notes_with(&r, &fake, &Edges(vec![]), "drive", &[]), "curve").is_empty());
    // a town 5 km away: the curve stays
    let (lat, lon) = ll(5000.0, 600.0);
    let far = Fake { towns: vec![NoteTown { id: "loc:u".into(), name: "Farton".into(), kind: "town".into(), lat, lon, population: None }], ..Fake::default() };
    assert_eq!(of_kind(&notes_with(&r, &far, &Edges(vec![]), "drive", &[]), "curve").len(), 1);
}

#[test]
fn no_curve_note_on_an_off_road_leg() {
    let p = one_curve_path();
    let last = p.xy.len() - 1;
    let a = p.at(300.0);
    let b = p.at(900.0);
    let segs = json!([
        {"kind": "road", "start_index": 0, "end_index": a},
        {"kind": "offroad", "start_index": a, "end_index": b},
        {"kind": "road", "start_index": b, "end_index": last}
    ]);
    let r = route(&p.latlon(), vec![man(0, "start", 0, 100.0), man(1, "destination", last, 0.0)], Some(segs), 100.0);
    assert!(of_kind(&run(&r, vec![]), "curve").is_empty());
    // the same curve on a road leg is a note
    let segs = json!([{"kind": "road", "start_index": 0, "end_index": last}]);
    let r = route(&p.latlon(), vec![man(0, "start", 0, 100.0), man(1, "destination", last, 0.0)], Some(segs), 100.0);
    assert_eq!(of_kind(&run(&r, vec![]), "curve").len(), 1);
}

#[test]
fn on_foot_there_are_no_curve_or_speed_notes() {
    let p = one_curve_path();
    let last = p.xy.len() - 1;
    let r = plain_route(&p, 100.0);
    let edges = Edges(vec![edge(0, 40, Some(89.0), "paved_smooth", false), edge(40, last, Some(56.0), "paved_smooth", false)]);
    for travel in ["walk", "offroad_foot"] {
        let n = notes_with(&r, &Fake::default(), &edges, travel, &[]);
        assert!(n.iter().all(|x| x["kind"] != "curve" && x["kind"] != "section" && x["kind"] != "speed_drop"), "{travel}: {n:?}");
    }
    let n = notes_with(&r, &Fake::default(), &edges, "drive", &[]);
    assert_eq!(of_kind(&n, "curve").len(), 1);
    assert_eq!(of_kind(&n, "speed_drop").len(), 1);
}

// ---- road attributes -------------------------------------------------------------------------------------------------

fn straight_path(m: f64) -> Path {
    let mut p = Path::new();
    p.straight(m);
    p
}

#[test]
fn a_speed_drop_of_16_kph_or_more_with_both_sides_tagged() {
    let p = straight_path(3000.0);
    let r = plain_route(&p, 200.0);
    let n = p.xy.len();
    let e = |a: usize, b: usize, k: Option<f64>| edge(a, b, k, "paved_smooth", false);
    // 89 to 56 (a drop of 33), then 56 to 72 (an increase), then 72 to 56 (16), then 56 to 48 (8: not enough)
    let edges = vec![e(0, 100, Some(89.0)), e(100, 200, Some(56.0)), e(200, 300, Some(72.0)), e(300, 400, Some(56.0)), e(400, n - 1, Some(48.0))];
    let notes = run(&r, edges);
    let s = of_kind(&notes, "speed_drop");
    assert_eq!(s.len(), 2, "{s:?}");
    assert_eq!((f(s[0], "from_kph"), f(s[0], "to_kph")), (89.0, 56.0));
    assert_eq!((f(s[1], "from_kph"), f(s[1], "to_kph")), (72.0, 56.0));
    approx(f(s[0], "at_m"), 500.0, 1.0);
    assert_eq!(s[0]["priority"], 4);
    assert!(f(s[0], "from_m") <= f(s[0], "at_m") && f(s[0], "at_m") <= f(s[0], "to_m"));
}

#[test]
fn a_speed_drop_needs_both_sides_tagged_and_the_edges_to_meet() {
    let p = straight_path(3000.0);
    let r = plain_route(&p, 200.0);
    let n = p.xy.len();
    let e = |a: usize, b: usize, k: Option<f64>| edge(a, b, k, "paved_smooth", false);
    // an untagged edge between, and a gap between two edges
    let edges = vec![e(0, 100, Some(105.0)), e(100, 200, None), e(200, 300, Some(56.0)), e(310, n - 1, Some(40.0))];
    assert!(of_kind(&run(&r, edges), "speed_drop").is_empty());
}

#[test]
fn bridges_and_the_pavement_ending_are_road_notes() {
    let p = straight_path(4000.0);
    let r = plain_route(&p, 300.0);
    let n = p.xy.len();
    let e = |a: usize, b: usize, s: &str, br: bool| edge(a, b, Some(89.0), s, br);
    let edges = vec![
        e(0, 100, "paved_smooth", false),
        e(100, 140, "paved_smooth", true),
        e(140, 300, "paved_smooth", false),
        e(300, 400, "paved_rough", false),
        e(400, 500, "gravel", false),
        e(500, 600, "dirt", false),
        e(600, 700, "paved", false),
        e(700, n - 1, "paved_smooth", false),
    ];
    let notes = run(&r, edges);
    let rd = of_kind(&notes, "road");
    assert_eq!(rd.len(), 2, "{rd:?}");
    let b = rd.iter().find(|x| x["subtype"] == "bridge").unwrap();
    approx(f(b, "at_m"), 500.0, 1.0);
    approx(f(b, "end_m"), 700.0, 1.0);
    assert_eq!(b["priority"], 2);
    // the pavement ends at the gravel; the paved rough road before it is paved to paved: no note
    let g = rd.iter().find(|x| x["subtype"] == "gravel").unwrap();
    approx(f(g, "at_m"), 2000.0, 1.0);
    approx(f(g, "end_m"), 3000.0, 1.0);
    assert_eq!(g["detail"], "pavement ends");
    assert!(f(g, "from_m") < f(g, "at_m"));
    // a paved to paved change and a one-lane bridge guess are never notes
    assert!(rd.iter().all(|x| x["subtype"] != "narrow" && x["subtype"] != "paved_rough"));
}

#[test]
fn no_attributes_no_road_notes() {
    let p = straight_path(2000.0);
    let n = run(&plain_route(&p, 100.0), vec![]);
    assert!(n.iter().all(|x| x["kind"] != "road" && x["kind"] != "speed_drop"));
}

// ---- towns -----------------------------------------------------------------------------------------------------------

fn town(id: &str, name: &str, x: f64, y: f64) -> NoteTown {
    let (lat, lon) = ll(x, y);
    NoteTown { id: format!("loc:{id}"), name: name.into(), kind: "town".into(), lat, lon, population: None }
}

/// A 60 km straight north, 25 m/s: 2400 s.
fn long_road() -> (Path, Value) {
    let mut p = Path::new();
    p.straight_step(60_000.0, 100.0);
    let last = p.xy.len() - 1;
    let r = route(&p.latlon(), vec![man(0, "start", 0, 2400.0), man(1, "destination", last, 0.0)], None, 2400.0);
    (p, r)
}

#[test]
fn a_town_is_named_after_15_minutes_of_rural_driving_and_never_the_start_or_the_end() {
    let (_p, r) = long_road();
    // Startville holds the start; Midway at 30 km is 1200 s on; Nearby sits 4 km after it (a minute away from Midway's edge);
    // Endburg holds the destination
    let fake = Fake { towns: vec![town("a", "Startville", 0.0, 0.0), town("b", "Midway", 100.0, 30_000.0), town("c", "Nearby", 0.0, 33_000.0), town("d", "Endburg", 0.0, 60_000.0)], ..Fake::default() };
    let n = notes_with(&r, &fake, &Edges(vec![]), "drive", &[]);
    let t = of_kind(&n, "town");
    assert_eq!(t.len(), 1, "{t:?}");
    assert_eq!((t[0]["name"].as_str(), t[0]["place_id"].as_str()), (Some("Midway"), Some("loc:b")));
    assert_eq!((f(t[0], "lat"), f(t[0], "lon")), ll(100.0, 30_000.0));
    assert_eq!(t[0]["kind"], "town");
    assert_eq!(t[0]["priority"], 5);
    // entering at about 30 km less the town's 800 m reach
    approx(f(t[0], "at_m"), 29_200.0, 60.0);
    assert!(f(t[0], "from_m") < f(t[0], "at_m") && f(t[0], "at_m") < f(t[0], "to_m"));
}

#[test]
fn a_town_after_less_than_15_minutes_is_not_named() {
    let (_p, r) = long_road();
    // 12 km is 480 s from the start: not enough
    let fake = Fake { towns: vec![town("b", "Soonville", 0.0, 12_000.0)], ..Fake::default() };
    assert!(of_kind(&notes_with(&r, &fake, &Edges(vec![]), "drive", &[]), "town").is_empty());
    // the route's end town after a long rural drive is still not named
    let fake = Fake { towns: vec![town("e", "Endburg", 0.0, 60_000.0)], ..Fake::default() };
    assert!(of_kind(&notes_with(&r, &fake, &Edges(vec![]), "drive", &[]), "town").is_empty());
}

#[test]
fn town_reach_follows_kind_and_population() {
    assert_eq!(roadnotes::town_radius_m("hamlet", None), 250.0);
    assert_eq!(roadnotes::town_radius_m("village", Some(100)), 500.0);
    assert_eq!(roadnotes::town_radius_m("city", Some(485)), 1000.0);
    approx(roadnotes::town_radius_m("city", Some(235_000)), 6_899.0, 5.0);
    assert_eq!(roadnotes::town_radius_m("city", Some(9_000_000)), 8000.0);
}

// ---- scenery ---------------------------------------------------------------------------------------------------------

fn place(id: &str, name: &str, kind: &str, x: f64, y: f64) -> NotePlace {
    let (lat, lon) = ll(x, y);
    NotePlace { id: format!("place:{id}"), name: Some(name.into()), kind_id: Some(kind.into()), lat, lon, confidence: None, brand: false, hours: None, elevation_m: None }
}

fn scenery(notes: &[Value]) -> Vec<&Value> {
    of_kind(notes, "scenery")
}

fn scenic_route() -> Value {
    let p = straight_path(30_000.0);
    plain_route(&p, 1200.0)
}

#[test]
fn a_pass_on_the_route_is_a_scenery_note_with_its_elevation() {
    let mut pass = place("p1", "Mores Creek Summit", "mountain_pass", 30.0, 12_000.0);
    pass.elevation_m = Some(1864.0);
    let fake = Fake { places: vec![pass, place("p2", "Far Pass", "mountain_pass", 400.0, 15_000.0), place("p3", "", "mountain_pass", 10.0, 16_000.0)], ..Fake::default() };
    let n = notes_with(&scenic_route(), &fake, &Edges(vec![]), "drive", &[]);
    let s = scenery(&n);
    assert_eq!(s.len(), 1, "{s:?}");
    assert_eq!((s[0]["subtype"].as_str(), s[0]["name"].as_str()), (Some("pass"), Some("Mores Creek Summit")));
    assert_eq!(s[0]["elevation_m"], 1864.0);
    assert_eq!(s[0]["place_id"], "place:p1");
    assert_eq!((f(s[0], "lat"), f(s[0], "lon")), ll(30.0, 12_000.0));
    assert_eq!(s[0]["priority"], 6);
    assert!(s[0]["side"].is_null());
    approx(f(s[0], "at_m"), 12_000.0, 30.0);
    // said about 1 km before, never after
    assert!(f(s[0], "from_m") < 11_000.0 && f(s[0], "to_m") < f(s[0], "at_m"));
    // on foot: nearer, 300 m
    let w = notes_with(&scenic_route(), &fake, &Edges(vec![]), "walk", &[]);
    let sw = scenery(&w);
    assert_eq!(sw.len(), 1);
    assert!(f(sw[0], "from_m") > f(s[0], "from_m"));
}

#[test]
fn a_saddle_counts_as_a_pass_and_a_missing_elevation_is_null() {
    let fake = Fake { places: vec![place("s1", "Fishhook Saddle", "saddle", 0.0, 9_000.0)], ..Fake::default() };
    let n = notes_with(&scenic_route(), &fake, &Edges(vec![]), "drive", &[]);
    let s = scenery(&n);
    assert_eq!(s.len(), 1);
    assert!(s[0]["elevation_m"].is_null());
}

#[test]
fn lakes_within_500_m_and_rivers_within_300_m_with_the_side() {
    let fake = Fake {
        places: vec![
            place("l1", "Redfish Lake", "lake", 300.0, 5_000.0),
            place("l2", "Far Lake", "lake", -700.0, 8_000.0),
            place("r1", "Payette River", "river", -250.0, 11_000.0),
            place("r2", "Far River", "river", 400.0, 14_000.0),
            place("w1", "Reservoir", "water_body", 100.0, 17_000.0),
        ],
        ..Fake::default()
    };
    let n = notes_with(&scenic_route(), &fake, &Edges(vec![]), "drive", &[]);
    let s = scenery(&n);
    let names: Vec<&str> = s.iter().map(|x| x["name"].as_str().unwrap()).collect();
    assert_eq!(names, vec!["Redfish Lake", "Payette River", "Reservoir"]);
    // the route runs north: east is the right, west the left
    assert_eq!(s[0]["side"], "right");
    assert_eq!(s[1]["side"], "left");
    assert!(s.iter().all(|x| x["subtype"] == "water"));
    approx(f(s[0], "at_m"), 5_000.0, 30.0);
    assert!(f(s[0], "to_m") <= f(s[0], "at_m") + 1.0 && f(s[0], "from_m") < f(s[0], "at_m"));
}

#[test]
fn a_peak_is_named_when_it_comes_into_view_ahead_within_the_distance() {
    let fake = Fake {
        places: vec![
            place("k1", "Castle Peak", "peak", -4_000.0, 14_000.0),
            place("k2", "Distant Peak", "peak", -20_000.0, 14_000.0),
            place("k3", "", "peak", -3_000.0, 14_000.0),
            place("k4", "Behind Peak", "peak", 3_000.0, -4_000.0),
        ],
        ..Fake::default()
    };
    let n = notes_with(&scenic_route(), &fake, &Edges(vec![]), "drive", &[]);
    let s = scenery(&n);
    assert_eq!(s.len(), 1, "{s:?}");
    assert_eq!((s[0]["subtype"].as_str(), s[0]["name"].as_str(), s[0]["side"].as_str()), (Some("peak"), Some("Castle Peak"), Some("left")));
    // first within 45 degrees of straight ahead: it was within reach and ahead well before the point abeam (14 km)
    assert!(f(s[0], "at_m") < 14_000.0 - 2_000.0, "{}", s[0]);
    assert!(f(s[0], "to_m") >= 13_900.0);
    approx(f(s[0], "offset_m"), 4000.0, 20.0);
}

#[test]
fn peak_distance_is_15_km_by_car_and_8_km_on_foot() {
    let fake = Fake { places: vec![place("k1", "Middle Peak", "peak", 10_000.0, 14_000.0)], ..Fake::default() };
    assert_eq!(scenery(&notes_with(&scenic_route(), &fake, &Edges(vec![]), "drive", &[])).len(), 1);
    assert!(scenery(&notes_with(&scenic_route(), &fake, &Edges(vec![]), "walk", &[])).is_empty());
}

#[test]
fn scenery_is_dropped_when_hidden_or_in_town_and_listed_once() {
    let fake = Fake {
        places: vec![
            place("p1", "Hidden Pass", "mountain_pass", 0.0, 6_000.0),
            place("p2", "Town Pass", "mountain_pass", 0.0, 9_000.0),
            place("p3", "Twin Pass", "mountain_pass", 0.0, 12_000.0),
            place("p4", "Twin Pass", "mountain_pass", 20.0, 12_500.0),
        ],
        towns: vec![town("t", "Passtown", 0.0, 9_100.0)],
    };
    let n = notes_with(&scenic_route(), &fake, &Edges(vec![]), "drive", &["place:p1"]);
    let names: Vec<&str> = scenery(&n).iter().map(|x| x["name"].as_str().unwrap()).collect();
    assert_eq!(names, vec!["Twin Pass"]);
}

#[test]
fn passes_come_before_peaks_before_water_at_the_same_spot() {
    let fake = Fake {
        places: vec![place("w", "Pond Lake", "lake", 100.0, 8_000.0), place("k", "Hill Peak", "peak", 1000.0, 8_000.0), place("p", "Gap Pass", "mountain_pass", 0.0, 8_000.0)],
        ..Fake::default()
    };
    let n = notes_with(&scenic_route(), &fake, &Edges(vec![]), "drive", &[]);
    let ranks: Vec<(String, i64)> = scenery(&n).iter().map(|x| (x["subtype"].as_str().unwrap().to_string(), x["order"].as_i64().unwrap())).collect();
    assert!(ranks.contains(&("pass".to_string(), 0)) && ranks.contains(&("peak".to_string(), 1)) && ranks.contains(&("water".to_string(), 2)), "{ranks:?}");
}

// ---- the operation ---------------------------------------------------------------------------------------------------

#[test]
fn an_off_road_route_still_gets_road_notes_and_no_landmarks_and_the_notes_are_in_route_order() {
    let mut p = Path::new();
    p.straight(500.0).arc(60.0, 90.0, true).straight(500.0);
    let r = route(&p.latlon(), vec![], None, 200.0);
    let n = notes_with(&r, &Fake::default(), &Edges(vec![]), "offroad_drive", &[]);
    assert_eq!(of_kind(&n, "curve").len(), 1);
    assert!(n.iter().all(|x| x["kind"] != "turn_landmark"));
    let from: Vec<f64> = n.iter().map(|x| f(x, "from_m")).collect();
    assert!(from.windows(2).all(|w| w[0] <= w[1]));
}

#[test]
fn the_plain_operation_has_no_road_attributes_and_still_answers() {
    let p = one_curve_path();
    let req = json!({"route": plain_route(&p, 100.0), "options": {"depart_epoch_s": NOON, "travel": "drive"}});
    let out = voice::voice_notes(&req, &Fake::default()).unwrap();
    assert_eq!(out["notes"].as_array().unwrap().iter().filter(|n| n["kind"] == "curve").count(), 1);
}

// ---- edges from the router ---------------------------------------------------------------------------------------------

/// A router that answers `trace_route` with edges of 10 points each, on the shape it was given.
struct Walker {
    asked: Mutex<Vec<usize>>,
    drop_shape: bool,
}

impl Valhalla for Walker {
    fn locate(&self, _: f64, _: f64, _: &str) -> Option<LocateSnap> {
        None
    }
    fn route(&self, _: (f64, f64), _: (f64, f64), _: &str) -> Result<Trip, ValhallaError> {
        Err(ValhallaError::msg("n/a"))
    }
    fn trace_attributes(&self, _: &str) -> Result<Trace, ValhallaError> {
        Err(ValhallaError::msg("the map-matching call is not the one to use"))
    }
    fn trace_route(&self, enc: &str) -> Result<Trace, ValhallaError> {
        let n = decode_polyline6(enc).len();
        self.asked.lock().unwrap().push(n);
        let mut edges = Vec::new();
        let mut i = 0;
        while i + 1 < n {
            let j = (i + 10).min(n - 1);
            edges.push(TraceEdge {
                begin_shape_index: Some(i as i64),
                end_shape_index: Some(j as i64),
                speed_limit_kph: Some(56.0),
                bridge: Some(i == 10),
                road_class: Some("secondary".into()),
                surface: Some("paved_smooth".into()),
                ..Default::default()
            });
            i = j;
        }
        Ok(Trace { edges, shape: Some(if self.drop_shape { encode_polyline6(&[(1.0, 1.0)]) } else { enc.to_string() }) })
    }
}

#[test]
fn edges_come_from_trace_route_on_the_roads_own_shape_with_the_stretchs_offset() {
    let pts: Vec<(f64, f64)> = (0..60).map(|i| ll(0.0, i as f64 * 10.0)).collect();
    let v = Walker { asked: Mutex::new(vec![]), drop_shape: false };
    // two road stretches: points 0..=20 and 30..=59
    let e = roadnotes::edges_with(&v, &pts, &[(0, 20), (30, 59)], &[]);
    assert_eq!(*v.asked.lock().unwrap(), vec![21, 30]);
    assert_eq!(e[0].begin, 0);
    assert_eq!((e[2].begin, e[2].end), (30, 40));
    assert!(e.windows(2).all(|w| w[0].begin <= w[1].begin));
    assert!(e.iter().any(|x| x.bridge && x.begin == 10));
    assert_eq!(e[0].speed_limit_kph, Some(56.0));
    // an answer on another shape is left out, not guessed
    let bad = Walker { asked: Mutex::new(vec![]), drop_shape: true };
    assert!(roadnotes::edges_with(&bad, &pts, &[(0, 59)], &[]).is_empty());
}

#[test]
fn a_long_stretch_is_split_at_a_maneuver() {
    // 13,000 points: over the 12,000 one call takes; the cut at 7000 is where it splits
    let pts: Vec<(f64, f64)> = (0..13_000).map(|i| ll(0.0, i as f64 * 2.0)).collect();
    let v = Walker { asked: Mutex::new(vec![]), drop_shape: false };
    let e = roadnotes::edges_with(&v, &pts, &[(0, 12_999)], &[7000, 100]);
    assert_eq!(*v.asked.lock().unwrap(), vec![7001, 6000]);
    assert!(e.last().unwrap().end >= 12_990);
}

// ---- ID-21, the co-pilot sample's route -------------------------------------------------------------------------------

fn id21() -> (Value, Vec<(f64, f64)>) {
    let fx: Value = serde_json::from_str(include_str!("data/id21.json")).unwrap();
    let pts = decode_polyline6(fx["polyline6"].as_str().unwrap());
    assert_eq!(pts.len() as u64, fx["points"].as_u64().unwrap());
    (fx, pts)
}

/// The sample's posted limits as edges: its segments' `maxspeed` (mph) mapped onto this line by the share of the route.
fn id21_edges(fx: &Value, pts: &[(f64, f64)]) -> Vec<EdgeAttr> {
    let mut cum = vec![0.0];
    for w in pts.windows(2) {
        cum.push(cum.last().unwrap() + cache_offroad::grid::haversine_m(w[0].0, w[0].1, w[1].0, w[1].1));
    }
    let segs = fx["segments"].as_array().unwrap();
    let total_km = segs.last().unwrap()["end_km"].as_f64().unwrap();
    let scale = cum.last().unwrap() / (total_km * 1000.0);
    let at = |km: f64| cum.partition_point(|c| *c < km * 1000.0 * scale).min(pts.len() - 1);
    let mut out = Vec::new();
    for s in segs {
        let (a, b) = (at(s["km"].as_f64().unwrap()), at(s["end_km"].as_f64().unwrap()));
        if b <= a {
            continue;
        }
        let kph = s["maxspeed"].as_str().and_then(|m| m.trim_end_matches(" mph").parse::<f64>().ok()).map(|mph| (mph * 1.609_344).round());
        out.push(EdgeAttr { begin: a, end: b, speed_limit_kph: kph, road_class: s["highway"].as_str().map(String::from), surface: Some("paved_smooth".into()), ..Default::default() });
    }
    out
}

/// The co-pilot sample's ID-21 numbers (SUMMARY.md): 326 curves, 16 hairpins. Its other counts (bands, trends, chained) are not
/// reproducible to the unit from the sample's own 6-decimal geometry: the sample's own code on this geometry gives 326 curves with
/// 78 tightening and 90 opening (published 84 and 95), and a 0.2% change of the metres-per-degree it uses gives 329 curves. A
/// run of curves sits within a few percent of the 400 m, 10 degree and 1.25 trend limits, so the counts move by a few with
/// any change of projection. The test pins what is stable and keeps the rest within that spread.
#[test]
fn id21_curves_match_the_co_pilot_sample() {
    let (fx, pts) = id21();
    let edges = id21_edges(&fx, &pts);
    let r = route(&pts, vec![], None, 6000.0);
    let notes = run(&r, edges);
    let curves = of_kind(&notes, "curve");
    let hairpins = curves.iter().filter(|c| c["hairpin"] == true).count();
    let s = &fx["sample"];
    let count = |p: &dyn Fn(&Value) -> bool| curves.iter().filter(|c| p(c)).count();
    let chained = count(&|c| c["chained_next"] == true);
    let tightens = count(&|c| c["tightens"] == true);
    let opens = count(&|c| c["opens"] == true);
    let called = count(&|c| c["called"] == true);
    eprintln!(
        "ID-21: curves {} (sample {}), hairpins {} ({}), chained {} ({}), tightens {} ({}), opens {} ({}), called {} (design 130), into {}",
        curves.len(), s["curves"], hairpins, s["hairpins"], chained, s["chained_next"], tightens, s["tightens"], opens, s["opens"], called,
        count(&|c| c["into_next"] == true),
    );
    assert_eq!(curves.len() as u64, s["curves"].as_u64().unwrap());
    assert_eq!(hairpins as u64, s["hairpins"].as_u64().unwrap());
    let near = |a: usize, b: u64, tol: i64| (a as i64 - b as i64).abs() <= tol;
    assert!(near(chained, s["chained_next"].as_u64().unwrap(), 6), "chained {chained}");
    assert!(near(tightens, s["tightens"].as_u64().unwrap(), 20), "tightens {tightens}");
    assert!(near(opens, s["opens"].as_u64().unwrap(), 20), "opens {opens}");
    // the 50 m radius bands of the sample, each within 4
    let b = &s["bands"];
    let band = |lo: f64, hi: f64| count(&|c| (lo..hi).contains(&f(c, "radius_m")));
    eprintln!("bands {} {} {} {} (sample {})", band(0.0, 50.0), band(50.0, 100.0), band(100.0, 200.0), band(200.0, 400.1), b);
    assert!(near(band(0.0, 50.0), b["lt50"].as_u64().unwrap(), 4));
    assert!(near(band(50.0, 100.0), b["r50_100"].as_u64().unwrap(), 4));
    assert!(near(band(100.0, 200.0), b["r100_200"].as_u64().unwrap(), 4));
    assert!(near(band(200.0, 400.1), b["r200_400"].as_u64().unwrap(), 4));
    // the design (3.1) says the rule calls 130 of the 326 on the 50 m radius
    assert!(near(called, 130, 6), "called {called}");
    // rally numbers: every hairpin is 0, nothing else is
    assert!(curves.iter().all(|c| (c["rally"] == 0) == (c["hairpin"] == true)));
    // the winding and hairpin sections of the whole route
    let sections = of_kind(&notes, "section");
    let hp: Vec<_> = sections.iter().filter(|x| x["subtype"] == "hairpins").collect();
    let wd: Vec<_> = sections.iter().filter(|x| x["subtype"] == "winding").collect();
    eprintln!("ID-21 sections: hairpins {:?} winding {:?}", hp.iter().map(|x| (f(x, "at_m"), f(x, "end_m"), x["count"].as_i64())).collect::<Vec<_>>(), wd.iter().map(|x| (f(x, "at_m"), f(x, "end_m"), x["count"].as_i64())).collect::<Vec<_>>());
    assert!(!hp.is_empty());
}

#[test]
fn id21_the_curves_sit_where_the_sample_has_them() {
    let (fx, pts) = id21();
    let r = route(&pts, vec![], None, 6000.0);
    let notes = run(&r, vec![]);
    let curves = of_kind(&notes, "curve");
    let s = &fx["sample"];
    let km = s["curve_km"].as_array().unwrap();
    let rmin = s["curve_rmin"].as_array().unwrap();
    // the route is a little longer here than in the sample's plane: compare by share of the route
    let scale = f(curves.last().unwrap(), "at_m") / (km.last().unwrap().as_f64().unwrap() * 1000.0);
    let (mut matched, mut radius_ok) = (0, 0);
    for (k, rm) in km.iter().zip(rmin) {
        let want = k.as_f64().unwrap() * 1000.0 * scale;
        if let Some(c) = curves.iter().find(|c| (f(c, "at_m") - want).abs() <= 60.0) {
            matched += 1;
            if (f(c, "radius_m") - rm.as_f64().unwrap()).abs() <= 3.0 + 0.12 * rm.as_f64().unwrap() {
                radius_ok += 1;
            }
        }
    }
    eprintln!("ID-21: {matched} of {} sample curves have a curve here within 60 m; {radius_ok} of them within 12% + 3 m of its radius (scale {scale:.4})", km.len());
    assert!(matched * 100 >= km.len() * 95, "{matched}");
    assert!(radius_ok * 100 >= matched * 80, "{radius_ok}");
}

#[test]
fn id21_has_curves_into_each_other_and_chains_with_gaps() {
    let (_fx, pts) = id21();
    let notes = run(&route(&pts, vec![], None, 6000.0), vec![]);
    let curves = of_kind(&notes, "curve");
    let into = curves.iter().filter(|c| c["into_next"] == true).count();
    assert!(into > 20, "{into}");
    for c in &curves {
        match c["gap_to_next_m"].as_f64() {
            Some(g) => assert!((0.0..=300.0).contains(&g)),
            None => assert_eq!(c["into_next"], false),
        }
        assert_eq!(c["into_next"] == true, c["gap_to_next_m"].as_f64().is_some_and(|g| g <= 30.0));
        assert_eq!(c["chained_next"] == true, c["gap_to_next_m"].as_f64().is_some_and(|g| g < 100.0));
    }
}

#[test]
fn at_most_three_peaks_per_10_km_nearest_first_with_a_rank() {
    // five named peaks abeam of the 10 to 20 km bucket, at 6, 2, 9, 4 and 12 km off the road
    let fake = Fake {
        places: vec![
            place("k1", "Six", "peak", -6_000.0, 15_000.0),
            place("k2", "Two", "peak", 2_000.0, 15_500.0),
            place("k3", "Nine", "peak", -9_000.0, 16_000.0),
            place("k4", "Four", "peak", 4_000.0, 14_500.0),
            place("k5", "Twelve", "peak", -12_000.0, 15_200.0),
        ],
        ..Fake::default()
    };
    let n = notes_with(&scenic_route(), &fake, &Edges(vec![]), "drive", &[]);
    let mut peaks: Vec<(i64, String)> = scenery(&n).iter().map(|x| (x["rank"].as_i64().unwrap(), x["name"].as_str().unwrap().to_string())).collect();
    peaks.sort();
    assert_eq!(peaks, vec![(1, "Two".to_string()), (2, "Four".to_string()), (3, "Six".to_string())]);
}
