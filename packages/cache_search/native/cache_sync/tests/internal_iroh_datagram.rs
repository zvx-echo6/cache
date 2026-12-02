//! Actual pinned iroh endpoints: the default-off internal hook drops ciphertext without
//! destroying the endpoint, follows sender clones/reconnects, and releases at expiry.
//! This verifies the test seam, not Cache saved-peer authentication or phone acceptance.

use std::time::Duration;

// The path-included private contract uses its upstream crate name; resolve that one type
// through iroh's existing public re-export without adding a dependency to cache_sync.
#[cfg(feature = "internal-acceptance")]
extern crate self as iroh_base;
#[cfg(feature = "internal-acceptance")]
pub use iroh::EndpointAddr;

use iroh::{endpoint::{presets, Connection}, Endpoint, RelayMode};
use tokio::{task::JoinHandle, time::timeout};

const ALPN: &[u8] = b"cache/internal-datagram-test/1";
const LIMIT: Duration = Duration::from_secs(6);

async fn endpoint() -> Endpoint {
    Endpoint::builder(presets::Minimal)
        .relay_mode(RelayMode::Disabled)
        .clear_ip_transports()
        .bind_addr("127.0.0.1:0").unwrap()
        .alpns(vec![ALPN.to_vec()])
        .bind().await.unwrap()
}

struct EchoServer {
    endpoint: Endpoint,
    task: Option<JoinHandle<()>>,
}
impl EchoServer {
    async fn new() -> Self {
        let endpoint = endpoint().await;
        let serving = endpoint.clone();
        let task = tokio::spawn(async move {
            let mut connections = tokio::task::JoinSet::new();
            loop {
                tokio::select! {
                    incoming = serving.accept() => {
                        let Some(incoming) = incoming else { break; };
                        connections.spawn(async move {
                            let Ok(connection) = incoming.await else { return; };
                            while let Ok((mut send, mut recv)) = connection.accept_bi().await {
                                let Ok(bytes) = recv.read_to_end(4096).await else { break; };
                                if send.write_all(&bytes).await.is_err() { break; }
                                if send.finish().is_err() { break; }
                            }
                        });
                    }
                    _ = connections.join_next(), if !connections.is_empty() => {}
                }
            }
            connections.abort_all();
            while connections.join_next().await.is_some() {}
        });
        Self { endpoint, task: Some(task) }
    }
    async fn close(mut self) {
        self.endpoint.close().await;
        if let Some(task) = self.task.take() { timeout(LIMIT, task).await.unwrap().unwrap(); }
    }
}
impl Drop for EchoServer {
    fn drop(&mut self) { if let Some(task) = self.task.take() { task.abort(); } }
}

async fn connect(client: &Endpoint, server: &Endpoint) -> Connection {
    timeout(LIMIT, client.connect(server.addr(), ALPN)).await.unwrap().unwrap()
}
async fn exchange(connection: &Connection, bytes: &[u8]) -> Vec<u8> {
    timeout(LIMIT, async {
        let (mut send, mut recv) = connection.open_bi().await.unwrap();
        send.write_all(bytes).await.unwrap();
        send.finish().unwrap();
        recv.read_to_end(4096).await.unwrap()
    }).await.unwrap()
}

// This positive control also compiles/runs with internal-acceptance disabled.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn ordinary_endpoints_exchange_without_internal_hook() {
    let server = EchoServer::new().await;
    let client = endpoint().await;
    let connection = connect(&client, &server.endpoint).await;
    assert_eq!(exchange(&connection, b"ordinary-off-control").await, b"ordinary-off-control");
    connection.close(0u32.into(), b"done");
    client.close().await;
    server.close().await;
}

#[cfg(feature = "internal-acceptance")]
mod enabled {
    use super::*;
    use std::sync::{Arc, Mutex, atomic::{AtomicUsize, Ordering}};
    use std::time::Instant;
    use iroh::endpoint::{AfterHandshakeOutcome, EndpointHooks};

    #[derive(Debug, Default)]
    struct Gate {
        until: Mutex<Option<(Instant, bool)>>,
        tx_offered: AtomicUsize,
        tx_accepted: AtomicUsize,
        rx_accepted: AtomicUsize,
        dropped: AtomicUsize,
        handshakes_after_tx_acceptance: AtomicUsize,
    }
    impl Gate {
        fn arm(&self, receive: bool, duration: Duration) {
            *self.until.lock().unwrap() = Some((Instant::now() + duration, receive));
        }
    }
    #[derive(Debug, Clone)]
    struct Hook(Arc<Gate>);
    impl std::ops::Deref for Hook {
        type Target = Gate;
        fn deref(&self) -> &Gate { &self.0 }
    }
    impl EndpointHooks for Hook {
        fn internal_datagram(&self, receive: bool, bytes: usize, accepted: bool) -> bool {
            assert!(bytes > 0);
            if accepted {
                if receive { self.rx_accepted.fetch_add(1, Ordering::Relaxed); }
                else { self.tx_accepted.fetch_add(1, Ordering::Relaxed); }
                return false;
            }
            if !receive { self.tx_offered.fetch_add(1, Ordering::Relaxed); }
            let mut until = self.until.lock().unwrap();
            if until.is_some_and(|(deadline, _)| Instant::now() >= deadline) { *until = None; }
            let drop = until.is_some_and(|(_, direction)| receive == direction);
            if drop { self.dropped.fetch_add(1, Ordering::Relaxed); }
            drop
        }
        async fn after_handshake(&self, _connection: &Connection) -> AfterHandshakeOutcome {
            if self.tx_accepted.load(Ordering::Relaxed) > 0 {
                self.handshakes_after_tx_acceptance.fetch_add(1, Ordering::Relaxed);
            }
            AfterHandshakeOutcome::accept()
        }
    }
    async fn gated_endpoint(gate: Arc<Gate>, secret: Option<iroh::SecretKey>) -> Endpoint {
        let mut builder = Endpoint::builder(presets::Minimal)
            .relay_mode(RelayMode::Disabled)
            .clear_ip_transports()
            .bind_addr("127.0.0.1:0").unwrap()
            .alpns(vec![ALPN.to_vec()])
            .hooks(Hook(gate));
        if let Some(secret) = secret { builder = builder.secret_key(secret); }
        builder.bind().await.unwrap()
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn actual_backend_acceptance_is_observed_before_handshake_completion() {
        let server = EchoServer::new().await;
        let gate = Arc::new(Gate::default());
        let client = gated_endpoint(gate.clone(), None).await;
        let connection = connect(&client, &server.endpoint).await;
        assert!(gate.tx_accepted.load(Ordering::Relaxed) > 0);
        assert!(gate.handshakes_after_tx_acceptance.load(Ordering::Relaxed) > 0);
        assert_eq!(exchange(&connection, b"accepted-before-handshake").await, b"accepted-before-handshake");
        // Only one IPv4 loopback path is configured, no gate is armed and these tiny
        // exchanges do not saturate the UDP backend. Every offered send must get an actual
        // local-backend receipt, including initial Mixed-map packets sent by queued clones.
        let balanced = timeout(Duration::from_secs(1), async {
            loop {
                let offered = gate.tx_offered.load(Ordering::Relaxed);
                let accepted = gate.tx_accepted.load(Ordering::Relaxed);
                if offered > 0 && offered == accepted { return; }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        }).await;
        assert!(balanced.is_ok(), "quiet loopback lost backend receipts: offered={} accepted={}",
            gate.tx_offered.load(Ordering::Relaxed), gate.tx_accepted.load(Ordering::Relaxed));
        connection.close(0u32.into(), b"done");
        client.close().await;
        server.close().await;
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn transmit_loss_gates_live_and_reconnecting_senders_then_expires_without_native_failure() {
        let server = EchoServer::new().await;
        let gate = Arc::new(Gate::default());
        let client = gated_endpoint(gate.clone(), None).await;
        let key = client.secret_key().clone();
        let live = connect(&client, &server.endpoint).await;
        assert_eq!(exchange(&live, b"before-arm").await, b"before-arm");
        gate.arm(false, Duration::from_secs(2));
        tokio::time::sleep(Duration::from_millis(20)).await;
        let accepted_before = gate.tx_accepted.load(Ordering::Relaxed);
        let mut pending = Box::pin(exchange(&live, b"retained-live-stream"));
        assert!(timeout(Duration::from_millis(120), &mut pending).await.is_err());
        let mut reconnect = Box::pin(client.connect(server.endpoint.addr(), ALPN));
        assert!(timeout(Duration::from_millis(120), &mut reconnect).await.is_err());
        assert!(gate.dropped.load(Ordering::Relaxed) > 0);
        assert_eq!(gate.tx_accepted.load(Ordering::Relaxed), accepted_before);
        // A different endpoint does not inherit this endpoint's armed drop gate.
        let other = endpoint().await;
        let unaffected = connect(&other, &server.endpoint).await;
        assert_eq!(exchange(&unaffected, b"other-endpoint").await, b"other-endpoint");
        unaffected.close(0u32.into(), b"done");
        other.close().await;
        // No release/control call: expiry restores both existing and newly queued connection IO.
        assert_eq!(pending.await, b"retained-live-stream");
        let fresh = timeout(LIMIT, &mut reconnect).await.unwrap().unwrap();
        assert_eq!(exchange(&fresh, b"after-expiry").await, b"after-expiry");
        fresh.close(0u32.into(), b"done");
        live.close(0u32.into(), b"done");
        drop(reconnect);
        client.close().await;
        // Same identity, a replacement Endpoint object: old gate remains armed but is not inherited.
        gate.arm(false, Duration::from_secs(2));
        let replacement = Endpoint::builder(presets::Minimal)
            .secret_key(key)
            .relay_mode(RelayMode::Disabled)
            .clear_ip_transports()
            .bind_addr("127.0.0.1:0").unwrap()
            .alpns(vec![ALPN.to_vec()])
            .bind().await.unwrap();
        let replacement_connection = connect(&replacement, &server.endpoint).await;
        assert_eq!(exchange(&replacement_connection, b"replacement-same-identity").await, b"replacement-same-identity");
        replacement_connection.close(0u32.into(), b"done");
        replacement.close().await;
        server.close().await;
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn receive_loss_drains_batches_and_resumes_without_starving_another_endpoint() {
        let server = EchoServer::new().await;
        let gate = Arc::new(Gate::default());
        let client = gated_endpoint(gate.clone(), None).await;
        let live = connect(&client, &server.endpoint).await;
        assert_eq!(exchange(&live, b"rx-baseline").await, b"rx-baseline");
        gate.arm(true, Duration::from_secs(1));
        tokio::time::sleep(Duration::from_millis(20)).await;
        let accepted_before = gate.rx_accepted.load(Ordering::Relaxed);
        let mut pending = Box::pin(exchange(&live, b"rx-expiry-resume"));
        assert!(timeout(Duration::from_millis(120), &mut pending).await.is_err());
        assert!(gate.dropped.load(Ordering::Relaxed) > 0);
        assert_eq!(gate.rx_accepted.load(Ordering::Relaxed), accepted_before);
        let other = endpoint().await;
        let unaffected = connect(&other, &server.endpoint).await;
        assert_eq!(exchange(&unaffected, b"not-starved").await, b"not-starved");
        unaffected.close(0u32.into(), b"done");
        other.close().await;
        assert_eq!(pending.await, b"rx-expiry-resume");
        assert!(gate.rx_accepted.load(Ordering::Relaxed) > accepted_before);
        live.close(0u32.into(), b"done");
        client.close().await;
        server.close().await;
    }
}

// Source-include the exact private hook/result contract so Pending/WouldBlock can be
// exercised deterministically. Network integration above uses the actual public iroh hook.
#[cfg(feature = "internal-acceptance")]
mod endpoint {
    pub(crate) mod connection { pub(crate) use iroh::endpoint::Connection; }
    pub(crate) mod quic { pub(crate) use iroh::endpoint::VarInt; }
}
#[cfg(feature = "internal-acceptance")]
#[allow(dead_code)]
#[path = "../../vendor/iroh-internal-1.3.0/src/endpoint/hooks.rs"]
mod hook_contract;
