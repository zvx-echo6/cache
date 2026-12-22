//! Timed sync engines belong to native code even if their Dart engine goes
//! away. A handle is an opaque, non-reused token, never a dereferenced pointer.

use cache_sync::SyncEngine;
use std::collections::HashMap;
use std::io;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{mpsc, Arc, Mutex, OnceLock, RwLock, TryLockError};
use std::time::Instant;

#[repr(C)]
pub struct SyncHandle {
    _opaque: [u8; 0],
}

pub(crate) struct Session {
    engine: RwLock<Option<SyncEngine>>,
    closing: AtomicBool,
    // Keep explicit close and expiry serialized through worker teardown.
    teardown: Mutex<Option<mpsc::Sender<()>>>,
}

fn sessions() -> &'static Mutex<HashMap<usize, Arc<Session>>> {
    static SESSIONS: OnceLock<Mutex<HashMap<usize, Arc<Session>>>> = OnceLock::new();
    SESSIONS.get_or_init(Mutex::default)
}

fn lookup(token: usize) -> Option<Arc<Session>> {
    sessions().lock().unwrap_or_else(|e| e.into_inner()).get(&token).cloned()
}

fn close(token: usize) {
    if let Some(session) = lookup(token) {
        // Retire the token even if teardown panics. The session still owns
        // the engine until all admitted call references have been dropped.
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| session.close()));
        sessions().lock().unwrap_or_else(|e| e.into_inner()).remove(&token);
    }
}

impl Session {
    pub(crate) fn with_engine<T>(&self, call: impl FnOnce(&SyncEngine) -> T) -> Option<T> {
        if self.closing.load(Ordering::Acquire) {
            return None;
        }
        let engine = match self.engine.try_read() {
            Ok(engine) => engine,
            Err(TryLockError::Poisoned(e)) => e.into_inner(),
            // Only teardown takes the write lock. Do not wait behind it if
            // closing began between the admission check and the read.
            Err(TryLockError::WouldBlock) => return None,
        };
        if self.closing.load(Ordering::Acquire) {
            return None;
        }
        engine.as_ref().map(call)
    }

    fn close(&self) {
        let mut teardown = self.teardown.lock().unwrap_or_else(|e| e.into_inner());
        if self.closing.swap(true, Ordering::AcqRel) {
            return;
        }
        drop(teardown.take());
        if let Some(engine) = self.engine.read().unwrap_or_else(|e| e.into_inner()).as_ref() {
            engine.request_stop();
        }
        let engine = self.engine.write().unwrap_or_else(|e| e.into_inner()).take();
        if let Some(engine) = engine {
            engine.close();
        }
    }
}

impl SyncHandle {
    pub(crate) fn install(engine: SyncEngine, deadline: Option<Instant>) -> io::Result<*mut Self> {
        static NEXT: AtomicUsize = AtomicUsize::new(1);
        let Ok(token) = NEXT.try_update(Ordering::Relaxed, Ordering::Relaxed, |n| n.checked_add(1)) else {
            engine.close();
            return Err(io::Error::other("sync handle space exhausted"));
        };
        let startup = engine.network_start_deadline();
        let (cancel, watchdog) = if startup.or(deadline).is_some() {
            let (send, receive) = mpsc::channel();
            (Some(send), Some(receive))
        } else {
            (None, None)
        };
        sessions().lock().unwrap_or_else(|e| e.into_inner()).insert(token, Arc::new(Session {
            engine: RwLock::new(Some(engine)),
            closing: AtomicBool::new(false),
            teardown: Mutex::new(cancel),
        }));
        if let Some(receiver) = watchdog {
            if let Err(error) = std::thread::Builder::new().name("cache-sync-expiry".into()).spawn(move || {
                let wait = |end: Instant| {
                    receiver.recv_timeout(end.saturating_duration_since(Instant::now())) == Err(mpsc::RecvTimeoutError::Timeout)
                };
                if let Some(end) = startup {
                    if !wait(end) {
                        return;
                    }
                    if lookup(token).and_then(|session| session.with_engine(SyncEngine::network_start_pending)) == Some(true) {
                        close(token);
                        return;
                    }
                }
                if deadline.is_some_and(wait) {
                    close(token)
                }
            }) {
                close(token);
                return Err(error);
            }
        }
        Ok(std::ptr::without_provenance_mut(token))
    }

    pub(crate) fn session(handle: *mut Self) -> Option<Arc<Session>> {
        lookup(handle.addr())
    }

    pub(crate) fn close(handle: *mut Self) {
        close(handle.addr());
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn expiry_drains_an_admitted_call_before_releasing_ownership() {
        let root = std::env::temp_dir().join(format!("cs-sync-owner-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let config = || serde_json::from_value(serde_json::json!({
            "dir": root.join("sync"), "network": false, "reticulum": false
        })).unwrap();
        let engine = SyncEngine::open(config()).unwrap();
        let session_end = Instant::now() + Duration::from_secs(1);
        let (entered, active) = mpsc::channel();
        let (finish, finished) = mpsc::channel();
        let handle = SyncHandle::install(engine, Some(session_end)).unwrap();
        let session = SyncHandle::session(handle).unwrap();
        let call = std::thread::spawn(move || session.with_engine(|_| {
            entered.send(()).unwrap();
            finished.recv_timeout(Duration::from_secs(8)).unwrap();
        }));
        active.recv_timeout(Duration::from_secs(5)).unwrap();
        let limit = session_end + Duration::from_secs(5);
        while SyncHandle::session(handle).unwrap().with_engine(|_| ()).is_some() {
            assert!(Instant::now() < limit, "expiry never stopped admitting calls");
            std::thread::sleep(Duration::from_millis(10));
        }
        let busy = SyncEngine::open(config());
        assert_eq!(busy.as_ref().err().and_then(cache_sync::error_kind), Some("sync_busy"));
        finish.send(()).unwrap();
        assert!(call.join().unwrap().is_some());
        // The synchronous close joins teardown even if the watchdog owns it.
        SyncHandle::close(handle);
        assert!(SyncHandle::session(handle).is_none());
        SyncEngine::open(config()).unwrap().close();
        std::fs::remove_dir_all(root).unwrap();
    }
}
