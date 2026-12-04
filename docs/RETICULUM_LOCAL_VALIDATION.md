# Local Codex handoff: Reticulum recovery

Candidate branch: **`fix/reticulum-recovery-hardening-20261203`**.

Base commit: **`624d530f9ccf578f77c80341095ca226cbf212aa`** (build 74).

Read [the review](RETICULUM_REVIEW.md) for the findings and remaining hypotheses. This candidate changes native Rust and
Android code. Build the native core from the candidate; an app-only rebuild over an old native archive is not sufficient.
The editing environment did not have the project toolchains, so the commands below are required validation, not a record
of completed runs.

## 1. Start from the exact candidate

Use a clean, separate checkout or worktree. Preserve any existing local work. From an existing clone:

```sh
git fetch origin fix/reticulum-recovery-hardening-20261203
git worktree add --detach ../cache-reticulum-validation origin/fix/reticulum-recovery-hardening-20261203
cd ../cache-reticulum-validation
git rev-parse HEAD
git status --short
git submodule update --init --recursive
```

Record the full SHA and test results against it. If a correction is necessary, create a local branch from this detached
candidate and push only the intended follow-up to the recovery branch. Do not combine a different development branch's
native artifacts with this candidate. Preserve the repository's pinned dependency versions and existing build recipes.

Existing CI pins are Flutter **3.44.8**, Rust **1.99.1**, Java **21**, Android NDK **28.2.13676358**, and cargo-ndk **4.1.2**.
The current workflow files remain the authoritative recipe. Use the configured Linux host for portable Reticulum tests,
the existing Android builder for Android, and the Mac builder for iOS. A Windows-only run can omit target-gated Reticulum
tests; a successful command with zero relevant tests is not a pass for this work.

## 2. Rust gates on the configured Linux builder

Run from `packages/cache_search/native`. Preserve the normal workspace gate and add the explicit Bluetooth feature gates:

```sh
cargo test --workspace --locked --no-fail-fast
cargo test --locked -p cache_rns --features bluetooth --lib
cargo test --locked -p cache_sync --features bluetooth --lib route_health_tests
cargo test --locked -p cache_sync --features bluetooth --test bluetooth_lifecycle
cargo test --locked -p cache_rns --features bluetooth,diagnostics,internal-acceptance --lib contact_refresh_tests
cargo test --locked -p cache_sync --features bluetooth,diagnostics,internal-acceptance --lib route_health_tests
```

Use the existing [Tests workflow](../.github/workflows/tests.yml) for its pinned libzim/test-data setup and Clippy commands.
Keep the ordinary feature run as well as the explicit Bluetooth run. Capture each command's exit status and actual test
names/counts. Do not weaken a regression or remove a feature gate to obtain a green result.

The key regression expectations are:

- WiFiAuto exists after start-with-IP-denied -> IP-enabled, and after enabled -> disabled -> enabled.
- Repeated IP enables do not duplicate interfaces, Nearby sees the restored interface, and a healthy Bluetooth handle
  survives the enable transition.
- The production health wrapper gives cached-link failure handling time to run, retires only the stale cache owner and
  can authenticate a replacement within its operation budget.
- A late old-link result cannot erase the replacement; a still-valid in-flight file request is not physically closed by
  health-cache retirement.
- The lifecycle integration test exercises the preserved Bluetooth handle contract and revokes it on engine close.

The exact commands added in the candidate workflow should be run unchanged if a later commit adds a more specific test
target. These are portable/software regressions, not a physical Bluetooth acceptance result.

## 3. Android lifecycle and Flutter tests

The existing Android JVM job runs all tests in the Android test source set, including Bluetooth. This branch makes that
job run on relevant pull requests. For a focused local run, use the same setup:

```sh
cd app
flutter pub get
flutter build apk --config-only
cd android
./gradlew :app:testDebugUnitTest -PcacheSearchSkipCore=true \
  --tests 'com.happylittlellc.cache.reticulum.*' --stacktrace
```

On Windows, use `gradlew.bat` and the equivalent shell quoting. Omit `--tests` for the complete existing Android JVM suite.
`cacheSearchSkipCore=true` is appropriate for this JVM gate only; it must not be used to build the device acceptance APK.

Verify asynchronous scan and advertising failures, bounded retry behavior, callbacks from retired operations, stop during
backoff, an initial GATT request with no callback, null/failed GATT startup, timeout followed by a replacement attempt, and a
late callback from the old GATT object. None should release a newer attempt or destroy an unrelated healthy peer.

The initial request-to-connected phase has its own 8-second deadline. A timely connected callback starts the existing
separate 8-second GATT-readiness budget once; a duplicate callback must not renew it. Verify that a connection near the end
of the initial budget still receives the full readiness allowance, and that an initial callback arriving after its deadline
is rejected even before the next maintenance tick.

From `app`, run the ordinary Flutter checks:

```sh
flutter analyze
flutter test --no-pub
```

The build 74 library-disposal repair is part of the baseline. Preserve it. Use the repository's existing asset/setup steps
if a test needs them, and distinguish setup failures from behavioral regression failures.

## 4. Build fresh internal acceptance candidates

Assign unique test build numbers through the existing local release process. This branch intentionally does not choose a
build 75/76 number or change app version constants. Record which number maps to the candidate SHA on each platform. Use
the existing signing configuration and preserve installed app data during replacement.

### Android

The existing Gradle recipe reads the Flutter acceptance define and applies it to the Rust core, then writes/verifies a
native source receipt. From `app`, with `CACHE_TEST_BUILD_NUMBER` set to the assigned test version code:

```sh
ORG_GRADLE_PROJECT_cacheTestApk=true \
flutter build apk --release --target-platform android-arm64 \
  --build-number="$CACHE_TEST_BUILD_NUMBER" \
  --dart-define=CACHE_INTERNAL_ACCEPTANCE=true
```

On PowerShell, set `$env:ORG_GRADLE_PROJECT_cacheTestApk = 'true'` for the build and pass the assigned number using PowerShell
syntax; clear the temporary override afterward. Follow the existing
[test APK recipe](../.github/workflows/android-test-apk.yml) for prerequisites and artifact checks.

The GitHub `android-test-apk.yml` workflow currently has no `internal_acceptance` input. Do not invent one when dispatching
it; the local Flutter command above is the supported acceptance-mode path. Confirm the APK and its native receipt both
correspond to this source and mode before installing.

### iOS

Use the configured Mac builder and [iOS preflight](IOS_BUILD_PREFLIGHT.md) on this full SHA. With task-specific cache paths
outside the checkout, run the existing native recipes:

```sh
CACHE_INTERNAL_ACCEPTANCE=true \
packages/cache_search/ios/build-core.sh "$CACHE_IOS_NATIVE_CACHE"
packages/cache_llama/ios/build-native.sh "$CACHE_IOS_LLAMA_BUILD"
CACHE_INTERNAL_ACCEPTANCE=true \
python3 packages/cache_search/ios/core_build_receipt.py verify
```

Follow [ios-testflight.yml](../.github/workflows/ios-testflight.yml) for app configuration, CocoaPods, archive and signing.
Its Flutter config-only command must use the intended version/build number and
`--dart-define=CACHE_INTERNAL_ACCEPTANCE=true`. Verify the native receipt against the generated
`app/ios/Flutter/Generated.xcconfig` with the same mode before packaging.

If using the existing GitHub workflow for a build-only candidate, its supported inputs include the full source `ref`,
`stage=all`, `group=Family`, `internal_acceptance=true`, and `upload=false`. Internal acceptance is restricted to Family
builds by that workflow. No workflow dispatch or TestFlight upload is required merely to review this code change.

The USB diagnostic/regression workflows force acceptance off. The USB app-only reuse workflow also rejects native source
changes. They cannot establish that this native repair is present by reusing a build 74 core.

## 5. Physical acceptance sequence

Record device model/OS, installed app/build identity, native receipt, full source SHA, allowed networks, chosen transport,
foreground/background state and test direction. Start with both devices foregrounded. Run reverse-direction tests too;
Android central -> Apple peripheral and Apple central -> Android peripheral have different native callback paths.

1. **Baseline delivery:** isolate Bluetooth, confirm the intended paired peer, send fresh metadata and a new approximately
   1 MiB ordinary file in each direction. Verify destination bytes/hash, not just the local send state. Use a file eligible
   for the observed speed tier and absent from the receiver's content store.
2. **Wi-Fi restoration:** demonstrate local Reticulum Wi-Fi, remove permitted IP while retaining Bluetooth, restore IP,
   and prove local Reticulum discovery/authentication returns. Inspect the native interface and Bluetooth handle; iroh
   success alone is insufficient.
3. **Initial attempt recovery:** exercise a missing/failed Bluetooth startup and then a successful replacement. Retained
   address reservations or late callbacks must not block the replacement or close it.
4. **Active-route loss:** establish the actual carrier, keep a working eligible alternative available, interrupt that
   carrier during a pending eligible transfer and observe automatic recovery. Do not tap Sync, restart, re-pair or toggle
   another setting during the timed proof.
5. **Silent failure:** inject bounded traffic loss while the physical connector remains present. This tests a different
   path from a clean disconnect. Require a native armed receipt and evidence that packets were actually dropped.
6. **Restoration:** restore the original option and repeat the cycle. Check for duplicate sessions, cumulative delay,
   lost verified chunks and misleading connected status.
7. **Background:** repeat separately under screen lock, backgrounding and process restart. Label untested cases unverified.

### Existing internal acceptance controls

Open **Settings -> Sharing and sync -> Internal acceptance -> Connection acceptance**. Choose the native connector alias
and kind. A 45-second silent-drop interval allows a 30-second alternative-recovery measurement before the old route returns.
The supported activation choices include immediate activation and accepted-ciphertext thresholds.

Capture receipt state **`armed`**, the native monotonic armed timestamp, and TX/RX drop counters. A `waiting` receipt has not
yet injected the fault. Accepted ciphertext is not newly verified file progress. Refresh the receipt as needed; its UI does
not itself establish completed content delivery.

Technical recording is under **Settings -> Storage -> Advanced -> Technical recording**. Start it before the run, then stop
and save afterward. Keep enough evidence to align the original fault, authenticated replacement and verified content.

### Timing and integrity

For a working eligible alternate, measure fault -> first authenticated alternative response and fault -> first newly
verified bytes over that alternative. Target no more than 30 seconds for each. Then verify final destination size and hash.
Do not reset the clock when a retry begins, count buffered old-route bytes as alternative-route proof, or require an
arbitrarily large file to finish within the recovery interval.

The existing ignored real-rnsd test can also be run on the configured `cache-build-1` fixture:

```sh
cargo test --locked -p cache_sync --test real_rnsd_failover -- --ignored --nocapture
```

Read that test's setup first: it expects two prepared test hubs and deliberately stops hub1. Use only those dedicated test
hubs. Its existing final-hash check and 200-second completion bound do not supply the separate 30-second recovery assertion.

## 6. Reproduce the remaining findings before expanding the patch

- **Apple DATA readiness (F5):** record the negotiated GATT/L2CAP path. Test CONTROL-before-DATA, missing DATA, late DATA
  failure and a legitimate L2CAP-only session. Fix the required path's readiness condition without rejecting valid L2CAP.
- **Same-Reticulum active-file handoff (F6):** hold an old link's window pending while a new Reticulum link authenticates.
  Record immutable link ownership, file epoch and fresh verified bytes. A route-label change alone is not a pass. If the
  stream remains stuck, introduce ownership-aware promotion while preserving healthy-window and late-result behavior.
- **Peer fairness (F8):** use at least five saved peers, slow early candidates and a reachable later peer across several
  passes. Address fair admission before claiming a 30-second bound for every peer in a larger group.

These are follow-up gates, not implemented capabilities inferred from this first patch. Do not enable RNode or general phone
packet forwarding as a side effect of this recovery work.

## 7. Return the results

For each gate, return **pass, fail, blocked or unverified**, with the full SHA, command/run link, actual test count, concise
failure details and relevant artifact. For phone runs include the two recovery clocks, alternative-route evidence and final
file hash. State the exact installed Android and iOS builds. Keep sensitive signing material out of the record.

If a regression fails, fix the smallest demonstrated cause, add or preserve its regression, rerun the affected gate and
record the new SHA. Preserve the base's session-incarnation protections and working content. Do not reset or clear phone
data to make a recovery test pass. The final handoff should identify remaining failures plainly before the normal merge and
release decision.
