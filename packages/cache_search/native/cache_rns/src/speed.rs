//! Speed classes (design 2b, "One address: how the link's speed decides what is sent").
//!
//! Each end puts a linked device's link in a class: Fast (LAN, Wi-Fi, hotspot, internet to a hub), Medium (Bluetooth) or Slow
//! (LoRa, packet radio, or any relay through one). The asking end asks only for what its class allows; the answering end checks
//! its own judgment and refuses what its class does not allow. The slower of the two wins.
//!
//! What a class is made from (Prns hands the app the link's round trip time on both ends, the route's first-hop interface and
//! its nominal bitrate, and Cache measures transfers itself; see 2b):
//! - Before any measurement, at link setup, the round trip time and the first-hop bitrate set the class; the slower guess wins.
//! - Then a 10 second moving rate measured from transfers (a window of a file) joins them.
//! - On an idle link the next small request's time is the measurement: [`Speeds::probe_due`] says when, [`Speeds::note_probe`]
//!   takes it.
//!
//! Policy only: nothing here is on the wire except the refusal byte of [`crate::blobs`] and the refusal text below.

use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use cache_store::keys::PublicKey;

/// Fast: a round trip time under this (and a measured rate over [`FAST_RATE`]).
pub const FAST_RTT_MS: u64 = 300;
/// Medium: a round trip time under this (and a measured rate of at least [`MEDIUM_RATE`]); at or over it, Slow.
pub const MEDIUM_RTT_MS: u64 = 1500;
/// Fast: a measured rate over 1 MB/s (bytes a second).
pub const FAST_RATE: f64 = 1_000_000.0;
/// Medium: a measured rate of at least 20 KB/s; under it, Slow.
pub const MEDIUM_RATE: f64 = 20_000.0;
/// How long after this device closes a link itself the next one to come up is taken as made by that.
const OWN_RELINK_FOR: Duration = Duration::from_secs(60);
/// A first-hop interface under 100 kbit/s is Slow.
pub const SLOW_FIRST_HOP_BPS: u64 = 100_000;
/// The moving rate looks back this far.
pub const RATE_WINDOW: Duration = Duration::from_secs(10);
/// A transfer under this says nothing of a rate (a small request is quick or slow by its round trip, not by the link's rate).
pub const MIN_RATE_BYTES: u64 = 512 * 1024;
/// How long a link may go without a measurement before the next request is preceded by a small one.
pub const PROBE_EVERY: Duration = Duration::from_secs(10);
/// The largest file a Medium link carries.
pub const MEDIUM_MAX_FILE: u64 = 10 * 1024 * 1024;
/// The window of a file on a Fast link: 16 MiB of 1 KiB chunks.
pub const FAST_WINDOW_CHUNKS: u64 = 16 * 1024;
/// A 256 KiB window stays below 20s at the Medium 20KB/s floor.
pub const MEDIUM_WINDOW_CHUNKS: u64 = 256;
/// The most a file asks for in one window on a Bluetooth link: 64 KiB (64 chunks of 1 KiB). Inside a window the link is busy
/// back to back (pacing is only between windows), so the window is also sized from the measured rate ([`ble_window_chunks`]).
pub const BLE_WINDOW_CHUNKS: u64 = 64;
/// The least a Bluetooth window asks for (also the size before any rate is measured): 16 chunks.
pub const BLE_MIN_WINDOW_CHUNKS: u64 = 16;
/// One Bluetooth window should be about this much airtime at the measured rate, so other Bluetooth use (headphones) is not
/// starved for longer than this inside a window.
pub const BLE_WINDOW_AIRTIME: Duration = Duration::from_secs(8);
/// The first window of any link whose rate is not known yet, and the start of the doubling ramp: 64 chunks of 1 KiB.
pub const RAMP_START_CHUNKS: u64 = 64;
/// A file transfer over Bluetooth goes to waiting only when no window has verified for this long. There is no rate floor and no
/// window budget on Bluetooth: a slow link that keeps moving carries on.
pub const BLE_STALL: Duration = Duration::from_secs(120);
/// The share of a Bluetooth link's time that file windows may use: after each window the file waits for as long as the window
/// took times (1 - duty) / duty, so 0.8 is a wait a quarter as long as the window took. Cache's other traffic (and other Bluetooth
/// use, such as headphones) gets the rest.
pub const BLE_FILE_DUTY: f64 = 0.8;
/// The least wait between two file windows on a Bluetooth link, whether or not a rate is known.
pub const BLE_MIN_GAP: Duration = Duration::from_millis(50);
/// The share of a Bluetooth link's time file windows may use while this phone has Bluetooth audio (headphones) connected: wait
/// as long as the window took. With it the window is the least ([`BLE_MIN_WINDOW_CHUNKS`]), whatever the rate.
pub const BLE_AUDIO_DUTY: f64 = 0.5;
/// The rate (bytes a second) the serving end of a Bluetooth link assumes while it has measured none for that link: the Medium
/// floor. It sees no rate of its own on a link it only serves, so a window is charged as if it took this long.
pub const BLE_SERVE_ASSUMED_RATE: f64 = MEDIUM_RATE;

/// Whether this phone has Bluetooth audio connected, as the platform layer last said ([`set_device_bluetooth_audio`]). It is a
/// fact about the device, not about one link, so it is one flag for the process; [`Speeds::bt_audio`] reads it.
static DEVICE_BT_AUDIO: AtomicBool = AtomicBool::new(false);

/// The platform layer (Android's BleLink over JNI) says whether Bluetooth audio is connected on this phone.
pub fn set_device_bluetooth_audio(connected: bool) {
    DEVICE_BT_AUDIO.store(connected, Ordering::Relaxed);
}

/// How many windows in a row under the class floor cancel a transfer to waiting.
pub const SLOW_WINDOWS: u32 = 2;
/// A window that would take longer than this to finish is not carried on with.
pub const WINDOW_BUDGET: Duration = Duration::from_secs(60);

/// Watches the windows of one file transfer: what each took against the floor of the class it was asked in.
#[derive(Debug, Default)]
pub struct WindowWatch {
    slow: u32,
}

impl WindowWatch {
    /// A window made small by the ramp says nothing of the class: the count of slow windows starts again.
    pub fn reset(&mut self) {
        self.slow = 0;
    }

    /// A window of `bytes` that took `took` was fetched in class `class`. True when the transfer should be cancelled to waiting.
    pub fn done(&mut self, class: Speed, bytes: u64, took: Duration) -> bool {
        let Some(floor) = class.floor() else { return false };
        let rate = bytes as f64 / took.as_secs_f64().max(0.001);
        if rate < floor {
            self.slow += 1;
        } else {
            self.slow = 0;
        }
        self.slow >= SLOW_WINDOWS
    }
}

/// Finishing `bytes` at `rate` (bytes a second) would take longer than `budget`.
pub fn takes_too_long(bytes: u64, rate: f64, budget: Duration) -> bool {
    rate > 0.0 && bytes as f64 / rate > budget.as_secs_f64()
}

/// What an answering end says (as the text of a failed request) when its class for the asking device does not allow what was
/// asked: the asker reads it as a refusal, not as a broken answer ([`is_refusal`]).
pub const TOO_SLOW_TEXT: &str = "the connection is too slow for this";

/// Whether `reply` is the answer of a request refused for speed.
pub fn is_refusal(reply: &[u8]) -> bool {
    reply == format!("error: {TOO_SLOW_TEXT}").as_bytes()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Speed {
    Slow,
    Medium,
    Fast,
}

impl Speed {
    pub fn as_str(self) -> &'static str {
        match self {
            Speed::Slow => "slow",
            Speed::Medium => "medium",
            Speed::Fast => "fast",
        }
    }

    /// The window a file travels in: none on Slow (no file goes).
    pub fn window_chunks(self) -> Option<u64> {
        match self {
            Speed::Fast => Some(FAST_WINDOW_CHUNKS),
            Speed::Medium => Some(MEDIUM_WINDOW_CHUNKS),
            Speed::Slow => None,
        }
    }

    /// The rate under which a link no longer belongs to this class, in bytes a second: 1 MB/s on Fast, 20 KB/s on Medium (design 2b).
    /// A Slow link carries no file, so it has none.
    pub fn floor(self) -> Option<f64> {
        match self {
            Speed::Fast => Some(FAST_RATE),
            Speed::Medium => Some(MEDIUM_RATE),
            Speed::Slow => None,
        }
    }

    /// The largest file this class carries: any on Fast, 10 MiB on Medium, none on Slow (a file of 8 KB or less goes there
    /// inline with its entry in a page of differences, not as a window; cache_sync does that).
    pub fn max_file(self) -> Option<u64> {
        match self {
            Speed::Fast => None,
            Speed::Medium => Some(MEDIUM_MAX_FILE),
            Speed::Slow => Some(0),
        }
    }

    /// A file of `size` bytes may go over a link of this class (never over a Slow one, whatever its size).
    pub fn carries_file(self, size: u64) -> bool {
        self != Speed::Slow && self.max_file().is_none_or(|m| size <= m)
    }
}

/// The class a link's numbers give. `rate` is a measured rate in bytes a second, `first_hop_bps` the first-hop interface's
/// nominal bitrate. A number that is not known says nothing; with none known the class is Fast (the class of a path nothing
/// is known against: a link not yet measured).
pub fn classify(rtt_ms: Option<u64>, rate: Option<f64>, first_hop_bps: Option<u64>) -> Speed {
    classify_link(rtt_ms, rate, first_hop_bps, false)
}

/// [`classify`] for a link whose first hop is `bluetooth` (a Bluetooth peer interface, as Prns names the interface kind) or not.
/// A Bluetooth link is never Fast, and its measured rate never makes it Slow: Bluetooth is slow but steady, so what it carries
/// is paced and watched for a stall instead ([`BLE_STALL`]), not cancelled for a rate. Its round trip time and nominal bitrate
/// still count.
pub fn classify_link(rtt_ms: Option<u64>, rate: Option<f64>, first_hop_bps: Option<u64>, bluetooth: bool) -> Speed {
    let rate = if bluetooth { None } else { rate };
    let mut c = if bluetooth { Speed::Medium } else { Speed::Fast };

    if let Some(r) = rtt_ms {
        c = c.min(if r < FAST_RTT_MS {
            Speed::Fast
        } else if r < MEDIUM_RTT_MS {
            Speed::Medium
        } else {
            Speed::Slow
        });
    }
    if let Some(r) = rate {
        c = c.min(if r > FAST_RATE {
            Speed::Fast
        } else if r >= MEDIUM_RATE {
            Speed::Medium
        } else {
            Speed::Slow
        });
    }
    if first_hop_bps.is_some_and(|b| b < SLOW_FIRST_HOP_BPS) {
        c = Speed::Slow;
    }
    c
}

#[derive(Default)]
struct PeerSpeed {
    /// The round trip time of the link this device opened, or of the latest small request: the later one counts.
    rtt: Option<u64>,
    /// When `rtt` was measured.
    rtt_at: Option<Instant>,
    /// The round trip time of the newest link the other device opened to this one.
    accepted: Option<u64>,
    /// When `accepted` was measured (the link came up, or its hello checked out).
    accepted_at: Option<Instant>,
    /// The nominal bitrate of the interface the route leaves by.
    hop: Option<u64>,
    /// The route's first hop is a Bluetooth peer interface.
    bluetooth: bool,
    /// Transfers (when they ended, bytes, how long they took), newest last.
    transfers: VecDeque<(Instant, u64, Duration)>,
    /// The other device refused something as too slow: Slow until this device measures again.
    refused: bool,
    /// When this link was last measured (opened, probed or carried a transfer).
    measured: Option<Instant>,
    /// A link this device opened has come up since [`Speeds::take_fresh`] last said so.
    fresh: bool,
    /// This device closed the link itself to make a new one (so the answering end learns the current round trip time): the
    /// next link to come up is not news.
    own_relink: Option<Instant>,
    /// The serving end: when the Bluetooth airtime of the windows already answered to this device (and the wait that goes with it)
    /// is used up; a window asked for sooner is answered after that.
    serve_free_at: Option<Instant>,
}

impl PeerSpeed {
    /// The moving rate over the last [`RATE_WINDOW`], in bytes a second.
    fn rate(&self) -> Option<f64> {
        let now = Instant::now();
        let (mut bytes, mut secs) = (0u64, 0f64);
        for (end, b, d) in &self.transfers {
            if now.duration_since(*end) <= RATE_WINDOW {
                bytes += b;
                secs += d.as_secs_f64();
            }
        }
        (bytes > 0 && secs > 0.0).then(|| bytes as f64 / secs)
    }
}

/// What a device knows of each linked device's link speed.
pub struct Speeds {
    peers: Mutex<HashMap<[u8; 32], PeerSpeed>>,
    probe_every: Mutex<Duration>,
    window_budget: Mutex<Duration>,
    ble_stall: Mutex<Duration>,
    /// Bluetooth audio connected, for this node (tests set it; production sets the process-wide flag, [`set_device_bluetooth_audio`]).
    audio: AtomicBool,
    /// The rate the serving end assumes for a link it has measured none for ([`BLE_SERVE_ASSUMED_RATE`] unless a test changed it).
    serve_assumed_rate: Mutex<f64>,
}

impl Speeds {
    pub fn new() -> Arc<Speeds> {
        Arc::new(Speeds { peers: Mutex::new(HashMap::new()), probe_every: Mutex::new(PROBE_EVERY), window_budget: Mutex::new(WINDOW_BUDGET), ble_stall: Mutex::new(BLE_STALL), audio: AtomicBool::new(false), serve_assumed_rate: Mutex::new(BLE_SERVE_ASSUMED_RATE) })
    }

    fn with<R>(&self, peer: &PublicKey, f: impl FnOnce(&mut PeerSpeed) -> R) -> R {
        let mut m = self.peers.lock().unwrap();
        f(m.entry(*peer.as_bytes()).or_default())
    }

    /// A link this device opened is up, with this round trip time. Anything held against the link from before is dropped.
    pub fn set_opened_rtt(&self, peer: &PublicKey, ms: u64) {
        self.with(peer, |p| {
            // A link made again by this device itself is no sign the path changed.
            if !p.own_relink.take().is_some_and(|t| t.elapsed() < OWN_RELINK_FOR) {
                p.fresh = true;
            }
            p.rtt = Some(ms);
            p.rtt_at = Some(Instant::now());
            p.refused = false;
            p.measured = Some(Instant::now());
        });
    }

    /// A link the other device opened is up on this end, with the round trip time Reticulum measured when it came up.
    pub fn set_accepted_rtt(&self, peer: &PublicKey, ms: u64) {
        self.set_accepted_rtt_at(peer, ms, Instant::now());
    }

    /// The same, for a round trip time measured at `at` (when that link came up): a hello repeated on the same link must not make
    /// an old measurement look new.
    pub fn set_accepted_rtt_at(&self, peer: &PublicKey, ms: u64, at: Instant) {
        self.with(peer, |p| {
            if p.accepted_at.is_some_and(|t| t > at) {
                return;
            }
            p.accepted = Some(ms);
            p.accepted_at = Some(at);
        });
    }

    /// The nominal bitrate of the interface the route to `peer` leaves by (its first hop).
    pub fn set_first_hop(&self, peer: &PublicKey, bps: Option<u64>) {
        self.with(peer, |p| p.hop = bps);
    }

    /// Whether the interface the route to `peer` leaves by is a Bluetooth peer. Bluetooth is never Fast ([`classify_link`]).
    pub fn set_first_hop_bluetooth(&self, peer: &PublicKey, bluetooth: bool) {
        self.with(peer, |p| p.bluetooth = bluetooth);
    }

    /// Whether the route to `peer` leaves by a Bluetooth peer interface.
    pub fn is_bluetooth(&self, peer: &PublicKey) -> bool {
        self.with(peer, |p| p.bluetooth)
    }

    /// The time a small request took on an idle link: the newer measurement of its round trip time.
    pub fn note_probe(&self, peer: &PublicKey, ms: u64) {
        self.with(peer, |p| {
            p.rtt = Some(ms);
            p.rtt_at = Some(Instant::now());
            p.refused = false;
            p.measured = Some(Instant::now());
        });
    }

    /// A transfer of `bytes` took `elapsed` (a window of a file). Under [`MIN_RATE_BYTES`] it says nothing of a rate.
    pub fn note_transfer(&self, peer: &PublicKey, bytes: u64, elapsed: Duration) {
        self.with(peer, |p| {
            let now = Instant::now();
            p.measured = Some(now);
            if bytes < MIN_RATE_BYTES {
                return;
            }
            p.transfers.retain(|(end, _, _)| now.duration_since(*end) <= RATE_WINDOW);
            p.transfers.push_back((now, bytes, elapsed.max(Duration::from_millis(1))));
        });
    }

    /// The other device answered a request as too slow: its judgment of the link is Slow, and the slower wins until this
    /// device has measured the link again (a new link or a probe).
    pub fn note_refused(&self, peer: &PublicKey) {
        self.with(peer, |p| p.refused = true);
    }

    /// The class for what this device asks of `peer`: from the link it opened (or, with none, the one `peer` opened), the first
    /// hop, and the measured rate; Slow while `peer` has refused as too slow.
    pub fn ask_speed(&self, peer: &PublicKey) -> Speed {
        self.with(peer, |p| {
            let s = classify_link(p.rtt.or(p.accepted), p.rate(), p.hop, p.bluetooth);
            if p.refused {
                Speed::Slow
            } else {
                s
            }
        })
    }

    /// The class for what this device answers `peer`: from the round trip time of the link `peer` opened (measured when it came up:
    /// Prns gives the answering end no newer one) or, when this device has measured its own link to `peer` since (it asks `peer`
    /// too, and probes that link), that newer measurement: the path is the same both ways. Plus the first hop. This end sees no
    /// rate of its own, so a rate is not part of it.
    pub fn serve_speed(&self, peer: &PublicKey) -> Speed {
        self.with(peer, |p| {
            let rtt = match (p.accepted, p.accepted_at, p.rtt, p.rtt_at) {
                (Some(a), Some(at), Some(r), Some(rt)) => Some(if rt > at { r } else { a }),
                (a, _, r, _) => a.or(r),
            };
            classify_link(rtt, None, p.hop, p.bluetooth)
        })
    }

    /// This device is about to close its link to `peer` itself and make a new one: that link does not count as a fresh one.
    pub fn note_own_relink(&self, peer: &PublicKey) {
        self.with(peer, |p| p.own_relink = Some(Instant::now()));
    }

    /// Whether a link to `peer` has come up (this device opened it) since the last call: a new link's round trip time is the
    /// first thing a held back item can resume on.
    pub fn take_fresh(&self, peer: &PublicKey) -> bool {
        self.with(peer, |p| std::mem::take(&mut p.fresh))
    }

    /// The moving rate of the transfers measured with `peer` over the last [`RATE_WINDOW`], in bytes a second.
    pub fn rate(&self, peer: &PublicKey) -> Option<f64> {
        self.with(peer, |p| p.rate())
    }

    /// The most a window may be given to finish ([`WINDOW_BUDGET`] unless a test changed it).
    pub fn window_budget(&self) -> Duration {
        *self.window_budget.lock().unwrap()
    }

    /// Tests make the budget short.
    pub fn set_window_budget(&self, d: Duration) {
        *self.window_budget.lock().unwrap() = d;
    }

    /// How long a Bluetooth file transfer may go with no window verified before it waits ([`BLE_STALL`] unless a test changed it).
    pub fn ble_stall(&self) -> Duration {
        *self.ble_stall.lock().unwrap()
    }

    /// Tests make the stall short.
    pub fn set_ble_stall(&self, d: Duration) {
        *self.ble_stall.lock().unwrap() = d;
    }

    /// Whether Bluetooth audio is connected on this phone: file windows then use [`BLE_AUDIO_DUTY`] and the least window, both
    /// fetching and serving.
    pub fn bt_audio(&self) -> bool {
        self.audio.load(Ordering::Relaxed) || DEVICE_BT_AUDIO.load(Ordering::Relaxed)
    }

    /// Tests set Bluetooth audio for one node (production uses [`set_device_bluetooth_audio`]).
    pub fn set_bt_audio(&self, on: bool) {
        self.audio.store(on, Ordering::Relaxed);
    }

    /// Tests change the rate the serving end assumes for an unmeasured link.
    pub fn set_ble_serve_assumed_rate(&self, bytes_per_sec: f64) {
        *self.serve_assumed_rate.lock().unwrap() = bytes_per_sec;
    }

    /// The largest window, in chunks, this end serves over Bluetooth to `peer` as one window of about [`BLE_WINDOW_AIRTIME`] at
    /// the link's measured rate (the least with audio connected, or with no rate yet). A bigger ask is still answered whole, since
    /// the wire has no shorter reply; [`Speeds::ble_serve_pace`] charges it its airtime instead.
    pub fn ble_serve_cap_chunks(&self, peer: &PublicKey) -> u64 {
        ble_window_chunks_for(self.rate(peer), self.bt_audio())
    }

    /// The serving end of a Bluetooth link is about to answer a window of `bytes` to `peer`: how long to wait first, so the
    /// windows answered leave the link its share ([`ble_duty`]) for other Bluetooth use. The window is charged its airtime at the
    /// link's measured rate (or [`BLE_SERVE_ASSUMED_RATE`]), and the airtime divided by the duty is booked as used. An asker that
    /// already paces itself the same way finds the booking over and waits nothing here.
    pub fn ble_serve_pace(&self, peer: &PublicKey, bytes: u64) -> Duration {
        let audio = self.bt_audio();
        let assumed = *self.serve_assumed_rate.lock().unwrap();
        self.with(peer, |p| {
            let now = Instant::now();
            let rate = p.rate().filter(|r| r.is_finite() && *r > 0.0).unwrap_or(assumed);
            let start = p.serve_free_at.filter(|t| *t > now).unwrap_or(now);
            let airtime = Duration::from_secs_f64(bytes as f64 / rate.max(1.0));
            let booked = airtime.mul_f64(1.0 / ble_duty(audio)).max(airtime + BLE_MIN_GAP);
            p.serve_free_at = Some(start + booked);
            start - now
        })
    }

    /// The link to `peer` has gone without a measurement for [`Speeds::set_probe_every`]: a small request should come first.
    pub fn probe_due(&self, peer: &PublicKey) -> bool {
        let every = *self.probe_every.lock().unwrap();
        self.with(peer, |p| p.measured.is_some_and(|t| t.elapsed() >= every))
    }

    /// How long a link may go without a measurement (tests make it short).
    pub fn set_probe_every(&self, d: Duration) {
        *self.probe_every.lock().unwrap() = d;
    }
}

/// How long a file transfer over Bluetooth waits after a window that took `took`, so the file uses at most [`BLE_FILE_DUTY`] of the
/// link: `took` x (1 - duty) / duty, and never less than [`BLE_MIN_GAP`] (which is all there is before any window has been timed).
pub fn ble_gap(took: Option<Duration>) -> Duration {
    ble_gap_for(took, false)
}

/// The share of a Bluetooth link's time file windows may use: [`BLE_FILE_DUTY`], or [`BLE_AUDIO_DUTY`] with Bluetooth audio connected.
pub fn ble_duty(audio: bool) -> f64 {
    if audio { BLE_AUDIO_DUTY } else { BLE_FILE_DUTY }
}

/// [`ble_gap`] at the duty that applies: lower while Bluetooth audio is connected on this phone.
pub fn ble_gap_for(took: Option<Duration>, audio: bool) -> Duration {
    let d = ble_duty(audio);
    let paced = took.map_or(Duration::ZERO, |t| t.mul_f64((1.0 - d) / d));
    paced.max(BLE_MIN_GAP)
}

/// [`ble_window_chunks`] with Bluetooth audio taken into account: with audio connected, always the least window.
pub fn ble_window_chunks_for(rate: Option<f64>, audio: bool) -> u64 {
    if audio { BLE_MIN_WINDOW_CHUNKS } else { ble_window_chunks(rate) }
}

/// The window, in chunks, a file asks for on a Bluetooth link: as many chunks as take about [`BLE_WINDOW_AIRTIME`] at `rate`
/// (bytes a second, from the last window), at least [`BLE_MIN_WINDOW_CHUNKS`] and at most [`BLE_WINDOW_CHUNKS`]. With no rate
/// yet, the least.
pub fn ble_window_chunks(rate: Option<f64>) -> u64 {
    let Some(r) = rate.filter(|r| r.is_finite() && *r > 0.0) else { return BLE_MIN_WINDOW_CHUNKS };
    let chunks = (r * BLE_WINDOW_AIRTIME.as_secs_f64() / 1024.0).floor() as u64;
    chunks.clamp(BLE_MIN_WINDOW_CHUNKS, BLE_WINDOW_CHUNKS)
}

/// The window, in chunks, a file asks for while no rate is measured yet: [`RAMP_START_CHUNKS`], doubling with each window
/// already fetched in this transfer (`fetched`), so the next window never jumps to the whole remainder before a rate is known.
pub fn ramp_chunks(fetched: u64) -> u64 {
    RAMP_START_CHUNKS << fetched.min(40)
}

#[cfg(test)]
mod ble_tests {
    use super::*;

    #[test]
    fn classify_caps_bluetooth_at_medium_and_ignores_its_rate() {
        assert_eq!(classify(Some(20), Some(5_000_000.0), None), Speed::Fast);
        assert_eq!(classify_link(Some(20), Some(5_000_000.0), None, true), Speed::Medium);
        assert_eq!(classify_link(None, None, None, true), Speed::Medium);
        // A slow rate does not reclassify Bluetooth as Slow; a long round trip time still does.
        assert_eq!(classify_link(Some(400), Some(5_000.0), None, true), Speed::Medium);
        assert_eq!(classify_link(Some(2_000), None, None, true), Speed::Slow);
        assert_eq!(classify_link(Some(400), Some(5_000.0), None, false), Speed::Slow);
    }

    #[test]
    fn speeds_cap_both_ends_for_a_bluetooth_first_hop() {
        let speeds = Speeds::new();
        let peer = cache_store::keys::SecretKey::generate().public();
        assert_eq!(speeds.ask_speed(&peer), Speed::Fast);
        speeds.set_opened_rtt(&peer, 20);
        speeds.set_accepted_rtt(&peer, 20);
        assert_eq!(speeds.ask_speed(&peer), Speed::Fast);
        speeds.set_first_hop_bluetooth(&peer, true);
        assert!(speeds.is_bluetooth(&peer));
        assert_eq!(speeds.ask_speed(&peer), Speed::Medium);
        assert_eq!(speeds.serve_speed(&peer), Speed::Medium);
        // A measured rate of 5 KB/s does not make a Bluetooth link Slow.
        speeds.note_transfer(&peer, 600 * 1024, Duration::from_secs(120));
        assert_eq!(speeds.ask_speed(&peer), Speed::Medium);
        speeds.set_first_hop_bluetooth(&peer, false);
        assert_eq!(speeds.ask_speed(&peer), Speed::Slow);
    }

    #[test]
    fn ble_window_is_at_most_64_chunks_and_pacing_is_80_percent_duty() {
        assert_eq!(BLE_WINDOW_CHUNKS * 1024, 64 * 1024);
        assert_eq!(BLE_STALL, Duration::from_secs(120));
        assert_eq!(BLE_FILE_DUTY, 0.8);
        assert_eq!(BLE_MIN_GAP, Duration::from_millis(50));
        // Before any window is timed: the minimum gap.
        assert_eq!(ble_gap(None), BLE_MIN_GAP);
        // A quick window still waits the minimum.
        assert_eq!(ble_gap(Some(Duration::from_millis(40))), BLE_MIN_GAP);
        assert_eq!(ble_gap(Some(Duration::from_millis(100))), BLE_MIN_GAP);
        // At 80% duty the wait is a quarter of what the window took.
        assert_eq!(ble_gap(Some(Duration::from_secs(8))), Duration::from_secs(2));
        assert_eq!(ble_gap(Some(Duration::from_millis(900))), Duration::from_millis(225));
    }

    #[test]
    fn a_ble_window_is_bounded_to_about_eight_seconds_of_airtime() {
        assert_eq!(ble_window_chunks(None), 16);
        assert_eq!(ble_window_chunks(Some(0.0)), 16);
        assert_eq!(ble_window_chunks(Some(f64::NAN)), 16);
        // 5 KB/s, 10 KB/s: 40 and 80 chunks of airtime-worth, the latter capped at 64.
        assert_eq!(ble_window_chunks(Some(5_000.0)), 39);
        assert_eq!(ble_window_chunks(Some(10_000.0)), 64);
        assert_eq!(ble_window_chunks(Some(1_000_000.0)), 64);
        // Slower than the floor still asks the minimum.
        assert_eq!(ble_window_chunks(Some(1_000.0)), 16);
        // Wherever the window is above the minimum, its airtime at that rate is within the bound.
        for rate in (1..2000).map(|k| k as f64 * 50.0) {
            let chunks = ble_window_chunks(Some(rate));
            assert!((BLE_MIN_WINDOW_CHUNKS..=BLE_WINDOW_CHUNKS).contains(&chunks));
            if chunks > BLE_MIN_WINDOW_CHUNKS {
                assert!(chunks as f64 * 1024.0 / rate <= BLE_WINDOW_AIRTIME.as_secs_f64() + 1e-9, "{rate}: {chunks}");
            }
        }
    }

    #[test]
    fn ble_file_traffic_leaves_a_fifth_of_the_link_to_other_use() {
        // The wait after a window never lets the file use more than BLE_FILE_DUTY of the link's time.
        for took in [Duration::from_millis(400), Duration::from_secs(3), Duration::from_secs(30)] {
            let gap = ble_gap(Some(took));
            let share = took.as_secs_f64() / (took + gap).as_secs_f64();
            assert!(share <= BLE_FILE_DUTY + 1e-9, "{took:?}: file share {share}");
        }
    }

    #[test]
    fn the_ramp_doubles_from_64_chunks_and_never_starts_at_the_whole_remainder() {
        assert_eq!(RAMP_START_CHUNKS, 64);
        assert_eq!([0, 1, 2, 3, 4].map(ramp_chunks), [64, 128, 256, 512, 1024]);
        assert!(ramp_chunks(0) < FAST_WINDOW_CHUNKS);
        // The ramp start is also the full Bluetooth window.
        assert_eq!(ramp_chunks(0), BLE_WINDOW_CHUNKS);
    }

    #[test]
    fn bluetooth_audio_halves_the_duty_and_takes_the_least_window() {
        assert_eq!(BLE_AUDIO_DUTY, 0.5);
        assert_eq!(ble_gap_for(Some(Duration::from_secs(8)), false), ble_gap(Some(Duration::from_secs(8))));
        assert_eq!(ble_gap_for(Some(Duration::from_secs(8)), true), Duration::from_secs(8));
        assert_eq!(ble_gap_for(None, true), BLE_MIN_GAP);
        for took in [Duration::from_millis(400), Duration::from_secs(3), Duration::from_secs(30)] {
            let gap = ble_gap_for(Some(took), true);
            assert!(took.as_secs_f64() / (took + gap).as_secs_f64() <= BLE_AUDIO_DUTY + 1e-9);
        }
        for rate in [None, Some(1_000.0), Some(10_000.0), Some(1_000_000.0)] {
            assert_eq!(ble_window_chunks_for(rate, true), BLE_MIN_WINDOW_CHUNKS);
            assert_eq!(ble_window_chunks_for(rate, false), ble_window_chunks(rate));
        }
        let speeds = Speeds::new();
        assert!(!speeds.bt_audio());
        speeds.set_bt_audio(true);
        assert!(speeds.bt_audio());
        let peer = cache_store::keys::SecretKey::generate().public();
        assert_eq!(speeds.ble_serve_cap_chunks(&peer), BLE_MIN_WINDOW_CHUNKS);
        speeds.set_bt_audio(false);
        assert_eq!(speeds.ble_serve_cap_chunks(&peer), BLE_MIN_WINDOW_CHUNKS, "no measured rate: the least");
        speeds.note_transfer(&peer, 6 * 1024 * 1024, Duration::from_secs(60)); // about 100 KB/s
        assert_eq!(speeds.ble_serve_cap_chunks(&peer), BLE_WINDOW_CHUNKS);
        speeds.set_bt_audio(true);
        assert_eq!(speeds.ble_serve_cap_chunks(&peer), BLE_MIN_WINDOW_CHUNKS);
    }

    #[test]
    fn the_serving_end_books_airtime_at_the_duty() {
        let peer = cache_store::keys::SecretKey::generate().public();
        let other = cache_store::keys::SecretKey::generate().public();
        let speeds = Speeds::new();
        speeds.set_ble_serve_assumed_rate(10_000.0);
        // 40,000 bytes at 10 kB/s is 4 s of airtime: booked 5 s at the 0.8 duty.
        assert_eq!(speeds.ble_serve_pace(&peer, 40_000), Duration::ZERO, "the first window goes at once");
        let wait = speeds.ble_serve_pace(&peer, 40_000);
        assert!(wait <= Duration::from_secs(5) && wait > Duration::from_millis(4_900), "{wait:?}");
        // The third waits for both bookings.
        let wait = speeds.ble_serve_pace(&peer, 40_000);
        assert!(wait <= Duration::from_secs(10) && wait > Duration::from_millis(9_900), "{wait:?}");
        // Another device has its own booking.
        assert_eq!(speeds.ble_serve_pace(&other, 40_000), Duration::ZERO);
        // With audio the booking is 8 s.
        let audio = Speeds::new();
        audio.set_ble_serve_assumed_rate(10_000.0);
        audio.set_bt_audio(true);
        audio.ble_serve_pace(&peer, 40_000);
        let wait = audio.ble_serve_pace(&peer, 40_000);
        assert!(wait <= Duration::from_secs(8) && wait > Duration::from_millis(7_900), "{wait:?}");
        // A measured rate replaces the assumed one: 6 MiB in 60 s is about 105 kB/s, so 40,000 bytes books about 0.48 s.
        let fast = Speeds::new();
        fast.set_ble_serve_assumed_rate(10_000.0);
        fast.note_transfer(&peer, 6 * 1024 * 1024, Duration::from_secs(60));
        fast.ble_serve_pace(&peer, 40_000);
        let wait = fast.ble_serve_pace(&peer, 40_000);
        assert!(wait < Duration::from_secs(1), "{wait:?}");
        // The serving share never exceeds the duty: bookings tile with no overlap.
        let paced = Speeds::new();
        paced.set_ble_serve_assumed_rate(1_000.0);
        let total: Duration = (0..5).map(|_| paced.ble_serve_pace(&peer, 1_000)).max().unwrap();
        assert!(total.as_secs_f64() >= 4.0 * 1.25 - 0.1, "{total:?}");
    }
}
