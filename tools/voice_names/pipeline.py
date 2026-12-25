"""Stratified calibration, candidate selection and deterministic decision replay."""

import hashlib
import math
import os
from collections import Counter, defaultdict
from fractions import Fraction

from batch import BatchPaused
from ipa import canonical, to_joe
from language_context import LANGUAGES, flags_for, metadata
from spend import (
    BATCH_MODELS, GEMINI, NANODOLLARS, PICODOLLARS_PER_NANODOLLAR, STAGE_CAP_NUSD, Stop, encode, usd,
)

CALIBRATION_SIZE = 250
HIGH_FREQUENCY = 25
AGREEMENT_SAMPLE_PERCENT = 5
COMPARISON = "joe-ipa-nuclei-v2"
DEFAULT_SOL_SELECTION = "standard"
LOCALITIES_COMMON5 = "localities-common5"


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


def localities_common5(item, luna):
    if item["unit"] == "phrase" and item.get("locality", False):
        return True
    first = reading(luna)
    baseline = item["baseline"]
    return (
        (item["unit"] == "word" or item["frequency"] >= 5)
        and first is not None and baseline is not None
        and canonical(first) != canonical(baseline)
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


SOL_SELECTIONS = {
    DEFAULT_SOL_SELECTION: (second_pass, judge_candidates),
    LOCALITIES_COMMON5: (localities_common5, None),
}


def select_second_pass(items, luna, sol_selection):
    select, _ = SOL_SELECTIONS[sol_selection]
    return [row for row in items if select(row, luna.get(row["id"]))]


def select_judges(items, luna, sol, sol_selection):
    _, judge = SOL_SELECTIONS[sol_selection]
    if judge is None:
        return {}
    return {
        row["id"]: candidates for row in items
        if (candidates := judge(row, luna.get(row["id"]), sol.get(row["id"])))
    }


def results_for(ledger, stage):
    return {
        result["id"]: result
        for attempt in ledger.attempts.values()
        if attempt["stage"] == stage
        for response in [attempt.get("response")]
        if response and not response["accounting_stop"]
        for result in response["results"]
    }


def summarize_stage(ledger, stage):
    attempts = [row for row in ledger.attempts.values() if row["stage"] == stage]
    item_ids = {item_id for attempt in attempts for item_id in attempt["ids"]}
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
        "items": len(item_ids), "requests": len(attempts), "usage_by_model": dict(totals),
        "actual_nusd": sum(usage["cost_nusd"] for usage in totals.values()),
        "accounted_nusd": charged,
    }


def project_calibration(ledger, items, sample, luna, sol, sol_selection=DEFAULT_SOL_SELECTION):
    stages = {
        stage: summarize_stage(ledger, "cal/" + stage) for stage in ("luna", "sol", "judge")
    }
    population = Counter(stratum(row) for row in items)
    sizes = Counter(stratum(row) for row in sample)
    selected_rows = select_second_pass(sample, luna, sol_selection)
    judges = select_judges(selected_rows, luna, sol, sol_selection)
    selected = Counter(stratum(row) for row in selected_rows)
    judged = Counter(stratum(row) for row in selected_rows if row["id"] in judges)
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
        "comparison": COMPARISON, "sol_selection": sol_selection,
        "strata": breakdown, "sample_items": len(sample), "both_read": comparable,
        "agree": same, "agree_changed": changed,
        "agree_fraction_all": same / len(sample) if sample else None,
        "agree_fraction_both_read": same / comparable if comparable else None,
        "actual_nusd": ledger.actual, "accounted_nusd": ledger.spent,
        "projected_remaining_nusd": remaining, "projected_stages": planned,
        "projected_total_nusd": ledger.spent + remaining,
    }


class PublishedSelection:
    """Select model work by exact place slot and merge published candidates."""

    def __init__(self, manifest, pack_ipa):
        self.manifest = manifest
        self.pack_ipa = pack_ipa
        self.blocked = defaultdict(set)
        self.held_names = defaultdict(set)
        for status in ("stored", "held"):
            for row in manifest[status]:
                pair = row["cell"], row["scope"]
                self.blocked[row["key"]].add(pair)
                if status == "held":
                    self.held_names[pair].add(row["key"])

    def open_slots(self, row):
        key = row["key"]
        blocked = self.blocked.get(key, ())
        return [
            pair for pair in row.get("coverage", ()) if tuple(pair) not in blocked
            and (row["unit"] != "word" or not any(
                key in name for name in self.held_names.get(tuple(pair), ())
            ))
        ]

    def apply(self, decision_rows):
        item_rows = {}
        for row in decision_rows:
            item_rows[row["id"]] = row
            if "ipa" in row:
                ipa = self.pack_ipa(row["ipa"])
                if ipa is None:
                    row = row.copy()
                    del row["ipa"], row["source"]
                    row["status"] = "unmappable"
                else:
                    row = row | {"coverage": self.open_slots(row), "ipa": ipa}
            yield row
        for record in self.manifest["stored"]:
            source = item_rows[record["id"]]
            ipa = self.pack_ipa(record["mapped_ipa"])
            if ipa is None:
                raise ValueError("stored published IPA does not map to both voices")
            yield {field: source[field] for field in ("id", "key", "unit", "target", "baseline")} | {
                "status": "candidate", "source": "model", "published": True,
                "ipa": ipa, "coverage": [[record["cell"], record["scope"]]],
            } | metadata(source)


def eligible_items(items, published=None, *, include_no_baseline=False):
    return [
        row for row in items if not row.get("map_ipa") and not row.get("map_conflict")
        and (published is None or (include_no_baseline and row["baseline"] is None)
             or published.open_slots(row))
    ]


def calibration(ledger, eligible, fetch=None, sol_selection=DEFAULT_SOL_SELECTION):
    sample = calibration_sample(eligible)
    previous = ledger.notes.get("calibration")
    if previous is None:
        if fetch is None:
            raise Stop("offline reforecast requires a completed calibration")
        luna = fetch("cal/luna", sample)
        # The standard calibration includes blind reads of the whole sample.
        # A new narrowed run applies its selection to its calibration too.
        selected = sample if sol_selection == DEFAULT_SOL_SELECTION else select_second_pass(
            sample, luna, sol_selection,
        )
        sol = fetch("cal/sol", selected)
        judges = select_judges(selected, luna, sol, sol_selection)
        if judges:
            fetch("cal/judge", [row for row in selected if row["id"] in judges], judges)
    else:
        if previous["ids"] != [row["id"] for row in sample]:
            raise Stop("ledger finished calibration for a different sample")
        previous_selection = previous.get("sol_selection", DEFAULT_SOL_SELECTION)
        if previous_selection != sol_selection and any(
            attempt["stage"].startswith("full/") for attempt in ledger.attempts.values()
        ):
            raise Stop("the ledger has already started full requests with a different Sol selection")
        if previous.get("comparison") == COMPARISON and previous_selection == sol_selection:
            return previous
        # A completed calibration is paid evidence. Recompute its projection
        # without reissuing any of its asks, including judges with old choices.
        luna = results_for(ledger, "cal/luna")
        sol = results_for(ledger, "cal/sol")
    stats = project_calibration(ledger, eligible, sample, luna, sol, sol_selection)
    ledger.append(stats)
    return stats


def check_calibration(ledger, eligible, fetch=None, sol_selection=DEFAULT_SOL_SELECTION):
    stats = calibration(ledger, eligible, fetch, sol_selection)
    print(f"Calibration: {stats['agree']}/{stats['sample_items']} agreed, "
          f"${usd(stats['accounted_nusd'])} accounted, "
          f"${usd(stats['projected_total_nusd'])} projected total "
          f"({sol_selection}).", flush=True)
    if stats["projected_total_nusd"] > ledger.cap:
        ledger.append({
            "event": "stop", "reason": "calibration_projection", "cap_nusd": ledger.cap,
            "projected_total_nusd": stats["projected_total_nusd"], "sol_selection": sol_selection,
        })
        raise Stop("Cap stop after calibration; projected total exceeds the cap.", 3)
    return stats


def run_passes(ledger, items, fetch, sol_selection=DEFAULT_SOL_SELECTION):
    eligible = eligible_items(items)
    stats = check_calibration(ledger, eligible, fetch, sol_selection)
    calibration_ids = set(stats["ids"])
    remaining = sorted(
        (row for row in eligible if row["id"] not in calibration_ids),
        key=lambda row: (not priority(row), -row["frequency"], row["id"]),
    )
    luna = fetch("full/luna", remaining)
    selected = select_second_pass(remaining, luna, sol_selection)
    sol = fetch("full/sol", selected)
    judges = select_judges(selected, luna, sol, sol_selection)
    if judges:
        fetch("full/judge", [row for row in selected if row["id"] in judges], judges)


# Idaho receipt allocations and outcome counts from the December 20 NA plan.
# These supply a priced fallback when a calibration stratum has no receipt.
IDAHO_TOKEN_FALLBACK = {
    "locality": ((47.97, 68.91), (48.22, 49.79), (115.17, 28.55)),
    "phrase": ((58.51, 70.19), (59.07, 50.17), (125.65, 28.20)),
    "word": ((59.33, 67.20), (59.89, 48.45), (120.81, 28.34)),
}
IDAHO_OUTCOMES = {"locality": (1548, 840, 609), "phrase": (237, 185, 140),
                  "word": (1304, 697, 508)}
BATCH_STAGES = tuple(BATCH_MODELS)
HIGH_TOKEN_FACTOR = Fraction(6, 5)
HIGH_DISAGREEMENT = Fraction(1, 10)


def needs_corroboration(item, luna, sol, choices, judgment):
    chosen = canonical(choices.get(judgment["choice"]))
    return (chosen is not None and chosen != canonical(item["baseline"])
            and chosen in (canonical(reading(luna)), canonical(reading(sol))))


def map_guards(items):
    protected = defaultdict(set)
    for item in items:
        if item.get("map_ipa") or item.get("map_conflict"):
            for pair in item.get("map_coverage", []):
                protected[tuple(pair)].add(item["key"])
    return protected


def tiebreak_slots(item, published, protected):
    coverage = published.open_slots(item) if published is not None else item.get("coverage", ())
    scope = "road" if item["kind"] == "road" else "place"
    return [
        pair for pair in coverage if pair[1] == scope
        and not (item["unit"] == "word" and any(
            item["key"] in name for name in protected.get(tuple(pair), ())
        ))
    ]


def tiebreak_work(ledger, items, published):
    eligible = eligible_items(items, published)
    protected = map_guards(items)
    sample = set(ledger.notes["batch_calibration"]["ids"])
    for phase in ("cal", "full"):
        luna = results_for(ledger, phase + "/luna")
        sol = results_for(ledger, phase + "/sol")
        judgments = results_for(ledger, phase + "/judge")
        work = []
        for item in eligible:
            item_id = item["id"]
            if (item_id in sample) != (phase == "cal") or item_id not in judgments:
                continue
            left, right = luna.get(item_id), sol.get(item_id)
            choices = judge_candidates(item, left, right)
            judgment = judgments[item_id]
            if not choices or not needs_corroboration(item, left, right, choices, judgment):
                continue
            coverage = tiebreak_slots(item, published, protected)
            if coverage:
                work.append({
                    "item": item, "coverage": coverage, "candidates": choices, "judge_choice": judgment["choice"],
                    "blind_reads": {"luna": reading(left), "sol": reading(right)},
                })
        yield phase + "/tie-breaker", work


def batch_receipt_rates(ledger, strata):
    """Allocate each priced request across its IDs, including billed repairs."""
    per_stratum_ids = defaultdict(set)
    costs = defaultdict(Fraction)
    uncached_costs = defaultdict(Fraction)
    for request in ledger.attempts.values():
        response = request.get("response")
        usage = response and response["usage"]
        if usage is None or not (usage["input_tokens"] or usage["output_tokens"]):
            continue
        suffix = request["stage"].rsplit("/", 1)[-1]
        rates = ledger.pricing.rate(request["provider"], request["model"], usage["input_tokens"])
        # Future high-case input earns no cache-read discount. If observed
        # cache writes cost extra, retain their premium in that estimate.
        no_hit = (
            usage["input_tokens"] * rates[0] + usage["output_tokens"] * rates[2]
            + usage["cache_write_short_tokens"] * (rates[3] - rates[0])
            + usage["cache_write_long_tokens"] * (rates[4] - rates[0])
        )
        per_id = Fraction(usage["cost_pusd"], PICODOLLARS_PER_NANODOLLAR * len(request["ids"]))
        uncached_per_id = no_hit / len(request["ids"])
        for item_id in request["ids"]:
            key = suffix, strata[item_id]
            per_stratum_ids[key].add(item_id)
            costs[key] += per_id
            uncached_costs[key] += uncached_per_id
    return {
        key: (costs[key] / len(ids), uncached_costs[key] / len(ids), len(ids))
        for key, ids in per_stratum_ids.items()
    }


def fallback_rate(ledger, stage, unit):
    if stage in ("tie-breaker", "gemini"):
        provider, quantities = ("google" if stage == "gemini" else "anthropic"), (118.58, 28.43)
    else:
        provider = "openai"
        quantities = IDAHO_TOKEN_FALLBACK[unit][BATCH_STAGES.index(stage)]
    rates = ledger.pricing.rate(provider, GEMINI if stage == "gemini" else BATCH_MODELS[stage])
    return sum(Fraction(str(quantity)) * rate for quantity, rate in zip(quantities, (rates[0], rates[2])))


def batch_projection(ledger, items, sample_ids, published=None, protected=None):
    """Forecast known outstanding work and model the still-unknown stage volume."""
    strata = {row["id"]: stratum(row) for row in items}
    rates = batch_receipt_rates(ledger, strata)
    states = {
        (phase, stage): ledger.stage_progress(f"{phase}/{stage}", forecast=True)
        for phase in ("cal", "full") for stage in BATCH_STAGES
    }
    gemini_states = {phase: ledger.stage_progress(f"{phase}/gemini", forecast=True) for phase in ("cal", "full")}
    counts = defaultdict(Counter)
    remaining = defaultdict(list)
    held = set()
    protected = map_guards(items) if protected is None else protected
    for row in items:
        item_id = row["id"]
        name = strata[item_id]
        count = counts[name]
        phase = "cal" if item_id in sample_ids else "full"
        reads = {}
        ready = set()
        for stage in BATCH_STAGES:
            results, blocked = states[phase, stage]
            reads[stage] = results.get(item_id)
            if reads[stage] is None and item_id not in blocked:
                ready.add(stage)
        if reads["luna"] is None and "luna" not in ready:
            ready.discard("sol")
        for stage in ("luna", "sol"):
            if reads[stage] is None:
                if stage in ready:
                    remaining[stage].append(item_id)
                    count[stage] += 1
                else:
                    held.add(item_id)
        if ready.intersection(("luna", "sol")):
            count["unknown_blinds"] += 1
            continue
        count["finished_blinds"] += 1
        choices = (None if any(reads[stage] is None for stage in ("luna", "sol"))
                   else judge_candidates(row, reads["luna"], reads["sol"]))
        if not choices:
            continue
        count["judge_eligible"] += 1
        if reads["judge"] is None:
            if "judge" in ready:
                remaining["judge"].append(item_id)
                count["judge"] += 1
            else:
                held.add(item_id)
            continue
        count["finished_judges"] += 1
        if (needs_corroboration(row, reads["luna"], reads["sol"], choices, reads["judge"])
                and tiebreak_slots(row, published, protected)):
            count["tie_eligible"] += 1
            gemini, gemini_blocked = gemini_states[phase]
            if reads["tie-breaker"] is None and item_id in gemini:
                if not gemini[item_id].get("confirmed"):
                    held.add(item_id)
            elif reads["tie-breaker"] is None:
                if item_id not in gemini_blocked:
                    remaining["gemini"].append(item_id)
                    count["gemini"] += 1
                else:
                    held.add(item_id)
            elif not reads["tie-breaker"].get("confirmed"):
                held.add(item_id)

    details = {}
    reserves = ledger.in_flight_reserves()
    accounted = ledger.spent - sum(reserves.values())
    stage_totals = {
        stage: {"cap_nusd": cap, "accounted_nusd": ledger.stage_spend.get(stage, 0) - reserves[stage],
                "trend_remaining_nusd": 0, "high_remaining_nusd": 0}
        for stage, cap in STAGE_CAP_NUSD.items()
    }
    for name, count in sorted(counts.items()):
        unit = name.split("/", 1)[0]
        population, judged, held_idaho = IDAHO_OUTCOMES[unit]
        judge_rate = (Fraction(count["judge_eligible"], count["finished_blinds"])
                      if count["finished_blinds"] else Fraction(judged, population))
        tie_rate = (Fraction(count["tie_eligible"], count["finished_judges"])
                    if count["finished_judges"] else Fraction(held_idaho, judged))
        unknown = count["unknown_blinds"]
        judge_high = 1 if unit == "locality" else min(1, judge_rate + HIGH_DISAGREEMENT)
        # The high case moves ten points of the still-unknown phrase/word
        # population directly from blind agreement to a held judge selection.
        tie_high = 1 if unit == "locality" else min(judge_high, judge_rate * tie_rate + HIGH_DISAGREEMENT)
        volume = {
            "luna": (count["luna"], count["luna"]),
            "sol": (count["sol"], count["sol"]),
            "judge": (count["judge"] + unknown * judge_rate, count["judge"] + unknown * judge_high),
            "tie-breaker": (0, 0),
            "gemini": (
                count["gemini"] + (count["judge"] + unknown * judge_rate) * tie_rate,
                count["gemini"] + count["judge"] * (1 if unit == "locality" else tie_rate)
                + unknown * tie_high,
            ),
        }
        for stage, (trend, high) in volume.items():
            fallback = fallback_rate(ledger, stage, unit)
            rate, uncached_rate, measured = rates.get((stage, name), (fallback, fallback, 0))
            trend_cost = math.ceil(trend * rate)
            high_cost = math.ceil(high * uncached_rate * HIGH_TOKEN_FACTOR)
            details.setdefault(name, {})[stage] = {
                "receipted_ids": measured, "cost_per_id_nusd": float(rate),
                "trend_remaining_items": math.ceil(trend), "high_remaining_items": math.ceil(high),
                "trend_remaining_nusd": trend_cost, "high_remaining_nusd": high_cost,
            }
            allowance = "blind" if stage in ("luna", "sol") else stage
            stage_totals[allowance]["trend_remaining_nusd"] += trend_cost
            stage_totals[allowance]["high_remaining_nusd"] += high_cost
    return {
        "accounted_nusd": accounted, "dispatch_cap_nusd": ledger.dispatch_cap,
        "in_flight_reserved_nusd": sum(reserves.values()),
        "trend_total_nusd": accounted + sum(row["trend_remaining_nusd"] for row in stage_totals.values()),
        "high_total_nusd": accounted + sum(row["high_remaining_nusd"] for row in stage_totals.values()),
        "stages": stage_totals, "strata": details,
    }, dict(remaining), sorted(held)


def projection_limits(stats, case):
    limits = ["dispatch"] if stats[case + "_total_nusd"] > stats["dispatch_cap_nusd"] else []
    limits.extend(stage for stage, row in stats["stages"].items()
                  if row["accounted_nusd"] + row[case + "_remaining_nusd"] > row["cap_nusd"])
    return limits


def pending_work(remaining, held):
    return {"remaining_count": len(set().union(*remaining.values())),
            "remaining_ids_by_stage": remaining, "held_ids": held}


def record_reservation_stop(ledger, items, published, event):
    eligible = eligible_items(items, published, include_no_baseline=True)
    sample = ledger.notes.get("batch_calibration", {}).get("ids")
    sample_ids = set(sample) if sample is not None else {row["id"] for row in calibration_sample(eligible)}
    _, remaining, held = batch_projection(ledger, eligible, sample_ids, published, map_guards(items))
    ledger.record_cap_stop(event | pending_work(remaining, held) | {
        "event": "reservation_stop", "collected_batches": ledger.collected_batches,
    })


def refresh_cap_stop(ledger, items, published):
    stop = ledger.cap_stop
    if stop is None or stop["collected_batches"] == ledger.collected_batches:
        return
    eligible = eligible_items(items, published, include_no_baseline=True)
    sample = ledger.notes.get("batch_calibration", {}).get("ids")
    sample_ids = set(sample) if sample is not None else {row["id"] for row in calibration_sample(eligible)}
    stats, remaining, held = batch_projection(ledger, eligible, sample_ids, published, map_guards(items))
    trend, high = stats["trend_total_nusd"], stats["high_total_nusd"]
    ledger.append({"event": "cap_stop_progress", "stop_id": stop["stop_id"],
                   "collected_batches": ledger.collected_batches,
                   "settled_forecast": {"trend_total_nusd": trend, "high_total_nusd": high,
                                        "trend_limits": projection_limits(stats, "trend"),
                                        "high_limits": projection_limits(stats, "high")}}
                  | pending_work(remaining, held))
    print(f"Projection after settlement at cap stop: ${usd(trend)} trend, ${usd(high)} high.", flush=True)


def check_batch_projection(ledger, items, sample_ids, *, calibrated, published=None, protected=None):
    ledger.require_dispatch()
    checkpoint = {
        "collected_batches": ledger.collected_batches, "calibrated": calibrated,
        "accounted_nusd": ledger.spent - sum(ledger.in_flight_reserves().values()),
    }
    previous = ledger.notes.get("projection", {})
    if (previous.get("dispatch_cap_nusd") == ledger.dispatch_cap
            and all(previous.get(field) == value for field, value in checkpoint.items())):
        return
    stats, remaining, held = batch_projection(ledger, items, sample_ids, published, protected)
    trend_limits = projection_limits(stats, "trend")
    high_limits = projection_limits(stats, "high")
    snapshot = checkpoint | stats | {"trend_limits": trend_limits, "high_limits": high_limits}
    warning = f" High-case warning for {', '.join(high_limits)}." if high_limits else ""
    print(f"Projection ${usd(stats['trend_total_nusd'])} trend, "
          f"${usd(stats['high_total_nusd'])} high, "
          f"${usd(ledger.dispatch_cap)} available for dispatch.{warning}", flush=True)
    # Persist the latch in the same append as the blocking forecast. A crash
    # cannot leave a recorded over-budget forecast with dispatch still enabled.
    resume = ledger.notes.get("cap_resume", {})
    # A resume of an old-budget stop requires a fresh check under the new caps.
    resumed = not resume.get("reforecast") and resume.get("collected_batches") == ledger.collected_batches
    if calibrated and trend_limits and not resumed:
        ledger.record_cap_stop(snapshot | pending_work(remaining, held) | {
            "event": "projection_stop", "reason": "trend_over_cap", "cases": ["trend"],
        })
    ledger.append(snapshot | {"event": "projection"})


def next_stage_batch(ledger, phase, ordered):
    """Pick the first ready stage in priority order and gather matching work."""
    luna, luna_blocked = ledger.stage_progress(f"{phase}/luna")
    sol, sol_blocked = ledger.stage_progress(f"{phase}/sol")
    judge, judge_blocked = ledger.stage_progress(f"{phase}/judge")
    work = defaultdict(list)
    choices = {}
    for row in ordered:
        item_id = row["id"]
        band = phase == "cal" or priority(row)
        if item_id not in luna:
            if item_id not in luna_blocked:
                work["luna", band].append(row)
        elif item_id not in sol:
            if item_id not in sol_blocked:
                work["sol", band].append(row)
        elif item_id not in judge and item_id not in judge_blocked:
            candidates = judge_candidates(row, luna[item_id], sol[item_id])
            if candidates:
                work["judge", band].append(row)
                choices[item_id] = candidates
    if work:
        (stage, _), group = next(iter(work.items()))
        return f"{phase}/{stage}", group, choices if stage == "judge" else None
    return None


def run_batch_passes(ledger, items, fetch, *, sample=None, published=None):
    protected = map_guards(items)
    if published is not None:
        items = eligible_items(items, published, include_no_baseline=True)
    sample = calibration_sample(items) if sample is None else sample
    sample_ids = {row["id"] for row in sample}
    calibrated = "batch_calibration" in ledger.notes
    if calibrated or ledger.collected_batches:
        check_batch_projection(ledger, items, sample_ids, calibrated=calibrated,
                               published=published, protected=protected)
    if "openai_complete" in ledger.notes:
        return

    def dispatch_ready(phase, ordered):
        work = next_stage_batch(ledger, phase, ordered)
        if work is not None:
            stage, group, choices = work
            if choices is None:
                fetch(stage, group)
            else:
                fetch(stage, group, choices)

    if not calibrated:
        dispatch_ready("cal", sample)
        if any(job["stage"].startswith("cal/") for job in ledger.pending_batches.values()):
            raise BatchPaused("Awaiting the active calibration batches.")
        ledger.append({"event": "batch_calibration", "ids": [row["id"] for row in sample]})
        check_batch_projection(ledger, items, sample_ids, calibrated=True,
                               published=published, protected=protected)
    remaining = sorted(
        (row for row in items if row["id"] not in sample_ids),
        key=lambda row: (not priority(row), -row["frequency"], row["id"]),
    )
    dispatch_ready("full", remaining)
    if ledger.pending_batches:
        raise BatchPaused("Awaiting results for the submitted OpenAI batches.")
    if "openai_complete" not in ledger.notes:
        _, pending, held = batch_projection(ledger, items, sample_ids, published, protected)
        ledger.append({
            "event": "openai_complete", "remaining_ids_by_stage": pending, "held_ids": held,
        } | ledger.summary())


def decisions(ledger, items, confirmed=None, *, accept_without_baseline=False):
    luna = results_for(ledger, "cal/luna") | results_for(ledger, "full/luna")
    sol = results_for(ledger, "cal/sol") | results_for(ledger, "full/sol")
    judgments = results_for(ledger, "cal/judge") | results_for(ledger, "full/judge")
    protected = map_guards(items)
    confirmed = confirmed or {}

    for item in items:
        item_id = item["id"]
        row = {field: item[field] for field in ("id", "key", "unit", "target", "baseline")}
        row.update(metadata(item))
        first, second = luna.get(item_id), sol.get(item_id)
        left, right = reading(first), reading(second)
        base = canonical(item["baseline"])
        coverage = item.get("coverage", [])
        status = "held_no_baseline" if accept_without_baseline and base is None else "keep_joe"
        row.update(status=status, coverage=coverage)
        if item_id in judgments:
            row["judge_choice"] = judgments[item_id]["choice"]
        if item.get("map_conflict"):
            row["status"] = "map_conflict"
        elif item.get("map_ipa"):
            row.update(status="protected" if canonical(item["map_ipa"]) == base else "candidate",
                       ipa=to_joe(item["map_ipa"]), source="osm", coverage=item["map_coverage"])
        elif ((base is not None or accept_without_baseline) and left is not None
              and canonical(left) == canonical(right) != base):
            if item["unit"] == "word":
                # A word can match inside a hyphenated or punctuated protected
                # name as well as at a space. Preserve the whole name in scope.
                coverage = [
                    pair for pair in coverage
                    if not any(item["key"] in name for name in protected.get(tuple(pair), ()))
                ]
            if coverage:
                row.update(status="candidate", ipa=to_joe(left), source="model", coverage=coverage)
        elif item_id in confirmed:
            evidence = confirmed[item_id]
            row.update(status="candidate", ipa=evidence["ipa"], source="model",
                       coverage=evidence["coverage"], corroboration_id=evidence["record_id"])
        yield row


def save_decisions(path, ledger, items, published=None, confirmed=None, *, accept_without_baseline=False):
    temporary = path.with_name(path.name + ".tmp")
    rows = decisions(ledger, items, confirmed, accept_without_baseline=accept_without_baseline)
    if published is not None:
        rows = published.apply(rows)
    stored = set()
    with temporary.open("w", encoding="utf-8") as output:
        for row in rows:
            output.write(encode(row) + "\n")
            if "ipa" in row and row["coverage"]:
                stored.add(row["id"])
        output.flush()
        os.fsync(output.fileno())
    temporary.replace(path)
    return stored


def language_counts(ledger, items, stored, confirmed):
    if not any(metadata(item) for item in items):
        return None
    by_role = defaultdict(set)
    for request in ledger.attempts.values():
        receipt = request.get("response")
        if receipt is not None and not receipt["accounting_stop"]:
            by_role[request["stage"].rsplit("/", 1)[-1]].update(row["id"] for row in receipt["results"])
    fields = ("items", "luna_results", "sol_results", "judge_results", "haiku_results",
              "haiku_confirmed", "stored")
    counts = {label: dict.fromkeys(fields, 0) for label in (*LANGUAGES, "both", "unflagged")}
    for item in items:
        item_id = item["id"]
        labels = flags_for(item) or {"unflagged"}
        if labels.issuperset(LANGUAGES):
            labels.add("both")
        for label in labels:
            row = counts[label]
            row["items"] += 1
            row["luna_results"] += item_id in by_role["luna"]
            row["sol_results"] += item_id in by_role["sol"]
            row["judge_results"] += item_id in by_role["judge"]
            row["haiku_results"] += item_id in by_role["tie-breaker"] or item_id in by_role["gemini"]
            row["haiku_confirmed"] += item_id in confirmed
            row["stored"] += item_id in stored
    return counts
