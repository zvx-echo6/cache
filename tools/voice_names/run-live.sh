#!/usr/bin/env bash
# Run one daytime Batch session using the same feed, ledger and output paths each time.
set +x
set -euo pipefail
umask 077
ulimit -c 0
cd -- "$(dirname -- "$0")"
# Forward the original stdin without storing the key in a shell variable.
exec python3 -B generate.py "$@" --mode batch --key-stdin
