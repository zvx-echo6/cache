#!/usr/bin/env python3
"""Prepare exact c6 test-only Mac reproduction and reject non-semantic RED results."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

BASELINE = "c6e90383083cff3dd1c1cb99152631cfca4ad6db"
TEST = "bluetooth_auto::macos::peripheral_write_tests::settled_listener_production_handoff_answers_same_subscription_hello_and_preserves_data"
NATIVE = Path("packages/cache_search/native")
MAC = NATIVE / "vendor/prns-ffi-0.3.8/src/bluetooth_auto/macos"
PATCH = Path("packages/cache_search/ios/tests/control-reconnect-c6-red.patch")


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def write_json(path, value):
    path.write_text(json.dumps(value, sort_keys=True, indent=2) + "\n")


def manifest(root):
    result = {}
    for path in sorted(root.rglob("*")):
        name = path.relative_to(root).as_posix()
        if path.is_symlink():
            result[name] = {"symlink": os.readlink(path)}
        elif path.is_file():
            result[name] = {"sha256": sha(path.read_bytes()), "bytes": path.stat().st_size}
    return result


def into_data(text):
    start = text.index("    fn into_data(self)")
    opening = text.index("{", start)
    depth = 0
    for end in range(opening, len(text)):
        depth += (text[end] == "{") - (text[end] == "}")
        if depth == 0:
            return text[start:end + 1]
    raise SystemExit("unterminated baseline into_data")


def prepare(repo, scratch, evidence):
    require(not scratch.exists(), "baseline scratch must be new")
    require(not scratch.is_relative_to(repo), "baseline scratch must be outside the checkout")
    scratch.mkdir(parents=True)
    evidence.mkdir(parents=True, exist_ok=True)
    commit = subprocess.check_output(["git", "-C", str(repo), "rev-parse", BASELINE + "^{commit}"], text=True).strip()
    require(commit == BASELINE, "baseline commit identity mismatch")
    archive = scratch / "c6-source.tar"
    subprocess.run(["git", "-C", str(repo), "archive", "--format=tar", "--output", str(archive), BASELINE], check=True)
    pristine, tested = scratch / "pristine", scratch / "tested"
    for root in (pristine, tested):
        root.mkdir()
        subprocess.run(["tar", "-xf", str(archive), "-C", str(root)], check=True)
    original = manifest(pristine)
    require(manifest(tested) == original, "baseline archives differ")
    patch = (repo / PATCH).read_bytes()
    (evidence / "test-only.patch").write_bytes(patch)
    subprocess.run(["git", "apply", "--check", str(repo / PATCH)], cwd=tested, check=True)
    subprocess.run(["git", "apply", str(repo / PATCH)], cwd=tested, check=True)
    patched = manifest(tested)
    changed = sorted(name for name in original.keys() | patched.keys() if original.get(name) != patched.get(name))
    require(changed == sorted((MAC / name).as_posix() for name in ("gatt_link.rs", "peripheral_write_tests.rs")), "baseline overlay changed unexpected files")
    original_handoff = into_data((pristine / MAC / "gatt_link.rs").read_text())
    require(into_data((tested / MAC / "gatt_link.rs").read_text()) == original_handoff, "c6 production handoff changed")
    require((tested / MAC / "peripheral_write.rs").read_bytes() == (pristine / MAC / "peripheral_write.rs").read_bytes(), "c6 production admission changed")
    write_json(evidence / "source-manifest.json", original)
    write_json(evidence / "test-overlay-manifest.json", patched)
    adaptation = subprocess.check_output([
        sys.executable, "-I", str(repo / "packages/cache_search/ios/prepare-prns-ffi-host-tests.py"),
        str(tested / NATIVE), str(pristine / NATIVE),
    ], text=True)
    write_json(evidence / "workspace-adaptation.json", json.loads(adaptation))
    require(manifest(pristine) == original, "pristine c6 source changed during adaptation")
    write_json(evidence / "source.json", {
        "testedSource": commit,
        "testedTree": subprocess.check_output(["git", "-C", str(repo), "rev-parse", BASELINE + "^{tree}"], text=True).strip(),
        "sourceArchiveSha256": sha(archive.read_bytes()),
        "sourceManifestSha256": sha((evidence / "source-manifest.json").read_bytes()),
        "patchSha256": sha(patch),
        "productionIntoDataSha256": sha(original_handoff.encode()),
        "productionIntoDataUnchanged": True,
        "productionAdmissionUnchanged": True,
        "sourceRootLockSha256": sha((pristine / NATIVE / "Cargo.lock").read_bytes()),
        "manifestComparisonSource": "pristine actual c6 archive, never candidate manifests or lock",
        "helperSha256": sha(Path(__file__).read_bytes()),
        "newTest": TEST,
    })


def verify_red(evidence, exit_code):
    log = (evidence / "test.log").read_text()
    source = json.loads((evidence / "source.json").read_text())
    checks = {
        "exactC6": source["testedSource"] == BASELINE,
        "cargoTestExit101": exit_code == 101,
        "testBinaryExecuted": "Running unittests" in log,
        "oneTestRan": re.search(r"^running 1 test$", log, re.M) is not None,
        "namedTestFailed": re.search(r"^test " + re.escape(TEST) + r" \.\.\. FAILED$", log, re.M) is not None,
        "oneActualFailure": re.search(r"^test result: FAILED\. 0 passed; 1 failed; 0 ignored;", log, re.M) is not None,
        "closedReceiverAssertion": "assertion `left == right` failed: settled CONTROL is Closed; expected Accepted" in log,
        "actualAdmissionRefused": re.search(r"^\s*left: Err\(InsufficientResources\)$", log, re.M) is not None,
        "expectedAdmissionAccepted": re.search(r"^\s*right: Ok\(\(\)\)$", log, re.M) is not None,
        "noCompilationFailure": "could not compile" not in log and re.search(r"error\[E\d+\]", log) is None,
    }
    write_json(evidence / "semantic-red.json", {
        "passed": all(checks.values()), "checks": checks, "cargoExit": exit_code,
        "logSha256": sha((evidence / "test.log").read_bytes()), "testedSource": source["testedSource"],
    })
    require(all(checks.values()), "c6 RED was not the required named Closed-versus-Accepted assertion: " + repr(checks))
    print("Exact c6 production handoff reproduced the named Closed-versus-Accepted regression.")


def verify_candidate(repo, prepared, evidence, target):
    require(not prepared.is_relative_to(repo), "candidate test copy must be outside checkout")
    require(target.name == "prns-ffi-host-tests-candidate", "candidate must use its isolated Cargo target")
    source = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()
    require(not subprocess.check_output(["git", "-C", str(repo), "diff", "HEAD", "--", str(NATIVE)]), "native checkout differs from source commit")
    paths = subprocess.check_output(["git", "-C", str(repo), "ls-files", "-z", "--", str(NATIVE)]).split(b"\0")
    files = {}
    for raw in paths:
        if not raw or not raw.endswith(b".rs"):
            continue
        name = raw.decode()
        original, copied = repo / name, prepared / name
        require(original.is_file() and not original.is_symlink(), "invalid checkout source: " + name)
        require(copied.is_file() and not copied.is_symlink(), "invalid prepared source: " + name)
        require(copied.read_bytes() == original.read_bytes(), "candidate Rust source mismatch: " + name)
        files[name] = sha(copied.read_bytes())
    require(bool(files), "candidate source inventory was empty")
    write_json(evidence, {
        "testedSource": source, "cargoTargetDir": str(target),
        "allPreparedRustSourcesMatchCheckout": True, "rustSourceHashes": files,
        "sourceRootLockSha256": sha((repo / NATIVE / "Cargo.lock").read_bytes()),
        "preparedRootLockSha256": sha((prepared / NATIVE / "Cargo.lock").read_bytes()),
    })


if __name__ == "__main__":
    require(len(sys.argv) >= 2, "expected prepare, verify-red or verify-candidate")
    if sys.argv[1] == "prepare" and len(sys.argv) == 5:
        prepare(*(Path(value).resolve() for value in sys.argv[2:]))
    elif sys.argv[1] == "verify-red" and len(sys.argv) == 4:
        verify_red(Path(sys.argv[2]).resolve(), int(sys.argv[3]))
    elif sys.argv[1] == "verify-candidate" and len(sys.argv) == 6:
        verify_candidate(*(Path(value).resolve() for value in sys.argv[2:]))
    else:
        raise SystemExit("usage: control-reconnect-baseline.py prepare <repo> <scratch> <evidence> | verify-red <evidence> <exit> | verify-candidate <repo> <prepared> <evidence> <target>")
