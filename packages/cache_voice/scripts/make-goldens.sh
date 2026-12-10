#!/usr/bin/env bash
# Regenerates test/fixtures/piper-joe-goldens.json: the phoneme ids official libpiper (piper1-gpl v1.9.0) produces for the
# navigation sentences below, with the retrained en_US-joe-medium voice. The Dart test requires our phonemizer to match them exactly.
#
# libpiper is built OUTSIDE this repository (it needs onnxruntime and a download of espeak-ng; see libpiper/README.md in
# piper1-gpl) and installed to a directory with include/piper.h and lib/libpiper.so (+ libonnxruntime).
# The voice model is NOT in the repository either: pass its .onnx, its .onnx.json and an espeak-ng-data directory.
# The script compiles a tiny driver against libpiper, so it needs a C compiler. It runs the voice (the ids come out of the
# synthesis call), which takes a few seconds.
#
# Usage: make-goldens.sh <libpiper-install-dir> <voice.onnx> <voice.onnx.json> <espeak-ng-data-dir> [out.json]
#   e.g. make-goldens.sh ~/libpiper-install en_US-joe-medium.onnx en_US-joe-medium.onnx.json ~/libpiper-install/share/espeak-ng-data
set -euo pipefail
[ $# -ge 4 ] || { sed -n '2,/^set /p' "$0" | sed '$d' >&2; exit 2; }
lp=$(cd "$1" && pwd); model=$2; json=$3; data=$4
here=$(cd "$(dirname "$0")" && pwd)
out=${5:-$here/../test/fixtures/piper-joe-goldens.json}
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT

cat > "$work/sentences.txt" <<'TXT'
In 300 feet, turn left onto West Main Street.
Continue on Interstate 84 for 12 miles, then take exit 50B toward Boise.
In a quarter mile, turn right onto N. 5th St.
At the roundabout, take the 3rd exit onto Dr. Martin Luther King Jr. Blvd.
You have arrived at your destination, on the left.
Make a U-turn when possible.
Keep left to stay on I-84 E toward Mountain Home / Twin Falls.
Your arrival time is 4:35 PM.
In 1.5 miles, take the ramp onto US-20/US-26 W.
Rerouting.
Turn left onto Coeur d'Alene Ave, then turn right onto Eagle Rd.
Head north on Broadway Ave for 0.3 miles.
Slight right onto ID-55 N (Eagle Road).
Destination will be on the right, 200 ft ahead.
Speed camera ahead.
TXT

cat > "$work/goldens.c" <<'C'
// goldens <model> <json> <espeak-data> <sentences.txt>: prints the golden JSON (one entry per line of the file).
#include <stdio.h>
#include <string.h>
#include <piper.h>
static void jstr(const char *s) {
  putchar('"');
  for (; *s; s++) { if (*s == '"' || *s == '\\') putchar('\\'); putchar(*s); }
  putchar('"');
}
int main(int argc, char **argv) {
  if (argc != 5) return 2;
  piper_synthesizer *s = piper_create(argv[1], argv[2], argv[3]);
  if (!s) { fprintf(stderr, "piper_create failed\n"); return 1; }
  FILE *f = fopen(argv[4], "r");
  if (!f) return 1;
  char line[1024];
  int first = 1;
  printf("{\n  \"source\": \"libpiper from piper1-gpl v1.9.0: the phoneme ids of every chunk (sentence) piper_synthesize_next returns\",\n");
  printf("  \"voice\": \"en_US-joe-medium (retrained, rhasspy/piper-voices 3aa81dc90fa03bbac332095ba85e1f705d495d13)\",\n  \"cases\": [\n");
  while (fgets(line, sizeof line, f)) {
    line[strcspn(line, "\r\n")] = 0;
    if (!line[0]) continue;
    piper_synthesize_options o = piper_default_synthesize_options(s);
    if (piper_synthesize_start(s, line, &o) != PIPER_OK) { fprintf(stderr, "start failed: %s\n", line); return 3; }
    printf("%s    {\"text\": ", first ? "" : ",\n");
    jstr(line);
    printf(", \"sentences\": [");
    first = 0;
    piper_audio_chunk ch; int k = 0;
    do {
      if (piper_synthesize_next(s, &ch) < 0) { fprintf(stderr, "next failed: %s\n", line); return 4; }
      printf("%s[", k++ ? ", " : "");
      for (size_t i = 0; i < ch.num_phoneme_ids; i++) printf("%s%d", i ? "," : "", (int)ch.phoneme_ids[i]);
      printf("]");
    } while (!ch.is_last);
    printf("]}");
  }
  printf("\n  ]\n}\n");
  piper_free(s);
  return 0;
}
C
cc -O1 -I"$lp/include" "$work/goldens.c" -L"$lp/lib" -lpiper -Wl,--disable-new-dtags,-rpath,"$lp/lib" -o "$work/goldens"
mkdir -p "$(dirname "$out")"
"$work/goldens" "$model" "$json" "$data" "$work/sentences.txt" > "$out.tmp"
mv "$out.tmp" "$out"
echo "wrote $out"
