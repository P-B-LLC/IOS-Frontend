import Foundation
import SwiftUI

/// Followers-only invitation flow. Review is a separate explicit step before
/// access can be granted; selecting a color or recipient never sends anything.
struct CalendarShareSheet: View {
    @Environment(CalendarSharingStore.self) private var sharing
    @Environment(\.dismiss) private var dismiss
    let entry: PlannerEntry
    /// Only the create flow supplies a writer. The ordinary saved-item sheet
    /// retains its existing initializer, management and privacy controls.
    var saveBeforeSending: (@MainActor () async -> (entry: PlannerEntry?, error: String?))? = nil
    @Environment(PlannerStore.self) private var planner: PlannerStore?
    @State private var created: PlannerEntry?
    @State private var missingReceipt = false
    @State private var checkDelivery = false
    @State private var account: Account?

    private struct Account: Equatable {
        let sharing: UUID
        let planner: UUID?
        let scope: EditorDraftRecovery.Scope?
    }

    private var currentAccount: Account {
        Account(sharing: sharing.connectionRevision, planner: planner?.connectionRevision,
                scope: EditorDraftRecovery.shared.scope)
    }

    private var validAccount: Bool { account == currentAccount && sharing.isConnected }
    private var target: PlannerEntry { created ?? entry }
    private var needsSave: Bool { saveBeforeSending != nil && created == nil && !missingReceipt }
    private var offersSeries: Bool {
        target.isRepeating || (needsSave && (entry.repeatEveryDays != nil || !(entry.repeatOnWeekdays ?? []).isEmpty))
    }

    private var actionTitle: LocalizedStringKey {
        if isSaving { return needsSave ? "Saving…" : "Sending invitations…" }
        if !review { return "Review invitation" }
        if needsSave { return "Save & send" }
        return checkDelivery ? "Retry invitations" : "Send invitations"
    }

    private var displayedDate: String {
        guard needsSave, let weekdays = entry.repeatOnWeekdays, !weekdays.isEmpty,
              let date = PlannerEntryEditorView.date(from: entry.date) else { return target.date }
        return PlannerStore.dateString(PlannerRepeatWeekday.firstDate(onOrAfter: date, days: Set(weekdays)))
    }
    @State private var search = ""
    @State private var people: [CalendarSharePerson] = []
    @State private var selected: [Int: CalendarSharePerson] = [:]
    @State private var nextPage: Int?
    @State private var scope: CalendarShareScope = .occurrence
    @State private var sent: [CalendarShareInvitation] = []
    @State private var isLoading = false
    @State private var isSaving = false
    @State private var error: String?
    @State private var review = false
    @State private var sentSuccessfully = false
    @State private var privacyScope: CalendarShareScope?
    @State private var confirmReinvite = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if created != nil && !sentSuccessfully {
                        Label("Event saved", systemImage: "checkmark.circle.fill")
                            .font(.community(.subheadline, weight: .semibold))
                    }
                    Text(target.title).font(.community(.title2, weight: .bold))
                    scheduleSummary
                    if sentSuccessfully {
                        Label("Invitations sent", systemImage: "checkmark.circle.fill")
                        Text("Your followers choose whether to show this plan in their calendars.")
                        Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
                    } else if review {
                        reviewContents
                    } else {
                        Label("Followers", systemImage: "person.2")
                            .font(.community(.headline))
                        Text("Only people who follow you can be invited. Choose up to 20 followers.")
                            .font(.community(.footnote)).foregroundStyle(.secondary)
                        ForEach(people) { person in
                            Button { toggle(person) } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(person.name).font(.community(.headline))
                                        Text("@" + person.username).font(.community(.caption)).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: selected[person.id] == nil ? "circle" : "checkmark.circle.fill")
                                }
                                .frame(minHeight: 58).padding(.horizontal, 12)
                                .background(RoundedRectangle(cornerRadius: 16)
                                    .fill(selected[person.id] == nil ? RytivoSunriseDesign.surface : RepbaseTactileDesign.cardTint))
                                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(RytivoSunriseDesign.border))
                            }
                            .buttonStyle(.plain)
                            .disabled(isSaving || (selected.count >= 20 && selected[person.id] == nil))
                            .accessibilityAddTraits(selected[person.id] == nil ? [] : .isSelected)
                        }
                        if isLoading { ProgressView() }
                        if people.isEmpty && !isLoading {
                            if error == nil {
                                Text("No eligible followers found.").foregroundStyle(.secondary)
                            } else {
                                Button("Retry") { Task { await loadPeople(page: nil) } }
                                    .frame(minHeight: 44)
                            }
                        }
                        if let nextPage {
                            Button("Load more") { Task { await loadPeople(page: nextPage) } }
                                .disabled(isLoading).frame(minHeight: 44)
                        }
                        if offersSeries {
                            Picker("Share which dates?", selection: $scope) {
                                ForEach(CalendarShareScope.allCases) { Text($0.title).tag($0) }
                            }.pickerStyle(.inline)
                        }
                        privacyNotice
                        if !sent.filter(\.isActive).isEmpty { management }
                    }
                    if let error { Text(error).foregroundStyle(.red).font(.community(.footnote)) }
                }.padding(24).disabled(isSaving || missingReceipt)
            }
            .navigationTitle(review ? "Review invitation" : (needsSave ? "Invite people" : "Share item"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }.disabled(isSaving)
                }
            }
            .searchable(text: $search, prompt: "Search name or username")
            .safeAreaInset(edge: .bottom) {
                if !sentSuccessfully && !missingReceipt {
                    Button(actionTitle) {
                        if review { Task { await send() } } else { error = nil; review = true }
                    }
                    .buttonStyle(RepbasePrimaryButtonStyle())
                    .disabled(selected.isEmpty || isSaving || !validAccount)
                    .padding().background(Color(.systemBackground))
                }
            }
            .onAppear { if account == nil { account = currentAccount } }
            .onChange(of: currentAccount) { _, value in
                guard let account, account != value else { return }
                selected = [:]
                people = []
                sent = []
                confirmReinvite = false
                privacyScope = nil
                dismiss()
            }
            .task(id: search) {
                do { try await Task.sleep(for: .milliseconds(300)); await loadPeople(page: nil) }
                catch {}
            }
            .task {
                if account == nil { account = currentAccount }
                await loadSent()
            }
            .confirmationDialog("Re-invite previously declined or removed followers?", isPresented: $confirmReinvite,
                                titleVisibility: .visible) {
                Button("Send invitations") { Task { await send(reinvite: true) } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("They will receive a new invitation and must accept again. Ordinary retries never restore their access.")
            }
            .confirmationDialog("Change who can see this plan?", isPresented: Binding(
                get: { privacyScope != nil }, set: { if !$0 { privacyScope = nil } }
            ), titleVisibility: .visible) {
                Button("Make private", role: .destructive) {
                    guard let chosen = privacyScope else { return }
                    Task { await makePrivate(chosen) }
                }
                Button("Cancel", role: .cancel) { privacyScope = nil }
            }
            .tint(RepbaseTactileDesign.accentText)
            .interactiveDismissDisabled(isSaving)
        }
    }

    private var scheduleSummary: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let date = PlannerEntryEditorView.date(from: displayedDate) {
                Text(date.formatted(.dateTime.weekday(.abbreviated).month(.wide).day().year().locale(.app)))
            } else {
                Text(displayedDate)
            }
            if let time = target.time {
                if let start = PlannerScheduledMoment.resolve(day: displayedDate, time: time,
                                                             zoneIdentifier: target.schedulingTimezone) {
                    Text(formattedTime(start))
                } else {
                    Text(time)
                }
                if let minutes = target.durationMinutes { Text(PlannerDuration.label(minutes)) }
                if let zone = target.schedulingTimezone, !zone.isEmpty { Text(zone) }
            }
        }.font(.community(.subheadline)).foregroundStyle(.secondary)
    }

    private func formattedTime(_ date: Date) -> String {
        var format: Date.FormatStyle = .dateTime.hour().minute().locale(.app)
        format.timeZone = target.schedulingTimezone.flatMap { TimeZone(identifier: $0) } ?? .current
        return date.formatted(format)
    }

    private var reviewContents: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(scope.title).font(.community(.headline))
            if scope == .series {
                Text("Earlier occurrences stay private.").font(.community(.footnote))
            }
            ForEach(selected.values.sorted { $0.id < $1.id }) { Text($0.name) }
            privacyNotice
            Button("Change recipients or dates") { review = false }.frame(minHeight: 44)
        }
    }

    private var privacyNotice: some View {
        Label("Only this plan’s title, time and completion status are shared. Your other plans, notes, subtasks and workout logs stay private.", systemImage: "lock")
            .font(.community(.footnote)).foregroundStyle(.secondary)
    }

    private var management: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Sharing with").font(.community(.headline))
            ForEach(sent.filter(\.isActive)) { share in
                HStack {
                    VStack(alignment: .leading) {
                        Text(share.recipient.name)
                        if share.appliesToSelectedOccurrence == false {
                            Text("This occurrence is private.").font(.community(.caption)).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("Stop sharing", role: .destructive) {
                        Task {
                            guard validAccount, !isSaving else { return }
                            isSaving = true
                            defer { isSaving = false }
                            do { try await sharing.revoke(share.id); await loadSent() }
                            catch { if validAccount { self.error = error.userFacingMessage } }
                        }
                    }.frame(minHeight: 44)
                }
            }
            Button("Make this occurrence private", role: .destructive) { privacyScope = .occurrence }
                .frame(minHeight: 44)
            if target.isRepeating {
                Button("Stop sharing this series", role: .destructive) { privacyScope = .series }
                    .frame(minHeight: 44)
            }
        }
    }

    private func toggle(_ person: CalendarSharePerson) {
        if selected[person.id] == nil { selected[person.id] = person }
        else { selected.removeValue(forKey: person.id) }
    }

    private func loadPeople(page: Int?) async {
        guard validAccount, !review, !sentSuccessfully else { return }
        let query = search
        isLoading = true
        error = nil
        if page == nil { people = []; nextPage = nil }
        defer { if query == search { isLoading = false } }
        do {
            let result = try await sharing.followers(search: query, page: page)
            guard validAccount, !review, !Task.isCancelled, query == search else { return }
            if page == nil { people = result.people }
            else {
                let known = Set(people.map(\.id))
                people += result.people.filter { !known.contains($0.id) }
            }
            nextPage = result.nextPage
        } catch {
            guard validAccount, !review, !Task.isCancelled, query == search else { return }
            self.error = error.userFacingMessage
        }
    }

    private func loadSent() async {
        guard validAccount, let id = target.serverID else { return }
        do {
            let result = try await sharing.sent(for: id)
            guard validAccount, !Task.isCancelled else { return }
            sent = result
        } catch {
            guard validAccount, !Task.isCancelled else { return }
            self.error = error.userFacingMessage
        }
    }

    private func send(reinvite: Bool = false) async {
        guard validAccount, review, !isSaving, !sentSuccessfully, !missingReceipt,
              (1...20).contains(selected.count), !Task.isCancelled else { return }
        isSaving = true
        error = nil
        defer { isSaving = false }

        if needsSave, let saveBeforeSending {
            let reviewedDate = displayedDate
            let result = await saveBeforeSending()
            guard validAccount, !Task.isCancelled else { return }
            if let problem = result.error {
                error = problem
                return
            }
            // Never guess an ID from the visible agenda or rerun a confirmed
            // create. A custom legacy save closure may supply no receipt.
            guard let saved = result.entry, let id = saved.serverID, id > 0, saved.kind == .event else {
                missingReceipt = true
                error = String(localized: "Event saved. Open it in your calendar to invite people.", bundle: .app, locale: .app)
                return
            }
            created = saved
            if saved.date != reviewedDate || saved.title != entry.title ||
                saved.time?.prefix(5) != entry.time?.prefix(5) ||
                saved.durationMinutes != entry.durationMinutes || (scope == .series && !saved.isRepeating) {
                if !saved.isRepeating { scope = .occurrence }
                error = String(localized: "Review the saved details before sending.", bundle: .app, locale: .app)
                return
            }
        }

        guard let id = target.serverID, id > 0, validAccount,
              scope == .occurrence || target.isRepeating else { return }
        do {
            if checkDelivery {
                // A transport error can hide a successful or partial batch.
                // Reconcile the full paginated owner list first. Fail closed
                // if it cannot be loaded, and never retry a confirmed grant.
                let grants = try await sharing.sent(for: id)
                guard validAccount, !Task.isCancelled else { return }
                sent = grants
                for grant in grants where grant.isActive && grant.appliesToSelectedOccurrence != false {
                    if scope == .occurrence || grant.scope == CalendarShareScope.series.rawValue {
                        selected.removeValue(forKey: grant.recipient.id)
                    }
                }
            }
            if !selected.isEmpty {
                guard validAccount, !Task.isCancelled else { return }
                try await sharing.invite(entryID: id, recipients: selected.keys.sorted(),
                                         scope: scope, reinvite: reinvite)
            }
            guard validAccount, !Task.isCancelled else { return }
            sentSuccessfully = true
            if created != nil { dismiss() }
        } catch CalendarShareRequestFailure.requiresExplicitReinvite {
            guard validAccount, !Task.isCancelled else { return }
            confirmReinvite = true
        } catch CalendarShareRequestFailure.scopeConflict {
            guard validAccount, !Task.isCancelled else { return }
            review = false
            self.error = String(localized: "This series is already shared from a later date. Stop sharing the series before choosing an earlier occurrence.", bundle: .app, locale: .app)
        } catch {
            guard validAccount, !Task.isCancelled else { return }
            checkDelivery = true
            self.error = error.userFacingMessage
        }
    }

    private func makePrivate(_ scope: CalendarShareScope) async {
        guard validAccount, let id = target.serverID, !isSaving else { return }
        isSaving = true
        defer { isSaving = false; privacyScope = nil }
        do { try await sharing.makePrivate(entryID: id, scope: scope); await loadSent() }
        catch { if validAccount { self.error = error.userFacingMessage } }
    }
}
