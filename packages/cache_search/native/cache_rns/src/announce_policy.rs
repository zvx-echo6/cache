//! Local scheduling only. Coordinates never become announce data. These limits bound requested
//! application work; the existing interface/PRNS policies still own actual airtime and delivery.
use std::collections::HashMap;
use std::time::{Duration, Instant};

use personal_rns::interfaces::InterfaceId;
use personal_rns::prelude::DestinationHash;

const ROUTINE: Duration = Duration::from_secs(6 * 60 * 60);
const MOVEMENT_MIN: Duration = Duration::from_secs(5 * 60);
const FRESH: Duration = Duration::from_secs(120);

#[derive(Clone, Copy, Debug)]
pub struct LocationFix {
    pub lat: f64,
    pub lon: f64,
    pub accuracy_m: f64,
    pub at_ms: u64,
}

impl LocationFix {
    pub fn valid(self, wall_ms: u64) -> bool {
        self.lat.is_finite()
            && self.lon.is_finite()
            && self.lat.abs() <= 90.0
            && self.lon.abs() <= 180.0
            && self.accuracy_m.is_finite()
            && (0.0..=50.0).contains(&self.accuracy_m)
            && self.at_ms <= wall_ms
            && wall_ms - self.at_ms <= FRESH.as_millis() as u64
    }

    fn moved_from(self, old: Self) -> bool {
        let lat = (self.lat - old.lat).to_radians();
        let lon = (self.lon - old.lon).to_radians();
        let a = (lat / 2.0).sin().powi(2)
            + self.lat.to_radians().cos() * old.lat.to_radians().cos() * (lon / 2.0).sin().powi(2);
        let distance = 6_371_000.0 * 2.0 * a.clamp(0.0, 1.0).sqrt().asin();
        distance - self.accuracy_m - old.accuracy_m >= 100.0
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Carrier {
    Local,
    Constrained,
}

#[derive(Clone, Copy)]
pub struct ReadyInterface {
    pub id: InterfaceId,
    pub epoch: u64,
    pub carrier: Carrier,
}

struct Interface {
    epoch: u64,
    ready: bool,
    carrier: Carrier,
    last: Option<Instant>,
    routine: Instant,
    pending: Option<Instant>,
    anchor: Option<LocationFix>,
    movement_pending: bool,
}

struct Probe {
    due: Instant,
    last: Option<Instant>,
    failures: u32,
    in_flight: bool,
    version: u64,
    forced: bool,
}

/// Owned by MultiTransport, so replacing an RNS node does not reset the constrained-carrier budget.
#[derive(Default)]
pub struct Schedule {
    interfaces: HashMap<InterfaceId, Interface>,
    fix: Option<(LocationFix, Instant)>,
    last_rf_announce: Option<Instant>,
    last_probe: Option<Instant>,
    probes: HashMap<[u8; 16], Probe>,
    version: u64,
    path_ready: bool,
    path_constrained: bool,
    node: u64,
}

impl Schedule {
    pub fn location(&mut self, fix: Option<LocationFix>, now: Instant, wall_ms: u64) {
        self.fix = fix.filter(|f| f.valid(wall_ms)).map(|f| {
            (
                f,
                now + FRESH.saturating_sub(Duration::from_millis(wall_ms - f.at_ms)),
            )
        });
        if let Some((fresh, _)) = self.fix {
            for item in self.interfaces.values_mut() {
                item.anchor.get_or_insert(fresh);
            }
        }
    }

    /// Cancellation of the old node must release pending work without resetting traffic budgets.
    pub fn new_node(&mut self) -> u64 {
        self.node = self.node.wrapping_add(1);
        self.path_ready = false;
        self.path_constrained = false;
        for p in self.probes.values_mut() {
            self.version = self.version.wrapping_add(1);
            p.version = self.version;
            p.in_flight = false;
        }
        for i in self.interfaces.values_mut() {
            i.ready = false;
        }
        self.node
    }

    pub fn is_node(&self, node: u64) -> bool {
        self.node == node
    }

    fn fresh_fix(&self, now: Instant) -> Option<LocationFix> {
        self.fix
            .filter(|(_, until)| now <= *until)
            .map(|(fix, _)| fix)
    }

    /// Returns whether an actual usable member/attachment arrived. Absence and epoch changes
    /// matter; an already-connected supervisor is not evidence of a new member.
    pub fn observe(&mut self, ready: &[ReadyInterface], now: Instant, jitter_ms: u64) -> bool {
        for (id, interface) in &mut self.interfaces {
            if !ready.iter().any(|r| r.id == *id) {
                interface.ready = false;
            }
        }
        let mut changed = false;
        for sample in ready {
            let item = self.interfaces.entry(sample.id).or_insert(Interface {
                epoch: sample.epoch,
                ready: false,
                carrier: sample.carrier,
                last: None,
                routine: now,
                pending: None,
                anchor: None,
                movement_pending: false,
            });
            if !item.ready || item.epoch != sample.epoch {
                item.pending = Some(now + Duration::from_millis(jitter_ms % 2_001));
                item.movement_pending = false;
                changed = true;
            }
            item.ready = true;
            item.epoch = sample.epoch;
            item.carrier = sample.carrier;
        }
        // Bound inactive metadata; retain recent cooldowns while members flap.
        self.interfaces.retain(|_, i| {
            i.ready
                || i.last
                    .is_some_and(|last| now.duration_since(last) < ROUTINE)
        });
        self.path_ready = !ready.is_empty();
        self.path_constrained = ready.iter().any(|i| i.carrier == Carrier::Constrained);
        if changed {
            for probe in self.probes.values_mut() {
                probe.due = now;
            }
        }
        changed
    }

    pub fn path_context(&mut self, usable: bool, constrained: bool) {
        self.path_ready = usable;
        self.path_constrained = constrained;
    }

    pub fn due(&mut self, now: Instant, jitter_ms: u64) -> Vec<InterfaceId> {
        let fix = self.fresh_fix(now);
        let mut local = Vec::new();
        let mut constrained = Vec::new();
        for (id, i) in &mut self.interfaces {
            if !i.ready {
                continue;
            }
            if i.movement_pending && fix.is_none() {
                i.pending = None;
                i.movement_pending = false;
            }
            if i.pending.is_none() {
                if now >= i.routine {
                    i.pending = Some(now);
                } else if fix.zip(i.anchor).is_some_and(|(f, old)| f.moved_from(old)) {
                    let due = i.last.map_or(now, |last| last + MOVEMENT_MIN).max(now);
                    i.pending = Some(due + Duration::from_millis(jitter_ms % 5_001));
                    i.movement_pending = true;
                }
            }
            if let Some(due) = i.pending.filter(|due| *due <= now) {
                match i.carrier {
                    Carrier::Local => local.push(*id),
                    Carrier::Constrained => constrained.push((due, i.last, *id)),
                }
            }
        }
        if !self
            .last_rf_announce
            .is_some_and(|last| now.duration_since(last) < MOVEMENT_MIN)
        {
            if let Some((_, _, id)) = constrained.into_iter().min() {
                local.push(id);
            }
        }
        local.sort();
        local
    }

    /// API acceptance is not physical transmission. A rejected submission retains its pending reason.
    pub fn announced(&mut self, id: InterfaceId, now: Instant, accepted: bool, jitter_ms: u64) {
        let fix = self.fresh_fix(now);
        if let Some(i) = self.interfaces.get_mut(&id) {
            if accepted {
                i.last = Some(now);
                i.anchor = fix;
                i.routine = now + ROUTINE + Duration::from_millis(jitter_ms % 300_001);
                i.pending = None;
                i.movement_pending = false;
                if i.carrier == Carrier::Constrained {
                    self.last_rf_announce = Some(now);
                }
            } else {
                i.pending = Some(now + Duration::from_secs(5));
            }
        }
    }

    pub fn wake(&mut self, now: Instant) {
        for i in self.interfaces.values_mut().filter(|i| i.ready) {
            i.pending = Some(i.pending.map_or(now, |pending| pending.min(now)));
            i.movement_pending = false;
        }
    }

    fn probe_budget_ready(&self, now: Instant) -> bool {
        let floor = if self.path_constrained {
            MOVEMENT_MIN
        } else {
            Duration::from_secs(5)
        };
        self.path_ready
            && !self
                .last_probe
                .is_some_and(|last| now.duration_since(last) < floor)
    }

    /// Entry/recovery work interrupts routine sleep only when the shared budget admits it.
    pub(crate) fn refresh_due(&self, now: Instant) -> bool {
        self.probe_budget_ready(now)
            && self.probes.values().any(|p| p.forced && !p.in_flight && p.due <= now)
    }

    /// Select one missing, bound destination fairly. A request still in flight is never selected again.
    pub fn probe(
        &mut self,
        missing: &[DestinationHash],
        now: Instant,
    ) -> Option<(DestinationHash, u64)> {
        if !self.path_ready {
            return None;
        }
        self.probes.retain(|dest, p| {
            p.in_flight || p.forced || missing.iter().any(|d| d.as_bytes() == dest)
        });
        for dest in missing {
            self.probes.entry(*dest.as_bytes()).or_insert(Probe {
                due: now,
                last: None,
                failures: 0,
                in_flight: false,
                version: 0,
                forced: false,
            });
        }
        if !self.probe_budget_ready(now) {
            return None;
        }
        let dest = self
            .probes
            .iter()
            .filter(|(d, p)| {
                (missing.iter().any(|dest| dest.as_bytes() == *d) || p.forced)
                    && !p.in_flight
                    && p.due <= now
            })
            .min_by_key(|(d, p)| (p.last, **d))
            .map(|(d, _)| *d)?;
        let p = self.probes.get_mut(&dest).unwrap();
        self.version = self.version.wrapping_add(1);
        p.version = self.version;
        p.in_flight = true;
        p.last = Some(now);
        self.last_probe = Some(now);
        Some((DestinationHash::new(dest), p.version))
    }

    pub fn refresh_paths(&mut self, destinations: &[DestinationHash], now: Instant) {
        for dest in destinations {
            let p = self.probes.entry(*dest.as_bytes()).or_insert(Probe {
                due: now,
                last: None,
                failures: 0,
                in_flight: false,
                version: 0,
                forced: false,
            });
            p.forced = true;
            p.due = now;
        }
    }

    pub fn probed(&mut self, dest: DestinationHash, version: u64, now: Instant, success: bool) {
        if !self
            .probes
            .get(dest.as_bytes())
            .is_some_and(|p| p.version == version)
        {
            return;
        }
        if success {
            self.probes.remove(dest.as_bytes());
            return;
        }
        if let Some(p) = self.probes.get_mut(dest.as_bytes()) {
            p.in_flight = false;
            p.forced = false;
            let seconds = 5_u64
                .saturating_mul(1_u64 << p.failures.min(13))
                .min(21_600);
            p.failures = p.failures.saturating_add(1);
            p.due = now + Duration::from_secs(seconds);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use personal_rns::interfaces::InterfaceKind;
    fn ready(carrier: Carrier) -> ReadyInterface {
        ReadyInterface {
            id: InterfaceId::from_channel_tag(InterfaceKind::BluetoothPeer, b"fixture"),
            epoch: 1,
            carrier,
        }
    }
    fn fix(lat: f64) -> LocationFix {
        LocationFix {
            lat,
            lon: 0.0,
            accuracy_m: 5.0,
            at_ms: 1_000,
        }
    }

    #[test]
    fn stationary_and_no_gps_wait_six_hours_after_startup() {
        for carrier in [Carrier::Local, Carrier::Constrained] {
            let now = Instant::now();
            let mut s = Schedule::default();
            let r = ready(carrier);
            s.observe(&[r], now, 0);
            assert_eq!(s.due(now, 0), [r.id]);
            s.announced(r.id, now, true, 0);
            assert!(s
                .due(now + ROUTINE - Duration::from_millis(1), 0)
                .is_empty());
            assert_eq!(s.due(now + ROUTINE, 0), [r.id]);
        }
    }

    #[test]
    fn displacement_uses_last_accepted_fix_and_cooldown_not_jitter_travel() {
        let now = Instant::now();
        let mut s = Schedule::default();
        let r = ready(Carrier::Local);
        s.location(Some(fix(0.0)), now, 1_000);
        s.observe(&[r], now, 0);
        s.announced(r.id, now, true, 0);
        for lat in [0.0001, -0.0001, 0.0003, -0.0003] {
            s.location(Some(fix(lat)), now, 1_000);
            assert!(s.due(now, 0).is_empty());
        }
        s.location(Some(fix(0.002)), now + MOVEMENT_MIN, 1_000);
        assert_eq!(s.due(now + MOVEMENT_MIN, 0), [r.id]);
        s.announced(r.id, now + MOVEMENT_MIN, true, 0);
        s.location(Some(fix(0.004)), now + MOVEMENT_MIN, 1_000);
        assert!(s.due(now + MOVEMENT_MIN, 0).is_empty());
        s.location(Some(fix(0.004)), now + MOVEMENT_MIN * 2, 1_000);
        assert_eq!(s.due(now + MOVEMENT_MIN * 2, 0), [r.id]);
    }

    #[test]
    fn invalid_and_expired_positions_never_drive_movement() {
        assert!(!LocationFix {
            accuracy_m: 51.0,
            ..fix(0.0)
        }
        .valid(1_000));
        assert!(!fix(f64::NAN).valid(1_000));
        assert!(!fix(91.0).valid(1_000));
        assert!(!fix(0.0).valid(999));
        assert!(!fix(0.0).valid(121_001));
        let now = Instant::now();
        let mut s = Schedule::default();
        let r = ready(Carrier::Local);
        s.location(Some(fix(0.0)), now, 1_000);
        s.observe(&[r], now, 0);
        s.announced(r.id, now, true, 0);
        s.location(Some(fix(0.1)), now, 1_000);
        assert!(s.due(now + FRESH + Duration::from_secs(1), 0).is_empty());
    }

    #[test]
    fn new_epoch_recovery_and_failed_submission_coalesce() {
        let now = Instant::now();
        let mut s = Schedule::default();
        let mut r = ready(Carrier::Local);
        assert!(s.observe(&[r], now, 0));
        s.announced(r.id, now, true, 0);
        assert!(!s.observe(&[r], now, 0));
        assert!(s.due(now, 0).is_empty());
        r.epoch += 1;
        assert!(s.observe(&[r], now, 0));
        s.announced(r.id, now, false, 0);
        assert!(s.due(now, 0).is_empty());
        let recovered = now + Duration::from_secs(1);
        s.wake(recovered);
        assert_eq!(s.due(recovered, 0), [r.id]);
    }

    #[test]
    fn constrained_budget_survives_attachment_replacement_and_flapping() {
        let now = Instant::now();
        let mut s = Schedule::default();
        let mut r = ready(Carrier::Constrained);
        s.observe(&[r], now, 0);
        s.announced(r.id, now, true, 0);
        s.observe(&[], now, 0);
        r.epoch += 1;
        s.observe(&[r], now, 0);
        s.wake(now);
        assert!(s
            .due(now + MOVEMENT_MIN - Duration::from_millis(1), 0)
            .is_empty());
        assert_eq!(s.due(now + MOVEMENT_MIN, 0), [r.id]);
    }

    #[test]
    fn path_probes_are_fair_single_inflight_and_globally_bounded() {
        let now = Instant::now();
        let mut s = Schedule::default();
        s.observe(&[ready(Carrier::Constrained)], now, 0);
        let a = DestinationHash::new([1; 16]);
        let b = DestinationHash::new([2; 16]);
        assert_eq!(s.probe(&[a, b], now).map(|x| x.0), Some(a));
        assert_eq!(
            s.probe(&[a, b], now + Duration::from_secs(5)).map(|x| x.0),
            None
        );
        assert_eq!(s.probe(&[a, b], now + MOVEMENT_MIN).map(|x| x.0), Some(b));
        assert_eq!(s.probe(&[a, b], now + MOVEMENT_MIN * 2).map(|x| x.0), None);
        s.probed(a, 1, now + MOVEMENT_MIN * 2, false);
        assert_eq!(
            s.probe(&[a, b], now + MOVEMENT_MIN * 2 + Duration::from_secs(5))
                .map(|x| x.0),
            Some(a)
        );
    }

    #[test]
    fn local_probe_backoff_and_jitter_are_bounded() {
        let now = Instant::now();
        let mut s = Schedule::default();
        let a = DestinationHash::new([1; 16]);
        s.observe(&[ready(Carrier::Local)], now, 0);
        assert_eq!(s.probe(&[a], now).map(|x| x.0), Some(a));
        s.probed(a, 1, now, false);
        assert_eq!(
            s.probe(&[a], now + Duration::from_secs(4)).map(|x| x.0),
            None
        );
        assert_eq!(
            s.probe(&[a], now + Duration::from_secs(5)).map(|x| x.0),
            Some(a)
        );
        s.probed(a, 2, now + Duration::from_secs(5), false);
        assert_eq!(
            s.probe(&[a], now + Duration::from_secs(10)).map(|x| x.0),
            None
        );
        assert_eq!(
            s.probe(&[a], now + Duration::from_secs(15)).map(|x| x.0),
            Some(a)
        );
        let mut s = Schedule::default();
        let r = ready(Carrier::Local);
        s.observe(&[r], now, 2_000);
        assert!(s.due(now, 0).is_empty());
        assert_eq!(s.due(now + Duration::from_secs(2), 0), [r.id]);
    }
    #[test]
    fn restart_preserves_budget_and_fences_an_old_completion() {
        let now = Instant::now();
        let mut s = Schedule::default();
        let r = ready(Carrier::Constrained);
        s.observe(&[r], now, 0);
        s.announced(r.id, now, true, 0);
        let a = DestinationHash::new([1; 16]);
        let (_, old) = s.probe(&[a], now).unwrap();
        s.new_node();
        s.observe(&[r], now, 0);
        assert!(s.due(now, 0).is_empty());
        let (_, new) = s.probe(&[a], now + MOVEMENT_MIN).unwrap();
        s.probed(a, old, now + MOVEMENT_MIN, true);
        assert!(
            s.probe(&[a], now + MOVEMENT_MIN * 2).is_none(),
            "old success cannot clear newer in-flight work"
        );
        s.probed(a, new, now + MOVEMENT_MIN * 2, false);
        assert!(s
            .probe(&[a], now + MOVEMENT_MIN * 2 + Duration::from_secs(5))
            .is_some());
    }

    #[test]
    fn quality_uncertainty_and_unknown_cancel_a_pending_movement() {
        let now = Instant::now();
        let mut s = Schedule::default();
        let r = ready(Carrier::Local);
        s.location(
            Some(LocationFix {
                accuracy_m: 50.0,
                ..fix(0.0)
            }),
            now,
            1_000,
        );
        s.observe(&[r], now, 0);
        s.announced(r.id, now, true, 0);
        s.location(
            Some(LocationFix {
                accuracy_m: 50.0,
                ..fix(0.001)
            }),
            now,
            1_000,
        );
        assert!(
            s.due(now, 0).is_empty(),
            "uncertainty disks do not establish 100m displacement"
        );
        s.location(Some(fix(0.1)), now, 1_000);
        assert!(s.due(now, 0).is_empty());
        s.location(None, now, 1_000);
        assert!(s.due(now + MOVEMENT_MIN, 0).is_empty());
    }

    #[test]
    fn extended_offline_backoff_is_capped_and_forced_entry_refresh_uses_same_floor() {
        let now = Instant::now();
        let mut s = Schedule::default();
        s.observe(&[ready(Carrier::Constrained)], now, 0);
        let a = DestinationHash::new([1; 16]);
        s.refresh_paths(&[a], now);
        let (_, v) = s.probe(&[], now).unwrap();
        s.probed(a, v, now, false);
        s.refresh_paths(&[a], now + Duration::from_secs(1));
        assert!(s.probe(&[], now + Duration::from_secs(1)).is_none());
        let p = s.probes.get_mut(a.as_bytes()).unwrap();
        p.failures = 100;
        s.probed(a, v, now, false);
        assert_eq!(s.probes[a.as_bytes()].due, now + ROUTINE);
    }
    #[test]
    fn connected_entries_allow_probes_without_becoming_routine_rf_announcements() {
        let now = Instant::now();
        let mut s = Schedule::default();
        s.observe(&[], now, 0);
        s.path_context(true, false);
        let a = DestinationHash::new([1; 16]);
        assert!(s.due(now, 0).is_empty());
        assert!(s.probe(&[a], now).is_some());
        s.new_node();
        assert!(s.probe(&[a], now + Duration::from_secs(5)).is_none());
    }

    #[test]
    fn queued_refresh_interrupts_sleep_only_at_the_shared_admission_floor() {
        let now = Instant::now();
        let a = DestinationHash::new([1; 16]);
        let b = DestinationHash::new([2; 16]);
        for constrained in [false, true] {
            let mut s = Schedule::default();
            s.refresh_paths(&[a, b], now);
            assert!(!s.refresh_due(now), "no usable path context yet");
            s.path_context(true, constrained);
            assert!(s.refresh_due(now), "queued before the sleeper checks");
            let (_, va) = s.probe(&[], now).unwrap();
            let floor = if constrained { MOVEMENT_MIN } else { Duration::from_secs(5) };
            assert!(!s.refresh_due(now + floor - Duration::from_millis(1)));
            assert!(s.refresh_due(now + floor), "second stored destination is not stranded");
            assert_eq!(s.probe(&[], now + floor).map(|x| x.0), Some(b));
            assert!(!s.refresh_due(now + floor * 2), "in-flight work is not duplicated");
            s.probed(a, va, now + floor * 2, false);
            assert!(!s.refresh_due(now + floor * 3), "ordinary failed retries do not become forced wakes");
        }
    }

    #[test]
    fn routine_missing_peers_do_not_interrupt_sleep_and_old_nodes_do_not_own_refreshes() {
        let now = Instant::now();
        let a = DestinationHash::new([1; 16]);
        let mut s = Schedule::default();
        let old = s.new_node();
        s.path_context(true, false);
        let (_, version) = s.probe(&[a], now).unwrap();
        s.probed(a, version, now, false);
        assert!(!s.refresh_due(now + Duration::from_secs(10)));
        s.refresh_paths(&[a], now + Duration::from_secs(10));
        assert!(s.refresh_due(now + Duration::from_secs(10)));
        s.new_node();
        assert!(!s.is_node(old));
        assert!(!s.refresh_due(now + Duration::from_secs(10)));
        s.path_context(true, false);
        assert!(s.refresh_due(now + Duration::from_secs(10)));
    }

    #[test]
    fn an_older_pending_carrier_is_not_starved_by_continuous_movement() {
        let now = Instant::now();
        let mut s = Schedule::default();
        let first = ready(Carrier::Constrained);
        let second = ReadyInterface {
            id: InterfaceId::from_channel_tag(InterfaceKind::BluetoothPeer, b"second"),
            ..first
        };
        s.location(Some(fix(0.0)), now, 1_000);
        s.observe(&[first, second], now, 0);
        let a = s.due(now, 0)[0];
        let b = if a == first.id { second.id } else { first.id };
        s.announced(a, now, true, 0);
        for slot in 1..=4 {
            let at = now + MOVEMENT_MIN * slot;
            s.location(Some(fix(f64::from(slot) * 0.01)), at, 1_000);
            let due = s.due(at, 0);
            if slot == 1 {
                assert_eq!(due, [b], "old startup wins before A's new movement");
            }
            assert_eq!(due.len(), 1);
            s.announced(due[0], at, true, 0);
        }
    }

    #[test]
    fn a_rejected_carrier_yields_to_the_other_pending_carrier() {
        let now = Instant::now();
        let mut s = Schedule::default();
        let first = ready(Carrier::Constrained);
        let second = ReadyInterface {
            id: InterfaceId::from_channel_tag(InterfaceKind::BluetoothPeer, b"second"),
            ..first
        };
        s.observe(&[first, second], now, 0);
        let a = s.due(now, 0)[0];
        let b = if a == first.id { second.id } else { first.id };
        s.announced(a, now, false, 0);
        assert_eq!(s.due(now + Duration::from_secs(1), 0), [b]);
    }

    #[test]
    fn recovery_advances_pending_movement_but_retains_the_rf_floor() {
        let now = Instant::now();
        for carrier in [Carrier::Local, Carrier::Constrained] {
            let mut s = Schedule::default();
            let r = ready(carrier);
            s.location(Some(fix(0.0)), now, 1_000);
            s.observe(&[r], now, 0);
            s.announced(r.id, now, true, 0);
            s.location(Some(fix(0.01)), now, 1_000);
            assert!(s.due(now, 0).is_empty());
            let wake = now + Duration::from_secs(1);
            s.wake(wake);
            if carrier == Carrier::Local {
                assert_eq!(s.due(wake, 0), [r.id]);
            } else {
                assert!(s.due(wake, 0).is_empty());
                assert_eq!(s.due(now + MOVEMENT_MIN, 0), [r.id]);
            }
        }
    }
}
