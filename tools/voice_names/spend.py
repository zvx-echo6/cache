"""Durable request reservations and Responses API accounting."""

import json
import os
import re
import threading
from decimal import Decimal

LUNA = "gpt-6-luna"
SOL = "gpt-6.2-sol"

# Nanodollars per token: uncached input, cached input, output.
RATES = {LUNA: (100, 10, 500), SOL: (2000, 100, 10000)}
NANODOLLARS = 1_000_000_000
# The JSON bytes bound byte-level tokens in caller-supplied content, including the
# schema. Also allow for server-side message framing and structured-output setup.
FRAMING_TOKENS = 4096


class Stop(Exception):
    """A stop whose message can be shown to the run operator."""

    def __init__(self, reason, code=4):
        super().__init__(reason)
        self.code = code


def usd(nanodollars):
    return format(Decimal(nanodollars) / NANODOLLARS, ".9f")


def encode(value):
    return json.dumps(value, ensure_ascii=True, sort_keys=True, separators=(",", ":"))


def priced_usage(reply):
    """Return actual usage, including reasoning already included in output."""
    if reply.get("service_tier") not in (None, "default"):
        raise ValueError("unpriced service tier")
    model = reply.get("model")
    if not isinstance(model, str):
        raise ValueError("missing response model")
    rate_model = re.sub(r"-\d{4}-\d{2}-\d{2}$", "", model)
    if rate_model not in RATES:
        raise ValueError("unpriced response model")

    def tokens(value):
        if type(value) is not int or value < 0:
            raise ValueError("invalid usage tokens")
        return value

    usage = reply["usage"]
    input_tokens = tokens(usage["input_tokens"])
    output_tokens = tokens(usage["output_tokens"])
    cached = tokens((usage.get("input_tokens_details") or {}).get("cached_tokens", 0))
    reasoning = tokens((usage.get("output_tokens_details") or {}).get("reasoning_tokens", 0))
    if cached > input_tokens or reasoning > output_tokens:
        raise ValueError("invalid usage details")
    if "total_tokens" in usage and tokens(usage["total_tokens"]) != input_tokens + output_tokens:
        raise ValueError("inconsistent usage total")
    input_rate, cached_rate, output_rate = RATES[rate_model]
    return {
        "model": model,
        "input_tokens": input_tokens,
        "cached_input_tokens": cached,
        "output_tokens": output_tokens,
        "reasoning_tokens": reasoning,
        "cost_nusd": (input_tokens - cached) * input_rate + cached * cached_rate
        + output_tokens * output_rate,
    }


class Ledger:
    """Append-only JSONL. A reservation survives loss of a reply or a process."""

    def __init__(self, path, contract, cap_nusd, previous_sources=(), resume_sources=()):
        self.path = path
        self.contract = contract
        self.previous_sources = previous_sources
        self.resume_sources = resume_sources
        self.active_contract = contract
        self.cap = cap_nusd
        self.spent = 0
        self.actual = 0
        self.attempts = {}
        self.jobs = {}
        self.notes = {}
        self.halted = False
        self.lock = threading.RLock()

    def __enter__(self):
        # Live jobs run on Sherman. Import the POSIX lock only for live ledgers
        # so ordinary offline replay stays available on other desktops.
        import fcntl

        self.file = self.path.open("a+b")
        try:
            try:
                fcntl.flock(self.file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise Stop("another process holds the run ledger") from None
            # Persist the directory entry too, including when the ledger is new.
            directory = os.open(self.path.parent, os.O_RDONLY)
            try:
                os.fsync(directory)
            finally:
                os.close(directory)
            self.file.seek(0)
            first = self.file.readline()
            if not first.endswith(b"\n"):
                self.file.truncate(0)
                self.append({"event": "run", "contract": self.contract, "cap_nusd": self.cap})
                return self
            head = json.loads(first)
            if head.get("event") != "run" or not isinstance(head.get("contract"), dict):
                raise Stop("ledger does not match this feed or request contract")
            self.active_contract = head["contract"]
            if self.active_contract.keys() != self.contract.keys() or any(
                self.active_contract[key] != value for key, value in self.contract.items()
                if key != "source_sha256"
            ):
                raise Stop("ledger does not match this feed or request contract")
            torn_offset = None
            while line := self.file.readline():
                if not line.endswith(b"\n"):
                    # Dispatch happens after fsync. A torn reservation was never sent.
                    torn_offset = self.file.tell() - len(line)
                    break
                self.apply(json.loads(line))
            source_update = None
            if self.active_contract != self.contract:
                source_update = self.compatible_source_update()
            if torn_offset is not None:
                self.file.truncate(torn_offset)
            if source_update is not None:
                self.append(source_update)
            return self
        except BaseException:
            self.file.close()
            raise

    def __exit__(self, *_):
        self.file.close()

    def compatible_source_update(self):
        previous = self.active_contract.get("source_sha256")
        finished_calibration_only = "complete" not in self.notes and all(
            attempt["stage"].startswith("cal/") and attempt.get("response")
            for attempt in self.attempts.values()
        )
        compatible = previous in self.resume_sources or (
            previous in self.previous_sources and finished_calibration_only
        )
        if not compatible or "calibration" not in self.notes or self.halted or not self.attempts:
            raise Stop("ledger does not match this feed or request contract")
        return {
            "event": "source_update", "previous_source_sha256": previous,
            "source_sha256": self.contract["source_sha256"],
        }

    def append(self, event):
        with self.lock:
            self.file.write(encode(event).encode() + b"\n")
            self.file.flush()
            os.fsync(self.file.fileno())
            self.apply(event)

    def apply(self, event):
        kind = event["event"]
        if kind == "start":
            self.attempts[event["attempt"]] = event
            self.jobs.setdefault(event["job"], []).append(event)
            self.spent += event["reserve_nusd"]
        elif kind == "response":
            request = self.attempts[event["attempt"]]
            if "response" in request:
                raise Stop("ledger contains a duplicate receipt")
            request["response"] = event
            self.spent += event["charged_nusd"] - request["reserve_nusd"]
            if event["usage"] is not None:
                self.actual += event["usage"]["cost_nusd"]
            self.halted |= event["accounting_stop"]
        elif kind == "source_update":
            if self.active_contract.get("source_sha256") != event["previous_source_sha256"]:
                raise Stop("ledger source update has a different predecessor")
            self.active_contract = self.active_contract | {"source_sha256": event["source_sha256"]}
        elif kind not in ("run", "stop"):
            self.notes[kind] = event

    def reserve(self, job, stage, ids, body, output_limit, *, defer_for_settlement=False):
        input_limit = len(body) + FRAMING_TOKENS
        # Reserve at the highest approved standard-tier rates until we know the
        # resolved model, even for an uncached Luna request.
        reserve = (input_limit * max(rate[0] for rate in RATES.values())
                   + output_limit * max(rate[2] for rate in RATES.values()))
        with self.lock:
            if self.halted:
                raise Stop("ledger halted because previous response accounting failed")
            if self.spent + reserve > self.cap:
                if defer_for_settlement:
                    return None
                self.append({
                    "event": "stop", "reason": "request_cap", "stage": stage, "ids": ids,
                    "spent_nusd": self.spent, "cap_nusd": self.cap, "next_reserve_nusd": reserve,
                })
                raise Stop(
                    f"Cap stop before {stage}: ${usd(self.spent)} accounted plus "
                    f"${usd(reserve)} reserved would exceed ${usd(self.cap)}.", 3,
                )
            attempt = len(self.attempts) + 1
            self.append({
                "event": "start", "attempt": attempt, "job": job, "stage": stage, "ids": ids,
                "cap_nusd": self.cap,
                "reserve_nusd": reserve, "input_limit": input_limit, "output_limit": output_limit,
            })
            return self.attempts[attempt]

    def settle(self, request, status, raw, results):
        usage = None
        accounting_stop = False
        if isinstance(raw, dict) and raw.get("usage") is not None:
            try:
                usage = priced_usage(raw)
                accounting_stop = (usage["input_tokens"] > request["input_limit"]
                                   or usage["output_tokens"] > request["output_limit"])
            except (ValueError, KeyError, TypeError, AttributeError):
                accounting_stop = True
        charged = request["reserve_nusd"] if usage is None else usage["cost_nusd"]
        with self.lock:
            if "response" in self.attempts[request["attempt"]]:
                raise Stop("request already has a receipt")
            accounting_stop |= self.spent - request["reserve_nusd"] + charged > self.cap
            response = {
                "event": "response", "attempt": request["attempt"], "http_status": status,
                "usage": usage, "charged_nusd": charged, "accounting_stop": accounting_stop,
                "raw": raw, "results": results,
            }
            self.append(response)
            if accounting_stop:
                raise Stop("response exceeded its token bound or could not be priced; ledger halted")
            return response

    def summary(self):
        with self.lock:
            return {
                "actual_usd": usd(self.actual), "accounted_usd": usd(self.spent),
                "unresolved_reservations_usd": usd(self.spent - self.actual),
                "attempts": len(self.attempts),
            }
