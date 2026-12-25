"""Concurrent Batch reservations, dependencies and recovery with fake providers."""

import contextlib
import io
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import batch
import generate
from batch import BatchPaused, BatchSession, collect_pending, strict_json
from spend import NANODOLLARS, SOL, BatchLedger, BatchPricing, ReservationStop, Stop, encode
from test_batch import FakeBatch, boise, rows
from test_live import TEST_BEARER, reply, request_rows


class ParallelBatchTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.path = self.root / "ledger.jsonl"
        self.feed = self.root / "na-feed.json"
        self.feed.write_text(encode(rows(5)), encoding="utf-8")
        self.pricing = BatchPricing.load()
        self.api = FakeBatch()
        self.contract = generate.batch_contract(self.feed.read_bytes(), SimpleNamespace(
            batch_size=1, max_output_tokens=128, batch_requests=1, loopback_port=None, published_readings=None,
        ))

    def ledger(self, limit=2):
        return generate.open_batch_ledger(self.path, self.contract, self.pricing, max_in_flight=limit)

    def session(self, ledger, hour=10, minute=0, sleep=None, request_count=1):
        return BatchSession(
            ledger, self.api,
            lambda stage, group, choices: generate.batch_request_body(stage, group, 128, choices),
            generate.accept_batch_reply, request_count, clock=lambda: boise(hour, minute), sleep=sleep,
        )

    def invoke(self, *args, sample=(), hour=10, minute=0):
        argv = ["generate.py", "--mode", "batch", "--items", str(self.feed), "--ledger", str(self.path),
                "--out", str(self.root / "decisions.jsonl"), "--batch-size", "1", "--batch-requests", "1",
                "--max-in-flight", "2", *args]
        output = io.StringIO()
        with (
            patch.object(generate.sys, "argv", argv),
            patch.object(generate, "BatchAPI", return_value=self.api),
            patch.object(generate, "stdin_key", return_value=TEST_BEARER),
            patch.object(batch.BatchSession, "now", return_value=boise(hour, minute)),
            patch("pipeline.calibration_sample", return_value=list(sample)),
            contextlib.redirect_stdout(output), contextlib.redirect_stderr(io.StringIO()),
        ):
            code = generate.main()
        self.output = output.getvalue()
        return code

    def events(self, kind):
        return [event for line in self.path.read_bytes().splitlines()
                if (event := strict_json(line))["event"] == kind]

    def test_cli_clear_closeout_overdue_refuses_unknown_id(self):
        self.assertEqual(self.invoke(hour=10), 0)
        self.assertNotEqual(self.invoke("--clear-closeout-overdue", "batch_nope", hour=10), 0)
        self.assertEqual(self.events("batch_closeout_overdue_reviewed"), [])
        self.assertEqual(self.invoke("--clear-closeout-overdue", "batch_0", hour=10), 0)
        self.assertEqual(self.events("batch_closeout_overdue_reviewed")[0]["batch_id"], "batch_0")

    def test_cli_runs_at_any_hour_and_cancels_only_on_request(self):
        self.assertEqual(self.invoke(hour=22), 0)
        self.assertEqual(len(self.api.jobs), 2)
        for hour, minute in ((23, 30), (23, 59), (0, 1), (3, 0)):
            self.assertEqual(self.invoke(hour=hour, minute=minute), 0)
            self.assertFalse(self.events("batch_cancel_requested"))
        cancel = self.api.cancel

        def finish(batch_id):
            cancel(batch_id)
            self.api.complete(batch_id, omit=(0,), state="cancelled")
            return self.api.jobs[batch_id].copy()

        with patch.object(self.api, "cancel", side_effect=finish):
            self.assertEqual(self.invoke("--collect-and-cancel", hour=3), 0)
        self.assertEqual(len(self.events("batch_cancel_requested")), 2)
        self.assertEqual(len(self.api.jobs), 2)

    def test_cli_fills_slots_collects_out_of_order_and_respects_dependencies(self):
        self.assertEqual(self.invoke(), 0)
        first, second = self.events("batch_start")
        self.assertEqual([first["stage"], second["stage"]], ["full/luna", "full/luna"])
        self.assertEqual(first["requests"][0]["ids"], ["test-0"])
        self.assertEqual(second["requests"][0]["ids"], ["test-1"])
        self.assertEqual(self.invoke(), 0)
        self.assertEqual(len(self.api.jobs), 2)
        self.api.complete("batch_1")
        self.assertEqual(self.invoke(), 0)
        sol = self.events("batch_start")[-1]
        self.assertEqual((sol["stage"], sol["requests"][0]["ids"]), ("full/sol", ["test-1"]))

        def disagree(request):
            return reply(request["body"], [
                {"id": row["id"], "decision": "read", "ipa": "bˈʊsi", "context_dependent": False}
                for row in request_rows(request["body"])
            ])

        self.api.complete("batch_2", disagree)
        self.assertEqual(self.invoke(), 0)
        judge = self.events("batch_start")[-1]
        self.assertEqual((judge["stage"], judge["requests"][0]["ids"]), ("full/judge", ["test-1"]))
        with self.ledger() as ledger:
            self.assertEqual(set(ledger.pending_batches), {first["key"], judge["key"]})
            self.assertEqual(ledger.collected_batches, 2)
        self.assertEqual([event["batch"]["id"] for event in self.events("batch_terminal")],
                         ["batch_1", "batch_2"])

    def test_split_calibration_can_fill_slots_before_graduating_to_full_work(self):
        self.assertEqual(self.invoke(sample=rows(5)), 0)
        self.assertEqual([row["stage"] for row in self.events("batch_start")], ["cal/luna", "cal/luna"])
        self.api.complete("batch_0")
        self.assertEqual(self.invoke(sample=rows(5)), 0)
        self.assertEqual(self.events("batch_start")[-1]["stage"], "cal/sol")
        self.assertFalse(self.events("batch_calibration"))

    def test_budget_includes_all_open_reservations(self):
        def spec(number):
            return {"body": {"model": SOL, "max_output_tokens": 7_000_000},
                    "custom_id": str(number), "ids": [f"test-{number}"]}

        with self.ledger(limit=3) as ledger:
            for number in range(2):
                ledger.reserve_batch(str(number), "full/sol", [spec(number)], "test-file-hash")
            reserved = sum(ledger.in_flight_reserves().values())
            self.assertGreater(reserved, 70 * NANODOLLARS)
            self.assertEqual(reserved, ledger.spent)
            with self.assertRaises(ReservationStop) as stopped:
                ledger.reserve_batch("third", "full/sol", [spec(2)], "test-file-hash")
            self.assertEqual(stopped.exception.event["limits"], ["blind"])
            self.assertEqual(len(ledger.pending_batches), 2)
            self.assertEqual(ledger.spent, reserved)
        self.assertEqual(self.api.calls, [])

    def test_lowering_the_slot_limit_opens_existing_jobs_without_admitting_more(self):
        self.assertEqual(self.invoke(), 0)
        self.assertEqual(len(self.api.jobs), 2)
        with self.ledger(limit=1) as ledger:
            self.assertEqual(len(ledger.pending_batches), 2)
        self.api.complete("batch_1")
        self.assertEqual(self.invoke("--max-in-flight", "1"), 0)
        with self.ledger(limit=1) as ledger:
            self.assertEqual(len(ledger.pending_batches), 1)
        self.assertEqual(len(self.api.jobs), 2)
        self.assertEqual(self.invoke("--max-in-flight", "11"), 2)

    def test_validation_failure_pauses_this_session_and_the_next_can_retry(self):
        self.assertEqual(self.invoke(), 0)
        self.api.complete("batch_0", state="failed")
        self.api.jobs["batch_0"]["errors"] = {"data": [{"code": "token_limit_exceeded"}]}
        self.api.complete("batch_1")
        self.assertEqual(self.invoke(), 0)
        self.assertEqual(len(self.api.jobs), 2)
        self.assertEqual([line for line in self.output.splitlines() if "failed validation" in line],
                         ["Batch batch_0 failed validation (token_limit_exceeded). New submissions paused for this session."])
        with self.ledger() as ledger:
            self.assertFalse(ledger.pending_batches)
            self.assertEqual(set(ledger.stage_progress("full/luna")[0]), {"test-1"})
            self.assertEqual(ledger.stage_progress("full/luna")[1], set())
            self.assertEqual(ledger.spent, ledger.actual)
        self.assertEqual(self.invoke(), 0)
        retry = self.events("batch_start")[2]
        self.assertEqual((retry["stage"], retry["requests"][0]["ids"]), ("full/luna", ["test-0"]))
        self.assertEqual(len(self.api.jobs), 4)

    def test_trend_stop_keeps_collecting_other_jobs(self):
        self.assertEqual(self.invoke(), 0)
        self.api.complete("batch_1")
        with patch.dict("pipeline.STAGE_CAP_NUSD", blind=0):
            self.assertEqual(self.invoke(), 3)
        stop, = self.events("projection_stop")
        with self.ledger() as ledger:
            self.assertEqual(len(ledger.pending_batches), 1)
            self.assertGreater(ledger.spent, ledger.actual)
            self.assertEqual(ledger.cap_stop["stop_id"], stop["stop_id"])
        self.api.complete("batch_0")
        self.assertEqual(self.invoke("--collect-only"), 3)
        with self.ledger() as ledger:
            self.assertFalse(ledger.pending_batches)
            self.assertEqual(ledger.spent, ledger.actual)
            self.assertEqual(ledger.collected_batches, 2)
            self.assertEqual(ledger.cap_stop["stop_id"], stop["stop_id"])
            self.assertNotIn("test-0", ledger.cap_stop["remaining_ids_by_stage"]["luna"])
        self.assertEqual(len(self.api.jobs), 2)

    def test_closeout_cancels_all_active_jobs_and_keeps_partial_receipts(self):
        with self.ledger(limit=3) as ledger:
            for _ in range(3):
                with self.assertRaises(BatchPaused):
                    self.session(ledger, request_count=2).fetch("full/luna", rows(6), 1)
            self.api.complete("batch_1")

            def finish(_):
                self.assertEqual([job for method, job in self.api.calls if method == "cancel"], ["batch_0", "batch_2"])
                self.api.complete("batch_0", state="cancelled", omit=(1,))
                self.api.complete("batch_2", state="cancelled", omit=(0, 1))

            session = self.session(ledger, hour=23, minute=30, sleep=finish)
            collect_pending(ledger, lambda _: session, session, closeout=True)
            self.assertFalse(ledger.pending_batches)
            accepted, blocked = ledger.stage_progress("full/luna")
            self.assertEqual(set(accepted), {"test-0", "test-2", "test-3"})
            self.assertEqual(blocked, set())
            self.assertEqual(ledger.spent, ledger.actual)
            self.assertGreater(ledger.actual, 0)
        self.assertEqual({event["batch"]["status"] for event in self.events("batch_terminal")},
                         {"completed", "cancelled"})

    def test_a11_ledger_with_one_provider_job_opens_and_collects(self):
        predecessor = self.contract | {
            "source_sha256": (generate.pre_gemini(self.contract["source_sha256"]) | generate.PRE_PARALLEL_TRANSPORT
                              | generate.PRE_PARALLEL_SOURCE),
        }
        with BatchLedger(self.path, predecessor, self.pricing, max_in_flight=1) as old:
            old.append({"event": "batch_calibration", "ids": []})
            with self.assertRaises(BatchPaused):
                self.session(old).fetch("full/luna", rows(1), 1)
            reserved = old.spent
        with self.ledger() as ledger:
            self.assertEqual(ledger.spent, reserved)
            self.assertEqual(ledger.pending_batch["batch_submitted"]["batch_id"], "batch_0")
            self.api.complete("batch_0")
            self.session(ledger).collect()
        with self.ledger() as ledger:
            self.assertFalse(ledger.pending_batches)
            self.assertEqual(set(ledger.stage_progress("full/luna")[0]), {"test-0"})
        self.assertEqual(len(self.events("source_update")), 1)
        self.assertEqual(len(self.api.jobs), 1)

    def test_a12_migration_event_replays_before_opening_the_new_source(self):
        a11 = generate.pre_gemini(self.contract["source_sha256"]) | generate.PRE_PARALLEL_TRANSPORT | generate.PRE_PARALLEL_SOURCE
        a12 = a11 | generate.PRE_QUEUE_RETRY_SOURCE | {
            "batch.py": "77ea41e6de4ba71f18cfc26fd40befccf7d59f63f8da2e8e136abd3fb942e6fc",
        }
        with BatchLedger(self.path, self.contract | {"source_sha256": a11}, self.pricing) as old:
            with self.assertRaises(BatchPaused):
                self.session(old).fetch("full/luna", rows(1), 1)
            reserved = old.spent
        with BatchLedger(self.path, self.contract | {"source_sha256": a12},
                         self.pricing, resume_sources=(a11,)) as upgraded:
            self.assertEqual(upgraded.spent, reserved)
        with self.ledger() as ledger:
            self.assertEqual(ledger.active_contract, ledger.contract)
            self.assertEqual(ledger.pending_batch["batch_submitted"]["batch_id"], "batch_0")
            self.assertEqual(ledger.spent, reserved)
        self.assertEqual(len(self.events("source_update")), 2)

    def test_lost_create_reply_recovers_one_of_several_jobs_without_resubmitting(self):
        with self.ledger() as ledger:
            with self.assertRaises(BatchPaused):
                self.session(ledger).fetch("full/luna", rows(2), 1)
            self.api.lose_create_reply = True
            with self.assertRaisesRegex(Stop, "lost the create reply"):
                self.session(ledger).fetch("full/luna", rows(2), 1)
            reserved = ledger.spent
        with self.ledger() as ledger:
            self.assertEqual(ledger.spent, reserved)
            self.assertEqual(ledger.in_flight_ids("full/luna"), {"test-0", "test-1"})
            self.api.complete("batch_1")
            session = self.session(ledger)
            collect_pending(ledger, lambda _: session, session)
            self.assertEqual(ledger.in_flight_ids("full/luna"), {"test-0"})
            self.assertEqual(set(ledger.stage_progress("full/luna")[0]), {"test-1"})
            self.assertGreater(ledger.spent, ledger.actual)
        self.assertEqual([job for method, job in self.api.calls if method == "create"], ["batch_0", "batch_1"])
