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
eight default payload files into its external directory, verifies the phone copies,
then records results. For secondary users, Android's adb file transfer uses
`content write` and `content read`. The provider checks the shell UID and
serves the harness's known model paths and CSV/log files. The script pulls each
completed session and uninstalls the harness for user 10 at the end. On failure
it tries to retrieve the interrupted session before uninstalling. If evidence
cannot be retrieved, it leaves the harness installed for recovery.
[Android multi-user adb reference](https://source.android.com/docs/devices/admin/multi-user-testing)

The default quick run uses v1.0 `af_heart` int8, v1.0 `af_heart` FP32 and Joe
FP32 at 2 and 4 threads. The five task sentences and the digits prompt each
get three fresh processes and eight consecutive warm repeats in the first
process. The timed block has a 40-minute limit after upload and readback.
The quick run records the 15- and 60-second post-unload samples for each arm
on Kuna at two threads. Every synthesis collects its usual memory and gap data.

`--full` expands the run to 1, 2 and 4 threads, five fresh processes and
20 warm repeats per arm, thread count and fixture. It adds the original
three hard Idaho rows and the 90-word replacement. Use `--full --legacy` to
add both optional v0.19 arms and their payload. `--plan` prints the selected
matrix without touching the device.

The intent extras are `session`, `arm`, `phrase`, `threads`, `runs`,
`cold_index`, `play=false` and `release_samples`. A matching fixture `text`
can be supplied in place of `phrase`. A cold run starts with a fresh process
under the normal OS file cache.

On Sherman, summarise the pulled CSVs with the plan bundled in the run
directory.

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

The default Kokoro arms use official Kokoro 82M v1.0, speaker ID 3
(`af_heart`). All four files used by the December 19 int8 research match
the official archive byte for byte. The FP32 archive shares the identical
voices, vocabulary and US English lexicon. The harness supplies only that
lexicon and no Chinese text rules. The digits fixture expands its carrier
quantity to `three hundred` before stock English lexicon lookup. The street
name uses the gated name-only IPA for `East 1100 South`. Each session logs
its original text, submitted text, English digit expansion, IPA, UTF-16
name spans and override IDs.
[Official v1.0 release and speaker list](https://k2-fsa.github.io/sherpa/onnx/tts/all/Chinese-English/kokoro-multi-lang-v1_0.html)

Kokoro weights are Apache-2.0. Hexgrad describes public-domain, permissively
licensed and closed-provider synthetic recordings with IPA labels. The v1.0
card credits Koniwa `tnc` (CC BY 3.0) and SIWIS (CC BY 4.0).
The optional v0.19 arms use speaker ID 0 (`af`, Bella/Sarah blend).
The bundled runtime is Sherpa
(Apache-2.0) and ONNX Runtime (MIT). Joe's upstream collection is MIT and
its model card identifies the CC0 Joe dataset and CC0 Flemish rdh base.
[Kokoro v1.0 weights and lineage](https://huggingface.co/hexgrad/Kokoro-82M) ·
[Joe model card](https://huggingface.co/rhasspy/piper-voices/blob/3aa81dc90fa03bbac332095ba85e1f705d495d13/en/en_US/joe/medium/MODEL_CARD)
