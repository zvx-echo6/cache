"""Offline concurrency and sequential resume proofs."""

import json
import os
import tempfile
import threading
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import patch

import generate
from pipeline import calibration_sample, run_passes, save_decisions
from spend import FRAMING_TOKENS, LUNA, SOL, Ledger, Stop, encode, usd
from test_live import USAGE, fixture_items, reply


class FakeClient:
    loopback = True

    def __init__(self, respond):
        self.respond = respond

    def post(self, body):
        request = json.loads(body)
        rows = json.loads(request["input"][1]["content"])["items"]
        return self.respond(request, rows, body)


def events(path):
    return [json.loads(line) for line in path.read_bytes().splitlines() if line]


class ConcurrencyTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.path = Path(temporary.name)
        self.ledger_path = self.path / "ledger.jsonl"

    def run_with_three_holds(self, charge_full_reservation):
        items = fixture_items(6)
        body = generate.request_body(SOL, items[:1], 128)
        reservation = (len(body) + FRAMING_TOKENS) * 2000 + 128 * 10000
        cap = 3 * reservation
        three_started = threading.Event()
        release = threading.Event()
        called = []
        calls_lock = threading.Lock()

        def respond(request, rows, wire):
            with calls_lock:
                called.append(rows[0]["id"])
                if len(called) == 3:
                    three_started.set()
            if not release.wait(5):
                raise AssertionError("fixture release did not arrive")
            usage = {"input_tokens": len(wire) + FRAMING_TOKENS, "output_tokens": 128}
            return 200, reply(request, usage=usage if charge_full_reservation else USAGE)

        with Ledger(self.ledger_path, {"test": True}, cap) as ledger:
            with ThreadPoolExecutor(max_workers=1) as runner:
                future = runner.submit(
                    generate.fetch_stage, ledger, FakeClient(respond), "full/sol", items, 1, 128,
                    workers=6,
                )
                try:
                    self.assertTrue(three_started.wait(5))
                    with ledger.lock:
                        self.assertEqual(ledger.spent, cap)
                        self.assertEqual(len(ledger.attempts), 3)
                        self.assertTrue(all("response" not in attempt for attempt in ledger.attempts.values()))
                    self.assertEqual([row["event"] for row in events(self.ledger_path)],
                                     ["run", "start", "start", "start"])
                finally:
                    release.set()
                if charge_full_reservation:
                    with self.assertRaises(Stop) as stop:
                        future.result(timeout=6)
                    self.assertEqual(stop.exception.code, 3)
                    self.assertEqual(len(called), 3)
                    self.assertEqual(ledger.actual, cap)
                    traces = events(self.ledger_path)
                    stop_row, = [row for row in traces if row["event"] == "stop"]
                    self.assertEqual(stop_row["spent_nusd"], cap)
                    self.assertEqual(stop_row["next_reserve_nusd"], reservation)
                else:
                    self.assertEqual(len(future.result(timeout=6)), 6)
                    self.assertEqual(len(called), 6)
                    self.assertEqual(ledger.actual, 6 * 562_000)
                self.assertEqual(ledger.actual, ledger.spent)
                pending = 0
                for row in events(self.ledger_path):
                    if row["event"] == "start":
                        pending += row["reserve_nusd"]
                        self.assertLessEqual(pending, cap)
                    elif row["event"] == "response":
                        pending += row["charged_nusd"] - reservation

    def test_cap_checks_every_outstanding_reservation(self):
        self.run_with_three_holds(charge_full_reservation=True)

    def test_settlement_releases_capacity_to_waiting_workers(self):
        self.run_with_three_holds(charge_full_reservation=False)

    def test_receipts_settle_own_holds_and_missing_receipts_survive_restart(self):
        contract = {"test": True}
        with Ledger(self.ledger_path, contract, 15_000_000_000) as ledger:
            first = ledger.reserve("first", "full/sol", ["first"], b"one", 128)
            second = ledger.reserve("second", "full/sol", ["second"], b"two", 64)
            third = ledger.reserve("third", "full/sol", ["third"], b"three", 128)
            ledger.settle(second, 200, {"model": SOL, "usage": USAGE}, [])
            ledger.settle(first, 500, {"error": "fixture has no usage"}, [])
            held = first["reserve_nusd"] + third["reserve_nusd"]
            self.assertEqual(ledger.summary()["unresolved_reservations_usd"], usd(held))
            self.assertEqual(ledger.spent, held + 562_000)
            self.assertEqual(ledger.actual, 562_000)
            with self.assertRaisesRegex(Stop, "already has a receipt"):
                ledger.settle(second, 200, {"model": SOL, "usage": USAGE}, [])
        with Ledger(self.ledger_path, contract, 15_000_000_000) as restored:
            self.assertEqual(restored.spent, held + 562_000)
            self.assertEqual(restored.actual, 562_000)
            self.assertNotIn("response", restored.attempts[third["attempt"]])
        self.assertEqual([row["attempt"] for row in events(self.ledger_path)
                          if row["event"] == "response"], [2, 1])

    def test_429_pauses_other_workers_and_the_retry(self):
        entered_second = threading.Event()
        settled_429 = threading.Event()
        calls = {}
        limit_time = []

        def respond(request, rows, _):
            item = rows[0]["id"]
            calls.setdefault(item, []).append(time.monotonic())
            if item == "test-0" and len(calls[item]) == 1:
                if not entered_second.wait(5):
                    raise AssertionError("two active requests expected")
                limit_time.append(time.monotonic())
                return 429, {"error": "fixture rate limit"}
            if item == "test-1":
                entered_second.set()
                if not settled_429.wait(5):
                    raise AssertionError("rate-limit receipt did not settle")
            return 200, reply(request)

        with Ledger(self.ledger_path, {"test": True}, 15_000_000_000) as ledger:
            original = ledger.settle

            def observe(attempt, status, raw, results):
                receipt = original(attempt, status, raw, results)
                if status == 429:
                    settled_429.set()
                return receipt

            with patch.object(ledger, "settle", side_effect=observe):
                results = generate.fetch_stage(
                    ledger, FakeClient(respond), "full/luna", fixture_items(3), 1, 128, workers=2,
                )
        self.assertEqual(len(results), 3)
        self.assertEqual(len(calls["test-0"]), 2)
        self.assertGreaterEqual(calls["test-0"][1] - limit_time[0], 0.98)
        self.assertGreaterEqual(calls["test-2"][0] - limit_time[0], 0.98)

    def test_one_and_six_workers_have_identical_outputs_and_stage_barriers(self):
        items = fixture_items(267)
        sample_first = calibration_sample(items)[0]["id"]
        outputs = []
        spends = []
        for workers in (1, 6):
            worker_ledger = self.path / f"ledger-{workers}.jsonl"
            output = self.path / f"decisions-{workers}.jsonl"
            another_luna_settled = threading.Event()

            def respond(request, rows, _):
                if workers == 6 and request["model"] == LUNA and rows[0]["id"] == sample_first:
                    if not another_luna_settled.wait(5):
                        raise AssertionError("expected overlapping Luna requests")
                return 200, reply(request)

            client = FakeClient(respond)
            with Ledger(worker_ledger, {"test": True}, 25_000_000_000) as ledger:
                original = ledger.settle

                def observe(attempt, status, raw, results):
                    receipt = original(attempt, status, raw, results)
                    if attempt["stage"] == "cal/luna" and attempt["ids"][0] != sample_first:
                        another_luna_settled.set()
                    return receipt

                with patch.object(ledger, "settle", side_effect=observe):
                    run_passes(
                        ledger, items,
                        lambda stage, rows, choices=None: generate.fetch_stage(
                            ledger, client, stage, rows, 15, 128, choices, workers,
                        ),
                    )
                save_decisions(output, ledger, items)
                spends.append(ledger.summary())
            trace = events(worker_ledger)
            open_stages = {}
            for row in trace:
                if row["event"] == "start":
                    self.assertTrue(not open_stages or set(open_stages.values()) == {row["stage"]})
                    open_stages[row["attempt"]] = row["stage"]
                elif row["event"] == "response":
                    open_stages.pop(row["attempt"])
            self.assertFalse(open_stages)
            first_receipt = next(row for row in trace if row["event"] == "response")
            first_returned = first_receipt["results"][0]["id"]
            if workers == 1:
                self.assertEqual(first_returned, sample_first)
            else:
                self.assertNotEqual(first_returned, sample_first)
            outputs.append(output.read_bytes())
        self.assertEqual(*outputs)
        self.assertEqual(*spends)

    def test_six_workers_skip_completed_sequential_batches_and_keep_old_hold(self):
        items = fixture_items(8)
        sequential = {"test": True, "source_sha256": generate.SEQUENTIAL_SOURCE}
        concurrent = {"test": True, "source_sha256": {"fixture": "concurrent"}}
        cap = 25_000_000_000
        called = []

        def respond(request, rows, _):
            called.append(tuple(row["id"] for row in rows))
            return 200, reply(request)

        client = FakeClient(respond)
        with Ledger(self.ledger_path, sequential, cap) as ledger:
            ledger.append({"event": "calibration"})
            generate.fetch_stage(ledger, client, "full/luna", items[:4], 2, 128)
            wire = generate.request_body(LUNA, items[4:6], 128)
            job = generate.digest(encode(["full/luna", "initial", generate.digest(wire)]).encode())
            abandoned = ledger.reserve(job, "full/luna", [row["id"] for row in items[4:6]], wire, 256)
        original = self.ledger_path.read_bytes()
        called.clear()

        with Ledger(self.ledger_path, concurrent, cap,
                    resume_sources=(generate.SEQUENTIAL_SOURCE,)) as ledger:
            result = generate.fetch_stage(ledger, client, "full/luna", items, 2, 128, workers=6)
            self.assertEqual(len(result), 8)
            self.assertEqual(ledger.spent - ledger.actual, abandoned["reserve_nusd"])
            self.assertEqual(len(ledger.attempts), 5)
        self.assertTrue(self.ledger_path.read_bytes().startswith(original))
        self.assertCountEqual(called, [("test-4", "test-5"), ("test-6", "test-7")])

    @unittest.skipUnless(os.environ.get("NAMES6D_SEQUENTIAL_LEDGER"), "real sequential ledger snapshot not supplied")
    def test_resume_real_sequential_ledger_snapshot(self):
        snapshot = Path(os.environ["NAMES6D_SEQUENTIAL_LEDGER"]).read_bytes()
        self.ledger_path.write_bytes(snapshot)
        complete_lines = snapshot[:snapshot.rfind(b"\n") + 1]
        old = events(self.ledger_path) if complete_lines == snapshot else [
            json.loads(line) for line in complete_lines.splitlines()
        ]
        header = old[0]["contract"]
        contract = generate.live_contract(b"", header["batch_size"], header["max_output_per_item"])
        # The live feed was not opened. Preserve its pinned digest and verify
        # all other request contract fields against the running code.
        contract["items_sha256"] = header["items_sha256"]
        with Ledger(self.ledger_path, contract, 25_000_000_000,
                    resume_sources=(generate.SEQUENTIAL_SOURCE,)) as ledger:
            resumed = 0
            pending = 0
            for job, attempts in ledger.jobs.items():
                if attempts[-1]["stage"] != "full/luna":
                    continue
                previous, cached = generate.batch_checkpoint(ledger, job)
                self.assertEqual(len(previous), len(attempts))
                if "response" not in attempts[-1]:
                    self.assertIsNone(cached)
                    pending += 1
                elif 200 <= attempts[-1]["response"]["http_status"] < 300:
                    self.assertEqual(cached, attempts[-1]["response"]["results"])
                    resumed += 1
            self.assertGreater(resumed, 0)
            expected = {row["attempt"]: row["reserve_nusd"] for row in old if row["event"] == "start"}
            expected.update({row["attempt"]: row["charged_nusd"] for row in old if row["event"] == "response"})
            self.assertEqual(ledger.spent, sum(expected.values()))
            self.assertEqual(ledger.notes["calibration"]["sol_selection"], "standard")
            print(f"Real sequential snapshot: {resumed} completed Luna batches reusable, "
                  f"{pending} jobs still awaiting a receipt; USD {usd(ledger.spent)} accounted.")
        self.assertTrue(self.ledger_path.read_bytes().startswith(complete_lines))
        self.assertEqual(events(self.ledger_path)[-1]["event"], "source_update")
