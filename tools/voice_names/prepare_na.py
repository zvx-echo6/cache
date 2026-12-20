#!/usr/bin/env python3
"""Union regional voice-name witnesses on disk and build an Idaho-compatible 25+ feed."""

import argparse
import gzip
import json
import os
import re
import sqlite3
from collections import Counter, defaultdict
from contextlib import contextmanager
from itertools import batched
from pathlib import Path

from generate import digest, valid_ipa
from ipa import to_joe
from na_feed import NA_FEED_NAME
from pipeline import stratum
from prepare_idaho import name_key
from prepare_na_regions import MISSING, checkpoint, check_disk, file_hash, headroom, log, region_list
from published import read_vocabulary
from spend import encode

COUNTRIES = ("US", "Canada", "Mexico")
UNITS = ("word", "phrase")
KINDS = ("natural", "place", "poi", "road", "route_other", "route_relation")
TYPES = {"node": 0, "way": 1, "relation": 2}
LANGUAGES = ("es", "fr")
JOE_CONTRACT = {
    "voice": "en_US-joe-medium",
    "config_sha256": "9b91a652090ffa8a49e36569afa9acc8ead2b3a22a950e8e6ca11914f3e85d56",
    "espeak_commit": "212928b394a96e8fd2096616bfd54e17845c48f6",
    "espeak_data": "064bc504821f5721",
}
LANGUAGE_REGIONS = {"mx-mexico": "es", "ca-quebec": "fr"}
ADMIN_LANGUAGE = {
    "es": {"mx", "mex", "méxico", "mexico"},
    "fr": {"ca-qc", "qc", "québec", "quebec"},
}
ADMIN_NAMES = {"us-district-of-columbia": "District of Columbia", "ca-quebec": "Québec"}

SCHEMA = """
CREATE TABLE IF NOT EXISTS source (
    region INTEGER PRIMARY KEY, country INTEGER NOT NULL, binding TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS member (
    unit INTEGER, key TEXT, object INTEGER, region INTEGER, kind INTEGER,
    PRIMARY KEY (unit, key, object, region, kind)
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS context_done (
    region INTEGER PRIMARY KEY, binding TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS display (
    unit INTEGER, key TEXT, kind INTEGER, label TEXT, object INTEGER,
    PRIMARY KEY (unit, key, kind, label, object)
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS slot (
    unit INTEGER, key TEXT, cell INTEGER, scope TEXT,
    PRIMARY KEY (unit, key, cell, scope)
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS language (
    unit INTEGER, key TEXT, region INTEGER, flag TEXT,
    PRIMARY KEY (unit, key, region, flag)
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS protection (
    unit INTEGER, key TEXT, cell INTEGER, scope TEXT, ipa TEXT,
    PRIMARY KEY (unit, key, cell, scope, ipa)
) WITHOUT ROWID;
"""

# Kind 1 is place. A distinct OSM object contributes at most once to each scope.
# Overlap retains all kinds and region memberships, including differing snapshots.
COUNTS_SQL = """
WITH objects AS (
    SELECT unit, key, object, MAX(kind = 1) AS place,
           MAX(country = 0) AS us, MAX(country = 0 AND kind = 1) AS us_place,
           MAX(country = 1) AS ca, MAX(country = 1 AND kind = 1) AS ca_place,
           MAX(country = 2) AS mx, MAX(country = 2 AND kind = 1) AS mx_place
    FROM member JOIN source USING (region)
    GROUP BY unit, key, object
)
SELECT unit, key, COUNT(*), MAX(place), SUM(us), MAX(us_place),
       SUM(ca), MAX(ca_place), SUM(mx), MAX(mx_place)
FROM objects
GROUP BY unit, key
ORDER BY unit, key
"""


def json_lines(path):
    opener = gzip.open if path.suffix == ".gz" else open
    with opener(path, "rt", encoding="utf-8") as stream:
        for line in stream:
            yield json.loads(line)


def object_id(row):
    return 3 * row["id"] + TYPES[row["osm_type"]]


def item_keys(row):
    # Keep the same whole-name and whitespace-token keys as the count and Idaho.
    yield 1, row["label_key"]
    if not row["tag_key"]:
        for key in sorted({name_key(word) for word in row["label"].split()}):
            yield 0, key


def binding(path):
    return {"bytes": path.stat().st_size, "sha256": file_hash(path)}


def checked_sources(regions, root, allow_partial=False):
    sources = []
    missing = {}
    for code, region in sorted(regions.items()):
        if code in MISSING:
            missing[code] = MISSING[code]
            continue
        directory = root / code
        source = checkpoint(directory, region)
        if source is None:
            missing[code] = "Extraction checkpoint pending."
            continue
        for name, expected in source["extracts"].items():
            if binding(directory / name) != expected:
                raise ValueError(f"extract checksum differs from checkpoint: {directory / name}")
        sources.append(source)
    pending = set(missing) - MISSING.keys()
    if pending and not allow_partial:
        raise ValueError(f"regional checkpoints missing: {', '.join(sorted(pending))}")
    if not sources:
        raise ValueError("no complete regional checkpoints")
    return sources, missing


def insert(db, sql, rows, disk):
    for batch in batched(rows, 8192):
        headroom(disk)
        db.executemany(sql, sorted(batch))


def index_region(db, index, source, directory, disk):
    bind = encode(source)
    existing = db.execute("SELECT binding FROM source WHERE region = ?", (index,)).fetchone()
    if existing:
        if existing[0] != bind:
            raise ValueError(f"source changed for SQLite checkpoint {source['region']}")
        return
    rows = (
        (unit, key, object_id(row), index, KINDS.index(row["kind"]))
        for row in json_lines(directory / "records.jsonl.gz") if not row["tag_key"]
        for unit, key in item_keys(row)
    )
    with db:
        db.execute("INSERT INTO source VALUES (?, ?, ?)", (index, COUNTRIES.index(source["country"]), bind))
        insert(db, "INSERT OR IGNORE INTO member VALUES (?, ?, ?, ?, ?)", rows, disk)
    log(f"{source['region']} indexed")


def eligible_stratum(unit, key, frequency, place):
    if not frequency or (unit == "phrase" and not place and (" " not in key or frequency < 2)):
        return None
    return stratum({"unit": unit, "locality": unit == "phrase" and bool(place), "frequency": frequency})


def select(db):
    counts = {scope: Counter() for scope in ("North America", *COUNTRIES)}
    selected = {}
    for unit, key, *pairs in db.execute(COUNTS_SQL):
        scopes = {}
        for scope, (frequency, place) in zip(counts, batched(pairs, 2), strict=True):
            category = eligible_stratum(UNITS[unit], key, frequency, place)
            if category:
                counts[scope][category] += 1
                if frequency >= 25:
                    scopes[scope] = (frequency, category)
        if "North America" in scopes:
            selected[unit, key] = scopes
    return selected, counts


def language_evidence(unit, key, tags, code):
    facts = defaultdict(list)
    if region_flag := LANGUAGE_REGIONS.get(code):
        facts[region_flag].append("region")
    for lang in LANGUAGES:
        tag = f"name:{lang}"
        value = tags.get(tag, "")
        keys = {name_key(word) for word in value.split()} if unit == 0 else {name_key(value)}
        if value.strip() and key in keys:
            facts[lang].append(tag)
    for tag, value in sorted(tags.items()):
        if tag == "is_in" or tag.startswith(("is_in:country", "is_in:province", "is_in:state")):
            parts = {name_key(part) for part in re.split(r"[;,]", value)}
            for lang, values in ADMIN_LANGUAGE.items():
                if parts & values:
                    facts[lang].append(tag)
    return dict(facts)


def admin_area(source):
    if source["country"] == "Mexico":
        return ["Mexico"]
    name = ADMIN_NAMES.get(source["region"], source["slug"].replace("-", " ").title())
    return [source["country"], name]


def tag_ipa(value):
    ipa = value.strip()
    if (ipa.startswith("/") and ipa.endswith("/")) or (ipa.startswith("[") and ipa.endswith("]")):
        return ipa[1:-1].strip()
    return ipa


@contextmanager
def atomic_text(path, compressed=False):
    temporary = path.with_suffix(path.suffix + ".tmp")
    try:
        with temporary.open("wb") as raw:
            if compressed:
                with gzip.GzipFile(filename="", fileobj=raw, mode="wb", mtime=0, compresslevel=1) as zipped:
                    yield zipped
            else:
                yield raw
        temporary.replace(path)
    finally:
        temporary.unlink(missing_ok=True)


def write_line(stream, value):
    stream.write((json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
                  + "\n").encode("utf-8"))


def context_region(db, index, source, directory, selected, output, disk, selection_binding):
    code = source["region"]
    path = output / f"{code}.jsonl.gz"
    done = db.execute("SELECT binding FROM context_done WHERE region = ?", (index,)).fetchone()
    if done:
        old = json.loads(done[0])
        if old != {"selection": selection_binding, "witness": binding(path)}:
            raise ValueError(f"context checkpoint differs for {code}")
        return
    tags = {
        (object_id(row), row["version"]): row["tags"]
        for row in json_lines(directory / "tags.jsonl.gz")
    }
    displays, slots, languages, protections = set(), set(), set(), set()

    def flush():
        for table, rows in (("display", displays), ("slot", slots), ("language", languages),
                            ("protection", protections)):
            if rows:
                placeholders = ",".join("?" for _ in next(iter(rows)))
                insert(db, f"INSERT OR IGNORE INTO {table} VALUES ({placeholders})", rows, disk)
                rows.clear()

    with db:
        with atomic_text(path, compressed=True) as out:
            for row in json_lines(directory / "records.jsonl.gz"):
                obj = object_id(row)
                osm_tags = tags.get((obj, row["version"]), {})
                scope = "road" if row["kind"] == "road" else "place"
                keys = []
                for unit, key in item_keys(row):
                    if (unit, key) not in selected:
                        continue
                    if row["tag_key"]:
                        phones = tag_ipa(row["tag_value"])
                        protections.update((unit, key, cell, scope, phones) for cell in row["cells"])
                        keys.append({"unit": UNITS[unit], "key": key})
                        continue
                    facts = language_evidence(unit, key, osm_tags, code)
                    keys.append({"unit": UNITS[unit], "key": key, "language_evidence": facts})
                    languages.update((unit, key, index, lang) for lang in facts)
                    displays.add((unit, key, KINDS.index(row["kind"]), row["label"], obj))
                    slots.update((unit, key, cell, scope) for cell in row["cells"])
                if keys:
                    write_line(out, dict(row, scope=scope, tags=osm_tags, items=keys))
                if len(displays) + len(slots) + len(languages) + len(protections) >= 32768:
                    flush()
            flush()
        db.execute("INSERT INTO context_done VALUES (?, ?)",
                   (index, encode({"selection": selection_binding, "witness": binding(path)})))
    log(f"{code} witnesses complete")


def make_item(db, pair, scopes, sources, kokoro_symbols):
    unit, key = pair
    frequency, category = scopes["North America"]
    locality = category.startswith("locality/")
    kinds = [
        KINDS[kind] for kind, _ in db.execute(
            """SELECT kind, COUNT(DISTINCT object) AS count FROM member
               WHERE unit = ? AND key = ? GROUP BY kind ORDER BY count DESC, kind""", pair)
    ]
    kind = "place" if locality else kinds[0]
    labels = defaultdict(list)
    for category_id, label, _ in db.execute(
        """SELECT kind, label, COUNT(*) AS count FROM display
           WHERE unit = ? AND key = ? GROUP BY kind, label ORDER BY kind, count DESC, label""", pair
    ):
        labels[KINDS[category_id]].append(label)
    label = labels[kind][0]
    target = next(word for word in label.split() if name_key(word) == key) if unit == 0 else label
    examples = [labels[other][0] for other in kinds if other != kind] + labels[kind][1:4]
    present = [
        sources[index] for index, in db.execute(
            "SELECT DISTINCT region FROM member WHERE unit = ? AND key = ? ORDER BY region", pair)
    ]
    flags = defaultdict(set)
    for index, flag in db.execute("SELECT region, flag FROM language WHERE unit = ? AND key = ?", pair):
        flags[sources[index]["country"]].add(flag)
    coverage = list(db.execute(
        "SELECT cell, scope FROM slot WHERE unit = ? AND key = ? ORDER BY cell, scope", pair))
    row = {
        "id": ("w" if unit == 0 else "n") + digest(key.encode())[:20],
        "key": key, "unit": UNITS[unit], "target": target, "label": label,
        "kind": kind, "locality": locality, "frequency": frequency,
        "admin": list(dict.fromkeys(area for source in present for area in admin_area(source))),
        "regions": [source["region"] for source in present],
        "countries": sorted({source["country"] for source in present}),
        "examples": [example for example in dict.fromkeys(examples) if example != label][:3],
        "coverage": coverage,
        "language_flags": sorted(set().union(*flags.values())),
        "language_by_country": {country: sorted(values) for country, values in flags.items()},
    }
    tags = list(db.execute(
        "SELECT cell, scope, ipa FROM protection WHERE unit = ? AND key = ? ORDER BY cell, scope, ipa", pair))
    if tags:
        raw_phones = {ipa for _, _, ipa in tags}
        ipa = to_joe(next(iter(raw_phones))) if len(raw_phones) == 1 else None
        if valid_ipa(ipa) and kokoro_symbols.issuperset(ipa):
            row["map_ipa"] = ipa
        else:
            row["map_conflict"] = True
        row["map_coverage"] = sorted({(cell, scope) for cell, scope, _ in tags})
    return row


def build_draft(args):
    os.environ["SQLITE_TMPDIR"] = str(args.output.resolve())
    regions = region_list(args.regions)
    sources, missing = checked_sources(regions, args.extracts, args.allow_partial)
    witnesses = args.output / "witnesses"
    witnesses.mkdir(parents=True, exist_ok=True)
    check_disk(args.disk)
    selection_binding = digest(encode(sources).encode())
    # Number against the full list so an added checkpoint cannot renumber existing inputs.
    indexes = {region: index for index, region in enumerate(sorted(regions))}
    by_index = {indexes[source["region"]]: source for source in sources}
    road = json.loads(args.roads.read_text(encoding="utf-8"))
    if not isinstance(road.get("build"), str) or not re.fullmatch("[0-9a-f]{64}", road.get("index_sha256", "")):
        raise ValueError("road manifest must bind a build and an index SHA-256")
    kokoro_symbols, kokoro_hash = read_vocabulary(args.kokoro_tokens)
    db = sqlite3.connect(args.output / "union.sqlite")
    try:
        db.executescript("PRAGMA temp_store=FILE; PRAGMA cache_size=-262144; PRAGMA mmap_size=0;" + SCHEMA)
        for index, source in by_index.items():
            index_region(db, index, source, args.extracts / source["region"], args.disk)
        indexed = {index for index, in db.execute("SELECT region FROM source")}
        if indexed != set(by_index):
            raise ValueError("SQLite contains regions absent from the current checkpoint list")
        selected, counts = select(db)
        log(f"selected {len(selected)} North America 25+ items")
        previous = db.execute("SELECT binding FROM context_done LIMIT 1").fetchone()
        if previous and json.loads(previous[0])["selection"] != selection_binding:
            # A partial draft can be extended. Its selected keys may have changed.
            with db:
                for table in ("context_done", "display", "slot", "language", "protection"):
                    db.execute(f"DELETE FROM {table}")
            log("regional selection changed; rebuilding selected contexts")
        for index, source in by_index.items():
            context_region(db, index, source, args.extracts / source["region"], selected, witnesses,
                           args.disk, selection_binding)
        languages = {scope: defaultdict(Counter) for scope in counts}
        cells = defaultdict(set)
        with (atomic_text(args.output / "draft.jsonl") as draft,
              atomic_text(args.output / "targets.jsonl") as targets):
            for pair, scopes in selected.items():
                row = make_item(db, pair, scopes, by_index, kokoro_symbols)
                write_line(draft, row)
                write_line(targets, {"id": row["id"], "target": row["target"]})
                for cell, scope in row["coverage"]:
                    cells[scope].add(cell)
                for country, (_, category) in scopes.items():
                    flags = (row["language_flags"] if country == "North America"
                             else row["language_by_country"].get(country, []))
                    stats = languages[country][category]
                    stats["total"] += 1
                    stats.update(flags)
                    if len(flags) == 2:
                        stats["both"] += 1
        manifest = {
            "format": 1, "source_commit": args.source_commit,
            "regions": sources, "missing_regions": missing,
            "road": road,
            "road_manifest_sha256": file_hash(args.roads),
            "kokoro_v1_tokens_sha256": kokoro_hash,
            "observed_cells": {scope: sorted(ids) for scope, ids in sorted(cells.items())},
            "all_strata": counts, "selected_25_plus": languages,
            "witnesses": {
                source["region"]: dict(binding(witnesses / f"{source['region']}.jsonl.gz"),
                                       admin=admin_area(source), path=f"witnesses/{source['region']}.jsonl.gz")
                for source in sources
            },
            "draft": binding(args.output / "draft.jsonl"),
            "targets": binding(args.output / "targets.jsonl"),
            "ready": False,
        }
        with atomic_text(args.output / "draft-manifest.json") as out:
            write_line(out, manifest)
    finally:
        db.close()


def record_baseline(args):
    asset_manifest = args.voice_package / "assets/espeak-ng-data/manifest.json"
    data = json.loads(asset_manifest.read_text(encoding="utf-8"))
    for entry in data["files"]:
        if binding(asset_manifest.parent / entry["path"]) != {
            "bytes": entry["size"], "sha256": entry["sha256"]
        }:
            raise ValueError(f"eSpeak asset does not match its manifest: {entry['path']}")
    proof = {
        "voice": "en_US-joe-medium", "espeak_commit": data["espeakNgCommit"],
        "espeak_data": data["version"], "espeak_assets_manifest": binding(asset_manifest),
        "config_sha256": file_hash(args.voice_package / "test/fixtures/en_US-joe-medium.onnx.json"),
        "voice_library": binding(args.library), "targets": binding(args.output / "targets.jsonl"),
        "readings": binding(args.phones),
    }
    if any(proof[key] != value for key, value in JOE_CONTRACT.items()):
        raise ValueError("Joe baseline is outside the pinned Idaho voice contract")
    with atomic_text(args.joe) as out:
        write_line(out, proof)


def final_feed(args):
    manifest = json.loads((args.output / "draft-manifest.json").read_text(encoding="utf-8"))
    for name in ("draft", "targets"):
        if binding(args.output / f"{name}.jsonl") != manifest[name]:
            raise ValueError(f"{name} checksum does not match the draft")
    joe = json.loads(args.joe.read_text(encoding="utf-8"))
    if binding(args.phones) != joe["readings"] or manifest["targets"] != joe["targets"]:
        raise ValueError("Joe readings or target list differ from their recorded identities")
    if any(joe.get(key) != value for key, value in JOE_CONTRACT.items()):
        raise ValueError("Joe baseline is outside the pinned Idaho voice contract")
    counts = Counter()
    expected = sum(row["total"] for row in manifest["selected_25_plus"].get("North America", {}).values())
    if not expected:
        raise ValueError("selection has no 25+ items")
    items = args.output / NA_FEED_NAME
    with atomic_text(items) as out:
        out.write(b"[")
        for item, reading in zip(json_lines(args.output / "draft.jsonl"), json_lines(args.phones), strict=True):
            if (item["id"], item["target"]) != (reading["id"], reading["target"]):
                raise ValueError(f"Joe reading does not match {item['id']}")
            phones = reading["phones"]
            ipa = "".join(phones[0]) if len(phones) == 1 and not reading["missing"] else None
            item["baseline"] = ipa if valid_ipa(ipa) else None
            if item["baseline"] is None:
                counts["without_comparable_baseline"] += 1
            if counts["items"]:
                out.write(b",")
            out.write(encode(item).encode("utf-8"))
            counts["items"] += 1
        out.write(b"]\n")
        if counts["items"] != expected:
            raise ValueError(f"feed count differs from selection: {counts['items']} vs {expected}")
    full_scope = Counter(source["country"] for source in manifest["regions"]) == {
        "US": 51, "Canada": 12, "Mexico": 1,
    }
    output = dict(manifest, items=binding(items) | {"path": NA_FEED_NAME}, joe=joe, counts=counts,
                  ready=full_scope and set(manifest["missing_regions"]) == set(MISSING))
    with atomic_text(args.output / "manifest.json") as out:
        write_line(out, output)
    log(f"feed complete: {counts['items']} items, sha256={output['items']['sha256']}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    draft = commands.add_parser("draft")
    draft.add_argument("regions", type=Path)
    draft.add_argument("extracts", type=Path)
    draft.add_argument("roads", type=Path)
    draft.add_argument("output", type=Path)
    draft.add_argument("--disk", type=Path, default=Path("/srv/build"))
    draft.add_argument("--source-commit", required=True)
    draft.add_argument("--kokoro-tokens", required=True, type=Path)
    draft.add_argument("--allow-partial", action="store_true", help="build an explicitly non-ready draft")
    final = commands.add_parser("finalize")
    final.add_argument("output", type=Path)
    final.add_argument("phones", type=Path)
    final.add_argument("joe", type=Path)
    proof = commands.add_parser("record-baseline")
    proof.add_argument("output", type=Path)
    proof.add_argument("phones", type=Path)
    proof.add_argument("joe", type=Path)
    proof.add_argument("voice_package", type=Path)
    proof.add_argument("library", type=Path)
    args = parser.parse_args()
    if args.command == "draft":
        build_draft(args)
    elif args.command == "record-baseline":
        record_baseline(args)
    else:
        final_feed(args)


if __name__ == "__main__":
    main()
