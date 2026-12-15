//! Linux adapter control-plane availability. No platform I/O or peer authentication lives in this state.

use std::sync::{Arc, Mutex};
use std::time::Instant;

#[derive(Clone, Default)]
pub struct BluerStatus {
    shared: Arc<Mutex<BluerHealth>>,
}

#[derive(Clone, Copy, Default)]
pub struct BluerHealth {
    available: [bool; 4],
    errors: [Option<&'static str>; 4],
    pub first_ready_at: Option<Instant>,
    pub terminal_reason: Option<&'static str>,
}

#[derive(Clone, Copy)]
pub(super) enum ControlPlane {
    Radio = 0,
    Gatt = 1,
    Advertising = 2,
    Discovery = 3,
}

impl BluerHealth {
    pub fn ready(&self) -> bool {
        self.terminal_reason.is_none() && self.available.iter().all(|ready| *ready)
    }

    pub fn failure_reason(&self) -> Option<&'static str> {
        self.terminal_reason.or_else(|| self.errors.iter().find_map(|error| *error))
    }

    fn part(&self, part: ControlPlane) -> &'static str {
        if self.terminal_reason.is_some() {
            "failed"
        } else if self.available[part as usize] {
            "ok"
        } else {
            "retrying"
        }
    }

    pub fn gatt(&self) -> &'static str { self.part(ControlPlane::Gatt) }
    pub fn advertising(&self) -> &'static str { self.part(ControlPlane::Advertising) }
    pub fn discovery(&self) -> &'static str { self.part(ControlPlane::Discovery) }
}

impl BluerStatus {
    pub fn snapshot(&self) -> BluerHealth {
        *self.shared.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub fn ready(&self) -> bool { self.snapshot().ready() }

    pub fn failure_reason(&self) -> Option<&'static str> { self.snapshot().failure_reason() }

    pub(super) fn note(&self, part: ControlPlane, result: Result<(), &'static str>) {
        let mut state = self.shared.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        state.available[part as usize] = result.is_ok();
        state.errors[part as usize] = result.err();
        if state.ready() {
            state.first_ready_at.get_or_insert_with(Instant::now);
        }
    }

    pub(super) fn reset(&self, error: Option<&'static str>) {
        let mut state = self.shared.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        state.available = [false; 4];
        state.errors = [None; 4];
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
        for part in [ControlPlane::Radio, ControlPlane::Gatt, ControlPlane::Advertising, ControlPlane::Discovery] {
            status.note(part, Ok(()));
        }
        status
    }

    #[test]
    fn bluez_health_tracks_each_part_and_remembers_startup_without_a_status_read() {
        let status = ready_adapter();
        status.note(ControlPlane::Discovery, Err("discovery denied"));
        let health = status.snapshot();
        assert!(!health.ready());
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
    fn advertising_failure_does_not_invalidate_gatt_or_discovery() {
        let status = ready_adapter();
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
