//! Places through the handle: cs_places_refresh, the places feed a map search fetches through first, the regions engine's
//! merged database found with no `merged_dir`, and `kind:` route ends.

use cache_places::fixture::{
    fake_embed, fixture_tiles, write_fixture_common, write_fixture_pack, write_fixture_pack_with_vectors,
    write_fixture_shard, FAKE_MODEL, FIXTURE_BUILD,
};
use cache_places::{merged, PlacesFeed, PrepareAnswer};
use cache_search::ffi::*;
use cache_search::handle::Handle;
use serde_json::{json, Value};
use std::ffi::{c_char, CStr, CString};
use std::path::{Path, PathBuf};
use std::ptr;
use std::sync::{Arc, Mutex};
use std::time::Duration;

const BURLEY: (f64, f64) = (42.5357, -113.7928);

struct Tmp(PathBuf);
impl Tmp {
    fn new(name: &str) -> Tmp {
        let p = std::env::temp_dir().join(format!("cs-places-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&p);
        std::fs::create_dir_all(&p).unwrap();
        Tmp(p)
    }
}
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

/// The fixture's tiles merged into `<dir>/<build>.sqlite`, named by `<dir>/CURRENT` (the regions engine's steps).
fn merged_db(dir: &Path) {
    std::fs::create_dir_all(dir).unwrap();
    let common = dir.join("common-src.sqlite");
    write_fixture_common(&common, FIXTURE_BUILD);
    let mut c = merged::create(&dir.join(format!("{FIXTURE_BUILD}.sqlite")), &common).unwrap();
    for tile in fixture_tiles() {
        let shard = dir.join(format!("{tile}.shard"));
        write_fixture_shard(&shard, tile, FIXTURE_BUILD);
        merged::merge_tile(&mut c, tile, &shard, "0", 0).unwrap();
    }
    merged::set_regions(&c, "Idaho").unwrap();
    drop(c);
    std::fs::write(dir.join("CURRENT"), FIXTURE_BUILD).unwrap();
}

struct H(*mut Handle);
impl H {
    fn open(cfg: Value) -> H {
        let h = unsafe { cs_open(cstr(&cfg.to_string()).as_ptr()) };
        assert!(!h.is_null(), "{:?}", last_error(ptr::null_mut()));
        H(h)
    }
    fn search(&self, req: Value) -> Value {
        let p = unsafe { cs_map_search(self.0, cstr(&req.to_string()).as_ptr()) };
        serde_json::from_str(&take(p).unwrap_or_else(|| panic!("{}", last_error(self.0)))).unwrap()
    }
    fn notebook(&self, op: &str, args: Value) -> Value {
        let p = unsafe { cs_notebook(self.0, cstr(op).as_ptr(), cstr(&args.to_string()).as_ptr()) };
        serde_json::from_str(&take(p).unwrap_or_else(|| panic!("{}", last_error(self.0)))).unwrap()
    }
    fn refresh(&self, args: Option<&str>) -> Option<Value> {
        let a = args.map(cstr);
        let p = unsafe { cs_places_refresh(self.0, a.as_ref().map(|a| a.as_ptr()).unwrap_or(ptr::null())) };
        take(p).map(|s| serde_json::from_str(&s).unwrap())
    }
}
impl Drop for H {
    fn drop(&mut self) {
        unsafe { cs_close(self.0) };
    }
}

fn near_burley(q: &str) -> Value {
    json!({"query": q, "near": {"lat": BURLEY.0, "lon": BURLEY.1}, "meaning": false})
}

#[test]
fn map_handle_reads_notebooks_and_layers_with_no_region() {
    let t = Tmp::new("map-stores");
    let h = H::open(json!({
        "sources": [],
        "places": {"packs": []},
        "user": {"db_path": t.0.join("user.sqlite")},
        "notebook": {"db_path": t.0.join("notebook.sqlite"), "media_dir": t.0.join("media")}
    }));
    let book = h.notebook("notebook_save", json!({"template": "places", "map": true, "def": {"name": "Camp pins", "fields": []}}));
    let pin = h.notebook("entry_save", json!({
        "notebook_id": book["id"], "occurred_at": "2026-12-21T16:00:00-07:00",
        "title": "Camp lookout", "place": {"lat": BURLEY.0, "lon": BURLEY.1}
    }));
    let pins = h.notebook("pins", json!({}));
    assert!(pins["entries"].as_array().unwrap().iter().any(|p| p["id"] == pin["id"]), "{pins}");
    let layers = take(unsafe { cs_userlayers_list(h.0) }).unwrap();
    assert!(layers.contains("Camp pins"), "{layers}");
    assert_eq!(h.search(near_burley("Camp lookout"))["warning_code"], "no_places");
    assert_eq!(h.search(near_burley("42.5, -113.7"))["results"][0]["type"], "coordinates");
}

#[test]
fn map_keyword_timing_fixture() {
    let t = Tmp::new("keyword-timing");
    let pack = t.0.join("idaho.sqlite");
    write_fixture_pack(&pack);
    let h = H::open(json!({"sources": [], "places": {"packs": [pack]}}));
    let mut samples = Vec::new();
    for turn in 0..100 {
        let q = ["Walgreens", "pharmacy", "Burley", "Kimberly Rd", "Twin Falls"][turn % 5];
        let req = near_burley(q);
        let start = std::time::Instant::now();
        let out = h.search(req);
        samples.push(start.elapsed());
        assert_eq!(out["query"], q);
    }
    samples.sort_unstable();
    eprintln!("Installed keyword fixture, 100 calls, p95 {:.3} ms", samples[94].as_secs_f64() * 1000.0);
}

fn map_items_request(q: &str) -> Value {
    let mut req = near_burley(q);
    req["map_items"] = json!(true);
    req
}

fn check_map_queries(h: &H, section: &str) {
    let eval: Value = serde_json::from_str(include_str!("../../../eval/map_queries.json")).unwrap();
    for example in eval[section].as_array().unwrap() {
        let query = example["query"].as_str().unwrap();
        let answer = h.search(map_items_request(query));
        let results = answer["results"].as_array().unwrap();
        match example["expect"].as_object() {
            None => assert!(results.is_empty(), "{query}: {answer}"),
            Some(want) => assert!(results.iter().any(|row| want.iter().all(|(key, value)| row[key] == *value)), "{query}: {answer}"),
        }
    }
}

#[test]
fn interactive_map_search_includes_mine_and_preserves_coordinate_and_home_queries() {
    let t = Tmp::new("map-mine");
    let merged_dir = t.0.join("places");
    let h = H::open(json!({
        "sources": [], "places": {"packs": [], "merged_dir": merged_dir},
        "user": {"db_path": t.0.join("user.sqlite")},
        "notebook": {"db_path": t.0.join("notebook.sqlite"), "media_dir": t.0.join("media")}
    }));
    let book = h.notebook("notebook_save", json!({"template": "places", "map": true, "def": {"name": "My stops", "fields": []}}));
    let save = |title: &str, extra: Value| {
        let mut args = json!({
            "notebook_id": book["id"], "title": title, "occurred_at": "2026-12-21T16:00:00-07:00",
            "place": {"lat": 42.5390, "lon": -113.7870}
        });
        args.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        h.notebook("entry_save", args)
    };
    let pin = save("Walgreens", json!({"private": true}));
    save("Walgreens draft", json!({"draft": true}));
    save("Walgreens off map", json!({"props": {"on_map": false}}));
    let journal = save("Journal text", json!({"body": "Walgreens"}));
    let path = t.0.join("fixtures.geojson");
    std::fs::write(&path, r#"{"type":"FeatureCollection","features":[
      {"type":"Feature","properties":{"name":"Walgreens road"},"geometry":{"type":"LineString","coordinates":[[-113.8,42.5],[-113.7,42.6]]}},
      {"type":"Feature","properties":{"name":"Walgreens camp"},"geometry":{"type":"Polygon","coordinates":[[[-113.8,42.5],[-113.7,42.6],[-113.8,42.6],[-113.8,42.5]]]}},
      {"type":"Feature","properties":{"name":"Walgreens turn"},"geometry":{"type":"Point","coordinates":[-113.8,42.5]}}
    ]}"#).unwrap();
    let import = cstr(&json!({"kind": "layer", "paths": [path], "private": true}).to_string());
    let layer: Value = serde_json::from_str(&take(unsafe { cs_userlayers_import(h.0, import.as_ptr()) }).unwrap()).unwrap();
    let hide = cstr(&json!({"id": layer["id"], "visible": false}).to_string());
    take(unsafe { cs_userlayer_set_visible(h.0, hide.as_ptr()) }).unwrap();
    let repeater = Path::new(env!("CARGO_MANIFEST_DIR")).join("../cache_user/tests/fixtures/repeaters-fixture.kml");
    h.notebook("repeaters_import", json!({"paths": [repeater], "name": "Radio"}));
    let r = h.search(map_items_request("TEST1"));
    assert_eq!(r["results"][0]["type"], "repeater", "{r}");
    assert_eq!(r["results"][0]["detail"], "Radio");

    let v = h.search(map_items_request("Walgreens"));
    assert_eq!(v["warning_code"], "no_places", "{v}");
    let rows = v["results"].as_array().unwrap();
    assert_eq!(rows.len(), 5, "{v}");
    assert_eq!(rows[0]["id"], format!("entry:{}", pin["id"].as_str().unwrap()));
    assert_eq!(rows[0]["source"], "mine");
    assert_eq!(rows[0]["detail"], "My stops");
    for kind in ["line", "area", "layer_pin"] {
        let r = rows.iter().find(|r| r["type"] == kind).unwrap();
        assert_eq!(r["hidden"], true);
        assert_eq!(r["bbox"].is_array(), kind != "layer_pin", "{r}");
    }
    let journal_id = format!("entry:{}", journal["id"].as_str().unwrap());
    assert_eq!(rows.iter().find(|r| r["id"] == journal_id).unwrap()["matched"], "text");
    assert!(h.search(near_burley("Walgreens"))["results"].as_array().unwrap().is_empty());
    let coords = h.search(map_items_request("42.5, -113.7"));
    assert_eq!(coords["results"].as_array().unwrap().len(), 1);
    assert_eq!(coords["results"][0]["type"], "coordinates");
    let mut local_grid = map_items_request("563412mE 4812345mN");
    local_grid["near"] = json!({"lat": 43.6, "lon": -116.2});
    let grid = h.search(local_grid);
    assert_eq!(grid["results"][0]["type"], "coordinates", "{grid}");
    let full_grid = h.search(map_items_request("11T 563412 4812345"));
    assert_eq!(grid["results"][0]["id"], full_grid["results"][0]["id"]);
    assert!(h.search(near_burley("563412mE 4812345mN"))["results"].as_array().unwrap().is_empty());
    check_map_queries(&h, "personal");
    check_map_queries(&h, "coordinates");

    // A same-name place within ten metres is shown as the notebook entry.
    merged_db(&merged_dir);
    h.refresh(Some("{}")).unwrap();
    let v = h.search(map_items_request("Walgreens"));
    assert_eq!(v["results"][0]["source"], "mine", "{v}");
    assert_eq!(v["results"].as_array().unwrap().iter().filter(|r| r["name"] == "Walgreens").count(), 1, "{v}");
    check_map_queries(&h, "installed");
}

#[test]
fn map_items_timing_fixture() {
    let t = Tmp::new("mine-timing");
    let h = H::open(json!({
        "sources": [], "places": {"packs": []},
        "user": {"db_path": t.0.join("user.sqlite")},
        "notebook": {"db_path": t.0.join("notebook.sqlite"), "media_dir": t.0.join("media")}
    }));
    h.notebook("notebook_save", json!({"template": "places", "map": true, "def": {"name": "Fixture notes", "fields": []}}));
    // Fill the FTS and geometry tables in the same shape as ordinary writes; no network or device data.
    let notebook = unsafe { &*h.0 }.ext.notebook.as_ref().unwrap();
    notebook.raw_sql(
        "WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM seq WHERE n<2000)
         INSERT INTO entries(id, notebook_id, occurred_at, occurred_day, occurred_ts, created, updated, rev, title, lat, lon)
         SELECT 'fixture-'||n, (SELECT id FROM notebooks WHERE json_extract(def_json,'$.name')='Fixture notes'),
                '2026-12-21T16:00:00', '2026-12-21', 0, 0, 0, 1, 'Camp '||n, 42.5, -113.7 FROM seq;
         INSERT INTO entries_fts(rowid, title, notebook_name) SELECT rowid, title, 'Fixture notes' FROM entries WHERE id LIKE 'fixture-%';"
    ).unwrap();
    let broad_name = h.notebook("map_search", json!({"query": "Camp"}));
    assert_eq!(broad_name["hits"].as_array().unwrap().len(), 50);
    let broad_text = h.notebook("map_search", json!({"query": "Fixture"}));
    assert_eq!(broad_text["hits"].as_array().unwrap().len(), 50);
    let notes = "Trail notes for the northwest ridge near the creek. ".repeat(40);
    for list in 0..20 {
        let path = t.0.join(format!("list-{list}.geojson"));
        let features: Vec<_> = (0..500).map(|n| json!({
            "type": "Feature", "properties": {"name": format!("Rally {}", list * 500 + n), "description": notes},
            "geometry": {"type": "Point", "coordinates": [-113.7, 42.5]}
        })).collect();
        std::fs::write(&path, json!({"type": "FeatureCollection", "features": features}).to_string()).unwrap();
        let args = cstr(&json!({"kind": "layer", "paths": [path]}).to_string());
        assert!(take(unsafe { cs_userlayers_import(h.0, args.as_ptr()) }).is_some());
    }
    let pack = t.0.join("idaho.sqlite");
    write_fixture_pack_with_vectors(&pack);
    let rss = || std::fs::read_to_string("/proc/self/status").ok().and_then(|status| {
        status.lines().find_map(|line| line.strip_prefix("VmRSS:").map(|value| value.trim().to_owned()))
    });
    let before_rss = rss();
    let start = std::time::Instant::now();
    let cold = h.search(map_items_request("Northwest ridge"));
    let cold_ms = start.elapsed().as_secs_f64() * 1000.0;
    assert!(cold["results"].as_array().unwrap().iter().any(|row| row["type"] == "layer_pin" && row["matched"] == "text"), "{cold}");
    eprintln!("First query with 10,000 long layer descriptions, no region: {cold_ms:.3} ms");
    let warm_rss = rss();
    assert_eq!(h.search(json!({"release_map_items": true}))["released"], true);
    assert_eq!(h.search(json!({"release_map_items": true}))["released"], false);
    if let (Some(before), Some(warm), Some(after)) = (before_rss, warm_rss, rss()) {
        eprintln!("Fixture process RSS before search {before}, with index {warm}, after release {after}");
    }
    let reopened_at = std::time::Instant::now();
    let reopened = h.search(map_items_request("Northwest ridge"));
    assert_eq!(reopened["results"], cold["results"]);
    eprintln!("First query after releasing the layer index: {:.3} ms", reopened_at.elapsed().as_secs_f64() * 1000.0);
    for installed in [false, true] {
        if installed {
            h.refresh(Some(&json!({"packs": [pack]}).to_string())).unwrap();
        }
        for meaning in [false, true] {
            let mut baseline = Vec::new();
            let mut interactive = Vec::new();
            for i in 0..100 {
                let q = ["Camp 100", "Rally 456", "Walgreens", "No Result", "Camp", "Rally", "Fixture", "Northwest ridge"][i % 8];
                let mut req = map_items_request(q);
                req["meaning"] = json!(meaning);
                if meaning {
                    req["query_vector"] = json!({"model": FAKE_MODEL, "vector": fake_embed(q)});
                }
                for enabled in [i % 2 == 0, i % 2 != 0] {
                    req["map_items"] = json!(enabled);
                    let start = std::time::Instant::now();
                    let out = h.search(req.clone());
                    if installed && meaning {
                        assert_eq!(out["meaning"], "used");
                    }
                    let samples = if enabled { &mut interactive } else { &mut baseline };
                    samples.push(start.elapsed());
                }
            }
            baseline.sort_unstable();
            interactive.sort_unstable();
            eprintln!("2,000 entries + 10,000 items, installed={installed}, meaning={meaning}, 100 calls per path, p95 baseline {:.3} ms, interactive {:.3} ms",
                baseline[94].as_secs_f64() * 1000.0, interactive[94].as_secs_f64() * 1000.0);
        }
    }
}

#[test]
fn places_refresh_replaces_the_packs_and_reads_the_merged_database() {
    let t = Tmp::new("refresh");
    let pack = t.0.join("idaho.sqlite");
    write_fixture_pack(&pack);
    let merged_dir = t.0.join("regions/places");
    let h = H::open(json!({"sources": [], "places": {"packs": [], "merged_dir": merged_dir}}));
    let v = h.search(near_burley("pharmacy"));
    assert_eq!(v["warning_code"], "no_places", "{v}");
    assert_eq!(h.refresh(None).unwrap(), json!({"ok": true, "packs": 0, "merged": false}));

    // a pack copied in: found once it is named
    assert_eq!(h.refresh(Some(&json!({"packs": [pack]}).to_string())).unwrap(), json!({"ok": true, "packs": 1, "merged": false}));
    let v = h.search(near_burley("pharmacy"));
    assert!(v.get("warning_code").is_none(), "{v}");
    assert!(v["results"].as_array().unwrap().iter().any(|r| r["name"] == "Walgreens"), "{v}");

    // the merged database appears (CURRENT written) and is read by the next call, before the pack
    merged_db(&merged_dir);
    assert_eq!(h.refresh(Some("{}")).unwrap(), json!({"ok": true, "packs": 1, "merged": true}));
    assert_eq!(h.refresh(Some(r#"{"packs": []}"#)).unwrap(), json!({"ok": true, "packs": 0, "merged": true}));
    let v = h.search(near_burley("pharmacy"));
    assert!(v["results"].as_array().unwrap().iter().any(|r| r["name"] == "Walgreens"), "{v}");

    // bad arguments
    assert!(h.refresh(Some(r#"{"pack": []}"#)).is_none());
    assert_eq!(last_error(h.0)["code"], "bad_json");
    assert!(h.refresh(Some(r#"{"packs": [1]}"#)).is_none());
    assert!(h.refresh(Some("[]")).is_none());
}

#[test]
fn places_refresh_needs_a_places_section() {
    let h = H::open(json!({"sources": []}));
    assert!(h.refresh(None).is_none());
    assert_eq!(last_error(h.0)["code"], "not_configured");
}

/// A feed that records where it was asked and answers what it is told.
struct Fake {
    asked: Mutex<Vec<(f64, f64, Duration)>>,
    answer: PrepareAnswer,
}
impl PlacesFeed for Fake {
    fn prepare(&self, lat: f64, lon: f64, wait: Duration) -> PrepareAnswer {
        self.asked.lock().unwrap().push((lat, lon, wait));
        self.answer
    }
    fn generation(&self) -> u64 {
        0
    }
}

#[test]
fn a_map_search_fetches_through_the_feed_first() {
    let t = Tmp::new("feed");
    let h = H::open(json!({"sources": [], "places": {"packs": [], "merged_dir": t.0.join("places")}}));
    let feed = Arc::new(Fake { asked: Mutex::new(Vec::new()), answer: PrepareAnswer { pending: 1, ok: true, ..Default::default() } });
    unsafe { (*h.0).ext.map_places.as_ref().unwrap().plug_feed(feed.clone()) };
    let v = h.search(near_burley("pharmacy"));
    assert_eq!(v["warning_code"], "fetching", "{v}");
    assert_eq!(v["places"], json!({"installed": false, "covers": false, "pending": 1}));
    assert_eq!(*feed.asked.lock().unwrap(), [(BURLEY.0, BURLEY.1, Duration::from_secs(3))]);
    // coordinates need no places: the feed is not asked
    let v = h.search(near_burley("42.5, -113.7"));
    assert_eq!(v["interpreted"]["kind"], "coordinates");
    assert_eq!(feed.asked.lock().unwrap().len(), 1);
    // nor without a centre
    h.search(json!({"query": "pharmacy"}));
    assert_eq!(feed.asked.lock().unwrap().len(), 1);
}

#[test]
fn the_regions_engine_is_the_feed_and_its_merged_database_is_read() {
    let t = Tmp::new("regions");
    let dir = t.0.join("regions");
    merged_db(&dir.join("places"));
    // nothing listens on port 9: the feed's fetch fails at once, and the tiles on the phone are searched
    let h = H::open(json!({"sources": [], "places": {"packs": []},
        "regions": {"dir": dir, "base_url": "http://127.0.0.1:9/routing/", "places_base_url": "http://127.0.0.1:9/places/"}}));
    let core = unsafe { (*h.0).ext.map_places.clone().unwrap() };
    assert!(core.feed().is_some());
    assert_eq!(core.packs.merged_dir(), Some(dir.join("places")));
    let v = h.search(near_burley("pharmacy"));
    assert!(v.get("warning_code").is_none(), "{v}");
    assert_eq!(v["places"]["covers"], true);
    assert!(v["results"].as_array().unwrap().iter().any(|r| r["name"] == "Walgreens"), "{v}");
    // where the phone has no tile and the fetch failed: not_here
    let v = h.search(json!({"query": "pharmacy", "near": {"lat": 40.76, "lon": -111.89}, "meaning": false}));
    assert_eq!(v["warning_code"], "not_here", "{v}");
    assert_eq!(h.refresh(None).unwrap(), json!({"ok": true, "packs": 0, "merged": true}));
}

#[test]
fn a_kind_id_is_the_nearest_place_of_that_kind() {
    let t = Tmp::new("kind");
    let dir = t.0.join("places");
    merged_db(&dir);
    let h = H::open(json!({"sources": [], "places": {"packs": [], "merged_dir": dir}}));
    let core = unsafe { (*h.0).ext.map_places.clone().unwrap() };
    let packs = core.packs.current();
    let kind = packs[0].kinds.iter().find(|k| packs[0].kind_place_count(&k.id) > 0).expect("a kind with places").id.clone();
    let id = format!("kind:{kind}");
    assert!(core.lookup(&id).is_none(), "a kind needs a centre");
    let e = core.lookup_near(&id, Some(BURLEY)).expect("nearest of the kind");
    assert!(e.id.as_deref().unwrap().starts_with("place:"), "{e:?}");
}
