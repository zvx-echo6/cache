# Linux parity: local Codex validation

Goal: validate Cache's Linux host/browser parity changes against the current shared source. Live turn-by-turn navigation and handset-only functions are excluded. The implementation inventory and remaining acceptance work are in [LINUX_PARITY.md](LINUX_PARITY.md).

## Keep the recovery work and Linux work coherent

The combined Linux/recovery source is published as signed commit `146b7c2de7f103f224c3f3dfa8748b103be0a588` on `fix/reticulum-recovery-hardening-20261203`. It descends from `60a6dfba8ec559e4ea62759203c8bac9e806d89d` and preserves the Linux integration, `a9768a0108d7c600e0157ed64c3720c29acea056` and subsequent recovery work. PR #56 records the completed local validation for that baseline; those results do not cover later source changes.

The December 4 Linux follow-up is on `fix/linux-parity-followup-20261204`, based on that combined source. It fixes Bluetooth connection ownership/cleanup, package preflight, browser sharing refresh and same-size share-change detection. Resolve its current full SHA from GitHub before testing. Inspect both local and remote recovery heads, preserve any later work, and use a separate clean worktree. Do not reset or force-push over another lane's changes or apply an existing ancestor twice.

Codex owns compilation, deployment and runtime/physical tests for the follow-up. Record the exact final source, run its affected regressions and the existing full gates, and build both architectures from that same source. The older lane's disk-reserve interruption remains a failed/incomplete attempt in its ledger; keep the later coordinator's complete results separately bound to their actual tested source. A published development change is not an accepted release. Keep the phone-candidate hold and recovery acceptance requirements in place.

Use the existing configured builders and the toolchain pins from the workflows: Rust 1.99.1, Flutter 3.44.8 and Dart 3.12.2. The full Linux recipe is [.github/workflows/server-release.yml](../.github/workflows/server-release.yml). It builds x86_64 and aarch64 natively in the existing Ubuntu 22.04 containers, with the existing pinned libzim, Valhalla, OCR data and model inputs. Do not substitute an arbitrary new toolchain or drop a failing feature gate.

## Fast checks

From `server/helper`:

```sh
dart pub get --enforce-lockfile
dart analyze
dart test
mkdir -p build
dart compile exe bin/cache_core_helper.dart -o build/cache-core-helper
```

Tests requiring a native core are not satisfied by their pre-build skipped result; the full package workflow runs the real sharing loopback after the native build. The helper suite now includes recording ownership/privacy and host Bluetooth/entry-point lifecycle tests.

From the repository root, as an ordinary user:

```sh
sh server/packaging/test/install_test.sh
bash -n server/packaging/os-check.sh
bash -n packages/cache_llama/scripts/build-linux.sh
git diff --check
```

The installer regression uses temporary paths and stubbed system commands. It is not an installation instruction for the real host.

From `app`, resolve dependencies using the pinned Flutter SDK, run analysis and the full normal Flutter tests, then build the browser app:

```sh
flutter pub get --enforce-lockfile
flutter analyze
flutter test
flutter test --no-pub --platform chrome test/app_recording_web_test.dart
flutter build web --no-pub --release --no-tree-shake-icons --no-web-resources-cdn
```

Focused regressions include `sharing_web_test.dart`, `server_model_loaded_test.dart`, `chat_model_start_test.dart`, `model_release_test.dart`, `ask_idle_release_test.dart`, `app_update_test.dart`, `update_diagnostics_test.dart`, `llm_remote_parity_test.dart`, `app_recording_host_test.dart`, `route_steps_test.dart`, `nav_ui_test.dart`, `nav_state_test.dart`, `app_actions_test.dart` and the library deletion/server tests. Run the existing app recording, diagnostic controller, spool, save/export and retention tests too: the pure Dart recording implementation is now shared with mobile.

From both `packages/cache_search` and `packages/cache_llama`, run `flutter pub get`, `flutter analyze` and `flutter test --no-pub` with the pinned Flutter SDK. These package directories do not commit independent lockfiles; use their existing CI resolution policy. App tests do not execute dependency-package tests. The search package covers shared recording exports and the bounded HTTP transport. In `packages/cache_llama`, also run `flutter test --no-pub --platform chrome test/observation_web_test.dart`. Default VM tests skip browser-only cases. Preserve the existing render, guide and identity checks where their paths apply.

From `packages/cache_search/native`, with the workflow's native dependencies prepared:

```sh
cargo test --workspace --locked --no-fail-fast
cargo test --locked -p cache_server --test proxy
cargo clippy --locked -p cache_server --all-targets -- -D warnings
cargo test --locked -p cache_rns --features linux-bluetooth,diagnostics
cargo test --locked -p cache_sync --features linux-bluetooth,diagnostics --test linux_bluetooth --test share_revision
cargo test --locked -p cache_rns --features linux-bluetooth,diagnostics,internal-acceptance --lib --test linux_bluetooth_health --test linux_bluetooth_peer_lifecycle
cargo test --locked -p cache_sync --features linux-bluetooth,diagnostics,internal-acceptance --test linux_bluetooth --test share_revision
cargo clippy --locked -p cache_rns -p cache_sync --all-targets --features cache_rns/linux-bluetooth,cache_rns/diagnostics,cache_sync/linux-bluetooth,cache_sync/diagnostics -- -D warnings
```

The follow-up adds `cache_sync/tests/share_revision.rs`, `cache_rns/tests/linux_bluetooth_peer_lifecycle.rs`, helper settled-revision coverage and browser setup/retry/disposal coverage in `sharing_web_test.dart`. The normal workspace does not enable Linux Bluetooth; require the explicit feature suites above so its ownership tests actually run. The pure production peer-lifecycle module is compiled by the consumer test because dependency unit tests do not run automatically.

The helper supervision follow-up adds subprocess regressions in `server/tests/proxy.rs`. Prove idle-child recovery by observing child lifecycle files and the replacement's `open`, before sending another API request. Polling `/api/core` or `/api/status` while waiting would mask the original defect. Include healthy idle operation, repeated child exits, and shutdown during restart/backoff or startup. The existing full workspace and both native package jobs already include these tests.

The workspace includes `cache_server`; for a focused repair cycle use its LLM, Bookshelves and own-book tests rather than rerunning everything repeatedly. Run the explicit portable Reticulum/Bluetooth and internal-acceptance feature checks required by [PR #56's guide](RETICULUM_LOCAL_VALIDATION.md) as well. The dedicated Linux feature must not silently replace those bridge checks.

Normal Linux Bluetooth suites do not open a radio. On an intended test host, the explicit ignored adapter probe is:

```sh
cargo test --locked -p cache_sync --features linux-bluetooth,diagnostics --test linux_bluetooth -- --ignored --nocapture
```

This opens BlueZ and checks bounded readiness/unavailability plus independent IP policy. It does not establish Cache authentication or payload acceptance. Run it under the actual service account as well as any interactive development account where appropriate.

## Build matching complete packages

Run the existing Linux build workflow on the final Linux branch. Check the run's full `head_sha` against the selected commit; workflow dispatch takes a ref, and that ref must still point to the intended source. No extra workflow input is required or defined.

Require all seven jobs: web, both Valhalla jobs, both native package jobs and both Debian package checks. Do not substitute a helper-only artifact. The package includes a web app, helper, Rust core, model library, routing library and data dependencies that must agree.

For each architecture, retain the tarball and its checksum plus the CI URL. In a clean inspection directory containing only that artifact and its sidecar, verify the tarball checksum before unpacking it. Substitute the exact artifact name:

```sh
linux_tarball='cache-VERSION-SHORTSHA-linux-ARCH.tar.gz'
sha256sum --strict --check "$linux_tarball.sha256"
mkdir unpacked
tar -xzf "$linux_tarball" -C unpacked
cd unpacked
```

Enter the extracted package root and inspect:

```sh
cat SOURCE ARCH VERSION BUILD-INFO.txt
sha256sum --strict --check SHA256SUMS
test "$(cat web/SOURCE)" = "$(cat SOURCE)"
```

`SOURCE` must be the selected full commit. `ARCH` must match the target host. The server's `0.1.0+<sha>` version is distinct from the Flutter app version; record both. Confirm `BUILD-INFO.txt` records the Linux Bluetooth feature, and the package includes the current model warm/epoch/configuration symbols. Receipt/checksum success is artifact identification, not proof that every feature works. Current x86_64 model inference requires AVX2, FMA and F16C; aarch64 packages use the existing Armv8-A baseline.

## Acceptance on a test host

Use the existing install/upgrade procedure in [server/README.md](../server/README.md), on the intended Linux architecture. Record the current installation first and retain the supported rollback path. Preserve the host's Cache identity, linked peers, library, notebook data, authentication and settings. Keep production rollout separate from test-host acceptance.

| Check | Required evidence |
| --- | --- |
| Offline UI | With internet unavailable but the browser able to reach the host, open the app, fonts, saved books, maps and video. No CDN dependency is required for the app shell. |
| Ask and two tabs | Load a real model. While tab A generates, hide tab B or leave Ask in it beyond the idle/background grace periods. A continues; the model remains loaded. Explicit Unload retains its documented shared-server effect. |
| Ask results | Tool calls return local results; citations open the correct document/page/place. Current generation timing/reuse fields reach the browser without inventing values when a backend lacks them. |
| Model warm and prefix | Use a real model and eligible stable system prompt/tools. Compare warm check, warm read, repeated warm and generation reuse. Unload/reload and show prefix restoration from the host-owned folder. Browser-supplied filesystem options cannot change that folder. |
| Model cancellation | Cancel a queued warm while another tab generates, then cancel active long warm/prefill before its first result. The canceled request releases the queue; the other tab and next request continue. Disconnect the browser during prefill and verify the same ownership. |
| Headless work | Start a library index, a model/region download and an enabled live-data refresh as applicable; close the tabs and reopen later. Show host progress/persistence, not a browser-only timer. An equal-size incoming edit or rename must trigger the settled-change callback even when file/byte totals stay unchanged. |
| Helper crash recovery | With browsers closed and no core/status API traffic, terminate only the owned Dart helper while leaving the Rust server running. Observe automatic child replacement and core reopening through process/journal evidence before querying the API. Verify enabled background work resumes with preserved settings. Record exit, restart and ready times; retain the configured retry backoff. Repeat the crash, then stop the service during restart and show that no replacement survives the stop. A healthy idle helper must not be restarted. |
| Reticulum settings | Add an entry point, edit it without re-entering an unchanged private credential, toggle it, reopen a second tab and restart the helper. Show persisted state and real connector status. An existing tab opened before setup must observe setup in another tab, and an initial failed status read must recover without reloading. Stored passphrases are not returned by the browser API. |
| Phone sharing | Pair using the existing code/Nearby flow. Send a new eligible file each way between Linux and a current validated phone build. Verify destination size/hash, then test automatic recovery after an active IP path is interrupted with another eligible path available. |
| Host Bluetooth | Enable Bluetooth, close all tabs and verify the host session remains. Two tabs show the same wanted/status state; helper restart restores wanted state. Test adapter absent, denied D-Bus, powered off, daemon loss and recovery. Connect an unrelated keyboard/headset while Cache is enabled; it must stay connected and paired beyond the setup timeout. IP sharing continues. A ready adapter and peer count are not authentication proof. |
| Technical recording | Opening/status polling does not start recording. Start in tab A, observe in B, close both and perform headless work. Reopen, stop, export and validate the schema, source identity, bounded retention and native stop/drain state. Inspect for forbidden raw paths, queries, payloads or exception text. Explicitly report missing event families. |
| Own-book deletion | On disposable linked data, delete an own book from the browser and verify all intended pack versions disappear and tombstones converge. Catalog/search updates may follow the scheduled rebuild. Unrelated/public copies, source originals, history and PDFs referenced by another book survive. Traversal/symlink requests fail without touching external data. |
| Route planning | Open downloaded maps, search a place and plan a road/off-road route where the installed data supports it. Do not require live navigation. |
| Notebooks | Edit and sync ordinary entries and attachments; verify connected-folder changes with the tab closed. Preserve private exclusions. |
| Updates | A phone-only release manifest offers no Linux update. An explicit newer Linux build shows its correct version/notes/link. Do not publish a Linux manifest entry before the matching accepted package is downloadable. |
| Upgrade | Before installing a valid package, try the wrong architecture and a changed/incomplete receipt on disposable test data: current/previous releases, service and data must remain untouched. Then install the exact new source, verify service startup, identity/peers/data/settings preservation and rollback. |

For failover, record the time from the actual fault to an authenticated alternate and separately to new verified file bytes. A connected badge or a completed download without a measured interruption does not establish automatic recovery.

Bluetooth cleanup must retain pairing/trust records for owned devices reported paired, trusted or unknown. Cache may refresh a device's discovery record only after two positive unpaired/untrusted readings. Verify ordinary unpaired reconnect as well as retained paired/trusted devices. BlueZ `Disconnect` blocks incoming LE for an untrusted device until a later `Connect`; explicitly test the paired-but-untrusted case and record whether an active reconnect is needed. Metadata reads and cleanup share a two-second budget. Exercise failed cleanup and verify it cannot permanently consume all peer slots. These are physical acceptance gates, not results supplied by the radio-free policy tests.

For physical Bluetooth, isolate all IP carriers for the test pair and prove both initiation directions, authenticated Cache identity, new verified payload bytes and final size/hash on Linux↔Android and Linux↔iPhone. Restore the ordinary IP policy afterward. Test automatic recovery with a pending file, not only reconnection while idle. Preserve the existing phone installation/testing hold until its separate full validation and matching-candidate prerequisites are satisfied.

Use a single 30-second deadline from the actual connector fault when assessing the recovery target; include detection, alternate setup, authentication and new verified transfer bytes. Record the negotiated transport rather than inferring it from a badge. Keep five-peer fairness results separate from the two-device baseline.

## Feature parity completion

Complete the action-level inventory in [LINUX_FEATURE_PARITY.md](LINUX_FEATURE_PARITY.md) alongside the checks in this guide. Camera pairing, CPR audio, library/ZIM icons, background notification delivery, external-link handoff and complete diagnostic coverage remain feature work until their corresponding implementation and runtime evidence are recorded. A green package or a subset of successful runtime checks does not establish full parity.

Keep installed `652` results, the combined helper/recovery candidate and subsequent feature changes separately identified. For each new feature, run its focused tests and real browser/host acceptance before treating it as delivered. Preserve ongoing PDF and recording investigations and their exact original inputs.

## Completion report

Return the final source SHA, PR and CI links, both Linux artifact identities/checksums, the installed test-host version, a short result for each applicable acceptance row and the remaining failures. For each gate say passed, failed, skipped or not run. Distinguish source implementation, software validation and physical acceptance. Report any correction as a new source SHA and repeat the checks affected by it before producing a package; all final candidates must agree on source.

Live navigation is the explicit agreed exclusion. Record other hardware/platform applicability decisions individually; do not silently exclude desktop-capable equivalents. Rust-server/browser diagnostic event families outside the helper recorder, notification delivery and the other implementation gaps remain open in the feature checklist. Record GPU acceleration separately from functional Ask parity. RNode/gateway work must be compared with the actual phone baseline before being counted as a parity gap, and release publication remains a separate recorded step.
