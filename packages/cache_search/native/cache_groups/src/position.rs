//! One position as it travels in a bundle: 14 bytes (the 4-byte member tag in front of it makes the 18-byte record), the grid that
//! makes Approximate positions coarse, and the rule for when the device's own position is due.

use crate::store::{Precision, ShareState};

/// 2026-01-01 00:00:00 UTC in Unix seconds: the zero of [`Position::t`].
pub const EPOCH_2026: u64 = 1_767_225_600;
/// Bytes of a position (a record without its member tag).
pub const POSITION_LEN: usize = 14;

/// Smallest move that makes a new Exact position due, in metres.
pub const MOVE_M: f64 = 100.0;
/// Least time between two sends of the own position, in seconds.
pub const MIN_GAP_S: u64 = 30;
/// A send happens at least this often (seconds), moved or not.
pub const HEARTBEAT_S: u64 = 15 * 60;

/// Side of an Approximate grid cell in degrees of latitude (about 1.6 km).
pub const CELL_DEG: f64 = 0.0145;

const E7: f64 = 1e7;

/// Unix seconds to seconds since 2026-01-01; `None` before then or past the range of a `u32`.
pub fn rel_time(unix: u64) -> Option<u32> {
    unix.checked_sub(EPOCH_2026).and_then(|d| u32::try_from(d).ok())
}

/// Seconds since 2026-01-01 to Unix seconds.
pub fn unix_time(rel: u32) -> u64 {
    EPOCH_2026 + rel as u64
}

/// What the sender's sharing was doing when it sent the record, so members see why updates stopped.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SenderState {
    Sharing,
    /// No new fix: `lat` holds the end of the pause (see [`Position::paused`]) and `lon` is 0.
    Paused,
    /// Sent only as a notice; `lat` and `lon` mean nothing.
    Off,
}

/// A position record body. Byte layout (14 bytes): lat (i32 BE), lon (i32 BE), t (u32 BE), flags, hops.
///
/// The flags byte: bits 0-3 accuracy class, bit 4 precision (1 = Approximate), bits 5-6 state (0 sharing, 1 paused, 2 off), bit 7
/// reserved and zero.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Position {
    /// Degrees x 1e7. For [`SenderState::Paused`], the end of the pause instead (see [`Position::pause_until`]).
    pub lat: i32,
    /// Degrees x 1e7.
    pub lon: i32,
    /// Seconds since 2026-01-01 UTC when the fix was taken, or the notice was made.
    pub t: u32,
    /// Ordering time in Unix milliseconds for a change that must supersede a record with a later or equal fix time.
    /// Zero is the legacy format. This never determines the age of a fix.
    pub order: u64,
    /// 0 to 15; 0 is unknown.
    pub accuracy: u8,
    pub precision: Precision,
    pub state: SenderState,
    /// Hops this record has travelled; 0 for the sender's own.
    pub hops: u8,
}

/// Why bytes are not a position.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PositionError {
    ReservedBit,
    BadState,
    OutOfRange,
}

impl Position {
    /// The sender's own fix. `lat` and `lon` are as shared (already snapped when Approximate).
    pub fn sharing(lat: i32, lon: i32, t: u32, accuracy: u8, precision: Precision) -> Self {
        Self { lat, lon, t, order: 0, accuracy: accuracy.min(15), precision, state: SenderState::Sharing, hops: 0 }
    }

    /// A "paused" record made at `t`. `until` is Unix seconds, or `u64::MAX` for until turned back on.
    pub fn paused(t: u32, until: u64) -> Self {
        let rel = match until {
            u64::MAX => u32::MAX, // no end
            u => u.checked_sub(EPOCH_2026).map_or(0, |d| d.min(u32::MAX as u64 - 1) as u32),
        };
        Self { lat: rel as i32, lon: 0, t, order: 0, accuracy: 0, precision: Precision::Approx, state: SenderState::Paused, hops: 0 }
    }

    /// A notice that sharing is off.
    pub fn off(t: u32) -> Self {
        Self { lat: 0, lon: 0, t, order: 0, accuracy: 0, precision: Precision::Approx, state: SenderState::Off, hops: 0 }
    }

    /// For a paused record, when the pause ends (Unix seconds; `u64::MAX` is until turned back on).
    pub fn pause_until(&self) -> Option<u64> {
        (self.state == SenderState::Paused).then(|| match self.lat as u32 {
            u32::MAX => u64::MAX,
            r => unix_time(r),
        })
    }

    /// The location, for a record that has one.
    pub fn fix(&self) -> Option<(i32, i32)> {
        (self.state == SenderState::Sharing).then_some((self.lat, self.lon))
    }

    pub(crate) fn ordering_time(&self) -> u64 {
        self.order.max(unix_time(self.t) * 1000)
    }

    pub(crate) fn privacy_rank(&self) -> u8 {
        match self.state {
            SenderState::Off => 3,
            SenderState::Paused => 2,
            SenderState::Sharing => u8::from(self.precision == Precision::Approx),
        }
    }

    pub fn to_bytes(&self) -> [u8; POSITION_LEN] {
        let mut b = [0u8; POSITION_LEN];
        b[0..4].copy_from_slice(&self.lat.to_be_bytes());
        b[4..8].copy_from_slice(&self.lon.to_be_bytes());
        b[8..12].copy_from_slice(&self.t.to_be_bytes());
        let state = match self.state {
            SenderState::Sharing => 0,
            SenderState::Paused => 1,
            SenderState::Off => 2,
        };
        b[12] = (self.accuracy & 0x0f) | ((self.precision == Precision::Approx) as u8) << 4 | state << 5;
        b[13] = self.hops;
        b
    }

    pub fn from_bytes(b: &[u8; POSITION_LEN]) -> Result<Self, PositionError> {
        let lat = i32::from_be_bytes(b[0..4].try_into().unwrap());
        let lon = i32::from_be_bytes(b[4..8].try_into().unwrap());
        let t = u32::from_be_bytes(b[8..12].try_into().unwrap());
        let f = b[12];
        if f & 0x80 != 0 {
            return Err(PositionError::ReservedBit);
        }
        let state = match (f >> 5) & 3 {
            0 => SenderState::Sharing,
            1 => SenderState::Paused,
            2 => SenderState::Off,
            _ => return Err(PositionError::BadState),
        };
        if state == SenderState::Sharing && (lat.unsigned_abs() > 900_000_000 || lon.unsigned_abs() > 1_800_000_000) {
            return Err(PositionError::OutOfRange);
        }
        let precision = if f & 0x10 != 0 { Precision::Approx } else { Precision::Exact };
        Ok(Self { lat, lon, t, order: 0, accuracy: f & 0x0f, precision, state, hops: b[13] })
    }
}

/// The accuracy class of an accuracy in metres: 0 is unknown (zero, negative or not a number), 1 is up to 5 m, and each class up to 15
/// doubles the one before (class `c` reaches `5 x 2^(c-1)` m, 81.9 km at 15).
pub fn accuracy_class(metres: f64) -> u8 {
    if metres.is_nan() || metres <= 0.0 {
        return 0;
    }
    let mut c = 1u8;
    while c < 15 && metres > accuracy_m(c) {
        c += 1;
    }
    c
}

/// The most metres a class stands for (the upper end of its range); 0 for the unknown class.
pub fn accuracy_m(class: u8) -> f64 {
    match class.min(15) {
        0 => 0.0,
        c => 5.0 * f64::from(1u32 << (c - 1)),
    }
}

/// The class an Approximate position carries at least: its grid cell is about 1.6 km across, so no better is claimed.
pub fn approx_floor_class() -> u8 {
    accuracy_class(CELL_DEG * 111_320.0)
}

/// The grid cell (row, column) holding a point.
pub fn cell(lat: i32, lon: i32) -> (i32, i32) {
    let row = (lat as f64 / E7 / CELL_DEG).floor();
    let (_, step) = row_geometry(row as i32);
    let col = (lon as f64 / E7 / step).floor();
    (row as i32, col as i32)
}

/// The latitude of a row's centre in degrees and the width of its cells in degrees of longitude. The row's own latitude is used
/// (not the point's), so every point of a cell gives the same answer.
fn row_geometry(row: i32) -> (f64, f64) {
    let centre = (row as f64 + 0.5) * CELL_DEG;
    (centre, CELL_DEG / centre.to_radians().cos().max(0.01))
}

/// The centre of the grid cell holding a point, in 1e-7 degrees.
pub fn snap(lat: i32, lon: i32) -> (i32, i32) {
    let (row, col) = cell(lat, lon);
    let (clat, step) = row_geometry(row);
    let clon = (col as f64 + 0.5) * step;
    ((clat * E7).round().clamp(-900_000_000.0, 900_000_000.0) as i32, (clon * E7).round().clamp(-1_800_000_000.0, 1_800_000_000.0) as i32)
}

/// Distance between two points in metres (haversine).
pub fn distance_m(a: (i32, i32), b: (i32, i32)) -> f64 {
    let (la1, lo1, la2, lo2) = ((a.0 as f64 / E7).to_radians(), (a.1 as f64 / E7).to_radians(), (b.0 as f64 / E7).to_radians(), (b.1 as f64 / E7).to_radians());
    let h = ((la2 - la1) / 2.0).sin().powi(2) + la1.cos() * la2.cos() * ((lo2 - lo1) / 2.0).sin().powi(2);
    2.0 * 6_371_000.0 * h.sqrt().asin()
}

/// A fix from the phone, in 1e-7 degrees.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Fix {
    pub lat: i32,
    pub lon: i32,
    pub accuracy: u8,
}

/// What the device last sent of its own position.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LastSent {
    /// When the send was attempted, in Unix seconds.
    pub at: u64,
    /// The timestamp on the wire (fix time for a shared position).
    pub t: u32,
    pub order: u64,
    /// An older peer may still have an exact pin for this reading.
    pub legacy_hides_exact: bool,
    /// As sent: snapped when Approximate.
    pub lat: i32,
    pub lon: i32,
    pub accuracy: u8,
    pub precision: Precision,
    pub state: SenderState,
}

/// Whether a new fix makes the own position due at `now` (Unix seconds), ignoring the share state.
///
/// Due when it has moved at least 100 m (Approximate: changed grid cell) and at least 30 s have passed since the last send, or
/// 15 min have passed with no send. Nothing sent yet, a change of precision, or a last send that was an Off notice is due at once.
pub fn fix_due(last: Option<&LastSent>, fix: &Fix, precision: Precision, now: u64) -> bool {
    let Some(l) = last else { return true };
    // A choice to resume sharing or change its precision takes effect without the movement interval.
    if l.state != SenderState::Sharing || l.precision != precision {
        return true;
    }
    let age = now.saturating_sub(l.at);
    if age >= HEARTBEAT_S {
        return true;
    }
    let moved = if precision == Precision::Approx {
        cell(l.lat, l.lon) != cell(fix.lat, fix.lon)
    } else {
        distance_m((l.lat, l.lon), (fix.lat, fix.lon)) >= MOVE_M
    };
    moved && age >= MIN_GAP_S
}

/// The own record to send at `now` (Unix seconds), or `None` if nothing is due.
///
/// - Off: nothing (the one Off notice is made by [`crate::beat::Beat::run`], which knows what was sent before).
/// - Paused: a record with state Paused (no fix, the end of the pause) on the heartbeat, and at once when the state has just changed
///   from sharing, so members see "Paused until ..." instead of a stale position.
/// - Sharing: the fix (snapped when Approximate) if [`fix_due`].
pub fn own_record(share: ShareState, fix: Option<(Fix, u64)>, precision: Precision, last: Option<&LastSent>, now: u64) -> Option<Position> {
    let t = rel_time(now)?;
    match share {
        ShareState::Off => None,
        ShareState::Paused { until } => {
            let paused = Position::paused(t, until);
            let due = match last {
                None => true,
                Some(l) => l.state != SenderState::Paused || l.lat != paused.lat || now.saturating_sub(l.at) >= HEARTBEAT_S,
            };
            due.then_some(paused)
        }
        ShareState::Sharing => {
            let (fix, taken) = fix?;
            if !fix_due(last, &fix, precision, now) {
                return None;
            }
            let (lat, lon) = if precision == Precision::Approx { snap(fix.lat, fix.lon) } else { (fix.lat, fix.lon) };
            Some(Position::sharing(lat, lon, rel_time(taken)?, fix.accuracy, precision))
        }
    }
}

impl LastSent {
    /// Notes that `p` was sent at `now` (Unix seconds).
    pub fn of(p: &Position, now: u64) -> Self {
        Self { at: now, t: p.t, order: p.order, legacy_hides_exact: false, lat: p.lat, lon: p.lon, accuracy: p.accuracy, precision: p.precision, state: p.state }
    }

    pub(crate) fn record(self) -> Position {
        Position { lat: self.lat, lon: self.lon, t: self.t, order: self.order, accuracy: self.accuracy, precision: self.precision, state: self.state, hops: 0 }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fix(lat: f64, lon: f64) -> Fix {
        Fix { lat: (lat * E7) as i32, lon: (lon * E7) as i32, accuracy: 5 }
    }

    #[test]
    fn round_trip_and_state_bits() {
        for (state, prec, acc, hops) in [
            (SenderState::Sharing, Precision::Exact, 0, 0),
            (SenderState::Sharing, Precision::Approx, 15, 7),
            (SenderState::Paused, Precision::Approx, 3, 200),
            (SenderState::Off, Precision::Exact, 9, 255),
        ] {
            let p = Position { lat: -432_000_000, lon: 1_160_000_000, t: 12345, order: 0, accuracy: acc, precision: prec, state, hops };
            let b = p.to_bytes();
            assert_eq!(b.len(), 14);
            assert_eq!(Position::from_bytes(&b), Ok(p));
        }
        let p = Position { lat: 1, lon: 2, t: 3, order: 0, accuracy: 0b1010, precision: Precision::Approx, state: SenderState::Paused, hops: 4 };
        assert_eq!(p.to_bytes()[12], 0b0011_1010);
        let mut b = p.to_bytes();
        b[12] |= 0x80;
        assert_eq!(Position::from_bytes(&b), Err(PositionError::ReservedBit));
        b[12] = 3 << 5;
        assert_eq!(Position::from_bytes(&b), Err(PositionError::BadState));
        let mut bad = Position::sharing(0, 0, 1, 1, Precision::Exact).to_bytes();
        bad[0..4].copy_from_slice(&900_000_001i32.to_be_bytes());
        assert_eq!(Position::from_bytes(&bad), Err(PositionError::OutOfRange));
    }

    #[test]
    fn accuracy_classes_double_and_approx_never_claims_better_than_the_cell() {
        assert_eq!([accuracy_class(0.0), accuracy_class(-3.0), accuracy_class(f64::NAN)], [0, 0, 0]);
        assert_eq!([accuracy_class(1.0), accuracy_class(5.0), accuracy_class(5.1), accuracy_class(10.0), accuracy_class(11.0)], [1, 1, 2, 2, 3]);
        assert_eq!(accuracy_class(1e9), 15);
        for c in 1..=15u8 {
            assert_eq!(accuracy_class(accuracy_m(c)), c);
        }
        assert!(accuracy_m(approx_floor_class()) >= CELL_DEG * 111_320.0);
        assert!(accuracy_m(approx_floor_class() - 1) < CELL_DEG * 111_320.0);
    }

    #[test]
    fn pause_end_is_carried() {
        let until = EPOCH_2026 + 5000;
        let p = Position::paused(10, until);
        assert_eq!(p.pause_until(), Some(until));
        assert_eq!(Position::from_bytes(&p.to_bytes()).unwrap().pause_until(), Some(until));
        assert_eq!(Position::paused(10, u64::MAX).pause_until(), Some(u64::MAX));
        assert_eq!(Position::sharing(0, 0, 1, 1, Precision::Exact).pause_until(), None);
        assert_eq!(Position::paused(10, until).fix(), None);
    }

    #[test]
    fn times() {
        assert_eq!(rel_time(EPOCH_2026), Some(0));
        assert_eq!(rel_time(EPOCH_2026 - 1), None);
        assert_eq!(unix_time(60), EPOCH_2026 + 60);
        assert_eq!(rel_time(EPOCH_2026 + u32::MAX as u64 + 1), None);
    }

    #[test]
    fn grid_is_stable_and_never_finer_than_a_cell() {
        for (lat, lon) in [(43.6, -116.2), (0.001, 0.001), (-33.9, 151.2), (64.8, -147.7), (-0.001, -0.001), (89.9, 179.9)] {
            let f = fix(lat, lon);
            let s = snap(f.lat, f.lon);
            // Snapping a snapped point gives the same point, and the same cell.
            assert_eq!(snap(s.0, s.1), s);
            assert_eq!(cell(s.0, s.1), cell(f.lat, f.lon));
            // The point is within half a cell (plus rounding) of the centre.
            let half = CELL_DEG / 2.0 * E7 + 2.0;
            assert!(((f.lat - s.0) as f64).abs() <= half, "lat {lat}");
            let (_, step) = row_geometry(cell(f.lat, f.lon).0);
            assert!(((f.lon - s.1) as f64).abs() <= step / 2.0 * E7 + 2.0, "lon {lon}");
        }
        // Many points in one cell all snap to one point; a neighbouring cell snaps elsewhere.
        let base = fix(43.6005, -116.2005);
        let c = snap(base.lat, base.lon);
        let (row, col) = cell(base.lat, base.lon);
        let (_, step) = row_geometry(row);
        let mut seen = std::collections::HashSet::new();
        for i in 0..200 {
            let la = (((row as f64) + (i as f64 + 0.5) / 200.0) * CELL_DEG * E7) as i32;
            let lo = (((col as f64) + ((i * 7 % 200) as f64 + 0.5) / 200.0) * step * E7) as i32;
            seen.insert(snap(la, lo));
        }
        assert_eq!(seen.len(), 1);
        assert!(seen.contains(&c));
        let next = snap(base.lat + (CELL_DEG * E7) as i32, base.lon);
        assert_ne!(next, c);
        // A cell is about 1.6 km on a side.
        let h = distance_m(c, (c.0 + (CELL_DEG * E7) as i32, c.1));
        assert!((1500.0..1700.0).contains(&h), "{h}");
        let w = distance_m(c, (c.0, c.1 + (step * E7) as i32));
        assert!((1100.0..1700.0).contains(&w), "{w}");
        // Two fixes 50 m apart in one cell are one position; the grid never reports a finer place than the cell.
        assert_eq!(snap(base.lat, base.lon), snap(base.lat + 400, base.lon));
    }

    #[test]
    fn send_rule_exact() {
        let t0 = EPOCH_2026 + 1000;
        let a = fix(43.6, -116.2);
        let last = LastSent::of(&Position::sharing(a.lat, a.lon, rel_time(t0).unwrap(), a.accuracy, Precision::Exact), t0);
        let m150 = fix(43.6 + 150.0 / 111_000.0, -116.2);
        let m50 = fix(43.6 + 50.0 / 111_000.0, -116.2);
        let ex = Precision::Exact;
        // Moved 150 m: not before 30 s, due at 30 s.
        assert!(!fix_due(Some(&last), &m150, ex, t0 + 29));
        assert!(fix_due(Some(&last), &m150, ex, t0 + 30));
        // Moved 50 m: not due until the heartbeat.
        assert!(!fix_due(Some(&last), &m50, ex, t0 + 60));
        assert!(!fix_due(Some(&last), &m50, ex, t0 + 899));
        assert!(fix_due(Some(&last), &m50, ex, t0 + 900));
        // After an Off notice sharing turned on again is due at once (no 30 s wait), at any precision.
        let off = LastSent { state: SenderState::Off, ..last };
        assert!(fix_due(Some(&off), &a, ex, t0 + 1));
        assert!(fix_due(Some(&off), &a, Precision::Approx, t0 + 1));
        // Not moved at all: also the heartbeat.
        assert!(!fix_due(Some(&last), &a, ex, t0 + 600));
        assert!(fix_due(Some(&last), &a, ex, t0 + 900));
        // Nothing sent yet.
        assert!(fix_due(None, &a, ex, t0));
        // Exactly about 100 m.
        let m101 = fix(43.6 + 101.0 / 111_195.0, -116.2);
        let m99 = fix(43.6 + 99.0 / 111_195.0, -116.2);
        assert!(fix_due(Some(&last), &m101, ex, t0 + 31));
        assert!(!fix_due(Some(&last), &m99, ex, t0 + 31));
    }

    #[test]
    fn send_rule_approx_uses_the_cell() {
        let t0 = EPOCH_2026 + 1000;
        let ap = Precision::Approx;
        let c = snap(fix(43.6005, -116.2005).lat, fix(43.6005, -116.2005).lon);
        let a = Fix { lat: c.0, lon: c.1, accuracy: 5 };
        let (sl, so) = c;
        let last = LastSent::of(&Position::sharing(sl, so, rel_time(t0).unwrap(), a.accuracy, ap), t0);
        // 300 m away but in the same cell: not due before the heartbeat.
        let near = Fix { lat: c.0 + 27_000, lon: c.1, accuracy: 5 };
        assert_eq!(cell(near.lat, near.lon), cell(a.lat, a.lon));
        assert!(!fix_due(Some(&last), &near, ap, t0 + 120));
        assert!(fix_due(Some(&last), &near, ap, t0 + 900));
        // Next cell north (even a short step across the line): due after 30 s, not before.
        let far = Fix { lat: c.0 + 145_000, lon: c.1, accuracy: 5 };
        assert_ne!(cell(far.lat, far.lon), cell(a.lat, a.lon));
        assert!(!fix_due(Some(&last), &far, ap, t0 + 10));
        assert!(fix_due(Some(&last), &far, ap, t0 + 30));
        assert!(fix_due(Some(&last), &near, Precision::Exact, t0));
    }

    #[test]
    fn own_record_by_state() {
        let now = EPOCH_2026 + 5000;
        let f = fix(43.6, -116.2);
        // Off: nothing, ever.
        assert!(own_record(ShareState::Off, Some((f, now)), Precision::Exact, None, now).is_none());
        // Sharing without a fix: nothing.
        assert!(own_record(ShareState::Sharing, None, Precision::Exact, None, now).is_none());
        // Sharing: the fix, snapped when Approximate, exact otherwise.
        let p = own_record(ShareState::Sharing, Some((f, now)), Precision::Exact, None, now).unwrap();
        assert_eq!((p.lat, p.lon, p.state, p.hops, p.t), (f.lat, f.lon, SenderState::Sharing, 0, 5000));
        let p = own_record(ShareState::Sharing, Some((f, now)), Precision::Approx, None, now).unwrap();
        assert_eq!((p.lat, p.lon), snap(f.lat, f.lon));
        // Paused: a Paused record, then silence until the heartbeat, no fix inside.
        let until = now + 3600;
        let p = own_record(ShareState::Paused { until }, Some((f, now)), Precision::Exact, None, now).unwrap();
        assert_eq!(p.state, SenderState::Paused);
        assert_eq!(p.pause_until(), Some(until));
        assert_eq!(p.fix(), None);
        let last = LastSent::of(&p, now);
        assert!(own_record(ShareState::Paused { until }, Some((f, now)), Precision::Exact, Some(&last), now + 899).is_none());
        assert!(own_record(ShareState::Paused { until }, Some((f, now)), Precision::Exact, Some(&last), now + 900).is_some());
        // Pausing right after a fix is told at once; resuming sends the fix at once (after the gap).
        let sent = LastSent::of(&Position::sharing(f.lat, f.lon, 1, 1, Precision::Exact), now - 40);
        assert!(own_record(ShareState::Paused { until }, None, Precision::Exact, Some(&sent), now).is_some());
        assert!(own_record(ShareState::Sharing, Some((f, now)), Precision::Exact, Some(&last), now + 31).is_some());
        // Stopped until turned back on.
        let p = own_record(ShareState::Paused { until: u64::MAX }, None, Precision::Exact, None, now).unwrap();
        assert_eq!(p.pause_until(), Some(u64::MAX));
    }
}
