#!/usr/bin/env python3
"""Build a device-verified North America pack from a settled Batch snapshot."""

import argparse
import gzip
import hashlib
import json
import re
import subprocess
from collections import defaultdict
from pathlib import Path
from tempfile import TemporaryDirectory

import published
from generate import VOICE_CONTRACT, live_items
from idaho_results import device_keys, packer_input, read_jsonl
from na_feed import NA_FEED_NAME
from pipeline import PublishedSelection
from spend import Stop, encode

LOOKUP_REGION_COUNT = 64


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
    contract = next(events)["contract"]
    if contract["items_sha256"] != manifest["items_sha256"]:
        raise ValueError("the ledger belongs to a different feed")
    source = None
    stop = None
    in_flight = set()
    complete = False
    for event in events:
        kind = event["event"]
        if kind == "published_selection":
            source = event
        elif kind == "batch_start":
            in_flight.add(event["key"])
        elif kind == "batch_terminal":
            in_flight.remove(event["key"])
        elif kind in ("projection_stop", "reservation_stop"):
            stop = event
        elif kind == "cap_stop_progress":
            if stop is None or event["stop_id"] != stop["stop_id"]:
                raise ValueError("settlement progress does not match the active cap stop")
            stop = stop | event
        elif kind == "cap_resume":
            stop = None
        elif kind == "haiku_complete":
            complete = True
    if in_flight or (stop is None and not complete):
        raise ValueError("packing requires a settled cap stop or a completed Batch run")
    if source is None and (contract.get("published_first") or contract.get("published_sha256")):
        raise ValueError("the published-first ledger is missing its source selection")
    pending = set().union(*stop["remaining_ids_by_stage"].values()) if stop else set()
    items = {item["id"]: item for item in live_items(feed.read_bytes())}
    rows = list(read_jsonl(decisions))
    primary = [row for row in rows if not row.get("published")]
    if source is None and len(primary) != len(rows):
        raise ValueError("published decisions require their ledger source selection")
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


def verify_lookup(feed, feed_hash, feed_manifest, checkpoints, records):
    """Verify the finalized lookup and its existing A8 per-region checkpoints."""
    raw = feed_manifest.read_bytes()
    manifest = json.loads(raw)
    if not manifest.get("ready") or manifest["items"] != {
        "path": NA_FEED_NAME, "sha256": feed_hash, "bytes": feed.stat().st_size,
    }:
        raise ValueError("lookup witness manifest is not finalized for this feed")
    witnesses = manifest["witnesses"]
    if len(witnesses) != LOOKUP_REGION_COUNT or any(
        not re.fullmatch(r"[a-z0-9-]+", region) for region in witnesses
    ):
        raise ValueError(f"shipping requires a witness manifest for all {LOOKUP_REGION_COUNT} regions")
    if not checkpoints.is_dir() or {p.stem for p in checkpoints.glob("*.json")} != witnesses.keys():
        raise ValueError(f"shipping requires lookup checkpoints for all {LOOKUP_REGION_COUNT} regions")

    completed = []
    checkpoint_hashes = {}
    sources = None
    for region, witness in sorted(witnesses.items()):
        data = (checkpoints / f"{region}.json").read_bytes()
        checkpoint = json.loads(data)
        binding = checkpoint["binding"]
        if sources is None:
            sources = binding["sources"]
        if (binding != {"items_sha256": feed_hash, "witness": witness, "sources": sources}
                or not sources or type(checkpoint["places"]) is not int or checkpoint["places"] < 0
                or not isinstance(checkpoint["records"], list)
                or any(row["place_region"] != region for row in checkpoint["records"])):
            raise ValueError(f"lookup checkpoint belongs to a different source or region ({region})")
        completed.extend(checkpoint["records"])
        checkpoint_hashes[region] = hashlib.sha256(data).hexdigest()
    if completed != records:
        raise ValueError("published lookup does not match the completed regional checkpoints")
    return {"feed_manifest_sha256": hashlib.sha256(raw).hexdigest(),
            "checkpoints_sha256": checkpoint_hashes, "sources": sources}


def overlay_lookup(items, rows, records, symbols):
    cells = {cell for item in items.values() for cell, _ in item.get("coverage", ())}
    source = published.select(records, items, cells, symbols)
    selection = PublishedSelection(source, lambda ipa: published.pack_ipa(ipa, symbols))
    return list(selection.apply(row for row in rows if not row.get("published"))), source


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


def export_pack_decisions(path, rows, keys, objects, verified):
    """Keep the listening inputs aligned with the overrides that reached the shards."""
    packed = set()
    for shard in verified["shards"]:
        with gzip.open(objects / shard["file"], "rt", encoding="utf-8") as stream:
            packed.update((shard["cell"], scope, key, ipa) for scope, key, ipa, _ in json.load(stream)["rows"])
    with path.open("w", encoding="utf-8") as stream:
        for row in rows:
            if "ipa" in row:
                key = keys[row["key"]]["key"]
                row = row | {"coverage": [pair for pair in row["coverage"] if (*pair, key, row["ipa"]) in packed]}
            stream.write(encode(row) + "\n")
    return packed


def build_pack(feed, ledger, decisions, roads, packer, output, revision, *, published_readings=None,
               kokoro_tokens=None, lookup_checkpoints=None, feed_manifest=None, not_for_shipping=False):
    if bool(published_readings) != bool(kokoro_tokens):
        raise ValueError("packing requires both published readings and Kokoro v1.0 vocabulary when using a lookup")
    if not not_for_shipping and not (published_readings and lookup_checkpoints):
        raise ValueError("shipping requires a finished published lookup and its regional checkpoints")
    if lookup_checkpoints and not published_readings:
        raise ValueError("lookup checkpoints require the published lookup output")
    items, rows, source, manifest, pending = read_snapshot(feed, ledger, decisions)
    lookup = None
    if published_readings:
        records, lookup_hash = published.load_input(
            published_readings, manifest["items_sha256"], manifest["ledger_sha256"],
        )
        if lookup_checkpoints:
            lookup = verify_lookup(feed, manifest["items_sha256"], feed_manifest or feed.with_name("manifest.json"),
                                   lookup_checkpoints, records)
        symbols, token_hash = published.read_vocabulary(kokoro_tokens)
        rows, source = overlay_lookup(items, rows, records, symbols)
        source.update(published_sha256=lookup_hash, kokoro_tokens_sha256=token_hash)
    elif source is None:
        source = {"stored": [], "held": [], "published_sha256": None}
    else:
        source["published_sha256"] = manifest.get("published_sha256")
    source.update(items_sha256=manifest["items_sha256"], ledger_sha256=manifest["ledger_sha256"],
                  lookup_completion=lookup, shipping=not not_for_shipping)
    route = json.loads(roads.read_bytes())
    cells = {cell for row in rows for cell, _ in row["coverage"]}
    keys = device_keys(rows, packer)
    blocked = withhold_pending_spans(rows, pending, keys, lambda names: device_spans(packer, names)) if pending else set()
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
        selected = pack / "pack-decisions.jsonl"
        packed = export_pack_decisions(selected, rows, keys, objects, verified)
        source["stored"] = [row for row in source["stored"]
                            if (row["cell"], row["scope"], row["key"], row["mapped_ipa"]) in packed]
        report = {"pack": verified, "selection": summary, "cap_stop": manifest.get("cap_stop"),
                  "withheld_lookup_slots": sorted(blocked), "shipping": not not_for_shipping,
                  "items_sha256": manifest["items_sha256"], "pack_decisions_sha256": file_hash(selected)}
        if not_for_shipping:
            (pack / "NOT-FOR-SHIPPING.txt").write_text("Review and listening only.\n", encoding="utf-8")
        else:
            (pack / "voice_names.json").write_text(json.dumps(verified["voice_names"], indent=2) + "\n",
                                                   encoding="utf-8")
        for name, data in (("source-manifest.json", source), ("pack-verification.json", report)):
            (pack / name).write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        (pack / "Proposed-voice-name-credits.md").write_text(published.credits(source), encoding="utf-8")
        pack.rename(output)
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("na-feed", "ledger", "decisions", "routing-manifest", "packer", "out"):
        parser.add_argument(f"--{arg}", type=Path, required=True)
    parser.add_argument("--published-readings", type=Path, help="the feed-bound MediaWiki lookup output")
    parser.add_argument("--kokoro-tokens", type=Path, help="Kokoro v1.0 vocabulary for the published overlay")
    parser.add_argument("--lookup-checkpoints", type=Path, help="the collector cache's regions directory")
    parser.add_argument("--feed-manifest", type=Path, help="defaults to manifest.json beside the feed")
    parser.add_argument("--not-for-shipping", action="store_true",
                        help="build a review pack even without a completed lookup")
    parser.add_argument("--revision", required=True)
    args = parser.parse_args()
    if not args.revision or not all(char.isascii() and (char.isalnum() or char in "-_") for char in args.revision):
        parser.error("revision must contain only letters, digits, hyphens and underscores")
    try:
        report = build_pack(args.na_feed, args.ledger, args.decisions, args.routing_manifest,
                            args.packer.resolve(), args.out, args.revision,
                            published_readings=args.published_readings, kokoro_tokens=args.kokoro_tokens,
                            lookup_checkpoints=args.lookup_checkpoints, feed_manifest=args.feed_manifest,
                            not_for_shipping=args.not_for_shipping)
    except (OSError, ValueError, KeyError, TypeError, Stop, subprocess.CalledProcessError) as error:
        parser.exit(2, f"Could not build the North America pack: {error}\n")
    print(json.dumps({"rows": report["pack"]["rows"], "shards": report["pack"]["shard_count"],
                      "shipping": report["shipping"]}))


if __name__ == "__main__":
    main()
