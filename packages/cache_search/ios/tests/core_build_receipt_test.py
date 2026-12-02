"""Offline helper/recipe fixtures. No Apple library is built or executed."""
import base64
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

IOS = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("receipt", IOS / "core_build_receipt.py")
receipt = importlib.util.module_from_spec(spec)
spec.loader.exec_module(receipt)


class ReceiptTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.ios = self.root / receipt.IOS
        (self.ios / "native").mkdir(parents=True)
        for name in ("build-core.sh", "cache_search.podspec", "core_build_receipt.py"):
            shutil.copyfile(IOS / name, self.ios / name)
        for name in ("ios-testflight.yml", "ios-testflight-regression.yml", "ios-usb-diagnostic.yml"):
            workflow = self.root / ".github/workflows" / name
            workflow.parent.mkdir(parents=True, exist_ok=True)
            workflow.write_text("fixture workflow\n")
        source = self.root / "packages/cache_search/native/cache_search/src/lib.rs"
        source.parent.mkdir(parents=True)
        source.write_text("// fixture source\n")
        subprocess.run(["git", "init", "-q", str(self.root)], check=True)
        self.library = self.root / receipt.LIBRARY
        self.library.write_bytes(b"fixture static archive, NOT a compiled Apple library")
        self.manifest = self.root / receipt.RECEIPT
        self.config = self.root / "app/ios/Flutter/Generated.xcconfig"
        self.config.parent.mkdir(parents=True)
        self.config.write_text("FLUTTER_ROOT=/fixture\n")
        self.fake_tools = self.root / "receipt-tools"
        self.fake_tools.mkdir()
        rustc = self.fake_tools / "rustc"
        rustc.write_text('#!/bin/sh\nprintf "rustc fixture\\nhost: fixture\\n"\n')
        rustc.chmod(0o755)

    def command(self, action, *args, success=True, environment=None):
        env = os.environ.copy()
        env.pop(receipt.KEY, None)
        env['PATH'] = str(self.fake_tools) + os.pathsep + env['PATH']
        env.update(environment or {})
        result = subprocess.run(
            ["python3", str(self.ios / "core_build_receipt.py"), action,
             "--root", str(self.root), *map(str, args)],
            capture_output=True, text=True, env=env,
        )
        self.assertEqual(result.returncode == 0, success, result.stderr)
        return result

    def config_mode(self, *values):
        fields = ["OTHER_DEFINE=preserved"] + [receipt.KEY + "=" + value for value in values]
        self.config.write_text("DART_DEFINES=" + ",".join(
            base64.b64encode(value.encode()).decode() for value in fields) + "\n")

    def test_normal_default_and_explicit_false(self):
        self.command("write")
        self.command("verify", "--xcconfig", self.config)
        self.config_mode("false")
        self.command("verify", "--xcconfig", self.config, "--mode", "normal")
        value = json.loads(self.manifest.read_text())
        self.assertEqual(value["features"], [])
        self.assertEqual(value["mode"], "normal")

    def test_both_cross_mode_directions_fail_then_matching_internal_passes(self):
        self.command("write")
        self.config_mode("true")
        self.command("verify", "--xcconfig", self.config, success=False)
        self.command("write", "--mode", "internal-acceptance")
        self.command("verify", "--xcconfig", self.config)
        self.config_mode("false")
        self.command("verify", "--xcconfig", self.config, success=False)

    def test_missing_corrupt_archive_and_receipt_rejected(self):
        self.command("verify", success=False)
        self.command("write")
        self.library.write_bytes(b"different archive")
        self.command("verify", success=False)
        self.command("write")
        self.manifest.write_text("{broken")
        self.command("verify", success=False)
        self.manifest.write_text(" " * 16385)
        self.command("verify", success=False)
        self.library.unlink()
        self.command("write", success=False)

    def test_source_change_and_untracked_new_native_source_rejected(self):
        self.command("write")
        source = self.root / "packages/cache_search/native/cache_search/src/new.rs"
        source.write_text("// new untracked source\n")
        self.command("verify", success=False)
        self.command("write")
        source.write_text("// changed source\n")
        self.command("verify", success=False)

    def test_known_cargo_lock_order_survives_fresh_checkout_but_not_pin_or_edge_change(self):
        frozen = (IOS.parents[2] / "packages/cache_search/native/Cargo.lock").read_bytes()
        before = (b'[[package]]\nname = "cache_sync"\nversion = "0.1.0"\n'
                  b'dependencies = [\n "arc-swap",\n "anyhow",\n')
        after = before.replace(b' "arc-swap",\n "anyhow",\n',
                               b' "anyhow",\n "arc-swap",\n')
        self.assertEqual(frozen.count(before), 1, "fixture must use exact known source ordering")
        normalized = frozen.replace(before, after, 1)
        lock = self.root / "packages/cache_search/native/Cargo.lock"
        lock.write_bytes(normalized)  # Cargo's post-build bytes at receipt write.
        self.command("write")
        lock.write_bytes(frozen)      # The app job's fresh exact-source checkout.
        self.command("verify")
        start = frozen.index(b'checksum = "') + len(b'checksum = "')
        checksum_changed = frozen[:start] + (b'0' if frozen[start:start+1] != b'0' else b'1') + frozen[start+1:]
        lock.write_bytes(checksum_changed)
        self.command("verify", success=False)
        lock.write_bytes(frozen.replace(before, before.replace(b'"anyhow"', b'"anyhow 999.0.0"'), 1))
        self.command("verify", success=False)
        lock.write_bytes(frozen.replace(before, before.replace(b'"0.1.0"', b'"0.1.1"'), 1))
        self.command("verify", success=False)
        lock.write_bytes(frozen.replace(b' "blake3",\n "cache_rns",\n',
                                       b' "cache_rns",\n "blake3",\n', 1))
        self.command("verify", success=False)  # No blanket order-insensitivity.

    def test_target_features_and_extra_fields_are_not_accepted(self):
        for key, value in (("target", "x86_64-apple-darwin"),
                           ("features", ["internal-acceptance"]), ("unexpected", True),
                           ("schema", True), ("rustcVersionVerbose", None)):
            with self.subTest(key=key):
                self.command("write")
                stored = json.loads(self.manifest.read_text())
                stored[key] = value
                self.manifest.write_text(json.dumps(stored))
                self.command("verify", success=False)

    def test_generated_defines_missing_duplicate_invalid_or_disagreeing(self):
        self.command("write", "--mode", "internal-acceptance")
        self.config_mode("true")
        self.command("verify", "--xcconfig", self.config, "--mode", "normal", success=False)
        self.config_mode("true", "false")
        self.command("verify", "--xcconfig", self.config, success=False)
        self.config_mode("1")
        self.command("verify", "--xcconfig", self.config, success=False)
        self.config.write_text("DART_DEFINES=not base64\n")
        self.command("verify", "--xcconfig", self.config, success=False)
        self.config.unlink()
        self.command("verify", "--xcconfig", self.config, success=False)

    def test_invalid_environment_cannot_silently_enable_or_disable(self):
        self.command("write", environment={receipt.KEY: "1"}, success=False)
        self.assertFalse(self.manifest.exists())

    def test_actual_workflow_scope_gate_rejects_public_opt_in(self):
        workflow = (IOS.parents[2] / ".github/workflows/ios-testflight.yml").read_text()
        step = workflow.split("      - name: Validate internal acceptance scope\n", 1)[1]
        script = step.split("        run: |\n", 1)[1].split("      - name:", 1)[0]
        script = "\n".join(line[10:] for line in script.splitlines())
        for enabled, group, passes in (("true", "Public", False),
                                      ("false", "Public", True), ("true", "Family", True)):
            with self.subTest(enabled=enabled, group=group):
                env = {**os.environ, receipt.KEY: enabled, "GROUP": group}
                result = subprocess.run(["bash", "-c", script], env=env, capture_output=True)
                self.assertEqual(result.returncode == 0, passes)

    def test_normal_producer_cache_contract_and_existing_reuse_guards(self):
        folder = IOS.parents[2] / ".github/workflows"
        for name in ("ios-testflight-regression.yml", "ios-usb-diagnostic.yml"):
            with self.subTest(workflow=name):
                text = (folder / name).read_text()
                cache = text.split("      - name: Finished library cache\n", 1)[1].split("      - name:", 1)[0]
                self.assertIn("key: core-routing-mode-v2-normal-", cache)
                self.assertNotIn("restore-keys:", cache)
                for path in ("core_build_receipt.py", "cache_search.podspec",
                             "ios-testflight-regression.yml", "ios-usb-diagnostic.yml"):
                    self.assertIn(path, cache)
                self.assertIn("CACHE_INTERNAL_ACCEPTANCE: 'false'", text)
                self.assertNotIn("      internal_acceptance:", text)
                self.assertIn("verify --mode normal --xcconfig ios/Flutter/Generated.xcconfig", text)
                self.assertIn("verify --mode normal\n", text)
        regression = (folder / "ios-testflight-regression.yml").read_text()
        self.assertIn('git diff --exit-code "$BASE_SHA" HEAD --', regression)
        self.assertIn("LC_ALL=C grep -aFq '.cache-search-index.guard'", regression)

    def test_actual_regression_normal_recipe_emits_valid_receipt(self):
        build, binary = self.fake_recipe()
        normal = self.root / "libzim"
        normal.mkdir()
        (normal / "merged.a").write_bytes(b"fixture kiwix")
        rustup = binary / "rustup"
        rustup.write_text("#!/bin/sh\nexit 0\n")
        rustup.chmod(0o755)
        text = (IOS.parents[2] / ".github/workflows/ios-testflight-regression.yml").read_text()
        step = text.split("      - name: Rebuild the changed Rust core with verified native dependencies\n", 1)[1]
        script = step.split("        run: |\n", 1)[1].split("      - name:", 1)[0]
        script = "\n".join(line[10:] for line in script.splitlines())
        env = {**os.environ, "PATH": str(binary) + os.pathsep + str(self.fake_tools) + os.pathsep + os.environ['PATH'],
               "RUNNER_TEMP": str(self.root), "ARG_RECEIPT": str(self.root / "regression-cargo-args.json"),
               receipt.KEY: "false"}
        # Simulate an older downloaded artifact. Producer must replace its receipt.
        self.manifest.write_text('{"mode":"internal-acceptance"}')
        subprocess.run(["bash", "-e", "-c", script], cwd=self.root, env=env,
                       check=True, capture_output=True)
        args = json.loads((self.root / "regression-cargo-args.json").read_text())
        self.assertNotIn("--features", args)
        self.command("verify", "--mode", "normal")

    def fake_recipe(self):
        fetch = self.root / "packages/cache_search/native/zimx/fetch-libzim-ios.sh"
        fetch.parent.mkdir(parents=True)
        fetch.write_text('#!/bin/sh\nprintf "LIBZIM_DIR=%s\\n" "$1"\n')
        fetch.chmod(0o755)
        valhalla = self.root / "packages/valhalla/scripts/build-ios.sh"
        valhalla.parent.mkdir(parents=True)
        valhalla.write_text("#!/bin/sh\nexit 0\n")
        build = self.root / "kiwix"
        build.mkdir()
        (build / "merged.a").write_bytes(b"fixture kiwix")
        binary = self.root / "fake-bin"
        binary.mkdir()
        cargo = binary / "cargo"
        cargo.write_text('''#!/usr/bin/env python3
import json,os,pathlib,sys
pathlib.Path(os.environ['ARG_RECEIPT']).write_text(json.dumps(sys.argv[1:]))
if os.environ.get('FAIL_CARGO') == 'true':sys.exit(7)
p=pathlib.Path('target/aarch64-apple-ios/release/libcache_search.a')
p.parent.mkdir(parents=True,exist_ok=True)
p.write_bytes(b'fixture compiled output '+str(sys.argv[1:]).encode())
''')
        cargo.chmod(0o755)
        return build, binary

    def test_real_shell_recipe_mode_forwarding_and_failed_build_invalidation(self):
        build, binary = self.fake_recipe()
        env = os.environ.copy()
        env['PATH'] = str(binary) + os.pathsep + str(self.fake_tools) + os.pathsep + env['PATH']
        args_file = self.root / "cargo-args.json"
        env['ARG_RECEIPT'] = str(args_file)
        for enabled in ("false", "true"):
            with self.subTest(enabled=enabled):
                env[receipt.KEY] = enabled
                subprocess.run(["sh", str(self.ios / "build-core.sh"), str(build)],
                               env=env, check=True, capture_output=True)
                args = json.loads(args_file.read_text())
                self.assertIn("staticlib", args)
                self.assertIn(receipt.TARGET, args)
                self.assertEqual("--features" in args, enabled == "true")
                if enabled == "true":
                    self.assertEqual(args[-2:], ["--features", "internal-acceptance"])
                self.command("verify", environment={receipt.KEY: enabled})
        env['FAIL_CARGO'] = 'true'
        failed = subprocess.run(["sh", str(self.ios / "build-core.sh"), str(build)],
                                env=env, capture_output=True)
        self.assertNotEqual(failed.returncode, 0)
        self.assertFalse(self.manifest.exists(), "failed build must invalidate old receipt")


if __name__ == "__main__":
    unittest.main(verbosity=2)
