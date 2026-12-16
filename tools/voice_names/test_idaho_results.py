import json
import tempfile
import unittest
from pathlib import Path

from generate import digest
from idaho_results import audit_ledger, read_jsonl
from spend import Ledger, encode


class CapAuditTest(unittest.TestCase):
    def test_each_request_records_the_cap_in_effect_at_dispatch(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "ledger.jsonl"
            contract = {"items_sha256": "fixture"}
            for cap, job in ((15_000_000_000, "calibration"), (25_000_000_000, "full")):
                with Ledger(path, contract, cap) as ledger:
                    ledger.reserve(job, "full/luna", ["name"], b"{}", 150)
            rows = list(read_jsonl(path))
            self.assertEqual([row["event"] for row in rows], ["run", "start", "start"])
            self.assertEqual([row["cap_nusd"] for row in rows],
                             [15_000_000_000, 15_000_000_000, 25_000_000_000])
            self.assertEqual(audit_ledger(path, "fixture").cap, 25_000_000_000)

    def test_legacy_cap_history_is_bound_to_the_archived_ledger(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "ledger.jsonl"
            history = path.with_name("cap-history.json")
            path.write_text(encode({"event": "run", "contract": {"items_sha256": "fixture"}}) + "\n")
            data = {
                "ledger_sha256": digest(path.read_bytes()),
                "approvals": [{"cap_nusd": 15_000_000_000}, {"cap_nusd": 30_000_000_000}],
            }
            history.write_text(json.dumps(data))
            self.assertEqual(audit_ledger(path, "fixture", history).cap, 30_000_000_000)
            with self.assertRaisesRegex(ValueError, "missing a final cap"):
                audit_ledger(path, "fixture")
            with path.open("a") as stream:
                stream.write(encode({"event": "stop", "cap_nusd": 15_000_000_000}) + "\n")
            with self.assertRaisesRegex(ValueError, "different ledger"):
                audit_ledger(path, "fixture", history)
