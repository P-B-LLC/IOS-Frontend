# Google Calendar in the signed-in iOS simulator

This pilot is for the regular Rytivo Debug app on an iPhone simulator. It uses a native OAuth client in an isolated Google Cloud test project. The Rytivo API, web app, physical-device builds and Release do not receive this connection. The optional Calendar Lab remains offline. An unconfigured simulator hides the connection.

## One-time project setup

Use a standalone Google Cloud test project with no unrelated OAuth clients. In the test project, enable the [Calendar API](https://console.cloud.google.com/apis/library/calendar-json.googleapis.com), configure [Google Auth Platform](https://developers.google.com/workspace/guides/configure-oauth-consent) as External in Testing, and add only authorized testers. Register an **iOS** client with bundle ID `com.pbllc.rytivo`. The client is public. Do not create a web secret, enable billing or publish the consent screen. The Google account choosing calendars must be a test user.

The only Calendar scopes are [read-only events and calendar list](https://developers.google.com/workspace/calendar/api/auth).

- `https://www.googleapis.com/auth/calendar.events.readonly`
- `https://www.googleapis.com/auth/calendar.calendarlist.readonly`

Google permission can cover all calendars. The app lists readable calendars, suggests the primary one and requests events only after confirming up to eight. The client filters returned data before rendering. The grant and selected IDs are stored together in the device-only Keychain under an identity scoped to Rytivo origin, user and OAuth client. No passwords, refresh tokens, exported calendars or real events should be supplied to developers or test automation.

## Run from the Mac

Boot your usual iPhone simulator. Leave only one ordinary iPhone running. An existing Calendar Lab simulator is ignored. Run the block in Terminal first. When prompted, paste only the public iOS client ID ending in `.apps.googleusercontent.com` and press Return.

```bash
cd ~/Documents/IOS-Frontend &&
git fetch origin work/testflight-fixes-2026-10-27 &&
git switch work/testflight-fixes-2026-10-27 &&
git pull --ff-only origin work/testflight-fixes-2026-10-27 &&
printf 'Public Google iOS client ID > ' &&
IFS= read -r rytivo_client &&
env -u REPBASE_API_URL RYTIVO_GOOGLE_CLIENT_ID="$rytivo_client" bash Scripts/run-account-calendar.sh
```

For repeated builds, save just the public iOS ID in `~/.config/rytivo/google-ios-client-id.txt` or place the iOS client plist at `~/.config/rytivo/GoogleService-Info.plist`. The environment wins, followed by the text file, then the plist. Keep these files outside the repository. The launcher validates the built app and callback scheme before installing. It reuses the existing HTTPS API address. On a fresh simulator explicitly supply your usual HTTPS Rytivo origin in `REPBASE_API_URL` instead of unsetting it. Do not point an existing login at a different account database.

Once the public ID is saved locally and the app is installed, use `env -u REPBASE_API_URL bash Scripts/run-account-calendar.sh` to rebuild without the prompt.

## Acceptance checks

1. Sign in to Rytivo. Open **Calendar → Calendars → Google Calendar** or **Connected apps → Google Calendar**. Try cancelling first. Check that your own tasks are still usable.
2. Tap **Connect Google Calendar**. Sign in directly in Google's system browser, grant both read permissions, select a calendar and tap **Save selection**. Verify a known event locally, without sending screenshots of personal content. A test grant can expire and require another consent.
3. Switch between the week, month, agenda and hours. Overlapping events stay separate. Google details are read-only and marked by source. Check that no calendar content appears in invitations, shared plans or Home task counts.
4. Pull down after moving a test event in Google. Confirm that the old time disappears after a complete successful refresh. Change selections and toggle **Busy only**. No title or provider link should remain in that mode.
5. Turn off **Show Google Calendar**. The app pauses reads and clears the on-screen events. Showing it again loads from Google. Rytivo sign-out removes the local grant. **Disconnect Google Calendar** also requests revocation, which can affect other devices using this Google test project. If the request fails, review [Google Account connections](https://myaccount.google.com/connections).
6. Run `python3 -B -m unittest discover -s Scripts/Tests` and `bash Scripts/test-account-safety.sh` for synthetic tests. They do not perform real OAuth consent. Test the system browser, Keychain, and provider account on a Mac separately.

## Limits

The client uses [AppAuth](https://github.com/openid/AppAuth-iOS) with system browser consent, a state check, PKCE, a five-minute attempt limit and an iOS reverse-client-ID scheme. Events are fetched from [Google Calendar](https://developers.google.com/workspace/calendar/api/v3/reference/events/list) for a bounded 42-day grid, with pagination and a shared request budget. Reads are coalesced. Successful snapshots live in memory, with a one-minute freshness window and up to five minutes of retention. Failed refreshes preserve a matching, still-valid snapshot. Losing permission clears displayed data. This is on-demand reading on the current simulator only. There are no background copies, writes to Google or cross-device grant sync.
