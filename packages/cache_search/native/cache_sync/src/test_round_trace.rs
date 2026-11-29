//! Debug test-hook diagnostics only. No text or device identifiers are retained.
use std::collections::VecDeque;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

pub const CAPACITY: usize = 128;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Endpoint {
    A,
    B,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Phase {
    Selected,
    Queued,
    Acquired,
    Completed,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Cause {
    None,
    Manual,
    Start,
    LocalWake,
    SyncNow,
    Asked,
    Timer,
    Safety,
    Notice,
    Reachable,
    Faster,
    Mixed,
    Other,
}

impl Cause {
    // These are the engine's own generated reason formats, never user-language classification.
    fn generated(reason: &str) -> Self {
        match reason {
            "start" => Self::Start,
            "a change here" => Self::LocalWake,
            "Sync now" => Self::SyncNow,
            "timer" => Self::Timer,
            "safety round" => Self::Safety,
            _ if reason.starts_with("asked by ") => Self::Asked,
            _ if reason.starts_with("notice from ") => Self::Notice,
            _ if reason.starts_with("faster connection to ") => Self::Faster,
            _ if reason.ends_with(" reachable again") => Self::Reachable,
            _ => Self::Other,
        }
    }

    pub(crate) fn reasons(reasons: &[String]) -> Self {
        let mut causes = reasons.iter().map(|s| Self::generated(s));
        let Some(first) = causes.next() else {
            return Self::None;
        };
        if causes.all(|cause| cause == first) {
            first
        } else {
            Self::Mixed
        }
    }
}

#[derive(Clone, Copy, Debug)]
pub struct Event {
    pub sequence: u64,
    pub at_ms: u64,
    pub endpoint: Endpoint,
    pub phase: Phase,
    pub cause: Cause,
    pub counts: bool,
    pub rounds: u64,
}

#[derive(Debug)]
pub struct Snapshot {
    pub events: Vec<Event>,
    pub dropped: u64,
}

/// One ring shared by exactly the fixture's two endpoints; capture never waits on its mutex.
pub struct RoundTrace {
    events: Mutex<VecDeque<Event>>,
    sequence: AtomicU64,
    dropped: AtomicU64,
}

impl Default for RoundTrace {
    fn default() -> Self {
        Self {
            events: Mutex::new(VecDeque::with_capacity(CAPACITY)),
            sequence: AtomicU64::new(0),
            dropped: AtomicU64::new(0),
        }
    }
}

impl RoundTrace {
    fn record(&self, endpoint: Endpoint, phase: Phase, cause: Cause, counts: bool, rounds: u64) {
        // Dropping a diagnostic event is preferable to delaying the policy under test.
        let Ok(mut events) = self.events.try_lock() else {
            self.dropped.fetch_add(1, Ordering::Relaxed);
            return;
        };
        if events.len() == CAPACITY {
            events.pop_front();
        }
        events.push_back(Event {
            sequence: self.sequence.fetch_add(1, Ordering::Relaxed),
            at_ms: crate::now_ms(),
            endpoint,
            phase,
            cause,
            counts,
            rounds,
        });
    }

    /// Called only after the observation window has failed, never on the success path.
    pub fn snapshot(&self) -> Snapshot {
        Snapshot {
            events: self
                .events
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .iter()
                .copied()
                .collect(),
            dropped: self.dropped.load(Ordering::Relaxed),
        }
    }
}

pub(crate) struct Target {
    pub(crate) trace: Arc<RoundTrace>,
    pub(crate) endpoint: Endpoint,
    pub(crate) rounds: AtomicU64,
}

impl Target {
    pub(crate) fn record(&self, phase: Phase, cause: Cause, counts: bool) {
        self.trace.record(
            self.endpoint,
            phase,
            cause,
            counts,
            self.rounds.load(Ordering::Relaxed),
        );
    }

    pub(crate) fn completed(&self, counts: bool, rounds: u64) {
        self.rounds.store(rounds, Ordering::Relaxed);
        self.record(Phase::Completed, Cause::None, counts);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn two_endpoints_share_one_bounded_history() {
        let trace = RoundTrace::default();
        for rounds in 0..512 {
            trace.record(
                if rounds % 2 == 0 {
                    Endpoint::A
                } else {
                    Endpoint::B
                },
                Phase::Completed,
                Cause::None,
                true,
                rounds,
            );
        }
        let snapshot = trace.snapshot();
        assert_eq!(snapshot.events.len(), CAPACITY);
        assert_eq!(snapshot.events.first().unwrap().rounds, 384);
        assert_eq!(snapshot.events.last().unwrap().rounds, 511);
        assert_eq!(snapshot.dropped, 0);
    }

    #[test]
    fn capture_skips_contention_instead_of_waiting() {
        let trace = RoundTrace::default();
        let held = trace.events.lock().unwrap();
        trace.record(Endpoint::A, Phase::Queued, Cause::None, true, 0);
        drop(held);
        assert!(trace.snapshot().events.is_empty());
        assert_eq!(trace.snapshot().dropped, 1);
    }
}
