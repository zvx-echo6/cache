import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import corroboration
import published
from generate import LUNA, PHONE, SOL, digest, request_body
from idaho_results import audit_ledger, judge_outcomes, packer_input, read_jsonl
from pipeline import PublishedSelection, decisions, judge_candidates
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


class CorroborationTest(unittest.TestCase):
    base = "kˈɜː dɐlˈiːn"
    sol_ipa = "kˈɔːɹ dəlˈeɪn"
    wikipedia_ipa = "ˌkɔːr dəˈleɪn"

    def setUp(self):
        self.item = {
            "id": "coeur", "key": "coeur d'alene", "unit": "phrase", "target": "Coeur d'Alene",
            "kind": "place", "label": "Coeur d'Alene", "locality": True, "frequency": 4, "baseline": self.base,
            "admin": ["US", "Idaho"], "examples": [], "coverage": [[47945, "road"], [49383, "place"]],
        }
        self.record = {
            "id": "coeur", "key": "Coeur d’Alene", "coverage": [[49383, "place"]],
            "source": "wikipedia", "ipa": self.wikipedia_ipa,
            "page_title": "Coeur d'Alene, Idaho", "revision_id": 1390061412,
            "licence": "CC BY-SA 4.0 International",
        }

    def replay(self, selected):
        luna = {"id": "coeur", "decision": "read", "context_dependent": True, "ipa": "kɔɹ dəˈleɪn"}
        sol = dict(luna, context_dependent=False, ipa=self.sol_ipa)
        choices = judge_candidates(self.item, luna, sol)
        self.assertEqual(set(choices.values()), {self.base, self.sol_ipa})
        choice = next((key for key, ipa in choices.items() if ipa == selected), None)
        body = request_body(SOL, [self.item], 128, {"coeur": choices})
        results = [
            ("full/luna", LUNA, luna),
            ("full/sol", SOL, sol),
            ("full/judge", SOL, {"id": "coeur", "choice": choice}),
        ]
        ledger = SimpleNamespace(attempts={
            i: {"stage": stage, "ids": ["coeur"], "attempt": i,
                "job": digest(encode([stage, "initial", digest(body)]).encode()),
                "response": {"results": [result], "accounting_stop": False, "usage": {"model": model}}}
            for i, (stage, model, result) in enumerate(results, 1)
        })
        self.items = {"coeur": self.item}
        self.original = list(decisions(ledger, [self.item]))
        self.assertEqual(self.original[0]["status"], "keep_joe")
        _, self.verdicts = judge_outcomes(ledger, self.items, 128)

    def apply(self, *records):
        return corroboration.apply(self.original, self.items, self.verdicts, records, {47945, 49383})

    def test_whole_name_is_promoted_in_the_verified_place_scope(self):
        self.replay(self.sol_ipa)
        for spelling in ("Coeur d'Alene", "Coeur d’Alene"):
            reviewed, manifest = self.apply(dict(self.record, key=spelling))
            self.assertEqual(reviewed[0]["ipa"], self.sol_ipa)
            self.assertEqual(reviewed[0]["coverage"], [[49383, "place"]])
            self.assertEqual(reviewed[0]["key"], "coeur d'alene")
            self.assertNotIn("ipa", self.original[0])
            entry, = manifest["stored"]
            blind_model, article = entry["sources"]
            self.assertEqual((blind_model["role"], article["revision_id"]), ("sol", 1390061412))
            self.assertIn("oldid=1390061412", article["revision_url"])
            self.assertEqual(entry["verdict"]["choice"], self.original[0]["judge_choice"])
            self.assertEqual(manifest["material_differences"], [])

    def test_judge_alone_and_material_disagreement_are_held(self):
        self.replay(self.sol_ipa)
        self.assertEqual(self.apply()[0], self.original)
        mismatch = dict(self.record, ipa="ˌkɔːr dəˈlaɪn")
        for evidence in ([mismatch], [self.record, mismatch]):
            reviewed, manifest = self.apply(*evidence)
            self.assertEqual(reviewed, self.original)
            self.assertEqual(manifest["stored"], [])
            self.assertEqual(manifest["material_differences"][0]["sources"][0]["ipa"], mismatch["ipa"])

    def test_baseline_and_abstention_do_not_change(self):
        for selected in (self.base, None):
            with self.subTest(selected=selected):
                self.replay(selected)
                reviewed, manifest = self.apply(self.record)
                self.assertEqual(reviewed, self.original)
                self.assertEqual(manifest["stored"], [])

    def test_tie_breaker_input_is_offline_and_requires_another_provider(self):
        self.replay(self.sol_ipa)
        record = dict(self.record, source="tie_breaker", provider="another-provider",
                      model="example", record_id="fixture")
        with patch("socket.socket", side_effect=AssertionError("unexpected network")):
            reviewed, manifest = self.apply(record)
            self.assertEqual(reviewed[0]["ipa"], self.sol_ipa)
            self.assertEqual(manifest["stored"][0]["sources"][1]["record_id"], "fixture")
            with self.assertRaisesRegex(ValueError, "different provider"):
                self.apply(dict(record, provider="openai"))

    def test_exact_key_and_archived_scope_are_required(self):
        self.replay(self.sol_ipa)
        with self.assertRaisesRegex(ValueError, "key differs"):
            self.apply(dict(self.record, key="d'alene"))
        with self.assertRaisesRegex(ValueError, "outside the archived item"):
            self.apply(dict(self.record, coverage=[[49383, "road"]]))

    def test_binding_rejects_a_different_feed_or_ledger(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "corroboration.json"
            path.write_text(encode({"items_sha256": "feed", "ledger_sha256": "ledger",
                                    "records": [self.record]}))
            self.assertEqual(corroboration.load(path, "feed", "ledger"), [self.record])
            for feed, ledger in (("stale", "ledger"), ("feed", "stale")):
                with self.assertRaisesRegex(ValueError, "corroboration input has a different"):
                    corroboration.load(path, feed, ledger)

    def test_same_key_map_protection_and_existing_rows_survive(self):
        self.replay(self.sol_ipa)
        for other in (
            {"status": "map_conflict", "coverage": [[49383, "place"]]},
            {"status": "candidate", "coverage": [[49383, "place"]], "ipa": self.base},
        ):
            self.items["older"] = dict(self.item, map_coverage=other["coverage"]
                                       if other["status"] == "map_conflict" else [])
            self.original.append(self.original[0] | other | {"id": "older", "unit": "word"})
            reviewed, manifest = self.apply(self.record)
            self.assertEqual(reviewed, self.original)
            self.assertEqual(manifest["stored"], [])
            self.original.pop()

    def pack_published(self, original, kokoro_symbols=PHONE | {" "}, **changes):
        record = self.record | {
            "licence": published.LICENCE, "source_scope": "opening label",
            "variants": [{"notation": "ipa", "transcription": self.wikipedia_ipa}],
        } | changes
        manifest = published.select([record], self.items, {47945, 49383}, kokoro_symbols)
        selection = PublishedSelection(
            manifest, lambda ipa: ipa if published.voice_compatible(ipa, kokoro_symbols) else None,
        )
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "packer.jsonl"
            key = self.item["key"]
            packer_input(selection.apply(original), self.items, path, {47945, 49383},
                         {key: {"key": key, "valid": True}})
            return list(read_jsonl(path)), manifest

    def test_published_reading_replaces_agreeing_models_in_place_only(self):
        self.replay(self.sol_ipa)
        result = {"id": "coeur", "decision": "read", "ipa": self.sol_ipa, "context_dependent": False}
        ledger = SimpleNamespace(attempts={
            role: {"stage": f"full/{role}", "response": {"results": [result], "accounting_stop": False}}
            for role in ("luna", "sol")
        })
        original = list(decisions(ledger, [self.item]))
        self.assertEqual(original[0]["status"], "candidate")
        rows, manifest = self.pack_published(original)
        self.assertEqual([(row["scope"], row["ipa"]) for row in rows],
                         [("road", self.sol_ipa), ("place", "ˌkɔːɹ dəˈleɪn")])
        entry, = manifest["stored"]
        self.assertEqual((entry["original_transcription"], entry["selection_rule"]),
                         (self.wikipedia_ipa, "published-reading-wins"))
        self.assertIn("oldid=1390061412", entry["revision_url"])
        self.assertIn("pronunciation derived from Wikipedia contributors", published.credits(manifest))

    def test_published_reading_replaces_corroborated_judge(self):
        self.replay(self.sol_ipa)
        reviewed, _ = self.apply(self.record)
        self.assertEqual(reviewed[0]["ipa"], self.sol_ipa)
        rows, _ = self.pack_published(reviewed)
        self.assertEqual([(row["cell"], row["ipa"]) for row in rows], [(49383, "ˌkɔːɹ dəˈleɪn")])

    def test_published_reading_replaces_baseline(self):
        self.replay(self.base)
        rows, _ = self.pack_published(self.original)
        self.assertEqual([(row["cell"], row["ipa"]) for row in rows], [(49383, "ˌkɔːɹ dəˈleɪn")])

    def test_published_reading_requires_exact_key_place_scope_and_cell(self):
        self.replay(self.base)
        for changes in ({"coverage": [[49383, "road"]]}, {"coverage": [[47945, "place"]]},
                        {"key": "d'Alene"}):
            with self.subTest(changes=changes):
                rows, manifest = self.pack_published(self.original, **changes)
                self.assertEqual(rows, [])
                self.assertEqual(manifest["stored"], [])

    def test_published_variant_picks_local_and_holds_unsupported_symbols(self):
        self.replay(self.base)
        first = {"notation": "ipa", "transcription": self.wikipedia_ipa}
        second = {"notation": "ipa", "transcription": "kɔɹˑ dəɬ", "local": True}
        rows, manifest = self.pack_published(self.original, PHONE - {"ˑ", "ɬ"} | {" "},
                                             variants=[first, second])
        self.assertEqual(rows, [])
        self.assertEqual(manifest["stored"], [])
        held, = manifest["held"]
        self.assertEqual(held["variant_rule"], "explicitly local")
        self.assertEqual(held["unsupported_symbols"], {"Kokoro v1.0": ["ɬ", "ˑ"]})
        rows, manifest = self.pack_published(self.original, variants=[first, second | {"local": False}])
        self.assertEqual(rows[0]["ipa"], "ˌkɔːɹ dəˈleɪn")
        self.assertEqual(manifest["stored"][0]["variant_rule"], "first listed")

    def test_unknown_joe_symbol_and_unresolved_respelling_are_held(self):
        self.replay(self.sol_ipa)
        reviewed, _ = self.apply(self.record)
        cases = (
            ({"notation": "ipa", "transcription": "kɔɹ ᵊ"},
             {"unsupported_symbols": {"Joe": ["ᵊ"]}}),
            ({"notation": "respelling", "transcription": "KOR-uh-LAYN"},
             {"reason": "respelling does not determine the phonemes"}),
        )
        for variant, expected in cases:
            with self.subTest(variant=variant):
                rows, manifest = self.pack_published(reviewed, PHONE | {" ", "ᵊ"}, variants=[variant])
                self.assertEqual(rows, [])
                self.assertEqual(manifest["stored"], [])
                held, = manifest["held"]
                self.assertEqual({field: held[field] for field in expected}, expected)

    def test_literal_respelling_mapping_is_recorded(self):
        self.replay(self.base)
        mapping = [["K", "ˈk"], ["OR", "ɔːr"], ["-", ""], ["lə", "lə"]]
        variant = {"notation": "respelling", "transcription": "KOR-lə", "mapping": mapping,
                   "mapping_reference": "verified respelling key"}
        rows, manifest = self.pack_published(self.original, variants=[variant])
        self.assertEqual(rows[0]["ipa"], "ˈkɔːɹlə")
        self.assertEqual(manifest["stored"][0]["mapping"], mapping)

    def test_wiktionary_applies_only_to_a_place_sense_in_the_items_region(self):
        self.replay(self.base)
        changes = {"source": "wiktionary", "page_title": "Coeur d'Alene"}
        rows, _ = self.pack_published(self.original, **changes)
        self.assertEqual(rows, [])
        rows, manifest = self.pack_published(self.original, place_region="Idaho", **changes)
        self.assertEqual(rows[0]["ipa"], "ˌkɔːɹ dəˈleɪn")
        self.assertIn("en.wiktionary.org", manifest["stored"][0]["revision_url"])
        self.item.update(admin=["Canada", "Québec"], regions=["ca-quebec"])
        rows, manifest = self.pack_published(self.original, place_region="ca-quebec", **changes)
        self.assertEqual(len(rows), 1)
        rows, _ = self.pack_published(self.original, place_region="ca-ontario", **changes)
        self.assertEqual(rows, [])

    def test_held_name_blocks_its_exact_slot_and_component_model_word(self):
        self.replay(self.sol_ipa)
        candidate = self.original[0] | {"ipa": self.sol_ipa, "status": "candidate", "source": "model"}
        candidate["coverage"] = [[49383, "place"], [49383, "road"]]
        component = candidate | {"id": "word", "key": "coeur", "unit": "word"}
        selection = PublishedSelection({"stored": [], "held": [
            {"key": candidate["key"], "cell": 49383, "scope": "place"},
        ]}, lambda ipa: ipa)
        for row in selection.apply([candidate, component]):
            self.assertEqual(row["coverage"], [[49383, "road"]])

    def test_nurse_normalization_keeps_length_on_the_vowel(self):
        value = published.mapped_reading({"notation": "ipa", "transcription": "bɝːd"}, PHONE | {" "})
        self.assertEqual(value, {"mapped_ipa": "bɜːɹd"})
