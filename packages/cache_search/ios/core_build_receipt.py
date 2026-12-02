#!/usr/bin/env python3
"""Bind a prebuilt iOS core to its source content and explicit acceptance mode.

This is a build consistency receipt, not signing or full-checkout attestation.
Missing/mismatched receipts fail closed; this helper never builds or downloads.
"""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

TARGET = "aarch64-apple-ios"
KEY = "CACHE_INTERNAL_ACCEPTANCE"
IOS = "packages/cache_search/ios/"
LIBRARY = IOS + "native/libcache_search.a"
RECEIPT = IOS + "native/core-build-receipt.json"
EXPLICIT = {
    ".github/workflows/ios-testflight.yml",
    ".github/workflows/ios-testflight-regression.yml",
    ".github/workflows/ios-usb-diagnostic.yml",
    IOS + "build-core.sh", IOS + "cache_search.podspec",
    IOS + "core_build_receipt.py",
}
LOCK = "packages/cache_search/native/Cargo.lock"


def lock_content_sha(path):
    # The frozen source has these two adjacent cache_sync dependency names in
    # reverse Cargo order. Cargo rewrites them during the native build; the app
    # job starts from the original checkout. Canonicalize ONLY this known pair,
    # not the lockfile generally. Every pin/checksum/edge and all other bytes
    # remain part of the digest. The checkout itself is never rewritten here.
    content = path.read_bytes()
    before = (b'[[package]]\nname = "cache_sync"\nversion = "0.1.0"\n'
              b'dependencies = [\n "arc-swap",\n "anyhow",\n')
    after = before.replace(b' "arc-swap",\n "anyhow",\n',
                           b' "anyhow",\n "arc-swap",\n')
    if content.count(before) > 1:
        raise ValueError("ambiguous cache_sync lock package")
    return hashlib.sha256(content.replace(before, after, 1)).hexdigest()


def mode(value):
    if value not in ("true", "false"):
        raise ValueError("CACHE_INTERNAL_ACCEPTANCE must be exactly true or false")
    return "internal-acceptance" if value == "true" else "normal"


def sha(path):
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for part in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(part)
    return digest.hexdigest()


def source_digest(root):
    # Include relevant unstaged/new source too, but not ignored compiler output.
    result = subprocess.run(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard",
         "--", ".github/workflows/ios-testflight.yml", "packages/cache_search/native",
         "packages/cache_search/ios", "packages/valhalla"],
        cwd=root, check=True, capture_output=True,
    )
    selected = set(EXPLICIT)
    for raw in result.stdout.split(b"\0"):
        if not raw:
            continue
        name = raw.decode("utf-8")
        native = name.startswith("packages/cache_search/native/")
        if (name.startswith("packages/valhalla/") or
                name.startswith("packages/cache_search/native/zimx/") or
                (native and (name.endswith(".rs") or
                             Path(name).name in ("Cargo.toml", "Cargo.lock")))):
            selected.add(name)
    digest = hashlib.sha256()
    for name in sorted(selected):
        path = root / name
        if not path.is_file() or path.is_symlink():
            raise ValueError("core source input missing or symbolic: " + name)
        file_hash = lock_content_sha(path) if name == LOCK else sha(path)
        digest.update(name.encode("utf-8") + b"\0" + file_hash.encode("ascii") + b"\n")
    return digest.hexdigest()


def dart_mode(xcconfig):
    if not xcconfig.is_file():
        raise ValueError("Generated.xcconfig missing; run Flutter config-only with the intended define")
    rows = [line.split("=", 1)[1].strip() for line in xcconfig.read_text().splitlines()
            if line.startswith("DART_DEFINES=")]
    if len(rows) > 1:
        raise ValueError("duplicate DART_DEFINES in Generated.xcconfig")
    values = []
    for encoded in (rows[0].split(",") if rows and rows[0] else []):
        decoded = base64.b64decode(encoded, validate=True).decode("utf-8")
        if decoded.startswith(KEY + "="):
            values.append(decoded.split("=", 1)[1])
    if len(values) > 1:
        raise ValueError("duplicate acceptance define")
    return mode(values[0] if values else "false")


def expected(root, build_mode):
    library = root / LIBRARY
    if not library.is_file() or library.is_symlink() or library.stat().st_size == 0:
        raise ValueError("native core archive missing or invalid")
    return {
        "schema": 1, "mode": build_mode, "target": TARGET,
        "features": ["internal-acceptance"] if build_mode == "internal-acceptance" else [],
        "coreContentFormat": "sha256-known-cache-sync-order-v1",
        "coreContentSha256": source_digest(root),
        "librarySha256": sha(library),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("mode", "write", "verify"))
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[3])
    parser.add_argument("--mode", choices=("normal", "internal-acceptance"))
    parser.add_argument("--xcconfig", type=Path)
    args = parser.parse_args()
    build_mode = args.mode
    if args.xcconfig:
        configured = dart_mode(args.xcconfig)
        if build_mode is not None and configured != build_mode:
            raise ValueError("workflow and generated Dart acceptance modes disagree")
        build_mode = configured
    if build_mode is None:
        build_mode = mode(os.environ.get(KEY, "false"))
    if args.action == "mode":
        print(build_mode)
        return
    receipt = args.root / RECEIPT
    value = expected(args.root, build_mode)
    if args.action == "write":
        toolchain = subprocess.run(["rustc", "-vV"], check=True, capture_output=True, text=True).stdout
        if not toolchain.startswith("rustc ") or len(toolchain) > 4096:
            raise ValueError("invalid rustc identity")
        value["rustcVersionVerbose"] = toolchain
        temporary = receipt.with_suffix(".tmp")
        temporary.write_text(json.dumps(value, sort_keys=True, indent=2) + "\n")
        temporary.replace(receipt)
    else:
        if not receipt.is_file() or receipt.is_symlink() or receipt.stat().st_size > 16384:
            raise ValueError("native receipt missing or invalid")
        actual = json.loads(receipt.read_text())
        if not isinstance(actual, dict) or type(actual.get("schema")) is not int:
            raise ValueError("invalid receipt schema")
        toolchain = actual.pop("rustcVersionVerbose", None)
        if not isinstance(toolchain, str) or not toolchain.startswith("rustc ") or len(toolchain) > 4096:
            raise ValueError("missing/invalid build-time rustc identity")
        if actual != value:
            raise ValueError("prebuilt core mode/source/target/features/archive receipt mismatch")
    print("PASS: iOS core receipt " + build_mode + " " + TARGET)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        print("iOS core receipt ERROR: " + str(error) +
              ". Rebuild with build-core.sh in the intended mode; no automatic build/download attempted.",
              file=sys.stderr)
        sys.exit(1)
