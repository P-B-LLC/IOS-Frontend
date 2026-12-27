import CryptoKit
import Foundation

/// A single calendar-day slice. The full interval is retained for read-only detail.
nonisolated struct GoogleDayEvent: Identifiable, Sendable, Equatable {
    let id: String
    let day: String
    let title: String?
    let time: String?
    let durationMinutes: Int?
    let start: Date?
    let end: Date?
    let link: URL?
    let calendarID: String
}

nonisolated struct GoogleCalendarChoice: Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let primary: Bool
}

nonisolated enum GoogleReadError: Error {
    case unauthorized, forbidden, unavailable, limited, malformed
}

/// Calendar API v3 only. No credentials, pagination cursors or events are stored
/// between calls. A failure on any selected calendar invalidates the entire read.
nonisolated struct GoogleCalendarReader: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    typealias Sleep = @Sendable (Duration) async throws -> Void

    private let transport: Transport
    private let sleep: Sleep

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 18
        let session = URLSession(configuration: configuration)
        self.init(transport: { request in
            let (bytes, response) = try await session.bytes(for: request, delegate: GoogleRedirectBlocker())
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { throw GoogleReadError.unavailable }
            guard response.expectedContentLength <= Self.maxPageBytes else { throw GoogleReadError.limited }
            var data = Data()
            for try await byte in bytes {
                guard data.count < Self.maxPageBytes else { throw GoogleReadError.limited }
                if data.count.isMultiple(of: 8192) { try Task.checkCancellation() }
                data.append(byte)
            }
            return (data, http)
        })
    }

    init(transport: @escaping Transport, sleep: @escaping Sleep = { try await Task.sleep(for: $0) }) {
        self.transport = transport
        self.sleep = sleep
    }

    @concurrent
    func calendars(token: String) async throws -> [GoogleCalendarChoice] {
        var budget = Budget()
        let entries: [ListEntry] = try await pages(
            path: "/users/me/calendarList", kind: "calendar#calendarList", token: token,
            query: [
                "minAccessRole": "reader", "showDeleted": "false", "showHidden": "false",
                "fields": "kind,nextPageToken,items(id,summary,summaryOverride,accessRole,primary,deleted,hidden)"
            ], budget: &budget
        )
        var choices: [GoogleCalendarChoice] = []
        var seen = Set<String>()
        for entry in entries {
            guard entry.deleted != true, entry.hidden != true, Self.readable(entry.accessRole),
                  let id = entry.id, Self.validID(id), !seen.contains(id),
                  let name = Self.clean(entry.summaryOverride) ?? Self.clean(entry.summary) else { continue }
            seen.insert(id)
            choices.append(GoogleCalendarChoice(id: id, name: name, primary: entry.primary == true))
        }
        try Task.checkCancellation()
        return choices
    }

    @concurrent
    func events(token: String, calendarIDs: [String], month: Date, busyOnly: Bool,
                timeZone: TimeZone, scope: String) async throws -> [GoogleDayEvent] {
        try Task.checkCancellation()
        guard !calendarIDs.isEmpty else { return [] }
        guard calendarIDs.count <= 32 else { throw GoogleReadError.limited }
        guard Self.clean(scope) != nil, calendarIDs.allSatisfy(Self.validID) else { throw GoogleReadError.malformed }
        let grid = try GoogleGrid(month: month, zone: timeZone)
        let stamp = "(date,dateTime,timeZone)"
        let details = busyOnly ? "" : ",summary,visibility,htmlLink"
        let query = [
            "timeMin": grid.timeMin, "timeMax": grid.timeMax, "timeZone": timeZone.identifier,
            "singleEvents": "true", "showDeleted": "true",
            "fields": "kind,nextPageToken,accessRole,items(id,status,recurringEventId,originalStartTime\(stamp),start\(stamp),end\(stamp)\(details))"
        ]
        var budget = Budget()
        var result: [GoogleDayEvent] = []
        var seen = Set<String>()
        for id in calendarIDs where seen.insert(id).inserted {
            guard let component = id.addingPercentEncoding(withAllowedCharacters: Self.segment) else {
                throw GoogleReadError.malformed
            }
            let items: [GoogleWireEvent] = try await pages(
                path: "/calendars/\(component)/events", kind: "calendar#events", token: token,
                query: query, includeDetails: !busyOnly, budget: &budget
            )
            try grid.append(items, calendarID: id, scope: scope, to: &result)
        }
        result.sort { lhs, rhs in
            if lhs.day != rhs.day { return lhs.day < rhs.day }
            if let a = lhs.start, let b = rhs.start, a != b { return a < b }
            if (lhs.start == nil) != (rhs.start == nil) { return lhs.start == nil }
            return lhs.id < rhs.id
        }
        try Task.checkCancellation()
        return result
    }

    private static let segment = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
    private static let maxPageBytes = 2 * 1024 * 1024

    fileprivate static func clean(_ value: String?) -> String? {
        guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    fileprivate static func validID(_ id: String) -> Bool {
        id.utf8.count <= 1024 && clean(id) == id && id != "." && id != ".." &&
            id.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private static func readable(_ role: String?) -> Bool {
        role == "reader" || role == "writerWithoutPrivateAccess" || role == "writer" || role == "owner"
    }

    private struct ListEntry: Decodable, Sendable {
        let id, summary, summaryOverride, accessRole: String?
        let primary, deleted, hidden: Bool?
    }

    private struct Page<Item: Decodable & Sendable>: Decodable, Sendable {
        let items: [Item]?
        let kind, nextPageToken, accessRole: String?
    }

    private struct Budget {
        var pages = 64
        var retries = 4
        var items = 10_000
        var bytes = 12 * 1024 * 1024
        let deadline = ContinuousClock.now.advanced(by: .seconds(45))
    }

    private func pages<Item: Decodable & Sendable>(
        path: String, kind: String, token: String, query: [String: String],
        includeDetails: Bool = false, budget: inout Budget
    ) async throws -> [Item] {
        guard !token.isEmpty, token.utf8.count <= 8192,
              token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw GoogleReadError.unauthorized }
        var result: [Item] = []
        let decoder = JSONDecoder()
        decoder.userInfo[GoogleWireEvent.includeDetails] = includeDetails
        var parameters = query
        parameters["maxResults"] = "250"
        var visited = Set<String>()
        while true {
            try Task.checkCancellation()
            guard budget.pages > 0 else { throw GoogleReadError.limited }
            budget.pages -= 1
            var url = URLComponents()
            url.scheme = "https"
            url.host = "www.googleapis.com"
            url.percentEncodedPath = "/calendar/v3" + path
            url.queryItems = parameters.map { URLQueryItem(name: $0.key, value: $0.value) }
            // Preserve positive offsets and opaque page tokens in form-style query parsers.
            url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            guard let endpoint = url.url else { throw GoogleReadError.malformed }
            var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
            request.httpMethod = "GET"
            request.httpShouldHandleCookies = false
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("no-store", forHTTPHeaderField: "Cache-Control")

            let data = try await get(request, budget: &budget)
            // Empty collections can omit items. Require the expected collection
            // kind or a pagination cursor before accepting such a response.
            guard let page = try? decoder.decode(Page<Item>.self, from: data),
                  page.kind == nil || page.kind == kind,
                  page.items != nil || page.kind == kind || page.nextPageToken != nil else {
                throw GoogleReadError.malformed
            }
            if let role = page.accessRole, !Self.readable(role) { throw GoogleReadError.forbidden }
            let rows = page.items ?? []
            budget.items -= rows.count
            guard budget.items >= 0 else { throw GoogleReadError.limited }
            result.append(contentsOf: rows)
            guard let next = page.nextPageToken else { return result }
            guard Self.clean(next) != nil, next.utf8.count <= 4096,
                  visited.insert(next).inserted else { throw GoogleReadError.malformed }
            parameters["pageToken"] = next
        }
    }

    private func get(_ request: URLRequest, budget: inout Budget) async throws -> Data {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < budget.deadline else { throw GoogleReadError.limited }
            var failure = GoogleReadError.unavailable
            var minimumDelay = 0
            do {
                let (data, response) = try await transport(request)
                try Task.checkCancellation()
                guard response.url == request.url else { throw GoogleReadError.forbidden }
                budget.bytes -= data.count
                guard data.count <= Self.maxPageBytes, budget.bytes >= 0 else { throw GoogleReadError.limited }
                switch response.statusCode {
                case 200: return data
                case 401: throw GoogleReadError.unauthorized
                case 403:
                    guard Self.isRateLimit(data) else { throw GoogleReadError.forbidden }
                    failure = .limited
                case 429: failure = .limited
                case 408, 500, 502, 503, 504: break
                case 300...399, 404, 410: throw GoogleReadError.forbidden
                default: throw GoogleReadError.unavailable
                }
                if let header = response.value(forHTTPHeaderField: "Retry-After") {
                    guard let seconds = Self.retrySeconds(header), seconds <= 5 else { throw failure }
                    minimumDelay = seconds * 1000
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as GoogleReadError {
                throw error
            } catch let error as URLError {
                if Task.isCancelled || error.code == .cancelled { throw CancellationError() }
                guard [.timedOut, .networkConnectionLost, .cannotConnectToHost].contains(error.code) else {
                    throw GoogleReadError.unavailable
                }
            } catch {
                try Task.checkCancellation()
                throw GoogleReadError.unavailable
            }
            guard attempt < 2, budget.retries > 0 else { throw failure }
            let delay = Duration.milliseconds(max(minimumDelay, (1000 << attempt) + Int.random(in: 0...500)))
            guard ContinuousClock.now.advanced(by: delay) < budget.deadline else { throw failure }
            budget.retries -= 1
            attempt += 1
            do { try await sleep(delay) } catch { throw CancellationError() }
        }
    }

    private static func retrySeconds(_ value: String) -> Int? {
        if let seconds = Int(value), seconds >= 0 { return seconds }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss 'GMT'"
        guard let date = format.date(from: value) else { return nil }
        return max(0, Int(ceil(date.timeIntervalSinceNow)))
    }

    private static func isRateLimit(_ data: Data) -> Bool {
        struct Envelope: Decodable {
            struct Failure: Decodable {
                struct Reason: Decodable { let reason: String }
                let errors: [Reason]
            }
            let error: Failure
        }
        let reasons = (try? JSONDecoder().decode(Envelope.self, from: data))?.error.errors ?? []
        return reasons.contains { ["userRateLimitExceeded", "rateLimitExceeded", "quotaExceeded"].contains($0.reason) }
    }
}

/// Even a same-origin redirect must not forward an authorization header.
private nonisolated final class GoogleRedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private nonisolated struct GoogleWireEvent: Decodable, Sendable {
    static let includeDetails = CodingUserInfoKey(rawValue: "google.includeDetails")!
    let id: String
    let status, recurringEventId: String?
    let originalStartTime, start, end: GoogleStamp?
    let title: String?
    let link: URL?

    private enum Key: String, CodingKey {
        case id, status, recurringEventId, originalStartTime, start, end, visibility, summary, htmlLink
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        id = try values.decode(String.self, forKey: .id)
        status = try values.decodeIfPresent(String.self, forKey: .status)
        recurringEventId = try values.decodeIfPresent(String.self, forKey: .recurringEventId)
        originalStartTime = try values.decodeIfPresent(GoogleStamp.self, forKey: .originalStartTime)
        start = try values.decodeIfPresent(GoogleStamp.self, forKey: .start)
        end = try values.decodeIfPresent(GoogleStamp.self, forKey: .end)

        // Ignore unsolicited details even if the server disregards our field mask.
        if decoder.userInfo[Self.includeDetails] as? Bool == true, status != "cancelled" {
            let visibility = try values.decodeIfPresent(String.self, forKey: .visibility)
            if visibility == nil || visibility == "default" || visibility == "public",
               let name = GoogleCalendarReader.clean(try values.decodeIfPresent(String.self, forKey: .summary)) {
                title = name
                link = Self.trustedLink(try values.decodeIfPresent(String.self, forKey: .htmlLink))
                return
            }
        }
        title = nil
        link = nil
    }

    private static func trustedLink(_ raw: String?) -> URL? {
        // Rebuild a single-purpose destination, never open an arbitrary provider URL.
        guard let raw, raw.utf8.count <= 2200,
              raw.range(of: #"\Ahttps://(?:calendar|www)\.google\.com/calendar/(?:u/[0-9]+/)?event/?\?eid=[A-Za-z0-9_-]{1,2048}(?:=|%3[Dd]){0,2}\z"#,
                        options: .regularExpression) != nil,
              let eid = URLComponents(string: raw)?.queryItems?.first?.value else { return nil }
        var url = URLComponents(string: "https://calendar.google.com/calendar/event")
        url?.queryItems = [URLQueryItem(name: "eid", value: eid)]
        return url?.url
    }

    func identity() throws -> String {
        guard GoogleCalendarReader.validID(id) else { throw GoogleReadError.malformed }
        if let recurringEventId {
            guard GoogleCalendarReader.validID(recurringEventId), let originalStartTime else {
                throw GoogleReadError.malformed
            }
            // A moved occurrence keeps its original start. Normalize equivalent offsets.
            let original: String
            switch try originalStartTime.value() {
            case .day(let day): original = day
            case .instant(let date): original = String(date.timeIntervalSince1970.bitPattern)
            }
            return "instance:\(recurringEventId.utf8.count):\(recurringEventId):\(original)"
        }
        guard originalStartTime == nil else { throw GoogleReadError.malformed }
        return "event:" + id
    }
}

private nonisolated struct GoogleStamp: Decodable, Sendable {
    let date, dateTime, timeZone: String?

    enum Value {
        case day(String)
        case instant(Date)
    }

    func value() throws -> Value {
        if let date, dateTime == nil {
            guard date.utf8.count == 10, date.range(of: #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z"#,
                                                    options: .regularExpression) != nil else {
                throw GoogleReadError.malformed
            }
            let parts = date.split(separator: "-").compactMap { Int($0) }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone.gmt
            guard parts.count == 3, DateComponents(year: parts[0], month: parts[1], day: parts[2])
                .isValidDate(in: calendar) else { throw GoogleReadError.malformed }
            return .day(date)
        }
        guard date == nil, let text = dateTime, text.utf8.count <= 40,
              text.range(of: #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]{1,9})?(?:Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])?\z"#,
                         options: .regularExpression) != nil else { throw GoogleReadError.malformed }
        let hasOffset = text.hasSuffix("Z") || text.dropFirst(19).contains(where: { $0 == "+" || $0 == "-" })
        let format = Date.ISO8601FormatStyle(includingFractionalSeconds: text.contains("."))
        guard let instant = try? format.parse(hasOffset ? text : text + "Z") else { throw GoogleReadError.malformed }
        if hasOffset { return .instant(instant) }

        // Explicit zone without offset. A gap or repeated local clock reading
        // cannot uniquely specify an instant, so don't silently choose one.
        guard let timeZone, let zone = TimeZone(identifier: timeZone) else { throw GoogleReadError.malformed }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.gmt
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: instant)
        calendar.timeZone = zone
        let before = instant.addingTimeInterval(-2 * 86400)
        guard let first = calendar.nextDate(after: before, matching: parts, matchingPolicy: .strict,
                                            repeatedTimePolicy: .first),
              first == calendar.nextDate(after: before, matching: parts, matchingPolicy: .strict,
                                         repeatedTimePolicy: .last) else { throw GoogleReadError.malformed }
        let seconds = instant.timeIntervalSince1970
        return .instant(first.addingTimeInterval(seconds - floor(seconds)))
    }
}

private nonisolated struct GoogleGrid {
    private struct Day {
        let key: String
        let start, end: Date
    }

    private let calendar: Calendar
    private let days: [Day]
    let timeMin, timeMax: String

    init(month: Date, zone: TimeZone) throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        cal.firstWeekday = Calendar.current.firstWeekday
        guard let first = cal.dateInterval(of: .month, for: month)?.start else { throw GoogleReadError.malformed }
        let padding = (cal.component(.weekday, from: first) - cal.firstWeekday + 7) % 7
        guard let anchor = cal.date(byAdding: .day, value: -padding, to: first) else {
            throw GoogleReadError.malformed
        }
        let start = cal.startOfDay(for: anchor)
        var current = start
        var grid: [Day] = []
        for _ in 0..<42 {
            guard let interval = cal.dateInterval(of: .day, for: current), interval.end > current else {
                throw GoogleReadError.malformed
            }
            let parts = cal.dateComponents([.year, .month, .day], from: current)
            guard let year = parts.year, let month = parts.month, let day = parts.day else {
                throw GoogleReadError.malformed
            }
            let key = String(format: "%04d-%02d-%02d", year, month, day)
            grid.append(Day(key: key, start: current, end: interval.end))
            current = interval.end
        }
        let iso = ISO8601DateFormatter()
        iso.timeZone = zone
        self.timeMin = iso.string(from: start)
        self.timeMax = iso.string(from: current)
        self.days = grid
        self.calendar = cal
    }

    func append(_ wire: [GoogleWireEvent], calendarID: String, scope: String,
                to rows: inout [GoogleDayEvent]) throws {
        var instances: [String: GoogleWireEvent] = [:]
        var cancelled = Set<String>()
        var deletedIDs = Set<String>()
        for item in wire {
            try Task.checkCancellation()
            let key = try item.identity()
            switch item.status {
            case "cancelled":
                // A deleted event may carry only its provider ID. Exceptions
                // can also identify the same instance under a different ID.
                cancelled.insert(key)
                deletedIDs.insert(item.id)
            case "confirmed", "tentative", nil:
                instances[key] = item
            default: throw GoogleReadError.malformed
            }
        }

        for (key, item) in instances {
            try Task.checkCancellation()
            guard !cancelled.contains(key), !deletedIDs.contains(item.id) else { continue }
            guard let begin = try item.start?.value(), let finish = try item.end?.value() else {
                throw GoogleReadError.malformed
            }
            // A stable, opaque occurrence prefix plus a unique day for SwiftUI.
            let namespace = "google:\(scope.utf8.count):\(scope):\(calendarID.utf8.count):\(calendarID):\(key)"
            let digest = SHA256.hash(data: Data(namespace.utf8))
            let prefix = "google:" + Data(digest).base64EncodedString()
            for day in days {
                let id = prefix + ":" + day.key
                switch (begin, finish) {
                case (.day(let start), .day(let end)) where start < end:
                    guard start <= day.key, day.key < end else { continue }
                    rows.append(GoogleDayEvent(id: id, day: day.key, title: item.title, time: nil, durationMinutes: nil,
                                               start: nil, end: nil, link: item.link, calendarID: calendarID))
                case (.instant(let start), .instant(let end)) where start < end:
                    let from = max(start, day.start)
                    let until = min(end, day.end)
                    guard from < until else { continue }
                    let clock = calendar.dateComponents([.hour, .minute, .second], from: from)
                    let time = String(format: "%02d:%02d:%02d", clock.hour ?? 0, clock.minute ?? 0, clock.second ?? 0)
                    let minutes = Int(ceil(until.timeIntervalSince(from) / 60))
                    rows.append(GoogleDayEvent(id: id, day: day.key, title: item.title, time: time, durationMinutes: minutes,
                                               start: start, end: end, link: item.link, calendarID: calendarID))
                default: throw GoogleReadError.malformed
                }
                guard rows.count <= 20_000 else { throw GoogleReadError.limited }
            }
        }
    }
}
