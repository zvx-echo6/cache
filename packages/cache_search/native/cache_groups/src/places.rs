//! Location events: "arrived in", "landed in" and "stop", worked out on the traveller's own phone and only for a group the phone is
//! sharing its location with.
//!
//! - [`Tracker`] is the detector (one per group, fed with the phone's fixes). It settles on a place once the phone has stayed within
//!   [`STOP_RADIUS_M`] of where it first was; after [`SETTLE_S`] there it works out the town and compares it with the town of the
//!   last place it settled in (a different one is an arrival, or a landing when the move was faster than [`LAND_KMH`] on average);
//!   after [`STOP_MIN_S`] it opens one stop entry, updated (same id) while the phone stays, and closed when it leaves the circle.
//! - [`LocationEvent`] is what is told to the other members and kept by every member. What a place says depends on how precisely the
//!   traveller shares with that group: an approximate sharer gets the town only, never an address or coordinates, and its map point
//!   is the centre of its grid cell with the cell's radius.
//! - [`PlaceLookup`] is how the detector asks the offline places data for a town and an address; the app plugs it in with
//!   [`set_lookup`] (this crate knows nothing of the places data).
//! - [`ActivitySink`] is the one function the group's activity list (and notifications) take events through; [`EventLog`] is the plain
//!   stored form (also the sink the engine uses until another is added).
//!
//! Nothing here reads a clock or sends anything: the caller gives `now` (Unix seconds).

use crate::position::{distance_m, snap, CELL_DEG};
use crate::roster::{GroupId, NAME_MAX};
use crate::store::Precision;
use serde::{Deserialize, Serialize};
use std::io;
use std::path::Path;
use std::sync::{Arc, RwLock};

/// Within this distance of where it settled the phone is "at the same place" (GPS jitter does not split a stop).
pub const STOP_RADIUS_M: f64 = 300.0;
/// Staying this long (seconds) at the same place makes a stop entry: more than one hour.
pub const STOP_MIN_S: u64 = 60 * 60;
/// Staying this long (seconds) at the same place settles it, so its town is compared with the last settled town: 15 minutes.
pub const SETTLE_S: u64 = 15 * 60;
/// A move from the last settled place faster than this on average (km/h) is a landing, not an arrival.
pub const LAND_KMH: f64 = 300.0;
/// How far from a stop's centre the nearest street address is looked for (metres).
pub const ADDRESS_REACH_M: f64 = 150.0;
/// A settled place this close to its nearest known town (km) is "in" it; further is "near" it.
pub const TOWN_REACH_KM: f64 = 10.0;
/// While a stop lasts, its entry is updated this often (seconds), and when it ends.
pub const STOP_UPDATE_S: u64 = 30 * 60;
/// Two reports of the phone further apart than this (seconds) do not prove it stayed in between: the dwell starts again.
pub const GAP_RESET_S: u64 = 40 * 60;
/// An event not yet taken by a member is tried again for this long (seconds).
pub const EVENT_TTL_S: u64 = 24 * 3600;
/// The most events a group keeps.
pub const EVENTS_KEPT: usize = 200;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    Arrived,
    Landed,
    Stop,
}

/// One location event as it is told to the group.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LocationEvent {
    /// 16 hex characters; a stop keeps its id while it is updated and closed.
    pub id: String,
    pub kind: Kind,
    /// The traveller's device id (the receiver sets it from who sent the message).
    #[serde(default)]
    pub dev: String,
    /// The traveller's device name.
    pub name: String,
    /// Unix seconds: when the phone got there (a stop: when it stopped).
    pub t: u64,
    /// A stop: Unix seconds it was last there (when closed, when it left); None for an arrival or a landing.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub until: Option<u64>,
    /// A stop that is over.
    #[serde(default)]
    pub closed: bool,
    /// A stop that was closed because the member stopped or paused sharing with the group (not because it left the place).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub stopped: bool,
    /// The town, with its state or region abbreviation when the places data has one ("Sioux Falls" and "SD").
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub town: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub region: Option<String>,
    /// The town is the nearest known one, not one the place is in ("near", not "in").
    #[serde(default)]
    pub near: bool,
    /// A stop: what to say for the place ("1414 Overland Avenue, Burley", "43.56290, -114.46090", "a stop in Twin Falls").
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub place: Option<String>,
    /// The point to show on the map, as the traveller shares it: its own point for an exact sharer, the centre of its grid cell for an
    /// approximate one.
    pub lat: f64,
    pub lon: f64,
    #[serde(with = "precision_wire")]
    pub precision: Precision,
    /// 0 for a pin (exact); the radius of the area to show (approximate).
    pub radius_m: f64,
}

/// `"exact"` and `"approx"` on the wire (the words `group_set_location` and `group_positions` use).
mod precision_wire {
    use super::Precision;
    use serde::{de, Deserialize, Deserializer, Serializer};

    pub fn serialize<S: Serializer>(p: &Precision, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(match p {
            Precision::Exact => "exact",
            Precision::Approx => "approx",
        })
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Precision, D::Error> {
        match String::deserialize(d)?.as_str() {
            "exact" => Ok(Precision::Exact),
            "approx" => Ok(Precision::Approx),
            other => Err(de::Error::custom(format!("not a precision: {other}"))),
        }
    }
}

impl LocationEvent {
    /// "Sioux Falls, SD" (or the town alone).
    pub fn town_label(&self) -> Option<String> {
        let t = self.town.as_deref()?;
        Some(match self.region.as_deref() {
            Some(r) if !r.is_empty() => format!("{t}, {r}"),
            _ => t.to_string(),
        })
    }

    /// A close of a stop because the member stopped or paused sharing: it says only which stop ended and when; the receiver keeps the
    /// place it was told before (see [`EventLog::upsert`]). It carries no place of its own.
    pub fn is_stop_close(&self) -> bool {
        self.kind == Kind::Stop && self.closed && self.stopped
    }

    /// A stop closed after sharing stopped, as it is told: which stop ended and when, with no place (see [`Self::is_stop_close`]).
    pub fn place_left_out(mut self) -> Self {
        self.stopped = true;
        (self.lat, self.lon, self.radius_m, self.place, self.town, self.region, self.near) = (0.0, 0.0, 0.0, None, None, None, false);
        self
    }

    /// Use only the place and times this member already knows when closing a stop after sharing changed.
    /// Later fixes may have extended the stay in the background even if they never produced a stop update.
    pub fn with_place_of(mut self, told: &LocationEvent) -> Self {
        (self.t, self.until) = (told.t, told.until);
        (self.lat, self.lon, self.radius_m, self.precision) = (told.lat, told.lon, told.radius_m, told.precision);
        (self.place, self.town, self.region, self.near) = (told.place.clone(), told.town.clone(), told.region.clone(), told.near);
        self
    }

    /// The event as an Approximate sharer tells it: the point snapped to its grid cell with the cell's radius, and a stop's place said as
    /// the town only. An Approximate event is given back as it is.
    pub fn coarsened(mut self) -> Self {
        if self.precision == Precision::Approx || self.is_stop_close() {
            return self;
        }
        (self.lat, self.lon, self.radius_m) = shown(self.lat, self.lon, Precision::Approx);
        self.precision = Precision::Approx;
        if self.kind == Kind::Stop && !self.is_stop_close() {
            self.place = Some(match &self.town {
                Some(t) if !self.near => format!("a stop in {t}"),
                Some(t) => format!("a stop near {t}"),
                None => "a stop".to_string(),
            });
        }
        self
    }

    /// Whether the event is one members are notified of (an arrival or a landing; a stop never is).
    pub fn notifies(&self) -> bool {
        matches!(self.kind, Kind::Arrived | Kind::Landed)
    }

    /// An event as received from `from`: the device is the sender's, and what could hurt a screen or a file is cut or refused. None
    /// when it is not an event at all.
    pub fn checked(mut self, from: &str) -> Option<Self> {
        let hex16 = self.id.len() == 16 && self.id.bytes().all(|b| b.is_ascii_hexdigit());
        let finite = self.lat.is_finite() && self.lon.is_finite() && self.radius_m.is_finite();
        if !hex16 || !finite || !(-90.0..=90.0).contains(&self.lat) || !(-180.0..=180.0).contains(&self.lon) {
            return None;
        }
        let cut = |s: String, max: usize| -> String { s.chars().take(max).collect() };
        self.dev = from.to_string();
        self.name = cut(self.name, NAME_MAX);
        self.town = self.town.map(|s| cut(s, 80));
        self.region = self.region.map(|s| cut(s, 16));
        self.place = self.place.map(|s| cut(s, 160));
        self.radius_m = self.radius_m.clamp(0.0, 50_000.0);
        if self.kind != Kind::Stop {
            self.until = None;
            self.closed = false;
            self.stopped = false;
            self.place = None;
        }
        Some(self)
    }
}

// ---- the places data, as the detector asks for it ----

/// The nearest known town to a point.
#[derive(Debug, Clone, PartialEq)]
pub struct TownHit {
    pub name: String,
    /// The state or region abbreviation ("SD"), when the data has one.
    pub region: Option<String>,
    /// How far the point is from the town's centre, km.
    pub km: f64,
    /// A downloaded region covers the point.
    pub covered: bool,
}

/// What the detector needs from the offline places data.
pub trait PlaceLookup: Send + Sync {
    /// The nearest known town to the point, if any places data is on the phone.
    fn town(&self, lat: f64, lon: f64) -> Option<TownHit>;
    /// The street address nearest the point within `max_m` metres, written as one line ("350 North State Street, Salt Lake City").
    fn address(&self, lat: f64, lon: f64, max_m: f64) -> Option<String>;
}

static LOOKUP: RwLock<Option<Arc<dyn PlaceLookup>>> = RwLock::new(None);

/// Plugs in (or, with `None`, removes) the places data the detector reads. Set by the app when it opens its places.
pub fn set_lookup(l: Option<Arc<dyn PlaceLookup>>) {
    *LOOKUP.write().unwrap_or_else(|e| e.into_inner()) = l;
}

/// The places data plugged in, if any.
pub fn lookup() -> Option<Arc<dyn PlaceLookup>> {
    LOOKUP.read().unwrap_or_else(|e| e.into_inner()).clone()
}

// ---- the detector ----

/// Who is travelling and how it shares with the group the tracker is for.
pub struct Ctx<'a> {
    pub dev: &'a str,
    pub name: &'a str,
    pub precision: Precision,
    pub places: Option<&'a dyn PlaceLookup>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct OpenStop {
    id: String,
    /// When its entry was last handed out (Unix seconds).
    told_at: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Anchor {
    lat: f64,
    lon: f64,
    /// First report at this place, and the last (Unix seconds).
    since: u64,
    seen: u64,
    /// The place was settled (its town compared with the last settled town).
    settled: bool,
    stop: Option<OpenStop>,
    /// A fix taken while Cache was closed went into it: what is said of it was made from such a fix. Missing (a tracker saved by an
    /// older Cache): taken as such, so nothing made from it is told to a group not given sharing while Cache is closed.
    #[serde(default = "taken_closed")]
    background: bool,
}

fn taken_closed() -> bool {
    true
}

/// The last place the phone settled in.
#[derive(Debug, Clone, Serialize, Deserialize)]
struct Settled {
    /// Town and region, the key two settled places are compared by.
    key: String,
    lat: f64,
    lon: f64,
    /// Last report there (Unix seconds).
    left: u64,
}

/// The detector for one group. Saved with [`Tracker::save`] so a restart keeps the last settled town.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Tracker {
    anchor: Option<Anchor>,
    settled: Option<Settled>,
}

fn new_id() -> String {
    data_encoding::HEXLOWER.encode(&rand::random::<[u8; 8]>())
}

/// The radius of the area an approximate sharer's point stands for: half a grid cell.
pub fn approx_radius_m() -> f64 {
    CELL_DEG * 111_320.0 / 2.0
}

fn e7(deg: f64) -> i32 {
    (deg * 1e7).round() as i32
}

/// The point and radius to show for a place, at the precision shared.
fn shown(lat: f64, lon: f64, precision: Precision) -> (f64, f64, f64) {
    match precision {
        Precision::Exact => (lat, lon, 0.0),
        Precision::Approx => {
            let (la, lo) = snap(e7(lat), e7(lon));
            (f64::from(la) / 1e7, f64::from(lo) / 1e7, approx_radius_m())
        }
    }
}

impl Tracker {
    pub fn load(p: &Path) -> Self {
        std::fs::read(p).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default()
    }

    pub fn save(&self, p: &Path) -> io::Result<()> {
        if let Some(d) = p.parent() {
            std::fs::create_dir_all(d)?;
        }
        let tmp = p.with_extension("tmp");
        std::fs::write(&tmp, serde_json::to_vec(self).map_err(io::Error::other)?)?;
        std::fs::rename(&tmp, p)
    }

    /// Nothing is being tracked.
    pub fn is_idle(&self) -> bool {
        self.anchor.is_none() && self.settled.is_none()
    }

    /// The phone is at `(lat, lon)` (degrees) at `now` (Unix seconds); `acc_m` is the fix's accuracy in metres (0 unknown). Returns the
    /// events that became due: at most an arrival or landing, and a stop entry (opened, updated or closed).
    pub fn feed(&mut self, ctx: &Ctx, now: u64, lat: f64, lon: f64, acc_m: f64) -> Vec<LocationEvent> {
        self.feed_from(ctx, now, lat, lon, acc_m, false).into_iter().map(|(ev, _)| ev).collect()
    }

    /// [`Self::feed`] with whether the fix was taken while Cache was closed (`background`), and for each event whether it was made from
    /// such a fix: the close of a stop by the fixes that made that stop, not by the fix that ended it.
    pub fn feed_from(&mut self, ctx: &Ctx, now: u64, lat: f64, lon: f64, acc_m: f64, background: bool) -> Vec<(LocationEvent, bool)> {
        // A fix too vague to say whether the phone moved tells nothing.
        if acc_m > STOP_RADIUS_M {
            return Vec::new();
        }
        // A fix taken before the last one fed (`now` is when the fix was taken) tells nothing new: the same fix given again (a heartbeat)
        // does not make a stay longer.
        if self.anchor.as_ref().is_some_and(|a| now < a.seen) {
            return Vec::new();
        }
        let mut out = Vec::new();
        let here = |a: &Anchor| distance_m((e7(a.lat), e7(a.lon)), (e7(lat), e7(lon)));
        let same = self.anchor.as_ref().is_some_and(|a| here(a) <= STOP_RADIUS_M && now.saturating_sub(a.seen) <= GAP_RESET_S);
        if !same {
            if let Some(a) = self.anchor.take() {
                if let Some(ev) = Self::close(ctx, &a) {
                    out.push((ev, a.background));
                }
            }
            self.anchor = Some(Anchor { lat, lon, since: now, seen: now, settled: false, stop: None, background });
            return out;
        }
        let a = self.anchor.as_mut().expect("same place");
        a.seen = now;
        a.background |= background;
        if !a.settled && now.saturating_sub(a.since) >= SETTLE_S {
            if let Some(town) = ctx.places.and_then(|p| p.town(a.lat, a.lon)) {
                a.settled = true;
                let key = format!("{}|{}", town.name, town.region.as_deref().unwrap_or(""));
                let prior = self.settled.take();
                if let Some(p) = prior.filter(|p| p.key != key) {
                    let hours = (a.since.saturating_sub(p.left)).max(1) as f64 / 3600.0;
                    let km = distance_m((e7(p.lat), e7(p.lon)), (e7(a.lat), e7(a.lon))) / 1000.0;
                    let kind = if km / hours > LAND_KMH { Kind::Landed } else { Kind::Arrived };
                    out.push((Self::event(ctx, kind, new_id(), a.since, a.lat, a.lon, Some(&town)), a.background));
                }
                self.settled = Some(Settled { key, lat: a.lat, lon: a.lon, left: now });
            }
        }
        if a.settled {
            if let Some(s) = self.settled.as_mut() {
                s.left = now;
            }
        }
        if now.saturating_sub(a.since) > STOP_MIN_S {
            let due = match &a.stop {
                None => true,
                Some(s) => now.saturating_sub(s.told_at) >= STOP_UPDATE_S,
            };
            if due {
                let id = a.stop.as_ref().map_or_else(new_id, |s| s.id.clone());
                a.stop = Some(OpenStop { id: id.clone(), told_at: now });
                out.push((Self::stop_event(ctx, a, id, false), a.background));
            }
        }
        out
    }

    /// The member stopped or paused sharing with the group: an open stop is closed (marked [`LocationEvent::stopped`]) at the last time the
    /// phone was there, and nothing more is tracked. None when no stop was open.
    pub fn stop_sharing(&mut self, ctx: &Ctx) -> Option<LocationEvent> {
        let a = self.anchor.take();
        self.settled = None;
        // Only which stop ended and when: the place was told when the stop was, and is not sent again after sharing stopped.
        Some(Self::close(ctx, &a?)?.place_left_out())
    }

    /// The phone left the circle (or was not heard from for too long): an open stop is closed at the last time it was there.
    fn close(ctx: &Ctx, a: &Anchor) -> Option<LocationEvent> {
        let s = a.stop.as_ref()?;
        Some(Self::stop_event(ctx, a, s.id.clone(), true))
    }

    fn stop_event(ctx: &Ctx, a: &Anchor, id: String, closed: bool) -> LocationEvent {
        let town = ctx.places.and_then(|p| p.town(a.lat, a.lon));
        let mut ev = Self::event(ctx, Kind::Stop, id, a.since, a.lat, a.lon, town.as_ref());
        ev.until = Some(a.seen);
        ev.closed = closed;
        let in_town = town.as_ref().is_some_and(|t| !ev.near && t.covered);
        ev.place = Some(match ctx.precision {
            Precision::Exact => ctx
                .places
                .and_then(|p| p.address(a.lat, a.lon, ADDRESS_REACH_M))
                .unwrap_or_else(|| format!("{:.5}, {:.5}", a.lat, a.lon)),
            Precision::Approx => match (&town, in_town) {
                (Some(t), true) => format!("a stop in {}", t.name),
                (Some(t), false) => format!("a stop near {}", t.name),
                (None, _) => "a stop".to_string(),
            },
        });
        ev
    }

    fn event(ctx: &Ctx, kind: Kind, id: String, t: u64, lat: f64, lon: f64, town: Option<&TownHit>) -> LocationEvent {
        let (mlat, mlon, radius_m) = shown(lat, lon, ctx.precision);
        LocationEvent {
            id,
            kind,
            dev: ctx.dev.to_string(),
            name: ctx.name.chars().take(NAME_MAX).collect(),
            t,
            until: None,
            closed: false,
            stopped: false,
            town: town.map(|h| h.name.clone()),
            region: town.and_then(|h| h.region.clone()),
            near: town.is_some_and(|h| h.km > TOWN_REACH_KM || !h.covered),
            place: None,
            lat: mlat,
            lon: mlon,
            precision: ctx.precision,
            radius_m,
        }
    }
}

// ---- where events go ----

/// The one function events are handed to: the group's activity list and the notifications read from what it is given. Called for each
/// new event and again for each update of a stop (same `id`). `mine` is true for an event this device made.
pub trait ActivitySink: Send + Sync {
    fn place_event(&self, group: &GroupId, event: &LocationEvent, mine: bool);
}

/// A sink that only remembers what it was given (for tests).
#[derive(Default)]
pub struct MemorySink(pub std::sync::Mutex<Vec<(GroupId, LocationEvent, bool)>>);

impl ActivitySink for MemorySink {
    fn place_event(&self, group: &GroupId, event: &LocationEvent, mine: bool) {
        self.0.lock().unwrap().push((*group, event.clone(), mine));
    }
}

/// An event as stored: with a number that only grows (what a reader that kept the last number asks "since").
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Stored {
    pub seq: u64,
    pub mine: bool,
    #[serde(flatten)]
    pub event: LocationEvent,
}

fn yes() -> bool {
    true
}

/// One group's events and its place settings on this phone, kept in `groups/<id>/place-events.json`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EventLog {
    /// Arrivals and landings notify (on by default; a per-group switch on this phone).
    #[serde(default = "yes")]
    pub arrival_notices: bool,
    #[serde(default)]
    items: Vec<Stored>,
}

impl Default for EventLog {
    fn default() -> Self {
        Self { arrival_notices: true, items: Vec::new() }
    }
}

impl EventLog {
    pub fn load(p: &Path) -> Self {
        std::fs::read(p).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default()
    }

    pub fn save(&self, p: &Path) -> io::Result<()> {
        if let Some(d) = p.parent() {
            std::fs::create_dir_all(d)?;
        }
        let tmp = p.with_extension("tmp");
        std::fs::write(&tmp, serde_json::to_vec(self).map_err(io::Error::other)?)?;
        std::fs::rename(&tmp, p)
    }

    /// Adds an event, or replaces the one with the same id and traveller (a stop updated); a stop that is closed is not reopened by a
    /// late update. A close because sharing stopped ([`LocationEvent::is_stop_close`]) closes the stop held, which keeps its place; one
    /// for a stop not held is not kept. Returns whether anything changed.
    pub fn upsert(&mut self, mut event: LocationEvent, mine: bool, seq: u64) -> bool {
        match self.items.iter_mut().find(|s| s.event.id == event.id && s.event.dev == event.dev) {
            Some(s) => {
                if event.is_stop_close() {
                    let old = &s.event;
                    (event.lat, event.lon, event.radius_m, event.precision) = (old.lat, old.lon, old.radius_m, old.precision);
                    (event.place, event.town, event.region, event.near) = (old.place.clone(), old.town.clone(), old.region.clone(), old.near);
                }
                if (s.event.closed && !event.closed) || s.event == event {
                    return false;
                }
                *s = Stored { seq, mine, event };
            }
            None if event.is_stop_close() => return false,
            None => {
                self.items.push(Stored { seq, mine, event });
                while self.items.len() > EVENTS_KEPT {
                    self.items.remove(0);
                }
            }
        }
        true
    }

    /// The event held with this id from this traveller.
    pub fn find(&self, id: &str, dev: &str) -> Option<&LocationEvent> {
        self.items.iter().find(|s| s.event.id == id && s.event.dev == dev).map(|s| &s.event)
    }

    pub fn items(&self) -> &[Stored] {
        &self.items
    }

    /// The events changed after `seq`, oldest change first.
    pub fn since(&self, seq: u64) -> Vec<&Stored> {
        let mut v: Vec<&Stored> = self.items.iter().filter(|s| s.seq > seq).collect();
        v.sort_by_key(|s| s.seq);
        v
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const T0: u64 = 1_800_000_000;
    const MIN: u64 = 60;

    /// Two towns, an address at one spot and nothing at another.
    struct Fake;
    impl PlaceLookup for Fake {
        fn town(&self, lat: f64, lon: f64) -> Option<TownHit> {
            // Twin Falls near (42.56, -114.46); Sioux Falls near (43.55, -96.73); the sea of nothing elsewhere is "near Burley".
            let near = |a: f64, b: f64| ((lat - a).powi(2) + (lon - b).powi(2)).sqrt() < 0.2;
            if near(42.56, -114.46) {
                Some(TownHit { name: "Twin Falls".into(), region: Some("ID".into()), km: 1.0, covered: true })
            } else if near(43.55, -96.73) {
                Some(TownHit { name: "Sioux Falls".into(), region: Some("SD".into()), km: 2.0, covered: true })
            } else if near(40.0, -100.0) {
                Some(TownHit { name: "Burley".into(), region: Some("ID".into()), km: 60.0, covered: false })
            } else {
                None
            }
        }
        fn address(&self, lat: f64, lon: f64, _max_m: f64) -> Option<String> {
            ((lat - 42.5600).abs() < 0.001 && (lon + 114.4600).abs() < 0.001).then(|| "1414 Overland Avenue, Twin Falls".to_string())
        }
    }

    fn ctx(precision: Precision) -> Ctx<'static> {
        Ctx { dev: "dev1", name: "Pixel", precision, places: Some(&Fake) }
    }

    /// Reports the phone at one point every `step` seconds from `from` for `secs`; the events, in order.
    fn dwell(t: &mut Tracker, c: &Ctx, from: u64, secs: u64, step: u64, lat: f64, lon: f64) -> Vec<LocationEvent> {
        let mut out = Vec::new();
        let mut at = from;
        while at <= from + secs {
            out.extend(t.feed(c, at, lat, lon, 8.0));
            at += step;
        }
        out
    }

    const HOME: (f64, f64) = (42.56, -114.46);
    const FAR: (f64, f64) = (43.55, -96.73);

    #[test]
    fn the_first_settled_town_is_remembered_without_an_event() {
        let mut t = Tracker::default();
        let ev = dwell(&mut t, &ctx(Precision::Exact), T0, 20 * MIN, 5 * MIN, HOME.0, HOME.1);
        assert!(ev.is_empty(), "{ev:?}");
        assert!(!t.is_idle());
    }

    #[test]
    fn arriving_in_another_town_after_fifteen_minutes_is_an_arrival_with_the_state() {
        let mut t = Tracker::default();
        let c = ctx(Precision::Exact);
        dwell(&mut t, &c, T0, 20 * MIN, 5 * MIN, HOME.0, HOME.1);
        // Drives 1,200 km in about 16 hours (75 km/h): an arrival, once 15 minutes have passed there.
        let arrive = T0 + 20 * MIN + 16 * 3600;
        assert!(t.feed(&c, arrive, FAR.0, FAR.1, 8.0).is_empty());
        assert!(t.feed(&c, arrive + 14 * MIN, FAR.0, FAR.1, 8.0).is_empty(), "not yet 15 minutes");
        let ev = t.feed(&c, arrive + 15 * MIN, FAR.0, FAR.1, 8.0);
        assert_eq!(ev.len(), 1);
        let e = &ev[0];
        assert_eq!((e.kind, e.name.as_str(), e.town_label().as_deref(), e.near, e.t), (Kind::Arrived, "Pixel", Some("Sioux Falls, SD"), false, arrive));
        assert_eq!((e.lat, e.lon, e.radius_m), (FAR.0, FAR.1, 0.0));
        // Staying on does not say it again.
        assert!(dwell(&mut t, &c, arrive + 20 * MIN, 30 * MIN, 5 * MIN, FAR.0, FAR.1).iter().all(|e| e.kind == Kind::Stop));
    }

    #[test]
    fn a_move_faster_than_300_kmh_on_average_is_a_landing() {
        let mut t = Tracker::default();
        let c = ctx(Precision::Exact);
        dwell(&mut t, &c, T0, 20 * MIN, 5 * MIN, HOME.0, HOME.1);
        // About 1,200 km in 3 hours: 400 km/h.
        let land = T0 + 20 * MIN + 3 * 3600;
        t.feed(&c, land, FAR.0, FAR.1, 8.0);
        let ev = t.feed(&c, land + 15 * MIN, FAR.0, FAR.1, 8.0);
        assert_eq!(ev.len(), 1);
        assert_eq!((ev[0].kind, ev[0].town_label().as_deref()), (Kind::Landed, Some("Sioux Falls, SD")));
    }

    #[test]
    fn passing_through_for_less_than_fifteen_minutes_is_not_an_arrival() {
        let mut t = Tracker::default();
        let c = ctx(Precision::Exact);
        dwell(&mut t, &c, T0, 20 * MIN, 5 * MIN, HOME.0, HOME.1);
        let at = T0 + 6 * 3600;
        assert!(t.feed(&c, at, FAR.0, FAR.1, 8.0).is_empty());
        assert!(t.feed(&c, at + 10 * MIN, FAR.0, FAR.1, 8.0).is_empty());
        // On again: still no arrival, and the last settled town is still home, so coming back is no arrival either.
        assert!(t.feed(&c, at + 12 * MIN, 41.0, -110.0, 8.0).is_empty());
        let back = T0 + 8 * 3600;
        t.feed(&c, back, HOME.0, HOME.1, 8.0);
        assert!(t.feed(&c, back + 15 * MIN, HOME.0, HOME.1, 8.0).is_empty());
    }

    #[test]
    fn a_stop_opens_after_an_hour_is_updated_in_place_and_closed_when_it_leaves() {
        let mut t = Tracker::default();
        let c = ctx(Precision::Exact);
        let ev = dwell(&mut t, &c, T0, 3 * 3600, 10 * MIN, HOME.0, HOME.1);
        let stops: Vec<_> = ev.iter().filter(|e| e.kind == Kind::Stop).collect();
        // Opened at 70 minutes, then every 30 minutes: 70, 100, 130, 160 minutes.
        assert_eq!(stops.len(), 4, "{stops:?}");
        assert!(stops.iter().all(|e| e.id == stops[0].id && e.t == T0 && !e.closed));
        assert_eq!(stops[0].until, Some(T0 + 70 * MIN));
        assert_eq!(stops[3].until, Some(T0 + 160 * MIN));
        assert_eq!(stops[0].place.as_deref(), Some("1414 Overland Avenue, Twin Falls"));
        assert_eq!((stops[0].town.as_deref(), stops[0].region.as_deref()), (Some("Twin Falls"), Some("ID")));
        // Leaves 5 km away: the same entry is closed at the last time it was there.
        let left = t.feed(&c, T0 + 3 * 3600 + 10 * MIN, HOME.0 + 0.05, HOME.1, 8.0);
        assert_eq!(left.len(), 1);
        assert_eq!((left[0].id.as_str(), left[0].closed, left[0].until), (stops[0].id.as_str(), true, Some(T0 + 180 * MIN)));
    }

    /// The fix is fed with the time it was taken: the same fix given again (a heartbeat while the phone has no newer one) does not make a
    /// stay longer, and a fix older than the last one fed is ignored.
    #[test]
    fn the_same_fix_given_again_or_an_older_one_does_not_make_a_stay_longer() {
        let mut t = Tracker::default();
        let c = ctx(Precision::Exact);
        assert!(t.feed(&c, T0, HOME.0, HOME.1, 8.0).is_empty());
        for _ in 0..20 {
            assert!(t.feed(&c, T0, HOME.0, HOME.1, 8.0).is_empty(), "the same fix again");
        }
        assert!(t.feed(&c, T0 - 30 * MIN, HOME.0 + 0.05, HOME.1, 8.0).is_empty(), "an older fix elsewhere");
        // Real fixes after it still make a stop, from the first fix.
        let ev = dwell(&mut t, &c, T0 + 10 * MIN, 2 * 3600, 10 * MIN, HOME.0, HOME.1);
        let stop = ev.iter().find(|e| e.kind == Kind::Stop).expect("a stop");
        assert_eq!(stop.t, T0);
    }

    #[test]
    fn exactly_an_hour_is_not_a_stop_yet() {
        let mut t = Tracker::default();
        let c = ctx(Precision::Exact);
        let ev = dwell(&mut t, &c, T0, 3600, 10 * MIN, HOME.0, HOME.1);
        assert!(ev.iter().all(|e| e.kind != Kind::Stop), "{ev:?}");
    }

    #[test]
    fn gps_jitter_within_300_metres_does_not_split_a_stop() {
        let mut t = Tracker::default();
        let c = ctx(Precision::Exact);
        let mut out = Vec::new();
        for i in 0..=24u64 {
            // Wanders up to about 220 m from the first point, every 5 minutes for two hours.
            let wob = ((i % 5) as f64 - 2.0) * 0.0005;
            out.extend(t.feed(&c, T0 + i * 5 * MIN, HOME.0 + wob, HOME.1 + wob / 2.0, 12.0));
        }
        let ids: std::collections::HashSet<_> = out.iter().map(|e| e.id.clone()).collect();
        assert_eq!(ids.len(), 1, "{out:?}");
        assert!(out.iter().all(|e| e.kind == Kind::Stop && !e.closed));
        // A fix too vague to tell is ignored: a 2 km blob does not move the phone.
        assert!(t.feed(&c, T0 + 130 * MIN, HOME.0 + 0.5, HOME.1, 2000.0).is_empty());
        let after = t.feed(&c, T0 + 150 * MIN, HOME.0, HOME.1, 10.0);
        assert!(after.iter().all(|e| !e.closed), "{after:?}");
    }

    #[test]
    fn an_approximate_sharer_never_gets_an_address_or_coordinates() {
        let mut t = Tracker::default();
        let c = ctx(Precision::Approx);
        let ev = dwell(&mut t, &c, T0, 2 * 3600, 10 * MIN, HOME.0, HOME.1);
        let stop = ev.iter().find(|e| e.kind == Kind::Stop).expect("a stop");
        assert_eq!(stop.place.as_deref(), Some("a stop in Twin Falls"));
        let wire = serde_json::to_string(stop).unwrap();
        assert!(!wire.contains("Overland") && !wire.contains("42.5600") && !wire.contains("114.4600"), "{wire}");
        // The map point is the centre of the grid cell, as an area.
        let (cl, co) = snap(e7(HOME.0), e7(HOME.1));
        assert_eq!((stop.lat, stop.lon), (f64::from(cl) / 1e7, f64::from(co) / 1e7));
        assert_eq!((stop.precision, stop.radius_m > 700.0 && stop.radius_m < 900.0), (Precision::Approx, true));
        assert_ne!((stop.lat, stop.lon), HOME);
    }

    #[test]
    fn an_exact_sharer_without_an_address_gets_coordinates_and_without_a_downloaded_region_too() {
        let c = ctx(Precision::Exact);
        // No address near this point of Twin Falls.
        let mut t = Tracker::default();
        let ev = dwell(&mut t, &c, T0, 2 * 3600, 10 * MIN, 42.58, -114.46);
        let stop = ev.iter().find(|e| e.kind == Kind::Stop).unwrap();
        assert_eq!(stop.place.as_deref(), Some("42.58000, -114.46000"));
        // Outside every downloaded region: coordinates for the exact sharer, "near <town>" for the approximate one.
        let mut t = Tracker::default();
        let ev = dwell(&mut t, &c, T0, 2 * 3600, 10 * MIN, 40.0, -100.0);
        let stop = ev.iter().find(|e| e.kind == Kind::Stop).unwrap();
        assert_eq!((stop.place.as_deref(), stop.near, stop.town.as_deref()), (Some("40.00000, -100.00000"), true, Some("Burley")));
        let mut t = Tracker::default();
        let ev = dwell(&mut t, &ctx(Precision::Approx), T0, 2 * 3600, 10 * MIN, 40.0, -100.0);
        assert_eq!(ev.iter().find(|e| e.kind == Kind::Stop).unwrap().place.as_deref(), Some("a stop near Burley"));
        // No places data at all: an approximate sharer still says nothing but "a stop".
        let none = Ctx { places: None, ..ctx(Precision::Approx) };
        let mut t = Tracker::default();
        let ev = dwell(&mut t, &none, T0, 2 * 3600, 10 * MIN, 40.0, -100.0);
        assert_eq!(ev.iter().find(|e| e.kind == Kind::Stop).unwrap().place.as_deref(), Some("a stop"));
    }

    #[test]
    fn a_long_silence_does_not_prove_a_stay() {
        let mut t = Tracker::default();
        let c = ctx(Precision::Exact);
        dwell(&mut t, &c, T0, 90 * MIN, 10 * MIN, HOME.0, HOME.1);
        // Nothing heard for 3 hours, then the same place: the dwell starts again (the open stop is closed where it was last seen).
        let back = T0 + 90 * MIN + 3 * 3600;
        let ev = t.feed(&c, back, HOME.0, HOME.1, 8.0);
        assert_eq!(ev.len(), 1);
        assert_eq!((ev[0].closed, ev[0].until), (true, Some(T0 + 90 * MIN)));
        assert!(t.feed(&c, back + 10 * MIN, HOME.0, HOME.1, 8.0).is_empty());
    }

    #[test]
    fn the_last_settled_town_survives_a_restart() {
        let dir = std::env::temp_dir().join(format!("cg-places-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let f = dir.join("place-tracker.json");
        let mut t = Tracker::default();
        let c = ctx(Precision::Exact);
        dwell(&mut t, &c, T0, 20 * MIN, 5 * MIN, HOME.0, HOME.1);
        t.save(&f).unwrap();
        let mut t = Tracker::load(&f);
        let arrive = T0 + 20 * MIN + 16 * 3600;
        t.feed(&c, arrive, FAR.0, FAR.1, 8.0);
        assert_eq!(t.feed(&c, arrive + 15 * MIN, FAR.0, FAR.1, 8.0).len(), 1);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn stopping_or_pausing_sharing_closes_an_open_stop_as_stopped_sharing_and_nothing_else() {
        let mut t = Tracker::default();
        let c = ctx(Precision::Exact);
        let ev = dwell(&mut t, &c, T0, 90 * MIN, 10 * MIN, HOME.0, HOME.1);
        let open = ev.iter().find(|e| e.kind == Kind::Stop).unwrap().clone();
        let closed = t.stop_sharing(&c).expect("an open stop is closed");
        assert_eq!((closed.id.as_str(), closed.closed, closed.stopped, closed.until), (open.id.as_str(), true, true, Some(T0 + 90 * MIN)));
        assert!(t.is_idle());
        assert!(t.stop_sharing(&c).is_none());
        // No stop open (less than an hour there): nothing to close.
        let mut t = Tracker::default();
        dwell(&mut t, &c, T0, 30 * MIN, 10 * MIN, HOME.0, HOME.1);
        assert!(t.stop_sharing(&c).is_none());
        // A stop closed by leaving the place is not marked as stopped sharing.
        let mut t = Tracker::default();
        dwell(&mut t, &c, T0, 90 * MIN, 10 * MIN, HOME.0, HOME.1);
        let left = t.feed(&c, T0 + 100 * MIN, HOME.0 + 0.05, HOME.1, 8.0);
        assert_eq!((left[0].closed, left[0].stopped), (true, false));
    }

    #[test]
    fn a_received_event_is_checked_and_belongs_to_its_sender() {
        let mut t = Tracker::default();
        let ev = dwell(&mut t, &ctx(Precision::Exact), T0, 2 * 3600, 10 * MIN, HOME.0, HOME.1);
        let mut e = ev.iter().find(|e| e.kind == Kind::Stop).unwrap().clone();
        e.name = "x".repeat(500);
        let got = e.clone().checked("real-sender").unwrap();
        assert_eq!((got.dev.as_str(), got.name.chars().count()), ("real-sender", NAME_MAX));
        e.lat = 91.0;
        assert!(e.clone().checked("a").is_none());
        e.lat = 1.0;
        e.id = "nothex".into();
        assert!(e.checked("a").is_none());
    }

    #[test]
    fn the_log_replaces_a_stop_by_id_keeps_a_closed_one_closed_and_answers_since() {
        let mut t = Tracker::default();
        let c = ctx(Precision::Exact);
        let ev = dwell(&mut t, &c, T0, 3 * 3600, 10 * MIN, HOME.0, HOME.1);
        let stops: Vec<_> = ev.into_iter().filter(|e| e.kind == Kind::Stop).collect();
        let mut log = EventLog::default();
        assert!(log.arrival_notices);
        assert!(log.upsert(stops[0].clone(), true, 1));
        assert!(!log.upsert(stops[0].clone(), true, 2), "the same again changes nothing");
        assert!(log.upsert(stops[1].clone(), true, 3));
        assert_eq!(log.items().len(), 1);
        let mut closed = stops[2].clone();
        closed.closed = true;
        assert!(log.upsert(closed, true, 4));
        assert!(!log.upsert(stops[3].clone(), true, 5), "a late open update does not reopen it");
        assert_eq!(log.since(0).len(), 1);
        assert_eq!(log.since(4).len(), 0);
        // The file keeps the switch and the events.
        let f = std::env::temp_dir().join(format!("cg-log-{}.json", std::process::id()));
        log.arrival_notices = false;
        log.save(&f).unwrap();
        let back = EventLog::load(&f);
        assert!(!back.arrival_notices && back.items().len() == 1);
        let _ = std::fs::remove_file(&f);
        // A file that is missing or damaged is an empty log with the switch on.
        assert!(EventLog::load(&f).arrival_notices);
    }

    #[test]
    fn the_wire_says_exact_and_approx_like_the_other_group_calls() {
        let mut t = Tracker::default();
        let ev = dwell(&mut t, &ctx(Precision::Approx), T0, 2 * 3600, 10 * MIN, HOME.0, HOME.1);
        let wire = serde_json::to_value(ev.iter().find(|e| e.kind == Kind::Stop).unwrap()).unwrap();
        assert_eq!(wire["precision"], "approx");
        assert_eq!(wire["kind"], "stop");
        let back: LocationEvent = serde_json::from_value(wire).unwrap();
        assert_eq!(back.precision, Precision::Approx);
    }

    #[test]
    fn the_memory_sink_keeps_what_it_is_given() {
        let s = MemorySink::default();
        let e = LocationEvent { id: "0123456789abcdef".into(), kind: Kind::Arrived, dev: "d".into(), name: "n".into(), t: 1, until: None, closed: false, stopped: false, town: Some("A".into()), region: None, near: false, place: None, lat: 1.0, lon: 2.0, precision: Precision::Exact, radius_m: 0.0 };
        s.place_event(&[7; 16], &e, false);
        assert_eq!(s.0.lock().unwrap().len(), 1);
        assert!(e.notifies());
    }

    #[test]
    fn a_close_for_stopped_sharing_carries_no_place_and_the_receiver_keeps_the_one_it_had() {
        let mut t = Tracker::default();
        let c = ctx(Precision::Exact);
        let ev = dwell(&mut t, &c, T0, 90 * MIN, 10 * MIN, HOME.0, HOME.1);
        let open = ev.iter().find(|e| e.kind == Kind::Stop).unwrap().clone();
        let closed = t.stop_sharing(&c).unwrap();
        assert!(closed.is_stop_close());
        assert_eq!((closed.lat, closed.lon, closed.radius_m), (0.0, 0.0, 0.0));
        assert!(closed.place.is_none() && closed.town.is_none() && closed.region.is_none());
        // A member that holds the stop closes it where it was.
        let mut log = EventLog::default();
        assert!(log.upsert(open.clone(), false, 1));
        assert!(log.upsert(closed.clone(), false, 2));
        let held = log.find(&open.id, &open.dev).unwrap();
        assert!(held.closed && held.stopped);
        assert_eq!((held.lat, held.lon, held.place.as_deref(), held.until), (open.lat, open.lon, open.place.as_deref(), closed.until));
        // One that never had the stop keeps nothing (there is no place to show).
        let mut log = EventLog::default();
        assert!(!log.upsert(closed, false, 1));
        assert!(log.items().is_empty());
    }

    #[test]
    fn a_restricted_stop_close_uses_the_last_time_told_to_that_member() {
        let mut tracker = Tracker::default();
        let c = ctx(Precision::Exact);
        let open = dwell(&mut tracker, &c, T0, 70 * MIN, 10 * MIN, HOME.0, HOME.1).pop().unwrap();
        let later = T0 + 75 * MIN;
        assert!(tracker.feed_from(&c, later, HOME.0, HOME.1, 8.0, true).is_empty());
        let (close, from_background) = tracker.feed_from(&c, later + MIN, FAR.0, FAR.1, 8.0, false).pop().unwrap();
        assert!(from_background);
        assert_eq!(close.until, Some(later));

        let for_member = close.place_left_out().with_place_of(&open);
        assert!(for_member.is_stop_close());
        assert_eq!(for_member.until, open.until);
        assert_eq!(for_member.place, open.place);
    }

    #[test]
    fn an_exact_event_coarsened_says_no_more_than_an_approximate_sharer_would() {
        let mut t = Tracker::default();
        let exact = ctx(Precision::Exact);
        let ev = dwell(&mut t, &exact, T0, 90 * MIN, 10 * MIN, HOME.0, HOME.1);
        let stop = ev.iter().find(|e| e.kind == Kind::Stop).unwrap().clone();
        let mut t = Tracker::default();
        let approx = ctx(Precision::Approx);
        let want = dwell(&mut t, &approx, T0, 90 * MIN, 10 * MIN, HOME.0, HOME.1).into_iter().find(|e| e.kind == Kind::Stop).unwrap();
        let c = stop.clone().coarsened();
        assert_eq!((c.precision, c.lat, c.lon, c.radius_m, c.place.as_deref()), (Precision::Approx, want.lat, want.lon, want.radius_m, want.place.as_deref()));
        assert_ne!(stop.place, c.place, "the address is not told");
        // An approximate event, and a close, are left as they are.
        assert_eq!(want.clone().coarsened(), want);
    }
}
