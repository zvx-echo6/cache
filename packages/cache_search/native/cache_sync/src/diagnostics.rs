//! Diagnostic-only native ingress. No filesystem, protocol, callback or runtime.
//! The app supplies one source identity and all capacities; producers never wait on this buffer.

#[cfg(not(feature = "diagnostics"))]
pub(crate) struct EngineGuard;
#[cfg(not(feature = "diagnostics"))]
impl EngineGuard {
    pub(crate) fn new() -> Self {
        Self
    }
    pub(crate) fn generation(&self) -> u64 {
        0
    }
}
#[cfg(not(feature = "diagnostics"))]
pub(crate) fn control(args: &serde_json::Value) -> serde_json::Value {
    serde_json::json!({"schemaVersion":1,"streamId":args.get("streamId"),
        "generation":args.get("generation").or_else(||args.get("expectedGeneration")),
        "status":"unsupported","records":[]})
}
#[cfg(all(test, not(feature = "diagnostics")))]
#[test]
fn feature_disabled_control_is_explicit_and_does_not_open_an_engine() {
    let args = serde_json::json!({"schemaVersion":1,"action":"start","streamId":1,"generation":2,"maxRecords":8,"maxBytes":65536,"maxBatchBytes":8192,"maxMappings":8});
    let reply = control(&args);
    assert_eq!(reply["status"], "unsupported");
    assert_eq!(reply["records"], serde_json::json!([]));
    assert_eq!(reply["streamId"], 1);
}
#[cfg(feature = "diagnostics")]
pub(crate) use enabled::{control, EngineGuard};

#[cfg(feature = "diagnostics")]
mod enabled {
    use arc_swap::ArcSwapOption;
    use serde_json::{json, Value};
    use std::{
        collections::{HashMap, VecDeque},
        sync::{
            atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering},
            Arc, Mutex, OnceLock,
        },
        time::{Instant, SystemTime, UNIX_EPOCH},
    };
    use tracing::{
        field::{Field, Visit},
        span::{Attributes, Id, Record as SpanRecord},
        Event, Subscriber,
    };
    use tracing_subscriber::{
        layer::{Context, SubscriberExt},
        registry::LookupSpan,
        Layer,
    };

    const SAFE: u64 = (1 << 53) - 1;
    const TARGET: &str = "cache::diagnostics";
    // Reserve the complete empty envelope, largest safe53 values, all loss/coverage fields.
    // The real serialized size is checked before ANY record is removed by drain.
    const ENVELOPE_RESERVE: usize = 2048;
    const MEASURES: [&str; 34] = [
        "elapsedNs",
        "queuedNs",
        "runNs",
        "bytes",
        "verifiedBytes",
        "publishedBytes",
        "requestedStartChunk",
        "requestedEndChunk",
        "windowCount",
        "skippedWindowCount",
        "attemptCount",
        "nativeMemberCount",
        "queueItems",
        "queueBytes",
        "retainedBytes",
        "rttMs",
        "rateBytesPerSecond",
        "nativeStatusCode",
        "controlKindCode",
        "interfaceKindCode",
        "localSpeedClassCode",
        "remoteSpeedClassCode",
        "droppedRecords",
        "suppressedRecords",
        "coalescedEvents",
        "requestKindCode",
        "transportKindCode",
        "requestFailureCode",
        "providerVerdictCode",
        "responseSubmissionCode",
        "rnsLinkAlias",
        "requestSubscriptionId",
        "selectedSessionId",
        "sessionSubscriptionId",
    ];
    const FLAGS: [&str; 14] = [
        "eligibleNode",
        "runtimeBindingPresent",
        "pathKnown",
        "nativeMembersKnown",
        "policyIpAllowed",
        "radioEnabled",
        "dialed",
        "keeper",
        "inbound",
        "localAssociationKnown",
        "remoteAssociationKnown",
        "resultApplied",
        "coverageAvailable",
        "nativeDataOpen",
    ];
    static CURRENT: OnceLock<Arc<ArcSwapOption<Source>>> = OnceLock::new();
    static CONTROL: Mutex<()> = Mutex::new(());
    // 1 installed, 2 foreign subscriber. Never replace a subscriber or install LogTracer.
    static SUBSCRIBER: OnceLock<u8> = OnceLock::new();
    static ENGINES: AtomicUsize = AtomicUsize::new(0);
    static ENGINE_IDS: AtomicU64 = AtomicU64::new(0);

    fn publication() -> &'static Arc<ArcSwapOption<Source>> {
        CURRENT.get_or_init(|| Arc::new(ArcSwapOption::empty()))
    }
    fn next(counter: &AtomicU64) -> Option<u64> {
        counter
            .try_update(Ordering::AcqRel, Ordering::Relaxed, |n| {
                (n < SAFE).then_some(n + 1)
            })
            .ok()
            .map(|n| n + 1)
    }
    fn count(counter: &AtomicU64) {
        let _ = next(counter);
    }
    fn positive(args: &Value, key: &str) -> Option<u64> {
        args.get(key)?.as_u64().filter(|n| (1..=SAFE).contains(n))
    }
    fn cap(args: &Value, key: &str) -> Option<usize> {
        usize::try_from(positive(args, key)?).ok()
    }
    fn valid_reason(n: u64) -> bool {
        matches!(n,0..=7|10..=11|20..=28|30..=35|40..=47|50..=53|60..=76|80..=82|90..=96)
    }

    #[derive(Clone)]
    struct Fields {
        operation: u64,
        phase: u64,
        outcome: u64,
        reason: u64,
        engine: Option<u64>,
        node: Option<u64>,
        adapter: Option<u64>,
        // Producer-only generated lifetime namespace/token. Never serialized.
        object_kind: Option<u64>,
        object_generation: Option<u64>,
        rns_link_token: Option<u64>,
        rns_link_supplied: bool,
        measures: [Option<u64>; 34],
        flags: [Option<bool>; 14],
    }
    impl Default for Fields {
        fn default() -> Self {
            Self {
                operation: 0, phase: 0, outcome: 0, reason: 0,
                engine: None, node: None, adapter: None,
                object_kind: None, object_generation: None,
                rns_link_token: None, rns_link_supplied: false,
                measures: [None; 34], flags: [None; 14],
            }
        }
    }
    impl Visit for Fields {
        // Deliberately do NOT format Debug, strings, errors, raw IDs or unknown fields.
        fn record_debug(&mut self, _: &Field, _: &dyn std::fmt::Debug) {}
        fn record_u64(&mut self, f: &Field, n: u64) {
            if n > SAFE {
                return;
            }
            match f.name() {
                "operationCode" => self.operation = n,
                "phaseCode" => self.phase = n,
                "outcomeCode" => self.outcome = n,
                "reasonCode" => self.reason = n,
                "engineGeneration" if n > 0 => self.engine = Some(n),
                "nodeGeneration" if n > 0 => self.node = Some(n),
                "adapterGeneration" if n > 0 => self.adapter = Some(n),
                "objectKindCode" if (1..=9).contains(&n) => self.object_kind = Some(n),
                "objectGeneration" if n > 0 => self.object_generation = Some(n),
                "rnsLinkToken" => {
                    self.rns_link_supplied=true;
                    self.rns_link_token=(n>0).then_some(n);
                },
                "rnsLinkAlias" => {}, // Only the source-local mapper may populate this measure.
                name => {
                    if let Some(i) = MEASURES.iter().position(|s| *s == name) {
                        self.measures[i] = Some(n);
                    }
                }
            }
        }
        fn record_i64(&mut self, f: &Field, n: i64) {
            if let Ok(n) = u64::try_from(n) {
                self.record_u64(f, n);
            }
        }
        fn record_bool(&mut self, f: &Field, b: bool) {
            if let Some(i) = FLAGS.iter().position(|s| *s == f.name()) {
                self.flags[i] = Some(b);
            }
        }
    }
    impl Fields {
        fn valid(&self) -> bool {
            (1..=18).contains(&self.operation)
                && (1..=8).contains(&self.phase)
                && self.outcome <= 9
                && valid_reason(self.reason)
                && self.measures[25].is_none_or(|n| n <= 8)
                && self.measures[26].is_none_or(|n| n <= 2)
                && self.measures[27].is_none_or(|n| matches!(n,0..=3|10..=17|20..=30|40..=45|50..=55))
                && self.measures[28].is_none_or(|n| n <= 8)
                && self.measures[29].is_none_or(|n| n <= 2)
                && self.measures[30].is_none_or(|n| (1..=SAFE).contains(&n))
        }
        fn inherit(&mut self, p: &Self) {
            self.engine = self.engine.or(p.engine);
            self.node = self.node.or(p.node);
            self.adapter = self.adapter.or(p.adapter);
            if !self.rns_link_supplied {
                self.rns_link_token=p.rns_link_token;
                self.rns_link_supplied=p.rns_link_supplied;
            }
            if self.object_kind.is_none() && self.object_generation.is_none() {
                self.object_kind = p.object_kind;
                self.object_generation = p.object_generation;
            }
            for i in [25, 26, 31, 32, 33] {
                self.measures[i] = self.measures[i].or(p.measures[i]);
            }
            for i in [0, 1, 3, 4] {
                self.flags[i] = self.flags[i].or(p.flags[i]);
            }
        }
    }
    struct Entry {
        sequence: u64,
        nanos: u64,
        span: Option<u64>,
        parent: Option<u64>,
        link: Option<(u64, u64, u64)>,
        fields: Fields,
    }
    impl Entry {
        fn json(&self) -> Value {
            let f = &self.fields;
            let mut v = json!({"sequence":self.sequence,"monotonicNanos":self.nanos,
                "operationCode":f.operation,"phaseCode":f.phase,"outcomeCode":f.outcome,"reasonCode":f.reason,
                "links":[],"measures":{},"flags":{}});
            if let Some((stream, generation, span)) = self.link {
                v["links"] = json!([{"streamId":stream,"generation":generation,"span":span}]);
            }
            for (k, n) in [
                ("span", self.span),
                ("parent", self.parent),
                ("engineGeneration", f.engine),
                ("nodeGeneration", f.node),
                ("adapterGeneration", f.adapter),
            ] {
                if let Some(n) = n {
                    v[k] = json!(n);
                }
            }
            for (k, n) in MEASURES.iter().zip(f.measures) {
                if let Some(n) = n {
                    v["measures"][*k] = json!(n);
                }
            }
            for (k, b) in FLAGS.iter().zip(f.flags) {
                if let Some(b) = b {
                    v["flags"][*k] = json!(b);
                }
            }
            v
        }
    }
    #[derive(Default)]
    struct Loss {
        full: AtomicU64,
        contended: AtomicU64,
        oversize: AtomicU64,
        mappings: AtomicU64,
        coalesced: AtomicU64,
    }
    struct Ring {
        records: VecDeque<Entry>,
        objects: HashMap<(u64, u64), u64>,
    }
    struct Producing<'a>(&'a AtomicUsize);
    impl Drop for Producing<'_> {
        fn drop(&mut self) {
            self.0.fetch_sub(1, Ordering::AcqRel);
        }
    }
    struct Source {
        id: u64,
        generation: u64,
        start: Instant,
        wall: u64,
        active: AtomicBool,
        producers: AtomicUsize,
        attempts: AtomicU64,
        aliases: AtomicU64,
        live_mappings: AtomicU64,
        drained_final: AtomicBool,
        loss: Loss,
        max_records: usize,
        max_bytes: usize,
        max_batch: usize,
        max_mappings: u64,
        ring: Mutex<Ring>,
        subscriber: bool,
    }
    impl Source {
        fn new(
            id: u64,
            generation: u64,
            max_records: usize,
            max_bytes: usize,
            max_batch: usize,
            max_mappings: u64,
            subscriber: bool,
        ) -> Self {
            Self {
                id,
                generation,
                start: Instant::now(),
                wall: SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .map(|d| d.as_millis().min(SAFE as u128) as u64)
                    .unwrap_or(0),
                active: AtomicBool::new(true),
                producers: AtomicUsize::new(0),
                attempts: AtomicU64::new(0),
                aliases: AtomicU64::new(0),
                live_mappings: AtomicU64::new(0),
                drained_final: AtomicBool::new(false),
                loss: Loss::default(),
                max_records,
                max_bytes,
                max_batch,
                max_mappings,
                ring: Mutex::new(Ring {
                    records: VecDeque::new(),
                    objects: HashMap::new(),
                }),
                subscriber,
            }
        }
        fn producer(&self) -> Option<Producing<'_>> {
            if !self.active.load(Ordering::Acquire) {
                return None;
            }
            self.producers.fetch_add(1, Ordering::AcqRel);
            let guard = Producing(&self.producers);
            if !self.active.load(Ordering::Acquire) {
                return None;
            }
            Some(guard)
        }
        fn alias(&self) -> Option<u64> {
            let _producer = self.producer()?;
            if self
                .live_mappings
                .try_update(Ordering::AcqRel, Ordering::Relaxed, |n| {
                    (n < self.max_mappings).then_some(n + 1)
                })
                .is_err()
            {
                count(&self.loss.mappings);
                return None;
            }
            let alias = next(&self.aliases);
            if alias.is_none() {
                self.live_mappings.fetch_sub(1, Ordering::AcqRel);
                count(&self.loss.mappings);
            }
            alias
        }
        fn object_alias(&self, fields: &Fields) -> Option<u64> {
            let key = fields.object_kind.zip(fields.object_generation)?;
            let _producer = self.producer()?;
            let Ok(mut ring) = self.ring.try_lock() else {
                let _ = next(&self.attempts);
                count(&self.loss.contended);
                return None;
            };
            if let Some(alias) = ring.objects.get(&key) {
                return Some(*alias);
            }
            let alias = self.alias()?;
            ring.objects.insert(key, alias);
            drop(ring);
            // This is a newly observed local relationship, never a fabricated object start.
            let mut observed = fields.clone();
            observed.phase = 7;
            observed.outcome = 0;
            observed.reason = 0;
            observed.flags[9] = Some(true);
            self.push(observed, Some(alias), None);
            Some(alias)
        }
        fn push(&self, fields: Fields, span: Option<u64>, parent: Option<u64>) {
            self.push_link(fields, span, parent, None);
        }
        fn push_link(
            &self,
            mut fields: Fields,
            span: Option<u64>,
            parent: Option<u64>,
            link: Option<(u64, u64, u64)>,
        ) {
            if !self.active.load(Ordering::Acquire) || !fields.valid() {
                return;
            }
            let Some(_producing) = self.producer() else {
                return;
            };
            let Ok(mut ring) = self.ring.try_lock() else {
                let _ = next(&self.attempts);
                count(&self.loss.contended);
                return;
            };
            if !self.active.load(Ordering::Acquire) {
                return;
            }
            let Some(sequence) = next(&self.attempts) else {
                self.active.store(false, Ordering::Release);
                return;
            };
            let Ok(nanos) = u64::try_from(self.start.elapsed().as_nanos()) else {
                count(&self.loss.oversize);
                return;
            };
            if nanos > SAFE {
                count(&self.loss.oversize);
                return;
            }
            // Merge only progress with the SAME known local span/direction; no peer/timing inference.
            if fields.operation == 6 && fields.phase == 4 && span.is_some() {
                if let Some(i) = ring.records.iter().rposition(|e| {
                    e.span == span
                        && e.fields.operation == 6
                        && e.fields.phase == 4
                        && e.fields.flags[8] == fields.flags[8]
                }) {
                    let mut prior = ring.records.remove(i).unwrap();
                    prior.fields.measures[3] = prior.fields.measures[3]
                        .zip(fields.measures[3])
                        .map(|(a, b)| a.saturating_add(b).min(SAFE));
                    prior.sequence = sequence;
                    prior.nanos = nanos;
                    ring.records.push_back(prior);
                    count(&self.loss.coalesced);
                    return;
                }
            }
            if ring.records.len() >= self.max_records
                || ring
                    .records
                    .len()
                    .saturating_add(1)
                    .saturating_mul(std::mem::size_of::<Entry>())
                    > self.max_bytes
            {
                count(&self.loss.full);
                return;
            }
            // The producer token is generated from the actual RNS LinkId and never serialized.
            // Namespace 10 is private to this per-source bounded map; it is not a global link ID.
            if let Some(token)=fields.rns_link_token {
                let key=(10,token);
                let alias=ring.objects.get(&key).copied().or_else(|| {
                    let alias=self.alias()?; ring.objects.insert(key,alias); Some(alias)
                });
                fields.measures[30]=alias;
            }
            // Assign sequence under the admission lock: concurrent drains cannot expose reordered records.
            ring.records.push_back(Entry {
                sequence,
                nanos,
                span,
                parent,
                link,
                fields,
            });
        }
        fn coverage(&self) -> Value {
            let (state, reason) = if self.subscriber { (2, 0) } else { (3, 4) };
            // Match CacheSync's target dependency and rns_transport adapter cfg, not
            // PRNS's wider backend support. Capability says nothing about radio readiness.
            let full_origins = cfg!(any(
                target_os = "android",
                target_os = "ios",
                all(target_os = "linux", feature = "bluetooth")
            ));
            // The reviewed feature closure enables the core/interfaces/FFI origin hooks
            // together with this adapter. Portable PrnsEvent observations remain in
            // CacheRns without it, but are not complete upstream-origin coverage.
            let (prns_state, prns_reason) = if full_origins {
                (state, reason)
            } else {
                (0, 3)
            };
            let (rns_state, rns_reason) = if cfg!(any(
                target_os = "linux",
                target_os = "android",
                target_os = "ios"
            )) {
                (state, reason)
            } else {
                (0, 3)
            };
            let (ble_state, ble_reason) = if full_origins {
                (state, reason)
            } else {
                (4, 3)
            };
            json!([{"componentCode":1,"stateCode":prns_state,"reasonCode":prns_reason},{"componentCode":2,"stateCode":rns_state,"reasonCode":rns_reason},
                {"componentCode":3,"stateCode":state,"reasonCode":reason},{"componentCode":4,"stateCode":ble_state,"reasonCode":ble_reason}])
        }
        fn status(&self) -> &'static str {
            if self.active.load(Ordering::Acquire) {
                "recording"
            } else {
                "stopped"
            }
        }
        fn reply(&self) -> Value {
            json!({"schemaVersion":1,"streamId":self.id,"generation":self.generation,"status":self.status(),"coverage":self.coverage(),"clockDomain":"rustProcessMonotonic","wallAnchorMillis":self.wall,"monotonicAnchorNanos":0})
        }
        fn envelope(&self) -> Value {
            let mut v = self.reply();
            // v2 adds closed typed request/provider measures and recording-local RNS link aliases.
            // ACK/control negotiation stays at v1; legacy consumers must reject v2 explicitly.
            v["schemaVersion"] = json!(2);
            v["firstSequence"] = Value::Null;
            v["lastSequence"] = Value::Null;
            v["producedThrough"] = json!(self.attempts.load(Ordering::Acquire));
            v["loss"] = json!({"bufferFull":self.loss.full.load(Ordering::Relaxed),"contended":self.loss.contended.load(Ordering::Relaxed),"oversize":self.loss.oversize.load(Ordering::Relaxed),"evicted":0,"mappingExhausted":self.loss.mappings.load(Ordering::Relaxed),"coalesced":self.loss.coalesced.load(Ordering::Relaxed)});
            v["records"] = json!([]);
            v["more"] = json!(false);
            v
        }
    }
    #[derive(Clone)]
    struct Owner {
        // None means the object/span predates recording, NOT a link to an arbitrary recording.
        source: Option<Arc<Source>>,
        alias: Option<u64>,
        parent: Option<u64>,
        fields: Fields,
        terminal: Arc<AtomicBool>,
    }
    struct NativeLayer {
        current: Arc<ArcSwapOption<Source>>,
    }
    impl<S: Subscriber + for<'a> LookupSpan<'a>> Layer<S> for NativeLayer {
        fn enabled(&self, metadata: &tracing::Metadata<'_>, _: Context<'_, S>) -> bool {
            metadata.target() == TARGET
        }
        fn on_new_span(&self, attrs: &Attributes<'_>, id: &Id, ctx: Context<'_, S>) {
            if attrs.metadata().target() != TARGET {
                return;
            }
            let mut fields = Fields::default();
            attrs.record(&mut fields);
            if !(1..=18).contains(&fields.operation) {
                return;
            }
            let parent = attrs.parent().and_then(|id| ctx.span(id)).or_else(|| {
                if attrs.is_contextual() {
                    ctx.lookup_current()
                } else {
                    None
                }
            });
            let parent = parent.and_then(|s| {
                s.scope()
                    .find_map(|s| s.extensions().get::<Owner>().cloned())
            });
            if let Some(p) = &parent {
                fields.inherit(&p.fields);
            }
            // An explicit old owner never falls through to the currently published generation.
            let source = parent.as_ref().and_then(|p| p.source.clone()).or_else(|| {
                self.current
                    .load_full()
                    .filter(|s| s.active.load(Ordering::Acquire))
            });
            let alias = source
                .as_ref()
                .filter(|s| s.active.load(Ordering::Acquire))
                .and_then(|s| s.alias());
            let object = source.as_ref().and_then(|s| s.object_alias(&fields));
            let parent = parent
                .filter(|p| {
                    p.source
                        .as_ref()
                        .zip(source.as_ref())
                        .is_some_and(|(p, s)| Arc::ptr_eq(p, s))
                })
                .and_then(|p| p.alias);
            fields.phase = 1;
            fields.outcome = 0;
            fields.flags[9] = Some(parent.is_some() || object.is_some());
            if let Some(s) = &source {
                if alias.is_some() {
                    let link = object.map(|object| (s.id, s.generation, object));
                    s.push_link(fields.clone(), alias, parent, link);
                }
            }
            let owner = Owner {
                source,
                alias,
                parent,
                fields,
                terminal: Arc::new(AtomicBool::new(false)),
            };
            if let Some(span) = ctx.span(id) {
                span.extensions_mut().insert(owner);
            }
        }
        fn on_record(&self, id: &Id, values: &SpanRecord<'_>, ctx: Context<'_, S>) {
            if let Some(span) = ctx.span(id) {
                if let Some(owner) = span.extensions_mut().get_mut::<Owner>() {
                    values.record(&mut owner.fields);
                }
            }
        }
        fn on_event(&self, event: &Event<'_>, ctx: Context<'_, S>) {
            // Target check happens BEFORE visiting; no generic upstream formatting or extraction.
            if event.metadata().target() != TARGET {
                return;
            }
            let mut fields = Fields::default();
            event.record(&mut fields);
            if !fields.valid() {
                return;
            }
            let span = event.parent().and_then(|id| ctx.span(id)).or_else(|| {
                if event.is_contextual() {
                    ctx.lookup_current()
                } else {
                    None
                }
            });
            let owner = span.and_then(|s| {
                s.scope()
                    .find_map(|s| s.extensions().get::<Owner>().cloned())
            });
            if let Some(owner) = owner {
                fields.inherit(&owner.fields);
                fields.flags[9] = Some(owner.alias.is_some());
                if fields.phase == 6 && fields.operation == owner.fields.operation {
                    owner.terminal.store(true, Ordering::Release);
                }
                // A pre-recording object's known local fields may be retained, but its missing
                // begin/parent are never fabricated. A stopped source is never rebound.
                // Request/hello spans capture source ownership at ingress, including recording OFF.
                // Persistent platform object callbacks retain their existing observational fallback.
                let source = if matches!(owner.fields.operation,11|12|16) {owner.source}
                    else {owner.source.or_else(|| self.current.load_full())};
                if let Some(s) = source {
                    s.push(fields, owner.alias, owner.parent);
                }
            } else if let Some(source) = self.current.load_full() {
                fields.flags[9] = Some(false);
                source.push(fields, None, None);
            }
        }
        fn on_follows_from(&self, id: &Id, follows: &Id, ctx: Context<'_, S>) {
            let a = ctx
                .span(id)
                .and_then(|s| s.extensions().get::<Owner>().cloned());
            let b = ctx
                .span(follows)
                .and_then(|s| s.extensions().get::<Owner>().cloned());
            if let (Some(a), Some(b)) = (a, b) {
                if let (Some(source), Some(other), Some(alias), Some(target)) =
                    (a.source.as_ref(), b.source.as_ref(), a.alias, b.alias)
                {
                    if Arc::ptr_eq(source, other) {
                        let mut f = a.fields;
                        f.phase = 7;
                        f.outcome = 0;
                        f.reason = 0;
                        source.push_link(
                            f,
                            Some(alias),
                            a.parent,
                            Some((source.id, source.generation, target)),
                        );
                    }
                }
            }
        }
        fn on_close(&self, id: Id, ctx: Context<'_, S>) {
            let owner = ctx
                .span(&id)
                .and_then(|s| s.extensions().get::<Owner>().cloned());
            if let Some(owner) = owner {
                if owner.alias.is_some() {
                    if let Some(s) = &owner.source {
                        s.live_mappings.fetch_sub(1, Ordering::AcqRel);
                    }
                }
                if !owner.terminal.swap(true, Ordering::AcqRel) {
                    let mut f = owner.fields;
                    f.phase = 6;
                    f.outcome = 9;
                    f.reason = 1;
                    if let Some(s) = owner.source {
                        s.push(f, owner.alias, owner.parent);
                    }
                }
            }
        }
    }
    fn install() -> bool {
        *SUBSCRIBER.get_or_init(|| {
            if tracing::subscriber::set_global_default(tracing_subscriber::registry().with(
                NativeLayer {
                    current: publication().clone(),
                },
            ))
            .is_ok()
            {
                1
            } else {
                2
            }
        }) == 1
    }
    pub(crate) struct EngineGuard {
        pub(crate) generation: u64,
    }
    impl EngineGuard {
        pub(crate) fn new() -> Self {
            ENGINES.fetch_add(1, Ordering::AcqRel);
            Self {
                generation: next(&ENGINE_IDS).unwrap_or(0),
            }
        }
        pub(crate) fn generation(&self) -> u64 {
            self.generation
        }
    }
    impl Drop for EngineGuard {
        fn drop(&mut self) {
            if ENGINES.fetch_sub(1, Ordering::AcqRel) == 1 {
                if let Some(source) = publication().load_full() {
                    source.active.store(false, Ordering::Release);
                }
            }
        }
    }
    fn rejection(args: &Value, status: &str) -> Value {
        json!({"schemaVersion":1,"streamId":args.get("streamId"),"generation":args.get("expectedGeneration").or_else(||args.get("generation")),"status":status,"records":[]})
    }
    pub(crate) fn control(args: &Value) -> Value {
        control_on(
            args,
            publication(),
            &CONTROL,
            ENGINES.load(Ordering::Acquire),
            install,
        )
    }
    fn control_on(
        args: &Value,
        current: &ArcSwapOption<Source>,
        control: &Mutex<()>,
        engines: usize,
        subscriber: impl FnOnce() -> bool,
    ) -> Value {
        let Some(id) = positive(args, "streamId") else {
            return rejection(args, "unsupported");
        };
        if args.get("schemaVersion").and_then(Value::as_u64) != Some(1) {
            return rejection(args, "unsupported");
        }
        let Some(action) = args.get("action").and_then(Value::as_str) else {
            return rejection(args, "unsupported");
        };
        let Some(generation) = positive(
            args,
            if action == "start" {
                "generation"
            } else {
                "expectedGeneration"
            },
        ) else {
            return rejection(args, "unsupported");
        };
        // Only explicit control calls serialize; producers only use their Source and try_lock.
        let Ok(_control) = control.lock() else {
            return rejection(args, "unavailable");
        };
        let published = current.load_full();
        if action == "start" {
            if let Some(s) = &published {
                if s.id == id && s.generation == generation {
                    return s.reply();
                }
                let drained = s.ring.lock().is_ok_and(|r| r.records.is_empty());
                if s.active.load(Ordering::Acquire)
                    || s.producers.load(Ordering::Acquire) != 0
                    || !drained
                    || !s.drained_final.load(Ordering::Acquire)
                {
                    return rejection(args, "staleGeneration");
                }
            }
            let (Some(records), Some(bytes), Some(batch), Some(mappings)) = (
                cap(args, "maxRecords"),
                cap(args, "maxBytes"),
                cap(args, "maxBatchBytes"),
                positive(args, "maxMappings"),
            ) else {
                return rejection(args, "unsupported");
            };
            if bytes < std::mem::size_of::<Entry>() || batch < ENVELOPE_RESERVE || engines == 0 {
                return rejection(args, "unavailable");
            }
            let source = Arc::new(Source::new(
                id,
                generation,
                records,
                bytes,
                batch,
                mappings,
                subscriber(),
            ));
            let reply = source.reply();
            current.store(Some(source));
            return reply;
        }
        let Some(source) = published.filter(|s| s.id == id && s.generation == generation) else {
            return rejection(args, "staleGeneration");
        };
        if action == "stop" {
            source.active.store(false, Ordering::Release);
            return source.reply();
        }
        if action != "drain" {
            return rejection(args, "unsupported");
        }
        let (Some(limit), Some(bytes)) = (cap(args, "maxRecords"), cap(args, "maxBatchBytes"))
        else {
            return rejection(args, "unsupported");
        };
        if limit > source.max_records || bytes > source.max_batch || bytes < ENVELOPE_RESERVE {
            return rejection(args, "unsupported");
        }
        let Ok(mut ring) = source.ring.lock() else {
            return rejection(args, "unavailable");
        };
        let mut v = source.envelope();
        if serde_json::to_vec(&v).map_or(true, |v| v.len() > bytes) {
            return rejection(args, "unsupported");
        }
        let mut selected: usize = 0;
        for entry in ring.records.iter().take(limit) {
            v["records"].as_array_mut().unwrap().push(entry.json());
            v["firstSequence"] = json!(ring.records.front().map(|e| e.sequence));
            v["lastSequence"] = json!(entry.sequence);
            if serde_json::to_vec(&v).map_or(true, |v| v.len() > bytes) {
                v["records"].as_array_mut().unwrap().pop();
                v["lastSequence"] = json!(ring
                    .records
                    .get(selected.wrapping_sub(1))
                    .map(|e| e.sequence));
                if selected == 0 {
                    v["firstSequence"] = Value::Null;
                }
                break;
            }
            selected += 1;
        }
        // An individually unrepresentable record is explicit loss, never an endless more=true loop.
        if selected == 0 && !ring.records.is_empty() {
            ring.records.pop_front();
            count(&source.loss.oversize);
            v["loss"]["oversize"] = json!(source.loss.oversize.load(Ordering::Relaxed));
        } else {
            ring.records.drain(..selected);
        }
        let more = !ring.records.is_empty() || source.producers.load(Ordering::Acquire) != 0;
        v["more"] = json!(more);
        if !more && !source.active.load(Ordering::Acquire) {
            source.drained_final.store(true, Ordering::Release);
        }
        v
    }

    #[cfg(test)]
    mod tests {
        use super::*;
        fn source() -> Arc<Source> {
            Arc::new(Source::new(11, 12, 8, 65536, 8192, 32, true))
        }
        fn fields() -> Fields {
            Fields {
                operation: 12,
                phase: 6,
                outcome: 1,
                ..Fields::default()
            }
        }
        #[test]
        fn stopped_and_late_producers_do_not_enter_a_new_source() {
            let old = source();
            old.push(fields(), None, None);
            old.active.store(false, Ordering::Release);
            let new = source();
            let t = std::thread::spawn({
                let old = old.clone();
                move || old.push(fields(), None, None)
            });
            t.join().unwrap();
            assert_eq!(old.attempts.load(Ordering::Relaxed), 1);
            assert_eq!(new.attempts.load(Ordering::Relaxed), 0);
        }
        #[test]
        fn full_and_contended_loss_stay_with_the_owning_source() {
            let s = source();
            let lock = s.ring.lock().unwrap();
            s.push(fields(), None, None);
            drop(lock);
            for _ in 0..10 {
                s.push(fields(), None, None);
            }
            assert_eq!(s.loss.contended.load(Ordering::Relaxed), 1);
            assert_eq!(s.loss.full.load(Ordering::Relaxed), 2);
            assert_eq!(s.attempts.load(Ordering::Relaxed), 11);
            assert_eq!(s.ring.lock().unwrap().records.len(), 8);
        }
        #[test]
        fn catalog_and_json_have_no_open_string_fields() {
            let s = source();
            s.push(fields(), None, None);
            let r = s.ring.lock().unwrap();
            let v = r.records.front().unwrap().json();
            assert_eq!(v["operationCode"], 12);
            assert_eq!(v["outcomeCode"], 1);
            assert!(!serde_json::to_string(&v).unwrap().contains("error"));
            assert!(!Fields {
                operation: 99,
                ..fields()
            }
            .valid());
            assert!(!valid_reason(999));
        }

        fn start(id: u64, generation: u64) -> Value {
            json!({"schemaVersion":1,"action":"start","streamId":id,"generation":generation,"maxRecords":8,"maxBytes":65536,"maxBatchBytes":8192,"maxMappings":8})
        }
        fn drain(id: u64, generation: u64) -> Value {
            json!({"schemaVersion":1,"action":"drain","streamId":id,"expectedGeneration":generation,"maxRecords":2,"maxBatchBytes":4096})
        }
        fn stop(id: u64, generation: u64) -> Value {
            json!({"schemaVersion":1,"action":"stop","streamId":id,"expectedGeneration":generation})
        }
        fn call(current: &ArcSwapOption<Source>, lock: &Mutex<()>, args: &Value) -> Value {
            control_on(args, current, lock, 1, || true)
        }
        #[test]
        fn pagination_keeps_pending_records_and_cumulative_loss() {
            let current = ArcSwapOption::empty();
            let lock = Mutex::new(());
            assert_eq!(call(&current, &lock, &start(1, 2))["status"], "recording");
            let source = current.load_full().unwrap();
            for _ in 0..7 {
                source.push(fields(), None, None);
            }
            let a = call(&current, &lock, &drain(1, 2));
            let b = call(&current, &lock, &drain(1, 2));
            assert_eq!(a["producedThrough"], 7);
            assert_eq!(a["lastSequence"], 2);
            assert_eq!(a["more"], true);
            assert_eq!(b["firstSequence"], 3);
            assert_eq!(b["lastSequence"], 4);
            assert_eq!(b["loss"], a["loss"]);
            assert!(serde_json::to_vec(&a).unwrap().len() <= 4096);
        }
        #[test]
        fn stale_controls_never_expose_or_mutate_current_source() {
            let current = ArcSwapOption::empty();
            let lock = Mutex::new(());
            call(&current, &lock, &start(1, 2));
            let source = current.load_full().unwrap();
            source.push(fields(), None, None);
            for args in [drain(9, 10), stop(9, 10)] {
                let v = call(&current, &lock, &args);
                assert_eq!(v["status"], "staleGeneration");
                assert_eq!(v["streamId"], 9);
                assert_eq!(v["records"], json!([]));
                assert_eq!(v.as_object().unwrap().len(), 5);
            }
            assert!(source.active.load(Ordering::Acquire));
            assert_eq!(source.ring.lock().unwrap().records.len(), 1);
        }
        #[test]
        fn stopped_owner_is_idempotent_and_blocks_replacement_until_final_drain() {
            let current = ArcSwapOption::empty();
            let lock = Mutex::new(());
            call(&current, &lock, &start(1, 2));
            current.load_full().unwrap().push(fields(), None, None);
            call(&current, &lock, &stop(1, 2));
            assert_eq!(call(&current, &lock, &start(1, 2))["status"], "stopped");
            assert_eq!(
                call(&current, &lock, &start(3, 4))["status"],
                "staleGeneration"
            );
            let last = call(&current, &lock, &drain(1, 2));
            assert_eq!(last["more"], false);
            assert_eq!(call(&current, &lock, &start(3, 4))["status"], "recording");
            assert_eq!(
                call(&current, &lock, &drain(1, 2))["status"],
                "staleGeneration"
            );
        }
        #[test]
        fn concurrent_stop_and_late_callback_cannot_increment_the_new_source() {
            let current = Arc::new(ArcSwapOption::empty());
            let lock = Mutex::new(());
            call(&current, &lock, &start(1, 2));
            let old = current.load_full().unwrap();
            let barrier = Arc::new(std::sync::Barrier::new(2));
            let worker = std::thread::spawn({
                let old = old.clone();
                let barrier = barrier.clone();
                move || {
                    barrier.wait();
                    for _ in 0..32 {
                        old.push(fields(), None, None);
                    }
                }
            });
            call(&current, &lock, &stop(1, 2));
            barrier.wait();
            worker.join().unwrap();
            let last = call(&current, &lock, &drain(1, 2));
            assert_eq!(last["more"], false);
            call(&current, &lock, &start(3, 4));
            old.push(fields(), None, None);
            assert_eq!(
                current
                    .load_full()
                    .unwrap()
                    .attempts
                    .load(Ordering::Acquire),
                0
            );
        }
        #[test]
        fn invalid_ids_caps_and_infeasible_envelopes_do_not_allocate_a_source() {
            let current = ArcSwapOption::empty();
            let lock = Mutex::new(());
            for (key, value) in [
                ("streamId", json!(SAFE + 1)),
                ("generation", json!(0)),
                ("maxBatchBytes", json!(2047)),
                ("maxRecords", json!(-1)),
                ("maxBytes", json!(1)),
                ("maxMappings", json!(1.5)),
            ] {
                let mut args = start(1, 2);
                args[key] = value;
                let v = call(&current, &lock, &args);
                assert!(matches!(
                    v["status"].as_str(),
                    Some("unsupported" | "unavailable")
                ));
                assert!(current.load_full().is_none());
            }
        }
        #[test]
        fn foreign_coverage_is_unavailable_and_runtime_off_produces_nothing() {
            let current = ArcSwapOption::empty();
            let lock = Mutex::new(());
            let reply = control_on(&start(1, 2), &current, &lock, 1, || false);
            assert_eq!(reply["coverage"][2]["stateCode"], 3);
            assert_eq!(reply["coverage"][2]["reasonCode"], 4);
            let source = current.load_full().unwrap();
            source.active.store(false, Ordering::Release);
            source.push(fields(), None, None);
            assert_eq!(source.attempts.load(Ordering::Acquire), 0);
            assert_eq!(
                control_on(
                    &start(3, 4),
                    &ArcSwapOption::empty(),
                    &Mutex::new(()),
                    0,
                    || true
                )["status"],
                "unavailable"
            );
        }
        #[cfg(all(target_os = "linux", not(feature = "bluetooth")))]
        #[test]
        fn no_ble_build_reports_partial_prns_and_unsupported_ble_coverage() {
            let recording = source().coverage();
            assert_eq!(
                recording,
                json!([
                    {"componentCode":1,"stateCode":0,"reasonCode":3},
                    {"componentCode":2,"stateCode":2,"reasonCode":0},
                    {"componentCode":3,"stateCode":2,"reasonCode":0},
                    {"componentCode":4,"stateCode":4,"reasonCode":3}
                ])
            );
            let foreign = control_on(
                &start(1, 2),
                &ArcSwapOption::empty(),
                &Mutex::new(()),
                1,
                || false,
            );
            assert_eq!(
                foreign["coverage"],
                json!([
                    {"componentCode":1,"stateCode":0,"reasonCode":3},
                    {"componentCode":2,"stateCode":3,"reasonCode":4},
                    {"componentCode":3,"stateCode":3,"reasonCode":4},
                    {"componentCode":4,"stateCode":4,"reasonCode":3}
                ])
            );
        }
        #[cfg(any(
            target_os = "android",
            target_os = "ios",
            all(target_os = "linux", feature = "bluetooth")
        ))]
        #[test]
        fn compiled_ble_reports_full_coverage_or_foreign_subscriber_without_a_radio() {
            assert_eq!(
                source().coverage(),
                json!([
                    {"componentCode":1,"stateCode":2,"reasonCode":0},
                    {"componentCode":2,"stateCode":2,"reasonCode":0},
                    {"componentCode":3,"stateCode":2,"reasonCode":0},
                    {"componentCode":4,"stateCode":2,"reasonCode":0}
                ])
            );
            let foreign = control_on(
                &start(1, 2),
                &ArcSwapOption::empty(),
                &Mutex::new(()),
                1,
                || false,
            );
            assert_eq!(
                foreign["coverage"],
                json!([
                    {"componentCode":1,"stateCode":3,"reasonCode":4},
                    {"componentCode":2,"stateCode":3,"reasonCode":4},
                    {"componentCode":3,"stateCode":3,"reasonCode":4},
                    {"componentCode":4,"stateCode":3,"reasonCode":4}
                ])
            );
        }
        #[test]
        fn apple_control_selection_fields_and_origin_link_survive_native_drain() {
            let source = Arc::new(Source::new(31, 1, 64, 262144, 65536, 64, true));
            let current = Arc::new(ArcSwapOption::from(Some(source.clone())));
            let subscriber = tracing_subscriber::registry().with(NativeLayer { current });
            tracing::subscriber::with_default(subscriber, || {
                let origin = tracing::info_span!(target:"cache::diagnostics", "selected_write",
                    operationCode=5u64,requestSubscriptionId=17u64,
                    selectedSessionId=23u64,sessionSubscriptionId=17u64);
                let _origin_enter = origin.enter();
                let control = tracing::info_span!(target:"cache::diagnostics", "control_receive",operationCode=4u64);
                control.follows_from(origin.id());
                let _control_enter = control.enter();
                for code in [1101u64, 1102u64] {
                    tracing::info!(target:"cache::diagnostics",operationCode=5u64,phaseCode=6u64,
                        outcomeCode=2u64,reasonCode=43u64,nativeStatusCode=code,nativeDataOpen=true);
                }
            });
            let ring = source.ring.lock().unwrap();
            let records: Vec<_> = ring.records.iter().map(Entry::json).collect();
            let refusals: Vec<_> = records.iter().filter(|r| r["reasonCode"] == 43).collect();
            assert_eq!(refusals.len(), 2);
            for (row, code) in refusals.iter().zip([1101, 1102]) {
                assert_eq!(row["measures"]["nativeStatusCode"], code);
                assert_eq!(row["measures"]["requestSubscriptionId"], 17);
                assert_eq!(row["measures"]["selectedSessionId"], 23);
                assert_eq!(row["measures"]["sessionSubscriptionId"], 17);
                assert_eq!(row["flags"]["nativeDataOpen"], true);
                assert!(row["span"].as_u64().is_some());
                assert!(row["parent"].as_u64().is_some());
            }
            assert!(records.iter().any(|r| r["phaseCode"] == 7
                && r["links"].as_array().is_some_and(|links| links.len() == 1)));
        }

        #[test]
        fn request_catalog_and_recording_local_link_alias_are_closed_and_bounded() {
            for n in [0,1,2,3,10,17,20,30,40,45,50,55] {
                let mut f=fields();f.measures[27]=Some(n);assert!(f.valid());
            }
            for n in [4,9,18,31,39,46,49,56] {
                let mut f=fields();f.measures[27]=Some(n);assert!(!f.valid());
            }
            for (index,limit) in [(28,8),(29,2)] {
                let mut f=fields();f.measures[index]=Some(limit);assert!(f.valid());
                f.measures[index]=Some(limit+1);assert!(!f.valid());
            }
            let mut parent=fields();parent.rns_link_token=Some(99);parent.rns_link_supplied=true;
            let mut unknown=fields();unknown.rns_link_supplied=true;unknown.inherit(&parent);
            assert_eq!(unknown.rns_link_token,None,"explicit unknown must not borrow a parent link");
            let a=source();let b=source();
            for source in [&a,&b] {
                let mut f=fields();f.rns_link_token=Some(987654321);
                source.push(f.clone(),None,None);source.push(f,None,None);
                let r=source.ring.lock().unwrap();let first=r.records[0].json();let second=r.records[1].json();
                assert_eq!(first["measures"]["rnsLinkAlias"],second["measures"]["rnsLinkAlias"]);
                assert!(first["measures"]["rnsLinkAlias"].as_u64().unwrap()>0);
                let text=serde_json::to_string(&first).unwrap();assert!(!text.contains("987654321"));assert!(!text.contains("rnsLinkToken"));
            }
            let bounded=source();
            for n in 1..=(bounded.max_mappings+2) {
                let mut f=fields();f.rns_link_token=Some(n);bounded.push(f,None,None);
                let mut ring=bounded.ring.lock().unwrap();
                if n>bounded.max_mappings {assert!(ring.records.back().unwrap().json()["measures"].get("rnsLinkAlias").is_none());}
                ring.records.clear();
            }
            assert!(bounded.loss.mappings.load(Ordering::Relaxed)>0);
            assert!(bounded.ring.lock().unwrap().objects.len() as u64<=bounded.max_mappings);
        }

        #[cfg(feature="test-hooks")]
        #[test]
        fn deferred_provider_keeps_ingress_source_across_stop_and_off_to_start() {
            let current=Arc::new(ArcSwapOption::empty());let lock=Mutex::new(());
            let subscriber=tracing_subscriber::registry().with(NativeLayer{current:current.clone()});
            tracing::subscriber::with_default(subscriber,|| {
                assert_eq!(call(&current,&lock,&start(71,1))["status"],"recording");
                let old=current.load_full().unwrap();
                let response=cache_rns::test_capture_provider_diagnostics();
                call(&current,&lock,&stop(71,1));
                // Explicitly drain the old stopped source before replacing it (normal contract).
                let mut args=drain(71,1);args["maxRecords"]=json!(8);call(&current,&lock,&args);
                assert_eq!(call(&current,&lock,&start(72,1))["status"],"recording");
                let new=current.load_full().unwrap();let before=new.attempts.load(Ordering::Relaxed);
                response();assert_eq!(new.attempts.load(Ordering::Relaxed),before);
                assert!(!old.active.load(Ordering::Acquire));
                call(&current,&lock,&stop(72,1));call(&current,&lock,&drain(72,1));
                current.store(None);
                let off_response=cache_rns::test_capture_provider_diagnostics();
                assert_eq!(call(&current,&lock,&start(73,1))["status"],"recording");
                let live=current.load_full().unwrap();let before=live.attempts.load(Ordering::Relaxed);
                off_response();assert_eq!(live.attempts.load(Ordering::Relaxed),before);
                let absent=tracing::subscriber::with_default(tracing::subscriber::NoSubscriber::default(),cache_rns::test_capture_provider_diagnostics);
                absent();assert_eq!(live.attempts.load(Ordering::Relaxed),before);
            });
        }

        #[cfg(feature="test-hooks")]
        #[test]
        fn typed_request_fixture_production_emitters_to_real_drain() {
            let id=std::env::var("CACHE_DIAG_SOURCE_ID").ok().map(|s|s.parse::<u64>().unwrap()).unwrap_or(901);
            let generation=std::env::var("CACHE_DIAG_GENERATION").ok().map(|s|s.parse::<u64>().unwrap()).unwrap_or(7);
            let current=Arc::new(ArcSwapOption::empty());let lock=Mutex::new(());
            let mut args=start(id,generation);args["maxRecords"]=json!(128);args["maxMappings"]=json!(128);args["maxBytes"]=json!(262144);args["maxBatchBytes"]=json!(65536);
            let ack=call(&current,&lock,&args);assert_eq!(ack["status"],"recording");assert_eq!(ack["schemaVersion"],1);
            let subscriber=tracing_subscriber::registry().with(NativeLayer{current:current.clone()});
            tracing::subscriber::with_default(subscriber,cache_rns::test_emit_typed_request_diagnostics);
            assert_eq!(call(&current,&lock,&stop(id,generation))["status"],"stopped");
            let mut args=drain(id,generation);args["maxRecords"]=json!(128);args["maxBatchBytes"]=json!(65536);
            let batch=call(&current,&lock,&args);assert_eq!(batch["more"],false);assert_eq!(batch["schemaVersion"],2);
            let records=batch["records"].as_array().unwrap();
            for code in [2,10,11,12,14,15] {assert!(records.iter().any(|r|r["measures"]["requestFailureCode"]==code));}
            for verdict in 1..=8 {assert!(records.iter().any(|r|r["measures"]["providerVerdictCode"]==verdict));}
            assert!(records.iter().any(|r|r["reasonCode"]==68 && r["measures"].get("requestFailureCode").is_none()));
            assert!(records.iter().any(|r|r.get("span").is_some() && r["measures"].get("rnsLinkAlias").is_some()));
            let text=serde_json::to_string_pretty(&batch).unwrap();
            for private in ["PRIVATE_TYPED_CANARY","PRIVATE_KEY_CANARY","rnsLinkToken","raw_error","raw_key"] {assert!(!text.contains(private));}
            if let Ok(path)=std::env::var("CACHE_DIAG_FIXTURE_PATH") {std::fs::write(path,text).unwrap();}
        }

        #[cfg(any(target_os="linux",target_os="android",target_os="ios"))]
        #[test]
        fn candidate_decisions_preserve_typed_verdicts_parent_and_source_fences() {
            use crate::transport::RouteProbe;
            let current=Arc::new(ArcSwapOption::empty());let lock=Mutex::new(());
            let subscriber=tracing_subscriber::registry().with(NativeLayer{current:current.clone()});
            tracing::subscriber::with_default(subscriber,|| {
                let mut begin=start(81,1);begin["maxRecords"]=json!(128);begin["maxBatchBytes"]=json!(65536);
                assert_eq!(call(&current,&lock,&begin)["status"],"recording");
                let engine=tracing::info_span!(target:"cache::diagnostics","engine",operationCode=17u64,engineGeneration=7u64);
                let probe=tracing::info_span!(target:"cache::diagnostics",parent:&engine,"transport_request",operationCode=12u64,requestKindCode=0u64,raw_peer="PRIVATE_PROBE_PEER");
                let results=[RouteProbe::observed(Some("PRIVATE_ROUTE".into())),RouteProbe::Failed,RouteProbe::Idle,RouteProbe::Unknown,RouteProbe::Connected(Some("PRIVATE_LEGACY_ROUTE".into()))];
                for transport in [1,2] {
                    for result in &results {crate::rns_transport::diagnostic_probe_candidate(&probe,transport,result);}
                }
                call(&current,&lock,&stop(81,1));
                let mut args=drain(81,1);args["maxRecords"]=json!(128);args["maxBatchBytes"]=json!(65536);
                let batch=call(&current,&lock,&args);assert_eq!(batch["more"],false);assert_eq!(batch["streamId"],81);assert_eq!(batch["generation"],1);
                let records=batch["records"].as_array().unwrap();
                let parent=records.iter().find(|r|r["operationCode"]==17 && r["phaseCode"]==1).unwrap()["span"].clone();
                let owner=records.iter().find(|r|r["operationCode"]==12 && r["phaseCode"]==1).unwrap()["span"].clone();
                let decisions:Vec<_>=records.iter().filter(|r|r["operationCode"]==12 && r["phaseCode"]==5).collect();assert_eq!(decisions.len(),10);
                for transport in [1,2] {
                    let values:Vec<_>=decisions.iter().filter(|r|r["measures"]["transportKindCode"]==transport).map(|r| {
                        assert_eq!(r["span"],owner);assert_eq!(r["parent"],parent);assert_eq!(r["engineGeneration"],7);
                        assert_eq!(r["measures"]["requestKindCode"],0);assert_eq!(r["flags"]["localAssociationKnown"],true);
                        assert!(r["flags"].get("resultApplied").is_none());
                        (r["outcomeCode"].as_u64().unwrap(),r["reasonCode"].as_u64().unwrap())
                    }).collect();
                    assert_eq!(values,[(1,0),(2,1),(5,0),(9,1),(9,0)]);
                }
                let text=serde_json::to_string(&batch).unwrap();
                for private in ["PRIVATE_PROBE_PEER","PRIVATE_ROUTE","PRIVATE_LEGACY_ROUTE","raw_peer"] {assert!(!text.contains(private));}
                let off=tracing::info_span!(target:"cache::diagnostics",parent:None,"transport_request",operationCode=12u64,requestKindCode=0u64);
                assert_eq!(call(&current,&lock,&start(82,2))["status"],"recording");
                let unrelated=tracing::info_span!(target:"cache::diagnostics",parent:None,"unrelated",operationCode=17u64);
                let before=current.load_full().unwrap().attempts.load(Ordering::Relaxed);
                {
                    let _entered=unrelated.enter();
                    crate::rns_transport::diagnostic_probe_candidate(&probe,2,&results[0]);
                    crate::rns_transport::diagnostic_probe_candidate(&off,1,&RouteProbe::Failed);
                    crate::rns_transport::diagnostic_probe_candidate(&tracing::Span::none(),2,&results[0]);
                }
                drop(probe);drop(engine);drop(off);
                assert_eq!(current.load_full().unwrap().attempts.load(Ordering::Relaxed),before,"old/OFF probes must not enter the successor recording");
            });
        }

        #[cfg(any(target_os="linux",target_os="android",target_os="ios"))]
        #[test]
        fn verified_progress_consumer_preserves_publication_owner_and_source() {
            let current=Arc::new(ArcSwapOption::empty());let lock=Mutex::new(());
            let subscriber=tracing_subscriber::registry().with(NativeLayer{current:current.clone()});
            tracing::subscriber::with_default(subscriber,|| {
                let mut begin=start(91,1);begin["maxRecords"]=json!(128);begin["maxBatchBytes"]=json!(65536);begin["maxMappings"]=json!(32);
                assert_eq!(call(&current,&lock,&begin)["status"],"recording");
                {
                    let ingress=tracing::info_span!(target:"cache::diagnostics","consumer_test",operationCode=17u64);
                    let _entered=ingress.enter();
                    crate::route_health_tests::verified_progress_consumer_fixture();
                }
                let mapping=tracing::info_span!(target:"cache::diagnostics",parent:None,"file_publish",operationCode=16u64);
                let mut high=0;
                for (i,via) in [Some("wifi"),Some("reticulum"),Some("entry:PRIVATE_ENTRY"),Some("relay"),Some("direct"),Some("bluetooth"),Some("Bluetooth"),Some("PRIVATE_UNKNOWN"),None].into_iter().enumerate() {
                    crate::diagnostic_verified_progress(&mapping,&mut high,i as u64+1,via,true);
                }
                drop(mapping);
                let retired=tracing::info_span!(target:"cache::diagnostics",parent:None,"file_publish",operationCode=16u64);
                call(&current,&lock,&stop(91,1));
                let mut args=drain(91,1);args["maxRecords"]=json!(128);args["maxBatchBytes"]=json!(65536);
                let batch=call(&current,&lock,&args);assert_eq!(batch["more"],false);assert_eq!(batch["streamId"],91);assert_eq!(batch["generation"],1);
                let records=batch["records"].as_array().unwrap();
                let publication=records.iter().find(|r|r["operationCode"]==16 && r["phaseCode"]==6 && r["measures"]["publishedBytes"]==768*1024).unwrap();
                let progress:Vec<_>=records.iter().filter(|r|r["operationCode"]==15 && r["span"]==publication["span"]).collect();
                assert_eq!(progress.len(),3,"heartbeats and duplicate verified bytes must not emit progress");
                for (record,(bytes,carrier,owned)) in progress.iter().zip([(256*1024,1,true),(512*1024,0,true),(768*1024,2,false)]) {
                    assert_eq!(record["phaseCode"],4);assert_eq!(record["outcomeCode"],1);
                    assert_eq!(record["parent"],publication["parent"]);assert!(record["parent"].as_u64().is_some());
                    assert_eq!(record["engineGeneration"],publication["engineGeneration"]);assert!(record["engineGeneration"].as_u64().is_some_and(|n|n>0));
                    assert_eq!(record["measures"]["verifiedBytes"],bytes);assert_eq!(record["measures"]["requestKindCode"],7);
                    assert_eq!(record["measures"]["transportKindCode"],carrier);assert_eq!(record["flags"]["resultApplied"],owned);
                }
                let families:Vec<_>=records.iter().filter(|r|r["operationCode"]==15 && r["span"]!=publication["span"]).map(|r|r["measures"]["transportKindCode"].as_u64().unwrap()).collect();
                assert_eq!(families,[1,1,1,2,2,1,0,0,0]);
                let text=serde_json::to_string(&batch).unwrap();
                for private in ["PRIVATE_PROVIDER","PRIVATE_DISPLAY","PRIVATE_SHARE","PRIVATE_FILE","PRIVATE_NAME","PRIVATE_FOLDER","PRIVATE_ENTRY","PRIVATE_UNKNOWN"] {assert!(!text.contains(private));}
                let off=tracing::info_span!(target:"cache::diagnostics",parent:None,"file_publish",operationCode=16u64);
                assert_eq!(call(&current,&lock,&start(92,2))["status"],"recording");
                let unrelated=tracing::info_span!(target:"cache::diagnostics",parent:None,"unrelated",operationCode=17u64);
                let before=current.load_full().unwrap().attempts.load(Ordering::Relaxed);
                {
                    let _entered=unrelated.enter();let mut high=0;
                    crate::diagnostic_verified_progress(&retired,&mut high,1,Some("direct"),true);
                    crate::diagnostic_verified_progress(&off,&mut high,2,Some("direct"),true);
                    crate::diagnostic_verified_progress(&tracing::Span::none(),&mut high,3,Some("direct"),true);
                    crate::diagnostic_verified_progress(&unrelated,&mut high,4,Some("direct"),true);
                }
                drop(retired);drop(off);
                assert_eq!(current.load_full().unwrap().attempts.load(Ordering::Relaxed),before,"OFF, disabled and unrelated publication parents must not rebind");
            });
        }

        #[test]
        fn no_debug_or_private_string_is_formatted_or_retained() {
            struct Private;
            impl std::fmt::Debug for Private {
                fn fmt(&self, _: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                    panic!("private Debug must never run")
                }
            }
            let current = Arc::new(ArcSwapOption::empty());
            let source = source();
            current.store(Some(source.clone()));
            let subscriber = tracing_subscriber::registry().with(NativeLayer { current });
            tracing::subscriber::with_default(subscriber, || {
                tracing::info!(target:"unrelated",secret=?Private);
                tracing::info!(target:"cache::diagnostics",operationCode=12u64,phaseCode=6u64,outcomeCode=1u64,reasonCode=0u64,secret=?Private,raw_path="private-canary");
            });
            let ring = source.ring.lock().unwrap();
            assert_eq!(ring.records.len(), 1);
            assert!(
                !serde_json::to_string(&ring.records.front().unwrap().json())
                    .unwrap()
                    .contains("private-canary")
            );
        }
        #[test]
        fn actual_follows_from_is_local_and_span_close_is_completed_unknown() {
            let current = Arc::new(ArcSwapOption::empty());
            let source = source();
            current.store(Some(source.clone()));
            let subscriber = tracing_subscriber::registry().with(NativeLayer { current });
            tracing::subscriber::with_default(subscriber, || {
                let parent =
                    tracing::info_span!(target:"cache::diagnostics","handshake",operationCode=4u64);
                let physical =
                    tracing::info_span!(target:"cache::diagnostics","physical",operationCode=3u64);
                physical.follows_from(parent.id());
                drop(physical);
                drop(parent);
            });
            let ring = source.ring.lock().unwrap();
            assert!(ring
                .records
                .iter()
                .any(|e| e.fields.phase == 7 && e.link.is_some()));
            assert!(ring
                .records
                .iter()
                .any(|e| e.fields.phase == 6 && e.fields.outcome == 9));
            assert_eq!(source.live_mappings.load(Ordering::Acquire), 0);
        }
        #[test]
        fn progress_coalesces_only_with_the_same_known_span_and_direction() {
            let source = source();
            let mut f = fields();
            f.operation = 6;
            f.phase = 4;
            f.outcome = 0;
            f.measures[3] = Some(10);
            f.flags[8] = Some(true);
            source.push(f.clone(), Some(1), None);
            source.push(f.clone(), Some(1), None);
            source.push(f, Some(2), None);
            let ring = source.ring.lock().unwrap();
            assert_eq!(ring.records.len(), 2);
            assert_eq!(ring.records[0].fields.measures[3], Some(20));
            assert_eq!(source.loss.coalesced.load(Ordering::Acquire), 1);
            assert_eq!(source.attempts.load(Ordering::Acquire), 3);
        }

        #[cfg(feature = "bluetooth")]
        #[test]
        fn pinned_handshake_reports_the_true_abort_before_incompatible_collapse() {
            use personal_rns::interfaces::bluetooth_auto::{
                AndroidHost, BleIdentity, CloseReason, Control, DiscoveryGroupSet, Endpoint,
                Handshake, HandshakeOutcome, HandshakeRole, LinkCapabilities,
            };
            let current = Arc::new(ArcSwapOption::empty());
            let source = source();
            current.store(Some(source.clone()));
            let subscriber = tracing_subscriber::registry().with(NativeLayer { current });
            tracing::subscriber::with_default(subscriber, || {
                let local = personal_rns::interfaces::bluetooth_auto::LocalPeer {
                    identity: BleIdentity::new([1; 16]),
                    endpoint: Endpoint::Android(AndroidHost::Android),
                    capabilities: LinkCapabilities {
                        l2cap: None,
                        link_mtu: 517,
                    },
                    discovery_groups: DiscoveryGroupSet::reticulum().hashes(),
                };
                let (mut handshake, hello) = Handshake::begin(HandshakeRole::Dialer, local, None);
                // A dialer receiving Hello is the exact wrong-phase branch, not a group inference.
                let reaction = handshake.absorb(local, hello.unwrap());
                assert_eq!(
                    reaction.outcome,
                    HandshakeOutcome::Aborted(CloseReason::Incompatible)
                );
                assert_eq!(
                    reaction.reply,
                    Some(Control::Close {
                        reason: CloseReason::Incompatible
                    })
                );
                let group = personal_rns::interfaces::DiscoveryGroupId::parse("diagnostic-fixture")
                    .unwrap();
                let other = personal_rns::interfaces::bluetooth_auto::LocalPeer {
                    identity: BleIdentity::new([2; 16]),
                    discovery_groups: DiscoveryGroupSet::singleton(group).unwrap().hashes(),
                    ..local
                };
                let (_, hello) = Handshake::begin(HandshakeRole::Dialer, other, None);
                let (mut listener, _) = Handshake::begin(HandshakeRole::Listener, local, None);
                let mismatch = listener.absorb(local, hello.unwrap());
                assert_eq!(
                    mismatch.outcome,
                    HandshakeOutcome::Aborted(CloseReason::Incompatible)
                );
                let (_, hello) = Handshake::begin(HandshakeRole::Dialer, local, None);
                assert_eq!(
                    listener.absorb(local, hello.unwrap()).outcome,
                    HandshakeOutcome::Aborted(CloseReason::SelfConnection)
                );
                assert_eq!(
                    listener
                        .absorb(
                            local,
                            Control::Close {
                                reason: CloseReason::DuplicateLink
                            }
                        )
                        .outcome,
                    HandshakeOutcome::Aborted(CloseReason::DuplicateLink)
                );
            });
            let ring = source.ring.lock().unwrap();
            for reason in [25, 26, 27, 28] {
                assert!(ring
                    .records
                    .iter()
                    .any(|e| e.fields.operation == 4 && e.fields.reason == reason));
            }
        }

        #[test]
        fn a_live_object_gets_a_fresh_generation_alias_for_new_operations() {
            let current = Arc::new(ArcSwapOption::empty());
            let lock = Mutex::new(());
            let dispatch =
                tracing::Dispatch::new(tracing_subscriber::registry().with(NativeLayer {
                    current: current.clone(),
                }));
            tracing::dispatcher::with_default(&dispatch, || {
                call(&current, &lock, &start(1, 2));
                let old = tracing::info_span!(target:"cache::diagnostics","receive_a",operationCode=6u64,objectKindCode=9u64,objectGeneration=77u64);
                let a = current.load_full().unwrap();
                call(&current, &lock, &stop(1, 2));
                while call(&current, &lock, &drain(1, 2))["more"] == true {}
                assert_eq!(call(&current, &lock, &start(3, 4))["status"], "recording");
                let new = tracing::info_span!(target:"cache::diagnostics","receive_b",operationCode=6u64,objectKindCode=9u64,objectGeneration=77u64);
                tracing::info!(target:"cache::diagnostics",parent:&new,operationCode=6u64,phaseCode=6u64,outcomeCode=1u64,reasonCode=0u64);
                let b = current.load_full().unwrap();
                let before = b.attempts.load(Ordering::Acquire);
                let worker = std::thread::spawn({
                    let old = old.clone();
                    let dispatch = dispatch.clone();
                    move || {
                        tracing::dispatcher::with_default(&dispatch, || {
                            tracing::info!(target:"cache::diagnostics",parent:&old,operationCode=6u64,phaseCode=6u64,outcomeCode=1u64,reasonCode=0u64);
                        })
                    }
                });
                worker.join().unwrap();
                assert_eq!(b.attempts.load(Ordering::Acquire), before);
                assert!(!Arc::ptr_eq(&a, &b));
                assert_ne!((a.id, a.generation), (b.id, b.generation));
                assert!(a.ring.lock().unwrap().objects.contains_key(&(9, 77)));
                let ring = b.ring.lock().unwrap();
                assert!(ring.objects.contains_key(&(9, 77)));
                assert!(ring.records.iter().any(|e| e.fields.phase == 1));
                assert!(ring.records.iter().all(|e| e
                    .link
                    .is_none_or(|(id, generation, _)| id == 3 && generation == 4)));
                for entry in &ring.records {
                    let v = entry.json();
                    assert!(v.get("objectGeneration").is_none());
                    assert!(v.get("objectKindCode").is_none());
                }
            });
        }
        #[tokio::test]
        async fn a_receive_admitted_before_stop_stays_old_when_data_arrives_later() {
            use std::{future::Future, task::Poll};
            use tracing::{instrument::WithSubscriber, Instrument};
            let current = Arc::new(ArcSwapOption::empty());
            let lock = Mutex::new(());
            let dispatch =
                tracing::Dispatch::new(tracing_subscriber::registry().with(NativeLayer {
                    current: current.clone(),
                }));
            call(&current, &lock, &start(1, 2));
            let span = tracing::dispatcher::with_default(
                &dispatch,
                || tracing::info_span!(target:"cache::diagnostics","blocking_receive",operationCode=6u64,objectKindCode=9u64,objectGeneration=77u64),
            );
            let (tx, mut rx) = tokio::sync::mpsc::channel::<u8>(1);
            let work=async move {assert_eq!(rx.recv().await,Some(1));tracing::info!(target:"cache::diagnostics",operationCode=6u64,phaseCode=6u64,outcomeCode=1u64,reasonCode=0u64);}.instrument(span).with_subscriber(dispatch);
            let mut work = Box::pin(work);
            std::future::poll_fn(|cx| {
                assert!(work.as_mut().poll(cx).is_pending());
                Poll::Ready(())
            })
            .await;
            call(&current, &lock, &stop(1, 2));
            while call(&current, &lock, &drain(1, 2))["more"] == true {}
            call(&current, &lock, &start(3, 4));
            let b = current.load_full().unwrap();
            tx.send(1).await.unwrap();
            work.await;
            assert_eq!(b.attempts.load(Ordering::Acquire), 0);
            assert!(b.ring.lock().unwrap().records.is_empty());
        }
        #[test]
        fn equal_tokens_in_distinct_object_namespaces_never_become_one_owner() {
            let source = source();
            let mut a = fields();
            a.object_kind = Some(1);
            a.object_generation = Some(7);
            let mut b = a.clone();
            b.object_kind = Some(2);
            let x = source.object_alias(&a).unwrap();
            let y = source.object_alias(&b).unwrap();
            assert_ne!(x, y);
            assert_eq!(source.object_alias(&a), Some(x));
            assert_eq!(source.ring.lock().unwrap().objects.len(), 2);
        }
        #[test]
        fn callbacks_without_an_admitted_owner_keep_association_unknown() {
            let current = Arc::new(ArcSwapOption::empty());
            let source = source();
            current.store(Some(source.clone()));
            let subscriber = tracing_subscriber::registry().with(NativeLayer { current });
            tracing::subscriber::with_default(
                subscriber,
                || tracing::info!(target:"cache::diagnostics",operationCode=6u64,phaseCode=4u64,outcomeCode=0u64,reasonCode=1u64),
            );
            let ring = source.ring.lock().unwrap();
            let e = ring.records.front().unwrap();
            assert_eq!(e.fields.flags[9], Some(false));
            assert!(e.span.is_none() && e.parent.is_none() && e.link.is_none());
            assert!(
                e.fields.engine.is_none() && e.fields.node.is_none() && e.fields.adapter.is_none()
            );
        }
        #[test]
        fn lifecycle_alias_budget_and_contention_are_generation_owned_and_bounded() {
            let source = Source::new(1, 2, 8, 65536, 8192, 1, true);
            let mut f = fields();
            f.object_kind = Some(4);
            f.object_generation = Some(1);
            assert!(source.object_alias(&f).is_some());
            f.object_generation = Some(2);
            assert!(source.object_alias(&f).is_none());
            assert_eq!(source.ring.lock().unwrap().objects.len(), 1);
            assert_eq!(source.loss.mappings.load(Ordering::Acquire), 1);
            let _guard = source.ring.lock().unwrap();
            assert!(source.object_alias(&f).is_none());
            assert_eq!(source.loss.contended.load(Ordering::Acquire), 1);
        }

        // Process isolation is necessary only for standard tracing's immutable global subscriber.
        // This reuses the SAME libtest executable; no collector/test package or alternate graph.
        fn global_child(name: &str, marker: &str) -> bool {
            if std::env::var_os(marker).is_some() {
                return true;
            }
            let status = std::process::Command::new(std::env::current_exe().unwrap())
                .args(["--exact", name, "--test-threads=1"])
                .env(marker, "1")
                .status()
                .unwrap();
            assert_eq!(
                status.code(),
                Some(73),
                "exact isolated proof case must execute"
            );
            false
        }
        #[test]
        fn native_preserves_a_foreign_global_subscriber() {
            if !global_child(
                "diagnostics::enabled::tests::native_preserves_a_foreign_global_subscriber",
                "CACHE_NATIVE_FOREIGN_SUBSCRIBER_CHILD",
            ) {
                return;
            }
            tracing::subscriber::set_global_default(tracing_subscriber::registry()).unwrap();
            assert!(!install());
            assert!(tracing::dispatcher::get_default(|d| {
                d.is::<tracing_subscriber::Registry>()
            }));
            let source = Source::new(1, 2, 8, 65536, 8192, 8, false);
            assert_eq!(source.coverage()[2]["reasonCode"], 4);
            std::process::exit(73);
        }
        #[test]
        fn only_the_last_engine_guard_freezes_without_erasing_or_resuming() {
            if !global_child("diagnostics::enabled::tests::only_the_last_engine_guard_freezes_without_erasing_or_resuming","CACHE_NATIVE_ENGINE_LIFETIME_CHILD") {return;}
            assert_eq!(ENGINES.load(Ordering::Acquire), 0);
            let first = EngineGuard::new();
            let second = EngineGuard::new();
            assert_eq!(control(&start(1, 2))["status"], "recording");
            tracing::info!(target:"cache::diagnostics",operationCode=12u64,phaseCode=6u64,outcomeCode=1u64,reasonCode=0u64);
            let source = publication().load_full().unwrap();
            drop(first);
            assert!(source.active.load(Ordering::Acquire));
            drop(second);
            assert!(!source.active.load(Ordering::Acquire));
            assert!(!source.ring.lock().unwrap().records.is_empty());
            let already_opened = EngineGuard::new();
            assert_eq!(control(&start(1, 2))["status"], "stopped");
            assert_eq!(control(&drain(1, 2))["status"], "stopped");
            drop(already_opened);
            std::process::exit(73);
        }

        #[cfg(feature = "bluetooth")]
        #[test]
        fn actual_virtual_gatt_keeps_new_recordings_visible_on_live_objects() {
            if !global_child("diagnostics::enabled::tests::actual_virtual_gatt_keeps_new_recordings_visible_on_live_objects","CACHE_NATIVE_GATT_CONSUMER_CHILD") {return;}
            use cache_rns::bluetooth::{
                android_bridge, see_advert, share_a_circle, AndroidBleIngressAdmission, AndroidSession,
            };
            use cache_rns::{Asker, Config, Handler, RnsNode};
            use cache_store::keys::SecretKey;
            use std::time::Duration;
            struct Echo;
            impl Handler for Echo {
                fn request(
                    &self,
                    who: Asker,
                    _: &str,
                    bytes: Vec<u8>,
                ) -> cache_rns::BoxFut<anyhow::Result<Vec<u8>>> {
                    assert!(matches!(who, Asker::Linked(_)));
                    Box::pin(async move { Ok(bytes) })
                }
                fn notify(&self, _: cache_store::keys::PublicKey, _: Vec<u8>) {}
            }
            let _engine = EngineGuard::new();
            let begin = |id, generation| json!({"schemaVersion":1,"action":"start","streamId":id,"generation":generation,"maxRecords":4096,"maxBytes":4*1024*1024,"maxBatchBytes":131072,"maxMappings":512});
            assert_eq!(control(&begin(1, 2))["status"], "recording");
            let a_source = publication().load_full().unwrap();
            let rt = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(4)
                .enable_all()
                .build()
                .unwrap();
            rt.block_on(async {
                let (ka, kb) = (SecretKey::generate(), SecretKey::generate());
                let config = |key: &SecretKey, other: &SecretKey| Config {
                    device: key.clone(),
                    interfaces: vec![],
                    peers: vec![(
                        other.public(),
                        Some(cache_rns::destination_for(other).unwrap()),
                    )],
                    wifi_group: None,
                    paths: vec!["/proof".into()],
                    open_paths: vec![],
                    max_bytes: 64 * 1024,
                    blobs: None,
                    pair_local_tcp: false, members: Vec::new(), transport: true, entry_mode_roaming: false, ingress_control: true, route_dir: None, route_bluetooth: false,
                };
                let a = RnsNode::start(config(&ka, &kb), Arc::new(Echo))
                    .await
                    .unwrap();
                let b = RnsNode::start(config(&kb, &ka), Arc::new(Echo))
                    .await
                    .unwrap();
                share_a_circle(&a, &b); // cache: group-only-links
                let sa = AndroidSession::attach(&a, &ka).unwrap();
                let sb = AndroidSession::attach(&b, &kb).unwrap();
                let ab = android_bridge(sa.handle()).unwrap();
                let bb = android_bridge(sb.handle()).unwrap();
                let started = Instant::now();
                while ab.radio_state() == 0 || bb.radio_state() == 0 {
                    assert!(started.elapsed() < Duration::from_secs(10));
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
                ab.set_psm(0);
                bb.set_psm(0);
                assert!(ab.link_up(1, [2, 0, 0, 0, 0, 2], None, false));
                assert!(see_advert(&bb, &ab, [2, 0, 0, 0, 0, 1])); // cache: group-only-links
                assert!(bb.link_up(1, [2, 0, 0, 0, 0, 1], None, true));
                let pump = tokio::spawn(async move {
                    let mut bytes = vec![0; 4096];
                    loop {
                        for (from, to) in [(&ab, &bb), (&bb, &ab)] {
                            let n = from.control_out(1, &mut bytes);
                            if n > 0
                                && to.control_in(1, &bytes[..n])
                                    == AndroidBleIngressAdmission::Accepted
                            {
                                assert!(from.commit_control_out(1));
                            }
                            let n = from.data_out(1, &mut bytes);
                            if n > 0
                                && to.data_in(1, &bytes[..n])
                                    == AndroidBleIngressAdmission::Accepted
                            {
                                assert!(from.commit_data_out(1));
                            }
                        }
                        tokio::time::sleep(Duration::from_millis(1)).await;
                    }
                });
                let started = Instant::now();
                while !a.reachable(&kb.public()) || !b.reachable(&ka.public()) {
                    assert!(started.elapsed() < Duration::from_secs(30));
                    a.announce().await.unwrap();
                    b.announce().await.unwrap();
                    tokio::time::sleep(Duration::from_millis(200)).await;
                }
                let bytes: Vec<u8> = (0..8192).map(|i| (i % 251) as u8).collect();
                let first = b
                    .request(&ka.public(), "/proof", &bytes, Duration::from_secs(20))
                    .await
                    .unwrap();
                assert_eq!(blake3::hash(&first), blake3::hash(&bytes));
                assert_eq!(first, bytes);
                assert!(matches!(
                    a.via(&kb.public()),
                    Some(cache_rns::Via::Bluetooth)
                ));
                assert!(matches!(
                    b.via(&ka.public()),
                    Some(cache_rns::Via::Bluetooth)
                ));
                {
                    let ring = a_source.ring.lock().unwrap();
                    for operation in [4, 5, 6, 11, 12] {
                        assert!(
                            ring.records.iter().any(|e| e.fields.operation == operation),
                            "actual producer operation {operation}"
                        );
                    }
                }
                assert_eq!(control(&stop(1, 2))["status"], "stopped");
                let mut request = drain(1, 2);
                request["maxRecords"] = json!(256);
                request["maxBatchBytes"] = json!(131072);
                let mut done = false;
                for _ in 0..64 {
                    if control(&request)["more"] == false {
                        done = true;
                        break;
                    }
                }
                assert!(done);
                let stopped_attempts = a_source.attempts.load(Ordering::Acquire);
                assert_eq!(control(&begin(3, 4))["status"], "recording");
                let b_source = publication().load_full().unwrap();
                let reply = b
                    .request(&ka.public(), "/proof", &bytes, Duration::from_secs(20))
                    .await;
                pump.abort();
                let _ = pump.await;
                drop((sa, sb));
                a.stop();
                b.stop();
                let reply = reply.unwrap();
                assert_eq!(blake3::hash(&reply), blake3::hash(&bytes));
                assert_eq!(reply, bytes);
                assert_eq!(
                    a_source.attempts.load(Ordering::Acquire),
                    stopped_attempts,
                    "old source frozen"
                );
                let members: Vec<_> = a_source
                    .ring
                    .lock()
                    .unwrap()
                    .objects
                    .keys()
                    .filter(|(kind, _)| *kind == 9)
                    .copied()
                    .collect();
                let ring = b_source.ring.lock().unwrap();
                assert!(
                    members.iter().any(|key| ring.objects.contains_key(key)),
                    "same real runtime member observed with fresh recording alias"
                );
                assert!(ring.records.iter().any(|e| e.fields.operation == 6));
                assert!(ring.records.iter().any(|e| e.fields.operation == 12 && e.fields.outcome == 1),
                    "request success observation absent: contention={},full={},op12={:?}",
                    b_source.loss.contended.load(Ordering::Acquire),b_source.loss.full.load(Ordering::Acquire),
                    ring.records.iter().filter(|e|e.fields.operation==12).map(|e|(e.fields.phase,e.fields.outcome,e.fields.reason,e.span,e.parent)).collect::<Vec<_>>());
                assert!(ring.records.iter().all(|e| e
                    .link
                    .is_none_or(|(id, generation, _)| id == 3 && generation == 4)));
                drop(ring);
                assert_eq!(control(&stop(3, 4))["status"], "stopped");
            });
            drop(rt);
            drop(_engine);
            std::process::exit(73);
        }

        #[test]
        fn stale_engine_control_cannot_mutate_the_current_recording_by_observing_itself() {
            if !global_child("diagnostics::enabled::tests::stale_engine_control_cannot_mutate_the_current_recording_by_observing_itself","CACHE_NATIVE_ENGINE_CONTROL_CHILD") {return;}
            let dir = tempfile::tempdir().unwrap();
            let cfg=serde_json::from_value(json!({"dir":dir.path(),"name":"fixture","relay":false,"dht":false,"mdns":false,"lookup":false,"interval_secs":600,"reserve_bytes":0,"reticulum":false})).unwrap();
            let engine = crate::SyncEngine::open(cfg).unwrap();
            let deadline = Instant::now() + std::time::Duration::from_secs(5);
            while engine.call("status", &json!({})).unwrap()["rounds"]
                .as_u64()
                .unwrap_or(0)
                == 0
            {
                assert!(
                    Instant::now() < deadline,
                    "initial ordinary round completes"
                );
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
            assert_eq!(
                engine.call("diagnostics", &start(1, 2)).unwrap()["status"],
                "recording"
            );
            assert_eq!(
                engine.call("diagnostics", &stop(1, 2)).unwrap()["status"],
                "stopped"
            );
            assert_eq!(
                engine.call("diagnostics", &drain(1, 2)).unwrap()["more"],
                false
            );
            assert_eq!(
                engine.call("diagnostics", &start(3, 4)).unwrap()["status"],
                "recording"
            );
            let current = publication().load_full().unwrap();
            let before = current.attempts.load(Ordering::Acquire);
            let stale = engine.call("diagnostics", &drain(1, 2)).unwrap();
            assert_eq!(stale["status"], "staleGeneration");
            assert_eq!(current.attempts.load(Ordering::Acquire), before);
            assert!(current.ring.lock().unwrap().records.is_empty());
            engine.call("diagnostics", &stop(3, 4)).unwrap();
            engine.close();
            drop(dir); // The isolated proof exits deliberately; clean its owned store first.
            std::process::exit(73);
        }
    }
}
