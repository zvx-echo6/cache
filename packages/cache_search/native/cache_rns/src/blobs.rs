//! Verified file fetch over Reticulum, into Cache's own file store ([`cache_store`]).
//!
//! The transfer carries exactly what iroh carried: the bao encoding of a range of the blob (an 8-byte size, then the data plus
//! the tree nodes that prove it, 16 KiB chunk groups), checked against the BLAKE3 hash and stored by
//! [`Store::import_ranges`]. So verification, the store, and resume after a break are the store's own: a fetch asks only for
//! the windows the store does not hold yet. The windows a device serves are whatever ranges the asker names.
//!
//! A window is 16 MiB (16,384 BLAKE3 chunks of 1 KiB) on a Fast link, 256 KiB on a Medium one and 256 KiB on a Bluetooth one; until
//! a rate is measured a window starts at 64 chunks and doubles ([`ramp_chunks`]), never the whole remainder. A Slow link carries no file
//! (design 2b, [`crate::speed`]). One window is one request and its answer on the link, so only one window is held in memory
//! at a time, and a dropped link loses at most the window in flight. Both ends check the link's class: the asking end does not
//! ask for what its class forbids, and the answering end refuses it with [`TOO_SLOW`] even when the asker does ask.

use std::time::Duration;

use anyhow::{anyhow, bail, Result};
use cache_store::{ChunkNum, ChunkRanges, Hash, Status, Store};
use cache_store::keys::PublicKey;

use crate::speed::{ble_gap_for, ble_window_chunks_for, ramp_chunks, takes_too_long, Speed, WindowWatch, BLE_WINDOW_CHUNKS};
use crate::RnsNode;

/// The request path for a window of a blob.
pub const BLOB_PATH: &str = "/cache/blob/window";
/// 16 MiB of 1 KiB chunks.
pub const WINDOW_CHUNKS: u64 = 16 * 1024;
pub const CHUNK: u64 = 1024;

/// The linked export policy for this hash and this connection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Access {
    Offered,
    Missing,
    TooSlow,
}

impl Access {
    pub(crate) fn refusal(self) -> Option<u8> {
        match self {
            Self::Offered => None,
            Self::Missing => Some(MISSING),
            Self::TooSlow => Some(TOO_SLOW),
        }
    }
}

pub(crate) const OK: u8 = 0;
pub(crate) const MISSING: u8 = 1;
const REFUSED: u8 = 2;
/// The file store is not ready to serve yet (being moved to a new format): the asker tries again later.
const NOT_READY: u8 = 3;
/// The answering end's class for this link does not allow what was asked (a window of that size, or of that file). An older
/// asker reads any byte it does not know as "refused", as it does [`NOT_READY`].
pub const TOO_SLOW: u8 = 4;
/// The file is bigger than the cap of the entry point the asker's route comes in through. An older asker reads any byte it does
/// not know as "refused", as it does [`NOT_READY`] and, before it, [`TOO_SLOW`].
pub const OVER_CAP: u8 = 5;

/// Fixed local failure origins for the internal Cache log. Never contains error text or identity.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum RequestPhase {
    #[default] Unknown = 0,
    LinkSetup = 1, Probe = 2, NativeRequest = 3, ResponseDeadline = 4, Decode = 5, NotLinked = 6,
}

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum WindowFailureKind {
    #[default] Unknown = 0,
    LocalClass = 1, LocalSize = 2, RateBudget = 3, ElapsedBudget = 4,
    ProviderRefusal = 5, Request = 6, Verification = 7, RateFloor = 8, MalformedReply = 9, StoreTask = 10,
    /// The other device answered that it cannot supply the file ([`NotFound`]).
    NotFound = 11,
}

/// Side metadata only: the original Result, error display and error chain are untouched.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct WindowFailure {
    pub kind: WindowFailureKind,
    pub phase: RequestPhase,
    pub ask_class: Option<Speed>,
    pub start_chunk: u64,
    pub end_chunk: u64,
    pub verified_bytes: u64,
    pub elapsed_ms: u64,
}

fn record_failure(slot: &mut Option<WindowFailure>, mut current: WindowFailure, kind: WindowFailureKind, since: std::time::Instant) {
    current.kind = kind;
    current.elapsed_ms = since.elapsed().as_millis().min(u64::MAX as u128) as u64;
    #[cfg(feature="diagnostics")]
    {
        let reason=match kind {
            WindowFailureKind::LocalClass|WindowFailureKind::LocalSize|WindowFailureKind::RateFloor|WindowFailureKind::ProviderRefusal=>70u64,
            WindowFailureKind::RateBudget=>72,WindowFailureKind::ElapsedBudget=>73,
            WindowFailureKind::Verification=>74,WindowFailureKind::StoreTask=>75,WindowFailureKind::MalformedReply=>90,WindowFailureKind::NotFound=>91,
            WindowFailureKind::Request=>match current.phase {RequestPhase::ResponseDeadline=>68,RequestPhase::NativeRequest=>69,RequestPhase::Decode=>90,RequestPhase::NotLinked=>63,_=>1},
            WindowFailureKind::Unknown=>1,
        };
        tracing::info!(target:"cache::diagnostics",operationCode=14u64,phaseCode=6u64,outcomeCode=if matches!(kind,WindowFailureKind::LocalClass|WindowFailureKind::LocalSize|WindowFailureKind::RateBudget|WindowFailureKind::ElapsedBudget|WindowFailureKind::ProviderRefusal|WindowFailureKind::RateFloor){6u64}else{2u64},reasonCode=reason,
            requestedStartChunk=current.start_chunk,requestedEndChunk=current.end_chunk,verifiedBytes=current.verified_bytes,elapsedNs=current.elapsed_ms.saturating_mul(1_000_000));
    }
    *slot = Some(current);
}

/// A fetch that did not go, or stopped, because the link is too slow for it (either end's judgment). Not a failure: the file
/// stays wanted and is fetched when a faster link is up.
#[derive(Debug)]
pub struct TooSlow(pub String);

impl std::fmt::Display for TooSlow {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for TooSlow {}

/// Whether `e` is a [`TooSlow`].
pub fn is_too_slow(e: &anyhow::Error) -> bool {
    e.chain().any(|c| c.downcast_ref::<TooSlow>().is_some())
}

/// A fetch that did not go because the file is bigger than the cap of the entry point the link goes through (the other end's
/// judgment). Not a failure: the file stays wanted and goes when the route is no longer through that entry (or the cap is raised).
#[derive(Debug)]
pub struct OverCap(pub String);

impl std::fmt::Display for OverCap {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for OverCap {}

/// The other device answered that it cannot supply this file: not in its store, or its file cannot be read (a reference-mode blob
/// whose source moved, changed or is out of reach). Typed so the sync engine never matches on text: this device must not ask that
/// device for this file again until the device's list of files changes.
#[derive(Debug)]
pub struct NotFound(pub String);

impl std::fmt::Display for NotFound {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for NotFound {}

/// Whether `e` is a [`NotFound`].
pub fn is_not_found(e: &anyhow::Error) -> bool {
    e.chain().any(|c| c.downcast_ref::<NotFound>().is_some())
}

/// Whether `e` is an [`OverCap`].
pub fn is_over_cap(e: &anyhow::Error) -> bool {
    e.chain().any(|c| c.downcast_ref::<OverCap>().is_some())
}

fn too_slow(why: &str) -> anyhow::Error {
    anyhow::Error::new(TooSlow(why.to_string()))
}

pub(crate) fn not_ready() -> Vec<u8> {
    vec![NOT_READY]
}

pub fn encode_want(hash: &Hash, start: u64, end: u64) -> Vec<u8> {
    let mut v = hash.as_bytes().to_vec();
    v.extend_from_slice(&start.to_be_bytes());
    v.extend_from_slice(&end.to_be_bytes());
    v
}

pub(crate) fn decode_want(b: &[u8]) -> Option<(Hash, u64, u64)> {
    if b.len() != 48 {
        return None;
    }
    let hash = Hash::from_bytes(b[..32].try_into().ok()?);
    let start = u64::from_be_bytes(b[32..40].try_into().ok()?);
    let end = u64::from_be_bytes(b[40..48].try_into().ok()?);
    Some((hash, start, end))
}

#[cfg(feature="diagnostics")]
fn diagnostic_speed(speed:Speed)->u64 {match speed {Speed::Slow=>1,Speed::Medium=>2,Speed::Fast=>3}}

/// The serving side: answers a window request from a linked device, for the class `speed` this end judges the link to be.
///
/// `cap` is the most a file may be for the route the asker comes in by (an entry point's cap; none: no cap): a bigger file is
/// answered [`OVER_CAP`].
#[cfg_attr(feature="diagnostics",tracing::instrument(target="cache::diagnostics",name="serve_window",skip_all,fields(operationCode=14u64,requestKindCode=7u64,transportKindCode=1u64,localSpeedClassCode=diagnostic_speed(speed))))]
pub(crate) async fn serve_window(store: &Store, body: &[u8], speed: Speed, cap: Option<u64>) -> Vec<u8> {
    let Some((hash, start, end)) = decode_want(body) else { return vec![REFUSED] };
    if end <= start || end - start > WINDOW_CHUNKS {
        return vec![REFUSED];
    }
    // A window bigger than the class carries, or any window on a Slow link, is not served.
    if speed.window_chunks().is_none_or(|w| end - start > w) {
        #[cfg(feature="diagnostics")]
        tracing::info!(target:"cache::diagnostics",operationCode=14u64,phaseCode=6u64,outcomeCode=6u64,reasonCode=70u64,requestedStartChunk=start,requestedEndChunk=end,localSpeedClassCode=diagnostic_speed(speed));
        return vec![TOO_SLOW];
    }
    let store = store.clone();
    #[cfg(feature="diagnostics")]
    let diagnostic=tracing::Span::current();
    let served = tokio::task::spawn_blocking(move || {
        #[cfg(feature="diagnostics")]
        let _diagnostic_enter=diagnostic.enter();
        match store.status(&hash) {
            Ok(Status::Complete { size }) => {
                if !speed.carries_file(size) {
                    #[cfg(feature="diagnostics")]
                    tracing::info!(target:"cache::diagnostics",operationCode=14u64,phaseCode=6u64,outcomeCode=6u64,reasonCode=70u64,localSpeedClassCode=diagnostic_speed(speed));
                    return Err(TOO_SLOW);
                }
                if cap.is_some_and(|c| size > c) {
                    #[cfg(feature="diagnostics")]
                    tracing::info!(target:"cache::diagnostics",operationCode=14u64,phaseCode=6u64,outcomeCode=6u64,reasonCode=71u64);
                    return Err(OVER_CAP);
                }
            }
            _ => return Err(MISSING),
        }
        let mut v = vec![OK];
        store.encode_ranges(&hash, &ChunkRanges::from(ChunkNum(start)..ChunkNum(end)), &mut v).map_err(|_| MISSING)?;
        Ok(v)
    })
    .await;
    match served {
        Ok(Ok(v)) => {
            #[cfg(feature="diagnostics")]
            tracing::info!(target:"cache::diagnostics",operationCode=14u64,phaseCode=6u64,outcomeCode=1u64,reasonCode=0u64,bytes=v.len() as u64,requestedStartChunk=start,requestedEndChunk=end);
            v
        },
        Ok(Err(b)) => {
            #[cfg(feature="diagnostics")]
            tracing::info!(target:"cache::diagnostics",operationCode=14u64,phaseCode=6u64,outcomeCode=2u64,reasonCode=if b==MISSING{91u64}else{93u64});
            vec![b]
        },
        _ => vec![MISSING],
    }
}

/// Progress of one fetch.
#[derive(Debug, Clone, Default)]
pub struct Fetched {
    /// The blob's size, once known.
    pub size: u64,
    /// Bytes now held (verified) in the store.
    pub have: u64,
    /// Windows fetched in this call.
    pub windows: u64,
    /// Windows skipped because the store already held them (resume).
    pub skipped: u64,
    /// Immutable attachment of the request whose window actually verified.
    pub via:Option<crate::Via>,
    pub reply_at:Option<tokio::time::Instant>,
    pub reply_wall_ms:Option<u64>,
    /// The exact authenticated link whose newly imported window verified (Rust only).
    pub reply_owner:Option<std::sync::Arc<()>>,
}

fn window(start: u64, len: u64) -> ChunkRanges {
    ChunkRanges::from(ChunkNum(start)..ChunkNum(start + len))
}

/// Fetches `hash` from a linked device into `store`, skipping what the store already holds.
/// `progress` is called after each window. A failure leaves every verified window in the store, so calling again resumes.
///
/// The window follows the link's class ([`crate::speed`]), read before each window: 16 MiB on Fast, 256 KiB on Medium. On Slow, or
/// when the file is more than the class carries, nothing is asked and the failure is a [`TooSlow`] ([`is_too_slow`]): the file
/// stays wanted. Each window's time feeds the link's measured rate.
pub async fn fetch(
    node: &RnsNode,
    peer: &PublicKey,
    store: &Store,
    hash: Hash,
    window_timeout: Duration,
    progress: impl FnMut(&Fetched),
) -> Result<Fetched> {
    fetch_diagnosed(node, peer, store, hash, window_timeout, progress, &mut None).await
}

/// The same fetch, with optional fixed failure metadata for Cache's existing log sink.
/// This is an internal Rust seam; it adds no application, status or wire method.
#[cfg_attr(feature="diagnostics",tracing::instrument(target="cache::diagnostics",name="fetch_windows",skip_all,fields(operationCode=14u64,requestKindCode=7u64,transportKindCode=1u64)))]
pub async fn fetch_diagnosed(
    node: &RnsNode,
    peer: &PublicKey,
    store: &Store,
    hash: Hash,
    window_timeout: Duration,
    mut progress: impl FnMut(&Fetched),
    failure: &mut Option<WindowFailure>,
) -> Result<Fetched> {
    *failure = None;
    let speeds = node.speeds();
    let mut held = held(store, hash).await?;
    let mut f = Fetched { size: held.0, ..Default::default() };
    if held.1 {
        f.have = f.size;
        return Ok(f);
    }
    // The next chunk wanted.
    let mut at = 0u64;
    let mut watch = WindowWatch::default();
    // Bluetooth: no rate floor and no window budget; the transfer waits only when no window has verified for the stall time, and
    // is paced to leave the link room for Cache's other traffic ([`crate::speed::BLE_FILE_DUTY`]).
    let mut stall_clock = std::time::Instant::now();
    let mut ble_rate: Option<f64> = None;
    let mut rate_bytes=0u64;let mut rate_elapsed=Duration::ZERO;
    // The answering end may hold an old round trip time for this link: one refusal is taken for that and the link is made again.
    let mut relinked = false;
    loop {
        if f.size > 0 && at * CHUNK >= f.size {
            break;
        }
        let since = std::time::Instant::now();
        let class = node.ask_speed(peer);
        let ble = speeds.is_bluetooth(peer);
        let mut current = WindowFailure { ask_class: Some(class), start_chunk: at, verified_bytes: f.have, ..Default::default() };
        let Some(len) = class.window_chunks() else {
            record_failure(failure, current, WindowFailureKind::LocalClass, since);
            return Err(too_slow("the connection is too slow to carry files"));
        };
        // Skip verified ranges independently of the recovery bootstrap. Missing ranges first
        // verify a small window, then stop at the original class-window/verified-range boundary.
        // Bluetooth: never more than BLE_WINDOW_CHUNKS, and sized so one window is about 8 s of airtime at the rate of the last window.
        let len = if ble { len.min(BLE_WINDOW_CHUNKS).min(ble_window_chunks_for(ble_rate, speeds.bt_audio())) } else { len };
        let (mut len, already_held) = planned_window(&held.2, at, len, f.windows == 0);
        // Until a rate is measured the window doubles from 64 chunks; it never jumps to the whole remainder.
        let mut ramped = false;
        if !already_held && speeds.rate(peer).is_none() {
            let ramp = ramp_chunks(f.windows);
            if ramp < len {
                len = ramp;
                ramped = true;
            }
        }
        current.end_chunk = at + len;
        if f.size > 0 && !class.carries_file(f.size) {
            record_failure(failure, current, WindowFailureKind::LocalSize, since);
            return Err(too_slow("this file is too big for the connection"));
        }
        // Resume: skip a window the store already holds whole (only once the size is known).
        if f.size > 0 && already_held {
            f.skipped += 1;
            // A resumed fetch says at once how much it already holds.
            at += len;
            f.have = (at * CHUNK).min(f.size);
            #[cfg(feature="diagnostics")]
            tracing::info!(target:"cache::diagnostics",operationCode=14u64,phaseCode=5u64,outcomeCode=5u64,reasonCode=0u64,skippedWindowCount=f.skipped,verifiedBytes=f.have);
            progress(&f);
            continue;
        }
        // Design 2b, "when a link's speed changes mid-transfer": a window that would take over the budget (a minute) at the rate
        // measured so far is not started, and one that is not done by then is given up. Either way the file waits for a faster
        // link, and the windows already verified stay in the store.
        let budget = speeds.window_budget();
        if !ble && speeds.rate(peer).is_some_and(|r| takes_too_long(len.min(f.size.div_ceil(CHUNK).saturating_sub(at).max(1)) * CHUNK, r, budget)) {
            record_failure(failure, current, WindowFailureKind::RateBudget, since);
            return Err(too_slow("finishing the next window would take over a minute at this speed"));
        }
        #[cfg(feature="diagnostics")]
        tracing::info!(target:"cache::diagnostics",operationCode=14u64,phaseCode=2u64,outcomeCode=0u64,reasonCode=0u64,requestedStartChunk=at,requestedEndChunk=at+len,localSpeedClassCode=diagnostic_speed(class));
        let asked = std::time::Instant::now();
        let ble_stall = speeds.ble_stall();
        let request_timeout = if ble { window_timeout.min(ble_stall.saturating_sub(stall_clock.elapsed()).max(Duration::from_secs(1))) } else { window_timeout.min(budget) };
        let response = match node.request_diagnosed(peer, BLOB_PATH, &encode_want(&hash, at, at + len), request_timeout, &mut current.phase).await {
            Ok(r) => r,
            Err(e) if ble => {
                if stall_clock.elapsed() >= ble_stall {
                    // Nothing verified for the stall time: the file waits (for Wi-Fi or a hotspot) and what verified stays stored.
                    record_failure(failure, current, WindowFailureKind::ElapsedBudget, since);
                    return Err(too_slow("no window has verified over Bluetooth for two minutes"));
                }
                record_failure(failure, current, WindowFailureKind::Request, since);
                return Err(e);
            }
            Err(_) if asked.elapsed() >= budget => {
                // Not done in the budget: at best the window's size over the budget, which the rate now says (and a probe cannot).
                record_failure(failure, current, WindowFailureKind::ElapsedBudget, since);
                speeds.note_transfer(peer, len * CHUNK, budget);
                return Err(too_slow("the window was not done within a minute, the connection is too slow"));
            }
            Err(e) => {
                record_failure(failure, current, WindowFailureKind::Request, since);
                return Err(e);
            },
        };
        let took = asked.elapsed();
        if ble && response.body.len() > 1 {
            ble_rate = Some(response.body.len() as f64 / took.as_secs_f64().max(0.001));
        }
        let reply_at=tokio::time::Instant::now();
        let reply_wall_ms=std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_millis() as u64;
        let used_link = response.link;
        let used_via=response.via;
        let used_owner=response.owner;
        let reply = response.body;
        #[cfg(feature="diagnostics")]
        if reply.first()!=Some(&OK) {
            let reason=match reply.first() {Some(&MISSING)=>91u64,Some(&NOT_READY)=>92,Some(&TOO_SLOW)=>70,Some(&OVER_CAP)=>71,_=>93};
            tracing::info!(target:"cache::diagnostics",operationCode=14u64,phaseCode=5u64,outcomeCode=6u64,reasonCode=reason,requestedStartChunk=at,requestedEndChunk=at+len);
        }
        match reply.first() {
            Some(&OK) => {}
            Some(&MISSING) => {
                record_failure(failure, current, WindowFailureKind::NotFound, since);
                return Err(anyhow::Error::new(NotFound("the other device does not have this file".into())));
            }
            Some(&NOT_READY) => bail!("the other device is not ready to send files yet (its file store is being updated)"),
            Some(&TOO_SLOW) if !relinked && class != Speed::Slow => {
                // This end judged the link good enough for what it asked and the other end did not: the other end's judgment may
                // be the round trip time the link came up with (it measures nothing newer). A new link tells it the current one.
                relinked = true;
                node.relink_own_if_current(peer, used_link);
                continue;
            }
            Some(&TOO_SLOW) => {
                // The other end's judgment is Slow (or this file or window is more than its class carries): the slower wins.
                record_failure(failure, current, WindowFailureKind::ProviderRefusal, since);
                speeds.note_refused(peer);
                return Err(too_slow("the other device says the connection is too slow for this file"));
            }
            Some(&OVER_CAP) => return Err(anyhow::Error::new(OverCap("this file is bigger than the other device takes through this connection".into()))),
            _ => bail!("the other device refused the request"),
        }
        // Preserve the existing minimum rate sample even though recovery/Medium windows
        // are smaller; measuring only individual windows would disable Medium rate learning.
        // A window made small by the ramp is round trip, not rate: it would make a fast link with a long round trip read slow.
        if !ramped {rate_bytes=rate_bytes.saturating_add(reply.len() as u64);rate_elapsed+=asked.elapsed();}
        if rate_bytes>=crate::speed::MIN_RATE_BYTES {speeds.note_transfer(peer,rate_bytes,rate_elapsed);rate_bytes=0;rate_elapsed=Duration::ZERO;}
        // Two windows in a row under the floor of the class they were asked in: cancel to waiting (after this one is stored).
        // A window made small by the ramp is dominated by the round trip, not the rate: it is not judged against the class floor.
        if ramped {
            watch.reset();
        }
        let slow_for_class = !ble && !ramped && watch.done(class, reply.len() as u64, asked.elapsed());

        let bao = &reply[1..];
        if bao.len() < 8 {
            record_failure(failure, current, WindowFailureKind::MalformedReply, since);
            bail!("the answer is too short");
        }
        let size = u64::from_le_bytes(bao[..8].try_into().expect("8 bytes"));
        // A size that differs from the stored partial's is for the store to judge: it replaces a size nobody has proven yet (the
        // last chunk group has not verified) and refuses one it has.
        let changed = f.size != 0 && size != f.size;
        if f.size == 0 || changed {
            f.size = size;
        }
        let (st, bytes) = (store.clone(), reply);
        tokio::task::spawn_blocking(move || st.import_ranges(&hash, &window(at, len), &bytes[1..]))
            .await
            .map_err(|e| { record_failure(failure, current, WindowFailureKind::StoreTask, since); anyhow!("{e}") })?
            .map_err(|e| { record_failure(failure, current, WindowFailureKind::Verification, since); anyhow!("the data did not verify against the hash: {e}") })?;
        if size == 0 {
            // An empty file: its size is learned as 0, which also means "not known yet" above, so without this the loop would
            // keep asking for windows past the end of nothing. The first reply is the whole file.
            f.via=used_via;f.reply_at=Some(reply_at);f.reply_wall_ms=Some(reply_wall_ms);f.reply_owner=Some(used_owner);
            f.windows += 1;
            break;
        }
        if changed {
            held = self::held(store, hash).await?;
            if held.1 {
                break;
            }
        }
        f.via=used_via;f.reply_at=Some(reply_at);f.reply_wall_ms=Some(reply_wall_ms);f.reply_owner=Some(used_owner);
        f.windows += 1;
        at += len;
        f.have = (at * CHUNK).min(f.size);
        #[cfg(feature="diagnostics")]
        tracing::info!(target:"cache::diagnostics",operationCode=15u64,phaseCode=6u64,outcomeCode=1u64,reasonCode=0u64,verifiedBytes=f.have,windowCount=f.windows,requestedStartChunk=current.start_chunk,requestedEndChunk=current.end_chunk);
        progress(&f);
        stall_clock = std::time::Instant::now();
        if ble && at * CHUNK < f.size {
            tokio::time::sleep(ble_gap_for(Some(took), speeds.bt_audio())).await;
            stall_clock = std::time::Instant::now();
        }
        if slow_for_class && f.have < f.size {
            current.verified_bytes = f.have;
            record_failure(failure, current, WindowFailureKind::RateFloor, since);
            return Err(too_slow("the connection stayed under this class's speed for two windows"));
        }
    }
    let done = self::held(store, hash).await?;
    if !done.1 {
        bail!("the file is not complete after the last window");
    }
    f.have = f.size;
    #[cfg(feature="diagnostics")]
    tracing::info!(target:"cache::diagnostics",operationCode=14u64,phaseCode=6u64,outcomeCode=1u64,reasonCode=0u64,verifiedBytes=f.have,windowCount=f.windows,skippedWindowCount=f.skipped);
    Ok(f)
}

/// Plan within the original class grid and the next verified-range boundary. A
/// resumed prefix is skipped at its actual extent, not in bootstrap-sized steps.
pub fn planned_window(have: &ChunkRanges, at: u64, class_len: u64, bootstrap: bool) -> (u64, bool) {
    let boundaries = have.boundaries();
    let next = boundaries.partition_point(|chunk| chunk.0 <= at);
    let already_held = next % 2 == 1;
    let mut len = class_len - at % class_len;
    if let Some(boundary) = boundaries.get(next) {
        len = len.min(boundary.0 - at);
    }
    if bootstrap && !already_held {
        len = len.min(16);
    }
    (len, already_held)
}

/// What the store holds of `hash`: its size (0 if unknown), whether it is complete, and the chunks held.
async fn held(store: &Store, hash: Hash) -> Result<(u64, bool, ChunkRanges)> {
    let st = store.clone();
    let status = tokio::task::spawn_blocking(move || st.status(&hash))
        .await
        .map_err(|e| anyhow!("{e}"))?
        .map_err(|e| anyhow!("cannot read the store: {e}"))?;
    Ok(match status {
        Status::Complete { size } => (size, true, ChunkRanges::all()),
        Status::Partial { size, have } => (size, false, have),
        Status::Absent => (0, false, ChunkRanges::empty()),
    })
}

#[cfg(test)]
mod resume_planning_tests {
    use super::*;

    #[test]
    fn bootstrap_and_sparse_ranges_preserve_original_boundaries() {
        let have = ChunkRanges::from(ChunkNum(WINDOW_CHUNKS)..ChunkNum(2 * WINDOW_CHUNKS));
        assert_eq!(planned_window(&have, 0, WINDOW_CHUNKS, true), (16, false));
        assert_eq!(planned_window(&have, 16, WINDOW_CHUNKS, false), (WINDOW_CHUNKS - 16, false));
        assert_eq!(planned_window(&have, WINDOW_CHUNKS, WINDOW_CHUNKS, false), (WINDOW_CHUNKS, true));
        assert_eq!(planned_window(&have, 2 * WINDOW_CHUNKS, WINDOW_CHUNKS, false), (WINDOW_CHUNKS, false));
    }

    #[test]
    fn held_prefix_and_partial_windows_do_not_consume_bootstrap() {
        let have = ChunkRanges::from(ChunkNum(0)..ChunkNum(WINDOW_CHUNKS));
        assert_eq!(planned_window(&have, 0, WINDOW_CHUNKS, true), (WINDOW_CHUNKS, true));
        assert_eq!(planned_window(&have, WINDOW_CHUNKS, WINDOW_CHUNKS, true), (16, false));
        let partial = ChunkRanges::from(ChunkNum(16)..ChunkNum(48));
        assert_eq!(planned_window(&partial, 0, WINDOW_CHUNKS, false), (16, false));
        assert_eq!(planned_window(&partial, 16, WINDOW_CHUNKS, true), (32, true));
        assert_eq!(planned_window(&partial, 48, WINDOW_CHUNKS, true), (16, false));
        assert_eq!(planned_window(&ChunkRanges::all(), 0, WINDOW_CHUNKS, true), (WINDOW_CHUNKS, true));
    }
}
