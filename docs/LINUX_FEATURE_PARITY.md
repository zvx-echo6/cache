# Linux feature parity: completion checklist

## Goal and evidence rules

The target is full functional parity with Cache on Android and iOS. **Live navigation is the owner's explicit exclusion.** A successful build, a present module screen, or passing tests for a subset of actions does not complete the feature comparison.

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
| Feature follow-up based on PR #60 | QR pairing, browser CPR sound and host library icons are additional source work. Their code review/tests must retain their own identities; installed `652` passes do not validate them. |

The native Flutter Add PDF abort is unresolved. Codex reports a successful controlled capture on `652`: `flutter_tester` PID 2827465, aborting DartWorker thread 2827475, all 39 threads retained. Named frames include `cs_ingest_step`, `dlopen` and a `std::regex` constructor in `libcache_llama.so`. This identifies an observed call path, not a cause. Resolve unnamed frames and examine retained stderr with matching binaries/symbols before selecting a repair. The loaded PDFium bytes matching the pinned archive establish identity only.

The installed browser/server PDF build passed with real embeddings and identical stored bytes. Keep that result separate from the native Flutter abort. The recording investigation has demonstrated a possible fixture-timing assumption failure, but has not established the cause of the PR #60 CI failure. Neither failure is waived by the other passing checks.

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
| First aid | Read reference guides; run CPR visual/audio cues, stop/restart and sound controls; create/edit/export patient records with the existing local privacy boundary. | Browser CPR audio is feature follow-up work. Clinical text and metronome timing are unchanged. Patient records already have browser-local storage/export; do not move them into host sync to imitate another platform. |
| Pairing and sharing | Show/read/paste link codes, camera scan where available, external-link handoff, authenticate, transfer verified data in both directions, survive restarts and route loss, converge changes/deletions. | IP/Reticulum settings and persistence exist; recovery fix is separately tested. Browser QR scanning is feature follow-up work. External `cachelink:` handoff remains open. Disposable-peer authentication blocked deletion testing. |
| Bluetooth | Correct service-account access, adapter absence/denial/loss/recovery, paired-device preservation, both initiation directions and verified payloads with IP isolated. | Software checks passed. Physical Linux↔Android/iPhone acceptance remains blocked by missing hardware. A ready badge is not transfer evidence. |
| Settings, privacy and updates | API keys, storage controls, notification/appearance settings, setup, source/version identity, logs, technical recording/export, and eligible Linux updates. | Host-owned settings and update eligibility exist. Helper recording start/stop/export is implemented; browser UI and Rust model-event coverage remain open. Confirm every applicable setting's persistence and behavior. |
| Packaging and publication | Reproducible complete packages for both architectures, verified installation, preserved state, rollback, final runtime checks and durable accepted downloads. | `652` packages/install/rollback passed. Final combined/feature packages, installation and accepted release publication remain pending. |

## Confirmed implementation gaps and ownership

| Gap | Source evidence | Work needed and completion proof |
| --- | --- | --- |
| Browser QR camera pairing | [scanner selection](../app/lib/sharing/link_scan.dart), [browser scanner](../app/lib/sharing/link_scan_zxing_web.dart) | Add local offline decoding, permission/secure-origin feedback and lifecycle cleanup. Prove scan/authentication, cancellation, denied/missing camera, late permission response and phone regressions. No remote decode service. |
| CPR sound | [feedback](../app/lib/firstaid/cpr_feedback.dart), [screen](../app/lib/firstaid/first_aid_screen.dart) | Add browser audio for the same existing tick and breaths cue. Preserve timing/clinical content and visual fallback. Prove sound selection, lifecycle cleanup, stop during initialization/cue, rapid restart and phone behavior. |
| Host library and ZIM icons | [library actions](../app/lib/browse/browse_screen.dart), [host item owner](../server/src/library.rs) | Read through the confined host filesystem; write through the authenticated installed-item icon operation under the existing install/remove lock. No parent directory creation. Keep extracted fallback artwork in memory. Prove replace/reopen, source icons, invalid input/path rejection and concurrent deletion. |
| Closed-browser alert delivery | [host refresh owner](../server/helper/bin/live_timer.dart), [browser delivery](../app/lib/weather/browser_notification_web.dart) | Implement an appropriate delivery owner. A local Linux desktop session and a remote browser are different delivery targets; record each supported behavior. Reuse notification rules/deduplication, handle absent desktop/permission, and verify alert delivery after tabs close. |
| Complete technical recording | [browser recorder](../app/lib/platform/app_recording_web.dart), [host recorder](../server/helper/bin/technical_recording.dart), [model service](../server/src/llm.rs) | Add bounded typed UI/model producers to the existing recording owner, with source/session identity, stop/restart fencing, loss accounting and privacy tests. Do not mark coverage integrated before actual producers exist. |
| External link handoff | [link inbox](../app/lib/sharing/link_inbox.dart) | Establish the Linux/browser equivalent of opening a received Cache link. Pasting a code and reading a camera QR are separate supported paths; do not claim they also implement external URL handling. |

GPU backends, desktop notification/session requirements, background location, car integrations, dialer integration and haptics must remain explicit capability/performance/scope items. Do not assert new hardware exists or silently change the goal. Inspect which phone functions they actually provide and whether Linux has an equivalent; record a reasoned applicability decision before declaring completion.

## Execution order and completion

1. Preserve the installed service and existing crash artifacts. Finish the native PDF diagnosis and recording-test investigation with their current owners. Do not change the retained native binaries to test a speculative fix or acceleration backend.
2. Review and validate the feature follow-up independently. Run focused unit/widget/browser regressions, dependency-lock validation and web compilation, followed by required phone/shared-code regressions. New camera/audio/icon behavior still needs real browser acceptance.
3. Finish the remaining implementation gaps and the per-action phone comparison. Record every remaining blocked/not-run action; do not replace those results with a percentage or a module-level assertion.
4. Select one final signed source containing the accepted repairs and feature changes. Validate that source, build both complete packages, install on the test host and repeat affected acceptance, including automatic helper restart with zero API traffic and real sharing/deletion convergence.
5. Publish the accepted Linux download and correct update metadata through the project's release process only after its existing acceptance requirements are met.

Follow [LINUX_LOCAL_VALIDATION.md](LINUX_LOCAL_VALIDATION.md) for the established commands and host checks. Its existing phone, deployment and release holds remain in force; this feature follow-up does not lift them. Approved builder cleanup is complete and no additional deletion is part of this work.

## Focused feature-follow-up checks

Run from `app/` on the selected follow-up source. The editing environment has no Dart/Flutter toolchain; source review and whitespace/manifest checks are not execution passes.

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
  test/cpr_audio_feedback_test.dart test/browse/web_library_icons_test.dart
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

- QR: HTTPS/localhost camera permission, denied/missing camera, cancellation while permission is pending, hidden-tab stop/retry, a real phone link code and authenticated linking. Plain HTTP at a remote LAN address is subject to browser camera restrictions and must show the fallback clearly.
- CPR: audible tick and breaths cue from an explicit Start action, disabled sound, Stop, page departure, rapid restart, Continue during the cue gap and recovery from a long tab/system delay. Check that no burst of old sounds plays and that native phone timing/feedback remains unchanged.
- Icons: choose/replace, reopen, observe from another tab, fetch catalogue/ZIM artwork, retain a chosen icon over fallback artwork, reject invalid images, and handle a removed library without recreating it. Confirm the phone menu and Tactical tinting remain intact.

Keep saved crash binaries and the installed service unchanged during these focused checks. Do not turn this handoff into another complete native rebuild or deployment before the existing prerequisites are met.
