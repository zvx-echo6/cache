#!/usr/bin/env python3
"""Choose and verify a blind Joe listen set from the verified Idaho pack."""

import argparse
import gzip
import hashlib
import html
import json
import random
import re
import wave
from collections import Counter, defaultdict
from pathlib import Path
from struct import iter_unpack

from idaho_results import read_jsonl
from ipa import canonical
from prepare_idaho import name_key

SEED = 20261216
QUOTAS = {"locality": 15, "road": 15, "poi": 5, "natural": 5}
HARD_NAMES = {
    "shoshone": ("shoshone", "shoshone falls road"),
    "elmira": ("elmira",),
    "oneida": ("oneida",),
    "pocatello": ("pocatello",),
    "coeur d'alene": ("coeur d'alene",),
    "boise": ("boise",),
    "kuna": ("kuna",),
    "ririe": ("ririe",),
    "payette": ("payette",),
    "keogh": ("keogh",),
}


def save(path, data):
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def stable(*fields):
    return hashlib.sha256(json.dumps([SEED, *fields]).encode()).digest()


def band(count):
    if count == 1:
        return "one"
    return "two-to-four" if count <= 4 else "five-plus"


def utf16(text):
    return len(text.encode("utf-16-le")) // 2


def pack_rows(evidence):
    verification = json.loads((evidence / "pack-verification.json").read_bytes())
    coverage = set(json.loads((evidence / "coverage-cells.json").read_bytes()))
    objects = evidence / "pack/voice-names/objects"
    result = {}
    for row in verification["shards"]:
        assert row["cell"] in coverage
        with gzip.open(objects / row["file"], "rt", encoding="utf-8") as stream:
            shard = json.load(stream)
        assert shard["cell"] == row["cell"] and len(shard["rows"]) == row["rows"]
        for scope, key, ipa, source in shard["rows"]:
            result[(shard["cell"], scope, key)] = (ipa, source)
    assert len(result) == verification["rows"]
    return result


def prepare(run, records, evidence):
    items = {row["id"]: row for row in json.loads((run / "idaho-items.json").read_bytes())}
    keys = json.loads((evidence / "device-keys.json").read_bytes())
    packed = pack_rows(evidence)
    expansions = defaultdict(set)
    input_rows = 0
    for row in read_jsonl(evidence / "packer-input.jsonl"):
        expansions[(row["cell"], row["scope"], keys[row["key"]]["key"])].add(row["ipa"])
        input_rows += 1
    conflicts = {key: sorted(variations) for key, variations in expansions.items() if key not in packed}
    assert all(len(variants) > 1 for variants in conflicts.values())
    assert set(packed).issubset(expansions)
    save(evidence / "pack-conflicts.json", [
        {"cell": cell, "scope": scope, "key": key, "ipas": variants}
        for (cell, scope, key), variants in sorted(conflicts.items())
    ])
    useful = {}
    paid_changed = set()
    by_key = defaultdict(list)
    for row in read_jsonl(evidence / "joe-decisions.jsonl"):
        if row["status"] != "candidate" or row["baseline"] is None:
            continue
        if canonical(row["ipa"]) == canonical(row["baseline"]):
            continue
        item = items[row["id"]]
        paid_changed.add(row["id"])
        device_key = keys[row["key"]]["key"]
        coverage = {tuple(pair) for pair in row["coverage"]
                    if packed.get((*pair, device_key)) == (row["ipa"], row["source"])}
        if coverage:
            useful[row["id"]] = (row, item, coverage)
            by_key[(row["unit"], row["key"])].append(row["id"])

    # Use witnesses from the same OSM snapshot as the feed. Each witness
    # identifies the cell/scope of the installed entry and the literal UTF-16 span.
    witnesses = defaultdict(dict)
    for record in read_jsonl(records):
        if record["tag_key"]:
            continue
        label = record["label"]
        kind = record["kind"]
        scope = "road" if kind == "road" else "place"
        tokens = [
            ("word", name_key(match[0]), match.start(), match.end())
            for match in re.finditer(r"\S+", label)
        ]
        for unit, key, begin, end in [("phrase", record["label_key"], 0, len(label)), *tokens]:
            for item_id in by_key.get((unit, key), ()):
                decision, item, coverage = useful[item_id]
                cell = next((cell for cell in record["cells"] if (cell, scope) in coverage), None)
                if cell is None:
                    continue
                full = begin == 0 and end == len(label)
                category = ("locality" if full else "other") if kind == "place" else kind
                prefix = "Turn right onto " if kind == "road" else "Arriving at "
                prompt = prefix + label + "."
                rank = (not full, kind != item["kind"], len(label), stable(label, cell, begin))
                identifier = hashlib.sha256(encode_witness(item_id, cell, label, begin, end)).hexdigest()[:24]
                row = {
                    "probe_id": identifier, "id": item_id, "key": key, "unit": unit,
                    "category": category, "frequency": item["frequency"], "band": band(item["frequency"]),
                    "name": label, "span": label[begin:end], "prompt": prompt,
                    "start16": utf16(prefix + label[:begin]), "end16": utf16(prefix + label[:end]),
                    "baseline": decision["baseline"], "ipa": decision["ipa"],
                    "cell": cell, "scope": scope, "full": full,
                    "osm_type": record["osm_type"], "osm_id": record["id"],
                }
                # A few contextual alternatives let the real probe reject a
                # name span without losing the whole candidate for listening.
                group = witnesses[(item_id, category)]
                group[identifier] = (rank, row)
                if len(group) > 3:
                    del group[max(group, key=lambda probe: group[probe][0])]
    candidates = [row for group in witnesses.values() for _, row in group.values()]
    candidates.sort(key=lambda row: row["probe_id"])
    save(evidence / "listen-probe-input.json", candidates)
    metadata = {
        "paid_canonical_changes": len(paid_changed),
        "packed_changed_items": len(useful),
        "paid_changes_omitted_from_all_packed_scopes": sorted(paid_changed - useful.keys()),
        "expanded_input_rows": input_rows,
        "duplicate_input_rows": input_rows - sum(len(rows) for rows in expansions.values()),
        "conflicting_cell_scope_keys": len(conflicts),
        "probe_input_witnesses": len(candidates),
        "probe_input_distinct_items": len({row["id"] for row in candidates}),
        "hard_names": {
            name: {
                "paid_exact_change": any(row["key"] == name and row["id"] in paid_changed for row in items.values()),
                "packed_alternatives": sorted({row["key"] for row, _, _ in useful.values() if row["key"] in keys}),
            }
            for name, keys in HARD_NAMES.items()
        },
    }
    save(evidence / "listen-inventory.json", metadata)
    print(json.dumps(metadata, ensure_ascii=False))


def encode_witness(item_id, cell, label, begin, end):
    return json.dumps([item_id, cell, label, begin, end], ensure_ascii=False).encode()


def choose(evidence, previous_key=None):
    metadata = json.loads((evidence / "listen-inventory.json").read_bytes())
    candidates = json.loads((evidence / "listen-probe-input.json").read_bytes())
    probes = {row["probe_id"]: row for row in read_jsonl(evidence / "listen-probe-output.jsonl")}
    assert set(probes) == {row["probe_id"] for row in candidates}
    outcome = defaultdict(set)
    ready = []
    for row in candidates:
        probe = probes[row["probe_id"]]
        if probe["missing"]:
            status = "unmapped_phone"
        elif probe["plain"] == probe["named"]:
            status = "unchanged_after_splice"
        elif canonical(probe["plain"]) == canonical(probe["named"]):
            status = "representation_only_after_splice"
        else:
            status = "changed"
            ready.append(row | {"plain_phones": probe["plain"], "named_phones": probe["named"]})
        outcome[status].add(row["id"])

    chosen = []
    seen_names = set()
    seen_keys = set()
    counts = Counter()

    def add(row):
        if name_key(row["name"]) in seen_names or row["key"] in seen_keys:
            return False
        if counts[row["category"]] == QUOTAS[row["category"]]:
            return False
        chosen.append(row)
        counts[row["category"]] += 1
        seen_names.add(name_key(row["name"]))
        seen_keys.add(row["key"])
        return True

    previous = {}
    if previous_key is not None:
        old = json.loads(previous_key.read_bytes())
        assert old["seed"] == SEED
        previous = {row["probe_id"]: row for row in old["pairs"]}
        ready_by_id = {row["probe_id"]: row for row in ready}
        for probe_id, old_row in previous.items():
            if probe_id in ready_by_id:
                row = ready_by_id[probe_id]
                if row["category"] == old_row["category"]:
                    add(row)

    for hard, allowed in HARD_NAMES.items():
        options = sorted(
            (row for row in ready if row["key"] in allowed and row["category"] in QUOTAS),
            key=lambda row: (allowed.index(row["key"]), row["category"] != "locality", not row["full"],
                             row["unit"] != "phrase", stable("anchor", row["probe_id"])),
        )
        for row in options:
            if row in chosen or add(row):
                metadata["hard_names"][hard]["selected"] = row["name"]
                break

    for category, quota in QUOTAS.items():
        rows = sorted((row for row in ready if row["category"] == category),
                      key=lambda row: (not row["full"], stable("listen", row["probe_id"])))
        while counts[category] < quota:
            bands = Counter(row["band"] for row in chosen if row["category"] == category)
            available = sorted(rows, key=lambda row: bands[row["band"]])
            if not any(add(row) for row in available):
                raise RuntimeError(f"only {counts[category]} verified changes for {category} of {quota}")

    rng = random.Random(SEED)
    preserved = {}
    replacements = []
    unchanged_phones = 0
    for row in chosen:
        old_row = previous.get(row["probe_id"])
        if old_row is None:
            replacements.append(row)
            continue
        row.update(number=old_row["number"], a_is_named=old_row["a_is_named"])
        preserved[row["number"]] = row
        unchanged_phones += all(row[field] == old_row[field] for field in ("plain_phones", "named_phones"))
    rng.shuffle(replacements)
    retained_a = sum(row["a_is_named"] for row in preserved.values())
    named_first = [True] * (20 - retained_a) + [False] * (20 - (len(preserved) - retained_a))
    rng.shuffle(named_first)
    open_numbers = (number for number in range(1, 41) if number not in preserved)
    for number, row, a_is_named in zip(open_numbers, replacements, named_first, strict=True):
        row.update(number=number, a_is_named=a_is_named)
    chosen.sort(key=lambda row: row["number"])
    assert len(chosen) == 40
    save(evidence / "listen-key.json", {"seed": SEED, "pairs": chosen})
    metadata.update({
        "probe_distinct_items_with_a_change": len(outcome["changed"]),
        "probe_other_distinct_items_exclusive": {
            name: len(keys - outcome["changed"])
            for name, keys in sorted(outcome.items()) if name != "changed"
        },
        "listen_pair_counts": counts,
        "retained_pair_slots_and_sides": len(preserved),
        "retained_pairs_with_unchanged_phones": unchanged_phones,
        "listen_by_frequency": {
            category: dict(Counter(row["band"] for row in chosen if row["category"] == category))
            for category in QUOTAS
        },
    })
    save(evidence / "listen-inventory.json", metadata)
    print(json.dumps(metadata, ensure_ascii=False))


def finish(evidence, audio, page):
    key = json.loads((evidence / "listen-key.json").read_bytes())
    expected = set()
    qc = []
    rows = []
    for row in key["pairs"]:
        number = row["number"]
        files = []
        checksums = set()
        for side in "AB":
            name = f"{number:02d}-{side}.wav"
            path = audio / name
            expected.add(name)
            payload = path.read_bytes()
            sha = hashlib.sha256(payload).hexdigest()
            checksums.add(sha)
            with wave.open(str(path), "rb") as wav:
                assert (wav.getnchannels(), wav.getsampwidth(), wav.getframerate()) == (1, 2, 22050)
                frames = wav.getnframes()
                samples = [entry[0] for entry in iter_unpack("<h", wav.readframes(frames))]
            assert frames == len(samples) and frames > 0
            peak = max(map(abs, samples))
            assert 100 < peak < 32767
            qc.append({"file": name, "frames": frames, "peak": peak, "bytes": len(payload), "sha256": sha})
            files.append(f'<td><span>{side}</span><br><audio controls preload="none" '
                         f'aria-label="Pair {number} {side}" src="Audio/{name}"></audio></td>')
        assert len(checksums) == 2
        rows.append(f"<tr><th scope=\"row\">{number}</th><td>{html.escape(row['name'])}</td>{''.join(files)}</tr>")
    assert len(rows) == 40 and {p.name for p in audio.iterdir()} == expected
    save(evidence / "listen-audio-verification.json", qc)
    page.write_text(
        '<!doctype html>\n<html lang="en"><meta charset="utf-8">'
        '<meta name="viewport" content="width=device-width,initial-scale=1">'
        '<title>Idaho voice names listening</title>\n'
        '<style>body{font:16px system-ui;margin:1rem}table{border-collapse:collapse}'
        'th,td{padding:.5rem;text-align:left;border-bottom:1px solid #ddd}audio{width:13rem}</style>\n'
        '<table aria-label="Idaho voice names listening"><thead><tr><th scope="col">#</th>'
        '<th scope="col">Name</th><th scope="col">A</th><th scope="col">B</th></tr></thead><tbody>\n'
        + "\n".join(rows) + "\n</tbody></table></html>\n", encoding="utf-8",
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for command, fields in {
        "prepare": ("run", "records", "evidence"),
        "choose": ("evidence",),
        "finish": ("evidence", "audio", "page"),
    }.items():
        sub = commands.add_parser(command)
        for field in fields:
            sub.add_argument(field, type=Path)
        if command == "choose":
            sub.add_argument("--previous-key", type=Path)
    args = vars(parser.parse_args())
    command = args.pop("command")
    {"prepare": prepare, "choose": choose, "finish": finish}[command](**args)


if __name__ == "__main__":
    main()
