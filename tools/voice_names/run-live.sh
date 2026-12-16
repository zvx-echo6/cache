#!/usr/bin/env bash
# The staged copies of generate.py and the Idaho feed live beside this launcher.
set +x
set -euo pipefail
umask 077
ulimit -c 0
cd -- "$(dirname -- "$0")"
# Forward the original stdin without storing the key in a shell variable.
exec python3 -B generate.py --mode live --key-stdin --cap-usd 15 \
    --sol-selection localities-common5 \
    --items idaho-items.json --ledger ledger.jsonl --out decisions.jsonl \
    >> run-live.log 2>&1
