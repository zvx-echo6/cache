#!/usr/bin/env python3
"""Checkpoint verified Geofabrik extracts and their OSM tags one region at a time."""

import argparse
import csv
import gzip
import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import time
from datetime import datetime
from pathlib import Path
from urllib.error import URLError
from urllib.parse import urlparse
from urllib.request import HTTPRedirectHandler, Request, build_opener

GIB = 1024**3
FLOOR = 80 * GIB
RESERVE = 256 * 1024**2
CHUNK = 1024**2
MISSING = {"ca-yukon": "Excluded from this run. The prior count could not obtain its official MD5 sidecar."}
MEXICO_ALIAS = "https://download.geofabrik.de/north-america/mexico-latest.osm.pbf"
MEXICO_CURRENT = "https://download.geofabrik.de/north-america/mexico/mexico-latest.osm.pbf"


class Pause(Exception):
    """This run can resume from the last completed region."""


def log(message):
    print(f"{datetime.now().astimezone().isoformat(timespec='seconds')} {message}", flush=True)


def official_url(url):
    return re.fullmatch(
        r"https://download\.geofabrik\.de/north-america/(?:[a-z-]+/)*[a-z-]+-latest\.osm\.pbf(?:\.md5)?",
        url,
    ) is not None


def region_list(path):
    with path.open(encoding="utf-8", newline="") as stream:
        rows = list(csv.reader(stream, delimiter="\t"))
    regions = {}
    for region, country, slug, url in rows:
        if (not re.fullmatch(r"[a-z]+-[a-z-]+", region)
                or country not in ("US", "Canada", "Mexico")
                or region in regions or not official_url(url)
                or not url.endswith(f"/{slug}-latest.osm.pbf")):
            raise ValueError(f"invalid region input: {region}, {country}, {url}")
        regions[region] = {"region": region, "country": country, "slug": slug, "url": url}
    return regions


def file_hash(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def checkpoint(directory, region):
    path = directory / "source.json"
    if not path.exists():
        return None
    source = json.loads(path.read_text(encoding="utf-8"))
    if any(source[key] != value for key, value in region.items()):
        raise ValueError(f"region input differs from checkpoint: {directory}")
    for name, binding in source["extracts"].items():
        if (directory / name).stat().st_size != binding["bytes"]:
            raise ValueError(f"extract size differs from checkpoint: {directory / name}")
    return source


class OfficialRedirects(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        aliases = [req.full_url]
        for suffix in ("", ".md5"):
            if req.full_url == MEXICO_ALIAS + suffix:
                # Geofabrik moved Mexico's latest alias into its own directory.
                aliases.append(MEXICO_CURRENT + suffix)
        # Geofabrik redirects the latest alias to the same region's dated snapshot.
        dated = [re.escape(url).replace(r"\-latest\.osm\.pbf", r"-[0-9]{6}\.osm\.pbf")
                 for url in aliases]
        if newurl not in aliases and not any(re.fullmatch(pattern, newurl) for pattern in dated):
            raise ValueError(f"download redirected outside the approved Geofabrik extracts: {newurl}")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def headroom(disk, required=0):
    available = shutil.disk_usage(disk).free
    if available <= FLOOR + RESERVE + required:
        raise Pause(f"disk floor: {available} bytes available; need more than {FLOOR + RESERVE + required}")
    return available


def check_disk(disk):
    result = subprocess.run(["df", "-B1", "--output=avail,target", str(disk)],
                            check=True, text=True, capture_output=True)
    size, mount = result.stdout.splitlines()[-1].split(maxsplit=1)
    log(f"df {disk}: {size} bytes available on {mount}; floor {FLOOR} bytes")
    return headroom(disk)


def download(url, directory, disk):
    opener = build_opener(OfficialRedirects())
    basename = Path(urlparse(url).path).name
    pbf = directory / basename
    with opener.open(Request(url + ".md5"), timeout=60) as response:
        sidecar = response.read(4096)
    (directory / "provider.md5").write_bytes(sidecar)
    match = re.fullmatch(rb"([0-9a-fA-F]{32}) [ *]([^\r\n]+)\r?\n?", sidecar)
    if match is None or match[2].decode("ascii") != basename:
        raise ValueError(f"unexpected Geofabrik MD5 sidecar: {url}")
    expected = match[1].decode("ascii").lower()
    md5 = hashlib.md5(usedforsecurity=False)
    sha = hashlib.sha256()
    with opener.open(Request(url), timeout=120) as response:
        resolved_url = response.geturl()
        last_modified = response.headers.get("Last-Modified")
        length = response.headers.get("Content-Length")
        if not last_modified or length is None or not length.isdecimal() or int(length) == 0:
            raise ValueError(f"missing Last-Modified or Content-Length on {url}")
        size = int(length)
        (directory / "pbf-headers.txt").write_text(str(response.headers), encoding="utf-8")
        # Leave room for the raw records and their compressed checkpoint alongside the PBF.
        headroom(disk, 3 * size)
        received = 0
        with pbf.open("wb") as stream:
            while chunk := response.read(CHUNK):
                received += len(chunk)
                if received > size:
                    raise ValueError(f"response exceeds Content-Length for {url}")
                headroom(disk, len(chunk))
                stream.write(chunk)
                md5.update(chunk)
                sha.update(chunk)
    if received != size or md5.hexdigest() != expected:
        raise ValueError(f"PBF size or MD5 verification failed: {url}")
    return pbf, dict(url=resolved_url, last_modified=last_modified, md5=expected,
                     sha256=sha.hexdigest(), bytes=size)


def compress(path, disk):
    target = path.with_suffix(path.suffix + ".gz")
    with path.open("rb") as raw, target.open("wb") as dest:
        with gzip.GzipFile(filename="", fileobj=dest, mode="wb", mtime=0, compresslevel=1) as zipped:
            while chunk := raw.read(CHUNK):
                headroom(disk, len(chunk))
                zipped.write(chunk)
    return target.name, {"bytes": target.stat().st_size, "sha256": file_hash(target)}


def extract(region, directory, disk, tools, stop_at):
    directory.mkdir(parents=True, exist_ok=True)
    if checkpoint(directory, region):
        log(f"{region['region']} already complete")
        return
    records = directory / "records.jsonl"
    counts = directory / "records.jsonl.counts.json"
    tags = directory / "tags.jsonl"
    # The source checkpoint is written last. Scratch from an interrupted region is disposable.
    pbf = directory / Path(urlparse(region["url"]).path).name
    scratch = (pbf, records, counts, tags, directory / "source.tmp")
    for path in scratch:
        path.unlink(missing_ok=True)
    try:
        for attempt in range(1, 4):
            if datetime.now().astimezone() >= stop_at:
                raise Pause("regional start cutoff reached")
            check_disk(disk)
            log(f"{region['region']} download attempt {attempt}")
            try:
                _, pbf_source = download(region["url"], directory, disk)
                break
            except (OSError, URLError, ValueError) as exc:
                pbf.unlink(missing_ok=True)
                log(f"{region['region']} download failed: {exc}")
                if attempt == 3:
                    raise
                time.sleep(15)
        log(f"{region['region']} verified {pbf_source['bytes']} bytes md5={pbf_source['md5']}")
        with (directory / "extract.log").open("w", encoding="utf-8") as output:
            subprocess.run([tools / "voice_names", "extract", pbf, "--out", records],
                           check=True, stdout=output, stderr=subprocess.STDOUT)
        with tags.open("wb") as output:
            subprocess.run([tools / "prepare_na_tags", pbf], check=True, stdout=output)
        pbf.unlink()
        log(f"{region['region']} extracted and removed PBF")
        artifacts = dict(compress(path, disk) for path in (records, tags))
        with counts.open(encoding="utf-8") as stream:
            summary = json.load(stream)
        summary = {key: summary[key] for key in (
            "records", "named_objects", "distinct_names", "distinct_words", "features", "unresolved_relations"
        )}
        source = dict(region, pbf=pbf_source, extracts=artifacts, extraction=summary)
        tmp = directory / "source.tmp"
        tmp.write_text(json.dumps(source, sort_keys=True, indent=2) + "\n", encoding="utf-8")
        tmp.replace(directory / "source.json")
    finally:
        for path in scratch:
            path.unlink(missing_ok=True)
    log(f"{region['region']} complete")


def stop(_signum, _frame):
    raise Pause("stop signal received")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("regions", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("tools", type=Path)
    parser.add_argument("--disk", type=Path, default=Path("/srv/build"))
    parser.add_argument("--stop-at", required=True, type=datetime.fromisoformat)
    parser.add_argument("--region", action="append")
    args = parser.parse_args()
    if args.stop_at.utcoffset() is None:
        parser.error("--stop-at requires a UTC offset")
    signal.signal(signal.SIGTERM, stop)
    regions = region_list(args.regions)
    selected = args.region or list(regions)
    try:
        for region in selected:
            if region in MISSING:
                log(f"{region} excluded: {MISSING[region]}")
                continue
            extract(regions[region], args.output / region, args.disk, args.tools, args.stop_at)
    except Pause as exc:
        log(f"paused: {exc}")
        return 75
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
