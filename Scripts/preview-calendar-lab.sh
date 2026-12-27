#!/usr/bin/env bash
# Use a separate booted simulator with no existing Rytivo install.
set -euo pipefail
cd "$(dirname "$0")/.."
udid="$(xcrun simctl list devices booted -j | python3 -c '
import sys, json
ids=[d["udid"] for runtime, devices in json.load(sys.stdin)["devices"].items()
     for d in devices if ".iOS-" in runtime and d["state"]=="Booted" and "iPhone" in d.get("deviceTypeIdentifier",d.get("name",""))]
if len(ids)!=1: sys.exit("Boot one spare iPhone simulator with iOS 26.5 or newer.")
print(ids[0])')"
if xcrun simctl get_app_container "$udid" com.pbllc.rytivo app >/dev/null 2>&1; then
    echo 'This simulator already has Rytivo. Boot a spare iPhone instead. No apps were changed.' >&2
    exit 1
fi
out="$PWD/.build/calendar-lab"
mkdir -p "$out"
xcodebuild -project 'IOS Frontend/IOS Frontend.xcodeproj' -scheme 'IOS Frontend' \
    -configuration Debug -destination "platform=iOS Simulator,id=$udid" \
    -derivedDataPath "$out" CODE_SIGNING_ALLOWED=NO REPBASE_API_URL=https://calendar.invalid \
    build 2>&1 | tee "$out/build.log"
app="$out/Build/Products/Debug-iphonesimulator/Rytivo.app"
for fixture in calendar-day calendar-updated; do
    if ! test -f "$app/$fixture.json"; then
        echo "Missing resource $fixture.json. Check the app's target membership." >&2
        exit 1
    fi
done
xcrun simctl install "$udid" "$app"
xcrun simctl launch "$udid" com.pbllc.rytivo -RYTIVOCalendarLab
