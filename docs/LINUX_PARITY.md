# Cache on Linux: parity and current work

## Completion target

The owner reaffirmed **full functional parity with the phone apps**, with live navigation excluded. The successful package/runtime checks below do not establish that every phone feature is available on Linux. Follow [LINUX_FEATURE_PARITY.md](LINUX_FEATURE_PARITY.md) for the current action-level completion checklist, confirmed implementation gaps and the distinction between installed evidence and new source.

Browser/server implementations may differ from phone implementations while delivering the same function. Missing audio, camera workflows, alert delivery or diagnostic coverage must remain visible work; they are not automatically excluded because Linux uses a browser. Hardware-dependent functions must have an explicit capability and acceptance result. GPU acceleration is recorded separately from whether Ask and its tools work.

Reviewed December 4, 2026. Source baseline: `785a7c47196b1813d376b62a3f18d4a509a4faa2`, the published head of [PR #56](https://github.com/zvx-echo6/cache/pull/56) when this work started. Linux changes were prepared on `feat/linux-parity-20261204` for integration into the active recovery development branch, `fix/reticulum-recovery-hardening-20261203`. This is a source implementation and validation record, not a release acceptance claim.

## Product scope

Linux is the Cache host and browser application already implemented in this repository. The Rust server supervises a Dart helper that opens the shared native core. The browser uses the shared Flutter application. Models, library files, downloads, indexing and sharing belong to the host; opening another tab does not create another Cache device.

Maps, route planning, saved places, offline regions, Ask, Library, Videos, Discover, Notebooks, First aid, live data and sharing are in scope. Live turn-by-turn navigation is the explicit owner-approved exclusion. Background GPS, Android Auto/CarPlay, phone dialer integration and handset-specific haptics were recorded as platform-specific scope in the earlier review; do not treat that list as additional individually approved exclusions or use it to omit applicable desktop functions. Record each hardware/platform boundary and its supported Linux equivalent in the completion checklist. Do not copy phone lifecycle rules into the host merely to make implementations look alike.

Bluetooth on a Linux host is a separate hardware-dependent capability. A machine without an adapter must still work over IP. A browser's Bluetooth permission does not provide the Linux service with a BlueZ connection.

## Current package evidence

### Installed December 4 candidate and helper recovery follow-up

Signed candidate `652e6c26f001fb708959e1c31f1f03082c2dcf7a` passed [full CI](https://github.com/zvx-echo6/cache/actions/runs/47387180456) and all seven jobs in the [complete Linux package workflow](https://github.com/zvx-echo6/cache/actions/runs/47399731084). Codex reports both downloaded packages verified and x86_64 version `0.1.0+652e6c2` installed with the service active/enabled. Installation, state preservation, rollback/return, real-model warming, prefix restoration/cancellation, recording, notebook folder sync, Reticulum API persistence and headless weather refresh passed. Remaining UI, deletion and attachment checks were not run in that handoff.

That runtime work exposed a helper supervision defect: after the Dart child died without browser traffic, the Rust server only noticed the failure on the next core request. The follow-up on `fix/linux-helper-headless-restart-20261204` adds independent process-exit observation and shutdown fencing, with subprocess regressions and a no-API runtime crash check. These new source changes need their own validation and package evidence; the installed candidate's results remain attached to `652e6c2`.

Final recovery acceptance remains blocked by the separate stale-measurement defect tracked in [PR #56](https://github.com/zvx-echo6/cache/pull/56). Its reported local signed repair `c6e90383083cff3dd1c1cb99152631cfca4ad6db` is still under full validation and is not incorporated or selected here. Preserve both repair histories and select one combined signed source before final validation and packaging. Physical Bluetooth needs hardware, phone holds remain intact, and no accepted release is claimed.

### Earlier December 4 follow-up review

The combined Linux/recovery baseline is now published as signed commit `146b7c2de7f103f224c3f3dfa8748b103be0a588`, two commits after `60a6dfba8ec559e4ea62759203c8bac9e806d89d`. [PR #56](https://github.com/zvx-echo6/cache/pull/56) records completed local validation for that baseline. Its Linux helper, Android, guide and identity CI checks passed at review; the [full Tests run](https://github.com/zvx-echo6/cache/actions/runs/47362100286) was still running. These results do not validate the following changes.

Source review on `fix/linux-parity-followup-20261204` found and corrected four gaps:

- **Bluetooth ownership.** Generic BlueZ connection events previously armed Cache's four-second inbound setup timeout for unrelated devices. Admission now requires evidence of the Cache/PRNS service or activity on its own GATT characteristics. Cleanup retains known pairing/trust metadata, uses a bounded operation and preserves the existing cache-refresh behavior only for positively unpaired/untrusted service peers. Policy regressions run without a radio; actual device recovery still needs acceptance.
- **Package installation.** The package carried source, architecture and checksums, but the installer did not enforce them. Current receipts are checked for completeness, architecture, web/native source equality and full file coverage before replacing a release or changing service/data state. Receipt-free older packages remain compatible; partial receipts fail. Receipts detect damage/mismatch and are not signatures. Linux build triggers now include the `cache_chunk` dependency.
- **Browser sharing refresh.** A tab opened before setup now continues reading the host's cached status and observes setup in another tab. An initial failed read retries. Disposal and repeated initialization cannot leave extra polling timers.
- **Same-size content changes.** The core exposes the saved index's epoch/counter as an opaque revision string. Helper and app watchers compare that revision as well as totals, so edits and renames with unchanged file counts/byte totals wake readers once the folder settles. Older cores retain the totals fallback; the existing pending-file guard remains.

The expanded isolated installer suite passed **257 assertions**. Against the original installer, the same suite produced **60 failures**, demonstrating invalid packages reaching release/service mutations. Shell syntax, source whitespace and vendor provenance checks are performed during the edit review. Rust, Dart, Flutter, full packages, deployment and hardware acceptance for this follow-up remain Codex gates. Follow [LINUX_LOCAL_VALIDATION.md](LINUX_LOCAL_VALIDATION.md) from the selected full follow-up SHA, preserving later recovery work and the phone hold.

### Earlier package history

The latest complete successful Linux package run found in the reviewed history was [run 46230040731](https://github.com/zvx-echo6/cache/actions/runs/46230040731), source `cc5026f633e13ecec077b575ba99f48dea3a5ae7` (app build 62). Its web, both Valhalla, both package and both Debian package-check jobs passed. Later build 63 and build 65 package attempts were cancelled. These are CI observations, not an inspection of the owner's installed Linux system.

The helper-only build at source `2737b1c2df2ce0258aa4135a8991704843ab339a` also [passed](https://github.com/zvx-echo6/cache/actions/runs/46367019094). A helper-only artifact does not update the web app or native libraries.

The baseline of this Linux branch is newer than those packages but [failed full Rust CI](https://github.com/zvx-echo6/cache/actions/runs/47280662456). The local Codex session reported correction `a9768a0108d7c600e0157ed64c3720c29acea056`; it was not published when this review started. Preserve and incorporate the completed recovery correction, then validate the combined source before selecting an installable candidate. The previous phone candidates remain subject to their existing acceptance hold.

## Feature inventory

“Implemented” below means an implementation exists in the inspected source. It does not claim fresh runtime acceptance of this branch.

| Area | Linux implementation and current status | Acceptance still needed |
| --- | --- | --- |
| Application and layout | Shared module screens, browser filesystem adapters and desktop layout already exist. | Current web build; wide and narrow browser layouts; keyboard interaction. |
| Ask, tools and citations | Browser runs the shared Ask loop; host runs llama.cpp. This change adds host warm-up/persistent prefixes and corrects shared-model lifecycle, prefill cancellation and generation metadata. | Real model, tools and citations; two tabs; warm reuse and cold restore; stop, unload and disconnected browser behavior. |
| Models and embedding | Host-managed downloads, upload, SHA checks and the shared embedding model exist. Linux package currently uses CPU inference. | Model download/resume and load on both package architectures; do not infer GPU support from a CPU build. |
| Library and search | ZIM/Xapian, PDF and EPUB readers, server indexing, own-library building, OCR and linked folders exist. This change adds own-book delete-across-devices through the host's authoritative packs and existing sync tombstones. | Import, search, citation opening, indexing with tabs closed and deletion convergence on disposable linked data. Server OCR uses its existing Tesseract path. |
| Maps and planning | Shared maps, layers, Valhalla road routing, off-road packs, saved places and region downloads exist. Linux live-navigation Start actions and the Ask guidance action are now excluded through one capability. | Plan routes and preview turns, open downloaded maps offline and resume a region download after closing the tab. Native-phone navigation must still work. |
| Videos | Native video engine, host downloads, saved-media routes, captions and browser playback exist. | Download, pause/resume, close/reopen tab and play a saved video offline. |
| Notebooks and folders | Helper owns notebook/settings sync and connected Obsidian/Logseq folders. Attachments use host filesystem operations. | Bidirectional sync with a phone; edits and attachments; host work continues without a tab. |
| Weather and live data | Helper `LiveTimer` refreshes enabled sources for watched places with no tab open. Browser handles notification presentation while open. | A scheduled host refresh and correct source age/offline display. Do not claim closed-browser OS notifications. |
| First aid | Shared reference screens and browser-local patient records exist. | Reference reading and explicit local record export. Preserve browser-local patient data; do not move it into host sync. |
| Sharing over IP | Shared sync engine runs on Linux; Reticulum WiFiAuto and configured entry points coexist with iroh. | Linux↔phone authenticated payloads, restart persistence and route-loss recovery from the combined validated source. |
| Entry-point management | This change exposes the server-owned Reticulum settings through the existing browser UI. | Add/edit/toggle/remove, two-tab consistency, persisted restart state and a real entry-point connection. |
| Linux Bluetooth | This change adds a dedicated Linux feature/session using the existing BlueZ backend, persisted controls, bounded startup/retry and health reporting. IP remains independent. | Build the feature, adapter absence/denial/recovery, service-account access and physical Linux↔Android/iPhone authentication and payloads with IP isolated. |
| Technical recording | This change gives the helper one bounded recording owner, native drain lifecycle, headless core-call observations and authenticated browser controls/export. | Multi-tab and restart retention, native stop/drain, privacy and resource limits. Browser-only UI and Rust-server model event families remain explicitly not integrated. |
| Packaging and updates | Native x86_64/aarch64 packages, systemd installer and rollback already exist. This change repairs CI coverage, cache inputs, source identification and update eligibility. | Fresh complete packages, package checks and an approved upgrade on the intended host. |

Source entry points: [server architecture](../server/README.md), [shared module screens](../app/lib/screens/shell.dart), [helper wiring](../server/helper/bin/cache_core_helper.dart), [core configuration](../server/helper/bin/core_open.dart), [live timer](../server/helper/bin/live_timer.dart), [patient-record storage](../app/lib/firstaid/tccc_browser_web.dart).

## Changes in this branch

### Reticulum settings reach the Linux host

The browser sharing driver previously did not load entry points, and the sharing host did not allow their management calls. The UI consequently hid Ways to connect on Linux even though the host could use Reticulum.

The helper now caches the engine's public entry-point fields for all tabs and permits the four specific read/edit/toggle/remove operations through the existing authenticated API. It never returns a stored passphrase. Existing engine validation and error handling remain in charge. The browser displays entries, resolves peer route labels and exposes Ways to connect. Failed refreshes retain the last known list with an error instead of making saved settings appear deleted.

### The Linux service owns a real Bluetooth session

The new `linux-bluetooth` feature selects the existing vendored PRNS BlueZ/Bluer backend through `cache_search`, `cache_sync` and `cache_rns`. The portable `bluetooth` feature remains available for the existing Android bridge tests. Linux no longer depends on a browser attempting to supply a phone bridge.

The host attaches one session to its current Reticulum node, bounds startup, fences old-session work and persists the wanted setting in `sharing.json`. It caches status for every tab and retries a failed peerless session no faster than every 30 seconds. Adapter capability, backend readiness and transport-peer count are separate fields; none alone means a linked Cache peer has authenticated or transferred content. Advertising/discovery failure and adapter/daemon loss produce unavailable status instead of a false ready badge.

The pinned D-Bus client library is built statically into the core. IP-only hosts do not acquire a new `libdbus.so` loading requirement. Enabling Bluetooth still needs a functioning host BlueZ daemon, a usable adapter and access for the actual service account. This change does not install a daemon, alter pairing or grant blanket D-Bus permissions. Vendored health changes are recorded in the PRNS provenance file.

### Technical recording continues without a browser

The helper now owns `recording.prepare`, `recording.status`, `recording.start`, `recording.stop` and `recording.export` through the existing authenticated core API. The browser is a control surface for that one owner. Opening another tab or viewing status does not start recording or independently drain native events; closing a tab does not stop an active host recording.

The existing app controller, bounded spool and retention policy are shared as pure Dart code with compatibility exports for mobile. The host keeps at most two sessions, protects unresolved I/O/recovery data, and exports through the existing closed diagnostic schema. Paths, request arguments, file contents and raw exception strings are not added to technical events. The browser validates the export schema and regenerates its summary.

Headless helper core calls are instrumented, and native events attach to the exact current sharing-engine incarnation. Coverage remains truthful: the Rust HTTP model service and browser-only UI events are outside this helper recorder and are marked not integrated. Ordinary application logs remain a separate facility.

### A browser tab does not own the shared model

The automatic background and Ask-idle release policies were written for a model owned by one app instance. In a browser they could call the global server unload operation and interrupt another tab's model use.

Automatic release now checks actual local-model ownership, including a defensive check in `AppState.release()`. Explicit Unload remains available and keeps its existing whole-server meaning. A server idle policy would need to consider all requests; it cannot be inferred from one tab becoming hidden.

### Model warm-up and cancellation use the host queue

The authenticated `/api/llm/warm` stream now exposes the native warm/check outcomes for an explicitly selected model. Warm, generation, load and unload share one bounded host queue. Canceling a queued or active request only affects that operation. A connection watcher can stop native prefill before it emits its first event and is joined before another request takes the queue, preventing a late stop from reaching another tab.

The host configures `<data>/model-prefix` when loading its model. Native prefix eligibility, model identity and retention rules remain authoritative. Epoch-aware start preserves a cancellation issued during preparation. Optional-symbol fallbacks keep older libraries usable without inventing warm success or metrics, while new Linux package builds require the full current symbol set.

Generation events now carry available prompt-reuse, prefix and timing observations using the phone worker's boundaries. Queue time and waiting for a slow browser to read events are excluded from model inference timings. Real model and prefix-file behavior still require package acceptance; fake-backend regressions verify protocol and ownership.

### Own-book deletion reaches the sync owner

The browser now uses the host's capability-advertised own-book deletion route. It supplies a logical book id; the host resolves eligible copies and validates all paths before removing the authoritative book packs and unshared content-addressed PDFs. Eligibility requires both an own-library marker and the expected `my-books*` location. Traversal, malformed ids/hashes and symlink paths are rejected.

The operation preserves source originals, Bookshelves build history, unrelated copies and PDFs still referenced by another own book. It uses the existing rescan/own-library rebuild owner and file-sync tombstones. File removal can finish before the scheduled catalog/search rebuild; the browser's next normal refresh picks up the rebuilt view. The deletion confirmation remains in the UI, and physical sync consequences must be checked with disposable data.

### Linux updates require a published Linux build

The update parser previously fell back to the top-level phone build when there was no Linux entry. That could offer a Linux update for which no Linux package existed. Linux now requires `linux.build`. A platform block may carry its own version, notes and publication date, so Linux can accurately describe a separately published package. Existing phone fallback and older explicit Linux entries using shared metadata remain compatible.

### Linux maps offer planning and turn previews

Live guidance is now enabled only on native Android/iOS in the application wiring. The route panel, turn card, direct start boundary and Ask action registry use the same capability. Linux keeps route planning and turn previews, and cannot claim to have started guidance or take a live GPS stream through an alternate caller. Existing native-phone behavior is preserved.

### Linux checks follow the code they actually build

The fast Linux helper workflow now runs on relevant pull requests and on shared app/core source changes, and runs the existing installer/rollback regressions. Complete packaging remains a separate workflow. Release dependency resolution is locked, helper analysis runs in full packaging, and previously omitted build inputs trigger the Linux workflow. Explicit Linux Bluetooth feature checks cover the real backend's compilation separately from the portable bridge tests; they do not require a radio in normal CI.

The native model-library cache now includes the Gemma overlay. Previously an overlay-only change could reuse an older `libcache_llama.so` built from the same upstream llama.cpp commit.

New packages include a full `SOURCE`, `ARCH`, `BUILD-INFO.txt`, per-file checksums and a tarball checksum. The web build carries its own source identity; packaging rejects a web/native mismatch. The Debian smoke check validates these records and the packaged helper's dynamic dependencies. These checks identify the artifact; they do not certify hardware behavior.

## Remaining work before full applicable parity

1. **Finish the combined source validation and package refresh.** Bring in the completed PR #56 correction, run all affected and full checks, and build both Linux architectures from one recorded commit. Update a test host before any production rollout. Follow [LINUX_LOCAL_VALIDATION.md](LINUX_LOCAL_VALIDATION.md).
2. **Prove the new Bluetooth path on actual hosts and phones.** Run both radio-free feature suites and adapter probes, then test no-adapter, permission-denied, disconnect/reconnect, both initiation directions and verified payloads with IP isolated. Verify the actual systemd service account. Physical transport acceptance and the existing five-peer fairness problem cannot be settled by a ready badge or bridge unit tests.
3. **Exercise all new ownership and persistence boundaries.** Run recording retention/privacy and multi-tab tests, cold model-prefix restore, cancel during prefill, the next queued request and own-book deletion convergence. Shared recording code also requires the existing mobile regressions. Keep missing diagnostic event families visible; broader instrumentation needs typed boundaries before it can be reported as covered.
4. **Establish a durable accepted Linux download.** The inspected Linux workflow publishes expiring Actions artifacts, not a GitHub Release. Publish an accepted package through the project's chosen release channel and only then update its Linux release metadata. This work does not change an independently operated download site.

The current Linux package uses CPU inference. GPU acceleration is an explicit backend/performance work item; CPU inference alone does not mean that Ask is missing. RNode support and operating Cache as a general Reticulum forwarding gateway must be compared against the actual phone feature baseline before being counted as parity gaps; this work does not silently add new product features that neither phone provides. None of these items substitutes for proving the host features above.

## Validation record

In the editing environment, the existing installer suite passed 140 assertions with no failures. Modified workflow YAML parsed, embedded shell syntax checks passed, and the actual package-manifest command detected a changed payload in a temporary fixture. Source whitespace checks passed. New Dart/Flutter and Rust regressions must run in CI or on the configured builders; those toolchains are not installed in the editing environment.

The installed-candidate evidence reported by Codex is recorded above with its actual source. The new helper recovery follow-up still needs its own validation; physical Bluetooth and release acceptance remain outstanding.
