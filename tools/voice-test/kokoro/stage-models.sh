#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$(cd "${1:?usage: stage-models.sh work-directory cache-source-directory}" && pwd)
cache_source=$(cd "${2:?Cache 71364eaa source archive required}" && pwd)
source "$here/common.sh"
require_disk_headroom

downloads="$work/downloads"
models="$work/models"
inputs="$work/extract"
mkdir -p "$downloads" "$models"/{kokoro,kokoro-v1,joe} "$inputs"
base="$github/releases/download/tts-models"
fp32=kokoro-en-v0_19
int8=kokoro-int8-en-v0_19
v1_fp32=kokoro-multi-lang-v1_0
v1_int8=kokoro-int8-multi-lang-v1_0
joe=https://huggingface.co/rhasspy/piper-voices/resolve/3aa81dc90fa03bbac332095ba85e1f705d495d13/en/en_US/joe/medium

fetch_pinned "$base/$v1_fp32.tar.bz2" "$downloads/$v1_fp32.tar.bz2" \
    60703707bc05ccd48d60e1eb723f38b07d6e474795a0b6a588d7220400e0f7a4
fetch_pinned "$base/$v1_int8.tar.bz2" "$downloads/$v1_int8.tar.bz2" \
    72c347230107ef8a31098ec4d468a605244beef5f1ed00db97efa13518800653
fetch_pinned "$base/$fp32.tar.bz2" "$downloads/$fp32.tar.bz2" \
    912804855a04745fa77a30be545b3f9a5d15c4d66db00b88cbcd4921df605ac7
fetch_pinned "$base/$int8.tar.bz2" "$downloads/$int8.tar.bz2" \
    c9f0dd393615805b0bab050c340834d5e684e732aec91c0e860cd30e982c08bd
fetch_pinned "$base/lexicon-en-us.txt" "$downloads/lexicon-en-us.txt" \
    8b67ae549a465eee78f92ecb74644ad90c3c58ce65f19c68baf85878a10ef73a
fetch_pinned "$joe/en_US-joe-medium.onnx" "$downloads/en_US-joe-medium.onnx" \
    abf4b998e34045cbd00eaf050de2de620f81ded6eb8b85a24b022a1c2b3f08d2
fetch_pinned "$joe/en_US-joe-medium.onnx.json" "$downloads/en_US-joe-medium.onnx.json" \
    9b91a652090ffa8a49e36569afa9acc8ead2b3a22a950e8e6ca11914f3e85d56
fetch_pinned "$joe/MODEL_CARD" "$downloads/joe-MODEL_CARD" \
    4b319248135916e8f5433ce7a9fe5271026b05cb598bab05807b22cb17fd129b

tar -xjf "$downloads/$v1_fp32.tar.bz2" -C "$inputs" \
    "$v1_fp32"/{model.onnx,tokens.txt,voices.bin,lexicon-us-en.txt,LICENSE}
tar -xjf "$downloads/$v1_int8.tar.bz2" -C "$inputs" \
    "$v1_int8"/{model.int8.onnx,tokens.txt,voices.bin,lexicon-us-en.txt,LICENSE}
(
    cd "$inputs/$v1_int8"
    sha256sum -c <<'SUMS'
75635ea3b85a32d00094dcdd61a258aba87c160f7c264c304a7b3ae9d734195e  model.int8.onnx
1c5a5b983d3d50d8586d437a51f3faa2da7919ce76a013c081e65671a3447c29  voices.bin
6ebb6bb288f20f3ae8d004d3c2ca27697da27c037d75e81a60e2a6a663f95425  tokens.txt
7daaab53a181be9885b853a8582bf1838186317e5dadacbcef9c426d6fa0da14  lexicon-us-en.txt
SUMS
)
for shared in tokens.txt voices.bin lexicon-us-en.txt LICENSE; do
    cmp "$inputs/$v1_int8/$shared" "$inputs/$v1_fp32/$shared"
done
cp "$inputs/$v1_int8"/{tokens.txt,voices.bin,LICENSE} "$models/kokoro-v1/"
mv "$inputs/$v1_int8/model.int8.onnx" "$inputs/$v1_fp32/model.onnx" "$models/kokoro-v1/"

tar -xjf "$downloads/$fp32.tar.bz2" -C "$inputs" \
    "$fp32"/{model.onnx,tokens.txt,voices.bin,LICENSE,README.md}
tar -xjf "$downloads/$int8.tar.bz2" -C "$inputs" \
    "$int8"/{model.int8.onnx,tokens.txt,voices.bin,LICENSE,README.md}
for common in tokens.txt voices.bin LICENSE; do
    cmp "$inputs/$fp32/$common" "$inputs/$int8/$common"
    cp "$inputs/$fp32/$common" "$models/kokoro/"
done
mv "$inputs/$fp32/model.onnx" "$models/kokoro/model.onnx"
mv "$inputs/$int8/model.int8.onnx" "$models/kokoro/model.int8.onnx"
cp "$downloads/joe-MODEL_CARD" "$models/joe/MODEL_CARD"

# Use Cache's own v2.0.4 model preparation and token map, with existing cached
# dependencies only. Add Sherpa metadata to the pinned graph without conversion.
python3 -B - "$cache_source" "$work" <<'PY'
import json
from pathlib import Path
import sys

source, work = map(Path, sys.argv[1:])
cache = Path("/srv/build/cache/pub/hosted/pub.dev")
paths = {"cache_voice": source / "packages/cache_voice"}
for name, version in {"crypto": "3.0.7", "typed_data": "1.4.0"}.items():
    paths[name] = cache / f"{name}-{version}"
packages = []
for name, path in paths.items():
    assert (path / "lib").is_dir(), path
    packages.append({"name": name, "rootUri": path.as_uri(),
                     "packageUri": "lib/", "languageVersion": "3.2"})
(work / "joe-packages.json").write_text(json.dumps({"configVersion": 2, "packages": packages}))
PY
dart --packages="$work/joe-packages.json" "$here/prepare-joe.dart" "$downloads"
mv "$downloads"/{model.onnx,tokens.txt} "$models/joe/"
python3 -B "$here/make-inputs.py" "$models" \
    "$inputs/$v1_int8/lexicon-us-en.txt" "$downloads/lexicon-en-us.txt"

manifest="$models/model-manifest.tsv.part"
printf 'file\tbytes\tsha256\trole\tsource\n' > "$manifest"
record() {
    local path=$1 role=$2 source=$3 location="$models/$1"
    if [[ $role == upstream ]]; then location="$downloads/$path"; fi
    if [[ $role == reference ]]; then location="$inputs/$v1_int8/$path"; fi
    read -r digest _ < <(sha256sum "$location")
    printf '%s\t%s\t%s\t%s\t%s\n' "$path" "$(stat -c %s "$location")" "$digest" "$role" "$source" >> "$manifest"
}
record "$v1_fp32.tar.bz2" upstream "$base/$v1_fp32.tar.bz2"
record "$v1_int8.tar.bz2" upstream "$base/$v1_int8.tar.bz2"
record lexicon-us-en.txt reference "$base/$v1_int8.tar.bz2 (same bytes as gated 57adb37)"
record "$fp32.tar.bz2" upstream "$base/$fp32.tar.bz2"
record "$int8.tar.bz2" upstream "$base/$int8.tar.bz2"
record lexicon-en-us.txt upstream "$base/lexicon-en-us.txt"
record en_US-joe-medium.onnx upstream "$joe/en_US-joe-medium.onnx"
record en_US-joe-medium.onnx.json upstream "$joe/en_US-joe-medium.onnx.json"
record joe-MODEL_CARD upstream "$joe/MODEL_CARD"
record kokoro-v1/model.onnx push "$base/$v1_fp32.tar.bz2"
record kokoro-v1/model.int8.onnx push "$base/$v1_int8.tar.bz2 (same bytes as gated 57adb37)"
record kokoro-v1/voices.bin push "$base/$v1_int8.tar.bz2 (same bytes as gated 57adb37)"
record kokoro-v1/tokens.txt push "$base/$v1_int8.tar.bz2 (same bytes as gated 57adb37)"
record kokoro-v1/lexicon.txt push "$base/$v1_int8.tar.bz2 English lexicon + gated make-inputs.py overlay"
record kokoro-v1/LICENSE notice "$base/$v1_int8.tar.bz2"
record kokoro/model.onnx legacy "$base/$fp32.tar.bz2"
record kokoro/model.int8.onnx legacy "$base/$int8.tar.bz2"
for common in voices.bin tokens.txt; do
    record "kokoro/$common" legacy "$base/$fp32.tar.bz2 (same bytes in $int8)"
done
record kokoro/lexicon.txt legacy "$base/lexicon-en-us.txt + gated make-inputs.py overlay"
record joe/model.onnx push "$joe/en_US-joe-medium.onnx + Cache 71364eaa metadata"
record joe/tokens.txt push "$joe/en_US-joe-medium.onnx.json via Cache 71364eaa"
record fixtures.json push "December 19 gate fixture subset, English digits and 90-word replacement"
record kokoro/LICENSE notice "$base/$fp32.tar.bz2"
record joe/MODEL_CARD notice "$joe/MODEL_CARD"
awk -F '\t' '$4=="push"{total+=$2} $4=="legacy"{legacy+=$2}
    END{printf "Default Pixel payload: %.0f bytes (%.2f MiB)\nExtra legacy payload: %.0f bytes (%.2f MiB)\n",
        total, total/1048576, legacy, legacy/1048576}' "$manifest"
mv "$manifest" "$models/model-manifest.tsv"
df -B1 /srv/build
