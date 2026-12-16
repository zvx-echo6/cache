//! Landmark selection (`cache_navigate::voice`): each rule on a small synthetic route, then one junction of the Boise sample.
//!
//! The route: north from (J.y - 300 m) to the junction J, then 300 m east (a right turn) or west (a left turn). Places are put
//! at metres east (x) and north (y) of J.

use cache_navigate::voice::{self, NotePlace, NotePlaces};
use cache_offroad::valhalla::encode_polyline6;
use serde_json::{json, Value};

const LAT0: f64 = 43.6;
const LON0: f64 = -116.2;
const M_PER_DEG: f64 = 111_194.9;
/// 2026-12-14 19:00 UTC: noon in Boise.
const NOON: i64 = 1_797_274_800;
/// 2026-12-14 07:30 UTC: half past midnight in Boise.
const NIGHT: i64 = 1_797_233_400;
/// 2026-12-14 23:40 UTC: 4:40 pm in Boise, about 15 minutes before sunset.
const DUSK: i64 = 1_797_291_600;

fn ll(x: f64, y: f64) -> (f64, f64) {
    (LAT0 + y / M_PER_DEG, LON0 + x / (M_PER_DEG * LAT0.to_radians().cos()))
}

#[derive(Default)]
struct Fake(Vec<NotePlace>);

/// Test fixtures use the same pinned source bytes that a phone downloads.
fn kinds() -> &'static std::collections::HashMap<String, voice::Kind> {
    static TABLE: std::sync::OnceLock<std::collections::HashMap<String, voice::Kind>> = std::sync::OnceLock::new();
    TABLE.get_or_init(|| voice::parse_kinds(include_str!("../data/kind-table.tsv")))
}

impl NotePlaces for Fake {
    fn kind(&self, id: &str) -> Option<&voice::Kind> {
        kinds().get(id)
    }
    fn near(&self, lat: f64, lon: f64, radius_m: f64) -> Vec<NotePlace> {
        self.0.iter().filter(|p| cache_offroad::grid::haversine_m(lat, lon, p.lat, p.lon) <= radius_m).cloned().collect()
    }
    fn open_at(&self, hours: &str, _lat: f64, _lon: f64, _t: i64) -> Option<bool> {
        match hours {
            "closed" => Some(false),
            "open" => Some(true),
            _ => None,
        }
    }
}

fn place(id: &str, name: &str, kind: &str, x: f64, y: f64) -> NotePlace {
    let (lat, lon) = ll(x, y);
    NotePlace { id: format!("place:{id}"), name: Some(name.into()), kind_id: Some(kind.into()), lat, lon, confidence: None, brand: false, hours: None, elevation_m: None }
}

fn chain(id: &str, name: &str, kind: &str, x: f64, y: f64) -> NotePlace {
    NotePlace { brand: true, ..place(id, name, kind, x, y) }
}

/// A route that goes north to J and turns (`right` or `left`) for 300 m, then arrives. `destination` is the id of the place
/// the route is to.
fn route(turn: &str, durations: [f64; 2]) -> Value {
    let sign = if turn.ends_with("left") { -1.0 } else { 1.0 };
    let mut pts: Vec<(f64, f64)> = (0..=30).map(|i| ll(0.0, -300.0 + 10.0 * i as f64)).collect();
    pts.extend((1..=30).map(|i| ll(sign * 10.0 * i as f64, 0.0)));
    json!({
        "route_id": "t",
        "to": {"id": "place:dest", "lat": pts[60].0, "lon": pts[60].1},
        "geometry": encode_polyline6(&pts),
        "maneuvers": [
            {"index": 0, "type": "start", "kind": "road", "begin_index": 0, "end_index": 30, "duration_s": durations[0]},
            {"index": 1, "type": turn, "kind": "road", "begin_index": 30, "end_index": 60, "duration_s": durations[1]},
            {"index": 2, "type": "destination", "kind": "road", "begin_index": 60, "end_index": 60, "duration_s": 0.0}
        ]
    })
}

fn run(turn: &str, depart: i64, places: Vec<NotePlace>, hidden: &[&str]) -> Vec<Value> {
    run_route(route(turn, [30.0, 30.0]), depart, places, hidden, "drive")
}

fn run_route(route: Value, depart: i64, places: Vec<NotePlace>, hidden: &[&str], travel: &str) -> Vec<Value> {
    let req = json!({"route": route, "options": {"depart_epoch_s": depart, "travel": travel, "hidden_place_ids": hidden}});
    let out = voice::voice_notes(&req, &Fake(places)).expect("notes");
    assert_eq!(out["version"], 1);
    out["notes"].as_array().unwrap().clone()
}

fn turn_note(notes: &[Value]) -> Option<&Value> {
    notes.iter().find(|n| n["kind"] == "turn_landmark")
}

#[test]
fn published_kind_table_has_the_expected_columns_and_scores() {
    let k = kinds();
    assert!(k.len() > 2000);
    let fuel = &k["fuel"];
    assert_eq!((fuel.day, fuel.night, fuel.spoken.as_str(), fuel.by_brand), (3, 3, "gas station", true));
}

#[test]
fn sun_arithmetic() {
    let noon = voice::sun_elevation_deg(LAT0, LON0, NOON);
    assert!((20.0..26.0).contains(&noon), "{noon}");
    assert!(voice::sun_elevation_deg(LAT0, LON0, NIGHT) < -30.0);
    assert!(voice::is_daylight(LAT0, LON0, NOON) && !voice::is_daylight(LAT0, LON0, NIGHT));
    // sunset in Boise on 14 December is about 16:56 MST (23:56 UTC)
    assert!(voice::is_daylight(LAT0, LON0, NOON + 4 * 3600 + 30 * 60));
    assert!(!voice::is_daylight(LAT0, LON0, NOON + 5 * 3600 + 30 * 60));
}

#[test]
fn after_a_place_beside_the_road_before_the_turn() {
    let notes = run("right", NOON, vec![chain("shell", "Shell", "fuel", 12.0, -40.0)], &[]);
    let n = turn_note(&notes).expect("a landmark");
    assert_eq!(n["phrase"], "the Shell");
    assert_eq!(n["spoken_name"], json!([4, 9]));
    assert_eq!(n["relation"], "after");
    assert_eq!(n["side"], Value::Null);
    assert_eq!(n["daylight"], true);
    assert_eq!((n["id"].as_str(), n["maneuver_index"].as_u64(), n["priority"].as_u64()), (Some("lm:1"), Some(1), Some(1)));
    assert_eq!(n["place"]["id"], "place:shell");
    assert_eq!(n["place"]["brand"], "Shell");
    assert_eq!(n["place"]["kind_id"], "fuel");
    // the window ends at the junction (300 m) and covers the prompts before it
    assert_eq!(n["to_m"].as_f64(), Some(300.0));
    assert_eq!(n["from_m"].as_f64(), Some(0.0));
}

#[test]
fn at_the_corner() {
    let notes = run("right", NOON, vec![chain("shell", "Shell", "fuel", 15.0, 10.0)], &[]);
    assert_eq!(turn_note(&notes).unwrap()["relation"], "at");
}

#[test]
fn before_needs_the_top_score() {
    // straight on past the junction, on the road being left: a church (3) qualifies, a park (2) does not
    let church = run("right", NOON, vec![place("c", "church", "place_of_worship", -8.0, 40.0)], &[]);
    let n = turn_note(&church).unwrap();
    assert_eq!((n["relation"].as_str(), n["phrase"].as_str(), n["side"].as_str()), (Some("before"), Some("the church"), Some("left")));
    assert_eq!(n["spoken_name"], Value::Null);
    assert!(turn_note(&run("right", NOON, vec![place("p", "Elm Park", "park", -8.0, 40.0)], &[])).is_none());
}

#[test]
fn places_on_the_new_road_are_not_used() {
    // 50 m out along it and 30 m off it: beyond the corner, on the new road
    assert!(turn_note(&run("right", NOON, vec![chain("s", "Shell", "fuel", 40.0, 30.0)], &[])).is_none());
    // 90 m out along it, 5 m off: too far from the junction for a corner
    assert!(turn_note(&run("right", NOON, vec![chain("s", "Shell", "fuel", 90.0, 5.0)], &[])).is_none());
}

#[test]
fn at_is_within_25_m_of_the_road_turned_onto_near_the_junction() {
    // 41 m from the junction point, 10 m off the outgoing road: at (design 3.4)
    let n = run("right", NOON, vec![chain("s", "Shell", "fuel", 40.0, 10.0)], &[]);
    assert_eq!(turn_note(&n).unwrap()["relation"], "at");
    // 70 m along the outgoing road is outside the 60 m that counts as near the junction (and past the 60 m radius for a 2)
    assert!(turn_note(&run("right", NOON, vec![place("p", "Elm Park", "park", 70.0, 10.0)], &[])).is_none());
    // a left turn mirrors it
    let n = run("left", NOON, vec![chain("s", "Shell", "fuel", -40.0, -10.0)], &[]);
    assert_eq!(turn_note(&n).unwrap()["relation"], "at");
}

#[test]
fn radius_is_60_m_and_90_m_for_a_big_kind() {
    // a place 70 m out, on the road: a school (2) is too far, a church (day 3, big) is not
    assert!(turn_note(&run("right", NOON, vec![place("s", "Lincoln", "school", 5.0, -70.0)], &[])).is_none());
    assert!(turn_note(&run("right", NOON, vec![place("c", "St Mary", "place_of_worship", 5.0, -70.0)], &[])).is_some());
    // beyond 90 m neither
    assert!(turn_note(&run("right", NOON, vec![place("c", "St Mary", "place_of_worship", 5.0, -95.0)], &[])).is_none());
    // just inside 60
    assert!(turn_note(&run("right", NOON, vec![place("s", "Lincoln", "school", 5.0, -55.0)], &[])).is_some());
}

#[test]
fn must_face_one_of_the_roads() {
    // 54 m from J but 45 m from every road line
    assert!(turn_note(&run("right", NOON, vec![chain("s", "Shell", "fuel", -45.0, -30.0)], &[])).is_none());
    // 30 m from the approach road, inside 35
    assert!(turn_note(&run("right", NOON, vec![chain("s", "Shell", "fuel", -30.0, -30.0)], &[])).is_some());
}

#[test]
fn side_is_said_only_across_the_road_from_the_turn() {
    let far = run("right", NOON, vec![place("c", "St Mary", "place_of_worship", -12.0, -40.0)], &[]);
    let n = turn_note(&far).unwrap();
    assert_eq!((n["side"].as_str(), n["relation"].as_str()), (Some("left"), Some("after")));
    let near = run("right", NOON, vec![place("c", "St Mary", "place_of_worship", 12.0, -40.0)], &[]);
    assert_eq!(turn_note(&near).unwrap()["side"], Value::Null);
    // a left turn mirrors it
    let left = run("left", NOON, vec![place("c", "St Mary", "place_of_worship", 12.0, -40.0)], &[]);
    assert_eq!(turn_note(&left).unwrap()["side"], "right");
    let left_near = run("sharp_left", NOON, vec![place("c", "St Mary", "place_of_worship", -12.0, -40.0)], &[]);
    assert_eq!(turn_note(&left_near).unwrap()["side"], Value::Null);
}

#[test]
fn only_turns_get_a_landmark() {
    for ty in ["stay_left", "ramp_right", "exit_right", "roundabout_enter", "uturn_left", "merge", "continue"] {
        assert!(turn_note(&run(ty, NOON, vec![chain("s", "Shell", "fuel", 12.0, -40.0)], &[])).is_none(), "{ty}");
    }
    for ty in ["left", "right", "sharp_left", "sharp_right", "slight_left", "slight_right"] {
        // a Shell beside the road before the turn, on either side of it
        let x = if ty.ends_with("left") { -12.0 } else { 12.0 };
        assert!(turn_note(&run(ty, NOON, vec![chain("s", "Shell", "fuel", x, -40.0)], &[])).is_some(), "{ty}");
    }
    assert!(turn_note(&run("slight_right", NOON, vec![chain("s", "Shell", "fuel", 12.0, -40.0)], &[])).is_some());
    assert!(turn_note(&run("sharp_right", NOON, vec![chain("s", "Shell", "fuel", 12.0, -40.0)], &[])).is_some());
}

#[test]
fn off_road_routes_and_legs_get_none() {
    let r = route("right", [30.0, 30.0]);
    let ps = vec![chain("s", "Shell", "fuel", 12.0, -40.0)];
    assert!(run_route(r.clone(), NOON, ps.clone(), &[], "offroad_foot").is_empty());
    let mut off = r;
    off["maneuvers"][1]["kind"] = json!("offroad");
    assert!(turn_note(&run_route(off, NOON, ps, &[], "drive")).is_none());
}

#[test]
fn night_scores_apply_after_sunset() {
    let park = vec![place("p", "Elm Park", "park", 12.0, -40.0)];
    assert!(turn_note(&run("right", NOON, park.clone(), &[])).is_some());
    let n = run("right", NIGHT, park, &[]);
    assert!(turn_note(&n).is_none(), "a park scores 0 at night");
    let gas = run("right", NIGHT, vec![chain("s", "Shell", "fuel", 12.0, -40.0)], &[]);
    assert_eq!(turn_note(&gas).unwrap()["daylight"], false);
}

#[test]
fn dusk_is_decided_at_the_time_of_the_turn() {
    // leaving at 4:40 pm it is still day, but the turn is 40 minutes later: after sunset
    let park = vec![place("p", "Elm Park", "park", 12.0, -40.0)];
    let at_start = run_route(route("right", [60.0, 60.0]), DUSK, park.clone(), &[], "drive");
    assert_eq!(turn_note(&at_start).unwrap()["daylight"], true);
    let later = run_route(route("right", [2400.0, 60.0]), DUSK, park, &[], "drive");
    assert!(turn_note(&later).is_none(), "the park is dark by the time the turn comes");
}

#[test]
fn closed_after_dark_costs_one_point_only_when_known() {
    // A toy store scores 1 at night. Only a known closing drops it below the minimum.
    let mut open = place("toy", "Toy Box", "toy_store", 12.0, -40.0);
    assert!(turn_note(&run("right", NIGHT, vec![open.clone()], &[])).is_some(), "unknown hours change nothing");
    open.hours = Some("open".into());
    assert!(turn_note(&run("right", NIGHT, vec![open.clone()], &[])).is_some());
    open.hours = Some("closed".into());
    assert!(turn_note(&run("right", NIGHT, vec![open.clone()], &[])).is_none());
    assert!(turn_note(&run("right", NOON, vec![open], &[])).is_some(), "closing has no effect in daylight");
    // a gas station (3) closed at night is still 2
    let mut gas = chain("s", "Shell", "fuel", 12.0, -40.0);
    gas.hours = Some("closed".into());
    assert!(turn_note(&run("right", NIGHT, vec![gas], &[])).is_some());
}

#[test]
fn confidence_must_be_at_least_point_eight() {
    for (c, want) in [(Some(0.79), false), (Some(0.8), true), (Some(0.95), true), (None, true)] {
        let mut p = chain("s", "Shell", "fuel", 12.0, -40.0);
        p.confidence = c;
        assert_eq!(turn_note(&run("right", NOON, vec![p], &[])).is_some(), want, "{c:?}");
    }
}

#[test]
fn hidden_places_are_never_chosen() {
    let ps = vec![chain("shell", "Shell", "fuel", 12.0, -40.0), place("c", "St Mary", "place_of_worship", 12.0, -50.0)];
    // the Shell is nearer, same score: it wins until it is hidden
    assert_eq!(turn_note(&run("right", NOON, ps.clone(), &[])).unwrap()["place"]["id"], "place:shell");
    assert_eq!(turn_note(&run("right", NOON, ps.clone(), &["place:shell"])).unwrap()["place"]["id"], "place:c");
    assert_eq!(turn_note(&run("right", NOON, ps.clone(), &["shell"])).unwrap()["place"]["id"], "place:c");
    assert!(turn_note(&run("right", NOON, ps, &["place:shell", "place:c"])).is_none());
}

#[test]
fn what_is_said() {
    // a chain by its name, up to 3 words; longer falls back to the kind word
    let n = run("right", NOON, vec![chain("a", "The Home Depot", "fuel", 12.0, -40.0)], &[]);
    assert_eq!(turn_note(&n).unwrap()["phrase"], "the Home Depot");
    let n = run("right", NOON, vec![chain("a", "Shell Food Mart Express", "fuel", 12.0, -40.0)], &[]);
    assert_eq!(turn_note(&n).unwrap()["phrase"], "the gas station");
    // a one-off business is never named
    let n = run("right", NOON, vec![place("a", "Joe's Gas and Go", "fuel", 12.0, -40.0)], &[]);
    assert_eq!(turn_note(&n).unwrap()["phrase"], "the gas station");
    assert_eq!(turn_note(&n).unwrap()["place"]["brand"], Value::Null);
    // a kind known by its own name: the name up to 4 words, else the kind word
    let n = run("right", NOON, vec![place("a", "Albertsons Stadium", "stadium_arena", 12.0, -40.0)], &[]);
    assert_eq!(turn_note(&n).unwrap()["phrase"], "the Albertsons Stadium");
    let n = run("right", NOON, vec![place("a", "Boise State University Albertsons Stadium", "stadium_arena", 12.0, -40.0)], &[]);
    assert_eq!(turn_note(&n).unwrap()["phrase"], "the stadium");
    // a kind with no word and no name rule says nothing
    assert!(turn_note(&run("right", NOON, vec![place("a", "Somebody", "atm", 12.0, -40.0)], &[])).is_none());
}

#[test]
fn ties_follow_the_report() {
    // higher score first, even when the lower is nearer
    let n = run("right", NOON, vec![place("p", "Elm Park", "park", 12.0, -30.0), place("c", "St Mary", "place_of_worship", 12.0, -60.0)], &[]);
    assert_eq!(turn_note(&n).unwrap()["place"]["id"], "place:c");
    // same score: turn side before far side, though the far one is nearer
    let n = run("right", NOON, vec![place("far", "Elm Park", "park", -12.0, -30.0), place("near", "Lincoln", "school", 12.0, -50.0)], &[]);
    assert_eq!(turn_note(&n).unwrap()["place"]["id"], "place:near");
    // same score and side: at before after
    let n = run("right", NOON, vec![place("after", "Lincoln", "school", 12.0, -30.0), place("at", "Elm Park", "park", 20.0, 12.0)], &[]);
    assert_eq!(turn_note(&n).unwrap()["place"]["id"], "place:at");
    // after before before (the church is straight ahead, the school is beside the road you drive)
    let n = run("right", NOON, vec![place("before", "St Mary", "place_of_worship", 10.0, 35.0), place("after", "Lincoln", "school", 12.0, -45.0)], &[]);
    assert_eq!(turn_note(&n).unwrap()["place"]["id"], "place:before", "score 3 beats 2 first");
    let n = run("right", NOON, vec![place("before", "Elm Park", "park", 10.0, 35.0), place("after", "Lincoln", "school", 12.0, -45.0)], &[]);
    assert_eq!(turn_note(&n).unwrap()["place"]["id"], "place:after", "a 2 is not used as before at all");
    // then nearer
    let n = run("right", NOON, vec![place("far", "Lincoln", "school", 12.0, -50.0), place("near", "Elm Park", "park", 12.0, -35.0)], &[]);
    assert_eq!(turn_note(&n).unwrap()["place"]["id"], "place:near");
    // then a chain before a one-off
    let n = run("right", NOON, vec![place("one", "Joe's", "fuel", 12.0, -40.0), chain("chain", "Chevron", "fuel", 12.0, -40.0)], &[]);
    assert_eq!(turn_note(&n).unwrap()["place"]["id"], "place:chain");
}

#[test]
fn clash_when_the_same_words_could_mean_two_places() {
    // two Shells, both on the turn side, within 100 m: neither
    let two = vec![chain("a", "Shell", "fuel", 12.0, -30.0), chain("b", "Shell", "fuel", 12.0, -60.0)];
    assert!(turn_note(&run("right", NOON, two, &[])).is_none());
    // two one-off gas stations, both spoken "the gas station": neither
    let two = vec![place("a", "Joe's", "fuel", 12.0, -30.0), place("b", "Mo's", "fuel", 12.0, -50.0)];
    assert!(turn_note(&run("right", NOON, two, &[])).is_none());
    // a Shell on each side: the one across the road is told apart by its side word, the one on the turn side is not
    let facing = vec![chain("a", "Shell", "fuel", 12.0, -30.0), chain("b", "Shell", "fuel", -12.0, -30.0)];
    let n = run("right", NOON, facing, &[]);
    let n = turn_note(&n).unwrap();
    assert_eq!((n["place"]["id"].as_str(), n["side"].as_str()), (Some("place:b"), Some("left")));
    // a second one more than 100 m away does not matter
    let apart = vec![chain("a", "Shell", "fuel", 12.0, -30.0), chain("b", "Shell", "fuel", 12.0, 90.0)];
    assert_eq!(turn_note(&run("right", NOON, apart, &[])).unwrap()["place"]["id"], "place:a");
    // a different brand does not clash
    let mixed = vec![chain("a", "Shell", "fuel", 12.0, -30.0), chain("b", "Chevron", "fuel", 12.0, -60.0)];
    assert!(turn_note(&run("right", NOON, mixed, &[])).is_some());
}

#[test]
fn an_arrival_landmark_is_the_place_just_before_the_end() {
    // the route ends 300 m east of J, heading east: D is at (300, 0)
    let ps = vec![
        chain("shell", "Shell", "fuel", 270.0, 12.0),
        chain("past", "Chevron", "fuel", 330.0, 12.0),
        chain("dest", "Walgreens", "pharmacy", 300.0, 8.0),
    ];
    let notes = run("right", NOON, ps, &[]);
    let a = notes.iter().find(|n| n["kind"] == "arrival_landmark").expect("an arrival landmark");
    assert_eq!(a["phrase"], "the Shell");
    assert_eq!(a["relation"], "past");
    assert_eq!(a["side"], Value::Null);
    assert_eq!(a["id"], "lm:2");
    assert_eq!(a["maneuver_index"], 2);
    assert_eq!(notes.iter().filter(|n| n["kind"] == "arrival_landmark").count(), 1);
    let notes = run("right", NOON, vec![place("toy", "Toy Box", "toy_store", 270.0, 12.0)], &[]);
    assert!(notes.iter().any(|n| n["kind"] == "arrival_landmark" && n["phrase"] == "the toy store"));
    // the destination itself is never its own landmark, and a hidden Shell leaves nothing (the Chevron is past the end)
    let ps = vec![chain("shell", "Shell", "fuel", 270.0, 12.0), chain("dest", "Walgreens", "fuel", 285.0, 8.0)];
    let notes = run("right", NOON, ps, &["place:shell"]);
    assert!(notes.iter().all(|n| n["kind"] != "arrival_landmark"), "{notes:?}");
    // a place with the score the time of day gives it: a park is 2 by day and 0 at night
    let notes = run("right", NOON, vec![place("a", "Elm Park", "park", 270.0, 12.0)], &[]);
    assert_eq!(notes.iter().filter(|n| n["kind"] == "arrival_landmark").count(), 1, "a park scores 2 by day");
    let notes = run("right", NIGHT, vec![place("a", "Elm Park", "park", 270.0, 12.0)], &[]);
    assert!(notes.iter().all(|n| n["kind"] != "arrival_landmark"));
}

/// One junction of the Boise sample (routes.json, route 4: South Broadway Avenue, a right turn at 43.61 -116.20): the
/// candidates within 120 m with the kind, brand and name they have in the places data. The sample gives each place's
/// distance and its distance along the road, and its side; the places here are put where those say. Of the places, only one
/// can be said: the University of Idaho Boise (college 2, a kind known by its own name, 4 words) 17 m off the road you are
/// driving, on the turn side, 55 m before the junction. Chick-fil-A is 17 m past it and 31 m off (a 2, which "before" does not
/// use); Deli George is 36 m off the road (a one-off restaurant); Carl's Jr is 61 m out.
#[test]
fn boise_sample_junction() {
    // (id, name, kind_id, brand, along_m, dist_m, side)
    let sample: [(&str, &str, &str, bool, f64, f64, &str); 7] = [
        ("cfa", "Chick-fil-A", "fast_food", true, 17.4, 31.2, "left"),
        ("deli", "Deli George", "fast_food", false, -32.4, 48.3, "left"),
        ("uidaho", "University of Idaho Boise", "college_university", false, -55.5, 58.1, "right"),
        ("river", "The River Room", "pub", false, 60.2, 60.7, "right"),
        ("carls", "Carl's Jr.", "fast_food", true, -37.0, 61.2, "left"),
        ("chapter", "New Chapter Inc", "restaurant", false, -28.0, 62.2, "left"),
        ("water", "Water Center", "college_university", false, -61.3, 72.4, "right"),
    ];
    let places: Vec<NotePlace> = sample
        .iter()
        .map(|(id, name, kind, brand, along, dist, side)| {
            let lateral = (dist * dist - along * along).max(0.0).sqrt();
            let x = if *side == "right" { lateral } else { -lateral };
            NotePlace { brand: *brand, ..place(id, name, kind, x, *along) }
        })
        .collect();
    let notes = run("right", NOON, places, &[]);
    let n = turn_note(&notes).expect("one landmark");
    assert_eq!(n["place"]["id"], "place:uidaho");
    assert_eq!(n["phrase"], "the University of Idaho Boise");
    assert_eq!((n["relation"].as_str(), n["side"].as_str()), (Some("after"), None));
}

#[test]
fn a_one_off_restaurant_is_never_named() {
    let n = run("right", NOON, vec![place("d", "Joe's Diner", "restaurant", 12.0, -40.0)], &[]);
    assert_eq!(turn_note(&n).unwrap()["phrase"], "the restaurant");
    assert!(!kinds()["restaurant"].own_name);
    // a kind known by its own name still is (a stadium)
    assert!(kinds()["stadium_arena"].own_name);
}

// ---- the per-place file and the no_landmark reasons --------------------------------------------------------------------

use cache_navigate::voice::PlaceOverride;

/// Places plus the per-place file's rows (by place id).
struct FakeOv(Vec<NotePlace>, Vec<(&'static str, PlaceOverride)>);

impl NotePlaces for FakeOv {
    fn kind(&self, id: &str) -> Option<&voice::Kind> {
        kinds().get(id)
    }
    fn near(&self, lat: f64, lon: f64, radius_m: f64) -> Vec<NotePlace> {
        Fake(self.0.clone()).near(lat, lon, radius_m)
    }
    fn open_at(&self, hours: &str, lat: f64, lon: f64, t: i64) -> Option<bool> {
        Fake::default().open_at(hours, lat, lon, t)
    }
    fn landmark(&self, id: &str) -> Option<PlaceOverride> {
        self.1.iter().find(|(i, _)| *i == id).map(|(_, o)| o.clone())
    }
}

fn ov(day: Option<i32>, night: Option<i32>, phrase: &str, brand: &str) -> PlaceOverride {
    PlaceOverride { day, night, phrase: phrase.into(), brand: brand.into() }
}

fn full(places: Vec<NotePlace>, rows: Vec<(&'static str, PlaceOverride)>, hidden: &[&str]) -> Value {
    let req = json!({"route": route("right", [30.0, 30.0]), "options": {"depart_epoch_s": NOON, "travel": "drive", "hidden_place_ids": hidden}});
    voice::voice_notes(&req, &FakeOv(places, rows)).expect("notes")
}

fn note_of(out: &Value) -> Option<&Value> {
    out["notes"].as_array().unwrap().iter().find(|n| n["kind"] == "turn_landmark")
}

fn reason_of(out: &Value) -> (&str, Option<&Value>) {
    let e = &out["no_landmark"].as_array().unwrap()[0];
    assert_eq!(e["maneuver_index"], 1);
    (e["reason"].as_str().unwrap(), e.get("nearest"))
}

#[test]
fn an_override_raises_a_place() {
    // The artwork qualifies by name at 1. Raising it to 3 makes it win over a park at 2.
    let art = || vec![place("art", "Big Horse", "artwork", 12.0, -40.0)];
    let candidates = || {
        let mut places = art();
        places.push(place("park", "Elm Park", "park", 12.0, -45.0));
        places
    };
    assert_eq!(note_of(&full(art(), vec![], &[])).unwrap()["place"]["id"], "place:art");
    assert_eq!(note_of(&full(candidates(), vec![], &[])).unwrap()["place"]["id"], "place:park");
    let out = full(candidates(), vec![("place:art", ov(Some(3), Some(2), "the statue", ""))], &[]);
    let n = note_of(&out).expect("raised");
    assert_eq!((n["phrase"].as_str(), n["place"]["id"].as_str()), (Some("the statue"), Some("place:art")));
    assert_eq!(n["spoken_name"], Value::Null);
}

#[test]
fn named_landmark_spans_use_utf16_offsets() {
    let name = "É🚗 Station";
    let named = run("right", NOON, vec![chain("s", name, "fuel", 12.0, -40.0)], &[]);
    let note = turn_note(&named).unwrap();
    assert_eq!(note["phrase"], format!("the {name}"));
    assert_eq!(note["spoken_name"], json!([4, 4 + name.encode_utf16().count()]));

    let place = || vec![place("s", "Local shop", "fuel", 12.0, -40.0)];
    let authored = full(place(), vec![("place:s", ov(Some(3), None, "the 🚗 Boise shop", "Boise"))], &[]);
    assert_eq!(note_of(&authored).unwrap()["spoken_name"], json!([7, 12]));
    let repeated = full(place(), vec![("place:s", ov(Some(3), None, "Boise near Boise", "Boise"))], &[]);
    assert_eq!(note_of(&repeated).unwrap()["spoken_name"], Value::Null);
}

#[test]
fn an_override_lowers_a_place() {
    let shell = || vec![chain("shell", "Shell", "fuel", 12.0, -40.0), place("c", "St Mary", "place_of_worship", 12.0, -60.0)];
    assert_eq!(note_of(&full(shell(), vec![], &[])).unwrap()["place"]["id"], "place:shell");
    // the file lowers the Shell to 1: the church (3) is chosen instead
    let out = full(shell(), vec![("place:shell", ov(Some(1), Some(1), "the Shell", ""))], &[]);
    assert_eq!(note_of(&out).unwrap()["place"]["id"], "place:c");
    // A lone place still qualifies at 1.
    let out = full(vec![chain("shell", "Shell", "fuel", 12.0, -40.0)], vec![("place:shell", ov(Some(1), Some(1), "the Shell", ""))], &[]);
    assert_eq!(note_of(&out).unwrap()["place"]["id"], "place:shell");
}

#[test]
fn an_override_silences_a_place() {
    let out = full(vec![chain("shell", "Shell", "fuel", 12.0, -40.0)], vec![("place:shell", ov(Some(3), Some(3), "", ""))], &[]);
    assert!(note_of(&out).is_none());
    let (why, nearest) = reason_of(&out);
    assert_eq!(why, "silenced by the per-place file");
    assert_eq!(nearest.unwrap()["id"], "place:shell");
}

#[test]
fn an_override_fills_a_brand() {
    // no phrase and a brand: "the <brand>"; the place now counts as a chain
    let out = full(vec![place("p", "Joe Pizza Co", "restaurant", 12.0, -40.0)], vec![("place:p", ov(Some(2), Some(2), "", "Pizza Hut"))], &[]);
    let n = note_of(&out).unwrap();
    assert_eq!((n["phrase"].as_str(), n["place"]["brand"].as_str()), (Some("the Pizza Hut"), Some("Pizza Hut")));
    // a phrase in the row is kept; the brand is still filled in
    let out = full(vec![place("p", "Joe Pizza Co", "restaurant", 12.0, -40.0)], vec![("place:p", ov(Some(2), Some(2), "the pizza place", "Pizza Hut"))], &[]);
    let n = note_of(&out).unwrap();
    assert_eq!((n["phrase"].as_str(), n["place"]["brand"].as_str()), (Some("the pizza place"), Some("Pizza Hut")));
    // a place that has a brand already keeps it
    let out = full(vec![chain("s", "Shell", "fuel", 12.0, -40.0)], vec![("place:s", ov(Some(3), Some(3), "the Shell", "Other"))], &[]);
    assert_eq!(note_of(&out).unwrap()["place"]["brand"], "Shell");
}

#[test]
fn an_override_fixes_a_mislabelled_kind() {
    // labelled police (a station, 2) but really a city office: the row's words and scores are used
    let p = || vec![place("clerk", "Hansen City Clerk", "police", 12.0, -40.0)];
    assert_eq!(note_of(&full(p(), vec![], &[])).unwrap()["phrase"], "the police station");
    let out = full(p(), vec![("place:clerk", ov(Some(2), Some(2), "the government office", ""))], &[]);
    assert_eq!(note_of(&out).unwrap()["phrase"], "the government office");
    // a kind the table does not know is no obstacle when the row gives the scores
    let mut odd = place("odd", "Thing", "no_such_kind", 12.0, -40.0);
    assert!(note_of(&full(vec![odd.clone()], vec![], &[])).is_none());
    assert_eq!(reason_of(&full(vec![odd.clone()], vec![], &[])).0, "no kind");
    odd.kind_id = None;
    let out = full(vec![odd], vec![("place:odd", ov(Some(2), Some(2), "the shed", ""))], &[]);
    assert_eq!(note_of(&out).unwrap()["phrase"], "the shed");
}

#[test]
fn a_big_row_is_seen_from_90_m_and_night_uses_the_night_score() {
    let far = || vec![place("a", "Hall", "artwork", 12.0, -80.0)];
    assert!(note_of(&full(far(), vec![("place:a", ov(Some(2), Some(2), "the hall", ""))], &[])).is_none());
    assert!(note_of(&full(far(), vec![("place:a", ov(Some(3), Some(2), "the hall", ""))], &[])).is_some());
    let req = json!({"route": route("right", [30.0, 30.0]), "options": {"depart_epoch_s": NIGHT, "travel": "drive", "hidden_place_ids": []}});
    let rows = vec![("place:a", ov(Some(3), Some(0), "the hall", ""))];
    let out = voice::voice_notes(&req, &FakeOv(vec![place("a", "Hall", "artwork", 12.0, -40.0)], rows)).unwrap();
    assert!(note_of(&out).is_none());
}

#[test]
fn a_missing_file_changes_nothing() {
    let ps = vec![chain("shell", "Shell", "fuel", 12.0, -40.0), place("c", "St Mary", "place_of_worship", 12.0, -60.0), place("art", "Horse", "artwork", -12.0, -30.0)];
    let plain = run("right", NOON, ps.clone(), &[]);
    let out = full(ps, vec![], &[]);
    assert_eq!(out["notes"].as_array().unwrap(), &plain);
}

#[test]
fn every_turn_without_a_landmark_gets_one_reason() {
    // a landmark: the list is there and empty
    let out = full(vec![chain("shell", "Shell", "fuel", 12.0, -40.0)], vec![], &[]);
    assert_eq!(out["no_landmark"].as_array().unwrap().len(), 0);
    // nothing near
    let out = full(vec![], vec![], &[]);
    assert_eq!(reason_of(&out), ("no candidate within 60 m", None));
    // A speakable artwork with a per-place score of 0 is rejected and named in the diagnostic.
    let out = full(vec![place("art", "Horse", "artwork", 12.0, -40.0)], vec![("place:art", ov(Some(0), Some(0), "the statue", ""))], &[]);
    let (why, near) = reason_of(&out);
    assert_eq!(why, "below score 1");
    let near = near.unwrap();
    assert_eq!((near["id"].as_str(), near["kind_id"].as_str()), (Some("place:art"), Some("artwork")));
    // too little confidence
    let mut p = chain("s", "Shell", "fuel", 12.0, -40.0);
    p.confidence = Some(0.5);
    assert_eq!(reason_of(&full(vec![p], vec![], &[])).0, "confidence below 0.8");
    // clash
    let two = vec![chain("a", "Shell", "fuel", 12.0, -30.0), chain("b", "Shell", "fuel", 12.0, -60.0)];
    assert_eq!(reason_of(&full(two, vec![], &[])).0, "clash");
    // hidden
    assert_eq!(reason_of(&full(vec![chain("s", "Shell", "fuel", 12.0, -40.0)], vec![], &["place:s"])).0, "hidden");
    // seen from too far for its score (a park is 2: 60 m)
    assert_eq!(reason_of(&full(vec![place("p", "Elm Park", "park", 12.0, -80.0)], vec![], &[])).0, "outside radius");
    // not on either road
    assert_eq!(reason_of(&full(vec![place("p", "Elm Park", "park", -45.0, -35.0)], vec![], &[])).0, "off the road");
    // on the road turned onto
    assert_eq!(reason_of(&full(vec![place("p", "Elm Park", "park", 40.0, 30.0)], vec![], &[])).0, "on the road turned onto");
    // a kind without a word and no brand
    assert_eq!(reason_of(&full(vec![place("r", "Church of X", "religious_organization", 12.0, -40.0)], vec![], &[])).0, "nothing to say");
}

#[test]
fn only_turns_are_listed_and_the_list_is_in_every_answer() {
    let out = voice::voice_notes(&json!({"route": route("right", [30.0, 30.0]), "options": {"depart_epoch_s": NOON, "travel": "offroad_foot"}}), &Fake::default()).unwrap();
    assert_eq!(out["no_landmark"], json!([]));
    // the start and the arrival are not turns
    let out = full(vec![], vec![], &[]);
    assert_eq!(out["no_landmark"].as_array().unwrap().len(), 1);
}
