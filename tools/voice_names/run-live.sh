#!/usr/bin/env bash
# The signed runner is in next/ and the active Idaho run is in its sibling run/.
set +x
set -euo pipefail
umask 077
ulimit -c 0
cd -- "$(dirname -- "$0")"
# Forward the original stdin without storing the key in a shell variable.
exec python3 -B generate.py --mode live --key-stdin --cap-usd 25 \
    --sol-selection standard --workers 6 \
    --items ../run/idaho-items.json --ledger ../run/ledger.jsonl \
    --out ../run/decisions.jsonl >> ../run/run-live.log 2>&1
