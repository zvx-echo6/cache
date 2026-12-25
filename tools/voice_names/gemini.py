"""Blind pronunciation confirmation through the Gemini generateContent API (synchronous, Standard rates).

API reference used: https://ai.google.dev/api/generate-content (served at
https://aistudio.google.com/api-reference/generate-content, read 2026-12-25).
Every request is reserved in the ledger before it is sent and charged from its usageMetadata.
"""

import csv
import io
import os
import re
import threading
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

import haiku
from batch import BatchHTTPError, BatchTransportError, NoRedirect, digest, store_file, strict_json
from language_context import metadata
from spend import GEMINI, GEMINI_REVIEW_LIMIT, HAIKU_REVIEW_STOP, Stop, encode

ROOT = "https://generativelanguage.googleapis.com/v1beta"
OUTPUT_TOKENS = 256  # includes thinking tokens, which share maxOutputTokens
CONCURRENCY = 4
MAX_REPLY_BYTES = 1_000_000
FAILURE_LIMIT = 3
STAGE_SUFFIX = "gemini"


def key_from_environment(name):
    if not name or not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name):
        raise Stop("Supply the Gemini environment variable name with --gemini-key-env.", 2)
    key = os.getenv(name)
    if not key or not re.fullmatch(r"[A-Za-z0-9._~+/-]{8,512}={0,2}", key):
        raise Stop("The configured Gemini environment variable has no usable credential.", 2)
    return key


class GeminiAPI:
    label = "Gemini generateContent"

    def __init__(self, key, loopback_port=None):
        self.key = key
        self.root = ROOT if loopback_port is None else f"http://127.0.0.1:{loopback_port}/v1beta"
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
        self.timeout = 120

    def generate(self, body):
        data = encode(body).encode()
        request = urllib.request.Request(
            f"{self.root}/models/{GEMINI}:generateContent", data=data,
            headers={"x-goog-api-key": self.key, "Content-Type": "application/json"},
        )
        try:
            with self.opener.open(request, timeout=self.timeout) as response:
                payload = response.read(MAX_REPLY_BYTES + 1)
        except urllib.error.HTTPError as error:
            error.close()
            raise BatchHTTPError(error.code, self.label) from None
        except Exception:
            raise BatchTransportError(f"{self.label} transport failed.") from None
        if len(payload) > MAX_REPLY_BYTES or self.key.encode() in payload:
            raise Stop(f"{self.label} reply exceeded its limit or contained a credential.")
        document = strict_json(payload)
        if not isinstance(document, dict) or self.key in encode(document):
            raise Stop(f"{self.label} returned an invalid or unsafe document.")
        return document


def make_request(work, shuffle=None):
    """Same prompt content, candidate shuffle and choice mapping as Haiku, in generateContent form."""
    body, saved = haiku.make_request(work, shuffle)
    schema = body["output_config"]["format"]["schema"]
    request = {
        "systemInstruction": {"parts": [{"text": body["system"]}]},
        "contents": [{"role": "user", "parts": [{"text": body["messages"][0]["content"]}]}],
        "generationConfig": {
            "maxOutputTokens": OUTPUT_TOKENS, "temperature": 0,
            "responseMimeType": "application/json", "responseJsonSchema": schema,
            "thinkingConfig": {"thinkingLevel": "MINIMAL"},
        },
    }
    return request, saved


def evaluate(request, reply, batch_id):
    """Confirmed only when the choice is the judge's candidate and its IPA matches a blind read."""
    context = request["tiebreak"]
    result = {
        "id": context["id"], "batch_id": batch_id, "custom_id": request["job"],
        "choice": None, "outcome": "invalid_output", "confirmed": False,
    }
    if not isinstance(reply, dict) or reply.get("promptFeedback", {}).get("blockReason"):
        return result
    candidates = reply.get("candidates")
    if not isinstance(candidates, list) or len(candidates) != 1 or not isinstance(candidates[0], dict):
        return result
    candidate = candidates[0]
    if candidate.get("finishReason") != "STOP":
        return result
    parts = (candidate.get("content") or {}).get("parts")
    if (not isinstance(parts, list) or len(parts) != 1 or not isinstance(parts[0], dict)
            or parts[0].get("thought") or not isinstance(parts[0].get("text"), str)):
        return result
    return haiku.decide(context, parts[0]["text"], result)


def usage_record(reply):
    """Normalise usageMetadata for pricing. Thinking tokens bill as output."""
    meta = reply["usageMetadata"]
    prompt = meta["promptTokenCount"]
    output = meta.get("candidatesTokenCount", 0) + meta.get("thoughtsTokenCount", 0)
    return {
        "model": reply["modelVersion"],
        "usage": {
            "input_tokens": prompt, "output_tokens": output,
            "cached_tokens": meta.get("cachedContentTokenCount", 0),
            "thinking_tokens": meta.get("thoughtsTokenCount", 0),
        },
        "reply": reply,
    }


def review_sheet(batch_id, requests, ledger):
    stream = io.StringIO(newline="")
    columns = ("batch_id", "custom_id", "name", "candidates", "judge_pick", "gemini_pick", "gemini_ipa",
               "blind_reads", "region", "language_flags", "language_by_country", "outcome")
    writer = csv.DictWriter(stream, fieldnames=columns, lineterminator="\n")
    writer.writeheader()
    for request in requests:
        context = request["tiebreak"]
        result = next(iter((request.get("response") or {}).get("results", [])), {})
        choice = result.get("choice")
        writer.writerow({
            "batch_id": batch_id, "custom_id": request["job"],
            "name": haiku.sheet_cell(context["name"]), "candidates": encode(context["choice_mapping"]),
            "judge_pick": context["judge_ipa"], "gemini_pick": choice or "",
            "gemini_ipa": context["choice_mapping"].get(choice, {}).get("ipa", ""),
            "blind_reads": encode(context["blind_reads"]), "region": encode(context["region"]),
            "language_flags": encode(context.get("language_flags", [])),
            "language_by_country": encode(context.get("language_by_country", {})),
            "outcome": result.get("outcome", (request.get("response") or {}).get("disposition", "")),
        })
    return stream.getvalue()


def review_gate(ledger, approval_path):
    review = ledger.notes.get("gemini_review")
    if review is None:
        return
    sheet = ledger.path.with_name(f"{ledger.path.name}.{review['batch_id']}.review.csv")
    store_file(sheet, review["sheet"].encode())
    if ledger.gemini_review_approved():
        return
    expected = {field: review[field] for field in ("batch_id", "sha256")}
    try:
        approval = strict_json(approval_path.read_bytes())
    except (OSError, ValueError):
        approval = None
    if not isinstance(approval, dict) or any(approval.get(field) != value for field, value in expected.items()):
        raise Stop(
            f"Gemini review required for {review['batch_id']}. Review {sheet} and record "
            f"{encode(expected)} in {approval_path}.", HAIKU_REVIEW_STOP,
        )
    ledger.append({"event": "gemini_review_approved", **expected})


def gemini_work(ledger, work_by_stage):
    """Route tie-break work: items Haiku already decided (any recorded outcome) are never re-sent."""
    for stage, work in work_by_stage:
        decided, _ = ledger.stage_progress(stage)
        yield stage.rsplit("/", 1)[0] + "/" + STAGE_SUFFIX, [
            row for row in work if row["item"]["id"] not in decided
        ]


class GeminiSession:
    def __init__(self, ledger, api, *, concurrency=CONCURRENCY):
        self.ledger = ledger
        self.api = api
        self.concurrency = concurrency

    def run(self, stage, work, approval_path):
        """Send remaining items. The first review batch (up to 200 requests) ends at the review gate."""
        review_gate(self.ledger, approval_path)
        accepted, blocked = self.ledger.stage_progress(stage)
        done = accepted.keys() | blocked
        pilot = self.ledger.gemini_pilot()
        pending = [row for row in work if row["item"]["id"] not in done]
        if pilot:
            pending = pending[:GEMINI_REVIEW_LIMIT]
        if not pending:
            return 0
        failures = []
        lock = threading.Lock()
        sent = []

        def one(row):
            with lock:
                if len(failures) >= FAILURE_LIMIT:
                    return
            body, context = make_request(row)
            spec = {"body": body, "tiebreak": context, "ids": [context["id"]]}
            spec["custom_id"] = digest(encode([stage, spec["ids"], body, len(self.ledger.attempts)]).encode())
            request = self.ledger.reserve_tiebreak(stage, spec, provider="google")
            try:
                reply = self.api.generate(body)
                raw = usage_record(reply)
                status = 200
                rows = [evaluate(request, reply, "gemini-" + request["job"][:16])]
                self.ledger.settle_tiebreak(request, status, raw, rows)
            except BatchHTTPError as error:
                # An HTTP error status is not billed; the request may be tried once more later.
                self.settle_failure(request, error.status, "held_unbilled")
                with lock:
                    failures.append(error)
            except BatchTransportError as error:
                # Unknown outcome: keep the reserved amount charged until reconciled.
                self.settle_failure(request, None, "unreconciled")
                with lock:
                    failures.append(error)
            except (KeyError, TypeError, ValueError):
                # Unpriceable reply: the receipt halts the ledger.
                self.ledger.settle_tiebreak(request, 200, {"reply": None}, [])
            with lock:
                sent.append(request["attempt"])

        with ThreadPoolExecutor(max_workers=self.concurrency) as pool:
            list(pool.map(one, pending))
        if failures:
            raise Stop(f"Gemini requests failed ({failures[0]}). Failed requests are recorded; resume to retry.")
        if pilot:
            requests = [self.ledger.attempts[number] for number in sorted(sent)]
            batch_id = "gemini-" + digest(encode([r["job"] for r in requests]).encode())[:16]
            sheet = review_sheet(batch_id, requests, self.ledger)
            self.ledger.append({
                "event": "gemini_review", "batch_id": batch_id, "sheet": sheet,
                "sha256": digest(sheet.encode()),
                "has_results": any((r.get("response") or {}).get("results") for r in requests),
            })
        return len(sent)

    def settle_failure(self, request, status, disposition):
        with self.ledger.lock:
            self.ledger.append(self.ledger.receipt(request, status, None, [], disposition))


def corroborations(ledger):
    if not ledger.gemini_review_approved():
        return {}
    confirmed = {}
    for request in ledger.attempts.values():
        context = request.get("tiebreak")
        receipt = request.get("response")
        if not (context and receipt and not receipt["accounting_stop"] and request.get("provider") == "google"):
            continue
        for result in receipt["results"]:
            if not result["confirmed"]:
                continue
            candidate = context["choice_mapping"][result["choice"]]
            record = {
                "id": context["id"], "key": context["key"], "coverage": context["coverage"],
                "source": "tie_breaker", "provider": "google", "model": GEMINI,
                "record_id": result["batch_id"] + ":" + result["custom_id"],
                "batch_id": result["batch_id"], "custom_id": result["custom_id"],
                "choice": result["choice"], "choice_mapping": context["choice_mapping"],
                "judge_choice": context["judge_choice"], "ipa": candidate["ipa"],
            } | metadata(context)
            confirmed[record["id"]] = record
    return confirmed
