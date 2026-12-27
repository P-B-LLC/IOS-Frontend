//
//  PlannerStore.swift
//  IOS Frontend
//
//  Main-actor planner state backed by the generated Repbase API client.
//

import Foundation
import Observation
// For `withAnimation`: retiring a finished overdue task is a timed sequence,
// and the timing belongs beside the state change that drives it.
import SwiftUI

struct PlannerCompletionEvent: Identifiable, Equatable {
    let id = UUID()
    let entryID: PlannerEntry.ID
    let date: String
    let title: String
    let completedTasks: Int
    let totalTasks: Int
    let clearedDay: Bool
}

/// Carries the exact response through the legacy error-only onSaved closure.
/// Task-local binding keeps simultaneous editors independent, with no cached
/// last-saved entry for another account or editor to consume.
@MainActor
final class PlannerEditorReceipt {
    @TaskLocal static var current: PlannerEditorReceipt?
    let draftID: UUID
    fileprivate(set) var entry: PlannerEntry?
    fileprivate(set) var failedSteps: [String] = []

    init(draftID: UUID) { self.draftID = draftID }
}

@Observable
@MainActor
final class PlannerStore {
    private var repository: PlannerAPIRepository?
    private var connectionGeneration = UUID()
    private let completions = PlannerCompletionCoordinator()
    private let monthReads = CalendarReadGate()
    private let calendarRefresh = CalendarRefreshCoordinator()

    func isCompletionPending(_ entry: PlannerEntry) -> Bool {
        entry.serverID.map { completions.isPending($0) } ?? false
    }

    /// Told after a calendar write that changed which workouts are planned on
    /// which days: adding, moving, re-pointing or deleting a workout task.
    /// The server moves the workout's schedule with its task, and the week
    /// Training and Home read belongs to the workout store -- so, as with
    /// `CycleStore.onCalendarChanged`, whoever owns that week is told to read it.
    var onWorkoutPlanChanged: (@MainActor () async -> Void)?

    /// The visible month plus the current Home/Training week, keyed by date.
    /// Browsing another month must not empty Home's agenda. The cache remains
    /// bounded to these ranges rather than accumulating every visited month.
    private(set) var entriesByDate: [String: [PlannerEntry]] = [:]
    /// The day whose list is shown, and the date a new entry is filled in with.
    private(set) var selectedDate: Date = Calendar.current.startOfDay(for: Date())
    /// Any day inside the month on screen.
    private(set) var visibleMonth: Date = Calendar.current.startOfDay(for: Date())
    /// Tasks still unfinished from before today, oldest first, reaching back
    /// `pastDueHorizonDays`. Fetched rather than sliced out of the visible
    /// month, so what is overdue does not depend on which month is on screen.
    private(set) var pastDue: [PlannerEntry] = []
    /// Events after today, soonest first, within `upcomingHorizonDays`.
    private(set) var upcomingEvents: [PlannerEntry] = []
    /// Everything the phone should be able to remind about, from today forward.
    ///
    /// Separate from `entriesByDate` on purpose, and this is the whole point of
    /// it. The month collection is replaced wholesale every time the calendar
    /// is paged, so driving reminders off it meant that looking at March 2027
    /// rebuilt the schedule out of March 2027 -- and tomorrow's reminder, which
    /// had been pending a moment earlier, was removed and not put back. What
    /// the user browses cannot be allowed to decide what the phone remembers,
    /// so this is fetched against today and never against `visibleMonth`.
    private(set) var reminderEntries: [PlannerEntry] = []
    private(set) var isLoading = false
    private(set) var isSaving = false
    private(set) var persistenceError: String?
    /// A server-confirmed task completion. Views use this transient handoff to
    /// reward the action without celebrating an optimistic change that later
    /// rolls back.
    private(set) var latestCompletionEvent: PlannerCompletionEvent?

    /// How far ahead "upcoming" looks. Stated rather than assumed, so the list
    /// being short means the diary is empty and not that it was truncated.
    static let upcomingHorizonDays = 60

    /// How far ahead reminders are loaded.
    ///
    /// Comfortably past what the scheduler can actually use -- it takes the ten
    /// soonest entries and seven days of workouts, against the 64 pending
    /// notifications iOS allows -- so the horizon is never the reason something
    /// went unreminded.
    static let reminderHorizonDays = 30

    /// How far back "past due" looks.
    ///
    /// Unbounded before, on the reasoning that overdue work is unbounded in
    /// time. True, but a task nobody did two months ago is not work any more,
    /// and an unbounded list only grows: it filled the page and buried the
    /// items still worth doing. Anything older stays in the database and on
    /// its own day; it just stops being nagged about.
    static let pastDueHorizonDays = 30

    /// How far back a missed *workout* keeps asking, as against a task
    /// somebody wrote for themselves.
    ///
    /// A missed workout is not a debt. "Study" left undone on Tuesday is
    /// still worth doing on Friday; Tuesday's push day is not, because the
    /// rotation has moved on and already put another one in front of you.
    /// Holding both for thirty days meant a rotation running five days a
    /// week could stack twenty dead sessions above the one task somebody
    /// actually meant to keep, and the list stopped being read at all.
    ///
    /// Three days is long enough to pick up a session skipped over a
    /// weekend and short enough that the list stays worth looking at.
    ///
    /// Nothing is deleted. These stay in the database and on their own day,
    /// where the calendar still shows them; they just stop being counted as
    /// outstanding.
    static let missedWorkoutGraceDays = 3

    var connectionRevision: UUID { connectionGeneration }
    var isConnected: Bool { repository != nil }

    /// Why editing is off, or nil when it is available. Shown rather than
    /// leaving a dead control with no explanation.
    var editingBlockedReason: String? {
        if repository == nil { return SaveFailure.notConnected }
        if isSaving { return String(localized: "Saving...", bundle: .app, locale: .app) }
        return nil
    }

    var isEditingEnabled: Bool { editingBlockedReason == nil }

    /// `nil` when it saved, and otherwise why it did not.
    ///
    /// An editor has the store's word for what went wrong -- a refused field,
    /// a dropped connection -- and used to replace it with "please try again",
    /// which is only ever right by accident. This is what an editor calls so
    /// the reason reaches the screen; `save` keeps returning a Bool for the
    /// callers that act on success alone.
    func saveReportingFailure(_ draft: PlannerEntry) async -> String? {
        await save(draft) ? nil : (persistenceError ?? SaveFailure.unexplained)
    }

    /// Save a task and give it the steps written alongside it.
    ///
    /// Steps are created after the task, because each one carries the task's
    /// id and a draft has none until the server answers. The order matters to
    /// the reader as well: a task that saved and then lost a step is a worse
    /// outcome than one that never saved, so the task is never at risk of the
    /// steps failing.
    ///
    /// A step that fails is named rather than swallowed. The task is on the
    /// calendar by then, so saying nothing would leave somebody believing they
    /// had written down work that is not there.
    func saveReportingFailure(_ draft: PlannerEntry, steps: [String]) async -> String? {
        let generation = connectionGeneration
        guard let parent = await persist(draft) else { return persistenceError ?? SaveFailure.unexplained }
        guard generation == connectionGeneration else { return SaveFailure.notConnected }

        let wanted = steps
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !wanted.isEmpty else { return nil }

        // The server may move the first occurrence to a selected weekday.
        // Identical titles are valid. Only the returned parent identifies it.
        var unsaved: [String] = []
        for title in wanted {
            guard generation == connectionGeneration else { return SaveFailure.notConnected }
            if await addSubtask(to: parent, title: title) != nil { unsaved.append(title) }
        }
        guard generation == connectionGeneration else { return SaveFailure.notConnected }
        if let receipt = PlannerEditorReceipt.current, receipt.draftID == draft.id {
            receipt.failedSteps = unsaved
        }
        guard !unsaved.isEmpty else { return nil }
        return unsaved.count == 1
            ? String(localized: "The task saved, but the step “\(unsaved[0])” did not.", bundle: .app, locale: .app)
            : String(localized: "The task saved, but \(unsaved.count) of its steps did not.", bundle: .app, locale: .app)
    }


    init() {}

    // MARK: - Connection

    func connect(configuration: APIConfiguration, token: String) async {
        let generation = UUID()
        connectionGeneration = generation
        calendarRefresh.reset()
        monthReads.invalidate()
        completions.reset()
        latestCompletionEvent = nil
        isLoading = false
        isSaving = false

        do {
            let repository = try PlannerAPIRepository(
                configuration: configuration,
                token: token,
                recoveryScope: EditorDraftRecovery.shared.scope
            )
            self.repository = repository
            await reloadMonth(generation: generation, showsLoadingState: true)
        } catch {
            self.repository = nil
            entriesByDate = [:]
            reminderEntries = []
            persistenceError = error.userFacingMessage
        }
    }

    func disconnect() {
        calendarRefresh.reset()
        monthReads.invalidate()
        completions.reset()
        connectionGeneration = UUID()
        repository = nil
        // One user's plans must never be shown to the next.
        entriesByDate = [:]
        pastDue = []
        upcomingEvents = []
        reminderEntries = []
        persistenceError = nil
        latestCompletionEvent = nil
        isLoading = false
        isSaving = false
        selectedDate = Calendar.current.startOfDay(for: Date())
        visibleMonth = selectedDate
    }

    // MARK: - Reading

    /// The entries on one day, tasks and events together in server order.
    func entries(on date: Date) -> [PlannerEntry] {
        entriesByDate[Self.dateString(date)] ?? []
    }

    /// Whether a day has anything on it, which is what the calendar marks.
    func hasEntries(on date: Date) -> Bool {
        !(entriesByDate[Self.dateString(date)] ?? []).isEmpty
    }

    /// The categories present on a day, in a stable order, for the dots under
    /// a calendar cell.
    func categories(on date: Date) -> [PlannerCategory] {
        var seen: Set<PlannerCategory> = []
        return entries(on: date).compactMap { entry in
            seen.insert(entry.category).inserted ? entry.category : nil
        }
    }

    /// How much of a day's tasks are done, 0...1. Events do not count: they are
    /// not something to finish.
    func progress(on date: Date) -> Double {
        let tasks = entries(on: date).filter(\.isCompletable)
        guard !tasks.isEmpty else { return 0 }
        return Double(tasks.filter(\.isComplete).count) / Double(tasks.count)
    }

    func taskCounts(on date: Date) -> (done: Int, total: Int) {
        let tasks = entries(on: date).filter(\.isCompletable)
        return (tasks.filter(\.isComplete).count, tasks.count)
    }

    /// Reconcile every displayed planner collection after a schedule change.
    /// The sync endpoint returns newly created rows, not an authoritative
    /// snapshot. Reload even when the schedule is empty or only future dates
    /// changed, so deleted rotation tasks cannot remain on Home or Calendar.
    func refreshScheduledWorkouts() async {
        guard repository != nil else { return }
        let generation = connectionGeneration
        monthReads.invalidate()
        await calendarRefresh.refresh { [weak self] in
            guard let self, self.connectionGeneration == generation else { return }
            await self.reloadMonth(generation: generation, showsLoadingState: false)
        }
    }

    // MARK: - Navigation

    func select(_ date: Date) {
        let day = Calendar.current.startOfDay(for: date)
        selectedDate = day
        guard !Self.isSameMonth(day, visibleMonth) else { return }
        visibleMonth = day
        Task { await reloadMonth(generation: connectionGeneration, showsLoadingState: true) }
    }

    func showMonth(offsetBy months: Int) {
        let calendar = Calendar.current
        guard let moved = calendar.date(byAdding: .month, value: months, to: visibleMonth)
        else { return }
        visibleMonth = moved
        Task { await reloadMonth(generation: connectionGeneration, showsLoadingState: true) }
    }

    func showToday() {
        let today = Calendar.current.startOfDay(for: Date())
        let wasElsewhere = !Self.isSameMonth(today, visibleMonth)
        selectedDate = today
        visibleMonth = today
        guard wasElsewhere else { return }
        Task { await reloadMonth(generation: connectionGeneration, showsLoadingState: true) }
    }

    // MARK: - Writing

    func save(_ draft: PlannerEntry) async -> Bool {
        await persist(draft) != nil
    }

    private func persist(_ draft: PlannerEntry) async -> PlannerEntry? {
        guard let repository else {
            persistenceError = SaveFailure.notConnected
            return nil
        }
        guard !isSaving else {
            persistenceError = SaveFailure.alreadySaving
            return nil
        }
        guard !isCompletionPending(draft) else {
            persistenceError = String(localized: "This task is still being ticked off. Try again in a moment.", bundle: .app, locale: .app)
            return nil
        }
        let generation = connectionGeneration
        var draft = draft
        let current = draft.serverID.flatMap { serverID in
            entriesByDate.values.joined().first(where: { $0.serverID == serverID })
                ?? pastDue.first(where: { $0.serverID == serverID })
        }
        // The editor may have opened before a checkbox was confirmed elsewhere.
        // Saving its title/schedule must not restore that old completion value.
        if let current { draft.isComplete = current.isComplete }
        draft.title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.title.isEmpty else {
            persistenceError = String(localized: "A task needs a title.", bundle: .app, locale: .app)
            return nil
        }
        // An event is not something to finish, so it never carries completion.
        if !draft.isCompletable { draft.isComplete = false }
        // Tasks and events draw from different halves of the category list.
        // The server refuses a mismatch, so never send it one.
        if !draft.category.suits(draft.kind) { draft.category = .other }
        // Only a workout task points at a workout; changing the category away
        // from workout must not leave the link dangling behind it.
        if draft.category != .workout { draft.workoutID = nil }
        isSaving = true
        persistenceError = nil

        defer { if connectionGeneration == generation { isSaving = false } }
        do {
            let saved: PlannerEntry
            if draft.serverID == nil {
                saved = try await repository.create(draft)
            } else {
                saved = try await repository.update(draft)
            }
            guard connectionGeneration == generation else { return nil }
            guard let serverID = saved.serverID, serverID > 0 else {
                persistenceError = SaveFailure.unexplained
                return nil
            }
            for date in Array(entriesByDate.keys) {
                entriesByDate[date]?.removeAll { $0.serverID == saved.serverID }
            }
            entriesByDate[saved.date, default: []].append(saved.identified(as: draft.id))
            await reloadMonth(generation: generation, showsLoadingState: false)
            guard connectionGeneration == generation else { return nil }
            // Before or after the edit, a workout task is a planned day. An
            // entry not held here could have been one, so it counts too.
            if draft.standsForWorkout || (current?.standsForWorkout ?? (draft.serverID != nil)) {
                await onWorkoutPlanChanged?()
            }
            guard connectionGeneration == generation else { return nil }
            if let receipt = PlannerEditorReceipt.current, receipt.draftID == draft.id {
                receipt.entry = saved
            }
            return saved
        } catch {
            guard connectionGeneration == generation else { return nil }
            persistenceError = error.userFacingMessage
            return nil
        }
    }

    /// Ticks a task off, or puts it back.
    ///
    /// All copies share the server task's pending control. Only confirmed
    /// completion changes are displayed or celebrated; failures need no rollback.
    func setComplete(_ entry: PlannerEntry, _ isComplete: Bool) {
        guard let repository, !isSaving, entry.isCompletable, let serverID = entry.serverID else { return }
        // A sheet/overdue row may hold an older copy. Read current store state.
        let entry = entriesByDate.values.joined().first { $0.serverID == serverID }
            ?? pastDue.first { $0.serverID == serverID } ?? entry
        let generation = connectionGeneration
        let previous = entry.isComplete
        let accepted = completions.submit(serverID: serverID, current: previous, desired: isComplete,
            operation: { try await repository.setComplete(entry, isComplete).isComplete },
            onSuccess: { [weak self] confirmed in
                guard let self else { return }
                guard connectionGeneration == generation else { return }
                // PATCH owns only completion, not potentially newer row metadata.
                withAnimation(.easeOut(duration: 0.25)) {
                    self.apply(to: entry) { $0.isComplete = confirmed }
                }
                if confirmed {
                    if !previous {
                        let tasks = entriesByDate[entry.date, default: []].filter(\.isCompletable)
                        let completed = tasks.filter(\.isComplete).count
                        latestCompletionEvent = PlannerCompletionEvent(
                            entryID: entry.id,
                            date: entry.date,
                            title: entry.title,
                            completedTasks: completed,
                            totalTasks: tasks.count,
                            clearedDay: !tasks.isEmpty && completed == tasks.count
                        )
                    }
                    retirePastDue(entry.id, generation: generation)
                }
            }, onFailure: { [weak self] error in
                guard let self else { return }
                guard connectionGeneration == generation else { return }
                persistenceError = error.userFacingMessage
                    ?? String(localized: "Couldn't confirm this task. Tap its checkbox to retry.", bundle: .app, locale: .app)
            })
        if accepted { persistenceError = nil }
    }

    // MARK: - Steps
    //
    // Each of these answers nil when it worked and the reason when it did not,
    // which is how every other save in this store reports itself now. A caller
    // shows what came back rather than inventing "please try again".
    //
    // All three take the server's copy of the *parent* back. A task with steps
    // does not own its completion -- the server derives it from them -- so
    // ticking a step can finish or reopen the heading above it, and guessing
    // locally would put the two back into disagreement.

    func addSubtask(to entry: PlannerEntry, title: String) async -> String? {
        guard let repository else { return SaveFailure.notConnected }
        guard let parentID = entry.serverID else {
            return String(localized: "This task has not finished saving yet.", bundle: .app, locale: .app)
        }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return String(localized: "Give the step a name.", bundle: .app, locale: .app) }

        let generation = connectionGeneration
        do {
            let fresh = try await repository.addSubtask(
                toParent: parentID, title: trimmed, on: entry.date
            )
            guard connectionGeneration == generation else { return nil }
            applyServerCopy(fresh, to: entry)
            persistenceError = nil
            return nil
        } catch {
            return error.userFacingMessage ?? SaveFailure.unexplained
        }
    }

    func setSubtaskComplete(
        _ subtask: PlannerSubtask,
        in entry: PlannerEntry,
        _ isComplete: Bool
    ) async -> String? {
        guard let repository else { return SaveFailure.notConnected }
        guard let parentID = entry.serverID else { return SaveFailure.unexplained }

        let generation = connectionGeneration
        do {
            let fresh = try await repository.setSubtaskComplete(
                subtask, isComplete, parentID: parentID
            )
            guard connectionGeneration == generation else { return nil }
            withAnimation(.easeOut(duration: 0.25)) {
                applyServerCopy(fresh, to: entry)
            }
            persistenceError = nil
            return nil
        } catch {
            return error.userFacingMessage ?? SaveFailure.unexplained
        }
    }

    func deleteSubtask(_ subtask: PlannerSubtask, in entry: PlannerEntry) async -> String? {
        guard let repository else { return SaveFailure.notConnected }
        guard let parentID = entry.serverID else { return SaveFailure.unexplained }

        let generation = connectionGeneration
        do {
            let fresh = try await repository.deleteSubtask(subtask, parentID: parentID)
            guard connectionGeneration == generation else { return nil }
            applyServerCopy(fresh, to: entry)
            persistenceError = nil
            return nil
        } catch {
            return error.userFacingMessage ?? SaveFailure.unexplained
        }
    }

    /// Take the server's copy of a row, keeping the local identity the lists
    /// already know it by -- the same reason `identified(as:)` exists.
    private func applyServerCopy(_ fresh: PlannerEntry, to entry: PlannerEntry) {
        apply(to: entry) { $0 = fresh.identified(as: $0.id) }
    }

    func delete(_ entry: PlannerEntry, endsRepeat: Bool = false) {
        guard let repository, !isSaving, !isCompletionPending(entry) else { return }
        let generation = connectionGeneration
        isSaving = true
        persistenceError = nil

        Task {
            do {
                try await repository.delete(entry, endsRepeat: endsRepeat)
                guard connectionGeneration == generation else { return }
                if endsRepeat {
                    // Ending a repeat clears every unfinished day it wrote, not
                    // just this one, so what is left is re-read rather than
                    // guessed at from here.
                    isSaving = false
                    await reloadMonth(generation: generation, showsLoadingState: false)
                    if entry.standsForWorkout { await onWorkoutPlanChanged?() }
                    return
                }
                // Same reasoning as `apply`: the row is held under a different
                // local id in each list, so deleting by that id left a copy
                // behind in whichever list the delete was not made from.
                monthReads.invalidate()
                isLoading = false
                entriesByDate[entry.date]?.removeAll { $0.isSameEntry(as: entry) }
                pastDue.removeAll { $0.isSameEntry(as: entry) }
                upcomingEvents.removeAll { $0.isSameEntry(as: entry) }
                reminderEntries.removeAll { $0.isSameEntry(as: entry) }
                // An overlapping schedule refresh must not restore this row:
                // deleting a workout task removed its scheduled day as well.
                await refreshScheduledWorkouts()
                if entry.standsForWorkout { await onWorkoutPlanChanged?() }
            } catch {
                guard connectionGeneration == generation else { return }
                persistenceError = error.userFacingMessage
            }
            isSaving = false
        }
    }

    func retry() {
        guard repository != nil, !isLoading else { return }
        Task { await reloadMonth(generation: connectionGeneration, showsLoadingState: true) }
    }

    // MARK: - Loading

    private func reloadMonth(generation: UUID, showsLoadingState: Bool) async {
        guard let repository, connectionGeneration == generation else { return }
        // The grid shows a few days either side of the month, so the range is
        // padded rather than clipped to the first and last of the month.
        guard let range = Self.monthRange(around: visibleMonth) else { return }
        let homeDays = PlannerCalendarPolicy.homeAndTrainingWeek(containing: Date())
        let homeRange = homeDays.first.flatMap { start in
            homeDays.last.map { end in (start: Self.dateString(start), end: Self.dateString(end)) }
        }
        let extraHomeRange = homeRange.flatMap {
            $0.start < range.start || $0.end > range.end ? $0 : nil
        }
        let readID = monthReads.begin()
        if showsLoadingState { isLoading = true }
        persistenceError = nil

        defer {
            // The latest read owns the spinner, including a background read
            // that superseded a foreground load. Older reads cannot hide it.
            if connectionGeneration == generation, monthReads.accepts(readID) { isLoading = false }
        }

        do {
            // Give this month's scheduled workouts their planner tasks before
            // reading it back.
            //
            // A rotation materialises months of schedule rows, but a row is
            // not a task: the planner and the calendar read PlannerEntry, and
            // the only sync ran over the current week. So a rotation set today
            // showed nothing beyond Sunday -- the days existed, the tasks they
            // imply did not, and the calendar looked like the rotation had not
            // taken. Asking per month means it also holds when you page ahead.
            //
            // Continue reading existing tasks if sync fails, but surface the
            // error instead of silently leaving a newly scheduled workout out.
            let syncRanges = [range] + (extraHomeRange.map { [$0] } ?? [])
            for requestedRange in syncRanges {
                guard connectionGeneration == generation, monthReads.accepts(readID),
                      !Task.isCancelled else { return }
                do {
                    _ = try await repository.syncScheduledWorkouts(from: requestedRange.start, to: requestedRange.end)
                } catch {
                    guard connectionGeneration == generation, monthReads.accepts(readID),
                          !Task.isCancelled else { return }
                    persistenceError = String(
                        localized: "Workouts could not be synced with your planner. \(error.userFacingMessage ?? SaveFailure.unexplained)",
                        bundle: .app,
                        locale: .app
                    )
                }
            }
            guard connectionGeneration == generation, monthReads.accepts(readID),
                  !Task.isCancelled else { return }
            let read = completions.beginRead()
            let loaded: [PlannerEntry]
            if let extraHomeRange {
                async let month = repository.entries(from: range.start, to: range.end)
                async let home = repository.entries(from: extraHomeRange.start, to: extraHomeRange.end)
                let (monthEntries, homeEntries) = try await (month, home)
                loaded = monthEntries + homeEntries.filter { $0.date < range.start || $0.date > range.end }
            } else {
                loaded = try await repository.entries(from: range.start, to: range.end)
            }
            guard connectionGeneration == generation, monthReads.accepts(readID) else { return }
            entriesByDate = Dictionary(grouping: loaded.map { reconcileCompletion($0, read: read) }, by: \.date)
        } catch {
            guard connectionGeneration == generation, monthReads.accepts(readID) else { return }
            persistenceError = error.userFacingMessage
        }

        guard connectionGeneration == generation, monthReads.accepts(readID),
              !Task.isCancelled else { return }
        await reloadSurroundings(generation: generation, readID: readID)
    }

    /// What is overdue and what is coming, neither of which lives inside the
    /// month on screen.
    private func reloadSurroundings(generation: UUID, readID: UUID) async {
        guard let repository, connectionGeneration == generation,
              monthReads.accepts(readID) else { return }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        guard let yesterday = calendar.date(byAdding: .day, value: -1, to: today),
              let earliest = calendar.date(
                byAdding: .day,
                value: -Self.pastDueHorizonDays,
                to: today
              ),
              let tomorrow = calendar.date(byAdding: .day, value: 1, to: today),
              let horizon = calendar.date(
                byAdding: .day,
                value: Self.upcomingHorizonDays,
                to: today
              ),
              let reminderHorizon = calendar.date(
                byAdding: .day,
                value: Self.reminderHorizonDays,
                to: today
              )
        else { return }

        do {
            let read = completions.beginRead()
            async let overdue = repository.pastDueTasks(
                since: Self.dateString(earliest),
                before: Self.dateString(yesterday)
            )
            async let ahead = repository.upcomingEvents(
                from: Self.dateString(tomorrow),
                to: Self.dateString(horizon)
            )
            // From today, not tomorrow: today's remaining tasks are the ones
            // most worth a countdown, and `upcomingEvents` cannot stand in for
            // this because it asks for `kind: .event` and so never returns a
            // task at all.
            async let remindable = repository.entries(
                from: Self.dateString(today),
                to: Self.dateString(reminderHorizon)
            )
            let (loadedOverdue, loadedAhead, loadedRemindable) =
                try await (overdue, ahead, remindable)
            guard connectionGeneration == generation, monthReads.accepts(readID) else { return }
            // High first, then oldest first. Something marked high has been
            // waiting *and* matters, and sorting by age alone filed it behind
            // whatever happened to be older.
            // ISO-8601 day strings, so a lexical comparison is a date
            // comparison and nothing has to be parsed back.
            let oldestWorkoutStillAsking = calendar.date(
                byAdding: .day,
                value: -Self.missedWorkoutGraceDays,
                to: today
            ).map(Self.dateString)
            pastDue = loadedOverdue
                .map { reconcileCompletion($0, read: read) }
                .filter { entry in
                    guard !entry.isComplete else { return false }
                    // A hand-written task keeps the full horizon; only
                    // workouts age out early.
                    guard entry.category == .workout, entry.workoutID != nil,
                          let cutoff = oldestWorkoutStillAsking
                    else { return true }
                    return entry.date >= cutoff
                }
                .sorted {
                    ($0.priority.rank, $0.date) < ($1.priority.rank, $1.date)
                }
            upcomingEvents = loadedAhead.sorted {
                ($0.date, $0.time ?? "") < ($1.date, $1.time ?? "")
            }
            reminderEntries = loadedRemindable.map { reconcileCompletion($0, read: read) }
        } catch {
            guard connectionGeneration == generation, monthReads.accepts(readID) else { return }
            persistenceError = error.userFacingMessage
        }
    }

    /// Applies a change wherever the entry is held.
    private func reconcileCompletion(_ entry: PlannerEntry, read: PlannerCompletionCoordinator.ReadToken) -> PlannerEntry {
        guard let serverID = entry.serverID else { return entry }
        var result = entry
        result.isComplete = completions.reconcile(entry.isComplete, serverID: serverID, read: read)
        return result
    }

    /// Applies a change wherever the entry is held.
    ///
    /// An overdue task appears in `pastDue` and, if its day happens to fall in
    /// the month on screen, in `entriesByDate` too. Updating only one of them
    /// would leave a task ticked off in one list and outstanding in the other.
    private func apply(to entry: PlannerEntry, _ mutation: (inout PlannerEntry) -> Void) {
        // By server id, not local id: the two lists come from separate reads,
        // so one task is held here as two values with different local ids.
        if let index = entriesByDate[entry.date]?.firstIndex(where: {
            $0.isSameEntry(as: entry)
        }) {
            mutation(&entriesByDate[entry.date]![index])
        }
        if let index = pastDue.firstIndex(where: { $0.isSameEntry(as: entry) }) {
            mutation(&pastDue[index])
        }
        if let index = upcomingEvents.firstIndex(where: { $0.isSameEntry(as: entry) }) {
            mutation(&upcomingEvents[index])
        }
        // Ticking a task off has to reach the reminder list too, or the next
        // rebuild schedules a countdown for something already done.
        if let index = reminderEntries.firstIndex(where: { $0.isSameEntry(as: entry) }) {
            mutation(&reminderEntries[index])
        }
    }

    /// Takes a finished task off the overdue list, but not instantly.
    ///
    /// Overdue means outstanding, so a task that has been done does not belong
    /// there. Removing it the moment it is ticked makes the row vanish before
    /// the line has finished being drawn through it, which reads as the tap
    /// having deleted something. It leaves once the strikethrough has landed.
    private func retirePastDue(_ id: PlannerEntry.ID, generation: UUID) {
        guard pastDue.contains(where: { $0.id == id }) else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(650))
            guard connectionGeneration == generation else { return }
            // It may have been unticked while the strikethrough was still on
            // screen, in which case it is outstanding again and stays.
            guard let entry = pastDue.first(where: { $0.id == id }),
                  entry.isComplete, !isCompletionPending(entry) else { return }
            withAnimation(.easeInOut(duration: 0.35)) {
                pastDue.removeAll { $0.id == id }
            }
        }
    }

    // MARK: - Dates

    /// Literal `YYYY-MM-DD`, built from calendar components rather than a
    /// formatter so it cannot drift with the device locale.
    nonisolated static func dateString(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d-%02d-%02d",
            parts.year ?? 0,
            parts.month ?? 0,
            parts.day ?? 0
        )
    }

    nonisolated static func isSameMonth(_ lhs: Date, _ rhs: Date) -> Bool {
        Calendar.current.isDate(lhs, equalTo: rhs, toGranularity: .month)
    }

    /// A fortnight either side of the month, which covers the leading and
    /// trailing days the grid borrows from the neighbouring months.
    private static func monthRange(around date: Date) -> (start: String, end: String)? {
        let calendar = Calendar.current
        guard let month = calendar.dateInterval(of: .month, for: date),
              let start = calendar.date(byAdding: .day, value: -14, to: month.start),
              let end = calendar.date(byAdding: .day, value: 14, to: month.end)
        else { return nil }
        return (dateString(start), dateString(end))
    }
}

extension PlannerStore {
    /// Sample days for previews and layout checks.
    ///
    /// Never reached when signed in: the real store starts empty and fills from
    /// the API. Deliberately mixed — done and not, timed and untimed, tasks and
    /// events — so a layout that only survives the easy case shows up.
    static var preview: PlannerStore {
        let store = PlannerStore()
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let day = { (offset: Int) in
            dateString(calendar.date(byAdding: .day, value: offset, to: today) ?? today)
        }

        let samples: [PlannerEntry] = [
            PlannerEntry(
                serverID: 1, kind: .task, title: "Morning skincare",
                category: .habit, date: day(0), isComplete: true
            ),
            PlannerEntry(
                serverID: 2, kind: .event, title: "Zoom team meeting",
                category: .meeting, date: day(0), time: "10:00:00",
                durationMinutes: 45
            ),
            PlannerEntry(
                serverID: 10, kind: .event, title: "Sophie's birthday",
                category: .birthday, date: day(0)
            ),
            PlannerEntry(
                serverID: 3, kind: .task, title: "Push Day",
                category: .workout, date: day(0), time: "17:30:00",
                durationMinutes: 90, workoutID: 9, workoutName: "Push Day"
            ),
            PlannerEntry(
                serverID: 4, kind: .task,
                title: "Read a chapter of the statistics book",
                category: .study, priority: .low, date: day(0), time: "21:00:00",
                durationMinutes: 30
            ),
            PlannerEntry(
                serverID: 5, kind: .task, title: "Groceries",
                category: .errand, priority: .high, date: day(0)
            ),
            PlannerEntry(
                serverID: 6, kind: .task, title: "Lights out by eleven",
                category: .sleep, date: day(0), time: "23:00:00"
            ),
            PlannerEntry(
                serverID: 7, kind: .task, title: "Leg Day",
                category: .workout, date: day(1), workoutID: 10, workoutName: "Leg Day"
            ),
            PlannerEntry(
                serverID: 8, kind: .event, title: "Dentist",
                category: .appointment, date: day(2), time: "08:15:00"
            ),
            PlannerEntry(
                serverID: 9, kind: .task, title: "Change the bed",
                category: .home, date: day(4)
            ),
            PlannerEntry(
                serverID: 11, kind: .event, title: "Bank holiday",
                category: .holiday, date: day(5)
            ),
            PlannerEntry(
                serverID: 12, kind: .event, title: "Flight to Lisbon",
                category: .travel, date: day(6), time: "06:40:00"
            ),
        ]
        // Sorted the way the server sorts, so a preview cannot show an order
        // the real thing would never produce: priority, then untimed before
        // timed, then the clock.
        store.entriesByDate = Dictionary(grouping: samples, by: \.date)
            .mapValues { day in
                day.sorted { ($0.priority.rank, $0.time ?? "") < ($1.priority.rank, $1.time ?? "") }
            }
        store.pastDue = [
            PlannerEntry(
                serverID: 21, kind: .task, title: "Book the physio",
                category: .health, priority: .high, date: day(-2), time: "09:00:00"
            ),
            PlannerEntry(
                serverID: 20, kind: .task, title: "Renew gym membership",
                category: .errand, date: day(-9)
            ),
        ]
        store.upcomingEvents = [
            PlannerEntry(
                serverID: 30, kind: .event, title: "Dentist",
                category: .appointment, date: day(2), time: "08:15:00"
            ),
            PlannerEntry(
                serverID: 31, kind: .event, title: "Bank holiday",
                category: .holiday, date: day(5)
            ),
            PlannerEntry(
                serverID: 32, kind: .event, title: "Flight to Lisbon",
                category: .travel, date: day(6), time: "06:40:00"
            ),
        ]
        return store
    }
}
