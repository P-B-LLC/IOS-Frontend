#if DEBUG && RYTIVO_CALENDAR_LAB
import Foundation
import Observation

/// A single simulated account. The only input is an app-bundled synthetic
/// snapshot. Responses never cross into the planner or calendar sharing stores.
@Observable @MainActor
final class CalendarSandboxGoogle {
    typealias Clock = CalendarSandboxClock
    enum Connection { case connected, disconnected, revoked }
    enum Choice: String, CaseIterable { case primary = "Primary", campus = "Campus" }
    enum Outcome { case success, offline, failed, limited, changed, slow }

    private(set) var connection = Connection.connected
    private(set) var selection: Set<Choice> = [.primary]
    private(set) var loading = false
    private(set) var failure: String?
    private(set) var updated: Date?
    private(set) var usingFallback = false
    private(set) var snapshotCount = 0
    var visible = true {
        didSet {
            guard visible != oldValue else { return }
            if visible { refresh() } else { invalidate() }
        }
    }
    var busyOnly = false

    private var rows: [CalendarSandboxRow] = []
    private var changed = false
    private var range: DateInterval
    private let gate = CalendarReadGate()
    private var activeRequest: Task<Void, Never>?

    init() {
        range = Self.window(Clock.today)
        replaceSnapshot()
    }

    var display: [CalendarSandboxRow] {
        guard connection == .connected, visible, !selection.isEmpty else { return [] }
        guard busyOnly else { return rows }
        return rows.map { original in
            var masked = original
            masked.title = String(localized: "Busy", bundle: .app, locale: .app)
            return masked
        }
    }

    /// Six Monday-first weeks. The upper bound is exclusive. Add calendar
    /// days so a DST transition cannot move either boundary off midnight.
    static func window(_ date: Date) -> DateInterval {
        let calendar = Clock.calendar
        let first = calendar.dateInterval(of: .month, for: date)!.start
        let leading = (calendar.component(.weekday, from: first) - calendar.firstWeekday + 7) % 7
        let monday = Clock.adding(-leading, to: first)
        return DateInterval(start: monday, end: Clock.adding(42, to: monday))
    }

    private var canRead: Bool { visible && connection == .connected && !selection.isEmpty }

    func selectMonth(_ day: Date) {
        let next = Self.window(day)
        guard next != range else { return }
        range = next
        refresh(replacing: true)
    }

    private func invalidate() {
        gate.invalidate()
        activeRequest?.cancel()
        activeRequest = nil
        loading = false
    }

    func disconnect(revoked: Bool = false) {
        invalidate()
        selection.removeAll()
        rows.removeAll()
        connection = revoked ? .revoked : .disconnected
        visible = false
        busyOnly = false
        updated = nil
        failure = nil
        usingFallback = false
        changed = false
        snapshotCount = 0
    }

    func confirm(_ calendars: Set<Choice>) {
        invalidate()
        if connection != .connected { visible = true }
        connection = .connected
        selection = calendars
        rows.removeAll()
        updated = nil
        failure = nil
        usingFallback = false
        refresh()
    }

    func pull() async {
        refresh()
        await activeRequest?.value
    }

    func refresh(_ outcome: Outcome = .success, replacing: Bool = false) {
        guard canRead else { return }
        if loading && !replacing && outcome == .success { return }
        invalidate()
        let request = gate.begin()
        loading = true
        failure = nil
        activeRequest = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(outcome == .slow ? 4000 : 450))
            guard let self, !Task.isCancelled, gate.accepts(request), canRead else { return }
            loading = false
            activeRequest = nil
            // A failed page must never replace the last complete snapshot.
            switch outcome {
            case .offline:
                failure = String(localized: "Offline. Google updates are paused.", bundle: .app, locale: .app)
            case .failed:
                failure = String(localized: "Google couldn’t finish refreshing.", bundle: .app, locale: .app)
            case .limited:
                failure = String(localized: "Google is busy. Try again later.", bundle: .app, locale: .app)
            case .success, .slow, .changed:
                if outcome == .changed { changed.toggle() }
                replaceSnapshot()
            }
        }
    }

    private func replaceSnapshot() {
        guard canRead else { return }
        snapshotCount += 1
        var snapshot: [CalendarSandboxRow] = []
        if selection.contains(.primary) {
            let bundled = Self.fixture(updated: changed)
            usingFallback = bundled == nil
            snapshot = bundled ?? Self.fallback
            if changed && usingFallback {
                // Mutate exactly one occurrence, keeping the provider ID.
                if let index = snapshot.firstIndex(where: { $0.start == Clock.at(10) }) {
                    snapshot.remove(at: index)
                }
                if let index = snapshot.firstIndex(where: { $0.start == Clock.at(14) }) {
                    snapshot[index].start = Clock.at(15)
                    snapshot[index].end = Clock.at(15, 45)
                }
            }
        }
        if selection.contains(.campus) {
            snapshot += [
                CalendarSandboxRow(id: "google:campus:orientation", title: "Orientation",
                                   start: Clock.today, end: Clock.adding(2), source: .google, untimed: true),
                CalendarSandboxRow(id: "google:campus:study", title: "Study group",
                                   start: Clock.at(14, 15), end: Clock.at(15), source: .google),
                CalendarSandboxRow(id: "google:campus:lab", title: "Night lab",
                                   start: Clock.at(23), end: Clock.at(1, on: Clock.adding(1)), source: .google)
            ]
        }
        let unique = Dictionary(snapshot.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        rows = unique.values.filter { $0.end > range.start && $0.start < range.end }
        updated = Clock.now
    }

    private struct Record: Decodable {
        let id, title, start, end, source: String
    }

    private static func fixture(updated: Bool) -> [CalendarSandboxRow]? {
        guard let url = Bundle.main.url(forResource: updated ? "calendar-updated" : "calendar-day", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let records = try? JSONDecoder().decode([Record].self, from: data) else { return nil }
        let iso = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func parse(_ value: String) -> Date? { iso.date(from: value) ?? fractional.date(from: value) }
        var result: [CalendarSandboxRow] = []
        for record in records where record.source.lowercased() == "google" {
            guard !record.id.isEmpty, let start = parse(record.start), let end = parse(record.end),
                  end > start else { return nil }
            let title = record.title.trimmingCharacters(in: .whitespacesAndNewlines)
            result.append(CalendarSandboxRow(id: "google:primary:\(record.id)",
                                             title: title.isEmpty ? String(localized: "Busy", bundle: .app, locale: .app) : title,
                                             start: start, end: end, source: .google))
        }
        return result
    }

    private static var fallback: [CalendarSandboxRow] {
        [
            CalendarSandboxRow(id: "google:primary:class", title: "Design class",
                               start: Clock.at(10), end: Clock.at(11), source: .google),
            CalendarSandboxRow(id: "google:primary:team", title: "Team meeting",
                               start: Clock.at(14), end: Clock.at(14, 45), source: .google)
        ]
    }
}
#endif
