import gzip
import json
import tempfile
import unittest
from pathlib import Path

import na_listen as listen
from listen_score import score

SEED = listen.SEED


def example(label, lang, scope, *, region="", path="model", changed=True, key=None, cell=123):
    item = {
        "id": label, "label": label, "unit": "phrase" if key is None else "word",
        "key": key or listen.name_key(label), "target": key or label,
        "kind": scope, "admin": [], "regions": [region] if region else [],
        "language_flags": [lang], "baseline": "ɹˈeɪ", "coverage": [[cell, scope]],
    }
    row = {field: item[field] for field in ("id", "unit", "key", "target", "baseline", "coverage")}
    if path == "baseline":
        row["status"] = "keep_joe"
    else:
        row.update(status="candidate", ipa="ɹˈiː" if changed else "ɹeɪ", source="model")
        if not changed:
            row["ipa"] = item["baseline"]
        if path == "published":
            row["published"] = True
    witness = {
        "osm_type": "node" if scope == "place" else "way", "id": cell, "scope": scope,
        "label": label, "cells": [cell],
        "items": [{"unit": item["unit"], "key": item["key"], "language_evidence": {lang: ["region"]}}],
    }
    return item, row, witness


def write_witnesses(root, fixtures):
    for region in sorted({fixture[0]["regions"][0] for fixture in fixtures}):
        rows = [witness for item, _, witness in fixtures if region in item["regions"]]
        with gzip.open(root / f"{region}.jsonl.gz", "wt", encoding="utf-8") as stream:
            for row in rows:
                stream.write(json.dumps(row) + "\n")


class NameSelectionTest(unittest.TestCase):
    def test_sample_from_verified_review_pack(self):
        item, row, _ = example("Montréal", "fr", "place", path="published")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            feed = root / "na-feed.json"
            feed.write_text(json.dumps([item]))
            decisions = root / "pack-decisions.jsonl"
            decisions.write_text(json.dumps(row) + "\n")
            listen.save(root / "pack-verification.json", {
                "items_sha256": listen.digest(feed), "pack_decisions_sha256": listen.digest(decisions),
                "shipping": False,
            })
            checked, shipping = listen.pack_decisions(root, feed)
            case, = listen.sample(listen.json_lines(checked), [item], None, 1, SEED)
            self.assertIs(shipping, False)
            self.assertEqual(case["path"], "published")
            decisions.write_text("")
            with self.assertRaisesRegex(ValueError, "do not match"):
                listen.pack_decisions(root, feed)

    def test_seed_replays_with_regional_witnesses_and_mixed_arms(self):
        suite = [
            example("San Joaquín", "es", "place", region="mx-mexico", path="published"),
            example("Avenida Colón", "es", "road", region="mx-mexico", changed=False),
            example("Calle de la Paz", "es", "road", region="us-texas"),
            example("Rancho Verde", "es", "place", region="us-texas"),
            example("Québec", "fr", "place", region="ca-quebec", path="published"),
            example("Rue de l’Église", "fr", "road", region="ca-quebec", changed=False),
            example("Chemin du Roy", "fr", "road", region="ca-quebec"),
            example("Saint-Louis", "fr", "place", region="ca-quebec"),
        ]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_witnesses(root, suite)
            feed, rows, _ = zip(*suite, strict=True)
            first = listen.sample(rows, feed, root, 3, SEED)
            second = listen.sample(reversed(rows), reversed(feed), root, 3, SEED)
            self.assertEqual(first, second)
            for lang in ("es", "fr"):
                with self.subTest(lang=lang):
                    selected = [row for row in first if row["lang"] == lang]
                    self.assertEqual(len(selected), 3)
                    self.assertIn(True, [row["priority_region"] for row in selected])
                    self.assertEqual({row["scope"] for row in selected}, {"road", "place"})
                    self.assertEqual({row["changed"] for row in selected}, {True, False})
                    self.assertEqual({row["path"] for row in selected}, {"published", "model"})

    def test_tagless_names_and_ambiguous_word_spans_are_ineligible(self):
        flagged, decision, _ = example("San San Road", "es", "road", key="san")
        unflagged, other, _ = example("Cerro Azul", "es", "place")
        unflagged.pop("language_flags")
        self.assertEqual(listen.sample([decision, other], [flagged, unflagged], None, 20, SEED), [])

    def test_word_override_offsets_and_whole_name_for_wer(self):
        item, row, _ = example("𐐷 Eléonore Street", "fr", "road", key="eléonore")
        case, = listen.sample([row], [item], None, 1, SEED)
        self.assertEqual(case["span"], "Eléonore")
        self.assertEqual(case["name"], "𐐷 Eléonore Street")
        self.assertEqual(case["start16"], len(case["before"]) + 3)
        self.assertEqual(case["end16"], case["start16"] + len("Eléonore"))

    def test_regional_claim_requires_witness_in_the_decision_slot(self):
        item, row, witness = example("Montréal", "fr", "place", region="ca-quebec")
        with self.assertRaisesRegex(ValueError, "provide --witnesses"):
            listen.sample([row], [item], None, 1, SEED)
        witness["cells"] = [124]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_witnesses(root, [(item, row, witness)])
            self.assertEqual(listen.sample([row], [item], root, 1, SEED), [])

    def test_published_slot_wins_over_unmodified_row(self):
        item, published, _ = example("Boise", "es", "place", path="published")
        control = {key: value for key, value in published.items() if key not in ("published", "ipa", "source")}
        control["status"] = "keep_joe"
        for rows in ([published, control], [control, published]):
            selected, = listen.sample(rows, [item], None, 1, SEED)
            self.assertEqual(selected["path"], "published")
            self.assertEqual(selected["candidate_ipa"], published["ipa"])

    def test_map_only_slot_requires_the_exact_map_decision_and_a_language_witness(self):
        item, decision, witness = example("Tag Road", "es", "road", region="mx-mexico")
        item.update(map_ipa=decision["ipa"], map_coverage=[[124, "road"]])
        decision["coverage"] = item["map_coverage"]
        witness["cells"] = [124]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_witnesses(root, [(item, decision, witness)])
            for substitute, message in (
                (decision, "foreign slot"),
                (decision | {"source": "osm", "ipa": "bˈɔɪsi"}, "map reading differs"),
                (decision | {"source": "osm", "coverage": item["coverage"]}, "foreign slot"),
            ):
                with self.assertRaisesRegex(ValueError, message):
                    listen.sample([substitute], [item], root, 1, SEED)
            decision["source"] = "osm"
            selected, = listen.sample([decision], [item], root, 1, SEED)
            self.assertEqual((selected["cell"], selected["path"]), (124, "osm"))
            del witness["items"][0]["language_evidence"]
            write_witnesses(root, [(item, decision, witness)])
            self.assertEqual(listen.sample([decision], [item], root, 1, SEED), [])


class CarrierGateTest(unittest.TestCase):
    def test_asr_name_errors_are_excluded_and_limit_is_inclusive(self):
        before, after = listen.CARRIERS["place"]
        exact = score(before, "Coeur d’Alene", after, before + "Cord Elaine" + after)
        self.assertFalse(exact["name"]["match"])
        self.assertTrue(exact["pass"])
        self.assertEqual(exact["carrier_words"], 10)
        self.assertEqual(exact["wer"], 0)
        one = score(before, "Coeur d’Alene", after, "Follow those signs for Cord Elaine" + after)
        self.assertEqual(one["wer"], 0.1)
        self.assertTrue(one["pass"])
        two = score(before, "Coeur d’Alene", after, "Follow those signs for Cord Elaine and stay in the left lane")
        self.assertEqual(two["wer"], 0.2)
        self.assertFalse(two["pass"])

    def test_name_alignment_and_carrier_insertions_and_deletions(self):
        before, after = listen.CARRIERS["road"]
        result = score(before, "Rue du Port", after, "Turn fast right on to rue-du-port and stay in the lane ahead")
        self.assertTrue(result["name"]["match"])
        self.assertEqual(result["insertions"], 1)
        self.assertEqual(result["deletions"], 1)
        self.assertFalse(result["pass"])
        missing = score(before, "Rue du Port", after, before + after)
        self.assertEqual(missing["wer"], 0)
        self.assertEqual(missing["name"]["recognized"], "")

    def test_gate_records_a_render_rejection_and_missing_transcripts_fail(self):
        row = {"sample_id": "01", "before": "Turn right onto ", "name": "Elm Road",
               "after": " and stay in the right lane ahead."}
        rendered = [{"id": "01", "voice": "joe", "arm": arm} for arm in listen.ARMS]
        rendered.append({"id": "01", "voice": "kokoro", "error": "Unsupported Kokoro tokens"})
        transcripts = [entry | {"transcript": row["before"] + row["name"] + row["after"]}
                       for entry in rendered if "arm" in entry]
        scored = listen.collect_gate([row], rendered, transcripts)
        self.assertEqual(sum(result["pass"] for result in scored), 2)
        self.assertEqual(sum("render_error" in result for result in scored), 2)
        with self.assertRaises(KeyError):
            listen.collect_gate([row], rendered, transcripts[:1])

    def test_failed_comparison_is_removed_and_successful_page_is_blind(self):
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp)
            evidence = output / "Evidence"
            evidence.mkdir()
            staging = evidence / "stage"
            staging.mkdir()
            good, good_decision, _ = example("Rue A & B", "fr", "road", path="published")
            bad, bad_decision, _ = example("Calle Fallida", "es", "road")
            selected = listen.sample([good_decision, bad_decision], [good, bad], None, 1, SEED)
            listen.build_clip_plan(selected, SEED, staging)
            gate = []
            for row in selected:
                for voice, paths in row["clips"].items():
                    for arm, filename in paths.items():
                        Path(filename).write_bytes(b"wav fixture")
                        fail = row["name"] == "Calle Fallida" and voice == "kokoro" and arm == "candidate"
                        gate.append({"id": row["sample_id"], "voice": voice, "arm": arm, "pass": not fail, "wer": 0.2 if fail else 0})
            result = listen.finish(output, selected, gate, SEED, 1)
            self.assertFalse(result["language_sample_complete"])
            self.assertEqual(result["on_page"], {"es": 1, "fr": 1})
            self.assertEqual(result["both_voices_passed"], {"fr": 1})
            self.assertEqual(len(list((output / "Audio").glob("*.wav"))), 6)
            self.assertEqual(len(list((evidence / "rejected-audio").glob("*.wav"))), 2)
            page = (output / "Listen.html").read_text()
            self.assertIn("Rue A &amp; B", page)
            bad_id, = [row["sample_id"] for row in selected if row["name"] == bad["label"]]
            self.assertIn(f"Audio/{bad_id}-joe-a.wav", page)
            self.assertNotIn(f"Audio/{bad_id}-kokoro", page)
            for value in ("published", "candidate", "baseline", "answer-key"):
                self.assertNotIn(value, page)
            keys = {row["name"]: row for row in json.loads((evidence / "answer-key.json").read_text())["samples"]}
            key = keys[good["label"]]
            self.assertEqual(list(keys[bad["label"]]["voices"]), ["joe"])
            self.assertEqual(set(key["voices"]["joe"].values()), {"baseline", "candidate"})
            held, = json.loads((evidence / "held.json").read_text())
            self.assertEqual(held["failed_clips"][0]["voice"], "kokoro")
