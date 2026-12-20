import gzip
import json
import sqlite3
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from urllib.request import Request

from generate import live_items
from prepare_na import (
    SCHEMA, binding, context_region, eligible_stratum, final_feed, index_region,
    json_lines, language_evidence, make_item, select,
)
from prepare_na_regions import MEXICO_ALIAS, MEXICO_CURRENT, OfficialRedirects, Pause, check_disk


def record(osm_id, kind="road", osm_type="way", cell=1, tag_key="", tag_value=""):
    return {
        "id": osm_id, "osm_type": osm_type, "kind": kind, "version": 2,
        "label_key": "river view", "label": "River View", "cells": [cell],
        "tag_key": tag_key, "tag_value": tag_value,
    }


def write_gzip(path, rows):
    with gzip.open(path, "wt", encoding="utf-8") as stream:
        for row in rows:
            stream.write(json.dumps(row) + "\n")


class UnionTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name)
        self.db = sqlite3.connect(self.root / "union.sqlite")
        self.addCleanup(self.db.close)
        self.db.executescript(SCHEMA)
        self.guard = patch("prepare_na.headroom")
        self.guard.start()
        self.addCleanup(self.guard.stop)

    def add_region(self, index, code, country, records, tags=()):
        directory = self.root / code
        directory.mkdir()
        write_gzip(directory / "records.jsonl.gz", records)
        write_gzip(directory / "tags.jsonl.gz", tags)
        source = {"region": code, "country": country, "slug": code.split("-", 1)[1]}
        index_region(self.db, index, source, directory, self.root)
        return source

    def test_overlap_deduplicates_before_threshold_and_preserves_kind(self):
        rows = [record(n) for n in range(24)]
        texas = self.add_region(0, "us-texas", "US", rows)
        self.add_region(1, "us-new-mexico", "US", [record(0, cell=2), record(1)])
        selected, counts = select(self.db)
        self.assertEqual(selected, {})
        self.assertEqual(counts["North America"], {"word/5–24": 2, "phrase/5–24": 1})
        self.add_region(2, "ca-quebec", "Canada", [record(0, "place", "node")])
        selected, counts = select(self.db)
        self.assertEqual(len(selected), 3)
        self.assertEqual(selected[1, "river view"], {"North America": (25, "locality/25+")})
        self.assertEqual(counts["US"]["phrase/5–24"], 1)
        self.assertEqual(counts["Canada"]["locality/1–4"], 1)
        index_region(self.db, 0, texas, self.root / "us-texas", self.root)
        self.assertEqual(selected, select(self.db)[0])
        with self.assertRaisesRegex(ValueError, "source changed"):
            index_region(self.db, 0, dict(texas, slug="another"), self.root / "us-texas", self.root)

    def test_witnesses_keep_distinct_regions_labels_scopes_and_osm_tags(self):
        texas = self.add_region(0, "us-texas", "US", [record(n) for n in range(25)])
        tag = {"osm_type": "way", "id": 0, "version": 2,
               "tags": {"name:es": "River View", "name:fr": "Rivière", "is_in:province": "Québec"}}
        mexico = self.add_region(
            1, "mx-mexico", "Mexico",
            [record(0, cell=9), record(0, "place", "node", 9),
             record(0, "place", "node", 9, "name:pronunciation", "/ɹˈɪvɚ/")],
            [tag],
        )
        selected, _ = select(self.db)
        for index, source in enumerate((texas, mexico)):
            context_region(self.db, index, source, self.root / source["region"], selected,
                           self.root, self.root, "same-selection")
        sources = {0: texas, 1: mexico}
        pair = (1, "river view")
        item = make_item(self.db, pair, selected[pair], sources, set("ɹˈɪvɚ"))
        self.assertEqual(item["frequency"], 26)
        self.assertEqual(item["coverage"], [(1, "road"), (9, "place"), (9, "road")])
        self.assertEqual(item["admin"], ["US", "Texas", "Mexico"])
        self.assertEqual(item["language_by_country"], {"Mexico": ["es", "fr"]})
        self.assertEqual(item["map_coverage"], [(9, "place")])
        self.assertEqual(item["map_ipa"], "ɹˈɪvɚ")
        held = make_item(self.db, pair, selected[pair], sources, set("ɹˈɪv"))
        self.assertTrue(held["map_conflict"])
        self.assertNotIn("map_ipa", held)
        witnesses = list(json_lines(self.root / "mx-mexico.jsonl.gz"))
        self.assertEqual(len(witnesses), 3)
        self.assertEqual(witnesses[0]["tags"], tag["tags"])
        self.assertEqual(witnesses[0]["items"][0]["language_evidence"],
                         {"es": ["region", "name:es"], "fr": ["is_in:province"]})
        original = binding(self.root / "mx-mexico.jsonl.gz")
        context_region(self.db, 1, mexico, self.root / "mx-mexico", selected,
                       self.root, self.root, "same-selection")
        self.assertEqual(binding(self.root / "mx-mexico.jsonl.gz"), original)

    def test_idaho_strata_selection_rules(self):
        self.assertEqual(eligible_stratum("phrase", "montreal", 25, False), None)
        self.assertEqual(eligible_stratum("phrase", "montreal", 1, True), "locality/1–4")
        self.assertEqual(eligible_stratum("phrase", "river view", 1, False), None)
        self.assertEqual(eligible_stratum("phrase", "river view", 2, False), "phrase/1–4")
        self.assertEqual(eligible_stratum("word", "river", 5, True), "word/5–24")
        self.assertEqual(eligible_stratum("word", "river", 25, True), "word/25+")

    def test_language_flags_use_only_matching_tags_and_geography(self):
        self.assertEqual(language_evidence(1, "peña", {}, "us-texas"), {})
        self.assertEqual(language_evidence(1, "pena", {"name:es": "Peña"}, "us-texas"), {})
        self.assertEqual(language_evidence(0, "peña", {"name:es": "La Pen\u0303a"}, "us-texas"),
                         {"es": ["name:es"]})
        self.assertEqual(language_evidence(1, "montreal", {"is_in:country": "Canada"}, "ca-alberta"), {})
        self.assertEqual(language_evidence(1, "montreal", {"is_in": "Canada; Quebec"}, "ca-alberta"),
                         {"fr": ["is_in"]})
        self.assertEqual(language_evidence(1, "new york", {"name:fr": "New York"}, "mx-mexico"),
                         {"es": ["region"], "fr": ["name:fr"]})

    def test_final_feed_pairs_reading_and_validates_live_contract(self):
        class Args:
            output = self.root
            phones = self.root / "readings.jsonl"
            joe = self.root / "joe.json"

        item = {
            "id": "id-one", "key": "river", "unit": "word", "label": "River",
            "target": "River", "admin": ["US"], "kind": "road", "frequency": 25, "coverage": [[1, "road"]],
        }
        example = {"id": "id-one", "target": "River"}
        for name, row in (("draft.jsonl", item), ("targets.jsonl", example)):
            (self.root / name).write_text(json.dumps(row) + "\n", encoding="utf-8")
        manifest = {
            "draft": binding(self.root / "draft.jsonl"), "targets": binding(self.root / "targets.jsonl"),
            "selected_25_plus": {"North America": {"word/25+": {"total": 1}}},
            "regions": [], "missing_regions": {"ca-yukon": "excluded"},
        }
        (self.root / "draft-manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
        proof = {
            "voice": "en_US-joe-medium", "targets": manifest["targets"],
            "config_sha256": "9b91a652090ffa8a49e36569afa9acc8ead2b3a22a950e8e6ca11914f3e85d56",
            "espeak_commit": "212928b394a96e8fd2096616bfd54e17845c48f6",
            "espeak_data": "064bc504821f5721",
        }
        example.update(phones=[["ɹ", "ˈ", "ɪ", "v", "ɚ"]], missing=[])

        def readings(row):
            Args.phones.write_text(json.dumps(row) + "\n", encoding="utf-8")
            Args.joe.write_text(json.dumps(dict(proof, readings=binding(Args.phones))), encoding="utf-8")

        readings(example)
        final_feed(Args)
        feed = self.root / "na-feed.json"
        items = feed.read_bytes()
        self.assertEqual(live_items(items)[0]["baseline"], "ɹˈɪvɚ")
        final = json.loads((self.root / "manifest.json").read_text())
        self.assertFalse(final["ready"])
        self.assertEqual(final["items"], binding(feed) | {"path": "na-feed.json"})
        self.assertFalse((self.root / "items.json").exists())
        readings(dict(example, id="foreign"))
        with self.assertRaisesRegex(ValueError, "does not match"):
            final_feed(Args)
        self.assertEqual(feed.read_bytes(), items)


class RegionalTests(unittest.TestCase):
    def test_only_same_region_dated_redirect_is_allowed(self):
        handler = OfficialRedirects()
        base = "https://download.geofabrik.de/north-america/us/idaho/idaho-"
        req = Request(base + "latest.osm.pbf")
        dated = base + "261219.osm.pbf"
        self.assertEqual(handler.redirect_request(req, None, 302, "", {}, dated).full_url, dated)
        with self.assertRaisesRegex(ValueError, "outside"):
            handler.redirect_request(req, None, 302, "", {}, dated.replace("idaho", "utah"))

    def test_official_mexico_alias_allows_the_provider_relocation(self):
        handler = OfficialRedirects()
        for suffix in ("", ".md5"):
            request = Request(MEXICO_ALIAS + suffix)
            relocated = MEXICO_CURRENT + suffix
            redirected = handler.redirect_request(request, None, 302, "", {}, relocated)
            self.assertEqual(redirected.full_url, relocated)
            dated = relocated.replace("latest", "261219")
            self.assertEqual(handler.redirect_request(redirected, None, 302, "", {}, dated).full_url, dated)
            with self.assertRaisesRegex(ValueError, "outside"):
                handler.redirect_request(request, None, 302, "", {}, relocated.replace("mexico/", "canada/"))

    @patch("prepare_na_regions.shutil.disk_usage")
    @patch("prepare_na_regions.subprocess.run")
    def test_disk_floor_pauses_before_start(self, run, disk_usage):
        run.return_value.stdout = "Avail Mounted on\n85899345920 /srv/build\n"
        disk_usage.return_value.free = 80 * 1024**3
        with self.assertRaisesRegex(Pause, "disk floor"):
            check_disk(Path("/srv/build"))
        self.assertEqual(run.call_args.args[0], ["df", "-B1", "--output=avail,target", "/srv/build"])


if __name__ == "__main__":
    unittest.main()
