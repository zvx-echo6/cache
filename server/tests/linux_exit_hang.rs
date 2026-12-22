#![cfg(target_os = "linux")]

use cache_server::auth::{AuthFile, StoredPassword};
use std::fs;
use std::io;
use std::net::{SocketAddr, TcpListener as PortReservation};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::process::{Child, Command};
use tokio::task::JoinHandle;
use tokio::time::{sleep, timeout, timeout_at, Instant};

const SETUP_TIMEOUT: Duration = Duration::from_secs(10);
const EXIT_TIMEOUT: Duration = Duration::from_secs(5);
const FORCED_EXIT_TIMEOUT: Duration = Duration::from_secs(9);
const CLEANUP_TIMEOUT: Duration = Duration::from_secs(2);
const HELPER_STOPPED: &str = "cache: helper stopped (confirmed exit ";
const WATCHDOG_OVERRIDE: &str = "CACHE_TEST_SHUTDOWN_WATCHDOG_MS";

struct Dir(PathBuf);

impl Drop for Dir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

struct Server {
    child: Child,
    stderr: Arc<Mutex<String>>,
    drain: JoinHandle<io::Result<()>>,
    addr: SocketAddr,
    control: PathBuf,
    _data: Dir,
}

impl Server {
    fn start(tag: &str, tile_port: Option<u16>, watchdog_ms: Option<u64>) -> Self {
        let path = std::env::temp_dir().join(format!("cache-exit-{tag}-{}", std::process::id()));
        fs::create_dir(&path).unwrap();
        let data = Dir(path);
        let control = data.0.join("fake-helper-control");
        fs::create_dir(&control).unwrap();
        let web = data.0.join("web");
        fs::create_dir(&web).unwrap();
        let mut auth = AuthFile::default();
        auth.reset_with_password(StoredPassword::new("test-password").unwrap());
        auth.save(&data.0.join("auth.json")).unwrap();

        let reservation = PortReservation::bind("127.0.0.1:0").unwrap();
        let addr = reservation.local_addr().unwrap();
        let mut command = Command::new(env!("CARGO_BIN_EXE_cache"));
        command
            .args(["serve", "--no-tls", "--data"])
            .arg(&data.0)
            .arg("--web")
            .arg(web)
            .arg("--listen")
            .arg(addr.to_string())
            .args(["--helper", env!("CARGO_BIN_EXE_fake-helper")])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        if let Some(port) = tile_port {
            command.env("FAKE_TILE_PORT", port.to_string());
        } else {
            command.env_remove("FAKE_TILE_PORT");
        }
        if let Some(ms) = watchdog_ms {
            command.env(WATCHDOG_OVERRIDE, ms.to_string());
        } else {
            command.env_remove(WATCHDOG_OVERRIDE);
        }
        drop(reservation);
        let mut child = command.spawn().unwrap();
        let mut lines = BufReader::new(child.stderr.take().unwrap()).lines();
        let stderr = Arc::new(Mutex::new(String::new()));
        let captured = stderr.clone();
        let drain = tokio::spawn(async move {
            while let Some(line) = lines.next_line().await? {
                let mut log = captured.lock().unwrap();
                log.push_str(&line);
                log.push('\n');
            }
            Ok(())
        });
        Self { child, stderr, drain, addr, control, _data: data }
    }

    fn log(&self) -> String {
        self.stderr.lock().unwrap().clone()
    }

    fn send_sigterm(&self) -> (u32, Instant) {
        let pid = self.child.id().unwrap();
        let start = Instant::now();
        // SAFETY: pid is the positive PID of the unreaped server child owned by this test.
        let sent = unsafe { libc::kill(pid as libc::pid_t, libc::SIGTERM) };
        assert_eq!(sent, 0, "sending SIGTERM: {}", io::Error::last_os_error());
        (pid, start)
    }

    async fn login(&mut self) -> (TcpStream, String) {
        let mut stream = timeout(SETUP_TIMEOUT, async {
            loop {
                if let Some(status) = self.child.try_wait().unwrap() {
                    panic!("server exited before listening: {status}\n{}", self.log());
                }
                if let Ok(stream) = TcpStream::connect(self.addr).await {
                    break stream;
                }
                sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .unwrap_or_else(|_| panic!("server did not start listening\n{}", self.log()));

        let body = r#"{"password":"test-password"}"#;
        let request = format!(
            "POST /auth/login HTTP/1.1\r\nHost: {}\r\nContent-Type: application/json\r\n\
             Content-Length: {}\r\n\r\n{body}",
            self.addr,
            body.len()
        );
        let headers = timeout(SETUP_TIMEOUT, async {
            stream.write_all(request.as_bytes()).await.unwrap();
            read_headers(&mut stream).await
        })
        .await
        .expect("fixture login timed out");
        assert!(headers.starts_with("HTTP/1.1 204 "), "fixture login failed: {headers}");
        let cookie = headers
            .lines()
            .filter_map(|line| line.split_once(':'))
            .find(|(name, _)| name.eq_ignore_ascii_case("set-cookie"))
            .and_then(|(_, value)| value.trim().split(';').next())
            .expect("fixture login did not return a session cookie")
            .to_owned();
        (stream, cookie)
    }

    async fn ready_helper(&self) -> u32 {
        timeout(SETUP_TIMEOUT, async {
            loop {
                if let [pid] = marker_pids(&self.control, "opened").as_slice() {
                    assert_eq!(marker_pids(&self.control, "started"), [*pid], "helper restarted before SIGTERM");
                    break *pid;
                }
                sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .unwrap_or_else(|_| panic!("fake helper did not open\n{}", self.log()))
    }

    async fn assert_clean_sigterm(
        &mut self,
        helper: u32,
        upstream: Option<TcpStream>,
        exit_timeout: Duration,
        eof_marker: &str,
    ) {
        let (pid, start) = self.send_sigterm();
        let exit = timeout_at(start + exit_timeout, self.child.wait()).await;
        let elapsed = start.elapsed();
        if exit.is_err() {
            // Capture proof of the stall before unblocking the tile worker.
            eprintln!(
                "SIGTERM timeout after {elapsed:?}, server PID {pid}, status {:?}, {eof_marker} {:?}\n{}",
                self.child.try_wait().unwrap(),
                marker_pids(&self.control, eof_marker),
                self.log()
            );
        }
        let log_at_deadline = self.log();
        let observed_eof = marker_pids(&self.control, eof_marker);
        drop(upstream);

        if exit.is_err() {
            match timeout(CLEANUP_TIMEOUT, self.child.wait()).await {
                Ok(status) => eprintln!("After releasing the fixture: {}", status.unwrap()),
                Err(_) => {
                    self.child.start_kill().unwrap();
                    timeout(CLEANUP_TIMEOUT, self.child.wait()).await.expect("reaping server").unwrap();
                }
            }
        }
        let helper_gone = cache_temp::process_gone(helper);
        // Release the stubborn fixture on failure so it can still close its stderr and exit.
        if !helper_gone && eof_marker == "ignored-eof" {
            fs::remove_file(self.control.join("ignore-eof")).unwrap();
        }
        timeout(CLEANUP_TIMEOUT, &mut self.drain).await.expect("draining stderr").unwrap().unwrap();
        let log = if exit.is_err() { log_at_deadline } else { self.log() };
        assert_eq!(observed_eof, [helper], "fake helper did not record {eof_marker} by the deadline\n{log}");
        assert!(log.lines().any(|line| line.starts_with(HELPER_STOPPED)), "server did not confirm the helper exit\n{log}");
        assert!(!log.contains("shutdown watchdog expired"), "watchdog fired during shutdown\n{log}");
        assert_eq!(marker_pids(&self.control, "started"), [helper], "helper restarted during shutdown\n{log}");
        assert!(helper_gone, "fake helper {helper} survived shutdown\n{log}");
        let status = exit.unwrap_or_else(|_| panic!("server exceeded the {exit_timeout:?} SIGTERM deadline\n{log}")).unwrap();
        assert_eq!(status.code(), Some(0), "expected a normal zero exit, got {status}\n{log}");
        assert!(elapsed <= exit_timeout, "server exited after {elapsed:?}\n{log}");
        eprintln!("Server PID {pid} exited 0 after {elapsed:?}; helper PID {helper} stopped without replacement\n{log}");
    }
}

fn marker_pids(control: &Path, event: &str) -> Vec<u32> {
    let prefix = format!("{event}-");
    fs::read_dir(control)
        .unwrap()
        .filter_map(|entry| {
            let name = entry.unwrap().file_name();
            name.to_str()?.strip_prefix(&prefix)?.parse().ok()
        })
        .collect()
}

async fn read_headers(stream: &mut TcpStream) -> String {
    let mut bytes = Vec::new();
    while bytes.len() < 8192 {
        bytes.push(stream.read_u8().await.expect("reading fixture HTTP headers"));
        if bytes.ends_with(b"\r\n\r\n") {
            return String::from_utf8(bytes).unwrap();
        }
    }
    panic!("fixture HTTP headers exceeded 8 KiB");
}

async fn stalled_tile_read(tag: &str, watchdog_ms: Option<u64>) -> (Server, u32, TcpStream, TcpStream) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let mut server = Server::start(tag, Some(listener.local_addr().unwrap().port()), watchdog_ms);
    let (_login, cookie) = server.login().await;
    let helper = server.ready_helper().await;
    let (client, upstream) = timeout(SETUP_TIMEOUT, async {
        let mut client = TcpStream::connect(server.addr).await.unwrap();
        let request = format!(
            "GET /api/tiles/layers/base/1/2/3.pbf HTTP/1.1\r\nHost: {}\r\nCookie: {cookie}\r\n\r\n",
            server.addr
        );
        client.write_all(request.as_bytes()).await.unwrap();
        let (mut upstream, _) = listener.accept().await.unwrap();
        let headers = read_headers(&mut upstream).await;
        let line = headers.lines().next().unwrap();
        assert_eq!(line, "GET /layers/base/1/2/3.pbf HTTP/1.1");
        eprintln!("Stalled tile barrier verified: {line}; holding upstream open with no response");
        (client, upstream)
    })
    .await
    .expect("authenticated tile request did not reach the upstream fixture");
    (server, helper, client, upstream)
}

#[tokio::test]
async fn sigterm_exits_with_stalled_tile_read() {
    let (mut server, helper, _client, upstream) = stalled_tile_read("tile", None).await;
    server.assert_clean_sigterm(helper, Some(upstream), EXIT_TIMEOUT, "stopped").await;
}

#[tokio::test]
async fn watchdog_exits_the_process_during_stalled_shutdown() {
    let (mut server, helper, _client, upstream) = stalled_tile_read("watchdog", Some(1000)).await;
    let (pid, start) = server.send_sigterm();
    let exit = timeout_at(start + EXIT_TIMEOUT, server.child.wait()).await;
    let elapsed = start.elapsed();
    // Keep the tile worker blocked until the process exits or the test's wait expires.
    drop(upstream);
    if exit.is_err() {
        server.child.start_kill().unwrap();
        timeout(CLEANUP_TIMEOUT, server.child.wait()).await.expect("reaping server").unwrap();
    }
    timeout(CLEANUP_TIMEOUT, &mut server.drain).await.expect("draining stderr").unwrap().unwrap();
    let log = server.log();
    let status = exit.unwrap_or_else(|_| panic!("watchdog did not stop server PID {pid} after {elapsed:?}\n{log}")).unwrap();
    eprintln!("Server PID {pid} exited with {status} after {elapsed:?}\n{log}");
    assert_eq!(marker_pids(&server.control, "stopped"), [helper], "helper did not finish before runtime teardown\n{log}");
    assert!(cache_temp::process_gone(helper), "fake helper {helper} survived shutdown\n{log}");
    assert!(log.contains("cache: waiting for runtime shutdown"), "server did not reach the blocked runtime shutdown\n{log}");
    assert_eq!(status.code(), Some(1), "expected watchdog exit status 1\n{log}");
    assert!(log.lines().any(|line| line == "cache: shutdown watchdog expired (1s deadline)"), "missing watchdog diagnostic\n{log}");
    assert!(!log.contains("cache: runtime shutdown wait ended"), "runtime shutdown completed before the watchdog fired\n{log}");
}

#[tokio::test]
async fn sigterm_exits_with_idle_keep_alive() {
    let mut server = Server::start("idle", None, None);
    // The HTTP/1.1 login ended with a complete 204 response. Keep its socket open and idle.
    let (idle, _) = server.login().await;
    let helper = server.ready_helper().await;
    assert_eq!(
        idle.try_read(&mut [0]).unwrap_err().kind(),
        io::ErrorKind::WouldBlock,
        "expected an open connection waiting for its next request"
    );
    eprintln!("Idle keep-alive barrier verified: HTTP/1.1 login complete and connection still open");
    server.assert_clean_sigterm(helper, None, EXIT_TIMEOUT, "stopped").await;
}

#[tokio::test]
async fn sigterm_reaps_helper_that_ignores_stdin_eof() {
    let mut server = Server::start("ignore-eof", None, None);
    let (_idle, _) = server.login().await;
    let helper = server.ready_helper().await;
    fs::write(server.control.join("ignore-eof"), b"").unwrap();
    server.assert_clean_sigterm(helper, None, FORCED_EXIT_TIMEOUT, "ignored-eof").await;
}
