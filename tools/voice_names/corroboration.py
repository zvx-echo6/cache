"""Offline evidence for held voice-name decisions."""

import re
from collections import defaultdict
from urllib.parse import urlencode

from generate import strict_json, valid_ipa
from ipa import canonical, corroboration_phones, to_joe
from prepare_idaho import name_key

COMPARISON = "broad-us-segments-v1"
WIKI_HOSTS = {"wikipedia": "en.wikipedia.org", "wiktionary": "en.wiktionary.org"}


def wiki_reference(record):
    title, revision, licence = (record[field] for field in ("page_title", "revision_id", "licence"))
    if (not isinstance(title, str) or not title.strip()
            or type(revision) is not int or revision < 1
            or not isinstance(licence, str) or not licence.strip()):
        raise ValueError("published evidence needs a page title, revision ID and licence")
    url = f"https://{WIKI_HOSTS[record['source']]}/w/index.php"
    return {
        "page_title": title, "revision_id": revision, "licence": licence,
        "revision_url": url + "?" + urlencode({"title": title, "oldid": revision}),
        "history_url": url + "?" + urlencode({"title": title, "action": "history"}),
    }


def source_record(record):
    ipa = record["ipa"]
    if not isinstance(ipa, str):
        raise ValueError("invalid corroborating IPA")
    phones = to_joe(ipa).strip("/[]").replace(".", "").replace("‿", "")
    if not valid_ipa(" ".join(phones.split())) or not any(corroboration_phones(ipa)):
        raise ValueError("invalid corroborating IPA")
    source = {"kind": record["source"], "ipa": ipa}
    if source["kind"] in WIKI_HOSTS:
        source.update(wiki_reference(record))
    elif source["kind"] == "tie_breaker":
        provider, model, record_id = (record[field] for field in ("provider", "model", "record_id"))
        if (not isinstance(provider, str) or not re.fullmatch(r"[a-z][a-z0-9-]*", provider)
                or provider.replace("-", "") == "openai"
                or not all(isinstance(val, str) and val.strip() for val in (model, record_id))):
            raise ValueError("tie-breaker evidence needs a different provider, model and record ID")
        source.update(provider=provider, model=model, record_id=record_id)
        for field in ("batch_id", "custom_id", "choice", "choice_mapping", "judge_choice",
                      "language_flags", "language_by_country"):
            if field in record:
                source[field] = record[field]
    else:
        raise ValueError("unrecognized corroboration source")
    return source


def load(path, items_sha256, ledger_sha256):
    document = strict_json(path.read_text(encoding="utf-8"))
    for field, expected in (("items_sha256", items_sha256), ("ledger_sha256", ledger_sha256)):
        if document[field] != expected:
            raise ValueError(f"corroboration input has a different {field}")
    if not isinstance(document["records"], list):
        raise ValueError("corroboration records must be a list")
    return document["records"]


def apply(original, items, verdicts, records, coverage_cells):
    """Return pack decisions and their additional evidence without mutating replay."""
    by_item = defaultdict(dict)
    occupied = set()
    protected = defaultdict(set)
    for decision in original:
        if "ipa" in decision:
            for cell, scope in decision["coverage"]:
                for kind in ("road", "place") if scope == "both" else (scope,):
                    occupied.add((cell, kind, decision["key"]))
        item = items[decision["id"]]
        for cell, scope in item.get("map_coverage", ()):
            for kind in ("road", "place") if scope == "both" else (scope,):
                protected[cell, kind].add(item["key"])

    for record in records:
        item = items[record["id"]]
        if name_key(record["key"]) != item["key"]:
            raise ValueError(f"corroboration key differs from the archived key for {item['id']}")
        scope_pairs = record["coverage"]
        if not isinstance(scope_pairs, list) or not scope_pairs:
            raise ValueError("corroboration needs explicit cell and scope coverage")
        source = source_record(record)
        for pair in scope_pairs:
            if (not isinstance(pair, list) or len(pair) != 2 or type(pair[0]) is not int
                    or pair[1] not in ("road", "place") or pair not in item["coverage"]):
                raise ValueError(f"corroboration coverage is outside the archived item {item['id']}")
            sources = by_item[item["id"]].setdefault(tuple(pair), [])
            if source not in sources:
                sources.append(source)

    proposed = []
    material = []
    pack_ipas = defaultdict(set)
    for decision in original:
        item_id, key = decision["id"], decision["key"]
        verdict = verdicts.get(item_id)
        # Baseline, abstentions, OSM decisions and existing blind agreement keep
        # their original status. A held choice must point to a usable blind read.
        can_promote = (decision["status"] == "keep_joe" and verdict and verdict["reader"]
                       and canonical(verdict["ipa"]) != canonical(decision["baseline"]))
        reference = verdict["ipa"] if can_promote else decision.get("ipa", decision["baseline"])
        if reference is None:
            continue
        phones = corroboration_phones(reference)
        for (cell, scope), sources in sorted(by_item.get(item_id, {}).items()):
            identity = {"id": item_id, "key": key, "cell": cell, "scope": scope}
            agreeing = [source for source in sources if corroboration_phones(source["ipa"]) == phones]
            disagreeing = [source for source in sources if source not in agreeing]
            if disagreeing:
                material.append(identity | {"reference_ipa": reference, "sources": disagreeing,
                                            "verdict": verdict})
            guards = protected.get((cell, scope), ())
            if (not can_promote or not agreeing or disagreeing or cell not in coverage_cells
                    or (cell, scope, key) in occupied or key in guards
                    or (decision["unit"] == "word" and any(key in name for name in guards))):
                continue
            ipa = to_joe(reference)
            if not valid_ipa(ipa):
                raise ValueError(f"corroborated choice cannot be stored for {item_id}")
            pack_ipas[cell, scope, key].add(ipa)
            proposed.append(identity | {"ipa": ipa, "previous_ipa": decision["baseline"],
                                         "verdict": verdict, "sources": [verdict["reader"], *agreeing]})

    stored = []
    coverage = defaultdict(list)
    for row in proposed:
        cell, scope, key = row["cell"], row["scope"], row["key"]
        if len(pack_ipas[cell, scope, key]) > 1:
            raise ValueError(f"conflicting corroborated readings for {key} in {cell}/{scope}")
        coverage[row["id"]].append([cell, scope])
        stored.append(row)
    reviewed = [
        row | {"status": "candidate", "ipa": to_joe(verdicts[row["id"]]["ipa"]),
               "source": "model", "coverage": coverage[row["id"]]}
        if row["id"] in coverage else row for row in original
    ]
    return reviewed, {"comparison": COMPARISON, "stored": stored, "material_differences": material}
