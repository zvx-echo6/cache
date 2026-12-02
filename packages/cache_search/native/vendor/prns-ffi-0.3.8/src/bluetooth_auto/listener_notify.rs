//! A listener send owns one encoded fragment until CoreBluetooth accepts it.
use std::sync::atomic::{AtomicBool, Ordering};
use tokio::sync::watch;

pub(crate) struct NotificationSession {
    closed: AtomicBool,
    revision: watch::Sender<u64>,
}
impl NotificationSession {
    pub(crate) fn new() -> Self {
        let (revision, _) = watch::channel(0);
        Self {
            closed: AtomicBool::new(false),
            revision,
        }
    }
    pub(crate) fn ready(&self) {
        self.revision.send_modify(|v| *v = v.wrapping_add(1));
    }
    pub(crate) fn close(&self) {
        self.closed.store(true, Ordering::Release);
        self.ready();
    }
    pub(crate) fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Acquire)
    }
}
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum Submission {
    Accepted,
    Backpressure,
    Closed,
}
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum SendError {
    Closed,
    FrameTooLarge,
}

/// CONTROL owns the caller's encoded PDU for the duration of this future.
/// The handshake owner supplies the existing deadline by cancelling this future.
pub(crate) async fn send_control(
    session: &NotificationSession,
    bytes: &[u8],
    mut submit: impl FnMut(&[u8]) -> Submission,
) -> Result<(), SendError> {
    let mut readiness = session.revision.subscribe();
    send_encoded(session, &mut readiness, bytes, &mut submit).await
}

async fn send_encoded(
    session: &NotificationSession,
    readiness: &mut watch::Receiver<u64>,
    bytes: &[u8],
    submit: &mut impl FnMut(&[u8]) -> Submission,
) -> Result<(), SendError> {
    loop {
        if session.is_closed() {
            return Err(SendError::Closed);
        }
        // Observe BEFORE submission so readiness arriving during refusal is not lost.
        readiness.borrow_and_update();
        match submit(bytes) {
            Submission::Accepted => return Ok(()),
            Submission::Closed => return Err(SendError::Closed),
            Submission::Backpressure => {
                readiness.changed().await.map_err(|_| SendError::Closed)?;
            }
        }
    }
}

/// No fragment queue: the caller's frame and one existing scratch buffer are borrowed.
pub(crate) async fn send_ordered<I, F>(
    session: &NotificationSession,
    fragments: I,
    scratch: &mut [u8],
    mut encode: impl FnMut(F, &mut [u8]) -> Option<usize>,
    mut submit: impl FnMut(&[u8]) -> Submission,
) -> Result<(), SendError>
where
    I: IntoIterator<Item = F>,
{
    let mut readiness = session.revision.subscribe();
    for fragment in fragments {
        if session.is_closed() {
            return Err(SendError::Closed);
        }
        let len = encode(fragment, scratch).ok_or(SendError::FrameTooLarge)?;
        send_encoded(session, &mut readiness, &scratch[..len], &mut submit).await?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;
    use std::future::Future;
    use std::sync::{Arc, Mutex};
    use std::task::Poll;
    fn encode(bytes: &[u8], out: &mut [u8]) -> Option<usize> {
        out.get_mut(..bytes.len())?.copy_from_slice(bytes);
        Some(bytes.len())
    }
    #[tokio::test]
    async fn control_refusal_waits_then_accepts_identical_pdu_once() {
        let session = NotificationSession::new();
        let accepted = Mutex::new(Vec::new());
        let calls = Cell::new(0);
        let send = send_control(&session, b"encoded-control", |bytes| {
            calls.set(calls.get() + 1);
            if calls.get() == 1 {
                Submission::Backpressure
            } else {
                accepted.lock().unwrap().push(bytes.to_vec());
                Submission::Accepted
            }
        });
        tokio::pin!(send);
        assert!(matches!(
            std::future::poll_fn(|cx| Poll::Ready(send.as_mut().poll(cx))).await,
            Poll::Pending
        ));
        assert!(accepted.lock().unwrap().is_empty());
        session.ready();
        assert_eq!(send.await, Ok(()));
        assert_eq!(*accepted.lock().unwrap(), vec![b"encoded-control".to_vec()]);
        assert_eq!(calls.get(), 2);
        session.ready();
        assert_eq!(calls.get(), 2);
    }

    #[tokio::test]
    async fn control_readiness_during_refusal_is_not_lost() {
        let session = NotificationSession::new();
        let calls = Cell::new(0);
        let accepted = Mutex::new(Vec::new());
        assert_eq!(
            send_control(&session, b"welcome", |bytes| {
                calls.set(calls.get() + 1);
                if calls.get() == 1 {
                    session.ready();
                    Submission::Backpressure
                } else {
                    accepted.lock().unwrap().push(bytes.to_vec());
                    Submission::Accepted
                }
            })
            .await,
            Ok(())
        );
        assert_eq!(calls.get(), 2);
        assert_eq!(*accepted.lock().unwrap(), vec![b"welcome".to_vec()]);
    }

    #[tokio::test]
    async fn control_disconnect_wakes_without_resubmission() {
        let session = NotificationSession::new();
        let calls = Cell::new(0);
        let send = send_control(&session, b"hello", |_| {
            calls.set(calls.get() + 1);
            Submission::Backpressure
        });
        tokio::pin!(send);
        assert!(matches!(
            std::future::poll_fn(|cx| Poll::Ready(send.as_mut().poll(cx))).await,
            Poll::Pending
        ));
        session.close();
        assert_eq!(send.await, Err(SendError::Closed));
        assert_eq!(calls.get(), 1);
    }

    #[tokio::test]
    async fn control_replacement_cannot_accept_retired_session_bytes() {
        let old = Arc::new(NotificationSession::new());
        let replacement = Arc::new(NotificationSession::new());
        let current = Mutex::new(old.clone());
        let accepted = Mutex::new(Vec::new());
        let calls = Cell::new(0);
        let send = send_control(&old, b"old-hello", |bytes| {
            calls.set(calls.get() + 1);
            if !Arc::ptr_eq(&old, &current.lock().unwrap()) {
                Submission::Closed
            } else {
                let _ = bytes;
                Submission::Backpressure
            }
        });
        tokio::pin!(send);
        assert!(matches!(
            std::future::poll_fn(|cx| Poll::Ready(send.as_mut().poll(cx))).await,
            Poll::Pending
        ));
        *current.lock().unwrap() = replacement.clone();
        old.close();
        replacement.ready();
        assert_eq!(send.await, Err(SendError::Closed));
        assert_eq!(calls.get(), 1);
        assert_eq!(
            send_control(&replacement, b"new-hello", |bytes| {
                accepted.lock().unwrap().push(bytes.to_vec());
                Submission::Accepted
            })
            .await,
            Ok(())
        );
        assert_eq!(*accepted.lock().unwrap(), vec![b"new-hello".to_vec()]);
    }

    #[tokio::test]
    async fn cancelled_control_is_not_replayed_by_later_readiness() {
        let session = NotificationSession::new();
        let calls = Cell::new(0);
        {
            let send = send_control(&session, b"cancelled", |_| {
                calls.set(calls.get() + 1);
                Submission::Backpressure
            });
            tokio::pin!(send);
            assert!(matches!(
                std::future::poll_fn(|cx| Poll::Ready(send.as_mut().poll(cx))).await,
                Poll::Pending
            ));
        }
        session.ready();
        tokio::task::yield_now().await;
        assert_eq!(calls.get(), 1);
    }

    #[tokio::test]
    async fn refused_fragment_is_retained_in_order_until_ready() {
        let s = NotificationSession::new();
        let calls = Mutex::new(Vec::new());
        let mut refused = false;
        let mut scratch = [0; 8];
        let send = send_ordered(
            &s,
            [&b"a"[..], &b"b"[..], &b"c"[..]],
            &mut scratch,
            encode,
            |b| {
                calls.lock().unwrap().push(b.to_vec());
                if b == b"b" && !refused {
                    refused = true;
                    Submission::Backpressure
                } else {
                    Submission::Accepted
                }
            },
        );
        tokio::pin!(send);
        assert!(matches!(
            std::future::poll_fn(|cx| Poll::Ready(send.as_mut().poll(cx))).await,
            Poll::Pending
        ));
        assert_eq!(*calls.lock().unwrap(), vec![b"a".to_vec(), b"b".to_vec()]);
        s.ready();
        assert_eq!(send.await, Ok(()));
        assert_eq!(
            *calls.lock().unwrap(),
            vec![b"a".to_vec(), b"b".to_vec(), b"b".to_vec(), b"c".to_vec()]
        );
    }
    #[tokio::test]
    async fn readiness_during_refusal_is_not_lost() {
        let s = NotificationSession::new();
        let mut n = 0;
        let mut scratch = [0; 8];
        assert_eq!(
            send_ordered(&s, [&b"a"[..]], &mut scratch, encode, |_| {
                n += 1;
                if n == 1 {
                    s.ready();
                    Submission::Backpressure
                } else {
                    Submission::Accepted
                }
            })
            .await,
            Ok(())
        );
        assert_eq!(n, 2);
    }
    #[tokio::test]
    async fn disconnect_wakes_pending_send_and_same_address_replacement_gets_no_old_bytes() {
        let old = Arc::new(NotificationSession::new());
        let current = Mutex::new(old.clone());
        let mut scratch = [0; 8];
        let calls = Cell::new(0);
        let send = send_ordered(&old, [&b"a"[..], &b"b"[..]], &mut scratch, encode, |_| {
            calls.set(calls.get() + 1);
            if !Arc::ptr_eq(&old, &current.lock().unwrap()) {
                Submission::Closed
            } else {
                Submission::Backpressure
            }
        });
        tokio::pin!(send);
        assert!(matches!(
            std::future::poll_fn(|cx| Poll::Ready(send.as_mut().poll(cx))).await,
            Poll::Pending
        ));
        *current.lock().unwrap() = Arc::new(NotificationSession::new());
        old.close();
        assert_eq!(send.await, Err(SendError::Closed));
        assert_eq!(calls.get(), 1);
    }
    #[tokio::test]
    async fn unavailable_or_oversized_send_does_not_report_success() {
        let s = NotificationSession::new();
        let mut scratch = [0; 1];
        assert_eq!(
            send_ordered(&s, [&b"aa"[..]], &mut scratch, encode, |_| {
                Submission::Accepted
            })
            .await,
            Err(SendError::FrameTooLarge)
        );
        assert_eq!(
            send_ordered(&s, [&b"a"[..]], &mut scratch, encode, |_| {
                Submission::Closed
            })
            .await,
            Err(SendError::Closed)
        );
    }
}
