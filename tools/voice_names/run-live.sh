#!/usr/bin/env bash
# Run one Batch session (any hour) using the same feed, ledger and output paths each time.
# Batch uses the fixed $110 overall cap, including a $3 held reserve ($107 dispatch).
# Stage caps are $71 blind, $36 judge and $3.50 Haiku.
# Each session collects finished jobs and fills up to 10 slots. Use --max-in-flight 1..10
# to match the account's per-model queued-input limit.
# Supply --na-feed /path/to/na-feed.json, --ledger and --out.
# If the lookup is already available, supply --published-readings and --kokoro-tokens together
# for published-first dispatch. Keep that input choice fixed for every session on the ledger.
# Otherwise start Batch without either input and apply the finished lookup when building the pack.
# Batch runs at all hours. Cancel and collect everything only on demand with --collect-and-cancel (any hour; never automatic).
# A job still running 23 hours after submission is cancelled automatically (before the provider's 24-hour expiry);
# a job that ends at or after 24 hours is recorded as a missed closeout and blocks dispatch.
# After reviewing such a job, pass --clear-closeout-overdue BATCH_ID (repeatable) once per ID to unblock dispatch.
# Keep the pass open until all provider jobs are terminal and their receipts are settled.
# Use the same arguments during the next daytime session to pick up unfinished IDs.
# For Haiku, pass --haiku-key-env VARIABLE_NAME using the name supplied by cache-pm.
# After exit 5, review the CSV and supply its batch_id and sha256 in the approval JSON.
# Its default path is the ledger path plus .haiku-approval.json.
# After exit 3, see the latest projection_stop or reservation_stop in the ledger for pending IDs.
# Build the pack offline with na_pack.py. Shipping requires --published-readings, --kokoro-tokens
# and --lookup-checkpoints pointing to the collector cache's regions directory.
# The feed's finalized manifest.json is read beside na-feed.json unless --feed-manifest is supplied.
# While the lookup is incomplete, build a review pack with --not-for-shipping.
# Use na_listen.py --pack to sample the verified pack, including a review pack.
# To authorize another job, pass --resume-cap-stop STOP_ID on the same ledger in a daytime session.
# Review the receipt trend after the next collection. All dispatch and reservation caps still apply.
set +x
set -euo pipefail
umask 077
ulimit -c 0
cd -- "$(dirname -- "$0")"
# Forward the original stdin without storing the key in a shell variable.
exec python3 -B generate.py "$@" --mode batch --key-stdin
