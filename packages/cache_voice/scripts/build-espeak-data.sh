#!/usr/bin/env bash
# Regenerates assets/espeak-ng-data/ (the compiled espeak-ng data English needs) from the pinned espeak-ng submodule.
#
# It makes a HOST build of the same espeak-ng commit with the options libpiper (piper1-gpl v1.9.0, libpiper/CMakeLists.txt)
# uses, applying the one libpiper patch that changes the data (espeak-ng/espeak-ng#2727, Kyrgyz phoneme table; it goes into
# phontab) to a COPY of the source, so the submodule stays clean. libpiper's other patch (a __has_include_next guard for
# MSVC headers) changes nothing on Linux or Android and is not applied. The files English needs are then copied out.
#
# Usage: build-espeak-data.sh [work-dir]    (default: a temporary directory, removed afterwards; needs cmake, make, a C compiler, tar, sha256sum)
# Environment: JOBS (default 4)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
pkg=$(cd "$here/.." && pwd)
src_sub="$pkg/third_party/espeak-ng"
out="$pkg/assets/espeak-ng-data"
jobs=${JOBS:-4}
[ -f "$src_sub/CMakeLists.txt" ] || { echo "espeak-ng submodule is not checked out (git submodule update --init packages/cache_voice/third_party/espeak-ng)" >&2; exit 1; }
want=212928b394a96e8fd2096616bfd54e17845c48f6
have=$(git -C "$src_sub" rev-parse HEAD)
[ "$have" = "$want" ] || { echo "espeak-ng is at $have, expected $want" >&2; exit 1; }

if [ $# -ge 1 ]; then work=$1; mkdir -p "$work"; keep=1; else work=$(mktemp -d); keep=0; fi
cleanup() { if [ "$keep" = 0 ]; then rm -rf "$work"; fi; }
trap cleanup EXIT
src="$work/src"; build="$work/build"
rm -rf "$src" "$build"; mkdir -p "$src"
(cd "$src_sub" && tar --exclude=.git -cf - .) | (cd "$src" && tar -xf -)

# libpiper's espeak_ng_patch.cmake, the Kyrgyz part (same logic).
cat > "$work/kyrgyz.cmake" <<'CMK'
set(path "${ESPEAKNG_SOURCE_DIR}/phsource/ph_kyrgyz")
file(READ "${path}" content)
foreach(mnemonic tS dZ S N X)
    string(REPLACE "\n  ipa ${mnemonic}\n" "\n" content "${content}")
endforeach()
file(WRITE "${path}" "${content}")
CMK
cmake -DESPEAKNG_SOURCE_DIR="$src" -P "$work/kyrgyz.cmake"

# The options of libpiper's espeak_ng_external (ENABLE_TESTS=OFF only skips espeak-ng's own test programs).
ucdinc="$src/src/ucd-tools/src/include"
cmake -S "$src" -B "$build" -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_SHARED_LIBS:BOOL=OFF -DCMAKE_POSITION_INDEPENDENT_CODE:BOOL=ON \
  -DUSE_ASYNC:BOOL=OFF -DUSE_MBROLA:BOOL=OFF -DUSE_LIBSONIC:BOOL=OFF -DUSE_LIBPCAUDIO:BOOL=OFF \
  -DUSE_KLATT:BOOL=OFF -DUSE_SPEECHPLAYER:BOOL=OFF -DEXTRA_cmn:BOOL=ON -DEXTRA_ru:BOOL=ON \
  -DENABLE_TESTS:BOOL=OFF \
  "-DCMAKE_C_FLAGS=-D_FILE_OFFSET_BITS=64 -DN_PATH_HOME=4096 -I$ucdinc" \
  "-DCMAKE_CXX_FLAGS=-D_FILE_OFFSET_BITS=64 -DN_PATH_HOME=4096 -I$ucdinc" > "$work/cmake.log"
cmake --build "$build" -j "$jobs" > "$work/make.log"

data="$build/espeak-ng-data"
# What English (voice en-us, the espeak voice of the Piper en_US voices) needs.
files="en_dict phontab phonindex phondata intonations lang/gmw/en-US"
rm -rf "$out"; mkdir -p "$out"
for f in $files; do
  [ -f "$data/$f" ] || { echo "missing $data/$f" >&2; exit 1; }
  mkdir -p "$out/$(dirname "$f")"; cp "$data/$f" "$out/$f"
done

# manifest.json: the file list the Dart copy helper reads, and a version that changes whenever any byte does.
list=$(cd "$out" && for f in $(printf '%s\n' $files | LC_ALL=C sort); do printf '%s %s %s\n' "$f" "$(wc -c < "$f" | tr -d ' ')" "$(sha256sum "$f" | cut -d' ' -f1)"; done)
version=$(printf '%s\n' "$list" | sha256sum | cut -c1-16)
{
  printf '{\n  "espeakNgCommit": "%s",\n  "version": "%s",\n  "files": [\n' "$want" "$version"
  printf '%s\n' "$list" | awk 'NF { printf "%s    {\"path\": \"%s\", \"size\": %s, \"sha256\": \"%s\"}", (n++ ? ",\n" : ""), $1, $2, $3 } END { print "" }'
  printf '  ]\n}\n'
} > "$out/manifest.json"
echo "espeak-ng-data version $version"
du -sb "$out" | cut -f1 | xargs echo "bytes:"
