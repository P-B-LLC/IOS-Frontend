//
//  PlannerView.swift
//  IOS Frontend
//
//  Pick a date, read its agenda, and keep other days out of the way.
//

import Foundation
import SwiftUI

struct PlannerView: View {
    @Environment(PlannerStore.self) private var store
    @Environment(WorkoutStore.self) private var workoutStore
    @Environment(CycleStore.self) private var cycleStore
    @Environment(GoogleCalendarStore.self) private var google: GoogleCalendarStore?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Set when this was pushed rather than opened as its own tab. The page
    /// hides the navigation bar, which on a pushed copy removed the only way
    /// back, so it has to draw its own.
    var showsBackButton = false
    var showsOwnPlans = true

    /// Already-authorized display projections, held separately from own tasks.
    /// Their visibility never changes Home progress or reminder collections.
    var sharedMonthItems: [CalendarMonthItem] = []
    var sharedMonthCounts: [String: Int] = [:]
    var sharedDayItems: [CalendarMonthItem] = []
    var sharedIsLoading = false
    var sharedReadFailed = false
    var hasHiddenCalendars = false
    var onOpenCalendars: (() -> Void)? = nil
    var calendarControls: AnyView? = nil
    var invitationPreview: AnyView? = nil
    var onSelectShared: ((CalendarMonthItem) -> Void)? = nil
    var googleItems: [GoogleCalendarProjection] = []
    var onSelectGoogle: ((GoogleCalendarProjection.Key) -> Void)? = nil

    @State private var editor: PlannerEntryEditorView.Mode?
    @State private var categoryFilter: PlannerCategory?
    @State private var openingDay: Weekday?
    @State private var handledCompletionID: UUID?
    @State private var completedEntryID: PlannerEntry.ID?
    @State private var completionPulse = false
    @State private var completionMessage: String?
    @State private var feedbackTask: Task<Void, Never>?
    @State private var monthOpen = false
    @State private var earlierOpen = false
    @State private var hoursOpen = false
    @State private var initialTime: Date?
    @State private var savedKey: String?
    @State private var revealRevision = 0

    var body: some View {
        let timeOfDay = HomeTimeOfDay.current

        GeometryReader { geometry in
            plannerContent(timeOfDay: timeOfDay, timelineHeight: min(320, max(220, geometry.size.height * 0.40)))
        }
        .toolbar(.hidden, for: .navigationBar)
        .homeTimeScreen(timeOfDay)
        .overlay(alignment: .top) {
            if let completionMessage {
                completionToast(completionMessage, timeOfDay: timeOfDay)
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .fullScreenCover(item: $editor) { mode in
            PlannerEntryEditorView(
                mode: mode,
                workouts: workoutStore.knownWorkouts,
                onSaved: { entry, steps in
                    await store.saveReportingFailure(entry, steps: steps)
                },
                onDeleted: { entry, endsRepeat in
                    store.delete(entry, endsRepeat: endsRepeat)
                },
                initialTime: initialTime,
                onCommitted: { saved in
                    guard let date = saved.dayValue else { return }
                    categoryFilter = nil
                    monthOpen = false
                    hoursOpen = false
                    store.select(date)
                    earlierOpen = CalendarAgendaTiming.classify(
                        time: saved.time, duration: saved.durationMinutes, timezone: saved.schedulingTimezone,
                        day: date, now: Date()
                    ) == .earlier
                    savedKey = CalendarMonthItem.own(saved).id
                    revealRevision += 1
                }
            )
        }
        .navigationDestination(item: $openingDay) { day in
            DayWorkoutView(day: day)
        }
        // Selecting another day can only narrow what is on screen; a filter
        // left over from yesterday would read as an empty day.
        .onChange(of: store.selectedDate) {
            if savedKey == nil { earlierOpen = false }
            hoursOpen = false
            categoryFilter = nil
        }
        .onChange(of: store.latestCompletionEvent) { _, event in
            handleCompletion(event)
        }
        .onDisappear {
            feedbackTask?.cancel()
            feedbackTask = nil
            completionMessage = nil
            completedEntryID = nil
        }
    }

    private func plannerContent(timeOfDay: HomeTimeOfDay, timelineHeight: CGFloat) -> some View {
        let previews = sharedMonthItems + googleItems.map(\.item)
        let totals = additionalMonthCounts
        return ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    PlannerWeekHeader(monthOpen: $monthOpen, showsOwn: showsOwnPlans,
                                      shared: previews, sharedCounts: totals,
                                      clearedDate: clearedDate, completionPulse: completionPulse)
                        .id("planner.month")
                    if monthOpen {
                        PlannerMonthCalendar(clearedDate: clearedDate, completionPulse: completionPulse,
                            showsOwn: showsOwnPlans,
                            additionalItems: previews, additionalCounts: totals,
                            onSelectDate: { date in
                                store.select(date)
                                monthOpen = false
                                reader.scrollTo("planner.month", anchor: .top)
                            }, onMoveMonth: { offset in
                                if let date = Calendar.current.date(byAdding: .month, value: offset, to: store.selectedDate) {
                                    store.select(date)
                                }
                            })
                            .padding(.horizontal, 12)
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        addButtons
                        if let error = store.persistenceError { errorCard(error, timeOfDay: timeOfDay) }
                        daySection(timeOfDay: timeOfDay, timelineHeight: timelineHeight)
                        if showsOwnPlans { otherDaysSection(timeOfDay: timeOfDay) }
                    }
                    .padding(.horizontal, 20)
                    .id("planner.day")
                }
                .padding(.bottom, RepbaseDesign.bottomBarClearance)
            }
            .background(CalendarAgendaStyle.canvas)
            .safeAreaInset(edge: .top, spacing: 0) { persistentHeader(reader: reader) }
            .scrollIndicators(.hidden)
            .onChange(of: store.selectedDate) {
                if savedKey == nil { reader.scrollTo("planner.month", anchor: .top) }
            }
            .task(id: store.isLoading ? nil : revealRevision) {
                guard !store.isLoading, let key = savedKey else { return }
                await Task.yield()
                guard !Task.isCancelled, savedKey == key else { return }
                reader.scrollTo("planner.day", anchor: .top)
                reader.scrollTo(key, anchor: .center)
                savedKey = nil
            }
            #if DEBUG
            .task {
                if ProcessInfo.processInfo.environment["REPBASE_PLANNER_MONTH"] == "1" { monthOpen = true }
                if ProcessInfo.processInfo.environment["REPBASE_PLANNER_DAY"] == "1" {
                    reader.scrollTo("planner.day", anchor: .top)
                }
            }
            #endif
        }
    }

    private func persistentHeader(reader: ScrollViewProxy) -> some View {
        HStack(spacing: 0) {
            if showsBackButton {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.backward").frame(width: 44, height: 44)
                }.accessibilityLabel("Back")
            }
            if Calendar.current.isDateInToday(store.selectedDate) {
                RytivoBrandLockup(size: 24)
            } else {
                Button("Today") {
                    store.showToday()
                    monthOpen = false
                    reader.scrollTo("planner.month", anchor: .top)
                }
                .buttonStyle(CalendarAgendaButton())
                .accessibilityIdentifier("planner.today")
            }
            Spacer(minLength: 0)
            if !monthOpen {
                weekArrow(-1, label: "Previous week")
                weekArrow(1, label: "Next week")
            }
            calendarControls
        }
        .foregroundStyle(CalendarAgendaStyle.ink)
        .padding(.horizontal, 16).padding(.vertical, 6)
        .background(CalendarAgendaStyle.peach.ignoresSafeArea(edges: .top))
    }

    private func weekArrow(_ offset: Int, label: LocalizedStringKey) -> some View {
        Button {
            if let date = PlannerCalendarPolicy.movingWeeks(offset, from: store.selectedDate) {
                store.select(date)
            }
        } label: {
            Image(systemName: offset < 0 ? "chevron.backward" : "chevron.forward")
                .font(.community(.footnote, weight: .bold))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(Text(label))
        .buttonStyle(.plain)
    }

    // MARK: - Adding

    private var addButtons: some View {
        HStack(spacing: 10) {
            Button {
                initialTime = nil
                editor = .create(.event, store.selectedDate)
            } label: { Label("Add Event", systemImage: "plus") }
            .buttonStyle(CalendarAgendaButton(primary: true, fill: true))
            .accessibilityIdentifier("planner.addEvent")
            Button("Add Task") {
                initialTime = nil
                editor = .create(.task, store.selectedDate)
            }
            .buttonStyle(CalendarAgendaButton(soft: true, fill: true))
            .accessibilityIdentifier("planner.addTask")
        }
        .disabled(!store.isEditingEnabled || store.isLoading)
        .opacity(store.isEditingEnabled && !store.isLoading ? 1 : 0.5)
    }

    // MARK: - The day

    /// Sharing supplies authoritative counts even where it returned only two
    /// previews. Add the private day slices once, solely for the visible grid.
    private var additionalMonthCounts: [String: Int] {
        var counts = Dictionary(grouping: sharedMonthItems, by: \.date).mapValues(\.count)
        counts.merge(sharedMonthCounts) { _, total in total }
        for event in googleItems { counts[event.key.day, default: 0] += 1 }
        return counts
    }

    private var googleReadPendingOrFailed: Bool {
        guard let google, google.configured else { return false }
        return google.readIncomplete || google.issue != nil || google.isLoading
    }

    /// Context for this day, not a separate destination below its task list.
    @ViewBuilder
    private func rotationStrip(timeOfDay: HomeTimeOfDay) -> some View {
        if let cycle = cycleStore.activeCycle,
           let position = cycle.position(on: store.selectedDate) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.community(size: 10, weight: .bold))
                    Text(cycle.displayName)
                        .font(.community(.footnote, weight: .semibold))
                    Spacer(minLength: 8)
                    Text("day \(position) of \(cycle.length)")
                        .font(.community(.caption2))
                        .foregroundStyle(timeOfDay.canvasSecondaryText)
                }
                .foregroundStyle(timeOfDay.canvasSecondaryText)
                if let slot = cycle.slot(on: store.selectedDate) {
                    Text(slot.displayName)
                        .font(.community(.caption))
                        .foregroundStyle(timeOfDay.canvasSecondaryText)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func daySection(timeOfDay: HomeTimeOfDay, timelineHeight: CGFloat) -> some View {
        let day = store.selectedDate
        let own = dayAgenda
        let date = PlannerStore.dateString(day)
        let others = filteredSharedDayItems.filter { $0.date == date }
        let provider = categoryFilter == nil ? googleItems.filter { $0.key.day == date } : []
        return VStack(alignment: .leading, spacing: 12) {
            if hasHiddenCalendars, let onOpenCalendars {
                Button(action: onOpenCalendars) {
                    Label("Some calendars are hidden", systemImage: "eye.slash")
                        .font(.community(.footnote, weight: .semibold))
                        .frame(minHeight: 44)
                }
                .tint(CalendarAgendaStyle.subtle)
                .accessibilityIdentifier("planner.hiddenCalendars")
            }
            if let reason = store.editingBlockedReason {
                Text(reason).font(.community(.footnote)).foregroundStyle(CalendarAgendaStyle.subtle)
            }
            if store.isLoading || sharedIsLoading {
                ProgressView("Loading your day…").font(.community(.footnote))
            }
            if google?.configured == true { GoogleCalendarStatusView() }
            if !store.isLoading {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    PlannerAccountAgenda(
                        day: day, now: context.date, entries: own, shared: others, next: { nextPlan },
                        offerEmptyState: CalendarMonthPresentation.canShowFreeDay(
                            hasHiddenCalendars: hasHiddenCalendars || !showsOwnPlans, filtered: categoryFilter != nil,
                            loading: sharedIsLoading,
                            readFailed: sharedReadFailed || store.persistenceError != nil || googleReadPendingOrFailed
                        ),
                        invitation: invitationPreview, earlierOpen: $earlierOpen,
                        onEdit: { editor = .edit($0) }, onOpenWorkout: { openingDay = $0 },
                        onSelectShared: onSelectShared,
                        googleItems: provider, onSelectGoogle: onSelectGoogle
                    )
                }
                if categoryFilter != nil {
                    Button("Clear filters") { categoryFilter = nil }
                        .font(.community(.footnote, weight: .semibold))
                        .frame(minHeight: 44).tint(PlannerStyle.accentText)
                }
                if openTasks.isEmpty, !completedTasks.isEmpty {
                    Label(categoryFilter == nil ? "All tasks done. A little room to breathe." : "All tasks in this category are done.", systemImage: "checkmark.circle.fill")
                        .font(.community(.subheadline)).foregroundStyle(PlannerStyle.success)
                } else if !completedTasks.isEmpty {
                    Text("\(completedTasks.count) of \(completedTasks.count + openTasks.count) tasks done")
                        .font(.community(.footnote)).foregroundStyle(CalendarAgendaStyle.subtle)
                }
            }
            HStack {
                Button { hoursOpen.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: hoursOpen ? "chevron.down" : "chevron.forward")
                        Text("Choose a time")
                    }
                    .font(.community(.footnote, weight: .semibold))
                    .foregroundStyle(CalendarAgendaStyle.subtle)
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityIdentifier("planner.chooseTime")
                Spacer(minLength: 0)
                categoryMenu(timeOfDay: timeOfDay)
            }
            if hoursOpen {
                PlannerDaySchedule(
                    entries: store.isLoading ? [] : own, onSelect: { editor = .edit($0) },
                    onOpenWorkout: { openingDay = $0 }, additionalItems: others,
                    additionalIsLoading: sharedIsLoading, onSelectShared: onSelectShared,
                    onChooseTime: { time in
                        initialTime = time
                        editor = .create(.event, day)
                    },
                    googleItems: provider, onSelectGoogle: onSelectGoogle
                ).frame(height: timelineHeight)
            }
            if showsOwnPlans { rotationStrip(timeOfDay: timeOfDay) }
        }
    }

    /// Look ahead only inside the snapshots already returned to this account.
    private var nextPlan: CalendarMonthItem? {
        guard showsOwnPlans, categoryFilter == nil else { return nil }
        let key = PlannerStore.dateString(store.selectedDate)
        // Only suggest dates with a loaded snapshot. Home and Upcoming
        // can contain dates after a gap when browsing a different month.
        let ownDay = store.entriesByDate.keys.filter { date in
            date > key && store.entriesByDate[date]?.contains { !$0.isComplete && $0.time != nil } == true
        }.min()
        var candidates = sharedMonthItems.filter { !$0.isComplete && $0.date > key && $0.time != nil }
        for event in googleItems where !event.continues && event.key.day > key && event.item.time != nil {
            candidates.append(event.item)
        }
        if let ownDay, let plans = store.entriesByDate[ownDay] {
            for entry in plans where !entry.isComplete && entry.time != nil { candidates.append(.own(entry)) }
        }
        return candidates.min { ($0.date, $0.time ?? "") < ($1.date, $1.time ?? "") }
    }

    @ViewBuilder
    private func categoryMenu(timeOfDay: HomeTimeOfDay) -> some View {
        let categories = Set(showsOwnPlans ? store.categories(on: store.selectedDate) : [])
            .union(sharedDayItems.compactMap(\.category))
        if categories.count > 1 || categoryFilter != nil {
            Menu {
                Picker("Filters", selection: $categoryFilter) {
                    Text("All").tag(Optional<PlannerCategory>.none)
                    ForEach(PlannerCategory.allCases.filter { categories.contains($0) || $0 == categoryFilter }) { category in
                        Text(category.title).tag(Optional(category))
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal.decrease")
                    if let categoryFilter { Text(categoryFilter.title) } else { Text("Filters") }
                }
                .font(.community(.footnote, weight: .semibold))
                .foregroundStyle(categoryFilter == nil ? timeOfDay.canvasPrimaryText : PlannerStyle.accentText)
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(timeOfDay.surfaceRaised, in: Capsule())
                .overlay { Capsule().strokeBorder(timeOfDay.canvasBorder) }
            }
            .accessibilityIdentifier("planner.filters")
        }
    }

    private var openTasks: [PlannerEntry] { filtered.filter { $0.kind == .task && !$0.isComplete } }
    private var completedTasks: [PlannerEntry] { filtered.filter { $0.kind == .task && $0.isComplete } }
    /// Completion changes the row's checkmark, not its place in the day.
    private var dayAgenda: [PlannerEntry] {
        PlannerAgendaOrder.ordered(filtered, time: { $0.time })
    }

    /// The day on screen, when every task on it is actually done.
    ///
    /// Read from the day rather than remembered from the moment it happened.
    /// This was state, set once when the last task of a day was ticked and
    /// never unset by anything -- so unticking that task left the badge, the
    /// banner and the calendar all still claiming a day that was no longer
    /// clear, while the counter beside them read 0/1.
    ///
    /// Counted through `taskCounts` rather than by filtering here, so that the
    /// claim and the "0/1 TASKS" figure can never come from two different
    /// ideas of what a task is.
    ///
    /// A day with nothing on it is not cleared. Clearing is something you do,
    /// and an empty day has had nothing done to it.
    private var clearedDate: String? {
        let counts = store.taskCounts(on: store.selectedDate)
        guard counts.total > 0, counts.done == counts.total else { return nil }
        return PlannerStore.dateString(store.selectedDate)
    }


    private func handleCompletion(_ event: PlannerCompletionEvent?) {
        guard let event,
              handledCompletionID != event.id,
              store.entries(on: store.selectedDate).contains(where: { $0.id == event.entryID })
        else { return }

        handledCompletionID = event.id
        feedbackTask?.cancel()
        withAnimation(reduceMotion ? .easeOut(duration: 0.18) : .spring(response: 0.42, dampingFraction: 0.72)) {
            completedEntryID = event.entryID
            completionMessage = event.clearedDay
                ? String(
                    localized: "You cleared \(store.selectedDate.formatted(.dateTime.weekday(.wide).locale(.app))). Everything planned is done.",
                    bundle: .app,
                    locale: .app
                )
                : String(localized: "\(event.title) complete · \(event.completedTasks) of \(event.totalTasks)", bundle: .app, locale: .app)
            if event.clearedDay {
                completionPulse.toggle()
            }
        }

        if event.clearedDay {
            RepbaseCelebrations.show(.dayCleared)
        }

        feedbackTask = Task {
            try? await Task.sleep(for: .seconds(event.clearedDay ? 3.0 : 1.8))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeOut(duration: 0.22)) {
                    completionMessage = nil
                    completedEntryID = nil
                }
            }
        }
    }

    private func completionToast(_ message: String, timeOfDay: HomeTimeOfDay) -> some View {
        HStack(spacing: 9) {
            Image(systemName: "checkmark.seal.fill")
                .foregroundStyle(RepbasePalette.sage)
            Text(message)
                .font(.community(size: 13, weight: .semibold))
                .foregroundStyle(timeOfDay.primaryText)
                .lineLimit(2)
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 11)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: Color.black.opacity(0.12), radius: 18, y: 8)
        .padding(.horizontal, RepbaseDesign.pageInset)
        .accessibilityElement(children: .combine)
    }


    private var filtered: [PlannerEntry] {
        guard showsOwnPlans else { return [] }
        guard let categoryFilter else { return store.entries(on: store.selectedDate) }
        return store.entries(on: store.selectedDate)
            .filter { $0.category == categoryFilter }
    }

    private var filteredSharedDayItems: [CalendarMonthItem] {
        guard let categoryFilter else { return sharedDayItems }
        return sharedDayItems.filter { $0.category == categoryFilter }
    }

    // MARK: - Other days

    @ViewBuilder
    private func otherDaysSection(timeOfDay: HomeTimeOfDay) -> some View {
        let hasPastDue = store.pastDue.contains { $0.date != PlannerStore.dateString(store.selectedDate) }
        let hasUpcoming = store.upcomingEvents.contains { $0.date != PlannerStore.dateString(store.selectedDate) }
        if hasPastDue || hasUpcoming {
            VStack(alignment: .leading, spacing: 12) {
                Divider()
                Text("Beyond this day")
                    .font(.community(.footnote, weight: .semibold))
                    .foregroundStyle(timeOfDay.canvasSecondaryText)
                pastDueSection(timeOfDay: timeOfDay)
                upcomingSection(timeOfDay: timeOfDay)
            }
        }
    }

    @ViewBuilder
    private func pastDueSection(timeOfDay: HomeTimeOfDay) -> some View {
        let entries = store.pastDue.filter { $0.date != PlannerStore.dateString(store.selectedDate) }
        if !entries.isEmpty {
            DisclosureGroup {
                LazyVStack(spacing: 8) {
                    ForEach(entries) { entry in
                        PlannerEntryRow(
                            entry: entry,
                            showsDate: true,
                            onEdit: { editor = .edit(entry) },
                            onOpenWorkout: { openingDay = $0 }
                        )
                    }
                }
            } label: {
                disclosureHeading("Past due", count: entries.count, timeOfDay: timeOfDay, isOverdue: true)
            }
            .tint(timeOfDay.canvasSecondaryText)
        }
    }

    // MARK: - Upcoming

    @ViewBuilder
    private func upcomingSection(timeOfDay: HomeTimeOfDay) -> some View {
        let entries = store.upcomingEvents.filter { $0.date != PlannerStore.dateString(store.selectedDate) }
        if !entries.isEmpty {
            DisclosureGroup {
                LazyVStack(spacing: 8) {
                    ForEach(entries) { entry in
                        PlannerEntryRow(
                            entry: entry,
                            showsDate: true,
                            onEdit: { editor = .edit(entry) },
                            onOpenWorkout: { openingDay = $0 }
                        )
                    }
                }
            } label: {
                disclosureHeading("Upcoming events", count: entries.count, timeOfDay: timeOfDay)
            }
            .tint(timeOfDay.canvasSecondaryText)
        }
    }

    private func disclosureHeading(
        _ title: LocalizedStringKey,
        count: Int,
        timeOfDay: HomeTimeOfDay,
        isOverdue: Bool = false
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.community(.subheadline, weight: .semibold))
                .foregroundStyle(timeOfDay.canvasPrimaryText)
            Spacer(minLength: 0)
            Text(count, format: .number.locale(.app))
                .font(.community(.footnote, weight: .semibold))
                .foregroundStyle(isOverdue ? PlannerStyle.overdueCount : timeOfDay.canvasSecondaryText)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(isOverdue ? PlannerStyle.overdueCount.opacity(0.08) : timeOfDay.selectorSurface, in: Capsule())
        }
        .frame(minHeight: 44)
    }

    private func errorCard(_ message: String, timeOfDay: HomeTimeOfDay) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(timeOfDay.accent)
            VStack(alignment: .leading, spacing: 7) {
                Text(message)
                    .font(.community(.footnote))
                    .foregroundStyle(timeOfDay.primaryText)
                Button("Retry") { store.retry() }
                    .font(.community(.footnote, weight: .semibold))
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(timeOfDay.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
    }
}

/// One task or event as a row, for the lists that are not a schedule.
struct PlannerEntryRow: View {
    @Environment(PlannerStore.self) private var store
    @Environment(WorkoutStore.self) private var workouts
    @Environment(\.homeTimeOfDay) private var timeOfDay

    let entry: PlannerEntry
    /// Shown for entries that are not on the day being looked at, where "when"
    /// is the whole point.
    var showsDate: Bool = false
    let onEdit: () -> Void
    var onOpenWorkout: ((Weekday) -> Void)?
    var inAgenda = false

    @State private var confirming: PlannerEntry?
    // Open while there is unfinished work in it: a checklist you are partway
    // through is the one worth seeing. Collapsed once it is done, because then
    // the heading says everything.
    @State private var showingSteps = false
    @State private var addingStep = false
    @State private var stepDraft = ""
    @State private var busyStep: Int?
    @State private var isAddingStep = false
    @State private var stepFailure: String?
    @State private var endingRepeat = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if entry.completionIsDerived {
                stepProgress
                if showingSteps {
                    stepList
                    stepControls
                }
            }
            if let stepFailure {
                Text(stepFailure)
                    .font(.community(.footnote, weight: .semibold))
                    .foregroundStyle(RepbaseDesign.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, inAgenda ? 0 : 8)
        .padding(.leading, inAgenda ? 12 : 8)
        .padding(.trailing, inAgenda ? 0 : 8)
        .frame(minHeight: inAgenda ? 52 : 74)
        .background(inAgenda ? Color.clear : CalendarMonthStyle.surface, in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(inAgenda ? Color.clear : CalendarMonthStyle.border, lineWidth: 0.75)
        }
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2).fill(inAgenda ? Color.clear : entry.displayColor)
                .frame(width: 4).padding(.vertical, 12)
                .allowsHitTesting(false)
        }
        .plannerWorkoutCompletionDialog(
            entry: $confirming,
            openableDay: { PlannerWorkoutCompletion.openableDay($0, workouts: workouts) },
            onOpen: { onOpenWorkout?($0) },
            onProceedAnyway: { store.setComplete($0, !$0.isComplete) }
        )
        // Fades and collapses when it leaves, which is what a finished overdue
        // task does once its line has been drawn.
        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
        // Long press rather than swipe: these rows sit in a scroll view, not a
        // List, where swipe actions would never fire.
        .contextMenu { entryActions }
        .confirmationDialog(
            "Stop this repeating task?",
            isPresented: $endingRepeat,
            titleVisibility: .visible
        ) {
            Button("Stop repeating", role: .destructive) {
                store.delete(entry, endsRepeat: true)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This day and every one after it goes. Days you have already ticked off stay — ending a habit is not saying it never happened.")
        }
        .onAppear {
            showingSteps = entry.completionIsDerived && !entry.isComplete
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if entry.completionIsDerived {
                derivedMark.frame(width: 44, height: 44)
            } else if entry.isCompletable {
                completionToggle
            } else if !inAgenda {
                categoryBadge.frame(width: 44, height: 44)
            }

            Button(action: onEdit) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.title)
                        .font(.community(.subheadline, weight: .semibold))
                        .foregroundStyle(entry.isComplete ? CalendarMonthStyle.secondary : CalendarMonthStyle.ink)
                        .strikethrough(entry.isComplete, color: timeOfDay.canvasSecondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    if let badge = entry.priority.badge {
                        Text(badge)
                            .font(.community(.caption2, weight: .bold))
                            .foregroundStyle(entry.priority.tint)
                    }
                    Text(subtitle)
                        .font(.community(.footnote))
                        .foregroundStyle(timeOfDay.canvasSecondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(entry.kind == .event ? "Edit this event" : "Edit this task")

            Menu {
                entryActions
            } label: {
                Image(systemName: "ellipsis")
                    .font(.community(.body, weight: .semibold))
                    .foregroundStyle(timeOfDay.canvasSecondaryText)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .disabled(!store.isEditingEnabled || busyStep != nil || isAddingStep)
            .accessibilityLabel("Actions for \(entry.title)")
        }
    }

    @ViewBuilder
    private var entryActions: some View {
        Button("Edit", systemImage: "pencil", action: onEdit)
            .disabled(!store.isEditingEnabled || busyStep != nil || isAddingStep)
        if entry.isRepeating {
            Button("Delete this day", systemImage: "trash", role: .destructive) {
                store.delete(entry)
            }
            .disabled(!store.isEditingEnabled || busyStep != nil || isAddingStep)
            Button("Stop repeating", systemImage: "repeat.slash", role: .destructive) {
                endingRepeat = true
            }
            .disabled(!store.isEditingEnabled || busyStep != nil || isAddingStep)
        } else {
            Button("Delete", systemImage: "trash", role: .destructive) {
                store.delete(entry)
            }
            .disabled(!store.isEditingEnabled || busyStep != nil || isAddingStep)
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        if showsDate, let day = Self.date(from: entry.date) {
            parts.append(day.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().locale(.app)))
        }
        if !inAgenda {
            parts.append(entry.displayTimeRange ?? String(localized: "Anytime", bundle: .app, locale: .app))
        }
        parts.append(entry.category.title)
        if inAgenda, let duration = entry.durationMinutes { parts.append(PlannerDuration.label(duration)) }
        if inAgenda, let zone = entry.schedulingTimezone, !zone.isEmpty, zone != TimeZone.current.identifier {
            parts.append(zone)
        }
        if !inAgenda && entry.kind == .event { parts.append(String(localized: "Event", bundle: .app, locale: .app)) }
        if let weekdays = entry.repeatWeekdays, !weekdays.isEmpty {
            parts.append(PlannerRepeatWeekday.summary(weekdays))
        } else if let every = entry.repeatIntervalDays { parts.append(Self.repeatLabel(every)) }
        return parts.joined(separator: " · ")
    }

    private var categoryBadge: some View {
        Image(systemName: entry.category.symbolName)
            .font(.community(size: 13, weight: .semibold))
            .foregroundStyle(entry.displayColor)
            .frame(width: 34, height: 34)
            .background(entry.displayColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 11))
    }

    // MARK: - Steps

    /// The heading's mark when it has steps.
    ///
    /// Not a button. The server refuses to tick a task while any step is
    /// outstanding -- the steps are the record of the work and the heading is
    /// only its account -- so a control here would fail every time it was
    /// pressed, which is worse than no control.
    private var derivedMark: some View {
        Image(systemName: entry.isComplete ? "checkmark.circle.fill" : "circle.dotted")
            .font(.community(.title3))
            .foregroundStyle(
                entry.isComplete ? PlannerStyle.success : PlannerStyle.accentText
            )
            .accessibilityLabel(
                "\(entry.completedSubtaskCount) of \(entry.subtasks.count) steps done"
            )
    }

    /// How far through the checklist, readable without opening it.
    private var stepProgress: some View {
        let done = entry.completedSubtaskCount
        return Button {
            withAnimation(.easeOut(duration: 0.18)) { showingSteps.toggle() }
        } label: {
            HStack {
                Text("\(done) of \(entry.subtasks.count) steps")
                    .monospacedDigit()
                Spacer()
                Text(showingSteps ? "Hide steps" : "Show steps")
                Image(systemName: showingSteps ? "chevron.up" : "chevron.down")
            }
            .font(.community(.footnote, weight: .semibold))
            .foregroundStyle(timeOfDay.canvasSecondaryText)
            .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .padding(.leading, 44)
        .padding(.trailing, 12)
        .accessibilityHint("Complete all steps to complete this task automatically")
    }

    private var stepList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(entry.subtasks) { step in
                HStack(spacing: 9) {
                    Button {
                        Task { await toggle(step) }
                    } label: {
                        if busyStep == step.serverID {
                            ProgressView().controlSize(.small).frame(width: 18, height: 18)
                        } else {
                            Image(systemName: step.isComplete ? "checkmark.circle.fill" : "circle")
                                .font(.community(.subheadline))
                                .foregroundStyle(
                                    step.isComplete
                                        ? PlannerStyle.success
                                        : timeOfDay.canvasSecondaryText
                                )
                        }
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .buttonStyle(.plain)
                    .disabled(busyStep != nil || isAddingStep || !store.isEditingEnabled)
                    .accessibilityLabel(step.isComplete ? "Mark not done: \(step.title)" : "Mark done: \(step.title)")

                    Text(step.title)
                        .font(.community(.subheadline))
                        .strikethrough(step.isComplete, color: timeOfDay.secondaryText)
                        .foregroundStyle(
                            step.isComplete ? timeOfDay.secondaryText : timeOfDay.primaryText
                        )
                        .lineLimit(2)

                    Spacer(minLength: 0)
                }
                .contextMenu {
                    Button("Delete step", systemImage: "trash", role: .destructive) {
                        Task { await remove(step) }
                    }
                    .disabled(busyStep != nil || isAddingStep || !store.isEditingEnabled)
                }
            }
        }
        .padding(.leading, 24)
    }

    @ViewBuilder
    private var stepControls: some View {
        if addingStep {
            HStack(spacing: 8) {
                TextField("What is the next step?", text: $stepDraft)
                    .font(.community(.subheadline))
                    .textFieldStyle(.plain)
                    .submitLabel(.done)
                    .onSubmit { Task { await addStep() } }

                Button("Add") { Task { await addStep() } }
                    .font(.community(.footnote, weight: .bold))
                    .buttonStyle(.plain)
                    .foregroundStyle(timeOfDay.accent)
                    .frame(minWidth: 44, minHeight: 44)
                    .disabled(stepDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isAddingStep || busyStep != nil)
            }
            .disabled(isAddingStep || !store.isEditingEnabled)
            .padding(.leading, 45)
        } else {
            Button(entry.subtasks.isEmpty ? "Break this into steps" : "Add another step") {
                addingStep = true
                showingSteps = true
            }
            .font(.community(.footnote, weight: .semibold))
            .buttonStyle(.plain)
            .foregroundStyle(timeOfDay.accent)
            .frame(minHeight: 44)
            .disabled(isAddingStep || busyStep != nil || !store.isEditingEnabled)
            .padding(.leading, 45)
        }
    }

    private func addStep() async {
        guard !isAddingStep, busyStep == nil, store.isEditingEnabled else { return }
        isAddingStep = true
        defer { isAddingStep = false }
        let title = stepDraft
        stepFailure = await store.addSubtask(to: entry, title: title)
        if stepFailure == nil {
            stepDraft = ""
            addingStep = false
        }
    }

    private func toggle(_ step: PlannerSubtask) async {
        guard busyStep == nil, !isAddingStep, store.isEditingEnabled else { return }
        busyStep = step.serverID
        stepFailure = await store.setSubtaskComplete(step, in: entry, !step.isComplete)
        busyStep = nil
    }

    private func remove(_ step: PlannerSubtask) async {
        guard busyStep == nil, !isAddingStep, store.isEditingEnabled else { return }
        busyStep = step.serverID
        stepFailure = await store.deleteSubtask(step, in: entry)
        busyStep = nil
    }

    private var completionToggle: some View {
        Button {
            if onOpenWorkout != nil,
               PlannerWorkoutCompletion.needsConfirmation(entry, workouts: workouts) {
                confirming = entry
            } else {
                store.setComplete(entry, !entry.isComplete)
            }
        } label: {
            if store.isCompletionPending(entry) {
                ProgressView().controlSize(.small).frame(width: 20, height: 20)
            } else {
                Image(systemName: entry.isComplete ? "checkmark.circle.fill" : "circle")
                    .font(.community(.title3))
                    .foregroundStyle(
                        entry.isComplete
                            ? PlannerStyle.success
                            : PlannerStyle.accentText
                    )
            }
        }
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
        .buttonStyle(.plain)
        .disabled(!store.isEditingEnabled || store.isSaving || store.isCompletionPending(entry))
        .accessibilityLabel(store.isCompletionPending(entry) ? "Saving task" : (entry.isComplete ? "Mark not done" : "Mark done"))
    }

    private static func date(from value: String) -> Date? {
        let parts = value.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return Calendar.current.date(
            from: DateComponents(year: parts[0], month: parts[1], day: parts[2])
        )
    }
}

extension PlannerEntryRow {
    /// "every other day" reads better than "every 2 days", and "every week"
    /// better than "every 7". The rest fall back to the count.
    static func repeatLabel(_ days: Int) -> String {
        switch days {
        case 1: return String(localized: "Every day", bundle: .app, locale: .app)
        case 2: return String(localized: "Every other day", bundle: .app, locale: .app)
        case 7: return String(localized: "Every week", bundle: .app, locale: .app)
        case 14: return String(localized: "Every 2 weeks", bundle: .app, locale: .app)
        default: return String(localized: "Every \(days) days", bundle: .app, locale: .app)
        }
    }
}
