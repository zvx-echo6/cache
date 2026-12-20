#!/usr/bin/env bash
# Run inside the booked Sherman unit after the regional extraction checkpoints are complete.
# Source Sherman's toolchain env first and prepare the Cache Voice package offline.
set -euo pipefail

if [[ $# != 7 ]]; then
  echo "usage: $0 <region-list.tsv> <regional-checkpoints-dir> <road-current.json> <feed-dir> <libcache_voice.so> <Kokoro-v1-tokens.txt> <source-commit>" >&2
  exit 2
fi

regions=$(realpath "$1")
extracts=$(realpath "$2")
roads=$(realpath "$3")
feed=$(realpath -m "$4")
library=$(realpath "$5")
kokoro=$(realpath "$6")
source_commit=$7
prep=$(cd "$(dirname "$0")" && pwd)
voice=$(cd "$prep/../../packages/cache_voice" && pwd)
readings="$feed/joe-readings.jsonl"
proof="$feed/joe.json"

python3 -B "$prep/prepare_na.py" draft "$regions" "$extracts" "$roads" "$feed" \
  --source-commit "$source_commit" --kokoro-tokens "$kokoro"
trap 'rm -f "$readings.tmp" "$feed/SHA256SUMS.tmp"' EXIT
(
  cd "$voice"
  export CACHE_VOICE_LIB="$library"
  export VOICE_NAMES_NA_TARGETS="$feed/targets.jsonl"
  export VOICE_NAMES_NA_READINGS="$readings.tmp"
  flutter test --no-pub --reporter expanded test/prepare_na_baseline_test.dart
)
mv -- "$readings.tmp" "$readings"
python3 -B "$prep/prepare_na.py" record-baseline "$feed" "$readings" "$proof" "$voice" "$library"
python3 -B "$prep/prepare_na.py" finalize "$feed" "$readings" "$proof"

(
  cd "$feed"
  sha256sum manifest.json na-feed.json draft.jsonl draft-manifest.json targets.jsonl \
    joe.json joe-readings.jsonl witnesses/*.jsonl.gz > SHA256SUMS.tmp
  sha256sum -c SHA256SUMS.tmp
  mv -- SHA256SUMS.tmp SHA256SUMS
)
