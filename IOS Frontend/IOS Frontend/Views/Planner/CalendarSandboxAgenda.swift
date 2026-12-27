#if DEBUG && RYTIVO_CALENDAR_LAB
import SwiftUI

struct CalendarSandboxAgenda: View {
    typealias Clock = CalendarSandboxClock
    typealias Style = CalendarSandboxStyle
    @Environment(CalendarSandboxStore.self) private var store
    @Environment(\.dynamicTypeSize) private var type
    let rows: [CalendarSandboxRow]

    var body: some View {
        let day = rows.filter { $0.overlaps(store.day) }
        let timed = day.filter { !$0.untimed }
        let earlier = timed.filter { store.today && $0.end <= Clock.now }
        let upcoming = timed.filter { !store.today || $0.end > Clock.now }
        let tasks = day.filter(\.flexible)
        let allDay = day.filter { $0.untimed && !$0.flexible }
        let next = store.today ? upcoming.first(where: { !$0.completed && $0.start > Clock.now })?.id : nil
        VStack(alignment: .leading, spacing: 10) {
            actions
            feedback
            if !earlier.isEmpty { past(earlier) }
            if !allDay.isEmpty {
                heading("All day")
                ForEach(allDay) { row in
                    Button { store.open(row) } label: {
                        HStack {
                            Text(row.title).font(.community(.headline))
                            Spacer()
                            Text(row.sourceName).font(.community(.footnote)).foregroundStyle(Style.subtle)
                        }.frame(minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain).id(row.id)
                }
            }
            ForEach(upcoming.prefix(2)) { row in
                timedRow(row, emphasized: store.today && (row.id == next || row.start <= Clock.now)).id(row.id)
            }
            if store.today && upcoming.allSatisfy(\.completed) { nextDay }
            if !store.today && day.isEmpty {
                Text("No plans for this day.").foregroundStyle(Style.subtle).padding(.vertical, 14)
            }
            if let first = store.pending.first {
                CalendarSandboxInvite(invitation: first, showCount: true)
            }
            ForEach(upcoming.dropFirst(2)) { row in
                timedRow(row, emphasized: store.today && (row.id == next || row.start <= Clock.now)).id(row.id)
            }
            if !tasks.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    heading("Anytime")
                    ForEach(tasks) { row in task(row).id(row.id) }
                }
            }
            Button("Choose a time") { store.sheet = .slots }
                .font(.community(.footnote)).frame(minHeight: 44)
            if !store.showOwn || !store.showShared {
                Button("Some calendars are hidden") { store.sheet = .settings }.frame(minHeight: 44)
            }
        }
        .font(.community(.subheadline))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var actions: some View {
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8))
                                              : AnyLayout(HStackLayout(spacing: 14))
        return layout {
            Button { store.add(.event) } label: {
                Label("Add event", systemImage: "plus")
            }
            .buttonStyle(CalendarSandboxButton(primary: true, fill: true))
            .accessibilityIdentifier("lab.addEvent")
            .keyboardShortcut("n", modifiers: .command)
            Button("Add task") { store.add(.task) }
                .buttonStyle(CalendarSandboxButton(soft: true, fill: true))
                .accessibilityIdentifier("lab.addTask")
        }
    }

    private func heading(_ label: LocalizedStringKey) -> some View {
        Text(label).foregroundStyle(Style.subtle).font(.community(.footnote)).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var feedback: some View {
        if let notice = store.notice {
            HStack {
                Text(notice).font(.community(.footnote))
                Spacer()
                if store.revealID != nil {
                    Button("View event") { store.reveal() }.frame(minHeight: 44)
                }
                Button { store.notice = nil } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }.accessibilityLabel("Dismiss")
            }
            .padding(.leading, 12).background(Style.soft, in: RoundedRectangle(cornerRadius: 14))
        }
        if let error = store.google.failure {
            HStack {
                Text(error).font(.community(.footnote))
                Spacer()
                Button("Retry") { store.google.refresh() }.frame(minHeight: 44)
            }
        } else if store.google.connection == .revoked {
            Button("Google access ended. Reconnect") { store.sheet = .settings }.frame(minHeight: 44)
        } else if store.google.loading {
            ProgressView("Updating Google Calendar…").font(.community(.footnote))
        }
    }

    @ViewBuilder private func past(_ rows: [CalendarSandboxRow]) -> some View {
        Button { store.earlierOpen.toggle() } label: {
            HStack(spacing: 6) {
                if rows.count == 1 {
                    Text("Earlier today   ·   1 event")
                } else {
                    Text("Earlier today   ·   \(rows.count) events")
                }
                Image(systemName: store.earlierOpen ? "chevron.up" : "chevron.down").font(.caption2)
            }
            .font(.community(.footnote)).foregroundStyle(Style.subtle)
            .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityIdentifier("lab.earlier")
        if store.earlierOpen {
            ForEach(rows) { row in timedRow(row, emphasized: false).id(row.id) }
        }
    }

    private func timedRow(_ row: CalendarSandboxRow, emphasized: Bool) -> some View {
        let time = Clock.time(row.start)
        let formatter = DateFormatter()
        formatter.locale = .app
        let period = [formatter.amSymbol, formatter.pmSymbol].compactMap { $0 }
            .first { !$0.isEmpty && time.hasSuffix($0) } ?? ""
        let digits = String(time.dropLast(period.count)).trimmingCharacters(in: .whitespaces)
        let source: String
        switch row.source {
        case .shared: source = "Shared"
        case .own(_, .workout): source = "Workout"
        default: source = row.sourceName
        }
        let label = row.start < store.day ? Clock.display(row.start, "MMMd") + " " + digits : digits
        let highlight = row.completed ? String(localized: "Completed", bundle: .app, locale: .app)
            : (emphasized ? row.highlight : "")
        return CalendarLabRowView(time: label, period: period, title: row.title,
                                  detail: row.detail, highlight: highlight, source: source,
                                  onOpen: { store.open(row) })
            .overlay(alignment: .trailing) {
                if let color = row.color {
                    Circle().fill(color.tint).frame(width: 9, height: 9)
                        .accessibilityHidden(true).allowsHitTesting(false)
                }
            }
    }

    @ViewBuilder private var nextDay: some View {
        if let next = rows.first(where: { !$0.untimed && !$0.completed && $0.start >= Clock.adding(1) }) {
            Button { store.select(next.start) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Next • \(Clock.display(next.start, "EEE MMMd"))")
                        .font(.community(.footnote)).foregroundStyle(Style.subtle)
                    Text("\(next.title) · \(Clock.time(next.start))").font(.community(.headline))
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).padding(14)
                .background(Style.soft, in: RoundedRectangle(cornerRadius: 16))
            }.buttonStyle(.plain)
        } else {
            Text("No upcoming events").foregroundStyle(Style.subtle).padding(.vertical, 14)
        }
    }

    @ViewBuilder private func task(_ row: CalendarSandboxRow) -> some View {
        if case .own(let id, .task) = row.source {
            HStack(spacing: 0) {
                Button { store.toggleTask(id) } label: {
                    Image(systemName: row.completed ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(row.completed ? PlannerStyle.success : Style.subtle)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(row.completed ? "Mark incomplete" : "Mark complete")
                .accessibilityValue(row.title)
                .accessibilityIdentifier("lab.complete.\(row.title)")
                Button { store.open(row) } label: {
                    HStack {
                        Text(row.title).strikethrough(row.completed)
                        Spacer(minLength: 6)
                        Text(row.sourceName).font(.community(.footnote)).foregroundStyle(Style.subtle)
                    }
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
            }.buttonStyle(.plain).padding(.leading, -12)
        }
    }
}

struct CalendarSandboxInvite: View {
    typealias Clock = CalendarSandboxClock
    typealias Style = CalendarSandboxStyle
    @Environment(CalendarSandboxStore.self) private var store
    @Environment(\.dynamicTypeSize) private var type
    let invitation: CalendarSandboxInvitation
    var showCount = false

    var body: some View {
        let failed = store.failedAcceptance == invitation.id
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8))
                                              : AnyLayout(HStackLayout(spacing: 14))
        VStack(alignment: .leading, spacing: 6) {
            Group {
                if invitation.repeats {
                    Text("\(invitation.owner) invited you   ·   This and future occurrences")
                } else {
                    Text("\(invitation.owner) invited you   ·   One event")
                }
            }.textCase(.uppercase).font(.community(.caption2, weight: .bold))
            Text(invitation.title).font(.community(size: 18, weight: .bold)).foregroundStyle(Style.ink)
            Text("\(Clock.display(invitation.start, "EEE MMMd"))   ·   \(Clock.range(invitation.start, invitation.rows[0].end))")
                .font(.community(.footnote))
            if failed { Text("Couldn’t add this invitation. Try again.").font(.community(.footnote)) }
            layout {
                Button(failed ? "Retry" : "Add to calendar") { store.respond(invitation, accept: true) }
                    .buttonStyle(CalendarSandboxButton(primary: true, fill: true))
                    .accessibilityIdentifier("lab.accept.\(invitation.id)")
                Button("Decline") { store.respond(invitation, accept: false) }
                    .buttonStyle(CalendarSandboxButton(fill: true))
                    .accessibilityIdentifier("lab.decline.\(invitation.id)")
            }.padding(.top, 2)
            if showCount && store.pending.count > 1 {
                Button("All invitations (\(store.pending.count))") { store.sheet = .inbox }
                    .frame(minHeight: 44)
            }
        }
        .foregroundStyle(Style.violet)
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(Style.lilac, in: RoundedRectangle(cornerRadius: 20))
    }
}

/// Resolve by ID on every render so hiding, masking and disconnecting also
/// apply to an already-presented sheet.
struct CalendarSandboxDetails: View {
    @Environment(CalendarSandboxStore.self) private var store
    let id: String

    var body: some View {
        NavigationStack {
            if let row = store.rows.first(where: { $0.id == id }) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Label(row.sourceName, systemImage: "calendar")
                        Text(row.title).font(.community(.title, weight: .bold))
                        Text(CalendarSandboxClock.display(row.start, "EEEEyMMMMd"))
                        if row.untimed {
                            Text("All day")
                            if row.end > CalendarSandboxClock.adding(1, to: row.start) {
                                Text("Through \(CalendarSandboxClock.display(CalendarSandboxClock.adding(-1, to: row.end), "MMMMd"))")
                            }
                        } else {
                            Text(CalendarSandboxClock.range(row.start, row.end))
                            Text("America/Chicago").foregroundStyle(.secondary)
                        }
                        Divider()
                        if case .google = row.source {
                            Label("Private • Read only in Rytivo", systemImage: "lock")
                            Text("Manage this event in Google Calendar.").foregroundStyle(.secondary)
                        } else {
                            Label("Shared plan • View only", systemImage: "lock")
                            Text("This plan doesn’t count toward your tasks.").foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(24)
                }
                .navigationTitle("Event details").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done") { store.sheet = nil } }
            } else {
                ContentUnavailableView("Event unavailable", systemImage: "calendar.badge.exclamationmark")
                    .toolbar { Button("Done") { store.sheet = nil } }
            }
        }.presentationDetents([.medium, .large])
    }
}

struct CalendarSandboxSlots: View {
    @Environment(CalendarSandboxStore.self) private var store

    var body: some View {
        NavigationStack {
            List(0..<24, id: \.self) { hour in
                let date = CalendarSandboxClock.at(hour, on: store.day)
                Button(CalendarSandboxClock.time(date)) { store.add(.event, at: date) }
                    .frame(minHeight: 44)
            }
            .navigationTitle("Choose a time")
            .toolbar { Button("Cancel") { store.sheet = nil } }
        }
    }
}
#endif
