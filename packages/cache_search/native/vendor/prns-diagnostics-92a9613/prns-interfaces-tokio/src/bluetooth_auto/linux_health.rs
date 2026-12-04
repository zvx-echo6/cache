//! Linux adapter control-plane availability. No platform I/O or peer authentication lives in this state.

use std::sync::{Arc, Mutex};

/// Read-only control-plane health for a host UI. This is adapter availability, not an authenticated peer count.
/// A supervisor being alive does not prove that BlueZ allowed advertising or discovery.
#[derive(Clone, Default)]
pub struct BluerStatus {
    shared: Arc<Mutex<ControlPlaneHealth>>,
}

#[derive(Default)]
struct ControlPlaneHealth {
    available: [bool; 3],
    errors: [Option<&'static str>; 3],
}

#[derive(Clone, Copy)]
pub(super) enum ControlPlane { Radio = 0, Advertising = 1, Discovery = 2 }

impl BluerStatus {
    /// Both discovery and advertising have succeeded in the current powered session. A deliberate scan pause
    /// while dialing does not revoke availability; a failed operation, daemon loss, power-off or drop does.
    pub fn ready(&self) -> bool {
        self.shared.lock().is_ok_and(|s| s.available.iter().all(|ready| *ready))
    }

    pub fn failure_reason(&self) -> Option<&'static str> {
        self.shared.lock().ok().and_then(|s| s.errors.iter().find_map(|error| *error))
    }

    pub(super) fn note(&self, part: ControlPlane, result: Result<(), &'static str>) {
        if let Ok(mut state) = self.shared.lock() {
            state.available[part as usize] = result.is_ok();
            state.errors[part as usize] = result.err();
        }
    }

    pub(super) fn reset(&self, error: Option<&'static str>) {
        if let Ok(mut state) = self.shared.lock() {
            *state = ControlPlaneHealth::default();
            state.errors[ControlPlane::Radio as usize] = error;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bluez_health_requires_successful_radio_advertising_and_discovery() {
        let backend_status = BluerStatus::default();
        let host_status = backend_status.clone();
        assert!(!host_status.ready(), "an attached supervisor has not opened a radio yet");
        backend_status.note(ControlPlane::Radio, Ok(()));
        backend_status.note(ControlPlane::Advertising, Ok(()));
        assert!(!host_status.ready(), "advertising alone does not prove discovery access");
        backend_status.note(ControlPlane::Discovery, Err("discovery denied"));
        assert_eq!(host_status.failure_reason(), Some("discovery denied"));
        backend_status.note(ControlPlane::Discovery, Ok(()));
        assert!(host_status.ready());
        assert_eq!(host_status.failure_reason(), None);
        backend_status.note(ControlPlane::Advertising, Err("GATT denied"));
        assert!(!host_status.ready());
        assert_eq!(host_status.failure_reason(), Some("GATT denied"));
        backend_status.note(ControlPlane::Advertising, Ok(()));
        assert!(host_status.ready(), "a successful retry clears its own failure");
    }

    #[test]
    fn bluez_health_does_not_survive_power_loss_or_session_retirement() {
        let status = BluerStatus::default();
        for part in [ControlPlane::Radio, ControlPlane::Advertising, ControlPlane::Discovery] {
            status.note(part, Ok(()));
        }
        status.reset(Some("adapter disconnected"));
        assert!(!status.ready());
        assert_eq!(status.failure_reason(), Some("adapter disconnected"));
        status.note(ControlPlane::Radio, Ok(()));
        assert!(!status.ready(), "power restoration alone cannot reuse stale registration proofs");
        status.reset(None);
        assert!(!status.ready());
        assert_eq!(status.failure_reason(), None);
    }

}
