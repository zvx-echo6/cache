#!/usr/bin/env bash
# Run one daytime Batch session using the same feed, ledger and output paths each time.
# Supply --na-feed /path/to/na-feed.json, --ledger, --out, --published-readings and --kokoro-tokens.
# Start the end-of-day pass at 21:00 MT and before 21:29 MT using --collect-and-cancel.
# Keep the pass open until the provider job is terminal and its receipts are settled.
# Use the same arguments during the next daytime session to pick up unfinished IDs.
# For Haiku, pass --haiku-key-env VARIABLE_NAME using the name supplied by cache-pm.
# After exit 5, review the CSV and supply its batch_id and sha256 in the approval JSON.
# Its default path is the ledger path plus .haiku-approval.json.
# After exit 3, see the latest projection_stop or reservation_stop in the ledger for pending IDs.
# Build the settled partial pack offline with na_pack.py. See its --help for the input paths.
# To authorize another job, pass --resume-cap-stop STOP_ID on the same ledger in a daytime session.
# Review the receipt trend after the next collection. All dispatch and reservation caps still apply.
set +x
set -euo pipefail
umask 077
ulimit -c 0
cd -- "$(dirname -- "$0")"
# Forward the original stdin without storing the key in a shell variable.
exec python3 -B generate.py "$@" --mode batch --key-stdin
