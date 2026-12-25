"""Batch safety checks with in-process fixtures and a loopback HTTP transport."""

import contextlib
import io
import tempfile
import threading
import unittest
from datetime import datetime, timedelta, timezone
from email import policy
from email.parser import BytesParser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import batch
import generate
import spend
from batch import BatchAPI, BatchHTTPError, BatchPaused, BatchSession, strict_json
from pipeline import (
    PublishedSelection, batch_projection, batch_receipt_rates, check_batch_projection,
    decisions, judge_candidates, run_batch_passes,
)
from spend import (
    BOISE, FRAMING_TOKENS, HAIKU, LUNA, NANODOLLARS, SOL, BatchLedger, BatchPricing, Stop,
    check_window, closeout_started, encode,
)
from test_live import TEST_BEARER, USAGE, fixture_items, reply, request_payload, request_rows


def boise(hour, minute=0):
    return datetime(2026, 12, 20, hour, minute, tzinfo=BOISE)


def rows(count):
    return [row | {"frequency": 25} for row in fixture_items(count)]


def jsonl(records):
    return "".join(encode(row) + "\n" for row in records).encode()


class FakeBatch:
    def __init__(self):
        self.files = {}
        self.jobs = {}
        self.calls = []
        self.lose_create_reply = False
        self.fail_before_create = False

    def upload(self, data):
        name = f"file-input-{len(self.files)}"
        self.files[name] = data
        self.calls.append(("upload", name))
        return name

    def create(self, input_file, key):
        name = f"batch_{len(self.jobs)}"
        self.calls.append(("create", name))
        if self.fail_before_create:
            raise Stop("fixture did not receive create")
        self.jobs[name] = {
            "id": name, "status": "validating", "input_file_id": input_file,
            "endpoint": "/v1/responses", "completion_window": "24h",
            "metadata": {"voice_names_batch": key},
        }
        if self.lose_create_reply:
            raise Stop("fixture lost the create reply")
        return self.jobs[name].copy()

    def retrieve(self, batch_id):
        self.calls.append(("retrieve", batch_id))
        return self.jobs[batch_id].copy()

    def cancel(self, batch_id):
        self.calls.append(("cancel", batch_id))
        self.jobs[batch_id]["status"] = "cancelling"
        return self.jobs[batch_id].copy()

    def list_page(self, after):
        self.calls.append(("list", after))
        return {"data": list(self.jobs.values()), "has_more": False}

    def file_content(self, file_id):
        self.calls.append(("file", file_id))
        return self.files[file_id]

    def requests(self, job="batch_0"):
        data = self.files[self.jobs[job]["input_file_id"]]
        return [strict_json(line) for line in data.splitlines()]

    def complete(self, job, answer=None, *, state="completed", expire=(), omit=(), aggregate=True):
        answer = answer or (lambda request: reply(request["body"]))
        document = self.jobs[job]
        requests = self.requests(job)
        document["status"] = state
        if state == "failed":
            document.update(request_counts={"total": 0, "completed": 0, "failed": 0},
                            errors={"data": [{"code": "invalid_jsonl", "line": 1}]})
            return
        output, errors = [], []
        for index, request in enumerate(requests):
            custom_id = request["custom_id"]
            if index in expire:
                errors.append({"custom_id": custom_id, "response": None,
                               "error": {"code": "batch_expired"}})
            elif index not in omit:
                output.append({
                    "custom_id": custom_id, "error": None,
                    "response": {"status_code": 200, "request_id": f"req-{index}", "body": answer(request)},
                })
        for kind, records in (("output", output), ("error", errors)):
            if records:
                file_id = f"file-{kind}-{job}"
                document[kind + "_file_id"] = file_id
                self.files[file_id] = jsonl(reversed(records))
        document["request_counts"] = {
            "total": len(requests), "completed": len(output), "failed": len(errors) + len(omit),
        }
        if aggregate:
            usage = [row["response"]["body"].get("usage") or {} for row in output]
            document["usage"] = {
                field: sum(row.get(field, 0) for row in usage)
                for field in ("input_tokens", "output_tokens")
            }


class BatchTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.path = self.root / "run.jsonl"
        self.pricing = BatchPricing.load()
        self.api = FakeBatch()

    def ledger(self):
        return BatchLedger(self.path, {"items_sha256": "test-fixed-slate"}, self.pricing)

    def session(self, ledger, count=100, clock=lambda: boise(10)):
        return BatchSession(
            ledger, self.api,
            lambda stage, group, choices: generate.batch_request_body(stage, group, 128, choices),
            generate.accept_batch_reply, count, clock,
        )

    def submit(self, ledger, stage, items, size=1, choices=None):
        with self.assertRaises(BatchPaused) as paused:
            self.session(ledger).fetch(stage, items, size, choices)
        self.assertIn("Submitted", str(paused.exception))

    def events(self, kind):
        return [row for line in self.path.read_bytes().splitlines()
                if (row := strict_json(line))["event"] == kind]

    def test_pricing_record_and_cache_receipt(self):
        self.assertEqual(self.pricing.record["openai"]["date_read"], "2026-12-20")
        self.assertEqual(self.pricing.rate("openai", LUNA)[:3], (50, 5, 250))
        self.assertEqual(self.pricing.rate("openai", SOL)[:3], (1000, 50, 5000))
        self.assertEqual(self.pricing.rate("openai", SOL, 272001)[:3], (2000, 100, 7500))
        request = {"provider": "openai", "model": SOL}
        usage = USAGE | {"input_tokens_details": {
            "cached_tokens": 20, "cache_write_tokens": 15,
            "cache_write_tokens_details": {"ttl_30m_tokens": 10, "ttl_12h_tokens": 5},
        }}
        actual = self.pricing.usage(request, {"model": SOL, "usage": usage})
        self.assertEqual(actual["cost_nusd"], 65 * 1000 + 20 * 50 + 10 * 1250 + 5 * 2500 + 40 * 5000)
        self.assertEqual(actual["reasoning_tokens"], 10)
        fractional = self.pricing.usage({"provider": "openai", "model": LUNA}, {
            "model": LUNA, "usage": {"input_tokens": 1, "output_tokens": 0, "input_tokens_details": {
                "cache_write_tokens": 1, "cache_write_tokens_details": {"ttl_30m_tokens": 1},
            }},
        })
        self.assertEqual((fractional["cost_nusd"], fractional["cost_pusd"]), (63, 62500))

    def test_compact_payload_preserves_all_old_fields_for_blind_and_judge(self):
        group = rows(3)
        group[0].update(target="Café", label="Café Road", admin=["US", "New Mexico", "Mexico"],
                        examples=["Café Road", "Café Creek", "Café Heights"],
                        language_flags=["es", "fr"], language_by_country={"Canada": ["fr"], "Mexico": ["es"]})
        group[1].update(admin=["US", "Idaho"], language_flags=[], language_by_country={})
        group[2].update(admin=["US", "New Mexico", "Mexico"])
        for stage, choices in (
            ("full/luna", None),
            ("full/judge", {row["id"]: {"c0": "bˈɔɪsi", "c1": "kˈæʃ"} for row in group}),
        ):
            with self.subTest(stage=stage):
                current = generate.batch_request_body(stage, group, 128, choices)
                previous = strict_json(generate.request_body(current["model"], group, 128, choices))
                self.assertEqual(request_payload(current), request_payload(previous))
                self.assertEqual(current["text"], previous["text"])
                self.assertEqual(current["max_output_tokens"], previous["max_output_tokens"])
                self.assertEqual(current["input"][0]["content"][0]["text"],
                                 previous["input"][0]["content"] + "\n" + generate.BATCH_CONTEXT_NOTE)
                wire = strict_json(current["input"][1]["content"])
                self.assertEqual(wire["areas"], ["US", "New Mexico", "Mexico", "Idaho"])
                self.assertEqual(wire["contexts"], [[0, 1, 2], [0, 3]])
                self.assertEqual([item.get("lang") for item in wire["items"]], [0, 1, None])
                self.assertIn("Café", current["input"][1]["content"])

    def test_batch_packs_by_admin_in_stable_stage_order(self):
        items = rows(6)
        for index, area in enumerate(("Utah", "Idaho", "Utah", "Idaho", "Texas", "Utah")):
            items[index]["admin"] = ["US", area]
        with self.ledger() as ledger:
            with self.assertRaises(BatchPaused):
                self.session(ledger, count=2).fetch("cal/luna", items, 2)
            requests = self.api.requests()
            self.assertEqual([request["ids"] for request in ledger.pending_batch["requests"]], [
                ["test-1", "test-3"], ["test-4", "test-0"],
            ])
            self.assertEqual([request_payload(request["body"])["contexts"] for request in requests],
                             [[["US", "Idaho"]], [["US", "Texas"], ["US", "Utah"]]])
            self.api.complete("batch_0")
            session = self.session(ledger)
            session.collect()
            with self.assertRaises(BatchPaused):
                session.fetch("cal/luna", items, 2)
            self.assertEqual([row["id"] for row in request_rows(self.api.requests("batch_1")[0]["body"])],
                             ["test-2", "test-5"])

    def test_shared_region_keeps_each_items_ordered_admin_tail(self):
        items = rows(3)
        items[0]["admin"] = ["US", "Idaho", "Canada", "Alberta"]
        items[1]["admin"] = ["US", "Idaho", "Canada", "Quebec"]
        items[2]["admin"] = ["US", "Utah", "Idaho"]
        body = generate.batch_request_body("full/luna", items, 128, None)
        wire = strict_json(body["input"][1]["content"])
        self.assertEqual(wire["contexts"], [[0, 1, 2], [0, 5, 1]])
        self.assertEqual([row.get("extra") for row in wire["items"]], [[3], [4], None])
        self.assertEqual(request_payload(body), generate.request_input(items, None))

    def test_high_case_ignores_cache_read_discount_and_retains_observed_write_premium(self):
        with self.ledger() as ledger:
            self.submit(ledger, "cal/sol", rows(1))
            self.api.complete("batch_0", lambda request: reply(request["body"], usage={
                "input_tokens": 100, "output_tokens": 40,
                "input_tokens_details": {"cached_tokens": 60, "cache_write_tokens": 10,
                                         "cache_write_tokens_details": {"ttl_30m_tokens": 10}},
            }))
            self.session(ledger).collect()
            trend, high, count = batch_receipt_rates(ledger, {"test-0": "word/25+"})["sol", "word/25+"]
            self.assertEqual((trend, high, count), (245500, 302500, 1))

    def test_submit_poll_and_reverse_order_collection_across_three_sessions(self):
        items = rows(2)
        with self.ledger() as ledger:
            self.submit(ledger, "cal/luna", items)
            requests = self.api.requests()
            reserve = 0
            for request in requests:
                self.assertEqual((request["method"], request["url"]), ("POST", "/v1/responses"))
                self.assertNotIn("service_tier", request["body"])
                self.assertEqual(request["body"]["prompt_cache_options"], {"mode": "explicit", "ttl": "30m"})
                first, last = request["body"]["input"]
                self.assertEqual(first["role"], "developer")
                self.assertEqual(first["content"][0]["prompt_cache_breakpoint"], {"mode": "explicit"})
                self.assertEqual(last["role"], "user")
                reserve += (len(encode(request["body"])) + FRAMING_TOKENS) * 125 + 128 * 250
            self.assertEqual(ledger.spent, reserve)
            self.assertEqual(len({request["custom_id"] for request in requests}), 2)
        with self.ledger() as ledger:
            self.assertEqual(ledger.spent, reserve)
            self.api.jobs["batch_0"]["status"] = "in_progress"
            with self.assertRaisesRegex(BatchPaused, "in_progress"):
                self.session(ledger).collect()
        self.api.complete("batch_0")
        with self.ledger() as ledger:
            session = self.session(ledger)
            session.collect()
            self.assertEqual(set(session.fetch("cal/luna", items, 1)), {"test-0", "test-1"})
            self.assertEqual(ledger.spent, 2 * 14100)
            self.assertEqual(ledger.actual, ledger.spent)
            self.assertEqual(ledger.collected_batches, 1)
        before = self.path.read_bytes()
        with self.ledger() as ledger:
            self.session(ledger).collect()
        self.assertEqual(before, self.path.read_bytes())
        self.assertEqual(sum(name == "create" for name, _ in self.api.calls), 1)
        terminal, = self.events("batch_terminal")
        self.assertEqual(terminal["responses"][0]["openai_request_id"], "req-0")

    def test_expiration_retries_only_explicit_and_reconciled_missing_ids(self):
        items = rows(3)
        with self.ledger() as ledger:
            self.submit(ledger, "cal/sol", items)
        self.api.complete("batch_0", state="expired", expire=(1,), omit=(2,))
        with self.ledger() as ledger:
            self.session(ledger).collect()
            self.assertEqual(ledger.spent, 281000)
            self.submit(ledger, "cal/sol", items)
        requests = self.api.requests("batch_1")
        self.assertEqual([request_rows(request["body"])[0]["id"] for request in requests],
                         ["test-1", "test-2"])
        self.assertFalse({request["custom_id"] for request in requests}
                         & {request["custom_id"] for request in self.api.requests()})
        self.api.complete("batch_1")
        with self.ledger() as ledger:
            self.session(ledger).collect()
            self.assertEqual(ledger.actual, 3 * 281000)
            self.assertEqual(ledger.actual, ledger.spent)
            self.assertEqual(len(self.session(ledger).fetch("cal/sol", items, 1)), 3)

    def test_unreconciled_missing_output_keeps_its_hold(self):
        items = rows(2)
        with self.ledger() as ledger:
            self.submit(ledger, "cal/sol", items)
        self.api.complete("batch_0", omit=(1,), aggregate=False)
        with self.ledger() as ledger:
            self.session(ledger).collect()
            accepted, held = ledger.stage_progress("cal/sol")
            self.assertEqual(set(accepted), {"test-0"})
            self.assertEqual(held, {"test-1"})
            self.assertEqual(ledger.spent - ledger.actual, ledger.attempts[2]["reserve_nusd"])
            self.assertEqual(self.session(ledger).fetch("cal/sol", items, 1), accepted)

    def test_repeated_unexecuted_requests_release_reservations_and_stay_ready(self):
        for state in ("failed", "expired"):
            with self.subTest(state=state):
                self.path = self.root / f"{state}.jsonl"
                self.api = FakeBatch()
                items = rows(1)
                with self.ledger() as ledger:
                    self.submit(ledger, "cal/luna", items)
                for job in ("batch_0", "batch_1"):
                    self.api.complete(job, state=state, expire=(0,))
                    with self.ledger() as ledger:
                        self.session(ledger).collect()
                        self.assertEqual(ledger.spent, 0)
                        self.assertEqual(ledger.actual, 0)
                        self.assertEqual(ledger.stage_progress("cal/luna"), ({}, set()))
                        self.submit(ledger, "cal/luna", items)
                self.assertEqual(len(self.events("batch_start")), 3)
                self.assertTrue(all(event["responses"][0]["disposition"] == "not_executed"
                                    for event in self.events("batch_terminal")))
                self.api.complete("batch_2")
                with self.ledger() as ledger:
                    self.session(ledger).collect()
                    self.assertEqual(set(ledger.stage_progress("cal/luna")[0]), {"test-0"})

    def test_billed_failed_requests_still_exhaust_the_attempt_limit(self):
        items = rows(1)
        for number in range(2):
            with self.ledger() as ledger:
                self.submit(ledger, "cal/luna", items)
            self.api.complete(
                f"batch_{number}", lambda request: reply(request["body"], rows=[]) | {"status": "failed"},
            )
            with self.ledger() as ledger:
                self.session(ledger).collect()
                accepted, blocked = ledger.stage_progress("cal/luna")
                self.assertFalse(accepted)
                self.assertEqual(blocked, {"test-0"} if number else set())
                self.assertGreater(ledger.actual, 0)
                self.assertEqual(ledger.spent, ledger.actual)
        with self.ledger() as ledger:
            self.assertEqual(self.session(ledger).fetch("cal/luna", items, 1), {})
        self.assertEqual(len(self.events("batch_start")), 2)

    def test_validation_failure_with_execution_evidence_keeps_its_reservation(self):
        with self.ledger() as ledger:
            self.submit(ledger, "cal/luna", rows(1))
            reserved = ledger.spent
            self.api.complete("batch_0", state="failed")
            self.api.jobs["batch_0"]["in_progress_at"] = 1
            with self.assertRaisesRegex(Stop, "inconsistent execution evidence"):
                self.session(ledger).collect()
            self.assertEqual(ledger.spent, reserved)
            self.assertEqual(ledger.stage_progress("cal/luna"), ({}, {"test-0"}))
        self.assertFalse(self.events("batch_terminal"))

    def test_billed_partial_response_repairs_only_rejected_item(self):
        items = rows(2)
        with self.ledger() as ledger:
            self.submit(ledger, "cal/luna", items, 2)
        self.api.complete("batch_0", lambda request: reply(request["body"], [
            {"id": items[0]["id"], "decision": "read", "ipa": "bˈɔɪsi", "context_dependent": False},
        ]))
        with self.ledger() as ledger:
            self.session(ledger).collect()
            self.assertEqual(ledger.actual, 14100)
            self.submit(ledger, "cal/luna", items, 2)
        request, = self.api.requests("batch_1")
        self.assertEqual([row["id"] for row in request_rows(request["body"])], ["test-1"])
        self.api.complete("batch_1")
        with self.ledger() as ledger:
            self.session(ledger).collect()
            self.assertEqual(ledger.actual, 28200)
            self.assertEqual(len(self.session(ledger).fetch("cal/luna", items, 2)), 2)

    def test_lost_create_reply_recovers_existing_job_without_duplicate_charge(self):
        self.api.lose_create_reply = True
        with self.ledger() as ledger:
            with self.assertRaisesRegex(Stop, "lost the create reply"):
                self.session(ledger).fetch("cal/luna", rows(1), 1)
            reserve = ledger.spent
            self.assertNotIn("batch_submitted", ledger.pending_batch)
        self.api.complete("batch_0")
        with self.ledger() as ledger:
            self.assertEqual(ledger.spent, reserve)
            self.session(ledger).collect()
            self.assertEqual(ledger.actual, 14100)
        self.assertEqual([name for name, _ in self.api.calls], ["upload", "create", "list", "retrieve", "file"])

    def test_missing_create_in_listing_keeps_reservation_and_wont_repost(self):
        self.api.fail_before_create = True
        with self.ledger() as ledger:
            with self.assertRaises(Stop):
                self.session(ledger).fetch("cal/luna", rows(1), 1)
            reserve = ledger.spent
        with self.ledger() as ledger:
            with self.assertRaisesRegex(Stop, "outcome is unresolved"):
                self.session(ledger).collect()
            self.assertEqual(ledger.spent, reserve)
        self.assertEqual([name for name, _ in self.api.calls], ["upload", "create", "list"])

    def test_aggregate_mismatch_keeps_batch_open(self):
        with self.ledger() as ledger:
            self.submit(ledger, "cal/luna", rows(1))
        self.api.complete("batch_0")
        self.api.jobs["batch_0"]["usage"]["output_tokens"] += 1
        with self.ledger() as ledger:
            reserve = ledger.spent
            with self.assertRaisesRegex(Stop, "aggregate usage"):
                self.session(ledger).collect()
            self.assertEqual(ledger.spent, reserve)
            self.assertIsNotNone(ledger.pending_batch)
            self.assertEqual(ledger.actual, 0)
        self.assertEqual(self.events("batch_terminal"), [])

    def test_duplicate_custom_id_refuses_to_settle(self):
        with self.ledger() as ledger:
            self.submit(ledger, "cal/luna", rows(1))
        self.api.complete("batch_0")
        data = self.api.files["file-output-batch_0"]
        self.api.files["file-output-batch_0"] += data
        with self.ledger() as ledger:
            with self.assertRaisesRegex(Stop, "duplicate or foreign"):
                self.session(ledger).collect()
            self.assertGreater(ledger.spent, 0)
            self.assertEqual(ledger.actual, 0)

    def test_unpriceable_receipt_halts_dispatch_across_sessions(self):
        with self.ledger() as ledger:
            self.submit(ledger, "cal/luna", rows(1))
        self.api.complete("batch_0", lambda request: reply(request["body"], usage=None), aggregate=False)
        with self.ledger() as ledger:
            with self.assertRaisesRegex(Stop, "could not be priced"):
                self.session(ledger).collect()
        with self.ledger() as ledger:
            self.assertTrue(ledger.halted)
            with self.assertRaisesRegex(Stop, "ledger halted"):
                self.session(ledger).fetch("cal/sol", rows(1), 1)
        self.assertEqual(len(self.events("batch_start")), 1)

    def test_out_of_bound_usage_records_actual_charge_and_halts(self):
        with self.ledger() as ledger:
            self.submit(ledger, "cal/sol", rows(1))
        self.api.complete("batch_0", lambda request: reply(
            request["body"], usage={"input_tokens": 100, "output_tokens": 129},
        ))
        with self.ledger() as ledger:
            with self.assertRaisesRegex(Stop, "exceeded its reservation"):
                self.session(ledger).collect()
            self.assertEqual(ledger.actual, 100 * 1000 + 129 * 5000)
            self.assertTrue(ledger.halted)

    def test_torn_terminal_append_can_be_recollected_once(self):
        with self.ledger() as ledger:
            self.submit(ledger, "cal/luna", rows(1))
        self.api.complete("batch_0")
        with self.path.open("ab") as stream:
            stream.write(b'{"event":"batch_terminal","responses":[')
        with self.ledger() as ledger:
            self.session(ledger).collect()
            self.assertEqual(ledger.actual, 14100)
        self.assertEqual(len(self.events("batch_terminal")), 1)

    def test_window_boundaries_in_mountain_time_and_utc(self):
        operations = ("submit", "collect", "closeout")
        instants = (
            boise(0), boise(2), boise(3), boise(7, 59), boise(8), boise(22), boise(23, 29), boise(23, 30),
            boise(23, 45), boise(23, 59), boise(0) + timedelta(days=1), boise(0, 1) + timedelta(days=1),
        )
        with self.ledger() as ledger:
            for instant in instants:
                utc = instant.astimezone(timezone.utc)
                for operation in operations:
                    with self.subTest(operation=operation, instant=instant):
                        check_window(ledger, operation, utc)
                self.assertFalse(closeout_started(instant))
            summer = datetime(2026, 7, 1, 14, tzinfo=timezone.utc)
            check_window(ledger, "submit", summer)
        self.assertEqual(self.events("window_refusal"), [])

    def test_session_spans_midnight_without_automatic_closeout(self):
        for start in (boise(23, 59), boise(0, 1)):
            with self.subTest(start=start):
                self.api = FakeBatch()
                self.path.unlink(missing_ok=True)
                current = start
                with self.ledger() as ledger:
                    session = self.session(ledger, clock=lambda: current)
                    with self.assertRaisesRegex(BatchPaused, "Submitted"):
                        session.fetch("cal/luna", rows(1), 1)
                    self.api.jobs["batch_0"]["status"] = "in_progress"
                    current += timedelta(minutes=2)
                    with self.assertRaisesRegex(BatchPaused, "is in_progress"):
                        session.collect()
                    self.assertFalse([call for call in self.api.calls if call[0] == "cancel"])
                    self.assertFalse(self.events("batch_cancel_requested"))
                    self.api.complete("batch_0")
                    session.collect()
                    self.assertIsNone(ledger.pending_batch)
                    self.assertEqual(self.events("batch_closeout_overdue"), [])

    def test_explicit_closeout_works_at_any_hour(self):
        with self.ledger() as ledger:
            self.submit(ledger, "cal/luna", rows(1))
        self.api.jobs["batch_0"]["status"] = "in_progress"
        with self.ledger() as ledger:
            session = self.session(ledger, clock=lambda: boise(3))
            session.sleep = lambda _: self.api.complete("batch_0", omit=(0,), state="cancelled")
            session.collect(closeout=True)
            self.assertIsNone(ledger.pending_batch)
        self.assertEqual([call for call in self.api.calls if call[0] == "cancel"], [("cancel", "batch_0")])

    def test_poll_runs_through_the_night(self):
        with self.ledger() as ledger:
            self.submit(ledger, "cal/luna", rows(1))
            with self.assertRaisesRegex(BatchPaused, "is validating"):
                self.session(ledger, clock=lambda: boise(3)).collect()
        self.assertEqual([name for name, _ in self.api.calls], ["upload", "create", "retrieve"])

    def test_end_of_day_cancels_collects_and_requeues_only_unfinished_across_days(self):
        items = rows(2)
        with self.ledger() as ledger:
            self.submit(ledger, "cal/luna", items)
        self.api.jobs["batch_0"]["status"] = "in_progress"
        current = boise(23, 30)

        def wait(seconds):
            nonlocal current
            current += timedelta(seconds=seconds)
            self.api.complete("batch_0", omit=(1,), state="cancelled")

        with self.ledger() as ledger:
            session = self.session(ledger, clock=lambda: current)
            session.sleep = wait
            session.collect(closeout=True)
            self.assertIsNone(ledger.pending_batch)
            self.assertEqual(ledger.actual, 14100)
            self.assertEqual(ledger.spent, 14100)
        event, = self.events("batch_terminal")
        self.assertEqual(event["cancelled_unfinished_ids"], ["test-1"])
        self.assertEqual([name for name, _ in self.api.calls], [
            "upload", "create", "retrieve", "cancel", "retrieve", "file",
        ])
        with self.ledger() as ledger:
            morning = self.session(ledger, clock=lambda: boise(8) + timedelta(days=1))
            with self.assertRaisesRegex(BatchPaused, "Submitted"):
                morning.fetch("cal/luna", items, 1)
            request, = self.api.requests("batch_1")
            self.assertEqual([r["id"] for r in request_rows(request["body"])], ["test-1"])
            self.api.complete("batch_1")
            morning.collect()
            self.assertEqual(ledger.actual, 28200)

    def test_second_cancelled_attempt_does_not_exhaust_requeue(self):
        items = rows(1)
        with self.ledger() as ledger:
            for number in range(2):
                self.submit(ledger, "cal/luna", items)
                self.api.complete(f"batch_{number}", omit=(0,), state="cancelled")
                self.session(ledger).collect()
                self.assertEqual(ledger.spent, 0)
            self.submit(ledger, "cal/luna", items)
        self.assertEqual(len(self.events("batch_start")), 3)

    def test_explicit_closeout_keeps_polling_across_midnight(self):
        with self.ledger() as ledger:
            self.submit(ledger, "cal/luna", rows(1))
            current = boise(23, 59)
            waits = []

            def wait(seconds):
                nonlocal current
                current += timedelta(seconds=seconds)
                waits.append(current)
                if current.date() > boise(0).date():
                    self.api.complete("batch_0", omit=(0,), state="cancelled")

            session = self.session(ledger, clock=lambda: current)
            session.sleep = wait
            session.collect(closeout=True)
            self.assertIsNone(ledger.pending_batch)
            self.assertTrue(waits and waits[-1].date() > boise(0).date())
            self.assertEqual(self.events("batch_closeout_unconfirmed"), [])
            self.assertEqual([call for call in self.api.calls if call[0] == "cancel"], [("cancel", "batch_0")])


    def test_closeout_attempts_cancel_when_initial_retrieve_is_unavailable(self):
        with self.ledger() as ledger:
            self.submit(ledger, "cal/luna", rows(1))
            self.api.jobs["batch_0"]["status"] = "in_progress"
            retrieve = self.api.retrieve
            session = self.session(ledger, clock=lambda: boise(23, 30))
            session.sleep = lambda _: self.api.complete("batch_0", omit=(0,), state="cancelled")
            failures = iter([True])

            def flaky(batch_id):
                if next(failures, False):
                    raise BatchHTTPError(503)
                return retrieve(batch_id)

            with patch.object(self.api, "retrieve", side_effect=flaky):
                session.collect(closeout=True)
            self.assertEqual(ledger.spent, 0)
            self.assertIsNone(ledger.pending_batch)
        failure, = self.events("batch_closeout_retry")
        self.assertEqual(failure["operation"], "retrieve")
        self.assertEqual(self.events("batch_terminal")[0]["cancelled_unfinished_ids"], ["test-0"])

    def test_overdue_provider_job_is_cancelled_and_freezes_new_dispatch(self):
        with self.ledger() as ledger:
            self.submit(ledger, "cal/luna", rows(1))
        morning = boise(10) + timedelta(days=1)
        with self.ledger() as ledger:
            session = self.session(ledger, clock=lambda: morning)

            def finish(_):
                self.api.complete("batch_0", omit=(0,), state="cancelled")
                self.api.jobs["batch_0"]["cancelled_at"] = int(morning.timestamp())

            session.sleep = finish
            session.collect()
            self.assertIsNone(ledger.pending_batch)
            with self.assertRaisesRegex(Stop, "missed its closeout cutoff"):
                session.fetch("cal/luna", rows(1), 1)
        self.assertEqual(len(self.events("batch_start")), 1)
        self.assertEqual(len(self.events("batch_closeout_overdue")), 1)

    def run_overdue(self, ledger, finished_at, *, state="cancelled", clock=None):
        """Collect the one submitted job at `clock`; the provider ends it at `finished_at`."""
        clock = finished_at if clock is None else clock
        session = self.session(ledger, clock=lambda: clock)

        def finish(_):
            self.api.complete("batch_0", omit=(0,), state=state)
            self.api.jobs["batch_0"][f"{state}_at"] = int(finished_at.timestamp())

        session.sleep = finish
        session.collect()
        return session

    def test_job_is_overdue_at_23_hours_not_before(self):
        with self.ledger() as ledger:
            self.submit(ledger, "cal/luna", rows(1))
            job = ledger.pending_batch
            before = boise(10) + timedelta(hours=23) - timedelta(minutes=1)
            self.assertFalse(self.session(ledger, clock=lambda: before).overdue(job))
            at = boise(10) + timedelta(hours=23)
            self.assertTrue(self.session(ledger, clock=lambda: at).overdue(job))

    def test_cancel_before_24_hours_writes_no_closeout_note(self):
        with self.ledger() as ledger:
            self.submit(ledger, "cal/luna", rows(1))
            ended = boise(10) + timedelta(hours=23, minutes=5)
            self.run_overdue(ledger, ended)
            self.assertIsNone(ledger.pending_batch)
            self.assertFalse(ledger.closeout_blocked())
        self.assertEqual(self.events("batch_cancel_requested")[0]["batch_id"], "batch_0")
        self.assertEqual(self.events("batch_closeout_overdue"), [])

    def test_job_expired_at_24_hours_still_writes_the_note(self):
        with self.ledger() as ledger:
            self.submit(ledger, "cal/luna", rows(1))
            self.run_overdue(ledger, boise(10) + timedelta(hours=24), state="expired")
            self.assertTrue(ledger.closeout_blocked())
        self.assertEqual(len(self.events("batch_closeout_overdue")), 1)

    def overdue_ledger(self):
        with self.ledger() as ledger:
            self.submit(ledger, "cal/luna", rows(1))
            self.run_overdue(ledger, boise(10) + timedelta(hours=24), state="expired")

    def test_reviewed_id_unblocks_dispatch(self):
        self.overdue_ledger()
        with self.ledger() as ledger:
            self.assertTrue(ledger.closeout_blocked())
            with self.assertRaisesRegex(Stop, "missed its closeout cutoff"):
                ledger.enforce_budget([])
            before = (ledger.spent, ledger.actual)
            ledger.review_closeout_overdue(["batch_0"], boise(11).isoformat())
            self.assertFalse(ledger.closeout_blocked())
            ledger.enforce_budget([])
            self.assertEqual((ledger.spent, ledger.actual), before)
        with self.ledger() as ledger:
            self.assertFalse(ledger.closeout_blocked())
        self.assertEqual(self.events("batch_closeout_overdue_reviewed")[0]["batch_id"], "batch_0")

    def test_unreviewed_note_still_blocks(self):
        self.overdue_ledger()
        with self.ledger() as ledger:
            ledger.append({"event": "batch_closeout_overdue_reviewed", "batch_id": "batch_other", "at": "x"})
            self.assertTrue(ledger.closeout_blocked())
            with self.assertRaisesRegex(Stop, "missed its closeout cutoff"):
                ledger.enforce_budget([])

    def test_unknown_id_is_refused_and_appends_nothing(self):
        self.overdue_ledger()
        with self.ledger() as ledger:
            with self.assertRaisesRegex(Stop, "never submitted"):
                ledger.review_closeout_overdue(["batch_0", "batch_99"], boise(11).isoformat())
            self.assertTrue(ledger.closeout_blocked())
        self.assertEqual(self.events("batch_closeout_overdue_reviewed"), [])

    def test_reviewed_event_before_the_note_also_unblocks(self):
        with self.ledger() as ledger:
            self.submit(ledger, "cal/luna", rows(1))
            ledger.review_closeout_overdue(["batch_0"], boise(11).isoformat())
            self.run_overdue(ledger, boise(10) + timedelta(hours=24), state="expired")
            self.assertEqual(len(self.events("batch_closeout_overdue")), 1)
            self.assertFalse(ledger.closeout_blocked())

    def test_batch_and_haiku_caps_apply_atomically(self):
        def spec(model, limit, item_number):
            output_field = "max_tokens" if model == HAIKU else "max_output_tokens"
            return {"body": {"model": model, output_field: limit},
                    "custom_id": f"request-{item_number}", "ids": [f"test-{item_number}"]}

        cases = [
            ("full/sol", SOL, (7_100_000, 7_100_000), ["blind"]),
            ("full/judge", SOL, (8_500_000,), ["judge"]),
            ("full/judge", SOL, (21_400_000,), ["held_reserve", "judge"]),
            ("full/judge", SOL, (22_000_000,), ["overall", "held_reserve", "judge"]),
            ("full/tie-breaker", HAIKU, (18_000_000,), ["tie-breaker", "anthropic"]),
        ]
        with self.ledger() as ledger:
            for stage, model, limits, exceeded in cases:
                with self.subTest(stage=stage, limits=limits):
                    specs = [spec(model, limit, i) for i, limit in enumerate(limits)]
                    with self.assertRaises(Stop) as stopped:
                        if model == HAIKU:
                            ledger.reserve_tiebreak(stage, specs[0])
                        else:
                            ledger.reserve_batch("test", stage, specs, "not-dispatched")
                    self.assertEqual(stopped.exception.code, 3)
                    self.assertEqual(self.events("stop")[-1]["limits"], exceeded)
                    self.assertFalse(ledger.attempts)
                    self.assertEqual(ledger.spent, 0)
        self.assertEqual(self.api.calls, [])

    def test_judge_reservation_between_36_and_42_dispatches_but_107_still_refuses(self):
        def spec(limit, item_number):
            return {"body": {"model": SOL, "max_output_tokens": limit},
                    "custom_id": f"request-{item_number}", "ids": [f"test-{item_number}"]}

        self.assertEqual(spend.STAGE_ALLOWANCES["judge"], 42)
        self.assertEqual((spend.OVERALL_USD, spend.HELD_USD), (110, 3))
        with self.ledger() as ledger:
            reserve = ledger.reservation("full/judge", "openai", spec(7_200_000, 0), 1)["reserve_nusd"]
            self.assertGreater(reserve, 36 * NANODOLLARS)
            self.assertLess(reserve, 42 * NANODOLLARS)
            ledger.reserve_batch("test", "full/judge", [spec(7_200_000, 0)], "fits-42")
            self.assertEqual(ledger.stage_spend["judge"], reserve)
            self.assertEqual(self.events("stop"), [])
            # Over the dispatch cap of $107 is refused, whatever the stage allowance says.
            with self.assertRaises(Stop) as stopped:
                ledger.reserve_batch("test2", "full/judge", [spec(21_400_000, 1)], "over-107")
            self.assertEqual(stopped.exception.code, 3)
            self.assertIn("held_reserve", self.events("stop")[-1]["limits"])
            self.assertEqual(ledger.stage_spend["judge"], reserve)

    def old_judge_ledger(self, judge, tie_breaker=3.5):
        allowances = {k: v for k, v in spend.STAGE_ALLOWANCES.items() if k != "gemini"} | {"judge": judge, "tie-breaker": tie_breaker}
        old = {"items_sha256": "test-fixed-slate", "source_sha256": {"spend.py": "old"}}
        with (patch.object(spend, "STAGE_ALLOWANCES", allowances), patch.object(spend, "ANTHROPIC_USD", tie_breaker),
              BatchLedger(self.path, old, self.pricing) as ledger):
            ledger.reserve_batch("old", "full/judge", [{
                "body": {"model": SOL, "max_output_tokens": 100_000},
                "custom_id": "request-0", "ids": ["test-0"]}], "old-budget")
            return ledger.spent

    def reopen_new(self):
        new = {"items_sha256": "test-fixed-slate", "source_sha256": {"spend.py": "new"}}
        return BatchLedger(self.path, new, self.pricing, resume_sources=({"spend.py": "old"},))

    def test_ledger_on_the_recorded_36_budget_resumes_on_the_42_budget(self):
        spent = self.old_judge_ledger(36)
        with self.reopen_new() as ledger:
            self.assertEqual(ledger.spent, spent)
            self.assertEqual(ledger.stage_spend["judge"], spent)
            self.assertEqual(ledger.active_contract["allowances_usd"]["judge"], 42)
            self.assertEqual(ledger.active_contract["allowances_usd"]["tie-breaker"], 4.5)
        updates = self.events("source_update")
        self.assertEqual(len(updates), 1)
        self.assertEqual(updates[0]["budget"]["allowances_usd"]["judge"], 42)
        with self.reopen_new() as ledger:
            self.assertEqual(ledger.spent, spent)
        self.assertEqual(len(self.events("source_update")), 1)

    def test_ledger_on_the_recorded_42_and_3_50_budget_resumes_on_the_4_50_budget(self):
        spent = self.old_judge_ledger(42, 3.5)
        self.assertEqual((spend.STAGE_ALLOWANCES["tie-breaker"], spend.ANTHROPIC_USD), (4.5, 4.5))
        with self.reopen_new() as ledger:
            self.assertEqual(ledger.spent, spent)
            self.assertEqual(ledger.active_contract["allowances_usd"],
                             {"blind": 71, "judge": 42, "tie-breaker": 4.5, "gemini": 2.0})
            self.assertEqual(ledger.active_contract["anthropic_cap_usd"], 4.5)
        updates = self.events("source_update")
        self.assertEqual(len(updates), 1)
        self.assertEqual(updates[0]["budget"]["anthropic_cap_usd"], 4.5)
        with self.reopen_new() as ledger:
            self.assertEqual(ledger.spent, spent)
        self.assertEqual(len(self.events("source_update")), 1)

    def test_a_ledger_that_moved_36_to_42_replays_and_then_moves_to_4_50(self):
        # The live ledger's own history: a 36 budget, then the recorded move to 42, then this move.
        spent = self.old_judge_ledger(36, 3.5)
        a16 = {k: v for k, v in spend.STAGE_ALLOWANCES.items() if k != "gemini"} | {"judge": 42, "tie-breaker": 3.5}
        mid = {"items_sha256": "test-fixed-slate", "source_sha256": {"spend.py": "mid"}}
        with (patch.object(spend, "STAGE_ALLOWANCES", a16), patch.object(spend, "ANTHROPIC_USD", 3.5),
              BatchLedger(self.path, mid, self.pricing, resume_sources=({"spend.py": "old"},)) as ledger):
            self.assertEqual(ledger.active_contract["allowances_usd"]["judge"], 42)
        new = {"items_sha256": "test-fixed-slate", "source_sha256": {"spend.py": "new"}}
        with BatchLedger(self.path, new, self.pricing,
                         resume_sources=({"spend.py": "old"}, {"spend.py": "mid"})) as ledger:
            self.assertEqual(ledger.spent, spent)
            self.assertEqual(ledger.active_contract["anthropic_cap_usd"], 4.5)
        self.assertEqual(len(self.events("source_update")), 2)

    def test_a_budget_that_is_neither_current_nor_the_recorded_prior_is_refused(self):
        for judge, tie_breaker in ((33, 3.5), (40, 3.5), (50, 3.5), (42, 4.0), (42, 5.0)):
            with self.subTest(judge=judge, tie_breaker=tie_breaker):
                self.setUp()
                self.old_judge_ledger(judge, tie_breaker)
                with self.assertRaisesRegex(Stop, "does not match"):
                    with self.reopen_new():
                        self.fail("an unapproved budget reopened the ledger")
                self.assertEqual(self.events("source_update"), [])

    def test_prior_budget_is_refused_when_the_new_budget_is_lower(self):
        self.old_judge_ledger(36)
        lower = dict(spend.STAGE_ALLOWANCES, judge=34)
        with patch.object(spend, "STAGE_ALLOWANCES", lower):
            with self.assertRaisesRegex(Stop, "does not match"):
                with self.reopen_new():
                    self.fail("a lower budget reopened the ledger")

    def test_a_lower_tie_breaker_budget_does_not_replace_the_recorded_42_and_3_50_budget(self):
        self.old_judge_ledger(42, 3.5)
        lower = dict(spend.STAGE_ALLOWANCES) | {"tie-breaker": 3.0}
        with patch.object(spend, "STAGE_ALLOWANCES", lower):
            with self.assertRaisesRegex(Stop, "does not match"):
                with self.reopen_new():
                    self.fail("a lower budget reopened the ledger")

    def test_tie_breaker_trend_between_3_50_and_4_50_passes_but_107_still_refuses(self):
        items = rows(2)
        sample_ids = {items[0]["id"]}
        self.assertEqual(spend.STAGE_ALLOWANCES["tie-breaker"], 4.5)
        self.assertEqual((spend.OVERALL_USD, spend.HELD_USD), (110, 3))

        def forecast_for(blind, judge, tie_breaker):
            totals = {"blind": blind, "judge": judge, "tie-breaker": tie_breaker, "gemini": 0}

            def forecast(ledger, *_):
                stages = {
                    stage: {"cap_nusd": int(cap * NANODOLLARS), "accounted_nusd": ledger.stage_spend.get(stage, 0),
                            "trend_remaining_nusd": totals[stage] - ledger.stage_spend[stage],
                            "high_remaining_nusd": totals[stage] - ledger.stage_spend[stage]}
                    for stage, cap in ledger.contract["allowances_usd"].items()
                }
                total = sum(totals.values())
                return {"dispatch_cap_nusd": ledger.dispatch_cap, "trend_total_nusd": total,
                        "high_total_nusd": total, "stages": stages}, {"luna": ["test-1"]}, []
            return forecast

        for name, totals, limits in (
            # Haiku trend $3.57 is over the old $3.50 allowance and under the new $4.50. Total $93.57.
            ("tie-breaker 3.57", (60e9, 30e9, 3.57e9), []),
            ("tie-breaker 4.60", (60e9, 30e9, 4.6e9), ["tie-breaker"]),
            # Every stage is inside its allowance, but the total $107.6 is over the $107 dispatch cap.
            ("total 107.6", (68e9, 36e9, 3.6e9), ["dispatch"]),
        ):
            with self.subTest(name):
                self.path = self.root / f"run-{name}.jsonl"
                self.api = FakeBatch()
                with self.ledger() as ledger:
                    self.make_calibrated_fixture(ledger, items[:1])
                    with patch("pipeline.batch_projection", forecast_for(*(int(v) for v in totals))):
                        if limits:
                            with self.assertRaises(Stop) as stopped:
                                check_batch_projection(ledger, items, sample_ids, calibrated=True)
                            self.assertEqual(stopped.exception.code, 3)
                            self.assertEqual(ledger.cap_stop["trend_limits"], limits)
                        else:
                            check_batch_projection(ledger, items, sample_ids, calibrated=True)
                            self.assertIsNone(ledger.cap_stop)
                            ledger.require_dispatch()
                self.assertEqual(len(self.events("projection_stop")), 1 if limits else 0)

    def test_haiku_stage_spend_and_held_reserve_survive_reopen(self):
        spec = {"body": {"model": HAIKU, "max_tokens": 100}, "custom_id": "haiku-1", "ids": ["test-0"]}
        with self.ledger() as ledger:
            request = ledger.reserve_tiebreak("cal/tie-breaker", spec)
            ledger.settle_tiebreak(request, 200, {"model": HAIKU, "usage": {
                "input_tokens": 100, "output_tokens": 20, "cache_read_input_tokens": 50,
                "cache_creation_input_tokens": 10, "cache_creation": {"ephemeral_5m_input_tokens": 10},
            }}, [])
        with self.ledger() as ledger:
            actual = 100 * 50 + 20 * 250 + 50 * 5 + 625
            self.assertEqual(ledger.actual, actual)
            self.assertEqual(ledger.provider_spend["anthropic"], actual)
            self.assertEqual(ledger.stage_spend["tie-breaker"], actual)
            self.assertEqual(ledger.cap - ledger.dispatch_cap, 3 * NANODOLLARS)
            # This request fits on its own. The previous session's receipt
            # leaves insufficient headroom when the ledger is reopened.
            second = spec | {
                "body": spec["body"] | {"max_tokens": 17_998_320},
                "custom_id": "haiku-2", "ids": ["test-1"],
            }
            reserved = ledger.reservation("full/tie-breaker", "anthropic", second, 2)["reserve_nusd"]
            self.assertLess(reserved, 4_500_000_000)
            self.assertGreater(reserved + actual, 4_500_000_000)
            with self.assertRaisesRegex(Stop, "tie-breaker, anthropic"):
                ledger.reserve_tiebreak("full/tie-breaker", second)
            with self.assertRaisesRegex(Stop, "short-context"):
                ledger.reserve_tiebreak("full/tie-breaker", spec | {
                    "body": spec["body"] | {"content": "x" * 100_000},
                })

    def test_resume_refuses_a_different_regional_feed_or_pricing_record(self):
        with self.ledger() as ledger:
            self.submit(ledger, "cal/luna", rows(1))
        changed_price = strict_json(encode(self.pricing.record))
        changed_price["openai"]["models"][LUNA]["short"][0] = "0.06"
        for contract, pricing in (
            ({"items_sha256": "some-other-region"}, self.pricing),
            ({"items_sha256": "test-fixed-slate"}, BatchPricing(changed_price)),
        ):
            with self.assertRaisesRegex(Stop, "does not match"):
                with BatchLedger(self.path, contract, pricing):
                    self.fail("changed run contract reopened the ledger")
        self.assertEqual(len(self.events("batch_start")), 1)

    def make_calibrated_fixture(self, ledger, sample):
        for i, stage in enumerate(("cal/luna", "cal/sol")):
            self.submit(ledger, stage, sample, len(sample))
            self.api.complete(f"batch_{i}")
            self.session(ledger).collect()
        ledger.append({"event": "batch_calibration", "ids": [row["id"] for row in sample]})

    def test_null_joe_baselines_receive_both_reads_and_explicit_batch_decisions(self):
        items = [row | {"baseline": None} for row in rows(2)]
        with self.ledger() as ledger:
            for model in ("luna", "sol"):
                self.submit(ledger, f"cal/{model}", items, len(items))
                job = f"batch_{len(self.api.jobs) - 1}"
                self.assertEqual([row["id"] for row in request_rows(self.api.requests(job)[0]["body"])],
                                 [row["id"] for row in items])
                self.api.complete(job, lambda request: reply(request["body"], [
                    {"id": row["id"], "decision": "read", "context_dependent": False,
                     "ipa": "bˈɔɪzi" if model == "sol" and row == items[1] else "bˈɔɪsi"}
                    for row in items
                ]))
                self.session(ledger).collect()
            first, second = decisions(ledger, items, accept_without_baseline=True)
            self.assertEqual((first["status"], first["ipa"]), ("candidate", "bˈɔɪsi"))
            self.assertEqual(second["status"], "held_no_baseline")
            self.assertNotIn("ipa", second)
            self.assertIsNone(judge_candidates(items[1],
                              ledger.stage_progress("cal/luna")[0][second["id"]],
                              ledger.stage_progress("cal/sol")[0][second["id"]]))
            self.assertEqual([row["status"] for row in decisions(ledger, items)], ["keep_joe", "keep_joe"])

    def test_null_joe_baseline_does_not_skip_reads_when_published_slots_are_settled(self):
        item = rows(1)[0] | {"baseline": None}
        record = {"id": item["id"], "key": item["key"], "cell": 47946, "scope": "road"}
        published = PublishedSelection({"stored": [record], "held": []}, lambda ipa: ipa)
        with self.ledger() as ledger:
            with self.assertRaises(BatchPaused):
                run_batch_passes(
                    ledger, [item], lambda stage, group: self.session(ledger).fetch(stage, group, 50),
                    published=published,
                )
            request, = self.api.requests()
            self.assertEqual([row["id"] for row in request_rows(request["body"])], [item["id"]])
            self.assertEqual(published.open_slots(item), [])

    def test_high_case_warns_and_allows_dispatch_when_trend_fits(self):
        items = rows(5)
        sample = items[:1]
        with self.ledger() as ledger:
            self.make_calibrated_fixture(ledger, sample)
            stats, remaining, _ = batch_projection(ledger, items, {"test-0"})
            self.assertGreater(stats["high_total_nusd"], stats["trend_total_nusd"])
            ledger.dispatch_cap = stats["trend_total_nusd"]
            with self.assertRaises(BatchPaused):
                run_batch_passes(ledger, items, lambda stage, group: self.session(ledger).fetch(stage, group, 50),
                                 sample=sample)
        projection, = self.events("projection")
        self.assertEqual(projection["high_limits"], ["dispatch"])
        self.assertEqual(projection["trend_limits"], [])
        self.assertFalse(self.events("projection_stop"))
        self.assertEqual(remaining["sol"], [item["id"] for item in items[1:]])
        self.assertEqual(projection["strata"]["word/25+"]["luna"]["receipted_ids"], 1)
        self.assertEqual(len(self.events("batch_start")), 3)

    def test_reforecast_after_each_collection_accounts_for_increased_receipt_cost(self):
        items = rows(8)
        sample = items[:1]
        with self.ledger() as ledger:
            self.make_calibrated_fixture(ledger, sample)
            stats, _, _ = batch_projection(ledger, items, {"test-0"})
            ledger.dispatch_cap = stats["trend_total_nusd"]
            check_batch_projection(ledger, items, {"test-0"}, calibrated=True)
            self.submit(ledger, "full/luna", items[1:2])
            self.api.complete("batch_2", lambda request: reply(
                request["body"], usage={"input_tokens": 4000, "output_tokens": 128},
            ))
            self.session(ledger).collect()
            with self.assertRaises(Stop) as stopped:
                run_batch_passes(ledger, items, self.fail, sample=sample)
            self.assertEqual(stopped.exception.code, 3)
        projection, = self.events("projection")
        stop, = self.events("projection_stop")
        self.assertEqual((projection["collected_batches"], stop["collected_batches"]), (2, 3))
        self.assertGreater(stop["trend_total_nusd"], projection["trend_total_nusd"])
        self.assertEqual(stop["strata"]["word/25+"]["luna"]["receipted_ids"], 2)
        self.assertEqual(stop["trend_limits"], ["dispatch"])
        self.assertNotIn(items[1]["id"], stop["remaining_ids_by_stage"]["luna"])

    def test_stage_trend_stops_and_resume_requires_the_current_stop_id(self):
        items = rows(5)
        sample_ids = {items[0]["id"]}
        with self.ledger() as ledger:
            self.make_calibrated_fixture(ledger, items[:1])
            with patch.dict("pipeline.STAGE_CAP_NUSD", blind=0):
                with self.assertRaises(Stop) as stopped:
                    check_batch_projection(ledger, items, sample_ids, calibrated=True)
            self.assertEqual(stopped.exception.code, 3)
            self.assertEqual(ledger.cap_stop["trend_limits"], ["blind"])
        with self.ledger() as ledger:
            stop_id = ledger.cap_stop["stop_id"]
            with self.assertRaises(Stop):
                ledger.require_dispatch()
            with self.assertRaises(Stop):
                ledger.resume_cap_stop("0" * 64)
            self.assertEqual(ledger.cap_stop["stop_id"], stop_id)
            ledger.resume_cap_stop(stop_id)
        with self.ledger() as ledger:
            ledger.require_dispatch()
            self.assertEqual(ledger.notes["cap_resume"]["stop_id"], stop_id)
            self.assertEqual(ledger.collected_batches, 2)
            self.assertEqual(len(ledger.attempts), 2)

    def test_old_budget_calibration_and_cap_stop_resume_under_new_caps(self):
        items = rows(2)
        feed = self.root / "na-feed.json"
        feed.write_text(encode(items), encoding="utf-8")
        contract = generate.batch_contract(feed.read_bytes(), SimpleNamespace(
            batch_size=50, max_output_tokens=128, batch_requests=100,
            loopback_port=None, published_readings=None,
        ))
        old_contract = contract | {
            "source_sha256": (generate.pre_gemini(contract["source_sha256"]) | generate.PRE_PARALLEL_TRANSPORT
                              | generate.PRE_CAP_RAISE_SOURCE),
        }
        for trend, blind, limits in (
            (105_740_000_000, 69_620_000_000, []),
            (107_010_000_000, 70_400_000_000, ["dispatch"]),
            (105_740_000_000, 71_010_000_000, ["blind"]),
        ):
            with self.subTest(trend=trend, limits=limits):
                self.path = self.root / f"run-{trend}-{blind}.jsonl"
                self.api = FakeBatch()
                old_allowances = {"blind": 59, "judge": 33, "tie-breaker": 3.5}

                def forecast(ledger, *_):
                    totals = {"blind": blind, "judge": trend - blind - NANODOLLARS,
                              "tie-breaker": NANODOLLARS, "gemini": 0}
                    stages = {
                        stage: {"cap_nusd": int(cap * NANODOLLARS),
                                "accounted_nusd": ledger.stage_spend.get(stage, 0),
                                "trend_remaining_nusd": totals[stage] - ledger.stage_spend[stage],
                                "high_remaining_nusd": totals[stage] - ledger.stage_spend[stage]}
                        for stage, cap in ledger.contract["allowances_usd"].items()
                    }
                    return {"dispatch_cap_nusd": ledger.dispatch_cap, "trend_total_nusd": trend,
                            "high_total_nusd": trend, "stages": stages}, {"luna": ["test-1"]}, []

                with patch.multiple("spend", OVERALL_USD=100, HELD_USD=6, STAGE_ALLOWANCES=old_allowances,
                                    ANTHROPIC_USD=3.5):
                    with BatchLedger(self.path, old_contract, self.pricing) as ledger:
                        self.make_calibrated_fixture(ledger, items[:1])
                        spend = ledger.spent
                        with self.assertRaises(Stop) as stopped, patch("pipeline.batch_projection", forecast):
                            check_batch_projection(ledger, items, {"test-0"}, calibrated=True)
                        self.assertEqual(stopped.exception.code, 3)
                        stop_id = ledger.cap_stop["stop_id"]

                different = contract | {"source_sha256": contract["source_sha256"] | {"batch.py": "changed"}}
                with self.assertRaisesRegex(Stop, "does not match"):
                    with generate.open_batch_ledger(self.path, different, self.pricing):
                        self.fail("unapproved Batch source reopened predecessor ledger")
                with generate.open_batch_ledger(self.path, contract, self.pricing) as ledger:
                    self.assertEqual(ledger.cap_stop["stop_id"], stop_id)
                    self.assertEqual(ledger.spent, spend)
                    self.assertEqual(ledger.notes["batch_calibration"]["ids"], ["test-0"])
                    self.assertEqual(ledger.stage_progress("cal/sol")[0].keys(), {"test-0"})
                    self.assertEqual((ledger.cap, ledger.dispatch_cap), (110 * NANODOLLARS, 107 * NANODOLLARS))
                    with self.assertRaises(Stop):
                        ledger.require_dispatch()

                args = ["generate.py", "--mode", "batch", "--items", str(feed),
                        "--ledger", str(self.path), "--out", str(self.root / "out.jsonl"),
                        "--resume-cap-stop", stop_id]
                with patch.object(generate.sys, "argv", args), \
                        patch.object(generate, "BatchAPI", return_value=self.api), \
                        patch.object(generate, "stdin_key", return_value=TEST_BEARER), \
                        patch.object(batch.BatchSession, "now", return_value=boise(10)), \
                        patch("pipeline.calibration_sample", return_value=items[:1]), \
                        patch("pipeline.batch_projection", forecast), \
                        contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                    self.assertEqual(generate.main(), 3 if limits else 0)

                with generate.open_batch_ledger(self.path, contract, self.pricing) as ledger:
                    self.assertEqual(ledger.notes["cap_resume"]["stop_id"], stop_id)
                    self.assertTrue(ledger.notes["cap_resume"]["reforecast"])
                    if limits:
                        self.assertEqual(ledger.cap_stop["trend_limits"], limits)
                        self.assertIsNone(ledger.pending_batch)
                        self.assertEqual(len(ledger.attempts), 2)
                    else:
                        self.assertIsNone(ledger.cap_stop)
                        self.assertEqual(ledger.pending_batch["stage"], "full/luna")
                        self.assertEqual(ledger.pending_batch["requests"][0]["ids"], ["test-1"])
                self.assertEqual(len(self.events("source_update")), 1)

    def test_full_na_fallback_projects_priced_high_case_over_real_dispatch_limit(self):
        items = [
            {"id": f"{unit}-{number}", "unit": "phrase" if unit == "locality" else unit,
             "locality": unit == "locality", "frequency": 25}
            for unit, size in (("locality", 5890), ("phrase", 94939), ("word", 63102))
            for number in range(size)
        ]
        with self.ledger() as ledger:
            stats, remaining, _ = batch_projection(ledger, items, set())
            self.assertEqual(len(remaining["luna"]), 163931)
            self.assertEqual(ledger.dispatch_cap, 107 * NANODOLLARS)
            self.assertLess(stats["trend_total_nusd"], ledger.dispatch_cap)
            self.assertGreater(stats["high_total_nusd"], ledger.dispatch_cap)
            self.assertGreater(stats["strata"]["word/25+"]["gemini"]["high_remaining_nusd"], 0)

    def test_cli_batches_blind_and_judge_leaves_haiku_for_review(self):
        feed = self.root / "na-feed.json"
        out = self.root / "out.jsonl"
        feed.write_text(encode(rows(2)), encoding="utf-8")
        args = [
            "generate.py", "--mode", "batch", "--key-stdin", "--items", str(feed),
            "--ledger", str(self.path), "--out", str(out),
        ]

        def invoke(*options):
            with patch.object(generate.sys, "argv", args + list(options)), \
                    patch.object(generate, "BatchAPI", return_value=self.api), \
                    patch.object(generate, "stdin_key", return_value=TEST_BEARER), \
                    patch.object(batch.BatchSession, "now", return_value=boise(10)), \
                    patch.object(batch, "check_window", lambda ledger, op, _: check_window(ledger, op, boise(10))), \
                    contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(generate.main(), 0)

        def sol(request):
            return reply(request["body"], [
                {"id": row["id"], "decision": "read", "ipa": "bˈʊsi", "context_dependent": False}
                for row in request_rows(request["body"])
            ])

        def judge(request):
            return reply(request["body"], [
                {"id": row["id"], "choice": next(
                    key for key, ipa in row["candidates"].items() if ipa == "bˈɔɪsi"
                )} for row in request_rows(request["body"])
            ])

        invoke()
        started, = self.events("run")
        self.assertEqual(started["contract"]["transport"], "openai-batch")
        self.assertIs(started["contract"]["published_first"], False)
        manifest = strict_json(self.path.with_name(self.path.name + ".manifest.json").read_bytes())
        self.assertIs(manifest["published_first"], False)
        self.assertIsNone(manifest["published_sha256"])
        self.api.complete("batch_0")
        invoke("--collect-only")
        self.assertEqual(len(self.api.jobs), 1)
        invoke()
        self.api.complete("batch_1", sol)
        invoke()
        judge_request, = self.api.requests("batch_2")
        self.assertEqual(judge_request["body"]["model"], SOL)
        self.assertEqual(judge_request["body"]["text"]["format"]["name"], "idaho_judgments")
        self.api.complete("batch_2", judge)
        invoke("--collect-only")
        completion, = self.events("openai_complete")
        self.assertEqual(set(completion["remaining_ids_by_stage"]["gemini"]), {"test-0", "test-1"})
        self.assertEqual(completion["providers_usd"]["anthropic"], "0.000000000")
        for line in out.read_bytes().splitlines():
            self.assertEqual(strict_json(line)["status"], "keep_joe")
        self.assertEqual(len(self.api.jobs), 3)

    def test_cli_published_first_uses_both_readers_for_open_slots_only(self):
        items = [
            row | {"unit": "phrase", "kind": "place", "locality": True, "coverage": coverage}
            for row, coverage in zip(rows(4), [
                [[47946, "place"]], [[47946, "place"], [47946, "road"]],
                [[47946, "place"]], [[47946, "place"], [47946, "road"]],
            ], strict=True)
        ]
        feed = self.root / "na-feed.json"
        source = self.root / "published.json"
        tokens = self.root / "kokoro.txt"
        out = self.root / "out.jsonl"
        feed.write_text(encode(items), encoding="utf-8")
        tokens.write_text("".join(f"{c} {i}\n" for i, c in enumerate(sorted((generate.PHONE | {" "}) - {"ɬ"}))),
                          encoding="utf-8")
        source.write_text(encode({
            "items_sha256": generate.digest(feed.read_bytes()), "ledger_sha256": None,
            "records": [{
                "id": item["id"], "key": item["key"], "coverage": [[47946, "place"]],
                "source": "wikipedia", "source_scope": "fixture place witness",
                "page_title": item["target"], "revision_id": i + 1, "licence": "CC BY-SA 4.0",
                "variants": [{"notation": "ipa", "transcription": "kˈæʃ" if i < 2 else "kˈæɬ"}],
            } for i, item in enumerate(items)],
        }), encoding="utf-8")
        args = [
            "generate.py", "--mode", "batch", "--items", str(feed), "--ledger", str(self.path),
            "--out", str(out), "--published-readings", str(source), "--kokoro-tokens", str(tokens),
        ]

        def invoke():
            with patch.object(generate.sys, "argv", args), \
                    patch.object(generate, "BatchAPI", return_value=self.api), \
                    patch.object(generate, "stdin_key", return_value=TEST_BEARER), \
                    patch.object(batch.BatchSession, "now", return_value=boise(10)), \
                    contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(generate.main(), 0)

        invoke()
        self.api.complete("batch_0")
        invoke()
        self.api.complete("batch_1")
        invoke()
        for job in ("batch_0", "batch_1"):
            request, = self.api.requests(job)
            self.assertEqual({row["id"] for row in request_rows(request["body"])}, {"test-1", "test-3"})
        selected, = self.events("published_selection")
        started, = self.events("run")
        self.assertIs(started["contract"]["published_first"], True)
        self.assertEqual(len(selected["stored"]), 2)
        self.assertEqual(len(selected["held"]), 2)
        decisions = [strict_json(line) for line in out.read_bytes().splitlines()]
        overrides = {(row["id"], tuple(pair), row["ipa"]) for row in decisions if "ipa" in row
                     for pair in row["coverage"]}
        self.assertEqual(overrides, {
            ("test-0", (47946, "place"), "kˈæʃ"), ("test-1", (47946, "place"), "kˈæʃ"),
            ("test-1", (47946, "road"), "bˈɔɪsi"), ("test-3", (47946, "road"), "bˈɔɪsi"),
        })

    def test_http_transport_routes_with_loopback_only(self):
        provider = self.api
        observations = []
        errors = []

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def handle_call(self):
                path = self.path
                observations.append((self.command, path))
                try:
                    assert self.headers["Authorization"] == "Bearer " + TEST_BEARER
                    if path == "/v1/files":
                        wire = self.rfile.read(int(self.headers["Content-Length"]))
                        content_type = self.headers["Content-Type"]
                        message = BytesParser(policy=policy.default).parsebytes(
                            f"Content-Type: {content_type}\r\n\r\n".encode() + wire,
                        )
                        fields = {
                            part.get_param("name", header="content-disposition"): part.get_payload(decode=True)
                            for part in message.iter_parts()
                        }
                        assert fields["purpose"] == b"batch"
                        assert TEST_BEARER.encode() not in wire
                        document = {"id": provider.upload(fields["file"])}
                    elif path == "/v1/batches":
                        wire = self.rfile.read(int(self.headers["Content-Length"]))
                        body = strict_json(wire)
                        assert body["completion_window"] == "24h"
                        assert body["endpoint"] == "/v1/responses"
                        document = provider.create(body["input_file_id"], body["metadata"]["voice_names_batch"])
                    elif path == "/v1/batches/batch_0/cancel":
                        assert self.command == "POST"
                        document = provider.cancel("batch_0")
                    elif path.startswith("/v1/batches/"):
                        document = provider.retrieve(path.rsplit("/", 1)[-1])
                    else:
                        assert path == "/v1/files/file-output-batch_0/content"
                        document = provider.file_content("file-output-batch_0")
                    data = document if isinstance(document, bytes) else encode(document).encode()
                    self.send_response(200)
                    self.end_headers()
                    self.wfile.write(data)
                except Exception as error:
                    errors.append(type(error).__name__)
                    self.send_error(400)

            do_POST = handle_call
            do_GET = handle_call

        with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            self.api = BatchAPI(TEST_BEARER, server.server_address[1])
            try:
                with self.ledger() as ledger:
                    self.submit(ledger, "cal/luna", rows(1))
                provider.jobs["batch_0"]["status"] = "in_progress"
                with self.ledger() as ledger:
                    session = self.session(ledger, clock=lambda: boise(23, 30))
                    session.sleep = lambda _: provider.complete("batch_0", state="cancelled")
                    session.collect(closeout=True)
                    self.assertEqual(ledger.actual, 14100)
            finally:
                server.shutdown()
                thread.join()
        self.assertEqual(errors, [])
        self.assertEqual(observations, [
            ("POST", "/v1/files"), ("POST", "/v1/batches"), ("GET", "/v1/batches/batch_0"),
            ("POST", "/v1/batches/batch_0/cancel"), ("GET", "/v1/batches/batch_0"),
            ("GET", "/v1/files/file-output-batch_0/content"),
        ])
        for path in self.root.iterdir():
            self.assertNotIn(TEST_BEARER.encode(), path.read_bytes())
