"""Source and provisioning checks for invitation associations without packaging either app."""

from pathlib import Path
import plistlib
import runpy
import unittest
import xml.etree.ElementTree as ET

IOS_TOOLS = Path(__file__).resolve().parent
REPO = IOS_TOOLS.parents[2]
CHECK = runpy.run_path(str(IOS_TOOLS / "check-invite-entitlement.py"))
IDENTITY = "7G87LQAK4J.com.happylittle.cache"
ENTITLEMENT = CHECK["ENTITLEMENT"]
DOMAIN = CHECK["DOMAIN"]


class InviteAssociationTest(unittest.TestCase):
    def test_profile_accepts_exact_domain_and_applicable_wildcards(self):
        for domains in ([DOMAIN], ["*"], ["applinks:*"]):
            with self.subTest(domains=domains):
                self.assertTrue(CHECK["accepts_invite_entitlement"](
                    {"application-identifier": IDENTITY, ENTITLEMENT: domains}, IDENTITY, signed=False,
                ))

    def test_profile_accepts_apple_string_wildcard(self):
        self.assertTrue(CHECK["accepts_invite_entitlement"](
            {"application-identifier": IDENTITY, ENTITLEMENT: "*"}, IDENTITY, signed=False,
        ))

    def test_profile_refuses_missing_domain_and_wrong_identity(self):
        for entitlements in (
            {},
            {"application-identifier": IDENTITY},
            {"application-identifier": IDENTITY, ENTITLEMENT: ["applinks:somewhere.example"]},
            {"application-identifier": IDENTITY + ".test", ENTITLEMENT: ["*"]},
        ):
            with self.subTest(entitlements=entitlements):
                self.assertFalse(CHECK["accepts_invite_entitlement"](entitlements, IDENTITY, signed=False))

    def test_signed_check_requires_the_actual_domain_array(self):
        for domains, passed in (([DOMAIN], True), (["*"], False), ([DOMAIN, "*"], False)):
            with self.subTest(domains=domains):
                self.assertEqual(CHECK["accepts_invite_entitlement"](
                    {"application-identifier": IDENTITY, ENTITLEMENT: domains}, IDENTITY, signed=True,
                ), passed)

    def test_both_ios_build_variants_request_the_domain_and_keep_legacy(self):
        runner = REPO / "app/ios/Runner"
        for file in ("Runner.entitlements", "RunnerCarPlay.entitlements"):
            with (runner / file).open("rb") as source:
                entitlements = plistlib.load(source)
            self.assertEqual(entitlements[ENTITLEMENT], [DOMAIN])
            self.assertIs(entitlements["com.apple.developer.networking.multicast"], True)
            self.assertEqual(entitlements.get("com.apple.developer.carplay-maps"), True if file == "RunnerCarPlay.entitlements" else None)
        with (runner / "Info.plist").open("rb") as source:
            info = plistlib.load(source)
        self.assertIs(info["FlutterDeepLinkingEnabled"], False)
        self.assertTrue(any("cachelink" in item.get("CFBundleURLSchemes", []) for item in info["CFBundleURLTypes"]))
        project = (runner.parent / "Runner.xcodeproj/project.pbxproj").read_text()
        self.assertIn("com.apple.AssociatedDomains.iOS", project)
        self.assertIn("Runner/RunnerCarPlay.entitlements", project)
        self.assertIn("Runner/Runner.entitlements", project)

    def test_android_extends_only_main_activity_with_exact_verified_web_path(self):
        android = REPO / "app/android/app/src/main"
        manifest = ET.parse(android / "AndroidManifest.xml")
        ns = "{http://schemas.android.com/apk/res/android}"
        main = next(a for a in manifest.findall("./application/activity") if a.attrib.get(ns + "name") == ".MainActivity")
        filters = main.findall("intent-filter")
        verified, = [f for f in filters if f.attrib.get(ns + "autoVerify") == "true"]
        self.assertEqual({a.attrib[ns + "name"] for a in verified.findall("action")}, {"android.intent.action.VIEW"})
        self.assertEqual({c.attrib[ns + "name"] for c in verified.findall("category")}, {
            "android.intent.category.DEFAULT", "android.intent.category.BROWSABLE",
        })
        settings = {key.removeprefix(ns): {d.attrib[key] for d in verified.findall("data") if key in d.attrib}
                    for key in {key for d in verified.findall("data") for key in d.attrib}}
        self.assertEqual(settings, {"scheme": {"https"}, "host": {"cached.info"}, "path": {"/join"}})
        self.assertTrue(any(f.find("data").attrib.get(ns + "scheme") == "cachelink"
                            for f in filters if f.find("data") is not None and f is not verified))

    def test_native_bridges_forward_the_original_https_fragment_and_keep_legacy_delivery(self):
        android = (REPO / "app/android/app/src/main/kotlin/com/happylittlellc/cache/MainActivity.kt").read_text()
        for text in ("i.dataString", "FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY", '"cachelink"', 'link.startsWith("https://cached.info/join#")'):
            self.assertIn(text, android)
        swift = (REPO / "app/ios/Runner/SceneDelegate.swift").read_text()
        for text in ("url.absoluteString", "NSUserActivityTypeBrowsingWeb", "connectionOptions.userActivities",
                     "super.scene(scene, continue: userActivity)", "connectionOptions.urlContexts", "openURLContexts"):
            self.assertIn(text, swift)


if __name__ == "__main__":
    unittest.main(verbosity=2)
