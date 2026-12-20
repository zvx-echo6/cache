# Pixel voice timing harness

The package is `com.k2fsa.sherpa.onnx.voicetiming` and the APK contains only the
arm64 Sherpa 2.0.4 runtime and the timing activity. Models and results live in
`getExternalFilesDir(null)` for Android user 10. Playback is disabled.

## Build on Sherman

Use the assigned job directory and launch each command inside the booked
`systemd-run --user --wait --collect` unit over SSH. Source
`/srv/build/tools/env.sh` before staging models. The APK build uses the installed
SDK 36 and JDK 21, Gradle 9.1.0, AGP 9.0.1, and Kotlin 2.3.20 from Sherman's
existing Gradle cache.

1. Copy `tools/voice-test/` into the job as `voice-test/`. Export the Cache
   source needed to prepare Joe from a checkout as follows, then transfer
   the archive to Sherman and extract it into the job's `cache-source/`.

   ```bash
   git archive 71364eaa20aed19f025c0684244178cbef84a077 \
     packages/cache_voice/lib/src/{espeak_clauses,piper_phonemizer,piper_voice_config,sherpa_model}.dart
   ```

2. In the job, run `bash voice-test/kokoro/stage-models.sh . cache-source`.
   The script checks publisher archives and Joe's exact source pin
   `3aa81dc90fa03bbac332095ba85e1f705d495d13`, then writes `models/model-manifest.tsv`.
   Joe uses the same FP32 weights with Cache's model metadata and token table.
   Its pace is set by Cache's 1.15 length scale and upstream noise defaults.
3. Run `bash voice-test/kokoro/build-apk.sh .`. This calls
   `prepare.sh --kokoro`, builds offline, runs the callback tests and writes
   `output/VoiceTiming-arm64.apk`, its checksum and the package checks.
   The Sherpa release checkout is `4d40f91e0ddedf4bc7937aee5a2ca5862785a745`.

## Run in the booked Pixel slot

Stage the APK, sidecar and Sherman `models/` directory on the host handling the
booked Pixel. Unlock the Pixel with user 10 in the foreground. Pass its explicit
adb serial and a fresh output directory.

```bash
bash tools/voice-test/run-pixel.sh /path/VoiceTiming-arm64.apk /path/models /path/new-run PIXEL_SERIAL
```

The script verifies host hashes, installs the harness for user 10, streams the
eight payload files into its external directory, verifies the phone copies,
then records results. For secondary users, Android's adb file transfer uses
`content write` and `content read`. The provider checks the shell UID and
serves the harness's known model paths and CSV/log files. The script pulls each
completed session and uninstalls the harness for user 10 at the end. On failure
it tries to retrieve the interrupted session before uninstalling. If evidence
cannot be retrieved, it leaves the harness installed for recovery.
[Android multi-user adb reference](https://source.android.com/docs/devices/admin/multi-user-testing)

The intent extras are `session`, `arm`, `phrase`, `threads`, `runs`,
`cold_index`, `play=false` and `release_samples`. Matching fixture `text`
can be supplied in place of `phrase`. The plans are five fresh processes per
arm, thread count and fixture, with 20 warm repeats in the first process.
The passage is a 90-word replacement assembled from the eight audited
sentences. It runs last and exercises multiple callbacks. A cold run starts
with a fresh process under the normal OS file cache.

On Sherman, summarise the pulled CSVs with:

```bash
python3 -B tools/voice-test/summarise.py /path/new-run > /path/new-run/summary.tsv
```

The script exits nonzero for an incomplete matrix and prints the missing or
duplicate rows. Cold, first warm and all warm samples have separate medians and
nearest-rank p95. First PCM uses the first nonempty callback or return as
recorded by `first_pcm_source`. The RTF uses complete generation time divided
by the returned PCM duration. Gap timing simulates starting playback at the
first PCM and reports when the cumulative buffered audio runs out. VmHWM is
process lifetime high-water memory. The CSV also carries baseline and sampled
RSS, plus each utterance's checksum after conversion to WAV.

## Model identities

Both Kokoro arms use official English-only 82M v0.19 exports, speaker ID 0
(`af`, Bella/Sarah blend). They share identical tokens and voice data.
The carrier uses the official English lexicon and stock frontend. The
December 19 gate's name-only substitution, stress and US IPA conversion run
during staging. Each session logs its original text, replacement text, IPA,
UTF-16 spans and override IDs. The recorded listening gate used the v1.0
82M `af_heart` speaker. This APK benchmarks the English-only export with
the same method and a v0.19 speaker.
[Official Sherpa voice list](https://k2-fsa.github.io/sherpa/onnx/tts/all/English/kokoro-en-v0_19.html) ·
[Kokoro v0.19 weights and lineage](https://huggingface.co/hexgrad/kLegacy/blob/main/v0.19/README.md)

Kokoro v0.19 weights are Apache-2.0. Hexgrad describes less than 100 hours of
public-domain, permissively licensed and closed-provider synthetic recordings
with IPA labels. The legacy card does not enumerate all the individual source
recordings or synthetic providers. The bundled runtime is Sherpa
(Apache-2.0) and ONNX Runtime (MIT). Joe's upstream collection is MIT and
its model card identifies the CC0 Joe dataset and CC0 Flemish rdh base.
[Joe model card](https://huggingface.co/rhasspy/piper-voices/blob/3aa81dc90fa03bbac332095ba85e1f705d495d13/en/en_US/joe/medium/MODEL_CARD)
