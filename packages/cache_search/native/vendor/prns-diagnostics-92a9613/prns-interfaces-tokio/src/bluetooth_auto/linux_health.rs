//! Linux adapter control-plane availability. No platform I/O or peer authentication lives in this state.

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const PARTS: usize = ControlPlane::L2cap as usize + 1;

#[derive(Clone, Default)]
pub struct BluerStatus {
    shared: Arc<Mutex<BluerHealth>>,
}

#[derive(Clone, Copy, Default)]
pub struct BluerHealth {
    parts: [PartState; PARTS],
    errors: [Option<&'static str>; PARTS],
    radio_resumed_at: Option<Instant>,
    pub first_ready_at: Option<Instant>,
    pub terminal_reason: Option<&'static str>,
}

#[derive(Clone, Copy, Default, Eq, PartialEq)]
enum PartState {
    #[default]
    Retrying,
    Ok,
    Paused,
    RadioOff,
    RadioPowerOnFailed,
}

#[derive(Clone, Copy)]
pub(super) enum ControlPlane {
    Radio = 0,
    Gatt = 1,
    Advertising = 2,
    Discovery = 3,
    L2cap = 4,
}

impl BluerHealth {
    pub fn ready(&self) -> bool {
        self.terminal_reason.is_none()
            && [ControlPlane::Radio, ControlPlane::Gatt, ControlPlane::Advertising]
                .into_iter()
                .all(|part| self.parts[part as usize] == PartState::Ok)
    }

    pub fn failure_reason(&self) -> Option<&'static str> {
        self.terminal_reason.or_else(|| self.errors.iter().find_map(|error| *error))
    }

    pub fn startup_timed_out(&self, started: Instant, timeout: Duration, now: Instant, live_peers: usize) -> bool {
        let startup = self.radio_resumed_at.unwrap_or(started);
        now >= startup + timeout
            && self.first_ready_at.is_none()
            && live_peers == 0
            && !matches!(self.parts[ControlPlane::Radio as usize], PartState::RadioOff | PartState::RadioPowerOnFailed)
    }

    fn part(&self, part: ControlPlane) -> &'static str {
        if self.terminal_reason.is_some() {
            "failed"
        } else {
            match self.parts[part as usize] {
                PartState::Retrying => "retrying",
                PartState::Ok => "ok",
                PartState::Paused => "paused",
                PartState::RadioOff => "off",
                PartState::RadioPowerOnFailed => "retrying",
            }
        }
    }

    pub fn gatt(&self) -> &'static str { self.part(ControlPlane::Gatt) }
    pub fn advertising(&self) -> &'static str { self.part(ControlPlane::Advertising) }
    pub fn discovery(&self) -> &'static str { self.part(ControlPlane::Discovery) }
    pub fn l2cap(&self) -> &'static str { self.part(ControlPlane::L2cap) }
}

impl BluerStatus {
    pub fn snapshot(&self) -> BluerHealth {
        *self.shared.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub fn ready(&self) -> bool { self.snapshot().ready() }

    pub fn failure_reason(&self) -> Option<&'static str> { self.snapshot().failure_reason() }

    pub(super) fn note(&self, part: ControlPlane, result: Result<(), &'static str>) {
        let mut state = self.shared.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if matches!(part, ControlPlane::Radio) && result.is_ok()
            && matches!(state.parts[part as usize], PartState::RadioOff | PartState::RadioPowerOnFailed)
        {
            state.radio_resumed_at = Some(Instant::now());
        }
        state.parts[part as usize] = if result.is_ok() { PartState::Ok } else { PartState::Retrying };
        state.errors[part as usize] = result.err();
        if state.ready() {
            state.first_ready_at.get_or_insert_with(Instant::now);
        }
    }

    pub(super) fn pause_advertising(&self) {
        let mut state = self.shared.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        state.parts[ControlPlane::Advertising as usize] = PartState::Paused;
        state.errors[ControlPlane::Advertising as usize] = None;
    }

    pub(super) fn radio_off(&self, retry_power_on: bool) {
        let mut state = self.shared.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.parts[ControlPlane::Radio as usize] == PartState::Ok {
            state.parts = [PartState::Retrying; PARTS];
            state.errors = [None; PARTS];
        }
        let (part, message) = if retry_power_on {
            (PartState::RadioPowerOnFailed, "Cache could not turn on Bluetooth; retrying")
        } else {
            (PartState::RadioOff, "Bluetooth was turned off by the user or system")
        };
        state.parts[ControlPlane::Radio as usize] = part;
        state.errors[ControlPlane::Radio as usize] = Some(message);
    }

    pub(super) fn reset(&self, error: Option<&'static str>) {
        let mut state = self.shared.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        state.parts = [PartState::Retrying; PARTS];
        state.errors = [None; PARTS];
        state.errors[ControlPlane::Radio as usize] = error;
    }

    pub(super) fn retire(&self, reason: &'static str) {
        let mut state = self.shared.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        state.terminal_reason.get_or_insert(reason);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ready_adapter() -> BluerStatus {
        let status = BluerStatus::default();
        for part in [ControlPlane::Radio, ControlPlane::Gatt, ControlPlane::Advertising] {
            status.note(part, Ok(()));
        }
        status
    }

    #[test]
    fn slow_discovery_past_the_deadline_does_not_make_startup_terminal() {
        let started = Instant::now();
        let timeout = Duration::from_secs(20);
        let status = ready_adapter();
        status.note(ControlPlane::Discovery, Err("discovery denied"));
        let health = status.snapshot();
        assert!(health.ready());
        assert!(!health.startup_timed_out(started, timeout, started + timeout + Duration::from_secs(1), 0));
        assert_eq!(health.failure_reason(), Some("discovery denied"));
        assert_eq!(health.discovery(), "retrying");
        assert_eq!(health.gatt(), "ok");
        assert_eq!(health.advertising(), "ok");
        assert!(health.first_ready_at.is_some());
        assert_eq!(health.terminal_reason, None);
        status.note(ControlPlane::Discovery, Ok(()));
        assert!(status.ready());
        assert_eq!(status.snapshot().first_ready_at, health.first_ready_at);
    }

    #[test]
    fn first_readiness_after_the_deadline_still_keeps_a_session_with_peers() {
        let deadline = Instant::now() - Duration::from_secs(1);
        let status = ready_adapter();
        let health = status.snapshot();
        assert!(health.first_ready_at.is_some_and(|at| at > deadline));
        assert!(health.ready());
        assert!(!health.startup_timed_out(deadline, Duration::ZERO, Instant::now(), 2));
    }

    #[test]
    fn advertising_failure_does_not_invalidate_gatt_or_discovery() {
        let status = ready_adapter();
        status.note(ControlPlane::Discovery, Ok(()));
        status.note(ControlPlane::Advertising, Err("advertisement released"));
        let health = status.snapshot();
        assert_eq!(health.advertising(), "retrying");
        assert_eq!(health.gatt(), "ok");
        assert_eq!(health.discovery(), "ok");
        assert_eq!(health.terminal_reason, None);
        status.note(ControlPlane::Advertising, Ok(()));
        assert!(status.ready());
    }

    #[test]
    fn power_cycle_preserves_startup_history_and_real_loss_is_terminal_once() {
        for reason in ["adapter removed", "org.bluez exited"] {
            let status = ready_adapter();
            let started = status.snapshot().first_ready_at;
            status.reset(Some("adapter powered off"));
            assert!(!status.ready());
            assert_eq!(status.failure_reason(), Some("adapter powered off"));
            assert_eq!(status.snapshot().terminal_reason, None);
            assert_eq!(status.snapshot().first_ready_at, started);
            status.retire(reason);
            status.retire("another notification of the same loss");
            status.reset(None);
            assert!(!status.ready());
            assert_eq!(status.failure_reason(), Some(reason));
            assert_eq!(status.snapshot().discovery(), "failed");
        }
    }
}
