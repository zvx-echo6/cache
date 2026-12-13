"""Summarize one Ask JSONL ledger. Uses only corpus labels and tool names."""
import argparse
import json
import math
import statistics
from collections import Counter
from pathlib import Path

REFERENCE_CODES = {"REF", "MED", "FIELD", "ENC", "RADIO", "ARM"}
TOOL_FAMILIES = {
    "search": "library", "read": "read", "nearby": "map", "locate": "map",
    "navigate": "map", "live_data": "live", "web_search": "web",
    "calculate": "calculation", "act": "action",
}
CODE_FAMILIES = {"MAP": "map", "LIVE": "live", "WEB": "web", "CALC": "calculation"}


def compare(row):
    codes = {s.strip() for s in row["needs"].split(",")}
    unknown = codes - REFERENCE_CODES - CODE_FAMILIES.keys() - {"OP"}
    if unknown:
        raise ValueError(f"Unknown needs codes: {unknown}")
    expected = {CODE_FAMILIES[c] for c in codes & CODE_FAMILIES.keys()}
    if codes & REFERENCE_CODES:
        expected.add("library")
    observed = {TOOL_FAMILIES.get(t, t) for t in row["tools"]}
    # read is a continuation of a numbered result. Its parent search/map/web
    # family already counts; a standalone invalid read needs its own mismatch.
    if "read" in observed and len(observed) > 1:
        observed.remove("read")
    if row["library_attempted"]:
        observed.add("library")
    return {"expected_families": sorted(expected), "observed_families": sorted(observed),
            "missing_families": sorted(expected - observed), "extra_families": sorted(observed - expected)}


def rate(hits, total):
    return {"hits": hits, "total": total, "percent": round(100 * hits / total, 1) if total else None}


def metrics(rows):
    elapsed = sorted(r["latency_ms"] for r in rows)
    families = [compare(r) for r in rows]
    return {
        "flag_match": rate(sum(r["label_match"] for r in rows), len(rows)),
        "exact_needs_family_set": rate(sum(f["observed_families"] == f["expected_families"]
                                           for f in families), len(rows)),
        "library_when_yes": rate(sum(r["library_attempted"] for r in rows if r["offline_answerable"] == "yes"),
                                 sum(r["offline_answerable"] == "yes" for r in rows)),
        "library_when_partly": rate(sum(r["library_attempted"] for r in rows if r["offline_answerable"] == "partly"),
                                    sum(r["offline_answerable"] == "partly" for r in rows)),
        "live_when_required": rate(sum(r["live_attempted"] for r in rows if r["live_required"]),
                                   sum(r["live_required"] for r in rows)),
        "avoided_unnecessary_live": rate(sum(not r["live_attempted"] for r in rows if not r["live_required"]),
                                         sum(not r["live_required"] for r in rows)),
        "latency_median_ms": statistics.median(elapsed) if elapsed else None,
        "latency_p95_ms": elapsed[math.ceil(.95 * len(elapsed)) - 1] if elapsed else None,
    }


def summarize(rows, manifest):
    ids = [r["id"] for r in rows]
    if len(ids) != len(set(ids)):
        raise ValueError("Duplicate ledger IDs")
    scored = [r for r in rows if r["status"] == "completed"]
    misses = []
    for r in scored:
        f = compare(r)
        if r["misses"] or f["missing_families"] or f["extra_families"]:
            misses.append({k: r[k] for k in ("id", "question_verbatim", "category", "tools", "misses", "needs")} | f)
    # Lead with violations of the two explicit flags, then number of family
    # differences. Preserve input order for ties. No language heuristics.
    misses.sort(key=lambda m: (-len(m["misses"]), -len(m["missing_families"]) - len(m["extra_families"])))
    return {
        "expected_rows": manifest["questions"], "recorded_rows": len(rows),
        "complete_ledger": len(rows) == manifest["questions"],
        "status": dict(Counter(r["status"] for r in rows)),
        "available_tools": [s["function"]["name"] for s in manifest["schemas"]],
        "overall": metrics(scored),
        "categories": {c: metrics([r for r in scored if r["category"] == c])
                       for c in sorted({r["category"] for r in rows})},
        "word_count": {label: metrics([r for r in scored if low <= len(r["question_verbatim"].split()) < high])
                       for label, low, high in [("1-5", 1, 6), ("6-15", 6, 16), ("16+", 16, math.inf)]},
        "fragment": {str(flag): metrics([r for r in scored if ("fragment" in r["flags"]) == flag])
                     for flag in [False, True]},
        "multiple_needs": {str(flag): metrics([r for r in scored if ("," in r["needs"]) == flag])
                           for flag in [False, True]},
        "most_common_sequences": Counter(" -> ".join(r["tools"]) or "(none)" for r in scored).most_common(10),
        "top_misses": misses[:20],
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ledger", type=Path)
    args = parser.parse_args()
    rows = [json.loads(line) for line in args.ledger.read_text().splitlines()]
    manifest = json.loads(Path(str(args.ledger) + ".manifest.json").read_text())
    print(json.dumps(summarize(rows, manifest), ensure_ascii=False, indent=2))
