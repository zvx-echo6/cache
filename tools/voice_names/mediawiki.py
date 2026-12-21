#!/usr/bin/env python3
"""Collect revision-bound place readings for one immutable NA feed."""

import argparse
import email.utils
import fcntl
import gzip
import hashlib
import os
import pathlib
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from datetime import timezone

from batch import NoRedirect, digest, strict_json
from corroboration import WIKI_HOSTS, wiki_reference
from na_feed import NA_FEED_NAME
from prepare_idaho import name_key
from published import LICENCE
from spend import Stop, encode
from wiki_pronunciation import IPAC_PATH, LANGUAGES, wikipedia_reading, wiktionary_reading

USER_AGENT = "CacheResearch/1.0 (offline navigation app pronunciation study)"
MAX_TITLES = 50
MAX_REPLY_BYTES = 32 * 1024 * 1024
MAX_RETRY_SECONDS = 60 * 60
MAX_BACKOFF_SECONDS = 180
RETRYABLE_API_ERRORS = {"cirrussearch-too-busy-error", "maxlag", "ratelimited", "readonly"}
SEARCH_CACHE_VERSION = 2


def retry_after(header, now):
    if not header:
        return 0
    if header.isdecimal():
        return int(header)
    try:
        instant = email.utils.parsedate_to_datetime(header)
        if instant.tzinfo is None:
            instant = instant.replace(tzinfo=timezone.utc)
        return max(0, instant.timestamp() - now)
    except (ValueError, TypeError, OverflowError):
        return 0


class ActionAPI:
    """Only the two English Wikimedia Action API endpoints or a fixture port."""

    def __init__(self, loopback_port=None, *, clock=time.monotonic, wall=time.time, sleep=time.sleep):
        self.loopback_port = loopback_port
        self.clock = clock
        self.wall = wall
        self.sleep = sleep
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
        self.next_request = self.clock() + 1

    def query(self, source, **parameters):
        host = WIKI_HOSTS[source]
        route = f"https://{host}/w/api.php" if self.loopback_port is None else (
            f"http://127.0.0.1:{self.loopback_port}/{source}/w/api.php"
        )
        # POST works for read-only Action API requests and keeps long lists of
        # Unicode titles out of the URL. Requests carry no cookies or credentials.
        body = urllib.parse.urlencode(parameters | {
            "action": "query", "format": "json", "formatversion": 2, "maxlag": 5,
        }).encode()
        request = urllib.request.Request(route, data=body, headers={
            "User-Agent": USER_AGENT, "Accept": "application/json",
            "Content-Type": "application/x-www-form-urlencoded", "Promise-Non-Write-API-Action": "true",
        })
        first_failure = None
        attempt = 0
        while True:
            if first_failure is not None and self.clock() - first_failure >= MAX_RETRY_SECONDS:
                raise Stop(f"{host} Action API stopped after over an hour of consecutive retryable failures.")
            self.sleep(max(0, self.next_request - self.clock()))
            try:
                try:
                    response = self.opener.open(request, timeout=35)
                except urllib.error.HTTPError as error:
                    response = error
                with response:
                    status = response.code
                    delay = retry_after(response.headers.get("Retry-After"), self.wall())
                    payload = response.read(MAX_REPLY_BYTES + 1)
            except (OSError, TimeoutError):
                raise Stop(f"{host} Action API is unreachable.") from None
            finally:
                self.next_request = self.clock() + 1
            if len(payload) > MAX_REPLY_BYTES:
                raise Stop(f"{host} returned an oversized Action API response.")
            try:
                data = strict_json(payload)
            except (ValueError, UnicodeError, RecursionError):
                data = None
            api_error = (data.get("error") or {}).get("code") if isinstance(data, dict) else None
            if status == 200 and not api_error and isinstance(data, dict) and "query" in data:
                return data
            if (status in (429, 500, 502, 503, 504) or api_error in RETRYABLE_API_ERRORS
                    or status == 200 and delay > 0):
                now = self.clock()
                if first_failure is None:
                    first_failure = now
                elapsed = now - first_failure
                if elapsed >= MAX_RETRY_SECONDS:
                    raise Stop(f"{host} Action API stopped after over an hour of consecutive retryable failures.")
                backoff = min(MAX_BACKOFF_SECONDS, 2 ** min(attempt, 8))
                wait = max(delay, backoff)
                wait = min(wait, max(0, MAX_RETRY_SECONDS - elapsed))
                code = api_error or f"http-{status}"
                timestamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(self.wall()))
                print(f"{timestamp} MediaWiki backoff error={code} delay={wait}s", file=sys.stderr, flush=True)
                self.next_request = max(self.next_request, now + wait)
                attempt += 1
                continue
            raise Stop(f"{host} Action API stopped (HTTP {status}, error {api_error or 'none'}).")


def atomic_json(path, value):
    temporary = path.with_name(path.name + ".tmp")
    with temporary.open("w", encoding="utf-8") as output:
        output.write(encode(value) + "\n")
        output.flush()
        # Cache and checkpoint files are interchangeable on resume only when
        # complete. Keep partial writes under the temporary name.
        os.fsync(output.fileno())
    temporary.replace(path)
    directory = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


def read_json(path):
    return strict_json(path.read_bytes())


class RevisionCache:
    def __init__(self, path, api):
        self.path = path
        self.api = api
        for directory in ("titles", "revisions", "search", "regions"):
            (path / directory).mkdir(parents=True, exist_ok=True)

    def revision_path(self, source, revision):
        if type(revision) is not int or revision <= 0:
            raise Stop("MediaWiki returned an invalid revision ID.")
        return self.path / "revisions" / f"{source}-{revision}.json"

    def titles(self, source, titles):
        requested = dict.fromkeys(titles)
        indexes = {
            title: self.path / "titles" / (digest(encode([source, title]).encode()) + ".json")
            for title in requested
        }
        missing = [title for title in requested if not indexes[title].is_file()]
        for start in range(0, len(missing), MAX_TITLES):
            group = missing[start:start + MAX_TITLES]
            self.fetch_titles(source, group, indexes)
        result = {}
        for title, index in indexes.items():
            lookup = read_json(index)
            if lookup is not None:
                revision = self.revision_path(source, lookup["revision_id"])
                page = read_json(revision)
                if page["revision_id"] != lookup["revision_id"]:
                    raise Stop("Cached MediaWiki page does not match its indexed revision.")
                result[title] = page | {"section_redirect": lookup["section_redirect"]}
        return result

    def fetch_titles(self, source, titles, indexes):
        options = {
            "titles": "|".join(titles), "redirects": 1, "prop": "revisions|pageprops",
            "rvprop": "ids|content", "rvslots": "main", "ppprop": "disambiguation",
        }
        if source == "wikipedia":
            options.update(prop="revisions|pageprops|coordinates", rvsection=0,
                           coprimary="primary", coprop="country|region", colimit=MAX_TITLES)
        mapping, pages, continuation = {}, {}, {}
        cursors = set()
        while True:
            answer = self.api.query(source, **(options | continuation))
            query = answer["query"]
            mapping.update((row["from"], (row["to"], False)) for row in query.get("normalized", ()))
            mapping.update((row["from"], (row["to"], "tofragment" in row))
                           for row in query.get("redirects", ()))
            for page in query["pages"]:
                current = pages.setdefault(page["title"], {})
                coordinates = current.get("coordinates", [])
                current.update(page)
                current["coordinates"] = coordinates + [
                    coordinate for coordinate in page.get("coordinates", ()) if coordinate not in coordinates
                ]
            continuation = answer.get("continue")
            if not continuation:
                break
            cursor = encode(continuation)
            if cursor in cursors or options.keys() & continuation.keys():
                raise Stop("MediaWiki returned an invalid title-batch continuation.")
            cursors.add(cursor)
        for title in titles:
            resolved = title
            fragment = False
            seen = set()
            while resolved in mapping:
                if resolved in seen:
                    raise Stop("MediaWiki returned a cyclic title redirect.")
                seen.add(resolved)
                resolved, redirected_to_fragment = mapping[resolved]
                fragment |= redirected_to_fragment
            lookup = None
            page = pages.get(resolved)
            if (page is not None and page.get("ns", 0) == 0 and page.get("revisions")
                    and not ({"missing", "invalid"} & page.keys())):
                revision, = page["revisions"]
                content = revision.get("slots", {}).get("main", {}).get("content")
                if isinstance(content, str):
                    lookup = self.save_revision(source, page, revision["revid"], content, fragment)
            atomic_json(indexes[title], lookup)

    def save_revision(self, source, page, revision_id, content, fragment):
        revision_path = self.revision_path(source, revision_id)
        saved = {
            "title": page["title"], "revision_id": revision_id, "wikitext": content,
            "coordinates": page.get("coordinates", ()),
            "disambiguation": "disambiguation" in page.get("pageprops", {}),
        }
        if revision_path.exists():
            if read_json(revision_path)["wikitext"] != content:
                raise Stop("Cached MediaWiki revision does not match its source text.")
        else:
            atomic_json(revision_path, saved)
        return {"revision_id": revision_id, "section_redirect": fragment}

    def search(self, name, area):
        key = digest(encode([SEARCH_CACHE_VERSION, name, area]).encode())
        path = self.path / "search" / f"{key}.json"
        if not path.exists():
            escaped = [part.replace("\\", "\\\\").replace('"', '\\"') for part in (name, area)]
            terms = " ".join(f'"{part}"' for part in escaped)
            # CirrusSearch rejects srwhat=title. Validate the default search hits as usual.
            answer = self.api.query("wikipedia", list="search", srnamespace=0,
                                    srlimit=10, srprop="", srsearch=terms)
            hits = [row["title"] for row in answer["query"]["search"] if row.get("ns", 0) == 0]
            atomic_json(path, hits)
        return read_json(path)


@dataclass(frozen=True)
class Place:
    item_id: str
    key: str
    title: str
    region: str
    admin: tuple[str, ...]
    cells: frozenset[int]
    languages: frozenset[str]
    other_areas: frozenset[str] = frozenset()


def hashed_file(path):
    with path.open("rb") as incoming:
        return hashlib.file_digest(incoming, "sha256").hexdigest()


def region_places(path, items, region, admin, other_areas):
    matches = {}
    with gzip.open(path, "rt", encoding="utf-8") as incoming:
        for line in incoming:
            witness = strict_json(line)
            if witness["kind"] != "place" or witness.get("scope") != "place":
                continue
            for name in witness["items"]:
                if name["unit"] != "phrase" or name["key"] != witness["label_key"]:
                    continue
                item = items.get(name["key"])
                if item is None or region not in item.get("regions", ()):
                    continue
                slot_cells = {cell for cell, scope in item["coverage"] if scope == "place"}
                cells = slot_cells.intersection(witness["cells"])
                if not cells:
                    continue
                known = name.get("language_evidence", {})
                country = admin[0]
                flags = set(item.get("language_by_country", {}).get(country, ())) | set(known)
                current = matches.setdefault(item["id"], (item, set(), set()))
                current[1].update(cells)
                current[2].update(set(LANGUAGES).intersection(flags))
    return [
        Place(item_id, item["key"], item["target"].replace("’", "'"), region,
              tuple(admin), frozenset(cells), frozenset(flags or {"en"}), other_areas)
        for item_id, (item, cells, flags) in sorted(matches.items())
        if item["target"].strip() and "|" not in item["target"]
    ]


def record_for(place, source, page, cells, variants, scope):
    record = {
        "id": place.item_id, "key": place.key, "source": source, "page_title": page["title"],
        "revision_id": page["revision_id"], "licence": LICENCE,
        "coverage": [[cell, "place"] for cell in sorted(cells)],
        "place_region": place.region, "place_admin": list(place.admin),
        "source_scope": scope, "variants": variants,
    }
    return record | wiki_reference(record)


def collect_region(cache, places):
    candidates = {
        place: (f"{place.title}, {place.admin[-1]}", f"{place.title} ({place.admin[-1]})")
        for place in places
    }
    records = []
    resolved = set()
    with_readings = set()

    def wikipedia(titles_by_place):
        pages = cache.titles("wikipedia", (title for titles in titles_by_place.values() for title in titles))
        for place, titles in titles_by_place.items():
            seen = set()
            for title in titles:
                page = pages.get(title)
                if not page or page["revision_id"] in seen:
                    continue
                identity = wikipedia_reading(place, page)
                if identity is None:
                    continue
                seen.add(page["revision_id"])
                resolved.add(place)
                cell, variants = identity
                if variants:
                    records.append(record_for(
                        place, "wikipedia", page, [cell], variants,
                        "matching place subject, administrative area and witnessed coordinate cell",
                    ))
                    with_readings.add(place)

    wikipedia(candidates)
    wikipedia({place: (place.title,) for place in places if place not in resolved})
    wikipedia({
        place: tuple(cache.search(place.title, place.admin[-1]))
        for place in places if place not in resolved
    })
    # Entry pronunciations do not have coordinates. Require the exact regional
    # place sense and a single witnessed device cell for this name in the region.
    needs_wiktionary = [place for place in places if place not in with_readings and len(place.cells) == 1]
    entries = cache.titles("wiktionary", (place.title for place in needs_wiktionary))
    for place in needs_wiktionary:
        page = entries.get(place.title)
        variants = wiktionary_reading(place, page) if page else []
        if variants:
            records.append(record_for(
                place, "wiktionary", page, place.cells, variants,
                "exact place sense in the matching language and regional witness cell",
            ))
    return records


def collect_feed(items_path, manifest_path, cache, output):
    if items_path.name != NA_FEED_NAME:
        raise Stop(f"MediaWiki collection requires the North America feed named {NA_FEED_NAME}.")
    raw = items_path.read_bytes()
    feed_hash = digest(raw)
    manifest = read_json(manifest_path)
    if manifest["items"] != {"path": NA_FEED_NAME, "bytes": len(raw), "sha256": feed_hash}:
        raise Stop("NA witness manifest belongs to a different feed.")
    if not manifest.get("ready"):
        raise Stop("NA witness manifest is not finalized.")
    items = {row["key"]: row for row in strict_json(raw) if row["unit"] == "phrase"}
    root = manifest_path.resolve().parent
    sources = [pathlib.Path(__file__), IPAC_PATH, IPAC_PATH.with_name("wiki_pronunciation.py")]
    source_hashes = {path.name: hashed_file(path) for path in sources}
    areas = {witness["admin"][-1] for witness in manifest["witnesses"].values()}
    records = []
    for region, witness in sorted(manifest["witnesses"].items()):
        if not re.fullmatch(r"[a-z0-9-]+", region):
            raise Stop("Invalid NA regional checkpoint name.")
        path = (root / witness["path"]).resolve()
        if path == output.resolve():
            raise Stop("MediaWiki output cannot overwrite a regional place witness.")
        if not path.is_relative_to(root) or hashed_file(path) != witness["sha256"]:
            raise Stop(f"NA place witnesses failed their source check for {region}.")
        binding = {"items_sha256": feed_hash, "witness": witness, "sources": source_hashes}
        checkpoint = cache.path / "regions" / (region + ".json")
        if checkpoint.exists():
            result = read_json(checkpoint)
            if result["binding"] != binding:
                raise Stop(f"Saved MediaWiki checkpoint has a different source for {region}.")
        else:
            places = region_places(path, items, region, witness["admin"],
                                   frozenset(areas - {witness["admin"][-1]}))
            region_records = collect_region(cache, places)
            result = {"binding": binding, "places": len(places), "records": region_records}
            atomic_json(checkpoint, result)
        records.extend(result["records"])
        print(f"{region}: {result['places']} place items, {len(result['records'])} published records.", flush=True)
    atomic_json(output, {"items_sha256": feed_hash, "ledger_sha256": None, "records": records})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--na-feed", "--items", dest="items", required=True, type=pathlib.Path)
    parser.add_argument("--manifest", required=True, type=pathlib.Path)
    parser.add_argument("--cache", required=True, type=pathlib.Path)
    parser.add_argument("--out", required=True, type=pathlib.Path)
    parser.add_argument("--loopback-port", type=int, help="offline fixtures on 127.0.0.1")
    args = parser.parse_args()
    if args.loopback_port is not None and not 1 <= args.loopback_port <= 65535:
        parser.error("loopback port must be 1..65535")
    try:
        if args.out.resolve() in (args.items.resolve(), args.manifest.resolve()):
            raise Stop("MediaWiki output needs a separate path.")
        args.cache.mkdir(parents=True, exist_ok=True)
        with (args.cache / ".lock").open("a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise Stop("Another MediaWiki collector owns this cache.") from None
            cache = RevisionCache(args.cache, ActionAPI(args.loopback_port))
            collect_feed(args.items, args.manifest, cache, args.out)
        return 0
    except Stop as error:
        print(error, file=sys.stderr)
        return error.code
    except (OSError, ValueError, TypeError, KeyError, RecursionError):
        print("Could not read, verify or save the MediaWiki input or response.", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
