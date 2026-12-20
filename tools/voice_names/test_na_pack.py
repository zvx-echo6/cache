import json
import tempfile
import unittest
from pathlib import Path

from na_pack import file_hash, read_snapshot


class PartialPackTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        self.feed = root / "na-feed.json"
        self.ledger = root / "ledger.jsonl"
        self.decisions = root / "decisions.jsonl"
        self.manifest = root / "ledger.jsonl.manifest.json"
        self.feed.write_text(json.dumps([{
            "id": "a", "key": "quebec", "label": "Quebec", "target": "Quebec", "kind": "place",
            "unit": "phrase", "frequency": 25, "admin": ["Canada", "Quebec"],
            "baseline": "kˈwɛbɛk", "coverage": [[1, "place"]],
        }]))
        self.base = {"id": "a", "key": "quebec", "status": "keep_joe", "baseline": "kˈwɛbɛk",
                     "coverage": [[1, "place"]]}
        self.events = [{"event": "run", "contract": {"items_sha256": file_hash(self.feed)}},
                       {"event": "published_selection", "stored": [], "held": []},
                       {"event": "projection_stop", "remaining_ids_by_stage": {"sol": ["a"]}}]

    def write_snapshot(self, rows):
        for path, values in ((self.ledger, self.events), (self.decisions, rows)):
            path.write_text("".join(json.dumps(row) + "\n" for row in values))
        self.manifest.write_text(json.dumps({"items_sha256": file_hash(self.feed),
                                            "ledger_sha256": file_hash(self.ledger),
                                            "decisions_sha256": file_hash(self.decisions)}))

    def read(self):
        return read_snapshot(self.feed, self.ledger, self.decisions)

    def test_pending_slot_keeps_the_archived_baseline_without_an_override(self):
        self.write_snapshot([self.base])
        self.assertEqual(self.read()[1], [self.base])
        self.write_snapshot([self.base | {"status": "candidate", "ipa": "kəbˈɛk", "source": "model"}])
        with self.assertRaisesRegex(ValueError, "Joe fallback"):
            self.read()

    def test_in_flight_or_mixed_snapshot_cannot_be_packed(self):
        self.events.append({"event": "batch_start"})
        self.write_snapshot([self.base])
        with self.assertRaisesRegex(ValueError, "settled cap stop"):
            self.read()
        self.decisions.write_text("")
        with self.assertRaisesRegex(ValueError, "do not match"):
            self.read()
