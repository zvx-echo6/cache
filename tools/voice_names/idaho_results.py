#!/usr/bin/env python3
"""Audit a completed voice-names ledger and create the cell packer input."""

import argparse
import json
import unicodedata
from collections import Counter, defaultdict
from pathlib import Path
from unittest.mock import patch

import pipeline
from generate import digest, request_body, strict_json, valid_ipa, validate
from ipa import canonical
from pipeline import decisions, judge_candidates, reading, results_for
from prepare_idaho import name_key
from spend import Ledger, encode, priced_usage, usd


def read_jsonl(path):
    with path.open(encoding="utf-8") as stream:
        yield from map(json.loads, stream)


def money_rows(totals):
    return {name: dict(stats) | {
        "actual_usd": usd(stats["actual_nusd"]),
        "unreceipted_usd": usd(stats["unreceipted_nusd"]),
        "accounted_usd": usd(stats["actual_nusd"] + stats["unreceipted_nusd"]),
    } for name, stats in sorted(totals.items())}


def count_receipt(totals, receipt):
    totals["attempts"] += 1
    if receipt is None:
        return
    totals["receipts"] += 1
    usage = receipt["usage"]
    if usage is not None:
        totals["actual_nusd"] += usage["cost_nusd"]
        for field in ("input_tokens", "cached_input_tokens", "output_tokens", "reasoning_tokens"):
            totals[field] += usage[field]


def malformed(raw, expected_ids, accepted_ids):
    """Explain data that the live transport rejected from a paid receipt."""
    if not isinstance(raw, dict):
        return {"malformed response envelope": len(expected_ids)}
    if raw.get("status") != "completed":
        details = raw.get("incomplete_details") or {}
        return {details.get("reason", raw.get("body_error", "response not completed")): len(expected_ids)}
    content = [
        part for msg in raw.get("output", []) if msg.get("type") == "message"
        for part in msg.get("content", [])
    ]
    if any(part.get("type") == "refusal" for part in content):
        return {"refusal": len(expected_ids)}
    try:
        part, = content
        obj = strict_json(part["text"])
        items = obj["items"]
        if not isinstance(items, list):
            raise ValueError("items is not an array")
    except (KeyError, TypeError, ValueError):
        return {"malformed structured output": len(expected_ids)}
    by_id = defaultdict(list)
    for item in items:
        if isinstance(item, dict) and isinstance(item.get("id"), str):
            by_id[item["id"]].append(item)
    if set(by_id) - expected_ids:
        return {"foreign ID caused batch rejection": len(expected_ids)}

    counts = Counter()
    for item_id in expected_ids - accepted_ids:
        matching = by_id[item_id]
        if len(matching) != 1:
            counts["repeated ID" if matching else "missing ID"] += 1
            continue
        try:
            validate({"items": matching}, [item_id])
        except ValueError as error:
            counts[str(error)] += 1
        else:
            counts["other structured output validation"] += 1
    return dict(counts)


def summarize_attempts(ledger):
    by_stage = defaultdict(Counter)
    by_model = defaultdict(Counter)
    attempted_ids = defaultdict(set)
    invalid = []
    unreceipted = []
    for number, attempt in sorted(ledger.attempts.items()):
        stage = attempt["stage"]
        attempted_ids[stage].update(attempt["ids"])
        receipt = attempt.get("response")
        usage = receipt and receipt["usage"]
        # Prices come from the resolved model for receipts. A hold can only
        # be attributed to the requested model, encoded in the stage.
        model = usage["model"] if usage else {
            "luna": "gpt-6-luna", "sol": "gpt-6.2-sol", "judge": "gpt-6.2-sol",
        }[stage.split("/")[-1]]
        for total in (by_stage[stage], by_model[model]):
            count_receipt(total, receipt)
            if usage is None:
                total["unreceipted_nusd"] += attempt["reserve_nusd"]
        if usage is None:
            unreceipted.append({
                "attempt": number, "stage": stage, "job": attempt["job"],
                "items": len(attempt["ids"]), "reservation_nusd": attempt["reserve_nusd"],
                "reservation_usd": usd(attempt["reserve_nusd"]),
                "http_status": receipt and receipt["http_status"],
                "has_receipt": receipt is not None,
                "later_attempts_with_usage": [
                    row["attempt"] for row in ledger.jobs[attempt["job"]]
                    if row["attempt"] > number and (row.get("response") or {}).get("usage")
                ],
            })
        else:
            assert priced_usage(receipt["raw"]) == usage
            assert receipt["charged_nusd"] == usage["cost_nusd"]
        if receipt is not None and len(receipt["results"]) != len(attempt["ids"]):
            accepted_ids = {row["id"] for row in receipt["results"]}
            invalid.append({
                "attempt": number, "stage": stage, "http_status": receipt["http_status"],
                "rejected": len(attempt["ids"]) - len(accepted_ids),
                "reasons": malformed(receipt["raw"], set(attempt["ids"]), accepted_ids),
            })
    by_stage_counts = {}
    for stage, ids in attempted_ids.items():
        responses = results_for(ledger, stage)
        counts = Counter(requested=len(ids), valid=len(responses), without_valid=len(ids - responses.keys()))
        for result in responses.values():
            if "choice" in result:
                counts["abstained" if result["choice"] is None else "chose_candidate"] += 1
            else:
                counts[result["decision"]] += 1
                counts["context_dependent"] += bool(result["context_dependent"])
                counts["usable_read"] += reading(result) is not None
        by_stage_counts[stage] = dict(counts)
    return money_rows(by_stage), money_rows(by_model), by_stage_counts, invalid, unreceipted


def judge_outcomes(ledger, items, output_per_item):
    outcomes = {}
    for prefix in ("cal", "full"):
        stage = prefix + "/judge"
        luna = results_for(ledger, prefix + "/luna")
        sol = results_for(ledger, prefix + "/sol")
        judgments = results_for(ledger, stage)
        # The paid calibration ran before canonical comparison was introduced.
        compare = canonical if prefix == "full" else lambda ipa: (
            unicodedata.normalize("NFD", ipa) if ipa is not None else None
        )
        with patch.object(pipeline, "canonical", compare):
            choices = {item_id: judge_candidates(items[item_id], luna.get(item_id), sol.get(item_id))
                       for item_id in judgments}
        counts = Counter()
        for attempt in ledger.attempts.values():
            if attempt["stage"] != stage:
                continue
            batch = [items[item_id] for item_id in attempt["ids"]]
            body = request_body("gpt-6.2-sol", batch, output_per_item, choices)
            assert attempt["job"] in {
                digest(encode([stage, variant, digest(body)]).encode())
                for variant in ("initial", "repair")
            }, f"could not reconstruct judge request {attempt['attempt']}"
        for item_id, result in judgments.items():
            choice = result["choice"]
            if choice is None:
                counts["abstain"] += 1
                continue
            selected = compare(choices[item_id][choice])
            if selected == compare(items[item_id]["baseline"]):
                counts["joe"] += 1
            elif selected == compare(reading(luna.get(item_id))):
                counts["luna"] += 1
            elif selected == compare(reading(sol.get(item_id))):
                counts["sol"] += 1
            else:
                raise ValueError(f"judge choice was not a supplied reading for {item_id}")
        outcomes[stage] = dict(counts)
    return outcomes


def packer_input(paid_decisions, items, path, coverage_cells):
    by_kind = defaultdict(Counter)
    by_unit = defaultdict(Counter)
    all_counts = Counter()
    skipped = []
    rows = 0
    outside_rows = 0
    with path.open("w", encoding="utf-8") as stream:
        for decision in paid_decisions:
            item = items[decision["id"]]
            unit = "locality" if item.get("locality") else item["unit"]
            status = decision["status"]
            for counter in (by_kind[item["kind"]], by_unit[unit], all_counts):
                counter[status] += 1
                if status in ("candidate", "protected"):
                    counter[decision["source"]] += 1
                    counter["canonical_change"] += (
                        item["baseline"] is not None and canonical(decision["ipa"]) != canonical(item["baseline"])
                    )
            if status not in ("candidate", "protected"):
                continue
            key = name_key(decision["key"])
            if (len(key.encode()) > 256 or not any(char.isalnum() for char in key)
                    or any(unicodedata.category(char) == "Cc" for char in key)):
                skipped.append({"id": item["id"], "key": key, "reason": "device key limit"})
                continue
            if not valid_ipa(decision["ipa"]):
                skipped.append({"id": item["id"], "key": key, "reason": "Joe symbol or IPA length limit"})
                continue
            for cell, scope in decision["coverage"]:
                if cell not in coverage_cells:
                    outside_rows += 1
                    continue
                row = {"cell": cell, "scope": scope, "key": key, "ipa": decision["ipa"], "source": decision["source"]}
                stream.write(encode(row) + "\n")
                rows += 1
    return {"total": all_counts, "by_feature": dict(by_kind), "by_unit": dict(by_unit),
            "pack_inputs": rows, "outside_coverage_inputs": outside_rows,
            "coverage_cells": len(coverage_cells), "unpackable": skipped}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("coverage_cells", type=Path)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    feed = (args.run / "idaho-items.json").read_bytes()
    items = {item["id"]: item for item in json.loads(feed)}
    events = read_jsonl(args.run / "ledger.jsonl")
    header = next(events)["contract"]
    assert header["items_sha256"] == digest(feed)
    # Use the ledger's accounting logic on a read-only stream. Never open an
    # append handle to the finished paid ledger.
    ledger = Ledger(args.run / "ledger.jsonl", header, 30_000_000_000)
    for event in events:
        ledger.apply(event)
    assert ledger.notes["complete"]["attempts"] == len(ledger.attempts)
    assert ledger.notes["complete"]["actual_usd"] == usd(ledger.actual)
    assert ledger.notes["complete"]["accounted_usd"] == usd(ledger.spent)
    paid_decisions = list(read_jsonl(args.run / "decisions.jsonl"))
    assert paid_decisions == list(decisions(ledger, list(items.values())))
    stage, models, outcomes, invalid, holds = summarize_attempts(ledger)
    summary = {
        "decisions": packer_input(paid_decisions, items, args.output / "packer-input.jsonl",
                                  set(json.loads(args.coverage_cells.read_bytes()))),
        "spent": ledger.summary(),
        "money_by_stage": stage, "money_by_model": models, "reply_counts": outcomes,
        "invalid_receipts": invalid, "unreceipted_attempts": holds,
        "judge_choices": judge_outcomes(ledger, items, header["max_output_per_item"]),
    }
    assert sum(hold["reservation_nusd"] for hold in holds) == ledger.spent - ledger.actual
    (args.output / "paid-summary.json").write_text(json.dumps(summary, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps({key: val for key, val in summary.items() if key != "invalid_receipts"},
                     ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
