"""Stage A uses the same urllib transport and pipeline against a loopback server."""

import contextlib
import io
import json
import os
import shutil
import tempfile
import threading
import unittest
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch

import generate
from pipeline import (
    LOCALITIES_COMMON5, calibration_sample, check_calibration, decisions, eligible_items, run_passes,
    stable_order,
)
from spend import FRAMING_TOKENS, LUNA, SOL, Ledger, encode, usd

TEST_BEARER = uuid.uuid4().hex
USAGE = {
    "input_tokens": 100, "input_tokens_details": {"cached_tokens": 20},
    "output_tokens": 40, "output_tokens_details": {"reasoning_tokens": 10},
    "total_tokens": 140,
}


def fixture_items(count):
    return [{
        "id": f"test-{i}", "key": f"boise {i}", "unit": "word", "target": f"Boise {i}",
        "label": f"Boise {i} Road", "kind": "road", "admin": ["US", "Idaho"],
        "frequency": 1, "baseline": "bˈɔɪzi", "coverage": [[47946, "road"]],
    } for i in range(count)]


def reply(request, rows=None, usage=USAGE):
    if rows is None:
        rows = [
            {"id": row["id"], "decision": "read", "ipa": "bˈɔɪsi", "context_dependent": False}
            for row in json.loads(request["input"][1]["content"])["items"]
        ]
    return {
        "status": "completed", "model": request["model"] + "-2026-12-01", "usage": usage,
        "output": [{"type": "reasoning"}, {"type": "message", "role": "assistant",
                   "status": "completed", "content": [
                       {"type": "output_text", "text": encode({"items": rows})},
                   ]}],
    }


def request_rows(request):
    return request_payload(request)["items"]


def request_payload(request):
    payload = json.loads(request["input"][1]["content"])
    if "areas" in payload:
        areas = payload.pop("areas")
        prefixes = payload.pop("contexts")
        contexts = []
        evidence = payload.pop("languages", [])
        for row in payload["items"]:
            indices = prefixes[row["admin"]] + row.pop("extra", [])
            context = [areas[index] for index in indices]
            if context not in contexts:
                contexts.append(context)
            row["admin"] = contexts.index(context)
            if "lang" in row:
                row.update(evidence[row.pop("lang")])
        payload["contexts"] = contexts
    return payload


class Loopback:
    def __init__(self, response_script):
        self.script = response_script
        self.calls = []
        self.errors = []

    def __enter__(self):
        owner = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def do_POST(self):
                wire = self.rfile.read(int(self.headers["Content-Length"]))
                try:
                    assert self.path == "/v1/responses"
                    assert self.headers["Authorization"] == "Bearer " + TEST_BEARER
                    assert TEST_BEARER.encode() not in wire
                    request = json.loads(wire)
                    assert "temperature" not in request
                    assert request["tools"] == [] and request["store"] is False
                    assert request["service_tier"] == "default"
                    assert request["text"]["format"]["strict"] is True
                    assert len(request_rows(request)) <= 50
                    assert all("baseline" not in row and "coverage" not in row
                               for row in request_rows(request))
                    owner.calls.append(request)
                    status, response = owner.script(request, len(owner.calls) - 1)
                except Exception as error:
                    owner.errors.append(type(error).__name__)
                    status, response = 400, {"error": "loopback assertion failed"}
                data = response if isinstance(response, bytes) else encode(response).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.port = self.server.server_address[1]
        return self

    def __exit__(self, *_):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()


class LiveTest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.path = Path(scratch.name)
        self.ledger = self.path / "ledger.jsonl"
        self.out = self.path / "decisions.jsonl"
        self.logs = self.path / "cli.log"

    def run_cli(self, items, port, cap="15", batch_size=50, stdin=None, key_flag=True,
                sol_selection=None, workers=None):
        feed = self.path / "items.json"
        feed.write_text(encode(items), encoding="utf-8")
        args = [
            "generate.py", "--mode", "live", "--items", str(feed), "--ledger", str(self.ledger),
            "--out", str(self.out), "--cap-usd", cap, "--batch-size", str(batch_size),
            "--loopback-port", str(port),
        ]
        if key_flag:
            args.append("--key-stdin")
        if sol_selection is not None:
            args.extend(["--sol-selection", sol_selection])
        if workers is not None:
            args.extend(["--workers", str(workers)])
        stdout = io.StringIO()
        stderr = io.StringIO()
        if stdin is None:
            stdin = io.StringIO(TEST_BEARER + "\n")
        with patch.object(generate.sys, "argv", args), patch.object(generate.sys, "stdin", stdin), \
                patch.object(generate.time, "sleep") as backoff, \
                contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            rc = generate.main()
        with self.logs.open("a", encoding="utf-8") as log:
            log.write(f"exit={rc}\n" + stdout.getvalue() + stderr.getvalue())
        self.assert_secret_absent(stdout.getvalue(), stderr.getvalue())
        return rc, [call.args[0] for call in backoff.call_args_list]

    def events(self, kind):
        return [event for line in self.ledger.read_text().splitlines()
                if (event := json.loads(line))["event"] == kind]

    def assert_secret_absent(self, *strings):
        for value in strings:
            self.assertFalse(TEST_BEARER in value, "synthetic key appeared in CLI output")
        for path in (self.ledger, self.out, self.logs):
            if path.exists():
                self.assertFalse(TEST_BEARER.encode() in path.read_bytes(),
                                 f"synthetic key appeared in {path.name}")

    def evidence(self, name):
        proof = os.environ.get("NAMES6_PROOF_DIR")
        if proof:
            directory = Path(proof) / name
            directory.mkdir(parents=True, exist_ok=True)
            for path in (self.ledger, self.out, self.logs):
                shutil.copy2(path, directory)

    def test_cap_blocks_crossing_request_and_resume_skips_finished_batch(self):
        items = fixture_items(2)
        ordered = calibration_sample(items)
        sol_body = generate.request_body(SOL, ordered, 128)
        sol_input = len(sol_body) + FRAMING_TOKENS
        sol_output = 2 * 128
        sol_reserve = sol_input * 2000 + sol_output * 10000
        luna_cost = 80 * 100 + 20 * 10 + 40 * 500
        cap = usd(sol_reserve + luna_cost - 1)

        def respond(request, index):
            if index == 0:
                return 200, reply(request)
            self.assertEqual(request["model"], SOL)
            usage = {"input_tokens": sol_input, "output_tokens": sol_output}
            return 200, reply(request, usage=usage)

        with Loopback(respond) as server:
            self.assertEqual(self.run_cli(items, server.port, cap)[0], 3)
            self.assertEqual([r["model"] for r in server.calls], [LUNA])
            stop, = self.events("stop")
            self.assertEqual(stop["reason"], "request_cap")
            self.assertEqual(stop["next_reserve_nusd"], sol_reserve)
            self.assertEqual(stop["spent_nusd"] + stop["next_reserve_nusd"], stop["cap_nusd"] + 1)
            self.assertEqual(self.run_cli(items, server.port, "0.5")[0], 0)
            self.assertEqual([r["model"] for r in server.calls], [LUNA, SOL])
            before = self.out.read_bytes()
            self.assertEqual(self.run_cli(items, server.port, "0.5")[0], 0)
            self.assertEqual(len(server.calls), 2)
            self.assertEqual(before, self.out.read_bytes())
            self.assertEqual(self.events("complete")[0]["actual_usd"], usd(luna_cost + sol_reserve))
            self.assertEqual(server.errors, [])
        self.evidence("request-cap-and-resume")

    def test_retries_partial_repair_judge_and_secret_redaction(self):
        items = fixture_items(2)
        for row in items:
            row["frequency"] = 25

        def respond(request, index):
            ids = [row["id"] for row in request_rows(request)]
            if index in (0, 1):
                return (429 if index == 0 else 500), {
                    "model": LUNA, "usage": USAGE, "error": {"message": TEST_BEARER},
                }
            if index == 2:
                rows = [{"id": ids[0], "decision": "read", "ipa": "bˈɔɪsi", "context_dependent": False},
                        {"id": ids[1], "decision": "read", "ipa": "<bad>", "context_dependent": False}]
                return 200, reply(request, rows)
            if request["text"]["format"]["name"] == "idaho_judgments":
                row, = request_rows(request)
                choice = next(k for k, ipa in row["candidates"].items() if ipa == "bˈɔɪsi")
                return 200, reply(request, [{"id": row["id"], "choice": choice}])
            if request["model"] == SOL:
                rows = [{"id": ids[0], "decision": "read", "ipa": "bˈɔɪsi", "context_dependent": False},
                        {"id": ids[1], "decision": "read", "ipa": "bˈʊsi", "context_dependent": False}]
                return 200, reply(request, rows)
            return 200, reply(request)

        class OneLine(io.StringIO):
            def readline(self, *args):
                if self.tell():
                    raise AssertionError("read past the first key line")
                return super().readline(*args)

        with Loopback(respond) as server:
            rc, backoffs = self.run_cli(items, server.port, stdin=OneLine(TEST_BEARER + "\nignored\n"))
            self.assertEqual(rc, 0)
            # 429 uses the shared dispatch pause. Only the 500 sleeps locally.
            self.assertEqual(backoffs, [2])
            self.assertEqual(len(server.calls), 6)
            self.assertEqual(len(request_rows(server.calls[3])), 1)
            self.assertEqual(request_rows(server.calls[3])[0]["id"], request_rows(server.calls[2])[1]["id"])
            self.assertEqual(server.errors, [])
        responses = self.events("response")
        self.assertEqual([row["http_status"] for row in responses], [429, 500, 200, 200, 200, 200])
        self.assertEqual(responses[0]["raw"]["body_error"], "credential redacted")
        self.assertEqual(responses[0]["usage"]["reasoning_tokens"], 10)
        spent = 4 * (80 * 100 + 20 * 10 + 40 * 500) + 2 * (80 * 2000 + 20 * 100 + 40 * 10000)
        self.assertEqual(self.events("complete")[0]["actual_usd"], usd(spent))
        output = [json.loads(line) for line in self.out.read_text().splitlines()]
        self.assertEqual(sorted(row["status"] for row in output), ["candidate", "keep_joe"])
        self.assertEqual(sum("ipa" in row for row in output), 1)
        self.assert_secret_absent()
        self.evidence("billed-retries-repair-judge")

    def test_projection_stops_after_250_items(self):
        items = fixture_items(1300)
        self.assertEqual(len(calibration_sample(items)), 250)

        def respond(request, _):
            # Actual synthetic Sol output near the request limit makes the
            # extrapolation alone exceed the supplied cap.
            usage = {"input_tokens": 100, "output_tokens": request["max_output_tokens"]}
            return 200, reply(request, usage=usage)

        with Loopback(respond) as server:
            self.assertEqual(self.run_cli(items, server.port, "1")[0], 3)
            self.assertEqual([r["model"] for r in server.calls], [LUNA] * 5 + [SOL] * 5)
            self.assertEqual(server.errors, [])
        report, = self.events("calibration")
        self.assertEqual(report["agree"], 250)
        self.assertEqual(report["projected_stages"]["sol"]["items"], 1050)
        self.assertGreater(report["projected_total_nusd"], 1_000_000_000)
        stop, = self.events("stop")
        self.assertEqual(stop["reason"], "calibration_projection")
        self.evidence("projection-stop")

    def test_projection_continues_and_models_use_one_ledger(self):
        items = fixture_items(252)
        # Make any unselected rows certain to require Sol in the full run.
        with Loopback(lambda request, _: (200, reply(request))) as server:
            self.assertEqual(self.run_cli(items, server.port)[0], 0)
            self.assertEqual([r["model"] for r in server.calls], [LUNA] * 5 + [SOL] * 5 + [LUNA, SOL])
            self.assertEqual(server.errors, [])
        self.assertEqual(len(self.events("run")), 1)
        self.assertEqual(len(self.out.read_text().splitlines()), 252)
        self.assertEqual(self.events("calibration")[0]["projected_stages"]["sol"]["items"], 2)
        self.evidence("projection-continues")

    def test_cli_sends_six_loopback_requests_per_stage(self):
        simultaneous = threading.Barrier(6)

        def respond(request, _):
            simultaneous.wait(timeout=5)
            return 200, reply(request)

        with Loopback(respond) as server:
            self.assertEqual(self.run_cli(fixture_items(6), server.port, batch_size=1, workers=6)[0], 0)
            self.assertEqual([request["model"] for request in server.calls], [LUNA] * 6 + [SOL] * 6)
            self.assertEqual(server.errors, [])
        self.assertEqual(len(self.events("response")), 12)

    def test_signed_comparison_upgrade_resumes_a_finished_calibration(self):
        items = fixture_items(252)
        items[0]["frequency"] = 25
        judge_id = items[0]["id"]

        def respond(request, _):
            if request["text"]["format"]["name"] == "idaho_judgments":
                return 200, reply(request, [{"id": judge_id, "choice": "c0"}])
            rows = [{
                "id": row["id"], "decision": "read", "context_dependent": False,
                "ipa": "bˈʊsi" if row["id"] == judge_id and request["model"] == SOL else "bˈɔɪsi",
            } for row in request_rows(request)]
            return 200, reply(request, rows)

        with Loopback(respond) as server:
            self.assertEqual(self.run_cli(items, server.port)[0], 0)
            first_events = [json.loads(line) for line in self.ledger.read_text().splitlines()]
            legacy = []
            for event in first_events:
                if event["event"] == "run":
                    event["contract"]["source_sha256"] = generate.PRE_CANONICAL_SOURCE
                if event["event"] == "calibration":
                    event.pop("comparison")
                    event["projected_total_nusd"] = 999 * 10**9
                    legacy.append(event)
                    break
                legacy.append(event)
            self.assertEqual(sum(event.get("stage") == "cal/judge" for event in legacy), 1)
            original = "".join(encode(event) + "\n" for event in legacy).encode()
            self.ledger.write_bytes(original)
            server.calls.clear()

            self.assertEqual(self.run_cli(items, server.port)[0], 0)
            self.assertEqual([request["model"] for request in server.calls], [LUNA, SOL])
            calibration_ids = set(legacy[-1]["ids"])
            self.assertTrue(all(row["id"] not in calibration_ids for request in server.calls
                                for row in request_rows(request)))
            self.assertEqual(len(self.events("source_update")), 1)
            self.assertEqual(len(self.events("calibration")), 2)
            self.assertEqual(self.events("calibration")[-1]["accounted_nusd"],
                             legacy[-1]["accounted_nusd"])
            self.assertTrue(self.ledger.read_bytes().startswith(original))

            before = self.ledger.read_bytes()
            changed_feed = [dict(items[0], label="Changed item")] + items[1:]
            self.assertEqual(self.run_cli(changed_feed, server.port)[0], 4)
            self.assertEqual(self.ledger.read_bytes(), before)
            self.assertEqual(len(server.calls), 2)
            self.assertEqual(server.errors, [])

    def test_approved_selection_at_the_cli_keeps_luna_only_as_joe(self):
        items = fixture_items(5)
        items[0].update(unit="phrase", locality=True, frequency=1)
        items[2].update(unit="phrase", frequency=5)
        items[3].update(unit="phrase", frequency=4)
        items[4].update(frequency=25)
        by_id = {item["id"]: item for item in items}

        def respond(request, _):
            rows = []
            for item in request_rows(request):
                item_id = item["id"]
                if item_id == items[0]["id"]:
                    ipa = None if request["model"] == LUNA else "bˈʊsi"
                elif item_id == items[4]["id"]:
                    ipa = by_id[item_id]["baseline"]
                else:
                    ipa = "bˈɔɪsi"
                rows.append({
                    "id": item_id, "decision": "read" if ipa else "uncertain", "ipa": ipa,
                    "context_dependent": False,
                })
            return 200, reply(request, rows)

        with Loopback(respond) as server:
            self.assertEqual(self.run_cli(items, server.port, sol_selection=LOCALITIES_COMMON5)[0], 0)
            self.assertEqual([request["model"] for request in server.calls], [LUNA, SOL])
            self.assertEqual({row["id"] for row in request_rows(server.calls[1])},
                             {item["id"] for item in items[:3]})
            self.assertEqual(server.errors, [])
        output = {row["id"]: row for line in self.out.read_text().splitlines()
                  if (row := json.loads(line))}
        luna_only = output[items[3]["id"]]
        self.assertEqual(luna_only["status"], "keep_joe")
        self.assertNotIn("ipa", luna_only)
        self.assertNotIn("source", luna_only)
        self.assertEqual(output[items[2]["id"]]["ipa"], "bˈɔɪsi")
        stats, = self.events("calibration")
        self.assertEqual(stats["sol_selection"], LOCALITIES_COMMON5)
        self.assertEqual(stats["projected_stages"]["judge"], {"items": 0, "cost_nusd": 0})
        self.assertEqual(stats["stages"]["sol"]["items"], 3)

    @unittest.skipUnless(os.environ.get("NAMES6C_PAID_LEDGER"), "paid calibration fixture not supplied")
    def test_approved_gate_with_real_paid_calibration(self):
        original = Path(os.environ["NAMES6C_PAID_LEDGER"]).read_bytes()
        self.ledger.write_bytes(original)
        raw_items = Path(os.environ["NAMES6C_IDAHO_ITEMS"]).read_bytes()
        items = generate.live_items(raw_items)
        contract = generate.live_contract(raw_items, 50, 128)
        cap = 15_000_000_000

        class ReachedFullPass(Exception):
            pass

        def stop_before_request(stage, rows, choices=None):
            self.assertEqual(stage, "full/luna")
            self.assertEqual(len(rows), 44_450)
            self.assertIsNone(choices)
            raise ReachedFullPass

        with Ledger(self.ledger, contract, cap, generate.LEDGER_PREDECESSORS) as ledger:
            stats = check_calibration(ledger, eligible_items(items), sol_selection=LOCALITIES_COMMON5)
            self.assertEqual(stats["accounted_nusd"], 179_400_300)
            self.assertEqual(stats["projected_total_nusd"], 11_391_959_262)
            self.assertEqual(stats["projected_stages"]["sol"]["items"], 14_668)
            self.assertEqual(stats["projected_stages"]["judge"], {"items": 0, "cost_nusd": 0})
            with self.assertRaises(ReachedFullPass):
                run_passes(ledger, items, stop_before_request, sol_selection=LOCALITIES_COMMON5)
            self.assertEqual(len(ledger.attempts), 11)
            self.assertEqual(ledger.spent, 179_400_300)
        self.assertTrue(self.ledger.read_bytes().startswith(original))
        self.assertEqual(len(self.events("response")), 11)

    def test_unbilled_500_retries_stop_at_three_and_keep_reservations(self):
        with Loopback(lambda request, _: (500, b"invalid JSON")) as server:
            self.assertEqual(self.run_cli(fixture_items(1), server.port), (4, [1, 2, 4]))
            self.assertEqual(len(server.calls), 4)
            self.assertEqual(self.run_cli(fixture_items(1), server.port)[0], 4)
            self.assertEqual(len(server.calls), 4)
            self.assertEqual(server.errors, [])
        for start, response in zip(self.events("start"), self.events("response")):
            self.assertIsNone(response["usage"])
            self.assertEqual(response["charged_nusd"], start["reserve_nusd"])
        self.evidence("unknown-usage-retry-limit")

    def test_same_cap_resume_after_interruption_keeps_outstanding_hold(self):
        items = fixture_items(2)
        with Loopback(lambda request, _: (200, reply(request))) as server:
            original = generate.Responses.post

            def interrupted(client, body):
                if json.loads(body)["model"] == SOL:
                    raise KeyboardInterrupt
                return original(client, body)

            with patch.object(generate.Responses, "post", interrupted):
                self.assertEqual(self.run_cli(items, server.port)[0], 4)
            self.assertEqual([request["model"] for request in server.calls], [LUNA])
            pending = self.events("start")[-1]["reserve_nusd"]
            with self.ledger.open("ab") as file:
                file.write(b'{"event":"response",')
            self.assertEqual(self.run_cli(items, server.port)[0], 0)
            self.assertEqual([request["model"] for request in server.calls], [LUNA, SOL])
            self.assertEqual(self.events("complete")[0]["unresolved_reservations_usd"], usd(pending))
            self.assertEqual(server.errors, [])
        self.evidence("interrupted-same-cap-resume")

    def test_key_required_and_transport_exception_text_discarded(self):
        secret = io.StringIO(TEST_BEARER + "\n")
        with patch.dict(os.environ, {"OPENAI_API_KEY": TEST_BEARER}):
            self.assertEqual(self.run_cli(fixture_items(1), 1, cap="NaN", stdin=secret)[0], 2)
            self.assertEqual(self.run_cli(fixture_items(1), 1, stdin=io.StringIO(""))[0], 2)
            self.assertEqual(self.run_cli(fixture_items(1), 1, stdin=secret, key_flag=False)[0], 2)
        self.assertEqual(secret.tell(), 0)
        self.assertFalse(self.ledger.exists())
        with patch.object(generate.urllib.request.OpenerDirector, "open",
                          side_effect=OSError("injected transport failure " + TEST_BEARER)):
            self.assertEqual(self.run_cli(fixture_items(1), 1)[0], 4)
        self.assert_secret_absent()

    def test_refusal_incomplete_reply_and_foreign_ids_rejected(self):
        request = {"model": LUNA}
        good = {"id": "a", "decision": "read", "ipa": "bˈɔɪsi", "context_dependent": False}
        base = reply(request, [good])
        self.assertEqual(generate.output_items(base, ["a"], None), [good])
        self.assertEqual(generate.output_items(dict(base, status="incomplete"), ["a"], None), [])
        self.assertEqual(generate.output_items(reply(request, [good, good]), ["a"], None), [])
        self.assertEqual(generate.output_items(reply(request, [good, dict(good, id="b")]), ["a"], None), [])
        base["output"][-1]["content"] = [{"type": "refusal", "refusal": "test"}]
        self.assertEqual(generate.output_items(base, ["a"], None), [])

    def test_budget_stops_after_provider_reports_unpriced_model(self):
        with Loopback(lambda request, _: (
                200, dict(reply(request), model="unpriced-provider-model"))) as server:
            self.assertEqual(self.run_cli(fixture_items(1), server.port)[0], 4)
            self.assertEqual(self.run_cli(fixture_items(1), server.port)[0], 4)
            self.assertEqual(len(server.calls), 1)
            self.assertEqual(server.errors, [])
        self.assertTrue(self.events("response")[0]["accounting_stop"])

    def test_map_confirmation_and_protected_word_scope(self):
        word = fixture_items(1)[0]
        word["key"] = "boise"
        word["coverage"].append([47947, "road"])
        whole = dict(word, id="whole", key="boise-road", unit="phrase",
                     map_ipa=word["baseline"], map_coverage=[[47946, "road"]])
        model_read = {"id": word["id"], "decision": "read", "ipa": "bˈɔɪsi", "context_dependent": False}
        confirmed = dict(whole, id="confirmation", key="another name", map_ipa="bˈɔɪsi")
        with Ledger(self.ledger, {"test": True}, 10**9) as ledger:
            for stage, model in (("cal/luna", LUNA), ("cal/sol", SOL)):
                attempt = ledger.reserve(stage, stage, [word["id"]], b"test", 128)
                ledger.settle(attempt, 200, {"model": model, "usage": USAGE}, [model_read])
            output = list(decisions(ledger, [word, whole, confirmed]))
        self.assertEqual(output[0]["coverage"], [[47947, "road"]])
        self.assertEqual(output[1]["status"], "protected")
        self.assertEqual((output[2]["status"], output[2]["source"]), ("candidate", "osm"))

    def test_stratification_and_split_do_not_depend_on_order(self):
        items = fixture_items(400)
        for row in sorted(items, key=lambda item: stable_order(item["id"]))[:25]:
            row.update(unit="phrase", locality=True)
        left = calibration_sample(items)
        self.assertEqual(left, calibration_sample(list(reversed(items))))
        self.assertEqual(len(left), 250)
        self.assertEqual(sum(row.get("locality", False) for row in left), 16)


if __name__ == "__main__":
    unittest.main()
