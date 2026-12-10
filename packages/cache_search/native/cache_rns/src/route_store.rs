//! Reticulum routes kept between runs.
//!
//! Prns can keep its tables itself (`NodePersistence`), but that worker saves two seconds after every announce heard and stops the
//! node when the disk is full. Cache drives the same public pieces on its own schedule instead: the sealed region files are Prns's
//! own ([`FileStore`]), restored before the node runs ([`RnsNode`](crate::RnsNode) seeds them) and written by [`RouteFlusher`] every
//! [`ROUTE_FLUSH_EVERY`], on request, and when the node stops. Expiry is Reticulum's own: nothing here caps the table.
//!
//! A saved route is never lost. Every saved row is seeded at start, whichever connection it came in over; Prns keeps a seeded row
//! warm for its short grace (`Departure::MayReturn`, about five minutes) and drops it if its connection has not come back by then.
//! Prns writes the live table whole, so a row it dropped would leave the file at the next write. [`CacheRouteStore`] therefore
//! keeps what was in the file at start and merges back every row the live table does not have ("held"), unless
//! - the row has expired (Reticulum's own route lifetime, from its last use), or
//! - the live table has a route for that destination that is not this row (the node learned a newer one: it wins, for good).
//!
//! Held rows are seeded again at the next start, and again need their connection to come up in time.

use std::collections::HashSet;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{anyhow, Result};
use personal_rns::interfaces::{InterfaceId, InterfaceKind, InterfaceMode};
use personal_rns::persistence::{
    read_routing_table_snapshot, read_timebase_snapshot, routing_table_snapshot_len, write_routing_table_snapshot, FileStore,
    FileStoreError, PersistedStore, Removal, SnapshotRegion,
};
use personal_rns::runtime::{FlushMark, PrnsNodeHandle};
use prns_core::routing::announce::defaults::route_expiry_millis;
use prns_core::routing::PersistedRouteRow;
use prns_core::wire::DestinationHash;

/// How often a running node writes its routes.
pub const ROUTE_FLUSH_EVERY: Duration = Duration::from_secs(30 * 60);
/// Held while a route file is written, so two writers in the process (an old node's stop write and the new node's first write) take turns.
static WRITE_ONE_AT_A_TIME: Mutex<()> = Mutex::new(());
/// Tries a write makes when its staging file is taken by another writer in the process, and the pause before the second (the third waits twice as long).
pub const STORE_ATTEMPTS: u32 = 3;
pub const STORE_BACKOFF: Duration = Duration::from_millis(50);
/// How long the write at stop may take.
pub const ROUTE_STOP_FLUSH_WITHIN: Duration = Duration::from_secs(2);

/// The kind of connection a route came in over, as the log says it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Connection {
    Tcp,
    Wifi,
    Bluetooth,
}

/// Which connections are attached at launch (a held route is one whose connection is not).
#[derive(Debug, Clone, Default)]
pub struct RouteFilter {
    /// The ids of the TCP clients and entry points attached at launch.
    pub tcp_clients: HashSet<InterfaceId>,
    /// A Wi-Fi interface is attached at launch.
    pub wifi: bool,
}

impl RouteFilter {
    /// The id Prns gives a TCP client connecting to `addr` (`host:port`).
    pub fn tcp_client_id(addr: &str) -> InterfaceId {
        InterfaceId::from_channel_tag(InterfaceKind::TcpClient, addr.as_bytes())
    }

    /// The connection a route over `id` needs, and whether it is attached at launch. `None` for kinds left wholly to Reticulum (a
    /// listener's peers, radios, ...). Bluetooth is never attached when the node opens (the app attaches it after the node is up),
    /// so its routes are always counted as waiting for their connection.
    pub fn connection(&self, id: &InterfaceId) -> Option<(Connection, bool)> {
        match id.kind()? {
            InterfaceKind::TcpClient => Some((Connection::Tcp, self.tcp_clients.contains(id))),
            InterfaceKind::AutoWifi | InterfaceKind::WifiPeer => Some((Connection::Wifi, self.wifi)),
            InterfaceKind::BluetoothAuto | InterfaceKind::BluetoothPeer => Some((Connection::Bluetooth, false)),
            _ => None,
        }
    }
}

/// Whether a saved row is past its lifetime at engine time `now` (millis): Reticulum's own, counted from the row's last use. The mode
/// of a held row's interface is not known (it is not attached), so the longest lifetime Reticulum gives any mode is used: a held
/// row is never dropped earlier than Reticulum would drop it, and one that Reticulum culls on attach (a shorter mode) is counted
/// expired by Reticulum then.
fn expired(row: &PersistedRouteRow<'_>, now: u64) -> bool {
    let last_use = row.entry.learned_at.0.max(row.entry.last_route_activity_at.0);
    now >= last_use.saturating_add(route_expiry_millis(InterfaceMode::Full))
}

fn encode(rows: &[PersistedRouteRow<'_>]) -> Option<Vec<u8>> {
    let mut out = vec![0u8; routing_table_snapshot_len(rows.iter().cloned())];
    let n = write_routing_table_snapshot(rows.iter().cloned(), &mut out).ok()?;
    out.truncate(n);
    Some(out)
}

/// What the file held at start, and what has been decided about it since.
#[derive(Default)]
struct Held {
    /// The routing-table file as it was at start, without the rows already expired then.
    start: Option<Vec<u8>>,
    /// Destinations the node has since learned a different route for: the saved row never comes back.
    superseded: Vec<DestinationHash>,
    /// The engine time of the latest flush (the timebase is written just before the table).
    now: Option<u64>,
}

/// What reading the routing table at start found, for the log.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct LoadCounts {
    /// Rows handed to Prns to seed.
    pub rows: u32,
    /// Rows already past their lifetime (left out, and gone from the file at the next write).
    pub expired: u32,
    /// Rows whose connection is not attached at launch, by kind.
    pub held_tcp: u32,
    pub held_wifi: u32,
    pub held_bluetooth: u32,
}

/// Prns's file store, with the routing table kept whole across writes (see the module doc).
pub struct CacheRouteStore {
    inner: FileStore,
    filter: RouteFilter,
    /// The engine time at start (millis), for the expiry of the rows read back.
    now_at_start: u64,
    held: Mutex<Held>,
    counts: Mutex<LoadCounts>,
    /// Saved rows the last write kept although the live table did not have them.
    held_now: Arc<AtomicU32>,
}

impl CacheRouteStore {
    pub fn new(dir: impl Into<PathBuf>, filter: RouteFilter, now_at_start: u64) -> Self {
        Self { inner: FileStore::new(dir), filter, now_at_start, held: Mutex::default(), counts: Mutex::default(), held_now: Arc::default() }
    }

    /// What the read of the routing table at start found.
    pub fn load_counts(&self) -> LoadCounts {
        *self.counts.lock().unwrap()
    }

    /// How many saved rows the last write kept in the file although the live table did not have them.
    pub fn held_now(&self) -> Arc<AtomicU32> {
        self.held_now.clone()
    }

    /// Whether the file had saved rows at start (so a write has something to merge, and must not be skipped as unchanged).
    fn has_saved(&self) -> bool {
        self.held.lock().unwrap().start.is_some()
    }

    /// The live table `snapshot` plus the saved rows it lacks. `None` when there is nothing to merge (no saved rows, or a side does
    /// not read back): the snapshot is then written as it is.
    fn merge_held(&self, snapshot: &[u8]) -> Option<Vec<u8>> {
        let mut held = self.held.lock().unwrap();
        let start = held.start.clone()?;
        let live: Vec<PersistedRouteRow<'_>> = read_routing_table_snapshot(snapshot).ok()?.collect::<Result<_, _>>().ok()?;
        let saved: Vec<PersistedRouteRow<'_>> = read_routing_table_snapshot(&start).ok()?.collect::<Result<_, _>>().ok()?;
        let now = held.now.unwrap_or(self.now_at_start);
        let mut keep: Vec<PersistedRouteRow<'_>> = live.clone();
        let mut kept_saved = 0u32;
        for row in saved {
            if held.superseded.contains(&row.destination) {
                continue;
            }
            match live.iter().find(|l| l.destination == row.destination) {
                // The same route, live: nothing to hold. A different one: the node learned it since, and it wins for good.
                Some(l) => {
                    if l.announce_id != row.announce_id {
                        held.superseded.push(row.destination);
                    }
                }
                None if expired(&row, now) => {}
                None => {
                    keep.push(row);
                    kept_saved += 1;
                }
            }
        }
        self.held_now.store(kept_saved, Ordering::Relaxed);
        encode(&keep)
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
        let read: Option<(Vec<u8>, LoadCounts)> = (|| {
            let rows = read_routing_table_snapshot(&buf[..n]).ok()?;
            let mut counts = LoadCounts::default();
            let mut kept = Vec::new();
            for row in rows {
                let row = row.ok()?;
                if expired(&row, self.now_at_start) {
                    counts.expired += 1;
                    continue;
                }
                if let Some((c, false)) = self.filter.connection(&row.entry.receiving_interface) {
                    match c {
                        Connection::Tcp => counts.held_tcp += 1,
                        Connection::Wifi => counts.held_wifi += 1,
                        Connection::Bluetooth => counts.held_bluetooth += 1,
                    }
                }
                kept.push(row);
            }
            counts.rows = u32::try_from(kept.len()).ok()?;
            Some((encode(&kept)?, counts))
        })();
        match read {
            Some((out, counts)) if out.len() <= n => {
                *self.counts.lock().unwrap() = counts;
                self.held.lock().unwrap().start = Some(out.clone());
                buf[..out.len()].copy_from_slice(&out);
                Ok(Some(&buf[..out.len()]))
            }
            _ => Ok(Some(&buf[..n])),
        }
    }

    fn store(&mut self, region: SnapshotRegion, snapshot: &[u8]) -> Result<(), Self::Error> {
        self.store_region(region, snapshot)
    }

    fn remove(&mut self, region: SnapshotRegion) -> Result<Removal, Self::Error> {
        self.inner.remove(region)
    }
}

impl CacheRouteStore {
    fn store_region(&mut self, region: SnapshotRegion, snapshot: &[u8]) -> Result<(), FileStoreError> {
        match region {
            SnapshotRegion::Timebase => {
                if let Ok(t) = read_timebase_snapshot(snapshot) {
                    self.held.lock().unwrap().now = Some(t.0);
                }
            }
            SnapshotRegion::RoutingTable => {
                if let Some(merged) = self.merge_held(snapshot) {
                    return self.store_retrying(region, &merged);
                }
            }
            _ => {}
        }
        self.store_retrying(region, snapshot)
    }

    /// Prns stages a write in `.<region>.<pid>.staging`, a name two writers in one process share: when one renames it away the other
    /// finds it gone (`NotFound`). That happens when a node is replaced while the old one is still writing its stop write. Such a write
    /// is tried again, at most [`STORE_ATTEMPTS`] times (writes in the process also take turns, so this is a backstop) with a short pause (under half a second in all), and logged once if every
    /// attempt fails; any other error is returned at once.
    fn store_retrying(&mut self, region: SnapshotRegion, bytes: &[u8]) -> Result<(), FileStoreError> {
        let mut last = None;
        for attempt in 0..STORE_ATTEMPTS {
            // One write at a time in the process: our own writers never meet, so the retry is for what still gets through.
            let written = {
                let _one = WRITE_ONE_AT_A_TIME.lock().unwrap_or_else(|p| p.into_inner());
                self.inner.store(region, bytes)
            };
            match written {
                Ok(()) => return Ok(()),
                Err(FileStoreError::Io(e)) if e.kind() == std::io::ErrorKind::NotFound => {
                    last = Some(FileStoreError::Io(e));
                    if attempt + 1 < STORE_ATTEMPTS {
                        std::thread::sleep(STORE_BACKOFF * (attempt + 1));
                    }
                }
                Err(e) => return Err(e),
            }
        }
        eprintln!("cache_rns: the routes could not be written after {STORE_ATTEMPTS} tries (another writer on the same folder)");
        Err(last.expect("at least one attempt was made"))
    }
}

/// Writes a running node's tables to its [`CacheRouteStore`]: only the regions that changed since the last write (the timebase
/// always), one write at a time. With saved rows to merge the routing table is written every time, so a held row that has expired
/// leaves the file even when the live table is quiet.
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
        if store.has_saved() {
            *mark = FlushMark::default();
        }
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
    /// Routes put back into the table (every saved row that was not expired).
    pub restored: u32,
    /// Of those, the rows whose connection is not attached at launch, by kind: they stay live only if it comes up within Prns's
    /// grace, and are kept in the file whatever happens.
    pub held_tcp: u32,
    pub held_wifi: u32,
    pub held_bluetooth: u32,
    /// Rows left out because they were past their lifetime (and are gone from the file at the next write).
    pub expired: u32,
    /// Rows Reticulum refused (a damaged file, a signature that does not check).
    pub refused: u32,
    /// Rows Reticulum dropped (a route for that destination already there).
    pub dropped: u32,
}

impl RestoreReport {
    pub fn held(&self) -> u32 {
        self.held_tcp + self.held_wifi + self.held_bluetooth
    }

    /// The log line: `routes: N restored, H held (tcp 2, bluetooth 1), E expired`.
    pub fn line(&self) -> String {
        let by: Vec<String> = [("tcp", self.held_tcp), ("wifi", self.held_wifi), ("bluetooth", self.held_bluetooth)]
            .iter()
            .filter(|(_, n)| *n > 0)
            .map(|(k, n)| format!("{k} {n}"))
            .collect();
        let by = if by.is_empty() { "none".to_string() } else { by.join(", ") };
        format!("routes: {} restored, {} held ({by}), {} expired", self.restored, self.held(), self.expired)
    }
}
