import Foundation
import XCTest
@testable import AccountSafety

@MainActor private final class FakeGoogleConnection: GoogleCalendarConnection {
    let configured = true
    var active: String?
    var grants: [String: GoogleCalendarPreferences] = [:]
    var attempts: [Bool] = []
    var revoked = false
    var consentError: GoogleCalendarIssue?
    func activate(_ owner: Int, origin: String) throws -> GoogleCalendarPreferences? {
        let key = "\(owner)@\(origin)"
        active = key
        return grants[key]
    }
    func authorize() async throws {
        if let consentError { throw consentError }
        try save(GoogleCalendarPreferences())
    }
    func handleRedirect(_ url: URL) {}
    func token(refresh: Bool) async throws -> String {
        attempts.append(refresh)
        guard let active, grants[active] != nil else { throw GoogleCalendarIssue.reconnect }
        return active
    }
    func save(_ preferences: GoogleCalendarPreferences) throws {
        if let active { grants[active] = preferences }
    }
    func endSession() { active = nil }
    func remove() throws -> String? {
        guard let active, grants.removeValue(forKey: active) != nil else { return nil }
        return active
    }
    func revoke(_ credential: String) async -> Bool { revoked = true; return true }
}

private actor CalendarResponses: GoogleCalendarReading {
    private var mode: Mode = .normal
    enum Mode { case normal, delayed, forbidden, unavailable, unauthorized, empty, unexpected }
    private var calls = 0
    private var waiting: CheckedContinuation<Void, Never>?
    private var started: CheckedContinuation<Void, Never>?
    func set(_ mode: Mode) { self.mode = mode }
    func count() -> Int { calls }
    func waitUntilStarted() async {
        if waiting != nil { return }
        await withCheckedContinuation { started = $0 }
    }
    func finish() { waiting?.resume(); waiting = nil }
    func calendars(token: String) async throws -> [GoogleCalendarChoice] {
        [.init(id: "one", name: "One", primary: true), .init(id: "two", name: "Two", primary: false)]
    }
    func events(token: String, calendarIDs: [String], month: Date, busyOnly: Bool,
                timeZone: TimeZone, scope: String) async throws -> [GoogleDayEvent] {
        calls += 1
        switch mode {
        case .delayed:
            await withCheckedContinuation { waiting = $0; started?.resume(); started = nil }
        case .unauthorized: throw GoogleReadError.unauthorized
        case .forbidden: throw GoogleReadError.forbidden
        case .unavailable: throw GoogleReadError.unavailable
        case .empty: return []
        default: break
        }
        return (mode == .unexpected ? ["other"] : calendarIDs).map {
            GoogleDayEvent(id: scope + $0, day: "2026-10-07", title: busyOnly ? nil : "Synthetic " + $0,
                           time: nil, durationMinutes: nil, start: nil, end: nil, link: nil, calendarID: $0)
        }
    }
}

@MainActor final class GoogleCalendarStoreTests: XCTestCase {
    private let origin = "https://a.invalid"
    private let month = Date(timeIntervalSince1970: 1791374400)
    private func setupConnection() async -> (GoogleCalendarStore, FakeGoogleConnection, CalendarResponses) {
        let connection = FakeGoogleConnection()
        let reader = CalendarResponses()
        let store = GoogleCalendarStore(connection: connection, reader: reader)
        store.activate(1, origin: origin)
        await store.connect()
        return (store, connection, reader)
    }

    func testConfirmationAndPrivacyTogglesAreRequestBoundaries() async {
        let (store, _, reader) = await setupConnection()
        await store.refresh(month: month)
        let initial = await reader.count()
        XCTAssertEqual(initial, 0)
        store.apply(["unknown"])
        XCTAssertFalse(store.confirmed)
        store.apply(["one"])
        await store.refresh(month: month)
        XCTAssertEqual(store.items.map(\.calendarID), ["one"])
        await store.refresh(month: month)
        let fresh = await reader.count()
        XCTAssertEqual(fresh, 1)
        store.busyOnly(true)
        XCTAssertTrue(store.items.isEmpty)
        await store.refresh(month: month)
        XCTAssertEqual(store.items.count, 1)
        XCTAssertNil(store.items.first?.title)
        store.show(false)
        await store.refresh(month: month, force: true)
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertTrue(store.hasHiddenCalendar)
        let hidden = await reader.count()
        XCTAssertEqual(hidden, 2)
        store.show(true)
        store.apply([])
        await store.refresh(month: month)
        let empty = await reader.count()
        XCTAssertEqual(empty, 2)
    }

    func testLateSuccessAfterHideSelectionDisconnectAndAccountChangeIsIgnored() async {
        for action in 0..<5 {
            let (store, connection, reader) = await setupConnection()
            store.apply(["one"])
            await reader.set(.delayed)
            let when = month
            let task = Task { await store.refresh(month: when) }
            await reader.waitUntilStarted()
            switch action {
            case 0: store.show(false)
            case 1: store.apply(["two"])
            case 2: await store.disconnect()
            case 3: store.activate(2, origin: origin)
            default: store.activate(1, origin: "https://b.invalid")
            }
            await reader.finish()
            await task.value
            XCTAssertTrue(store.items.isEmpty)
            XCTAssertFalse(store.isLoading)
            XCTAssertNil(store.lastUpdated)
            if action >= 2 {
                XCTAssertFalse(store.isConnected)
                XCTAssertTrue(store.selected.isEmpty)
                XCTAssertTrue(store.choices.isEmpty)
                XCTAssertTrue(connection.grants.isEmpty)
                XCTAssertEqual(connection.revoked, action == 2)
            }
        }
    }

    func testOwnerAndServerMustMatchToRestoreAndLogoutForgetsLocalGrant() async {
        let (store, connection, reader) = await setupConnection()
        store.apply(["one"])
        await store.refresh(month: month)
        let anotherLaunch = GoogleCalendarStore(connection: connection, reader: reader)
        anotherLaunch.activate(2, origin: origin)
        XCTAssertFalse(anotherLaunch.isConnected)
        anotherLaunch.activate(1, origin: "https://b.invalid")
        XCTAssertFalse(anotherLaunch.isConnected)
        anotherLaunch.activate(1, origin: origin)
        XCTAssertEqual(anotherLaunch.selected, ["one"])
        anotherLaunch.endSession()
        XCTAssertTrue(connection.grants.isEmpty)
        XCTAssertFalse(connection.revoked)
        XCTAssertTrue(anotherLaunch.items.isEmpty)
    }

    func testPartialFailuresRetainMatchingSnapshotOnlyAndRevokedAccessClearsIt() async {
        let (store, _, reader) = await setupConnection()
        store.apply(["two"])
        await store.refresh(month: month)
        let previous = store.items
        XCTAssertEqual(previous.count, 1)
        for mode in [CalendarResponses.Mode.unavailable, .unexpected] {
            await reader.set(mode)
            await store.refresh(month: month, force: true)
            XCTAssertEqual(store.items, previous)
            XCTAssertEqual(store.issue, .unavailable)
        }
        await reader.set(.empty)
        await store.refresh(month: month, force: true)
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertNil(store.issue)
        await reader.set(.normal)
        await store.refresh(month: month, force: true)
        await reader.set(.forbidden)
        await store.refresh(month: month, force: true)
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertEqual(store.issue, .permission)
    }

    func testAuthFailureForcesOneRefreshThenRequiresNewConsent() async {
        let (store, connection, reader) = await setupConnection()
        store.apply(["one"])
        await reader.set(.unauthorized)
        await store.refresh(month: month)
        XCTAssertEqual(connection.attempts.suffix(2), [false, true])
        XCTAssertEqual(store.issue, .reconnect)
        XCTAssertFalse(store.isConnected)
        XCTAssertTrue(connection.grants.isEmpty)
        connection.consentError = .cancelled
        await store.connect()
        XCTAssertEqual(store.issue, .cancelled)
        XCTAssertFalse(store.isConnected)
    }

    func testAccountDeletionRevokesAndClearsGoogleData() async {
        let (store, connection, reader) = await setupConnection()
        store.apply(["one"])
        await store.refresh(month: month)
        store.deleteAccount(1, origin: origin)
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertFalse(store.configured)
        XCTAssertTrue(connection.grants.isEmpty)
        for _ in 0..<100 where !connection.revoked { await Task.yield() }
        XCTAssertTrue(connection.revoked)
        let reads = await reader.count()
        XCTAssertEqual(reads, 1)
    }
}
