#!/usr/bin/env bash
# The signed Android TEST APK of one commit, built on the Sherman build machine (native Ubuntu, user "build").
# The steps are those of .github/workflows/android-test-apk.yml (jobs routing and app), run locally, plus the local-build
# checks used for the Android 1007xx test builds.
#
# Usage:  android-test-apk.sh <full 40-char sha> <test build number 100001..2100000000>
#
# LiteRT-LM is in the build by default (the engine version is litertlmVersion in app/android/gradle.properties). Optional:
# CACHE_TEST_LITERT=0 in the environment builds without it (Gradle property cacheLiteRt=false and
# --dart-define=CACHE_LITERT=false). info.txt says which it was.
#
# Run it from a job folder: /srv/build/work/cache/<date>-<job>/ holding a JOB.md and this script (copy it in; nothing is kept on
# Sherman between runs). The script clones the repo into <job>/src, builds there, and writes <job>/out/apk-<sha8>/ (APK, a
# .sha256 sidecar, info.txt, aapt2/apksigner output). HOME is pointed at <job>/home so Gradle, Dart and Flutter leave nothing in
# /home/build.
#
# Signing: the Play upload key, from <job>/sign/in.txt (mode 600): line 1 the key password (the store and key password are the
# same, alias "upload"), line 2 the keystore as one line of base64. The driver writes it through ssh stdin. The script decodes it,
# checks the certificate against the pinned upload certificate below (fails if it differs), and removes in.txt, the decoded
# keystore and key.properties when it ends, whatever happens. It never prints the password or the key.
#
# Run it as a user unit, with the ssh session kept open (no lingering for build):
#   systemd-run --user --wait --collect --unit=build-cache-<job> -p Nice=10 -p CPUQuota=1000% bash <job>/android-test-apk.sh <sha> <n>
set -euo pipefail

sha=${1:-}; bn=${2:-}
[[ $sha =~ ^[0-9a-f]{40}$ ]] || { echo "usage: $0 <full 40-char sha> <test build number>" >&2; exit 2; }
[[ $bn =~ ^[0-9]{1,10}$ ]] && (( bn > 100000 && bn <= 2100000000 )) || { echo "ERROR: test build number must be 100001..2100000000" >&2; exit 2; }

REPO_URL=${CACHE_REPO_URL:-https://github.com/zvx-echo6/cache.git}
LITERT=${CACHE_TEST_LITERT:-1}
[[ $LITERT == 0 || $LITERT == 1 ]] || { echo "ERROR: CACHE_TEST_LITERT must be 0, 1 or unset" >&2; exit 2; }
litert_env=(); litert_defs=()
if [[ $LITERT == 0 ]]; then litert_env=(ORG_GRADLE_PROJECT_cacheLiteRt=false); litert_defs=(--dart-define=CACHE_LITERT=false); fi
# The upload certificate SHA-256 the signer must have (lower case hex, no colons).
UPLOAD_CERT_SHA256=9fddd1f830a36434571db9c75dbf08708be5d5be4eccfe5b6bee23a7a8db3191
SHIM_DIR=/srv/build/data/cache/valhalla-android-3.7.0
PINNED_DIR=/srv/build/cache/pinned

job=$(cd "$(dirname "$0")" && pwd)
case $job in /srv/build/work/cache/*) ;; *) echo "ERROR: run this from a job folder under /srv/build/work/cache/" >&2; exit 2 ;; esac
[[ -f $job/JOB.md ]] || { echo "ERROR: $job/JOB.md is missing" >&2; exit 2; }
src=$job/src; sign=$job/sign; out=$job/out/apk-${sha:0:8}

# shellcheck disable=SC1091
. /srv/build/tools/env.sh
mkdir -p "$job/home" "$job/logs"
# env.sh sets one shared GRADLE_USER_HOME for every job. The exit trap's "--stop" stops every daemon that uses that home, so one
# job ending killed another job's build in progress (build 101043, 2026-12-26). Give this job its own home (and so its own
# daemon folder); "--stop" then only touches this job's daemon.
export GRADLE_USER_HOME=$job/gradle-home
mkdir -p "$GRADLE_USER_HOME"
# Still reuse the shared downloads: Gradle reads this dependency cache (modules-2) read-only and never copies or writes to it.
export GRADLE_RO_DEP_CACHE=/srv/build/cache/gradle/caches
# The wrapper distribution (about 760 MB) is shared by a symlink to avoid a download per job. This is safe for isolation: daemons
# live under $GRADLE_USER_HOME/daemon, not wrapper/, and "--stop" only signals daemons.
ln -sfn /srv/build/cache/gradle/wrapper "$GRADLE_USER_HOME/wrapper"
export HOME=$job/home
# The JVM takes user.home from the account, not from HOME; point it at the job folder too (Gradle, Kotlin daemon, Android tools).
export JAVA_TOOL_OPTIONS="${JAVA_TOOL_OPTIONS:-} -Duser.home=$HOME"
log() { echo "$(TZ=America/Boise date +%H:%M:%S) $*"; }

cleanup() {
  rm -f "$sign/in.txt" "$sign/upload.jks" "$sign/cert.sha256" "$src/app/android/key.properties"
  # Safe now: GRADLE_USER_HOME is per job, so this stops only this job's daemon, not other jobs' builds.
  if [[ -x $src/app/android/gradlew ]]; then (cd "$src/app/android" && ./gradlew --stop > /dev/null 2>&1) || true; fi
}
trap cleanup EXIT

t0=$(date +%s)
log "test APK of $sha, build number $bn"
mkdir -p "$sign"; chmod 700 "$sign"
[[ -s $sign/in.txt ]] || { echo "ERROR: upload signing input required ($sign/in.txt)"; exit 1; }

# ---- source: that exact commit ----
test -d "$src/.git" || git clone --no-checkout "$REPO_URL" "$src"
git -C "$src" fetch --quiet origin "$sha" 2> /dev/null || git -C "$src" fetch --quiet origin
git -C "$src" checkout --quiet --detach "$sha"
[[ $(git -C "$src" rev-parse HEAD) == "$sha" ]] || { echo "ERROR: checkout is not $sha"; exit 1; }
git -C "$src" submodule update --init --recursive --quiet
git -C "$src" diff --quiet && [[ -z $(git -C "$src" status --porcelain) ]] || { echo "ERROR: checkout is not clean"; exit 1; }
cd "$src"
bash .github/scripts/app-version.sh --store

# ---- routing library: the kept Valhalla shim, hash-checked and checked against packages/valhalla ----
shim=$SHIM_DIR/libvalhalla_shim.so
want=$(sed -n 's/^.*sha256 \([0-9a-f]\{64\}\).*$/\1/p' "$SHIM_DIR/README.md" | head -n 1)
[[ -n $want && $(sha256sum "$shim" | cut -d ' ' -f 1) == "$want" ]] || { echo "ERROR: the Valhalla shim does not match the sha256 in its README"; exit 1; }
shim_commit=$(sed -n 's/^- Cache commit: \([0-9a-f]\{40\}\).*$/\1/p' "$SHIM_DIR/README.md" | head -n 1)
[[ -n $shim_commit ]] || { echo "ERROR: no Cache commit in the shim README"; exit 1; }
git cat-file -e "$shim_commit^{commit}" 2> /dev/null || git fetch --quiet origin "$shim_commit" 2> /dev/null || true
if ! git diff --quiet "$shim_commit" "$sha" -- packages/valhalla; then
  echo "ERROR: packages/valhalla changed since the kept shim was built ($shim_commit); rebuild the shim first"; exit 1
fi
mkdir -p app/android/app/src/main/jniLibs/arm64-v8a
cp "$shim" app/android/app/src/main/jniLibs/arm64-v8a/
echo "Valhalla shim: $want (built from Cache $shim_commit)"

# ---- pinned PDFium and SQLite (sha256 pinned in .github/pinned-downloads.txt) ----
names="pdfium-chromium-7811-linux-x64.tgz pdfium-chromium-7811-android-arm64.tgz sqlite3-3.5.2-libsqlite3.x64.linux.so sqlite3-3.5.2-libsqlite3.arm64.android.so"
# shellcheck disable=SC2086
bash .github/scripts/pinned-download.sh fetch "$PINNED_DIR" $names
bash .github/scripts/seed-native-assets.sh "$PINNED_DIR" app linux-x64 android-arm64
rustc --version; cargo ndk --version

# ---- upload key: decode, check the certificate, write key.properties ----
umask 077
STORE_PASSWORD=$(sed -n 1p "$sign/in.txt"); export STORE_PASSWORD
sed -n 2p "$sign/in.txt" | base64 -d > "$sign/upload.jks"
rm -f "$sign/in.txt"
{ echo "storeFile=$sign/upload.jks"; echo "storePassword=$STORE_PASSWORD"; echo "keyAlias=upload"; echo "keyPassword=$STORE_PASSWORD"; } > app/android/key.properties
keytool -list -v -keystore "$sign/upload.jks" -storetype PKCS12 -storepass:env STORE_PASSWORD -alias upload 2> /dev/null \
  | sed -n 's/^[[:space:]]*SHA256: *//p' | head -n 1 | tr -d ':' | tr 'A-F' 'a-f' > "$sign/cert.sha256"
unset STORE_PASSWORD
test -s "$sign/cert.sha256" || { echo "ERROR: the upload keystore did not open with the password and alias upload"; exit 1; }
[[ $(cat "$sign/cert.sha256") == "$UPLOAD_CERT_SHA256" ]] || { echo "ERROR: unexpected upload signer"; exit 1; }
echo "upload certificate SHA-256: $(cat "$sign/cert.sha256")"
umask 022

# ---- build ----
cd app
flutter --version
flutter pub get --enforce-lockfile
env ORG_GRADLE_PROJECT_cacheTestApk=true ORG_GRADLE_PROJECT_cacheAndroidAuto=true "${litert_env[@]}" \
  flutter build apk --release --dart-define=CACHE_INTERNAL_ACCEPTANCE=true "${litert_defs[@]}" --target-platform android-arm64 --build-number="$bn"
cd "$src"
mkdir -p "$out"
apk=$out/Cache-test-${sha:0:7}.apk
cp app/build/app/outputs/flutter-apk/app-release.apk "$apk"
cp app/build/cache_search/cargo-ndk/native-build-receipt.json "$out/native-build-receipt.json"

# ---- the workflow's "Verify the APK" ----
ls -l "$apk"; sha256sum "$apk"
CACHE_INTERNAL_ACCEPTANCE=true python3 -I - "$apk" "$out" "$src" <<'PY'
import hashlib, json, os, pathlib, sys, zipfile
apk, out, src = sys.argv[1], pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3])
receipt = json.loads((out / "native-build-receipt.json").read_text())
expected = os.environ["CACHE_INTERNAL_ACCEPTANCE"] == "true"
if receipt.get("internalAcceptance") is not expected:
    raise SystemExit("Native receipt does not match the requested Dart diagnostic mode")
command = receipt.get("cargoCommand", [])
if ("internal-acceptance" in command) != expected:
    raise SystemExit("Native Cargo feature does not match the requested diagnostic mode")
def file_hash(path):
    value = hashlib.sha256()
    with path.open("rb") as stream:
        while block := stream.read(1024 * 1024):
            value.update(block)
    return value.hexdigest()
source = src / "app/build/cache_search/cargo-ndk/jniLibs/arm64-v8a/libcache_search.so"
source_hash = file_hash(source)
if source_hash != receipt.get("binaries", {}).get("arm64-v8a"):
    raise SystemExit("Native JNI input does not match its source/mode receipt")
digest = hashlib.sha256()
with zipfile.ZipFile(apk) as z:
    with z.open("lib/arm64-v8a/libcache_search.so") as binary:
        while chunk := binary.read(1024 * 1024):
            digest.update(chunk)
packaged_hash = digest.hexdigest()
if packaged_hash != source_hash:
    # AGP may strip an already built library; pin both sides of that packaging step.
    inter = src / "app/build/app/intermediates"
    merged = inter / "merged_native_libs/release/mergeReleaseNativeLibs/out/lib/arm64-v8a/libcache_search.so"
    stripped = inter / "stripped_native_libs/release/stripReleaseDebugSymbols/out/lib/arm64-v8a/libcache_search.so"
    if not merged.is_file() or not stripped.is_file() or file_hash(merged) != source_hash or file_hash(stripped) != packaged_hash:
        raise SystemExit("Packaged native core has no verified JNI/AGP source lineage")
(out / "packaged-native-identity.json").write_text(json.dumps({
    "internalAcceptance": expected, "sourceContentSha256": receipt["sourceContentSha256"],
    "jniInputSha256": source_hash, "packagedSha256": packaged_hash,
    "packagingChangedBytes": packaged_hash != source_hash,
}, sort_keys=True, indent=2) + "\n")
print("Packaged native core matches the requested diagnostic mode and build receipt.")
PY
aapt2=$(ls "$ANDROID_HOME"/build-tools/*/aapt2 | sort -V | tail -n 1)
"$aapt2" dump badging "$apk" > "$out/badging.txt"
grep -E "^package:|^application-label:|^native-code:" "$out/badging.txt"
grep -q "^package: name='com.happylittlellc.cache.test'" "$out/badging.txt" || { echo "ERROR: Not the .test package"; exit 1; }
actual=$(sed -n "s/^package: .*versionCode='\([0-9]*\)'.*/\1/p" "$out/badging.txt")
[[ $actual == "$bn" ]] || { echo "ERROR: APK versionCode $actual does not match test build number $bn"; exit 1; }
grep -q "^application-label:'Cache test'" "$out/badging.txt" || { echo "ERROR: The label is not Cache test"; exit 1; }
grep -q "^native-code: 'arm64-v8a'$" "$out/badging.txt" || { echo "ERROR: native code is not arm64-v8a only"; exit 1; }
"$aapt2" dump xmltree --file AndroidManifest.xml "$apk" > "$out/manifest-tree.txt"
grep -E 'android:authorities' "$out/manifest-tree.txt" || true
awk '/E: /{ind=index($0,"E:"); if (q && ind<=qind) q=0; if ($0 ~ /E: queries/) {q=1; qind=ind}} /android:authorities/ && !q {print}' \
  "$out/manifest-tree.txt" > "$out/own-authorities.txt"
if grep -v 'com.happylittlellc.cache.test' "$out/own-authorities.txt"; then echo "ERROR: A provider authority is not under the .test package"; exit 1; fi
grep -q "CacheCarAppService" "$out/manifest-tree.txt" || { echo "ERROR: Android Auto is not in the test APK"; exit 1; }
for lib in libcache_search.so libvalhalla_shim.so libzim.so libc++_shared.so libcache_icu_data.so libcache_llama.so; do
  unzip -l "$apk" "lib/arm64-v8a/$lib" > /dev/null || { echo "ERROR: $lib is missing from lib/arm64-v8a"; exit 1; }
done
# minSdk 28: APK Signature Scheme v2/v3 only, so apksigner.
apksigner=$(ls "$ANDROID_HOME"/build-tools/*/apksigner | sort -V | tail -n 1)
"$apksigner" verify --verbose --print-certs "$apk" > "$out/apksigner.txt" 2>&1 || { cat "$out/apksigner.txt"; echo "ERROR: apksigner verify failed"; exit 1; }
grep -E "Verified using|SHA-256 digest" "$out/apksigner.txt"
signer=$(sed -n 's/^.*Signer.*certificate SHA-256 digest: *//p' "$out/apksigner.txt" | head -n 1 | tr -d ': ' | tr 'A-F' 'a-f')
[[ $signer == "$UPLOAD_CERT_SHA256" ]] || { echo "ERROR: The APK is not signed with the upload key (signer $signer)"; exit 1; }
echo "signed with the upload key"

printf '%s\n' "$sha" > "$out/source.txt"
(cd "$out" && sha256sum "$(basename "$apk")" > "$(basename "$apk").sha256")
el=$(( $(date +%s) - t0 ))
{
  echo "commit=$sha"; echo "build_number=$bn"; echo "built_on=sherman"
  echo "apk=$(basename "$apk")"; echo "sha256=$(sha256sum "$apk" | cut -d ' ' -f 1)"; echo "size=$(stat -c %s "$apk")"
  sed -n "s/^package: name='\([^']*\)' versionCode='\([^']*\)' versionName='\([^']*\)'.*/package=\1\nversionCode=\2\nversionName=\3/p" "$out/badging.txt"
  echo "signer_sha256=$signer"; echo "signing=upload key"; echo "build_time=$((el / 60))m$((el % 60))s ($el s)"
  if [[ $LITERT == 1 ]]; then echo "litert=on (litertlm $(sed -n "s/^litertlmVersion=//p" "$src/app/android/gradle.properties"))"; else echo "litert=off"; fi
  echo "libs_arm64_v8a:"; unzip -l "$apk" 'lib/arm64-v8a/*' | awk 'NR>3 && $4 ~ /^lib\// {printf "  %s %s\n", $4, $1}'
} > "$out/info.txt"
cat "$out/info.txt"
log "OK"
