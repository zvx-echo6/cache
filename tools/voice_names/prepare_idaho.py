#!/usr/bin/env python3
"""Construct the reviewed Idaho queue from dated OSM records and pinned Joe readings."""

import argparse
import gzip
import json
import unicodedata
from collections import Counter, defaultdict
from pathlib import Path

from generate import digest, valid_ipa
from spend import encode

EXPECTED = {"words": 25_073, "localities": 1_548, "phrases": 19_627}
APOSTROPHES = str.maketrans("‘’ʼ＇", "''''")


def name_key(value):
    # Rust's char::to_lowercase maps each character independently.
    value = unicodedata.normalize("NFC", value.translate(APOSTROPHES))
    return " ".join("".join(char.lower() for char in value).split())


class Context:
    def __init__(self):
        self.objects = set()
        self.kinds = defaultdict(set)
        self.coverage = set()
        self.labels = defaultdict(Counter)
        self.tags = []

    def add(self, row):
        scope = "road" if row["kind"] == "road" else "place"
        coverage = {(cell, scope) for cell in row["cells"]}
        if row["tag_key"]:
            ipa = row["tag_value"].strip()
            if (ipa.startswith("/") and ipa.endswith("/")) or (
                ipa.startswith("[") and ipa.endswith("]")
            ):
                ipa = ipa[1:-1].strip()
            self.tags.append((ipa, coverage))
            return
        obj = (row["osm_type"], row["id"])
        self.objects.add(obj)
        self.kinds[row["kind"]].add(obj)
        self.coverage.update(coverage)
        self.labels[row["kind"]][row["label"]] += 1

    def item(self, key, unit, joe):
        locality = unit == "phrase" and "place" in self.kinds
        ranked_kinds = sorted(self.kinds, key=lambda category: (-len(self.kinds[category]), category))
        kind = "place" if locality else ranked_kinds[0]
        labels = sorted(self.labels[kind], key=lambda label: (-self.labels[kind][label], label))
        examples = [
            min(self.labels[other], key=lambda label: (-self.labels[other][label], label))
            for other in ranked_kinds if other != kind
        ] + labels[1:4]
        # Keep Joe's stress, length and spaces. Multiple clauses, punctuation,
        # missing phonemes and empty readings require review before replacement.
        baseline = joe["baseline"]
        phones = baseline["phones"]
        ipa = "".join(phones[0]) if len(phones) == 1 and not baseline["missing"] else None
        item = {
            "id": ("w" if unit == "word" else "n") + digest(key.encode())[:20],
            "key": key, "unit": unit, "target": joe["label"], "label": labels[0],
            "kind": kind, "locality": locality, "admin": ["US", "Idaho"],
            "frequency": len(self.objects),
            "examples": [example for example in dict.fromkeys(examples) if example != labels[0]][:3],
            "baseline": ipa if valid_ipa(ipa) else None, "coverage": sorted(self.coverage),
        }
        if self.tags:
            tagged = {value for value, _ in self.tags}
            if len(tagged) == 1 and valid_ipa(next(iter(tagged))):
                item["map_ipa"] = next(iter(tagged))
            else:
                item["map_conflict"] = True
            item["map_coverage"] = sorted(set().union(*(cells for _, cells in self.tags)))
        return item


def prepare(records, joe_baseline):
    words = defaultdict(Context)
    names = defaultdict(Context)
    for line in records:
        row = json.loads(line)
        names[row["label_key"]].add(row)
        if not row["tag_key"]:
            for key in {name_key(word) for word in row["label"].split()}:
                words[key].add(row)
    if set(words) != set(joe_baseline["words"]):
        raise ValueError("extract and Joe word keys differ; cannot pair the queue")
    queue = [
        context.item(key, "word", joe_baseline["words"][key])
        for key, context in sorted(words.items())
    ]
    phrases = [
        context.item(
            key, "phrase", joe_baseline["phrases" if " " in key else "words"][key]
        )
        for key, context in sorted(names.items())
        if context.objects and ("place" in context.kinds or (" " in key and len(context.objects) >= 2))
    ]
    counts = {
        "words": len(queue), "localities": sum(row["locality"] for row in phrases),
        "phrases": len(phrases),
    }
    if counts != EXPECTED:
        raise ValueError(f"queue differs from the reviewed Idaho counts: {counts}")
    return queue + phrases, counts


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("records", type=Path)
    parser.add_argument("joe_baseline", type=Path)
    parser.add_argument("items", type=Path)
    args = parser.parse_args()
    with gzip.open(args.joe_baseline, "rt", encoding="utf-8") as baseline:
        joe = json.load(baseline)
    with args.records.open(encoding="utf-8") as records:
        items, counts = prepare(records, joe)
    args.items.write_text(encode(items) + "\n", encoding="utf-8")
    counts.update(
        total=len(items), with_map_tags=sum("map_coverage" in row for row in items),
        without_comparable_baseline=sum(row["baseline"] is None for row in items),
        items_sha256=digest(args.items.read_bytes()),
    )
    print(encode(counts))


if __name__ == "__main__":
    main()
