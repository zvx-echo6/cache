"""OpenAI Batch transport and durable submit/collect checkpoints."""

import hashlib
import json
import os
import re
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from datetime import datetime, timedelta

from spend import BOISE, COLLECTION_END_MINUTE, Stop, check_window, closeout_started, encode, tokens

RESPONSES_PATH = "/v1/responses"
API_ROOT = "https://api.openai.com/v1"
MAX_DOCUMENT_BYTES = 4 * 1024 * 1024
MAX_FILE_BYTES = 128 * 1024 * 1024
ACTIVE = {"validating", "in_progress", "finalizing", "cancelling"}
TERMINAL = {"completed", "expired", "failed", "cancelled"}
METADATA_KEY = "voice_names_batch"
CLOSEOUT_POLL_SECONDS = 5
BATCH_GROUPING = "admin-region-then-profile-v1"


def admin_region(admin):
    return tuple(admin[:2])


def batch_groups(rows, size):
    """Keep regional groups adjacent and preserve the stage order within equal admin profiles."""
    ordered = sorted(rows, key=lambda row: (admin_region(row["admin"]), tuple(row["admin"])))
    for start in range(0, len(ordered), size):
        yield ordered[start:start + size]


# Cancel an unfinished job an hour before the provider's 24-hour expiry so it ends before the closeout cutoff.
CANCEL_AFTER_MINUTES = 23 * 60


def collection_deadline(local):
    # Sessions run at all hours; bound waits by the provider's 24-hour completion window, not by midnight.
    return local + timedelta(minutes=COLLECTION_END_MINUTE)


def digest(value):
    return hashlib.sha256(value).hexdigest()


def strict_json(value):
    def object_from_pairs(pairs):
        result = dict(pairs)
        if len(result) != len(pairs):
            raise ValueError("duplicate JSON key")
        return result

    def reject_constant(_):
        raise ValueError("invalid JSON constant")

    return json.loads(value, object_pairs_hook=object_from_pairs, parse_constant=reject_constant)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *_):
        return None


def provider_id(value):
    if not isinstance(value, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", value):
        raise Stop("Batch provider returned an invalid resource ID")
    return value


class BatchTransport:
    label = "OpenAI Batch"
    root_url = API_ROOT
    extra_headers = {}

    def __init__(self, key, loopback_port=None):
        self.key = key
        self.root = self.root_url if loopback_port is None else f"http://127.0.0.1:{loopback_port}/v1"
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
        self.timeout = 180

    def request(self, path, body=None, content_type="application/json", *, file=False):
        headers = self.extra_headers | {"Authorization": "Bearer " + self.key}
        if body is not None:
            headers["Content-Type"] = content_type
        request = urllib.request.Request(self.root + path, data=body, headers=headers)
        limit = MAX_FILE_BYTES if file else MAX_DOCUMENT_BYTES
        try:
            with self.opener.open(request, timeout=self.timeout) as response:
                payload = response.read(limit + 1)
        except urllib.error.HTTPError as error:
            error.close()
            raise BatchHTTPError(error.code, self.label) from None
        except Exception:
            raise BatchTransportError(f"{self.label} transport failed.") from None
        if len(payload) > limit or self.key.encode() in payload:
            raise Stop(f"{self.label} reply exceeded its limit or contained a credential.")
        if file:
            # JSON can encode key characters with escapes. Reject such replies
            # before the unmodified provider bytes are written to disk.
            for line in payload.splitlines():
                if line.strip() and self.key in encode(strict_json(line)):
                    raise Stop(f"{self.label} reply contained a credential.")
            return payload
        document = strict_json(payload)
        if not isinstance(document, dict) or self.key in encode(document):
            raise Stop(f"{self.label} returned an invalid or unsafe document.")
        return document


class BatchAPI(BatchTransport):
    def upload(self, data):
        boundary = "voice-names-" + uuid.uuid4().hex
        body = (
            f'--{boundary}\r\nContent-Disposition: form-data; name="purpose"\r\n\r\nbatch\r\n'
            f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="requests.jsonl"\r\n'
            'Content-Type: application/jsonl\r\n\r\n'
        ).encode() + data + f"\r\n--{boundary}--\r\n".encode()
        document = self.request("/files", body, "multipart/form-data; boundary=" + boundary)
        return provider_id(document.get("id"))

    def create(self, input_file, key):
        return self.request("/batches", encode({
            "input_file_id": input_file, "endpoint": RESPONSES_PATH, "completion_window": "24h",
            "metadata": {METADATA_KEY: key},
        }).encode())

    def retrieve(self, batch_id):
        return self.request("/batches/" + provider_id(batch_id))

    def cancel(self, batch_id):
        return self.request("/batches/" + provider_id(batch_id) + "/cancel", b"")

    def list_page(self, after):
        query = {"limit": 100}
        if after is not None:
            query["after"] = provider_id(after)
        return self.request("/batches?" + urllib.parse.urlencode(query))

    def file_content(self, file_id):
        return self.request("/files/" + provider_id(file_id) + "/content", file=True)


class BatchPaused(Exception):
    """The current session has no more authorized Batch work."""


class BatchHTTPError(Stop):
    def __init__(self, status, label="OpenAI Batch"):
        super().__init__(f"{label} endpoint returned HTTP {status}.")
        self.status = status


class BatchTransportError(Stop):
    """The status or outcome may be recoverable through another provider read."""


def retryable_closeout(error, operation):
    if isinstance(error, BatchTransportError):
        return True
    status = error.status
    return status in (408, 429) or status >= 500 or operation == "cancel" and status in (400, 409)


def store_file(path, data):
    """Keep original upload/output bytes and make a complete file crash durable."""
    if path.exists():
        if path.read_bytes() != data:
            raise Stop("saved Batch artifact differs from the current file")
        return
    replace_file(path, data)


def replace_file(path, data):
    temporary = path.with_suffix(path.suffix + ".tmp")
    with temporary.open("wb") as file:
        file.write(data)
        file.flush()
        os.fsync(file.fileno())
    temporary.replace(path)
    fd = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def matches(document, batch):
    return (
        document.get("input_file_id") == batch["batch_upload"]["input_file_id"]
        and (document.get("metadata") or {}).get(METADATA_KEY) == batch["key"]
        and document.get("endpoint") == RESPONSES_PATH
        and document.get("completion_window") == "24h"
    )


class BatchSession:
    active = ACTIVE
    terminal = TERMINAL
    cancelling = "cancelling"

    def __init__(self, ledger, api, build_request, accept, request_count, clock=None, sleep=None):
        self.ledger = ledger
        self.api = api
        self.build_request = build_request
        self.accept = accept
        self.request_count = request_count
        self.clock = clock
        self.sleep = time.sleep if sleep is None else sleep

    def now(self):
        return datetime.now(BOISE) if self.clock is None else self.clock().astimezone(BOISE)

    def window(self, operation):
        current = self.now()
        check_window(self.ledger, operation, current)
        if isinstance(self.api, BatchTransport) and operation != "submit":
            limit = collection_deadline(current)
            self.api.timeout = min(30, (limit - current).total_seconds())
        return current

    def artifact(self, batch_key, kind):
        return self.ledger.path.with_name(f"{self.ledger.path.name}.{batch_key}.{kind}.jsonl")

    def status(self, document):
        return document.get("status")

    def match_document(self, document, batch):
        return matches(document, batch)

    def terminal_time(self, document):
        stamp = document.get(self.status(document) + "_at")
        return None if stamp is None else datetime.fromtimestamp(stamp, BOISE)

    def overdue(self, batch):
        submitted = batch.get("batch_create_intent", {}).get("at")
        # Overdue means time to cancel (submit + 23 h). The missed-closeout cutoff stays at submit + 24 h.
        return bool(submitted and self.now()
                    >= datetime.fromisoformat(submitted).astimezone(BOISE) + timedelta(minutes=CANCEL_AFTER_MINUTES))

    def recover(self, batch):
        # The create endpoint does not document an idempotency guarantee.
        # A lost reply permits lookup, never a second create for this intent.
        cursor = None
        seen = set()
        found = []
        while True:
            self.window("collect")
            page = self.api.list_page(cursor)
            records, more = page.get("data"), page.get("has_more")
            if not isinstance(records, list) or type(more) is not bool:
                raise Stop("invalid OpenAI Batch listing")
            found.extend(row for row in records if matches(row, batch))
            if not more:
                break
            cursor = provider_id(page.get("last_id"))
            if cursor in seen:
                raise Stop("OpenAI Batch listing repeated a cursor")
            seen.add(cursor)
        if len(found) != 1:
            raise Stop("OpenAI Batch create outcome is unresolved. Keep the reservation and reconcile the job.")
        return self.record_submission(batch, found[0])

    def record_submission(self, batch, document):
        if not self.match_document(document, batch):
            raise Stop("Batch submission does not match the saved request and run")
        batch_id = provider_id(document.get("id"))
        self.ledger.append({"event": "batch_submitted", "key": batch["key"], "batch_id": batch_id})
        return batch_id

    def verify_batch(self, batch, batch_id, document):
        if document.get("id") != batch_id or not self.match_document(document, batch):
            raise Stop("Batch status does not match the saved job")
        if self.status(document) not in self.active | self.terminal:
            raise Stop("Batch provider returned an unknown status")
        return document

    def prepare_submission(self, batch, data):
        if "batch_upload" not in batch:
            input_file = self.api.upload(data)
            self.ledger.append({"event": "batch_upload", "key": batch["key"], "input_file_id": input_file})

    def create(self, batch, data):
        return self.api.create(batch["batch_upload"]["input_file_id"], batch["key"])

    def submit(self, batch):
        self.window("submit")
        key = batch["key"]
        data = self.artifact(key, "input").read_bytes()
        if digest(data) != batch["file_sha256"]:
            raise Stop("saved Batch input does not match its ledger reservation")
        self.prepare_submission(batch, data)
        at = self.window("submit")
        self.ledger.append({"event": "batch_create_intent", "key": key, "at": at.isoformat()})
        try:
            self.window("submit")
        except Stop:
            self.ledger.append({"event": "batch_create_deferred", "key": key})
            raise
        batch_id = self.record_submission(batch, self.create(batch, data))
        raise BatchPaused(f"Submitted {batch_id} for {batch['stage']}. Collect in a later daytime session.")

    def closeout_request(self, batch, batch_id, operation, request):
        self.window("collect")
        try:
            return request()
        except (BatchHTTPError, BatchTransportError) as error:
            if not retryable_closeout(error, operation):
                raise
            self.ledger.append({
                "event": "batch_closeout_retry", "key": batch["key"], "batch_id": batch_id,
                "operation": operation, "error": str(error), "at": self.now().isoformat(),
            })
            return None

    def drain(self, batch, batch_id, document, *, one_poll=False):
        """Request cancellation, then wait for a terminal status before settlement."""
        cancel_sent = document is not None and self.status(document) == self.cancelling
        while document is None or self.status(document) in self.active:
            if not cancel_sent:
                self.window("collect")
                self.ledger.append({
                    "event": "batch_cancel_requested", "key": batch["key"], "batch_id": batch_id,
                    "at": self.now().isoformat(), "status": document and self.status(document),
                })
                reply = self.closeout_request(batch, batch_id, "cancel", lambda: self.api.cancel(batch_id))
                if reply is not None:
                    document = self.verify_batch(batch, batch_id, reply)
                    cancel_sent = self.status(document) in self.terminal | {self.cancelling}
            if one_poll:
                break
            if document is None or self.status(document) in self.active:
                now = self.now()
                deadline = collection_deadline(now)
                self.sleep(max(0, min(CLOSEOUT_POLL_SECONDS, (deadline - now).total_seconds())))
                reply = self.closeout_request(batch, batch_id, "retrieve", lambda: self.api.retrieve(batch_id))
                if reply is not None:
                    document = self.verify_batch(batch, batch_id, reply)
                    cancel_sent |= self.status(document) == self.cancelling
        return document

    def collect(self, *, closeout=False, batch=None, one_poll=False):
        batch = self.ledger.pending_batch if batch is None else batch
        if batch is None or "batch_create_intent" not in batch:
            if closeout:
                self.window("closeout")
            return
        submitted = batch["batch_create_intent"].get("at")
        overdue = self.overdue(batch)
        closing = closeout or closeout_started(self.now()) or overdue
        batch_id = None
        try:
            if closeout:
                self.window("closeout")
            self.window("collect")
            batch_id = (batch["batch_submitted"]["batch_id"] if "batch_submitted" in batch
                        else self.recover(batch))
            if closing:
                reply = self.closeout_request(batch, batch_id, "retrieve", lambda: self.api.retrieve(batch_id))
                document = self.verify_batch(batch, batch_id, reply) if reply is not None else None
                document = self.drain(batch, batch_id, document, one_poll=one_poll)
            else:
                self.window("collect")
                document = self.verify_batch(batch, batch_id, self.api.retrieve(batch_id))
                if self.status(document) in self.active:
                    if closeout_started(self.now()):
                        closing = True
                        document = self.drain(batch, batch_id, document, one_poll=one_poll)
                    else:
                        state = self.status(document)
                        raise BatchPaused(
                            f"{batch_id} for {batch['stage']} is {state}. Collect in a later daytime session.",
                        )
        except Stop as error:
            if closing:
                self.ledger.append({
                    "event": "batch_closeout_unconfirmed", "key": batch["key"], "batch_id": batch_id,
                    "at": self.now().isoformat(),
                })
                raise Stop(f"Batch {batch_id or 'submission'} closeout unconfirmed. {error}", error.code) from None
            raise
        if document is None or self.status(document) in self.active:
            raise BatchPaused(f"Waiting for {batch_id} to finish closing.")
        if overdue:
            cutoff = collection_deadline(datetime.fromisoformat(submitted).astimezone(BOISE))
            terminal_at = self.terminal_time(document)
            if terminal_at is None or terminal_at >= cutoff:
                self.ledger.append({
                    "event": "batch_closeout_overdue", "key": batch["key"], "batch_id": batch_id,
                    "terminal_at": terminal_at.isoformat() if terminal_at else None, "cutoff": cutoff.isoformat(),
                })
        self.collect_results(batch, batch_id, document)
        if self.status(document) == "failed":
            errors = document.get("errors")
            entries = errors.get("data") if isinstance(errors, dict) else None
            codes = sorted({
                entry["code"] for entry in entries if isinstance(entry, dict)
                and isinstance(entry.get("code"), str) and re.fullmatch(r"[A-Za-z0-9_-]{1,128}", entry["code"])
            }) if isinstance(entries, list) else []
            detail = ", ".join(codes) or "unknown_validation_error"
            print(f"Batch {batch_id} failed validation ({detail}). New submissions paused for this session.",
                  flush=True)
            return True
        print(f"Collected {batch_id} ({self.status(document)}) for {batch['stage']}.", flush=True)

    def collect_results(self, batch, batch_id, document):
        requests = {request["job"]: request for request in batch["requests"]}
        results = {}
        files = {}
        for kind in ("output", "error"):
            file_id = document.get(kind + "_file_id")
            if file_id is None:
                continue
            self.window("collect")
            payload = self.api.file_content(file_id)
            store_file(self.artifact(batch["key"], kind), payload)
            files[kind] = {"id": file_id, "sha256": digest(payload)}
            for line in payload.splitlines():
                if not line.strip():
                    continue
                row = strict_json(line)
                custom_id = row["custom_id"]
                if custom_id in results or custom_id not in requests:
                    raise Stop("OpenAI Batch output contains a duplicate or foreign custom ID")
                results[custom_id] = row
        self.window("collect")
        self.settle(batch, document, results, files)

    def settle(self, batch, document, results, files):
        state = document["status"]
        counts = document.get("request_counts") or {}
        completed = 0
        receipts = []
        for request in batch["requests"]:
            row = results.get(request["job"], {})
            response = row.get("response") or {}
            status = response.get("status_code")
            ok = type(status) is int and 200 <= status < 300
            completed += ok
            raw = response.get("body")
            error = row.get("error") or {}
            if ok or (isinstance(raw, dict) and raw.get("usage") is not None):
                disposition = "priced"
            elif state == "cancelled" and error.get("code") in ("batch_cancelled", "batch_canceled"):
                disposition = "cancelled_unfinished"
            elif (state == "failed" and not document.get("in_progress_at")
                  or state == "expired" and error.get("code") == "batch_expired"):
                disposition = "not_executed"
            else:
                disposition = "unreconciled"
            accepted = self.accept(request, raw) if ok else []
            receipt = self.ledger.receipt(request, status, raw, accepted, disposition)
            receipt["openai_request_id"] = response.get("request_id")
            receipt["batch_error"] = error.get("code")
            receipts.append(receipt)
        expected = len(batch["requests"])
        if state == "failed":
            if (tokens(counts.get("completed", 0)) or completed or files
                    or document.get("in_progress_at") or tokens(counts.get("total", 0)) not in (0, expected)):
                raise Stop("OpenAI Batch validation failure contains inconsistent execution evidence")
        elif (tokens(counts.get("completed")) != completed or tokens(counts.get("total")) != expected
              or completed + tokens(counts.get("failed")) > expected):
            raise Stop("OpenAI Batch request counts do not reconcile with the output file")
        if document.get("usage") is not None:
            usage = document["usage"]
            aggregates = {
                "input_tokens": usage["input_tokens"], "output_tokens": usage["output_tokens"],
                "cached_input_tokens": (usage.get("input_tokens_details") or {}).get("cached_tokens"),
                "reasoning_tokens": (usage.get("output_tokens_details") or {}).get("reasoning_tokens"),
            }
            for field, total in aggregates.items():
                if total is not None and tokens(total) != sum(
                    (receipt["usage"] or {}).get(field, 0) for receipt in receipts
                ):
                    raise Stop("OpenAI Batch aggregate usage does not reconcile with the request receipts")
            # A terminal batch may omit rows for work that never ran. Once the
            # completed count and token totals reconcile, missing IDs can be
            # retried without retaining a phantom charge or repeating billed work.
        if document.get("usage") is not None or (state == "cancelled" and counts.get("failed") == 0):
            for receipt in receipts:
                if receipt["disposition"] == "unreconciled" and receipt["custom_id"] not in results:
                    disposition = "cancelled_unfinished" if state == "cancelled" else "not_executed"
                    receipt.update(disposition=disposition, charged_nusd=0)
        self.ledger.append({
            "event": "batch_terminal", "key": batch["key"], "batch": document, "files": files,
            "responses": receipts,
            "cancelled_unfinished_ids": [
                item for request, receipt in zip(batch["requests"], receipts, strict=True)
                if receipt["disposition"] == "cancelled_unfinished" for item in request["ids"]
            ],
        })
        if self.ledger.halted:
            raise Stop("Batch usage exceeded its reservation or could not be priced. The ledger is halted.")

    def fetch(self, stage, rows, group_size, choices=None, *, collect_only=False):
        accepted, blocked = self.ledger.stage_progress(stage)
        missing = [
            row for row in rows if row["id"] not in accepted and row["id"] not in blocked
        ]
        if not missing:
            return accepted
        if collect_only:
            raise BatchPaused(f"Collection finished. {stage} has work ready to submit.")
        self.window("submit")
        key = digest(encode([self.ledger.contract, stage, len(self.ledger.attempts) + 1]).encode())
        specs = []
        lines = []
        request_count = self.request_count
        if self.ledger.resuming_reservation():
            request_count = group_size = 1
        for number, group in enumerate(batch_groups(missing, group_size)):
            if number == request_count:
                break
            ids = [row["id"] for row in group]
            body = self.build_request(stage, group, choices)
            custom_id = digest(encode([key, ids, body]).encode())
            spec = {"body": body, "custom_id": custom_id, "ids": ids}
            if choices is not None:
                spec["choices"] = {item_id: list(choices[item_id]) for item_id in ids}
            specs.append(spec)
            lines.append(encode({"custom_id": custom_id, "method": "POST", "url": RESPONSES_PATH,
                                 "body": body}) + "\n")
        data = "".join(lines).encode()
        if len(data) > MAX_FILE_BYTES:
            raise Stop("Batch request file exceeds the local upload bound")
        batch = self.ledger.reserve_batch(
            key, stage, specs, digest(data), save_input=lambda: store_file(self.artifact(key, "input"), data),
        )
        self.submit(batch)


def collect_pending(ledger, session_for, clock_session, *, closeout=False):
    """Settle ready jobs and report whether a validation failure paused dispatch."""
    waiting = dict(ledger.pending_batches)
    errors = []
    validation_failed = False
    while waiting:
        for key, job in list(waiting.items()):
            if "batch_create_intent" not in job:
                if closeout:
                    ledger.abandon_unsubmitted(job)
                del waiting[key]
                continue
            try:
                failed = session_for(job).collect(closeout=closeout, batch=job, one_poll=True)
                validation_failed |= bool(failed)
            except BatchPaused:
                if closeout:
                    continue
            except (Stop, OSError, ValueError, KeyError, TypeError) as error:
                errors.append(error)
            del waiting[key]
        if waiting:
            now = clock_session.now()
            clock_session.sleep(max(0, min(CLOSEOUT_POLL_SECONDS, (collection_deadline(now) - now).total_seconds())))
    if errors:
        raise errors[0]
    return validation_failed
