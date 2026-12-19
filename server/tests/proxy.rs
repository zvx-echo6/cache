//! The /api/core proxy against a fake helper (testbin/fake_helper.rs) that speaks the helper's line protocol.

use cache_server::auth::{Auth, Sessions, StoredPassword};
use cache_server::helper::{Helper, HelperConfig};
use cache_server::http::{route, App, Reply};
use cache_server::library::Library;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

struct Dir(PathBuf);
impl Dir {
    fn new(tag: &str) -> Dir {
        let p = std::env::temp_dir().join(format!("cache-test-proxy-{}-{tag}", std::process::id()));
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
}

impl Rig {
    fn log(&self) -> Vec<String> {
        std::fs::read_to_string(self.dir.0.join("ops.log")).unwrap_or_default().lines().map(str::to_string).collect()
    }

    async fn core(&self, body: &str) -> (u16, Value) {
        let r = route(&self.app, "POST", "/api/core", Some(&self.cookie), body.as_bytes()).await;
        (r.status, serde_json::from_slice(&r.body).unwrap())
    }
}

async fn rig(tag: &str, sources: Option<&str>) -> Rig {
    let dir = Dir::new(tag);
    // FAKE_* reach the child through the environment it inherits; the tests use one process-wide log per rig dir, so set them
    // right before each start (the tests in this file run their rigs one after another under LOCK).
    std::env::set_var("FAKE_LOG", dir.0.join("ops.log"));
    std::env::set_var("FAKE_MARKER", dir.0.join("marker"));
    if let Some(s) = sources {
        std::fs::write(dir.0.join("sources.json"), s).unwrap();
    }
    let mut cfg = HelperConfig::new(PathBuf::from(env!("CARGO_BIN_EXE_fake-helper")), PathBuf::from("libfake"), dir.0.join("sources.json"));
    cfg.app_dirs = Some((PathBuf::from("/app/support"), PathBuf::from("/app/docs")));
    cfg.data_dir = Some(PathBuf::from("/var/lib/cache-app"));
    cfg.shim = PathBuf::from("/opt/cache/lib/libvalhalla_shim.so");
    cfg.backoff = vec![Duration::from_millis(50), Duration::from_millis(100)];
    cfg.ready_timeout = Duration::from_secs(10);
    cfg.stop_wait = Duration::from_secs(5);
    let helper = Helper::start(cfg).await;
    let auth = Auth::new(Some(StoredPassword::new("pw").unwrap()), Sessions::load(&dir.0.join("sessions.json")), false);
    let library = Library::new(dir.0.clone(), Some(helper.clone()));
    let embed = cache_server::embed::EmbedService::new(dir.0.clone(), dir.0.join("none.so"));
    let llm = cache_server::llm::LlmService::new(dir.0.clone(), dir.0.join("none.so"), "bge-m3-Q8_0.gguf".into());
    let build = cache_server::libbuild::BuildService::new(dir.0.clone(), library.clone(), Arc::new(embed.clone()), Default::default()).unwrap();
    let app = App { auth: Arc::new(auth), helper: Some(helper), web: dir.0.join("web"), library, embed, llm, build };
    let r: Reply = route(&app, "POST", "/auth/login", None, br#"{"password":"pw"}"#).await;
    assert_eq!(r.status, 204);
    let cookie = r.headers.iter().find(|(k, _)| *k == "Set-Cookie").unwrap().1.split(';').next().unwrap().to_string();
    Rig { dir, app, cookie }
}

fn open_args(line: &str) -> Value {
    serde_json::from_str(line.strip_prefix("open ").expect("an open line")).unwrap()
}

static LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

#[tokio::test]
async fn notebook_entry_fields_keep_auth_like_names() {
    let _g = LOCK.lock().await;
    let rig = rig("notebook-entry-fields", None).await;
    let _ = rig.core(r#"{"op":"notebook","args":{"op":"entry_save","owner_checked":true,"args":{"notebook_id":"book","owner_checked":true,"values":{"fresh_ok":"entry value","owner_checked":false}}}}"#).await;
    let forwarded = rig.log().into_iter().find(|line| line.starts_with("notebook ")).unwrap();
    let args: Value = serde_json::from_str(forwarded.strip_prefix("notebook ").unwrap()).unwrap();
    rig.app.helper.as_ref().unwrap().shutdown().await;
    assert_eq!(args, json!({"op":"entry_save","args":{"notebook_id":"book","values":{"fresh_ok":"entry value","owner_checked":false}}}));
}

#[tokio::test]
async fn owner_assertions_are_removed_from_unlisted_ops() {
    let _g = LOCK.lock().await;
    let rig = rig("all-op-proof", None).await;
    let (_, echoed) = rig.core(r#"{"op":"echo","args":{"fresh_ok":true,"owner_checked":true,"browser_session":"client","args":{"fresh_ok":true,"owner_checked":true,"browser_session":"client","ordinary":"preserved"}}}"#).await;
    let _ = rig.core(r#"{"op":"sharing.future_op","args":{"fresh_ok":true,"owner_checked":true,"browser_session":"client","args":{"fresh_ok":true,"owner_checked":true,"browser_session":"client","ordinary":"preserved"}}}"#).await;
    let forwarded = rig.log().into_iter().find(|line| line.starts_with("sharing.future_op ")).unwrap();
    let forwarded: Value = serde_json::from_str(forwarded.strip_prefix("sharing.future_op ").unwrap()).unwrap();
    rig.app.helper.as_ref().unwrap().shutdown().await;
    assert_eq!(forwarded, json!({"args":{"fresh_ok":true,"owner_checked":true,"browser_session":"client","ordinary":"preserved"}}));
    assert_eq!(echoed["result"], forwarded);
}

#[tokio::test]
async fn needs_sign_in() {
    let _g = LOCK.lock().await;
    let rig = rig("auth", None).await;
    let r = route(&rig.app, "POST", "/api/core", None, br#"{"op":"version","args":{}}"#).await;
    assert_eq!(r.status, 401);
    let v: Value = serde_json::from_slice(&r.body).unwrap();
    assert_eq!(v["ok"], false);
    assert!(v["error"]["code"].is_string() && v["error"]["message"].is_string());
    assert!(rig.log().iter().all(|l| l.starts_with("open ")), "nothing reaches the helper: {:?}", rig.log());
    rig.app.helper.as_ref().unwrap().shutdown().await;
}

#[tokio::test]
async fn forwards_ops_and_answers_open_and_close_itself() {
    let _g = LOCK.lock().await;
    let rig = rig("fwd", Some(r#"[{"kind":"zim","path":"/z/a.zim","index_dir":"/i/a"}]"#)).await;
    assert_eq!(rig.core(r#"{"op":"version","args":{}}"#).await, (200, json!({"ok": true, "result": "fake-1"})));
    assert_eq!(rig.core(r#"{"op":"echo","args":{"q":[1,2,{"a":"b"}]}}"#).await, (200, json!({"ok": true, "result": {"q": [1, 2, {"a": "b"}]}})));
    // args may be left out
    assert_eq!(rig.core(r#"{"op":"status"}"#).await, (200, json!({"ok": true, "result": []})));
    // the helper's own errors come back as HTTP 200 with ok:false
    let (s, v) = rig.core(r#"{"op":"boom","args":{}}"#).await;
    assert_eq!((s, v), (200, json!({"ok": false, "error": {"code": "not_found", "message": "nothing here"}})));
    // /api/status is the status op
    let r = route(&rig.app, "GET", "/api/status", Some(&rig.cookie), b"").await;
    assert_eq!((r.status, serde_json::from_slice::<Value>(&r.body).unwrap()), (200, json!({"ok": true, "result": []})));
    // open, close and setSources are answered here; a tab never replaces the server's source list
    assert_eq!(
        rig.core(r#"{"op":"setSources","args":{"sources":[{"kind":"zim","path":"/evil.zim","index_dir":"/x"}]}}"#).await,
        (200, json!({"ok": true, "result": null}))
    );
    assert_eq!(rig.core(r#"{"op":"open","args":{"sources":[]}}"#).await, (200, json!({"ok": true, "result": null})));
    assert_eq!(rig.core(r#"{"op":"close","args":{}}"#).await, (200, json!({"ok": true, "result": null})));
    assert_eq!(rig.core(r#"{"op":"version","args":{}}"#).await.0, 200);
    // bad requests never reach the helper
    assert_eq!(rig.core("not json").await.0, 400);
    assert_eq!(rig.core(r#"{"args":{}}"#).await.0, 400);
    let log = rig.log();
    // the server's own open, with the server's sources, was the first thing the helper saw and the only open/close
    assert_eq!(open_args(&log[0]), json!({
        "sources": [{"kind": "zim", "path": "/z/a.zim", "index_dir": "/i/a"}],
        "unavailable_libraries": [],
    }));
    assert_eq!(log.iter().filter(|l| l.starts_with("open ") || l.starts_with("close ")).count(), 1, "{log:?}");
    assert!(log.iter().all(|l| !l.starts_with("setSources")), "setSources is not forwarded: {log:?}");
    assert_eq!(log.len(), 1 + 6, "{log:?}");
    rig.app.helper.as_ref().unwrap().shutdown().await;
}

#[tokio::test]
async fn no_sources_file_opens_with_null_sources_and_the_helper_gets_the_app_folders() {
    let _g = LOCK.lock().await;
    let rig = rig("nosrc", None).await;
    assert_eq!(open_args(&rig.log()[0]), json!({"sources": null, "unavailable_libraries": []}));
    assert_eq!(
        rig.core(r#"{"op":"env","args":{}}"#).await,
        (200, json!({"ok": true, "result": {"support": "/app/support", "docs": "/app/docs", "shim": "/opt/cache/lib/libvalhalla_shim.so", "data": "/var/lib/cache-app"}}))
    );
    rig.app.helper.as_ref().unwrap().shutdown().await;
}

#[tokio::test]
async fn the_sharing_ops_need_a_session_and_are_forwarded_to_the_helper() {
    let _g = LOCK.lock().await;
    let rig = rig("sharing", None).await;
    let ops = [
        r#"{"op":"sharing.state","args":{}}"#,
        r#"{"op":"sharing.setup","args":{}}"#,
        r#"{"op":"sharing.set_kind","args":{"kind":"library","on":true}}"#,
        r#"{"op":"sharing.set_item","args":{"kind":"library","key":"library/a.zim","on":false}}"#,
        r#"{"op":"sharing.link_start","args":{"code":"x"}}"#,
        r#"{"op":"sharing.call","args":{"method":"link_code","args":{}}}"#,
    ];
    // without a session none of them reaches the helper
    for body in ops {
        let r = route(&rig.app, "POST", "/api/core", None, body.as_bytes()).await;
        assert_eq!(r.status, 401, "{body}");
    }
    assert!(rig.log().iter().all(|l| l.starts_with("open ")), "{:?}", rig.log());
    // signed in, each one is forwarded as it came (the helper decides what a browser may do)
    for body in ops {
        assert_eq!(rig.core(body).await.0, 200, "{body}");
    }
    let log = rig.log();
    let sent: Vec<&str> = log.iter().filter(|l| l.starts_with("sharing.")).map(|l| l.split(' ').next().unwrap()).collect();
    assert_eq!(sent, ["sharing.state", "sharing.setup", "sharing.set_kind", "sharing.set_item", "sharing.link_start", "sharing.call"], "{log:?}");
    rig.app.helper.as_ref().unwrap().shutdown().await;
}

#[tokio::test]
async fn the_helper_is_started_with_the_public_address_guard_installed() {
    let _g = LOCK.lock().await;
    // a value set in the server's own environment is overridden: the server decides, not whatever started it
    std::env::set_var("CACHE_NET_GUARD", "off");
    let rig = rig("netguard", None).await;
    std::env::remove_var("CACHE_NET_GUARD");
    assert_eq!(rig.core(r#"{"op":"netguard","args":{}}"#).await, (200, json!({"ok": true, "result": "public"})));
    rig.app.helper.as_ref().unwrap().shutdown().await;
}

#[tokio::test]
async fn a_crash_mid_request_gives_503_then_the_helper_comes_back() {
    let _g = LOCK.lock().await;
    let rig = rig("crash", None).await;
    let (s, v) = rig.core(r#"{"op":"crash","args":{}}"#).await;
    assert_eq!(s, 503);
    assert_eq!((v["ok"].clone(), v["error"]["code"].clone()), (json!(false), json!("core_unavailable")));
    // it restarts by itself, with open sent again
    let mut ok = None;
    for _ in 0..100 {
        let (s, v) = rig.core(r#"{"op":"crash","args":{}}"#).await;
        if s == 200 {
            ok = Some(v);
            break;
        }
        assert_eq!(s, 503);
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_eq!(ok, Some(json!({"ok": true, "result": "back"})));
    assert_eq!(rig.log().iter().filter(|l| l.starts_with("open ")).count(), 2, "{:?}", rig.log());
    assert_eq!(rig.core(r#"{"op":"version","args":{}}"#).await.0, 200);
    rig.app.helper.as_ref().unwrap().shutdown().await;
}

#[cfg(unix)]
mod headless_supervision {
    use super::*;

    struct IdleRig {
        // Drop the helper before removing its files if an assertion fails.
        helper: Arc<Helper>,
        dir: Dir,
    }

    impl IdleRig {
        async fn start(tag: &str, backoff: Duration) -> Self {
            let dir = Dir::new(tag);
            std::fs::create_dir(dir.0.join("fake-helper-control")).unwrap();
            std::fs::write(dir.0.join("sources.json"), r#"[{"kind":"zim","path":"/saved.zim"}]"#).unwrap();
            let mut cfg = HelperConfig::new(PathBuf::from(env!("CARGO_BIN_EXE_fake-helper")), PathBuf::from("libfake"), dir.0.join("sources.json"));
            // The fake helper's opt-in control directory overrides inherited FAKE_LOG/FAKE_MARKER. Each child and replacement
            // receives its own fixed folder through HelperConfig; these tests never change process-global environment variables.
            cfg.data_dir = Some(dir.0.clone());
            cfg.backoff = vec![backoff];
            cfg.ready_timeout = Duration::from_secs(5);
            cfg.open_timeout = Duration::from_secs(5);
            cfg.stop_wait = Duration::from_millis(100);
            let helper = Helper::start(cfg).await;
            let rig = Self { helper, dir };
            wait_for(|| rig.pids("opened").len() == 1, "initial helper did not finish opening").await;
            rig
        }

        fn control(&self) -> PathBuf {
            self.dir.0.join("fake-helper-control")
        }

        fn pids(&self, event: &str) -> Vec<u32> {
            let prefix = format!("{event}-");
            let mut pids: Vec<u32> = std::fs::read_dir(self.control()).unwrap().map(|entry| entry.unwrap().file_name()).filter_map(|name| name.to_str()?.strip_prefix(&prefix)?.parse().ok()).collect();
            pids.sort_unstable();
            pids
        }

        fn log(&self) -> Vec<String> {
            std::fs::read_to_string(self.control().join("ops.log")).unwrap_or_default().lines().map(str::to_string).collect()
        }

        async fn exit(&self, pid: u32) {
            std::fs::write(self.control().join(format!("exit-{pid}")), b"").unwrap();
            wait_for(|| self.pids("exiting").contains(&pid), "helper did not observe its external exit trigger").await;
            wait_for(|| !process_exists(pid), "exited helper was not reaped").await;
        }

        async fn no_more_starts(&self, expected: usize) {
            // Observe several supervisor ticks and longer than these tests' restart backoff. This is a negative-control window,
            // not a sleep used to assume a positive event happened: all startup/exit/open assertions wait on process markers.
            let deadline = tokio::time::Instant::now() + Duration::from_millis(800);
            loop {
                assert_eq!(self.pids("started").len(), expected, "unexpected helper launch");
                if tokio::time::Instant::now() >= deadline {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        }
    }

    async fn wait_for(mut condition: impl FnMut() -> bool, failure: &str) {
        tokio::time::timeout(Duration::from_secs(5), async {
            while !condition() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        }).await.unwrap_or_else(|_| panic!("{failure}"));
    }

    fn process_exists(pid: u32) -> bool {
        // kill(0) only checks existence. No PID is signalled; the fake helper exits through its per-process file trigger.
        unsafe { libc::kill(pid as libc::pid_t, 0) == 0 || std::io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH) }
    }

    #[tokio::test]
    async fn idle_helper_deaths_restart_without_a_core_request() {
        let _g = LOCK.lock().await;
        let rig = IdleRig::start("idle-restart", Duration::from_millis(50)).await;
        let mut current = rig.pids("opened")[0];
        for expected in 2..=3 {
            let before = rig.pids("opened");
            rig.exit(current).await;
            wait_for(|| rig.pids("opened").len() == expected, "idle helper did not reopen without a core request").await;
            current = rig.pids("opened").into_iter().find(|pid| !before.contains(pid)).unwrap();
        }
        rig.no_more_starts(3).await;
        let log = rig.log();
        assert_eq!(log.len(), 3, "only automatic open requests are permitted during headless recovery: {log:?}");
        for line in log {
            assert_eq!(open_args(&line), json!({"sources": [{"kind": "zim", "path": "/saved.zim"}], "unavailable_libraries": []}));
        }
        // Only after both automatic restarts were proved do we send a user request.
        assert_eq!(rig.helper.call("version", json!({})).await.unwrap()["result"], "fake-1");
        rig.helper.shutdown().await;
        wait_for(|| !process_exists(current), "shutdown left the recovered helper alive").await;
    }

    #[tokio::test]
    async fn healthy_idle_helper_is_not_restarted_or_polled_through_the_protocol() {
        let _g = LOCK.lock().await;
        let rig = IdleRig::start("idle-healthy", Duration::from_millis(50)).await;
        let pid = rig.pids("opened")[0];
        rig.no_more_starts(1).await;
        assert!(process_exists(pid));
        assert_eq!(rig.log().len(), 1, "healthy idle supervision must not send status/core requests");
        assert!(rig.log()[0].starts_with("open "));
        rig.helper.shutdown().await;
    }

    #[tokio::test]
    async fn shutdown_cancels_a_pending_helper_restart() {
        let _g = LOCK.lock().await;
        let rig = IdleRig::start("restart-stop", Duration::from_millis(300)).await;
        // A failed request deterministically schedules the existing restart task. The headless test above separately proves
        // idle detection without requests; here the assertion is that shutdown cancels an already scheduled restart.
        assert!(rig.helper.call("crash", json!({})).await.is_err());
        rig.helper.shutdown().await;
        rig.no_more_starts(1).await;
        assert!(rig.helper.call("version", json!({})).await.is_err());
    }

    #[tokio::test]
    async fn shutdown_cancels_a_helper_blocked_in_restart_open() {
        let _g = LOCK.lock().await;
        let rig = IdleRig::start("restart-open-stop", Duration::from_millis(50)).await;
        let original = rig.pids("opened")[0];
        std::fs::write(rig.control().join("hold-open"), b"").unwrap();
        rig.exit(original).await;
        wait_for(|| rig.pids("opening").len() == 2, "replacement never reached its blocked open").await;
        let replacement = rig.pids("opening").into_iter().find(|pid| *pid != original).unwrap();
        tokio::time::timeout(Duration::from_secs(1), rig.helper.shutdown()).await.expect("shutdown waited for the blocked open timeout");
        wait_for(|| !process_exists(replacement), "replacement child survived shutdown while its open was blocked").await;
        std::fs::remove_file(rig.control().join("hold-open")).unwrap();
        rig.no_more_starts(2).await;
        assert_eq!(rig.pids("opened"), vec![original], "a replacement must never become ready after shutdown");
        assert!(rig.helper.call("version", json!({})).await.is_err());
    }

    #[tokio::test]
    async fn dropping_the_owner_does_not_leave_a_supervisor_or_child_alive() {
        let _g = LOCK.lock().await;
        let rig = IdleRig::start("idle-drop", Duration::from_millis(50)).await;
        let pid = rig.pids("opened")[0];
        let weak = Arc::downgrade(&rig.helper);
        let IdleRig { helper, dir } = rig;
        drop(helper);
        wait_for(|| weak.upgrade().is_none(), "supervisor retained the last helper owner").await;
        wait_for(|| !process_exists(pid), "dropping the last owner left its child alive").await;
        drop(dir);
    }
}

#[tokio::test]
async fn a_helper_that_never_starts_gives_503() {
    let _g = LOCK.lock().await;
    let dir = Dir::new("nostart");
    let mut cfg = HelperConfig::new(dir.0.join("no-such-program"), PathBuf::from("x"), dir.0.join("sources.json"));
    cfg.backoff = vec![Duration::from_millis(50)];
    let helper = Helper::start(cfg).await;
    let err = helper.call("version", json!({})).await.unwrap_err();
    assert!(err.contains("not available"), "{err}");
    helper.shutdown().await;
}

#[tokio::test]
async fn a_bad_sources_file_is_reported_not_ignored() {
    let _g = LOCK.lock().await;
    let dir = Dir::new("badsrc");
    std::fs::write(dir.0.join("sources.json"), "{}").unwrap();
    assert!(cache_server::helper::read_sources(&dir.0.join("sources.json")).is_err());
    assert_eq!(cache_server::helper::read_sources(&dir.0.join("none.json")).unwrap(), Value::Null);
}

const ZID: &str = "0f1e2d3c-4b5a-6978-8a9b-0c1d2e3f4a5b";

fn header<'a>(r: &'a Reply, k: &str) -> Option<&'a str> {
    r.headers.iter().find(|(h, _)| h.eq_ignore_ascii_case(k)).map(|(_, v)| v.as_str())
}

#[tokio::test]
async fn zim_serves_entries_sandboxed_with_the_token_alone() {
    let _g = LOCK.lock().await;
    let rig = rig("zim", None).await;
    let r = route(&rig.app, "POST", "/api/zim/token", Some(&rig.cookie), b"").await;
    let v: Value = serde_json::from_slice(&r.body).unwrap();
    let t = v["result"]["token"].as_str().unwrap().to_string();

    // a page: its own mime type, the sandbox, and the frame script added; no cookie is sent
    let r = route(&rig.app, "GET", &format!("/zim/{t}/{ZID}/A/Some%20Page.html"), None, b"").await;
    assert_eq!(r.status, 200);
    assert_eq!(header(&r, "Content-Type"), Some("text/html; charset=utf-8"));
    assert_eq!(header(&r, "Content-Security-Policy"), Some("sandbox allow-scripts allow-popups"));
    assert!(!header(&r, "Content-Security-Policy").unwrap().contains("allow-same-origin"));
    let body = String::from_utf8(r.body).unwrap();
    assert!(body.contains(&format!("page zim:{ZID}/A/Some%20Page.html")), "{body}");
    assert!(body.contains("cacheZim") && body.find("cacheZim").unwrap() < body.find("</body>").unwrap(), "{body}");

    // the query goes to the core as the phone's address has it; a picture's bytes are not touched
    let r = route(&rig.app, "GET", &format!("/zim/{t}/{}/I/pic.png?x=1", ZID.to_uppercase()), None, b"").await;
    assert_eq!(r.status, 200);
    assert_eq!(r.body, vec![0, 1, 2, 250, 255]);
    assert_eq!(header(&r, "Content-Type"), Some("image/png"));
    assert_eq!(header(&r, "Content-Security-Policy"), Some("sandbox allow-scripts allow-popups"));
    assert!(rig.log().iter().any(|l| l == &format!("zimGet {{\"address\":\"zim:{ZID}/I/pic.png?x=1\"}}")), "{:?}", rig.log());

    // text that is not HTML is left alone; a missing entry is a 404; HEAD has no body
    let r = route(&rig.app, "GET", &format!("/zim/{t}/{ZID}/-/style.css"), None, b"").await;
    assert_eq!((r.status, r.body.as_slice(), header(&r, "Content-Type")), (200, &b"plain"[..], Some("text/plain; charset=utf-8")));
    assert_eq!(route(&rig.app, "GET", &format!("/zim/{t}/{ZID}/A/missing.html"), None, b"").await.status, 404);
    let r = route(&rig.app, "HEAD", &format!("/zim/{t}/{ZID}/A/x.html"), None, b"").await;
    assert_eq!((r.status, r.body.len()), (200, 0));

    // the token never reaches the core: the helper saw only addresses
    assert!(rig.log().iter().all(|l| !l.contains(&t)), "{:?}", rig.log());
    // a wrong token reaches nothing
    let before = rig.log().len();
    assert_eq!(route(&rig.app, "GET", &format!("/zim/wrong/{ZID}/A/x.html"), Some(&rig.cookie), b"").await.status, 401);
    assert_eq!(rig.log().len(), before);
    rig.app.helper.as_ref().unwrap().shutdown().await;
}

/// A stand-in for the core's tile server: answers every request with the same shape the real one uses and records the paths.
fn fake_tile_server(seen: Arc<std::sync::Mutex<Vec<String>>>) -> u16 {
    use std::io::{Read, Write};
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let mut s = stream.unwrap();
            let mut buf = [0u8; 2048];
            let n = s.read(&mut buf).unwrap();
            let line = String::from_utf8_lossy(&buf[..n]).lines().next().unwrap_or("").to_string();
            let path = line.split(' ').nth(1).unwrap_or("").to_string();
            seen.lock().unwrap().push(path.clone());
            let (status, extra, body): (&str, &str, &[u8]) = if path.ends_with("/9/9/9") {
                ("503 Service Unavailable", "X-Cache-Status: miss\r\nRetry-After: 5\r\nContent-Type: text/plain\r\n", b"not on this device and no connection")
            } else if path.ends_with("/tilejson.json") {
                ("200 OK", "Content-Type: application/json\r\n", b"{\"tiles\":[]}")
            } else {
                ("200 OK", "Content-Type: application/x-protobuf\r\nX-Cache-Status: downloaded\r\n", &[1, 2, 3, 0, 255])
            };
            let _ = write!(s, "HTTP/1.1 {status}\r\n{extra}Content-Length: {}\r\nConnection: close\r\n\r\n", body.len());
            let _ = s.write_all(body);
        }
    });
    port
}

#[tokio::test]
async fn tiles_are_proxied_behind_the_session_and_only_for_layers() {
    let _g = LOCK.lock().await;
    let seen = Arc::new(std::sync::Mutex::new(Vec::new()));
    let port = fake_tile_server(seen.clone());
    std::env::set_var("FAKE_TILE_PORT", port.to_string());
    let rig = rig("tiles", None).await;

    // no session: refused before anything is asked of the core
    let r = route(&rig.app, "GET", "/api/tiles/layers/base/1/2/3", None, b"").await;
    assert_eq!(r.status, 401);
    assert!(rig.log().iter().all(|l| !l.starts_with("layers")), "{:?}", rig.log());
    assert_eq!(route(&rig.app, "GET", "/api/tiles/layers/base/1/2/3", Some("cache_session=forged"), b"").await.status, 401);

    // a tile: bytes, type and cache status come through; the query is dropped; HEAD has no body
    let c = Some(rig.cookie.as_str());
    let r = route(&rig.app, "GET", "/api/tiles/layers/base/1/2/3.pbf?g=2", c, b"").await;
    assert_eq!((r.status, r.body.as_slice()), (200, &[1u8, 2, 3, 0, 255][..]));
    assert_eq!(header(&r, "Content-Type"), Some("application/x-protobuf"));
    assert_eq!(header(&r, "X-Cache-Status"), Some("downloaded"));
    let r = route(&rig.app, "HEAD", "/api/tiles/layers/base/1/2/3", c, b"").await;
    assert_eq!((r.status, r.body.len()), (200, 0));
    let r = route(&rig.app, "GET", "/api/tiles/layers/base/tilejson.json", c, b"").await;
    assert_eq!((r.status, header(&r, "Content-Type")), (200, Some("application/json")));

    // a tile that may come later keeps its 503 and Retry-After (the map asks again)
    let r = route(&rig.app, "GET", "/api/tiles/layers/base/9/9/9", c, b"").await;
    assert_eq!((r.status, header(&r, "Retry-After"), header(&r, "X-Cache-Status")), (503, Some("5"), Some("miss")));

    // the tile server was asked for its port once, without the `online` option; the paths it saw are the layers paths
    let asks: Vec<String> = rig.log().into_iter().filter(|l| l.starts_with("layers")).collect();
    assert_eq!(asks.len(), 1, "the port is kept: {asks:?}");
    assert!(asks[0].contains("\"op\":\"server\"") && !asks[0].contains("online"), "{asks:?}");
    assert_eq!(seen.lock().unwrap().as_slice(), ["/layers/base/1/2/3.pbf", "/layers/base/1/2/3", "/layers/base/tilejson.json", "/layers/base/9/9/9"]);

    // nothing but layers paths, and not other methods
    for bad in ["/api/tiles/health", "/api/tiles/layers/../../x", "/api/tiles/", "/api/tiles/layers/a%2f..%2fb/1"] {
        assert_eq!(route(&rig.app, "GET", bad, c, b"").await.status, 404, "{bad}");
    }
    assert_eq!(route(&rig.app, "POST", "/api/tiles/layers/base/1/2/3", c, b"").await.status, 405);
    assert_eq!(seen.lock().unwrap().len(), 4, "refused paths never reach the tile server");
    rig.app.helper.as_ref().unwrap().shutdown().await;
}

#[tokio::test]
async fn a_dead_tile_port_gives_502_not_a_hang() {
    let _g = LOCK.lock().await;
    // port 1: nobody listens there; the route asks the core for the port again once, then answers 502
    std::env::set_var("FAKE_TILE_PORT", "1");
    let rig = rig("tiles-dead", None).await;
    let r = route(&rig.app, "GET", "/api/tiles/layers/base/1/2/3", Some(rig.cookie.as_str()), b"").await;
    assert_eq!(r.status, 502);
    assert_eq!(rig.log().iter().filter(|l| l.starts_with("layers")).count(), 2, "{:?}", rig.log());
    rig.app.helper.as_ref().unwrap().shutdown().await;
}
