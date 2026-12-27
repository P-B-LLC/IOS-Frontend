# RCAL-01 · iOS Calendar Lab

Based on `work/calendar-rcal-01` at `45904654d822f0f05cd91103e97dd3fd10eb8624`. Local prototype. No credentials, API changes, external sends or persistent planner writes.

## Signed-in Calendar

For your actual account, use the usual simulator with the normal testing build via `bash Scripts/run-account-calendar.sh`. See the [Google Calendar simulator guide](GoogleCalendarSimulator.md) for the optional read-only Google connection. The offline lab is a separate opt-in build. Its launch argument has no effect in normal Debug or Release builds. The lab continues to simulate Google Calendar.

## Run the isolated lab locally on a Mac

Run `bash Scripts/preview-calendar-lab.sh` from the repository root. The script builds Debug, verifies the offline origin and sample files, then creates or reuses a dedicated **Rytivo Calendar Lab** iPhone on an installed compatible runtime. It stores that simulator ID in `.build/calendar-lab/simulator-uuid`. Other simulators can stay open. Run the script again after pulling changes. Opening Rytivo from its icon skips the preview launch argument.

### Manual Xcode alternative and checks

1. Open `IOS Frontend/IOS Frontend.xcodeproj` in Xcode with the project’s iOS 26.5 SDK or newer. Select the **IOS Frontend** app scheme, Debug and an iPhone simulator. Use an isolated simulator with synthetic data.
2. For a manual lab build only, append RYTIVO_CALENDAR_LAB to the Debug active compilation conditions for the app and its UI tests, and clear the app’s two Debug fixture exclusions locally. Keep DEBUG enabled. In Run → Arguments Passed On Launch, add exactly `-RYTIVOCalendarLab`. Launch. The Debug dispatcher chooses a separate SwiftUI App before constructing the normal app or starting session restoration. No other preview flag is necessary.
3. The clock is fixed to Wednesday, January 13, 2027 at 1:25 PM Chicago. The system status bar remains the simulator’s own. Primary starts connected for the reference schedule. Google rows come from `Bundle.main` → `Resources/calendar-day.json` with a built-in fallback if absent or invalid. Xcode’s synchronized folder includes the supplied resource and Swift files. Confirm target membership on Mac. Calendars → Try a scenario reports fallback use.
4. Calendars → Original calendar opens the existing UI with disconnected preview stores. Its built-in sample data uses device dates and differs from the lab schedule. Return with Back to Calendar Lab. Quit to discard lab state. Remove the launch argument to restore normal Debug startup. Release excludes the lab Swift code. The ordinary Debug and Release configurations exclude both lab fixtures. Restore the manual overrides when done.
5. To run only the six isolated UI checks, select `RytivoUITests/CalendarSandboxUITests` in Test Navigator with a Debug build. The tests add the flag themselves. They include screenshot attachments for a Mac run. Avoid the separate signed-in E2E suite.

## Walkthrough for simulator QA

These are intended paths from source inspection. No taps, screenshots or user outcomes were measured on Windows.

- On launch, Team meeting should appear at 2 PM in 35 minutes, then Strength training at 5 PM. Earlier today expands Design class. Toggle Pack gym bag independently. Tap the workout to edit. Google and accepted plans resolve to read-only details. The fixture has no provider link.
- Tap Add to calendar once for Maya. Decline removes the invitation. Hide Shared plans first to test View event. Try a scenario offers a second, repeating invitation, cancellation, revocation, a busy overlapping schedule and an empty day. Month view shows up to two marks and the remainder. Use arrows to change month and Today to return in one tap.
- Tap Add event, type a title and tap Save or submit from the keyboard. Choose a time at the end of the agenda opens hourly slots. Add task defaults to Anytime. More options holds private notes and color. Repeats are limited to eight local occurrences. Edits apply to a single occurrence.
- Invite people → select sample followers → Review → Save & send. The picker reuses CalendarSharePerson, CalendarShareScope and the limit of 20. The production picker loads followers from a repository, so this version searches three synthetic followers offline. Only a saved owned UUID can be invited to. No server ID is fabricated. Series sharing starts at the selected occurrence. Reopen to revoke or make private. Try a scenario → Preview a recipient’s calendar derives only from owned plans and explicit grants, independently of the combined agenda.
- Try a scenario → Fail once exercises preservation of a failed save, failed acceptance and partial delivery. Select two people to see the final recipient fail. Retry unsent invitations skips saving and successful recipients. Closing leaves the retry available on the saved plan.
- Calendars and Connected apps share one simulated connection. Check Busy only, hide, disconnect, cancel, reconnect, zero calendars and Campus only. Campus adds multi-day, overlapping and overnight samples. Moving the meeting and cancelling the class replaces the snapshot. Pull to refresh. An incomplete, offline or rate-limited read retains the prior snapshot. Start a four-second refresh, then hide, revoke, disconnect or switch to the fresh member. Check for late rows and compare Completed Google reads before and after navigating while hidden.

## Boundaries and verification

The original PlannerStore syncs scheduled workouts before loading planner entries. PlannerMonthCalendar and PlannerDaySchedule combine own rows with CalendarWorkspaceView’s read-only sharing projections. CalendarSharingStore invalidates its account generation on disconnect. The lab combines separate display projections only in CalendarSandboxStore. Google never enters PlannerStore, invitations, recipient counts, reminders or completion. The lab reuses CalendarReadGate and CalendarMonthPresentation. The reviewed CalendarLabRowView renders timed entries.

Google’s window begins at Chicago midnight on the Monday on or before month start. The upper bound is 42 calendar days later, exclusive. January 2027 spans 2026-12-28 through 2027-02-07. Overlap requires start before the upper bound and end after the lower bound. Hiding cancels the pending task and invalidates its gate. Hidden month changes advance the desired window without reading. Re-enabling refreshes that window. Google reads require connection, visibility and confirmed selection at request, response and snapshot time. Only Primary reads the bundled file.

Windows checks passed for Git whitespace, repository stable IDs, DEBUG guards, balanced delimiters, the row interface, fixture IDs and timing, save-before-send and read-guard source checks. An independent Python calculation checked Monday-first grid coverage and boundary overlap for all 4,800 months from 2000 through 2399. Windows time-zone checks found 23, 24 and 25-hour Chicago days. These checks do not execute Swift.

Both day and updated JSON snapshots come from the synthetic backend reader. No Swift compiler, Xcode, simulator, native UI tests, rendered comparison, localization build, VoiceOver or device checks were available here. Check compact and standard phones, iPad, system dark mode, large text, keyboard focus and Reduce Motion on Mac. Debug copy is primarily English and new strings have no catalog translations. Google consent, errors, follower delivery and account switches are simulated in memory. There is no OAuth, real paging, backoff, backend sharing verification or live synchronization.
