#!/usr/bin/env bash
# On a Mac, boot the iPhone you normally use, then run:
#   bash Scripts/run-account-calendar.sh
# For a first install set REPBASE_API_URL to your account's HTTPS origin.
# Optional public iOS client ID, in priority order: RYTIVO_GOOGLE_CLIENT_ID,
# ~/.config/rytivo/google-ios-client-id.txt, ~/.config/rytivo/GoogleService-Info.plist.
set -euo pipefail
cd "$(dirname "$0")/.."
die() { echo "$*" >&2; exit 1; }
for tool in xcodebuild xcrun python3; do
    command -v "$tool" >/dev/null || die "Run on a Mac with Xcode selected. Missing $tool."
done
bundle=com.pbllc.rytivo
derived="$HOME/Library/Developer/Xcode/DerivedData/RytivoAccountCalendar"
app="$derived/Build/Products/Debug-iphonesimulator/Rytivo.app"

# Never address the ambiguous simctl alias "booted". Test phones can stay open.
account_phone() {
    xcrun simctl list devices -j | python3 -c '
import json, re, sys, uuid
phones = []
for runtime, devices in json.load(sys.stdin)["devices"].items():
    if ".iOS-" not in runtime:
        continue
    for d in devices:
        if d["state"] != "Booted" or not d.get("isAvailable", True):
            continue
        name = d["name"]
        kind = d.get("deviceTypeIdentifier", "").split(".")[-1]
        if not (kind or name).startswith("iPhone"):
            continue
        if re.search(r"\b(lab|e2e|test(s|ing)?|ui ?tests?|fixtures?|preview|review|demo|sample|sandbox)\b", name, re.I):
            continue
        uuid.UUID(d["udid"])
        phones.append(d["udid"])
if not phones:
    sys.exit("Open Simulator and boot your normal iPhone, then rerun. Lab and test phones are excluded.")
if len(phones) != 1:
    sys.exit("Multiple normal iPhones are booted. Shut down the others in Simulator and rerun.")
print(phones[0])
'
}

plist_value() {
    /usr/libexec/PlistBuddy -c "Print :$2" "$1/Info.plist"
}

installed_origin() {
    local installed apps
    if installed="$(xcrun simctl get_app_container "$udid" "$bundle" app 2>/dev/null)"; then
        [[ -n "$installed" ]] || die "Cannot locate the installed app."
        local value
        value="$(plist_value "$installed" REPBASE_API_URL)" || die "Cannot read the installed app's API setting."
        if [[ -z "$value" && -n "${REPBASE_API_URL:-}" ]]; then
            echo "Installed Debug origin is blank. Verify that REPBASE_API_URL matches your usual server." >&2
        fi
        printf '%s\n' "$value"
    else
        # A simulator error must not be treated as a clean first install.
        apps="$(xcrun simctl listapps "$udid")" || die "Cannot inspect installed apps."
        [[ -n "$apps" && "$apps" != *"$bundle"* ]] || die "Cannot verify the installed Rytivo app."
    fi
}

# Only an origin, never credentials, a path, query, fragment or placeholder host.
# APIConfiguration appends routes beginning with /, so omit the trailing slash.
choose_origin() {
    python3 - "$1" "$2" <<'PY'
import re, sys
from urllib.parse import urlsplit

def origin(value):
    if not value:
        return ""
    label = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
    if not re.fullmatch(rf"https://{label}(?:\.{label})*(?::[0-9]{{1,5}})?/?", value, re.I | re.ASCII):
        sys.exit("REPBASE_API_URL must be an HTTPS origin without credentials, paths, queries or fragments.")
    url = urlsplit(value)
    if url.hostname.split(".")[-1] == "invalid":
        sys.exit("Refusing a fixture API origin. Use your normal iPhone simulator.")
    try:
        port = url.port
        if port == 0:
            raise ValueError
    except ValueError:
        sys.exit("Invalid HTTPS port.")
    return "https://" + url.hostname + (f":{port}" if port not in (None, 443) else "")

installed, requested = map(origin, sys.argv[1:])
if installed and requested and installed != requested:
    sys.exit("REPBASE_API_URL differs from the installed app. Unset it to reuse the installed origin.")
if not (installed or requested):
    sys.exit("No installed HTTPS origin found. Set REPBASE_API_URL to your account’s HTTPS origin and rerun.")
print(installed or requested)
PY
}

google_id="$(python3 Scripts/google_ios_client.py "$bundle")"
# Only validated settings may reach Xcode. Derive the callback scheme ourselves.
unset RYTIVO_GOOGLE_CLIENT_ID RYTIVO_GOOGLE_SCHEME
set -- CODE_SIGNING_ALLOWED=NO
if [[ -n "$google_id" ]]; then
    google_scheme="com.googleusercontent.apps.${google_id%.apps.googleusercontent.com}"
    # Unsigned simulator builds lack Keychain access. Sign locally without provisioning.
    set -- CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- \
        "RYTIVO_GOOGLE_CLIENT_ID=$google_id" "RYTIVO_GOOGLE_SCHEME=$google_scheme"
fi

udid="$(account_phone)"
existing="$(installed_origin)"
origin="$(choose_origin "$existing" "${REPBASE_API_URL:-}")"
echo "Building normal Rytivo Debug for $udid using $origin"
xcodebuild -project 'IOS Frontend/IOS Frontend.xcodeproj' -scheme 'IOS Frontend' \
    -configuration Debug -destination "platform=iOS Simulator,id=$udid" \
    -derivedDataPath "$derived" "$@" REPBASE_API_URL="$origin" \
    'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) RYTIVO_DISCOVERY_API' build

[[ "$(plist_value "$app" CFBundleIdentifier)" == "$bundle" ]] || die "Unexpected bundle. Install stopped."
[[ "$(plist_value "$app" REPBASE_API_URL)" == "$origin" ]] || die "Built API origin differs. Install stopped."
if [[ -n "$google_id" ]]; then
    built_id="$(plist_value "$app" RYTIVO_GOOGLE_CLIENT_ID)" && [[ "$built_id" == "$google_id" ]] ||
        die "Built Google iOS client ID differs. Install stopped."
    built_scheme="$(plist_value "$app" CFBundleURLTypes:0:CFBundleURLSchemes:0)" &&
        [[ "$built_scheme" == "$google_scheme" ]] ||
        die "Built Google callback scheme differs. Install stopped."
fi
# A build can take minutes. Recheck both the phone and its app before replacing the binary.
current="$(account_phone)"
[[ "$current" == "$udid" ]] || die "The booted iPhone changed. Rerun on your normal iPhone."
current_origin="$(installed_origin)"
[[ "$current_origin" == "$existing" ]] || die "Installed API configuration changed. Install stopped."

# Do not inherit preview or UI-test settings from the terminal.
while IFS= read -r key; do
    case "$key" in SIMCTL_CHILD_*) unset "$key" ;; esac
done < <(compgen -e)
xcrun simctl install "$udid" "$app"
open -a Simulator --args -CurrentDeviceUDID "$udid"
xcrun simctl launch --terminate-running-process "$udid" "$bundle"
echo "Open Calendar in Rytivo. If prompted, sign in with your existing account."
