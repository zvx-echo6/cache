//! The Dart helper (server/helper): a child process that hosts the app's core dispatcher. The server talks to it over its
//! standard input and output, one JSON line each way (`{"id","op","args"}` in, `{"id","ok",...}` out), one request at a time.
//!
//! `Helper` starts it, waits for `{"ready":true}`, sends `open` with `{"sources": <sources.json, or null>}` (the helper builds the rest of the config on the app folders), and then serializes requests through
//! one lock. If the child dies or its pipe breaks, the request in flight fails with `Err(message)` (the route answers 503
//! `core_unavailable`) and the child is started again in the background with a backoff, with `open` sent again. An idle child's
//! exit is watched without sending core requests, so headless work resumes even when no browser or API client is active.

use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Weak};
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::sync::{watch, Mutex};
use tokio::time::{timeout, timeout_at};

const FINAL_REAP_WAIT: Duration = Duration::from_secs(1);

pub struct HelperConfig {
    /// The helper program.
    pub exe: PathBuf,
    /// The core library (`CACHE_CORE_LIB` for the helper).
    pub core_lib: PathBuf,
    /// `<data>/sources.json`: a JSON array of sources as `SearchCore.open` sends them. Missing means the helper finds the sources
    /// itself (the ZIMs and library folders under the app documents folder).
    pub sources_file: PathBuf,
    /// The app's support and documents folders on the server (`<data>/app/support`, `<data>/app/docs`), handed to the helper as
    /// `CACHE_APP_SUPPORT` and `CACHE_APP_DOCS`. The helper builds the core's whole config on them and serves `fs.*` from them.
    pub app_dirs: Option<(PathBuf, PathBuf)>,
    /// The server's data folder, handed to the helper as `CACHE_DATA`: the helper's sharing host keeps the sync engine's identity
    /// (`<data>/sync`) and shares the Bookshelves log (`<data>/bookshelves`) there. Without it the helper runs no sharing host.
    pub data_dir: Option<PathBuf>,
    /// The Valhalla shim (`libvalhalla_shim.so`), handed to the helper as `CACHE_VALHALLA_SHIM`: the full path the core's road
    /// router opens (the core checks it with a plain file test, so a bare library name never routes). Default: [default_shim].
    pub shim: PathBuf,
    /// The setup guide library the app bundles (`<web>/assets/assets/guide/cache-guide.cache-library` in the web build), handed to the
    /// helper as `CACHE_GUIDE_LIBRARY` when the file is there; the helper installs it so guide search has something to search.
    pub guide_package: Option<PathBuf>,
    /// The starter map layer definitions the app bundles (`<web>/assets/packages/cache_search/layers` in the web build: hillshade,
    /// contours, the elevation layer, imagery), handed to the helper as `CACHE_STARTER_LAYERS` when the folder is there; the helper
    /// puts them in the core's definition folder before the core opens, as the phone does at every start.
    pub starter_layers: Option<PathBuf>,
    /// The notebook templates and starter logs the app bundles (`<web>/assets/assets/notebook` in the web build: `templates.json`,
    /// `starters.json`), handed to the helper as `CACHE_NOTEBOOK_TEMPLATES` when the folder is there; notebook sync makes a notebook
    /// that arrives from a phone without its definition from the template its files name.
    pub notebook_templates: Option<PathBuf>,
    /// How long the helper has to print `{"ready":true}`.
    pub ready_timeout: Duration,
    /// How long `open` may take (it can index).
    pub open_timeout: Duration,
    /// Waits before the 1st, 2nd, ... restart; the last one repeats.
    pub backoff: Vec<Duration>,
    /// How long the helper has to exit after its standard input is closed, before it is killed.
    pub stop_wait: Duration,
}

impl HelperConfig {
    pub fn new(exe: PathBuf, core_lib: PathBuf, sources_file: PathBuf) -> HelperConfig {
        HelperConfig {
            exe,
            shim: default_shim(&core_lib),
            core_lib,
            sources_file,
            app_dirs: None,
            data_dir: None,
            guide_package: None,
            starter_layers: None,
            notebook_templates: None,
            ready_timeout: Duration::from_secs(30),
            open_timeout: Duration::from_secs(600),
            backoff: [1, 2, 5, 10].map(Duration::from_secs).to_vec(),
            stop_wait: Duration::from_secs(5),
        }
    }
}

/// The shim's file name on this system.
pub const SHIM_NAME: &str = if cfg!(windows) { "valhalla_shim.dll" } else { "libvalhalla_shim.so" };

/// Where the release puts the shim: next to the core library (`<install>/lib/libvalhalla_shim.so` beside `libcache_search.so`).
pub fn default_shim(core_lib: &Path) -> PathBuf {
    core_lib.parent().map(|d| d.join(SHIM_NAME)).unwrap_or_else(|| PathBuf::from(SHIM_NAME))
}

/// The server's sources: the array in `path`, or `null` when there is no such file (the helper then scans the app folders).
pub fn read_sources(path: &Path) -> Result<Value, String> {
    let text = match std::fs::read_to_string(path) {
        Ok(t) => t,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Value::Null),
        Err(e) => return Err(format!("{}: {e}", path.display())),
    };
    match serde_json::from_str::<Value>(&text) {
        Ok(v @ Value::Array(_)) => Ok(v),
        Ok(_) => Err(format!("{}: expected a JSON array of sources", path.display())),
        Err(e) => Err(format!("{}: {e}", path.display())),
    }
}

struct Running {
    child: Child,
    stdin: ChildStdin,
    out: Lines<BufReader<ChildStdout>>,
}

impl Running {
    /// Send one request line and read until the reply with the same id.
    async fn exchange(&mut self, id: u64, op: &str, args: Value) -> Result<Value, String> {
        let mut line = json!({"id": id, "op": op, "args": args}).to_string();
        line.push('\n');
        self.stdin.write_all(line.as_bytes()).await.map_err(|e| format!("writing to the helper: {e}"))?;
        self.stdin.flush().await.map_err(|e| format!("writing to the helper: {e}"))?;
        loop {
            let line = match self.out.next_line().await {
                Ok(Some(l)) => l,
                Ok(None) => return Err("the helper closed its output".to_string()),
                Err(e) => return Err(format!("reading from the helper: {e}")),
            };
            match serde_json::from_str::<Value>(&line) {
                Ok(v) if v["id"] == json!(id) => return Ok(v),
                Ok(_) => eprintln!("cache: helper sent a reply for another request; ignored"),
                Err(e) => eprintln!("cache: helper sent a line that is not JSON ({e}); ignored"),
            }
        }
    }
}

struct State {
    run: Option<Running>,
    /// Failures since the last good request; picks the backoff.
    failures: usize,
    /// A restart loop is running.
    restarting: bool,
    /// Why the helper last went down, for the restart log line.
    reason: String,
}

/// A helper stderr line that starts with this is one of the sync engine's log lines (the helper took it from the engine's buffer),
/// and goes to the server's app log (`cache.log`); every other stderr line goes to the system journal as before.
pub const ENGINE_LOG_PREFIX: &str = "cache-log: ";

/// Where the engine's log lines go (see [`Helper::set_engine_log`]).
type EngineLog = Box<dyn Fn(&str) + Send + Sync>;

pub struct Helper {
    cfg: HelperConfig,
    /// Set once, by whoever owns the app log.
    engine_log: Arc<std::sync::OnceLock<EngineLog>>,
    state: Mutex<State>,
    next_id: AtomicU64,
    stopping: watch::Sender<bool>,
    unavailable_libraries: std::sync::Mutex<BTreeSet<String>>,
    /// The port of the core's tile server, once asked for (see `tiles`).
    tile_port: std::sync::Mutex<Option<u16>>,
}

fn unavailable(why: impl std::fmt::Display) -> String {
    format!("the core is not available: {why}")
}

impl Helper {
    /// Start the helper. If that fails the error is logged and the restart loop keeps trying; requests get 503 meanwhile.
    pub async fn start(cfg: HelperConfig) -> Arc<Helper> {
        Self::start_excluding(cfg, BTreeSet::new()).await
    }

    pub async fn start_excluding(cfg: HelperConfig, unavailable_libraries: BTreeSet<String>) -> Arc<Helper> {
        let (stopping, _) = watch::channel(false);
        let h = Arc::new(Helper {
            cfg,
            engine_log: Arc::new(std::sync::OnceLock::new()),
            state: Mutex::new(State { run: None, failures: 0, restarting: false, reason: String::new() }),
            next_id: AtomicU64::new(1),
            stopping,
            unavailable_libraries: std::sync::Mutex::new(unavailable_libraries),
            tile_port: std::sync::Mutex::new(None),
        });
        let mut st = h.state.lock().await;
        match h.launch().await {
            Ok(run) => st.run = Some(run),
            Err(e) => {
                eprintln!("cache: starting the helper failed: {e}");
                st.failures = 1;
                st.reason = e;
                h.schedule_restart(&mut st);
            }
        }
        drop(st);
        tokio::spawn(Self::watch_exit(Arc::downgrade(&h), h.stopping.subscribe()));
        h
    }

    pub(crate) fn set_library_unavailable(&self, id: &str, unavailable: bool) {
        let mut libraries = self.unavailable_libraries.lock().unwrap_or_else(|e| e.into_inner());
        if unavailable {
            libraries.insert(id.to_string());
        } else {
            libraries.remove(id);
        }
    }

    fn source_args(&self) -> Result<Value, String> {
        let sources = self.current_sources()?;
        let unavailable = self.unavailable_libraries.lock().unwrap_or_else(|e| e.into_inner());
        Ok(json!({"sources": sources, "unavailable_libraries": &*unavailable}))
    }

    /// Sends the sync engine's log lines (the helper's stderr lines that start with [`ENGINE_LOG_PREFIX`], prefix removed) to `f`.
    /// The first call wins.
    pub fn set_engine_log(&self, f: impl Fn(&str) + Send + Sync + 'static) {
        let _ = self.engine_log.set(Box::new(f));
    }

    /// The port the core's tile server listens on (127.0.0.1). Kept after the first answer; [fresh] asks the core again (the helper
    /// may have restarted, which starts a new tile server on another port). The core's `layers server` call starts the server once
    /// and returns its port; it is made here without an `online` option, so the connection setting is not touched.
    pub async fn tile_port(self: &Arc<Self>, fresh: bool) -> Result<u16, String> {
        if *self.stopping.borrow() {
            return Err(unavailable("the server is stopping"));
        }
        if !fresh {
            if let Some(p) = *self.tile_port.lock().unwrap() {
                return Ok(p);
            }
        }
        // Publish a newly discovered port under the same lock as its child. A retirement cannot clear the cache and then
        // have an old reply repopulate it. The cached fast path above still avoids waiting behind an unrelated long RPC.
        let mut st = self.state.lock().await;
        let reply = self.call_locked(&mut st, "layers", json!({"op": "server", "arg": null})).await?;
        if reply["ok"] != json!(true) {
            return Err(unavailable(reply["error"]["message"].as_str().unwrap_or("the layer engine did not start")));
        }
        let port = reply["result"]["port"].as_u64().and_then(|p| u16::try_from(p).ok()).filter(|p| *p != 0).ok_or_else(|| unavailable("the layer engine gave no tile port"))?;
        *self.tile_port.lock().unwrap() = Some(port);
        Ok(port)
    }

    /// Run one op. `Ok` is the helper's whole reply object (`{"id","ok",...}`); `Err` says why the core is unavailable.
    pub async fn call(self: &Arc<Self>, op: &str, args: Value) -> Result<Value, String> {
        let mut st = self.state.lock().await;
        self.call_locked(&mut st, op, args).await
    }

    /// Keep RPCs on the old generation until the atomic switch, then on the
    /// refreshed source list. A failed rescan must not leave old handles in use.
    pub(crate) async fn rescan_after(self: &Arc<Self>, switch: impl FnOnce() -> Result<(), String>) -> Result<u64, String> {
        let mut st = self.state.lock().await;
        let switched = switch();
        let result = async {
            let args = self.source_args()?;
            let reply = self.call_locked(&mut st, "sources.rescan", args).await?;
            if reply["ok"] != json!(true) {
                return Err(reply["error"]["message"].as_str().unwrap_or("the helper refused").to_string());
            }
            Ok(reply["result"]["sources"].as_u64().unwrap_or(0))
        }.await;
        if let Err(reason) = &result {
            if st.run.is_some() {
                self.retire(&mut st, reason.clone());
            }
        }
        switched.and(result)
    }

    fn current_sources(&self) -> Result<Value, String> {
        let mut sources = read_sources(&self.cfg.sources_file)?;
        let (Value::Array(sources), Some((_, docs))) = (&mut sources, &self.cfg.app_dirs) else { return Ok(sources) };
        let libraries = docs.join("libraries");
        sources.retain_mut(|source| {
            if source["kind"] != "library" {
                return true;
            }
            let Some(path) = source["path"].as_str().map(Path::new) else { return true };
            let Some(root) = path.parent() else { return true };
            if path.file_name().is_none_or(|name| name != "shard") || root.parent() != Some(libraries.as_path()) {
                return true;
            }
            let marker = root.join(".local/publish-sequence");
            if !marker.is_file() {
                return true;
            }
            let Ok(text) = std::fs::read(root.join("cache-library.json")) else { return false };
            let Ok(settings) = serde_json::from_slice::<Value>(&text) else { return false };
            source["settings"] = settings;
            true
        });
        Ok(Value::Array(std::mem::take(sources)))
    }

    async fn call_locked(self: &Arc<Self>, st: &mut State, op: &str, args: Value) -> Result<Value, String> {
        let mut stopping = self.stopping.subscribe();
        if *stopping.borrow() {
            return Err(unavailable("the server is stopping"));
        }
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let Some(run) = st.run.as_mut() else { return Err(unavailable("the helper is restarting")) };
        let result = tokio::select! {
            biased;
            // Leave the child in State: shutdown will close its input and allow its normal stop/drain budget.
            _ = stopping.changed() => return Err(unavailable("the server is stopping")),
            result = run.exchange(id, op, args) => result,
        };
        match result {
            Ok(v) => {
                st.failures = 0;
                Ok(v)
            }
            Err(e) => {
                eprintln!("cache: helper failed during {op}: {e}");
                self.retire(st, e.clone());
                Err(unavailable(e))
            }
        }
    }

    /// Retire only the child currently held by the caller's state lock. Both request errors and idle exits take this path.
    fn retire(self: &Arc<Self>, st: &mut State, reason: String) {
        if let Some(mut dead) = st.run.take() {
            let _ = dead.child.start_kill();
        }
        *self.tile_port.lock().unwrap() = None;
        st.failures = st.failures.saturating_add(1);
        st.reason = reason;
        self.schedule_restart(st);
    }

    async fn watch_exit(weak: Weak<Self>, mut stopping: watch::Receiver<bool>) {
        loop {
            if *stopping.borrow() {
                return;
            }
            tokio::select! {
                biased;
                _ = stopping.changed() => return,
                _ = tokio::time::sleep(Duration::from_millis(250)) => {}
            }
            let Some(h) = weak.upgrade() else { return };
            if *stopping.borrow() {
                return;
            }
            // An exchange detects its own EOF/error. Never queue this watcher behind an active request, and never consume
            // stdout or make a health RPC: checking the current process must not start work or keep a model alive.
            let Ok(mut st) = h.state.try_lock() else { continue };
            let Some(run) = st.run.as_mut() else { continue };
            let reason = match run.child.try_wait() {
                Ok(None) => continue,
                Ok(Some(status)) => format!("the helper exited ({status})"),
                Err(e) => format!("checking the helper process: {e}"),
            };
            eprintln!("cache: {reason}");
            h.retire(&mut st, reason);
        }
    }

    fn schedule_restart(self: &Arc<Self>, st: &mut State) {
        if st.restarting || *self.stopping.borrow() {
            return;
        }
        st.restarting = true;
        tokio::spawn(Self::restart_loop(Arc::downgrade(self), self.stopping.subscribe()));
    }

    async fn restart_loop(weak: Weak<Self>, mut stopping: watch::Receiver<bool>) {
        loop {
            let Some(h) = weak.upgrade() else { return };
            let (wait, reason) = {
                let mut st = h.state.lock().await;
                if *stopping.borrow() || st.run.is_some() {
                    st.restarting = false;
                    return;
                }
                let failures = st.failures.max(1);
                let wait = h.cfg.backoff.get(failures - 1).or(h.cfg.backoff.last()).copied().unwrap_or(Duration::from_secs(1));
                (wait, st.reason.clone())
            };
            // Neither background task owns Helper across an idle/backoff timer. A missing executable cannot keep a
            // dropped Helper alive forever; an in-flight launch retains its existing bounded ready/open timeouts.
            drop(h);
            eprintln!("cache: restarting the helper in {}s (reason: {reason})", wait.as_secs_f32());
            tokio::select! {
                biased;
                _ = stopping.changed() => return,
                _ = tokio::time::sleep(wait) => {}
            }
            let Some(h) = weak.upgrade() else { return };
            let mut st = h.state.lock().await;
            if *stopping.borrow() || st.run.is_some() {
                st.restarting = false;
                return;
            }
            let result = tokio::select! {
                biased;
                _ = stopping.changed() => {
                    st.restarting = false;
                    return;
                }
                result = h.launch() => result,
            };
            // Shutdown can arrive as launch finishes. Dropping an unpublished Running kills that child.
            if *stopping.borrow() {
                st.restarting = false;
                return;
            }
            match result {
                Ok(run) => {
                    st.run = Some(run);
                    st.restarting = false;
                    eprintln!("cache: helper restarted");
                    return;
                }
                Err(e) => {
                    st.failures = st.failures.saturating_add(1);
                    eprintln!("cache: restarting the helper failed: {e}");
                    st.reason = e;
                }
            }
        }
    }

    /// Spawn the child, wait for ready, send open.
    async fn launch(&self) -> Result<Running, String> {
        let args = self.source_args()?;
        let configured_count = args["sources"].as_array().map(|a| a.len() as u64);
        let mut cmd = Command::new(&self.cfg.exe);
        cmd.env("CACHE_CORE_LIB", &self.cfg.core_lib)
            .env("CACHE_VALHALLA_SHIM", &self.cfg.shim);
        // This program, which the helper re-runs as `pdf-text` to read the PDFs inside ZIMs for indexing (MuPDF is here, not in Dart).
        if let Ok(me) = std::env::current_exe() {
            cmd.env("CACHE_PDF_TEXT_EXE", me);
        }
        if let Some(guide) = self.cfg.guide_package.as_ref().filter(|g| g.is_file()) {
            cmd.env("CACHE_GUIDE_LIBRARY", guide);
        }
        if let Some(layers) = self.cfg.starter_layers.as_ref().filter(|d| d.is_dir()) {
            cmd.env("CACHE_STARTER_LAYERS", layers);
        }
        if let Some(templates) = self.cfg.notebook_templates.as_ref().filter(|d| d.is_dir()) {
            cmd.env("CACHE_NOTEBOOK_TEMPLATES", templates);
        }
        // Installs the public-address guard in the core crates the helper hosts (cache_netguard): a tab reaches their network paths
        // through /api/core, and they must not be a way to a LAN or metadata address. Phones never set it.
        cmd.env(cache_netguard::ENV_VAR, cache_netguard::ENV_VALUE);
        if let Some((support, docs)) = &self.cfg.app_dirs {
            cmd.env("CACHE_APP_SUPPORT", support).env("CACHE_APP_DOCS", docs);
            // The keystore (`<data>/keystore.json`, owner only) sits outside the folders the browser's `fs.*` ops reach.
            if let Some(data) = support.parent().and_then(|p| p.parent()) {
                cmd.env("CACHE_KEYSTORE", data.join("keystore.json"));
            }
        }
        if let Some(data) = &self.cfg.data_dir {
            cmd.env("CACHE_DATA", data);
        }
        let mut child = cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .map_err(|e| format!("{}: {e}", self.cfg.exe.display()))?;
        match child.id() {
            Some(pid) => eprintln!("cache: helper started (pid {pid})"),
            None => eprintln!("cache: helper started"),
        }
        let stdin = child.stdin.take().ok_or("no standard input")?;
        let stdout = child.stdout.take().ok_or("no standard output")?;
        if let Some(stderr) = child.stderr.take() {
            let engine_log = self.engine_log.clone();
            tokio::spawn(async move {
                let mut lines = BufReader::new(stderr).lines();
                while let Ok(Some(l)) = lines.next_line().await {
                    match (l.strip_prefix(ENGINE_LOG_PREFIX), engine_log.get()) {
                        (Some(line), Some(f)) => f(line),
                        _ => eprintln!("[helper] {l}"),
                    }
                }
            });
        }
        let mut run = Running { child, stdin, out: BufReader::new(stdout).lines() };
        let ready = async {
            loop {
                match run.out.next_line().await {
                    Ok(Some(l)) => {
                        if serde_json::from_str::<Value>(&l).is_ok_and(|v| v["ready"] == json!(true)) {
                            return Ok(());
                        }
                    }
                    Ok(None) => return Err("the helper exited before it was ready".to_string()),
                    Err(e) => return Err(format!("reading from the helper: {e}")),
                }
            }
        };
        match timeout(self.cfg.ready_timeout, ready).await {
            Ok(Ok(())) => {}
            Ok(Err(e)) => return Err(e),
            Err(_) => return Err(format!("the helper was not ready within {}s", self.cfg.ready_timeout.as_secs())),
        }
        eprintln!("cache: helper ready");
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let reply = match timeout(self.cfg.open_timeout, run.exchange(id, "open", args)).await {
            Ok(Ok(v)) => v,
            Ok(Err(e)) => return Err(e),
            Err(_) => return Err("opening the core took too long".to_string()),
        };
        if reply["ok"] != json!(true) {
            return Err(format!("opening the core failed: {}", reply["error"]));
        }
        // The helper builds the config and says what it opened: {"sources": N, "extras": [section names]}.
        let result = &reply["result"];
        let n = result["sources"].as_u64().or(configured_count).unwrap_or(0);
        match result["extras"].as_array() {
            Some(x) => {
                let names: Vec<&str> = x.iter().filter_map(Value::as_str).collect();
                eprintln!("cache: core opened ({n} sources; config sections: {})", names.join(", "));
            }
            None => eprintln!("cache: core opened ({n} sources)"),
        }
        Ok(run)
    }

    /// Close the helper's input and wait for it to exit, then kill it.
    pub async fn shutdown(&self) {
        let started = Instant::now();
        self.shutdown_until(started, started + self.cfg.stop_wait * 2 + FINAL_REAP_WAIT).await;
    }

    /// Stop the helper within the server's remaining shutdown budget.
    pub async fn shutdown_until(&self, started: Instant, deadline: Instant) {
        let cap = |allowance| deadline.min(Instant::now() + allowance).into();
        self.stopping.send_replace(true);
        let run = {
            let Ok(mut st) = timeout_at(cap(self.cfg.stop_wait), self.state.lock()).await else {
                eprintln!("cache: helper state lock timed out, reap unconfirmed (elapsed {:?})", started.elapsed());
                return;
            };
            st.restarting = false;
            // Stopping disables the cached port path. Clear the cache if we can do so without another wait.
            if let Ok(mut port) = self.tile_port.try_lock() {
                *port = None;
            }
            st.run.take()
        };
        let Some(Running { mut child, stdin, .. }) = run else {
            eprintln!("cache: helper had no child in state at shutdown (elapsed {:?})", started.elapsed());
            return;
        };
        drop(stdin);

        let reason = match timeout_at(cap(self.cfg.stop_wait), child.wait()).await {
            Ok(Ok(status)) => {
                eprintln!("cache: helper stopped (confirmed exit {status}, elapsed {:?})", started.elapsed());
                return;
            }
            Ok(Err(e)) => format!("initial wait failed: {e}"),
            Err(_) => "stdin grace expired".into(),
        };
        let action = match child.start_kill() {
            Ok(()) => format!("kill requested after {reason}"),
            Err(e) => format!("kill request failed ({e}) after {reason}"),
        };
        match timeout_at(cap(FINAL_REAP_WAIT), child.wait()).await {
            Ok(Ok(status)) => eprintln!("cache: helper stopped (confirmed exit {status}, {action}, elapsed {:?})", started.elapsed()),
            Ok(Err(e)) => eprintln!("cache: helper reap unconfirmed (final wait failed: {e}, {action}, elapsed {:?})", started.elapsed()),
            Err(_) => eprintln!("cache: helper reap unconfirmed (final wait timed out, {action}, elapsed {:?})", started.elapsed()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_shim_is_the_full_path_next_to_the_core_library() {
        let cfg = HelperConfig::new("/opt/cache/helper/cache-core-helper".into(), "/opt/cache/lib/libcache_search.so".into(), "/d/sources.json".into());
        assert_eq!(cfg.shim, PathBuf::from(format!("/opt/cache/lib/{SHIM_NAME}")));
        assert!(cfg.shim.is_absolute());
        assert_eq!(default_shim(Path::new("lib/libcache_search.so")), PathBuf::from("lib").join(SHIM_NAME));
    }
}
