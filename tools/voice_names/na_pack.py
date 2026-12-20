#!/usr/bin/env python3
"""Build a device-verified North America pack from a settled Batch snapshot."""

import argparse
import hashlib
import json
import subprocess
from collections import defaultdict
from pathlib import Path
from tempfile import TemporaryDirectory

from generate import VOICE_CONTRACT, live_items
from idaho_results import device_keys, packer_input, read_jsonl
from na_feed import NA_FEED_NAME
from published import credits
from spend import Stop


def file_hash(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def read_snapshot(feed, ledger, decisions):
    manifest = json.loads(ledger.with_name(ledger.name + ".manifest.json").read_bytes())
    if feed.name != NA_FEED_NAME or any(manifest[field] != file_hash(path) for field, path in (
        ("items_sha256", feed), ("ledger_sha256", ledger), ("decisions_sha256", decisions),
    )):
        raise ValueError("feed, ledger and decisions do not match the Batch manifest")
    events = read_jsonl(ledger)
    if next(events)["contract"]["items_sha256"] != manifest["items_sha256"]:
        raise ValueError("the ledger belongs to a different feed")
    source = None
    stop = None
    in_flight = False
    complete = False
    for event in events:
        kind = event["event"]
        if kind == "published_selection":
            source = event
        elif kind == "batch_start":
            in_flight = True
        elif kind == "batch_terminal":
            in_flight = False
        elif kind in ("projection_stop", "reservation_stop"):
            stop = event
        elif kind == "cap_resume":
            stop = None
        elif kind == "haiku_complete":
            complete = True
    if in_flight or source is None or (stop is None and not complete):
        raise ValueError("packing requires a settled cap stop or a completed Batch run")
    pending = set().union(*stop["remaining_ids_by_stage"].values()) if stop else set()
    items = {item["id"]: item for item in live_items(feed.read_bytes())}
    rows = list(read_jsonl(decisions))
    primary = [row for row in rows if not row.get("published")]
    if len(primary) != len(items) or {row["id"] for row in primary} != items.keys():
        raise ValueError("the decision snapshot does not cover the feed")
    for row in primary:
        if row["id"] not in pending:
            continue
        baseline = items[row["id"]]["baseline"]
        status = "held_no_baseline" if baseline is None else "keep_joe"
        if row["status"] != status or row["baseline"] != baseline or "ipa" in row or "source" in row:
            raise ValueError("the snapshot overrides the Joe fallback for unfinished work")
    return items, rows, source, manifest, pending


def device_spans(packer, names):
    reply = subprocess.run([packer, "span-keys"], input=json.dumps(names),
                           encoding="utf-8", stdout=subprocess.PIPE, check=True)
    return dict(zip(names, map(set, json.loads(reply.stdout)), strict=True))


def withhold_pending_spans(rows, pending, keys, spans_for):
    # The device matches whole keys and subspans in the same cell and scope.
    offered = defaultdict(set)
    authoritative = set()
    for row in rows:
        if "ipa" not in row or not keys[row["key"]]["valid"]:
            continue
        key = keys[row["key"]]["key"]
        for cell, scope in row["coverage"]:
            offered[cell, scope].add(key)
            if row["source"] == "osm" or row.get("published"):
                authoritative.add((cell, scope, key))
    guarded = [row for row in rows if row["id"] in pending and not row.get("published")
               and any(tuple(pair) in offered for pair in row["coverage"])]
    spans = spans_for(sorted({row["target"] for row in guarded})) if guarded else {}
    blocked = set()
    for row in guarded:
        for cell, scope in row["coverage"]:
            for key in offered.get((cell, scope), ()):
                if key in spans[row["target"]] and (key != row["key"] or (cell, scope, key) not in authoritative):
                    blocked.add((cell, scope, key))
    for row in rows:
        if "ipa" not in row:
            continue
        key = keys[row["key"]]["key"]
        row["coverage"] = [pair for pair in row["coverage"] if (*pair, key) not in blocked]
    return blocked


def build_pack(feed, ledger, decisions, roads, packer, output, revision):
    items, rows, source, manifest, pending = read_snapshot(feed, ledger, decisions)
    route = json.loads(roads.read_bytes())
    cells = {cell for row in rows for cell, _ in row["coverage"]}
    keys = device_keys(rows, packer)
    blocked = withhold_pending_spans(rows, pending, keys, lambda names: device_spans(packer, names)) if pending else set()
    source["stored"] = [row for row in source["stored"] if (row["cell"], row["scope"], row["key"]) not in blocked]
    if output.exists():
        raise ValueError("the pack output directory already exists")
    with TemporaryDirectory(dir=output.parent) as staging:
        pack = Path(staging) / "pack"
        pack.mkdir()
        entry = pack / "packer-input.jsonl"
        summary = packer_input(rows, items, entry, cells, keys)
        index = pack / "voice-names" / revision / "index.tsv.gz"
        index.parent.mkdir(parents=True)
        objects = pack / "voice-names" / "objects"
        subprocess.run([packer, "pack", entry, objects, index, route["build"], route["index_sha256"]], check=True)
        verification = subprocess.run([
            packer, "verify", roads, index, objects, revision,
            VOICE_CONTRACT["config_sha256"], VOICE_CONTRACT["espeak_data"],
        ], capture_output=True, check=True)
        verified = json.loads(verification.stdout)
        report = {"pack": verified, "selection": summary, "cap_stop": manifest.get("cap_stop"),
                  "withheld_lookup_slots": sorted(blocked)}
        for name, data in (("voice_names.json", verified["voice_names"]),
                           ("source-manifest.json", source), ("pack-verification.json", report)):
            (pack / name).write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        (pack / "Proposed-voice-name-credits.md").write_text(credits(source), encoding="utf-8")
        pack.rename(output)
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("na-feed", "ledger", "decisions", "routing-manifest", "packer", "out"):
        parser.add_argument(f"--{arg}", type=Path, required=True)
    parser.add_argument("--revision", required=True)
    args = parser.parse_args()
    if not args.revision or not all(char.isascii() and (char.isalnum() or char in "-_") for char in args.revision):
        parser.error("revision must contain only letters, digits, hyphens and underscores")
    try:
        report = build_pack(args.na_feed, args.ledger, args.decisions, args.routing_manifest,
                            args.packer.resolve(), args.out, args.revision)
    except (OSError, ValueError, KeyError, Stop, subprocess.CalledProcessError) as error:
        parser.exit(2, f"Could not build the North America pack: {error}\n")
    print(json.dumps({"rows": report["pack"]["rows"], "shards": report["pack"]["shard_count"]}))


if __name__ == "__main__":
    main()
