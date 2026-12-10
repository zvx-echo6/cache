# Linux feature parity: completion checklist

## Goal and evidence rules

The target is full functional parity with Cache on Android and iOS. **The owner's explicit exclusions are live navigation and Linux QR/camera acceptance.** Existing shared QR code and its regression coverage remain preserved; a camera is not a Linux completion prerequisite. Authenticated linking, verified transfer and deletion convergence remain required. A successful build, a present module screen, or passing tests for a subset of actions does not complete the feature comparison.

Compare user-visible outcomes. Linux may use a host-owned background service, a browser control surface, server-side indexing and a different media/AI backend. Those are valid implementations when they deliver the corresponding function. CPU inference is a current acceleration limitation, not evidence that Ask is absent. Features not implemented on either phone, such as the future Games module, are not Linux parity work.

For each action below, retain its actual source and package identity, whether it is implemented, the observed result, and any remaining restriction. Use **passed, failed, blocked or not run** for execution results. Mark an exception only with its recorded scope decision; missing hardware remains blocked. A phone-specific channel that is unavailable in a browser is not by itself an implementation for the Linux equivalent.

## Source and current reliability work

| Source | What its evidence covers |
| --- | --- |
| Installed `652e6c26f001fb708959e1c31f1f03082c2dcf7a` | Both package verifications, x86_64 installation, data preservation and rollback/return; reported runtime passes listed below. This installation remains unchanged. |
| Helper repair `112963eb21ad97c402e79cd6b1934578964b4b30` | Signed equivalent of PR #59's tested tree; regression, proxy, CI and real-helper automatic restart checks passed separately. |
| Recovery repair `c6e90383083cff3dd1c1cb99152631cfca4ad6db` | Separate local and exact-source CI evidence for the authenticated measurement-owner repair. Physical acceptance remains separate. |
| PR #60 `da429fc8561edd0cbeaf1c08b7acc3e570d54249` | Combined tree `26b597f8cc0c9dc409e2d3fea9d91c0803fad74e` preserves both repairs. [Full CI 47454660640](https://github.com/zvx-echo6/cache/actions/runs/47454660640) completed: Rust, Add PDF and embedding checks passed; Flutter failed the recording deadline assertion. |
| Local signed equivalent `edd5c05c2f0cb342ce6e8f1e670088935372a523` | Codex reports a valid signature and the same combined tree/parents. That local signature report is not a claim that GitHub has published or verified this commit. |
| First feature candidate `656b2e789c1d313f6f368ceafec6628642ceb112` | PR #61's unsigned tree `cc88bbde6fd902c1112c42736b2c8bfcadbf881a` was verified but failed independent validation. Retain its results below; repairs require their own evidence. Installed `652` passes do not validate this source. |

The native Flutter Add PDF abort is unresolved. Codex reports a successful controlled capture on `652`: `flutter_tester` PID 2827465, aborting DartWorker thread 2827475, all 39 threads retained. Named frames include `cs_ingest_step`, `dlopen` and a `std::regex` constructor in `libcache_llama.so`. This identifies an observed call path, not a cause. Resolve unnamed frames and examine retained stderr with matching binaries/symbols before selecting a repair. The loaded PDFium bytes matching the pinned archive establish identity only.

The installed browser/server PDF build passed with real embeddings and identical stored bytes. Keep that result separate from the native Flutter abort. The recording investigation has demonstrated a possible fixture-timing assumption failure, but has not established the cause of the PR #60 CI failure. Neither failure is waived by the other passing checks.

## First feature candidate: failed validation retained

Codex's independent validation of `656b2e789c1d313f6f368ceafec6628642ceb112` reported:

- Passed: locked dependencies, web compilation, 29 affected Rust tests, strict server Clippy, controlled browser QR/lifecycle checks and audio start/stop/restart cleanup.
- Failed: valid icon normalization accessed `ImageDescriptor.width`, which is unsupported on web. Delayed CPR recovery produced three ticks within 100 ms. Analysis reported five issues. Focused totals were **198 passed / 1 failed on the VM** and **33 passed / 7 failed in Chrome**.
- Not established: physical camera pairing, speaker audibility and full host acceptance. Source verification and successful compilation did not make the feature candidate acceptable.

[CI 47473161743](https://github.com/zvx-echo6/cache/actions/runs/47473161743) subsequently completed with **Flutter and Rust failed**; Add PDF and embedding parity passed. Flutter stopped at analysis. Rust's workspace test step passed, but portable Bluetooth lifecycle test `linked_engines_sync_markdown_over_virtual_gatt_with_ip_denied` failed its live-peer assertion at `cache_sync/tests/bluetooth_lifecycle.rs:152`. Its test file is byte-identical to recovery source `c6e90383`, and PR #61 did not change `cache_sync`, `cache_rns` or the native vendor tree relative to PR #60. These comparisons establish source boundaries, not the cause of that failure. Keep the failure open with the existing recovery owner.

The stale Library menu assertion expected the browser to omit **Change icon**, although the feature now intentionally provides that action. Correcting that assertion must retain the existing deletion confirmations and positively check the new actions; it must not skip the test.

Follow-up repairs remain separate from PR #56/c6, mobile artifacts and the installed host. Preserve the original Codex ledger and telemetry alongside the exact new source and new results. No rebuild or retest may replace the failed candidate's evidence.

### Repair behavior

Icon normalization uses the existing pinned `image` decoder on both the VM and browser instead of Flutter's unsupported web descriptor dimensions. It checks the input and decoded image bounds, decodes one frame with its canvas/orientation, resizes without changing aspect ratio and re-encodes a fresh PNG without source metadata. The authenticated item-owned server write remains unchanged.

The browser CPR screen explicitly opts into scheduling each next compression a full existing beat interval after delivery. Suspended time is not repaid as catch-up ticks, including after a previous audio source has ended. The displayed count advances only for delivered cues. Browser throttling can slow the rhythm; the implementation does not claim accurate cadence while the browser is suspended. Native scheduling stays the constructor default and retains its fixed grid. The configured rate, 30:2 sequence and clinical text are unchanged. A delayed second breath tone retains its original monotonic expiry and cannot replay seconds later.

### Local repair verification

The [verification record](verification/pr61-browser-repair.json) retains commands, exact code/test input hashes, tool versions, result counts and log hashes. Flutter 3.44.8 / Dart 3.12.2 and Chrome for Testing 158.0.8127.107 were used in an isolated editing workspace.

| Check | Observed result |
| --- | --- |
| Original icon suite in Chrome | 4 passed / 7 failed on unchanged original production source. |
| New delay regressions against original CPR production code | 0 passed / 3 failed, including the three-recovery-ticks-within-100-ms control. The isolated test adaptation omits newly introduced named arguments unavailable on that old source; production files are unchanged. |
| Original browser Library menu assertion | Failed because Change icon is now present. |
| Locked dependencies and Flutter analysis on repair | Passed; no analysis issues. |
| Focused Flutter VM suite on repair | **219 passed / 0 failed**. |
| Focused Chrome suite on repair | **74 passed / 0 failed**, including actual image normalization, lifecycle, delayed audio and native-default timing controls. |
| Web release compilation on repair | Passed with local web resources. Optional Wasm diagnostics reported incompatibilities in unchanged `flutter_tts`; no Wasm acceptance is claimed. |

These are focused source-level checks, not speaker confirmation, a complete Linux package or full host acceptance. The repair does not change Rust/server/native source, replace Codex's earlier results, resolve the separate Bluetooth/PDF/recording failures or lift any hold. The subsequent exact-source CI and independent results are recorded below.

### Completed CI and subsequent browser findings on `958`

Source `958103237f2dd15b65b91d11fc0298035e8879c1` has tree `750a052b09ebb73ea61f0c77e5d7eac783773718` and remains unsigned. [CI 47487653448](https://github.com/zvx-echo6/cache/actions/runs/47487653448) completed successfully: Flutter, Rust, Add PDF and embedding parity passed. Its PR merge checkout `090e30e1d938c530ca8ebd95ab05d61b6ff3c11e` has that exact same tree. Analysis reported no issues, the focused Chrome suite passed 74 tests, and the full app suite passed 4,587 with 39 skipped. This result applies to that source; it does not pre-validate later repairs or explain the original Bluetooth, recording or PDF findings.

The following independent results are from the owner's forwarded Codex reports. The underlying host ledger and recordings are retained by Codex and were not inspected from this editing workspace.

| Action on `958` | Reported result |
| --- | --- |
| ZIM icon selection/replacement, invalid-image rejection, reopening, second-tab visibility and Tactical tinting | Passed. |
| Ordinary-library picker, replacement and saved-image verification in a second tab | Passed. |
| Saved ordinary-library icon in the active Catalog row and library detail page | **Failed; source repair required.** Saving the bytes does not establish that these views render them. |
| Catalogue artwork retrieval, saving and display | Passed. |
| Embedded artwork fallback preserving a chosen icon; removed-library rejection without recreation | Passed. |
| CPR controls, cleanup and delayed recovery | Passed; observed ticks remained approximately 545 ms apart. Audible confirmation is still unverified. |
| Controlled QR fallback, denial, cancellation and hidden-tab recovery | Passed historically; QR/camera acceptance is now excluded from Linux scope by the owner. |
| Authenticated linking using a permitted disposable peer | Unverified; the recovery owner must clear the route. |

The isolated browser backend reused components with verified source equality. It was not a complete `958` package acceptance. Installed `652` remains unchanged, temporary processes are stopped, and all existing holds remain. The focused ordinary-library display repair must have its own source, actual-view regressions and independent acceptance.

### Ordinary-library Catalog/detail rendering repair

The active Catalog row and library detail page did not use the saved host image. The older browse list already did, which is why storage and picker checks did not cover the missing displays. An icon-only change also leaves the library's name and size unchanged, so `LibrariesState` does not notify the open detail page.

The repair uses the existing host icon store, addressed by the library's folder name, in both views. The detail listens directly to icon-store updates. Catalog artwork is read only when its row is displayed, so readiness counting does not fetch hidden images. The existing `LetterIcon` implementation is shared without changing its image fallback or Tactical filter, and its original import remains supported. Native layout, picking, normalization and server persistence are unchanged.

The [rendering verification record](verification/pr61-library-icon-rendering.json) preserves the failing original-source checks, exact final source/test hashes, commands and local results. Seven new regressions cover the actual views, Catalog-to-detail navigation, replacement while open, an independent tab's refresh, reopening, Tactical tint, missing/invalid artwork and deferred reads. These checks do not replace independent browser acceptance on the published repair or complete-package validation.

## Feature actions to complete

This is a working action-level inventory, not a claim that untested actions have passed. The shared module list is [ModuleId](../app/lib/layout/modules.dart). Inspect both phone implementations where platform behavior differs; retain additional subfeatures discovered during execution rather than considering a module complete from its name alone.

| Area | Actions required for parity | Current evidence and work |
| --- | --- | --- |
| Home and layout | Open every module; pin/reorder shortcuts; preserve appearance/settings; use wide/narrow layouts, keyboard, focus and dialogs. | Shared desktop/browser implementation exists. Earlier render passes do not replace complete interaction checks on the final build. |
| Ask and conversations | Load a real model, ask with tools, follow citations, save/reopen/delete history, cancel, unload, warm and restore prefixes; multiple tabs share one host safely. | Installed `652` model warm/prefix/cancel, citations and tab ownership passed as reported. Complete tools/history/load/unload coverage on the final source remains required. |
| Models and search embeddings | Download/resume/upload, verify hashes, choose/load/unload, report failures and retain settings; embedding parity. | Host adapters and CPU inference exist; real embeddings passed. Record both architecture results and supported acceleration honestly. |
| Library, search and own books | ZIM/PDF/EPUB reading, PDF import/OCR, search/citations, background indexing, linked folders, collections/bookshelves, icon changes, delete propagation and preserved originals. | Browser PDF import, PDF opening and attachment checks passed on `652`. Native PDF abort remains open. Library/ZIM icon customization is feature follow-up work. Deletion convergence is blocked before peer authentication; no deletion ran. |
| Maps and planning | Layers, offline maps, saved places, road/off-road route planning, turn previews, region download/resume and route snapshots. | Implementations exist. Full applicable runtime comparison remains to be recorded. Live navigation is excluded; planning and previews remain required. |
| Videos | Discovery/source authentication, downloads and pause/resume, tab-close persistence, saved offline playback, captions and deletion. | Host engine and browser playback exist. Browser external-source sign-in uses a manual redirect-URL flow; it is not absent solely because phones use an embedded browser. Final action results remain required. |
| Discover | Browse/filter content, inspect details, install/download to the correct host module, and reopen downloaded content offline. | Shared Discover screen exists and belongs in the acceptance list. No complete current runtime result has been supplied here. |
| Notebooks and connected folders | Create/edit/delete notes, connect folders, synchronize both ways, handle concurrent changes and rename/edit detection, images/files, export and privacy. | Notebook folder sync, photo picker/save/reopen/full-size rendering and attachment storage/export/privacy passed on `652` as reported. Complete bidirectional and deletion acceptance remains required. |
| Weather, live data and alerts | Configure sources/places, refresh headlessly, report source age/offline state, honor notification rules/quiet hours, deliver appropriate background alerts and open the relevant item. | Headless refresh passed on `652`. Delivery after closing the browser is a confirmed open implementation gap; inbox refresh alone does not close it. |
| First aid | Read reference guides; run CPR visual/audio cues, stop/restart and sound controls; create/edit/export patient records with the existing local privacy boundary. | Browser CPR audio and delay recovery are feature follow-up work. Preserve clinical text, configured rate/30:2 and native timing behavior; browser recovery must not replay missed beats. Patient records already have browser-local storage/export; do not move them into host sync to imitate another platform. |
| Pairing and sharing | Show/read/paste link codes, external-link handoff, authenticate, transfer verified data in both directions, survive restarts and route loss, converge changes/deletions. | IP/Reticulum settings and persistence exist; recovery fix is separately tested. QR/camera acceptance is excluded from Linux scope. External `cachelink:` handoff remains open. Disposable-peer authentication blocked deletion testing. |
| Bluetooth | Correct service-account access, adapter absence/denial/loss/recovery, paired-device preservation, both initiation directions and verified payloads with IP isolated. | Earlier source-specific software checks passed, but first PR #61 CI failed the portable lifecycle live-peer assertion described above. Physical Linux↔Android/iPhone acceptance remains blocked by missing hardware. A ready badge is not transfer evidence. |
| Settings, privacy and updates | API keys, storage controls, notification/appearance settings, setup, source/version identity, logs, technical recording/export, and eligible Linux updates. | Host-owned settings and update eligibility exist. Helper recording start/stop/export is implemented; browser UI and Rust model-event coverage remain open. Confirm every applicable setting's persistence and behavior. |
| Packaging and publication | Reproducible complete packages for both architectures, verified installation, preserved state, rollback, final runtime checks and durable accepted downloads. | `652` packages/install/rollback passed. Final combined/feature packages, installation and accepted release publication remain pending. |

## Confirmed implementation gaps and ownership

| Gap | Source evidence | Work needed and completion proof |
| --- | --- | --- |
| Browser QR camera pairing (excluded Linux acceptance scope) | [scanner selection](../app/lib/sharing/link_scan.dart), [browser scanner](../app/lib/sharing/link_scan_zxing_web.dart) | Preserve implemented local offline decoding, permission feedback and lifecycle cleanup plus shared/phone regressions. Real QR/camera checks are not a Linux completion gate. Authenticated linking remains required through a permitted route. |
| CPR sound | [feedback](../app/lib/firstaid/cpr_feedback.dart), [screen](../app/lib/firstaid/first_aid_screen.dart) | Browser audio and delayed recovery passed automated and controlled interactive checks on `958`. A person hearing both the tick and breaths cue remains unverified. Preserve configured timing/clinical content, visual fallback, lifecycle cleanup and native behavior. |
| Host library and ZIM icons | [library actions](../app/lib/browse/browse_screen.dart), [active Catalog](../app/lib/library/catalog_page.dart), [host item owner](../server/src/library.rs) | Picker, saved bytes, catalogue artwork and fallback preservation passed on `958`; active ordinary-library Catalog/detail rendering failed and is repaired by the follow-up above. Verify the actual two views on the published repair. Confined authenticated item-owned writes and install/remove coordination remain unchanged. |
| Closed-browser alert delivery | [host refresh owner](../server/helper/bin/live_timer.dart), [browser delivery](../app/lib/weather/browser_notification_web.dart) | Implement an appropriate delivery owner. A local Linux desktop session and a remote browser are different delivery targets; record each supported behavior. Reuse notification rules/deduplication, handle absent desktop/permission, and verify alert delivery after tabs close. |
| Complete technical recording | [browser recorder](../app/lib/platform/app_recording_web.dart), [host recorder](../server/helper/bin/technical_recording.dart), [model service](../server/src/llm.rs) | Add bounded typed UI/model producers to the existing recording owner, with source/session identity, stop/restart fencing, loss accounting and privacy tests. Do not mark coverage integrated before actual producers exist. |
| External link handoff | [link inbox](../app/lib/sharing/link_inbox.dart), [Linux handoff follow-up](LINUX_LINK_HANDOFF.md) | The follow-up implements a Linux desktop handler and browser/sign-in handoff into the existing confirmation. It needs its own source checks and actual desktop/package/peer acceptance. Pasting a code and reading a camera QR remain separate paths; remote browsers on other operating systems need their own handler. |

GPU backends, desktop notification/session requirements, background location, car integrations, dialer integration and haptics must remain explicit capability/performance/scope items. Do not assert new hardware exists or silently change the goal. Inspect which phone functions they actually provide and whether Linux has an equivalent; record a reasoned applicability decision before declaring completion.

## Execution order and completion

1. Preserve the installed service and existing crash artifacts. Finish the native PDF diagnosis and recording-test investigation with their current owners. Do not change the retained native binaries to test a speculative fix or acceleration backend.
2. Review and validate the feature follow-up independently. Run focused unit/widget/browser regressions, dependency-lock validation and web compilation, followed by required phone/shared-code regressions. Repair the ordinary-library Catalog/detail rendering and retain the completed independent browser results. Audible CPR and permitted peer linking remain open; Linux QR/camera acceptance is excluded.
3. Finish the remaining implementation gaps and the per-action phone comparison. Record every remaining blocked/not-run action; do not replace those results with a percentage or a module-level assertion.
4. Select one final signed source containing the accepted repairs and feature changes. Validate that source, build both complete packages, install on the test host and repeat affected acceptance, including automatic helper restart with zero API traffic and real sharing/deletion convergence.
5. Publish the accepted Linux download and correct update metadata through the project's release process only after its existing acceptance requirements are met.

Follow [LINUX_LOCAL_VALIDATION.md](LINUX_LOCAL_VALIDATION.md) for the established commands and host checks. Its existing phone, deployment and release holds remain in force; this feature follow-up does not lift them. Approved builder cleanup is complete and no additional deletion is part of this work.

## Focused feature-follow-up checks

Run from `app/` on the selected follow-up source. The first candidate was edited without a Dart/Flutter toolchain. Follow-up validation uses the project's pinned Flutter version; record the exact command, source, result and limitations rather than carrying earlier results forward.

```sh
flutter pub get --enforce-lockfile
flutter analyze
flutter test --no-pub \
  test/link_scan_camera_test.dart test/link_scan_decode_test.dart \
  test/link_scan_test.dart test/link_qr_decode_test.dart \
  test/cpr_audio_feedback_test.dart test/cpr_feedback_test.dart \
  test/cpr_metronome_test.dart test/cpr_diagnostics_test.dart \
  test/first_aid_screen_test.dart \
  test/browse/web_library_icons_test.dart test/browse/zim_icon_test.dart \
  test/browse/web_library_test.dart test/browse/web_device_test.dart \
  test/browse/browse_state_test.dart
flutter test --no-pub --platform chrome \
  test/link_scan_camera_test.dart test/link_scan_decode_test.dart \
  test/cpr_audio_feedback_test.dart test/cpr_metronome_test.dart \
  test/browse/web_library_icons_test.dart
flutter build web --no-pub --release --no-tree-shake-icons --no-web-resources-cdn
```

The browser test job is wired into the existing Tests workflow. Those tests verify code and lifecycle behavior; they do not claim an actual camera or speakers were exercised.

The icon operation also needs affected Rust checks from the repository root:

```sh
cargo test --locked --manifest-path packages/cache_search/native/Cargo.toml \
  -p cache_server --lib item_icon
cargo test --locked --manifest-path packages/cache_search/native/Cargo.toml \
  -p cache_server --test library
cargo clippy --locked --manifest-path packages/cache_search/native/Cargo.toml \
  -p cache_server --all-targets -- -D warnings
```

The icon API accepts a bounded PNG for an existing opaque item ID, never a client-supplied filesystem path. Verify authentication, size/dimension/type rejection, removed/missing items, both write/delete lock orders and no recreated folders or orphan sidecars from those operations. Preserve the distinction between a bounded PNG envelope check on the server and actual image decoding/normalization in the browser.

Real browser acceptance must cover:

- Linking: use a disposable authenticated peer through a route cleared by the recovery owner. Preserve show/read/paste behavior and verify the applicable transfer/deletion actions. QR/camera checks are excluded from Linux scope; do not use held phones to satisfy them.
- CPR: audible tick and breaths cue from an explicit Start action, disabled sound, Stop, page departure, rapid restart, Continue during the cue gap and recovery from a long tab/system delay. Check that no burst of old sounds plays and that native phone timing/feedback remains unchanged.
- Icons: choose/replace, reopen, observe from another tab, fetch catalogue/ZIM artwork, retain a chosen icon over fallback artwork, reject invalid images, and handle a removed library without recreating it. Confirm the actual active Catalog row and ordinary-library detail page display the saved image, including replacement while open. Confirm the phone menu and Tactical tinting remain intact.

Keep saved crash binaries and the installed service unchanged during these focused checks. Do not turn this handoff into another complete native rebuild or deployment before the existing prerequisites are met.
