//! Reticulum routes kept between runs.
//!
//! Prns can keep its tables itself (`NodePersistence`), but that worker saves two seconds after every announce heard and stops the
//! node when the disk is full. Cache drives the same public pieces on its own schedule instead: the sealed region files are Prns's
//! own ([`FileStore`]), restored before the node runs ([`RnsNode`](crate::RnsNode) seeds them) and written by [`RouteFlusher`] every
//! [`ROUTE_FLUSH_EVERY`], on request, and when the node stops. Expiry is Reticulum's own: nothing here caps the table.
//!
//! One thing is Reticulum's own too, and is done here at restore: a route over an interface that is not there is not restored.
//! [`CacheRouteStore`] reads the routing table back through a [`RouteFilter`] that drops the rows whose interface will not attach at
//! launch (a TCP client or entry point that is off or not allowed, Wi-Fi with Wi-Fi off, Bluetooth with Bluetooth off).

use std::collections::HashSet;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{anyhow, Result};
use personal_rns::interfaces::{InterfaceId, InterfaceKind};
use personal_rns::persistence::{
    read_routing_table_snapshot, routing_table_snapshot_len, write_routing_table_snapshot, FileStore, FileStoreError, PersistedStore,
    Removal, SnapshotRegion,
};
use personal_rns::runtime::{FlushMark, PrnsNodeHandle};

/// How often a running node writes its routes.
pub const ROUTE_FLUSH_EVERY: Duration = Duration::from_secs(30 * 60);
/// How long the write at stop may take.
pub const ROUTE_STOP_FLUSH_WITHIN: Duration = Duration::from_secs(2);

/// Which restored routes are kept: those whose interface comes back at launch.
#[derive(Debug, Clone, Default)]
pub struct RouteFilter {
    /// The ids of the TCP clients and entry points attached at launch.
    pub tcp_clients: HashSet<InterfaceId>,
    /// A Wi-Fi interface is attached at launch.
    pub wifi: bool,
    /// Bluetooth is on at launch.
    pub bluetooth: bool,
}

impl RouteFilter {
    /// The id Prns gives a TCP client connecting to `addr` (`host:port`).
    pub fn tcp_client_id(addr: &str) -> InterfaceId {
        InterfaceId::from_channel_tag(InterfaceKind::TcpClient, addr.as_bytes())
    }

    /// Whether a route received over `id` is restored. Interfaces of other kinds (a listener's peers, radios, ...) are left to Reticulum.
    pub fn keeps(&self, id: &InterfaceId) -> bool {
        match id.kind() {
            Some(InterfaceKind::TcpClient) => self.tcp_clients.contains(id),
            Some(InterfaceKind::AutoWifi | InterfaceKind::WifiPeer) => self.wifi,
            Some(InterfaceKind::BluetoothAuto | InterfaceKind::BluetoothPeer) => self.bluetooth,
            _ => true,
        }
    }
}

/// Prns's file store, with the routing table filtered by a [`RouteFilter`] as it is read back.
pub struct CacheRouteStore {
    inner: FileStore,
    filter: RouteFilter,
    /// Rows the last read of the routing table left out.
    filtered: Arc<AtomicU32>,
}

impl CacheRouteStore {
    pub fn new(dir: impl Into<PathBuf>, filter: RouteFilter) -> Self {
        Self { inner: FileStore::new(dir), filter, filtered: Arc::default() }
    }

    /// How many rows the filter has left out (of the last read of the routing table).
    pub fn filtered(&self) -> Arc<AtomicU32> {
        self.filtered.clone()
    }
}

impl PersistedStore for CacheRouteStore {
    type Error = FileStoreError;

    fn stored_len(&self, region: SnapshotRegion) -> Result<Option<usize>, Self::Error> {
        self.inner.stored_len(region)
    }

    fn load<'b>(&self, region: SnapshotRegion, buf: &'b mut [u8]) -> Result<Option<&'b [u8]>, Self::Error> {
        if !matches!(region, SnapshotRegion::RoutingTable) {
            return self.inner.load(region, buf);
        }
        let n = match self.inner.load(region, buf)? {
            Some(b) => b.len(),
            None => return Ok(None),
        };
        // A file that does not read back is handed on as it is: Prns counts it refused and the node starts without those routes.
        let filtered: Option<(Vec<u8>, u32)> = (|| {
            let rows = read_routing_table_snapshot(&buf[..n]).ok()?;
            let total = rows.remaining_row_count();
            let kept = rows.filter_map(|r| r.ok()).filter(|r| self.filter.keeps(&r.entry.receiving_interface));
            let mut out = vec![0u8; routing_table_snapshot_len(kept.clone())];
            let written = write_routing_table_snapshot(kept.clone(), &mut out).ok()?;
            out.truncate(written);
            let left = u32::try_from(kept.count()).ok()?;
            Some((out, total.saturating_sub(left)))
        })();
        match filtered {
            Some((out, left_out)) if out.len() <= n => {
                self.filtered.store(left_out, Ordering::Relaxed);
                buf[..out.len()].copy_from_slice(&out);
                Ok(Some(&buf[..out.len()]))
            }
            _ => Ok(Some(&buf[..n])),
        }
    }

    fn store(&mut self, region: SnapshotRegion, snapshot: &[u8]) -> Result<(), Self::Error> {
        self.inner.store(region, snapshot)
    }

    fn remove(&mut self, region: SnapshotRegion) -> Result<Removal, Self::Error> {
        self.inner.remove(region)
    }
}

/// Writes a running node's tables to its [`CacheRouteStore`]: only the regions that changed since the last write (the timebase
/// always), one write at a time.
pub struct RouteFlusher {
    handle: PrnsNodeHandle,
    state: tokio::sync::Mutex<(CacheRouteStore, FlushMark)>,
}

impl RouteFlusher {
    pub fn new(handle: PrnsNodeHandle, store: CacheRouteStore) -> Self {
        Self { handle, state: tokio::sync::Mutex::new((store, FlushMark::default())) }
    }

    pub async fn flush(&self) -> Result<()> {
        let mut g = self.state.lock().await;
        let (store, mark) = &mut *g;
        self.handle
            .flush_changed_to_store(store, mark)
            .await
            .map(|_| ())
            .map_err(|e| anyhow!("the routes could not be written: {e:?}"))
    }

    /// The write at stop: within [`ROUTE_STOP_FLUSH_WITHIN`], whatever happens.
    pub async fn flush_at_stop(&self) {
        match tokio::time::timeout(ROUTE_STOP_FLUSH_WITHIN, self.flush()).await {
            Ok(Ok(())) => {}
            Ok(Err(e)) => eprintln!("cache_rns: {e}"),
            Err(_) => eprintln!("cache_rns: the routes were not written at stop in time"),
        }
    }
}

/// What restoring the routes did, for the log and the tests.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct RestoreReport {
    /// Routes put back into the table.
    pub restored: u32,
    /// Rows the file held for interfaces that are not there at launch (left out).
    pub filtered: u32,
    /// Rows Reticulum refused (a damaged file, a signature that does not check).
    pub refused: u32,
    /// Rows Reticulum dropped (expired, a better route already there).
    pub dropped: u32,
}
