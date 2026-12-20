#!/usr/bin/env bash
# For the approved Pixel slot only. Requires the booked device to be unlocked in user 10.
set -euo pipefail
export LC_ALL=C

usage() {
    echo 'usage: run-pixel.sh [--quick | --full [--legacy]] APK MODELS NEW_OUTPUT_DIR PIXEL_SERIAL' >&2
    echo '       run-pixel.sh [--quick | --full [--legacy]] --plan' >&2
    exit 2
}

mode=quick
legacy=false
plan_only=false
while (( $# )); do
    case "$1" in
        --quick) mode=quick ;;
        --full) mode=full ;;
        --legacy) legacy=true ;;
        --plan) plan_only=true ;;
        --*) usage ;;
        *) break ;;
    esac
    shift
done
if $legacy && [[ $mode != full ]]; then usage; fi

phrases=(digits kuna overland emerald-meridian eagle idaho-city)
arms=(kokoro-v1-int8 kokoro-v1-fp32 joe-fp32)
thread_counts=(2 4)
cold_starts=3
warm_repeats=8
if [[ $mode == full ]]; then
    phrases+=(east-1100-south oneida pocatello passage-90)
    thread_counts=(1 2 4)
    cold_starts=5
    warm_repeats=20
fi
if $legacy; then arms+=(kokoro-v019-int8 kokoro-v019-fp32); fi

write_plan() {
    local token=$1 phrase cold warm thread_offset threads arm_offset arm release
    printf 'session\tarm\tthreads\tphrase\tcold_index\twarm_runs\trelease_samples\n'
    for phrase in "${phrases[@]}"; do
        for ((cold=1; cold<=cold_starts; cold++)); do
            warm=0
            [[ $cold != 1 ]] || warm=$warm_repeats
            for thread_offset in "${!thread_counts[@]}"; do
                threads=${thread_counts[(thread_offset + cold - 1) % ${#thread_counts[@]}]}
                for arm_offset in "${!arms[@]}"; do
                    arm=${arms[(arm_offset + thread_offset + cold - 1) % ${#arms[@]}]}
                    release=false
                    if [[ $phrase == kuna && $cold == 1 && ( $mode == full || $threads == 2 ) ]]; then
                        release=true
                    fi
                    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
                        "$token-$phrase-$threads-$arm-$cold" "$arm" "$threads" "$phrase" "$cold" "$warm" "$release"
                done
            done
        done
    done
}

if $plan_only; then
    [[ $# == 0 ]] || usage
    write_plan preview
    exit 0
fi

[[ $# == 4 ]] || usage
apk=$1
models=${2:?model directory with model-manifest.tsv required}
out=${3:?fresh output directory required}
serial=${4:?explicit Pixel serial required}

user=10
package=com.k2fsa.sherpa.onnx.voicetiming
component="$package/com.k2fsa.sherpa.onnx.MainActivity"
uri="content://$package.files"
adb_cmd=(adb -s "$serial")
model_paths=(kokoro-v1/model.onnx kokoro-v1/model.int8.onnx kokoro-v1/voices.bin kokoro-v1/tokens.txt
             kokoro-v1/lexicon.txt joe/model.onnx joe/tokens.txt fixtures.json)
if $legacy; then
    model_paths+=(kokoro/model.onnx kokoro/model.int8.onnx kokoro/voices.bin kokoro/tokens.txt kokoro/lexicon.txt)
fi
run_token=$(date -u +%Y%m%dt%H%M%S)-$$

manifest_hash() {
    local file=$1 role=push
    if [[ $file == kokoro/* ]]; then role=legacy; fi
    awk -F '\t' -v file="$file" -v role="$role" '$1==file && $4==role{print $3}' "$models/model-manifest.tsv"
}

# Verify the exact APK and phone-bound payload before changing the phone.
[[ -s $apk && -s "$apk.sha256" && -s "$models/model-manifest.tsv" ]]
(
    cd "$(dirname "$apk")"
    sha256sum -c "$(basename "$apk").sha256"
)
for file in "${model_paths[@]}"; do
    expected=$(manifest_hash "$file")
    [[ $expected =~ ^[a-f0-9]{64}$ && -s "$models/$file" ]]
    printf '%s  %s\n' "$expected" "$models/$file" | sha256sum -c -
done

mkdir "$out"
mkdir "$out/sessions"
cp "$models/model-manifest.tsv" "$models/fixtures.json" "$apk.sha256" "$out/"
write_plan "$run_token" > "$out/run-plan.tsv"
printf 'mode=%s\nlegacy=%s\n' "$mode" "$legacy" > "$out/run-profile.txt"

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
            pull_file "$active_session" csv || keep_for_recovery=true
            pull_file "$active_session" log || keep_for_recovery=true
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
    expected=$(manifest_hash "$file")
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
quick_deadline=$((SECONDS + 40 * 60))

run_session() {
    local id=$1 arm=$2 threads=$3 phrase=$4 cold=$5 warm=$6 release_samples=$7
    local timeout=1200
    if [[ $phrase == passage-90 && $warm != 0 ]]; then timeout=7200; fi
    local stop=$((SECONDS + timeout))
    if [[ $mode == quick ]] && (( quick_deadline < stop )); then stop=$quick_deadline; fi
    if (( SECONDS >= stop )); then
        echo 'Quick timing budget reached. Completed sessions are in the output directory.' >&2
        return 1
    fi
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
            echo "Session $id timed out, reached the quick budget, or lost logcat. See the pulled logs." >&2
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

# Consume exactly the same plan that the summary will validate.
previous_phrase=
{
    IFS= read -r header
    while IFS=$'\t' read -r id arm threads phrase cold warm release_samples; do
        if [[ $phrase != "$previous_phrase" ]]; then
            snapshot > "$out/device-$phrase.txt"
            previous_phrase=$phrase
        fi
        run_session "$id" "$arm" "$threads" "$phrase" "$cold" "$warm" "$release_samples"
    done
} < "$out/run-plan.tsv"
snapshot > "$out/device-after.txt"
