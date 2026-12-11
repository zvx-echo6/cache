#!/bin/sh
# Builds espeak-ng and the Cache voice bridge as ONE static library for iPhone (arm64, device only):
# ios/native/libcache_voice_all.a, which cache_voice.podspec links into the app.
# Needs Xcode and CMake on a Mac. Usage: build-native.sh [build-dir]   (default: ios/native/build)
set -eu
here=$(cd "$(dirname "$0")" && pwd)
build=${1:-$here/native/build}
out=$here/native
if [ ! -f "$here/../third_party/espeak-ng/CMakeLists.txt" ]; then
  echo "espeak-ng submodule is not checked out (git submodule update --init packages/cache_voice/third_party/espeak-ng)" >&2
  exit 1
fi
mkdir -p "$build" "$out"
cmake -S "$here/../src" -B "$build" \
  -DCMAKE_SYSTEM_NAME=iOS \
  -DCMAKE_OSX_SYSROOT=iphoneos \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=16.3 \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_XCODE_ATTRIBUTE_ONLY_ACTIVE_ARCH=NO
cmake --build "$build" --config Release --target cache_voice -j "$(sysctl -n hw.ncpu)"
# cache_voice is a static library that does not carry its dependency (ucd): merge them all into one archive.
libs=$(find "$build" -name '*.a' ! -name 'libcache_voice_all.a')
echo "$libs"
# shellcheck disable=SC2086
libtool -static -o "$out/libcache_voice_all.a" $libs
ls -l "$out/libcache_voice_all.a"
