#if DEBUG && RYTIVO_CALENDAR_LAB
import SwiftUI

struct CalendarSandboxEditor: View {
    @Environment(CalendarSandboxStore.self) private var store
    @State private var draft: CalendarSandboxPlan
    @State private var people: Set<Int> = []
    @State private var scope: CalendarShareScope = .occurrence
    @State private var picking = false
    @State private var reviewing = false
    @State private var more = false
    @State private var choosingColor = false
    @State private var confirmDelete = false
    @State private var confirmReinvite = false
    @State private var error = false
    @FocusState private var titleFocused: Bool

    init(plan: CalendarSandboxPlan) {
        _draft = State(initialValue: plan)
    }

    private var saved: Bool { store.plans.contains(where: { $0.id == draft.id }) }
    private var cleanTitle: String { draft.title.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var pending: CalendarSandboxStore.Unsent? { store.unsent[draft.id] }

    var body: some View {
        NavigationStack {
            Group {
                if let pending { retry(pending) }
                else if reviewing { review }
                else { editor }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(pending == nil ? "Cancel" : "Close") { store.sheet = nil }
                }
                if !reviewing && pending == nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(people.isEmpty ? "Save" : "Review") { submit() }
                            .disabled(cleanTitle.isEmpty)
                            .keyboardShortcut(.defaultAction)
                            .accessibilityIdentifier("lab.save")
                    }
                }
            }
            .confirmationDialog("Send a new invitation to a removed follower?", isPresented: $confirmReinvite) {
                Button("Save & send again") { commit(reinvite: true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("They’ll need to accept again. Earlier occurrences stay private.")
            }
            .confirmationDialog("Delete this occurrence?", isPresented: $confirmDelete) {
                Button("Delete", role: .destructive) {
                    store.delete(draft.id)
                    store.sheet = nil
                }
                Button("Cancel", role: .cancel) {}
            }
            .sheet(isPresented: $picking) {
                CalendarSandboxFollowers(selected: $people, existing: store.grants[draft.id] ?? []) {
                    if !people.isEmpty && !cleanTitle.isEmpty { submit() }
                }
            }
            .sheet(isPresented: $choosingColor) {
                PlannerColorPicker(selection: $draft.color, title: draft.title, fallback: PlannerStyle.accentText)
            }
            .task { if !saved { titleFocused = true } }
        }
        .presentationDetents([.large])
    }

    private var title: LocalizedStringKey {
        if pending != nil { return "Event saved" }
        if reviewing { return "Review invitation" }
        switch draft.kind {
        case .task: return saved ? "Edit task" : "Add task"
        case .event: return saved ? "Edit event" : "Add event"
        case .workout: return "Edit workout"
        }
    }

    private var editor: some View {
        Form {
            if error { saveFailure }
            Section {
                TextField("Title", text: $draft.title)
                    .font(.community(.title3, weight: .semibold))
                    .focused($titleFocused)
                    .onChange(of: draft.title) { _, value in
                        if value.count > 150 { draft.title = String(value.prefix(150)) }
                    }
                    .submitLabel(.done)
                    .onSubmit { submit() }
                    .accessibilityIdentifier("lab.title")
                if draft.kind == .task {
                    Toggle("Completed", isOn: $draft.completed)
                }
            }
            Section {
                DatePicker("Date", selection: $draft.start, displayedComponents: .date)
                if draft.kind != .workout {
                    Toggle(draft.kind == .task ? "Anytime" : "All day", isOn: $draft.untimed)
                }
                if !draft.untimed {
                    DatePicker("Starts", selection: $draft.start, displayedComponents: .hourAndMinute)
                    Picker("Duration", selection: $draft.duration) {
                        ForEach([15, 30, 45, 60, 90, 120], id: \.self) { minutes in
                            Text(CalendarSandboxClock.duration(minutes)).tag(minutes)
                        }
                    }
                }
                if !saved {
                    Picker("Repeat", selection: $draft.repeatDays) {
                        Text("Never").tag(0)
                        Text("Daily").tag(1)
                        Text("Weekly").tag(7)
                    }
                }
                if draft.repeatDays != 0 {
                    Text(saved ? "Changes apply to this occurrence." : "Preview includes eight occurrences.")
                        .font(.community(.footnote)).foregroundStyle(.secondary)
                }
            }
            Section {
                if draft.kind != .task {
                    Button { picking = true } label: {
                        HStack {
                            Label("Invite people", systemImage: "person.badge.plus")
                            Spacer()
                            if !people.isEmpty { Text("\(people.count)") }
                        }.frame(minHeight: 44)
                    }.accessibilityIdentifier("lab.invite")
                }
                DisclosureGroup("More options", isExpanded: $more) {
                    TextField("Private notes", text: $draft.notes, axis: .vertical).lineLimit(2...6)
                    Button { choosingColor = true } label: {
                        HStack {
                            Text("Color")
                            Spacer()
                            if let color = draft.color { Text(color.title) }
                            Circle().fill(draft.color?.tint ?? PlannerStyle.accentText).frame(width: 18, height: 18)
                        }.frame(minHeight: 44)
                    }
                }
            } footer: {
                if people.isEmpty && (store.grants[draft.id] ?? []).isEmpty {
                    Label("Private to you", systemImage: "lock")
                } else if !people.isEmpty {
                    Text("Review who can see this event before sending.")
                }
            }
            if saved {
                sharing
                Section {
                    Button("Delete this occurrence", role: .destructive) { confirmDelete = true }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }

    @ViewBuilder private var sharing: some View {
        let current = store.grants[draft.id] ?? []
        if !current.isEmpty {
            Section("Sharing with") {
                ForEach(store.followers.filter { current.contains($0.id) }) { person in
                    HStack {
                        Text(person.name)
                        Spacer()
                        Button("Revoke", role: .destructive) { store.revoke(draft, person: person.id) }
                            .buttonStyle(.borderless).frame(minHeight: 44)
                    }
                }
                Button("Make this occurrence private", role: .destructive) { store.revoke(draft) }
            }
        }
        if draft.repeatDays != 0 {
            Button("Stop sharing this and future occurrences", role: .destructive) {
                store.revoke(draft, scope: .series)
            }
        }
    }

    private var saveFailure: some View {
        Section {
            Label("Couldn’t save. Your changes are still here.", systemImage: "exclamationmark.circle")
            Button("Retry save") {
                if reviewing { finish() } else { submit() }
            }.disabled(cleanTitle.isEmpty)
        }
    }

    private var review: some View {
        Form {
            if error { saveFailure }
            Section("Event") {
                Text(cleanTitle).font(.community(.headline))
                Text(CalendarSandboxClock.display(draft.start, draft.untimed ? "EEEEyMMMMd" : "EEEyMMMdjm"))
            }
            Section {
                ForEach(store.followers.filter { people.contains($0.id) }) { person in
                    Label(person.name, systemImage: "person")
                }
                if draft.repeatDays > 0 {
                    Picker("Share which dates?", selection: $scope) {
                        ForEach(CalendarShareScope.allCases) { Text($0.title).tag($0) }
                    }.pickerStyle(.inline)
                } else {
                    Text(CalendarShareScope.occurrence.title)
                }
                if scope == .series { Text("Earlier occurrences stay private.") }
                Button("Change event or people") { reviewing = false }
            } header: {
                Text("Invite")
            } footer: {
                Text("Your friend can see this plan and its schedule. Notes and your other calendars stay private.")
            }
            Section {
                Button("Save & send") { finish() }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .accessibilityIdentifier("lab.send")
            }
        }
    }

    private func retry(_ unsent: CalendarSandboxStore.Unsent) -> some View {
        Form {
            Section {
                Label(draft.title, systemImage: "checkmark.circle")
                Text("Your event is saved. Only these invitations still need to be sent.")
                ForEach(store.followers.filter { unsent.people.contains($0.id) }) { Text($0.name) }
                Text(unsent.scope.title)
                Button("Retry unsent invitations") {
                    if store.send(draft.id, to: unsent.people, scope: unsent.scope, reinvite: true) {
                        store.sheet = nil
                    }
                }.accessibilityIdentifier("lab.retrySend")
                Button("Keep event without sending") {
                    store.dismissUnsent(draft.id)
                    store.sheet = nil
                }
            }
        }
    }

    private func submit() {
        guard !cleanTitle.isEmpty else { return }
        titleFocused = false
        if people.isEmpty { commit(reinvite: false) }
        else {
            if draft.repeatDays == 0 { scope = .occurrence }
            reviewing = true
        }
    }

    private func finish() {
        if store.requiresReinvite(draft, people: people, scope: scope) {
            confirmReinvite = true
        } else {
            commit(reinvite: false)
        }
    }

    private func commit(reinvite: Bool) {
        guard !cleanTitle.isEmpty, pending == nil, people.isEmpty || reviewing else { return }
        draft.title = cleanTitle
        guard store.save(draft) else { error = true; return }
        error = false
        if !people.isEmpty {
            guard reviewing, store.send(draft.id, to: people, scope: scope, reinvite: reinvite) else { return }
        }
        store.sheet = nil
    }
}

private struct CalendarSandboxFollowers: View {
    @Environment(CalendarSandboxStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Binding var selected: Set<Int>
    let existing: Set<Int>
    let review: () -> Void
    @State private var query = ""

    private var results: [CalendarSharePerson] {
        store.followers.filter {
            query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) ||
                $0.username.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(results) { person in
                        let chosen = selected.contains(person.id)
                        let sent = existing.contains(person.id)
                        Button {
                            if chosen { selected.remove(person.id) } else { selected.insert(person.id) }
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(person.name).font(.community(.headline))
                                    Text("@" + person.username).font(.community(.caption)).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if sent { Text("Invited") }
                                Image(systemName: sent || chosen ? "checkmark.circle.fill" : "circle")
                            }.frame(minHeight: 50).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).disabled(sent || (!chosen && selected.count >= 20))
                        .accessibilityAddTraits(chosen ? .isSelected : [])
                        .accessibilityIdentifier("lab.person.\(person.id)")
                    }
                    if results.isEmpty { Text("No eligible followers found.") }
                } header: {
                    Text("Choose up to 20 followers")
                } footer: {
                    Text("These are sample followers. No messages will be sent.")
                }
            }
            .searchable(text: $query, prompt: "Search name or username")
            .navigationTitle("Invite people").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(selected.isEmpty ? "Done" : "Review") { dismiss(); review() }.accessibilityIdentifier("lab.peopleDone") }
        }
    }
}
#endif
