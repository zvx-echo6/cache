#!/bin/bash
# Use the same release contract for the archive and the actual exported IPA.
set -euo pipefail
fail() { echo "iOS app check ERROR: $*" >&2; exit 1; }
[[ $# == 1 && -d $1 ]] || fail 'usage: check-app.sh /path/to/Runner.app'
: "${TEAM_ID:?TEAM_ID is required}"
: "${BUNDLE_ID:?BUNDLE_ID is required}"
app=$1
bin=$app/Runner
[[ -f $bin ]] || fail 'Runner executable is missing'
[[ $(xcrun lipo -archs "$bin") == arm64 ]] || fail 'expected only arm64 device architecture'
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$app/Info.plist"; }
[[ $(plist MinimumOSVersion) == 16.3 ]] || fail 'minimum iOS version must be 16.3'
[[ $(plist CFBundleIdentifier) == "$BUNDLE_ID" ]] || fail 'bundle identifier mismatch'
: "${EXPECTED_VERSION:?EXPECTED_VERSION is required: the version in pubspec.yaml, e.g. 1.0.27}"
[[ $(plist CFBundleShortVersionString) == "$EXPECTED_VERSION" ]] || fail 'app version mismatch'
if [[ -n ${EXPECTED_BUILD_NUMBER:-} ]]; then
  [[ $(plist CFBundleVersion) == "$EXPECTED_BUILD_NUMBER" ]] || fail 'build number mismatch'
fi
work=$(mktemp -d /private/tmp/cache-check-app.XXXXXX)
trap 'rm -rf -- "$work"' EXIT
xcrun nm -gU "$bin" > "$work/symbols.txt"
for symbol in _cs_open _cs_version _cs_tool _cs_map_route _cs_map_progress _cs_conversation_export _cs_conversation_import _cl_load _cl_next _cl_reused_tokens _valhalla_shim_init _valhalla_shim_route _cache_free_bytes_on_disk _cache_free_now_bytes_on_disk _cache_total_bytes_on_disk; do
  grep -Eq " ${symbol}$" "$work/symbols.txt" || fail "missing native symbol: $symbol"
done
codesign --verify --deep --strict "$app"
codesign -d --entitlements :- "$app" > "$work/entitlements.plist" 2>/dev/null
for entitlement in com.apple.developer.kernel.increased-memory-limit com.apple.developer.kernel.extended-virtual-addressing com.apple.developer.usernotifications.time-sensitive com.apple.developer.networking.multicast; do
  [[ $(/usr/libexec/PlistBuddy -c "Print :$entitlement" "$work/entitlements.plist") == true ]] || fail "missing entitlement: $entitlement"
done
[[ $(/usr/libexec/PlistBuddy -c 'Print :application-identifier' "$work/entitlements.plist") == "$TEAM_ID.$BUNDLE_ID" ]] || fail 'signed application identity mismatch'
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
python3 -I "$script_dir/check-invite-entitlement.py" signed "$work/entitlements.plist"
# The car screen (CarPlay). Every build carries it: the signed app has the CarPlay entitlement (its icon is on every user's
# CarPlay screen) and Info.plist says CacheCarPlay=YES (the build setting CACHE_CARPLAY=YES).
carplay=$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.carplay-maps' "$work/entitlements.plist" 2>/dev/null || true)
flag=$(plist CacheCarPlay 2>/dev/null || true)
[[ $carplay == true ]] || fail 'the signed app has no CarPlay entitlement (the car screen is in every build)'
[[ $flag == YES ]] || fail 'Info.plist does not say the car screen is on (CacheCarPlay)'
# The car screen is used with the phone locked in a pocket: the position and the spoken prompts then need their background
# modes. And the car scene is declared in code, not in Info.plist, so its class has to be in the app for CarPlay to open it.
modes=$(plist UIBackgroundModes 2>/dev/null || true)
for mode in location audio; do
  grep -qw "$mode" <<< "$modes" || fail "the background mode '$mode' is not declared (needed by the car screen)"
done
LC_ALL=C grep -q -a 'CarPlaySceneDelegate' "$bin" || fail 'the car scene (CarPlaySceneDelegate) is not in the app'
echo "PASS: signed app architecture, minimum OS, version/build, native symbols, identity, all required entitlements, car screen ${flag}"
