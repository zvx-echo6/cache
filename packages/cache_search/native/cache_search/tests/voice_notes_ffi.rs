//! `cs_map_voice_notes` through the handle: the places of the `places` section, a route object, the notes (the selection rules
//! themselves are tested in cache_navigate/tests/voice_notes.rs).

use cache_places::fixture::write_fixture_pack;
use cache_search::ffi::*;
use cache_search::handle::Handle;
use serde_json::{json, Value};
use std::ffi::{c_char, CStr, CString};
use std::path::PathBuf;

struct Tmp(PathBuf);
impl Drop for Tmp {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn cstr(s: &str) -> CString {
    CString::new(s).unwrap()
}

fn take(p: *mut c_char) -> Option<String> {
    if p.is_null() {
        return None;
    }
    let s = unsafe { CStr::from_ptr(p) }.to_str().unwrap().to_string();
    unsafe { cs_free_string(p) };
    Some(s)
}

fn last_error(h: *mut Handle) -> Value {
    serde_json::from_str(&take(unsafe { cs_last_error(h) }).unwrap()).unwrap()
}

/// Google's polyline algorithm at 1e-6 degrees.
fn polyline6(pts: &[(f64, f64)]) -> String {
    let mut out = String::new();
    let (mut la, mut lo) = (0i64, 0i64);
    for (lat, lon) in pts {
        let (a, b) = ((lat * 1e6).round() as i64, (lon * 1e6).round() as i64);
        for d in [a - la, b - lo] {
            let mut v = if d < 0 { !(d << 1) } else { d << 1 };
            while v >= 0x20 {
                out.push((((0x20 | (v & 0x1f)) + 63) as u8) as char);
                v >>= 5;
            }
            out.push(((v + 63) as u8) as char);
        }
        (la, lo) = (a, b);
    }
    out
}

/// North along the Chevron's longitude (-113.7900, Burley) to its latitude (42.5400) and then east: a right turn at the Chevron.
fn route() -> Value {
    let (lat0, lon0) = (42.5400, -113.7900);
    let mut pts: Vec<(f64, f64)> = (0..=30).map(|i| (lat0 - 300.0 / 111_195.0 + i as f64 * 10.0 / 111_195.0, lon0)).collect();
    pts.extend((1..=30).map(|i| (lat0, lon0 + i as f64 * 10.0 / (111_195.0 * lat0.to_radians().cos()))));
    json!({
        "route_id": "t", "to": {"id": "place:none"},
        "geometry": polyline6(&pts),
        "maneuvers": [
            {"index": 0, "type": "start", "kind": "road", "begin_index": 0, "duration_s": 30.0},
            {"index": 1, "type": "right", "kind": "road", "begin_index": 30, "duration_s": 30.0},
            {"index": 2, "type": "destination", "kind": "road", "begin_index": 60, "duration_s": 0.0}
        ]
    })
}

fn call(h: *mut Handle, req: &Value) -> Option<Value> {
    take(unsafe { cs_map_voice_notes(h, cstr(&req.to_string()).as_ptr()) }).map(|s| serde_json::from_str(&s).unwrap())
}

#[test]
fn notes_come_from_the_places_of_the_core() {
    let dir = Tmp(std::env::temp_dir().join(format!("cs-voice-{}", std::process::id())));
    std::fs::create_dir_all(&dir.0).unwrap();
    let pack = dir.0.join("places.sqlite");
    write_fixture_pack(&pack);
    let table = dir.0.join(cache_places::voice::LANDMARK_KINDS_FILE);
    std::fs::write(&table, "kind_id\ttitle\tcount\tday\tnight\tspoken\tby_brand\town_name\tcheck_place\nfuel\tFuel\t1\t3\t3\tgas station\ttrue\tfalse\tfalse\n").unwrap();
    let cfg = json!({"sources": [], "places": {"packs": [pack]}});
    let h = unsafe { cs_open(cstr(&cfg.to_string()).as_ptr()) };
    assert!(!h.is_null());
    // noon in Boise (the Chevron is a fuel place: score 3, no brand in the fixture, so it is spoken by its kind)
    let req = json!({"route": route(), "options": {"depart_epoch_s": 1_797_274_800, "travel": "drive", "hidden_place_ids": []}});
    let out = call(h, &req).unwrap_or_else(|| panic!("{}", last_error(h)));
    assert_eq!(out["version"], 1);
    let notes = out["notes"].as_array().unwrap();
    assert_eq!(notes.len(), 1, "{out}");
    let n = &notes[0];
    assert_eq!((n["kind"].as_str(), n["phrase"].as_str(), n["relation"].as_str(), n["maneuver_index"].as_u64()), (Some("turn_landmark"), Some("the gas station"), Some("at"), Some(1)));
    assert_eq!(n["place"]["name"], "Chevron");
    assert_eq!(n["daylight"], true);
    // hidden by the id it came with: no landmark
    let id = n["place"]["id"].as_str().unwrap().to_string();
    let hidden = json!({"route": route(), "options": {"depart_epoch_s": 1_797_274_800, "hidden_place_ids": [id]}});
    assert!(call(h, &hidden).unwrap()["notes"].as_array().unwrap().is_empty());
    let updated = std::fs::read_to_string(&table).unwrap().replace("gas station", "fuel stop");
    std::fs::write(&table, updated).unwrap();
    assert_eq!(call(h, &req).unwrap()["notes"][0]["phrase"], "the fuel stop", "the next route reads the updated package");
    std::fs::remove_file(&table).unwrap();
    assert!(call(h, &req).unwrap()["notes"].as_array().unwrap().is_empty(), "no bundled scoring data");
    // a request without the route is bad_json
    assert!(call(h, &json!({"options": {"depart_epoch_s": 1}})).is_none());
    assert_eq!(last_error(h)["code"], "bad_json");
    unsafe { cs_close(h) };
}

#[test]
fn needs_the_places_section() {
    let h = unsafe { cs_open(cstr(&json!({"sources": []}).to_string()).as_ptr()) };
    assert!(!h.is_null());
    assert!(call(h, &json!({"route": route(), "options": {"depart_epoch_s": 1}})).is_none());
    assert_eq!(last_error(h)["code"], "not_configured");
    unsafe { cs_close(h) };
}
