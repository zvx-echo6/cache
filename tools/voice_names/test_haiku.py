"""Anthropic Batch contracts, human approval and promotion using offline fixtures."""

import contextlib
import csv
import io
import tempfile
import threading
import unittest
from collections import Counter
from datetime import timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch

import batch
import corroboration
import generate
import haiku
from batch import BatchPaused, BatchTransportError, digest, strict_json
from spend import FRAMING_TOKENS, HAIKU, BatchLedger, BatchPricing, Stop, encode
from test_batch import FakeBatch, boise, jsonl, rows
from test_live import TEST_BEARER, reply, request_rows


class FakeHaiku:
    def __init__(self):
        self.jobs = {}
        self.requests = {}
        self.outputs = {}
        self.calls = []
        self.lose_reply = False

    def create(self, data):
        name = f"msgbatch_{len(self.jobs)}"
        self.calls.append(("create", name))
        self.requests[name] = strict_json(data)["requests"]
        self.jobs[name] = {
            "id": name, "type": "message_batch", "processing_status": "in_progress",
            "request_counts": dict.fromkeys(haiku.RESULT_TYPES, 0) | {"processing": len(self.requests[name])},
        }
        if self.lose_reply:
            raise BatchTransportError("Fixture lost the create reply.")
        return self.jobs[name].copy()

    def retrieve(self, batch_id):
        self.calls.append(("retrieve", batch_id))
        return self.jobs[batch_id].copy()

    def cancel(self, batch_id):
        self.calls.append(("cancel", batch_id))
        self.jobs[batch_id]["processing_status"] = "canceling"
        return self.jobs[batch_id].copy()

    def results(self, batch_id):
        self.calls.append(("results", batch_id))
        return self.outputs[batch_id]

    def finish(self, job, respond=None, ended_at=None):
        records = [
            {"custom_id": request["custom_id"],
             "result": respond(index, request) if respond else answer(request, "bˈɔɪsi")}
            for index, request in enumerate(self.requests[job])
        ]
        counts = Counter(row["result"]["type"] for row in records)
        self.outputs[job] = jsonl(reversed(records))
        self.jobs[job].update(
            processing_status="ended", ended_at=(ended_at or boise(21)).isoformat(),
            request_counts={kind: counts[kind] for kind in (*haiku.RESULT_TYPES, "processing")},
        )


def answer(request, ipa=None, *, reason="end_turn", text=None):
    data = strict_json(request["params"]["messages"][0]["content"])
    choice = next((row["id"] for row in data["candidates"] if row["ipa"] == ipa), None)
    return {
        "type": "succeeded", "message": {
            "type": "message", "role": "assistant", "model": HAIKU, "stop_reason": reason,
            "usage": {"input_tokens": 100, "output_tokens": 20, "service_tier": "batch"},
            "content": [{"type": "text", "text": encode({"choice": choice}) if text is None else text}],
        },
    }


def work(count):
    return [{
        "item": item | {"language_flags": ["fr"], "language_by_country": {"Canada": ["fr"]}},
        "coverage": item["coverage"],
        "candidates": {"c0": "bˈɔɪsi", "c1": "bˈɔɪzi", "c2": "bˈʊsi"},
        "judge_choice": "c0", "blind_reads": {"luna": "bˈɔɪsi", "sol": "bˈʊsi"},
    } for item in rows(count)]


class HaikuTest(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.root = Path(root.name)
        self.path = self.root / "batch.ledger.jsonl"
        self.approval = self.root / "approval.json"
        self.api = FakeHaiku()
        self.pricing = BatchPricing.load()

    def ledger(self):
        return BatchLedger(self.path, {"items_sha256": "fixture"}, self.pricing)

    def session(self, ledger, **options):
        return haiku.HaikuSession(ledger, self.api, **({"clock": lambda: boise(10)} | options))

    def submit(self, ledger, work_rows, *, stage="cal/tie-breaker"):
        with self.assertRaisesRegex(BatchPaused, "Submitted"):
            self.session(ledger).fetch_work(stage, work_rows, collect_only=False)

    def approve(self, ledger):
        review = ledger.notes["haiku_review"]
        self.approval.write_text(encode({key: review[key] for key in ("batch_id", "sha256")}), encoding="utf-8")
        haiku.review_gate(ledger, self.approval)

    def test_published_batch_rate_and_thinking_usage(self):
        self.assertEqual(self.pricing.record["anthropic"]["tier"], "batch")
        self.assertEqual(self.pricing.rate("anthropic", HAIKU)[:3], (50, 5, 250))
        usage = self.pricing.usage({"provider": "anthropic", "model": HAIKU}, {
            "model": HAIKU, "usage": {"input_tokens": 2, "output_tokens": 10, "service_tier": "batch",
                                     "output_tokens_details": {"thinking_tokens": 2}},
        })
        self.assertEqual(usage["cost_nusd"], 2600)
        self.assertEqual(usage["reasoning_tokens"], 2)

    def test_low_effort_blind_prompt_random_mapping_and_strict_choice(self):
        item, = work(1)
        body, context = haiku.make_request(item, shuffle=lambda ids: ids.reverse())
        public = strict_json(body["messages"][0]["content"])
        self.assertEqual(set(public), {"name", "kind", "admin", "candidates",
                                       "language_flags", "language_by_country"})
        self.assertEqual(public["candidates"][2], {"id": "c2", "ipa": item["candidates"]["c0"]})
        self.assertEqual(context["choice_mapping"]["c2"]["judge_candidate_id"], "c0")
        self.assertEqual(body["thinking"], {"type": "disabled"})
        self.assertEqual(body["output_config"]["effort"], "low")
        schema = body["output_config"]["format"]["schema"]
        self.assertEqual(schema["required"], ["choice"])
        self.assertFalse(schema["additionalProperties"])
        self.assertIn({"type": "null"}, schema["properties"]["choice"]["anyOf"])
        self.assertEqual(body["inference_geo"], "global")
        self.assertEqual(body["service_tier"], "standard_only")
        request = {"tiebreak": context, "job": "custom"}
        fixture = {"params": body}
        for response, expected in [
            (answer(fixture, "bˈɔɪsi"), "confirmed"), (answer(fixture, "bˈʊsi"), "different_choice"),
            (answer(fixture), "abstained"), (answer(fixture, "bˈɔɪsi", reason="refusal"), "refusal"),
            (answer(fixture, text='{"choice":"C2"}'), "invalid_output"),
            (answer(fixture, text='{"choice":"c2","choice":"c2"}'), "invalid_output"),
            (answer(fixture, "bˈɔɪsi", reason="max_tokens"), "invalid_output"),
        ]:
            with self.subTest(expected=expected, response=response):
                result = haiku.evaluate(request, response["message"], "msgbatch_0")
                self.assertEqual(result["outcome"], expected)
                self.assertEqual(result["confirmed"], expected == "confirmed")

    def test_reads_only_the_named_key_variable_through_an_offline_stub(self):
        with patch.object(haiku.os, "getenv", return_value="synthetic-local-auth") as get:
            self.assertEqual(haiku.key_from_environment("TEST_CACHE_HAIKU_KEY"), "synthetic-local-auth")
            get.assert_called_once_with("TEST_CACHE_HAIKU_KEY")
        with patch.object(haiku.os, "getenv", return_value="bad\nheader") as get:
            with self.assertRaisesRegex(Stop, "no usable credential") as refused:
                haiku.key_from_environment("TEST_CACHE_HAIKU_KEY")
            self.assertNotIn("bad", str(refused.exception))
            get.assert_called_once()

    def test_short_context_rejection_happens_before_reservation_or_transport(self):
        item, = work(1)
        item["item"]["target"] = "x" * 100_000
        with self.ledger() as ledger:
            with self.assertRaisesRegex(Stop, "short-context"):
                self.session(ledger).fetch_work("cal/tie-breaker", [item], collect_only=False)
            self.assertFalse(ledger.attempts)
            self.assertIsNone(ledger.pending_batch)
            self.assertEqual(ledger.spent, 0)
        self.assertEqual(self.api.calls, [])

    def test_pilot_never_exceeds_200_and_wrong_approval_blocks_any_more_work(self):
        slate = work(201)
        with self.ledger() as ledger:
            self.submit(ledger, slate)
            self.assertEqual(len(self.api.requests["msgbatch_0"]), 200)
            reserve = ledger.spent
        self.api.finish("msgbatch_0")
        with self.ledger() as ledger:
            self.session(ledger).collect()
            self.assertLess(ledger.spent, reserve)
            self.assertEqual(ledger.actual, 200 * 10_000)
            self.assertEqual(haiku.corroborations(ledger), {})
            with self.assertRaises(Stop) as stop:
                haiku.review_gate(ledger, self.approval)
            self.assertEqual(stop.exception.code, 5)
            for bad in ({"batch_id": "msgbatch_wrong", "sha256": ledger.notes["haiku_review"]["sha256"]},
                        {"batch_id": "msgbatch_0", "sha256": "0000"}):
                self.approval.write_text(encode(bad), encoding="utf-8")
                with self.assertRaises(Stop) as stop:
                    haiku.review_gate(ledger, self.approval)
                self.assertEqual(stop.exception.code, 5)
            with self.assertRaisesRegex(Stop, "review approval"):
                self.session(ledger).fetch_work("cal/tie-breaker", slate, collect_only=False)
            self.assertEqual(len(self.api.jobs), 1)
        sheet = next(self.root.glob("*.review.csv"))
        with sheet.open(newline="", encoding="utf-8") as stream:
            review_rows = list(csv.DictReader(stream))
        self.assertEqual(len(review_rows), 200)
        self.assertEqual(review_rows[0]["judge_pick"], "bˈɔɪsi")
        self.assertEqual(review_rows[0]["haiku_ipa"], "bˈɔɪsi")
        self.assertEqual(strict_json(review_rows[0]["language_flags"]), ["fr"])
        with self.ledger() as ledger:
            self.assertEqual(digest(sheet.read_bytes()), ledger.notes["haiku_review"]["sha256"])
            self.approve(ledger)
            self.assertEqual(len(haiku.corroborations(ledger)), 200)
            self.submit(ledger, slate)
            self.assertEqual(len(self.api.requests["msgbatch_1"]), 1)

    def test_cancel_collect_and_requeue_preserve_batch_holds(self):
        items = work(2)
        with self.ledger() as ledger:
            self.submit(ledger, items)
            self.assertGreater(ledger.spent, 0)
        clock = boise(23, 30)

        def wait(seconds):
            nonlocal clock
            clock += timedelta(seconds=seconds)
            self.api.finish("msgbatch_0", lambda i, request: answer(request, "bˈɔɪsi") if i == 0
                            else {"type": "canceled"}, ended_at=clock)

        with self.ledger() as ledger:
            with self.assertRaisesRegex(BatchPaused, "is in_progress"):
                self.session(ledger, clock=lambda: boise(1)).collect()
            self.session(ledger, clock=lambda: clock, sleep=wait).collect(closeout=True)
            self.assertIsNone(ledger.pending_batch)
            self.assertEqual(ledger.spent, 10_000)
            self.approve(ledger)
            next_day = boise(8) + timedelta(days=1)
            with self.assertRaises(BatchPaused):
                self.session(ledger, clock=lambda: next_day).fetch_work("cal/tie-breaker", items, collect_only=False)
            self.assertEqual(len(self.api.requests["msgbatch_1"]), 1)
            self.assertEqual(ledger.pending_batch["requests"][0]["ids"], ["test-1"])
        self.assertEqual([op for op, _ in self.api.calls],
                         ["create", "retrieve", "retrieve", "cancel", "retrieve", "results", "create"])

    def test_lost_create_reply_does_not_resubmit_and_recovers_by_terminal_custom_ids(self):
        self.api.lose_reply = True
        with self.ledger() as ledger:
            with self.assertRaisesRegex(Stop, "lost the create reply"):
                self.session(ledger).fetch_work("cal/tie-breaker", work(1), collect_only=False)
            reserve = ledger.spent
        self.api.finish("msgbatch_0")
        with self.ledger() as ledger:
            with self.assertRaisesRegex(Stop, "outcome is unresolved"):
                self.session(ledger).collect()
            self.assertEqual(ledger.spent, reserve)
            self.session(ledger, reconcile_id="msgbatch_0").collect()
            self.assertIsNone(ledger.pending_batch)
            self.assertEqual(ledger.spent, 10_000)
        self.assertEqual([op for op, _ in self.api.calls], ["create", "retrieve", "results", "retrieve"])

    def test_count_mismatch_neither_settles_nor_promotes(self):
        with self.ledger() as ledger:
            self.submit(ledger, work(2))
        self.api.finish("msgbatch_0")
        self.api.jobs["msgbatch_0"]["request_counts"].update(succeeded=1, expired=1)
        with self.ledger() as ledger:
            reserve = ledger.spent
            with self.assertRaisesRegex(Stop, "do not reconcile"):
                self.session(ledger).collect()
            self.assertEqual(ledger.spent, reserve)
            self.assertEqual(haiku.corroborations(ledger), {})

    def test_raw_https_contract_exercised_on_loopback(self):
        calls = []
        errors = []
        provider = self.api

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def dispatch(self):
                try:
                    assert self.headers["Authorization"] == "Bearer " + TEST_BEARER
                    assert self.headers["anthropic-version"] == "2026-10-21"
                    assert self.headers["Content-Type"] == "application/json"
                    calls.append((self.command, self.path))
                    if self.path == "/v1/messages/batches":
                        document = provider.create(self.rfile.read(int(self.headers["Content-Length"])))
                    elif self.path == "/v1/messages/batches/msgbatch_0/cancel":
                        document = provider.cancel("msgbatch_0")
                    elif self.path == "/v1/messages/batches/msgbatch_0":
                        document = provider.retrieve("msgbatch_0")
                    else:
                        assert self.path == "/v1/messages/batches/msgbatch_0/results"
                        document = provider.results("msgbatch_0")
                    data = document if isinstance(document, bytes) else encode(document).encode()
                    self.send_response(200)
                    self.end_headers()
                    self.wfile.write(data)
                except Exception as error:
                    errors.append(type(error).__name__)
                    self.send_error(400)

            do_GET = dispatch
            do_POST = dispatch

        with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            self.api = haiku.HaikuAPI(TEST_BEARER, server.server_address[1])
            try:
                with self.ledger() as ledger:
                    self.submit(ledger, work(1))
                    self.session(ledger, clock=lambda: boise(23, 30),
                                 sleep=lambda _: provider.finish("msgbatch_0")).collect(closeout=True)
            finally:
                server.shutdown()
                thread.join()
        self.assertEqual(errors, [])
        self.assertEqual(calls, [
            ("POST", "/v1/messages/batches"), ("GET", "/v1/messages/batches/msgbatch_0"),
            ("POST", "/v1/messages/batches/msgbatch_0/cancel"), ("GET", "/v1/messages/batches/msgbatch_0"),
            ("GET", "/v1/messages/batches/msgbatch_0/results"),
        ])
        self.assertFalse(any(TEST_BEARER.encode() in path.read_bytes() for path in self.root.iterdir()))

    def test_cli_language_review_and_same_scope_promotion(self):
        feed = self.root / "na-feed.json"
        out = self.root / "decisions.jsonl"
        source = self.root / "published.json"
        vocab = self.root / "kokoro.txt"
        items = rows(4)
        items[0].update(
            unit="phrase", kind="place", coverage=[[47946, "road"], [47946, "place"], [47947, "place"]],
            language_flags=["es", "fr"], language_by_country={"Mexico": ["es"], "Canada": ["fr"]},
        )
        items[1].update(language_flags=["fr"], language_by_country={"Canada": ["fr"]})
        items[2].update(language_flags=["es"], language_by_country={"Mexico": ["es"]})
        feed.write_text(encode(items), encoding="utf-8")
        source.write_text(encode({
            "items_sha256": digest(feed.read_bytes()), "ledger_sha256": None,
            "records": [{
                "id": "test-0", "key": "boise 0", "coverage": [[47947, "place"]], "source": "wikipedia",
                "page_title": "Boise 0", "revision_id": 123, "licence": "CC BY-SA 4.0",
                "source_scope": "test", "variants": [{"notation": "ipa", "transcription": "kˈæʃ"}],
            }],
        }), encoding="utf-8")
        vocab.write_text("".join(f"{c} {i}\n" for i, c in enumerate(sorted(generate.PHONE | {" "}))),
                         encoding="utf-8")
        args = [
            "generate.py", "--mode", "batch", "--items", str(feed), "--out", str(out),
            "--ledger", str(self.path), "--published-readings", str(source), "--kokoro-tokens", str(vocab),
            "--loopback-port", "1", "--haiku-loopback-port", "2", "--haiku-review-approval", str(self.approval),
        ]
        openai = FakeBatch()

        def invoke(code):
            with patch.object(generate.sys, "argv", args), \
                    patch.object(generate, "BatchAPI", return_value=openai), \
                    patch.object(generate, "stdin_key", return_value=TEST_BEARER), \
                    patch.object(haiku, "HaikuAPI", return_value=self.api), \
                    patch.object(haiku, "key_from_environment", side_effect=AssertionError("live credential path")), \
                    patch.object(batch.BatchSession, "now", return_value=boise(10)), \
                    contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(generate.main(), code)

        def sol(request):
            return reply(request["body"], [
                {"id": row["id"], "decision": "read", "ipa": "bˈʊsi", "context_dependent": False}
                for row in request_rows(request["body"])
            ])

        def judge(request):
            return reply(request["body"], [
                {"id": row["id"], "choice": next(key for key, ipa in row["candidates"].items() if ipa == "bˈɔɪsi")}
                for row in request_rows(request["body"])
            ])

        invoke(0)
        for job, script in (("batch_0", None), ("batch_1", sol), ("batch_2", judge)):
            request, = openai.requests(job)
            found = {row["id"]: row for row in request_rows(request["body"])}
            self.assertEqual(found["test-0"]["language_flags"], ["es", "fr"])
            self.assertEqual(found["test-1"]["language_by_country"], {"Canada": ["fr"]})
            self.assertNotIn("language_flags", found["test-3"])
            openai.complete(job, script)
            invoke(0)
        choices = {"Boise 0": ("bˈɔɪsi", "end_turn", None), "Boise 1": ("bˈʊsi", "end_turn", None),
                   "Boise 2": ("bˈɔɪsi", "refusal", None), "Boise 3": (None, "end_turn", '{"choice":"foreign"}')}

        def haiku_answers(_, request):
            public = strict_json(request["params"]["messages"][0]["content"])
            ipa, reason, text = choices[public["name"]]
            return answer(request, ipa, reason=reason, text=text)

        self.api.finish("msgbatch_0", haiku_answers)
        invoke(5)
        sheet = self.path.with_name(self.path.name + ".msgbatch_0.review.csv")
        with sheet.open(newline="", encoding="utf-8") as stream:
            self.assertEqual({row["outcome"] for row in csv.DictReader(stream)},
                             {"confirmed", "different_choice", "refusal", "invalid_output"})
        confirmed_path = self.path.with_name(self.path.name + ".haiku-corroboration.json")
        self.assertEqual(strict_json(confirmed_path.read_bytes())["records"], [])
        self.approval.write_text(encode({"batch_id": "msgbatch_0", "sha256": digest(sheet.read_bytes())}),
                                 encoding="utf-8")
        invoke(0)
        record, = strict_json(confirmed_path.read_bytes())["records"]
        self.assertEqual((record["id"], record["provider"], record["model"]), ("test-0", "anthropic", HAIKU))
        self.assertEqual(record["coverage"], [[47946, "place"]])
        self.assertEqual(record["language_flags"], ["es", "fr"])
        self.assertIn("msgbatch_0:", record["record_id"])
        self.assertEqual(corroboration.source_record(record)["choice_mapping"], record["choice_mapping"])
        decisions = [strict_json(line) for line in out.read_bytes().splitlines()]
        self.assertEqual({(tuple(row["coverage"][0]), row["ipa"]) for row in decisions if "ipa" in row},
                         {((47946, "place"), "bˈɔɪsi"), ((47947, "place"), "kˈæʃ")})
        manifest = strict_json(self.path.with_name(self.path.name + ".manifest.json").read_bytes())
        self.assertEqual(manifest["language_counts"]["es"]["haiku_results"], 2)
        self.assertEqual(manifest["language_counts"]["fr"]["haiku_confirmed"], 1)
        self.assertEqual(manifest["language_counts"]["unflagged"]["haiku_confirmed"], 0)
        self.assertEqual(manifest["language_context_by_id"]["test-2"]["language_flags"], ["es"])
        self.assertEqual(len(self.api.jobs), 1)
        self.assertEqual(self.pricing.record["anthropic"]["short_context_max_input"], 100_000)
        self.assertLess(FRAMING_TOKENS, 100_000)
