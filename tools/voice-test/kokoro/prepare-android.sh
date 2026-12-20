#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
mkdir -p "${1:?usage: prepare.sh --kokoro work-directory}/downloads"
work=$(cd "$1" && pwd)
source "$here/common.sh"
require_disk_headroom

engine="$work/engine"
if [[ ! -d $engine/.git ]]; then
    git init -q "$engine"
    git -C "$engine" remote add origin "$github.git"
    git -C "$engine" sparse-checkout set android/SherpaOnnxTts sherpa-onnx/kotlin-api
fi
if [[ $(git -C "$engine" rev-parse --verify HEAD 2>/dev/null || true) != "$engine_commit" ]]; then
    git -C "$engine" fetch --depth 1 --filter=blob:none origin "$engine_commit"
    git -C "$engine" -c advice.detachedHead=false checkout --detach "$engine_commit"
fi

app="$work/android"
example="$engine/android/SherpaOnnxTts"
src="$app/app/src/main"
kotlin="$src/java/com/k2fsa/sherpa/onnx"
mkdir -p "$src/jniLibs" "$kotlin"
cp -R "$here/overlay/." "$app/"
cp "$example/gradlew" "$app/gradlew"
cp -R "$example/gradle" "$app/"
sed -i 's/gradle-8\.2-bin.zip/gradle-9.1.0-all.zip/' "$app/gradle/wrapper/gradle-wrapper.properties"
grep -q 'gradle-9\.1\.0-all.zip' "$app/gradle/wrapper/gradle-wrapper.properties"
cp "$engine/sherpa-onnx/kotlin-api/Tts.kt" "$kotlin/Tts.kt"
archive="$work/downloads/$runtime_archive"
fetch_pinned "$github/releases/download/v2.0.4/$runtime_archive" "$archive" "$runtime_sha"
tar -xjf "$archive" -C "$src" \
    ./jniLibs/arm64-v8a/libsherpa-onnx-jni.so ./jniLibs/arm64-v8a/libonnxruntime.so
{
    git -C "$engine" rev-parse HEAD
    sha256sum "$archive" "$kotlin/Tts.kt" "$src"/jniLibs/arm64-v8a/*.so
} > "$work/android-runtime.txt"
