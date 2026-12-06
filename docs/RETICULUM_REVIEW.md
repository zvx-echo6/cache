# Reticulum and Bluetooth: review and recovery work

Review date: **December 3, 2026 (America/Denver)**.

Baseline: **`624d530f9ccf578f77c80341095ca226cbf212aa`**, `Prepare corrected internal build74`, on
`fix/bluetooth-session-retirement-build74-20261204`.

Implementation branch: **`fix/reticulum-recovery-hardening-20261203`**. This document describes both the reviewed baseline
and the follow-up work. Source findings below refer to the baseline unless stated otherwise. Use
[the local validation guide](RETICULUM_LOCAL_VALIDATION.md) for the candidate's build and device gates.

## 1. Where the project stands

Cache has a substantial Reticulum implementation. Its native core uses PRNS for Reticulum identities, destinations,
announces, path discovery, links, requests and resources. It runs that network alongside iroh, serves the same Cache
application protocol on both, and stores content as verified, resumable chunks. Android and Apple have native Bluetooth
adapters. This is an integration and recovery project with real implementation behind it; the outstanding work is making
the transitions between those components reliable and proving them on physical devices. [S1][S2][S3]

The reviewed code contains several recoverability gaps. The clearest are missing restoration of local Reticulum Wi-Fi
after IP access returns, conflicting health-check deadlines, and Android Bluetooth failure paths that can retain a stale
operation or address reservation. Separate, conditional findings concern Apple data-channel readiness, moving an active
file between two Reticulum links, and fairness when checking several peers. These findings explain plausible failure
mechanisms. They do **not** identify the cause of a specific phone incident without its corresponding trace.

**Build 74's existing Tests workflow passed.** At the retained status observation, December 3 at 7:45 p.m. Mountain, its
TestFlight workflow was still running. Build 73's TestFlight workflow had completed successfully. A successful distribution
workflow does not tell us what is installed on either phone and does not prove Bluetooth delivery or bounded failover.
The installed versions must be recorded again for the next physical test. [C1][C2][C3]

This review focuses on sharing, Reticulum, Bluetooth, recovery, relevant CI and development documentation. It is not an
exhaustive security, performance or functional audit of every Cache module. Maps, language models, library ingestion and
other features are included only where they affect the reviewed build or workflow.

## 2. Branch, build and evidence inventory

| Item | Observed state | Meaning |
|---|---|---|
| `main` | `6de9bcc8d7b76ec0fb70bb67d305722bba977248`, build 59-era source | Reading only the default branch misses the current transport work. |
| Build 72 | `ad550b1db582fbc1f165ca3d99496bf39acf9aa9` | Existing Tests and TestFlight workflows passed. |
| Build 73 | `9150fc2bc564919fc7450eba160048a31e6b297d` | Included exact closed-session retirement; Tests failed in a Flutter library-disposal test, while Rust passed. |
| Build 74 | `624d530f9ccf578f77c80341095ca226cbf212aa` | Corrected that library lifecycle issue; existing Tests passed. |
| This branch | Based directly on build 74 | Recovery fixes, regressions, CI coverage and a local handoff; no new release number is assigned. |

The build 73 Flutter failure was `A LibrariesState was used after being disposed`, in `libraries_test.dart`. Build 74's
`54af3d31` repair addressed library-indexing continuations after disposal. Its Bluetooth session implementation otherwise
inherits the build 73 work. Do not interpret the unrelated Flutter failure as proof of a Bluetooth failure. [C1][C4][S4]

The repository contains useful implementation provenance, but some device evidence refers to an external `cache-status`
verification workspace that was unavailable to this review. Those records may exist elsewhere. This report does not replace missing
device measurements with commit messages or infer present installation state from an earlier preparation note.

### Recent repairs worth preserving

The work from builds 67 through 74 addresses notification backpressure, native Android subscription readiness, Apple
CONTROL notification retry, typed blob-refusal handling, authenticated route health, automatic recovery, verified resume,
Bluetooth setup ownership, Android service-database changes, and exact closed-session retirement. [S4][S5]

In particular, build 73's `030974b0` distinguishes a closed Apple listener session from a healthy incumbent before accepting
a replacement. Cleanup matches an exact session incarnation rather than broadly closing a device address. That distinction
must remain intact: an old callback must not destroy a replacement connection or a different peer's session. Build 74 is
therefore the starting point for these fixes, rather than an older Bluetooth branch. [S5]

## 3. Architecture and the meaning of full functionality

| Layer | Current responsibility | Evidence required to call it working |
|---|---|---|
| Flutter sharing policy | Permitted networks, peer setup, foreground/background lifecycle, status display | Correct policy reaches the native engine after connectivity and lifecycle changes. |
| `cache_sync` | Candidate selection, peer health, metadata sync, file fetching and retry | Authenticated responses and new verified content survive route changes. |
| `cache_rns` | Stable Reticulum identity, Cache authentication, request/resource handling, interface management | A valid Cache peer authenticates over a real Reticulum path. |
| PRNS runtime and interfaces | Path discovery, links, connector supervision and Bluetooth session admission | Replacement sessions and routes settle without retaining obsolete ownership. |
| Android/Apple adapter | OS discovery, GATT/L2CAP operations, callbacks and physical lifecycle | Both native roles exchange data on actual supported phones. |
| Content store | Verified chunk retention and final content identity | Destination bytes and final hash match the source after interruption. |

The Rust dependencies are pinned to PRNS `v0.3.8-hotfix.1`, with local patches under `vendor`. The relevant crates are not
unmodified upstream releases. Vendor provenance and exact patch identity matter when comparing behavior with upstream PRNS
or a reference Reticulum node. The root workspace excludes vendor crates, so their own unit tests are not automatically
run merely because a workspace crate depends on them. [S3]

### Endpoint versus forwarding node

Cache currently creates a Reticulum endpoint, with `transport_identity: None`. It can communicate over paths supplied by
other Reticulum transport nodes. That does not make the phone a general gateway forwarding other devices' traffic between
Bluetooth and the internet. Enabling that role is a separate product and architecture decision, with its own resource and
device-lifecycle requirements. [S1][E1]

### Transport availability versus payload policy

A discovered device, an OS connection, a completed Bluetooth handshake, an authenticated Cache peer and a delivered file
are distinct milestones. A useful acceptance run records them separately. The user-facing connected state should be backed
by a recent authenticated response, while file success needs new verified bytes and a final destination check. [S2][S6]

File eligibility also depends on the measured speed tier and content category. The current Medium tier has a 10 MiB file
limit, and designated bulk content can remain deferred. Slow links permit limited inline data but not ordinary standalone
file transfer. Bluetooth is often a constrained route, but the code's measured classification, rather than the radio name
alone, determines these rules. Test a small, eligible, previously uncached file before diagnosing a deliberately deferred
large model, map or library as a failed Bluetooth link. [S7]

RNode support remains opt-in in `cache_rns` and is not enabled by the ordinary `cache_sync` dependency. General LoRa hardware
readiness is therefore outside the demonstrated phone-to-phone Bluetooth baseline. [S3]

### Foreground versus background

The foreground engine and bounded background jobs do not have identical networking behavior. The background worker has
IP-related skip logic and an entry-point-oriented Reticulum configuration. The iOS app declares Bluetooth background modes,
but declarations alone do not prove continuous sharing through screen lock, suspension and OS scheduling. Foreground,
screen-locked, backgrounded and process-restarted scenarios need separate results. [S8]

## 4. Findings and repair criteria

### F1. Local Reticulum Wi-Fi is missing after IP access returns

**Priority: high. Confidence: confirmed implementation gap in the baseline.**

When permitted IP connectivity is removed, `MultiTransport` restarts with IP interfaces filtered out. When IP becomes permitted
again, it restores entry points on the existing node but leaves WiFiAuto as a startup-only interface. The existing Wi-Fi
enable method can toggle an interface that already exists; it cannot create one that was omitted at startup. [S1][S2]

This affects both starting without permitted IP and the sequence Wi-Fi -> Bluetooth-only -> Wi-Fi. iroh or a Reticulum entry
point may reconnect and make the peer appear healthy while local Reticulum Wi-Fi discovery remains absent. A later full
node restart may hide the missing transition.

The repair must attach the configured WiFiAuto interface idempotently when IP returns and keep Nearby's interface view in
sync. Enabling IP should preserve an existing healthy Bluetooth bridge. Repeated enables must not create duplicate Wi-Fi
interfaces. Disabling IP must still revoke disallowed IP use. The functional test must inspect Reticulum itself with iroh
unable to substitute for it.

Required cases: start with IP denied then enable; enabled -> disabled -> enabled; repeated enable; retained Bluetooth handle
and usable session; restored local discovery and authenticated content delivery.

### F2. A health timeout can bypass stale-link retirement

**Priority: high. Confidence: confirmed deadline mismatch; repeated stale-link reuse is a conditional consequence.**

The baseline health wrapper gives `contact_receipt` a 12-second hello budget but cancels the whole candidate after 10 seconds.
The cached-link path returns an existing link immediately. Its cleanup executes after hello returns a retryable error.
Cancelling the enclosing future first can skip that cleanup. Tokio timeouts cancel their enclosed future when they expire.
[S1][S2][E2]

A silent blackhole is the important case: the connector still looks present, but authenticated requests stop completing.
Repeated checks can reuse the cached link until another request, native link maintenance, a closure or a restart removes it.
This is not a claim that every failover stalls, or that the link remains stuck permanently. A clean disconnect can follow a
different and much faster path.

The repair needs one coherent operation budget with time for failure classification, exact-owner retirement and replacement
authentication. Increasing a wrapper timeout by itself is insufficient. Cancellation or a late result from the old owner
must not erase a newer authenticated owner, and a slow health check must not physically close a healthy file transfer.

The regression should first authenticate a link, silently blackhole it, retain a working alternative and drive the production
health wrapper. Check that replacement authentication can happen without indefinite reuse of the old cache entry. Include
late completion from the old link and a healthy long file window. Tests of an inner helper alone do not exercise the original
outer cancellation defect.

### F3. Android scan and advertising startup failures retain misleading operation state

**Priority: high. Confidence: confirmed failure-handling gap; incident relevance depends on receiving these callbacks.**

The baseline `onScanFailed` and advertising `onStartFailure` callbacks only log. Scanner and advertiser references remain
set, while startup guards treat those references as evidence that the operation already exists. The radio's broad active
flag is set before asynchronous startup succeeds. The policy pump can therefore keep accepting an apparently active adapter
that is no longer discovering or advertising. [S9]

This is an adapter-state issue; it does not mean the application necessarily labels an unauthenticated peer connected.
Recovery must track the individual operation's ownership and outcome, release failed ownership, and retry transient failures
with a bounded delay. Permanent configuration or permission failures must not produce a rapid retry loop. Android scan
limits also make immediate repeated restarts inappropriate. Existing healthy peer sessions must survive a discovery retry.

Regressions should inject asynchronous scan and advertiser failures, verify their own handles are released, and show that
eligible retries occur while stale callbacks cannot clear a replacement. Shutdown must cancel retry work.

### F4. Android's initial GATT connection request lacks a complete deadline

**Priority: high. Confidence: confirmed gap for missing, null or delayed initial connection completion.**

The baseline reserves the address before `connectGatt`, but does not retain the returned GATT object. It stores a handle and
starts its startup watchdog only after the CONNECTED callback. If the first callback never arrives, the address can remain
reserved without the application's normal startup timeout owning the pending request. [S9]

The repair must own the GATT attempt from request submission, retain the returned object, handle a null or failed return,
and start the deadline before the first callback. A timeout must release only that attempt's address reservation and close
only its GATT incarnation. A late callback must not revive a retired attempt or retire a newer one. Callback ordering around
the return from `connectGatt` deserves an explicit regression.

Required cases include no initial callback, null result, thrown startup exception, callback after timeout, replacement
attempt for the same address, and normal connection followed by subscription setup. These are software lifecycle tests;
the phone still needs a real connection and recovery run.

### F5. Apple readiness needs a negotiated-data-path reproduction

**Priority: medium pending reproduction. Confidence: conditional readiness risk.**

In the native Apple central path, CONTROL subscription can call `native_ready` while DATA is optional. The native DATA
success callback is not the same positive readiness gate used for the other profile. If a GATT data path is needed and DATA
is absent, a usable GATT writer may never be created. Later errors do fail the peer. [S10]

However, an intentionally negotiated L2CAP path may not require GATT DATA. Requiring every characteristic for every session
would be an unsafe blanket repair. This branch should not make that change without a regression that identifies which data
path was negotiated and whether it became usable.

Test CONTROL success before DATA success, missing DATA, late DATA subscription error, valid L2CAP-only operation, and the
first authenticated application exchange. Native readiness and the application's connected state must remain separate in
the trace. The existing exact-session retirement work is preserved while this is investigated.

### F6. Reticulum-to-Reticulum file handoff lacks link identity in route promotion

**Priority: medium to high for active-file failover. Confidence: confirmed missing distinction; delay requires reproduction.**

The file route selector distinguishes Reticulum from iroh. A successful replacement from one Reticulum connector/link to
another still belongs to the same transport family and can produce `file_changed: false`. Peer status and metadata ownership
may update without advancing the file epoch that causes an active fetch to switch. An old pending Reticulum window has a
120-second timeout of its own. [S2][S6]

This does not prove every same-network handoff waits 120 seconds. Clean closure or another error can end the old request
earlier. The risky case is a pending old window while a different Reticulum route has already authenticated.

First reproduce old link L1 pending, replacement L2 authenticated, and no new verified bytes from L1. If confirmed, carry an
immutable authenticated link/attachment identity through selection and active fetch ownership. A display label such as
`reticulum`, `wifi` or an entry-point name is insufficient to distinguish replacement generations. Do not cancel a legitimate
slow window each time a health heartbeat succeeds on the same link.

Tests must cover preserved verified chunks, late L1 completion, continuing L2 progress, unchanged healthy-link probes and
final destination hash. This remains explicit follow-up work, rather than a claimed fix based only on the route label.

### F7. Portable Bluetooth tests are partly hidden from the ordinary Linux command

**Priority: high for validation. Confidence: confirmed coverage gap and contradictory source expectation.**

The older `bluetooth_lifecycle` integration test expects an IP re-enable to replace the Bluetooth handle. The newer route
health regression expects retention, matching the current production intent. The integration file is gated by
`cfg(feature = "bluetooth")`, while the ordinary Linux workspace test invocation does not explicitly enable that feature.
Enabling `cache_rns`'s dependency feature on a mobile target does not activate the separate `cache_sync` test-file gate.
[S11][S12]

The repair is to align the integration assertion with the intended preserved-handle contract and run explicit portable
Bluetooth feature tests in CI. Relevant instrumented feature combinations also need coverage because internal acceptance
builds use them. Keep ordinary default-feature coverage as well. The Android JVM suite should run for pull requests that
change Android code, so added lifecycle regressions are exercised before merging.

These steps cover portable Rust logic and Android JVM lifecycle behavior. They do not emulate native Apple Bluetooth,
Android radio scheduling, OS background suspension, or physical interference.

### F8. Later peers can receive too little health-check time

**Priority: lower for the current two-phone problem. Confidence: conditional source-derived scheduling defect.**

Health checks start in saved-peer order, allow four concurrent jobs and share a recurring 12-second deadline. If the first
four jobs consume about 10 seconds, peer five has about two seconds left. Even a prompt response from one candidate may not
be returned while the other candidate remains pending. The next pass restarts the same ordering. [S2][S6]

This is not an explanation for a two-phone incident. It becomes relevant before promising bounded recovery for every peer
in a larger group. A focused regression should use at least five peers, slow first candidates and a reachable tail peer,
then repeat several passes. Likely repairs include fair admission across passes, per-peer budgeting and applying useful
authenticated receipts without unnecessarily waiting for a silent alternative. Avoid unbounded concurrency as a shortcut.

### F9. Documentation and build evidence need a common reference point

**Priority: medium. Confidence: confirmed documentation drift.**

The default branch and older planning text do not describe the latest Reticulum integration. The historical plan even says
Reticulum is not used. A release number, source branch, app installation and native library build can also refer to different
artifacts unless the test record ties them together. [S13]

This branch adds this review, the local validation guide and links from the main project documentation. Historical design
decisions remain identifiable as historical. Each physical result should record the exact source SHA, platform build
numbers, native-core receipt, device/OS versions, enabled diagnostic controls and test topology. A version label alone is
not sufficient to compare two runs.

## 5. What passing tests currently establish

The baseline Tests workflow passed for build 74. That is valuable evidence for the feature set the workflow actually runs.
It is not a complete physical-network acceptance result. The missing portable Bluetooth feature gate and excluded vendor
test suites limit the conclusions that can be drawn from a green workspace command. [C1][S3][S12]

The real-rnsd failover test starts a 30 MiB file, stops the entry point actually carrying it, observes another route and checks
the final destination hash. It allows up to 200 seconds after the cut for completion; its stand-in counterpart allows 150
seconds. Those are bounds in the tests, not measurements that recovery actually took that long. Neither currently asserts
new verified bytes within 30 seconds of the fault. [S14]

The newer paused-clock route-health tests demonstrate scheduler and status behavior with software-controlled transports.
The portable Bluetooth lifecycle test does not involve an Android or iOS radio. Both forms of testing are useful, provided
their results are not presented as phone acceptance.

During this review/editing session, the environment had no Rust, Flutter, Dart, Gradle or Kotlin compiler toolchain available
for executing the project suites. Added regressions therefore need execution on CI and the configured local build machines.
Source review and static checks must be reported separately from compiled test results. The handoff includes the exact gates.

## 6. Physical acceptance contract

Use the same candidate SHA on both devices. Establish a working route before each fault and record that the route being cut
is actually carrying the relevant traffic. Disable unrelated alternatives when proving a particular transport so iroh cannot
silently satisfy a Reticulum-only test. Use supported internal acceptance controls and preserve their default-off behavior.

For a fault with an eligible working alternative available, record two separate clocks from the original fault time:

1. **Authentication recovery:** first successful authenticated response over the alternative, with a target of at most
   30 seconds.
2. **Transfer continuation:** first new verified bytes over that alternative for a pending eligible file, also checked
   against the agreed recovery budget.

Then verify the final destination file's size and hash. A large file does not have to finish in 30 seconds to demonstrate
30-second recovery; total completion depends on available throughput. Already cached content, local UI changes and radio
heartbeats do not count as fresh transferred bytes.

| Scenario | Required observation |
|---|---|
| Bluetooth only, Android -> iPhone | Fresh note/metadata and a new eligible small file arrive; authenticated route and final hash recorded. |
| Bluetooth only, iPhone -> Android | Same proof in the reverse direction; record central/peripheral roles. |
| Nearby linking | Discovery, explicit confirmation on both devices, and the first authenticated exchange complete. |
| Initial Bluetooth connection stalls | Its request times out; a subsequent attempt works; late callbacks cannot replace the winner. |
| Discovery startup fails | Scan/advertising operation recovers as allowed without dropping a healthy existing peer. |
| Wi-Fi -> Bluetooth-only -> Wi-Fi | Local Reticulum Wi-Fi returns, and a healthy Bluetooth session survives the enable transition. |
| Active Bluetooth loss with IP alternative | New authenticated response and verified bytes resume automatically; retained chunks remain valid. |
| Silent connector blackhole | Recovery works without an OS disconnect callback or manual Sync action. |
| Active entry point A -> B | A was actually carrying traffic; B carries fresh verified bytes after the cut. |
| Old Reticulum file window pending | New Reticulum link ownership and stream continuation are measured separately from the displayed route. |
| No usable alternative | Status truthfully becomes checking/unavailable; content and identity remain intact. |
| Restore the original connector | It can become usable again without a restart, re-pair or duplicate session. |
| Screen lock/background/restart | Separate results; do not infer these from foreground success. |
| Five or more saved peers | No repeated starvation of a reachable peer late in saved order. |

Begin with a fresh approximately 1 MiB ordinary file that is eligible for the observed tier. After the small-file gate passes,
test larger eligible files and explicitly deferred bulk items. Repeat each fault in both directions and through multiple
cycles; a single lucky reconnection is insufficient evidence for release readiness.

## 7. Candidate changes and remaining work

The changes on this branch address F1-F4 and F7 while preserving the exact-session retirement work in build 74.

| Area | Candidate behavior |
|---|---|
| Wi-Fi restoration | Attach configured WiFiAuto to the current node once IP returns; share its live status with Nearby; preserve the Bluetooth session on enable. Serialize lifecycle changes and recheck ownership after waiting for a restart. |
| Reticulum health | Use one absolute 10-second candidate budget. A cached hello receives half the remaining time, leaving one refresh opportunity. Retire only the failed cached LinkId, retaining physical links used by active requests/files. A deadline remains unknown health rather than definitive peer failure. |
| Android discovery | Fence scan/advertise callbacks by their exact start attempt. Clear failed registrations and retry transient failures on the existing worker with bounded-rate backoff; retain healthy peer links. |
| Android connection | Retain the GATT object from request submission. Bound request-to-connected by 8 seconds and retain the existing separate 8-second connected-to-ready budget. Duplicate/late callbacks cannot renew deadlines or release a replacement's reservation. |
| Regression coverage | Add native-link contact and file-preservation tests, actual interface-inventory and production-wrapper tests, Android lifecycle regressions, explicit portable Bluetooth CI commands, and Android JVM testing on relevant PRs. |

The new Rust regressions include a silent TCP relay that leaves the connector present while suppressing traffic, plus a
held real blob window that must still complete after health-cache retirement. The Android tests exercise production
callbacks and maintenance, including a GATT handle returned after its attempt has expired. These tests have been added;
execution on the configured builders remains required.

Transient Android discovery failures back off 5, 15 and then 60 seconds, with at least 10 seconds between scan starts.
Explicit platform scan throttling waits at least 60 seconds. Unsupported/configuration/permission failures do not spin;
they wait for the affected component to be restarted by policy. Consequently, this patch does not promise a universal
30-second recovery time for a failed radio or unavailable alternative. The timed acceptance target applies when an eligible
working alternative exists. Initial connection and GATT-readiness deadlines are separate to avoid shortening the existing
allowance for a valid slow handshake.

The local validation guide records what to execute before promoting the candidate. Source review, whitespace/diff checks,
workflow parsing and documentation checks are complete in this editing environment; compiled suites and device runs remain
unverified here.

After those gates, reproduce F5 and F6 with the actual affected configuration and trace. Repair the negotiated Apple data
path or same-Reticulum file ownership only if the reproduction demonstrates the gap. Address F8 before extending a
30-second claim to a group of peers. RNode support and making a phone a general Reticulum forwarding node are separate
capabilities with separate acceptance requirements.

This branch is a development candidate, not a verified mobile release. It does not assign a build 75/76 number, change the
installed app, or establish a successful hardware run. Local Codex should build and validate this exact revision, return
test evidence and any narrow follow-up fixes on the same branch, then follow the repository's existing candidate and release
process. See [RETICULUM_LOCAL_VALIDATION.md](RETICULUM_LOCAL_VALIDATION.md).

## Sources

Source links below pin the reviewed baseline so later edits cannot silently change what a finding refers to.

- [S1: `cache_rns` node, interface and contact lifecycle](https://github.com/zvx-echo6/cache/blob/624d530f9ccf578f77c80341095ca226cbf212aa/packages/cache_search/native/cache_rns/src/lib.rs)
- [S2: multi-transport selection and IP lifecycle](https://github.com/zvx-echo6/cache/blob/624d530f9ccf578f77c80341095ca226cbf212aa/packages/cache_search/native/cache_sync/src/rns_transport.rs)
- [S3: workspace patches](https://github.com/zvx-echo6/cache/blob/624d530f9ccf578f77c80341095ca226cbf212aa/packages/cache_search/native/Cargo.toml), [Reticulum features](https://github.com/zvx-echo6/cache/blob/624d530f9ccf578f77c80341095ca226cbf212aa/packages/cache_search/native/cache_rns/Cargo.toml), [sync features](https://github.com/zvx-echo6/cache/blob/624d530f9ccf578f77c80341095ca226cbf212aa/packages/cache_search/native/cache_sync/Cargo.toml)
- [S4: build 74 history](https://github.com/zvx-echo6/cache/commits/624d530f9ccf578f77c80341095ca226cbf212aa), [library continuation repair](https://github.com/zvx-echo6/cache/commit/54af3d3185a13ce8bc3d3397094baf0bda60a6f3)
- [S5: exact Bluetooth session retirement](https://github.com/zvx-echo6/cache/commit/030974b01f55b3fc5c934c4669db2beac4f0f8d0)
- [S6: peer health, epochs and active fetch](https://github.com/zvx-echo6/cache/blob/624d530f9ccf578f77c80341095ca226cbf212aa/packages/cache_search/native/cache_sync/src/lib.rs)
- [S7: Reticulum speed policy](https://github.com/zvx-echo6/cache/blob/624d530f9ccf578f77c80341095ca226cbf212aa/packages/cache_search/native/cache_rns/src/speed.rs)
- [S8: background sharing](https://github.com/zvx-echo6/cache/blob/624d530f9ccf578f77c80341095ca226cbf212aa/app/lib/background/sync_background.dart), [iOS background modes](https://github.com/zvx-echo6/cache/blob/624d530f9ccf578f77c80341095ca226cbf212aa/app/ios/Runner/Info.plist)
- [S9: Android Bluetooth bridge](https://github.com/zvx-echo6/cache/blob/624d530f9ccf578f77c80341095ca226cbf212aa/app/android/app/src/main/kotlin/com/happylittlellc/cache/reticulum/BleLink.kt), [radio state pump](https://github.com/zvx-echo6/cache/blob/624d530f9ccf578f77c80341095ca226cbf212aa/app/android/app/src/main/kotlin/com/happylittlellc/cache/reticulum/RadioStatePump.kt)
- [S10: Apple central readiness](https://github.com/zvx-echo6/cache/blob/624d530f9ccf578f77c80341095ca226cbf212aa/packages/cache_search/native/vendor/prns-ffi-0.3.8/src/bluetooth_auto/macos/central.rs), [GATT data path](https://github.com/zvx-echo6/cache/blob/624d530f9ccf578f77c80341095ca226cbf212aa/packages/cache_search/native/vendor/prns-ffi-0.3.8/src/bluetooth_auto/macos/gatt_link.rs)
- [S11: older Bluetooth lifecycle test](https://github.com/zvx-echo6/cache/blob/624d530f9ccf578f77c80341095ca226cbf212aa/packages/cache_search/native/cache_sync/tests/bluetooth_lifecycle.rs), [route-health tests](https://github.com/zvx-echo6/cache/blob/624d530f9ccf578f77c80341095ca226cbf212aa/packages/cache_search/native/cache_sync/src/route_health_tests.rs)
- [S12: baseline Tests workflow](https://github.com/zvx-echo6/cache/blob/624d530f9ccf578f77c80341095ca226cbf212aa/.github/workflows/tests.yml), [Android JVM workflow](https://github.com/zvx-echo6/cache/blob/624d530f9ccf578f77c80341095ca226cbf212aa/.github/workflows/android-car.yml)
- [S13: historical plan](https://github.com/zvx-echo6/cache/blob/624d530f9ccf578f77c80341095ca226cbf212aa/docs/PLAN.md)
- [S14: real-rnsd failover proof](https://github.com/zvx-echo6/cache/blob/624d530f9ccf578f77c80341095ca226cbf212aa/packages/cache_search/native/cache_sync/tests/real_rnsd_failover.rs), [stand-in failover test](https://github.com/zvx-echo6/cache/blob/624d530f9ccf578f77c80341095ca226cbf212aa/packages/cache_search/native/cache_sync/tests/entry_failover.rs)
- [C1: build 74 Tests, success](https://github.com/zvx-echo6/cache/actions/runs/47243073347)
- [C2: build 74 TestFlight, observed in progress](https://github.com/zvx-echo6/cache/actions/runs/47249076946)
- [C3: build 73 TestFlight, success](https://github.com/zvx-echo6/cache/actions/runs/47235593094)
- [C4: build 73 Tests, Flutter lifecycle failure](https://github.com/zvx-echo6/cache/actions/runs/47235588951)
- [E1: Reticulum manual, transport-node configuration](https://reticulum.network/manual/using.html)
- [E2: Tokio timeout cancellation contract](https://docs.rs/tokio/latest/tokio/time/fn.timeout.html)
