//! Track grade advisories on real Idaho tiles built with the track grade Lua (cache-packs `recipes/routing-graph.lua`). Runs only with
//! `OFFROAD_VALHALLA_LIB` (the shim) and `TRACKGRADE_TILES` (a tiles.tar built with the Lua), like parity_idaho.rs; skipped otherwise.
//!
//! Boise (43.6150, -116.2023) drives to the middle of two Boise-foothill tracks: Danskin 520 (OSM way 1381005615, tracktype grade2: unpaved,
//! no 4WD mark) and OSM way 13692694 (tracktype grade4: unpaved and marked "may need 4WD or high clearance"). Cache's Drive goes the whole
//! way to both, never cut, and counts the unpaved km and the 4WD km.
#![cfg(feature = "shim")]
use cache_offroad::directions::*;
use cache_offroad::pack::MemPack;
use cache_offroad::shim::{config_for_tiles, ShimValhalla};
use cache_offroad::RouteOptions;
use std::path::Path;

const BOISE: (f64, f64) = (43.6150, -116.2023);
const DANSKIN_520: (f64, f64) = (43.491468, -115.879484);
const GRADE4: (f64, f64) = (43.740183, -116.200176);

fn drive(to: (f64, f64), track_grade: bool) -> Option<Directions> {
    let (Some(lib), Some(tiles)) = (std::env::var("OFFROAD_VALHALLA_LIB").ok(), std::env::var("TRACKGRADE_TILES").ok()) else {
        eprintln!("OFFROAD_VALHALLA_LIB / TRACKGRADE_TILES not set: skipping");
        return None;
    };
    let v = ShimValhalla::load(Path::new(&lib), &config_for_tiles(Path::new(&tiles))).unwrap();
    let w = MemPack::blank(10, 10, 1300.0);
    let env = Env { pack: &w, elevation: &w, valhalla: &v, options: RouteOptions::default(), namer: None, version: "t".into(), track_grade };
    let mut r = DirectionsRequest::new(BOISE, to, TravelMode::Drive);
    r.offroad = OffroadChoice::Never;
    Some(env.directions(&r))
}

#[test]
fn a_grade2_track_is_driven_unpaved_and_not_marked_4wd() {
    let Some(d) = drive(DANSKIN_520, true) else { return };
    assert!(d.ok, "{:?}", d.errors);
    assert!(d.unpaved_km > 0.5, "the Danskin track is unpaved: {} km", d.unpaved_km);
    assert_eq!(d.hov3_km, 0.0, "grade2 has no 4WD mark");
    eprintln!("danskin: {:.1} km, {:.2} km unpaved, {:.2} km 4WD", d.distance_km, d.unpaved_km, d.hov3_km);
}

#[test]
fn a_grade4_track_is_driven_whole_and_counted_as_4wd() {
    let (Some(plain), Some(marked)) = (drive(GRADE4, false), drive(GRADE4, true)) else { return };
    assert!(plain.ok && marked.ok, "{:?} {:?}", plain.errors, marked.errors);
    assert_eq!(plain.unpaved_km, 0.0, "without the marker nothing is counted");
    assert_eq!(plain.hov3_km, 0.0);
    // never cut: same route, same end, with or without the marker
    assert_eq!(plain.shape, marked.shape);
    assert_eq!(plain.distance_km, marked.distance_km);
    assert!(marked.hov3_km > 0.05, "the grade4 way is 4WD: {} km", marked.hov3_km);
    assert!(marked.unpaved_km >= marked.hov3_km);
    eprintln!("grade4: {:.2} km whole, {:.2} km unpaved, {:.2} km 4WD", marked.distance_km, marked.unpaved_km, marked.hov3_km);
}
