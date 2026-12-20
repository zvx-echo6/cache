#!/usr/bin/env bash
# Run one daytime Batch session using the same feed, ledger and output paths each time.
# Supply --items, --ledger, --out, --published-readings and --kokoro-tokens.
# Start the end-of-day pass at 21:00 MT and before 21:29 MT using --collect-and-cancel.
# Keep the pass open until the provider job is terminal and its receipts are settled.
# Use the same arguments during the next daytime session to pick up unfinished IDs.
set +x
set -euo pipefail
umask 077
ulimit -c 0
cd -- "$(dirname -- "$0")"
# Forward the original stdin without storing the key in a shell variable.
exec python3 -B generate.py "$@" --mode batch --key-stdin
