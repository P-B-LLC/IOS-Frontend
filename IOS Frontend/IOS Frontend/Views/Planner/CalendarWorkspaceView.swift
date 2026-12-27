import Foundation
import SwiftUI

/// Shared grants and private provider rows meet only in the display layer.
struct CalendarWorkspaceView: View {
    @Environment(PlannerStore.self) private var planner
    @Environment(CalendarSharingStore.self) private var sharing
    @Environment(GoogleCalendarStore.self) private var google: GoogleCalendarStore?
    @Environment(\.timeZone) private var timeZone
    @Environment(\.scenePhase) private var phase
    @State private var showingInvitations = false
    @State private var showingCalendars = false
    @State private var inboxInSettings = false
    @State private var selectedSharedPlan: SharedCalendarPlan?
    @State private var selectedGoogle: GoogleCalendarProjection.Key?
    @State private var alignedRevision: UUID?
    @State private var navigationRevision = UUID()

    #if DEBUG && RYTIVO_CALENDAR_LAB
    var originalOnly = false
    #endif

    var body: some View {
        #if DEBUG && RYTIVO_CALENDAR_LAB
        if CalendarSandboxLaunch.enabled && !originalOnly {
            CalendarSandboxView()
        } else {
            accountCalendar
        }
        #else
        accountCalendar
        #endif
    }

    private var plannerView: some View {
        PlannerView(
            showsOwnPlans: sharing.showsOwn,
            sharedMonthItems: visibleDays.flatMap(\.items).map(display),
            sharedMonthCounts: Dictionary(uniqueKeysWithValues: visibleDays.map { ($0.date, $0.total) }),
            sharedDayItems: sharing.dayItems.filter { $0.date == selectedDay && sharing.isVisible($0.owner.id) }.map(display),
            sharedIsLoading: sharing.isConnected && (sharing.isLoading || sharing.lastLoadedDay != selectedDay),
            sharedReadFailed: sharing.errorMessage != nil,
            hasHiddenCalendars: !sharing.showsOwn || sharing.people.contains { !sharing.isVisible($0.id) }
                || google?.hasHiddenCalendar == true,
            onOpenCalendars: { showingCalendars = true },
            calendarControls: AnyView(calendarsButton),
            invitationPreview: invitationPreview,
            onSelectShared: { item in
                selectedSharedPlan = sharing.dayItems.first { $0.id == item.sharedID && $0.date == selectedDay }
            },
            googleItems: GoogleCalendarProjection.visible(in: google),
            onSelectGoogle: { key in
                guard key.day == selectedDay, key.event(in: google) != nil else { return }
                selectedGoogle = key
            }
        )
        .environment(\.calendarSharing, sharing)
    }

    private var accountCalendar: some View {
        plannerView
        .task(id: googleReadKey) {
            guard phase == .active else { return }
            await reloadGoogle()
        }
        .task(id: readKey) {
            guard !Task.isCancelled else { return }
            // Restore the selected day once, without fighting subsequent month browsing.
            if alignedRevision != sharing.connectionRevision {
                alignedRevision = sharing.connectionRevision
                if !PlannerStore.isSameMonth(planner.selectedDate, planner.visibleMonth) {
                    planner.select(planner.selectedDate)
                    return
                }
            }
            await reloadSharing()
            if !Task.isCancelled { finishNavigationIfReady() }
        }
        .onChange(of: phase) { _, newPhase in
            if newPhase == .active { Task { await reloadSharing() } }
        }
        .refreshable { await reloadCalendar() }
        .onChange(of: sharing.connectionRevision) { _, _ in
            showingInvitations = false
            showingCalendars = false
            inboxInSettings = false
            selectedSharedPlan = nil
            selectedGoogle = nil
        }
        .onChange(of: selectedGoogleIsCurrent) { _, current in
            if !current { selectedGoogle = nil }
        }
        .onChange(of: sharing.dayItems) { _, items in
            if let selectedSharedPlan {
                self.selectedSharedPlan = items.first { $0.id == selectedSharedPlan.id && $0.date == selectedDay }
            }
        }
        .onChange(of: sharing.destination) { _, target in
            guard let target, let date = PlannerWorkoutCompletion.day(from: target.day) else { return }
            showingInvitations = false
            showingCalendars = false
            planner.select(date)
            // A same-day request also needs a current permission check.
            navigationRevision = UUID()
        }
        .onChange(of: sharing.isLoading) { _, loading in
            if !loading { finishNavigationIfReady() }
        }
        .sheet(isPresented: $showingCalendars, onDismiss: { inboxInSettings = false }) {
            NavigationStack {
                visibilityControls
                    .navigationDestination(isPresented: $inboxInSettings) {
                        CalendarInvitationList()
                    }
            }
            .environment(sharing)
        }
        .sheet(isPresented: $showingInvitations) { CalendarInvitationsView().environment(sharing) }
        .sheet(item: $selectedSharedPlan) { plan in
            if let current = sharing.dayItems.first(where: { $0.id == plan.id && $0.date == selectedDay }) {
                SharedCalendarPlanView(plan: current)
            }
        }
        .sheet(item: $selectedGoogle) { key in
            GoogleCalendarDetail(key: key)
        }
    }

    private var selectedDay: String { PlannerStore.dateString(planner.selectedDate) }

    private var selectedGoogleIsCurrent: Bool {
        guard let selectedGoogle else { return true }
        return selectedGoogle.day == selectedDay && selectedGoogle.event(in: google) != nil
    }

    // Google reads follow the visible month, not day taps, invitations or
    // sharing refreshes. SwiftUI cancels a superseded task on key changes.
    private struct GoogleReadKey: Equatable {
        let month: Date
        let zoneID: String
        let revision: UUID
        let active: Bool
        let visible: Bool
    }

    private var googleReadKey: GoogleReadKey? {
        guard let google, google.configured else { return nil }
        let first = Calendar.current.dateInterval(of: .month, for: planner.visibleMonth)?.start
        return GoogleReadKey(month: first ?? planner.visibleMonth, zoneID: timeZone.identifier, revision: google.revision,
                             active: phase == .active, visible: google.isVisible)
    }

    private var visibleDays: [SharedCalendarMonthDay] {
        #if DEBUG
        if !sharing.isConnected {
            return sharing.monthDays.map { day in
                let items = day.items.filter { sharing.isVisible($0.owner.id) }
                return SharedCalendarMonthDay(date: day.date, total: items.count, items: items)
            }
        }
        #endif
        return sharing.monthDays
    }

    private var readKey: String {
        "\(sharing.connectionRevision)-\(planner.visibleMonth)-\(selectedDay)-\(sharing.hiddenOwnerIDs.sorted())-\(navigationRevision)"
    }

    private func finishNavigationIfReady() {
        guard let target = sharing.destination, !sharing.isLoading, sharing.errorMessage == nil,
              sharing.lastLoadedDay == selectedDay else { return }
        guard target.day == selectedDay else {
            // A subsequent user selection superseded the View event action.
            sharing.finishNavigation(found: true)
            return
        }
        let plan = sharing.dayItems.first { $0.owner.id == target.ownerID && $0.id == target.planID }
        sharing.finishNavigation(found: plan != nil)
        selectedSharedPlan = plan
    }

    private func reloadCalendar() async {
        async let own: Void = planner.refreshScheduledWorkouts()
        async let provider: Void = reloadGoogle(force: true)
        await reloadSharing()
        _ = await (own, provider)
    }

    private func reloadGoogle(force: Bool = false) async {
        guard !Task.isCancelled, let google, google.configured, google.isVisible else { return }
        await google.refresh(month: planner.visibleMonth, force: force)
    }

    private func reloadSharing() async {
        await sharing.refresh(month: planner.visibleMonth, day: planner.selectedDate)
    }

    private var calendarsButton: some View {
        Button { showingCalendars = true } label: {
            ViewThatFits(in: .horizontal) {
                Label("Calendars", systemImage: "calendar")
                    .font(.community(.footnote, weight: .semibold)).fixedSize()
                Image(systemName: "calendar")
            }
            .frame(minWidth: 16)
        }
        .buttonStyle(CalendarAgendaButton())
        .frame(maxWidth: 140, alignment: .trailing)
        .accessibilityLabel("Calendars")
        .accessibilityIdentifier("calendar.sources")
    }

    private var invitationPreview: AnyView? {
        let pending = sharing.pendingInvitations
        guard !pending.isEmpty || sharing.notice != nil || sharing.errorMessage != nil else { return nil }
        return AnyView(VStack(alignment: .leading, spacing: 8) {
            CalendarInvitationFeedback()
            if let invitation = pending.first {
                CalendarInvitationCard(invitation: invitation, count: pending.count) {
                    showingInvitations = true
                }
            }
        }.environment(sharing))
    }

    private var visibilityControls: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                invitationButton
                CalendarSharingReadError()
                ScrollView(.horizontal, showsIndicators: true) {
                    HStack(spacing: 8) {
                        sourceButton(Text("You"), visible: sharing.showsOwn) { sharing.showsOwn.toggle() }
                        ForEach(sharing.people) { person in
                            sourceButton(Text(person.name), visible: sharing.isVisible(person.id)) {
                                sharing.toggle(person.id)
                            }
                        }
                    }.padding(.bottom, 8)
                }
                Text("Hiding a calendar leaves the plans and permissions unchanged.")
                    .font(.community(.footnote)).foregroundStyle(.secondary)
                if google?.configured == true { GoogleCalendarSettingsLink() }
                if sharing.isLoading { ProgressView("Checking invitations…") }
            }.padding(20)
        }
        .navigationTitle("Calendars")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { showingCalendars = false }
            }
        }
        .refreshable {
            async let provider: Void = reloadGoogle(force: true)
            await reloadSharing()
            await provider
        }
    }

    private func sourceButton(_ title: Text, visible: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: visible ? "checkmark.circle.fill" : "circle").accessibilityHidden(true)
                title
            }
            .font(.community(.subheadline, weight: .semibold))
            .padding(.horizontal, 14).frame(minHeight: 44)
            .background(RepbaseTactileDesign.cardTint, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(visible ? .isSelected : [])
    }

    private var invitationButton: some View {
        CalendarInvitationButton(presentation: CalendarInvitationPresentation(
            pendingCount: sharing.pendingInvitations.count, isLoading: sharing.isLoading,
            hasError: sharing.errorMessage != nil, isSupported: sharing.isSupported
        )) { inboxInSettings = true }
    }

    private func display(_ plan: SharedCalendarPlan) -> CalendarMonthItem {
        CalendarMonthItem(id: plan.id, sharedID: plan.id, title: plan.title, date: plan.date,
                          time: plan.time, isComplete: plan.isComplete, color: Self.ownerColor(plan.owner.id),
                          ownerLabel: plan.owner.name, durationMinutes: plan.durationMinutes,
                          schedulingTimezone: plan.schedulingTimezone, category: PlannerCategory(rawValue: plan.category),
                          isEvent: plan.kind == "event")
    }

    static func ownerColor(_ ownerID: Int) -> Color {
        let palette: [PlannerItemColor] = [.lavender, .teal, .sky, .rose, .slate]
        return palette[Int(ownerID.magnitude % UInt(palette.count))].tint
    }
}

struct CalendarInvitationsView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            CalendarInvitationList()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Close") { dismiss() } }
                }
        }
    }
}

private struct CalendarInvitationList: View {
    @Environment(CalendarSharingStore.self) private var sharing

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                CalendarInvitationFeedback()
                if sharing.pendingInvitations.isEmpty { inboxStatus }
                ForEach(sharing.pendingInvitations) { invitation in
                    CalendarInvitationCard(invitation: invitation)
                }
            }.padding(16)
        }
        .navigationTitle("Calendar invitations")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await sharing.refreshCurrent() }
    }

    @ViewBuilder private var inboxStatus: some View {
        if sharing.isLoading {
            ProgressView("Checking invitations…")
        } else if sharing.errorMessage == nil && sharing.notice == nil {
            if sharing.isSupported {
                Text("No calendar invitations.")
            } else {
                Text("Invitations could not be loaded.")
            }
        }
    }
}

struct SharedCalendarPlanView: View {
    @Environment(\.dismiss) private var dismiss
    let plan: SharedCalendarPlan

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(plan.owner.name).foregroundStyle(CalendarWorkspaceView.ownerColor(plan.owner.id))
                    Text(plan.title).font(.community(.title, weight: .bold))
                    CalendarInvitationTime(plan: plan)
                    Label("View only", systemImage: "lock")
                    if plan.isComplete { Label("Complete", systemImage: "checkmark.circle.fill") }
                    Text("Shared plans are view only and never count toward your tasks.")
                    Text("Notes, subtasks and workout logs are not shared.")
                }.padding(24)
            }
            .navigationTitle("Shared item")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Close") { dismiss() } } }
        }
    }
}
