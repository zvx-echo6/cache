//! Track grade post-check on real Idaho tiles built with the track grade Lua (cache-packs `recipes/routing-graph.lua`). Runs only with
//! `OFFROAD_VALHALLA_LIB` (the shim) and `TRACKGRADE_TILES` (a tiles.tar built with the Lua), like parity_idaho.rs; skipped otherwise.
//!
//! Boise (43.6150, -116.2023) drives to the middle of two Boise-foothill tracks: Danskin 520 (OSM way 1381005615, tracktype grade2, a
//! car may take it) and OSM way 13692694 (tracktype grade4, a car may not). Cache's Drive must go the whole way to the first and stop
//! at the road end before the second, with the one warning wording and the unpaved km counted.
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
fn a_grade2_track_is_driven_and_its_unpaved_km_counted() {
    let Some(d) = drive(DANSKIN_520, true) else { return };
    assert!(d.ok, "{:?}", d.errors);
    assert!(d.rough_track.is_none(), "grade2 is allowed for cars");
    assert!(d.unpaved_km > 0.5, "the Danskin track is unpaved: {} km", d.unpaved_km);
    eprintln!("danskin: {:.1} km, {:.2} km unpaved", d.distance_km, d.unpaved_km);
}

#[test]
fn a_grade4_track_stops_the_drive_before_it() {
    let (Some(whole), Some(cut)) = (drive(GRADE4, false), drive(GRADE4, true)) else { return };
    assert!(whole.ok && cut.ok, "{:?} {:?}", whole.errors, cut.errors);
    assert!(whole.rough_track.is_none() && whole.unpaved_km == 0.0, "without the marks nothing changes");
    let r = cut.rough_track.as_ref().expect("a rough track stop");
    assert!(!r.tail_built);
    assert!(cut.distance_km < whole.distance_km, "{} < {}", cut.distance_km, whole.distance_km);
    assert_eq!(cut.steps.last().unwrap().type_, "destination");
    eprintln!("grade4: whole {:.2} km, stops at {:?} after {:.2} km", whole.distance_km, r.at, cut.distance_km);
}
