//! The contact result of one round, shared by callers waiting on that round.
use super::*;
use std::collections::BTreeSet;
use tokio::sync::watch;

pub(super) const WAIT: Duration = Duration::from_secs(20);

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Contact {
    Pending,
    Answered,
    Unreachable,
    Failed,
    Skipped,
}

#[derive(Clone, Copy, Debug, Serialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Blocked {
    GroupOnly,
    StoreConverting,
    NoNetwork,
    Stopping,
}

#[derive(Default)]
struct Progress {
    contacts: BTreeMap<String, Contact>,
    work: BTreeMap<String, BTreeSet<String>>,
    scan_pending: BTreeSet<String>,
    complete: bool,
    blocked: Option<Blocked>,
}

pub(super) struct RoundReport {
    scope: Scope,
    progress: watch::Sender<Progress>,
}

impl RoundReport {
    pub(super) fn new(scope: Scope) -> Arc<Self> {
        Arc::new(Self { scope, progress: watch::Sender::new(Progress::default()) })
    }

    pub(super) fn start(&self, peers: &[Peer]) {
        self.progress.send_modify(|p| {
            p.contacts.extend(peers.iter().map(|peer| (peer.id.clone(), Contact::Pending)));
        });
    }

    pub(super) fn scanned(&self, pending: BTreeSet<String>) {
        self.progress.send_modify(|p| p.scan_pending = pending);
    }

    pub(super) fn contact(&self, peer: &str, result: Contact, work: BTreeSet<String>) {
        self.progress.send_modify(|p| {
            p.contacts.insert(peer.into(), result);
            if !work.is_empty() {
                p.work.insert(peer.into(), work);
            }
        });
    }

    pub(super) fn finish(&self) {
        self.complete(None);
    }

    pub(super) fn blocked(&self, reason: Blocked) {
        self.complete(Some(reason));
    }

    fn complete(&self, blocked: Option<Blocked>) {
        self.progress.send_if_modified(|p| {
            if p.complete {
                return false;
            }
            for contact in p.contacts.values_mut() {
                if *contact == Contact::Pending {
                    *contact = Contact::Skipped;
                }
            }
            p.complete = true;
            p.blocked = blocked;
            true
        });
    }

    pub(super) async fn reply(&self, scope: &Scope, expected: Vec<String>, deadline: tokio::time::Instant) -> Value {
        let mut changes = self.progress.subscribe();
        let complete = matches!(tokio::time::timeout_at(deadline, changes.wait_for(|p| p.complete)).await, Ok(Ok(_)));
        let p = changes.borrow();
        let mut contacts: BTreeMap<&str, Contact> = p.contacts.iter()
            .filter(|(peer, _)| scope.has_peer(peer))
            .map(|(peer, contact)| (peer.as_str(), *contact))
            .collect();
        // A link added after this round took its snapshot was not contacted by the round either.
        for peer in &expected {
            contacts.entry(peer).or_insert(if complete { Contact::Skipped } else { Contact::Pending });
        }
        let pending_shares: BTreeSet<&str> = p.scan_pending.iter()
            .chain(p.work.iter().filter(|(peer, _)| scope.has_peer(peer)).flat_map(|(_, shares)| shares))
            .filter(|id| scope.has_share(id))
            .map(String::as_str)
            .collect();
        let mut round = json!({"complete": complete, "contacts": contacts, "pending_shares": pending_shares});
        if let Some(reason) = p.blocked.filter(|_| complete) {
            round["blocked"] = json!(reason);
        }
        json!({"ok": true, "round": round})
    }
}

#[derive(Default)]
pub(super) struct Reports {
    active: Option<Arc<RoundReport>>,
    queued: Vec<Arc<RoundReport>>,
}

impl Reports {
    pub(super) fn has_whole_request(&self) -> bool {
        self.queued.iter().any(|r| r.scope.whole())
    }

    pub(super) fn stopped(&mut self) {
        for report in self.queued.drain(..) {
            report.blocked(Blocked::Stopping);
        }
    }

    pub(super) fn request(&mut self, scope: &Scope) -> (Arc<RoundReport>, bool) {
        let fresh_active = self.active.iter().filter(|r| !r.progress.borrow().complete);
        if let Some(report) = fresh_active.chain(&self.queued).find(|r| r.scope.covers(scope)) {
            return (report.clone(), false);
        }
        let report = RoundReport::new(scope.clone());
        self.queued.push(report.clone());
        (report, true)
    }

    pub(super) fn start(&mut self, scope: &Scope, requested: Option<Arc<RoundReport>>, from_loop: bool) -> Arc<RoundReport> {
        let queued = self.queued.iter().position(|r| {
            requested.as_ref().is_some_and(|wanted| Arc::ptr_eq(r, wanted)) || (from_loop && scope.whole() && r.scope.whole())
        });
        let report = queued.map(|i| self.queued.remove(i)).unwrap_or_else(|| RoundReport::new(scope.clone()));
        self.active = Some(report.clone());
        report
    }
}

pub(super) struct Active<'a> {
    reports: &'a Mutex<Reports>,
    pub(super) report: Arc<RoundReport>,
}

impl<'a> Active<'a> {
    pub(super) fn start(reports: &'a Mutex<Reports>, scope: &Scope, requested: Option<Arc<RoundReport>>, from_loop: bool) -> Self {
        let report = reports.lock().unwrap().start(scope, requested, from_loop);
        Self { reports, report }
    }
}

impl Drop for Active<'_> {
    fn drop(&mut self) {
        // Early exits skip all peers still pending. On panic an incomplete result must stay incomplete.
        if !std::thread::panicking() {
            self.report.finish();
        }
        self.reports.lock().unwrap().active = None;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn repeated_requests_share_the_pending_and_active_round() {
        let whole = Scope::default();
        let mut reports = Reports::default();
        let (requested, start) = reports.request(&whole);
        assert!(start);
        for _ in 0..3 {
            let (receipt, start) = reports.request(&whole);
            assert!(!start && Arc::ptr_eq(&requested, &receipt));
        }
        assert!(reports.has_whole_request());
        let active = reports.start(&whole, None, true);
        assert!(Arc::ptr_eq(&requested, &active));
        let peer = Scope { peer: Some("one".into()), ..Scope::default() };
        for scope in [&whole, &peer, &whole] {
            let (receipt, start) = reports.request(scope);
            assert!(!start && Arc::ptr_eq(&requested, &receipt));
        }
        assert!(!reports.has_whole_request());
        assert!(reports.queued.is_empty());
    }

    #[test]
    fn a_finished_contact_phase_does_not_answer_whole_peer_or_kind_taps() {
        let whole = Scope::default();
        for scope in [
            whole.clone(),
            Scope { peer: Some("phone".into()), ..Scope::default() },
            Scope { shares: Some(vec!["notes".into()]), ..Scope::default() },
        ] {
            let mut reports = Reports::default();
            let active = reports.start(&whole, None, true);
            active.finish();
            let (queued, start) = reports.request(&scope);
            assert!(start && !Arc::ptr_eq(&active, &queued));
            let (same, start) = reports.request(&scope);
            assert!(!start && Arc::ptr_eq(&queued, &same));
        }
    }

    #[tokio::test(start_paused = true)]
    async fn deadline_keeps_known_failures_and_leaves_unfinished_contacts_pending() {
        let scope = Scope::default();
        let report = RoundReport::new(scope.clone());
        report.contact("one", Contact::Unreachable, BTreeSet::new());
        let started = tokio::time::Instant::now();
        let expected = vec!["one".into(), "two".into()];
        let reply = report.reply(&scope, expected, started + WAIT).await;
        assert_eq!(started.elapsed(), WAIT);
        assert_eq!(reply["round"]["complete"], false);
        assert_eq!(reply["round"]["contacts"], json!({"one": "unreachable", "two": "pending"}));
    }

    #[tokio::test(start_paused = true)]
    async fn stopping_replies_to_requests_that_will_never_get_a_round() {
        let scope = Scope::default();
        let mut reports = Reports::default();
        let (queued, _) = reports.request(&scope);
        reports.stopped();
        let started = tokio::time::Instant::now();
        let reply = queued.reply(&scope, vec!["peer".into()], started + WAIT).await;
        assert_eq!(started.elapsed(), Duration::ZERO);
        assert_eq!(reply["round"]["blocked"], "stopping");
        assert_eq!(reply["round"]["contacts"], json!({"peer": "skipped"}));
        assert!(!reports.has_whole_request());
    }
}
