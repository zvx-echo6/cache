//! Closed categories captured while PRNS errors are still typed. No error formatting.
use personal_rns::engine::{SendRequestFailure as F, SendRequestRejection as R, SendResourceFailure as S, SendResourceRejection as Q};
use personal_rns::routing::links::resources::ResourceFailureCause as C;
use personal_rns::SendError;
use super::ProviderVerdict;

pub(crate) fn failure_code(error: &SendError<F>) -> u64 {
    match error {
        SendError::PayloadTooLarge => 1,
        SendError::NodeStopped => 2,
        SendError::Busy => 3,
        SendError::Failed(failure) => match failure {
            F::Rejected(R::NoSuchLink) => 10,
            F::Rejected(R::LinkNotActive) => 11,
            F::WriteFailed => 12,
            F::Culled => 13,
            F::Timeout => 14,
            F::LinkClosed => 15,
            F::ResponseTooLarge => 16,
            F::ResourceCapacity => 17,
            F::ResponseTransferFailed(cause) => match cause {
                C::CancelledBySender => 20,
                C::RefusedHashmapUpdate(_) => 21,
                C::RetriesExhausted => 22,
                C::LinkVanished => 23,
                C::TransferUnopenable => 24,
                C::TransferCorrupt => 25,
                C::ProofUnsendable => 26,
                C::DecompressionFailed => 27,
                C::DecompressionTimedOut => 28,
                C::OpenTimedOut => 29,
                C::MetadataOverrun => 30,
            },
            F::RequestTransferFailed(cause) => match cause {
                S::Rejected(reason) => match reason {
                    Q::NoSuchLink => 40,
                    Q::LinkNotActive => 41,
                    Q::LinkBusy => 42,
                    Q::TableFull => 43,
                    Q::Build(_) => 44,
                    Q::MetadataMisplaced => 45,
                },
                S::WriteFailed => 50,
                S::RejectedByPeer => 51,
                S::Sequencing => 52,
                S::Timeout => 53,
                S::LinkClosed => 54,
                S::PredecessorFailed => 55,
            },
        },
    }
}

pub(crate) fn failure(operation: u64, error: &SendError<F>, link: Option<u64>) {
    tracing::info!(target:"cache::diagnostics",operationCode=operation,phaseCode=6u64,outcomeCode=2u64,reasonCode=69u64,requestFailureCode=failure_code(error),rnsLinkToken=link.unwrap_or(0));
}
pub(crate) fn provider(operation: u64, verdict: ProviderVerdict, link: Option<u64>) {
    tracing::info!(target:"cache::diagnostics",operationCode=operation,phaseCode=5u64,outcomeCode=0u64,reasonCode=0u64,providerVerdictCode=verdict as u64,rnsLinkToken=link.unwrap_or(0),inbound=true,remoteAssociationKnown=matches!(verdict,ProviderVerdict::CurrentPeerAccepted));
}
/// Some means only that the facade locally submitted its response command.
pub(crate) fn submission(operation: u64, submitted: bool, link: Option<u64>) {
    tracing::info!(target:"cache::diagnostics",operationCode=operation,phaseCode=2u64,outcomeCode=0u64,reasonCode=0u64,responseSubmissionCode=if submitted{1u64}else{2u64},rnsLinkToken=link.unwrap_or(0),inbound=true);
}


pub(crate) fn provider_span(node: u64, operation: u64, request_kind: u64, link: Option<u64>) -> tracing::Span {
    tracing::info_span!(target:"cache::diagnostics","cache_provider",operationCode=operation,nodeGeneration=node,
        objectKindCode=2u64,objectGeneration=node,requestKindCode=request_kind,rnsLinkToken=link.unwrap_or(0),inbound=true)
}
pub(crate) fn provider_done(operation: u64, link: Option<u64>) {
    tracing::info!(target:"cache::diagnostics",operationCode=operation,phaseCode=6u64,outcomeCode=8u64,reasonCode=0u64,rnsLinkToken=link.unwrap_or(0),inbound=true);
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn actual_typed_variants_stay_distinct() {
        let examples=[(SendError::PayloadTooLarge,1),(SendError::NodeStopped,2),(SendError::Busy,3),
            (SendError::Failed(F::Rejected(R::NoSuchLink)),10),(SendError::Failed(F::Rejected(R::LinkNotActive)),11),
            (SendError::Failed(F::WriteFailed),12),(SendError::Failed(F::Culled),13),(SendError::Failed(F::Timeout),14),
            (SendError::Failed(F::LinkClosed),15),(SendError::Failed(F::ResponseTooLarge),16),(SendError::Failed(F::ResourceCapacity),17),
            (SendError::Failed(F::ResponseTransferFailed(C::TransferCorrupt)),25),
            (SendError::Failed(F::RequestTransferFailed(S::Rejected(Q::LinkBusy))),42),
            (SendError::Failed(F::RequestTransferFailed(S::Timeout)),53)];
        for (error,code) in examples { assert_eq!(failure_code(&error),code); }
    }
}
