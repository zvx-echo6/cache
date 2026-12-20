#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$(cd "${1:?usage: build-apk.sh work-directory}" && pwd)
source /srv/build/tools/env.sh
export ANDROID_USER_HOME="$work/android-user"

bash "$here/../prepare.sh" --kokoro "$work"
cd "$work/android"
./gradlew --offline --no-daemon --console=plain --max-workers=4 testDebugUnitTest assembleDebug

mkdir -p "$work/output"
cp app/build/outputs/apk/debug/app-debug.apk "$work/output/VoiceTiming-arm64.apk"
cd "$work/output"
apk=VoiceTiming-arm64.apk
tools="$ANDROID_HOME/build-tools/36.0.0"
"$tools/aapt2" dump badging "$apk" > badging.txt
"$tools/aapt2" dump xmltree --file AndroidManifest.xml "$apk" > manifest-tree.txt
"$tools/apksigner" verify --verbose --print-certs "$apk" > signature.txt
unzip -Z1 "$apk" > apk-members.txt
grep -q "^package: name='com.k2fsa.sherpa.onnx.voicetiming' " badging.txt
grep -qE "^native-code: 'arm64-v8a' *$" badging.txt
grep -Fxq 'lib/arm64-v8a/libsherpa-onnx-jni.so' apk-members.txt
grep -Fxq 'lib/arm64-v8a/libonnxruntime.so' apk-members.txt
if grep -Eq '^uses(-implied)?-permission' badging.txt || grep -Eq '^assets/.*\.(onnx|bin|wav|txt|json)$' apk-members.txt; then
    echo 'Unexpected model assets or permissions in APK' >&2
    exit 1
fi
sha256sum "$apk" | tee "$apk.sha256"
stat -c '%s bytes %n' "$apk"
df -B1 /srv/build
