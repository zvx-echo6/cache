#!/usr/bin/env python3
"""Check the invite association on a decoded profile or signed entitlements plist."""

import argparse
import os
import plistlib
import sys

ENTITLEMENT = "com.apple.developer.associated-domains"
DOMAIN = "applinks:cached.info"


def accepts_invite_entitlement(entitlements, application_identifier, *, signed):
    if entitlements.get("application-identifier") != application_identifier:
        return False
    domains = entitlements.get(ENTITLEMENT)
    if signed:
        return domains == [DOMAIN]
    if domains in ("*", "applinks:*", DOMAIN):
        return True
    return isinstance(domains, list) and any(
        domain in (DOMAIN, "*", "applinks:*") for domain in domains
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("profile", "signed"))
    parser.add_argument("plist")
    args = parser.parse_args()
    signed = args.mode == "signed"
    try:
        identity = f"{os.environ['TEAM_ID']}.{os.environ['BUNDLE_ID']}"
        with open(args.plist, "rb") as source:
            document = plistlib.load(source)
        entitlements = document if signed else document.get("Entitlements", {})
        passed = accepts_invite_entitlement(entitlements, identity, signed=signed)
    except (AttributeError, KeyError, OSError, ValueError, plistlib.InvalidFileException):
        passed = False
    if not passed:
        print(f"FAIL: Associated Domains {args.mode} check. Verify the App ID and provisioning profile.", file=sys.stderr)
        return 1
    print(f"PASS: Associated Domains {args.mode} check.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
