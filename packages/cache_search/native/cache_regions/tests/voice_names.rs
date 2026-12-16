//! Loopback delivery tests using the two Idaho cells produced by voice_names pack.
use cache_regions::{geo, index::Current, Config, Regions};
use flate2::{read::GzDecoder, write::GzEncoder, Compression};
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{mpsc, Arc, Mutex};
use std::time::{Duration, Instant};

const BOISE: u64 = 47943;
const COEUR: u64 = 49383;
const BOISE_GZ: &[u8] =
    include_bytes!("fixtures/voice_names/74709723bb8b72707f8058ba6cfa16f9cb755697987c6bcb0e70ffbbfafea733.json.gz");
const COEUR_GZ: &[u8] =
    include_bytes!("fixtures/voice_names/b2d2cf7bb53a05721980e7a7171441c5a3878cba3c8b01033feb2004aa8993d5.json.gz");
const ROWS: &str = include_str!("fixtures/voice_names/index.tsv");
const COEUR_IPA: &str = "kˌɔːɹ dəlˈeɪn";
const CONFIG_SHA: &str = "9b91a652090ffa8a49e36569afa9acc8ead2b3a22a950e8e6ca11914f3e85d56";

fn hash(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

fn gzip(bytes: &[u8]) -> Vec<u8> {
    let mut out = GzEncoder::new(Vec::new(), Compression::default());
    out.write_all(bytes).unwrap();
    out.finish().unwrap()
}

fn unzip(bytes: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    GzDecoder::new(bytes).read_to_end(&mut out).unwrap();
    out
}

fn pack_row(cell: u64, gz: &[u8]) -> String {
    let raw = unzip(gz);
    format!("{cell}\t{}\t{}\t{}\t{}\n", raw.len(), hash(&raw), gz.len(), hash(gz))
}

fn packed(cell: u64, rows: Value) -> Vec<u8> {
    gzip(json!({"format":1, "cell":cell, "rows":rows}).to_string().as_bytes())
}

fn object_path(gz: &[u8]) -> String {
    format!("/voice-names/objects/{}.json.gz", hash(gz))
}

fn rect(w: f64, s: f64, e: f64, n: f64) -> Value {
    json!([[[w, s], [e, s], [e, n], [w, n], [w, s]]])
}

fn boise() -> Value {
    json!({"type":"Polygon", "coordinates":rect(-116.4, 43.4, -116.1, 43.9)})
}

fn both() -> Value {
    json!({"type":"MultiPolygon", "coordinates":[boise()["coordinates"], rect(-116.9, 47.4, -116.6, 47.9)]})
}

#[derive(Default)]
struct Feed {
    files: HashMap<String, Vec<u8>>,
    hits: Vec<String>,
    gates: HashMap<String, (mpsc::Sender<()>, mpsc::Receiver<()>)>,
}

struct Server {
    feed: Arc<Mutex<Feed>>,
    srv: Arc<tiny_http::Server>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl Server {
    fn new() -> Self {
        let srv = Arc::new(tiny_http::Server::http("127.0.0.1:0").unwrap());
        let feed = Arc::new(Mutex::new(Feed::default()));
        let (loopback, data) = (srv.clone(), feed.clone());
        let thread = std::thread::spawn(move || {
            for req in loopback.incoming_requests() {
                let path = req.url().to_string();
                let (body, gate) = {
                    let mut f = data.lock().unwrap();
                    f.hits.push(path.clone());
                    (f.files.get(&path).cloned(), f.gates.remove(&path))
                };
                let respond = move || {
                    let response = match body {
                        Some(bytes) => tiny_http::Response::from_data(bytes),
                        None => tiny_http::Response::from_data(Vec::new()).with_status_code(404),
                    };
                    let _ = req.respond(response);
                };
                if let Some((started, release)) = gate {
                    std::thread::spawn(move || {
                        let _ = started.send(());
                        let _ = release.recv_timeout(Duration::from_secs(10));
                        respond();
                    });
                } else {
                    respond();
                }
            }
        });
        Self {
            feed,
            srv,
            thread: Some(thread),
        }
    }

    fn roads(&self, build: &str) -> Value {
        let mut index = String::new();
        let mut f = self.feed.lock().unwrap();
        for cell in [BOISE, COEUR] {
            let path = geo::tile_path(1, cell);
            let raw = format!("{build} roads for {cell}");
            let gz = gzip(raw.as_bytes());
            index += &format!("{path}\t{}\t{}\t{}\n", raw.len(), hash(raw.as_bytes()), gz.len());
            f.files.insert(format!("/{build}/{path}.gph.gz"), gz);
        }
        let ix = gzip(index.as_bytes());
        let index = format!("{build}/index.tsv.gz");
        let current = json!({"format":1, "build":build, "index":index, "index_sha256":hash(&ix)});
        f.files.insert(format!("/{index}"), ix);
        drop(f);
        self.current(&current);
        current
    }

    fn write(&self, path: &str, bytes: Vec<u8>) {
        self.feed.lock().unwrap().files.insert(path.into(), bytes);
    }

    fn current(&self, current: &Value) {
        self.write("/current.json", current.to_string().into_bytes());
    }

    fn release(&self, roads: &Value, revision: &str, shards: &[(u64, &[u8])]) -> Value {
        let rows: String = shards
            .iter()
            .map(|&(cell, gz)| {
                self.write(&object_path(gz), gz.to_vec());
                pack_row(cell, gz)
            })
            .collect();
        self.release_rows(roads, revision, &rows, roads["index_sha256"].as_str().unwrap())
    }

    fn release_rows(&self, roads: &Value, rev: &str, rows: &str, road_digest: &str) -> Value {
        let build = roads["build"].as_str().unwrap();
        let raw = format!("# voice_names\t1\t{build}\t{road_digest}\n{rows}");
        let ix = gzip(raw.as_bytes());
        let path = format!("voice-names/{rev}/index.tsv.gz");
        self.write(&format!("/{path}"), ix.clone());
        let mut c = roads.clone();
        c["voice_names"] = json!({
            "format":1, "revision":rev, "voice":"en_US-joe-medium", "config_sha256":CONFIG_SHA,
            "espeak_data":"064bc504821f5721", "index":path, "index_sha256":hash(&ix), "gz_bytes":ix.len(), "bytes":raw.len(),
        });
        self.current(&c);
        c
    }

    fn baseline(&self, roads: &Value) -> Value {
        let original = [(BOISE, BOISE_GZ), (COEUR, COEUR_GZ)];
        assert_eq!(original.map(|(cell, gz)| pack_row(cell, gz)).join(""), ROWS);
        self.release(roads, "id-001", &original)
    }

    fn hits(&self, path: &str) -> usize {
        self.feed.lock().unwrap().hits.iter().filter(|p| *p == path).count()
    }

    fn count_names(&self) -> usize {
        self.feed
            .lock()
            .unwrap()
            .hits
            .iter()
            .filter(|p| p.starts_with("/voice-names/"))
            .count()
    }

    fn count_roads(&self) -> usize {
        self.feed
            .lock()
            .unwrap()
            .hits
            .iter()
            .filter(|p| p.ends_with(".gph.gz"))
            .count()
    }

    fn pause_response(&self, path: &str) -> (mpsc::Receiver<()>, mpsc::Sender<()>) {
        let (started_tx, started_rx) = mpsc::channel();
        let (release_tx, release_rx) = mpsc::channel();
        self.feed.lock().unwrap().gates.insert(path.into(), (started_tx, release_rx));
        (started_rx, release_tx)
    }

    fn open(&self, dir: &Path, enabled: bool) -> Regions {
        let mut cfg = json!({
            "dir":dir, "base_url":format!("http://{}/", self.srv.server_addr().to_ip().unwrap()), "reserve_bytes":0,
        });
        if enabled {
            cfg["voice_names"] =
                json!({"voice":"en_US-joe-medium", "config_sha256":CONFIG_SHA, "espeak_data":"064bc504821f5721"});
        }
        let cfg: Config = serde_json::from_value(cfg).unwrap();
        Regions::open(cfg).unwrap()
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        self.srv.unblock();
        self.thread.take().unwrap().join().unwrap();
    }
}

struct Temp(PathBuf);

impl Temp {
    fn new(name: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("cache-voice-names-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        Self(dir)
    }

    fn objects(&self) -> usize {
        std::fs::read_dir(self.0.join("voice-names")).map_or(0, Iterator::count)
    }
}

impl Drop for Temp {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn call(r: &Regions, method: &str, args: Value) -> Value {
    r.call(method, &args).unwrap()
}

fn status(r: &Regions) -> Value {
    call(r, "status", json!({}))
}

fn add(r: &Regions, id: &str, geometry: Value) {
    call(
        r,
        "add",
        json!({"id":id, "name":id, "geometry":geometry, "parts":["routing"]}),
    );
}

fn eventually(r: &Regions, ready: impl Fn(&Value) -> bool) -> Value {
    let start = Instant::now();
    loop {
        let state = status(r);
        if ready(&state) {
            return state;
        }
        assert!(start.elapsed() < Duration::from_secs(8), "timed out: {state}");
        std::thread::sleep(Duration::from_millis(15));
    }
}

fn road_ready(r: &Regions) {
    eventually(r, |s| s["regions"][0]["state"] == "ready");
}

fn names_ready(r: &Regions) -> Value {
    eventually(r, |s| {
        s["regions"][0]["voice_names"]["state"] == "ready" && s["names_update"].is_null()
    })
}

fn check(r: &Regions) -> Value {
    call(r, "check_update", json!({"component":"routing"}))["update"].clone()
}

fn update(r: &Regions) {
    call(r, "update", json!({"component":"routing"}));
}

fn lookup(r: &Regions, items: Value) -> Value {
    call(r, "voice_names", json!({"items":items}))
}

fn coeur(r: &Regions) -> Value {
    lookup(
        r,
        json!([{"id":"coe", "kind":"place", "text":"Coeur d'Alene River Road", "lat":47.7, "lon":-116.78}]),
    )
}

#[derive(Deserialize)]
struct LegacyCurrent {
    format: u32,
    build: String,
    index: String,
    index_sha256: String,
}

#[test]
fn old_and_optional_manifests_and_disabled_consumer() {
    let server = Server::new();
    let roads = server.roads("roads-a");
    let current = server.baseline(&roads);
    let old: LegacyCurrent = serde_json::from_str(&current.to_string()).unwrap();
    assert_eq!(old.format, 1);
    assert_eq!(old.build, "roads-a");
    assert_eq!(old.index, roads["index"]);
    assert_eq!(old.index_sha256, roads["index_sha256"]);
    let new: Current = serde_json::from_str(&roads.to_string()).unwrap();
    assert!(new.voice_names.is_none());

    let disabled = Temp::new("off");
    let r = server.open(&disabled.0, false);
    add(&r, "boise", boise());
    road_ready(&r);
    assert!(check(&r).is_null());
    assert_eq!(server.count_names(), 0);

    for (i, member) in [
        "null",
        "true",
        "1e999",
        "\"a future encoding\"",
        "[]",
        "{\"format\":99}",
        "{\"format\":1,\"revision\":[1,2]}",
    ]
    .iter()
    .enumerate()
    {
        let text = roads.to_string().replacen('{', &format!("{{\"voice_names\":{member},"), 1);
        let parsed: Current = serde_json::from_str(&text).unwrap();
        assert!(parsed.check_routing().is_ok());
        server.write("/current.json", text.into_bytes());
        let tmp = Temp::new(&format!("tolerant-{i}"));
        let r = server.open(&tmp.0, true);
        add(&r, "mine", both());
        road_ready(&r);
        assert!(check(&r).is_null());
        assert!(coeur(&r)["hits"].as_array().unwrap().is_empty());
    }
    assert_eq!(server.count_names(), 0);
}

#[test]
fn baseline_bytes_overlap_removal_and_restore() {
    let server = Server::new();
    let roads = server.roads("roads-a");
    let published = server.baseline(&roads);
    let index_bytes = published["voice_names"]["gz_bytes"].as_u64().unwrap();
    let tmp = Temp::new("overlap");
    let r = server.open(&tmp.0, true);

    let plan = call(&r, "plan", json!({"geometry":both(), "parts":["routing"]}));
    let files = plan["voice_names"]["files"].as_array().unwrap();
    assert_eq!(files.len(), 3);
    assert_eq!(
        files.iter().map(|f| f["bytes"].as_u64().unwrap()).sum::<u64>(),
        163 + index_bytes
    );
    assert_eq!(
        files.iter().map(|f| f["download_bytes"].as_u64().unwrap()).sum::<u64>(),
        209 + index_bytes
    );
    println!("Synthetic Idaho two-cell release: index raw={} gzip={index_bytes}, shards raw=163 gzip=209, cold installed={} staging={}",
        published["voice_names"]["bytes"], 163+index_bytes, 163+index_bytes);
    add(&r, "wide", both());
    let ready = names_ready(&r);
    assert_eq!(tmp.objects(), 2);
    assert_eq!(ready["regions"][0]["voice_names"]["bytes"], 163 + index_bytes);
    assert_eq!(ready["regions"][0]["tiles"], 2);
    assert_eq!(
        coeur(&r)["hits"],
        json!([{"id":"coe","start16":0,"end16":13,"ipa":COEUR_IPA}])
    );
    assert_eq!(server.hits(&object_path(BOISE_GZ)), 1);
    assert_eq!(server.hits(&object_path(COEUR_GZ)), 1);
    assert_eq!(server.hits("/voice-names/id-001/index.tsv.gz"), 1);

    add(&r, "city", boise());
    eventually(&r, |s| s["regions"][1]["voice_names"]["state"] == "ready");
    assert_eq!(tmp.objects(), 2);
    assert_eq!(server.hits(&object_path(BOISE_GZ)), 1);
    let generation = status(&r)["names_generation"].as_u64().unwrap();
    r.close();
    let r = server.open(&tmp.0, true);
    assert_eq!(names_ready(&r)["names_generation"], generation);
    assert_eq!(server.hits("/voice-names/id-001/index.tsv.gz"), 1);
    assert_eq!(server.hits(&object_path(BOISE_GZ)), 1);
    call(&r, "remove", json!({"id":"wide"}));
    assert_eq!(tmp.objects(), 1);
    assert_eq!(coeur(&r)["hits"], json!([]));
    call(&r, "remove", json!({"id":"city"}));
    assert_eq!(tmp.objects(), 0);
}

#[test]
fn same_build_changes_use_item_positions_and_keep_unchanged_objects() {
    let server = Server::new();
    let roads = server.roads("roads-a");
    let first = server.baseline(&roads);
    let tmp = Temp::new("update");
    let r = server.open(&tmp.0, true);
    add(&r, "wide", both());
    names_ready(&r);
    let initial = status(&r)["names_generation"].as_u64().unwrap();

    // A manifest can give an identical verified index a new delivery path.
    server.release(&roads, "id-alias", &[(BOISE, BOISE_GZ), (COEUR, COEUR_GZ)]);
    assert!(check(&r).is_null());
    assert_eq!(server.hits("/voice-names/id-alias/index.tsv.gz"), 0);

    let local = packed(
        BOISE,
        json!([
            ["both", "coeur d'alene", "kɔɹ deɪlɑn", "osm"],
            ["place", "coeur d'alene", "kʊɹ dəlɑn", "model"],
            ["place", "coeur", "kɔɹ", "osm"]
        ]),
    );
    server.release(&roads, "id-002", &[(BOISE, &local), (COEUR, COEUR_GZ)]);
    let offer = check(&r);
    assert_eq!(offer["build"], "roads-a");
    assert_eq!(offer["names_revision"], "id-002");
    assert_eq!(offer["download_bytes"], local.len());
    assert_eq!(offer["downloading"], false);
    assert_eq!(status(&r)["update"], offer);
    let before = server.count_roads();
    update(&r);
    assert_eq!(names_ready(&r)["names_generation"], initial + 1);
    assert_eq!(server.count_roads(), before);
    assert_eq!(server.hits(&object_path(COEUR_GZ)), 1);
    assert_eq!(server.hits(&object_path(BOISE_GZ)), 1);

    let answer = lookup(
        &r,
        json!([
            {"id":1,"kind":"place","text":"🚗 Coeur d’Alene River Road","lat":43.6,"lon":-116.3},
            {"id":2,"kind":"place","text":"Coeur d'Alene River Road","lat":47.7,"lon":-116.78},
            {"id":3,"kind":"place","text":"Coeur d'Alene","lat":47.98,"lon":-116.78},
            {"id":4,"kind":"place","text":"Coeur d'Alene","lon":-116.78},
            {"id":5,"kind":"place","text":"XCoeur d'Alene","lat":43.6,"lon":-116.3},
            {"id":6,"kind":"road","text":"Coeur d'Alene","lat":47.7,"lon":-116.78}
        ]),
    );
    assert_eq!(
        answer["hits"],
        json!([
            {"id":1,"start16":3,"end16":16,"ipa":"kɔɹ deɪlɑn"},
            {"id":2,"start16":0,"end16":13,"ipa":COEUR_IPA},
        ])
    );

    // After a cell has been parsed it serves repeated lookups without opening its file.
    let path = tmp.0.join("voice-names").join(format!("{}.json", hash(&local)));
    let hidden = path.with_extension("held-for-test");
    std::fs::rename(&path, &hidden).unwrap();
    assert_eq!(
        lookup(
            &r,
            json!([{"id":7,"kind":"road","text":"Coeur d'Alene","lat":43.6,"lon":-116.3}])
        )["hits"][0]["ipa"],
        "kɔɹ deɪlɑn"
    );
    std::fs::rename(&hidden, &path).unwrap();

    server.current(&first);
    assert_eq!(check(&r)["names_revision"], "id-001");
    update(&r);
    assert_eq!(names_ready(&r)["names_generation"], initial + 2);
    assert_eq!(server.hits(&object_path(COEUR_GZ)), 1);
    assert_eq!(
        server.hits(&object_path(BOISE_GZ)),
        2,
        "previous unreferenced shard was released"
    );

    server.release(&roads, "id-empty", &[]);
    assert_eq!(check(&r)["download_bytes"], 0);
    update(&r);
    eventually(&r, |s| s["names_generation"] == initial + 3 && s["names_update"].is_null());
    assert_eq!(tmp.objects(), 0);
    assert_eq!(coeur(&r)["hits"], json!([]));
    assert!(check(&r).is_null());
    assert_eq!(server.count_roads(), before);
}

#[test]
fn update_refreshes_current_when_a_names_only_offer_is_visible() {
    let server = Server::new();
    let roads = server.roads("roads-a");
    server.baseline(&roads);
    let tmp = Temp::new("road-discovery");
    let r = server.open(&tmp.0, true);
    add(&r, "wide", both());
    names_ready(&r);

    server.release(&roads, "names-only", &[(BOISE, BOISE_GZ)]);
    assert_eq!(check(&r)["names_revision"], "names-only");
    assert_eq!(status(&r)["names_update"]["names_revision"], "names-only");
    let checks = server.hits("/current.json");

    server.roads("roads-b");
    let result = call(&r, "update", json!({"component":"routing"}));
    assert_eq!(result["build"], "roads-b");
    assert!(result["download_bytes"].as_u64().unwrap() > 0);
    assert!(server.hits("/current.json") > checks);
    eventually(&r, |s| s["build"] == "roads-b");
}

#[test]
fn unavailable_bad_bindings_and_bad_shards_leave_the_active_release() {
    let server = Server::new();
    let roads = server.roads("roads-a");
    server.baseline(&roads);
    let tmp = Temp::new("corruption");
    let r = server.open(&tmp.0, true);
    add(&r, "wide", both());
    names_ready(&r);
    let initial = status(&r)["names_generation"].as_u64().unwrap();
    let changed = packed(COEUR, json!([["place", "coeur d'alene", "kɔɹ dælən", "model"]]));
    let current = server.release(&roads, "missing", &[(COEUR, &changed)]);
    let ix = current["voice_names"]["index"].as_str().unwrap();
    server.feed.lock().unwrap().files.remove(&format!("/{ix}"));
    assert!(check(&r).is_null());
    assert!(status(&r)["names_update"].is_null());
    assert_eq!(server.hits(&format!("/{ix}")), 1);
    assert_eq!(coeur(&r)["generation"], initial);
    assert_eq!(coeur(&r)["hits"][0]["ipa"], COEUR_IPA);

    server.release_rows(&roads, "wrong-parent", ROWS, &hash(b"other roads"));
    assert!(check(&r).is_null());
    assert!(status(&r)["names_update"].is_null());
    let mut malformed = current;
    malformed["voice_names"]["index"] = json!("voice-names/%2e%2e/index.tsv.gz");
    server.current(&malformed);
    assert!(check(&r).is_null());

    let valid = server.release(&roads, "bad-object", &[(COEUR, &changed)]);
    let object = object_path(&changed);
    let mut oversized = changed.clone();
    oversized.push(b'!');
    server.write(&object, oversized);
    assert_eq!(check(&r)["names_revision"], "bad-object");
    update(&r);
    eventually(&r, |s| {
        s["names_update"]["error"]
            .as_str()
            .is_some_and(|e| e.contains("failed verification"))
    });
    assert_eq!(status(&r)["regions"][0]["state"], "ready");
    assert_eq!(tmp.objects(), 2);
    assert_eq!(coeur(&r)["generation"], initial);
    assert_eq!(coeur(&r)["hits"][0]["ipa"], COEUR_IPA);

    let corrupt = packed(COEUR, json!([["place", "coeur d'alene", "a^", "model"]]));
    server.release(&roads, "invalid-ipa", &[(COEUR, &corrupt)]);
    assert_eq!(check(&r)["names_revision"], "invalid-ipa");
    update(&r);
    eventually(&r, |s| {
        s["names_update"]["error"]
            .as_str()
            .is_some_and(|e| e.contains("failed verification"))
    });
    assert_eq!(tmp.objects(), 2);
    assert_eq!(coeur(&r)["generation"], initial);

    // The same verified index can be retried when the correct object comes back.
    server.write(&object, changed);
    server.current(&valid);
    assert_eq!(check(&r)["names_revision"], "bad-object");
    update(&r);
    assert_eq!(names_ready(&r)["names_generation"], initial + 1);
    assert_eq!(coeur(&r)["hits"][0]["ipa"], "kɔɹ dælən");
}

#[test]
fn no_space_and_policy_pause_then_restore_an_interrupted_install() {
    let server = Server::new();
    let roads = server.roads("roads-a");
    server.baseline(&roads);
    let tmp = Temp::new("interrupted");
    let r = server.open(&tmp.0, true);
    add(&r, "wide", both());
    names_ready(&r);
    let initial = status(&r)["names_generation"].as_u64().unwrap();

    let first = packed(BOISE, json!([["place", "boise", "bɔɪseɪ", "osm"]]));
    let second = packed(COEUR, json!([["place", "coeur d'alene", "kɔɹ dælən", "osm"]]));
    let (url1, url2) = (object_path(&first), object_path(&second));
    server.release(&roads, "after-pause", &[(BOISE, &first), (COEUR, &second)]);
    call(&r, "set_policy", json!({"reserve_bytes":u64::MAX}));
    assert_eq!(check(&r)["names_revision"], "after-pause");
    update(&r);
    eventually(&r, |s| s["regions"][0]["voice_names"]["code"] == "no_space");
    assert_eq!(server.hits(&url1), 0);
    assert_eq!(server.hits(&url2), 0);

    call(&r, "set_policy", json!({"reserve_bytes":0, "hold":true}));
    eventually(&r, |s| s["names_update"]["paused"] == "Paused");
    assert_eq!(server.hits(&url1), 0);
    assert_eq!(coeur(&r)["generation"], initial);

    let (started, release) = server.pause_response(&url2);
    call(&r, "set_policy", json!({"hold":false}));
    started.recv_timeout(Duration::from_secs(8)).unwrap();
    assert_eq!(tmp.objects(), 3, "only one of the staged shards is verified so far");
    assert_eq!(coeur(&r)["hits"][0]["ipa"], COEUR_IPA);
    call(&r, "set_policy", json!({"network":false}));
    release.send(()).unwrap();
    r.close();
    assert_eq!(tmp.objects(), 3);

    let (started, release) = server.pause_response(&url2);
    let r = server.open(&tmp.0, true);
    started.recv_timeout(Duration::from_secs(8)).unwrap();
    assert_eq!(coeur(&r)["generation"], initial);
    assert_eq!(coeur(&r)["hits"][0]["ipa"], COEUR_IPA);
    release.send(()).unwrap();
    assert_eq!(names_ready(&r)["names_generation"], initial + 1);
    assert_eq!(coeur(&r)["hits"][0]["ipa"], "kɔɹ dælən");
    assert_eq!(server.hits(&url1), 1, "a completed staged shard is resumed without a GET");
    assert_eq!(server.hits(&url2), 2);
    assert_eq!(tmp.objects(), 2);
}

#[test]
fn no_road_cells_and_streaming_do_not_fetch_names() {
    let server = Server::new();
    let roads = server.roads("roads-a");
    server.baseline(&roads);
    let tmp = Temp::new("not-installed");
    let r = server.open(&tmp.0, true);
    let empty = json!({"type":"Polygon", "coordinates":rect(-113.0,42.1,-112.9,42.2)});
    let plan = call(&r, "plan", json!({"geometry":empty}));
    assert_eq!(plan["tiles"], 0);
    assert!(plan["voice_names"].is_null());
    add(&r, "empty", empty);
    road_ready(&r);
    assert!(check(&r).is_null());
    call(&r, "stream", json!({"points":[[43.6, -116.3]]}));
    assert_eq!(server.count_names(), 0);
    assert_eq!(
        lookup(&r, json!([{"id":"a","kind":"place","text":"Boise","lat":43.6,"lon":-116.3}]))["hits"],
        json!([])
    );
}

#[test]
fn road_switch_reuses_shared_objects_and_routes_before_new_names_settle() {
    let server = Server::new();
    let roads = server.roads("roads-a");
    server.baseline(&roads);
    let tmp = Temp::new("road-switch");
    let r = server.open(&tmp.0, true);
    add(&r, "wide", both());
    names_ready(&r);

    let incoming = server.roads("roads-b");
    let newest = packed(COEUR, json!([["place", "coeur d'alene", "kɔɹ dælən", "osm"]]));
    server.release(&incoming, "id-road-b", &[(BOISE, BOISE_GZ), (COEUR, &newest)]);
    let offer = check(&r);
    assert_eq!(offer["build"], "roads-b");
    assert!(offer["download_bytes"].as_u64().unwrap() > newest.len() as u64);
    let (started, release) = server.pause_response(&object_path(&newest));
    update(&r);
    started.recv_timeout(Duration::from_secs(8)).unwrap();
    assert_eq!(status(&r)["build"], "roads-b");
    assert_eq!(status(&r)["regions"][0]["state"], "ready");
    assert_eq!(coeur(&r)["hits"], json!([]), "old road-build names do not apply");
    assert_eq!(server.hits(&object_path(BOISE_GZ)), 1);
    release.send(()).unwrap();
    names_ready(&r);
    assert_eq!(coeur(&r)["hits"][0]["ipa"], "kɔɹ dælən");
    assert_eq!(server.hits(&object_path(BOISE_GZ)), 1);
}

#[test]
fn obsolete_in_flight_shard_cannot_replace_a_newer_target() {
    let server = Server::new();
    let roads = server.roads("roads-a");
    server.baseline(&roads);
    let tmp = Temp::new("obsolete");
    let r = server.open(&tmp.0, true);
    add(&r, "wide", both());
    names_ready(&r);
    let before = status(&r)["names_generation"].as_u64().unwrap();
    let obsolete = packed(COEUR, json!([["place", "coeur d'alene", "kɔɹ dælən", "model"]]));
    server.release(&roads, "id-old", &[(BOISE, BOISE_GZ), (COEUR, &obsolete)]);
    let (started, release) = server.pause_response(&object_path(&obsolete));
    assert_eq!(check(&r)["names_revision"], "id-old");
    update(&r);
    started.recv_timeout(Duration::from_secs(8)).unwrap();

    let newer = packed(COEUR, json!([["place", "coeur d'alene", "kɔɹ deɪlɑn", "osm"]]));
    server.release(&roads, "id-new", &[(BOISE, BOISE_GZ), (COEUR, &newer)]);
    assert_eq!(check(&r)["names_revision"], "id-new");
    update(&r);
    assert_eq!(coeur(&r)["hits"][0]["ipa"], COEUR_IPA);
    release.send(()).unwrap();
    assert_eq!(names_ready(&r)["names_generation"], before + 1);
    assert_eq!(coeur(&r)["hits"][0]["ipa"], "kɔɹ deɪlɑn");
    assert!(!tmp.0.join("voice-names").join(format!("{}.json", hash(&obsolete))).exists());
}

#[test]
fn same_build_repair_restores_a_missing_shard_and_respects_polygon_holes() {
    let server = Server::new();
    let roads = server.roads("roads-a");
    server.baseline(&roads);
    let tmp = Temp::new("repair");
    let r = server.open(&tmp.0, true);
    let mut donut = rect(-116.9, 47.4, -116.6, 47.9);
    donut
        .as_array_mut()
        .unwrap()
        .push(rect(-116.8, 47.6, -116.7, 47.75)[0].clone());
    let outline = json!({"type":"MultiPolygon", "coordinates":[boise()["coordinates"], donut]});
    add(&r, "wide", outline);
    names_ready(&r);
    assert_eq!(coeur(&r)["hits"], json!([]));
    let outside_hole = || {
        lookup(
            &r,
            json!([{"id":1,"kind":"place","text":"Coeur d'Alene","lat":47.8,"lon":-116.78}]),
        )
    };
    assert_eq!(outside_hole()["hits"][0]["ipa"], COEUR_IPA);
    std::fs::remove_file(tmp.0.join("voice-names").join(format!("{}.json", hash(COEUR_GZ)))).unwrap();
    assert_eq!(check(&r)["names_revision"], "id-001");
    assert_eq!(outside_hole()["hits"], json!([]));
    update(&r);
    names_ready(&r);
    assert_eq!(outside_hole()["hits"][0]["ipa"], COEUR_IPA);
    assert_eq!(server.hits(&object_path(COEUR_GZ)), 2);
    assert_eq!(server.hits(&object_path(BOISE_GZ)), 1);
}
