#!/usr/bin/env python3
"""Adapt only an isolated source copy so Cargo can run patched prns-ffi unit tests."""
import hashlib
import json
from pathlib import Path
import sys


def require(ok, message):
    if not ok:
        raise SystemExit(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


require(len(sys.argv) == 3, "usage: prepare-prns-ffi-host-tests.py <temporary-native> <source-native>")
native, primary = (Path(value).resolve() for value in sys.argv[1:])
require(native != primary and not native.is_relative_to(primary), "the host-test source must be outside the checkout")
workspace = native / "Cargo.toml"
ffi = native / "vendor/prns-ffi-0.3.8/Cargo.toml"
lock = native / "Cargo.lock"
primary_lock = primary / "Cargo.lock"
root_bytes, ffi_bytes, lock_bytes = workspace.read_bytes(), ffi.read_bytes(), lock.read_bytes()
require(lock_bytes == primary_lock.read_bytes(), "the temporary workspace must start with the exact source Cargo.lock")
require(root_bytes == (primary / "Cargo.toml").read_bytes(), "root manifest source mismatch")
require(ffi_bytes == (primary / "vendor/prns-ffi-0.3.8/Cargo.toml").read_bytes(), "FFI manifest source mismatch")
require(root_bytes.count(b"members = [") == 1, "expected one root workspace member list")
require(ffi_bytes.count(b"\n[workspace]\n") == 1, "expected one standalone FFI workspace header")

# A workspace member resolves its optional dependency edges for unit-test lock purposes.
# Keep every package version, source and checksum byte from the shipping root lock.
old_order = b'name = "cache_sync"\nversion = "0.1.0"\ndependencies = [\n "arc-swap",\n "anyhow",\n'
new_order = b'name = "cache_sync"\nversion = "0.1.0"\ndependencies = [\n "anyhow",\n "arc-swap",\n'
if lock_bytes.count(old_order) == 1:
    test_lock = lock_bytes.replace(old_order, new_order, 1)
else:
    require(lock_bytes.count(new_order) == 1, "unexpected cache_sync dependency ordering")
    test_lock = lock_bytes
prefix = b'name = "prns-ffi"\nversion = "0.3.8"\ndependencies = [\n "cfg-if",\n "dispatch2",\n "libc",\n'
require(test_lock.count(prefix) == 1, "unexpected prns-ffi dependency prefix")
require(test_lock.count(b'\nname = "log"\n') == 1, "the root lock must already pin log")
if not test_lock.count(prefix + b' "log",\n'):
    test_lock = test_lock.replace(prefix, prefix + b' "log",\n', 1)

workspace.write_bytes(root_bytes.replace(b"members = [", b'members = ["vendor/prns-ffi-0.3.8", ', 1))
ffi.write_bytes(ffi_bytes.replace(b"\n[workspace]\n", b"\n", 1))
lock.write_bytes(test_lock)
require(primary_lock.read_bytes() == lock_bytes, "the primary source lock changed")
print(json.dumps({
    "sourceRootLockSha256": digest(lock_bytes),
    "temporaryTestLockSha256": digest(test_lock),
    "temporaryWorkspaceManifestSha256": digest(workspace.read_bytes()),
    "temporaryFfiManifestSha256": digest(ffi.read_bytes()),
    "packageVersionSourceChecksumBytesPreserved": True,
    "temporaryOnly": True,
    "helperSha256": digest(Path(__file__).read_bytes()),
}))
