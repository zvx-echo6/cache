"""Batch safety checks with in-process fixtures and a loopback HTTP transport."""

import contextlib
import io
import tempfile
import threading
import unittest
from datetime import datetime, timezone
from email import policy
from email.parser import BytesParser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch

import batch
import generate
from batch import BatchAPI, BatchPaused, BatchSession, strict_json
from pipeline import batch_projection, check_batch_projection, run_batch_passes
from spend import (
    BOISE, FRAMING_TOKENS, HAIKU, LUNA, NANODOLLARS, SOL, BatchLedger, BatchPricing, Stop,
    check_window, encode,
)
from test_live import TEST_BEARER, USAGE, fixture_items, reply, request_rows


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

    def test_submit_poll_and_reverse_order_collection_across_three_sessions(self):
        items = rows(2)
        with self.ledger() as ledger:
            self.submit(ledger, "cal/luna", items)
            requests = self.api.requests()
            reserve = 0
            for request in requests:
                self.assertEqual((request["method"], request["url"]), ("POST", "/v1/responses"))
                self.assertNotIn("service_tier", request["body"])
                self.assertEqual(request["body"]["prompt_cache_options"], {"mode": "explicit"})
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

    def test_failed_validation_releases_reservation_and_bounds_retries(self):
        items = rows(1)
        with self.ledger() as ledger:
            self.submit(ledger, "cal/luna", items)
        for job in ("batch_0", "batch_1"):
            self.api.complete(job, state="failed")
            with self.ledger() as ledger:
                self.session(ledger).collect()
                self.assertEqual(ledger.spent, 0)
                if job == "batch_0":
                    self.submit(ledger, "cal/luna", items)
                else:
                    self.assertEqual(self.session(ledger).fetch("cal/luna", items, 1), {})
        self.assertEqual(len(self.events("batch_start")), 2)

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
        with self.ledger() as ledger:
            for operation, instant in (("submit", boise(7, 59)), ("submit", boise(21)),
                                       ("collect", boise(1)), ("collect", boise(7, 59)),
                                       ("collect", boise(21, 30))):
                with self.subTest(operation=operation, instant=instant):
                    with self.assertRaises(Stop):
                        check_window(ledger, operation, instant.astimezone(timezone.utc))
            for operation, instant in (("submit", boise(8)), ("submit", boise(20, 59)),
                                       ("collect", boise(8)), ("collect", boise(21, 29))):
                check_window(ledger, operation, instant.astimezone(timezone.utc))
            summer = datetime(2026, 7, 1, 14, tzinfo=timezone.utc)
            check_window(ledger, "submit", summer)
        self.assertEqual(len(self.events("window_refusal")), 5)
        self.assertEqual(self.events("window_refusal")[0]["at"], "2026-12-20T07:59:00-07:00")

    def test_window_closes_after_upload_and_open_hold_resumes(self):
        times = iter([boise(20, 59), boise(20, 59), boise(20, 59), boise(21)])
        with self.ledger() as ledger:
            with self.assertRaisesRegex(Stop, "window closed"):
                self.session(ledger, clock=lambda: next(times)).fetch("cal/luna", rows(1), 1)
            self.assertNotIn("batch_create_intent", ledger.pending_batch)
            reserve = ledger.spent
        self.assertEqual([name for name, _ in self.api.calls], ["upload"])
        with self.ledger() as ledger:
            with self.assertRaises(BatchPaused):
                self.session(ledger).submit(ledger.pending_batch)
            self.assertEqual(ledger.spent, reserve)
        self.assertEqual([name for name, _ in self.api.calls], ["upload", "create"])

    def test_poll_is_refused_through_quiet_hours(self):
        with self.ledger() as ledger:
            self.submit(ledger, "cal/luna", rows(1))
            with self.assertRaisesRegex(Stop, "window closed for collect"):
                self.session(ledger, clock=lambda: boise(3)).collect()
        self.assertEqual([name for name, _ in self.api.calls], ["upload", "create"])

    def test_batch_and_haiku_caps_apply_atomically(self):
        def spec(model, limit, item_number):
            output_field = "max_tokens" if model == HAIKU else "max_output_tokens"
            return {"body": {"model": model, output_field: limit},
                    "custom_id": f"request-{item_number}", "ids": [f"test-{item_number}"]}

        cases = [
            ("full/sol", SOL, (6_000_000, 6_000_000), ["blind"]),
            ("full/judge", SOL, (6_601_000,), ["judge"]),
            ("full/judge", SOL, (19_000_000,), ["held_reserve", "judge"]),
            ("full/judge", SOL, (20_000_000,), ["overall", "held_reserve", "judge"]),
            ("full/tie-breaker", HAIKU, (4_000_000,), ["tie-breaker", "anthropic"]),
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

    def test_haiku_stage_spend_and_held_reserve_survive_reopen(self):
        spec = {"body": {"model": HAIKU, "max_tokens": 100}, "custom_id": "haiku-1", "ids": ["test-0"]}
        with self.ledger() as ledger:
            request = ledger.reserve_tiebreak("cal/tie-breaker", spec)
            ledger.settle_tiebreak(request, 200, {"model": HAIKU, "usage": {
                "input_tokens": 100, "output_tokens": 20, "cache_read_input_tokens": 50,
                "cache_creation_input_tokens": 10, "cache_creation": {"ephemeral_5m_input_tokens": 10},
            }}, [])
        with self.ledger() as ledger:
            actual = 100 * 100 + 20 * 500 + 50 * 10 + 10 * 125
            self.assertEqual(ledger.actual, actual)
            self.assertEqual(ledger.provider_spend["anthropic"], actual)
            self.assertEqual(ledger.stage_spend["tie-breaker"], actual)
            self.assertEqual(ledger.cap - ledger.dispatch_cap, 6 * NANODOLLARS)
            # This request fits on its own. The previous session's receipt
            # leaves insufficient headroom when the ledger is reopened.
            second = spec | {
                "body": spec["body"] | {"max_tokens": 3_998_320},
                "custom_id": "haiku-2", "ids": ["test-1"],
            }
            reserved = ledger.reservation("full/tie-breaker", "anthropic", second, 2)["reserve_nusd"]
            self.assertLess(reserved, 2 * NANODOLLARS)
            self.assertGreater(reserved + actual, 2 * NANODOLLARS)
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

    def test_high_case_latches_before_trend_crosses_and_lists_remaining_ids(self):
        items = rows(5)
        sample = items[:1]
        with self.ledger() as ledger:
            self.make_calibrated_fixture(ledger, sample)
            stats, remaining, _ = batch_projection(ledger, items, {"test-0"})
            self.assertGreater(stats["high_total_nusd"], stats["trend_total_nusd"])
            ledger.dispatch_cap = stats["trend_total_nusd"]
            with self.assertRaises(Stop) as stopped:
                run_batch_passes(ledger, items, self.fail, sample=sample)
            self.assertEqual(stopped.exception.code, 3)
        stop, = self.events("projection_stop")
        self.assertEqual(stop["cases"], ["high"])
        self.assertEqual(stop["remaining_ids_by_stage"], remaining)
        self.assertEqual(remaining["sol"], [item["id"] for item in items[1:]])
        self.assertEqual(stop["strata"]["word/25+"]["luna"]["receipted_ids"], 1)
        with self.ledger() as ledger:
            with self.assertRaisesRegex(Stop, "new decision"):
                run_batch_passes(ledger, items, self.fail, sample=sample)
        self.assertEqual(len(self.events("batch_start")), 2)

    def test_reforecast_after_each_collection_accounts_for_increased_receipt_cost(self):
        items = rows(8)
        sample = items[:1]
        with self.ledger() as ledger:
            self.make_calibrated_fixture(ledger, sample)
            stats, _, _ = batch_projection(ledger, items, {"test-0"})
            ledger.dispatch_cap = stats["high_total_nusd"] + 1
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
            self.assertEqual(ledger.dispatch_cap, 94 * NANODOLLARS)
            self.assertLess(stats["trend_total_nusd"], ledger.dispatch_cap)
            self.assertGreater(stats["high_total_nusd"], ledger.dispatch_cap)
            self.assertGreater(stats["strata"]["word/25+"]["tie-breaker"]["high_remaining_nusd"], 0)

    def test_cli_batches_blind_and_judge_leaves_haiku_for_review(self):
        feed = self.root / "feed.json"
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
        self.assertEqual(set(completion["remaining_ids_by_stage"]["tie-breaker"]), {"test-0", "test-1"})
        self.assertEqual(completion["providers_usd"]["anthropic"], "0.000000000")
        for line in out.read_bytes().splitlines():
            self.assertEqual(strict_json(line)["status"], "keep_joe")
        self.assertEqual(len(self.api.jobs), 3)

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
                provider.complete("batch_0")
                with self.ledger() as ledger:
                    self.session(ledger).collect()
                    self.assertEqual(ledger.actual, 14100)
            finally:
                server.shutdown()
                thread.join()
        self.assertEqual(errors, [])
        self.assertEqual(observations, [
            ("POST", "/v1/files"), ("POST", "/v1/batches"), ("GET", "/v1/batches/batch_0"),
            ("GET", "/v1/files/file-output-batch_0/content"),
        ])
        for path in self.root.iterdir():
            self.assertNotIn(TEST_BEARER.encode(), path.read_bytes())
