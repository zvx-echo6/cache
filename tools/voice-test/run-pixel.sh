#!/usr/bin/env bash
# For the approved Pixel slot only. Requires the booked device to be unlocked in user 10.
set -euo pipefail
export LC_ALL=C

apk=${1:?usage: run-pixel.sh APK SHERMAN_MODELS_DIR NEW_OUTPUT_DIR PIXEL_SERIAL}
models=${2:?model directory with model-manifest.tsv required}
out=${3:?fresh output directory required}
serial=${4:?explicit Pixel serial required}
[[ $# == 4 ]]

user=10
package=com.k2fsa.sherpa.onnx.voicetiming
component="$package/com.k2fsa.sherpa.onnx.MainActivity"
uri="content://$package.files"
adb_cmd=(adb -s "$serial")
phrases=(kuna overland emerald-meridian eagle idaho-city east-1100-south oneida pocatello passage-90)
arms=(kokoro-int8 kokoro-fp32 joe-fp32)
thread_counts=(1 2 4)
model_paths=(kokoro/model.onnx kokoro/model.int8.onnx kokoro/voices.bin kokoro/tokens.txt
             kokoro/lexicon.txt joe/model.onnx joe/tokens.txt fixtures.json)
run_token=$(date -u +%Y%m%dt%H%M%S)-$$

# Verify the exact APK and phone-bound payload before changing the phone.
[[ -s $apk && -s "$apk.sha256" && -s "$models/model-manifest.tsv" ]]
(
    cd "$(dirname "$apk")"
    sha256sum -c "$(basename "$apk").sha256"
)
for file in "${model_paths[@]}"; do
    expected=$(awk -F '\t' -v file="$file" '$1==file && $4=="push"{print $3}' "$models/model-manifest.tsv")
    [[ $expected =~ ^[a-f0-9]{64}$ && -s "$models/$file" ]]
    printf '%s  %s\n' "$expected" "$models/$file" | sha256sum -c -
done

mkdir "$out"
mkdir "$out/sessions"
cp "$models/model-manifest.tsv" "$models/fixtures.json" "$apk.sha256" "$out/"

[[ $("${adb_cmd[@]}" get-state) == device ]]
if [[ $("${adb_cmd[@]}" shell -T am get-current-user | tr -d '\r') != "$user" ]]; then
    echo "Unlock the booked Pixel with user $user in the foreground." >&2
    exit 1
fi
packages=$("${adb_cmd[@]}" shell -T pm list packages -u --user "$user" "$package" | tr -d '\r')
if grep -Fxq "package:$package" <<< "$packages"; then
    echo "The timing package is already registered. Preserve the earlier session before rerunning." >&2
    exit 1
fi

snapshot() {
    "${adb_cmd[@]}" shell -T getprop ro.build.fingerprint
    "${adb_cmd[@]}" shell -T getprop ro.build.version.sdk
    "${adb_cmd[@]}" shell -T dumpsys battery
    "${adb_cmd[@]}" shell -T dumpsys thermalservice
    "${adb_cmd[@]}" shell -T cat /proc/meminfo
}

installed=false
keep_for_recovery=false
log_pid=
active_session=
pull_file() {
    local id=$1 suffix=$2
    local destination="$out/sessions/$id.$suffix"
    "${adb_cmd[@]}" shell -T content read --user "$user" --uri "$uri/results/$id.$suffix" > "$destination.part" ||
        return 1
    [[ -s "$destination.part" ]] || return 1
    case "$suffix" in
        csv) grep -qm1 '^session,arm,threads,phrase,' "$destination.part" || return 1 ;;
        log) grep -qm1 '^wall_ms=' "$destination.part" || return 1 ;;
    esac
    mv "$destination.part" "$destination"
}

cleanup() {
    local code=$?
    trap - EXIT
    if [[ -n $log_pid ]]; then
        kill "$log_pid" 2>/dev/null || true
        wait "$log_pid" 2>/dev/null || true
    fi
    if $installed; then
        if [[ -n $active_session ]]; then
            "${adb_cmd[@]}" shell -T am force-stop --user "$user" "$package" || true
            if ! pull_file "$active_session" csv || ! pull_file "$active_session" log; then
                keep_for_recovery=true
            fi
        fi
        if $keep_for_recovery; then
            echo "Kept $package in user $user because some evidence could not be pulled." >&2
        elif ! "${adb_cmd[@]}" uninstall --user "$user" "$package"; then
            echo "The harness uninstall failed in user $user." >&2
            code=1
        fi
    fi
    exit "$code"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

snapshot > "$out/device-before.txt"
"${adb_cmd[@]}" install --user "$user" "$apk"
installed=true
for file in "${model_paths[@]}"; do
    # Android blocks adbd's direct /storage/emulated/10 access. The shell-only
    # provider opens the destination in user 10's own getExternalFilesDir().
    "${adb_cmd[@]}" shell -T content write --user "$user" --uri "$uri/models/$file" < "$models/$file"
    expected=$(awk -F '\t' -v file="$file" '$1==file && $4=="push"{print $3}' "$models/model-manifest.tsv")
    observed=$("${adb_cmd[@]}" shell -T content read --user "$user" --uri "$uri/models/$file" | sha256sum)
    if [[ ${observed%% *} != "$expected" ]]; then
        echo "Pushed model hash differs for $file" >&2
        exit 1
    fi
    printf '%s  %s\n' "$expected" "$file" >> "$out/phone-models.sha256"
done

"${adb_cmd[@]}" logcat -T 1 -v epoch -s PocketTiming:I > "$out/logcat.txt" 2> "$out/logcat-errors.txt" &
log_pid=$!
sleep 1

run_session() {
    local phrase=$1 threads=$2 arm=$3 cold=$4 warm=$5 release_samples=$6
    local id="$run_token-$phrase-$threads-$arm-$cold"
    local timeout=1200
    if [[ $phrase == passage-90 && $warm != 0 ]]; then timeout=7200; fi
    local stop=$((SECONDS + timeout))
    active_session=$id
    printf '%s %s threads=%s cold=%s warm=%s\n' "$(date -u +%FT%TZ)" "$id" "$threads" "$cold" "$warm" |
        tee -a "$out/operator.log"
    "${adb_cmd[@]}" shell -T am force-stop --user "$user" "$package"
    "${adb_cmd[@]}" shell -T am start -W --user "$user" -n "$component" \
        --es session "$id" --es arm "$arm" --es phrase "$phrase" \
        --ei threads "$threads" --ei cold_index "$cold" --ei runs "$warm" \
        --ez play false --ez release_samples "$release_samples" > "$out/sessions/$id.launch"
    grep -q '^Status: ok' "$out/sessions/$id.launch"
    while ! grep -Fq "session_done id=$id status=" "$out/logcat.txt"; do
        if (( SECONDS >= stop )) || ! kill -0 "$log_pid" 2>/dev/null; then
            echo "No completion received for $id. See the device and session logs." >&2
            return 1
        fi
        sleep 1
    done
    pull_file "$id" csv
    pull_file "$id" log
    active_session=
    grep -Fq "session_done id=$id status=ok" "$out/logcat.txt"
    [[ $(wc -l < "$out/sessions/$id.csv") == $((warm + 2)) ]]
}

# Guidance first, then the longer stress fixture. Rotate arms and threads so
# the same precision does not always run first. Each phrase has five fresh
# processes, and 20 consecutive warm repeats in the first of the five.
for phrase in "${phrases[@]}"; do
    snapshot > "$out/device-$phrase.txt"
    for cold in 1 2 3 4 5; do
        warm=0
        [[ $cold != 1 ]] || warm=20
        for thread_offset in 0 1 2; do
            threads=${thread_counts[(thread_offset + cold - 1) % 3]}
            for arm_offset in 0 1 2; do
                arm=${arms[(arm_offset + thread_offset + cold - 1) % 3]}
                release_samples=false
                if [[ $phrase == kuna && $cold == 1 ]]; then release_samples=true; fi
                run_session "$phrase" "$threads" "$arm" "$cold" "$warm" "$release_samples"
            done
        done
    done
done
snapshot > "$out/device-after.txt"
