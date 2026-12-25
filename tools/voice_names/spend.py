"""Durable request reservations and Responses API accounting."""

import hashlib
import json
import math
import os
import re
import threading
from collections import Counter
from datetime import datetime
from decimal import Decimal
from fractions import Fraction
from pathlib import Path
from zoneinfo import ZoneInfo

LUNA = "gpt-6-luna"
SOL = "gpt-6.2-sol"
HAIKU = "claude-haiku-5-5"
GEMINI = "gemini-3.1-flash-lite"

# Nanodollars per token: uncached input, cached input, output.
RATES = {LUNA: (100, 10, 500), SOL: (2000, 100, 10000)}
NANODOLLARS = 1_000_000_000
PICODOLLARS_PER_NANODOLLAR = 1000
# The JSON bytes bound byte-level tokens in caller-supplied content, including the
# schema. Also allow for server-side message framing and structured-output setup.
FRAMING_TOKENS = 4096
BOISE = ZoneInfo("America/Boise")
BATCH_MODELS = {"luna": LUNA, "sol": SOL, "judge": SOL, "tie-breaker": HAIKU}
STAGE_ALLOWANCES = {"blind": 71, "judge": 42, "tie-breaker": 4.5, "gemini": 4.0}
STAGE_CAP_NUSD = {stage: int(cap * NANODOLLARS) for stage, cap in STAGE_ALLOWANCES.items()}
OVERALL_USD = 110
HELD_USD = 3
# Budgets a live ledger recorded before the current one. A ledger on one of these
# may move to the current budget with a recorded source update.
PRIOR_BUDGETS = (
    {"allowances_usd": {"blind": 71, "judge": 36, "tie-breaker": 3.5}, "anthropic_cap_usd": 3.5,
     "held_reserve_usd": 3, "overall_cap_usd": 110},
    {"allowances_usd": {"blind": 71, "judge": 42, "tie-breaker": 3.5}, "anthropic_cap_usd": 3.5,
     "held_reserve_usd": 3, "overall_cap_usd": 110},
    {"allowances_usd": {"blind": 71, "judge": 42, "tie-breaker": 4.5}, "anthropic_cap_usd": 4.5,
     "held_reserve_usd": 3, "overall_cap_usd": 110},
)
MAX_IN_FLIGHT = 10
ANTHROPIC_USD = STAGE_ALLOWANCES["tie-breaker"]
GEMINI_USD = STAGE_ALLOWANCES["gemini"]
GEMINI_REVIEW_LIMIT = 200
# Tie-break provider by stage suffix. Gemini is not an OpenAI-style Batch stage.
TIEBREAK_PROVIDERS = {"tie-breaker": "anthropic", "gemini": "google"}
REQUEST_ATTEMPTS = 2
HAIKU_REVIEW_LIMIT = 200
HAIKU_REVIEW_STOP = 5
DAY_START_MINUTE = 0
COLLECTION_END_MINUTE = 24 * 60


class Stop(Exception):
    """A stop whose message can be shown to the run operator."""

    def __init__(self, reason, code=4):
        super().__init__(reason)
        self.code = code


class ReservationStop(Stop):
    def __init__(self, event):
        super().__init__("Cap stop before dispatch (" + ", ".join(event["limits"]) + ").", 3)
        self.event = event


def usd(nanodollars):
    return format(Decimal(nanodollars) / NANODOLLARS, ".9f")


def encode(value):
    return json.dumps(value, ensure_ascii=True, sort_keys=True, separators=(",", ":"))


def closeout_started(local):
    # Dispatch runs around the clock, so closeout only happens when an operator asks for it.
    return False


def check_window(ledger, operation, now=None):
    local = datetime.now(BOISE) if now is None else now.astimezone(BOISE)
    minute = local.hour * 60 + local.minute
    begin, end = {
        "submit": (DAY_START_MINUTE, COLLECTION_END_MINUTE),
        "collect": (DAY_START_MINUTE, COLLECTION_END_MINUTE),
        "closeout": (DAY_START_MINUTE, COLLECTION_END_MINUTE),
    }[operation]
    if not begin <= minute < end:
        ledger.append({
            "event": "window_refusal", "operation": operation, "at": local.isoformat(),
            "timezone": BOISE.key,
        })
        raise Stop(f"Mountain Time window closed for {operation}. Resume during the daytime.")


def tokens(value):
    if type(value) is not int or value < 0:
        raise ValueError("invalid usage tokens")
    return value


def resolved_model(model):
    if not isinstance(model, str):
        raise ValueError("missing response model")
    return re.sub(r"-\d{4}-\d{2}-\d{2}$", "", model)


def priced_usage(reply):
    """Return actual usage, including reasoning already included in output."""
    if reply.get("service_tier") not in (None, "default"):
        raise ValueError("unpriced service tier")
    model = reply.get("model")
    rate_model = resolved_model(model)
    if rate_model not in RATES:
        raise ValueError("unpriced response model")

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


class BatchPricing:
    """Published first-party text rates, embedded in the immutable run contract."""

    @classmethod
    def load(cls):
        return cls(json.loads(Path(__file__).with_name("batch-pricing.json").read_bytes()))

    def __init__(self, record):
        self.record = record
        if (record["currency"], record["unit"]) != ("USD", "million_tokens"):
            raise ValueError("unexpected pricing units")
        if record["rate_order"] != [
            "input", "cached_input", "output", "cache_write_short_ttl", "cache_write_long_ttl",
        ]:
            raise ValueError("unexpected pricing columns")
        self.rates = {}
        self.gemini_record = json.loads(Path(__file__).with_name("gemini-pricing.json").read_bytes())
        for provider, models in (
            ("openai", (LUNA, SOL)),
            ("anthropic", (HAIKU,)),
            ("google", (GEMINI,)),
        ):
            source = (self.gemini_record if provider == "google" else record)[provider]
            if source["tier"] != ("standard" if provider == "google" else "batch") or not source["url"] or not source["date_read"]:
                raise ValueError("missing official pricing provenance")
            for model in models:
                for context in ("short", "long"):
                    rates = tuple(Fraction(price) * 1000 for price in source["models"][model][context])
                    if len(rates) != 5 or any(rate <= 0 or (
                        rate * PICODOLLARS_PER_NANODOLLAR
                    ).denominator != 1 for rate in rates):
                        raise ValueError("invalid token pricing")
                    self.rates[provider, model, context] = rates

    def rate(self, provider, model, input_tokens=0):
        if provider == "google":
            return self.rates[provider, model, "short"]
        bound = self.record[provider]["short_context_max_input"]
        return self.rates[provider, model, "short" if input_tokens <= bound else "long"]

    def usage(self, request, reply):
        model = reply.get("model")
        provider = request["provider"]
        if resolved_model(model) != request["model"]:
            raise ValueError("response model differs from the reservation")
        usage = reply["usage"]
        output = tokens(usage["output_tokens"])
        reasoning = 0
        if provider == "openai":
            if reply.get("service_tier") not in (None, "default", "batch"):
                raise ValueError("unpriced service tier")
            input_total = tokens(usage["input_tokens"])
            details = usage.get("input_tokens_details") or {}
            cached = tokens(details.get("cached_tokens", 0))
            writes = details.get("cache_write_tokens_details") or {}
            short = tokens(writes.get("ttl_30m_tokens", 0))
            long = tokens(writes.get("ttl_12h_tokens", 0))
            reasoning = tokens((usage.get("output_tokens_details") or {}).get("reasoning_tokens", 0))
            if (tokens(details.get("cache_write_tokens", short + long)) != short + long
                    or tokens(usage.get("total_tokens", input_total + output)) != input_total + output
                    or reasoning > output):
                raise ValueError("inconsistent usage details")
        elif provider == "google":
            # The Gemini client normalises usageMetadata: output_tokens is candidates plus thoughts.
            input_total = tokens(usage["input_tokens"])
            cached = tokens(usage.get("cached_tokens", 0))
            short = long = 0
            reasoning = tokens(usage.get("thinking_tokens", 0))
            if cached > input_total or reasoning > output:
                raise ValueError("inconsistent Gemini usage")
        else:
            if (usage.get("service_tier") not in (None, "standard", "batch")
                    or usage.get("inference_geo") not in (None, "global")
                    or usage.get("speed") not in (None, "standard")
                    or any((usage.get("server_tool_use") or {}).values())):
                raise ValueError("unpriced Anthropic usage")
            cached = tokens(usage.get("cache_read_input_tokens") or 0)
            writes = usage.get("cache_creation") or {}
            short = tokens(writes.get("ephemeral_5m_input_tokens", 0))
            long = tokens(writes.get("ephemeral_1h_input_tokens", 0))
            if tokens(usage.get("cache_creation_input_tokens") or 0) != short + long:
                raise ValueError("inconsistent Anthropic cache writes")
            input_total = tokens(usage["input_tokens"]) + cached + short + long
            reasoning = tokens((usage.get("output_tokens_details") or {}).get("thinking_tokens", 0))
            if reasoning > output:
                raise ValueError("inconsistent Anthropic thinking usage")
        ordinary = input_total - cached - short - long
        if ordinary < 0:
            raise ValueError("inconsistent input usage")
        rates = self.rate(provider, request["model"], input_total)
        charge = sum(count * rate for count, rate in zip((ordinary, cached, output, short, long), rates))
        return {
            "model": model, "input_tokens": input_total, "cached_input_tokens": cached,
            "output_tokens": output, "reasoning_tokens": reasoning,
            "cache_write_short_tokens": short, "cache_write_long_tokens": long,
            "cost_nusd": math.ceil(charge),
            "cost_pusd": int(charge * PICODOLLARS_PER_NANODOLLAR),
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
        # Closeout review state: notes keep only the last event of a kind, so track ids separately.
        self.closeout_overdue = set()
        self.closeout_reviewed = set()
        self.submitted_batch_ids = set()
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
            if not self.matches_run_contract(head):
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

    def matches_run_contract(self, head):
        previous = head["contract"]
        return previous.keys() == self.contract.keys() and all(
            previous[key] == value for key, value in self.contract.items() if key != "source_sha256"
        )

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
            if kind == "batch_closeout_overdue":
                self.closeout_overdue.add(event["batch_id"])
                self.submitted_batch_ids.add(event["batch_id"])
            elif kind == "batch_closeout_overdue_reviewed":
                self.closeout_reviewed.add(event["batch_id"])

    def closeout_blocked(self):
        """True while an overdue closeout note has no reviewed event (in either order)."""
        return bool(self.closeout_overdue - self.closeout_reviewed)

    def review_closeout_overdue(self, batch_ids, at):
        """Append one reviewed event per id; refuse every id unless all were submitted in this ledger."""
        unknown = [value for value in batch_ids if value not in self.submitted_batch_ids]
        if unknown:
            raise Stop(f"Batch ID {unknown[0]} was never submitted in this ledger.", 2)
        for value in dict.fromkeys(batch_ids):
            self.append({"event": "batch_closeout_overdue_reviewed", "batch_id": value, "at": at})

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


class BatchLedger(Ledger):
    """One cumulative budget for all unsettled provider jobs on the slate."""

    def __init__(self, path, contract, pricing, *, budget_predecessor=None,
                 resume_sources=(), max_in_flight=MAX_IN_FLIGHT):
        if not 1 <= max_in_flight <= MAX_IN_FLIGHT:
            raise Stop(f"Batch concurrency must be 1..{MAX_IN_FLIGHT}.", 2)
        self.budget = {
            "allowances_usd": STAGE_ALLOWANCES,
            "anthropic_cap_usd": ANTHROPIC_USD,
            "held_reserve_usd": HELD_USD,
            "overall_cap_usd": OVERALL_USD,
        }
        super().__init__(path, contract | {"pricing": pricing.record} | self.budget, OVERALL_USD * NANODOLLARS,
                         resume_sources=resume_sources)
        self.previous_budget_contract = None
        if budget_predecessor is not None:
            self.previous_budget_contract = self.contract | {
                "source_sha256": budget_predecessor,
                "allowances_usd": {"blind": 59, "judge": 33, "tie-breaker": 3.5},
                "anthropic_cap_usd": 3.5,
                "held_reserve_usd": 6,
                "overall_cap_usd": 100,
            }
        self.pricing = pricing
        self.dispatch_cap = (OVERALL_USD - HELD_USD) * NANODOLLARS
        self.stage_spend = dict.fromkeys(STAGE_ALLOWANCES, 0)
        self.provider_spend = dict.fromkeys(("openai", "anthropic", "google"), 0)
        self.pending_batches = {}
        self.max_in_flight = max_in_flight
        self.collected_batches = 0
        self.actual_pusd = 0
        self.cap_stop = None

    def matches_run_contract(self, head):
        if head["contract"] == self.previous_budget_contract:
            return head.get("cap_nusd") == 100 * NANODOLLARS
        return super().matches_run_contract(head) or self.on_prior_budget(head["contract"])

    def on_prior_budget(self, contract):
        """True when the contract is this one except for source hashes and a recorded prior budget."""
        for budget in PRIOR_BUDGETS:
            # Only a move up from the recorded prior budget is accepted, never a cut.
            if (any(self.budget["allowances_usd"][stage] < cap for stage, cap in budget["allowances_usd"].items())
                    or self.budget["overall_cap_usd"] < budget["overall_cap_usd"]):
                continue
            expected = self.contract | budget
            if contract.keys() == expected.keys() and all(
                contract[key] == value for key, value in expected.items() if key != "source_sha256"
            ):
                return True
        return False

    def compatible_source_update(self):
        previous = self.active_contract.get("source_sha256")
        if (previous in self.resume_sources and not self.halted
                and self.on_prior_budget(self.active_contract)):
            return {"event": "source_update", "previous_source_sha256": previous,
                    "source_sha256": self.contract["source_sha256"], "budget": self.budget}
        if previous in self.resume_sources and self.matches_run_contract({"contract": self.active_contract}):
            return {"event": "source_update", "previous_source_sha256": previous,
                    "source_sha256": self.contract["source_sha256"]}
        if (self.active_contract != self.previous_budget_contract or self.halted
                or self.pending_batches or "batch_calibration" not in self.notes):
            raise Stop("ledger does not match this feed or request contract")
        return {
            "event": "source_update", "previous_source_sha256": self.active_contract["source_sha256"],
            "source_sha256": self.contract["source_sha256"], "budget": self.budget,
        }

    def apply(self, event):
        kind = event["event"]
        if kind == "source_update":
            sources = (*self.resume_sources, self.contract["source_sha256"])
            previous = self.active_contract.get("source_sha256")
            updated = event["source_sha256"]
            if "budget" in event:
                if ((self.active_contract != self.previous_budget_contract
                     and not self.on_prior_budget(self.active_contract))
                        or event["budget"] not in (self.budget, *PRIOR_BUDGETS)
                        or updated not in sources):
                    raise Stop("ledger budget update does not match the approved cap change")
            elif (previous not in self.resume_sources
                  or not self.matches_run_contract({"contract": self.active_contract})
                  or updated not in sources[sources.index(previous) + 1:]):
                raise Stop("ledger source update does not match the approved predecessor")
            super().apply(event)
            self.active_contract |= event.get("budget", {})
            # Reforecast restored IDs after upgrading the attempt rules.
            if updated == sources[-1]:
                self.notes.pop("projection", None)
            return
        if kind in ("projection_stop", "reservation_stop"):
            self.cap_stop = event
        elif kind == "cap_stop_progress":
            if self.cap_stop is None or self.cap_stop["stop_id"] != event["stop_id"]:
                raise Stop("The settlement progress does not match the active cap stop.")
            self.cap_stop = self.cap_stop | {key: value for key, value in event.items() if key != "event"}
        elif kind == "cap_resume":
            if self.cap_stop is None or self.cap_stop["stop_id"] != event["stop_id"]:
                raise Stop("The resume record does not match the active cap stop.")
            self.cap_stop = None
        if kind == "batch_start":
            if event["key"] in self.pending_batches or len(self.pending_batches) >= MAX_IN_FLIGHT:
                raise Stop("ledger contains a duplicate Batch job or exceeds the concurrency ceiling")
            running = self.in_flight_ids(event["stage"])
            if any(running.intersection(request["ids"]) for request in event["requests"]):
                raise Stop("ledger contains overlapping Batch requests for the same stage and ID")
            self.pending_batches[event["key"]] = dict(event)
            for request in event["requests"]:
                self.apply(request)
            return
        if kind == "batch_submitted":
            self.submitted_batch_ids.add(event["batch_id"])
        if kind in ("batch_upload", "batch_create_intent", "batch_create_deferred",
                    "batch_submitted", "batch_terminal"):
            batch =self.pending_batches.get(event["key"])
            if batch is None:
                raise Stop("ledger Batch checkpoint does not match the active job")
            if kind == "batch_terminal":
                if {r["attempt"] for r in event["responses"]} != {r["attempt"] for r in batch["requests"]}:
                    raise Stop("terminal receipts do not match the reserved Batch job")
                for response in event["responses"]:
                    self.apply(response)
                del self.pending_batches[event["key"]]
                self.collected_batches += event.get("batch") is not None
                if "haiku_review" in event:
                    self.notes["haiku_review"] = event["haiku_review"]
            elif kind == "batch_create_deferred":
                del batch["batch_create_intent"]
            else:
                batch[kind] = event
            return
        if kind == "start":
            if event["attempt"] in self.attempts:
                raise Stop("ledger contains a duplicate reservation")
            request = event
            delta = request["reserve_nusd"]
        elif kind == "response":
            request = self.attempts[event["attempt"]]
            delta = event["charged_nusd"] - request["reserve_nusd"]
        else:
            super().apply(event)
            return
        super().apply(event)
        if kind == "response" and event["usage"] is not None:
            self.actual_pusd += event["usage"]["cost_pusd"]
        self.stage_spend[request["allowance"]] = self.stage_spend.get(request["allowance"], 0) + delta
        self.provider_spend[request["provider"]] += delta

    @property
    def pending_batch(self):
        """Convenience for callers that explicitly operate on a single job."""
        if len(self.pending_batches) > 1:
            raise Stop("select a Batch job by key when several are pending")
        return next(iter(self.pending_batches.values()), None)

    def in_flight_ids(self, stage):
        return {item_id for batch in self.pending_batches.values() if batch["stage"] == stage
                for request in batch["requests"] for item_id in request["ids"]}

    def in_flight_reserves(self):
        reserved = Counter()
        for batch in self.pending_batches.values():
            for request in batch["requests"]:
                reserved[request["allowance"]] += request["reserve_nusd"]
        return reserved

    def stage_progress(self, stage, *, forecast=False):
        accepted = {}
        attempted = Counter()
        blocked = set()
        pending = {request["attempt"] for batch in self.pending_batches.values()
                   for request in batch["requests"]} if forecast else ()
        for request in self.attempts.values():
            if request["stage"] != stage or request["attempt"] in pending:
                continue
            receipt = request.get("response")
            if (receipt and receipt.get("disposition") == "not_executed"
                    and receipt["charged_nusd"] == 0 and not receipt["accounting_stop"]):
                continue
            if not receipt or receipt.get("disposition") != "cancelled_unfinished":
                attempted.update(request["ids"])
            if (not receipt or receipt.get("disposition") in ("unreconciled", "held_unbilled")
                    or receipt["accounting_stop"]):
                blocked.update(request["ids"])
            else:
                accepted.update((row["id"], row) for row in receipt["results"])
        blocked.update(item_id for item_id, count in attempted.items() if count >= REQUEST_ATTEMPTS)
        return accepted, blocked

    def reservation(self, stage, provider, spec, attempt):
        suffix = stage.rsplit("/", 1)[-1]
        model = GEMINI if suffix == "gemini" else BATCH_MODELS[suffix]
        if provider != TIEBREAK_PROVIDERS.get(suffix, "openai") or spec["body"].get("model", model) != model:
            raise Stop("provider or model does not match the budgeted stage")
        allowance = "blind" if suffix in ("luna", "sol") else suffix
        body = spec["body"]
        allowed_tiers = (None, "standard_only") if provider == "anthropic" else (None, "default")
        if body.get("tools") or body.get("service_tier") not in allowed_tiers:
            raise Stop("tools or service tier are outside the recorded text pricing")
        if provider == "anthropic" and (
            body.get("inference_geo") not in (None, "global") or body.get("speed") not in (None, "standard")
        ):
            raise Stop("Haiku requires the recorded global pricing")
        output_limit = tokens(body["generationConfig"]["maxOutputTokens"] if provider == "google"
                              else body["max_tokens" if provider == "anthropic" else "max_output_tokens"])
        input_limit = len(encode(body).encode()) + FRAMING_TOKENS
        if provider == "anthropic" and input_limit >= self.pricing.record[provider]["short_context_max_input"]:
            raise Stop(f"Haiku request for {spec['ids'][0]} exceeds the short-context input bound.")
        input_rate, cache_rate, output_rate, write_short, write_long = self.pricing.rate(
            provider, model, input_limit,
        )
        reserve = input_limit * max(input_rate, cache_rate, write_short, write_long)
        reserve += output_limit * output_rate
        event = {
            "event": "start", "attempt": attempt, "job": spec["custom_id"], "stage": stage,
            "allowance": allowance, "provider": provider, "model": model,
            "ids": spec["ids"], "reserve_nusd": math.ceil(reserve),
            "input_limit": input_limit, "output_limit": output_limit,
        }
        if "choices" in spec:
            event["choices"] = spec["choices"]
        if "tiebreak" in spec:
            event["tiebreak"] = spec["tiebreak"]
        return event

    def enforce_budget(self, requests):
        if self.halted:
            raise Stop("ledger halted because previous response accounting failed")
        self.require_dispatch()
        if self.closeout_blocked():
            raise Stop("A prior Batch job missed its closeout cutoff. Review the ledger before dispatch.")
        total = sum(request["reserve_nusd"] for request in requests)
        exceeded = []
        if self.spent + total > self.cap:
            exceeded.append("overall")
        if self.spent + total > self.dispatch_cap:
            exceeded.append("held_reserve")
        for stage, cap in STAGE_CAP_NUSD.items():
            added = sum(request["reserve_nusd"] for request in requests if request["allowance"] == stage)
            if self.stage_spend.get(stage, 0) + added > cap:
                exceeded.append(stage)
        for provider, stage in (("anthropic", "tie-breaker"), ("google", "gemini")):
            added = sum(request["reserve_nusd"] for request in requests if request["provider"] == provider)
            if self.provider_spend[provider] + added > STAGE_CAP_NUSD[stage]:
                exceeded.append(provider)
        if exceeded:
            event = {
                "event": "stop", "reason": "request_cap", "limits": exceeded,
                "stage": requests[0]["stage"], "ids": [item for request in requests for item in request["ids"]],
                "spent_nusd": self.spent, "next_reserve_nusd": total, "cap_nusd": self.cap,
                "dispatch_cap_nusd": self.dispatch_cap, "stage_spent_nusd": self.stage_spend,
                "provider_spent_nusd": self.provider_spend,
            }
            self.append(event)
            raise ReservationStop(event)

    def record_cap_stop(self, event):
        binding = [self.contract, self.notes.get("cap_resume"), event]
        event = event | {"stop_id": hashlib.sha256(encode(binding).encode()).hexdigest()}
        self.append(event)
        self.require_dispatch()

    def require_dispatch(self):
        if self.cap_stop is not None:
            stop_id = self.cap_stop["stop_id"]
            raise Stop(f"Cap stop {stop_id} is recorded. Review pending work before resuming.", 3)

    def resume_cap_stop(self, stop_id):
        if self.cap_stop is None or stop_id != self.cap_stop["stop_id"]:
            raise Stop("The resume ID does not match the active cap stop.", 3)
        resume = {"event": "cap_resume", "stop_id": stop_id,
                  "kind": self.cap_stop["event"], "collected_batches": self.collected_batches}
        if self.cap_stop["dispatch_cap_nusd"] != self.dispatch_cap:
            resume["reforecast"] = True
        self.append(resume)

    def resuming_reservation(self):
        resume = self.notes.get("cap_resume", {})
        return resume.get("kind") == "reservation_stop" and resume["collected_batches"] == self.collected_batches

    def fitting_haiku_prefix(self, stage, specs):
        limit = STAGE_CAP_NUSD["tie-breaker"]
        left = min(self.cap - self.spent, self.dispatch_cap - self.spent,
                   limit - self.stage_spend["tie-breaker"], limit - self.provider_spend["anthropic"])
        for end, spec in enumerate(specs):
            left -= self.reservation(stage, "anthropic", spec, 0)["reserve_nusd"]
            if left < 0:
                # The normal reservation path records the stop if even one request cannot fit.
                return specs[:max(1, end)]
        return specs

    def haiku_review_approved(self):
        review = self.notes.get("haiku_review")
        approval = self.notes.get("haiku_review_approved")
        return bool(review and approval and all(approval[key] == review[key] for key in ("batch_id", "sha256")))

    def haiku_pilot(self):
        review = self.notes.get("haiku_review")
        return not (review and review["has_results"] and self.haiku_review_approved())

    def gemini_review_approved(self):
        review = self.notes.get("gemini_review")
        approval = self.notes.get("gemini_review_approved")
        return bool(review and approval and all(approval[key] == review[key] for key in ("batch_id", "sha256")))

    def gemini_pilot(self):
        """True until a review sheet with results has been approved."""
        review = self.notes.get("gemini_review")
        return not (review and review["has_results"] and self.gemini_review_approved())

    def abandon_rejected_batch(self, key, at):
        """Record an operator-reviewed abandonment of one Batch whose create the provider rejected.

        Only a job that has a create intent and no batch_submitted may be abandoned. Nothing was created
        at the provider, so every request is returned unbilled and its items can be worked again.
        """
        batch = self.pending_batches.get(key)
        if batch is None:
            raise Stop(f"Batch job {key} is not pending in this ledger.", 2)
        if "batch_submitted" in batch or "batch_create_intent" not in batch:
            raise Stop("Only a created-intent job with no submission can be abandoned.", 2)
        self.append({"event": "batch_abandoned_rejected", "key": key, "at": at, "provider": batch["provider"]})
        self.append({
            "event": "batch_terminal", "key": key, "batch": None, "files": {},
            "responses": [self.receipt(request, None, None, [], "cancelled_unfinished")
                          for request in batch["requests"]],
            "cancelled_unfinished_ids": [item_id for request in batch["requests"] for item_id in request["ids"]],
        })

    def reserve_batch(self, key, stage, specs, file_sha256, *, provider="openai", save_input=None):
        with self.lock:
            if len(self.pending_batches) >= self.max_in_flight:
                raise Stop("collect a Batch job before reserving another")
            pilot = provider == "anthropic" and self.haiku_pilot()
            if provider == "anthropic":
                if "haiku_review" in self.notes and not self.haiku_review_approved():
                    raise Stop("Haiku review approval is required before another batch.", HAIKU_REVIEW_STOP)
                if pilot and sum(len(spec["ids"]) for spec in specs) > HAIKU_REVIEW_LIMIT:
                    raise Stop("The Haiku review batch may cover at most 200 IDs.")
                if pilot and any(batch["provider"] == "anthropic" for batch in self.pending_batches.values()):
                    raise Stop("Collect the in-flight Haiku review batch before opening another.", HAIKU_REVIEW_STOP)
            accepted, blocked = self.stage_progress(stage)
            ids = [item_id for spec in specs for item_id in spec["ids"]]
            if len(set(ids)) != len(ids) or any(item_id in accepted or item_id in blocked for item_id in ids):
                raise Stop("Batch reservation repeats an accepted, held or in-flight ID")
            requests = [
                self.reservation(stage, provider, spec, number)
                for number, spec in enumerate(specs, len(self.attempts) + 1)
            ]
            self.enforce_budget(requests)
            if save_input is not None:
                save_input()
            self.append({
                "event": "batch_start", "key": key, "stage": stage,
                "file_sha256": file_sha256, "requests": requests, "provider": provider, "pilot": pilot,
            })
            return self.pending_batches[key]

    def abandon_unsubmitted(self, batch):
        if "batch_create_intent" in batch or "batch_submitted" in batch:
            raise Stop("a submitted Batch job requires provider settlement")
        self.append({
            "event": "batch_terminal", "key": batch["key"], "batch": None, "files": {},
            "responses": [self.receipt(request, None, None, [], "cancelled_unfinished")
                          for request in batch["requests"]],
            "cancelled_unfinished_ids": [item_id for request in batch["requests"] for item_id in request["ids"]],
        })

    def reserve_tiebreak(self, stage, spec, provider="anthropic"):
        with self.lock:
            request = self.reservation(stage, provider, spec, len(self.attempts) + 1)
            self.enforce_budget([request])
            self.append(request)
            return self.attempts[request["attempt"]]

    def receipt(self, request, status, raw, results, disposition):
        usage = None
        accounting_stop = False
        if isinstance(raw, dict) and raw.get("usage") is not None:
            try:
                usage = self.pricing.usage(request, raw)
                accounting_stop = (
                    usage["input_tokens"] > request["input_limit"]
                    or usage["output_tokens"] > request["output_limit"]
                    or usage["cost_nusd"] > request["reserve_nusd"]
                )
            except (ValueError, KeyError, TypeError, AttributeError):
                accounting_stop = True
        elif disposition == "priced":
            accounting_stop = True
        charge = request["reserve_nusd"]
        if usage is not None:
            charge = usage["cost_nusd"]
        elif disposition in ("not_executed", "cancelled_unfinished", "held_unbilled"):
            charge = 0
        return {
            "event": "response", "attempt": request["attempt"], "http_status": status,
            "custom_id": request["job"], "disposition": disposition,
            "usage": usage, "charged_nusd": charge, "accounting_stop": accounting_stop,
            "raw": raw, "results": results,
        }

    def settle_tiebreak(self, request, status, raw, results):
        with self.lock:
            if "response" in self.attempts[request["attempt"]]:
                raise Stop("request already has a receipt")
            response = self.receipt(request, status, raw, results, "priced")
            self.append(response)
            if self.halted:
                raise Stop("Haiku receipt could not be reconciled. The ledger is halted.")

    def summary(self):
        return super().summary() | {
            "actual_usd": format(Decimal(self.actual_pusd) / (NANODOLLARS * PICODOLLARS_PER_NANODOLLAR), ".12f"),
            "held_reserve_usd": usd(self.cap - self.dispatch_cap),
            "stages_usd": {stage: usd(amount) for stage, amount in self.stage_spend.items()},
            "providers_usd": {provider: usd(amount) for provider, amount in self.provider_spend.items()},
            "collected_batches": self.collected_batches,
        }
