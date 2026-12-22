//! Last-resort process exit when Linux server shutdown stops making progress.

use std::io;
use std::sync::mpsc;
use std::time::Instant;

pub struct Watchdog {
    cancel: mpsc::Sender<()>,
}

impl Watchdog {
    pub fn arm(deadline: Instant, on_expiry: impl FnOnce() + Send + 'static) -> io::Result<Self> {
        let (cancel, wait) = mpsc::channel();
        std::thread::Builder::new().name("cache-shutdown-watchdog".into()).spawn(move || {
            let remaining = deadline.saturating_duration_since(Instant::now());
            if wait.recv_timeout(remaining) == Err(mpsc::RecvTimeoutError::Timeout) {
                on_expiry();
            }
        })?;
        Ok(Self { cancel })
    }

    pub fn disarm(self) {
        drop(self.cancel);
    }
}

pub fn exit_process() {
    let message = b"cache: shutdown watchdog expired (20s deadline)\n";
    // SAFETY: message is a valid byte slice. Use the OS directly so shutdown cannot hold a Rust stderr or exit lock.
    unsafe {
        libc::write(libc::STDERR_FILENO, message.as_ptr().cast(), message.len());
        libc::_exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn watchdog_fires_at_the_injected_deadline() {
        let (fired, observed) = mpsc::channel();
        let deadline = Instant::now() + Duration::from_millis(25);
        let watchdog = Watchdog::arm(deadline, move || fired.send(Instant::now()).unwrap()).unwrap();
        let fired_at = observed.recv_timeout(Duration::from_secs(2)).expect("watchdog did not fire");
        assert!(fired_at >= deadline);
        watchdog.disarm();
    }

    #[test]
    fn disarming_the_watchdog_prevents_it_from_firing() {
        let (fired, observed) = mpsc::channel();
        let deadline = Instant::now() + Duration::from_secs(1);
        let watchdog = Watchdog::arm(deadline, move || fired.send(()).unwrap()).unwrap();
        watchdog.disarm();
        // Disconnection proves the thread discarded the exit action without running it.
        assert_eq!(observed.recv_timeout(Duration::from_secs(2)), Err(mpsc::RecvTimeoutError::Disconnected));
    }
}
