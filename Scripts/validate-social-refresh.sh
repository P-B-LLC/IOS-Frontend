#!/usr/bin/env bash
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo"
for tool in swift xcodebuild xcrun; do
    command -v "$tool" >/dev/null || { echo "Run this on the Mac with Xcode selected: missing $tool" >&2; exit 1; }
done
: "${REPBASE_API_URL:?Set REPBASE_API_URL to the configured HTTPS API origin.}"
case "$REPBASE_API_URL" in https://*) ;; *) echo 'Use an HTTPS API origin.' >&2; exit 1;; esac
# Explicit opt-in for the new schema on a Mac. Preserve the default build.
set --
if [ "${RYTIVO_DISCOVERY_API:-0}" = 1 ]; then
    bash Scripts/generate-api-client.sh
    set -- 'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) RYTIVO_DISCOVERY_API'
fi
bash Scripts/test-account-safety.sh
# Reuse this build folder instead of creating another multi-GB copy each run.
# Do not delete other builds or simulator data to make room automatically.
build_dir="${DERIVED_DATA_PATH:-$repo/.build/social-validation}"
mkdir -p "$build_dir"
xcodebuild -project 'IOS Frontend/IOS Frontend.xcodeproj' -scheme 'IOS Frontend' \
    -configuration Debug -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$build_dir" CODE_SIGNING_ALLOWED=NO \
    "$@" REPBASE_API_URL="$REPBASE_API_URL" build 2>&1 | tee "$build_dir/build.log"
if [ "${INSTALL_SIMULATOR:-0}" = 1 ]; then
    xcrun simctl install booted "$build_dir/Build/Products/Debug-iphonesimulator/Rytivo.app"
    xcrun simctl launch --terminate-running-process booted com.pbllc.rytivo -social.newFeed YES
fi
echo "Build retained at: $build_dir"
