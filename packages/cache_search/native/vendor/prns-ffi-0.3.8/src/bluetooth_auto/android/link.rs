use std::collections::VecDeque;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};

use tokio::sync::mpsc::{channel, Receiver};

use prns_core::interfaces::bluetooth_auto::{
    encode_stream_frame, fragments_of, BleAddress, BleIdentity, Control, Fragment, L2capPlan,
    PeerProtocol, Reassembler, StreamDeframer, BLE_HW_MTU, CONTROL_MAX_LEN, FRAGMENT_HEADER_LEN,
    STREAM_FRAME_PREFIX_LEN,
};
use prns_core::interfaces::bluetooth_auto::{BleLink, BleSink, BleSource};

use super::bridge::{LinkCloseGuard, LinkSignal, WorkSignal};
use super::outbound::{BoundedByteQueue, BoundedMessageQueue, OutboundQueueError};
use super::AndroidBleError;
use super::super::settled_control::{ControlTask, GreetingExchange};

const L2CAP_SDU_LEN: usize = STREAM_FRAME_PREFIX_LEN + BLE_HW_MTU;
const GATT_REASSEMBLY_CAP: usize = 600;
/// Fragment size used while the platform has not reported an ATT MTU (the size every link used before it was negotiated).
const GATT_FRAGMENT_FALLBACK: usize = 180;
/// The largest GATT fragment: what the platform pump's buffer holds.
const GATT_FRAGMENT_MAX: usize = 512;

/// The size of one GATT fragment (header included) on a link whose negotiated ATT MTU is `att_mtu`: the most one ATT write or
/// notification carries (`att_mtu` - 3), at most [`GATT_FRAGMENT_MAX`]. Falls back to [`GATT_FRAGMENT_FALLBACK`] when the MTU is not
/// known (0) or too small to carry a fragment header and a byte.
pub fn gatt_fragment_len(att_mtu: usize) -> usize {
    match att_mtu.checked_sub(3) {
        Some(carry) if carry > FRAGMENT_HEADER_LEN => carry.min(GATT_FRAGMENT_MAX),
        _ => GATT_FRAGMENT_FALLBACK,
    }
}
const MERGED_IN_DEPTH: usize = 16;

pub struct AndroidBleLink {
    pub(super) greeting_exchange: GreetingExchange,
    pub(super) conn_id: u32,
    pub(super) close_guard: Arc<LinkCloseGuard>,
    pub(super) address: BleAddress,
    pub(super) meet_code: Option<[u8; 4]>, // cache: group-only-links
    pub(super) meet_nearby: bool, // cache: group-only-links
    pub(super) peer_protocol: PeerProtocol,
    pub(super) peer_identity: Option<BleIdentity>,
    pub(super) control_in: Receiver<Vec<u8>>,
    pub(super) l2cap_in: Option<Receiver<Vec<u8>>>,
    pub(super) data_in: Option<Receiver<Vec<u8>>>,
    pub(super) control_out: Arc<BoundedMessageQueue>,
    pub(super) l2cap_out: Arc<BoundedByteQueue>,
    pub(super) data_out: Arc<BoundedMessageQueue>,
    pub(super) l2cap_up: Arc<LinkSignal>,
    pub(super) l2cap_opens: Arc<Mutex<VecDeque<(u32, u16)>>>,
    pub(super) work: Arc<WorkSignal>,
}

impl BleLink for AndroidBleLink {
    type Error = AndroidBleError;
    type Source = AndroidBleSource;
    type Sink = AndroidBleSink;

    fn peer_protocol(&self) -> PeerProtocol {
        self.peer_protocol
    }

    async fn receive_columba_peer_identity(&mut self) -> Result<BleIdentity, AndroidBleError> {
        self.peer_identity.ok_or(AndroidBleError::Closed)
    }

    async fn send_columba_identity(
        &mut self,
        identity: BleIdentity,
    ) -> Result<(), AndroidBleError> {
        self.data_out
            .push(vec![identity.as_bytes().to_vec()])
            .await
            .map_err(queue_error)?;
        self.work.wake();
        Ok(())
    }

    fn address(&self) -> BleAddress {
        self.address
    }

    // cache: group-only-links. The code the advert showed when this link was dialled.
    fn meet_code(&self) -> Option<[u8; 4]> {
        self.meet_code
    }

    // cache: group-only-links. Whether this link was dialled for a Nearby advert alone (the Nearby exception).
    fn meet_nearby(&self) -> bool {
        self.meet_nearby
    }

    #[cfg_attr(feature="cache-diagnostics",tracing::instrument(target="cache::diagnostics",name="android_io",skip_all,fields(operationCode=4u64,objectKindCode=5u64,objectGeneration=self.close_guard.diagnostic_object)))]
    async fn control_send(&mut self, msg: &Control) -> Result<(), AndroidBleError> {
        let mut buf = [0u8; CONTROL_MAX_LEN];
        let len = msg
            .encode(&mut buf)
            .ok_or(AndroidBleError::ControlTooLarge)?;
        self.control_out
            .push(vec![buf[..len].to_vec()])
            .await
            .map_err(queue_error)?;
        self.work.wake();
        self.greeting_exchange.sent(*msg);
        #[cfg(feature="cache-diagnostics")]
        tracing::info!(target:"cache::diagnostics",operationCode=4u64,phaseCode=2u64,outcomeCode=0u64,reasonCode=0u64,bytes=len as u64,inbound=false);
        Ok(())
    }

    #[cfg_attr(feature="cache-diagnostics",tracing::instrument(target="cache::diagnostics",name="android_io",skip_all,fields(operationCode=4u64,objectKindCode=5u64,objectGeneration=self.close_guard.diagnostic_object)))]
    async fn control_recv(&mut self) -> Result<Control, AndroidBleError> {
        loop {
            let bytes = self
                .control_in
                .recv()
                .await
                .ok_or(AndroidBleError::Closed)?;
            if let Some(control) = Control::decode(&bytes) {
                self.greeting_exchange.received(control);
                #[cfg(feature="cache-diagnostics")]
                tracing::info!(target:"cache::diagnostics",operationCode=4u64,phaseCode=4u64,outcomeCode=0u64,reasonCode=0u64,bytes=bytes.len() as u64,inbound=true);
                return Ok(control);
            }
            #[cfg(feature="cache-diagnostics")]
            tracing::info!(target:"cache::diagnostics",operationCode=4u64,phaseCode=5u64,outcomeCode=5u64,reasonCode=20u64,inbound=true);
        }
    }

    async fn upgrade(&mut self, plan: &L2capPlan) -> Result<(), AndroidBleError> {
        if self.peer_protocol == PeerProtocol::Columba {
            return Ok(());
        }
        if let L2capPlan::Open { psm } = plan {
            if let Ok(mut opens) = self.l2cap_opens.lock() {
                if opens.iter().any(|(conn_id, _)| *conn_id == self.conn_id) {
                    return Ok(());
                }
                if opens.len() >= super::bridge::PEER_CAPACITY {
                    return Err(AndroidBleError::QueueFull);
                }
                opens.push_back((self.conn_id, psm.get()));
            } else {
                return Err(AndroidBleError::Closed);
            }
            self.work.wake();
        }
        Ok(())
    }

    fn into_data(self) -> (AndroidBleSource, AndroidBleSink) {
        let (merged_tx, merged_rx) = channel::<Vec<u8>>(MERGED_IN_DEPTH);
        let control_task = self.greeting_exchange.settled().map(|settled| {
            let mut control_in = self.control_in;
            let control_out = self.control_out;
            let work = self.work.clone();
            ControlTask::spawn(async move {
                while let Some(bytes) = control_in.recv().await {
                    let Some(control) = Control::decode(&bytes) else { continue; };
                    if let Some(reply) = settled.receive(control) {
                        let mut encoded = [0; CONTROL_MAX_LEN];
                        let Some(len) = reply.encode(&mut encoded) else { continue; };
                        if control_out.push(vec![encoded[..len].to_vec()]).await.is_err() { break; }
                        work.wake();
                    }
                }
            })
        });

        if let Some(mut data_in) = self.data_in {
            let frames = merged_tx.clone();
            tokio::spawn(async move {
                let mut reassembler = Reassembler::<GATT_REASSEMBLY_CAP>::new();
                while let Some(message) = data_in.recv().await {
                    if let Some(fragment) = Fragment::decode(&message) {
                        if let Some(frame) = reassembler.absorb(&fragment) {
                            if frames.send(frame.to_vec()).await.is_err() {
                                break;
                            }
                        }
                    }
                }
            });
        }

        if let Some(mut l2cap_in) = self.l2cap_in {
            let frames = merged_tx.clone();
            tokio::spawn(async move {
                let mut deframer = StreamDeframer::<{ 2 * L2CAP_SDU_LEN }>::new();
                let mut frame = std::vec![0u8; 2 * L2CAP_SDU_LEN];
                while let Some(chunk) = l2cap_in.recv().await {
                    if !deframer.absorb(&chunk) {
                        break;
                    }
                    while let Some(len) = deframer.next_frame(&mut frame) {
                        if frames.send(frame[..len].to_vec()).await.is_err() {
                            return;
                        }
                    }
                }
            });
        }

        drop(merged_tx);
        (
            AndroidBleSource { inbound: merged_rx, _control_task: control_task.clone(), _close_guard: self.close_guard.clone() },
            AndroidBleSink {
                l2cap_out: self.l2cap_out,
                gatt_out: self.data_out,
                l2cap_up: self.l2cap_up,
                work: self.work,
                _control_task: control_task,
                _close_guard: self.close_guard,
            },
        )
    }
}

pub struct AndroidBleSource {
    inbound: Receiver<Vec<u8>>,
    _control_task: Option<Arc<ControlTask>>,
    _close_guard: Arc<LinkCloseGuard>,
}

impl BleSource for AndroidBleSource {
    type Error = AndroidBleError;

    #[cfg_attr(feature="cache-diagnostics",tracing::instrument(target="cache::diagnostics",name="android_io",skip_all,fields(operationCode=6u64,objectKindCode=5u64,objectGeneration=self._close_guard.diagnostic_object)))]
    async fn recv_frame(&mut self, out: &mut [u8]) -> Result<usize, AndroidBleError> {
        let frame = self.inbound.recv().await.ok_or(AndroidBleError::Closed)?;
        prns_core::interfaces::bluetooth_auto::copy_received_frame(&frame, out)
            .map_err(|_| AndroidBleError::FrameTooLarge)
    }
}

pub struct AndroidBleSink {
    _control_task: Option<Arc<ControlTask>>,
    l2cap_out: Arc<BoundedByteQueue>,
    gatt_out: Arc<BoundedMessageQueue>,
    l2cap_up: Arc<LinkSignal>,
    work: Arc<WorkSignal>,
    _close_guard: Arc<LinkCloseGuard>,
}

impl BleSink for AndroidBleSink {
    type Error = AndroidBleError;

    #[cfg_attr(feature="cache-diagnostics",tracing::instrument(target="cache::diagnostics",name="android_io",skip_all,fields(operationCode=6u64,objectKindCode=5u64,objectGeneration=self._close_guard.diagnostic_object)))]
    async fn send_frame(&mut self, frame: &[u8]) -> Result<(), AndroidBleError> {
        if self.l2cap_up.is_up.load(Ordering::Acquire) {
            let mut framed = [0u8; L2CAP_SDU_LEN];
            let len =
                encode_stream_frame(frame, &mut framed).ok_or(AndroidBleError::FrameTooLarge)?;
            self.l2cap_out
                .push(&framed[..len])
                .await
                .map_err(queue_error)?;
        } else {
            let fragment_len = gatt_fragment_len(self.l2cap_up.gatt_mtu.load(Ordering::Acquire));
            let mut buf = [0u8; GATT_FRAGMENT_MAX];
            let mut messages = Vec::with_capacity(frame.len().div_ceil(fragment_len - FRAGMENT_HEADER_LEN));
            for fragment in fragments_of(frame, fragment_len) {
                let len = fragment
                    .encode(&mut buf)
                    .ok_or(AndroidBleError::FrameTooLarge)?;
                messages.push(buf[..len].to_vec());
            }
            self.gatt_out.push(messages).await.map_err(queue_error)?;
        }
        self.work.wake();
        Ok(())
    }
}

fn queue_error(error: OutboundQueueError) -> AndroidBleError {
    match error {
        OutboundQueueError::Closed => AndroidBleError::Closed,
        OutboundQueueError::ItemTooLarge => AndroidBleError::FrameTooLarge,
    }
}

#[cfg(test)]
mod receive_tests {
    use super::*;
    use prns_core::interfaces::bluetooth_auto::BLE_WIRE_FRAME_LEN;

    #[tokio::test]
    async fn small_receive_buffers_refuse_whole_frames_and_preserve_the_next_frame() {
        let (sender, inbound) = channel(2);
        assert!(sender.send(vec![1, 2, 3]).await.is_ok());
        assert!(sender.send(vec![0x17; BLE_WIRE_FRAME_LEN]).await.is_ok());
        let bridge = super::super::AndroidBleBridge::new();
        let mut source = AndroidBleSource {
            inbound,
            _control_task: None,
            _close_guard: Arc::new(LinkCloseGuard::new(&bridge.shared, 0, Arc::new(()))),
        };
        let mut small = [0xA5; 2];
        assert!(matches!(
            source.recv_frame(&mut small).await,
            Err(AndroidBleError::FrameTooLarge)
        ));
        assert_eq!(small, [0xA5; 2]);
        let mut wire = [0; BLE_WIRE_FRAME_LEN];
        assert!(matches!(
            source.recv_frame(&mut wire).await,
            Ok(BLE_WIRE_FRAME_LEN)
        ));
        assert_eq!(wire, [0x17; BLE_WIRE_FRAME_LEN]);
    }
}
