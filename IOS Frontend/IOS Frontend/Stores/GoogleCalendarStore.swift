import Foundation
import Observation

nonisolated enum GoogleCalendarIssue: Error, Equatable {
    case cancelled, reconnect, unavailable, limited, storage, revocation, permission
}

nonisolated struct GoogleCalendarPreferences: Codable, Equatable {
    var selected: [String] = []
    var confirmed = false
    var visible = true
    var busyOnly = false
}

@MainActor
protocol GoogleCalendarConnection: AnyObject {
    var configured: Bool { get }
    func activate(_ owner: Int, origin: String) throws -> GoogleCalendarPreferences?
    func authorize() async throws
    func handleRedirect(_ url: URL)
    func token(refresh: Bool) async throws -> String
    func save(_ preferences: GoogleCalendarPreferences) throws
    func endSession()
    func remove() throws -> String?
    func revoke(_ credential: String) async -> Bool
}

nonisolated protocol GoogleCalendarReading: Sendable {
    func calendars(token: String) async throws -> [GoogleCalendarChoice]
    func events(token: String, calendarIDs: [String], month: Date, busyOnly: Bool,
                timeZone: TimeZone, scope: String) async throws -> [GoogleDayEvent]
}
extension GoogleCalendarReader: GoogleCalendarReading {}

/// External events are an in-memory display layer. No API token or planner
/// repository is available to this store. Reads commit only as whole snapshots.
@Observable @MainActor
final class GoogleCalendarStore {
    private let connection: any GoogleCalendarConnection
    private let reader: any GoogleCalendarReading
    private var owner: Owner?
    private struct Owner: Equatable { let id: Int; let origin: String }
    private var preferences = GoogleCalendarPreferences()
    private(set) var isConnected = false
    private(set) var isConnecting = false
    private(set) var isRevoking = false
    private(set) var loadingChoices = false
    private(set) var isLoading = false
    private(set) var choices: [GoogleCalendarChoice] = []
    private(set) var items: [GoogleDayEvent] = []
    private(set) var issue: GoogleCalendarIssue?
    private(set) var lastUpdated: Date?
    private(set) var revision = UUID()
    private var accountRevision = UUID()
    private var namespace = UUID()
    private var choiceRead = UUID()
    private var eventRead = UUID()
    private var displayedRange: RangeKey?
    private var retryAfter: Date?
    @ObservationIgnored private var activeRead: Task<Void, Never>?
    @ObservationIgnored private var choiceTask: Task<Void, Never>?
    @ObservationIgnored private var expiry: Task<Void, Never>?

    private struct RangeKey: Equatable {
        let month: Date
        let zone: TimeZone
        let firstWeekday: Int
    }

    var configured: Bool { owner != nil && connection.configured }
    var selected: Set<String> { Set(preferences.selected) }
    var confirmed: Bool { preferences.confirmed }
    var isVisible: Bool { isConnected && preferences.visible }
    var isBusyOnly: Bool { preferences.busyOnly }
    var hasHiddenCalendar: Bool { isConnected && (!isVisible || selected.isEmpty) }
    var readIncomplete: Bool {
        (isVisible && (isLoading || lastUpdated == nil || issue != nil)) || issue == .reconnect
    }

    init(connection: any GoogleCalendarConnection, reader: any GoogleCalendarReading = GoogleCalendarReader()) {
        self.connection = connection
        self.reader = reader
    }

    func activate(_ id: Int, origin: String) {
        let next = Owner(id: id, origin: origin)
        guard owner != next else { return }
        endSession()
        guard id > 0, connection.configured else { return }
        owner = next
        do {
            if let saved = try connection.activate(id, origin: origin) {
                preferences = saved
                isConnected = true
            }
        } catch { issue = (error as? GoogleCalendarIssue) ?? .storage }
    }

    func handleRedirect(_ url: URL) {
        if configured && isConnecting { connection.handleRedirect(url) }
    }

    func endSession() {
        // An explicit Rytivo logout forgets this device's grant. Disconnect
        // additionally revokes the project at Google. Normal process exit
        // keeps a grant available for restoration by the same signed-in user.
        if owner != nil && (isConnected || isConnecting) { _ = try? connection.remove() }
        accountRevision = UUID()
        owner = nil
        resetProjection()
        isConnecting = false
        isRevoking = false
        connection.endSession()
    }

    func deleteAccount(_ id: Int, origin: String) {
        guard connection.configured else { return }
        activate(id, origin: origin)
        guard owner == Owner(id: id, origin: origin) else { return }
        let credential = try? connection.remove()
        isConnected = false
        endSession()
        if let credential { Task { [connection] in _ = await connection.revoke(credential) } }
    }

    private func resetProjection() {
        stopEvents()
        choiceRead = UUID()
        choiceTask?.cancel()
        choiceTask = nil
        loadingChoices = false
        choices = []
        issue = nil
        retryAfter = nil
        preferences = GoogleCalendarPreferences()
        isConnected = false
        namespace = UUID()
        revision = UUID()
    }

    func connect() async {
        guard configured, !isConnecting, !isRevoking, !isConnected else { return }
        let account = accountRevision
        isConnecting = true
        issue = nil
        defer { if account == accountRevision { isConnecting = false } }
        do {
            try await connection.authorize()
            guard account == accountRevision else { return }
            resetProjection()
            isConnected = true
            await loadChoices()
        } catch {
            guard account == accountRevision else { return }
            issue = (error as? GoogleCalendarIssue) ?? .unavailable
        }
    }

    func disconnect() async {
        guard configured, !isRevoking, !isConnecting else { return }
        let account = accountRevision
        resetProjection()
        isRevoking = true
        defer { if account == accountRevision { isRevoking = false } }
        do {
            if let token = try connection.remove() {
                let revoked = await connection.revoke(token)
                if account == accountRevision && !revoked { issue = .revocation }
            }
        } catch { issue = .storage }
    }

    func loadChoices() async {
        guard isConnected, !loadingChoices else { return }
        if let retryAfter, Date() < retryAfter { issue = .limited; return }
        let request = UUID()
        choiceRead = request
        loadingChoices = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.choiceRead == request {
                    self.loadingChoices = false
                    self.choiceTask = nil
                }
            }
            do {
                let values = try await self.withToken { token in
                    try await self.reader.calendars(token: token)
                }
                guard self.choiceRead == request else { return }
                self.choices = values
                if self.confirmed {
                    let available = self.selected.intersection(values.map(\.id))
                    if available != self.selected { self.apply(available) }
                }
                if self.issue != .storage && (self.lastUpdated != nil || !self.confirmed) { self.issue = nil }
            } catch {
                guard self.choiceRead == request, !Task.isCancelled else { return }
                self.failed(error)
            }
        }
        choiceTask = task
        await task.value
    }

    private func update(_ change: (inout GoogleCalendarPreferences) -> Void) {
        guard isConnected else { return }
        var updated = preferences
        change(&updated)
        guard updated != preferences else { return }
        stopEvents()
        preferences = updated
        issue = nil
        do { try connection.save(updated) }
        catch { issue = .storage }
        revision = UUID()
    }

    func apply(_ ids: Set<String>) {
        guard ids.count <= 8, ids.isSubset(of: Set(choices.map(\.id))) else { return }
        update { $0.selected = ids.sorted(); $0.confirmed = true }
    }

    func show(_ visible: Bool) { update { $0.visible = visible } }
    func busyOnly(_ enabled: Bool) { update { $0.busyOnly = enabled } }

    private func stopEvents() {
        eventRead = UUID()
        activeRead?.cancel()
        activeRead = nil
        expiry?.cancel()
        expiry = nil
        items = []
        displayedRange = nil
        lastUpdated = nil
        isLoading = false
    }

    private func withToken<T: Sendable>(_ read: @MainActor (String) async throws -> T) async throws -> T {
        for attempt in 0...1 {
            try Task.checkCancellation()
            let token = try await connection.token(refresh: attempt == 1)
            try Task.checkCancellation()
            do { return try await read(token) }
            catch GoogleReadError.unauthorized where attempt == 0 { continue }
        }
        throw GoogleCalendarIssue.reconnect
    }

    private func failed(_ error: Error) {
        switch error {
        case GoogleReadError.unauthorized, GoogleCalendarIssue.reconnect:
            resetProjection()
            do { _ = try connection.remove(); issue = .reconnect }
            catch { issue = .storage }
        case GoogleReadError.forbidden, GoogleCalendarIssue.permission:
            stopEvents()
            choices = []
            issue = .permission
        case GoogleReadError.limited:
            retryAfter = Date().addingTimeInterval(60)
            issue = .limited
        default:
            issue = (error as? GoogleCalendarIssue) ?? .unavailable
        }
    }

    func refresh(month: Date, force: Bool = false) async {
        guard isVisible, confirmed, !preferences.selected.isEmpty, !Task.isCancelled else { return }
        let calendar = Calendar.current
        guard let start = calendar.dateInterval(of: .month, for: month)?.start else { return }
        let range = RangeKey(month: start, zone: calendar.timeZone, firstWeekday: calendar.firstWeekday)
        if displayedRange != range {
            stopEvents()
            displayedRange = range
        }
        if let activeRead { await activeRead.value; return }
        if let retryAfter, Date() < retryAfter { issue = .limited; return }
        if !force, let lastUpdated, Date().timeIntervalSince(lastUpdated) < 60 { return }
        let request = UUID()
        eventRead = request
        let selection = preferences
        let scope = namespace.uuidString
        isLoading = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.eventRead == request {
                    self.isLoading = false
                    self.activeRead = nil
                }
            }
            do {
                let events = try await self.withToken { token in
                    try await self.reader.events(token: token, calendarIDs: selection.selected,
                        month: start, busyOnly: selection.busyOnly, timeZone: range.zone, scope: scope)
                }
                guard self.eventRead == request, !Task.isCancelled else { return }
                guard events.allSatisfy({ selection.selected.contains($0.calendarID)
                    && (!selection.busyOnly || ($0.title == nil && $0.link == nil)) }) else {
                    throw GoogleReadError.malformed
                }
                self.items = events
                self.lastUpdated = Date()
                self.expiry?.cancel()
                self.expiry = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(300)) } catch { return }
                    guard let self, self.displayedRange == range else { return }
                    self.items = []
                    self.lastUpdated = nil
                    self.revision = UUID()
                }
                if self.issue != .storage { self.issue = nil }
            } catch {
                guard self.eventRead == request, !Task.isCancelled else { return }
                self.failed(error)
            }
        }
        activeRead = task
        await task.value
    }
}
