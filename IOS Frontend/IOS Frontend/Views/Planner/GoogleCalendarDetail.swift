import Foundation
import SwiftUI

/// A private display row. The month cell gets only the permitted label and
/// schedule. Neither the cell nor the sheet selection holds a provider URL.
struct GoogleCalendarProjection: Identifiable {
    struct Key: Hashable, Identifiable {
        let revision: UUID
        let calendarID: String
        let eventID: String
        let day: String
        var id: String { eventID }

        @MainActor func event(in store: GoogleCalendarStore?) -> GoogleDayEvent? {
            guard let store, store.configured, store.isConnected, store.isVisible,
                  store.revision == revision else { return nil }
            return store.items.first { $0.calendarID == calendarID && $0.id == eventID && $0.day == day }
        }
    }

    let key: Key
    let item: CalendarMonthItem
    let start: Date?
    let end: Date?
    let continues: Bool
    var id: String { item.id }

    @MainActor static func visible(in store: GoogleCalendarStore?) -> [Self] {
        guard let store, store.configured, store.isConnected, store.isVisible else { return [] }
        let revision = store.revision
        let busyOnly = store.isBusyOnly
        var seen = Set<Key>()
        return store.items.compactMap { event in
            let key = Key(revision: revision, calendarID: event.calendarID, eventID: event.id, day: event.day)
            guard seen.insert(key).inserted else { return nil }
            let continues = event.start.map { PlannerStore.dateString($0) < event.day } ?? false
            // The reader already scopes this opaque ID to account, calendar,
            // occurrence and day. Keep raw calendar identifiers out of UI IDs.
            let item = CalendarMonthItem(
                id: event.id, title: title(for: event, busyOnly: busyOnly), date: event.day, time: event.time,
                color: CalendarMonthStyle.googleColor,
                durationMinutes: event.durationMinutes, isEvent: true, isGoogle: true
            )
            return Self(key: key, item: item, start: event.start, end: event.end, continues: continues)
        }
    }

    static func title(for event: GoogleDayEvent, busyOnly: Bool) -> String {
        guard !busyOnly, let title = event.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return String(localized: "Busy", bundle: .app, locale: .app) }
        return title
    }

    /// A local wall time can occur twice on a fall-back day. Use the actual
    /// interval for Now and Earlier today, including events crossing midnight.
    func timing(day: Date, now: Date) -> CalendarAgendaTiming {
        guard item.time != nil else { return .anytime }
        guard Calendar.current.isDate(day, inSameDayAs: now) else { return .scheduled }
        guard let start, let end else {
            return CalendarAgendaTiming.classify(time: item.time, duration: item.durationMinutes,
                                                  timezone: nil, day: day, now: now)
        }
        if end <= now { return .earlier }
        if start <= now { return .happening }
        return .later(Int(ceil(start.timeIntervalSince(now) / 60)))
    }
}

/// Resolve again for display and at the instant of opening a link. A hidden,
/// removed or replaced occurrence cannot keep its old title or launch target.
struct GoogleCalendarDetail: View {
    @Environment(GoogleCalendarStore.self) private var google: GoogleCalendarStore?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    let key: GoogleCalendarProjection.Key

    var body: some View {
        NavigationStack {
            ScrollView {
                if let google, let event = key.event(in: google) {
                    VStack(alignment: .leading, spacing: 16) {
                        Label("View only", systemImage: "lock")
                            .font(.community(.subheadline, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(GoogleCalendarProjection.title(for: event, busyOnly: google.isBusyOnly))
                            .font(.community(.title, weight: .bold))
                            .accessibilityAddTraits(.isHeader)
                        schedule(event)
                        if Self.trustedLink(event, busyOnly: google.isBusyOnly) != nil {
                            Button {
                                guard let current = key.event(in: google),
                                      let url = Self.trustedLink(current, busyOnly: google.isBusyOnly) else { return }
                                openURL(url)
                            } label: {
                                Label("Open in Google Calendar", systemImage: "arrow.up.right.square")
                                    .frame(minHeight: 44)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(24)
                }
            }
            .navigationTitle("Google Calendar")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Close") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder private func schedule(_ event: GoogleDayEvent) -> some View {
        if let start = event.start, let end = event.end {
            Text(interval(start, end))
                .font(.community(.body))
        } else {
            if let date = PlannerWorkoutCompletion.day(from: event.day) {
                Text(date.formatted(.dateTime.weekday(.wide).month(.wide).day().year().locale(.app)))
            }
            if let minutes = PlannerDuration.minutesPastMidnight(event.time) {
                Text(PlannerDuration.clockText(minutesPastMidnight: minutes))
            } else {
                Text("All day")
            }
        }
    }

    private func interval(_ start: Date, _ end: Date) -> String {
        let formatter = DateIntervalFormatter()
        formatter.locale = .app
        formatter.timeZone = .current
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: start, to: end)
    }

    /// Only the canonical single-event destination rebuilt by the reader.
    private static func trustedLink(_ event: GoogleDayEvent, busyOnly: Bool) -> URL? {
        guard !busyOnly, event.title != nil, let url = event.link,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.host == "calendar.google.com",
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              parts.path == "/calendar/event", let query = parts.queryItems, query.count == 1,
              query[0].name == "eid", query[0].value?.isEmpty == false
        else { return nil }
        return url
    }
}
