//! A stand-in for the Dart helper, speaking its line protocol (see server/helper/bin/line_protocol.dart). Used by the proxy
//! tests. Behavior:
//!   env     -> {support, docs, shim, data}: CACHE_APP_SUPPORT, CACHE_APP_DOCS, CACHE_VALHALLA_SHIM and CACHE_DATA as the server set them
//!   netguard -> CACHE_NET_GUARD as the server set it (null when unset)
//!   version -> "fake-1"      status -> [] (or the JSON in FAKE_STATUS)      echo -> the args
//!   sources.rescan -> {sources: the length of args.sources, or 0}      (anything else -> ok, null)
//!   zimGet  -> an entry by address: ends in .html: a page that names the address; .png: 5 bytes of image/png; contains "missing":
//!              not_found; else text/plain
//!   layers  -> {port: FAKE_TILE_PORT} for op "server" (the core's tile server), else ok, null
//!   crash   -> exits without replying the first time (the marker file FAKE_MARKER is created), then replies "back"
//!   emitlog -> prints args.line on stderr behind the engine-log prefix, as the real helper does for the sync engine's lines
//!   open    -> fails with ok:false when FAKE_OPEN_FAILS is set
//! Every op it receives is appended to the file FAKE_LOG, one `op args` line each. FAKE_NO_READY makes it exit at once.
//! When CACHE_DATA/fake-helper-control exists, supervision tests get isolated logs and per-process lifecycle markers there.
//! A file named exit-PID kills that helper without a protocol request; hold-open blocks its open reply until removed.
//! A file named ignore-eof keeps the helper alive after stdin closes until the file is removed or the helper is killed.

use serde_json::{json, Value};
use std::io::{BufRead, Write};
use std::path::{Path, PathBuf};

fn mark(control: &Path, event: &str) {
    std::fs::write(control.join(format!("{event}-{}", std::process::id())), b"").unwrap();
}

fn main() {
    let control = std::env::var_os("CACHE_DATA").map(|p| PathBuf::from(p).join("fake-helper-control")).filter(|p| p.is_dir());
    if let Some(dir) = &control {
        mark(dir, "started");
        let dir = dir.clone();
        std::thread::spawn(move || loop {
            if dir.join(format!("exit-{}", std::process::id())).exists() {
                mark(&dir, "exiting");
                std::process::exit(17);
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        });
    }
    if control.is_none() && std::env::var_os("FAKE_NO_READY").is_some() {
        std::process::exit(3);
    }
    let log_path = control.as_ref().map(|p| p.join("ops.log")).or_else(|| std::env::var_os("FAKE_LOG").map(PathBuf::from));
    let marker = control.as_ref().map(|p| p.join("crash-marker")).or_else(|| std::env::var_os("FAKE_MARKER").map(PathBuf::from));
    let mut out = std::io::stdout();
    writeln!(out, "{}", json!({"ready": true})).unwrap();
    out.flush().unwrap();
    eprintln!("fake helper up, lib={}", std::env::var("CACHE_CORE_LIB").unwrap_or_default());
    for line in std::io::stdin().lock().lines() {
        let line = line.unwrap();
        let req: Value = serde_json::from_str(&line).unwrap();
        let (id, op, args) = (req["id"].clone(), req["op"].as_str().unwrap().to_string(), req["args"].clone());
        if let Some(p) = &log_path {
            let mut f = std::fs::OpenOptions::new().create(true).append(true).open(p).unwrap();
            writeln!(f, "{op} {args}").unwrap();
        }
        if op == "open" {
            if let Some(dir) = &control {
                mark(dir, "opening");
                while dir.join("hold-open").exists() {
                    std::thread::sleep(std::time::Duration::from_millis(10));
                }
            }
        }
        let reply = match op.as_str() {
            "fs.cleanupTemps" => json!({"id": id, "ok": true, "result": {"bytes": 0}}),
            "recovery.expiryStatus" | "recovery.sweep" => {
                let due = std::env::var_os("CACHE_APP_SUPPORT").map(PathBuf::from).map(|p| p.join("fixture-expired"));
                if due.as_ref().is_some_and(|p| p.with_file_name("fixture-recovery-failure").is_file()) {
                    writeln!(out, "{}", json!({"id": id, "ok": false, "error": {"code": "io_error", "message": "recovery read failed"}})).unwrap();
                    out.flush().unwrap();
                    continue;
                }
                if op == "recovery.sweep" {
                    if let Some(path) = &due {
                        let _ = std::fs::remove_file(path);
                    }
                }
                json!({"id": id, "ok": true, "result": {"has_due": due.is_some_and(|p| p.exists())}})
            }
            "version" => json!({"id": id, "ok": true, "result": "fake-1"}),
            "status" => match std::env::var("FAKE_STATUS") {
                Ok(t) => json!({"id": id, "ok": true, "result": serde_json::from_str::<Value>(&t).unwrap()}),
                Err(_) => json!({"id": id, "ok": true, "result": []}),
            },
            "sources.rescan" => {
                let n = args["sources"].as_array().map_or(0, Vec::len);
                json!({"id": id, "ok": true, "result": {"sources": n}})
            }
            "env" => json!({"id": id, "ok": true, "result": {
                "support": std::env::var("CACHE_APP_SUPPORT").ok(), "docs": std::env::var("CACHE_APP_DOCS").ok(),
                "shim": std::env::var("CACHE_VALHALLA_SHIM").ok(), "data": std::env::var("CACHE_DATA").ok()}}),
            "netguard" => json!({"id": id, "ok": true, "result": std::env::var("CACHE_NET_GUARD").ok()}),
            "echo" => json!({"id": id, "ok": true, "result": args}),
            "open" if control.is_none() && std::env::var_os("FAKE_OPEN_FAILS").is_some() => {
                json!({"id": id, "ok": false, "error": {"code": "bad_config", "message": "no"}})
            }
            "zimGet" => {
                use base64::Engine;
                let a = args["address"].as_str().unwrap_or("");
                let enc = |b: &[u8]| json!({"$bytes": base64::engine::general_purpose::STANDARD.encode(b)});
                let base = a.split('?').next().unwrap_or("");
                if a.contains("missing") {
                    json!({"id": id, "ok": false, "error": {"code": "not_found", "message": "no such entry"}})
                } else if base.ends_with(".html") {
                    let page = format!("<html><head><title>T</title></head><body>page {a}</body></html>");
                    json!({"id": id, "ok": true, "result": [enc(page.as_bytes()), "text/html"]})
                } else if base.ends_with(".png") {
                    json!({"id": id, "ok": true, "result": [enc(&[0, 1, 2, 250, 255]), "image/png"]})
                } else {
                    json!({"id": id, "ok": true, "result": [enc(b"plain"), "text/plain"]})
                }
            }
            "layers" if args["op"] == json!("server") => {
                let port: u64 = std::env::var("FAKE_TILE_PORT").ok().and_then(|p| p.parse().ok()).unwrap_or(0);
                json!({"id": id, "ok": true, "result": {"port": port, "online": false}})
            }
            "emitlog" => {
                eprintln!("cache-log: {}", args["line"].as_str().unwrap_or(""));
                json!({"id": id, "ok": true, "result": null})
            }
            "boom" => json!({"id": id, "ok": false, "error": {"code": "not_found", "message": "nothing here"}}),
            "crash" => {
                let m = marker.as_ref().unwrap();
                if m.exists() {
                    json!({"id": id, "ok": true, "result": "back"})
                } else {
                    std::fs::write(m, b"x").unwrap();
                    std::process::exit(1);
                }
            }
            _ => json!({"id": id, "ok": true, "result": null}),
        };
        writeln!(out, "{reply}").unwrap();
        out.flush().unwrap();
        if op == "open" {
            if let Some(dir) = &control {
                mark(dir, "opened");
            }
        }
    }
    if let Some(dir) = &control {
        let ignore_eof = dir.join("ignore-eof");
        if ignore_eof.exists() {
            mark(dir, "ignored-eof");
            while ignore_eof.exists() {
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
        }
        mark(dir, "stopped");
    }
}
