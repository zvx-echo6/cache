//! Libraries on the server: download jobs, uploads, the installed items, the catalog fetch proxy and the refused rescan op.
//! The downloads run against a small HTTP server on this machine (`Origin`); the helper is the fake one (testbin/fake_helper.rs),
//! whose log shows that `sources.rescan` was sent.
//! The 2 GB streaming test is in tests/upload_stream.rs (its own process, so memory can be measured).

use base64::Engine;
use cache_server::auth::{Auth, Sessions, StoredPassword};
use cache_server::fetch::FETCH_HOSTS;
use cache_server::helper::{Helper, HelperConfig};
use cache_server::http::{route, App};
use cache_server::library::{part_path, Library, LibraryOptions};
use http_body_util::Full;
use hyper::body::Bytes;
use ring::digest;
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

const BIG: u64 = 3_000_000;
const SLOW: u64 = 2_000_000;
/// The size of the file the mirror scenarios (`/mz-<scenario>/...`) serve, and where a cut mirror drops the connection.
const MZ: u64 = 300_000;
const MZ_CUT: u64 = 100_000;

fn byte(i: u64) -> u8 {
    (i.wrapping_mul(31).wrapping_add(7) & 0xff) as u8
}

fn content(from: u64, to: u64) -> Vec<u8> {
    (from..to).map(byte).collect()
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn sha_of(b: &[u8]) -> String {
    hex(digest::digest(&digest::SHA256, b).as_ref())
}

/// Percent-encode everything but unreserved characters.
fn enc(s: &str) -> String {
    s.bytes().map(|b| if b.is_ascii_alphanumeric() || b"-._~".contains(&b) { (b as char).to_string() } else { format!("%{b:02X}") }).collect()
}

// ---- a small web server that behaves like a download host

/// (path, Range header) of every request.
type ReqLog = Arc<Mutex<Vec<(String, Option<String>)>>>;

struct Origin {
    port: u16,
    log: ReqLog,
    /// When above zero, /big.zim sends only this many body bytes and then drops the connection.
    cut: Arc<AtomicU64>,
}

impl Origin {
    fn start() -> Origin {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = l.local_addr().unwrap().port();
        let (log, cut) = (Arc::new(Mutex::new(vec![])), Arc::new(AtomicU64::new(0)));
        let (log2, cut2) = (log.clone(), cut.clone());
        std::thread::spawn(move || {
            for s in l.incoming().flatten() {
                let (log, cut) = (log2.clone(), cut2.clone());
                std::thread::spawn(move || serve(s, port, log, cut));
            }
        });
        Origin { port, log, cut }
    }

    fn url(&self, path: &str) -> String {
        format!("http://127.0.0.1:{}{path}", self.port)
    }

    fn requests(&self, path: &str) -> Vec<Option<String>> {
        self.log.lock().unwrap().iter().filter(|(p, _)| p == path).map(|(_, r)| r.clone()).collect()
    }
}

fn serve(mut s: TcpStream, port: u16, log: ReqLog, cut: Arc<AtomicU64>) {
    let mut buf = Vec::new();
    let mut chunk = [0u8; 1024];
    while !buf.windows(4).any(|w| w == b"\r\n\r\n") {
        match s.read(&mut chunk) {
            Ok(0) | Err(_) => return,
            Ok(n) => buf.extend_from_slice(&chunk[..n]),
        }
    }
    let text = String::from_utf8_lossy(&buf).to_string();
    let target = text.lines().next().unwrap_or("").split(' ').nth(1).unwrap_or("/");
    let path = target.split('?').next().unwrap_or("/").to_string();
    let range = text.lines().find_map(|l| {
        let (k, v) = l.split_once(':')?;
        k.eq_ignore_ascii_case("range").then(|| v.trim().to_string())
    });
    log.lock().unwrap().push((path.clone(), range.clone()));
    let head = |status: &str, extra: &str, len: Option<u64>| {
        let mut h = format!("HTTP/1.1 {status}\r\nConnection: close\r\n{extra}");
        if let Some(n) = len {
            h += &format!("Content-Length: {n}\r\n");
        }
        h += "\r\n";
        h
    };
    let small = |s: &mut TcpStream, status: &str, extra: &str, body: &[u8]| {
        let _ = s.write_all(head(status, extra, Some(body.len() as u64)).as_bytes());
        let _ = s.write_all(body);
    };
    if let Some(rest) = path.strip_prefix("/mz-") {
        return serve_mirrors(&mut s, port, rest, range.as_deref());
    }
    match path.as_str() {
        "/big.zim" => {
            let start = range.as_deref().and_then(|r| r.strip_prefix("bytes=")).and_then(|r| r.trim_end_matches('-').parse::<u64>().ok()).unwrap_or(0);
            if start >= BIG {
                return small(&mut s, "416 Range Not Satisfiable", &format!("Content-Range: bytes */{BIG}\r\n"), b"");
            }
            let (status, extra) = if range.is_some() {
                ("206 Partial Content", format!("Content-Range: bytes {start}-{}/{BIG}\r\nAccept-Ranges: bytes\r\n", BIG - 1))
            } else {
                ("200 OK", "Accept-Ranges: bytes\r\n".to_string())
            };
            let _ = s.write_all(head(status, &extra, Some(BIG - start)).as_bytes());
            let stop = match cut.load(Ordering::Relaxed) {
                0 => BIG,
                c => (start + c).min(BIG),
            };
            let mut at = start;
            while at < stop {
                let to = (at + 65536).min(stop);
                if s.write_all(&content(at, to)).is_err() {
                    return;
                }
                at = to;
            }
            let _ = s.flush();
        }
        "/pub.zim" => small(&mut s, "200 OK", "", &content(0, 100_000)),
        "/pub.zim.sha256" => small(&mut s, "200 OK", "", format!("{}  pub.zim\n", "ff".repeat(32)).as_bytes()),
        "/slow.zim" => {
            let start = range.as_deref().and_then(|r| r.strip_prefix("bytes=")).and_then(|r| r.trim_end_matches('-').parse::<u64>().ok()).unwrap_or(0);
            if range.is_some() {
                let extra = format!("Content-Range: bytes {start}-{}/{SLOW}\r\nAccept-Ranges: bytes\r\n", SLOW - 1);
                let _ = s.write_all(head("206 Partial Content", &extra, Some(SLOW - start)).as_bytes());
            } else {
                let _ = s.write_all(head("200 OK", "Accept-Ranges: bytes\r\n", Some(SLOW)).as_bytes());
            }
            let mut at = start;
            while at < SLOW {
                let to = (at + 8192).min(SLOW);
                if s.write_all(&content(at, to)).is_err() {
                    return;
                }
                at = to;
                std::thread::sleep(Duration::from_millis(20));
            }
        }
        "/icon.png" => small(&mut s, "200 OK", "Content-Type: image/png\r\n", b"\x89PNG-icon"),
        "/cat.xml" => small(&mut s, "200 OK", "Content-Type: application/atom+xml\r\n", b"<feed/>"),
        "/api/v1/videos/abc/captions" => small(&mut s, "200 OK", "Content-Type: application/json; charset=utf-8\r\n", br#"{"data":[]}"#),
        "/lazy-static/c.vtt" | "/bucket/c.vtt" => small(&mut s, "200 OK", "Content-Type: text/vtt\r\n", b"WEBVTT\n"),
        "/static/to-bucket" => small(&mut s, "302 Found", "Location: /bucket/c.vtt\r\n", b""),
        "/static/x.bin" => small(&mut s, "200 OK", "Content-Type: application/octet-stream\r\n", b"\x00\x01"),
        "/api/v1/page" => small(&mut s, "200 OK", "Content-Type: text/html\r\n", b"<script>1</script>"),
        "/redir-ok" => small(&mut s, "302 Found", "Location: /cat.xml\r\n", b""),
        "/trickle" => {
            // a byte every 50 ms for five seconds: a slow upstream that would hold a slot
            let _ = s.write_all(head("200 OK", "Content-Type: text/plain\r\n", None).as_bytes());
            for _ in 0..100 {
                if s.write_all(b"x").is_err() || s.flush().is_err() {
                    return;
                }
                std::thread::sleep(Duration::from_millis(50));
            }
        }
        "/redir-private" => small(&mut s, "302 Found", &format!("Location: http://localhost:{port}/pub.zim\r\n"), b""),
        "/redir-meta" => small(&mut s, "302 Found", "Location: https://169.254.169.254/latest/meta-data\r\n", b""),
        "/redir-evil" => small(&mut s, "302 Found", &format!("Location: http://evil.invalid:{port}/x\r\n"), b""),
        "/huge-len" => {
            let _ = s.write_all(head("200 OK", "", Some(100_000_000)).as_bytes());
        }
        "/endless" => {
            let _ = s.write_all(head("200 OK", "", None).as_bytes());
            let block = vec![b'x'; 65536];
            for _ in 0..48 {
                if s.write_all(&block).is_err() {
                    return;
                }
            }
        }
        _ => small(&mut s, "404 Not Found", "", b"no"),
    }
}

/// A stand-in for download.kiwix.org with a metalink, one scenario per path prefix (`rest` is `<scenario>/<file>`):
/// `<scenario>/m.zim` redirects to mirror 1 (the old way) and `m.zim.meta4` lists mirror 1 (priority 1) and mirror 2 (priority 2)
/// with the sha-256 and size; the `.sha256` beside it is wrong on purpose, so only the metalink's hash can pass.
/// Scenarios: `nf1` (mirror 1 answers 404), `all404` (both do), `cut1` (mirror 1 drops the connection mid-body), `nometa`
/// (no metalink: `m.zim` is served itself with a correct `.sha256`).
fn serve_mirrors(s: &mut TcpStream, port: u16, rest: &str, range: Option<&str>) {
    let (scn, file) = rest.split_once('/').unwrap_or((rest, ""));
    let small = |s: &mut TcpStream, status: &str, extra: &str, body: &[u8]| {
        let _ = s.write_all(format!("HTTP/1.1 {status}\r\nConnection: close\r\n{extra}Content-Length: {}\r\n\r\n", body.len()).as_bytes());
        let _ = s.write_all(body);
    };
    let whole = content(0, MZ);
    let body = |s: &mut TcpStream, cut: bool| {
        let start = range.and_then(|r| r.strip_prefix("bytes=")).and_then(|r| r.trim_end_matches('-').parse::<u64>().ok()).unwrap_or(0);
        let head = if range.is_some() {
            format!("HTTP/1.1 206 Partial Content\r\nConnection: close\r\nContent-Range: bytes {start}-{}/{MZ}\r\nAccept-Ranges: bytes\r\nContent-Length: {}\r\n\r\n", MZ - 1, MZ - start)
        } else {
            format!("HTTP/1.1 200 OK\r\nConnection: close\r\nAccept-Ranges: bytes\r\nContent-Length: {}\r\n\r\n", MZ - start)
        };
        let _ = s.write_all(head.as_bytes());
        let stop = if cut { (start + MZ_CUT).min(MZ) } else { MZ };
        let _ = s.write_all(&content(start, stop));
        let _ = s.flush();
    };
    match (scn, file) {
        (_, "m.zim.meta4") if scn != "nometa" => {
            let xml = format!(
                "<?xml version=\"1.0\" encoding=\"UTF-8\"?><metalink xmlns=\"urn:ietf:params:xml:ns:metalink\"><file name=\"m.zim\"><size>{MZ}</size>\
                 <hash type=\"sha-256\">{}</hash>\
                 <url location=\"us\" priority=\"2\">http://127.0.0.1:{port}/mz-{scn}/mirror2/m.zim</url>\
                 <url location=\"de\" priority=\"1\">http://127.0.0.1:{port}/mz-{scn}/mirror1/m.zim</url></file></metalink>",
                sha_of(&whole)
            );
            small(s, "200 OK", "Content-Type: application/metalink4+xml\r\n", xml.as_bytes());
        }
        ("nometa", "m.zim") => body(s, false),
        ("nometa", "m.zim.sha256") => small(s, "200 OK", "", format!("{}  m.zim\n", sha_of(&whole)).as_bytes()),
        (_, "m.zim") => small(s, "302 Found", &format!("Location: /mz-{scn}/mirror1/m.zim\r\n"), b""),
        (_, "m.zim.sha256") => small(s, "200 OK", "", format!("{}  m.zim\n", "ee".repeat(32)).as_bytes()),
        ("nf1", "mirror1/m.zim") | ("all404", "mirror1/m.zim") | ("all404", "mirror2/m.zim") => small(s, "404 Not Found", "", b"no"),
        ("cut1", "mirror1/m.zim") => body(s, true),
        (_, "mirror1/m.zim") | (_, "mirror2/m.zim") => body(s, false),
        _ => small(s, "404 Not Found", "", b"no"),
    }
}

// ---- the server under test

struct Dir(PathBuf);
impl Dir {
    fn new(tag: &str) -> Dir {
        let p = std::env::temp_dir().join(format!("cache-test-lib-{}-{tag}", std::process::id()));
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

struct Rig {
    dir: Dir,
    app: App,
    cookie: String,
    origin: Origin,
}

impl Rig {
    fn data(&self) -> &Path {
        &self.dir.0
    }

    fn log(&self) -> Vec<String> {
        std::fs::read_to_string(self.dir.0.join("ops.log")).unwrap_or_default().lines().map(str::to_string).collect()
    }

    fn rescans(&self) -> usize {
        self.log().iter().filter(|l| l.starts_with("sources.rescan ")).count()
    }

    async fn call(&self, method: &str, path: &str, body: &str) -> (u16, Value) {
        let r = route(&self.app, method, path, Some(&self.cookie), body.as_bytes()).await;
        (r.status, serde_json::from_slice(&r.body).unwrap_or(Value::Null))
    }

    async fn jobs(&self) -> Vec<Value> {
        let (s, v) = self.call("GET", "/api/library/jobs", "").await;
        assert_eq!(s, 200);
        v["result"].as_array().unwrap().clone()
    }

    async fn job(&self, id: &str) -> Option<Value> {
        self.jobs().await.into_iter().find(|j| j["id"] == json!(id))
    }

    /// Wait until the job is in one of `states`; the job as it then is.
    async fn wait_state(&self, id: &str, states: &[&str]) -> Value {
        for _ in 0..600 {
            if let Some(j) = self.job(id).await {
                if states.contains(&j["state"].as_str().unwrap()) {
                    return j;
                }
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        panic!("job {id} never reached {states:?}: {:?}", self.job(id).await);
    }

    async fn download(&self, body: Value) -> Value {
        let (s, v) = self.call("POST", "/api/library/download", &body.to_string()).await;
        assert_eq!((s, v["ok"].clone()), (200, json!(true)), "{v}");
        v["result"].clone()
    }

    fn zims(&self) -> PathBuf {
        self.dir.0.join("app/docs/zims")
    }
}

static LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

type Seed = Box<dyn FnOnce(&Path, &Origin)>;

struct Setup {
    options: LibraryOptions,
    status: Option<String>,
    seed: Option<Seed>,
}

impl Setup {
    fn new() -> Setup {
        // The test origin is on this machine; the tests of the public-address rule switch this off.
        Setup { options: LibraryOptions { fetch_allow_private: true, ..LibraryOptions::default() }, status: None, seed: None }
    }
}

async fn rig(tag: &str, setup: Setup) -> Rig {
    let dir = Dir::new(tag);
    for d in ["tmp", "app/support", "app/docs/zims", "app/docs/libraries"] {
        std::fs::create_dir_all(dir.0.join(d)).unwrap();
    }
    let origin = Origin::start();
    if let Some(seed) = setup.seed {
        seed(&dir.0, &origin);
    }
    std::env::set_var("FAKE_LOG", dir.0.join("ops.log"));
    std::env::set_var("FAKE_MARKER", dir.0.join("marker"));
    match &setup.status {
        Some(s) => std::env::set_var("FAKE_STATUS", s),
        None => std::env::remove_var("FAKE_STATUS"),
    }
    let mut cfg = HelperConfig::new(PathBuf::from(env!("CARGO_BIN_EXE_fake-helper")), PathBuf::from("libfake"), dir.0.join("sources.json"));
    cfg.app_dirs = Some((dir.0.join("app/support"), dir.0.join("app/docs")));
    cfg.ready_timeout = Duration::from_secs(10);
    let helper = Helper::start(cfg).await;
    let auth = Auth::new(Some(StoredPassword::new("pw").unwrap()), Sessions::load(&dir.0.join("sessions.json")), false);
    let library = Library::with_options(dir.0.clone(), Some(helper.clone()), setup.options);
    let embed = cache_server::embed::EmbedService::new(dir.0.clone(), dir.0.join("none.so"));
    let llm = cache_server::llm::LlmService::new(dir.0.clone(), dir.0.join("none.so"), "bge-m3-Q8_0.gguf".into());
    let build = cache_server::libbuild::BuildService::new(dir.0.clone(), library.clone(), Arc::new(embed.clone()), Default::default()).unwrap();
    let app = App { auth: Arc::new(auth), helper: Some(helper), web: dir.0.join("web"), library, embed, llm, build };
    let r = route(&app, "POST", "/auth/login", None, br#"{"password":"pw"}"#).await;
    assert_eq!(r.status, 204);
    let cookie = r.headers.iter().find(|(k, _)| *k == "Set-Cookie").unwrap().1.split(';').next().unwrap().to_string();
    Rig { dir, app, cookie, origin }
}

async fn stop(rig: &Rig) {
    rig.app.helper.as_ref().unwrap().shutdown().await;
}

fn part_files(data: &Path) -> Vec<String> {
    std::fs::read_dir(data.join("tmp")).map(|rd| rd.flatten().map(|e| e.file_name().to_string_lossy().to_string()).collect()).unwrap_or_default()
}

// ---- downloads

#[tokio::test]
async fn a_download_is_installed_like_the_phone_does_with_its_sidecars_and_the_core_is_told() {
    let _g = LOCK.lock().await;
    let rig = rig("dl", Setup::new()).await;
    let expect = content(0, BIG);
    let origin_json = json!({"name": "big", "flavour": "maxi", "release": "2026-09", "title": "Big Wiki", "catalogId": "abc"});
    let job = rig
        .download(json!({"url": rig.origin.url("/big.zim"), "kind": "zim", "name": "Big Wiki", "sha256": sha_of(&expect).to_uppercase(),
                         "origin": origin_json, "icon_url": rig.origin.url("/icon.png")}))
        .await;
    assert_eq!((job["name"].clone(), job["kind"].clone(), job["state"].clone()), (json!("Big Wiki.zim"), json!("zim"), json!("queued")));
    let done = rig.wait_state(job["id"].as_str().unwrap(), &["done", "failed"]).await;
    assert_eq!((done["state"].clone(), done["error"].clone(), done["bytes"].clone(), done["total"].clone()), (json!("done"), Value::Null, json!(BIG), json!(BIG)));
    // where the app would have put it, with the same sidecars
    assert_eq!(std::fs::read(rig.zims().join("Big Wiki.zim")).unwrap(), expect);
    let origin: Value = serde_json::from_slice(&std::fs::read(rig.zims().join("Big Wiki.zim.origin.json")).unwrap()).unwrap();
    assert_eq!(origin, origin_json);
    assert_eq!(std::fs::read(rig.zims().join("Big Wiki.zim.icon.png")).unwrap(), b"\x89PNG-icon");
    assert!(part_files(rig.data()).is_empty(), "{:?}", part_files(rig.data()));
    assert!(std::fs::read_dir(rig.zims()).unwrap().flatten().all(|e| !e.file_name().to_string_lossy().starts_with('.')), "no hidden install file is left");
    // the job is kept on disk, and the helper was told to rescan
    let kept: Value = serde_json::from_slice(&std::fs::read(rig.data().join("jobs.json")).unwrap()).unwrap();
    assert_eq!((kept[0]["state"].clone(), kept[0]["id"].clone()), (json!("done"), job["id"].clone()));
    assert_eq!(rig.rescans(), 1, "{:?}", rig.log());
    // the same address while nothing is active is a new job; the name comes from the address when none is given
    let again = rig.download(json!({"url": rig.origin.url("/big.zim?x=1"), "kind": "zim"})).await;
    assert_eq!(again["name"], json!("big.zim"));
    assert_ne!(again["id"], job["id"]);
    rig.wait_state(again["id"].as_str().unwrap(), &["done", "failed"]).await;
    stop(&rig).await;
}

#[tokio::test]
async fn bad_download_requests_are_refused() {
    let _g = LOCK.lock().await;
    let rig = rig("dlbad", Setup::new()).await;
    let url = rig.origin.url("/big.zim");
    for (body, status, code) in [
        (json!({"kind": "zim"}), 400, "invalid"),
        (json!({"url": "ftp://x/y.zim", "kind": "zim"}), 400, "invalid"),
        (json!({"url": "http://example.com/a.zim", "kind": "zim"}), 400, "invalid"),
        (json!({"url": url, "kind": "other"}), 400, "invalid"),
        (json!({"url": url, "kind": "zim", "name": "../evil.zim"}), 400, "invalid_name"),
        (json!({"url": url, "kind": "zim", "name": "a/b.zim"}), 400, "invalid_name"),
        (json!({"url": url, "kind": "zim", "sha256": "abc"}), 400, "invalid"),
        (json!({"url": url, "kind": "zim", "origin": [1]}), 400, "invalid"),
        (json!({"url": url, "kind": "library", "name": "../x.cache-library"}), 400, "invalid_name"),
    ] {
        let (s, v) = rig.call("POST", "/api/library/download", &body.to_string()).await;
        assert_eq!((s, v["error"]["code"].clone()), (status, json!(code)), "{body}");
    }
    assert_eq!(rig.call("POST", "/api/library/download", "nope").await.0, 400);
    assert!(rig.jobs().await.is_empty());
    // not signed in
    let r = route(&rig.app, "GET", "/api/library/jobs", None, b"").await;
    assert_eq!(r.status, 401);
    stop(&rig).await;
}

#[tokio::test]
async fn an_interrupted_download_continues_with_a_range_request() {
    let _g = LOCK.lock().await;
    let rig = rig("resume", Setup::new()).await;
    let url = rig.origin.url("/big.zim");
    rig.origin.cut.store(1_000_000, Ordering::Relaxed);
    let job = rig.download(json!({"url": url, "kind": "zim", "name": "r.zim"})).await;
    let failed = rig.wait_state(job["id"].as_str().unwrap(), &["done", "failed"]).await;
    assert_eq!(failed["state"], json!("failed"), "{failed}");
    assert!(failed["error"].as_str().unwrap().len() > 5);
    assert!(!rig.zims().join("r.zim").exists());
    let part = part_path(rig.data(), &url);
    let have = std::fs::metadata(&part).expect("the part file stays").len();
    assert!(have > 0 && have <= 1_000_000, "{have}");
    assert_eq!(std::fs::read(&part).unwrap(), content(0, have));
    // the same address again continues the file
    rig.origin.cut.store(0, Ordering::Relaxed);
    let again = rig.download(json!({"url": url, "kind": "zim", "name": "r.zim"})).await;
    let done = rig.wait_state(again["id"].as_str().unwrap(), &["done", "failed"]).await;
    assert_eq!(done["state"], json!("done"), "{done}");
    assert_eq!(std::fs::read(rig.zims().join("r.zim")).unwrap(), content(0, BIG));
    assert_eq!(rig.origin.requests("/big.zim").last().unwrap().as_deref(), Some(format!("bytes={have}-").as_str()));
    assert!(!part.exists());
    stop(&rig).await;
}

#[tokio::test]
async fn a_job_left_running_by_a_restart_goes_on_from_its_part_file() {
    let _g = LOCK.lock().await;
    let mut setup = Setup::new();
    setup.seed = Some(Box::new(|data, origin| {
        let url = origin.url("/big.zim");
        std::fs::write(part_path(data, &url), content(0, 1_200_000)).unwrap();
        let job = json!([{"id": "0123456789abcdef", "url": url, "kind": "zim", "name": "back.zim", "bytes": 1_200_000, "total": BIG,
                          "state": "running", "error": null, "sha256": sha_of(&content(0, BIG)), "origin": null, "icon_url": null}]);
        std::fs::write(data.join("jobs.json"), job.to_string()).unwrap();
    }));
    let rig = rig("restart", setup).await;
    let done = rig.wait_state("0123456789abcdef", &["done", "failed"]).await;
    assert_eq!(done["state"], json!("done"), "{done}");
    assert_eq!(std::fs::read(rig.zims().join("back.zim")).unwrap(), content(0, BIG));
    assert_eq!(rig.origin.requests("/big.zim"), vec![Some("bytes=1200000-".to_string())]);
    stop(&rig).await;
}

#[tokio::test]
async fn a_checksum_that_does_not_match_throws_the_file_away() {
    let _g = LOCK.lock().await;
    let rig = rig("sum", Setup::new()).await;
    // the checksum the caller gave
    let url = rig.origin.url("/big.zim");
    let job = rig.download(json!({"url": url, "kind": "zim", "name": "bad.zim", "sha256": "00".repeat(32)})).await;
    let failed = rig.wait_state(job["id"].as_str().unwrap(), &["done", "failed"]).await;
    assert_eq!(failed["state"], json!("failed"));
    assert!(failed["error"].as_str().unwrap().contains("checksum"), "{failed}");
    assert!(!rig.zims().join("bad.zim").exists());
    assert!(!part_path(rig.data(), &url).exists(), "a file that failed its checksum is not kept");
    // the checksum the host publishes beside a ZIM, when none was given
    let job = rig.download(json!({"url": rig.origin.url("/pub.zim"), "kind": "zim"})).await;
    let failed = rig.wait_state(job["id"].as_str().unwrap(), &["done", "failed"]).await;
    assert_eq!(failed["state"], json!("failed"));
    assert!(failed["error"].as_str().unwrap().contains("checksum"), "{failed}");
    assert!(!rig.zims().join("pub.zim").exists());
    assert_eq!(rig.rescans(), 0, "nothing was installed, so nothing to rescan: {:?}", rig.log());
    stop(&rig).await;
}

#[tokio::test]
async fn one_download_runs_at_a_time_and_cancel_stops_a_running_or_waiting_job() {
    let _g = LOCK.lock().await;
    let rig = rig("cancel", Setup::new()).await;
    let a = rig.download(json!({"url": rig.origin.url("/slow.zim"), "kind": "zim", "name": "a.zim"})).await;
    let b = rig.download(json!({"url": rig.origin.url("/big.zim"), "kind": "zim", "name": "b.zim"})).await;
    // asking for the running address again gives the same job
    let same = rig.download(json!({"url": rig.origin.url("/slow.zim"), "kind": "zim", "name": "a.zim"})).await;
    assert_eq!(same["id"], a["id"]);
    let (aid, bid) = (a["id"].as_str().unwrap(), b["id"].as_str().unwrap());
    let mut running = None;
    for _ in 0..200 {
        let j = rig.job(aid).await.unwrap();
        if j["state"] == json!("running") && j["bytes"].as_u64().unwrap() > 0 {
            running = Some(j);
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(running.is_some(), "the first job never started");
    assert_eq!(rig.job(bid).await.unwrap()["state"], json!("queued"), "the second waits its turn");
    assert!(rig.origin.requests("/big.zim").is_empty());
    // cancel the waiting job, then the running one
    let (s, v) = rig.call("DELETE", &format!("/api/library/jobs/{bid}"), "").await;
    assert_eq!((s, v["result"]["state"].clone()), (200, json!("cancelled")));
    let (s, v) = rig.call("DELETE", &format!("/api/library/jobs/{aid}"), "").await;
    assert_eq!((s, v["result"]["state"].clone()), (200, json!("cancelled")));
    // the worker notices, throws the part file away and does not install; the job it did not reach is never fetched
    let part = part_path(rig.data(), &rig.origin.url("/slow.zim"));
    for _ in 0..100 {
        if !part.exists() && rig.job(aid).await.is_some_and(|j| j["state"] == json!("cancelled")) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(!part.exists());
    assert_eq!(rig.job(aid).await.unwrap()["state"], json!("cancelled"));
    assert!(!rig.zims().join("a.zim").exists() && !rig.zims().join("b.zim").exists());
    assert!(rig.origin.requests("/big.zim").is_empty());
    assert_eq!(rig.rescans(), 0);
    // a finished job is taken off the list by DELETE; an unknown one is a 404
    assert_eq!(rig.call("DELETE", &format!("/api/library/jobs/{aid}"), "").await.0, 200);
    assert!(rig.job(aid).await.is_none());
    assert_eq!(rig.call("DELETE", "/api/library/jobs/nope", "").await.0, 404);
    stop(&rig).await;
}

#[tokio::test]
async fn a_download_can_be_paused_and_resumed_from_its_part_file() {
    let _g = LOCK.lock().await;
    let rig = rig("pause", Setup::new()).await;
    let a = rig.download(json!({"url": rig.origin.url("/slow.zim"), "kind": "zim", "name": "p.zim"})).await;
    let b = rig.download(json!({"url": rig.origin.url("/pub.zim"), "kind": "zim", "name": "q.zim", "sha256": sha_of(&content(0, 100_000))})).await;
    let (aid, bid) = (a["id"].as_str().unwrap(), b["id"].as_str().unwrap());
    for _ in 0..200 {
        if rig.job(aid).await.is_some_and(|j| j["state"] == json!("running") && j["bytes"].as_u64().unwrap() > 0) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    // pause the running job: it keeps its part file, and the one waiting behind it runs
    let (s, v) = rig.call("POST", &format!("/api/library/jobs/{aid}/pause"), "").await;
    assert_eq!((s, v["result"]["state"].clone()), (200, json!("paused")), "{v}");
    assert_eq!(rig.call("POST", &format!("/api/library/jobs/{aid}/pause"), "").await.1["result"]["state"], json!("paused"), "pausing twice is fine");
    rig.wait_state(bid, &["done"]).await;
    let part = part_path(rig.data(), &rig.origin.url("/slow.zim"));
    tokio::time::sleep(Duration::from_millis(300)).await;
    let kept = std::fs::metadata(&part).expect("the part file is kept").len();
    assert!(kept > 0 && kept < SLOW, "{kept}");
    assert_eq!(rig.job(aid).await.unwrap()["state"], json!("paused"));
    assert!(!rig.zims().join("p.zim").exists());
    // asking for the same address gives the paused job back, not a second one
    assert_eq!(rig.download(json!({"url": rig.origin.url("/slow.zim"), "kind": "zim", "name": "p.zim"})).await["id"], a["id"]);
    // resume: it continues from the part file with a Range request and installs the whole, right file
    let (s, v) = rig.call("POST", &format!("/api/library/jobs/{aid}/resume"), "").await;
    assert_eq!((s, v["result"]["state"].clone()), (200, json!("queued")), "{v}");
    rig.wait_state(aid, &["done"]).await;
    assert_eq!(std::fs::read(rig.zims().join("p.zim")).unwrap(), content(0, SLOW));
    assert!(rig.origin.requests("/slow.zim").iter().any(|r| r.as_deref().is_some_and(|r| r.starts_with("bytes="))), "{:?}", rig.origin.requests("/slow.zim"));
    assert!(!part.exists());
    // a finished job cannot be paused or resumed; an unknown one is a 404
    assert_eq!(rig.call("POST", &format!("/api/library/jobs/{aid}/pause"), "").await.1["error"]["code"], json!("not_active"));
    assert_eq!(rig.call("POST", &format!("/api/library/jobs/{aid}/resume"), "").await.1["error"]["code"], json!("not_paused"));
    assert_eq!(rig.call("POST", "/api/library/jobs/nope/pause", "").await.0, 404);
    assert_eq!(rig.call("POST", "/api/library/jobs/nope/resume", "").await.0, 404);
    // no id at all is a 400, not a panic
    for path in ["/api/library/jobs/pause", "/api/library/jobs/resume", "/api/library/jobs//pause", "/api/library/jobs//resume"] {
        let (status, body) = rig.call("POST", path, "").await;
        assert_eq!(status, 400, "{path}");
        assert_eq!(body["error"]["code"], json!("invalid"), "{path}");
    }
    stop(&rig).await;
}

#[tokio::test]
async fn cancel_of_a_paused_job_throws_its_part_away() {
    let _g = LOCK.lock().await;
    let rig = rig("pause2", Setup::new()).await;
    let a = rig.download(json!({"url": rig.origin.url("/slow.zim"), "kind": "zim", "name": "r.zim"})).await;
    let aid = a["id"].as_str().unwrap();
    for _ in 0..200 {
        if rig.job(aid).await.is_some_and(|j| j["state"] == json!("running") && j["bytes"].as_u64().unwrap() > 0) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    rig.call("POST", &format!("/api/library/jobs/{aid}/pause"), "").await;
    let part = part_path(rig.data(), &rig.origin.url("/slow.zim"));
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(part.exists());
    // cancel of a paused job: the part is thrown away
    let (s, v) = rig.call("DELETE", &format!("/api/library/jobs/{aid}"), "").await;
    assert_eq!((s, v["result"]["state"].clone()), (200, json!("cancelled")));
    assert!(!part.exists());
    stop(&rig).await;
}

// ---- uploads

#[tokio::test]
async fn an_upload_is_installed_like_a_download_and_its_name_is_made_safe() {
    let _g = LOCK.lock().await;
    let rig = rig("up", Setup::new()).await;
    let up = |q: &str, body: &[u8]| {
        let (app, cookie, q) = (&rig.app, rig.cookie.clone(), q.to_string());
        let body = body.to_vec();
        async move {
            let r = route(app, "POST", &format!("/api/library/upload?{q}"), Some(&cookie), &body).await;
            (r.status, serde_json::from_slice::<Value>(&r.body).unwrap())
        }
    };
    let (s, v) = up("kind=zim&name=Small%20Pack", b"ZIMDATA").await;
    assert_eq!((s, v["result"]["name"].clone(), v["result"]["bytes"].clone()), (200, json!("Small Pack.zim"), json!(7)), "{v}");
    assert_eq!(std::fs::read(rig.zims().join("Small Pack.zim")).unwrap(), b"ZIMDATA");
    assert_eq!(rig.rescans(), 1);
    assert!(part_files(rig.data()).is_empty());
    // it replaces a file of the same name
    let (s, _) = up("kind=zim&name=Small%20Pack.zim", b"NEWER").await;
    assert_eq!(s, 200);
    assert_eq!(std::fs::read(rig.zims().join("Small Pack.zim")).unwrap(), b"NEWER");
    // names that could leave the folder, or hide, are refused before anything is written
    for bad in ["..%2F..%2Fetc%2Fx.zim", "a%2Fb.zim", "a%5Cb.zim", "..", "x..zim", ".hid.zim", "", "%2Fabs.zim", "a%00b.zim"] {
        let (s, v) = up(&format!("kind=zim&name={bad}"), b"x").await;
        assert_eq!((s, v["error"]["code"].clone()), (400, json!("invalid_name")), "{bad:?}");
    }
    assert_eq!(up("kind=zim", b"x").await.0, 400);
    assert_eq!(up("kind=other&name=a.zim", b"x").await.0, 400);
    // a library package is only put in the docs root, for the browser to install; no rescan, no item
    let (s, v) = up("kind=library&name=a.cache-library", b"PKG").await;
    assert_eq!((s, v["result"]["path"].clone(), v["result"]["bytes"].clone()), (200, json!("incoming/a.cache-library"), json!(3)), "{v}");
    assert_eq!(std::fs::read(rig.data().join("app/docs/incoming/a.cache-library")).unwrap(), b"PKG");
    assert_eq!(rig.rescans(), 2, "{:?}", rig.log());
    assert_eq!(up("kind=library&name=..%2Fx", b"x").await.0, 400);
    let names: Vec<String> = std::fs::read_dir(rig.zims()).unwrap().flatten().map(|e| e.file_name().to_string_lossy().to_string()).collect();
    assert_eq!(names, vec!["Small Pack.zim".to_string()]);
    assert!(part_files(rig.data()).is_empty());
    assert!(!rig.data().parent().unwrap().join("etc").exists());
    // a length is needed, and a body that is not the length it says is refused
    let lib = &rig.app.library;
    let e = lib.upload("kind=zim&name=a.zim", None, Full::new(Bytes::from_static(b"abc"))).await.unwrap_err();
    assert_eq!(e.status, 411);
    let e = lib.upload("kind=zim&name=a.zim", Some(5), Full::new(Bytes::from_static(b"abc"))).await.unwrap_err();
    assert_eq!(e.status, 400);
    let e = lib.upload("kind=zim&name=a.zim", Some(2), Full::new(Bytes::from_static(b"abc"))).await.unwrap_err();
    assert_eq!(e.status, 400);
    assert!(part_files(rig.data()).is_empty(), "{:?}", part_files(rig.data()));
    assert!(!rig.zims().join("a.zim").exists());
    // not signed in
    let r = route(&rig.app, "POST", "/api/library/upload?kind=zim&name=a.zim", None, b"x").await;
    assert_eq!(r.status, 401);
    stop(&rig).await;
}

#[tokio::test]
async fn an_upload_is_refused_with_507_unless_the_disk_has_its_size_and_a_gigabyte_more() {
    let _g = LOCK.lock().await;
    let free = Arc::new(AtomicU64::new((1 << 30) + 9));
    let f2 = free.clone();
    let mut setup = Setup::new();
    setup.options.free_bytes = Some(Arc::new(move |_| Some(f2.load(Ordering::Relaxed))));
    let rig = rig("507", setup).await;
    let q = "/api/library/upload?kind=zim&name=a.zim";
    // 10 bytes need 1 GiB + 10 bytes
    let r = route(&rig.app, "POST", q, Some(&rig.cookie), b"0123456789").await;
    assert_eq!(r.status, 507);
    assert_eq!(serde_json::from_slice::<Value>(&r.body).unwrap()["error"]["code"], "no_space");
    assert!(part_files(rig.data()).is_empty() && !rig.zims().join("a.zim").exists());
    free.store((1 << 30) + 10, Ordering::Relaxed);
    let r = route(&rig.app, "POST", q, Some(&rig.cookie), b"0123456789").await;
    assert_eq!(r.status, 200);
    assert_eq!(std::fs::read(rig.zims().join("a.zim")).unwrap(), b"0123456789");
    stop(&rig).await;
}

// ---- space, library packages, the rescan call

#[tokio::test]
async fn space_tells_free_and_total_bytes_and_a_library_package_waits_in_the_docs_root() {
    let _g = LOCK.lock().await;
    let mut setup = Setup::new();
    let free = Arc::new(AtomicU64::new(1234));
    let f2 = free.clone();
    setup.options.free_bytes = Some(Arc::new(move |_| Some(f2.load(Ordering::Relaxed))));
    setup.options.total_bytes = Some(Arc::new(|_| Some(5678)));
    let rig = rig("space", setup).await;
    let (s, v) = rig.call("GET", "/api/library/space", "").await;
    assert_eq!((s, v["result"].clone()), (200, json!({"free_bytes": 1234, "total_bytes": 5678})), "{v}");
    assert_eq!(route(&rig.app, "GET", "/api/library/space", None, b"").await.status, 401);
    free.store(10 << 30, Ordering::Relaxed);
    // a download of a library package ends in docs/incoming, is not rescanned and does not become an item
    let job = rig.download(json!({"url": rig.origin.url("/big.zim"), "kind": "library", "name": "pack.cache-library"})).await;
    let done = rig.wait_state(job["id"].as_str().unwrap(), &["done", "failed"]).await;
    assert_eq!((done["state"].clone(), done["kind"].clone()), (json!("done"), json!("library")), "{done}");
    assert_eq!(std::fs::read(rig.data().join("app/docs/incoming/pack.cache-library")).unwrap(), content(0, BIG));
    assert_eq!(rig.rescans(), 0, "{:?}", rig.log());
    assert!(part_files(rig.data()).is_empty());
    let (_, v) = rig.call("GET", "/api/library/items", "").await;
    assert!(v["result"].as_array().unwrap().is_empty());
    // the browser asks for the rescan after it has put a library in place
    let (s, v) = rig.call("POST", "/api/library/rescan", "").await;
    assert_eq!((s, v["ok"].clone()), (200, json!(true)), "{v}");
    assert_eq!(rig.rescans(), 1, "{:?}", rig.log());
    assert_eq!(route(&rig.app, "POST", "/api/library/rescan", None, b"").await.status, 401);
    stop(&rig).await;
}

// ---- the rescan op

#[tokio::test]
async fn the_rescan_op_is_refused_from_a_browser_and_never_reaches_the_helper() {
    let _g = LOCK.lock().await;
    let rig = rig("rescan", Setup::new()).await;
    for body in [r#"{"op":"sources.rescan","args":{}}"#, r#"{"op":"sources.rescan","args":{"sources":[]}}"#, r#"{"op":"sources.rescan"}"#] {
        let (s, v) = rig.call("POST", "/api/core", body).await;
        assert_eq!((s, v["ok"].clone(), v["error"]["code"].clone()), (403, json!(false), json!("forbidden")), "{body}");
    }
    assert_eq!(rig.rescans(), 0, "{:?}", rig.log());
    // open, close and setSources are still answered by the server alone
    for op in ["open", "close", "setSources"] {
        let (s, v) = rig.call("POST", "/api/core", &json!({"op": op, "args": {}}).to_string()).await;
        assert_eq!((s, v), (200, json!({"ok": true, "result": null})), "{op}");
    }
    assert!(rig.log().iter().all(|l| !l.starts_with("setSources")), "{:?}", rig.log());
    // the server's own rescan does reach it
    assert_eq!(rig.app.library.rescan().await, Ok(0));
    assert_eq!(rig.rescans(), 1);
    stop(&rig).await;
}

// ---- the catalog fetch

async fn read_all(mut rx: tokio::sync::mpsc::Receiver<std::io::Result<Bytes>>) -> (Vec<u8>, bool) {
    let mut got = vec![];
    while let Some(item) = rx.recv().await {
        match item {
            Ok(b) => got.extend_from_slice(&b),
            Err(_) => return (got, true),
        }
    }
    (got, false)
}

#[tokio::test]
async fn fetch_reads_allow_listed_hosts_only_and_holds_the_size_cap() {
    let _g = LOCK.lock().await;
    let mut setup = Setup::new();
    setup.options.fetch_hosts = Some(vec!["127.0.0.1".to_string()]);
    setup.options.fetch_max = Some(1_000_000);
    let rig = rig("fetch", setup).await;
    let get = |url: String| {
        let (app, cookie) = (&rig.app, rig.cookie.clone());
        async move { route(app, "GET", &format!("/api/fetch?url={}", enc(&url)), Some(&cookie), b"").await }
    };
    let code = |r: &cache_server::http::Reply| serde_json::from_slice::<Value>(&r.body).unwrap()["error"]["code"].clone();

    // allowed: the body comes through with its type
    let r = get(rig.origin.url("/cat.xml")).await;
    assert_eq!(r.status, 200);
    assert!(r.headers.iter().any(|(k, v)| *k == "Content-Type" && v == "application/atom+xml"));
    assert!(r.headers.iter().any(|(k, v)| *k == "Content-Security-Policy" && v.contains("sandbox")));
    assert_eq!(read_all(r.stream.unwrap()).await, (b"<feed/>".to_vec(), false));
    // a redirect that stays on the list is followed
    let r = get(rig.origin.url("/redir-ok")).await;
    assert_eq!(r.status, 200);
    assert_eq!(read_all(r.stream.unwrap()).await.0, b"<feed/>");
    // a redirect off the list is not
    let r = get(rig.origin.url("/redir-evil")).await;
    assert_eq!((r.status, code(&r)), (403, json!("host_not_allowed")));
    // hosts that are not on the list, by name or by address
    for u in ["https://example.com/catalog", "https://download.kiwix.org/zim/x.zim", &format!("http://localhost:{}/cat.xml", rig.origin.port)] {
        let r = get(u.to_string()).await;
        assert_eq!((r.status, code(&r)), (403, json!("host_not_allowed")), "{u}");
    }
    // addresses that are not addresses, or could be read two ways
    for u in ["", "cat.xml", "file:///etc/passwd", "ftp://127.0.0.1/x", "http://127.0.0.1@evil.invalid/x", "http://127.0.0.1\\@evil.invalid/x"] {
        let r = get(u.to_string()).await;
        assert_eq!((r.status, code(&r)), (400, json!("invalid")), "{u:?}");
    }
    let r = route(&rig.app, "GET", "/api/fetch", Some(&rig.cookie), b"").await;
    assert_eq!(r.status, 400);
    // signed in only
    let r = route(&rig.app, "GET", &format!("/api/fetch?url={}", enc(&rig.origin.url("/cat.xml"))), None, b"").await;
    assert_eq!(r.status, 401);
    // the cap: an answer that says it is too big is refused; one that grows past it is cut off
    let r = get(rig.origin.url("/huge-len")).await;
    assert_eq!((r.status, code(&r)), (413, json!("too_large")));
    let r = get(rig.origin.url("/endless")).await;
    assert_eq!(r.status, 200);
    let (got, cut) = read_all(r.stream.unwrap()).await;
    assert!(cut && got.len() <= 1_000_000, "{} bytes, cut {cut}", got.len());
    // an error from the host
    let r = get(rig.origin.url("/nothing")).await;
    assert_eq!((r.status, code(&r)), (502, json!("upstream_status")));
    stop(&rig).await;
}

#[tokio::test]
async fn fetch_scopes_read_other_servers_by_path_and_type_and_never_a_private_address() {
    let _g = LOCK.lock().await;
    let mut setup = Setup::new();
    setup.options.fetch_allow_private = true; // the test origin is on this machine
    setup.options.fetch_deadline = Some(Duration::from_secs(1));
    let rig = rig("fetch-scopes", setup).await;
    let get = |scope: &str, url: String| {
        let (app, cookie, scope) = (&rig.app, rig.cookie.clone(), scope.to_string());
        async move { route(app, "GET", &format!("/api/fetch?scope={scope}&url={}", enc(&url)), Some(&cookie), b"").await }
    };
    let code = |r: &cache_server::http::Reply| serde_json::from_slice::<Value>(&r.body).unwrap()["error"]["code"].clone();

    // video: a PeerTube site's API and caption files, and a redirect off those paths (its object storage)
    for (path, want) in [("/api/v1/videos/abc/captions", r#"{"data":[]}"#), ("/lazy-static/c.vtt", "WEBVTT\n"), ("/static/to-bucket", "WEBVTT\n")] {
        let r = get("video", rig.origin.url(path)).await;
        assert_eq!(r.status, 200, "{path}");
        assert!(r.headers.iter().any(|(k, v)| *k == "X-Content-Type-Options" && v == "nosniff"));
        assert_eq!(read_all(r.stream.unwrap()).await, (want.as_bytes().to_vec(), false), "{path}");
    }
    // not on those paths, or not a kind of thing a video scope hands on
    let r = get("video", rig.origin.url("/cat.xml")).await;
    assert_eq!((r.status, code(&r)), (403, json!("host_not_allowed")));
    for path in ["/static/x.bin", "/api/v1/page"] {
        let r = get("video", rig.origin.url(path)).await;
        assert_eq!((r.status, code(&r)), (415, json!("unsupported_type")), "{path}");
    }
    // user: any path on a public address (here this machine, by the test switch), still only readable types and a small size
    let r = get("user", rig.origin.url("/cat.xml")).await;
    assert_eq!(read_all(r.stream.unwrap()).await.0, b"<feed/>");
    let r = get("user", rig.origin.url("/huge-len")).await;
    assert_eq!((r.status, code(&r)), (413, json!("too_large")));
    // one deadline for a whole read: a trickle is cut off when it passes (here 1 s, not the 90 s of the real server)
    let r = get("user", rig.origin.url("/trickle")).await;
    assert_eq!(r.status, 200);
    let t0 = std::time::Instant::now();
    let (got, cut) = read_all(r.stream.unwrap()).await;
    assert!(cut && got.len() < 90 && t0.elapsed() < Duration::from_secs(4), "{} bytes, cut {cut}, {:?}", got.len(), t0.elapsed());
    // models: Hugging Face and the catalog hosts only
    let r = get("models", rig.origin.url("/cat.xml")).await;
    assert_eq!((r.status, code(&r)), (403, json!("host_not_allowed")));
    // a name for a scope that does not exist
    let r = get("everything", rig.origin.url("/cat.xml")).await;
    assert_eq!((r.status, code(&r)), (400, json!("invalid")));
    stop(&rig).await;
}

#[tokio::test]
async fn fetch_scopes_refuse_this_machine_and_the_user_scope_can_be_switched_off() {
    let _g = LOCK.lock().await;
    let mut setup1 = Setup::new();
    setup1.options.fetch_allow_private = false;
    let rig1 = rig("fetch-private", setup1).await;
    let code = |r: &cache_server::http::Reply| serde_json::from_slice::<Value>(&r.body).unwrap()["error"]["code"].clone();
    // without the test switch an address on this machine is refused in every scope but catalog, by name and by number
    for scope in ["video", "user", "models"] {
        for u in [rig1.origin.url("/api/v1/videos/abc/captions"), format!("http://localhost:{}/api/v1/x", rig1.origin.port), "https://192.168.1.240/api/v1/x".into(), "https://169.254.169.254/latest".into()] {
            let r = route(&rig1.app, "GET", &format!("/api/fetch?scope={scope}&plain=1&url={}", enc(&u)), Some(&rig1.cookie), b"").await;
            assert!(r.status == 403 || r.status == 400, "{scope} {u}: {}", r.status);
            assert_ne!(r.status, 200);
        }
    }
    let r = route(&rig1.app, "GET", &format!("/api/fetch?scope=user&url={}", enc(&rig1.origin.url("/cat.xml"))), Some(&rig1.cookie), b"").await;
    assert_eq!((r.status, code(&r)), (403, json!("host_not_allowed")));
    // a number written in hex passes the name check; the connect-time check sees 127.0.0.1 and refuses it, with no connection made
    for scope in ["user", "video"] {
        let u = "https://0x7f.0x0.0x0.0x1/api/v1/x";
        let r = route(&rig1.app, "GET", &format!("/api/fetch?scope={scope}&url={}", enc(u)), Some(&rig1.cookie), b"").await;
        assert_eq!((r.status, code(&r)), (403, json!("host_not_allowed")), "{scope}");
    }
    stop(&rig1).await;

    let mut setup = Setup::new();
    setup.options.fetch_allow_private = true;
    setup.options.fetch_user = Some(false);
    let rig2 = rig("fetch-user-off", setup).await;
    let r = route(&rig2.app, "GET", &format!("/api/fetch?scope=user&url={}", enc(&rig2.origin.url("/cat.xml"))), Some(&rig2.cookie), b"").await;
    assert_eq!((r.status, code(&r)), (403, json!("scope_off")));
    // the other scopes do not depend on it
    let r = route(&rig2.app, "GET", &format!("/api/fetch?scope=video&url={}", enc(&rig2.origin.url("/lazy-static/c.vtt"))), Some(&rig2.cookie), b"").await;
    assert_eq!(r.status, 200);
    stop(&rig2).await;
}

#[tokio::test]
async fn downloads_never_connect_to_a_private_address_even_after_a_redirect() {
    let _g = LOCK.lock().await;
    let mut setup = Setup::new();
    setup.options.fetch_allow_private = false;
    // the test origin stands in for a catalog host: the one exception to the rule
    setup.options.fetch_hosts = Some(vec!["127.0.0.1".to_string()]);
    let rig = rig("dl-public", setup).await;
    let post = |body: Value| {
        let rig = &rig;
        async move { rig.call("POST", "/api/library/download", &body.to_string()).await }
    };
    // an address a tab names: LAN, loopback (by number and by name), metadata, Tailscale, an address in another spelling
    for u in [
        "https://192.168.1.240/x.zim",
        "https://10.0.0.5/x.zim",
        "https://127.0.0.2/x.zim",
        &format!("http://localhost:{}/pub.zim", rig.origin.port),
        "https://169.254.169.254/latest/meta-data",
        "https://100.64.0.4/x.zim",
        "https://2130706433/x.zim",
        "https://nas.local/x.zim",
    ] {
        let (s, v) = post(json!({"url": u, "kind": "zim", "name": "a.zim"})).await;
        assert_eq!((s, v["error"]["code"].clone()), (400, json!("invalid")), "{u}");
    }
    // an icon address that is private
    let (s, v) = post(json!({"url": rig.origin.url("/pub.zim"), "kind": "zim", "name": "a.zim", "icon_url": "https://192.168.1.1/i.png"})).await;
    assert_eq!((s, v["error"]["code"].clone()), (400, json!("invalid")));
    // a redirect from an allowed address to a private one is refused when the connection is made
    for (path, name) in [("/redir-private", "r1.zim"), ("/redir-meta", "r2.zim")] {
        let job = rig.download(json!({"url": rig.origin.url(path), "kind": "zim", "name": name})).await;
        let j = rig.wait_state(job["id"].as_str().unwrap(), &["failed", "done"]).await;
        assert_eq!(j["state"], json!("failed"), "{path}: {j}");
        assert!(j["error"].as_str().unwrap().contains("not on the public internet") || j["error"].as_str().unwrap().contains("not an address"), "{path}: {j}");
    }
    assert!(!rig.zims().join("r1.zim").exists() && !rig.zims().join("r2.zim").exists());
    assert_eq!(rig.origin.requests("/pub.zim").len(), 0);
    // an allowed address and a public one still pass
    let job = rig.download(json!({"url": rig.origin.url("/pub.zim"), "kind": "library", "name": "ok.cache-library"})).await;
    rig.wait_state(job["id"].as_str().unwrap(), &["done"]).await;
    let (s, v) = post(json!({"url": "https://download.kiwix.org/zim/x.zim", "kind": "zim", "name": "pub.zim"})).await;
    assert_eq!((s, v["ok"].clone()), (200, json!(true)));
    rig.call("DELETE", &format!("/api/library/jobs/{}", v["result"]["id"].as_str().unwrap()), "").await;
    stop(&rig).await;
}

// ---- Kiwix mirrors (the metalink)

/// Starts a ZIM download of `/mz-<scenario>/m.zim` and waits for its end.
async fn mirror_job(rig: &Rig, scn: &str) -> Value {
    let url = rig.origin.url(&format!("/mz-{scn}/m.zim"));
    let job = rig.download(json!({"url": url, "kind": "zim", "name": "m.zim"})).await;
    rig.wait_state(job["id"].as_str().unwrap(), &["done", "failed"]).await
}

#[tokio::test]
async fn the_main_mirror_answers_404_and_the_second_serves_the_file_verified_by_the_metalink_hash() {
    let _g = LOCK.lock().await;
    let rig = rig("mz-nf1", Setup::new()).await;
    let j = mirror_job(&rig, "nf1").await;
    assert_eq!(j["state"], json!("done"), "{j}");
    assert_eq!(std::fs::read(rig.zims().join("m.zim")).unwrap(), content(0, MZ));
    assert_eq!(rig.origin.requests("/mz-nf1/mirror2/m.zim").len(), 1);
    stop(&rig).await;
}

#[tokio::test]
async fn when_every_mirror_answers_404_the_job_says_the_file_is_not_on_the_download_servers_yet() {
    let _g = LOCK.lock().await;
    let rig = rig("mz-all404", Setup::new()).await;
    let j = mirror_job(&rig, "all404").await;
    assert_eq!(j["state"], json!("failed"), "{j}");
    assert_eq!(j["error"], json!("This file isn't on the download servers yet. Try again later."));
    assert!(!rig.zims().join("m.zim").exists());
    stop(&rig).await;
}

#[tokio::test]
async fn a_mirror_that_drops_the_connection_mid_body_is_continued_on_the_next_with_a_range_request() {
    let _g = LOCK.lock().await;
    let rig = rig("mz-cut1", Setup::new()).await;
    let j = mirror_job(&rig, "cut1").await;
    assert_eq!(j["state"], json!("done"), "{j}");
    assert_eq!(std::fs::read(rig.zims().join("m.zim")).unwrap(), content(0, MZ));
    assert_eq!(rig.origin.requests("/mz-cut1/mirror1/m.zim"), vec![None]);
    assert_eq!(rig.origin.requests("/mz-cut1/mirror2/m.zim"), vec![Some(format!("bytes={MZ_CUT}-"))]);
    stop(&rig).await;
}

#[tokio::test]
async fn without_a_metalink_the_redirect_and_the_published_sha256_work_as_before() {
    let _g = LOCK.lock().await;
    let rig = rig("mz-nometa", Setup::new()).await;
    let j = mirror_job(&rig, "nometa").await;
    assert_eq!(j["state"], json!("done"), "{j}");
    assert_eq!(std::fs::read(rig.zims().join("m.zim")).unwrap(), content(0, MZ));
    stop(&rig).await;
}

#[test]
fn the_fetch_allow_list_is_exactly_the_hosts_the_apps_catalogues_use() {
    assert_eq!(FETCH_HOSTS, ["opds.library.kiwix.org", "data.cached.info", "cache.echo6.co"]);
    assert_eq!(cache_server::fetch::FETCH_MAX_BYTES, 50 << 20);
}

// ---- what is installed

#[tokio::test]
async fn item_icons_require_session_and_existing_items() {
    let _g = LOCK.lock().await;
    let mut setup = Setup::new();
    setup.seed = Some(Box::new(|data, _| {
        std::fs::write(data.join("app/docs/zims/maps.zim"), b"zim").unwrap();
        std::fs::create_dir_all(data.join("app/docs/libraries/guide/shard")).unwrap();
    }));
    let rig = rig("item-icons", setup).await;
    let png = base64::engine::general_purpose::STANDARD.decode(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=",
    ).unwrap();
    let body_of = |bytes: &[u8]| json!({"png": base64::engine::general_purpose::STANDARD.encode(bytes)}).to_string();
    let body = body_of(&png);
    let (status, listed) = rig.call("GET", "/api/library/items", "").await;
    assert_eq!(status, 200);
    let items = listed["result"].as_array().unwrap();
    assert_eq!(items.len(), 2);
    for item in items {
        let id = item["id"].as_str().unwrap();
        let endpoint = format!("/api/library/items/{id}/icon");
        assert_eq!(route(&rig.app, "POST", &endpoint, None, body.as_bytes()).await.status, 401);
        let (status, result) = rig.call("POST", &endpoint, &body).await;
        assert_eq!((status, result["result"].clone()), (200, json!({"saved": true, "id": id})), "{result}");
        let path = if item["kind"] == "zim" {
            rig.zims().join("maps.zim.icon.png")
        } else {
            rig.data().join("app/docs/libraries/guide/icon.png")
        };
        assert_eq!(std::fs::read(&path).unwrap(), png);
        assert!(!std::fs::read_dir(path.parent().unwrap()).unwrap().flatten()
            .any(|entry| entry.file_name().to_string_lossy().starts_with(".icon-")), "temporary writes must be cleaned up");

        let mut too_wide = png.clone();
        too_wide[16..20].copy_from_slice(&257_u32.to_be_bytes());
        let mut zero_height = png.clone();
        zero_height[20..24].copy_from_slice(&0_u32.to_be_bytes());
        for (invalid, expected) in [
            ("{}".to_string(), 400),
            (json!({"png": "not base64!"}).to_string(), 400),
            (body_of(b"not a PNG"), 400),
            (json!({"png": base64::engine::general_purpose::STANDARD.encode(&png), "path": "../outside"}).to_string(), 400),
            (body_of(&too_wide), 400),
            (body_of(&zero_height), 400),
            (body_of(&vec![0; 512 * 1024 + 1]), 413),
            (" ".repeat((1 << 20) + 1), 413),
        ] {
            assert_eq!(rig.call("POST", &endpoint, &invalid).await.0, expected);
            assert_eq!(std::fs::read(&path).unwrap(), png, "rejected input must preserve the saved icon");
        }
    }
    for (path, expected) in [
        ("/api/library/items/icon", 400),
        ("/api/library/items//icon", 400),
        ("/api/library/items/../outside/icon", 400),
        ("/api/library/items/..%2Foutside/icon", 404),
        ("/api/library/items/library-0000000000000000/icon", 404),
    ] {
        assert_eq!(rig.call("POST", path, &body).await.0, expected, "{path}");
    }
    for item in items {
        let id = item["id"].as_str().unwrap();
        assert_eq!(rig.call("DELETE", &format!("/api/library/items/{id}"), "").await.0, 200);
        assert_eq!(rig.call("POST", &format!("/api/library/items/{id}/icon"), &body).await.0, 404);
    }
    assert!(!rig.zims().join("maps.zim").exists());
    assert!(!rig.zims().join("maps.zim.icon.png").exists());
    assert!(!rig.data().join("app/docs/libraries/guide").exists());
    stop(&rig).await;
}

#[tokio::test]
async fn items_list_what_is_installed_and_remove_takes_files_sidecars_and_index() {
    let _g = LOCK.lock().await;
    let mut setup = Setup::new();
    setup.status = Some(
        json!([{"id": "u1", "kind": "zim", "path": "/somewhere/zims/a.zim", "title": "Alpha Wiki"},
               {"id": "u2", "kind": "library", "path": "/somewhere/libraries/guide/shard", "title": "The Guide"}])
        .to_string(),
    );
    setup.seed = Some(Box::new(|data, _| {
        let zims = data.join("app/docs/zims");
        std::fs::write(zims.join("a.zim"), b"0123456789").unwrap();
        std::fs::write(zims.join("a.zim.origin.json"), b"{}").unwrap();
        std::fs::write(zims.join("a.zim.icon.png"), b"png").unwrap();
        std::fs::write(zims.join("b.zim"), b"bb").unwrap();
        std::fs::write(zims.join(".hidden.zim"), b"h").unwrap();
        std::fs::write(zims.join("notes.txt"), b"n").unwrap();
        std::fs::create_dir_all(data.join("app/support/indexes/a.zim.idx")).unwrap();
        std::fs::write(data.join("app/support/indexes/a.zim.idx/seg"), b"i").unwrap();
        let g = data.join("app/docs/libraries/guide");
        std::fs::create_dir_all(g.join("shard")).unwrap();
        std::fs::create_dir_all(g.join("index")).unwrap();
        std::fs::write(g.join("shard/s"), b"12345").unwrap();
        std::fs::write(g.join("index/i"), b"123").unwrap();
        std::fs::write(g.join("cache-library.json"), b"{}").unwrap();
        std::fs::create_dir_all(data.join("app/docs/libraries/noshard")).unwrap();
    }));
    let rig = rig("items", setup).await;
    let (s, v) = rig.call("GET", "/api/library/items", "").await;
    assert_eq!(s, 200);
    let items = v["result"].as_array().unwrap().clone();
    let view: Vec<(String, String, String, u64, String)> = items
        .iter()
        .map(|i| (i["kind"].as_str().unwrap().into(), i["name"].as_str().unwrap().into(), i["title"].as_str().unwrap().into(), i["bytes"].as_u64().unwrap(), i["path"].as_str().unwrap().into()))
        .collect();
    assert_eq!(
        view,
        vec![
            ("zim".into(), "a.zim".into(), "Alpha Wiki".into(), 10, "app/docs/zims/a.zim".into()),
            ("zim".into(), "b.zim".into(), "b.zim".into(), 2, "app/docs/zims/b.zim".into()),
            ("library".into(), "guide".into(), "The Guide".into(), 5 + 3 + 2, "app/docs/libraries/guide".into()),
        ]
    );
    let ids: Vec<&str> = items.iter().map(|i| i["id"].as_str().unwrap()).collect();
    assert!(ids.iter().all(|i| i.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')));

    // remove the first ZIM: file, both sidecars and its index folder go; the rest stays
    let (s, v) = rig.call("DELETE", &format!("/api/library/items/{}", ids[0]), "").await;
    assert_eq!((s, v["result"]["removed"].clone()), (200, json!(true)), "{v}");
    let zims = rig.zims();
    for gone in ["a.zim", "a.zim.origin.json", "a.zim.icon.png"] {
        assert!(!zims.join(gone).exists(), "{gone}");
    }
    assert!(!rig.data().join("app/support/indexes/a.zim.idx").exists());
    assert!(zims.join("b.zim").exists() && zims.join(".hidden.zim").exists() && zims.join("notes.txt").exists());
    assert_eq!(rig.rescans(), 1);
    assert_eq!(rig.call("DELETE", &format!("/api/library/items/{}", ids[0]), "").await.0, 404);
    assert_eq!(rig.call("DELETE", "/api/library/items/zim-0000000000000000", "").await.0, 404);
    assert_eq!(rig.call("DELETE", "/api/library/items/..%2F..", "").await.0, 404);

    // refused while a download of the same item is running
    let job = rig.download(json!({"url": rig.origin.url("/slow.zim"), "kind": "zim", "name": "b.zim"})).await;
    let jid = job["id"].as_str().unwrap();
    rig.wait_state(jid, &["running"]).await;
    let (s, v) = rig.call("DELETE", &format!("/api/library/items/{}", ids[1]), "").await;
    assert_eq!((s, v["error"]["code"].clone()), (409, json!("busy")));
    assert!(zims.join("b.zim").exists());
    assert_eq!(rig.call("DELETE", &format!("/api/library/jobs/{jid}"), "").await.0, 200);
    rig.wait_state(jid, &["cancelled"]).await;
    let (s, _) = rig.call("DELETE", &format!("/api/library/items/{}", ids[1]), "").await;
    assert_eq!(s, 200);
    assert!(!zims.join("b.zim").exists());

    // a library goes with its folder (shard, index, settings)
    let (s, _) = rig.call("DELETE", &format!("/api/library/items/{}", ids[2]), "").await;
    assert_eq!(s, 200);
    assert!(!rig.data().join("app/docs/libraries/guide").exists());
    assert!(rig.data().join("app/docs/libraries/noshard").exists());
    let (_, v) = rig.call("GET", "/api/library/items", "").await;
    assert_eq!(v["result"], json!([]));
    stop(&rig).await;
}

// ---- Clean up

#[tokio::test]
async fn recovery_failure_preserves_cleanup_estimate_and_removes_library_leftovers() {
    let _g = LOCK.lock().await;
    let rig = rig("cleanup_recovery_failure", Setup::new()).await;
    let failed = rig.data().join("app/support/fixture-recovery-failure");
    std::fs::write(failed, "").unwrap();
    let orphan = rig.data().join("tmp/dl-0123456789abcdef.part");
    std::fs::write(&orphan, vec![7u8; 700]).unwrap();
    let (s, v) = rig.call("GET", "/api/library/cleanup", "").await;
    assert_eq!(s, 200, "{v}");
    assert_eq!(v["result"]["bytes"], 700);
    assert_eq!(v["result"]["has_due"], true);
    let (s, v) = rig.call("POST", "/api/library/cleanup", "").await;
    assert_eq!(s, 200, "{v}");
    assert!(v["result"]["freed"].as_u64().unwrap() >= 700);
    assert_eq!(v["result"]["has_due"], true);
    assert_eq!(v["result"]["recovery_warning"], true);
    assert!(!orphan.exists());
    stop(&rig).await;
}

#[tokio::test]
async fn clean_up_removes_orphan_download_parts_and_keeps_a_paused_downloads_part_and_fresh_uploads() {
    let _g = LOCK.lock().await;
    let rig = rig("cleanup", Setup::new()).await;
    assert_eq!(route(&rig.app, "GET", "/api/library/cleanup", None, b"").await.status, 401);
    assert_eq!(route(&rig.app, "POST", "/api/library/cleanup", None, b"").await.status, 401);
    // a paused download keeps its part file
    let a = rig.download(json!({"url": rig.origin.url("/slow.zim"), "kind": "zim", "name": "p.zim"})).await;
    let aid = a["id"].as_str().unwrap();
    for _ in 0..200 {
        if rig.job(aid).await.is_some_and(|j| j["state"] == json!("running") && j["bytes"].as_u64().unwrap() > 0) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    // running: Clean up waits
    let retired = rig.data().join("app/docs/packs");
    std::fs::create_dir_all(&retired).unwrap();
    std::fs::write(retired.join("obsolete.pack"), vec![1; 300]).unwrap();
    let stranded_dir = rig.data().join("app/support/layers/store-share/trails");
    std::fs::create_dir_all(&stranded_dir).unwrap();
    let mut dead = std::process::Command::new("true").spawn().unwrap();
    let dead_pid = dead.id(); dead.wait().unwrap();
    let stranded = stranded_dir.join(format!(".phone.sqlite.tmp{dead_pid}"));
    std::fs::write(&stranded, vec![1; 200]).unwrap();
    let live = stranded_dir.join(format!(".phone.sqlite.tmp{}", std::process::id()));
    std::fs::write(&live, b"live writer").unwrap();
    let expired = rig.data().join("app/support/fixture-expired");
    std::fs::write(&expired, b"retained until cleanup").unwrap();
    assert_eq!(rig.call("POST", "/api/library/cleanup", "").await.0, 409);
    assert!(expired.exists());
    assert!(!rig.log().iter().any(|op| op.starts_with("recovery.sweep ")));
    assert!(retired.exists() && stranded.exists() && live.exists());
    let (s, _) = rig.call("POST", &format!("/api/library/jobs/{aid}/pause"), "").await;
    assert_eq!(s, 200);
    tokio::time::sleep(Duration::from_millis(300)).await;
    let kept = part_path(rig.data(), &rig.origin.url("/slow.zim"));
    assert!(kept.exists());
    // an orphan download part, a fresh upload part and an installed file
    let orphan = rig.data().join("tmp/dl-0123456789abcdef.part");
    std::fs::write(&orphan, vec![7u8; 700]).unwrap();
    let upload = rig.data().join("tmp/up-fresh.part");
    std::fs::write(&upload, vec![7u8; 50]).unwrap();
    std::fs::write(rig.zims().join("keep.zim"), vec![1u8; 100]).unwrap();
    let (s, v) = rig.call("GET", "/api/library/cleanup", "").await;
    assert_eq!((s, v["result"].clone()), (200, json!({"bytes": 1200, "has_due": true})), "{v}");
    assert!(retired.exists() && stranded.exists() && expired.exists());
    let (s, v) = rig.call("POST", "/api/library/cleanup", "").await;
    assert_eq!(s, 200, "{v}");
    assert!(v["result"]["freed"].as_u64().unwrap() >= 1200);
    assert!(!expired.exists());
    assert!(!retired.exists() && !stranded.exists() && live.exists());
    assert!(!orphan.exists() && kept.exists() && upload.exists() && rig.zims().join("keep.zim").exists());
    assert_eq!(rig.call("GET", "/api/library/cleanup", "").await.1["result"], json!({"bytes": 0}));
    rig.call("DELETE", &format!("/api/library/jobs/{aid}"), "").await;
    stop(&rig).await;
}

// ---- the server's own app log (Settings > Storage > Advanced in the browser)

#[tokio::test]
async fn the_app_log_is_signed_in_only_has_a_level_and_clears() {
    let _g = LOCK.lock().await;
    let rig = rig("applog", Setup::new()).await;
    for (m, p) in [("GET", "/api/log"), ("DELETE", "/api/log"), ("GET", "/api/log/level"), ("PUT", "/api/log/level")] {
        assert_eq!(route(&rig.app, m, p, None, b"{}").await.status, 401, "{m} {p}");
    }
    assert_eq!(rig.call("GET", "/api/log/level", "").await.1["result"]["level"], json!("standard"));
    assert_eq!(rig.call("PUT", "/api/log/level", r#"{"level":"loud"}"#).await.0, 400);
    let (s, v) = rig.call("PUT", "/api/log/level", r#"{"level":"minimal"}"#).await;
    assert_eq!((s, v["result"]["level"].clone()), (200, json!("minimal")), "{v}");
    // the level is kept in the data folder
    assert_eq!(cache_server::applog::AppLog::open(rig.data().join("log")).level().name(), "minimal");
    // a Standard line (Clean up) is not written at Minimal
    rig.call("POST", "/api/library/cleanup", "").await;
    let text = rig.call("GET", "/api/log", "").await.1["result"]["text"].as_str().unwrap().to_string();
    assert!(text.contains("Log level: minimal") && !text.contains("Clean up freed"), "{text}");
    rig.call("PUT", "/api/log/level", r#"{"level":"standard"}"#).await;
    rig.call("POST", "/api/library/cleanup", "").await;
    let text = rig.call("GET", "/api/log", "").await.1["result"]["text"].as_str().unwrap().to_string();
    assert!(text.contains("Clean up freed 0 bytes"), "{text}");
    // clear leaves one line saying so, and the level stays
    let (s, _) = rig.call("DELETE", "/api/log", "").await;
    assert_eq!(s, 200);
    let v = rig.call("GET", "/api/log", "").await.1;
    let text = v["result"]["text"].as_str().unwrap();
    assert!(text.contains("Log cleared") && !text.contains("Clean up freed"), "{text}");
    assert_eq!(rig.call("GET", "/api/log/level", "").await.1["result"]["level"], json!("standard"));
    stop(&rig).await;
}

#[tokio::test]
async fn the_sync_engines_log_lines_from_the_helper_reach_cache_log() {
    let _g = LOCK.lock().await;
    let rig = rig("enginelog", Setup::new()).await;
    rig.call("POST", "/api/core", r#"{"op":"emitlog","args":{"line":"sync open: folder ready +12 ms"}}"#).await;
    let mut text = String::new();
    for _ in 0..100 {
        text = rig.call("GET", "/api/log", "").await.1["result"]["text"].as_str().unwrap_or("").to_string();
        if text.contains("sync open: folder ready +12 ms") {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
    assert!(text.contains("SYNC sync open: folder ready +12 ms"), "{text}");
    assert!(!text.contains("cache-log:"), "the prefix is not part of the line: {text}");
    stop(&rig).await;
}

#[test]
fn the_app_log_is_size_capped_and_redacts_secrets() {
    use cache_server::applog::{redact, AppLog, Level, FILES};
    let d = Dir::new("applog-cap");
    let log = AppLog::with_file_bytes(d.0.join("log"), 2000);
    for i in 0..400 {
        log.add(Level::Standard, "T", &format!("line number {i} with some padding to take room"));
    }
    assert!(log.bytes() <= 2000 * FILES as u64 + 200, "{}", log.bytes());
    let text = log.text();
    assert!(text.contains("line number 399") && !text.contains("line number 0 "), "newest kept, oldest gone");
    assert!(!d.0.join("log/cache.2.log").exists());
    // Detailed lines wait for Detailed
    log.add(Level::Detailed, "T", "detailed-only");
    assert!(!log.text().contains("detailed-only"));
    log.set_level(Level::Detailed);
    log.add(Level::Detailed, "T", "detailed-only");
    assert!(log.text().contains("detailed-only"));
    // Everything remembers the level before it
    log.set_level(Level::Everything);
    assert!(log.everything_until().is_some());
    // secrets
    assert_eq!(redact("GET https://x.org/a/b?key=abc&t=1 ok"), "GET https://x.org/a/b?[hidden] ok");
    assert_eq!(redact("login password=hunter2 done"), "login password=[hidden] done");
    assert_eq!(redact("Authorization: Bearer abc.def end"), "Authorization: Bearer [hidden] end");
    assert_eq!(redact("a plain line"), "a plain line");
}
