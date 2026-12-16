"""Stratified calibration, candidate selection and deterministic decision replay."""

import hashlib
import math
import os
from collections import Counter, defaultdict
from fractions import Fraction

from ipa import canonical
from spend import Stop, encode, usd

CALIBRATION_SIZE = 250
HIGH_FREQUENCY = 25
AGREEMENT_SAMPLE_PERCENT = 5
COMPARISON = "joe-ipa-nuclei-v2"


def stable_order(value):
    return hashlib.sha256(value.encode()).digest()


def stratum(item):
    unit = "locality" if item.get("locality") else item["unit"]
    frequency = item["frequency"]
    band = "25+" if frequency >= HIGH_FREQUENCY else "5–24" if frequency >= 5 else "1–4"
    return f"{unit}/{band}"


def calibration_sample(items):
    groups = defaultdict(list)
    for item in items:
        groups[stratum(item)].append(item)
    size = min(CALIBRATION_SIZE, len(items))
    quotas = {name: Fraction(size * len(group), len(items)) for name, group in groups.items()}
    allocation = {name: max(1, math.floor(quota)) for name, quota in quotas.items()}
    while sum(allocation.values()) > size:
        name = max((name for name in groups if allocation[name] > 1),
                   key=lambda name: (allocation[name] - quotas[name], name))
        allocation[name] -= 1
    while sum(allocation.values()) < size:
        name = max((name for name in groups if allocation[name] < len(groups[name])),
                   key=lambda name: (quotas[name] - allocation[name], name))
        allocation[name] += 1
    return [
        item for name, group in sorted(groups.items())
        for item in sorted(group, key=lambda row: stable_order(row["id"]))[:allocation[name]]
    ]


def reading(result):
    if result and result["decision"] == "read" and not result["context_dependent"]:
        return result["ipa"]
    return None


def priority(item):
    return item.get("locality", False) or item["frequency"] >= HIGH_FREQUENCY


def second_pass(item, luna):
    sample = int.from_bytes(stable_order("audit/" + item["id"])[:4], "big")
    return (
        priority(item) or reading(luna) is None or item["baseline"] is None
        or canonical(reading(luna)) != canonical(item["baseline"])
        or sample % 100 < AGREEMENT_SAMPLE_PERCENT
    )


def judge_candidates(item, luna, sol):
    if not priority(item) or item["baseline"] is None:
        return None
    first, second = reading(luna), reading(sol)
    if first is None and second is None:
        return None
    if first is not None and canonical(first) == canonical(second):
        return None
    candidates = {}
    for ipa in (item["baseline"], first, second):
        if ipa is not None:
            candidates.setdefault(canonical(ipa), ipa)
    if len(candidates) < 2:
        return None
    ordered = sorted(candidates.values(), key=lambda ipa: stable_order(item["id"] + "/" + ipa))
    return {f"c{i}": ipa for i, ipa in enumerate(ordered)}


def results_for(ledger, stage):
    return {
        result["id"]: result
        for attempt in ledger.attempts.values()
        if attempt["stage"] == stage
        for response in [attempt.get("response")]
        if response and not response["accounting_stop"]
        for result in response["results"]
    }


def summarize_stage(ledger, stage, count):
    attempts = [row for row in ledger.attempts.values() if row["stage"] == stage]
    charged = 0
    totals = defaultdict(Counter)
    for attempt in attempts:
        response = attempt.get("response")
        charged += response["charged_nusd"] if response else attempt["reserve_nusd"]
        usage = response and response["usage"]
        if usage is not None:
            tokens = {field: value for field, value in usage.items() if field != "model"}
            totals[usage["model"]].update(tokens)
    return {
        "items": count, "requests": len(attempts), "usage_by_model": dict(totals),
        "actual_nusd": sum(usage["cost_nusd"] for usage in totals.values()),
        "accounted_nusd": charged,
    }


def project_calibration(ledger, items, sample, luna, sol,
                        select_sol=second_pass, select_judge=judge_candidates):
    judged_ids = {
        item_id for attempt in ledger.attempts.values() if attempt["stage"] == "cal/judge"
        for item_id in attempt["ids"]
    }
    stages = {
        "luna": summarize_stage(ledger, "cal/luna", len(sample)),
        "sol": summarize_stage(ledger, "cal/sol", len(sample)),
        "judge": summarize_stage(ledger, "cal/judge", len(judged_ids)),
    }
    population = Counter(stratum(row) for row in items)
    sizes = Counter(stratum(row) for row in sample)
    selected_rows = [row for row in sample if select_sol(row, luna.get(row["id"]))]
    selected = Counter(stratum(row) for row in selected_rows)
    judged = Counter(
        stratum(row) for row in selected_rows
        if select_judge(row, luna.get(row["id"]), sol.get(row["id"]))
    )
    breakdown = {}
    projected_counts = Counter()
    for name, total in sorted(population.items()):
        rest = total - sizes[name]
        projected_counts["luna"] += rest
        projected_counts["sol"] += Fraction(rest * selected[name], sizes[name])
        projected_counts["judge"] += Fraction(rest * judged[name], sizes[name])
        breakdown[name] = {
            "population": total, "sample": sizes[name], "selected_for_sol": selected[name],
            "selected_for_judge": judged[name],
        }
    planned = {}
    for stage, stats in stages.items():
        # The gate uses actual priced usage, plus any unresolved reservation from
        # calibration attempts. A stage with no sampled candidates projects zero.
        per_item = Fraction(stats["accounted_nusd"], stats["items"] or 1)
        planned[stage] = {
            "items": math.ceil(projected_counts[stage]),
            "cost_nusd": math.ceil(projected_counts[stage] * per_item),
        }
    comparable = same = changed = 0
    for row in sample:
        first = canonical(reading(luna.get(row["id"])))
        second = canonical(reading(sol.get(row["id"])))
        if first is not None and second is not None:
            comparable += 1
            if first == second:
                same += 1
                changed += row["baseline"] is not None and first != canonical(row["baseline"])
    remaining = sum(stats["cost_nusd"] for stats in planned.values())
    return {
        "event": "calibration", "ids": [item["id"] for item in sample], "stages": stages,
        "comparison": COMPARISON,
        "strata": breakdown, "sample_items": len(sample), "both_read": comparable,
        "agree": same, "agree_changed": changed,
        "agree_fraction_all": same / len(sample) if sample else None,
        "agree_fraction_both_read": same / comparable if comparable else None,
        "actual_nusd": ledger.actual, "accounted_nusd": ledger.spent,
        "projected_remaining_nusd": remaining, "projected_stages": planned,
        "projected_total_nusd": ledger.spent + remaining,
    }


def eligible_items(items):
    return [row for row in items if not row.get("map_ipa") and not row.get("map_conflict")]


def calibration(ledger, eligible, fetch=None):
    sample = calibration_sample(eligible)
    previous = ledger.notes.get("calibration")
    if previous is None:
        if fetch is None:
            raise Stop("offline reforecast requires a completed calibration")
        luna = fetch("cal/luna", sample)
        sol = fetch("cal/sol", sample)
        judges = {
            row["id"]: candidates for row in sample
            if (candidates := judge_candidates(row, luna.get(row["id"]), sol.get(row["id"])))
        }
        fetch("cal/judge", [row for row in sample if row["id"] in judges], judges)
    else:
        if previous["ids"] != [row["id"] for row in sample]:
            raise Stop("ledger finished calibration for a different sample")
        if previous.get("comparison") == COMPARISON:
            return previous
        # A completed calibration is paid evidence. Recompute its projection
        # without reissuing any of its asks, including judges with old choices.
        luna = results_for(ledger, "cal/luna")
        sol = results_for(ledger, "cal/sol")
    stats = project_calibration(ledger, eligible, sample, luna, sol)
    ledger.append(stats)
    return stats


def run_passes(ledger, items, fetch):
    eligible = eligible_items(items)
    stats = calibration(ledger, eligible, fetch)
    calibration_ids = set(stats["ids"])
    print(f"Calibration: {stats['agree']}/{stats['sample_items']} agreed, "
          f"${usd(stats['accounted_nusd'])} accounted, "
          f"${usd(stats['projected_total_nusd'])} projected total.", flush=True)
    if stats["projected_total_nusd"] > ledger.cap:
        ledger.append({
            "event": "stop", "reason": "calibration_projection", "cap_nusd": ledger.cap,
            "projected_total_nusd": stats["projected_total_nusd"],
        })
        raise Stop("Cap stop after calibration; projected total exceeds the cap.", 3)

    remaining = sorted(
        (row for row in eligible if row["id"] not in calibration_ids),
        key=lambda row: (not priority(row), -row["frequency"], row["id"]),
    )
    luna = fetch("full/luna", remaining)
    selected = [row for row in remaining if second_pass(row, luna.get(row["id"]))]
    sol = fetch("full/sol", selected)
    judges = {
        row["id"]: candidates for row in selected
        if (candidates := judge_candidates(row, luna.get(row["id"]), sol.get(row["id"])))
    }
    fetch("full/judge", [row for row in selected if row["id"] in judges], judges)


def decisions(ledger, items):
    luna = results_for(ledger, "cal/luna") | results_for(ledger, "full/luna")
    sol = results_for(ledger, "cal/sol") | results_for(ledger, "full/sol")
    judgments = results_for(ledger, "cal/judge") | results_for(ledger, "full/judge")
    protected = defaultdict(set)
    for item in items:
        if item.get("map_ipa") or item.get("map_conflict"):
            for pair in item.get("map_coverage", []):
                protected[tuple(pair)].add(item["key"])

    for item in items:
        item_id = item["id"]
        row = {field: item[field] for field in ("id", "key", "unit", "target", "baseline")}
        first, second = luna.get(item_id), sol.get(item_id)
        left, right = reading(first), reading(second)
        base = canonical(item["baseline"])
        coverage = item.get("coverage", [])
        row.update(status="keep_joe", coverage=coverage)
        if item_id in judgments:
            row["judge_choice"] = judgments[item_id]["choice"]
        if item.get("map_conflict"):
            row["status"] = "map_conflict"
        elif item.get("map_ipa"):
            row.update(status="protected" if canonical(item["map_ipa"]) == base else "candidate",
                       ipa=item["map_ipa"], source="osm", coverage=item["map_coverage"])
        elif base is not None and left is not None and canonical(left) == canonical(right) != base:
            if item["unit"] == "word":
                # A word can match inside a hyphenated or punctuated protected
                # name as well as at a space. Preserve the whole name in scope.
                coverage = [
                    pair for pair in coverage
                    if not any(item["key"] in name for name in protected.get(tuple(pair), ()))
                ]
            if coverage:
                row.update(status="candidate", ipa=left, source="model", coverage=coverage)
        yield row


def save_decisions(path, ledger, items):
    temporary = path.with_name(path.name + ".tmp")
    with temporary.open("w", encoding="utf-8") as output:
        for row in decisions(ledger, items):
            output.write(encode(row) + "\n")
        output.flush()
        os.fsync(output.fileno())
    temporary.replace(path)
