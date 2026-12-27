#if DEBUG && RYTIVO_CALENDAR_LAB
import SwiftUI

struct CalendarSandboxSettings: View {
    @Environment(CalendarSandboxStore.self) private var store
    @State private var showOriginal = false

    var body: some View {
        @Bindable var store = store
        Form {
            Section {
                Toggle("My Rytivo plans", isOn: $store.showOwn)
                Toggle("Shared plans", isOn: $store.showShared)
            } footer: {
                Text("Hiding a calendar leaves the plans and permissions unchanged.")
            }
            CalendarSandboxGoogleSettings()
            Section {
                NavigationLink { ConnectedAppsView() } label: {
                    Label("Connected apps", systemImage: "square.grid.2x2")
                }
                NavigationLink { CalendarSandboxScenarios() } label: {
                    Label("Try a scenario", systemImage: "switch.2")
                }.accessibilityIdentifier("lab.scenarios")
                Button { showOriginal = true } label: {
                    Label("Original calendar", systemImage: "calendar")
                }.accessibilityIdentifier("lab.original")
            } footer: {
                Text("Calendar Lab • Sample data only. Wednesday, January 13, 2027 at 1:25 PM in Chicago. Changes reset when the app closes.")
            }
        }
        .navigationTitle("Calendars").navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(isPresented: $showOriginal) { CalendarSandboxOriginal() }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { store.sheet = nil }.accessibilityIdentifier("lab.settingsDone")
            }
        }
    }
}

/// The Connected Apps route deliberately skips activity.loadIntegrationStatus.
struct CalendarSandboxConnectedApps: View {
    var body: some View {
        Form { CalendarSandboxGoogleSettings() }
            .navigationTitle("Connected apps")
            .navigationBarTitleDisplayMode(.inline)
    }
}

private struct CalendarSandboxGoogleSettings: View {
    @Environment(CalendarSandboxStore.self) private var store
    @State private var picking = false
    @State private var disconnect = false
    @State private var cancelled = false

    var body: some View {
        @Bindable var google = store.google
        Section {
            if google.connection == .connected {
                Toggle("Show Google Calendar", isOn: $google.visible)
                    .accessibilityIdentifier("lab.visible")
                Toggle("Busy only", isOn: $google.busyOnly)
                    .accessibilityIdentifier("lab.busy")
                Button { picking = true } label: {
                    LabeledContent("Choose calendars", value: google.selection.map(\.rawValue).sorted().joined(separator: ", "))
                }
                .accessibilityIdentifier("lab.choose")
                if !google.visible {
                    Text("Hidden. Refresh pauses until you show this calendar again.")
                } else if google.selection.isEmpty {
                    Text("No calendars selected. Choose a calendar to see events.")
                } else {
                    if google.loading { ProgressView("Loading events…") }
                    if let failure = google.failure {
                        Label(failure, systemImage: "exclamationmark.triangle")
                    }
                    if let updated = google.updated {
                        Text("Last updated \(CalendarSandboxClock.time(updated)) • Chicago")
                            .font(.community(.footnote)).foregroundStyle(.secondary)
                    }
                    Button(google.failure == nil ? "Refresh" : "Retry") { google.refresh() }
                        .disabled(google.loading)
                }
                Button("Disconnect Google Calendar", role: .destructive) { disconnect = true }
                    .accessibilityIdentifier("lab.disconnect")
            } else {
                if google.connection == .revoked {
                    Text("Access was revoked. Reconnect to choose calendars again.")
                }
                Button(google.connection == .revoked ? "Reconnect" : "Connect Google Calendar") {
                    cancelled = false
                    picking = true
                }.accessibilityIdentifier("lab.connect")
            }
            if cancelled { Text("Connection cancelled. No changes made.") }
        } header: {
            Text("Google Calendar • Read only")
        } footer: {
            Text("Only you can see these events. Busy only hides their titles. Hiding keeps the connection. Disconnecting clears the selection and events. This demo uses sample calendars and never contacts Google.")
        }
        .sheet(isPresented: $picking) {
            CalendarSandboxChooser(google: google) { cancelled = true }
        }
        .confirmationDialog("Disconnect Google Calendar?", isPresented: $disconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { google.disconnect() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only Google events will be removed. Your Rytivo plans and invitations stay here.")
        }
    }
}

private struct CalendarSandboxChooser: View {
    typealias Choice = CalendarSandboxGoogle.Choice
    @Environment(\.dismiss) private var dismiss
    let google: CalendarSandboxGoogle
    let cancel: () -> Void
    @State private var selection: Set<Choice>
    @State private var consent: Bool

    init(google: CalendarSandboxGoogle, cancel: @escaping () -> Void) {
        self.google = google
        self.cancel = cancel
        _selection = State(initialValue: google.connection == .connected ? google.selection : [.primary])
        _consent = State(initialValue: google.connection != .connected)
    }

    var body: some View {
        NavigationStack {
            Form {
                if consent {
                    Section {
                        Label("Sample Google account", systemImage: "person.crop.circle")
                        Text("Google can grant read access to all calendars. Rytivo reads only those you select. Only you see event titles and times.")
                        Text("This simulation won’t sign you in or change your Rytivo account. Disconnect anytime in Calendars.")
                        Button("Continue with sample account") { consent = false }
                            .accessibilityIdentifier("lab.consent")
                    }
                } else {
                    Section {
                        ForEach(Choice.allCases, id: \.self) { calendar in
                            Button {
                                if selection.contains(calendar) { selection.remove(calendar) }
                                else { selection.insert(calendar) }
                            } label: {
                                HStack {
                                    Text(calendar.rawValue)
                                    Spacer()
                                    Image(systemName: selection.contains(calendar) ? "checkmark.circle.fill" : "circle")
                                }.frame(minHeight: 44).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            .accessibilityAddTraits(selection.contains(calendar) ? .isSelected : [])
                        }
                    } footer: {
                        Text("Confirm your selection to load events. Choose none to keep the connection without events.")
                    }
                    Button("Confirm selection") {
                        google.confirm(selection)
                        dismiss()
                    }.accessibilityIdentifier("lab.confirmSelection")
                }
            }
            .navigationTitle(consent ? "Connect Google Calendar" : "Choose calendars")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if google.connection != .connected { cancel() }
                        dismiss()
                    }
                }
            }
        }
    }
}

private struct CalendarSandboxScenarios: View {
    @Environment(CalendarSandboxStore.self) private var store

    var body: some View {
        @Bindable var store = store
        let google = store.google
        Form {
            Section("Fail once") {
                Toggle("Next save", isOn: $store.failSave).accessibilityIdentifier("lab.failSave")
                Toggle("Next invitation acceptance", isOn: $store.failAcceptance)
                    .accessibilityIdentifier("lab.failAccept")
                Toggle("Last recipient on next send", isOn: $store.failSend)
                    .accessibilityIdentifier("lab.failSend")
            }
            Section("Schedule") {
                Button("Show a busy day with an active event") {
                    store.busyDay()
                    store.sheet = nil
                }
                Button("Show an empty day") {
                    store.select(CalendarSandboxClock.adding(1))
                    store.sheet = nil
                }
                Button("Add a repeating invitation") {
                    store.addInvitation()
                    store.sheet = nil
                }
                ForEach(store.pending) { item in
                    Button("Cancel \(item.title)") { store.removeInvitation(item.id) }
                }
                ForEach(store.accepted) { item in
                    Button("Revoke \(item.title)") { store.removeInvitation(item.id) }
                }
            }
            Section("Privacy") {
                Text("Completed Google reads • \(google.snapshotCount)")
                    .accessibilityIdentifier("lab.readCount")
                NavigationLink("Preview a recipient’s calendar") { CalendarSandboxRecipient() }
                if !store.secondMember {
                    Button("Switch to a fresh sample member") { store.switchMember() }
                }
                Text("Switching clears this demo session. Relaunch to restore the original schedule.")
                    .font(.community(.footnote)).foregroundStyle(.secondary)
            }
            if google.connection == .connected && google.visible && !google.selection.isEmpty {
                Section {
                    Button("Move meeting and cancel class / restore") { google.refresh(.changed) }
                    Button("Offline") { google.refresh(.offline) }
                    Button("Incomplete refresh") { google.refresh(.failed) }
                    Button("Rate limited") { google.refresh(.limited) }
                    Button("Start four-second refresh") { google.refresh(.slow) }
                    Button("Revoke Google access", role: .destructive) { google.disconnect(revoked: true) }
                    if google.loading { ProgressView("Loading…") }
                    if let error = google.failure { Text(error) }
                } header: {
                    Text("Google simulation")
                } footer: {
                    if google.usingFallback { Text("Using the built-in sample schedule.") }
                    else { Text("Use Primary for the meeting and class. Campus includes all-day, overlapping and overnight examples.") }
                }
            }
        }
        .navigationTitle("Try a scenario").navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("Done") { store.sheet = nil }.accessibilityIdentifier("lab.scenarioDone") }
    }
}

private struct CalendarSandboxRecipient: View {
    @Environment(CalendarSandboxStore.self) private var store
    @State private var person = 1

    var body: some View {
        let shared = store.recipientRows(person)
        Form {
            Picker("Recipient", selection: $person) {
                ForEach(store.followers) { Text($0.name).tag($0.id) }
            }
            Section {
                if shared.isEmpty { Text("No shared plans") }
                ForEach(shared) { row in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(row.title).font(.community(.headline))
                        Text(CalendarSandboxClock.display(row.start, row.untimed ? "EEEyMMMd" : "EEEyMMMdjm"))
                            .font(.community(.footnote))
                    }
                }
            } header: {
                Text("After acceptance • \(shared.count) plans")
            } footer: {
                Text("Only invited occurrences appear here. Other calendars and private notes are excluded.")
            }
        }
        .navigationTitle("Recipient preview").navigationBarTitleDisplayMode(.inline)
    }
}
#endif
