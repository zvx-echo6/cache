"""Gemini tie-breaker: evaluate rule, routing, pricing, caps, review gate and the abandon flag (offline)."""

import contextlib
import csv
import io
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import batch
import gemini
import generate
import haiku
import spend
from batch import BatchHTTPError, digest, strict_json
from spend import GEMINI, HAIKU, BatchLedger, BatchPricing, ReservationStop, Stop, encode
from test_batch import FakeBatch, boise, rows
from test_live import TEST_BEARER, reply as live_reply, request_rows
from test_haiku import work

STAGE = "cal/gemini"
USAGE = {"promptTokenCount": 1000, "candidatesTokenCount": 10, "thoughtsTokenCount": 5, "totalTokenCount": 1015}


def reply(choice, *, usage=USAGE, finish="STOP", model=GEMINI, text=None):
    return {
        "candidates": [{"content": {"role": "model", "parts": [
            {"text": encode({"choice": choice}) if text is None else text}]}, "finishReason": finish}],
        "usageMetadata": usage, "modelVersion": model,
    }


def pick(body, ipa="bˈɔɪsi"):
    data = strict_json(body["contents"][0]["parts"][0]["text"])
    return next((row["id"] for row in data["candidates"] if row["ipa"] == ipa), None)


class Loopback:
    """A local Gemini generateContent stand-in. Answers with the judge's candidate unless told otherwise."""

    def __init__(self, answer=None, status=200):
        self.calls = []
        self.status = status
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                body = strict_json(self.rfile.read(int(self.headers["Content-Length"])))
                outer.calls.append((self.path, self.headers.get("x-goog-api-key"), body))
                document = (answer or (lambda b: reply(pick(b))))(body)
                data = encode(document).encode()
                self.send_response(outer.status)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def log_message(self, *_):
                pass

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


class GeminiTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.path = self.root / "run.jsonl"
        self.approval = self.root / "gemini-approval.json"
        self.pricing = BatchPricing.load()

    def ledger(self):
        return BatchLedger(self.path, {"items_sha256": "fixture"}, self.pricing)

    def server(self, **options):
        fixture = Loopback(**options)
        self.addCleanup(fixture.close)
        return fixture

    def session(self, ledger, fixture):
        return gemini.GeminiSession(ledger, gemini.GeminiAPI("fixture-key-12345", fixture.port), concurrency=2)

    def approve(self, ledger):
        review = ledger.notes["gemini_review"]
        self.approval.write_text(encode({key: review[key] for key in ("batch_id", "sha256")}), encoding="utf-8")
        gemini.review_gate(ledger, self.approval)

    def evaluate(self, answer):
        item, = work(1)
        body, context = gemini.make_request(item, shuffle=lambda ids: ids.reverse())
        request = {"job": "job-1", "tiebreak": context}
        return gemini.evaluate(request, answer(body) if callable(answer) else answer, "gemini-test")

    def test_model_prompt_and_strict_schema_match_haiku(self):
        item, = work(1)
        shuffle = lambda ids: ids.reverse()
        body, context = gemini.make_request(item, shuffle=shuffle)
        legacy, legacy_context = haiku.make_request(item, shuffle=shuffle)
        self.assertEqual(GEMINI, "gemini-3.1-flash-lite")
        self.assertEqual(body["systemInstruction"]["parts"][0]["text"], legacy["system"])
        self.assertEqual(body["contents"][0]["parts"][0]["text"], legacy["messages"][0]["content"])
        self.assertEqual(context, legacy_context)
        config = body["generationConfig"]
        self.assertEqual(config["responseMimeType"], "application/json")
        self.assertEqual(config["responseJsonSchema"], legacy["output_config"]["format"]["schema"])
        self.assertEqual(config["maxOutputTokens"], gemini.OUTPUT_TOKENS)

    def test_confirmed_different_abstained_and_invalid(self):
        confirmed = self.evaluate(lambda body: reply(pick(body)))
        self.assertEqual((confirmed["outcome"], confirmed["confirmed"]), ("confirmed", True))
        different = self.evaluate(lambda body: reply(pick(body, "bˈɔɪzi")))
        self.assertEqual((different["outcome"], different["confirmed"]), ("different_choice", False))
        # The judge's candidate must also match a blind read; bˈʊsi is a blind read but not the judge pick.
        other = self.evaluate(lambda body: reply(pick(body, "bˈʊsi")))
        self.assertFalse(other["confirmed"])
        abstained = self.evaluate(reply(None))
        self.assertEqual((abstained["outcome"], abstained["confirmed"], abstained["choice"]), ("abstained", False, None))
        for bad in (reply(None, text="not json"), reply(None, text='{"choice":"c9"}'),
                    reply(None, text='{"choice":null,"extra":1}'), reply(None, finish="MAX_TOKENS"),
                    {"candidates": [], "usageMetadata": USAGE}, "text", {"promptFeedback": {"blockReason": "SAFETY"}}):
            self.assertEqual(self.evaluate(bad)["outcome"], "invalid_output")

    def test_standard_rates_usage_and_reservation(self):
        self.assertEqual(self.pricing.rate("google", GEMINI)[:3], (250, 25, 1500))
        self.assertEqual(self.pricing.gemini_record["google"]["date_read"], "2026-12-24")
        raw = gemini.usage_record(reply("c0"))
        usage = self.pricing.usage({"provider": "google", "model": GEMINI}, raw)
        # 1000 input at 250 plus 15 output (candidates and thoughts) at 1500 nanodollars.
        self.assertEqual(usage["cost_nusd"], 1000 * 250 + 15 * 1500)
        self.assertEqual(usage["reasoning_tokens"], 5)
        cached = gemini.usage_record(reply("c0", usage=USAGE | {"cachedContentTokenCount": 400}))
        self.assertEqual(self.pricing.usage({"provider": "google", "model": GEMINI}, cached)["cost_nusd"],
                         600 * 250 + 400 * 25 + 15 * 1500)
        item, = work(1)
        body, context = gemini.make_request(item)
        spec = {"body": body, "tiebreak": context, "ids": [context["id"]], "custom_id": "job"}
        with self.ledger() as ledger:
            start = ledger.reservation(STAGE, "google", spec, 1)
            self.assertEqual((start["allowance"], start["provider"], start["model"]), ("gemini", "google", GEMINI))
            self.assertEqual(start["output_limit"], gemini.OUTPUT_TOKENS)
            self.assertEqual(start["reserve_nusd"],
                             start["input_limit"] * 250 + gemini.OUTPUT_TOKENS * 1500)
            with self.assertRaisesRegex(Stop, "does not match"):
                ledger.reservation("cal/tie-breaker", "google", spec, 1)

    def test_unpriceable_response_halts_the_ledger(self):
        item, = work(1)
        body, context = gemini.make_request(item)
        spec = {"body": body, "tiebreak": context, "ids": [context["id"]], "custom_id": "job"}
        with self.ledger() as ledger:
            request = ledger.reserve_tiebreak(STAGE, spec, provider="google")
            raw = gemini.usage_record(reply("c0", model="gemini-other-model"))
            with self.assertRaisesRegex(Stop, "could not be reconciled"):
                ledger.settle_tiebreak(request, 200, raw, [])
            self.assertTrue(ledger.halted)

    def test_haiku_decided_items_are_never_resent(self):
        rows_ = work(3)
        with self.ledger() as ledger:
            spec_work = rows_[0]
            body, context = haiku.make_request(spec_work)
            spec = {"body": body, "tiebreak": context, "ids": [context["id"]], "custom_id": "haiku-job"}
            request = ledger.reserve_tiebreak("cal/tie-breaker", spec)
            ledger.settle_tiebreak(request, 200, {"model": HAIKU, "usage": {
                "input_tokens": 10, "output_tokens": 5}}, [{
                    "id": context["id"], "batch_id": "msgbatch_x", "custom_id": "haiku-job", "choice": None,
                    "outcome": "abstained", "confirmed": False}])
            routed = dict(gemini.gemini_work(ledger, [("cal/tie-breaker", rows_)]))
            self.assertEqual([row["item"]["id"] for row in routed[STAGE]], [row["item"]["id"] for row in rows_[1:]])

    def test_review_gate_stops_after_the_first_batch_and_resumes_only_when_approved(self):
        fixture = self.server()
        rows_ = work(5)
        with self.ledger() as ledger:
            runner = self.session(ledger, fixture)
            with patch.object(spend, "GEMINI_REVIEW_LIMIT", 2), patch.object(gemini, "GEMINI_REVIEW_LIMIT", 2):
                self.assertEqual(runner.run(STAGE, rows_, self.approval), 2)
            self.assertEqual(len(fixture.calls), 2)
            self.assertEqual({call[1] for call in fixture.calls}, {"fixture-key-12345"})
            self.assertTrue(all(call[0] == f"/v1beta/models/{GEMINI}:generateContent" for call in fixture.calls))
            with self.assertRaises(Stop) as stopped:
                runner.run(STAGE, rows_, self.approval)
            self.assertEqual(stopped.exception.code, spend.HAIKU_REVIEW_STOP)
            self.assertEqual(len(fixture.calls), 2)
            sheet = self.path.with_name(f"{self.path.name}.{ledger.notes['gemini_review']['batch_id']}.review.csv")
            self.assertIn("gemini_pick", sheet.read_text(encoding="utf-8"))
            self.assertFalse(ledger.gemini_review_approved())
            self.approve(ledger)
            self.assertTrue(ledger.gemini_review_approved())
            self.assertEqual(runner.run(STAGE, rows_, self.approval), 3)
            self.assertEqual(len(fixture.calls), 5)
            confirmed = gemini.corroborations(ledger)
            self.assertEqual(len(confirmed), 5)
            self.assertTrue(all(record["provider"] == "google" and record["model"] == GEMINI
                                for record in confirmed.values()))
            self.assertEqual(haiku.corroborations(ledger), {})
            self.assertGreater(ledger.provider_spend["google"], 0)
            self.assertEqual(ledger.provider_spend["anthropic"], 0)
            self.assertEqual(ledger.stage_spend["gemini"], ledger.provider_spend["google"])
            self.assertEqual(ledger.actual, ledger.spent)

    def test_default_review_limit_is_200(self):
        self.assertEqual(spend.GEMINI_REVIEW_LIMIT, 200)
        self.assertEqual(spend.STAGE_ALLOWANCES["gemini"], 2.0)
        self.assertEqual((spend.OVERALL_USD, spend.HELD_USD, spend.STAGE_ALLOWANCES["tie-breaker"]), (110, 3, 4.5))

    def test_cap_refusal_before_any_request_is_sent(self):
        fixture = self.server()
        with self.ledger() as ledger:
            with patch.dict(spend.STAGE_CAP_NUSD, {"gemini": 1000}):
                with self.assertRaises(ReservationStop) as stopped:
                    self.session(ledger, fixture).run(STAGE, work(2), self.approval)
            self.assertIn("gemini", stopped.exception.event["limits"])
            self.assertIn("google", stopped.exception.event["limits"])
            self.assertEqual(fixture.calls, [])

    def test_http_error_is_recorded_unbilled_and_raises(self):
        fixture = self.server(status=500)
        with self.ledger() as ledger:
            with self.assertRaisesRegex(Stop, "failed"):
                self.session(ledger, fixture).run(STAGE, work(1), self.approval)
            response = next(iter(ledger.attempts.values()))["response"]
            self.assertEqual((response["disposition"], response["charged_nusd"]), ("held_unbilled", 0))

    def test_key_environment_name_and_value_are_validated(self):
        with self.assertRaises(Stop):
            gemini.key_from_environment("not a name")
        with patch.dict("os.environ", {"GEMINI_API_KEY": "short"}):
            with self.assertRaises(Stop):
                gemini.key_from_environment("GEMINI_API_KEY")
        with patch.dict("os.environ", {"GEMINI_API_KEY": "not-a-real-key"}):
            self.assertEqual(gemini.key_from_environment("GEMINI_API_KEY"), "not-a-real-key")

    def test_abandon_rejected_batch_only_for_a_created_intent_without_submission(self):
        item, = work(1)
        body, context = haiku.make_request(item)
        spec = {"body": body, "tiebreak": context, "ids": [context["id"]], "custom_id": "haiku-job"}
        with self.ledger() as ledger:
            ledger.reserve_batch("rejected", "full/tie-breaker", [spec], "sha", provider="anthropic")
            with self.assertRaisesRegex(Stop, "created-intent"):
                ledger.abandon_rejected_batch("rejected", "now")
            ledger.append({"event": "batch_create_intent", "key": "rejected", "at": "2026-12-24T22:54:51-07:00"})
            with self.assertRaisesRegex(Stop, "not pending"):
                ledger.abandon_rejected_batch("other-key", "now")
            self.assertGreater(ledger.spent, 0)
            ledger.abandon_rejected_batch("rejected", "now")
            self.assertEqual(ledger.pending_batches, {})
            self.assertEqual((ledger.spent, ledger.stage_spend["tie-breaker"]), (0, 0))
            accepted, blocked = ledger.stage_progress("full/tie-breaker")
            self.assertEqual((accepted, blocked), ({}, set()))
            self.assertEqual(ledger.notes["batch_abandoned_rejected"]["key"], "rejected")
        self.assertEqual(generate.ABANDONABLE_REJECTED_BATCH[:8], "043990f0")
        with self.ledger() as ledger:
            self.assertEqual(ledger.pending_batches, {})
            body2, context2 = haiku.make_request(work(2)[1])
            spec2 = {"body": body2, "tiebreak": context2, "ids": [context2["id"]], "custom_id": "haiku-job-2"}
            ledger.reserve_batch("submitted", "full/tie-breaker", [spec2], "sha2", provider="anthropic")
            ledger.append({"event": "batch_create_intent", "key": "submitted", "at": "2026-12-24T22:54:51-07:00"})
            ledger.append({"event": "batch_submitted", "key": "submitted", "batch_id": "msgbatch_1"})
            with self.assertRaisesRegex(Stop, "created-intent"):
                ledger.abandon_rejected_batch("submitted", "now")
            self.assertIn("submitted", ledger.pending_batches)

    def test_budget_moves_from_the_a18_budget_with_a_recorded_source_update(self):
        a18 = {k: v for k, v in spend.STAGE_ALLOWANCES.items() if k != "gemini"}
        old = {"items_sha256": "fixture", "source_sha256": {"spend.py": "old"}}
        with patch.object(spend, "STAGE_ALLOWANCES", a18), BatchLedger(self.path, old, self.pricing) as ledger:
            ledger.append({"event": "batch_calibration", "ids": []})
            ledger.append({"event": "start", "attempt": 1, "job": "j", "stage": "cal/luna", "allowance": "blind",
                           "provider": "openai", "model": spend.LUNA, "ids": ["a"], "reserve_nusd": 5,
                           "input_limit": 1, "output_limit": 1})
        new = {"items_sha256": "fixture", "source_sha256": {"spend.py": "new"}}
        with BatchLedger(self.path, new, self.pricing, resume_sources=({"spend.py": "old"},)) as ledger:
            self.assertEqual(ledger.active_contract["allowances_usd"]["gemini"], 2.0)
            self.assertEqual(ledger.active_contract["anthropic_cap_usd"], 4.5)
        updates = [strict_json(line) for line in self.path.read_bytes().splitlines()
                   if strict_json(line)["event"] == "source_update"]
        self.assertEqual(len(updates), 1)
        self.assertEqual(updates[0]["budget"]["allowances_usd"]["gemini"], 2.0)



    def test_the_a18_ledger_opens_through_the_real_chain_with_one_budget_update(self):
        feed = self.root / "na-feed.json"
        feed.write_text(encode(rows(2)), encoding="utf-8")
        contract = generate.batch_contract(feed.read_bytes(), SimpleNamespace(
            batch_size=50, max_output_tokens=128, batch_requests=100,
            loopback_port=None, published_readings=None,
        ))
        # The source hashes the live ledger recorded in its last source_update (dcb1186b).
        a18 = contract | {"source_sha256": generate.pre_gemini(contract["source_sha256"]) | generate.PRE_GEMINI_SOURCE}
        before = {k: v for k, v in spend.STAGE_ALLOWANCES.items() if k != "gemini"}
        with patch.object(spend, "STAGE_ALLOWANCES", before), BatchLedger(self.path, a18, self.pricing):
            pass
        for _ in range(2):
            with generate.open_batch_ledger(self.path, contract, self.pricing) as ledger:
                self.assertEqual(ledger.active_contract["allowances_usd"]["gemini"], 2.0)
                self.assertEqual(ledger.active_contract["source_sha256"], contract["source_sha256"])
        updates = [strict_json(line) for line in self.path.read_bytes().splitlines()
                   if strict_json(line)["event"] == "source_update"]
        self.assertEqual(len(updates), 1)
        self.assertEqual(updates[0]["previous_source_sha256"], a18["source_sha256"])
        self.assertNotIn("gemini.py", updates[0]["previous_source_sha256"])



    def test_cli_sends_only_undecided_names_to_gemini_and_packs_them(self):
        feed = self.root / "na-feed.json"
        out = self.root / "decisions.jsonl"
        items = rows(4)
        items[0].update(unit="phrase", kind="place", coverage=[[47946, "road"], [47946, "place"]])
        feed.write_text(encode(items), encoding="utf-8")
        args = [
            "generate.py", "--mode", "batch", "--items", str(feed), "--out", str(out),
            "--ledger", str(self.path), "--loopback-port", "1", "--gemini-loopback-port", "2",
            "--gemini-review-approval", str(self.approval),
        ]
        openai = FakeBatch()
        choices = {"Boise 0": "bˈɔɪsi", "Boise 1": "bˈʊsi", "Boise 2": None, "Boise 3": "bad"}
        calls = []

        class FakeGemini:
            def generate(self, body):
                calls.append(body)
                public = strict_json(body["contents"][0]["parts"][0]["text"])
                ipa = choices[public["name"]]
                if ipa == "bad":
                    return reply(None, text='{"choice":"foreign"}')
                return reply(pick(body, ipa) if ipa else None)

        def invoke(code):
            with patch.object(generate.sys, "argv", args), \
                    patch.object(generate, "BatchAPI", return_value=openai), \
                    patch.object(generate, "stdin_key", return_value=TEST_BEARER), \
                    patch.object(gemini, "GeminiAPI", return_value=FakeGemini()), \
                    patch.object(gemini, "key_from_environment", side_effect=AssertionError("live credential")), \
                    patch.object(batch.BatchSession, "now", return_value=boise(10)), \
                    contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(generate.main(), code)

        def sol(request):
            return live_reply(request["body"], [
                {"id": row["id"], "decision": "read", "ipa": "bˈʊsi", "context_dependent": False}
                for row in request_rows(request["body"])
            ])

        def judge(request):
            return live_reply(request["body"], [
                {"id": row["id"], "choice": next(key for key, ipa in row["candidates"].items() if ipa == "bˈɔɪsi")}
                for row in request_rows(request["body"])
            ])

        invoke(0)
        for job, script in (("batch_0", None), ("batch_1", sol), ("batch_2", judge)):
            request, = openai.requests(job)
            openai.complete(job, script)
            invoke(5 if job == "batch_2" else 0)
        # The judge pass finishes and the same session runs Gemini: it stops at the review gate (exit 5).
        invoke(5)
        review = [strict_json(line) for line in self.path.read_bytes().splitlines()
                  if b'"event":"gemini_review"' in line][0]
        sheet = self.path.with_name(f"{self.path.name}.{review['batch_id']}.review.csv")
        with sheet.open(newline="", encoding="utf-8") as stream:
            self.assertEqual({row["outcome"] for row in csv.DictReader(stream)}, {"confirmed", "different_choice",
                                                                                 "abstained", "invalid_output"})
        sent = len(calls)
        self.assertEqual(sent, 4)
        invoke(5)
        self.assertEqual(len(calls), sent)
        self.approval.write_text(encode({"batch_id": review["batch_id"], "sha256": review["sha256"]}),
                                 encoding="utf-8")
        invoke(0)
        self.assertEqual(len(calls), sent)
        record, = strict_json(self.path.with_name(self.path.name + ".haiku-corroboration.json").read_bytes())["records"]
        self.assertEqual((record["id"], record["provider"], record["model"]), ("test-0", "google", GEMINI))
        manifest = strict_json(self.path.with_name(self.path.name + ".manifest.json").read_bytes())
        self.assertEqual((manifest["gemini_confirmed"], manifest["gemini_review_approved"]), (1, True))
        notes = [strict_json(line) for line in self.path.read_bytes().splitlines()
                 if b'"event":"haiku_complete"' in line]
        self.assertEqual([note["tie_breaker"] for note in notes], ["gemini"])


if __name__ == "__main__":
    unittest.main()
