#!/usr/bin/env python3
"""Audit a completed voice-names ledger and create the cell packer input."""

import argparse
import json
import subprocess
import unicodedata
from collections import Counter, defaultdict
from pathlib import Path
from unittest.mock import patch

import pipeline
import corroboration
import published
from generate import SOL, digest, request_body, strict_json, valid_ipa, validate
from ipa import canonical, to_joe
from pipeline import decisions, judge_candidates, reading, results_for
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
    verdicts = {}
    readers = {}
    for number, attempt in ledger.attempts.items():
        stage = attempt["stage"]
        role = stage.split("/")[-1]
        response = attempt.get("response")
        if role in ("luna", "sol") and response and not response["accounting_stop"]:
            for result in response["results"]:
                readers[stage, result["id"]] = {
                    "kind": "blind_model", "role": role, "provider": "openai",
                    "model": response["usage"]["model"], "stage": stage,
                    "attempt": number, "ipa": reading(result),
                }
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
            body = request_body(SOL, batch, output_per_item, choices)
            assert attempt["job"] in {
                digest(encode([stage, variant, digest(body)]).encode())
                for variant in ("initial", "repair")
            }, f"could not reconstruct judge request {attempt['attempt']}"
        for item_id, result in judgments.items():
            choice = result["choice"]
            verdict = {"stage": stage, "choice": choice, "ipa": None, "reader": None}
            verdicts[item_id] = verdict
            if choice is None:
                counts["abstain"] += 1
                continue
            verdict["ipa"] = choices[item_id][choice]
            selected = compare(verdict["ipa"])
            if selected == compare(items[item_id]["baseline"]):
                counts["joe"] += 1
            else:
                for role, replies in (("luna", luna), ("sol", sol)):
                    if selected == compare(reading(replies.get(item_id))):
                        verdict["reader"] = readers[prefix + "/" + role, item_id]
                        counts[role] += 1
                        break
                else:
                    raise ValueError(f"judge choice was not a supplied reading for {item_id}")
        outcomes[stage] = dict(counts)
    return outcomes, verdicts


def device_keys(decision_rows, packer, published_rows=()):
    names = sorted({row["key"] for row in decision_rows if "ipa" in row}
                   | {row["key"] for row in published_rows})
    result = subprocess.run([str(packer), "keys"], input=encode(names),
                            encoding="utf-8", capture_output=True, check=True)
    return dict(zip(names, json.loads(result.stdout), strict=True))


def packer_input(decision_rows, items, path, coverage_cells, keys, published_rows=()):
    by_kind = defaultdict(Counter)
    by_unit = defaultdict(Counter)
    all_counts = Counter()
    skipped = []
    rows = 0
    outside_rows = 0
    published_slots = {(row["cell"], row["scope"], row["key"]): row for row in published_rows}
    with path.open("w", encoding="utf-8") as stream:
        for decision in decision_rows:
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
            device = keys[decision["key"]]
            key = device["key"]
            if not device["valid"]:
                skipped.append({"id": item["id"], "key": key, "key_bytes": device["bytes"],
                                "reason": "invalid device key"})
                continue
            if not valid_ipa(decision["ipa"]):
                skipped.append({"id": item["id"], "key": key, "reason": "Joe symbol or IPA length limit"})
                continue
            for cell, scope in decision["coverage"]:
                if cell not in coverage_cells:
                    outside_rows += 1
                    continue
                if (cell, scope, key) in published_slots:
                    continue
                row = {"cell": cell, "scope": scope, "key": decision["key"],
                       "ipa": decision["ipa"], "source": decision["source"]}
                stream.write(encode(row) + "\n")
                rows += 1
        for (cell, scope, key), published_row in published_slots.items():
            device = keys[key]
            if not device["valid"] or device["key"] != key:
                raise ValueError(f"invalid exact device key for published reading {published_row['id']}")
            # Keep the shard wire format. Full source attribution travels in
            # the companion manifest instead of the generated row's type.
            stream.write(encode({"cell": cell, "scope": scope, "key": key,
                                 "ipa": published_row["mapped_ipa"], "source": "model"}) + "\n")
            rows += 1
    return {"total": all_counts, "by_feature": dict(by_kind), "by_unit": dict(by_unit),
            "pack_inputs": rows, "outside_coverage_inputs": outside_rows,
            "coverage_cells": len(coverage_cells), "unpackable": skipped}


def audit_ledger(path, items_sha256, cap_history=None):
    events = read_jsonl(path)
    run = next(events)
    header = run["contract"]
    assert header["items_sha256"] == items_sha256
    ledger = Ledger(path, header, run.get("cap_nusd"))
    for event in events:
        ledger.apply(event)
        if event["event"] == "start":
            ledger.cap = event.get("cap_nusd")
    if ledger.cap is None and cap_history is not None:
        history = json.loads(cap_history.read_bytes())
        if history["ledger_sha256"] != digest(path.read_bytes()):
            raise ValueError("cap history belongs to a different ledger")
        ledger.cap = history["approvals"][-1]["cap_nusd"]
    if type(ledger.cap) is not int or ledger.cap <= 0:
        raise ValueError("ledger is missing a final cap; historical runs require a bound cap history")
    return ledger


def corrected_decisions(paid, replayed, path):
    counts = Counter()
    with path.open("w", encoding="utf-8") as stream:
        for original, corrected in zip(paid, replayed, strict=True):
            expected = original.copy()
            if "ipa" in original:
                before = original["ipa"]
                after = expected["ipa"] = to_joe(before)
                assert canonical(before) == canonical(after)
                counts["stored"] += 1
                counts["rewritten"] += before != after
                counts["ascii_r_or_g"] += "r" in before or "g" in before
                counts["old_exact_baseline_matches"] += before == original["baseline"]
                counts["new_exact_baseline_matches"] += after == original["baseline"]
            assert corrected == expected, f"decision changed for {original['id']}"
            stream.write(encode(corrected) + "\n")
    return dict(counts)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("coverage_cells", type=Path)
    parser.add_argument("--packer", type=Path, required=True)
    parser.add_argument("--cap-history", type=Path)
    parser.add_argument("--corroboration", type=Path, help="offline, feed- and ledger-bound evidence JSON")
    parser.add_argument("--published-readings", type=Path,
                        help="offline, feed- and ledger-bound scoped Wikimedia lead transcriptions")
    parser.add_argument("--kokoro-tokens", type=Path, help="Kokoro v1.0 tokens.txt for published readings")
    args = parser.parse_args()
    if bool(args.published_readings) != bool(args.kokoro_tokens):
        parser.error("--published-readings and --kokoro-tokens must be supplied together")
    args.output.mkdir(parents=True, exist_ok=True)
    feed = (args.run / "idaho-items.json").read_bytes()
    feed_sha256 = digest(feed)
    items = {item["id"]: item for item in json.loads(feed)}
    # Use the ledger's accounting logic on a read-only stream. Never open an
    # append handle to the finished paid ledger.
    ledger_path = args.run / "ledger.jsonl"
    ledger = audit_ledger(ledger_path, feed_sha256, args.cap_history)
    assert ledger.notes["complete"]["attempts"] == len(ledger.attempts)
    assert ledger.notes["complete"]["actual_usd"] == usd(ledger.actual)
    assert ledger.notes["complete"]["accounted_usd"] == usd(ledger.spent)
    paid_decisions = list(read_jsonl(args.run / "decisions.jsonl"))
    corrected = list(decisions(ledger, list(items.values())))
    corrections = corrected_decisions(paid_decisions, corrected, args.output / "joe-decisions.jsonl")
    judge_counts, verdicts = judge_outcomes(ledger, items, ledger.contract["max_output_per_item"])
    cells = set(json.loads(args.coverage_cells.read_bytes()))
    reviewed = corrected
    manifest = None
    ledger_sha256 = digest(ledger_path.read_bytes()) if args.corroboration or args.published_readings else None
    if args.corroboration:
        records = corroboration.load(args.corroboration, feed_sha256, ledger_sha256)
        reviewed, manifest = corroboration.apply(corrected, items, verdicts, records, cells)
        manifest.update(items_sha256=feed_sha256, ledger_sha256=ledger_sha256)
    published_manifest = None
    published_rows = ()
    if args.published_readings:
        records = corroboration.load(args.published_readings, feed_sha256, ledger_sha256)
        vocabulary, vocabulary_sha256 = published.read_vocabulary(args.kokoro_tokens)
        published_manifest = published.select(records, items, cells, vocabulary)
        published_manifest.update(items_sha256=feed_sha256, ledger_sha256=ledger_sha256,
                                  kokoro_tokens_sha256=vocabulary_sha256)
        published_rows = published_manifest["stored"]
    keys = device_keys(reviewed, args.packer, published_rows)
    if manifest is not None:
        for entry in manifest["stored"]:
            device = keys[entry["key"]]
            if not device["valid"] or device["key"] != entry["key"]:
                raise ValueError(f"invalid exact device key in corroboration for {entry['id']}")
        (args.output / "reviewed-decisions.jsonl").write_text(
            "".join(encode(row) + "\n" for row in reviewed), encoding="utf-8",
        )
        (args.output / "corroboration-manifest.json").write_text(
            json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8",
        )
    (args.output / "device-keys.json").write_text(encode(keys) + "\n", encoding="utf-8")
    stage, models, outcomes, invalid, holds = summarize_attempts(ledger)
    summary = {
        "decisions": packer_input(reviewed, items, args.output / "packer-input.jsonl", cells, keys,
                                  published_rows),
        "joe_symbol_corrections": corrections,
        "final_cap_usd": usd(ledger.cap),
        "spent": ledger.summary(),
        "money_by_stage": stage, "money_by_model": models, "reply_counts": outcomes,
        "invalid_receipts": invalid, "unreceipted_attempts": holds,
        "judge_choices": judge_counts,
    }
    if published_manifest is not None:
        summary["published_readings"] = {status: len(published_manifest[status])
                                         for status in ("stored", "held")}
        (args.output / "source-manifest.json").write_text(
            json.dumps(published_manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8",
        )
        (args.output / "Proposed-voice-name-credits.md").write_text(
            published.credits(published_manifest), encoding="utf-8",
        )
    assert sum(hold["reservation_nusd"] for hold in holds) == ledger.spent - ledger.actual
    (args.output / "paid-summary.json").write_text(json.dumps(summary, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps({key: val for key, val in summary.items() if key != "invalid_receipts"},
                     ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
