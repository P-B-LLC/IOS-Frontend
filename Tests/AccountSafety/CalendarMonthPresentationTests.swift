import Foundation
import XCTest
@testable import AccountSafety

final class CalendarMonthPresentationTests: XCTestCase {
    private func calendar(firstWeekday: Int = 1) -> Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        value.firstWeekday = firstWeekday
        return value
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, calendar: Calendar) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day))!
    }

    func testSundayFirstNovemberUsesFiveAlignedWeeks() {
        let cal = calendar()
        let days = CalendarMonthPresentation.days(in: date(2026, 11, 20, calendar: cal), calendar: cal)
        XCTAssertEqual(days.count, 35)
        XCTAssertEqual(days.first, date(2026, 11, 1, calendar: cal))
        XCTAssertEqual(days.last, date(2026, 12, 5, calendar: cal))
        XCTAssertEqual(CalendarMonthPresentation.weekdayOrder(firstWeekday: 1), [1, 2, 3, 4, 5, 6, 7])
    }

    func testMondayFirstGridKeepsAdjacentMonthDaysAligned() {
        let cal = calendar(firstWeekday: 2)
        let days = CalendarMonthPresentation.days(in: date(2026, 11, 3, calendar: cal), calendar: cal)
        XCTAssertEqual(days.count, 42)
        XCTAssertEqual(days.first, date(2026, 10, 26, calendar: cal))
        XCTAssertEqual(days.last, date(2026, 12, 6, calendar: cal))
        XCTAssertEqual(CalendarMonthPresentation.weekdayOrder(firstWeekday: 2), [2, 3, 4, 5, 6, 7, 1])
    }

    func testLeapDayAndYearBoundaryAppearExactlyOnce() {
        let cal = calendar()
        let leap = CalendarMonthPresentation.days(in: date(2024, 2, 14, calendar: cal), calendar: cal)
        XCTAssertEqual(leap.filter { cal.isDate($0, inSameDayAs: date(2024, 2, 29, calendar: cal)) }.count, 1)
        let december = CalendarMonthPresentation.days(in: date(2026, 12, 1, calendar: cal), calendar: cal)
        XCTAssertEqual(december.count % 7, 0)
        XCTAssertTrue(december.contains(date(2027, 1, 1, calendar: cal)))
    }

    func testGridUsesLocalCalendarDaysAcrossDaylightSaving() {
        let cal = calendar()
        let days = CalendarMonthPresentation.days(in: date(2026, 11, 3, calendar: cal), calendar: cal)
        for (previous, next) in zip(days, days.dropFirst()) {
            XCTAssertEqual(cal.date(byAdding: .day, value: 1, to: previous), next)
            XCTAssertEqual(cal.component(.hour, from: next), 0)
        }
        XCTAssertEqual(Set(days).count, days.count)
    }

    func testTwoPreviewsKeepCompletedItemsInPlaceAndTieOrderStable() {
        struct Item { let id: Int; let time: String?; let complete: Bool }
        let items = [Item(id: 1, time: "09:00:00", complete: true),
                     Item(id: 2, time: "09:00:00", complete: false),
                     Item(id: 3, time: "10:00:00", complete: false)]
        let preview = CalendarMonthPresentation.previews(items, time: { $0.time })
        XCTAssertEqual(preview.map(\.id), [1, 2])
        XCTAssertTrue(preview[0].complete)
        XCTAssertEqual(CalendarMonthPresentation.previewLimit, 2)
    }

    func testSharedTotalRatherThanTruncatedPayloadDrivesOverflow() {
        XCTAssertEqual(CalendarMonthPresentation.overflow(ownCount: 3, sharedTotal: 100, shown: 2), 101)
        XCTAssertEqual(CalendarMonthPresentation.overflow(ownCount: 0, sharedTotal: 4, shown: 2), 2)
        XCTAssertEqual(CalendarMonthPresentation.overflow(ownCount: 1, sharedTotal: 0, shown: 1), 0)
        XCTAssertEqual(CalendarMonthPresentation.overflow(ownCount: -1, sharedTotal: -1, shown: 2), 0)
    }

    func testHiddenPlansAndIncompleteReadsNeverClaimTheDayIsOpen() {
        for mask in 0..<16 {
            let show = CalendarMonthPresentation.canShowFreeDay(
                hasHiddenCalendars: mask & 1 != 0, filtered: mask & 2 != 0,
                loading: mask & 4 != 0, readFailed: mask & 8 != 0
            )
            XCTAssertEqual(show, mask == 0)
        }
    }

    func testAccountAgendaFollowsTheActualClockAndKeepsUntimedAndForeignPlans() throws {
        let cal = calendar()
        let now = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 12, day: 30, hour: 11, minute: 25)))
        func classify(_ time: String?, duration: Int? = nil, zone: String? = nil, day: Date? = nil) -> CalendarAgendaTiming {
            CalendarAgendaTiming.classify(time: time, duration: duration, timezone: zone, day: day ?? now, now: now, calendar: cal)
        }
        XCTAssertEqual(classify("11:00:00", duration: 25), .earlier)
        XCTAssertEqual(classify("11:00", duration: 26), .happening)
        XCTAssertEqual(classify("11:25"), .happening)
        XCTAssertEqual(classify("12:00"), .later(35))
        XCTAssertEqual(classify("12:00", zone: "America/Los_Angeles"), .later(35))
        XCTAssertEqual(classify("12:00", zone: "Europe/Paris"), .scheduled)
        XCTAssertEqual(classify("08:00", zone: "unknown"), .scheduled)
        XCTAssertEqual(classify(nil), .anytime)
        XCTAssertEqual(classify("25:90"), .anytime)
        let tomorrow = try XCTUnwrap(cal.date(byAdding: .day, value: 1, to: now))
        XCTAssertEqual(classify("08:00", day: tomorrow), .scheduled)
    }

    func testHourlyCreationCannotMoveToAnotherDateOrThroughAMissingHour() throws {
        let cal = calendar()
        let spring = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 3, day: 8)))
        XCTAssertNil(CalendarAgendaTiming.slot(hour: 2, day: spring, calendar: cal))
        XCTAssertNil(CalendarAgendaTiming.slot(hour: 24, day: spring, calendar: cal))
        for hour in [0, 1, 3, 23] {
            let start = try XCTUnwrap(CalendarAgendaTiming.slot(hour: hour, day: spring, calendar: cal))
            XCTAssertTrue(cal.isDate(start, inSameDayAs: spring))
            XCTAssertEqual(cal.component(.hour, from: start), hour)
        }
    }

    func testAccountLaunchAndCalendarStayIndependentFromSampleData() throws {
        let app = "IOS Frontend/IOS Frontend/"
        let live = try source(app + "Views/Planner/PlannerView.swift")
        XCTAssertTrue(live.contains("PlannerAccountAgenda("))
        XCTAssertTrue(live.contains("PlannerWeekHeader("))
        XCTAssertTrue(live.contains("store.saveReportingFailure(entry, steps: steps)"))
        XCTAssertFalse(live.contains("CalendarSandbox"))
        let sandbox = try source(app + "Views/Planner/CalendarSandboxLaunch.swift")
        XCTAssertTrue(sandbox.hasPrefix("#if DEBUG && RYTIVO_CALENDAR_LAB"))
        let launcher = try source("Scripts/run-account-calendar.sh")
        XCTAssertFalse(launcher.contains("-RYTIVOCalendarLab"))
        XCTAssertFalse(launcher.contains("simctl uninstall"))
        XCTAssertFalse(launcher.contains("simctl erase"))
        XCTAssertTrue(launcher.contains("simctl install"))
    }

    private func source(_ path: String) throws -> String {
        let root = try XCTUnwrap(ProcessInfo.processInfo.environment["RYTIVO_TEST_REPOSITORY"])
        return try String(contentsOf: URL(fileURLWithPath: root).appendingPathComponent(path), encoding: .utf8)
    }

    func testInlineMonthPreservesTheRealDayAndOwnedCompletionData() throws {
        let view = try source("IOS Frontend/IOS Frontend/Views/Planner/PlannerView.swift")
        XCTAssertTrue(view.contains("PlannerMonthCalendar(clearedDate:"))
        XCTAssertTrue(view.contains(".safeAreaInset(edge: .top, spacing: 0) { persistentHeader"))
        XCTAssertTrue(view.contains("store.select(date)"))
        XCTAssertTrue(view.contains("reader.scrollTo(\"planner.day\", anchor: .top)"))
        XCTAssertTrue(view.contains("reader.scrollTo(\"planner.month\", anchor: .top)"))
        XCTAssertFalse(view.contains(".sheet(isPresented: $isMonthShown"))
        XCTAssertTrue(view.contains("let counts = store.taskCounts(on: store.selectedDate)"))
        XCTAssertTrue(view.contains("PlannerAgendaOrder.ordered(filtered, time: { $0.time })"))
        XCTAssertTrue(view.contains("guard showsOwnPlans else { return [] }"))
        XCTAssertTrue(view.contains("showsOwn: showsOwnPlans"))
        XCTAssertTrue(view.contains("store.setComplete(entry, !entry.isComplete)"))
    }

    func testSharedProjectionHasNoMutationOrPrivatePlannerFields() throws {
        let style = try source("IOS Frontend/IOS Frontend/Views/Planner/CalendarMonthStyle.swift")
        for forbidden in ["store.setComplete(", "store.save(", "store.delete(", "entry.notes", "entry.subtasks", "entry.workoutID"] {
            XCTAssertFalse(style.contains(forbidden))
        }
        XCTAssertTrue(style.contains("struct CalendarSharedItemRow"))
        XCTAssertTrue(style.contains("person.crop.circle"))
        XCTAssertTrue(style.contains("var schedulingTimezone: String? = nil"))
        XCTAssertTrue(style.contains("parts.append(timezone)"))
        let month = try source("IOS Frontend/IOS Frontend/Views/Planner/PlannerMonthCalendar.swift")
        XCTAssertTrue(month.contains("sharedTotal: additionalCounts[key] ?? shared.count"))
        XCTAssertTrue(month.contains(".accessibilityElement(children: .ignore)"))
        XCTAssertTrue(month.contains("labels += own.map"))
        XCTAssertTrue(month.contains("let own = showsOwn ? store.entries(on: date) : []"))
        let schedule = try source("IOS Frontend/IOS Frontend/Views/Planner/PlannerDaySchedule.swift")
        XCTAssertTrue(schedule.contains("ForEach(PlannerHourAgenda.hours"))
        XCTAssertTrue(schedule.contains("CalendarSharedItemRow(item: shared"))
        XCTAssertTrue(schedule.contains("calendar.timeZone = TimeZone(secondsFromGMT: 0)!"))
    }

    func testSixDecorativeDayColumnSeparatorsOverlayOnlyTheWeeksGrid() throws {
        let month = try source("IOS Frontend/IOS Frontend/Views/Planner/PlannerMonthCalendar.swift")
        let helperRange = try sourceBlock(named: "private var dayColumnSeparators", in: month)
        let helper = String(month[helperRange])
        let compact = helper.filter { !$0.isWhitespace }
        XCTAssertTrue(helper.contains("GeometryReader"))
        XCTAssertTrue(helper.contains("Path"))
        XCTAssertTrue(compact.contains("forcolumnin1..<7"), "Only the six interior column boundaries should be drawn")
        XCTAssertTrue(compact.contains(".size.width*CGFloat(column)/7"))
        XCTAssertTrue(compact.contains(".size.height"))
        XCTAssertTrue(helper.contains(".move(to:"))
        XCTAssertTrue(helper.contains(".addLine(to:"))
        XCTAssertTrue(compact.contains(".stroke(CalendarMonthStyle.border,lineWidth:0.5)"))
        XCTAssertTrue(compact.contains(".allowsHitTesting(false)"), "Decoration must not intercept date-cell taps")
        XCTAssertTrue(compact.contains(".accessibilityHidden(true)"), "Grid lines are not additional VoiceOver elements")

        let weeksRange = try sourceBlock(named: "VStack(spacing: 4)", in: month)
        XCTAssertTrue(month[weeksRange].contains("ForEach(Array(weeks.enumerated())"))
        let afterWeeks = String(month[weeksRange.upperBound...])
        let overlayPattern = #"^\s*\.overlay\s*\{\s*dayColumnSeparators\s*\}"#
        XCTAssertNotNil(afterWeeks.range(of: overlayPattern, options: .regularExpression),
                        "Apply the overlay to the weeks only, not the month header or outer container")
        let allOverlays = try NSRegularExpression(pattern: #"\.overlay\s*\{\s*dayColumnSeparators\s*\}"#)
        XCTAssertEqual(allOverlays.numberOfMatches(in: month, range: NSRange(month.startIndex..., in: month)), 1)
    }

    private func sourceBlock(named name: String, in text: String) throws -> Range<String.Index> {
        let declaration = try XCTUnwrap(text.range(of: name), "Missing source boundary: \(name)")
        let start = try XCTUnwrap(text[declaration.upperBound...].firstIndex(of: "{"))
        var depth = 0
        for index in text[start...].indices {
            if text[index] == "{" { depth += 1 }
            if text[index] == "}" {
                depth -= 1
                if depth == 0 { return start..<text.index(after: index) }
            }
        }
        XCTFail("Unclosed source boundary: \(name)")
        return start..<start
    }
}
