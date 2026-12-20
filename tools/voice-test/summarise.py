#!/usr/bin/env python3
"""Summarise pulled Voice Timing CSVs and fail if the planned matrix is incomplete."""
import argparse
from collections import Counter, defaultdict
import csv
import itertools
import math
from pathlib import Path
import re
from statistics import median
import sys

ARMS = ("kokoro-int8", "kokoro-fp32", "joe-fp32")
THREADS = (1, 2, 4)
PHRASES = ("kuna", "overland", "emerald-meridian", "eagle", "idaho-city",
           "east-1100-south", "oneida", "pocatello", "passage-90")
METRICS = ("app_to_ready_ms", "load_ms", "input_setup_ms", "first_chunk_ms", "gen_ms", "rtf")
MEMORY = ("vmrss_before_load_kib", "vmhwm_before_load_kib",
          "vmrss_before_kib", "vmhwm_before_kib", "vmrss_peak_kib", "vmhwm_peak_kib")
DELIVERY = ("return_only", "whole_callback", "multiple_callbacks", "callbacks_plus_return")
EXPECTED_REPEATS = Counter([("cold", index, 0) for index in range(1, 6)] +
                           [("warm", 1, index) for index in range(1, 21)])


def p95(values):
    return sorted(values)[math.ceil(0.95 * len(values)) - 1]


def parse_session(path):
    with path.open(newline="", encoding="utf-8") as file:
        rows = list(csv.DictReader(file, strict=True))
    if not rows:
        raise ValueError("no timing rows")
    for row in rows:
        if row["session"] != path.stem:
            raise ValueError("session ID does not match its path")
        for field in METRICS + ("max_gap_ms", "total_gap_ms", "audio_ms"):
            row[field] = float(row[field])
            if not math.isfinite(row[field]) or row[field] < 0:
                raise ValueError(f"invalid {field} in repeat {row['repeat']}")
        integers = MEMORY + ("threads", "repeat", "cold_index", "gaps", "chunks", "callback_frames",
                             "pid", "process_start_elapsed_ms", "sid", "samples", "sample_rate",
                             "mem_during_samples")
        for field in integers:
            row[field] = int(row[field])
            if row[field] < 0:
                raise ValueError(f"invalid {field} in repeat {row['repeat']}")
        arm = row["arm"]
        if (arm not in ARMS or row["phrase"] not in PHRASES or row["threads"] not in THREADS or
            row["phase"] not in ("cold", "warm") or row["delivery"] not in DELIVERY or
            row["sample_rate"] != (22050 if arm == "joe-fp32" else 24000) or
            row["input_mode"] != ("piper_named_ipa" if arm == "joe-fp32" else "kokoro_name_lexicon") or
            row["samples"] <= 0 or row["sid"] != 0 or
            not re.fullmatch("[0-9a-f]{64}", row["wav_sha256"])):
            raise ValueError(f"unexpected voice, phrase, delivery, or PCM in repeat {row['repeat']}")
    for field in ("arm", "threads", "phrase", "pid", "process_start_elapsed_ms",
                  "cold_index", "load_ms", "app_to_ready_ms"):
        if len({row[field] for row in rows}) != 1:
            raise ValueError(f"{field} changed during one session")
    return rows


def summary(writer, key, phase, rows):
    delivery = Counter(row["delivery"] for row in rows)
    stats = []
    for field in METRICS:
        values = [row[field] for row in rows]
        stats.extend((f"{median(values):.6f}", f"{p95(values):.6f}"))
    writer.writerow([
        *key, phase, len(rows), *stats, *[delivery[kind] for kind in DELIVERY],
        sum(row["gaps"] > 0 for row in rows), sum(row["gaps"] for row in rows),
        f"{max(row['max_gap_ms'] for row in rows):.6f}",
        max(row["vmrss_peak_kib"] for row in rows),
        max(row["vmhwm_peak_kib"] for row in rows),
        max(row["vmrss_peak_kib"] - row["vmrss_before_load_kib"] for row in rows),
        max(row["vmhwm_peak_kib"] - row["vmhwm_before_load_kib"] for row in rows),
        sum(row["mem_during_samples"] == 0 for row in rows),
    ])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run_directory", type=Path, help="output directory from run-pixel.sh")
    args = parser.parse_args()
    grouped = defaultdict(list)
    processes = set()
    errors = []
    for path in sorted((args.run_directory / "sessions").glob("*.csv")):
        try:
            rows = parse_session(path)
            first = rows[0]
            process = (first["pid"], first["process_start_elapsed_ms"])
            if process in processes:
                raise ValueError("process identity was already used by another cold session")
            processes.add(process)
            grouped[(first["arm"], first["threads"], first["phrase"])].extend(rows)
        except (KeyError, TypeError, ValueError, OSError, csv.Error) as error:
            errors.append(f"{path.name}: {error}")

    writer = csv.writer(sys.stdout, delimiter="\t", lineterminator="\n")
    writer.writerow([
        "arm", "threads", "phrase", "phase", "n",
        *[f"{field}_{stat}" for field in METRICS for stat in ("median", "p95")],
        *DELIVERY, "runs_with_gap", "total_gaps", "worst_gap_ms",
        "max_vmrss_kib", "max_vmhwm_kib", "max_rss_minus_preload_kib",
        "max_hwm_minus_preload_kib", "runs_without_during_sample",
    ])
    for key in itertools.product(ARMS, THREADS, PHRASES):
        rows = grouped[key]
        observed = Counter((row["phase"], row["cold_index"], row["repeat"]) for row in rows)
        if observed != EXPECTED_REPEATS:
            missing = sum((EXPECTED_REPEATS - observed).values())
            extra = sum((observed - EXPECTED_REPEATS).values())
            errors.append(f"{'/'.join(map(str, key))}: {missing} missing rows, {extra} unexpected rows")
        for phase in ("cold", "warm-first", "warm"):
            if phase == "warm-first":
                selected = [row for row in rows if row["phase"] == "warm" and row["repeat"] == 1]
            else:
                selected = [row for row in rows if row["phase"] == phase]
            if selected:
                summary(writer, key, phase, selected)

    if errors:
        print("\n".join(errors), file=sys.stderr)
    print(f"Validated {sum(len(rows) for rows in grouped.values())}/2025 rows from "
          f"{len(processes)}/405 fresh processes.", file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
