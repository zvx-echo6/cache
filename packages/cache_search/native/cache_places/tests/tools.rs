//! nearby, locate and the geocoder on the fixture pack.

use cache_places::fixture::{write_fixture_pack, FIXTURE_NOW};
use cache_places::{tools, Geocoder, PackGeocoder, PackSet, PlacesCfg};
use cache_tool::{Location, NoSavedPlaces, SavedPlace, SavedPlaces, Tool, ToolCtx, ToolOutput};
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;

struct Dir(PathBuf);
impl Dir {
    fn new(name: &str) -> Dir {
        let p = std::env::temp_dir().join(format!("cp-test-{}-{}", std::process::id(), name));
        let _ = std::fs::remove_dir_all(&p);
        std::fs::create_dir_all(&p).unwrap();
        Dir(p)
    }
}
impl Drop for Dir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn setup(name: &str) -> (Dir, Vec<Box<dyn Tool>>, String) {
    let d = Dir::new(name);
    let pack = d.0.join("places.sqlite");
    write_fixture_pack(&pack);
    let path = pack.to_string_lossy().into_owned();
    (d, tools(&PlacesCfg { packs: vec![path.clone()], merged_dir: None, elevation_pmtiles: None }), path)
}

fn tool<'a>(ts: &'a [Box<dyn Tool>], n: &str) -> &'a dyn Tool {
    ts.iter().find(|t| t.name() == n).unwrap().as_ref()
}

fn loc(lat: f64, lon: f64) -> Location {
    Location { lat, lon, accuracy_m: Some(12.0), fixed_at: "2026-10-25T14:20:05-06:00".into() }
}

fn run(t: &dyn Tool, location: Option<&Location>, args: Value) -> Value {
    let ctx = ToolCtx { location, places: &NoSavedPlaces, now: FIXTURE_NOW, geocoder: None, live_fetcher: None };
    match t.run(&ctx, &args) {
        Ok(ToolOutput::Json(v)) => v,
        Ok(ToolOutput::Text(_) | ToolOutput::Pieces(_)) => panic!("text"),
        Err(e) => e.to_json(),
    }
}

fn s(v: &Value) -> String {
    serde_json::to_string(v).unwrap()
}

#[test]
fn nearby_pharmacy_around_burley() {
    let (_d, ts, _) = setup("n1");
    let v = run(tool(&ts, "nearby"), None, json!({"category": "pharmacy", "near": "Burley, Idaho"}));
    assert_eq!(v["category"], "pharmacy");
    assert_eq!(v["center"], "Burley, ID");
    assert_eq!(v["ranked_by"], "distance");
    let p = &v["places"][0];
    assert_eq!(p["name"], "Walgreens");
    assert_eq!(p["street"], "1414 Overland Ave");
    assert_eq!(p["phone"], "+1 208 678 3050");
    assert_eq!(p["hours"], "Mo-Su 08:00-22:00");
    assert_eq!(p["address"], "place:osm:n1");
    assert_eq!(v["places"][1]["name"], "Smith's Pharmacy");
    assert!(v["places"][1].get("phone").is_none() && v["places"][1].get("street").is_none());
    assert_eq!(v["places"].as_array().unwrap().len(), 3);
    assert_eq!(v["map_region"], "Idaho");
    assert_eq!(v["map_region_age"], "12 days old");
    // Field order is TOOLS.md's.
    let keys: Vec<&String> = v.as_object().unwrap().keys().collect();
    assert_eq!(keys, ["category", "center", "ranked_by", "places", "distance_note", "hours_note", "map_region", "map_region_age"]);
    assert_eq!(v["hours_note"], "Opening hours come from the map data (12 days old) and can be wrong, especially on holidays.");
    let pk: Vec<&String> = p.as_object().unwrap().keys().collect();
    assert_eq!(pk, ["address", "name", "kind", "kind_label", "street", "locality", "state", "distance_mi", "direction", "phone", "hours", "open_status"]);
    // FIXTURE_NOW is a Sunday at 14:20
    assert_eq!(p["open_status"], "Open now (closes 22:00)");
    assert_eq!(v["places"][1]["open_status"], "Hours not known");
    assert_eq!((p["kind"].as_str(), p["kind_label"].as_str()), (Some("pharmacy"), Some("Pharmacy")));
}

#[test]
fn nearby_towns_have_population_and_no_hours() {
    let (_d, ts, _) = setup("town");
    let result = run(tool(&ts, "nearby"), Some(&loc(42.5357, -113.7928)), json!({"category": "town", "limit": 1}));
    let town = &result["places"][0];
    assert_eq!(town["name"], "Burley");
    assert_eq!(town["kind_label"], "City");
    assert_eq!(town["population"], 10345);
    assert!(town["address"].as_str().unwrap().starts_with("town:"));
    assert!(town.get("open_status").is_none());
    assert!(result["distance_note"].as_str().unwrap().starts_with("Distances are straight-line"));
    let from_town = run(tool(&ts, "nearby"), None, json!({"category": "town", "near": "Burley, Idaho"}));
    let rows = from_town["places"].as_array().unwrap();
    assert!(!rows.is_empty());
    assert!(rows.iter().all(|row| row["name"] != "Burley" && row["distance_mi"] != 0.0), "{from_town}");
}

#[test]
fn nearby_and_maps_keep_distinct_bald_mountains_and_fish_lakes() {
    let (_d, ts, path) = setup("same-name-outdoor");
    let db = rusqlite::Connection::open(&path).unwrap();
    for (category, title, count) in [("peak", "Peak", 2), ("lake", "Lake", 3), ("river_stream", "River or stream", 2)] {
        db.execute("INSERT INTO categories(id, title, description, rules, place_count) VALUES (?1, ?2, ?2, '[]', ?3)",
            rusqlite::params![category, title, count]).unwrap();
    }
    for (id, name, category, kind, lat, ele) in [
        (1001, "Bald Mountain", "peak", "peak", 43.616, 2800),
        (1002, "Bald Mountain", "peak", "peak", 43.617, 2802),
        (1003, "Fish Lake", "lake", "lake", 43.620, 1800),
        (1004, "Fish Lake", "lake", "lake", 43.640, 1801),
        (1005, "Fish Lake", "lake", "lake", 43.622, 1800),
        (1006, "Cottonwood Creek", "river_stream", "river", 43.620, 800),
        (1007, "Cottonwood Creek", "river_stream", "stream", 43.640, 800),
    ] {
        db.execute("INSERT INTO places(id, name, category, kind_id, lat, lon, source, source_id, ele_m)
            VALUES (?1, ?2, ?3, ?4, ?5, -116.202, 'osm', ?6, ?7)",
            rusqlite::params![id, name, category, kind, lat, format!("osm:n{id}"), ele]).unwrap();
        db.execute("INSERT INTO places_rt VALUES (?1, ?2, ?2, -116.202, -116.202)", rusqlite::params![id, lat]).unwrap();
        db.execute("INSERT INTO places_fts(rowid, name) VALUES (?1, ?2)", rusqlite::params![id, name]).unwrap();
    }
    drop(db);
    let fix = loc(43.615, -116.202);
    let core = cache_places::PlacesCore::new(&PlacesCfg { packs: vec![path], merged_dir: None, elevation_pmtiles: None });
    for (category, name, expected, source) in [
        ("peak", "Bald Mountain", &["place:osm:n1001", "place:osm:n1002"][..], "map data (surveyed summit elevation)"),
        ("lake", "Fish Lake", &["place:osm:n1003", "place:osm:n1004"][..], "map data (mapped elevation)"),
        ("river_stream", "Cottonwood Creek", &["place:osm:n1006"][..], "map data (mapped elevation)"),
    ] {
        let nearby = run(tool(&ts, "nearby"), Some(&fix), json!({"category": category}));
        assert_eq!(nearby["places"].as_array().unwrap().iter().filter_map(|p| p["address"].as_str()).collect::<Vec<_>>(), expected, "{nearby}");
        assert_eq!(nearby["elevation_source"], source);
        let maps = core.search(name, &cache_places::map::SearchOpts { near: Some((fix.lat, fix.lon)), ..Default::default() }, None).unwrap();
        let matches = maps["results"].as_array().unwrap().iter().filter(|p| p["name"] == name).filter_map(|p| p["id"].as_str()).collect::<Vec<_>>();
        assert_eq!(matches, expected, "{maps}");
    }
}

#[test]
fn nearby_er_from_the_phone_location() {
    let (_d, ts, _) = setup("n2");
    let l = loc(43.828, -115.834);
    let v = run(tool(&ts, "nearby"), Some(&l), json!({"category": "emergency_room", "limit": 2}));
    assert_eq!(v["center"], "current location");
    assert_eq!(v["places"][0]["name"], "St. Luke's Boise Medical Center");
    assert_eq!(v["places"][0]["direction"], "SW");
    assert_eq!(v["places"][0]["er_tier"], "confirmed");
    assert!(v["places"][0].get("note").is_none());
    assert_eq!(v["places"].as_array().unwrap().len(), 2);
}

#[test]
fn emergency_rooms_confirmed_first_and_likely_hospitals_when_clearly_closer() {
    let (_d, ts, _) = setup("n6");
    let n = tool(&ts, "nearby");
    // Burley: no emergency room on file, but a hospital 0.6 mi away and another 8 mi away, both "likely"; the confirmed
    // ones (Twin Falls, Boise) are far. A hospital that an emergency room row stands for is not listed twice.
    let l = loc(42.536, -113.792);
    let v = run(n, Some(&l), json!({"category": "emergency_room", "limit": 5}));
    let seen: Vec<(String, String)> = v["places"].as_array().unwrap().iter().map(|p| (p["name"].as_str().unwrap().into(), p["er_tier"].as_str().unwrap().into())).collect();
    assert_eq!(
        seen,
        [
            ("Cassia Regional Hospital".to_string(), "likely".to_string()),
            ("Heyburn Hospital".into(), "likely".into()),
            ("Minidoka Memorial Hospital".into(), "likely".into()),
            ("St. Luke's Magic Valley Regional Medical Center".into(), "confirmed".into()),
            ("St. Luke's Boise Medical Center".into(), "confirmed".into()),
        ]
    );
    assert_eq!(v["places"][0]["note"], "hospital, likely has an emergency room");
    assert!(v["places"][3].get("note").is_none());

    // Between Twin Falls and Heyburn: the likely hospital is nearer, but by about 7 mi, less than the 10 mi margin, so the
    // confirmed emergency room stays first. A little further east it is nearer by about 14 mi and goes first.
    let mid = loc(42.56, -114.05);
    let v = run(n, Some(&mid), json!({"category": "emergency_room", "limit": 2}));
    assert_eq!((v["places"][0]["name"].as_str().unwrap(), v["places"][0]["er_tier"].as_str().unwrap()), ("St. Luke's Magic Valley Regional Medical Center", "confirmed"));
    assert_eq!(v["places"][1]["name"], "Cassia Regional Hospital");
    let mid = loc(42.56, -113.98);
    let v = run(n, Some(&mid), json!({"category": "emergency_room", "limit": 2}));
    assert_eq!((v["places"][0]["name"].as_str().unwrap(), v["places"][0]["er_tier"].as_str().unwrap()), ("Cassia Regional Hospital", "likely"));

    // Other categories have no tiers.
    let v = run(n, Some(&l), json!({"category": "hospital", "limit": 1}));
    assert!(v["places"][0].get("er_tier").is_none());
}

#[test]
fn nearby_errors() {
    let (_d, ts, _) = setup("n3");
    let n = tool(&ts, "nearby");
    assert_eq!(run(n, None, json!({"category": "fuel"}))["error"]["type"], "no_location");
    assert_eq!(run(n, None, json!({"category": "fuel", "near": "Nowhereville"}))["error"]["type"], "geocode_empty");
    // Far north in Idaho: the only fuel is 800 km away.
    let far = loc(48.9, -116.5);
    let e = run(n, Some(&far), json!({"category": "fuel"}));
    assert_eq!(e["error"]["type"], "nearby_empty");
    assert_eq!(e["error"]["category"], "fuel");
    // Outside every installed region.
    let out = loc(30.0, -90.0);
    assert_eq!(run(n, Some(&out), json!({"category": "fuel"}))["error"]["type"], "not_set_up");
}

#[test]
fn schema_is_filled_from_the_pack_and_absent_without_one() {
    let (_d, ts, _) = setup("n4");
    let sc = tool(&ts, "nearby").schema().unwrap();
    assert_eq!(sc["function"]["description"], "List the nearest places or natural features of one kind, with straight-line distance and compass direction. It gives no routes or travel times. A row may include elevation_ft, about (a short summary) and wikipedia (its article title); read its number to open the article.");
    let cat = &sc["function"]["parameters"]["properties"]["category"];
    // Only categories with places in the pack; urgent_care has none.
    assert_eq!(cat["enum"], json!(["emergency_room", "hospital", "pharmacy", "fuel", "police", "water", "shelter", "town"]));
    let d = cat["description"].as_str().unwrap();
    assert!(d.contains("emergency_room = hospital emergency rooms; for a hospital in an emergency use emergency_room"), "{d}");
    assert!(!d.contains("urgent_care"));

    let none = tools(&PlacesCfg { packs: vec!["/definitely/not/here/places.sqlite".into()], merged_dir: None, elevation_pmtiles: None });
    assert!(tool(&none, "nearby").schema().is_none());
    assert!(tool(&none, "locate").schema().is_some());
    let e = run(tool(&none, "nearby"), Some(&loc(42.5, -113.8)), json!({"category": "fuel"}));
    assert_eq!(e["error"]["type"], "not_set_up");
}

#[test]
fn a_pack_that_appears_later_is_picked_up() {
    let d = Dir::new("n5");
    let pack = d.0.join("places.sqlite");
    let ts = tools(&PlacesCfg { packs: vec![pack.to_string_lossy().into_owned()], merged_dir: None, elevation_pmtiles: None });
    assert!(tool(&ts, "nearby").schema().is_none());
    write_fixture_pack(&pack);
    assert!(tool(&ts, "nearby").schema().is_some());
}

#[test]
fn locate_places_and_current_location() {
    let (_d, ts, _) = setup("l1");
    let l = tool(&ts, "locate");
    let v = run(l, None, json!({"place": "Stanley, Idaho"}));
    assert_eq!(v["place_name"], "Stanley, ID");
    assert_eq!(v["nearest_town"], "Stanley, ID");
    assert_eq!(v["distance_to_town_mi"], 0.0);
    assert!(v.get("accuracy_m").is_none() && v.get("fixed_at").is_none());
    assert!(v["lat_lon_dms"].as_str().unwrap().starts_with("44\u{b0}13'"));
    assert!(v["usng"].as_str().unwrap().starts_with("11T "));
    assert_eq!(v["plus_code"].as_str().unwrap().len(), 11);

    let boise = loc(43.615, -116.202);
    let v = run(l, Some(&boise), json!({}));
    assert_eq!(v["place_name"], "current location");
    assert_eq!(v["lat"], 43.615);
    assert_eq!(v["nearest_town"], "Boise, ID");
    assert_eq!(v["accuracy_m"], 12);
    assert_eq!(v["fixed_at"], "2026-10-25T14:20:05-06:00");
    let keys: Vec<&String> = v.as_object().unwrap().keys().collect();
    assert_eq!(
        keys,
        ["address", "place_name", "lat", "lon", "lat_lon_dms", "elevation_unavailable", "nearest_town", "distance_to_town_mi", "accuracy_m", "fixed_at", "usng", "plus_code"]
    );

    assert_eq!(run(l, None, json!({}))["error"]["type"], "no_location");
    assert_eq!(run(l, None, json!({"place": "Nowhereville"}))["error"]["type"], "geocode_empty");
}

#[test]
fn locate_reports_elevation_sources_and_reads_old_packs() {
    use cache_tool::places::{PointElevation, PointElevationSlot};

    struct Terrain(Option<f64>);
    impl PointElevation for Terrain {
        fn elevation_m(&self, _lat: f64, _lon: f64) -> Option<f64> {
            self.0
        }
    }

    let (_d, _tools, path) = setup("elevation");
    let db = rusqlite::Connection::open(&path).unwrap();
    db.execute_batch("UPDATE places SET kind_id = 'peak', ele_m = 3859
        WHERE name = 'Cassia Regional Hospital';").unwrap();
    let make_tool = |terrain| {
        let packs = Arc::new(PackSet::new(vec![PathBuf::from(&path)], None));
        let geo = Arc::new(PackGeocoder::new(packs.clone()));
        let slot: PointElevationSlot = Arc::new(std::sync::RwLock::new(Some(Arc::new(Terrain(terrain)))));
        cache_places::LocateTool::new(packs, geo).with_elevation(slot)
    };
    let named = json!({"place": "Cassia Regional Hospital"});
    let v = run(&make_tool(Some(824.2)), None, named.clone());
    assert_eq!(v["elevation_m"], 3859);
    assert_eq!(v["elevation_ft"], 12661);
    assert_eq!(v["elevation_source"], "map data (surveyed summit elevation)");

    db.execute_batch("UPDATE places SET kind_id = 'hospital' WHERE name = 'Cassia Regional Hospital';").unwrap();
    let v = run(&make_tool(None), None, named.clone());
    assert_eq!(v["elevation_source"], "map data (mapped elevation)");

    db.execute_batch("ALTER TABLE places DROP COLUMN ele_m;").unwrap();
    let v = run(&make_tool(Some(824.2)), None, named.clone());
    assert_eq!(v["elevation_source"], "terrain data (about 15 m grid)");
    assert_eq!(v["elevation_m"], 824);
    db.execute_batch("UPDATE places SET kind_id = 'peak' WHERE name = 'Cassia Regional Hospital';").unwrap();
    let l = make_tool(Some(824.2));
    let v = run(&l, None, named.clone());
    assert_eq!(v["elevation_m"], 824);
    assert_eq!(v["elevation_ft"], 2704);
    assert_eq!(v["elevation_source"], "terrain data (about 15 m grid); a summit can read low");
    let v = run(&l, Some(&loc(43.615, -116.202)), json!({}));
    assert_eq!(v["elevation_source"], "terrain data (about 15 m grid)");

    let v = run(&make_tool(None), None, named);
    assert!(v.get("elevation_m").is_none());
    assert_eq!(v["elevation_unavailable"], "terrain data for this area is not on this phone");
}

#[test]
fn locate_distance_and_direction_use_the_requested_origin() {
    let (_d, ts, _) = setup("locate-origin");
    let tool = tool(&ts, "locate");
    let schema = tool.schema().unwrap();
    assert_eq!(schema["function"]["description"], "Facts about one place, or about where the phone is now: coordinates, elevation, nearest town, and for a named place its straight-line distance and direction from the phone. Use for \"where am I\", \"what is my elevation\", \"how high is X\", \"where is X\" and \"how far is X\". Converts grids and estimates dead reckoning. It gives no routes or travel times. A place may include about (a short summary) and wikipedia (its article title); read its number to open the article.");
    let properties = &schema["function"]["parameters"]["properties"];
    assert!(properties.get("near").is_none());
    assert_eq!(properties["from"]["type"], "string");
    for name in ["from_height_m", "to_height_m", "frequency_mhz"] {
        assert_eq!(properties[name]["type"], "number");
    }

    let fix = loc(43.615, -116.202);
    let args = json!({"place": "Burley, Idaho"});
    let v = run(tool, Some(&fix), args.clone());
    assert_eq!(v["direction"], "SE");
    assert_eq!(v["distance_note"], "straight-line from the phone's location");
    assert!(v.get("line_of_sight").is_none());
    assert!(v["population"].as_i64().unwrap() > 0);
    assert_eq!(v, run(tool, Some(&fix), json!({"place": "Burley, Idaho", "near": "ignored"})));
    assert!(run(tool, None, args).get("distance_mi").is_none());
    assert!(run(tool, Some(&fix), json!({})).get("direction").is_none());

    let v = run(tool, None, json!({"place": "Boise, Idaho", "from": "Burley, Idaho"}));
    assert_eq!(v["direction"], "NW");
    assert_eq!(v["distance_note"], "straight-line from Burley, ID");
    assert_eq!(v["distance_mi"], 142.6);
    assert!(v.get("line_of_sight").is_none());
    assert_eq!(run(tool, Some(&fix), json!({"place": "Boise", "from": "Nowhereville"}))["error"]["type"], "geocode_empty");
    assert_eq!(run(tool, Some(&fix), json!({"from": "Boise"}))["error"]["type"], "bad_arguments");
}

#[test]
fn locate_converts_grids_and_estimates_a_leg_without_installed_places() {
    let ts = tools(&PlacesCfg { packs: vec![], merged_dir: None, elevation_pmtiles: None });
    let tool = tool(&ts, "locate");
    let point = "43.615, -116.202";
    assert_eq!(run(tool, None, json!({"place": point, "grid": "maidenhead"}))["maidenhead"], "DN13vo");
    let from_grid = run(tool, None, json!({"place": "DN13vo"}));
    assert_eq!(from_grid["coordinate_input"]["format"], "maidenhead");
    assert_eq!(from_grid["lat"], 43.60417);
    assert_eq!(from_grid["lon"], -116.20833);

    // Example from NGA's coordinate-systems reference.
    let mgrs = "15SWC8081751205";
    let utm = run(tool, None, json!({"place": mgrs, "grid": "utm"}));
    let code = utm["utm"].as_str().unwrap();
    assert!(code.starts_with("15S 58081"), "{utm}");
    let roundtrip = run(tool, None, json!({"place": code, "grid": "mgrs"}));
    assert!(roundtrip["mgrs"].as_str().unwrap().starts_with("15SWC"));
    assert!((roundtrip["lat"].as_f64().unwrap() - utm["lat"].as_f64().unwrap()).abs() < 0.00002);

    let fix = loc(0.0, 179.5);
    let leg = run(tool, Some(&fix), json!({"bearing_deg": 90, "distance_m": 111195}));
    assert_eq!(leg["lat"], 0.0);
    assert_eq!(leg["lon"], -179.5);
    assert_eq!(leg["dead_reckoning"]["bearing_deg"], 90.0);
    assert!(leg.get("fixed_at").is_none());
    let inverse = run(tool, None, json!({"from":"0, 0", "place":"0, 1"}));
    assert_eq!(inverse["bearing_deg"], 90.0);
    assert_eq!(inverse["distance_m"], 111195.1);
    assert_eq!(run(tool, Some(&fix), json!({"bearing_deg": 90}))["error"]["type"], "bad_arguments");
}

#[test]
fn locate_samples_installed_terrain_for_line_of_sight() {
    use cache_tool::places::{PointElevation, PointElevationSlot};

    struct Endpoints(f64);
    impl SavedPlaces for Endpoints {
        fn resolve(&self, name: &str) -> Option<SavedPlace> {
            let lon = match name {
                "Start" => 0.0,
                "End" => self.0,
                _ => return None,
            };
            Some(SavedPlace { key: name.into(), name: name.into(), lat: 0.0, lon, label: None })
        }

        fn list(&self) -> Vec<SavedPlace> {
            Vec::new()
        }
    }

    struct Terrain(Option<f64>);
    impl PointElevation for Terrain {
        fn elevation_m(&self, _lat: f64, lon: f64) -> Option<f64> {
            if (0.0044..=0.0046).contains(&lon) {
                self.0
            } else {
                Some(100.0)
            }
        }
    }

    let evaluate = |end_lon, ridge, options: Value| {
        let packs = Arc::new(PackSet::new(Vec::new(), None));
        let geo = Arc::new(PackGeocoder::new(packs.clone()));
        let slot: PointElevationSlot = Arc::new(std::sync::RwLock::new(Some(Arc::new(Terrain(ridge)))));
        let locate = cache_places::LocateTool::new(packs, geo).with_elevation(slot);
        let places = Endpoints(end_lon);
        let ctx = ToolCtx { location: None, places: &places, now: FIXTURE_NOW, geocoder: None, live_fetcher: None };
        let mut args = json!({"place": "End", "from": "Start", "line_of_sight": true});
        args.as_object_mut().unwrap().extend(options.as_object().unwrap().clone());
        let ToolOutput::Json(answer) = locate.run(&ctx, &args).unwrap() else { panic!("expected JSON") };
        let path = &answer["line_of_sight"];
        assert_eq!(path["from_elevation_m"], 100.0);
        assert_eq!(path["to_elevation_m"], 100.0);
        path.clone()
    };

    let ridge = evaluate(0.009, Some(115.0), json!({}));
    assert_eq!(ridge["direct_path_status"], "blocked");
    assert_eq!(ridge["from_height_m"], 2.0);
    assert!((495.0..505.0).contains(&ridge["worst_at_m"].as_f64().unwrap()), "{ridge}");
    assert!((13.0..13.1).contains(&ridge["shortfall_m"].as_f64().unwrap()), "{ridge}");
    let raised = evaluate(0.009, Some(115.0), json!({"from_height_m": 20, "to_height_m": 20}));
    assert_eq!(raised["direct_path_status"], "clear_at_sampled_points");
    assert_eq!(raised["shortfall_m"], 0.0);

    let flat = evaluate(0.009, Some(100.0), json!({"frequency_mhz": 915}));
    assert_eq!(flat["direct_path_status"], "clear_at_sampled_points");
    assert_eq!(flat["fresnel_60"]["fresnel_clearance_status"], "blocked");
    assert!((3.4..3.5).contains(&flat["fresnel_60"]["shortfall_m"].as_f64().unwrap()), "{flat}");

    let curvature = evaluate(0.27, Some(100.0), json!({}));
    assert_eq!(curvature["direct_path_status"], "blocked");
    assert!((14_990.0..15_030.0).contains(&curvature["worst_at_m"].as_f64().unwrap()), "{curvature}");
    assert!((11.2..11.4).contains(&curvature["shortfall_m"].as_f64().unwrap()), "{curvature}");

    let missing = evaluate(0.009, None, json!({"frequency_mhz": 915}));
    assert_eq!(missing["assessment_status"], "terrain_missing");
    assert!(missing.get("fresnel_60").is_none());
    assert!(missing.get("shortfall_m").is_none());
    assert!((480.0..510.0).contains(&missing["missing_at_m"].as_f64().unwrap()), "{missing}");
}

#[test]
fn locate_works_without_a_pack_for_a_gps_fix() {
    let none = tools(&PlacesCfg { packs: vec![], merged_dir: None, elevation_pmtiles: None });
    let v = run(tool(&none, "locate"), Some(&loc(43.615, -116.202)), json!({}));
    assert_eq!(v["lat"], 43.615);
    assert!(v.get("nearest_town").is_none());
    assert!(v["usng"].as_str().unwrap().starts_with("11T "));
    assert_eq!(run(tool(&none, "locate"), None, json!({"place": "Stanley"}))["error"]["type"], "not_set_up");
}

#[test]
fn saved_places_resolve_before_the_geocoder() {
    struct Home;
    impl SavedPlaces for Home {
        fn resolve(&self, name: &str) -> Option<SavedPlace> {
            name.eq_ignore_ascii_case("home").then(|| SavedPlace { key: "home".into(), name: "Home".into(), lat: 42.536, lon: -113.792, label: None })
        }
        fn list(&self) -> Vec<SavedPlace> {
            vec![]
        }
    }
    let (_d, ts, _) = setup("l2");
    let ctx = ToolCtx { location: None, places: &Home, now: FIXTURE_NOW, geocoder: None, live_fetcher: None };
    let Ok(ToolOutput::Json(v)) = tool(&ts, "nearby").run(&ctx, &json!({"category": "pharmacy", "near": "Home", "limit": 1})) else { panic!() };
    assert_eq!(v["center"], "Home");
    assert_eq!(v["places"][0]["name"], "Walgreens");
}

#[test]
fn geocoder_prefers_the_town_over_things_named_after_it() {
    let (_d, _ts, path) = setup("g1");
    let g = PackGeocoder::new(Arc::new(PackSet::new(vec![PathBuf::from(path)], None)));
    let h = g.forward("Burley", None, 5);
    assert_eq!(h[0].label, "Burley, ID");
    assert!(h.iter().any(|x| x.name == "Burley Elementary School"));
    assert!(h.iter().any(|x| x.name == "Burley" && x.address.starts_with("place:")));
    // Partial typing.
    assert_eq!(g.forward("Burl", None, 3)[0].label, "Burley, ID");
    // Two Stanleys: the state picks one, and without a state the near bias does.
    assert_eq!(g.forward("Stanley, North Dakota", None, 1)[0].state.as_deref(), Some("ND"));
    assert_eq!(g.forward("Stanley ID", None, 1)[0].state.as_deref(), Some("ID"));
    assert_eq!(g.forward("Stanley", Some((46.3, -97.2)), 1)[0].state.as_deref(), Some("ND"));
    // A place by name, with its town as the qualifier; and by an alternative name.
    assert_eq!(g.forward("Walgreens, Burley", None, 1)[0].name, "Walgreens");
    assert_eq!(g.forward("Cassia Regional Medical Center", None, 1)[0].name, "Cassia Regional Hospital");
    assert!(g.forward("zzzz", None, 3).is_empty());
    // Several words, one wrong: still finds the hospital.
    assert_eq!(g.forward("Cassia Regional Hospital Burley Idaho", None, 1)[0].name, "Cassia Regional Hospital");
}

#[test]
fn reverse_gives_the_nearest_town() {
    let (_d, _ts, path) = setup("g2");
    let g = PackGeocoder::new(Arc::new(PackSet::new(vec![PathBuf::from(path)], None)));
    let n = g.reverse(42.60, -113.70).unwrap();
    assert_eq!(n.name, "Rupert");
    assert!(n.km < 8.0);
    // Near the hamlet of Lowman, Idaho City's 40 km wins over nothing closer than a hamlet only if it is far.
    let n = g.reverse(44.0900, -115.6200).unwrap();
    assert_eq!(n.name, "Lowman");
}

#[test]
fn place_source_for_navigate() {
    use cache_tool::places::{GeocodeQuery, NearestQuery};
    let d = Dir::new("ps1");
    let pack = d.0.join("places.sqlite");
    let none = cache_places::tools_and_source(&PlacesCfg { packs: vec![pack.to_string_lossy().into_owned()], merged_dir: None, elevation_pmtiles: None }).1;
    assert!(none.categories().is_none());
    assert_eq!(none.geocode(&GeocodeQuery { text: "Burley", near: None, bias: None, limit: 3 }).unwrap_err().code, "not_set_up");
    assert_eq!(none.nearest(&NearestQuery { category: "fuel", from: (42.5, -113.8), limit: 3 }).unwrap_err().code, "not_set_up");

    write_fixture_pack(&pack);
    let src = none; // the same source sees the pack that appeared
    assert_eq!(src.categories().unwrap(), ["emergency_room", "hospital", "pharmacy", "fuel", "police", "water", "shelter"]);

    let a = src.geocode(&GeocodeQuery { text: "Walgreens", near: Some("Burley, Idaho"), bias: Some((42.5357, -113.7928)), limit: 3 }).unwrap();
    let m = &a.matches[0];
    assert_eq!((m.place_name.as_str(), m.kind.as_deref(), m.street.as_deref(), m.locality.as_deref(), m.state.as_deref()), ("Walgreens", Some("pharmacy"), Some("1414 Overland Ave"), Some("Burley"), Some("ID")));
    assert_eq!(m.osm_category.as_deref(), Some("amenity:pharmacy"));
    assert!(m.distance_km.unwrap() < 1.0);

    let t = src.geocode(&GeocodeQuery { text: "Stanley", near: Some("Idaho"), bias: None, limit: 1 }).unwrap();
    assert_eq!((t.matches[0].place_name.as_str(), t.matches[0].kind.as_deref(), t.matches[0].state.as_deref()), ("Stanley", Some("town"), Some("ID")));
    assert!(src.geocode(&GeocodeQuery { text: "Nowhereville", near: None, bias: None, limit: 3 }).unwrap().matches.is_empty());

    let n = src.nearest(&NearestQuery { category: "emergency_room", from: (43.828, -115.834), limit: 2 }).unwrap();
    assert_eq!(n.matches.len(), 2);
    assert_eq!(n.matches[0].place_name, "St. Luke's Boise Medical Center");
    assert_eq!(n.matches[0].er_tier, Some(1));
    assert!((n.matches[0].distance_km.unwrap() - 37.5).abs() < 2.0, "{:?}", n.matches[0].distance_km);
    // Near Burley the likely hospitals come first, with the reference server's tier 3.
    let b = src.nearest(&NearestQuery { category: "emergency_room", from: (42.536, -113.792), limit: 2 }).unwrap();
    assert_eq!((b.matches[0].place_name.as_str(), b.matches[0].er_tier), ("Cassia Regional Hospital", Some(3)));
    assert!(src.nearest(&NearestQuery { category: "urgent_care", from: (43.8, -115.8), limit: 2 }).unwrap().matches.is_empty());
}

// ---- `cache_tool::places::Geocoder`: the one-point lookup live_data resolves place names with ----

fn source(name: &str) -> (Dir, Arc<dyn cache_tool::places::PlaceSource>) {
    let (d, _, path) = setup(name);
    let (_, source) = cache_places::tools_and_source(&PlacesCfg { packs: vec![path], merged_dir: None, elevation_pmtiles: None });
    (d, source)
}

#[test]
fn resolve_gives_one_point_for_a_name_however_it_is_written() {
    let (_d, src) = source("resolve1");
    let g = src.geocoder().expect("the pack source is a geocoder");
    for text in ["Burley, Idaho", "Burley ID", "burley", "BURLEY", "  Burley  ", "burley id", "burley, id", "Burley, Idaho."] {
        let (name, lat, lon) = g.resolve(text, None).unwrap_or_else(|| panic!("{text}"));
        assert_eq!(name, "Burley, ID", "{text}");
        assert!((lat - 42.5357).abs() < 1e-3 && (lon + 113.7928).abs() < 1e-3);
    }
    // a place that is not a town: its name as the pack shows it
    assert_eq!(g.resolve("Cassia Regional Hospital", None).unwrap().0, "Cassia Regional Hospital (Burley, ID)");
    // nothing: not a place, empty text, or only a weak match (a place that has one of the words in its name)
    assert!(g.resolve("Xyzzy Plugh", None).is_none());
    assert!(g.resolve("   ", None).is_none());
}

#[test]
fn describe_point_words_a_point_by_its_nearest_town_like_the_map_search() {
    let (_d, src) = source("describe1");
    let g = src.geocoder().unwrap();
    // 0.44 km north of Burley: the nearest town is Burley, the point lies north of it
    assert_eq!(g.describe_point(42.5397, -113.7928).as_deref(), Some("0.3 mi N of Burley, ID"));
    // under 0.1 mi the distance is rounded to one decimal and shows as 0, exactly as the map search words it
    assert_eq!(g.describe_point(42.5362, -113.7928).as_deref(), Some("0 mi N of Burley, ID"));
    // south and east
    assert_eq!(g.describe_point(42.5317, -113.7928).as_deref(), Some("0.3 mi S of Burley, ID"));
    assert!(g.describe_point(42.5357, -113.7878).unwrap().contains(" mi E of Burley, ID"));
    // no town anywhere near, or not a point
    assert_eq!(g.describe_point(0.0, 0.0), None);
    assert_eq!(g.describe_point(f64::NAN, 0.0), None);
}

#[test]
fn resolve_takes_a_town_with_a_typing_slip() {
    let (_d, src) = source("resolve2");
    let g = src.geocoder().unwrap();
    // swapped neighbours, a missing letter, a doubled letter, a wrong letter
    for (typo, town) in [("Burlye", "Burley, ID"), ("Burly", "Burley, ID"), ("Heybrn", "Heyburn, ID"), ("Twin Fals", "Twin Falls, ID"), ("Ruppert", "Rupert, ID"), ("Boisse", "Boise, ID"), ("Idaho Cty", "Idaho City, ID"), ("Twin Fallz Idaho", "Twin Falls, ID")] {
        assert_eq!(g.resolve(typo, None).map(|r| r.0).as_deref(), Some(town), "{typo}");
    }
    // a short name must be exact (no edits allowed under 4 letters), and too many edits is no match
    assert!(g.resolve("Bose", None).is_some()); // 4 letters: one slip
    assert!(g.resolve("Bxi", None).is_none());
    assert!(g.resolve("Bxrlxy", None).is_none());
    assert!(g.resolve("Burleyville Road Extension", None).is_none());
}

#[test]
fn a_misspelt_town_in_two_states_goes_to_the_one_asked_for_or_the_nearer_one() {
    let (_d, src) = source("resolve3");
    let g = src.geocoder().unwrap();
    // the fixture has a Stanley in Idaho (100 people) and one in North Dakota (80)
    assert_eq!(g.resolve("Stanly", None).unwrap().0, "Stanley, ID"); // more people
    assert_eq!(g.resolve("Stanly, ND", None).unwrap().0, "Stanley, ND"); // the state asked for
    assert_eq!(g.resolve("Stanly", Some((46.3, -97.2))).unwrap().0, "Stanley, ND"); // nearer the phone
    assert_eq!(g.resolve("Stanly", Some((43.6, -116.2))).unwrap().0, "Stanley, ID");
}

// ---- one resolver for navigate, locate and live_data: case-insensitive, with the misspelling fallback inside ----

#[test]
fn a_misspelt_town_resolves_the_same_in_navigate_locate_and_live_data() {
    use cache_tool::places::GeocodeQuery;
    let (_d, ts, path) = setup("slip1");
    let (_, src) = cache_places::tools_and_source(&PlacesCfg { packs: vec![path], merged_dir: None, elevation_pmtiles: None });
    for text in ["Islnd Park", "Islnd Park, Idaho", "islnd park id", "Ilsand Park"] {
        // navigate: `PlaceSource::geocode`
        let a = src.geocode(&GeocodeQuery { text, near: None, bias: None, limit: 3 }).unwrap();
        assert_eq!((a.matches[0].place_name.as_str(), a.matches[0].state.as_deref()), ("Island Park", Some("ID")), "navigate {text}");
        // locate
        let v = run(tool(&ts, "locate"), None, json!({"place": text}));
        assert_eq!(v["place_name"], "Island Park, ID", "locate {text}: {v}");
        assert_eq!(v["nearest_town"], "Island Park, ID");
        // live_data: `Geocoder::resolve`
        assert_eq!(src.geocoder().unwrap().resolve(text, None).unwrap().0, "Island Park, ID", "live_data {text}");
    }
}

#[test]
fn an_exact_name_beats_a_close_fuzzy_one() {
    let (_d, src) = source("exact1");
    let (_d2, _ts, path) = setup("exact2");
    let g = PackGeocoder::new(Arc::new(PackSet::new(vec![PathBuf::from(path)], None)));
    // "Boyse" is one edit from "Boise" and has far more people, and the phone is at it: the exact name still wins, both ways round
    let near_boyse = Some((46.0, -112.5));
    for (text, want) in [("Boise", "Boise, ID"), ("boise", "Boise, ID"), ("Boyse", "Boyse, ID")] {
        assert_eq!(g.forward(text, near_boyse, 3)[0].label, want, "{text}");
        assert_eq!(src.geocoder().unwrap().resolve(text, near_boyse).unwrap().0, want, "{text}");
    }
    // and the slip is still taken when there is no exact name: "Boisse" is one edit from both, the nearer town wins the tie
    assert_eq!(src.geocoder().unwrap().resolve("Boisse", Some((43.6, -116.2))).unwrap().0, "Boise, ID");
}

#[test]
fn a_whole_name_town_slip_beats_a_poi_prefix_match() {
    let (_d, src) = source("poi1");
    let (_d2, _ts, path) = setup("poi2");
    let g = PackGeocoder::new(Arc::new(PackSet::new(vec![PathBuf::from(path)], None)));
    let near_shelley = Some((43.37, -112.12));
    // "Amon" is a prefix of the place "Amonara" (Shelley) and one edit from the town Ammon: the town wins
    for text in ["amon", "Amon", "AMON"] {
        assert_eq!(g.forward(text, near_shelley, 3)[0].label, "Ammon, ID", "{text}");
        assert_eq!(src.geocoder().unwrap().resolve(text, near_shelley).unwrap().0, "Ammon, ID", "{text}");
    }
    // a place query that names a place still finds the place
    assert_eq!(g.forward("Stanley Ranger Station", None, 3)[0].name, "Stanley Ranger Station");
    assert_eq!(g.forward("Islnd Park", None, 3)[0].label, "Island Park, ID");
    // a place whose whole name is the text beats the town one edit away
    assert_eq!(g.forward("Ammin", None, 3)[0].name, "Ammin");
    assert_eq!(g.forward("Ammin", None, 3)[0].kind, cache_places::HitKind::Place);
    // the full name of the place is still itself
    assert_eq!(g.forward("Amonara", None, 3)[0].name, "Amonara");
}

#[test]
fn a_state_in_any_letter_case_is_the_same_query() {
    let (_d, ts, path) = setup("case1");
    let g = PackGeocoder::new(Arc::new(PackSet::new(vec![PathBuf::from(path)], None)));
    let labels = |q: &str| g.forward(q, None, 3).into_iter().map(|h| h.label).collect::<Vec<_>>();
    let want = labels("Rupert ID");
    assert_eq!(want[0], "Rupert, ID");
    for q in ["rupert id", "RUPERT ID", "rupert Id", "Rupert, id", "rupert idaho", "RUPERT, IDAHO"] {
        assert_eq!(labels(q), want, "{q}");
    }
    assert_eq!(run(tool(&ts, "locate"), None, json!({"place": "rupert id"})), run(tool(&ts, "locate"), None, json!({"place": "Rupert ID"})));
    assert_eq!(g.forward("stanley nd", None, 1)[0].state.as_deref(), Some("ND"));
}

// ---- place details: website, hours and open_status on every row, hours_note at the top (docs/TOOLS.md, "Place details") ----

/// The fixture pack with its three Burley-area pharmacies given these hours and websites.
fn pharmacies(name: &str, rows: [(Option<&str>, Option<&str>); 3]) -> (Dir, Vec<Box<dyn Tool>>) {
    let (d, ts, path) = setup(name);
    let c = rusqlite::Connection::open(&path).unwrap();
    for (n, (hours, web)) in ["Walgreens", "Smith's Pharmacy", "Rupert Drug"].iter().zip(rows) {
        c.execute("UPDATE places SET hours = ?1, website = ?2 WHERE name = ?3", rusqlite::params![hours, web, n]).unwrap();
    }
    (d, ts)
}

fn nearby_at(ts: &[Box<dyn Tool>], now: &str) -> Value {
    let ctx = ToolCtx { location: None, places: &NoSavedPlaces, now, geocoder: None, live_fetcher: None };
    match tool(ts, "nearby").run(&ctx, &json!({"category": "pharmacy", "near": "Burley, Idaho"})) {
        Ok(ToolOutput::Json(v)) => v,
        _ => panic!("nearby"),
    }
}

const THU_1430: &str = "2026-10-29T14:30:00-06:00";

#[test]
fn nearby_rows_carry_website_hours_and_open_status() {
    let (_d, ts) = pharmacies("pd1", [(Some("Mo-Fr 08:00-18:00; Sa 09:00-12:00"), Some("https://www.walgreens.com")), (None, None), (Some("Mo-Fr 08:00-17:00; PH off"), None)]);
    let v = nearby_at(&ts, THU_1430);
    assert_eq!(
        s(&v),
        s(&json!({
            "category": "pharmacy", "center": "Burley, ID", "ranked_by": "distance",
            "places": [
                {"address": "place:osm:n1", "name": "Walgreens", "kind": "pharmacy", "kind_label": "Pharmacy", "street": "1414 Overland Ave",
                 "locality": "Burley", "state": "ID", "distance_mi": v["places"][0]["distance_mi"], "direction": v["places"][0]["direction"],
                 "phone": "+1 208 678 3050", "website": "https://www.walgreens.com", "hours": "Mo-Fr 08:00-18:00; Sa 09:00-12:00",
                 "open_status": "Open now (closes 18:00)"},
                {"address": v["places"][1]["address"], "name": "Smith's Pharmacy", "kind": "pharmacy", "kind_label": "Pharmacy",
                 "locality": "Burley", "state": "ID", "distance_mi": v["places"][1]["distance_mi"], "direction": v["places"][1]["direction"],
                 "open_status": "Hours not known"},
                {"address": v["places"][2]["address"], "name": "Rupert Drug", "kind": "pharmacy", "kind_label": "Pharmacy", "street": "500 6th St",
                 "locality": "Rupert", "state": "ID", "distance_mi": v["places"][2]["distance_mi"], "direction": v["places"][2]["direction"],
                 "hours": "Mo-Fr 08:00-17:00; PH off", "open_status": "Hours not understood"}
            ],
            "distance_note": "Distances are straight-line to the nearest mapped point of each place, not travel distance.",
            "hours_note": "Opening hours come from the map data (16 days old) and can be wrong, especially on holidays.",
            "map_region": "Idaho", "map_region_age": "16 days old"
        }))
    );
    // the spec's other times for the same hours
    for (now, want) in [
        ("2026-10-29T19:00:00-06:00", "Closed now (opens Fri 08:00)"),
        ("2026-10-29T06:00:00-06:00", "Closed now (opens 08:00)"),
        ("2026-10-31T13:00:00-06:00", "Closed now (opens Mon 08:00)"),
    ] {
        assert_eq!(nearby_at(&ts, now)["places"][0]["open_status"], want, "{now}");
    }
}

#[test]
fn open_status_examples_and_no_note_without_hours() {
    let (_d, ts) = pharmacies("pd2", [(Some("24/7"), None), (Some("Mo-Su 17:00-02:00"), None), (None, None)]);
    let v = nearby_at(&ts, THU_1430);
    assert_eq!(v["places"][0]["open_status"], "Open now (open 24 hours)");
    assert_eq!(v["places"][1]["open_status"], "Closed now (opens 17:00)");
    assert_eq!(nearby_at(&ts, "2026-10-30T01:00:00-06:00")["places"][1]["open_status"], "Open now (closes 02:00)");
    assert_eq!(nearby_at(&ts, "2026-10-29T23:00:00-06:00")["places"][1]["open_status"], "Open now (closes Fri 02:00)");

    // closing at 24:00 is "at midnight"; opening at 00:00 on another day keeps the day
    let (_d, ts) = pharmacies("pd4", [(Some("Mo-Su 18:00-24:00"), None), (Some("Fr 00:00-06:00"), None), (None, None)]);
    let v = nearby_at(&ts, "2026-10-29T23:00:00-06:00");
    assert_eq!(v["places"][0]["open_status"], "Open now (closes at midnight)");
    assert_eq!(v["places"][1]["open_status"], "Closed now (opens Fri 00:00)");
    let (_d, ts) = pharmacies("pd5", [(Some("Mo-Fr 00:00-24:00"), None), (None, None), (None, None)]);
    assert_eq!(nearby_at(&ts, THU_1430)["places"][0]["open_status"], "Open now (closes at midnight, Fri night)");

    // no row with hours: no hours_note, and every row still says what is known
    let (_d, ts) = pharmacies("pd3", [(None, None), (None, None), (None, None)]);
    let v = nearby_at(&ts, THU_1430);
    assert!(v.get("hours_note").is_none());
    assert!(v["places"].as_array().unwrap().iter().all(|p| p["open_status"] == "Hours not known" && p.get("hours").is_none()));
}

#[test]
fn locate_and_search_require_the_named_region() {
    use cache_tool::places::GeocodeQuery;

    let (_d, ts, path) = setup("named-region");
    let db = rusqlite::Connection::open(&path).unwrap();
    db.execute(
        "INSERT INTO places(id, name, locality, state, lat, lon, source, source_id)
         VALUES (1001, 'Taos', 'Garden City', 'ID', 43.62, -116.24, 'osm', 'osm:n1001')",
        [],
    ).unwrap();
    db.execute("INSERT INTO places_fts(rowid, name) VALUES (1001, 'Taos')", []).unwrap();
    drop(db);

    let cfg = PlacesCfg { packs: vec![path], merged_dir: None, elevation_pmtiles: None };
    let (_, source) = cache_places::tools_and_source(&cfg);
    let locate = tool(&ts, "locate");
    let phone = loc(43.62, -116.24);
    for name in ["Taos, New Mexico", "Taos, NM", "Taos, Garden City, New Mexico", "Bosie, New Mexico"] {
        let found = run(locate, Some(&phone), json!({"place": name}));
        assert_eq!(found["error"]["type"], "geocode_empty", "{found}");
        assert_eq!(found["error"]["query"], name);
        let searched = source.geocode(&GeocodeQuery {
            text: name, near: None, bias: Some((phone.lat, phone.lon)), limit: 5,
        }).unwrap();
        assert!(searched.matches.is_empty(), "{name}");
    }
    for name in ["Taos", "Taos, Garden City", "Taos, Garden City, Idaho"] {
        let found = run(locate, Some(&phone), json!({"place": name}));
        assert_eq!(found["place_name"], "Taos (Garden City, ID)", "{found}");
    }
    let found = run(locate, Some(&phone), json!({"place": "Bosie, Idaho"}));
    assert_eq!(found["place_name"], "Boise, ID", "{found}");
}

#[test]
fn nearby_weak_near_is_geocode_empty_even_with_a_phone_location() {
    let (_d, ts, _) = setup("w1");
    let l = loc(42.5400, -113.7900);
    let nearby = tool(&ts, "nearby");
    let e = run(nearby, Some(&l), json!({"category": "fuel", "near": " Regional location "}));
    assert_eq!(e["error"]["type"], "geocode_empty", "{e}");
    assert_eq!(e["error"]["query"], "Regional location");
    let around_phone = run(nearby, Some(&l), json!({"category": "fuel"}));
    assert_eq!(around_phone["center"], "current location");
    assert_eq!(around_phone["places"][0]["name"], "Chevron");
}

#[test]
fn nearby_weak_near_without_a_location_is_geocode_empty() {
    let (_d, ts, _) = setup("w2");
    let e = run(tool(&ts, "nearby"), None, json!({"category": "fuel", "near": "Regional location"}));
    assert_eq!(e["error"]["type"], "geocode_empty");
    assert_eq!(e["error"]["query"], "Regional location");
}

#[test]
fn nearby_exact_near_still_centres_there() {
    let (_d, ts, _) = setup("w3");
    // the phone is far away; the exact town wins
    let l = loc(43.615, -116.202);
    let v = run(tool(&ts, "nearby"), Some(&l), json!({"category": "pharmacy", "near": "Burley, Idaho"}));
    assert_eq!(v["center"], "Burley, ID");
    assert_eq!(v["places"][0]["name"], "Walgreens");
}

#[test]
fn nearby_a_name_that_starts_a_places_name_is_still_accepted() {
    let (_d, ts, _) = setup("w4");
    let l = loc(43.615, -116.202);
    // whole leading words (the 40 threshold); half a typed word ("Cassia Reg", 28) is no longer a name for `near`
    let v = run(tool(&ts, "nearby"), Some(&l), json!({"category": "pharmacy", "near": "Cassia Regional"}));
    assert!(v["center"].as_str().unwrap().starts_with("Cassia Regional Hospital"), "{v}");
    assert_eq!(v["places"][0]["name"], "Walgreens");
    let half = run(tool(&ts, "nearby"), Some(&l), json!({"category": "pharmacy", "near": "Cassia Reg"}));
    assert_eq!(half["error"]["type"], "geocode_empty", "{half}");
}

#[test]
fn locate_rejects_a_place_that_only_shares_one_word() {
    let (_d, ts, path) = setup("weak-place-name");
    let geo = PackGeocoder::new(Arc::new(PackSet::new(vec![PathBuf::from(path)], None)));
    let hits = geo.forward("Cassia Summit", None, 1);
    assert_eq!(hits[0].name, "Cassia Regional Hospital");
    let locate = tool(&ts, "locate");
    for args in [json!({"place": "Cassia Summit"}), json!({"place": "Boise", "from": "Cassia Summit"})] {
        assert_eq!(run(locate, None, args)["error"]["type"], "geocode_empty");
    }
}

#[test]
fn locate_accepts_a_good_distant_name_when_a_weak_nearby_hit_ranks_first() {
    let (_d, ts, path) = setup("locate-distant-name");
    let db = rusqlite::Connection::open(&path).unwrap();
    for (id, name, category, lat, lon) in [
        (1001, "Wilderness Sawtooth Outfitters", Some("shelter"), 43.615, -116.202),
        (1002, "Sawtooth Wilderness Preserve", None, 45.4, -114.7),
    ] {
        db.execute("INSERT INTO places(id, name, category, lat, lon, source, source_id) VALUES (?1, ?2, ?3, ?4, ?5, 'osm', ?6)",
            rusqlite::params![id, name, category, lat, lon, format!("osm:n{id}")]).unwrap();
        db.execute("INSERT INTO places_fts(rowid, name) VALUES (?1, ?2)", rusqlite::params![id, name]).unwrap();
    }
    drop(db);
    let geo = PackGeocoder::new(Arc::new(PackSet::new(vec![PathBuf::from(path)], None)));
    let hits = geo.forward("Sawtooth Wilderness", Some((43.615, -116.202)), 2);
    assert_eq!(hits[0].name, "Wilderness Sawtooth Outfitters");
    assert_eq!(hits[1].name, "Sawtooth Wilderness Preserve");
    let l = tool(&ts, "locate");
    let fix = loc(43.615, -116.202);
    let found = run(l, Some(&fix), json!({"place": "Sawtooth Wilderness"}));
    assert_eq!(found["place_name"], "Sawtooth Wilderness Preserve");
    assert_eq!(found["match"], "partial", "{found}");
    assert_eq!(found["match_note"], "closest match, not a place named 'Sawtooth Wilderness'");
    let from = run(l, Some(&fix), json!({"place": "Boise", "from": "Sawtooth Wilderness"}));
    assert_eq!(from["distance_note"], "straight-line from Sawtooth Wilderness Preserve");
}

#[test]
fn locate_weak_near_is_not_used_as_the_bias() {
    let (_d, ts, _) = setup("w5");
    let l = tool(&ts, "locate");
    // Two St. Luke's: Boise and Twin Falls. The phone is at Twin Falls; a `near` that only shares a word with a Boise
    // hospital must not pull the answer to Boise.
    let twin = loc(42.56, -114.46);
    let plain = run(l, Some(&twin), json!({"place": "St. Luke's"}));
    assert!(plain["place_name"].as_str().unwrap().contains("Magic Valley"), "{plain}");
    assert_eq!(plain["match"], "partial", "{plain}");
    let weak = run(l, Some(&twin), json!({"place": "St. Luke's", "near": "Alphonsus location"}));
    assert_eq!(weak["place_name"], plain["place_name"]);
}

#[test]
fn review_signed_zero_in_dms() {
    let ts = tools(&PlacesCfg { packs: vec![], merged_dir: None, elevation_pmtiles: None });
    let locate = tool(&ts, "locate");
    let reply = run(locate, None, json!({"place": "-0°30′ 0°30′"}));
    assert_eq!(reply["lat"], -0.5, "{reply}");
    assert_eq!(reply["lon"], 0.5, "{reply}");
}

#[test]
fn review_distance_only_and_radio_request_bound() {
    use cache_tool::places::{PointElevation, PointElevationSlot};
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct Terrain(AtomicUsize);
    impl PointElevation for Terrain {
        fn elevation_m(&self, _lat: f64, _lon: f64) -> Option<f64> {
            self.0.fetch_add(1, Ordering::Relaxed);
            Some(0.0)
        }
    }
    let packs = Arc::new(PackSet::new(Vec::new(), None));
    let geo = Arc::new(PackGeocoder::new(packs.clone()));
    let terrain = Arc::new(Terrain(AtomicUsize::new(0)));
    let slot: PointElevationSlot = Arc::new(std::sync::RwLock::new(Some(terrain.clone())));
    let locate = cache_places::LocateTool::new(packs, geo).with_elevation(slot);
    let distance = run(&locate, None, json!({"from": "0, 0", "place": "0, 1"}));
    assert!(distance["distance_m"].as_f64().unwrap() > 100_000.0);
    assert!(distance.get("line_of_sight").is_none(), "{distance}");
    assert!(terrain.0.load(Ordering::Relaxed) <= 1);
    let far = run(&locate, None, json!({"from": "0, 0", "place": "0, 179", "line_of_sight": true}));
    assert_eq!(far["line_of_sight"]["assessment_status"], "path_too_long", "{far}");
    assert!(terrain.0.load(Ordering::Relaxed) < 10);
}

#[test]
fn review_radio_statuses_distinguish_direct_and_fresnel() {
    use cache_tool::places::{PointElevation, PointElevationSlot};

    struct Flat;
    impl PointElevation for Flat {
        fn elevation_m(&self, _lat: f64, _lon: f64) -> Option<f64> { Some(0.0) }
    }
    let packs = Arc::new(PackSet::new(Vec::new(), None));
    let geo = Arc::new(PackGeocoder::new(packs.clone()));
    let slot: PointElevationSlot = Arc::new(std::sync::RwLock::new(Some(Arc::new(Flat))));
    let locate = cache_places::LocateTool::new(packs, geo).with_elevation(slot);
    let reply = run(&locate, None, json!({"from": "0, 0", "place": "0, 0.009", "frequency_mhz": 915}));
    let radio = &reply["line_of_sight"];
    assert_eq!(radio["direct_path_status"], "clear_at_sampled_points", "{radio}");
    assert_eq!(radio["fresnel_60"]["fresnel_clearance_status"], "blocked", "{radio}");
}

// ---- locate names a place only when the query is its name (Ask answer key, 2026-12-27) ----

#[test]
fn locate_says_not_found_for_a_place_that_only_contains_the_name() {
    let (_d, ts, path) = setup("weak-name");
    let db = rusqlite::Connection::open(&path).unwrap();
    for (id, name) in [(1101, "Boise-Winnemucca Stages"), (1102, "West Yellowstone/Mountainside KOA")] {
        db.execute(
            "INSERT INTO places(id, name, locality, state, lat, lon, source, source_id)
             VALUES (?1, ?2, 'Garden City', 'ID', 43.62, -116.24, 'osm', ?3)",
            rusqlite::params![id, name, format!("osm:n{id}")],
        ).unwrap();
        db.execute("INSERT INTO places_fts(rowid, name) VALUES (?1, ?2)", rusqlite::params![id, name]).unwrap();
    }
    drop(db);
    let cfg = PlacesCfg { packs: vec![path], merged_dir: None, elevation_pmtiles: None };
    let (_, source) = cache_places::tools_and_source(&cfg);
    let locate = tool(&ts, "locate");
    // the name is inside (or starts) a longer name of another place: not found, for the Ask tool
    for name in ["Winnemucca", "winnemucca", "Stages"] {
        let v = run(locate, None, json!({"place": name}));
        assert_eq!(v["error"]["type"], "geocode_empty", "{name}: {v}");
    }
    // `from` goes the same way
    let v = run(locate, None, json!({"place": "Boise", "from": "Winnemucca"}));
    assert_eq!(v["error"]["type"], "geocode_empty", "{v}");
    // the whole name is found
    let v = run(locate, None, json!({"place": "Boise-Winnemucca Stages"}));
    assert!(v["place_name"].as_str().unwrap().contains("Winnemucca Stages"), "{v}");
    // the map's search box is not changed: it still lists the partial name
    let g = PackGeocoder::new(Arc::new(PackSet::new(vec![PathBuf::from(&cfg.packs[0])], None)));
    assert!(g.forward("Winnemucca", None, 5).iter().any(|h| h.name == "Boise-Winnemucca Stages"));
    drop(source);
}

#[test]
fn locate_still_finds_an_exact_name_and_a_one_letter_slip() {
    let (_d, ts, _) = setup("strong-name");
    let locate = tool(&ts, "locate");
    for (name, want) in [("Rupert", "Rupert, ID"), ("rupert id", "Rupert, ID"), ("Bosie", "Boise, ID"), ("Burly", "Burley, ID"), ("Twin Fals", "Twin Falls, ID")] {
        let v = run(locate, None, json!({"place": name}));
        assert_eq!(v["place_name"], want, "{name}: {v}");
    }
    let v = run(locate, None, json!({"place": "Stanley Lake"}));
    assert!(v["place_name"].as_str().unwrap().starts_with("Stanley Lake"), "{v}");
}

#[test]
fn locate_with_a_state_that_does_not_match_is_not_found() {
    let (_d, ts, _) = setup("state-name");
    let locate = tool(&ts, "locate");
    // Rupert is in Idaho only; North Dakota is a state the pack knows, Oregon is not
    for name in ["Rupert, North Dakota", "Rupert ND", "Rupert, Oregon", "Rupert, OR", "Lakeview, Oregon", "Silver City, NM"] {
        let v = run(locate, None, json!({"place": name}));
        assert_eq!(v["error"]["type"], "geocode_empty", "{name}: {v}");
    }
    // a same-name town in the other state is the one asked for
    let v = run(locate, None, json!({"place": "Stanley, North Dakota"}));
    assert_eq!(v["place_name"], "Stanley, ND", "{v}");
    let v = run(locate, None, json!({"place": "Stanley, Idaho"}));
    assert_eq!(v["place_name"], "Stanley, ID", "{v}");
}

// ---- a partial match is labelled, an exact one is not (Matt, 2026-12-27) ----

fn add_place(path: &str, id: i64, name: &str, kind_id: &str, lat: f64, lon: f64) {
    let db = rusqlite::Connection::open(path).unwrap();
    db.execute(
        "INSERT INTO places(id, name, kind_id, lat, lon, locality, state, source, source_id)
         VALUES (?1, ?2, ?3, ?4, ?5, 'Island Park', 'ID', 'osm', ?6)",
        rusqlite::params![id, name, kind_id, lat, lon, format!("osm:n{id}")],
    ).unwrap();
    db.execute("INSERT INTO places_fts(rowid, name) VALUES (?1, ?2)", rusqlite::params![id, name]).unwrap();
}

#[test]
fn locate_labels_a_partial_match_with_its_kind_and_leaves_an_exact_one_alone() {
    let (_d, ts, path) = setup("partial-label");
    add_place(&path, 1201, "West Yellowstone/Mountainside KOA", "campground", 44.42, -111.37);
    let locate = tool(&ts, "locate");
    let v = run(locate, None, json!({"place": "West Yellowstone"}));
    assert_eq!(v["place_name"], "West Yellowstone/Mountainside KOA (Island Park, ID)", "{v}");
    assert_eq!(v["match"], "partial", "{v}");
    assert_eq!(v["match_note"], "closest match, not a place named 'West Yellowstone'");
    assert_eq!(v["kind"], "campground", "{v}");
    assert!(v["kind_label"].is_string(), "{v}");
    // the whole name, a town, and a town with a typing slip carry no marker
    for name in ["West Yellowstone/Mountainside KOA", "Rupert", "Bosie"] {
        let v = run(locate, None, json!({"place": name}));
        assert!(v["place_name"].is_string(), "{name}: {v}");
        assert!(v.get("match").is_none() && v.get("match_note").is_none(), "{name}: {v}");
    }
}

#[test]
fn nearby_near_uses_the_same_name_threshold() {
    let (_d, ts, path) = setup("near-threshold");
    add_place(&path, 1301, "Boise-Winnemucca Stages", "bus_station", 43.62, -116.24);
    let n = tool(&ts, "nearby");
    // the name only sits inside another place's name: not found, not a trip to Garden City
    let v = run(n, None, json!({"category": "pharmacy", "near": "Winnemucca"}));
    assert_eq!(v["error"]["type"], "geocode_empty", "{v}");
    // an exact town still centres the search
    let v = run(n, None, json!({"category": "pharmacy", "near": "Burley, Idaho"}));
    assert!(v.get("error").is_none(), "{v}");
}
