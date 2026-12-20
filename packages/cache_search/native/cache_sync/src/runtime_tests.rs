//! Exercises the synchronous FFI-facing API with an adapter that prepares asynchronously, like CoreBluetooth.
use super::*;
use crate::transport::{Ask, BoxFut, BoxStream, FetchEvent};
use std::cell::Cell;

thread_local! {
    // Only the thread opening this test's engine substitutes its adapter; other parallel tests keep the real transport.
    static ASYNC_BLUETOOTH: Cell<Option<TestAdapter>> = const { Cell::new(None) };
}

#[derive(Clone, Copy)]
pub(super) struct TestAdapter {
    pub degraded: Option<&'static str>,
}

pub(super) fn inject(net: Arc<dyn Transport>) -> Arc<dyn Transport> {
    if let Some(test)=super::route_health_tests::inject(net.clone()){return test;}
    if let Some(adapter) = ASYNC_BLUETOOTH.get() {
        Arc::new(AsyncBluetooth { adapter, net, session: Mutex::new(None), next: AtomicU64::new(1) })
    } else {
        net
    }
}

struct Preparation {
    handle: u64,
    ready: Arc<AtomicBool>,
    task: tokio::task::JoinHandle<()>,
}

impl Drop for Preparation {
    fn drop(&mut self) { self.task.abort(); }
}

struct AsyncBluetooth {
    adapter: TestAdapter,
    net: Arc<dyn Transport>,
    session: Mutex<Option<Preparation>>,
    next: AtomicU64,
}

impl Transport for AsyncBluetooth {
    fn id(&self) -> String { self.net.id() }
    fn ask<'a>(&'a self, peer: &'a str, ask: Ask, closed: &'a AtomicU32) -> BoxFut<'a, Result<(Vec<u8>, String)>> {
        self.net.ask(peer, ask, closed)
    }
    fn allow(&self, peer: &str) { self.net.allow(peer); }
    fn disallow(&self, peer: &str) { self.net.disallow(peer); }
    fn fetch<'a>(&'a self, store: &'a Store, hash: Hash, providers: Vec<String>) -> BoxFut<'a, Result<BoxStream<FetchEvent>>> {
        self.net.fetch(store, hash, providers)
    }
    fn network_change(&self) -> BoxFut<'_, ()> { self.net.network_change() }
    fn shutdown(&self) -> BoxFut<'_, ()> {
        Box::pin(async move {
            self.bluetooth_stop();
            self.net.shutdown().await;
        })
    }
    fn bluetooth_start(&self) -> Result<u64> {
        let mut session = self.session.lock().unwrap();
        if let Some(p) = session.as_ref() { return Ok(p.handle); }
        let handle = self.next.fetch_add(1, Ordering::Relaxed);
        let ready = Arc::new(AtomicBool::new(false));
        let prepared = ready.clone();
        // AppleSession::attach likewise spawns preparation while holding the Bluetooth state lock. A plain FFI caller
        // must get the engine's executor; a caller's unrelated, unpolled executor must not capture the preparation either.
        let task = tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(1)).await;
            prepared.store(true, Ordering::SeqCst);
            std::future::pending::<()>().await;
        });
        *session = Some(Preparation { handle, ready, task });
        Ok(handle)
    }
    fn bluetooth_stop(&self) { self.session.lock().unwrap().take(); }
    fn bluetooth_status(&self) -> Result<crate::transport::BluetoothStatus> {
        let session = self.session.lock().unwrap();
        let mut status = crate::transport::BluetoothStatus {
            supported: true,
            handle: session.as_ref().map(|p| p.handle),
            ready: session.as_ref().map(|p| p.ready.load(Ordering::SeqCst)),
            ..Default::default()
        };
        if let Some(part) = self.adapter.degraded.filter(|_| status.handle.is_some()) {
            status.backend = Some("bluez");
            status.ready = Some(false);
            status.peers = 2;
            status.health_message = Some(format!("BlueZ {part} unavailable; retrying"));
            status.gatt = Some("ok");
            status.discovery = Some(if part == "discovery" { "retrying" } else { "ok" });
            status.advertising = Some(if part == "advertising" { "retrying" } else { "ok" });
        }
        Ok(status)
    }
}

fn engine() -> (tempfile::TempDir, SyncEngine) {
    engine_with_adapter(TestAdapter { degraded: None })
}

pub(super) fn engine_with_adapter(adapter: TestAdapter) -> (tempfile::TempDir, SyncEngine) {
    let dir = tempfile::tempdir().unwrap();
    ASYNC_BLUETOOTH.set(Some(adapter));
    let opened = SyncEngine::open(serde_json::from_value(json!({
        "dir": dir.path(), "relay": false, "dht": false, "mdns": false, "lookup": false,
        "interval_secs": 600, "reticulum": false,
    })).unwrap());
    ASYNC_BLUETOOTH.set(None);
    (dir, opened.unwrap())
}

fn start_ready_stop_restart(e: &SyncEngine) {
    let status = || e.call("bluetooth_status", &json!({})).unwrap();
    assert!(status()["handle"].is_null());
    let mut previous = None;
    for _ in 0..2 {
        let first = e.call("bluetooth_start", &json!({})).unwrap()["handle"].as_u64().unwrap();
        assert_ne!(Some(first), previous);
        assert_eq!(e.call("bluetooth_start", &json!({})).unwrap()["handle"], first);
        let deadline = Instant::now() + Duration::from_secs(5);
        while status()["ready"] != true {
            assert!(Instant::now() < deadline, "preparation did not run on the engine runtime");
            std::thread::sleep(Duration::from_millis(5));
        }
        e.call("bluetooth_stop", &json!({})).unwrap();
        assert!(status()["handle"].is_null(), "stop revokes the prepared session without poisoning status");
        previous = Some(first);
    }
}

#[test]
fn bluetooth_start_from_plain_thread_runs_preparation_on_engine_runtime() {
    assert!(tokio::runtime::Handle::try_current().is_err());
    let (_dir, e) = engine();
    assert!(tokio::runtime::Handle::try_current().is_err());
    start_ready_stop_restart(&e);
    assert!(tokio::runtime::Handle::try_current().is_err(), "the API restores its caller's runtime context");
    e.close();
}

#[test]
fn bluetooth_start_uses_engine_runtime_instead_of_unpolled_foreign_runtime() {
    let (_dir, e) = engine();
    let foreign = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    {
        let _foreign_context = foreign.enter();
        start_ready_stop_restart(&e);
    }
    e.close();
}

#[test]
fn early_expiry_calls_expose_and_mark_the_persisted_notice() {
    let (_dir, e) = engine();
    assert_eq!(e.call("group_early_expiry_status", &json!({})).unwrap(), json!({"count":0,"latestAt":null}));
    assert_eq!(e.call("group_early_expiry_mark_seen", &json!({})).unwrap(), json!({"ok":true}));
    assert_eq!(e.call("group_early_expiry_status", &json!({})).unwrap(), json!({"count":0,"latestAt":null}));
    e.close();
}
