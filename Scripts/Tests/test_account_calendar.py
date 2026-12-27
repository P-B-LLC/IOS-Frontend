"""Run with python3 -B -m unittest discover -s Scripts/Tests. No Xcode or real account."""

import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
LAUNCHER = "Scripts/run-account-calendar.sh"
BUNDLE = "com.pbllc.rytivo"
CLIENT = "1234-abc.apps.googleusercontent.com"
SCHEME = "com.googleusercontent.apps.1234-abc"
ORIGIN = "https://api.example.org"
UDID = "11111111-1111-1111-1111-111111111111"
BASH = shutil.which("bash")
if os.name == "nt":
    BASH = str(Path(shutil.which("git")).parents[1] / "bin" / "bash.exe")

# Stub the macOS tools in this shell only. Normalize the Python output for Git Bash.
MOCKS = r'''
python3() { "$TEST_PYTHON" -B "$@" | tr -d "\r"; }
xcrun() {
    case "$*" in
        "simctl list devices -j")
            echo '{"devices":{"test.iOS-26-5":[
                {"state":"Booted","name":"Rytivo Calendar Lab","deviceTypeIdentifier":"iPhone-17"},
                {"state":"Booted","name":"iPhone 17","udid":"11111111-1111-1111-1111-111111111111"}
            ]}}' ;;
        "simctl get_app_container "*) echo "/Fake Apps/Installed.app" ;;
        "simctl install "*|"simctl launch "*) echo "$*" ;;
        *) echo "unexpected simctl operation" >&2; return 1 ;;
    esac
}
open() { :; }
xcodebuild() {
    echo BUILD
    [[ -z "${RYTIVO_GOOGLE_CLIENT_ID:-}${RYTIVO_GOOGLE_SCHEME:-}" ]] || return 2
    printf 'arg=%s\n' "$@"
}
mock_plist() {
    case "$2" in
        "Print :REPBASE_API_URL") echo https://api.example.org ;;
        "Print :CFBundleIdentifier") echo com.pbllc.rytivo ;;
        "Print :RYTIVO_GOOGLE_CLIENT_ID") echo "$BUILT_ID" ;;
        "Print :CFBundleURLTypes:0:CFBundleURLSchemes:0") echo "$BUILT_SCHEME" ;;
        *) return 1 ;;
    esac
}
'''


class AccountCalendarTests(unittest.TestCase):
    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        self.config = Path(home.name) / ".config" / "rytivo"
        self.config.mkdir(parents=True)
        self.text = self.config / "google-ios-client-id.txt"
        self.plist = self.config / "GoogleService-Info.plist"
        self.env = {k: os.environ[k] for k in ("PATH", "SystemRoot", "TEMP", "TMP") if k in os.environ}
        self.env.update(HOME=home.name, TEST_PYTHON=Path(sys.executable).as_posix(),
                        BUILT_ID=CLIENT, BUILT_SCHEME=SCHEME, RYTIVO_GOOGLE_SCHEME="ignored-marker")

    def launch(self, *, fail=False, **env):
        script = (ROOT / LAUNCHER).read_text(encoding="utf-8")
        script = script.replace("/usr/libexec/PlistBuddy", "mock_plist")
        proc = subprocess.run([BASH, "--noprofile", "--norc", "-c", MOCKS + script, LAUNCHER],
                              cwd=ROOT, env={**self.env, **env}, capture_output=True,
                              encoding="utf-8", errors="replace", timeout=30)
        log = proc.stdout + proc.stderr
        self.assertNotIn("ignored-marker", log)
        self.assertNotIn("Traceback", log)
        self.assertEqual(proc.returncode != 0, fail, log)
        if fail:
            self.assertNotIn("simctl install", log)
            self.assertNotIn("simctl launch", log)
        else:
            self.assertIn(f"simctl install {UDID} ", log)
            self.assertIn(f"simctl launch --terminate-running-process {UDID} {BUNDLE}\n", log)
            self.assertIn("arg=Debug\n", log)
            self.assertIn("arg=SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) RYTIVO_DISCOVERY_API\n", log)
            self.assertIn(f"arg=REPBASE_API_URL={ORIGIN}\n", log)
            self.assertNotIn("-disableAutomaticPackageResolution", log)
            self.assertNotIn("-skipPackageUpdates", log)
        return log

    def enabled(self, **env):
        log = self.launch(**env)
        self.assertIn(f"arg=RYTIVO_GOOGLE_CLIENT_ID={CLIENT}\n", log)
        self.assertIn(f"arg=RYTIVO_GOOGLE_SCHEME={SCHEME}\n", log)
        self.assertIn("arg=CODE_SIGNING_ALLOWED=YES\n", log)
        self.assertIn("arg=CODE_SIGN_IDENTITY=-\n", log)
        self.assertNotIn("CODE_SIGNING_ALLOWED=NO", log)

    def invalid(self, **env):
        log = self.launch(fail=True, **env)
        self.assertNotIn("BUILD", log)

    def test_unconfigured_uses_previous_build(self):
        log = self.launch(BUILT_ID="", BUILT_SCHEME=BUNDLE + ".google-disabled")
        self.assertNotIn("RYTIVO_GOOGLE_", log)
        self.assertIn("arg=CODE_SIGNING_ALLOWED=NO\n", log)

    def test_environment_precedes_files(self):
        self.text.write_text("ignored-marker")
        self.plist.write_bytes(b"ignored-marker")
        self.enabled(RYTIVO_GOOGLE_CLIENT_ID=CLIENT)

    def test_text_file_precedes_plist_and_trims_newline(self):
        self.text.write_bytes((CLIENT + "\r\n").encode())
        self.plist.write_bytes(b"ignored-marker")
        self.enabled()

    def test_downloaded_plist_reads_only_public_id(self):
        self.plist.write_bytes(plistlib.dumps(dict(CLIENT_ID=CLIENT, BUNDLE_ID=BUNDLE,
            REVERSED_CLIENT_ID="ignored-marker", API_KEY="ignored-marker")))
        self.enabled()

    def test_binary_plist_without_optional_bundle(self):
        self.plist.write_bytes(plistlib.dumps({"CLIENT_ID": CLIENT}, fmt=plistlib.FMT_BINARY))
        self.enabled()

    def test_invalid_environment_cannot_fall_back(self):
        self.text.write_text(CLIENT)
        for bad in ("", "ignored-marker", CLIENT + ".evil", CLIENT + "\nOTHER=ignored-marker",
                    "1234-$(ignored-marker).apps.googleusercontent.com", SCHEME):
            with self.subTest(value=bad):
                self.invalid(RYTIVO_GOOGLE_CLIENT_ID=bad)

    def test_bad_text_cannot_fall_back(self):
        self.plist.write_bytes(plistlib.dumps({"CLIENT_ID": CLIENT}))
        for data in (b"", b"\xff", b"ignored-marker"):
            self.text.write_bytes(data)
            self.invalid()

    def test_invalid_plist_is_rejected_before_build(self):
        for data in (b"ignored-marker", plistlib.dumps([]), plistlib.dumps({}),
                     b'<?xml version="1.0" encoding="ignored-marker"?><plist/>',
                     b"<plist><dict><key>OTHER</key><date>ignored-marker</date></dict></plist>",
                     plistlib.dumps({"CLIENT_ID": 1234}), plistlib.dumps({"CLIENT_ID": "ignored-marker"}),
                     plistlib.dumps({"CLIENT_ID": CLIENT, "BUNDLE_ID": "wrong.example"})):
            self.plist.write_bytes(data)
            self.invalid()

    def test_built_id_and_scheme_are_checked_before_install(self):
        for mismatch in ({"BUILT_ID": ""}, {"BUILT_ID": "wrong"}, {"BUILT_SCHEME": ""},
                         {"BUILT_SCHEME": BUNDLE + ".google-disabled"}):
            with self.subTest(mismatch=mismatch):
                log = self.launch(fail=True, RYTIVO_GOOGLE_CLIENT_ID=CLIENT, **mismatch)
                self.assertIn("BUILD", log)
                self.assertIn("Install stopped", log)

    def test_different_origin_still_rejected(self):
        self.invalid(RYTIVO_GOOGLE_CLIENT_ID=CLIENT, REPBASE_API_URL="https://other.example.org")


if __name__ == "__main__":
    unittest.main()
