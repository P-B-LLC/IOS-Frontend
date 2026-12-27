#if DEBUG && RYTIVO_CALENDAR_LAB
import XCTest

/// Run only this class with a Debug app. Every test starts a new isolated lab.
final class CalendarSandboxUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-RYTIVOCalendarLab", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.buttons["lab.calendars"].waitForExistence(timeout: 12))
    }

    override func tearDownWithError() throws { app?.terminate() }

    private func tap(_ identifier: String) {
        let button = app.buttons[identifier].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 5), identifier)
        if !button.isHittable { app.swipeUp() }
        button.tap()
    }

    private func row(_ title: String) -> XCUIElementQuery {
        app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", title))
    }

    private func scenario(_ toggle: String) {
        tap("lab.calendars")
        tap("lab.scenarios")
        let control = app.switches[toggle].firstMatch
        XCTAssertTrue(control.waitForExistence(timeout: 4))
        control.tap()
        tap("lab.scenarioDone")
    }

    private func draft(_ text: String) {
        tap("lab.addEvent")
        let field = app.textFields["lab.title"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(text)
    }

    private func capture(_ title: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = title
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testWeekMonthAndReadOnlyDetails() {
        let meeting = row("Team meeting").firstMatch
        XCTAssertTrue(meeting.isHittable)
        XCTAssertTrue(meeting.label.contains("35"))
        XCTAssertTrue(meeting.label.contains("2:00"))
        XCTAssertFalse(row("Design class").firstMatch.exists)
        capture("Week")
        tap("lab.earlier")
        XCTAssertEqual(row("Design class").count, 1)
        meeting.tap()
        XCTAssertTrue(app.staticTexts["Team meeting"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["lab.invite"].exists)
        XCTAssertFalse(app.buttons["lab.save"].exists)
        tap("Done")
        tap("lab.earlier")
        tap("lab.toggleMonth")
        XCTAssertTrue(app.buttons["lab.next"].waitForExistence(timeout: 4))
        capture("Month")
        tap("lab.next")
        tap("lab.today")
        XCTAssertTrue(meeting.waitForExistence(timeout: 4))
        XCTAssertEqual(row("Team meeting").count, 1)
    }

    func testAcceptanceRetriesOnce() {
        scenario("lab.failAccept")
        tap("lab.accept.run")
        XCTAssertTrue(app.buttons["lab.accept.run"].label.contains("Retry"))
        tap("lab.accept.run")
        XCTAssertTrue(row("Evening run").firstMatch.waitForExistence(timeout: 4))
        XCTAssertEqual(row("Evening run").count, 1)
        XCTAssertFalse(app.buttons["lab.accept.run"].exists)
        capture("Invitation accepted")
    }

    func testSaveFailurePreservesDraft() {
        scenario("lab.failSave")
        draft("Lunch break")
        tap("lab.save")
        XCTAssertTrue(app.buttons["Retry save"].waitForExistence(timeout: 4))
        XCTAssertEqual(app.textFields["lab.title"].value as? String, "Lunch break")
        tap("Retry save")
        XCTAssertTrue(row("Lunch break").firstMatch.waitForExistence(timeout: 4))
        XCTAssertEqual(row("Lunch break").count, 1)
    }

    func testPartialSendDoesNotSaveTwice() {
        scenario("lab.failSend")
        draft("Training group")
        tap("lab.invite")
        tap("lab.person.1")
        tap("lab.person.2")
        tap("lab.peopleDone")
        capture("Sharing review")
        tap("lab.send")
        XCTAssertTrue(app.buttons["lab.retrySend"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts["Leo Rivera"].exists)
        XCTAssertFalse(app.staticTexts["Maya Chen"].exists)
        tap("lab.retrySend")
        XCTAssertTrue(row("Training group").firstMatch.waitForExistence(timeout: 4))
        XCTAssertEqual(row("Training group").count, 1)
    }

    func testHiddenCalendarDoesNotReadWhenChangingMonths() {
        tap("lab.calendars")
        app.switches["lab.visible"].firstMatch.tap()
        tap("lab.scenarios")
        let counter = app.staticTexts["lab.readCount"].firstMatch
        XCTAssertTrue(counter.waitForExistence(timeout: 4))
        let initial = counter.label
        tap("lab.scenarioDone")
        tap("lab.toggleMonth")
        tap("lab.next")
        tap("lab.today")
        XCTAssertFalse(row("Team meeting").firstMatch.exists)
        tap("lab.calendars")
        tap("lab.scenarios")
        XCTAssertTrue(counter.waitForExistence(timeout: 4))
        XCTAssertEqual(counter.label, initial)
    }

    func testBusyOnlyAndDisconnect() {
        tap("lab.calendars")
        app.switches["lab.busy"].firstMatch.tap()
        tap("lab.settingsDone")
        XCTAssertTrue(row("Busy").firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(row("Team meeting").firstMatch.exists)
        tap("lab.calendars")
        tap("lab.disconnect")
        tap("Disconnect")
        XCTAssertTrue(app.buttons["lab.connect"].waitForExistence(timeout: 5))
        tap("lab.settingsDone")
        XCTAssertTrue(row("Strength training").firstMatch.waitForExistence(timeout: 4))
        XCTAssertFalse(row("Busy").firstMatch.exists)
    }
}
#endif
