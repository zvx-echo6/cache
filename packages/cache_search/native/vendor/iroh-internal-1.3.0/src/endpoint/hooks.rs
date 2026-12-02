use std::future::Future;
use std::pin::Pin;

use iroh_base::EndpointAddr;

use crate::endpoint::{connection::Connection, quic::VarInt};

type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Outcome of [`EndpointHooks::before_connect`]
#[derive(Debug)]
pub enum BeforeConnectOutcome {
    /// Accept the connect attempt.
    Accept,
    /// Reject the connect attempt.
    Reject,
}

/// Outcome of [`EndpointHooks::after_handshake`]
#[derive(Debug)]
pub enum AfterHandshakeOutcome {
    /// Accept the connection.
    Accept,
    /// Reject and close the connection.
    ///
    /// See [`Connection::close`] for details on `error_code` and `reason`.
    ///
    /// [`Connection::close`]: crate::endpoint::Connection::close
    Reject {
        /// Error code to send with the connection close frame.
        error_code: VarInt,
        /// Close reason to send with the connection close frame.
        reason: Vec<u8>,
    },
}

impl AfterHandshakeOutcome {
    /// Returns [`Self::Accept`].
    pub fn accept() -> Self {
        Self::Accept
    }

    /// Returns [`Self::Reject`].
    pub fn reject(&self, error_code: VarInt, reason: &[u8]) -> Self {
        Self::Reject {
            error_code,
            reason: reason.to_vec(),
        }
    }
}

/// EndpointHooks intercept the connection establishment process of an [`Endpoint`].
///
/// Use [`Builder::hooks`] to install hooks onto an endpoint.
///
/// For each hook, all installed hooks are invoked in the order they were installed on
/// the endpoint builder. If a hook returns `Accept`, processing continues with the next
/// hook. If a hook returns `Reject`, processing is aborted and further hooks
/// are not invoked for this hook point.
///
/// ## Notes to implementers
///
/// As hooks are stored on the endpoint, you must make sure to never store an [`Endpoint`]
/// on the hook struct itself, as this would create reference counting loop and cause the
/// endpoint to never be dropped, leaking memory.
///
/// [`Endpoint`]: crate::Endpoint
/// [`Builder::hooks`]: crate::endpoint::Builder::hooks
pub trait EndpointHooks: std::fmt::Debug + Send + Sync {
    /// Internal-build ciphertext loss hook, scoped to this endpoint and its sender clones.
    ///
    /// With `accepted == false`, returns whether to silently consume the outgoing datagram
    /// or drained receive batch before delivery. No transport-failure callback is synthesized.
    /// With `accepted == true`, observes actual backend send acceptance or a receive batch
    /// admitted for processing; the return value is ignored. Pending/WouldBlock and packets
    /// with no usable transport are never reported as accepted. `bytes` is ciphertext size;
    /// receive batches and segmented sends can contain more than one datagram.
    #[cfg(feature = "internal-acceptance")]
    fn internal_datagram(&self, _receive: bool, _bytes: usize, _accepted: bool) -> bool {
        false
    }
    /// Intercept outgoing connections before they are started.
    ///
    /// This is called whenever a new outgoing connection is initiated via [`Endpoint::connect`]
    /// or [`Endpoint::connect_with_opts`].
    ///
    /// If any hook returns [`BeforeConnectOutcome::Reject`], the connection attempt is aborted
    /// before any packets are sent to the remote.
    ///
    /// [`Endpoint::connect`]: crate::Endpoint::connect
    /// [`Endpoint::connect_with_opts`]: crate::Endpoint::connect_with_opts
    fn before_connect<'a>(
        &'a self,
        _remote_addr: &'a EndpointAddr,
        _alpn: &'a [u8],
    ) -> impl Future<Output = BeforeConnectOutcome> + Send + 'a {
        async { BeforeConnectOutcome::Accept }
    }

    /// Intercept both incoming and outgoing connections once the TLS handshake has completed.
    ///
    /// At this point in time, we know the remote's endpoint id and ALPN. If any hook returns
    /// [`AfterHandshakeOutcome::Reject`], the connection is closed with the provided error code
    /// and reason.
    ///
    /// The hook receives the [`Connection`] by reference so that implementations can read any
    /// information they need synchronously. Do not clone the [`Connection`] out of the hook:
    /// holding a strong [`Connection`] handle keeps the connection alive and disables
    /// close-on-drop, which the primary use sites of the connection might rely on. If you need to
    /// keep a reference for later (for example to wait for the connection to close, or to
    /// look up the connection in a map), call [`Connection::weak_handle`] and store the
    /// resulting [`WeakConnectionHandle`] instead.
    ///
    /// [`WeakConnectionHandle`]: crate::endpoint::WeakConnectionHandle
    fn after_handshake<'a>(
        &'a self,
        _conn: &'a Connection,
    ) -> impl Future<Output = AfterHandshakeOutcome> + Send + 'a {
        async { AfterHandshakeOutcome::accept() }
    }
}

pub(crate) trait DynEndpointHooks: std::fmt::Debug + Send + Sync {
    #[cfg(feature = "internal-acceptance")]
    fn internal_datagram(&self, receive: bool, bytes: usize, accepted: bool) -> bool;
    fn before_connect<'a>(
        &'a self,
        remote_addr: &'a EndpointAddr,
        alpn: &'a [u8],
    ) -> BoxFuture<'a, BeforeConnectOutcome>;
    fn after_handshake<'a>(&'a self, conn: &'a Connection) -> BoxFuture<'a, AfterHandshakeOutcome>;
}

impl<T: EndpointHooks> DynEndpointHooks for T {
    #[cfg(feature = "internal-acceptance")]
    fn internal_datagram(&self, receive: bool, bytes: usize, accepted: bool) -> bool {
        EndpointHooks::internal_datagram(self, receive, bytes, accepted)
    }
    fn before_connect<'a>(
        &'a self,
        remote_addr: &'a EndpointAddr,
        alpn: &'a [u8],
    ) -> BoxFuture<'a, BeforeConnectOutcome> {
        Box::pin(EndpointHooks::before_connect(self, remote_addr, alpn))
    }

    fn after_handshake<'a>(&'a self, conn: &'a Connection) -> BoxFuture<'a, AfterHandshakeOutcome> {
        Box::pin(EndpointHooks::after_handshake(self, conn))
    }
}

#[derive(Debug, Default)]
pub(crate) struct EndpointHooksList {
    inner: Vec<Box<dyn DynEndpointHooks>>,
}

impl EndpointHooksList {
    #[cfg(feature = "internal-acceptance")]
    pub(crate) fn internal_datagram(&self, receive: bool, bytes: usize, accepted: bool) -> bool {
        let mut drop = false;
        for hook in &self.inner {
            let requested = hook.internal_datagram(receive, bytes, accepted);
            drop |= !accepted && requested;
        }
        drop
    }

    #[cfg(feature = "internal-acceptance")]
    pub(crate) fn internal_transmit_result(
        &self,
        bytes: usize,
        result: std::task::Poll<std::io::Result<()>>,
    ) -> std::task::Poll<std::io::Result<()>> {
        if matches!(&result, std::task::Poll::Ready(Ok(()))) {
            self.internal_datagram(false, bytes, true);
        }
        result
    }
    pub(super) fn push(&mut self, hook: impl EndpointHooks + 'static) {
        let hook: Box<dyn DynEndpointHooks> = Box::new(hook);
        self.inner.push(hook);
    }

    pub(super) async fn before_connect(
        &self,
        remote_addr: &EndpointAddr,
        alpn: &[u8],
    ) -> BeforeConnectOutcome {
        for hook in self.inner.iter() {
            match hook.before_connect(remote_addr, alpn).await {
                BeforeConnectOutcome::Accept => continue,
                reject @ BeforeConnectOutcome::Reject => {
                    return reject;
                }
            }
        }
        BeforeConnectOutcome::Accept
    }

    pub(super) async fn after_handshake(&self, conn: &Connection) -> AfterHandshakeOutcome {
        for hook in self.inner.iter() {
            match hook.after_handshake(conn).await {
                AfterHandshakeOutcome::Accept => continue,
                reject @ AfterHandshakeOutcome::Reject { .. } => {
                    return reject;
                }
            }
        }
        AfterHandshakeOutcome::Accept
    }
}


#[cfg(all(test, feature = "internal-acceptance"))]
mod internal_tests {
    use super::*;
    use std::sync::{Arc, atomic::{AtomicUsize, Ordering}};
    use std::task::Poll;

    #[derive(Debug)]
    struct Observe(Arc<AtomicUsize>);
    impl EndpointHooks for Observe {
        fn internal_datagram(&self, _receive: bool, _bytes: usize, accepted: bool) -> bool {
            if accepted { self.0.fetch_add(1, Ordering::Relaxed); }
            // An observer's return value cannot suppress another accepted observer.
            true
        }
    }

    #[test]
    fn pending_would_block_and_errors_are_not_backend_acceptance() {
        let accepted = Arc::new(AtomicUsize::new(0));
        let mut hooks = EndpointHooksList::default();
        hooks.push(Observe(accepted.clone()));
        assert!(hooks.internal_transmit_result(10, Poll::Pending).is_pending());
        for kind in [std::io::ErrorKind::WouldBlock, std::io::ErrorKind::NotConnected] {
            assert!(matches!(hooks.internal_transmit_result(10, Poll::Ready(Err(kind.into()))), Poll::Ready(Err(_))));
        }
        assert_eq!(accepted.load(Ordering::Relaxed), 0);
        assert!(matches!(hooks.internal_transmit_result(10, Poll::Ready(Ok(()))), Poll::Ready(Ok(()))));
        assert_eq!(accepted.load(Ordering::Relaxed), 1);
    }

    #[test]
    fn every_observer_sees_acceptance_even_if_an_earlier_hook_returns_true() {
        let first = Arc::new(AtomicUsize::new(0));
        let second = Arc::new(AtomicUsize::new(0));
        let mut hooks = EndpointHooksList::default();
        hooks.push(Observe(first.clone()));
        hooks.push(Observe(second.clone()));
        assert!(!hooks.internal_datagram(false, 10, true));
        assert_eq!(first.load(Ordering::Relaxed), 1);
        assert_eq!(second.load(Ordering::Relaxed), 1);
    }
}
