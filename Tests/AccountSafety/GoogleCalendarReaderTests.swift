import Foundation
import XCTest
@testable import AccountSafety

/// Scripted responses only. No real URLSession, provider credentials or wait timers.
private actor CalendarHTTPFixture {
    struct Reply: Sendable {
        let json: String
        var status = 200
        var headers: [String: String] = [:]
        var changedOrigin = false
    }

    private var replies: [Reply]
    private(set) var requests: [URLRequest] = []
    private(set) var delays: [Duration] = []

    init(_ replies: [Reply]) { self.replies = replies }

    nonisolated var reader: GoogleCalendarReader {
        GoogleCalendarReader(transport: { try await self.send($0) }, sleep: { await self.wait($0) })
    }

    private func wait(_ duration: Duration) { delays.append(duration) }

    private func send(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        guard !replies.isEmpty else { throw URLError(.badServerResponse) }
        let reply = replies.removeFirst()
        let target = reply.changedOrigin ? URL(string: "https://elsewhere.invalid/") : request.url
        guard let target, let response = HTTPURLResponse(
            url: target, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers
        ) else { throw URLError(.badServerResponse) }
        return (Data(reply.json.utf8), response)
    }
}

final class GoogleCalendarReaderTests: XCTestCase {
    private let token = "synthetic-test-only"
    private let zone = TimeZone(identifier: "America/Los_Angeles")!
    private let march = ISO8601DateFormatter().date(from: "2027-03-15T12:00:00Z")!
    private let empty = #"{"items":[]}"#
    private let interval = #""start":{"dateTime":"2027-03-15T10:00:00-07:00"},"end":{"dateTime":"2027-03-15T11:00:00-07:00"}"#

    private func event(_ id: String, _ fields: String = "") -> String {
        let extra = fields.isEmpty ? "" : "," + fields
        return #"{"id":"\#(id)","status":"confirmed",\#(interval)\#(extra)}"#
    }

    private func page(_ items: [String], next: String? = nil) -> String {
        let more = next.map { #","nextPageToken":"\#($0)""# } ?? ""
        return #"{"items":[\#(items.joined(separator: ","))]\#(more)}"#
    }

    private func events(_ http: CalendarHTTPFixture, ids: [String] = ["cal-a"], busy: Bool = false,
                        scope: String = "synthetic-owner", month: Date? = nil,
                        timeZone: TimeZone? = nil) async throws -> [GoogleDayEvent] {
        try await http.reader.events(token: token, calendarIDs: ids, month: month ?? march,
                                     busyOnly: busy, timeZone: timeZone ?? zone, scope: scope)
    }

    private func query(_ request: URLRequest) throws -> [String: String] {
        let url = try XCTUnwrap(request.url)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "www.googleapis.com")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + token)
        XCTAssertFalse(url.absoluteString.contains(token))
        XCTAssertNil(request.httpBody)
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        return Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }

    func testPickerPagesEvenWhenEmptyAndSkipsUnsupportedCalendars() async throws {
        let http = CalendarHTTPFixture([
            .init(json: page([], next: "a+b&c=")),
            .init(json: page([
                #"{"id":"cal-a","summary":"First","primary":true,"accessRole":"owner"}"#,
                #"{"id":"cal-b","summary":"Other","summaryOverride":"School","accessRole":"reader"}"#,
                #"{"id":"cal-c","summary":"Removed","accessRole":"writer","deleted":true}"#,
                #"{"id":"cal-d","summary":"Hidden","accessRole":"reader","hidden":true}"#,
                #"{"id":"cal-e","summary":"Availability","accessRole":"freeBusyReader"}"#,
                #"{"id":"cal-f","summary":"Limited","accessRole":"writerWithoutPrivateAccess"}"#,
                #"{"id":"cal-b","summary":"Duplicate","accessRole":"writer"}"#
            ]))
        ])
        let choices = try await http.reader.calendars(token: token)
        XCTAssertEqual(choices, [
            GoogleCalendarChoice(id: "cal-a", name: "First", primary: true),
            GoogleCalendarChoice(id: "cal-b", name: "School", primary: false),
            GoogleCalendarChoice(id: "cal-f", name: "Limited", primary: false)
        ])
        let requests = await http.requests
        XCTAssertEqual(requests.count, 2)
        for request in requests {
            XCTAssertEqual(request.url?.path, "/calendar/v3/users/me/calendarList")
            XCTAssertEqual(try query(request)["minAccessRole"], "reader")
        }
        XCTAssertEqual(try query(XCTUnwrap(requests.last))["pageToken"], "a+b&c=")
    }

    func testEmptyCalendarAndEventsCollectionsRequireMatchingKindWhenItemsOmitted() async throws {
        let list = #"{"kind":"calendar#calendarList"}"#
        let http = CalendarHTTPFixture([
            .init(json: list),
            .init(json: #"{"kind":"calendar#events","accessRole":"writerWithoutPrivateAccess"}"#),
            .init(json: list)
        ])
        let choices = try await http.reader.calendars(token: token)
        let rows = try await events(http)
        XCTAssertTrue(choices.isEmpty)
        XCTAssertTrue(rows.isEmpty)
        do {
            _ = try await events(http)
            XCTFail("Wrong collection type")
        } catch GoogleReadError.malformed {}
    }

    func testOnlySelectedCalendarsAndBoundedLocalGridAcrossDST() async throws {
        let http = CalendarHTTPFixture([.init(json: page([], next: "next+page")), .init(json: empty)])
        let id = "group+one@example.invalid/#?x=1"
        let untouched = try await events(http, ids: [])
        XCTAssertTrue(untouched.isEmpty)
        _ = try await events(http, ids: [id, id])
        let requests = await http.requests
        XCTAssertEqual(requests.count, 2)
        let first = try XCTUnwrap(requests.first)
        let components = try XCTUnwrap(URLComponents(url: XCTUnwrap(first.url), resolvingAgainstBaseURL: false))
        XCTAssertTrue(components.percentEncodedPath.contains("%2F%23%3F"))
        XCTAssertEqual(components.percentEncodedPath.removingPercentEncoding, "/calendar/v3/calendars/\(id)/events")
        let bounds = try query(first)
        var second = try query(XCTUnwrap(requests.last))
        XCTAssertEqual(second.removeValue(forKey: "pageToken"), "next+page")
        XCTAssertEqual(bounds, second)
        XCTAssertEqual(bounds["singleEvents"], "true")
        XCTAssertEqual(bounds["timeZone"], zone.identifier)
        XCTAssertNil(bounds["syncToken"])
        let fields = try XCTUnwrap(bounds["fields"])
        for excluded in ["description", "location", "attendees", "conferenceData", "organizer"] {
            XCTAssertFalse(fields.contains(excluded))
        }
        let iso = ISO8601DateFormatter()
        let start = try XCTUnwrap(iso.date(from: XCTUnwrap(bounds["timeMin"])))
        let end = try XCTUnwrap(iso.date(from: XCTUnwrap(bounds["timeMax"])))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        XCTAssertEqual(cal.component(.weekday, from: start), Calendar.current.firstWeekday)
        XCTAssertEqual(cal.startOfDay(for: start), start)
        XCTAssertEqual(cal.startOfDay(for: end), end)
        XCTAssertEqual(cal.dateComponents([.day], from: start, to: end).day, 42)
        XCTAssertEqual(end.timeIntervalSince(start), Double((42 * 24 - 1) * 3600))
        let month = try XCTUnwrap(cal.dateInterval(of: .month, for: march))
        XCTAssertLessThanOrEqual(start, month.start)
        XCTAssertGreaterThanOrEqual(end, month.end)
    }

    func testAllDayExclusiveEndOvernightClippingAndMidnight() async throws {
        let http = CalendarHTTPFixture([.init(json: page([
            #"{"id":"break","summary":"Break","start":{"date":"2027-03-13"},"end":{"date":"2027-03-15"}}"#,
            #"{"id":"night","summary":"Night","start":{"dateTime":"2027-03-13T23:30:00-08:00"},"end":{"dateTime":"2027-03-14T03:15:00-07:00"}}"#,
            #"{"id":"late","summary":"Late","start":{"dateTime":"2027-03-14T23:15:00-07:00"},"end":{"dateTime":"2027-03-15T00:00:00-07:00"}}"#
        ]))])
        let rows = try await events(http)
        XCTAssertEqual(rows.map(\.day), ["2027-03-13", "2027-03-13", "2027-03-14", "2027-03-14", "2027-03-14"])
        XCTAssertEqual(rows.map(\.time), [nil, "23:30:00", nil, "00:00:00", "23:15:00"])
        XCTAssertEqual(rows.map(\.durationMinutes), [nil, 30, nil, 135, 45])
        XCTAssertEqual(Set(rows.map(\.id)).count, 5)
        XCTAssertTrue(rows.filter { $0.time == nil }.allSatisfy { $0.start == nil && $0.end == nil })
        let night = rows.filter { $0.title == "Night" }
        let start = try XCTUnwrap(night.first?.start)
        let end = try XCTUnwrap(night.first?.end)
        XCTAssertEqual(night.last?.start, start)
        XCTAssertEqual(night.last?.end, end)
        XCTAssertEqual(end.timeIntervalSince(start), 165 * 60)
    }

    func testOverlappingWindowAndPositiveOffsetDoNotShiftAllDayDates() async throws {
        let http = CalendarHTTPFixture([.init(json: page([
            #"{"id":"span","summary":"Span","start":{"date":"2027-01-01"},"end":{"date":"2027-06-01"}}"#,
            #"{"id":"outside","start":{"date":"2027-01-01"},"end":{"date":"2027-01-02"}}"#,
            #"{"id":"meeting","summary":"Meeting","start":{"dateTime":"2027-03-14T18:45:00.000Z"},"end":{"dateTime":"2027-03-14T19:00:00Z"}}"#
        ]))])
        let rows = try await events(http, timeZone: XCTUnwrap(TimeZone(identifier: "Asia/Kolkata")))
        XCTAssertEqual(rows.filter { $0.title == "Span" }.count, 42)
        XCTAssertEqual(rows.count, 43)
        let timed = try XCTUnwrap(rows.first { $0.title == "Meeting" })
        XCTAssertEqual(timed.day, "2027-03-15")
        XCTAssertEqual(timed.time, "00:15:00")
        let requests = await http.requests
        let url = try XCTUnwrap(requests.first?.url)
        XCTAssertTrue(url.absoluteString.contains("%2B05"))
    }

    func testFallBackOrdersByInstantAndKeepsRepeatedHour() async throws {
        let http = CalendarHTTPFixture([.init(json: page([
            #"{"id":"second","summary":"Later","start":{"dateTime":"2027-11-07T01:10:00-08:00"},"end":{"dateTime":"2027-11-07T01:20:00-08:00"}}"#,
            #"{"id":"first","summary":"Earlier","start":{"dateTime":"2027-11-07T01:50:00-07:00"},"end":{"dateTime":"2027-11-07T01:20:00-08:00"}}"#
        ]))])
        let november = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-11-10T00:00:00Z"))
        let rows = try await events(http, month: november)
        XCTAssertEqual(rows.map(\.title), ["Earlier", "Later"])
        XCTAssertEqual(rows.map(\.durationMinutes), [30, 10])
    }

    func testPrivacyMasksTitlesAndLinksAndBusyOnlyRequestsNeither() async throws {
        let link = #""htmlLink":"https://calendar.google.com/calendar/event?eid=sample_1""#
        let payload = page([
            event("public", #""summary":"Allowed","visibility":"public","# + link),
            event("personal", #""summary":"Secret","visibility":"private","# + link),
            event("confidential", #""summary":"Secret","visibility":"confidential","# + link),
            event("future", #""summary":"Secret","visibility":"unknown","# + link),
            event("redacted", link),
            event("blank", #""summary":"  ","# + link)
        ])
        let http = CalendarHTTPFixture([.init(json: payload), .init(json: payload)])
        let full = try await events(http)
        XCTAssertEqual(full.count, 6)
        XCTAssertEqual(full.compactMap(\.title), ["Allowed"])
        XCTAssertEqual(full.compactMap(\.link).count, 1)
        XCTAssertTrue(full.filter { $0.title == nil }.allSatisfy { $0.link == nil })
        let busy = try await events(http, busy: true)
        XCTAssertEqual(full.map(\.id), busy.map(\.id))
        XCTAssertTrue(busy.allSatisfy { $0.title == nil && $0.link == nil })
        let requests = await http.requests
        let fields = try XCTUnwrap(query(XCTUnwrap(requests.last))["fields"])
        XCTAssertFalse(fields.contains("summary"))
        XCTAssertFalse(fields.contains("htmlLink"))
        XCTAssertFalse(fields.contains("visibility"))
    }

    func testBusyModeSkipsDecodingUnsolicitedDetails() async throws {
        let payload = page([event("masked", #""summary":{},"htmlLink":[],"visibility":7"#)])
        let rows = try await events(CalendarHTTPFixture([.init(json: payload)]), busy: true)
        XCTAssertEqual(rows.count, 1)
        XCTAssertNil(rows.first?.title)
        XCTAssertNil(rows.first?.link)
    }

    func testOnlyCanonicalEventDestinationsSurvive() async throws {
        let links = [
            "https://www.google.com/calendar/event?eid=valid_1",
            "http://calendar.google.com/calendar/event?eid=bad",
            "https://calendar.google.com.other.invalid/calendar/event?eid=bad",
            "https://calendar.google.com@other.invalid/calendar/event?eid=bad",
            "https://calendar.google.com/calendar/event?eid=bad&next=https://other.invalid",
            "https://calendar.google.com/calendar/event?eid=bad#fragment",
            "https://calendar.google.com/url?eid=bad",
            "https://calendar.google.com:444/calendar/event?eid=bad"
        ]
        let items = links.enumerated().map { index, url in
            event("entry\(index)", #""summary":"Example","htmlLink":"\#(url)""#)
        }
        let rows = try await events(CalendarHTTPFixture([.init(json: page(items))]))
        XCTAssertEqual(rows.compactMap { $0.link?.absoluteString }, ["https://calendar.google.com/calendar/event?eid=valid_1"])
    }

    func testMovedInstanceReplacesOriginalAndCancellationOnlyRemovesItsSibling() async throws {
        let original = #""recurringEventId":"lesson","originalStartTime":{"dateTime":"2027-03-15T17:00:00Z"}"#
        let sibling = #""recurringEventId":"lesson","originalStartTime":{"dateTime":"2027-03-16T17:00:00Z"}"#
        let earlier = event("first", original)
        let moved = event("moved", original)
            .replacingOccurrences(of: "T10:", with: "T12:")
            .replacingOccurrences(of: "T11:", with: "T13:")
            .replacingOccurrences(of: "T17:00:00Z", with: "T10:00:00-07:00")
        let cancelled = #"{"id":"cancelled","status":"cancelled",\#(sibling)}"#
        let http = CalendarHTTPFixture([
            .init(json: page([earlier])),
            .init(json: page([earlier, event("second", sibling), event("removed")], next: "two")),
            .init(json: page([moved, cancelled, #"{"id":"removed","status":"cancelled"}"#]))
        ])
        let before = try await events(http)
        let after = try await events(http)
        XCTAssertEqual(before.map(\.time), ["10:00:00"])
        XCTAssertEqual(after.map(\.time), ["12:00:00"])
        XCTAssertEqual(before.map(\.id), after.map(\.id))
    }

    func testNamespaceAndCalendarSeparateIdenticalEvents() async throws {
        let payload = page([event("a"), event("a"), event("b")])
        let http = CalendarHTTPFixture(Array(repeating: .init(json: payload), count: 4))
        let first = try await events(http, ids: ["one", "two"])
        let second = try await events(http, ids: ["one", "two"], scope: "another-account")
        XCTAssertEqual(first.count, 4)
        XCTAssertEqual(Set(first.map(\.calendarID)), ["one", "two"])
        XCTAssertEqual(Set((first + second).map(\.id)).count, 8)
        XCTAssertFalse(second.contains { $0.id.contains("another-account") })
    }

    func testNoPartialSnapshotForBadPageLoopOrLaterCalendarFailure() async throws {
        let first = page([event("earlier")], next: "page-two")
        for invalid in ["{}", "{", first, page([#"{"id":"missing-boundaries"}"#]),
                        page([#"{"id":"bad","start":{"date":"2027-02-30"},"end":{"date":"2027-03-02"}}"#])] {
            let http = CalendarHTTPFixture([.init(json: first), .init(json: invalid)])
            do {
                _ = try await events(http)
                XCTFail("A partial read must never replace a complete snapshot")
            } catch GoogleReadError.malformed {}
        }
        let denied = CalendarHTTPFixture([.init(json: page([event("earlier")])), .init(json: empty, status: 403)])
        do {
            _ = try await events(denied, ids: ["one", "two"])
            XCTFail("A denied selection requires a complete failure")
        } catch GoogleReadError.forbidden {}
    }

    func testUnauthorizedRedirectOrUnexpectedOriginNeverRetries() async throws {
        let replies: [CalendarHTTPFixture.Reply] = [
            .init(json: empty, status: 401),
            .init(json: empty, status: 302, headers: ["Location": "https://other.invalid/"]),
            .init(json: empty, changedOrigin: true),
            .init(json: #"{"accessRole":"freeBusyReader","items":[]}"#)
        ]
        for reply in replies {
            let http = CalendarHTTPFixture([reply, .init(json: empty)])
            do {
                _ = try await events(http)
                XCTFail("Access failure was accepted")
            } catch GoogleReadError.unauthorized {
                XCTAssertEqual(reply.status, 401)
            } catch GoogleReadError.forbidden {
                XCTAssertNotEqual(reply.status, 401)
            }
            let requests = await http.requests
            XCTAssertEqual(requests.count, 1)
        }
    }

    func testRateLimitAndTransientBackoffAreBounded() async throws {
        let rate = #"{"error":{"errors":[{"reason":"userRateLimitExceeded"}]}}"#
        let http = CalendarHTTPFixture([
            .init(json: rate, status: 403), .init(json: empty, status: 503), .init(json: empty)
        ])
        _ = try await events(http)
        let delays = await http.delays
        XCTAssertEqual(delays.count, 2)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(delays.first), .seconds(1))
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(delays.last), .seconds(2))
        let throttled = CalendarHTTPFixture(Array(repeating: .init(json: empty, status: 429), count: 4))
        do {
            _ = try await events(throttled)
            XCTFail("Unbounded retries")
        } catch GoogleReadError.limited {}
        let attempts = await throttled.requests
        XCTAssertEqual(attempts.count, 3)
        let longWait = CalendarHTTPFixture([.init(json: empty, status: 429, headers: ["Retry-After": "120"])])
        do {
            _ = try await events(longWait)
            XCTFail("Do not shorten the provider cooldown")
        } catch GoogleReadError.limited {}
        let waits = await longWait.delays
        XCTAssertTrue(waits.isEmpty)
    }

    func testPageLimitSpansAllCalendars() async throws {
        var replies = [CalendarHTTPFixture.Reply(json: empty)]
        replies += (1...63).map { .init(json: page([], next: "p\($0)")) }
        replies.append(.init(json: empty))
        let http = CalendarHTTPFixture(replies)
        do {
            _ = try await events(http, ids: ["one", "two"])
            XCTFail("Read exceeded the combined page budget")
        } catch GoogleReadError.limited {}
        let requests = await http.requests
        XCTAssertEqual(requests.count, 64)
    }

    func testCancellationEvenIfTransportReturnsASuccessfulResponse() async throws {
        let reader = GoogleCalendarReader(transport: { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            withUnsafeCurrentTask { $0?.cancel() }
            return (Data(#"{"items":[]}"#.utf8), response)
        })
        // Cancel only this child, never the XCTest runner's task.
        let task = Task { try await reader.calendars(token: "synthetic") }
        do {
            _ = try await task.value
            XCTFail("Cancelled data escaped the reader")
        } catch is CancellationError {}
    }

    func testInvalidAuthorizationAndPathStopBeforeHTTP() async throws {
        let http = CalendarHTTPFixture([])
        do {
            _ = try await http.reader.calendars(token: "invalid\r\nX-Other: synthetic")
            XCTFail("Invalid authorization header")
        } catch GoogleReadError.unauthorized {}
        do {
            _ = try await events(http, ids: [".."])
            XCTFail("Invalid path segment")
        } catch GoogleReadError.malformed {}
        let requests = await http.requests
        XCTAssertTrue(requests.isEmpty)
    }
}
