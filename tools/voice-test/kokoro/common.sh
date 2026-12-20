#!/usr/bin/env bash

github=https://github.com/k2-fsa/sherpa-onnx
engine_commit=4d40f91e0ddedf4bc7937aee5a2ca5862785a745
runtime_archive=sherpa-onnx-v2.0.4-android.tar.bz2
runtime_sha=f173fd0253aba5a2258816a72dc2789e34f9a7ac27d29994e347adb9bdfe7305

require_disk_headroom() {
    local free_bytes
    free_bytes=$(df -B1 --output=avail "$work" | tail -1)
    if (( free_bytes <= (80 + 3) * 1024 * 1024 * 1024 )); then
        echo "Staging requires 80 GiB free plus 3 GiB of work space under $work" >&2
        return 1
    fi
}

fetch_pinned() {
    local url=$1 destination=$2 digest=$3
    if [[ ! -f $destination ]]; then
        curl -fLsS --retry 3 --connect-timeout 20 --max-time 600 "$url" -o "$destination.part"
        mv "$destination.part" "$destination"
    fi
    printf '%s  %s\n' "$digest" "$destination" | sha256sum -c -
}
