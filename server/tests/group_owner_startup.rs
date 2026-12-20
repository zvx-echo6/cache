#![cfg(target_os = "linux")]

use cache_server::auth::{AuthFile, StoredPassword};
use serde_json::{json, Value};
use std::io::Read;
use std::net::TcpListener;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;
use tokio::process::Command;

struct Dir(PathBuf);

impl Drop for Dir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

#[tokio::test]
async fn configured_group_exchange_reaches_the_real_helper() {
    let Some(core) = std::env::var_os("CACHE_CORE_LIB") else {
        assert_ne!(std::env::var("CACHE_REQUIRE_CORE").as_deref(), Ok("1"));
        return;
    };
    let dir = Dir(std::env::temp_dir().join(format!("cache-group-owner-startup-{}", std::process::id())));
    std::fs::create_dir(&dir.0).unwrap();
    std::fs::write(dir.0.join("config.json"), r#"{"group_exchange":true}"#).unwrap();
    let mut auth = AuthFile::default();
    auth.reset_with_password(StoredPassword::new("test-password").unwrap());
    auth.save(&dir.0.join("auth.json")).unwrap();
    let wrapper = dir.0.join("dart-helper");
    std::fs::write(&wrapper, "#!/bin/sh\nexec dart \"$CACHE_TEST_HELPER_SCRIPT\"\n").unwrap();
    std::fs::set_permissions(&wrapper, std::fs::Permissions::from_mode(0o700)).unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    drop(listener);
    let mut server = Command::new(env!("CARGO_BIN_EXE_cache"))
        .arg("serve")
        .arg("--data").arg(&dir.0)
        .arg("--web").arg(dir.0.join("web"))
        .arg("--listen").arg(addr.to_string())
        .arg("--no-tls")
        .arg("--core-lib").arg(core)
        .arg("--helper").arg(wrapper)
        .env_remove("CACHE_GROUP_EXCHANGE")
        .env("CACHE_TEST_HELPER_SCRIPT", Path::new(env!("CARGO_MANIFEST_DIR")).join("helper/bin/cache_core_helper.dart"))
        .stderr(Stdio::inherit())
        .stdout(Stdio::null())
        .kill_on_drop(true)
        .spawn().unwrap();
    tokio::time::timeout(Duration::from_secs(25), async {
        loop {
            if tokio::net::TcpStream::connect(addr).await.is_ok() {
                break;
            }
            assert!(server.try_wait().unwrap().is_none(), "server exited before listening");
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }).await.unwrap();
    let agent = ureq::AgentBuilder::new().timeout(Duration::from_secs(5)).build();
    let url = format!("http://{addr}");
    let sign_in = agent.post(&format!("{url}/auth/login")).set("Content-Type", "application/json")
        .send_string(r#"{"password":"test-password"}"#).unwrap();
    let cookie = sign_in.header("Set-Cookie").unwrap().split(';').next().unwrap();
    let request = |value: Value| {
        let mut text = String::new();
        agent.post(&format!("{url}/api/core")).set("Cookie", cookie).set("Content-Type", "application/json")
            .send_string(&value.to_string()).unwrap().into_reader().read_to_string(&mut text).unwrap();
        serde_json::from_str::<Value>(&text).unwrap()
    };
    let state = request(json!({"op":"sharing.state"}));
    let mut refusals = Vec::new();
    for (op, method, payload) in [
        ("sharing.call", "link_code", json!({})),
        ("sharing.call", "nearby_link", json!({"id":"test-device"})),
        ("sharing.call", "nearby_answer", json!({"ok":true})),
        ("sharing.link_start", "link_start", json!({"code":"test-code"})),
    ] {
        let args = if op == "sharing.call" { json!({"method":method,"args":payload}) } else { payload };
        let reply = request(json!({"op":op,"args":args}));
        refusals.push((method, reply["error"]["code"].as_str().unwrap_or("success").to_owned()));
    }
    let book = request(json!({"op":"notebook", "args":{"op":"notebook_save", "args":{
        "template":"notes", "def":{"name":"Browser field fixture", "fields":[{"label":"fresh_ok","type":"text"}]}
    }}}));
    let field = book["result"]["def"]["fields"][0]["fid"].as_str().unwrap();
    let entry = request(json!({"op":"notebook", "args":{"op":"entry_save", "owner_checked":true, "args":{
        "notebook_id":book["result"]["id"], "occurred_at":"2026-12-19T09:00:00-07:00",
        "owner_checked":true, "values":{(field):"preserved"}
    }}}));
    let stored = request(json!({"op":"notebook", "args":{"op":"entry", "args":{"id":entry["result"]["id"]}}}));
    // SAFETY: This PID belongs to the serving process we spawned and have not reaped.
    // Let it close the helper before releasing the fixture's files.
    assert_eq!(unsafe { libc::kill(server.id().unwrap() as libc::pid_t, libc::SIGTERM) }, 0);
    assert!(tokio::time::timeout(Duration::from_secs(10), server.wait()).await.unwrap().unwrap().success());
    assert_eq!(refusals, ["link_code", "nearby_link", "nearby_answer", "link_start"].map(|method| (method, "proof_required".to_owned())));
    assert_eq!(state["result"]["group_exchange"], true);
    assert_eq!(book["result"]["def"]["fields"][0]["label"], "fresh_ok");
    assert_eq!(stored["result"]["values"][field], "preserved");
}
