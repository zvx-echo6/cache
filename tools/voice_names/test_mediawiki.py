"""Recorded Idaho leads and Action API format fixtures served on loopback."""

import contextlib
import email.utils
import gzip
import io
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs

import published
from batch import digest, strict_json
from generate import PHONE
from mediawiki import ActionAPI, Place, RevisionCache, collect_feed, collect_region, hashed_file
from prepare_idaho import name_key
from spend import Stop, encode
from wiki_pronunciation import coordinate_cell

FIXTURES = strict_json(Path(__file__).with_name("idaho-mediawiki-fixture.json").read_bytes())
IDAHO = {page["title"]: page for page in FIXTURES["pages"]}
USER_AGENT = "CacheResearch/1.0 (offline navigation app pronunciation study)"


class Clock:
    elapsed = 0
    epoch = 1_820_000_000

    def wait(self, delay):
        self.elapsed += delay


class LoopbackWiki:
    def __init__(self, respond, clock):
        self.respond = respond
        self.clock = clock
        self.calls = []
        self.errors = []

    def __enter__(self):
        owner = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def do_POST(self):
                try:
                    assert self.path in ("/wikipedia/w/api.php", "/wiktionary/w/api.php")
                    assert self.headers["User-Agent"] == USER_AGENT
                    assert self.headers["Promise-Non-Write-API-Action"] == "true"
                    assert self.headers.get("Authorization") is None
                    body = self.rfile.read(int(self.headers["Content-Length"])).decode()
                    query = {key: values[0] for key, values in parse_qs(body, keep_blank_values=True).items()}
                    assert query["action"] == "query" and query["maxlag"] == "5"
                    assert query["format"] == "json" and query["formatversion"] == "2"
                    site = self.path.split("/")[1]
                    owner.calls.append((site, query, owner.clock.elapsed))
                    if site == "wikipedia" and query.get("list") == "search" and query.get("srwhat") == "title":
                        status, headers, document = 200, {}, {"error": {"code": "search-title-disabled"}}
                    else:
                        status, headers, document = owner.respond(site, query, len(owner.calls))
                except Exception as error:
                    owner.errors.append(repr(error))
                    status, headers, document = 400, {}, {"error": {"code": "fixture"}}
                self.send_response(status)
                for field, value in headers.items():
                    self.send_header(field, value)
                self.end_headers()
                self.wfile.write(encode(document).encode())

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()

    def api(self):
        return ActionAPI(self.server.server_address[1], clock=lambda: self.clock.elapsed,
                         wall=lambda: self.clock.epoch + self.clock.elapsed, sleep=self.clock.wait)


def response(pages=(), **metadata):
    return 200, {}, {"batchcomplete": True, "query": {"pages": list(pages), **metadata}}


def missing(title):
    return {"title": title, "ns": 0, "missing": True}


def page(title, text, revision, coordinates=()):
    return {
        "title": title, "ns": 0, "coordinates": list(coordinates),
        "revisions": [{"revid": revision, "slots": {"main": {"content": text}}}],
    }


def place(title, cell, region="us-idaho", admin=("US", "Idaho"), languages=("en",)):
    return Place(title, name_key(title), title.replace("’", "'"), region,
                 admin, frozenset({cell}), frozenset(languages), frozenset({"Utah", "New Mexico"}))


class MediaWikiTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.clock = Clock()

    def test_idaho_recorded_leads_and_wrong_place_rejections(self):
        places = [
            place("Coeur d’Alene", 49383), place("Boise", 47943), place("Weippe", 49024),
            place("Acequia", 47586), place("Ada", 47943),
            # Force a matching cell so the administrative mismatch must reject it.
            place("Amalga", coordinate_cell(41.87, -111.9)),
            place("Boise", 47944, region="wrong-cell"),
        ]

        def respond(site, query, _):
            if query.get("list") == "search":
                return response(search=[])
            pages, redirects = [], []
            for title in query["titles"].split("|"):
                if site != "wikipedia":
                    pages.append(missing(title))
                elif title in IDAHO:
                    pages.append(IDAHO[title])
                elif title == "Amalga":
                    redirects.append({"from": title, "to": "Amalga, Utah"})
                    pages.append(IDAHO["Amalga, Utah"])
                else:
                    pages.append(missing(title))
            return response(pages, redirects=redirects)

        with LoopbackWiki(respond, self.clock) as server:
            cache = RevisionCache(self.root, server.api())
            records = collect_region(cache, places)
            self.assertEqual(server.errors, [])
            self.assertEqual(len(records), 4)
            self.assertEqual({record["id"] for record in records}, {"Coeur d’Alene", "Boise", "Weippe", "Acequia"})
            self.assertTrue(all(one[2] + 1 <= two[2] for one, two in zip(server.calls, server.calls[1:])))
        by_id = {row["id"]: row for row in records}
        coeur, = by_id["Coeur d’Alene"]["variants"]
        self.assertEqual(coeur["transcription"], "ˌkɔːr dəˈleɪn")
        self.assertEqual(published.mapped_reading(coeur, PHONE | {" "})["mapped_ipa"], "ˌkɔːɹ dəˈleɪn")
        self.assertEqual(coeur["respelling_markup"], "{{respell|KOR|_|də|LAYN}}")
        self.assertIn("oldid=1390061412", by_id["Coeur d’Alene"]["revision_url"])
        self.assertTrue(by_id["Coeur d’Alene"]["history_url"].endswith("action=history"))
        self.assertEqual(by_id["Coeur d’Alene"]["licence"], "CC BY-SA 4.0")
        self.assertEqual([(r["transcription"], r["local"]) for r in by_id["Boise"]["variants"]],
                         [("ˈbɔɪsi", True), ("bɔɪzi", False)])
        self.assertEqual([r["transcription"] for r in by_id["Weippe"]["variants"]], ["ˈwiːaɪp", "wiˈaɪp"])
        acequia, = by_id["Acequia"]["variants"]
        self.assertEqual(acequia["transcription"], "ah-SEE-kwa")
        self.assertIn("reason", published.mapped_reading(acequia, PHONE | {" "}))

    def test_title_search_fallback_and_revision_key_reuse(self):
        weippe = IDAHO["Weippe, Idaho"]
        alias = "Weippe, Clearwater County, Idaho"

        def respond(site, query, _):
            if query.get("list") == "search":
                self.assertIn('"Weippe" "Idaho"', query["srsearch"])
                return response(search=[{"title": alias, "ns": 0}])
            links = [{"from": alias, "to": weippe["title"]}] if alias in query["titles"] else []
            titles = query["titles"].split("|")
            pages = [weippe if title == alias else missing(title) for title in titles]
            return response(pages, redirects=links)

        with LoopbackWiki(respond, self.clock) as server:
            cache = RevisionCache(self.root, server.api())
            record, = collect_region(cache, [place("Weippe", 49024)])
            self.assertEqual(record["revision_id"], 1382632633)
            calls = len(server.calls)
            record_again, = collect_region(RevisionCache(self.root, server.api()), [place("Weippe", 49024)])
            self.assertEqual(record, record_again)
            self.assertEqual(len(server.calls), calls)
            self.assertEqual(server.errors, [])
        revision, = (self.root / "revisions").iterdir()
        self.assertEqual(revision.name, "wikipedia-1382632633.json")

    def test_search_uses_supported_parameters_and_skips_legacy_cache(self):
        def respond(site, query, _):
            self.assertEqual(site, "wikipedia")
            self.assertEqual(query["srnamespace"], "0")
            self.assertEqual(query["srsearch"], '"Weippe" "Idaho"')
            self.assertNotIn("srwhat", query)
            return response(search=[{"title": "Weippe, Idaho", "ns": 0}])

        with LoopbackWiki(respond, self.clock) as server:
            api = server.api()
            with self.assertRaisesRegex(Stop, r"HTTP 200, error search-title-disabled"):
                api.query("wikipedia", list="search", srwhat="title", srsearch='"Weippe" "Idaho"')
            cache = RevisionCache(self.root, api)
            legacy_key = digest(encode(["Weippe", "Idaho"]).encode())
            legacy = self.root / "search" / f"{legacy_key}.json"
            legacy.write_text(encode(["Stale result"]), encoding="utf-8")
            self.assertEqual(cache.search("Weippe", "Idaho"), ["Weippe, Idaho"])
            self.assertEqual(cache.search("Weippe", "Idaho"), ["Weippe, Idaho"])
            self.assertEqual(len(server.calls), 2)
            self.assertEqual(server.errors, [])

    def test_cirrussearch_busy_backoff_recovers_after_more_than_five_attempts(self):
        def respond(_, query, number):
            if number <= 7:
                return 200, {}, {"error": {"code": "cirrussearch-too-busy-error"}}
            return response(search=[{"title": "Baie-Saint-Paul", "ns": 0}])

        errors = io.StringIO()
        with LoopbackWiki(respond, self.clock) as server, contextlib.redirect_stderr(errors):
            answer = server.api().query("wikipedia", list="search", srnamespace=0,
                                        srsearch='"Baie-Saint-Paul" "Québec"')
        self.assertEqual(answer["query"]["search"][0]["title"], "Baie-Saint-Paul")
        self.assertEqual(len(server.calls), 8)
        self.assertGreater(server.calls[-1][2], 120)
        lines = errors.getvalue().splitlines()
        self.assertEqual(len(lines), 7)
        self.assertTrue(all("error=cirrussearch-too-busy-error" in line and "delay=" in line for line in lines))
        self.assertEqual(server.errors, [])

    def test_sustained_retryable_failure_stops_after_one_hour_budget(self):
        def respond(_, __, ___):
            return 429, {}, {"error": {"code": "ratelimited"}}

        errors = io.StringIO()
        with LoopbackWiki(respond, self.clock) as server, contextlib.redirect_stderr(errors):
            with self.assertRaisesRegex(Stop, "over an hour of consecutive retryable failures"):
                server.api().query("wikipedia", list="search", srnamespace=0, srsearch='"Boise"')
        self.assertGreaterEqual(self.clock.elapsed, 3601)
        self.assertLess(self.clock.elapsed, 3603)
        self.assertGreater(len(server.calls), 20)
        self.assertTrue(all("error=ratelimited" in line for line in errors.getvalue().splitlines()))
        self.assertEqual(server.errors, [])

    def test_wiktionary_uses_only_exact_place_sense_in_own_language_section(self):
        quebec = place("Sainte-Rose", 47344, "ca-quebec", ("Canada", "Québec"), ("fr",))
        wiki = page("Sainte-Rose", """
==English==
===Pronunciation===
* {{IPA|en|/ɹoʊz/}}
===Proper noun===
# A village in France.
==French==
===Etymology 1===
====Pronunciation====
* {{IPA|fr|/sɛ̃t ʁoz/}}
====Proper noun====
# {{place|fr|municipality|p/Quebec|c/Canada}}
===Etymology 2===
====Pronunciation====
* {{IPA|fr|/sɑ̃t ʁoz/}}
====Proper noun====
# {{place|fr|village|c/France}}
""", 777)

        def respond(site, query, _):
            if query.get("list"):
                return response(search=[])
            titles = query["titles"].split("|")
            return response([wiki if site == "wiktionary" else missing(title) for title in titles])

        with LoopbackWiki(respond, self.clock) as server:
            cache = RevisionCache(self.root, server.api())
            record, = collect_region(cache, [quebec])
            self.assertEqual(record["source"], "wiktionary")
            self.assertEqual(record["place_region"], "ca-quebec")
            variant, = record["variants"]
            self.assertEqual(variant["transcription"], "sɛ̃t ʁoz")
            self.assertEqual(variant["language"], "fr")
            france = place("Sainte-Rose", 47344, "ca-ontario", ("Canada", "Ontario"), ("fr",))
            self.assertEqual(collect_region(cache, [france]), [])
            english = place("Sainte-Rose", 47344, "ca-quebec", ("Canada", "Québec"), ("en",))
            self.assertEqual(collect_region(cache, [english]), [])
            self.assertEqual(server.errors, [])

    def test_title_batch_limit_and_continuation(self):
        def respond(_, query, _number):
            titles = query["titles"].split("|")
            if len(titles) == 50 and "cocontinue" not in query:
                status, headers, result = response([missing(name) for name in titles[:25]])
                return status, headers, result | {"continue": {"continue": "||", "cocontinue": "25|0"}}
            return response([missing(name) for name in titles[-25:]])

        with LoopbackWiki(respond, self.clock) as server:
            cache = RevisionCache(self.root, server.api())
            self.assertEqual(cache.titles("wikipedia", [f"Title {n}" for n in range(51)]), {})
            self.assertEqual([len(query["titles"].split("|")) for _, query, _ in server.calls], [50, 50, 1])
            self.assertEqual(server.calls[1][1]["cocontinue"], "25|0")
            self.assertEqual(server.errors, [])
        self.assertEqual(len(list((self.root / "titles").iterdir())), 51)

    def test_maxlag_and_numeric_and_date_retry_after(self):
        def respond(_, query, number):
            if number == 1:
                return 429, {"Retry-After": "3"}, {"error": {"code": "ratelimited"}}
            if number == 2:
                after = email.utils.formatdate(self.clock.epoch + self.clock.elapsed + 7, usegmt=True)
                return 200, {"Retry-After": after}, {"error": {"code": "maxlag"}}
            return response([missing(query["titles"])])

        with LoopbackWiki(respond, self.clock) as server:
            cache = RevisionCache(self.root, server.api())
            self.assertEqual(cache.titles("wikipedia", ["Absent"]), {})
            self.assertEqual([at for _, _, at in server.calls], [1, 4, 11])
            self.assertEqual(server.errors, [])

    def test_regional_checkpoint_resumes_and_validates_witness_binding(self):
        feed = self.root / "na-feed.json"
        manifest = self.root / "manifest.json"
        output = self.root / "published.json"
        witness = self.root / "us-idaho.jsonl.gz"
        item = {
            "id": "id-boise", "unit": "phrase", "key": "boise", "target": "Boise",
            "regions": ["us-idaho"], "coverage": [[47943, "place"], [47944, "place"]],
        }
        data = encode([item]).encode()
        feed.write_bytes(data)
        with gzip.open(witness, "wt", encoding="utf-8") as stream:
            stream.write(encode({
                "kind": "place", "scope": "place", "label_key": "boise", "cells": [47943],
                "items": [{"unit": "phrase", "key": "boise"}],
            }) + "\n")
        manifest.write_text(encode({
            "items": {"path": "na-feed.json", "bytes": len(data), "sha256": digest(data)}, "ready": True,
            "witnesses": {"us-idaho": {
                "path": witness.name, "sha256": hashed_file(witness), "admin": ["US", "Idaho"],
            }},
        }), encoding="utf-8")

        def respond(_, query, _number):
            return response([IDAHO[title] if title in IDAHO else missing(title)
                             for title in query["titles"].split("|")])

        with LoopbackWiki(respond, self.clock) as server, contextlib.redirect_stdout(io.StringIO()):
            cache = RevisionCache(self.root / "cache", server.api())
            collect_feed(feed, manifest, cache, output)
            old = output.read_bytes()
            record, = strict_json(old)["records"]
            self.assertEqual(record["coverage"], [[47943, "place"]])
            calls = len(server.calls)
            collect_feed(feed, manifest, RevisionCache(cache.path, server.api()), output)
            self.assertEqual(output.read_bytes(), old)
            self.assertEqual(len(server.calls), calls)
            self.assertEqual(server.errors, [])
            witness.write_bytes(b"changed witness")
            with self.assertRaisesRegex(Stop, "source check"):
                collect_feed(feed, manifest, cache, output)
