import SwiftUI

private extension GoogleCalendarIssue {
    var message: LocalizedStringKey {
        switch self {
        case .cancelled: "Connection cancelled"
        case .reconnect: "Reconnect Google Calendar"
        case .permission: "Check your Google Calendar permissions."
        case .limited: "Google is busy. Try again in a minute."
        case .unavailable: "Couldn’t refresh Google Calendar."
        case .storage: "Google Calendar settings couldn’t be saved securely."
        case .revocation: "Removed here. Check access in your Google Account."
        }
    }
}

/// Shared by Calendar sources and Connected apps, both in navigation stacks.
struct GoogleCalendarSettingsLink: View {
    @Environment(GoogleCalendarStore.self) private var google
    var body: some View {
        NavigationLink {
            GoogleCalendarSettings()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "calendar")
                    .font(.title3)
                    .foregroundStyle(CalendarMonthStyle.googleColor)
                    .frame(width: 44, height: 44)
                    .background(CalendarMonthStyle.googleColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 14))
                VStack(alignment: .leading, spacing: 4) {
                    Text("Google Calendar").font(.community(.headline))
                    Group {
                        if google.isConnected {
                            if google.isVisible { Text("View only") } else { Text("Hidden") }
                        } else { Text("Connect Google Calendar") }
                    }.font(.community(.footnote)).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.secondary)
            }
            .padding(14).background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("google.settings")
    }
}

struct GoogleCalendarStatusView: View {
    @Environment(GoogleCalendarStore.self) private var google
    @Environment(PlannerStore.self) private var planner
    var body: some View {
        if google.isVisible && google.isLoading {
            ProgressView("Updating Google Calendar…").controlSize(.small).font(.footnote)
        } else if let issue = google.issue, issue != .cancelled {
            VStack(alignment: .leading, spacing: 6) {
                Text(issue.message).font(.community(.footnote))
                if let stamp = google.lastUpdated { GoogleUpdateLabel(stamp: stamp) }
                if google.isVisible && (issue == .unavailable || issue == .limited) {
                    Button("Retry") {
                        Task { await google.refresh(month: planner.visibleMonth, force: true) }
                    }.buttonStyle(CalendarAgendaButton(soft: true))
                } else { GoogleCalendarSettingsLink() }
            }
        }
    }
}

private struct GoogleUpdateLabel: View {
    let stamp: Date
    var body: some View {
        LabeledContent("Last synced", value: stamp.formatted(.dateTime.month().day().hour().minute().locale(.app)))
            .font(.community(.footnote)).foregroundStyle(.secondary)
    }
}

private struct GoogleCalendarSettings: View {
    @Environment(GoogleCalendarStore.self) private var google
    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<String> = []
    @State private var confirmRemoval = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Label("Only you can see these events.", systemImage: "lock")
                    .font(.community(.headline))
                Text("Google grants read access across your calendars. Only the calendars you choose appear here. Rytivo can’t change or share your events.")
                    .font(.community(.subheadline)).foregroundStyle(.secondary)
                if let problem = google.issue {
                    Text(problem.message).font(.community(.subheadline, weight: .semibold))
                    if problem == .revocation {
                        Link("Google Account", destination: URL(string: "https://myaccount.google.com/connections")!)
                    }
                }
                if google.isConnecting || google.isRevoking { ProgressView() }
                if google.isConnected {
                    connected
                } else {
                    Button("Connect Google Calendar") {
                        Task { await google.connect(); resetSelection() }
                    }
                    .buttonStyle(CalendarAgendaButton(primary: true, fill: true))
                    .disabled(google.isConnecting || google.isRevoking)
                    .accessibilityIdentifier("google.connect")
                }
            }
            .padding(20)
        }
        .navigationTitle("Google Calendar")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            resetSelection()
            if google.isConnected { await google.loadChoices(); resetSelection() }
        }
        .onChange(of: google.choices) { _, _ in resetSelection() }
        .onChange(of: google.isConnected) { _, _ in resetSelection() }
        .refreshable { await google.loadChoices() }
        .confirmationDialog("Disconnect Google Calendar?", isPresented: $confirmRemoval, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { Task { await google.disconnect() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes Google events here and revokes this test project’s access on other devices too.")
        }
    }

    private func resetSelection() {
        if google.confirmed { selection = google.selected }
        else { selection = Set(google.choices.filter(\.primary).prefix(1).map(\.id)) }
    }

    @ViewBuilder private var connected: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Show Google Calendar", isOn: Binding(get: { google.isVisible }, set: { google.show($0) }))
            Toggle("Busy only", isOn: Binding(get: { google.isBusyOnly }, set: { google.busyOnly($0) }))
            Text("Hide titles and event links. Turning off the calendar keeps it connected.")
                .font(.community(.footnote)).foregroundStyle(.secondary)
            if let stamp = google.lastUpdated { GoogleUpdateLabel(stamp: stamp) }
        }
        .padding(16).background(CalendarAgendaStyle.soft, in: RoundedRectangle(cornerRadius: 20))
        Text("Choose up to 8 calendars").font(.community(.headline))
        if google.loadingChoices {
            ProgressView()
        } else if google.choices.isEmpty {
            if google.issue == nil { Text("No calendars available") }
            Button("Retry") { Task { await google.loadChoices() } }.buttonStyle(CalendarAgendaButton(soft: true))
        } else {
            VStack(spacing: 0) {
                ForEach(google.choices) { calendar in
                    let included = selection.contains(calendar.id)
                    Button {
                        if included { selection.remove(calendar.id) } else { selection.insert(calendar.id) }
                    } label: {
                        HStack {
                            Image(systemName: included ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(CalendarMonthStyle.googleColor)
                            Text(verbatim: calendar.name).multilineTextAlignment(.leading)
                            Spacer()
                            if calendar.primary { Text("Primary").font(.footnote).foregroundStyle(.secondary) }
                        }
                        .frame(minHeight: 48).contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(included ? .isSelected : [])
                    .buttonStyle(.plain).disabled(!included && selection.count >= 8)
                }
            }
            if selection.isEmpty { Text("No calendars selected").foregroundStyle(.secondary) }
            Button("Save selection") {
                google.apply(selection)
                if google.issue != .storage { dismiss() }
            }
            .buttonStyle(CalendarAgendaButton(primary: true, fill: true))
            .accessibilityIdentifier("google.apply")
        }
        Button("Disconnect Google Calendar", role: .destructive) { confirmRemoval = true }
            .frame(minHeight: 44).disabled(google.isConnecting || google.isRevoking)
    }
}
