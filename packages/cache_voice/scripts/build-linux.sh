#!/usr/bin/env bash
# Builds libcache_voice.so (espeak-ng at the pinned submodule commit plus the C bridge) for Linux on the machine it runs on
# (no cross-compiling). Used by the tests: CACHE_VOICE_LIB=<build-dir>/libcache_voice.so flutter test
#
# Usage: build-linux.sh <build-dir>
# Result: <build-dir>/libcache_voice.so, stripped, needing nothing but libc and libm.
# The script fails if an exported cv_* symbol is missing.
set -euo pipefail
[ $# -eq 1 ] || { echo "usage: $0 <build-dir>" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
src="$here/../src"
build="$1"
[ -f "$here/../third_party/espeak-ng/CMakeLists.txt" ] || { echo "espeak-ng submodule is not checked out (git submodule update --init packages/cache_voice/third_party/espeak-ng)" >&2; exit 1; }

cmake -S "$src" -B "$build" -DCMAKE_BUILD_TYPE=Release > /dev/null
cmake --build "$build" --target cache_voice -j "${JOBS:-4}"
strip --strip-unneeded "$build/libcache_voice.so"

ls -l "$build/libcache_voice.so"
ldd "$build/libcache_voice.so" || true
symbols=$(nm -D --defined-only "$build/libcache_voice.so")
for s in cv_init cv_phonemize cv_clauses_count cv_clauses_phonemes cv_clauses_terminator cv_clauses_end_of_sentence cv_clauses_free cv_release_memory cv_heap_allocated; do
  grep -q " T $s\$" <<< "$symbols" || { echo "libcache_voice.so has no $s" >&2; exit 1; }
done
echo "ok"
