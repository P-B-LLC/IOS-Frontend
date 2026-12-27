#!/usr/bin/env bash
# Build the offline preview in its own simulator. Never replace a normal Rytivo install.
set -euo pipefail
cd "$(dirname "$0")/.."
for tool in xcodebuild xcrun python3; do
    command -v "$tool" >/dev/null || { echo "Missing $tool. Run on a Mac with Xcode selected." >&2; exit 1; }
done
out="$PWD/.build/calendar-lab"
mkdir -p "$out"
if ! xcodebuild -project 'IOS Frontend/IOS Frontend.xcodeproj' -scheme 'IOS Frontend' \
    -configuration Debug -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$out" CODE_SIGNING_ALLOWED=NO REPBASE_API_URL=https://calendar.invalid \
    'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) RYTIVO_CALENDAR_LAB' EXCLUDED_SOURCE_FILE_NAMES= \
    build 2>&1 | tee "$out/build.log"; then
    grep -m 10 'error:' "$out/build.log" >&2 || true
    echo "See $out/build.log for the build diagnostics." >&2
    exit 1
fi
app="$out/Build/Products/Debug-iphonesimulator/Rytivo.app"
for fixture in calendar-day calendar-updated; do
    if ! test -f "$app/$fixture.json"; then
        echo "Missing resource $fixture.json. Check the app's target membership." >&2
        exit 1
    fi
done

# Select by runtime and the saved UUID, never by the currently booted device.
udid="$(python3 - "$app/Info.plist" "$out/simulator-uuid" <<'PY'
import json
import plistlib
import subprocess
import sys
from pathlib import Path
from uuid import UUID

def simctl(*args):
    return subprocess.check_output(["xcrun", "simctl", *args], text=True).strip()

def version(value):
    parts = tuple(map(int, value.split(".")))
    return parts + (0,) * max(0, 3 - len(parts))

with open(sys.argv[1], "rb") as f:
    info = plistlib.load(f)
if info.get("REPBASE_API_URL") != "https://calendar.invalid" or info.get("CFBundleIdentifier") != "com.pbllc.rytivo":
    sys.exit("Unexpected build settings. No app installed.")
minimum = info["MinimumOSVersion"]
name = "Rytivo Calendar Lab"
state = Path(sys.argv[2])
if state.is_symlink():
    sys.exit("Refusing a linked simulator state file.")
runtimes = {r["identifier"]: version(r["version"])
            for r in json.loads(simctl("list", "runtimes", "-j"))["runtimes"]
            if r.get("isAvailable") and ".iOS-" in r["identifier"] and version(r["version"]) >= version(minimum)}
if not runtimes:
    sys.exit(f"Install iOS {minimum} or newer in Xcode Settings > Components.")
saved = state.read_text().strip() if state.is_file() else ""
devices = json.loads(simctl("list", "devices", "-j"))["devices"]
if saved and any(d["udid"] == saved and d["name"] == name and d.get("isAvailable")
                 for runtime, rows in devices.items() if runtime in runtimes for d in rows):
    device = saved
else:
    phones = [d for d in json.loads(simctl("list", "devicetypes", "-j"))["devicetypes"]
              if d["name"].startswith("iPhone")]
    if not phones:
        sys.exit("Install an iPhone simulator device type in Xcode.")
    kind = next((d for d in phones if d["name"] == "iPhone 17 Pro"), phones[-1])
    device = simctl("create", name, kind["identifier"], max(runtimes, key=runtimes.get))
    UUID(device)
    state.write_text(device + "\n")
print(device)
PY
)"
xcrun simctl bootstatus "$udid" -b
xcrun simctl install "$udid" "$app"
open -a Simulator --args -CurrentDeviceUDID "$udid"
xcrun simctl launch --terminate-running-process "$udid" com.pbllc.rytivo -RYTIVOCalendarLab
echo "Opened Rytivo Calendar Lab with sample data. Relaunching resets the schedule."
