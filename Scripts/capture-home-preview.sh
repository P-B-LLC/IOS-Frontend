#!/usr/bin/env bash
# Illustrative, disconnected Debug fixtures in a dedicated simulator.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
app="${1:-$repo/.build/DerivedData/Build/Products/Debug-iphonesimulator/Rytivo.app}"
output="$repo/.build/home-previews"
test -d "$app" || { echo 'Build Debug for iOS Simulator before capturing previews.' >&2; exit 1; }
mkdir -p "$output"
minimum="$(/usr/libexec/PlistBuddy -c 'Print :MinimumOSVersion' "$app/Info.plist")"
select_runtime() {
    xcrun simctl list runtimes -j | python3 -c '
import json,sys
def version(text): return tuple(int(n) for n in text.split("."))
candidates=[r for r in json.load(sys.stdin)["runtimes"] if r.get("isAvailable") and ".iOS-" in r["identifier"] and version(r["version"])>=version(sys.argv[1])]
if not candidates: sys.exit(1)
print(max(candidates,key=lambda r:version(r["version"]))["identifier"])
' "$minimum"
}
if ! runtime="$(select_runtime)"; then
    if [ "${DOWNLOAD_HOME_RUNTIME:-0}" != 1 ]; then
        echo "Install an iOS $minimum or newer simulator runtime in Xcode before capturing previews." >&2
        exit 1
    fi
    xcodebuild -downloadPlatform iOS
    runtime="$(select_runtime)"
fi
device_type="$(xcrun simctl list devicetypes -j | python3 -c 'import json,sys; types=[t for t in json.load(sys.stdin)["devicetypes"] if "iPhone" in t["name"]]; print(next((t for t in types if t["name"]=="iPhone 17 Pro"),types[-1])["identifier"])')"
device="$(xcrun simctl create 'Rytivo Home visual review' "$device_type" "$runtime")"
primary_device="$device"
narrow_device=''
cleanup() {
    # Only the two simulators this script created; no installed user app is touched.
    for created in "$primary_device" "$narrow_device"; do
        if [ -n "$created" ]; then
            xcrun simctl shutdown "$created" >/dev/null 2>&1 || true
            xcrun simctl delete "$created" >/dev/null 2>&1 || true
        fi
    done
}
trap cleanup EXIT
prepare() {
    xcrun simctl boot "$1"
    xcrun simctl bootstatus "$1" -b
    xcrun simctl install "$1" "$app"
    xcrun simctl status_bar "$1" override --time '9:41' --batteryState charged --batteryLevel 100
}
preview_tab=home
preview_quick=''
preview_sport=''
preview_section=''
capture() {
    local name="$1" appearance="$2" fixture="$3" target="${4:-}" large="${5:-0}" language="${6:-en}"
    local focus='Training'
    # macOS Bash 3.2 treats an empty array as unset under `set -u`.
    # Always clear an inherited flag, and only set it for the Food preview.
    local -a extra_environment=('-u' 'SIMCTL_CHILD_REPBASE_QUICK_ACTIONS')
    if [ -n "$preview_quick" ]; then
        extra_environment+=("SIMCTL_CHILD_REPBASE_QUICK_ACTIONS=$preview_quick")
    fi
    if [ "$target" = home.food ]; then focus='Nutrition'; fi
    if [ "$target" = home.steps ]; then focus='Movement'; fi
    xcrun simctl ui "$device" appearance "$appearance"
    SIMCTL_CHILD_REPBASE_HOME_PREVIEW="$fixture" \
        SIMCTL_CHILD_REPBASE_APPEARANCE="$appearance" \
        SIMCTL_CHILD_REPBASE_HOME_SCROLL="$target" \
        SIMCTL_CHILD_REPBASE_HOME_FOCUS="$focus" \
        SIMCTL_CHILD_REPBASE_PROFILE_PREVIEW='1' \
        SIMCTL_CHILD_REPBASE_PROFILE_SECTION="$preview_section" \
        SIMCTL_CHILD_REPBASE_TAB="$preview_tab" \
        SIMCTL_CHILD_REPBASE_PREVIEW_SPORT="$preview_sport" \
        SIMCTL_CHILD_REPBASE_HOME_LARGE_TEXT="$large" \
        env "${extra_environment[@]}" xcrun simctl launch --terminate-running-process "$device" com.pbllc.rytivo -AppleLanguages "($language)"
    sleep 2
    xcrun simctl io "$device" screenshot "$output/$name.png"
}
prepare "$device"
# Disconnected social fixtures use the same installed build and dedicated
# simulator. Keep test data isolated from authenticated accounts.
data="$(xcrun simctl get_app_container "$device" com.pbllc.rytivo data)"
mkdir -p "$data/Documents"
# Three-second H.264 test pattern from the backend's video parser fixtures.
cp "$repo/Scripts/Fixtures/three_seconds.mp4" "$data/Documents/preview.mp4"
# Populate only the throwaway simulator library for the embedded Photos picker.
assets="$repo/IOS Frontend/IOS Frontend/Assets.xcassets"
xcrun simctl addmedia "$device" "$assets/TrainingCardio.imageset/photo.png" \
    "$assets/TrainingStrength.imageset/photo.png" "$repo/Scripts/Fixtures/three_seconds.mp4"
for appearance in light dark; do
    xcrun simctl ui "$device" appearance "$appearance"
    for social in feed recipe photo video recipe-photo recipe-open comments messages compose compose-photo compose-video; do
        SIMCTL_CHILD_REPBASE_SOCIAL_PREVIEW="$social" \
            SIMCTL_CHILD_REPBASE_APPEARANCE="$appearance" \
            xcrun simctl launch --terminate-running-process "$device" com.pbllc.rytivo -social.newFeed YES -AppleLanguages '(en)'
        # Allow a cold launch to draw the sheet on a busy simulator.
        case "$social" in
            compose*) sleep 10 ;;
            *) sleep 5 ;;
        esac
        shot="$output/social-$social-$appearance.png"
        xcrun simctl io "$device" screenshot "$shot"
        # Retry a capture of the blank launch screen on a cold simulator.
        case "$social" in
            compose*)
                if [ "$(wc -c < "$shot")" -lt 100000 ]; then
                    sleep 8
                    xcrun simctl io "$device" screenshot "$shot"
                fi
                ;;
        esac
    done
    capture "home-$appearance" "$appearance" populated
    capture "food-$appearance" "$appearance" populated home.food
    capture "movement-$appearance" "$appearance" populated home.steps
    capture "empty-$appearance" "$appearance" empty
done
capture home-large-text light populated '' 1
capture workout-large-text light populated home.workout 1
capture food-large-text dark populated home.food 1
capture home-arabic dark populated '' 0 ar
capture workout-arabic dark populated home.workout 0 ar
capture food-arabic light populated home.food 0 ar
capture home-japanese light populated '' 0 ja
capture home-german light populated '' 0 de
capture workout-cardio light cardio home.workout
# Inspect the other approved pages in the real shell, using the same fixtures.
for appearance in light dark; do
    preview_tab=training
    capture "workouts-page-$appearance" "$appearance" populated
    preview_quick=food
    capture "food-page-$appearance" "$appearance" populated
    preview_quick=''
    preview_tab=planner
    capture "calendar-page-$appearance" "$appearance" populated
    SIMCTL_CHILD_REPBASE_PLANNER_MONTH=1 capture "calendar-month-$appearance" "$appearance" populated
    SIMCTL_CHILD_REPBASE_PLANNER_DAY=1 capture "calendar-day-$appearance" "$appearance" populated
    SIMCTL_CHILD_REPBASE_CALENDAR_SHARING_PREVIEW=shared SIMCTL_CHILD_REPBASE_PLANNER_MONTH=1 capture "calendar-shared-month-$appearance" "$appearance" populated
    SIMCTL_CHILD_REPBASE_CALENDAR_SHARING_PREVIEW=shared SIMCTL_CHILD_REPBASE_PLANNER_DAY=1 capture "calendar-shared-day-$appearance" "$appearance" populated
    SIMCTL_CHILD_REPBASE_CALENDAR_SHARING_PREVIEW=invitations capture "calendar-invitations-$appearance" "$appearance" populated
    preview_tab=account
    capture "profile-page-$appearance" "$appearance" populated
    SIMCTL_CHILD_REPBASE_SETTINGS=1 capture "profile-settings-$appearance" "$appearance" populated
    preview_section=about
    capture "profile-about-$appearance" "$appearance" populated
    preview_section=''
done
preview_tab=training
for sport in running tennis soccer boxing yoga hiking other; do
    preview_sport="$sport"
    capture "workouts-$sport" light populated
done
preview_sport=''
preview_tab=planner
capture calendar-large-text dark populated '' 1
capture calendar-arabic dark populated '' 0 ar
SIMCTL_CHILD_REPBASE_CALENDAR_SHARING_PREVIEW=shared capture calendar-shared-large-text dark populated '' 1
SIMCTL_CHILD_REPBASE_CALENDAR_SHARING_PREVIEW=shared capture calendar-shared-arabic dark populated '' 0 ar
preview_tab=training
capture workouts-large-text light populated '' 1
preview_quick=food
capture food-page-large-text dark populated '' 1
capture food-page-german light populated '' 0 de
capture food-page-arabic dark populated '' 0 ar
preview_quick=''
preview_tab=account
capture profile-large-text light populated '' 1
preview_tab=home
# The narrowest current supported fixture, when installed Xcode offers it.
narrow_type="$(xcrun simctl list devicetypes -j | python3 -c 'import json,sys; types=json.load(sys.stdin)["devicetypes"]; print(next((t["identifier"] for t in types if t["name"]=="iPhone SE (3rd generation)"),""))')"
if [ -n "$narrow_type" ]; then
    narrow_device="$(xcrun simctl create 'Rytivo Home narrow review' "$narrow_type" "$runtime")"
    # Keep only one simulator active on the CI runner.
    xcrun simctl shutdown "$primary_device"
    device="$narrow_device"
    prepare "$device"
    capture home-narrow light populated
    capture food-narrow light populated home.food
    preview_tab=training
    preview_quick=food
    capture food-page-narrow light populated
    preview_quick=''
fi
echo "Illustrative Home previews: $output"
