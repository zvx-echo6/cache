import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

from generate import PHONE
from na_pack import build_pack, file_hash, overlay_lookup, read_snapshot, verify_lookup, withhold_pending_spans
from pipeline import decisions
from published import credits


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
        self.base = {"id": "a", "key": "quebec", "unit": "phrase", "target": "Quebec",
                     "status": "keep_joe", "baseline": "kˈwɛbɛk",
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

    def test_snapshot_without_published_first_selection_is_packable(self):
        self.events[0]["contract"]["published_first"] = False
        self.events.pop(1)
        self.write_snapshot([self.base])
        self.assertIsNone(self.read()[2])

    def test_in_flight_or_mixed_snapshot_cannot_be_packed(self):
        self.events.append({"event": "batch_start", "key": "pending-job"})
        self.write_snapshot([self.base])
        with self.assertRaisesRegex(ValueError, "settled cap stop"):
            self.read()
        self.decisions.write_text("")
        with self.assertRaisesRegex(ValueError, "do not match"):
            self.read()

    def test_pending_names_block_overlapping_lookup_slots(self):
        pending = [self.base | {"target": "Old Quebec Road", "key": "old quebec road"},
                   self.base | {"id": "b", "target": "Québec", "key": "québec"}]
        approved = [
            {"id": "c", "key": "quebec road", "source": "model", "ipa": "kˈwɛbɛk ɹˈoʊd",
             "coverage": [[1, "place"], [2, "place"], [1, "road"]]},
            {"id": "b", "key": "québec", "source": "model", "ipa": "kebˈɛk", "published": True,
             "coverage": [[1, "place"]]},
        ]
        keys = {row["key"]: {"key": row["key"], "valid": True} for row in approved}
        spans = {"Old Quebec Road": {"old quebec road", "quebec road"}, "Québec": {"québec"}}
        blocked = withhold_pending_spans(pending + approved, {"a", "b"}, keys,
                                         lambda names: {name: spans[name] for name in names})
        self.assertEqual(blocked, {(1, "place", "quebec road")})
        self.assertEqual(approved[0]["coverage"], [[2, "place"], [1, "road"]])
        self.assertEqual(approved[1]["coverage"], [[1, "place"]])

    def test_pack_time_overlay_resolves_held_and_beats_agreeing_readers_in_its_slot(self):
        item, = json.loads(self.feed.read_bytes())
        other = item | {"id": "b", "key": "levis", "label": "Levis", "target": "Levis",
                        "coverage": [[1, "place"], [1, "road"], [2, "place"]]}
        items = {"a": item, "b": other}

        def reads(stage, ipa):
            return {"stage": stage, "response": {"accounting_stop": False, "results": [
                {"id": "a", "ipa": ipa, "decision": "read", "context_dependent": False},
                {"id": "b", "ipa": "bˈɔɪsi", "decision": "read", "context_dependent": False},
            ]}}

        ledger = SimpleNamespace(attempts={1: reads("cal/luna", "bˈɔɪsi"),
                                           2: reads("cal/sol", "bˈʊsi")})
        rows = list(decisions(ledger, items.values()))
        self.assertEqual([row["status"] for row in rows], ["keep_joe", "candidate"])
        records = [{
            "id": row["id"], "key": row["key"], "coverage": [[1, "place"]],
            "source": "wikipedia", "source_scope": "fixture place witness",
            "page_title": row["target"], "revision_id": i, "licence": "CC BY-SA 4.0",
            "variants": [{"notation": "ipa", "transcription": "kˈæʃ"}],
        } for i, row in enumerate(rows, 1)]
        selected, source = overlay_lookup(items, rows, records, PHONE | {" "})
        overrides = {(row["id"], tuple(slot), row["ipa"]) for row in selected if "ipa" in row
                     for slot in row["coverage"]}
        self.assertEqual(overrides, {
            ("a", (1, "place"), "kˈæʃ"), ("b", (1, "place"), "kˈæʃ"),
            ("b", (1, "road"), "bˈɔɪsi"), ("b", (2, "place"), "bˈɔɪsi"),
        })
        self.assertEqual(len(source["stored"]), 2)
        self.assertIn("CC BY-SA 4.0", credits(source))

    def test_shipping_rejects_a_missing_or_partial_lookup_before_calling_packer(self):
        self.write_snapshot([self.base])
        root = self.feed.parent
        output = root / "pack"
        inputs = (self.feed, self.ledger, self.decisions, root / "roads", root / "packer", output, "test")
        with self.assertRaisesRegex(ValueError, "finished published lookup"):
            build_pack(*inputs)
        source = root / "published.json"
        source.write_text(json.dumps({"items_sha256": file_hash(self.feed), "records": []}))
        checkpoints = root / "regions"
        checkpoints.mkdir()
        feed_manifest = root / "manifest.json"
        witnesses = {f"test-{i:02d}": {"path": f"{i}.jsonl.gz"} for i in range(64)}
        feed_manifest.write_text(json.dumps({
            "ready": True, "items": {"path": self.feed.name, "bytes": self.feed.stat().st_size,
                                     "sha256": file_hash(self.feed)}, "witnesses": witnesses,
        }))
        for region, witness in list(witnesses.items())[:-1]:
            (checkpoints / f"{region}.json").write_text(json.dumps({
                "binding": {"items_sha256": file_hash(self.feed), "witness": witness,
                            "sources": {"mediawiki.py": "fixture"}}, "places": 0, "records": [],
            }))
        with self.assertRaisesRegex(ValueError, "all 64 regions"):
            build_pack(*inputs, published_readings=source, kokoro_tokens=root / "tokens",
                       lookup_checkpoints=checkpoints)
        self.assertFalse(output.exists())

        region = "test-63"
        (checkpoints / f"{region}.json").write_text(json.dumps({
            "binding": {"items_sha256": file_hash(self.feed), "witness": witnesses[region],
                        "sources": {"mediawiki.py": "fixture"}}, "places": 0, "records": [],
        }))
        verified = verify_lookup(self.feed, file_hash(self.feed), feed_manifest, checkpoints, [])
        self.assertEqual(set(verified["checkpoints_sha256"]), witnesses.keys())
        with self.assertRaisesRegex(ValueError, "does not match the completed"):
            verify_lookup(self.feed, file_hash(self.feed), feed_manifest, checkpoints, [{"id": "extra"}])
