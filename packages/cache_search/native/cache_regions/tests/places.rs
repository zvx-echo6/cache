//! The places part of a region against a tiny local server that publishes like data.cached.info: routing at `/routing/`
//! (three tiles around Burley, Idaho) and places at `/places/` (the cache_places fixture cut into level 1 tiles, with its
//! common file).

use cache_places::fixture::{fixture_tiles, write_fixture_common, write_fixture_shard};
use cache_places::schema::{tile_id_l1, tile_path_l1};
use cache_places::PackSet;
use cache_regions::{Config, Regions};
use flate2::{write::GzEncoder, Compression};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

/// Routing tiles of region A (as tests/regions.rs).
const ROUTING_TILES: [&str; 3] = ["0/002/986", "1/047/586", "2/000/763/464"];

const BURLEY: (f64, f64) = (42.5357, -113.7928);
const STANLEY: (f64, f64) = (44.2210, -114.9360);
const TWIN_FALLS: (f64, f64) = (42.5629, -114.4609);

fn gz(b: &[u8]) -> Vec<u8> {
    let mut e = GzEncoder::new(Vec::new(), Compression::default());
    e.write_all(b).unwrap();
    e.finish().unwrap()
}

fn hex(b: &[u8]) -> String {
    Sha256::digest(b).iter().map(|x| format!("{x:02x}")).collect()
}

fn rect(w: f64, s: f64, e: f64, n: f64) -> Value {
    json!({"type": "Feature", "properties": {}, "geometry": {"type": "Polygon", "coordinates": [[[w, s], [e, s], [e, n], [w, n], [w, s]]]}})
}

/// Inside Burley's level 1 places tile (1/047/586).
fn region_a() -> Value {
    rect(-113.95, 42.55, -113.80, 42.65)
}

/// A stretched east across 113 degrees west: Burley's places tile and the one east of it.
fn region_b() -> Value {
    rect(-113.95, 42.55, -112.90, 42.65)
}

fn burley() -> String {
    tile_path_l1(tile_id_l1(BURLEY.0, BURLEY.1))
}

fn burley_east() -> String {
    tile_path_l1(tile_id_l1(BURLEY.0, BURLEY.1) + 1)
}

struct Server {
    port: u16,
    files: Arc<Mutex<HashMap<String, Vec<u8>>>>,
    damaged: Arc<Mutex<HashMap<String, usize>>>,
    hits: Arc<Mutex<Vec<String>>>,
    scratch: PathBuf,
}

impl Server {
    fn start(name: &str) -> Server {
        let server = tiny_http::Server::http("127.0.0.1:0").unwrap();
        let port = server.server_addr().to_ip().unwrap().port();
        let scratch = std::env::temp_dir().join(format!("cache-regions-places-srv-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&scratch);
        std::fs::create_dir_all(&scratch).unwrap();
        let s = Server { port, files: Arc::default(), damaged: Arc::default(), hits: Arc::default(), scratch };
        let (files, damaged, hits) = (s.files.clone(), s.damaged.clone(), s.hits.clone());
        std::thread::spawn(move || {
            for req in server.incoming_requests() {
                let url = req.url().to_string();
                hits.lock().unwrap().push(url.clone());
                let damage = match damaged.lock().unwrap().get_mut(&url) {
                    Some(n) if *n > 0 => {
                        *n -= 1;
                        true
                    }
                    _ => false,
                };
                let body = files.lock().unwrap().get(&url).cloned();
                let resp = match body {
                    Some(_) if damage => tiny_http::Response::from_data(gz(b"not the tile it should be")),
                    Some(b) => tiny_http::Response::from_data(b),
                    None => tiny_http::Response::from_data(Vec::new()).with_status_code(404),
                };
                let _ = req.respond(resp);
            }
        });
        s
    }

    fn base(&self) -> String {
        format!("http://127.0.0.1:{}/", self.port)
    }

    fn publish_routing(&self, build: &str) {
        let mut files = self.files.lock().unwrap();
        let mut lines = Vec::new();
        for p in ROUTING_TILES {
            let raw: Vec<u8> = format!("{build} {p} ").bytes().cycle().take(1000).collect();
            let z = gz(&raw);
            lines.push(format!("{p}\t{}\t{}\t{}", raw.len(), hex(&raw), z.len()));
            files.insert(format!("/routing/{build}/{p}.gph.gz"), z);
        }
        lines.sort();
        let index = gz(format!("{}\n", lines.join("\n")).as_bytes());
        let current = json!({"format": 1, "build": build, "index": format!("{build}/index.tsv.gz"), "index_sha256": hex(&index)});
        files.insert(format!("/routing/{build}/index.tsv.gz"), index);
        files.insert("/routing/current.json".into(), current.to_string().into_bytes());
    }

    /// Publishes places build `build`: the fixture's tiles, its common file, the index, then current.json.
    fn publish_places(&self, build: &str) {
        let mut lines = Vec::new();
        let mut put = Vec::new();
        for t in fixture_tiles() {
            let f = self.scratch.join(format!("{build}-{t}.sqlite"));
            write_fixture_shard(&f, t, build);
            let raw = std::fs::read(&f).unwrap();
            let z = gz(&raw);
            let path = tile_path_l1(t);
            lines.push(format!("{path}\t{}\t{}\t{}", raw.len(), hex(&raw), z.len()));
            put.push((format!("/places/{build}/{path}.sqlite.gz"), z));
        }
        let f = self.scratch.join(format!("{build}-common.sqlite"));
        write_fixture_common(&f, build);
        let common = std::fs::read(&f).unwrap();
        let common_gz = gz(&common);
        lines.sort();
        let index = gz(format!("{}\n", lines.join("\n")).as_bytes());
        let current = json!({
            "format": 1, "component": "places", "tile_schema": 1, "build": build, "levels": [1], "tiles": lines.len(),
            "index": format!("{build}/index.tsv.gz"), "index_sha256": hex(&index),
            "common": format!("{build}/common.sqlite.gz"), "common_sha256": hex(&common), "common_bytes": common.len(), "common_gz_bytes": common_gz.len(),
        });
        let mut files = self.files.lock().unwrap();
        for (k, v) in put {
            files.insert(k, v);
        }
        files.insert(format!("/places/{build}/common.sqlite.gz"), common_gz);
        files.insert(format!("/places/{build}/index.tsv.gz"), index);
        files.insert("/places/current.json".into(), current.to_string().into_bytes());
    }

    fn places_gz(&self, build: &str, path: &str) -> u64 {
        self.files.lock().unwrap()[&format!("/places/{build}/{path}.sqlite.gz")].len() as u64
    }

    fn advertise_landmarks(&self, path: &str, raw: &[u8], served: Option<Vec<u8>>) {
        let mut files = self.files.lock().unwrap();
        let manifest = files.get_mut("/places/current.json").unwrap();
        let mut value: Value = serde_json::from_slice(manifest).unwrap();
        value["landmark_places"] = json!(path);
        value["landmark_places_sha256"] = json!(hex(raw));
        *manifest = serde_json::to_vec(&value).unwrap();
        if let Some(body) = served {
            files.insert(format!("/places/{path}"), body);
        }
    }

    fn common_gz(&self, build: &str) -> u64 {
        self.files.lock().unwrap()[&format!("/places/{build}/common.sqlite.gz")].len() as u64
    }

    fn damage_places(&self, build: &str, path: &str, times: usize) {
        self.damaged.lock().unwrap().insert(format!("/places/{build}/{path}.sqlite.gz"), times);
    }

    fn hits_of(&self, url: &str) -> usize {
        self.hits.lock().unwrap().iter().filter(|u| *u == url).count()
    }

    fn total(&self) -> usize {
        self.hits.lock().unwrap().len()
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.scratch);
    }
}

struct Tmp(PathBuf);

impl Tmp {
    fn new(name: &str) -> Tmp {
        let d = std::env::temp_dir().join(format!("cache-regions-places-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        Tmp(d)
    }
}

impl Drop for Tmp {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn engine(dir: &Path, srv: &Server, extra: Value) -> Regions {
    let mut cfg = json!({
        "dir": dir, "base_url": format!("{}routing/", srv.base()), "places_base_url": format!("{}places", srv.base()), "reserve_bytes": 0,
    });
    for (k, v) in extra.as_object().unwrap() {
        cfg[k] = v.clone();
    }
    let cfg: Config = serde_json::from_value(cfg).unwrap();
    Regions::open(cfg).unwrap()
}

fn call(e: &Regions, m: &str, a: Value) -> Value {
    e.call(m, &a).unwrap_or_else(|err| panic!("{m}: {} ({})", err.message, err.code))
}

fn wait(what: &str, secs: u64, mut ok: impl FnMut() -> bool) {
    for _ in 0..secs * 20 {
        if ok() {
            return;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    panic!("timed out waiting for {what}");
}

fn region(e: &Regions, id: &str) -> Value {
    let s = call(e, "status", json!({}));
    s["regions"].as_array().unwrap().iter().find(|r| r["id"] == id).cloned().unwrap_or(Value::Null)
}

fn wait_state(e: &Regions, id: &str, state: &str) {
    wait(&format!("{id} {state}"), 20, || region(e, id)["state"] == state);
}

/// The places tiles merged in, as the database says.
fn merged_tiles(e: &Regions) -> Vec<String> {
    let Some(db) = e.places_db() else { return Vec::new() };
    let c = rusqlite_open(&db);
    let mut v: Vec<String> = cache_places::merged::tiles(&c).unwrap().into_iter().map(tile_path_l1).collect();
    v.sort();
    v
}

fn rusqlite_open(p: &Path) -> rusqlite::Connection {
    rusqlite::Connection::open_with_flags(p, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap()
}

#[test]
fn a_places_region_downloads_with_an_unavailable_optional_landmark_file() {
    let srv = Server::start("optional-landmark");
    srv.publish_places("p1");
    let path = "p1/landmark-places.tsv";
    srv.advertise_landmarks(path, b"missing", None);
    let t = Tmp::new("optional-landmark");
    let e = engine(&t.0, &srv, json!({}));
    call(&e, "add", json!({"id":"a","geometry":region_a(),"parts":["places"]}));
    wait_state(&e, "a", "ready");
    assert_eq!(merged_tiles(&e), vec![burley()]);
    assert!(!t.0.join("places").join(path).exists());
}

#[test]
fn landmark_download_checks_the_unpacked_bytes_and_follows_the_active_build() {
    let srv = Server::start("download-landmarks");
    srv.publish_places("p1");
    let first = b"place_id\tday\tnight\tphrase\tbrand\nosm:n1\t3\t2\tthe church\t\n";
    let next = b"place_id\tday\tnight\tphrase\tbrand\nosm:n2\t3\t2\tthe bank\t\n";
    let path = "p1/landmark-places.tsv.gz";
    srv.advertise_landmarks(path, first, Some(gz(first)));
    let t = Tmp::new("download-landmarks");
    let e = engine(&t.0, &srv, json!({}));
    call(&e, "add", json!({"id":"a","geometry":region_a(),"parts":["places"]}));
    wait_state(&e, "a", "ready");
    let p = PackSet::new(vec![], Some(t.0.join("places")));
    let active = || p.landmark_file().unwrap();
    assert_eq!(active().get("osm:n1").unwrap().phrase, "the church");
    let places = json!({"component": "places"});
    call(&e, "check_update", places.clone());
    assert_eq!(srv.hits_of(&format!("/places/{path}")), 1, "verified bytes are reused");

    srv.publish_places("p2");
    let path = "p2/landmark-places.tsv";
    srv.advertise_landmarks(path, next, Some(first.to_vec()));
    call(&e, "check_update", places.clone());
    let err = e.call("update", &places).unwrap_err();
    assert_eq!(err.code, "bad_response");
    assert!(err.message.contains("checksum"));
    assert!(!t.0.join("places").join(path).exists());
    assert!(active().get("osm:n1").is_some(), "the failed update leaves p1 active");
    srv.advertise_landmarks(path, next, Some(next.to_vec()));
    call(&e, "update", places.clone());
    wait("p2 active", 20, || call(&e, "status", json!({}))["places"]["build"] == "p2");
    assert_eq!(active().get("osm:n2").unwrap().phrase, "the bank");
    assert!(active().get("osm:n1").is_none());

    srv.publish_places("p3");
    call(&e, "check_update", places.clone());
    call(&e, "update", places.clone());
    wait("p3 active", 20, || call(&e, "status", json!({}))["places"]["build"] == "p3");
    assert!(p.landmark_file().is_none(), "a build without the field uses the kind table");
    srv.advertise_landmarks("p3/landmark-places.tsv", first, Some(first.to_vec()));
    call(&e, "check_update", places.clone());
    call(&e, "update", places.clone());
    assert!(active().get("osm:n1").is_some(), "a phone already on p3 can acquire its sidecar");
    srv.publish_places("p3");
    call(&e, "check_update", places.clone());
    call(&e, "update", places);
    assert!(p.landmark_file().is_none(), "a manifest rollback clears this build's downloaded overrides");
}

#[test]
fn installed_directions_acquire_and_replace_landmarks_without_downloading_tiles() {
    let srv = Server::start("directions-sidecar");
    srv.publish_routing("r1");
    srv.publish_places("p1"); // The original manifest had no voice sidecar.
    let t = Tmp::new("directions-sidecar");
    let e = engine(&t.0, &srv, json!({}));
    call(&e, "add", json!({"id":"a", "geometry":region_a(), "parts":["routing", "places"]}));
    wait_state(&e, "a", "ready");
    let counts = |e: &Regions| {
        let r = region(e, "a");
        (r["parts"]["routing"]["done_tiles"].clone(), r["parts"]["places"]["done_tiles"].clone())
    };
    let installed = counts(&e);
    drop(e);

    let path = "p1/landmark-places.tsv";
    let local = t.0.join("places").join(path);
    let places = json!({"component":"places"});
    let e = engine(&t.0, &srv, json!({}));
    for contents in ["first version", "second version with changed bytes"] {
        let bytes = contents.as_bytes();
        let previous = std::fs::read(&local).ok();
        srv.advertise_landmarks(path, bytes, Some(bytes.to_vec()));
        srv.hits.lock().unwrap().clear();
        let offer = call(&e, "check_update", places.clone());
        assert_eq!(offer["update"], json!({"build":"p1", "download_bytes":bytes.len()}));
        assert_eq!(std::fs::read(&local).ok(), previous, "discovery leaves the current package intact");
        let plan = call(&e, "plan", json!({"geometry":region_a()}));
        assert_eq!(plan["parts"]["places"]["download_bytes"], bytes.len());
        assert_eq!(plan["parts"]["routing"]["download_bytes"], 0);

        call(&e, "set_policy", json!({"network":false}));
        assert!(e.call("update", &places).is_err());
        assert_eq!(std::fs::read(&local).ok(), previous);
        call(&e, "set_policy", json!({"network":true}));
        call(&e, "update", places.clone());
        assert_eq!(std::fs::read(&local).unwrap(), bytes);
        assert_eq!(counts(&e), installed);
        assert!(call(&e, "check_update", places.clone())["update"].is_null());
        let another = call(&e, "plan", json!({"geometry":region_a()}));
        assert_eq!(another["parts"]["places"]["download_bytes"], 0, "overlapping directions share the installed file");
        assert_eq!(another["parts"]["places"]["bytes"], region(&e, "a")["parts"]["places"]["bytes"]);
        let hits = srv.hits.lock().unwrap();
        assert!(hits.iter().all(|url| url.ends_with("/current.json") || url.ends_with(path)), "{hits:?}");
    }
    let previous = std::fs::read(&local).unwrap();
    srv.advertise_landmarks("p1/absent.tsv", b"not yet available", None);
    assert!(call(&e, "check_update", places.clone())["update"].is_object());
    assert!(e.call("update", &places).is_err());
    assert_eq!(std::fs::read(&local).unwrap(), previous);
    assert!(call(&e, "status", json!({}))["updates"]["places"].is_object(), "the failed transfer is still due");
}

#[test]
fn installed_regions_acquire_verified_landmark_kinds_once_without_refetching_tiles() {
    let srv = Server::start("landmark-kinds");
    srv.publish_routing("r1");
    srv.publish_places("p1");
    let t = Tmp::new("landmark-kinds");
    let legacy = engine(&t.0, &srv, json!({}));
    call(&legacy, "add", json!({"id":"a", "geometry":region_a(), "parts":["routing", "places"]}));
    wait_state(&legacy, "a", "ready");
    drop(legacy);

    let rows = include_bytes!("../../cache_navigate/data/kind-table.tsv");
    let path = "/shared/kind-table.tsv";
    let cfg = json!({"landmark_kinds":{"url":format!("{}shared/kind-table.tsv", srv.base()), "bytes":rows.len(), "sha256":hex(rows)}});
    let e = engine(&t.0, &srv, cfg.clone());
    srv.hits.lock().unwrap().clear();
    let places = json!({"component":"places"});
    let installed = t.0.join("places").join(cache_places::voice::LANDMARK_KINDS_FILE);
    let missing_bytes = |e: &Regions| call(e, "status", json!({}))["places"]["kind_table_download_bytes"].as_u64().unwrap();
    assert_eq!(missing_bytes(&e), rows.len() as u64);
    std::fs::write(&installed, vec![0; rows.len()]).unwrap();
    assert_eq!(missing_bytes(&e), rows.len() as u64, "size alone is insufficient");
    std::fs::write(&installed, b"previous version").unwrap();
    assert_eq!(call(&e, "check_update", places.clone())["update"]["download_bytes"], rows.len());
    let plan = call(&e, "plan", json!({"geometry":region_a()}));
    assert_eq!(plan["parts"]["places"]["shared_download_bytes"], rows.len());
    srv.files.lock().unwrap().insert(path.into(), vec![0; rows.len()]);
    assert_eq!(e.call("update", &places).unwrap_err().code, "bad_response");
    assert_eq!(std::fs::read(&installed).unwrap(), b"previous version");
    srv.files.lock().unwrap().insert(path.into(), rows.to_vec());
    call(&e, "update", places.clone());
    assert_eq!(std::fs::read(&installed).unwrap(), rows.as_slice());
    assert_eq!(missing_bytes(&e), 0, "a verified table is reusable");
    assert!(srv.hits.lock().unwrap().iter().all(|url| url.ends_with("/current.json") || url == path));
    drop(e);
    let e = engine(&t.0, &srv, cfg);
    assert!(call(&e, "check_update", places)["update"].is_null(), "reopening keeps the verified shared file");
    assert_eq!(call(&e, "plan", json!({"geometry":region_a()}))["parts"]["places"]["shared_download_bytes"], 0);
    call(&e, "add", json!({"id":"b","geometry":region_b(),"parts":["routing","places"]}));
    assert_eq!(srv.hits_of(path), 2, "one failed transfer and one good copy serve both regions");
}

#[test]
fn plan_and_add_with_both_parts_then_search_the_merged_database() {
    let srv = Server::start("add");
    srv.publish_routing("r1");
    srv.publish_places("p1");
    let t = Tmp::new("add");
    let e = engine(&t.0, &srv, json!({}));
    let st = call(&e, "status", json!({}));
    assert_eq!(st["places"], json!({"build": null, "db": null, "tiles": 0, "generation": 0, "stream": {"tiles": 0, "bytes": 0, "cap": 536870912}, "update": null}));
    assert_eq!(st["updates"], json!({"routing": null, "places": null}));

    let plan = call(&e, "plan", json!({"id": "a", "name": "Burley", "geometry": region_a()}));
    let places_dl = srv.places_gz("p1", &burley()) + srv.common_gz("p1");
    assert_eq!(plan["tiles"], 3, "the top-level fields are routing's");
    assert_eq!(plan["parts"]["routing"]["tiles"], 3);
    assert_eq!(plan["parts"]["places"]["tiles"], 1);
    assert_eq!(plan["parts"]["places"]["download_bytes"], places_dl, "the tile and the common file");
    assert_eq!(plan["parts"]["places"]["shared_tiles"], 0);
    // Only one part asked for: only it.
    let only = call(&e, "plan", json!({"geometry": region_a(), "parts": ["places"]}));
    assert!(only["parts"].get("routing").is_none() && only["parts"]["places"]["tiles"] == 1, "{only}");
    assert_eq!(e.call("plan", &json!({"geometry": region_a(), "parts": ["maps"]})).unwrap_err().code, "bad_json");
    assert!(e.places_db().is_none(), "a plan sets nothing up");

    let added = call(&e, "add", json!({"id": "a", "name": "Burley", "geometry": region_a()}));
    assert_eq!(added["tiles"], 3);
    assert_eq!(added["parts"]["places"]["tiles"], 1);
    wait_state(&e, "a", "ready");
    let r = region(&e, "a");
    assert_eq!(r["parts"]["routing"]["state"], "ready");
    assert_eq!(r["parts"]["places"]["state"], "ready");
    assert_eq!(r["parts"]["places"]["done_tiles"], 1);
    let st = call(&e, "status", json!({}));
    assert_eq!(st["places"]["build"], "p1");
    assert_eq!(st["places"]["tiles"], 1);
    assert!(st["places"]["generation"].as_u64().unwrap() >= 2, "set up and one merge");
    assert_eq!(merged_tiles(&e), vec![burley()]);
    let db = e.places_db().unwrap();
    assert_eq!(db, t.0.join("places").join("p1.sqlite"));
    assert_eq!(st["places"]["db"], &*db.to_string_lossy());
    assert_eq!(std::fs::read_to_string(t.0.join("places").join("CURRENT")).unwrap(), "p1");
    assert!(t.0.join("places").join("p1").join("common.sqlite").is_file());
    assert!(t.0.join("places").join("index").join("p1.tsv").is_file());
    assert_eq!(srv.hits_of(&format!("/places/p1/{}.sqlite.gz", burley())), 1);

    // The readers find it from the folder alone, and it is the region's.
    let set = PackSet::new(vec![], e.places_dir());
    let packs = set.current();
    assert_eq!(packs.len(), 1);
    assert_eq!(packs[0].meta.region_name, "Burley");
    assert!(packs[0].covers(BURLEY.0, BURLEY.1) && !packs[0].covers(STANLEY.0, STANLEY.1));
    assert_eq!(packs[0].category("pharmacy").unwrap().place_count, 3);

    // Added again with places only: it keeps routing (parts only ever grow).
    let again = call(&e, "add", json!({"id": "a", "name": "Burley", "geometry": region_a(), "parts": ["places"]}));
    assert!(again["parts"].get("routing").is_some(), "{again}");
    assert_eq!(again["parts"]["places"]["download_bytes"], 0);
}

#[test]
fn regions_share_places_tiles_and_removing_one_keeps_the_others() {
    let srv = Server::start("share");
    srv.publish_routing("r1");
    srv.publish_places("p1");
    let t = Tmp::new("share");
    let e = engine(&t.0, &srv, json!({}));
    call(&e, "add", json!({"id": "a", "name": "A", "geometry": region_a()}));
    let plan = call(&e, "plan", json!({"geometry": region_b()}));
    wait_state(&e, "a", "ready");
    let plan_after = call(&e, "plan", json!({"geometry": region_b()}));
    assert_eq!(plan["parts"]["places"]["tiles"], 2);
    assert_eq!(plan_after["parts"]["places"]["shared_tiles"], 1);
    assert_eq!(plan_after["parts"]["places"]["download_bytes"], srv.places_gz("p1", &burley_east()), "one tile, no common file");
    call(&e, "add", json!({"id": "b", "name": "B", "geometry": region_b()}));
    wait_state(&e, "b", "ready");
    assert_eq!(merged_tiles(&e), vec![burley(), burley_east()]);
    assert_eq!(srv.hits_of(&format!("/places/p1/{}.sqlite.gz", burley())), 1, "a shared tile is fetched once");
    let set = PackSet::new(vec![], e.places_dir());
    assert_eq!(set.current()[0].meta.region_name, "A, B");

    let gone = call(&e, "remove", json!({"id": "b"}));
    assert_eq!(gone["parts"]["places"], json!({"deleted_tiles": 1}));
    assert_eq!(gone["deleted_tiles"], gone["parts"]["routing"]["deleted_tiles"].as_u64().unwrap() + 1);
    assert_eq!(merged_tiles(&e), vec![burley()]);
    assert_eq!(set.current()[0].meta.region_name, "A");
    let gone = call(&e, "remove", json!({"id": "a"}));
    assert_eq!(gone["parts"]["places"], json!({"deleted_tiles": 1}));
    assert!(merged_tiles(&e).is_empty());
    assert_eq!(call(&e, "status", json!({}))["places"]["tiles"], 0);
}

#[test]
fn a_search_streams_its_tiles_and_the_cap_evicts_only_stream_tiles() {
    let srv = Server::start("stream");
    srv.publish_routing("r1");
    srv.publish_places("p1");
    let t = Tmp::new("stream");
    let e = engine(&t.0, &srv, json!({"places_stream_cap_bytes": 1}));
    // A fresh device online with nothing downloaded: the first search sets up the newest build and fetches its tiles.
    let s = call(&e, "stream", json!({"component": "places", "points": [[STANLEY.0, STANLEY.1]], "timeout_ms": 10000}));
    let stanley_tiles = s["fetched"].as_u64().unwrap();
    assert!(stanley_tiles >= 2, "{s}");
    assert_eq!(s["pending"], 0);
    assert_eq!(s["missing"], 0);
    assert_eq!(s["ok"], true);
    let st = call(&e, "status", json!({}));
    assert_eq!(st["places"]["build"], "p1");
    assert_eq!(st["places"]["stream"]["tiles"], stanley_tiles, "the search's own tiles stay over the cap");
    assert!(merged_tiles(&e).contains(&tile_path_l1(tile_id_l1(STANLEY.0, STANLEY.1))));
    assert_eq!(call(&e, "stream", json!({"component": "places", "points": [[STANLEY.0, STANLEY.1]]}))["fetched"], 0, "already here");

    call(&e, "add", json!({"id": "a", "geometry": region_a()}));
    wait_state(&e, "a", "ready");
    // Another search: its tiles come, the earlier search's go (over the cap); the region's stays.
    let s = e.prepare_places(TWIN_FALLS.0, TWIN_FALLS.1, Duration::from_secs(10));
    assert!(s.ok && s.fetched >= 1, "{s:?}");
    let have = merged_tiles(&e);
    assert!(have.contains(&burley()), "{have:?}");
    assert!(have.contains(&tile_path_l1(tile_id_l1(TWIN_FALLS.0, TWIN_FALLS.1))), "{have:?}");
    assert!(!have.contains(&tile_path_l1(tile_id_l1(STANLEY.0, STANLEY.1))), "evicted: {have:?}");
    assert_eq!(call(&e, "status", json!({}))["places"]["stream"]["tiles"], s.fetched);
    assert!(e.places_generation() > 0);

    // Offline: at once, nothing fetched, and what is missing is counted.
    call(&e, "set_policy", json!({"network": false}));
    let before = srv.total();
    let s = call(&e, "stream", json!({"component": "places", "points": [[STANLEY.0, STANLEY.1]]}));
    assert_eq!(s["ok"], false);
    assert_eq!(s["fetched"], 0);
    assert!(s["missing"].as_u64().unwrap() >= 1, "{s}");
    assert_eq!(srv.total(), before);
}

#[test]
fn a_places_update_fills_the_new_build_beside_the_old_and_switches_through_current() {
    let srv = Server::start("update");
    srv.publish_routing("r1");
    srv.publish_places("p1");
    let t = Tmp::new("update");
    let e = engine(&t.0, &srv, json!({}));
    call(&e, "add", json!({"id": "a", "geometry": region_a()}));
    wait_state(&e, "a", "ready");
    assert_eq!(call(&e, "check_update", json!({"component": "places"})), json!({"build": "p1", "update": null}));

    srv.publish_places("p2");
    srv.damage_places("p2", &burley(), 100);
    let left = srv.places_gz("p2", &burley()) + srv.common_gz("p2");
    let both = call(&e, "check_update", json!({}));
    assert_eq!(both["update"], Value::Null, "routing has no update");
    assert_eq!(both["places"], json!({"build": "p2", "update": {"build": "p2", "download_bytes": left}}));
    assert_eq!(call(&e, "status", json!({}))["updates"]["places"], json!({"build": "p2", "download_bytes": left, "downloading": false}));
    let u = call(&e, "update", json!({"component": "places"}));
    assert_eq!(u["build"], "p2");
    wait("the places part to fail", 20, || region(&e, "a")["parts"]["places"]["state"] == "failed");
    // The new build is not complete: searches stay on p1.
    assert_eq!(std::fs::read_to_string(t.0.join("places").join("CURRENT")).unwrap(), "p1");
    assert_eq!(e.places_db().unwrap(), t.0.join("places").join("p1.sqlite"));
    assert!(t.0.join("places").join("p2.sqlite").is_file(), "built beside it");
    assert_eq!(region(&e, "a")["parts"]["routing"]["state"], "ready", "routing is not affected");

    srv.damage_places("p2", &burley(), 0);
    call(&e, "add", json!({"id": "a", "geometry": region_a()}));
    wait("the switch to p2", 20, || call(&e, "status", json!({}))["places"]["build"] == "p2");
    wait_state(&e, "a", "ready");
    assert_eq!(std::fs::read_to_string(t.0.join("places").join("CURRENT")).unwrap(), "p2");
    assert_eq!(merged_tiles(&e), vec![burley()]);
    let st = call(&e, "status", json!({}));
    assert_eq!(st["places"]["update"], Value::Null);
    assert!(!t.0.join("places").join("p1.sqlite").exists(), "the old database goes");
    assert!(!t.0.join("places").join("p1").exists());
    assert!(!t.0.join("places").join("index").join("p1.tsv").exists());
    let set = PackSet::new(vec![], e.places_dir());
    assert!(set.current()[0].path.ends_with("p2.sqlite"));
}

#[test]
fn a_failing_places_tile_fails_only_the_places_part() {
    let srv = Server::start("fail");
    srv.publish_routing("r1");
    srv.publish_places("p1");
    srv.damage_places("p1", &burley(), 100);
    let t = Tmp::new("fail");
    let e = engine(&t.0, &srv, json!({}));
    call(&e, "add", json!({"id": "a", "geometry": region_a()}));
    wait_state(&e, "a", "failed");
    wait("routing", 20, || region(&e, "a")["parts"]["routing"]["state"] == "ready");
    let r = region(&e, "a");
    assert_eq!(r["parts"]["places"]["state"], "failed");
    assert!(r["parts"]["places"]["error"].as_str().unwrap().contains(&burley()), "{r}");
    assert_eq!(r["error"], Value::Null, "routing's error");
    assert_eq!(srv.hits_of(&format!("/places/p1/{}.sqlite.gz", burley())), 4);
    assert!(merged_tiles(&e).is_empty());
    // Added again once the server is right: tried again.
    srv.damage_places("p1", &burley(), 0);
    call(&e, "add", json!({"id": "a", "geometry": region_a()}));
    wait_state(&e, "a", "ready");
}

#[test]
fn a_tile_cut_off_between_download_and_merge_is_fetched_again() {
    let srv = Server::start("crash");
    srv.publish_routing("r1");
    srv.publish_places("p1");
    let t = Tmp::new("crash");
    {
        let e = engine(&t.0, &srv, json!({}));
        call(&e, "plan", json!({"geometry": region_a()}));
        call(&e, "set_policy", json!({"network": false}));
        // Offline with no places build yet: the region is recorded and its places wait for the network.
        let added = call(&e, "add", json!({"id": "a", "geometry": region_a()}));
        assert_eq!(added["parts"]["places"]["code"], "offline", "{added}");
        wait("paused", 20, || region(&e, "a")["parts"]["places"]["state"] == "paused");
    }
    let junk = t.0.join("places").join(".incoming").join("p1").join(format!("{}.sqlite", burley()));
    std::fs::create_dir_all(junk.parent().unwrap()).unwrap();
    std::fs::write(&junk, b"half a tile").unwrap();
    let e = engine(&t.0, &srv, json!({}));
    assert!(!junk.exists(), "cleared on open");
    wait_state(&e, "a", "ready");
    assert_eq!(merged_tiles(&e), vec![burley()]);
}

#[test]
fn an_old_regions_database_is_routing_only_and_keeps_working() {
    let srv = Server::start("migrate");
    srv.publish_routing("r1");
    srv.publish_places("p1");
    let t = Tmp::new("migrate");
    std::fs::create_dir_all(&t.0).unwrap();
    {
        // The layout before places, with one region and its tiles of r1.
        let c = rusqlite::Connection::open(t.0.join("regions.sqlite")).unwrap();
        c.execute_batch(
            "CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
             CREATE TABLE regions(id TEXT PRIMARY KEY, name TEXT NOT NULL, geometry TEXT NOT NULL, added INTEGER NOT NULL, error TEXT);
             CREATE TABLE region_tiles(region TEXT NOT NULL, build TEXT NOT NULL, path TEXT NOT NULL, bytes INTEGER NOT NULL,
                                       sha256 TEXT NOT NULL, gz INTEGER NOT NULL, PRIMARY KEY(region, build, path));
             CREATE TABLE stream(build TEXT NOT NULL, path TEXT NOT NULL, bytes INTEGER NOT NULL, last_used INTEGER NOT NULL, PRIMARY KEY(build, path));
             INSERT INTO meta VALUES ('build', 'r1');",
        )
        .unwrap();
        c.execute("INSERT INTO regions VALUES ('a', 'Burley', ?1, 1, NULL)", [region_a().to_string()]).unwrap();
        let idx = srv.files.lock().unwrap()["/routing/r1/index.tsv.gz"].clone();
        let mut text = String::new();
        std::io::Read::read_to_string(&mut flate2::read::GzDecoder::new(&idx[..]), &mut text).unwrap();
        // An old device has the build's index too, as it was kept when fetched.
        std::fs::create_dir_all(t.0.join("index")).unwrap();
        std::fs::write(t.0.join("index").join("r1.tsv"), &text).unwrap();
        for line in text.lines() {
            let f: Vec<&str> = line.split('\t').collect();
            c.execute("INSERT INTO region_tiles VALUES ('a', 'r1', ?1, ?2, ?3, ?4)", rusqlite::params![f[0], f[1].parse::<i64>().unwrap(), f[2], f[3].parse::<i64>().unwrap()]).unwrap();
        }
        c.execute("INSERT INTO stream VALUES ('r1', '2/000/763/465', 1000, 5)", []).unwrap();
    }
    let e = engine(&t.0, &srv, json!({}));
    wait_state(&e, "a", "ready");
    let r = region(&e, "a");
    assert_eq!(r["parts"].as_object().unwrap().keys().collect::<Vec<_>>(), ["routing"]);
    assert_eq!(r["tiles"], 3);
    assert!(e.places_db().is_none(), "nothing asked for places");
    drop(e);
    let c = rusqlite::Connection::open(t.0.join("regions.sqlite")).unwrap();
    let n = |sql: &str| c.query_row(sql, [], |r| r.get::<_, i64>(0)).unwrap();
    assert_eq!(n("SELECT COUNT(*) FROM sqlite_master WHERE name IN ('region_tiles', 'stream')"), 0);
    assert_eq!(n("SELECT COUNT(*) FROM region_tiles2 WHERE component = 'routing'"), 3);
    assert_eq!(n("SELECT COUNT(*) FROM stream2 WHERE component = 'routing'"), 1);
    let parts: String = c.query_row("SELECT parts FROM regions WHERE id = 'a'", [], |r| r.get(0)).unwrap();
    assert_eq!(parts, r#"["routing"]"#);
    drop(c);
    // Places offered later: the region gains its places part.
    let e = engine(&t.0, &srv, json!({}));
    call(&e, "add", json!({"id": "a", "name": "Burley", "geometry": region_a(), "parts": ["places"]}));
    wait_state(&e, "a", "ready");
    assert_eq!(region(&e, "a")["parts"].as_object().unwrap().len(), 2);
    assert_eq!(merged_tiles(&e), vec![burley()]);
}

#[test]
fn without_places_base_url_there_is_no_places_part() {
    let srv = Server::start("off");
    srv.publish_routing("r1");
    let t = Tmp::new("off");
    let cfg: Config = serde_json::from_value(json!({"dir": t.0, "base_url": format!("{}routing/", srv.base()), "reserve_bytes": 0})).unwrap();
    let e = Regions::open(cfg).unwrap();
    let st = call(&e, "status", json!({}));
    assert!(st.get("places").is_none() && st.get("updates").is_none());
    assert!(call(&e, "plan", json!({"geometry": region_a()})).get("parts").is_none());
    assert_eq!(e.call("plan", &json!({"geometry": region_a(), "parts": ["places"]})).unwrap_err().code, "bad_json");
    assert_eq!(call(&e, "stream", json!({"component": "places", "points": [[BURLEY.0, BURLEY.1]]})), json!({"fetched": 0, "pending": 0, "missing": 0, "ok": false}));
    assert!(e.places_dir().is_none() && e.places_db().is_none());
    assert_eq!(cache_regions::DEFAULT_BASE_URL, "https://data.cached.info/routing/");
}

#[test]
fn offline_with_nothing_on_the_device_neither_part_plans() {
    let srv = Server::start("fresh");
    srv.publish_routing("r1");
    srv.publish_places("p1");
    let t = Tmp::new("fresh");
    let e = engine(&t.0, &srv, json!({}));
    call(&e, "set_policy", json!({"network": false}));
    assert_eq!(e.call("plan", &json!({"geometry": region_a()})).unwrap_err().code, "offline");
    assert_eq!(call(&e, "stream", json!({"component": "places", "points": [[BURLEY.0, BURLEY.1]]})), json!({"fetched": 0, "pending": 0, "missing": 0, "ok": false}));
    assert_eq!(srv.total(), 0);
    // Online, the places part alone can be planned even when routing cannot.
    call(&e, "set_policy", json!({"network": true}));
    srv.files.lock().unwrap().remove("/routing/current.json");
    let plan = call(&e, "plan", json!({"geometry": region_a()}));
    assert_eq!(plan["parts"]["routing"]["code"], "fetch_failed");
    assert_eq!(plan["parts"]["places"]["tiles"], 1);
}

// ---- the fetched indexes as syncable snapshots (kinds region-index and places-index) ----

fn copy_tree(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for e in std::fs::read_dir(from).unwrap().flatten() {
        let t = to.join(e.file_name());
        if e.path().is_dir() {
            copy_tree(&e.path(), &t);
        } else {
            std::fs::copy(e.path(), &t).unwrap();
        }
    }
}

/// The published snapshot folders of one source: `<ix>/<kind>/<build>/snap/*`.
fn snaps(ix: &Path, kind: &str, build: &str) -> Vec<PathBuf> {
    let mut v: Vec<PathBuf> = std::fs::read_dir(ix.join(kind).join(build).join("snap"))
        .map(|rd| rd.flatten().map(|e| e.path()).collect())
        .unwrap_or_default();
    v.sort();
    v
}

fn legacy(dir: &Path, places: bool, build: &str) -> PathBuf {
    let base = if places { dir.join("places") } else { dir.to_path_buf() };
    base.join("index").join(format!("{build}.tsv"))
}

fn index_location(e: &Regions, part: &str, build: &str) -> Value {
    let st = call(e, "status", json!({}));
    let list = st["indexes"][part].as_array().cloned().unwrap_or_default();
    list.iter().find(|i| i["source_id"] == build).cloned().unwrap_or(Value::Null)
}

fn compat_any(_: &cache_snapshot::Manifest) -> Result<(), String> {
    Ok(())
}

#[test]
fn a_fetched_index_is_stored_as_a_snapshot() {
    let srv = Server::start("snap-fetch");
    srv.publish_routing("r1");
    srv.publish_places("p1");
    let t = Tmp::new("snap-fetch");
    let ix = t.0.join("ix");
    for (kind, build) in [("region-index", "r1"), ("places-index", "p1")] {
        let stale = ix.join(kind).join(build).join(".build/fetch-2147483647-9");
        std::fs::create_dir_all(&stale).unwrap();
        std::fs::write(stale.join("index.tsv"), b"unfinished index").unwrap();
    }
    let e = engine(&t.0, &srv, json!({"indexes_dir": ix}));
    call(&e, "add", json!({"id": "a", "geometry": region_a()}));
    wait_state(&e, "a", "ready");

    for (kind, build, places) in [("region-index", "r1", false), ("places-index", "p1", true)] {
        let s = snaps(&ix, kind, build);
        assert_eq!(s.len(), 1, "{kind}");
        let m = cache_snapshot::verify(&s[0], kind, build, compat_any).unwrap();
        assert_eq!((m.kind.as_str(), m.source_id.as_str(), m.format), (kind, build, 1));
        assert_eq!(m.files.len(), 1);
        assert_eq!(m.files[0].path, "index.tsv");
        assert!(!s[0].join(".tantivy-meta.lock").exists(), "no Tantivy lock file in a tile index snapshot");
        assert_eq!(m.extra.get("tile_schema").and_then(Value::as_u64), if places { Some(1) } else { None });
        let gz_sha = hex(&srv.files.lock().unwrap()[&format!("/{}/{build}/index.tsv.gz", if places { "places" } else { "routing" })]);
        assert_eq!(m.extra["index_sha256"], gz_sha, "the server's checksum is recorded");
        assert!(!legacy(&t.0, places, build).exists(), "no copy in the old place");
        assert!(!ix.join(kind).join(build).join(".build").read_dir().map(|mut d| d.next().is_some()).unwrap_or(false), "no working folder left");
        let loc = index_location(&e, if places { "places" } else { "routing" }, build);
        assert_eq!((loc["kind"].as_str(), loc["location"].as_str()), (Some(kind), Some("snapshot")));
    }
}

#[test]
fn a_second_engine_with_no_network_and_a_copied_snapshot_plans_and_adds() {
    let srv = Server::start("snap-peer");
    srv.publish_routing("r1");
    srv.publish_places("p1");
    let t = Tmp::new("snap-peer");
    let ix = t.0.join("ix");
    {
        let e = engine(&t.0.join("dev1"), &srv, json!({"indexes_dir": ix}));
        call(&e, "add", json!({"id": "a", "geometry": region_a()}));
        wait_state(&e, "a", "ready");
    }
    // The peer: its own folders, no regions.sqlite, only the synced snapshots.
    let ix2 = t.0.join("ix2");
    copy_tree(&ix, &ix2);
    let e = engine(&t.0.join("dev2"), &srv, json!({"indexes_dir": ix2}));
    call(&e, "set_policy", json!({"network": false}));
    let before = srv.total();
    assert_eq!(index_location(&e, "routing", "r1"), Value::Null, "nothing is known about a build before it is used");
    let plan = call(&e, "plan", json!({"geometry": region_a()}));
    assert_eq!(plan["tiles"], 3);
    let added = call(&e, "add", json!({"id": "a", "geometry": region_a(), "parts": ["routing"]}));
    assert_eq!(added["tiles"], 3);
    assert_eq!(srv.total(), before, "nothing was fetched");
    assert_eq!(call(&e, "status", json!({}))["build"], "r1");
    assert_eq!(index_location(&e, "routing", "r1")["location"], "snapshot");
    assert!(!legacy(&t.0.join("dev2"), false, "r1").exists());
}

#[test]
fn a_legacy_index_is_sealed_into_a_snapshot_on_next_use() {
    let srv = Server::start("snap-legacy");
    srv.publish_routing("r1");
    srv.publish_places("p1");
    let t = Tmp::new("snap-legacy");
    let ix = t.0.join("ix");
    let bytes = {
        let e = engine(&t.0, &srv, json!({}));
        call(&e, "add", json!({"id": "a", "geometry": region_a()}));
        wait_state(&e, "a", "ready");
        assert_eq!(index_location(&e, "routing", "r1")["location"], "legacy");
        std::fs::read(legacy(&t.0, false, "r1")).unwrap()
    };
    assert!(legacy(&t.0, true, "p1").is_file() && snaps(&ix, "region-index", "r1").is_empty());
    let e = engine(&t.0, &srv, json!({"indexes_dir": ix}));
    call(&e, "plan", json!({"geometry": region_a()}));
    let p = call(&e, "plan", json!({"geometry": region_a(), "parts": ["places"]}));
    assert_eq!(p["parts"]["places"]["tiles"], 1);
    assert_eq!(srv.hits_of("/routing/r1/index.tsv.gz"), 1, "sealed from the file, not fetched again");
    let s = snaps(&ix, "region-index", "r1");
    assert_eq!(s.len(), 1);
    assert_eq!(std::fs::read(s[0].join("index.tsv")).unwrap(), bytes, "the same bytes, moved");
    assert!(!legacy(&t.0, false, "r1").exists(), "moved, not copied");
    assert_eq!(snaps(&ix, "places-index", "p1").len(), 1);
    assert!(!legacy(&t.0, true, "p1").exists());
    assert_eq!(index_location(&e, "routing", "r1")["location"], "snapshot");
    assert_eq!(index_location(&e, "places", "p1")["location"], "snapshot");
}

#[test]
fn opening_the_places_part_never_deletes_snapshots() {
    let srv = Server::start("snap-clean");
    srv.publish_routing("r1");
    srv.publish_places("p1");
    let t = Tmp::new("snap-clean");
    // The indexes folder is placed inside the places folder, the worst case for the open-time cleanup.
    let ix = t.0.join("places").join("indexes");
    {
        let e = engine(&t.0, &srv, json!({"indexes_dir": ix}));
        call(&e, "add", json!({"id": "a", "geometry": region_a()}));
        wait_state(&e, "a", "ready");
    }
    // A snapshot of a build this device does not keep, as a peer would have synced it in.
    let other = ix.join("places-index").join("p0");
    copy_tree(&ix.join("places-index").join("p1"), &other);
    let kept: Vec<PathBuf> = snaps(&ix, "places-index", "p1").into_iter().chain(snaps(&ix, "places-index", "p0")).chain(snaps(&ix, "region-index", "r1")).collect();
    assert_eq!(kept.len(), 3);
    // And a stray legacy index for a build that is not kept does go, as before.
    std::fs::create_dir_all(t.0.join("places").join("index")).unwrap();
    std::fs::write(legacy(&t.0, true, "old"), b"x").unwrap();
    drop(engine(&t.0, &srv, json!({"indexes_dir": ix})));
    for k in &kept {
        assert!(k.join("manifest.json").is_file() && k.join("index.tsv").is_file(), "{} survived", k.display());
    }
    assert!(!legacy(&t.0, true, "old").exists());
}

#[test]
fn a_half_copied_snapshot_is_ignored_and_the_index_is_fetched_again() {
    let srv = Server::start("snap-half");
    srv.publish_routing("r1");
    srv.publish_places("p1");
    let t = Tmp::new("snap-half");
    let ix = t.0.join("ix");
    {
        let e = engine(&t.0.join("dev1"), &srv, json!({"indexes_dir": ix}));
        call(&e, "add", json!({"id": "a", "geometry": region_a()}));
        wait_state(&e, "a", "ready");
    }
    for (name, drop_file) in [("no-manifest", "manifest.json"), ("no-file", "index.tsv")] {
        let ix2 = t.0.join(format!("ix-{name}"));
        copy_tree(&ix, &ix2);
        for (kind, build) in [("region-index", "r1"), ("places-index", "p1")] {
            std::fs::remove_file(snaps(&ix2, kind, build)[0].join(drop_file)).unwrap();
        }
        let e = engine(&t.0.join(format!("dev-{name}")), &srv, json!({"indexes_dir": ix2}));
        assert_eq!(index_location(&e, "routing", "r1"), Value::Null);
        // Offline the broken snapshot gives nothing (plan fails: no build is known), online the engine fetches.
        call(&e, "set_policy", json!({"network": false}));
        assert_eq!(e.call("plan", &json!({"geometry": region_a()})).unwrap_err().code, "offline", "{name}");
        call(&e, "set_policy", json!({"network": true}));
        let before = srv.hits_of("/routing/r1/index.tsv.gz");
        assert_eq!(call(&e, "plan", json!({"geometry": region_a()}))["tiles"], 3);
        assert_eq!(srv.hits_of("/routing/r1/index.tsv.gz"), before + 1, "{name}: fetched again");
        let good = snaps(&ix2, "region-index", "r1")
            .into_iter()
            .filter(|s| cache_snapshot::verify(s, "region-index", "r1", compat_any).is_ok())
            .count();
        assert_eq!(good, 1, "{name}: a complete snapshot now sits beside the broken one");
        assert_eq!(index_location(&e, "routing", "r1")["location"], "snapshot");
    }
}

#[test]
fn a_snapshot_of_another_publish_is_ignored_when_current_json_is_known() {
    let srv = Server::start("snap-sha");
    srv.publish_routing("r1");
    srv.publish_places("p1");
    let t = Tmp::new("snap-sha");
    let ix = t.0.join("ix");
    {
        let e = engine(&t.0.join("dev1"), &srv, json!({"indexes_dir": ix}));
        call(&e, "add", json!({"id": "a", "geometry": region_a()}));
        wait_state(&e, "a", "ready");
    }
    // A copy whose snapshots record a checksum the server's current.json does not name (a different publish of the build).
    let tamper = |ix: &Path| {
        for (kind, build) in [("region-index", "r1"), ("places-index", "p1")] {
            let m = snaps(ix, kind, build)[0].join("manifest.json");
            let mut v: Value = serde_json::from_slice(&std::fs::read(&m).unwrap()).unwrap();
            v["index_sha256"] = json!("0".repeat(64));
            std::fs::write(&m, serde_json::to_vec_pretty(&v).unwrap()).unwrap();
        }
    };
    let ix2 = t.0.join("ix2");
    copy_tree(&ix, &ix2);
    tamper(&ix2);

    // Online (current.json known): the mismatching snapshot is skipped, the index is fetched, a good snapshot is published,
    // and the synced-in one is not deleted.
    let e = engine(&t.0.join("dev2"), &srv, json!({"indexes_dir": ix2}));
    let before = srv.hits_of("/routing/r1/index.tsv.gz");
    let p_before = srv.hits_of("/places/p1/index.tsv.gz");
    assert_eq!(call(&e, "plan", json!({"geometry": region_a()}))["tiles"], 3);
    assert_eq!(srv.hits_of("/routing/r1/index.tsv.gz"), before + 1, "fetched, not trusted");
    let p = call(&e, "plan", json!({"geometry": region_a(), "parts": ["places"]}));
    assert_eq!(p["parts"]["places"]["tiles"], 1);
    assert_eq!(srv.hits_of("/places/p1/index.tsv.gz"), p_before + 1);
    for (kind, build) in [("region-index", "r1"), ("places-index", "p1")] {
        assert_eq!(snaps(&ix2, kind, build).len(), 2, "{kind}: the other publish's snapshot is kept");
    }
    drop(e);
    // The next start knows current.json from regions.sqlite: still the matching one, no new fetch.
    let e = engine(&t.0.join("dev2"), &srv, json!({"indexes_dir": ix2}));
    let hits = srv.hits_of("/routing/r1/index.tsv.gz");
    call(&e, "set_policy", json!({"network": false}));
    assert_eq!(call(&e, "plan", json!({"geometry": region_a()}))["tiles"], 3);
    assert_eq!(srv.hits_of("/routing/r1/index.tsv.gz"), hits);
    drop(e);

    // Offline with no current.json known: the verified manifest is trusted, as before.
    let ix3 = t.0.join("ix3");
    copy_tree(&ix, &ix3);
    tamper(&ix3);
    let e = engine(&t.0.join("dev3"), &srv, json!({"indexes_dir": ix3}));
    call(&e, "set_policy", json!({"network": false}));
    let before = srv.total();
    assert_eq!(call(&e, "plan", json!({"geometry": region_a()}))["tiles"], 3);
    assert_eq!(srv.total(), before);
}

#[test]
fn snapshots_this_version_cannot_read_are_removed_once_a_good_one_is_used_but_an_arriving_or_other_publish_one_stays() {
    let srv = Server::start("snap-unusable");
    srv.publish_routing("r1");
    srv.publish_places("p1");
    let t = Tmp::new("snap-unusable");
    let ix = t.0.join("ix");
    {
        let e = engine(&t.0.join("dev1"), &srv, json!({"indexes_dir": ix}));
        call(&e, "add", json!({"id": "a", "geometry": region_a()}));
        wait_state(&e, "a", "ready");
    }
    // As a peer on another version would have synced them in: an index of another format, places in another tile layout,
    // one still arriving (no manifest), and one of another publish of the build (its checksum differs).
    let goods: HashMap<&str, PathBuf> = [("region-index", "r1"), ("places-index", "p1")]
        .into_iter()
        .map(|(kind, build)| (kind, snaps(&ix, kind, build)[0].clone()))
        .collect();
    let planted = |kind: &str, build: &str, edit: &dyn Fn(&mut Value), name: &str, keep_manifest: bool| {
        let good = goods[kind].clone();
        let to = ix.join(kind).join(build).join("snap").join(name);
        copy_tree(&good, &to);
        if keep_manifest {
            let m = to.join("manifest.json");
            let mut v: Value = serde_json::from_slice(&std::fs::read(&m).unwrap()).unwrap();
            edit(&mut v);
            std::fs::write(&m, serde_json::to_vec_pretty(&v).unwrap()).unwrap();
        } else {
            std::fs::remove_file(to.join("manifest.json")).unwrap();
        }
    };
    planted("region-index", "r1", &|v| v["format"] = json!(99), "20250101T000000Z-oldfmt", true);
    planted("places-index", "p1", &|v| v["tile_schema"] = json!(99), "20250101T000000Z-oldlay", true);
    planted("region-index", "r1", &|_| {}, "20261101T000000Z-arriving", false);
    planted("region-index", "r1", &|v| v["index_sha256"] = json!("0".repeat(64)), "20250202T000000Z-otherpub", true);
    // a start that uses the snapshots (offline: from the verified, matching one)
    let e = engine(&t.0.join("dev2"), &srv, json!({"indexes_dir": ix}));
    call(&e, "plan", json!({"geometry": region_a(), "parts": ["routing", "places"]}));
    drop(e);
    let names = |kind: &str, build: &str| -> Vec<String> {
        snaps(&ix, kind, build).iter().map(|p| p.file_name().unwrap().to_string_lossy().into_owned()).collect()
    };
    let r = names("region-index", "r1");
    assert!(!r.contains(&"20250101T000000Z-oldfmt".to_string()), "another format goes: {r:?}");
    assert!(r.contains(&"20261101T000000Z-arriving".to_string()), "one still arriving stays: {r:?}");
    assert!(r.contains(&"20250202T000000Z-otherpub".to_string()), "another publish's snapshot stays: {r:?}");
    assert!(!names("places-index", "p1").contains(&"20250101T000000Z-oldlay".to_string()), "another tile layout goes");
    let rejected: Vec<Value> = serde_json::from_slice(&std::fs::read(ix.join(".local").join("rejected.json")).unwrap()).unwrap();
    let ids: Vec<(&str, &str)> =
        rejected.iter().map(|v| (v["kind"].as_str().unwrap(), v["build_id"].as_str().unwrap())).collect();
    assert!(ids.contains(&("region-index", "20250101T000000Z-oldfmt")), "{ids:?}");
    assert!(ids.contains(&("places-index", "20250101T000000Z-oldlay")), "{ids:?}");
    assert!(!ids.iter().any(|(_, b)| b.contains("arriving") || b.contains("otherpub")), "{ids:?}");
}
