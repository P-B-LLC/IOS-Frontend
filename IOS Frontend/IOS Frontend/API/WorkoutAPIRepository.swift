//
//  WorkoutAPIRepository.swift
//  IOS Frontend
//
//  OAS-generated workout, schedule, and session operations.
//

import Foundation
// Needed to build the null half of a nullable enum field, whose generated
// type is an OpenAPIRuntime value container.
import OpenAPIRuntime
import RepbaseAPI
import CryptoKit

actor WorkoutAPIRepository {
    private let configuration: APIConfiguration
    private let client: Client
    private let recoveryScope: EditorDraftRecovery.Scope?
    enum PlannedSetFailure: LocalizedError {
        case unsupported, invalid, unconfirmed
        var errorDescription: String? {
            switch self {
            case .unsupported:
                return String(localized: "Per-set planning is not available on this server yet. Your draft is kept. Try again after the backend is updated.", bundle: .app, locale: .app)
            case .invalid:
                return String(localized: "Check your planned sets. Use 1–1000 reps and a valid weight for each set.", bundle: .app, locale: .app)
            case .unconfirmed:
                return String(localized: "Your planned sets could not be confirmed. Your draft is kept; retry to reload them safely.", bundle: .app, locale: .app)
            }
        }
    }
    private struct SessionStartContext: Codable, Sendable {
        let workout: Workout
        let day: Weekday
    }
    struct LoggedSet: Sendable {
        let id: Int
        let weightKilograms: String
        let reps: String
        let distanceKilometers: String
    }
    enum RecoveryFailure: LocalizedError {
        case unavailable, differentStart, finishedStart
        var errorDescription: String? {
            switch self {
            case .unavailable:
                return String(localized: "Local save recovery is unavailable. Reconnect your account and try again.", bundle: .app, locale: .app)
            case .differentStart:
                return String(
                    localized: "A previous workout start is waiting to be confirmed. Retry workout sync before starting another workout.",
                    bundle: .app,
                    locale: .app
                )
            case .finishedStart:
                return String(
                    localized: "The previous session has already ended or was removed. You can now start a new workout.",
                    bundle: .app,
                    locale: .app
                )
            }
        }
    }
    private struct TemplateCreateIntent: Codable, Sendable {
        let draft: Workout
        let request: Components.Schemas.WorkoutTemplateRequest
        /// The Idempotency-Key, when it is not the draft's id. Set only after
        /// the server said the draft's id had already saved something else;
        /// nil in every intent written before that could happen.
        var operationID: UUID?

        var key: UUID { operationID ?? draft.id }
    }

    init(configuration: APIConfiguration, token: String, recoveryScope: EditorDraftRecovery.Scope? = nil) throws {
        self.configuration = configuration
        self.recoveryScope = recoveryScope
        client = try RepbaseAPIClientFactory.makeAuthenticated(
            serverURL: configuration.serverURL,
            token: token,
            allowInsecureLocalhost: configuration.allowsInsecureLocalhost
        )
    }

    // MARK: - Week loading

    /// Every workout scheduled in the week, grouped by day. A date can carry
    /// more than one schedule, so each day maps to a list in schedule order
    /// rather than a single workout.
    ///
    /// `upcomingDays` are the days after this week that can be planned on,
    /// with the weekday each falls on. Their workouts come back in
    /// `LoadedWeek.upcoming`, by date.
    func loadWeek(dateByDay: [Weekday: String], upcomingDays: [String: Weekday] = [:]) async throws -> LoadedWeek {
        // Fill the week in from the user's weekly repeats before reading it, so
        // a new week arrives already planned rather than empty. The server
        // leaves finished weeks alone, and adding a day it already planned is a
        // no-op, so this is safe on every load.
        if let weekStart = dateByDay[.monday] {
            try await planWeek(start: weekStart)
        }
        // The days after this week are next week's, and somebody planning
        // next Tuesday should see the workout that repeats every Tuesday
        // there, not an empty day it would later turn up on.
        if let nextWeekStart = upcomingDays.first(where: { $0.value == .monday })?.key {
            try await planWeek(start: nextWeekStart)
        }

        async let schedulesRequest = fetchAllSchedules()
        async let workoutsRequest = fetchAllWorkouts()
        async let recurrencesRequest = fetchAllRecurrences()
        let (schedules, templates, recurrences) = try await (
            schedulesRequest,
            workoutsRequest,
            recurrencesRequest
        )

        let dayByDate = Dictionary(
            uniqueKeysWithValues: dateByDay.map { ($0.value, $0.key) }
        )
        let templateByID = Dictionary(
            uniqueKeysWithValues: templates.map { ($0.id, $0) }
        )
        var recurrenceIDs: [String: Int] = [:]
        for rule in recurrences {
            let key = Self.recurrenceKey(
                workout: rule.workout,
                weekday: rule.weekday.value1.rawValue
            )
            recurrenceIDs[key] = rule.id
        }

        var result: [Weekday: [Workout]] = [:]
        var upcoming: [String: [Workout]] = [:]
        for schedule in schedules.sorted(by: { $0.id < $1.id }) {
            let thisWeek = dayByDate[schedule.scheduledDate]
            guard let day = thisWeek ?? upcomingDays[schedule.scheduledDate],
                  let template = templateByID[schedule.workout] else {
                continue
            }

            let exercises = try template.exercises
                .sorted {
                    ($0.order ?? 1, $0.id) < ($1.order ?? 1, $1.id)
                }
                .map(Self.plannedExercise(from:))

            let workout = Workout(
                // The schedule row, not the template: the same workout
                // planned on Monday and Wednesday is two of these, and
                // keying on the template would make them one.
                id: .stable(forServerID: schedule.id),
                serverID: template.id,
                scheduleID: schedule.id,
                scheduledDate: schedule.scheduledDate,
                name: template.name,
                type: Self.workoutType(from: template.workoutType),
                activity: Self.activity(of: template),
                cardioMachine: Self.cardioMachine(from: template.cardioMachine),
                cardioTargetMinutes: template.cardioTargetMinutes.map(Int.init),
                recurrenceID: recurrenceIDs[
                    Self.recurrenceKey(
                        workout: template.id,
                        weekday: day.apiValue
                    )
                ],
                exercises: exercises
            )
            if thisWeek != nil {
                result[day, default: []].append(workout)
            } else {
                upcoming[schedule.scheduledDate, default: []].append(workout)
            }
        }

        // Built from the templates already in hand. This used to be a second
        // call to workoutLibrary(), which paged the whole workout table a
        // second time, sequentially, for data this function had already read.
        let library = try templates
            .map(Self.summary(from:))
            .sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }

        return LoadedWeek(schedule: result, upcoming: upcoming, library: library)
    }

    /// A social save changes one template, even when the week cannot be loaded.
    func savedWorkout(id: Int) async throws -> WorkoutSummary {
        let output = try await client.workoutsRetrieve(path: .init(id: id))
        switch output {
        case .ok(let response):
            let template = try response.body.json
            guard template.id == id else { throw APIServiceError.malformedResponse }
            return try Self.summary(from: template)
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// One workout as the name-suggestion list wants it.
    private static func summary(
        from template: Components.Schemas.WorkoutTemplate
    ) throws -> WorkoutSummary {
        try WorkoutSummary(
            serverID: template.id,
            name: template.name,
            type: workoutType(from: template.workoutType),
            activity: activity(of: template),
            exercises: template.exercises
                .sorted { ($0.order ?? 1, $0.id) < ($1.order ?? 1, $1.id) }
                .map(plannedExercise(from:)),
            cardioMachine: cardioMachine(from: template.cardioMachine),
            cardioTargetMinutes: template.cardioTargetMinutes.map(Int.init),
            // Nil from a server that does not report it yet; the library then
            // simply does not say when a workout was last done.
            lastPerformedAt: template.lastPerformedAt
        )
    }

    /// One planned exercise, as a workout's saved row describes it.
    ///
    /// The row's id is the identity, not the exercise's: two sets of the same
    /// movement are two rows sharing one exercise id, so that id cannot tell
    /// them apart. Fields a server does not send yet read as "nothing
    /// planned", which is what they meant before they existed.
    private static func plannedExercise(
        from relation: Components.Schemas.WorkoutExercise
    ) throws -> Exercise {
        let plan = try (relation.plannedSets ?? []).map(Self.plannedSet(from:))
        guard WorkoutPlannedSetPolicy.isValid(plan) else { throw APIServiceError.malformedResponse }
        return Exercise(
            id: .stable(forServerID: relation.id),
            serverID: relation.exercise,
            workoutExerciseID: relation.id,
            serverName: relation.exerciseName,
            name: relation.exerciseName,
            sets: safeSetCount(relation.targetSets),
            setTypes: (relation.setTypes ?? []).map(setType(from:)),
            restSeconds: relation.restSeconds,
            supersetGroup: relation.supersetGroup,
            targetReps: relation.targetReps.flatMap { Int(exactly: $0) },
            targetWeightKilograms: relation.targetWeightKg,
            plannedSets: plan
        )
    }

    nonisolated static func plannedSet(from row: Components.Schemas.WorkoutPlannedSet) throws -> WorkoutPlannedSet {
        guard let id = UUID(uuidString: row.id) else { throw APIServiceError.malformedResponse }
        let result = WorkoutPlannedSet(id: id, setType: setType(from: row.setType),
                                      targetReps: row.targetReps, targetWeightKilograms: row.targetWeightKg)
        guard WorkoutPlannedSetPolicy.isValid([result]) else { throw APIServiceError.malformedResponse }
        return result
    }

    nonisolated static func plannedSetPayloads(_ rows: [WorkoutPlannedSet]) throws -> [Components.Schemas.WorkoutPlannedSetRequest] {
        guard WorkoutPlannedSetPolicy.isValid(rows) else { throw PlannedSetFailure.invalid }
        return rows.map { row in
            .init(id: row.id.uuidString.lowercased(), setType: setTypePayload(row.setType), targetReps: row.targetReps,
                  targetWeightKg: WorkoutPlannedSetPolicy.canonicalWeight(row.targetWeightKilograms))
        }
    }

    /// Probe before resolving/creating exercises or submitting any write. A
    /// pre-feature backend may silently discard unknown fields; readback alone
    /// would detect that only after a partial save had already happened.
    private func requirePlannedSetSupport() async throws {
        let output = try await client.workoutsCapabilitiesRetrieve()
        switch output {
        case .ok(let response):
            guard try response.body.json.plannedSetsVersion >= 1 else { throw PlannedSetFailure.unsupported }
        case .undocumented(404, _): throw PlannedSetFailure.unsupported
        case .undocumented(let statusCode, _): throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// Reads the saved workout back and checks it holds the plan that was sent.
    ///
    /// `exerciseIDs` are the exercises the request named, in order. A row is
    /// the right one when it points at that exercise: the server resolves a
    /// name it knows by another spelling -- "Biking" is the library's
    /// "Cycling", "pull-up" its "Pull Up" -- so comparing names refused a plan
    /// that had saved exactly as asked.
    private func confirmPlan(_ expected: [Exercise], exerciseIDs: [Int], templateID: Int) async throws {
        let output = try await client.workoutsRetrieve(path: .init(id: templateID))
        let template: Components.Schemas.WorkoutTemplate
        switch output {
        case .ok(let response): template = try response.body.json
        case .undocumented(let status, _): throw APIServiceError.undocumentedStatus(status)
        }
        let actual = template.exercises.sorted { ($0.order ?? 1, $0.id) < ($1.order ?? 1, $1.id) }
        guard template.id == templateID, expected.count == actual.count,
              exerciseIDs.count == expected.count else { throw PlannedSetFailure.unconfirmed }
        for ((draft, row), sentExerciseID) in zip(zip(expected, actual), exerciseIDs) {
            let reloaded = try Self.plannedExercise(from: row)
            guard row.exercise == sentExerciseID,
                  (draft.workoutExerciseID == nil || draft.workoutExerciseID == row.id),
                  draft.plannedSetTypes == reloaded.plannedSetTypes,
                  WorkoutPlannedSetPolicy.sameTargets(draft.plannedSets, reloaded.plannedSets)
            else { throw PlannedSetFailure.unconfirmed }
            if draft.plannedSets.isEmpty {
                guard draft.targetSets == reloaded.targetSets, draft.targetReps == reloaded.targetReps,
                      draft.targetWeightKilograms.flatMap({ Decimal(string: $0) }) == reloaded.targetWeightKilograms.flatMap({ Decimal(string: $0) })
                else { throw PlannedSetFailure.unconfirmed }
            }
        }
    }

    nonisolated static func setType(from value: Components.Schemas.SetTypeEnum) -> WorkoutSetType {
        switch value {
        case .normal: return .normal
        case .warmup: return .warmup
        case .drop: return .drop
        case .failure: return .failure
        }
    }

    nonisolated static func setTypePayload(_ type: WorkoutSetType) -> Components.Schemas.SetTypeEnum {
        switch type {
        case .normal: return .normal
        case .warmup: return .warmup
        case .drop: return .drop
        case .failure: return .failure
        }
    }

    /// Identifies a repeat by the workout it schedules and the day it lands on,
    /// which is what the app has in hand when drawing a day.
    private static func recurrenceKey(workout: Int, weekday: Int) -> String {
        "\(workout)-\(weekday)"
    }

    /// Asks the server to turn this week's weekly repeats into scheduled days.
    private func planWeek(start: String) async throws {
        let output = try await client.schedulesPlanWeekCreate(
            body: .json(Components.Schemas.PlanWeekRequest(start: start))
        )
        switch output {
        case .ok:
            return
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    // MARK: - Weekly repeats

    /// Makes a workout come back on this weekday every week, and returns the
    /// repeat's identifier.
    func startRepeating(_ workout: Workout, on day: Weekday) async throws -> Int {
        guard let templateID = workout.serverID else {
            throw APIServiceError.missingServerIdentifier(
                String(localized: "Workout", bundle: .app, locale: .app, comment: "Names what is missing in “%@ has not been saved to the server yet.”")
            )
        }

        let output = try await client.recurrencesCreate(
            body: .json(
                Components.Schemas.WorkoutRecurrenceRequest(
                    workout: templateID,
                    weekday: .init(value1: Self.weekdayPayload(day))
                )
            )
        )
        switch output {
        case .created(let response):
            return try response.body.json.id
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// Stops a weekly repeat. The server clears the weeks it had planned ahead
    /// and leaves this week, and every finished week, exactly as they are.
    func stopRepeating(_ workout: Workout) async throws {
        guard let recurrenceID = workout.recurrenceID else {
            throw APIServiceError.missingServerIdentifier(
                String(localized: "Weekly repeat", bundle: .app, locale: .app, comment: "Names what is missing in “%@ has not been saved to the server yet.”")
            )
        }

        let output = try await client.recurrencesDestroy(
            path: .init(id: recurrenceID)
        )
        switch output {
        case .noContent:
            return
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    private static func weekdayPayload(_ day: Weekday) -> Components.Schemas.WeekdayEnum {
        Components.Schemas.WeekdayEnum(rawValue: day.apiValue) ?? ._0
    }

    // MARK: - Workout planning

    func saveWorkout(
        _ draft: Workout,
        replacing existing: Workout?,
        scheduledDate: String
    ) async throws -> Int {
        if let existing, let workoutID = existing.serverID {
            try await updateWorkout(
                draft,
                existing: existing,
                workoutID: workoutID
            )
            return workoutID
        } else {
            return try await createTemplate(draft, initialDate: scheduledDate)
        }
    }

    /// Puts a workout the user already has onto a date.
    ///
    /// Only a schedule row is written. Nothing about the template is touched:
    /// not its exercises, not the WorkoutExercise rows joining them, not the
    /// target sets, and it is never removed from wherever else it is planned.
    /// Reusing a saved workout is scheduling it, not rewriting it.
    func scheduleExistingWorkout(templateID: Int, on date: String) async throws -> Int {
        try await scheduleWorkout(templateID: templateID, scheduledDate: date)
    }

    /// Empties the schedule from today, so somebody can plan again.
    ///
    /// Returns how many days were cleared. Refused by the server while a
    /// rotation is running, since a rotation would write the days straight
    /// back -- the app only offers this when there is not one.
    @discardableResult
    func clearSchedule() async throws -> Int {
        let output = try await client.schedulesClearCreate()
        switch output {
        case .ok(let response):
            return try response.body.json.cleared
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// Deletes a saved workout outright.
    ///
    /// Not the same as unscheduling it from a day: this removes the workout
    /// itself, and the days it was planned on go with it. The server refuses
    /// when a rotation is built out of it, because a rotation with a hole in
    /// it is a shape nothing can read -- that arrives as a 400 carrying the
    /// reason, which is worth showing rather than turning into a status code.
    func deleteSavedWorkout(id: Int) async throws {
        let output = try await client.workoutsDestroy(path: .init(id: id))
        switch output {
        case .noContent:
            return
        case .undocumented(let statusCode, let payload):
            throw await RepbaseAPIHTTPError.decode(
                statusCode: statusCode,
                payload: payload
            )
        }
    }

    func removeSchedule(_ workout: Workout) async throws {
        guard let scheduleID = workout.scheduleID else {
            throw APIServiceError.missingServerIdentifier(
                String(localized: "Workout schedule", bundle: .app, locale: .app, comment: "Names what is missing in “%@ has not been saved to the server yet.”")
            )
        }

        let output = try await client.schedulesDestroy(
            path: .init(id: scheduleID)
        )
        switch output {
        case .noContent:
            return
        case .undocumented(404, _):
            // Already gone -- removed from the calendar, or on another device,
            // which takes the scheduled day with it. That is what was asked.
            return
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// Creates a workout and its exercises, and answers with its server id.
    ///
    /// Nothing is put on the calendar. A rotation works out its own dates from
    /// its anchor, so a schedule row written here would land the workout on a
    /// day the cycle did not choose, and the cycle would then write its own
    /// alongside it.
    func createTemplate(_ draft: Workout, initialDate: String? = nil) async throws -> Int {
        try await requirePlannedSetSupport()
        for exercise in draft.exercises { _ = try Self.plannedSetPayloads(exercise.plannedSets) }
        let operationKey = WorkoutTemplateCreation.recoveryKey(for: draft.id)
        var intent: TemplateCreateIntent?
        if let recoveryScope {
            intent = try await EditorDraftRecovery.shared.load(TemplateCreateIntent.self, key: operationKey, scope: recoveryScope)
        }
        if intent == nil {
            // A new draft must save its selections even when its name resembles
            // an existing template. Explicit reuse goes through scheduling by ID.
            var resolved: [String: Int] = [:]
            var selections: [WorkoutTemplateCreation.Selection] = []
            let supersets = WorkoutStructureDiff.normalizedSupersets(draft.exercises.map(\.supersetGroup))
            for (exercise, superset) in zip(draft.exercises, supersets) {
                let exerciseID = try await resolveExercise(exercise, resolved: &resolved)
                selections.append(.init(
                    exerciseID: exerciseID, targetSets: exercise.targetSets,
                    targetReps: exercise.targetReps, targetWeightKilograms: exercise.targetWeightKilograms,
                    restSeconds: exercise.restSeconds, supersetGroup: superset,
                    setTypes: WorkoutStructureDiff.storedSetTypes(exercise.plannedSetTypes).map(Self.setTypePayload),
                    plannedSets: try Self.plannedSetPayloads(exercise.plannedSets)
                ))
            }
            let request = try Components.Schemas.WorkoutTemplateRequest(
                name: draft.name, workoutType: Self.workoutTypePayload(draft.type),
                activity: draft.activity.rawValue,
                cardioMachine: draft.cardioMachine.flatMap(Self.cardioEnum)
                    .map { .CardioMachineEnum($0) } ?? .NullEnum(.init()),
                cardioTargetMinutes: draft.cardioTargetMinutes.map(Int64.init),
                initialExercises: WorkoutTemplateCreation.initialExercises(selections), initialDate: initialDate,
                plannedSetsVersion: 1
            )
            let snapshot = TemplateCreateIntent(draft: draft, request: request)
            if let recoveryScope {
                intent = try await EditorDraftRecovery.shared.capture(snapshot, key: operationKey, scope: recoveryScope)
            } else { intent = snapshot }
        }
        guard var intent else {
            throw APIServiceError.missingServerIdentifier(
                String(localized: "Workout save intent", bundle: .app, locale: .app, comment: "Names what is missing in “%@ has not been saved to the server yet.”")
            )
        }
        let template: Components.Schemas.WorkoutTemplate
        do {
            template = try await sendCreate(&intent, operationKey: operationKey)
        } catch let error as RepbaseAPIHTTPError where error.statusCode == 400 {
            if let recoveryScope { try await EditorDraftRecovery.shared.remove(key: operationKey, scope: recoveryScope) }
            throw error
        }
        if intent.draft != draft {
            // Confirmed inside, against the plan that update sent.
            try await updateWorkout(draft, existing: intent.draft, workoutID: template.id)
        } else {
            let sent = (intent.request.initialExercises ?? []).map(\.exercise)
            try await confirmPlan(draft.exercises, exerciseIDs: sent, templateID: template.id)
        }
        // Keep the original request until the store confirms the saved
        // template/date by ID. A failed readback must remain retry-safe.
        return template.id
    }

    /// Sends a create, and once more under a key of its own if the server
    /// says this key already saved something else.
    ///
    /// The server keeps one answer per key and says 409 when a key that
    /// already saved a different workout comes back with this one. Nothing of
    /// this request was saved, so it is sent again under a fresh key -- kept
    /// with the intent, so a retry after a lost answer still replays this
    /// save rather than making two. A day screen used to give every new
    /// workout the same draft id, which is how a key came to be spent;
    /// drafts recovered from then still carry it.
    private func sendCreate(
        _ intent: inout TemplateCreateIntent,
        operationKey: String
    ) async throws -> Components.Schemas.WorkoutTemplate {
        do {
            return try await WorkoutTemplateCreation.send(intent.request, operationID: intent.key, using: client)
        } catch let error as RepbaseAPIHTTPError where error.statusCode == 409 {
            // `WorkoutTemplateCreation.send` reports every refusal as a
            // decoded RepbaseAPIHTTPError, never as an undocumented status.
            _ = error
            intent.operationID = UUID()
            if let recoveryScope {
                try await EditorDraftRecovery.shared.save(intent, key: operationKey, scope: recoveryScope)
            }
            return try await WorkoutTemplateCreation.send(intent.request, operationID: intent.key, using: client)
        }
    }

    func acknowledgeTemplateSave(draftID: UUID) async throws {
        guard let recoveryScope else { return }
        try await EditorDraftRecovery.shared.remove(key: WorkoutTemplateCreation.recoveryKey(for: draftID), scope: recoveryScope)
    }

    private func scheduleWorkout(
        templateID: Int,
        scheduledDate: String
    ) async throws -> Int {
        let output = try await client.schedulesCreate(
            body: .json(
                Components.Schemas.WorkoutScheduleRequest(
                    workout: templateID,
                    scheduledDate: scheduledDate
                )
            )
        )
        switch output {
        case .created(let response):
            let row = try response.body.json
            guard row.workout == templateID, row.scheduledDate == scheduledDate else {
                throw APIServiceError.malformedResponse
            }
            return row.id
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// Saves a library workout edited outside any day: its name, kind and
    /// plan, without scheduling it anywhere.
    func updateTemplate(_ draft: Workout) async throws {
        guard let workoutID = draft.serverID else {
            throw APIServiceError.missingServerIdentifier(
                String(localized: "Workout", bundle: .app, locale: .app, comment: "Names what is missing in “%@ has not been saved to the server yet.”")
            )
        }
        try await updateWorkout(draft, existing: draft, workoutID: workoutID)
    }

    /// Replaces only a workout's exercise plan, leaving its name, kind and
    /// finisher alone. Used when a reshaped session is kept as the plan.
    func replacePlan(workoutID: Int, exercises: [Exercise]) async throws {
        try await requirePlannedSetSupport()
        let plan = try await planRequest(for: exercises)
        let output = try await client.workoutsPartialUpdate(
            path: .init(id: workoutID),
            body: .json(.init(exercisePlan: plan, plannedSetsVersion: 1))
        )
        switch output {
        case .ok: try await confirmPlan(exercises, exerciseIDs: plan.map(\.exercise), templateID: workoutID)
        case .undocumented(let statusCode, let payload):
            throw await RepbaseAPIHTTPError.decode(statusCode: statusCode, payload: payload)
        }
    }

    /// The plan rows a PATCH carries. A row that came from the saved workout
    /// names its `relation_id`, so the server updates it in place and its
    /// history stays attached; a new one is created.
    private func planRequest(for exercises: [Exercise]) async throws -> [Components.Schemas.WorkoutPlanExerciseRequest] {
        for exercise in exercises { _ = try Self.plannedSetPayloads(exercise.plannedSets) }
        var resolved: [String: Int] = [:]
        var plan: [Components.Schemas.WorkoutPlanExerciseRequest] = []
        let supersets = WorkoutStructureDiff.normalizedSupersets(exercises.map(\.supersetGroup))
        for (index, (exercise, superset)) in zip(exercises, supersets).enumerated() {
            let exerciseID = try await resolveExercise(exercise, resolved: &resolved)
            plan.append(.init(
                relationId: exercise.workoutExerciseID,
                exercise: exerciseID, order: index + 1,
                targetSets: exercise.targetSets.map(Int64.init),
                targetReps: exercise.targetReps.map(Int64.init),
                targetWeightKg: exercise.targetWeightKilograms,
                restSeconds: exercise.restSeconds,
                supersetGroup: superset,
                // Always sent, even empty: on an edit, leaving it out would
                // keep the old kinds, and clearing them is a real change.
                setTypes: WorkoutStructureDiff.storedSetTypes(exercise.plannedSetTypes).map(Self.setTypePayload),
                plannedSets: try Self.plannedSetPayloads(exercise.plannedSets)
            ))
        }
        return plan
    }

    private func updateWorkout(
        _ draft: Workout,
        existing: Workout,
        workoutID: Int
    ) async throws {
        try await requirePlannedSetSupport()
        let plan = try await planRequest(for: draft.exercises)
        let output = try await client.workoutsPartialUpdate(
            path: .init(id: workoutID),
            body: .json(.init(
                name: draft.name,
                workoutType: Self.workoutTypePayload(draft.type),
                activity: draft.activity.rawValue,
                cardioMachine: draft.cardioMachine.flatMap(Self.cardioEnum)
                    .map { .CardioMachineEnum($0) } ?? .NullEnum(.init()),
                cardioTargetMinutes: draft.cardioTargetMinutes.map(Int64.init),
                exercisePlan: plan,
                plannedSetsVersion: 1
            ))
        )
        switch output {
        case .ok: try await confirmPlan(draft.exercises, exerciseIDs: plan.map(\.exercise), templateID: workoutID)
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// The id of the exercise this draft names, creating it if the account has
    /// never used it.
    ///
    /// `resolved` carries the names settled earlier in the same save, so a
    /// workout listing an exercise twice asks the server once. Everything else
    /// is a single name lookup; the whole catalogue used to be paged down first
    /// to do this comparison on the phone.
    private func resolveExercise(
        _ draft: Exercise,
        resolved: inout [String: Int]
    ) async throws -> Int {
        let normalizedName = Self.normalized(draft.name)
        if let serverID = draft.serverID,
           Self.normalized(draft.serverName ?? draft.name) == normalizedName {
            return serverID
        }
        if let known = resolved[normalizedName] {
            return known
        }
        if let match = try await findExercise(named: draft.name) {
            resolved[normalizedName] = match.id
            return match.id
        }

        // A library exercise the server does not have yet -- an older server
        // without the library -- is created as the account's own, and keeps
        // its muscle group so filters still place it.
        let output = try await client.exercisesCreate(
            body: .json(
                Components.Schemas.ExerciseRequest(
                    name: draft.name,
                    muscleGroup: ExerciseLibrary.shared?.exercise(named: draft.name)?.region?.serverName
                )
            )
        )
        switch output {
        case .created(let response):
            let exercise = try response.body.json
            resolved[Self.normalized(exercise.name)] = exercise.id
            return exercise.id
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// One exercise by name, or nil when the account has never used it.
    ///
    /// The server matches without regard to case or surrounding space, the same
    /// way `normalized` does, so the comparison no longer has to happen here
    /// over every row in the catalogue.
    private func findExercise(
        named name: String
    ) async throws -> Components.Schemas.Exercise? {
        let output = try await client.exercisesList(query: .init(name: name))
        switch output {
        case .ok(let response):
            return try response.body.json.results.first
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    // MARK: - Workout sessions

    func preferredWeightUnit() async throws -> WorkoutWeightUnit {
        switch try await client.meRetrieve() {
        case .ok(let response):
            return try response.body.json.unitPreference?.rawValue == "imperial" ? .imperial : .metric
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// Saves the unit weights are shown in by default, on the account, so
    /// every device and the web show the same one.
    @discardableResult
    func setPreferredWeightUnit(_ unit: WorkoutWeightUnit) async throws -> WorkoutWeightUnit {
        let output = try await client.mePartialUpdate(
            body: .json(.init(unitPreference: unit == .imperial ? .imperial : .metric))
        )
        switch output {
        case .ok(let response):
            return try response.body.json.unitPreference?.rawValue == "imperial" ? .imperial : .metric
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// Page on demand. `search` narrows to names containing it and `mine` to
    /// the account's own exercises; a server from before either existed
    /// ignores them and answers with the plain page, which the catalogue
    /// filters itself, so neither is relied on to be honoured.
    func exerciseChoices(page: Int = 1, search: String? = nil, mine: Bool = false) async throws -> WorkoutExercisePage {
        let output = try await client.exercisesList(query: .init(
            mine: mine ? true : nil,
            page: page,
            search: search.flatMap { $0.isEmpty ? nil : $0 }
        ))
        switch output {
        case .ok(let success):
            let response = try success.body.json
            var visited: Set<Int> = [page]
            let next = try nextPage(response.next, visited: &visited)
            guard next == nil || next! > page else { throw APIServiceError.untrustedPaginationURL }
            return WorkoutExercisePage(items: response.results.map {
                WorkoutExerciseChoice(
                    id: $0.id, name: $0.name, muscleGroup: $0.muscleGroup ?? "",
                    // Somebody's own exercise has its creator set; the shared
                    // catalogue's does not. The server never returns another
                    // person's custom exercises.
                    isCustom: $0.createdBy != nil
                )
            }, nextPage: next)
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    func startSession(
        for workout: Workout,
        on day: Weekday
    ) async throws -> ActiveWorkoutSession {
        guard let recoveryScope else { throw RecoveryFailure.unavailable }
        try await WorkoutWriteRecovery.finishConsumption(key: "session-start", contextKey: "session-start-context", scope: recoveryScope)
        guard workout.serverID != nil else {
            throw APIServiceError.missingServerIdentifier(
                String(localized: "Workout", bundle: .app, locale: .app, comment: "Names what is missing in “%@ has not been saved to the server yet.”")
            )
        }
        let context = try await EditorDraftRecovery.shared.capture(
            SessionStartContext(workout: workout, day: day), key: "session-start-context", scope: recoveryScope)
        guard context.workout.serverID == workout.serverID, context.day == day else { throw RecoveryFailure.differentStart }
        let workout = context.workout
        let day = context.day
        guard let workoutServerID = workout.serverID else {
            throw APIServiceError.missingServerIdentifier(
                String(localized: "Workout", bundle: .app, locale: .app, comment: "Names what is missing in “%@ has not been saved to the server yet.”")
            )
        }

        let receipt: WorkoutWriteRecovery.Receipt<Components.Schemas.WorkoutSessionRequest>
        do {
            receipt = try await WorkoutWriteRecovery.create(key: "session-start",
                payload: Components.Schemas.WorkoutSessionRequest(workout: workoutServerID), scope: recoveryScope,
                delete: { _ in throw RecoveryFailure.unavailable },
                send: { [client] operationID, request in
                    let output = try await client.sessionsCreate(headers: .init(idempotencyKey: operationID.uuidString), body: .json(request))
                    switch output {
                    case .created(let response): return try response.body.json.id
                    case .undocumented(let status, _): throw APIServiceError.undocumentedStatus(status)
                    }
                })
        } catch APIServiceError.undocumentedStatus(400) {
            try await EditorDraftRecovery.shared.remove(key: "session-start-context", scope: recoveryScope)
            throw APIServiceError.undocumentedStatus(400)
        }
        guard let createdID = receipt.resourceID else { throw APIServiceError.malformedResponse }

        let startOutput = try await client.sessionsStartCreate(
            path: .init(id: createdID)
        )
        let started: Components.Schemas.WorkoutSession
        switch startOutput {
        case .ok(let response):
            started = try response.body.json
        case .undocumented(let statusCode, _):
            if statusCode == 404 {
                try await acknowledgeSessionStart(id: createdID)
                throw RecoveryFailure.finishedStart
            }
            if statusCode == 409 {
                let current = try await client.sessionsRetrieve(path: .init(id: createdID))
                if case .ok(let response) = current, try response.body.json.status.value1 == .completed {
                    try await acknowledgeSessionStart(id: createdID)
                    throw RecoveryFailure.finishedStart
                }
            }
            throw APIServiceError.undocumentedStatus(statusCode)
        }

        // Asked for by session. This used to read every session-exercise row
        // the account owns and filter here, so opening one session got slower
        // with every session ever logged.
        let sessionRelations = try await fetchSessionExercises(session: createdID)
            .sorted { ($0.order ?? 1, $0.id) < ($1.order ?? 1, $1.id) }

        guard started.id == createdID,
              WorkoutSelectionPolicy.sameTemplate(expected: workoutServerID, actual: started.workout),
              sessionRelations.allSatisfy({ $0.session == createdID }) else {
            throw APIServiceError.malformedResponse
        }

        var exercises: [SessionExerciseDraft] = []
        if sessionRelations.allSatisfy({ $0.plannedSets != nil }) {
            // Creation snapshots are authoritative, including row order. A
            // template may have changed on another device since the local list
            // loaded; never overwrite the frozen plan with that stale list.
            exercises = try sessionRelations.map { relation in
                let plan = try (relation.plannedSets ?? []).map(Self.plannedSet(from:))
                guard WorkoutPlannedSetPolicy.isValid(plan) else { throw APIServiceError.malformedResponse }
                return SessionExerciseDraft.fromPlanSnapshot(
                    sessionExerciseID: relation.id,
                    exerciseServerID: relation.exercise,
                    name: relation.exerciseName,
                    workoutExerciseID: relation.workoutExerciseId,
                    restSeconds: relation.restSeconds,
                    supersetGroup: relation.supersetGroup,
                    plannedSets: plan
                )
            }
        } else {
            // Backward-compatible start/recovery of a legacy session. A saved
            // explicit per-set plan may never degrade to shared targets.
            guard workout.exercises.allSatisfy({ $0.plannedSets.isEmpty }),
                  let relationIndices = WorkoutSelectionPolicy.sessionRelationIndices(
                    planned: workout.exercises.map(\.serverID), actual: sessionRelations.map(\.exercise)
                  ) else { throw APIServiceError.malformedResponse }
            let supersets = WorkoutStructureDiff.normalizedSupersets(workout.exercises.map(\.supersetGroup))
            for ((exercise, relationIndex), superset) in zip(zip(workout.exercises, relationIndices), supersets) {
                let relation = sessionRelations[relationIndex]
                exercises.append(SessionExerciseDraft(
                    id: exercise.id, exerciseServerID: relation.exercise, sessionExerciseID: relation.id,
                    name: relation.exerciseName, sets: Self.makeSetDrafts(types: exercise.plannedSetTypes),
                    workoutExerciseID: exercise.workoutExerciseID, restSeconds: exercise.restSeconds,
                    supersetGroup: superset, targetReps: exercise.targetReps,
                    targetWeightKilograms: exercise.targetWeightKilograms
                ))
            }
        }

        let serverFamily = started.workoutType.flatMap { WorkoutType(rawValue: $0) } ?? workout.type
        let serverActivity = started.activity.map { WorkoutActivity(serverValue: $0, family: serverFamily) }
            ?? (serverFamily == workout.type ? workout.activity : .legacyDefault(for: serverFamily))
        let session = ActiveWorkoutSession(
            id: .stable(forServerID: started.id),
            serverID: started.id,
            day: day,
            workoutID: workout.id,
            workoutServerID: workoutServerID,
            // The server sends no name when the session has no template. This
            // one was just started from a template, so the local name is both
            // known and authoritative.
            workoutName: started.workoutName ?? workout.name,
            workoutType: serverFamily,
            activity: serverActivity,
            startedAt: started.startedAt ?? Date(),
            exercises: exercises,
            focusedExerciseID: exercises.first?.id
        )
        // The plan's shape as the session began, taken from the session
        // itself so the two are built the same way and compare cleanly.
        var opened = try await reconcileLoggedSets(session)
        opened.plan = opened.structure
        return opened
    }

    func recoverPendingSessionStart() async throws -> ActiveWorkoutSession? {
        guard let recoveryScope else { return nil }
        try await WorkoutWriteRecovery.finishConsumption(key: "session-start", contextKey: "session-start-context", scope: recoveryScope)
        guard let context = try await EditorDraftRecovery.shared.load(SessionStartContext.self,
                  key: "session-start-context", scope: recoveryScope) else { return nil }
        return try await startSession(for: context.workout, on: context.day)
    }

    /// Consume after a durable checkpoint, or a confirmed terminal server state.
    func acknowledgeSessionStart(id: Int) async throws {
        guard let recoveryScope else { return }
        if let receipt = try await EditorDraftRecovery.shared.load(
            WorkoutWriteRecovery.Receipt<Components.Schemas.WorkoutSessionRequest>.self,
            key: "session-start", scope: recoveryScope), receipt.resourceID == id {
            try await WorkoutWriteRecovery.consume(key: "session-start", contextKey: "session-start-context",
                                                   resourceID: id, scope: recoveryScope)
        }
    }

    func logSet(
        _ set: WorkoutSetDraft,
        sessionExerciseID: Int,
        workoutType: WorkoutType
    ) async throws -> LoggedSet {
        let reps: Int64?
        let distanceKilometers: String?

        if workoutType.tracksDistance {
            // A run, ride, or swim is recorded as a distance; reps do not apply
            // and the elapsed time comes from the session's own start and end.
            let trimmedDistance = set.distanceKilometers
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedDistance.isEmpty else {
                throw APIServiceError.malformedResponse
            }
            reps = nil
            distanceKilometers = trimmedDistance
        } else {
            guard let value = Int64(
                set.reps.trimmingCharacters(in: .whitespacesAndNewlines)
            ) else {
                throw APIServiceError.malformedResponse
            }
            reps = value
            distanceKilometers = nil
        }

        let trimmedWeight = set.weightKilograms
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let recoveryScope else { throw RecoveryFailure.unavailable }
        let request = Components.Schemas.SetEntryRequest(
                    sessionExercise: sessionExerciseID,
                    setNumber: Int64(set.setNumber),
                    weightKg: trimmedWeight.isEmpty ? nil : trimmedWeight,
                    reps: reps,
                    distanceKm: distanceKilometers,
                    completedAt: Date(),
                    // Sent only when it says something: a normal set reads
                    // the same to a server from before set kinds existed.
                    setType: set.setType == .normal ? nil : Self.setTypePayload(set.setType)
                )
        let receipt = try await WorkoutWriteRecovery.create(
            key: Self.setWriteKey(sessionExerciseID, set.setNumber), payload: request, scope: recoveryScope,
            delete: { [self] id in try await deleteSetEntry(id: id) },
            send: { [client] operationID, original in
                let output = try await client.setEntriesCreate(headers: .init(idempotencyKey: operationID.uuidString), body: .json(original))
                switch output {
                case .created(let response): return try response.body.json.id
                case .undocumented(let status, _): throw APIServiceError.undocumentedStatus(status)
                }
            })
        guard let id = receipt.resourceID else { throw APIServiceError.malformedResponse }
        return LoggedSet(id: id, weightKilograms: receipt.payload.weightKg ?? "",
                         reps: receipt.payload.reps.map(String.init) ?? "",
                         distanceKilometers: receipt.payload.distanceKm ?? "")
    }

    private nonisolated static func setWriteKey(_ exercise: Int, _ number: Int) -> String {
        "set-write-\(exercise)-\(number)"
    }

    /// Corrects the kind of a set already logged, leaving its numbers alone.
    /// A PATCH of one field, so repeating it after a lost reply is harmless.
    func updateSetType(entryID: Int, type: WorkoutSetType) async throws {
        let output = try await client.setEntriesPartialUpdate(
            path: .init(id: entryID),
            body: .json(.init(setType: Self.setTypePayload(type)))
        )
        switch output {
        case .ok: return
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    // MARK: - Reshaping a session

    struct AddedSessionExercise: Sendable {
        let sessionExerciseID: Int
        let exerciseID: Int
        let name: String
        /// Whether it was added by name rather than from the catalogue, so the
        /// catalogue knows to read the account's exercises again.
        let created: Bool
        let plannedSets: [WorkoutPlannedSet]?
    }

    /// Adds an exercise to a session in progress, after the ones it has.
    ///
    /// The server keeps one order number per row and refuses a taken one, and
    /// numbers can have gaps after a removal, so the next free number is read
    /// rather than counted. The create carries an idempotency key, so a retry
    /// after a lost reply cannot add the exercise twice.
    func addSessionExercise(_ exercise: Exercise, toSession sessionID: Int) async throws -> AddedSessionExercise {
        var resolved: [String: Int] = [:]
        let known = exercise.serverID != nil
        let exerciseID = try await resolveExercise(exercise, resolved: &resolved)
        let existing = try await fetchSessionExercises(session: sessionID)
        let order = (existing.compactMap(\.order).max() ?? Int64(existing.count)) + 1
        let output = try await client.sessionExercisesCreate(
            headers: .init(idempotencyKey: UUID().uuidString),
            body: .json(.init(session: sessionID, exercise: exerciseID, order: order))
        )
        switch output {
        case .created(let response):
            let row = try response.body.json
            guard row.session == sessionID else { throw APIServiceError.malformedResponse }
            return AddedSessionExercise(
                sessionExerciseID: row.id,
                exerciseID: row.exercise,
                name: row.exerciseName,
                // A name typed rather than chosen may have just been created.
                created: !known,
                plannedSets: try row.plannedSets.map { try $0.map(Self.plannedSet(from:)) }
            )
        case .undocumented(let statusCode, let payload):
            throw await RepbaseAPIHTTPError.decode(statusCode: statusCode, payload: payload)
        }
    }

    /// Removes an exercise from a session, and the sets logged in it with it.
    func removeSessionExercise(id: Int) async throws {
        let output = try await client.sessionExercisesDestroy(path: .init(id: id))
        switch output {
        case .noContent:
            return
        case .undocumented(404, _):
            return // Already gone; a lost DELETE reply is safe to repeat.
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// Saves the order a session's exercises are now in, in one step.
    func reorderSessionExercises(sessionID: Int, sessionExerciseIDs: [Int]) async throws {
        let output = try await client.sessionsReorderCreate(
            path: .init(id: sessionID),
            body: .json(.init(sessionExercises: sessionExerciseIDs.map(Int64.init)))
        )
        switch output {
        case .ok(let response):
            let rows = try response.body.json
            guard rows.map(\.id) == sessionExerciseIDs else { throw APIServiceError.malformedResponse }
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    func unlogSet(id: Int, sessionExerciseID: Int, setNumber: Int) async throws {
        guard let recoveryScope else { throw RecoveryFailure.unavailable }
        try await WorkoutWriteRecovery.remove(key: Self.setWriteKey(sessionExerciseID, setNumber),
            resourceID: id, scope: recoveryScope, send: { [self] id in try await deleteSetEntry(id: id) })
    }

    /// Removing a row with an uncertain earlier save must settle that request
    /// and delete its server result before dropping the local row.
    func removeUnconfirmedSet(sessionExerciseID: Int, setNumber: Int) async throws {
        guard let recoveryScope else { throw RecoveryFailure.unavailable }
        let key = Self.setWriteKey(sessionExerciseID, setNumber)
        if let deleting = try await EditorDraftRecovery.shared.load(Int.self, key: key + "-delete", scope: recoveryScope) {
            try await unlogSet(id: deleting, sessionExerciseID: sessionExerciseID, setNumber: setNumber)
            return
        }
        guard let receipt = try await EditorDraftRecovery.shared.load(
            WorkoutWriteRecovery.Receipt<Components.Schemas.SetEntryRequest>.self, key: key, scope: recoveryScope) else { return }
        let confirmed = try await WorkoutWriteRecovery.create(key: key, payload: receipt.payload, scope: recoveryScope,
            delete: { [self] id in try await deleteSetEntry(id: id) }, send: { [client] operationID, request in
                let output = try await client.setEntriesCreate(headers: .init(idempotencyKey: operationID.uuidString), body: .json(request))
                switch output {
                case .created(let response): return try response.body.json.id
                case .undocumented(let status, _): throw APIServiceError.undocumentedStatus(status)
                }
            })
        guard let id = confirmed.resourceID else { throw APIServiceError.malformedResponse }
        try await unlogSet(id: id, sessionExerciseID: sessionExerciseID, setNumber: setNumber)
    }

    func reconcileLoggedSets(_ saved: ActiveWorkoutSession) async throws -> ActiveWorkoutSession {
        let entries = try await fetchSetEntries(session: saved.serverID)
        var session = saved
        // A checkpoint from an older app can acquire the immutable server
        // snapshot. Bind by server set number, never the compacted visible
        // position; removing set 2 must not give set 3 the second target.
        if saved.exercises.contains(where: { $0.plannedSets == nil }) {
            let relations = try await fetchSessionExercises(session: saved.serverID)
            for index in session.exercises.indices where session.exercises[index].plannedSets == nil {
                guard let relation = relations.first(where: { $0.id == session.exercises[index].sessionExerciseID }),
                      let rows = relation.plannedSets else { continue }
                let snapshot = try rows.map(Self.plannedSet(from:))
                guard WorkoutPlannedSetPolicy.isValid(snapshot) else { throw APIServiceError.malformedResponse }
                session.exercises[index].adoptPlanSnapshot(snapshot)
                session.exercises[index].workoutExerciseID = relation.workoutExerciseId
            }
        }
        for exerciseIndex in session.exercises.indices {
            let relation = session.exercises[exerciseIndex].sessionExerciseID
            for setIndex in session.exercises[exerciseIndex].sets.indices {
                let number = session.exercises[exerciseIndex].sets[setIndex].setNumber
                let entry = entries.first { $0.sessionExercise == relation && $0.setNumber == Int64(number) }
                session.exercises[exerciseIndex].sets[setIndex].serverID = entry?.id
                session.exercises[exerciseIndex].sets[setIndex].isLogged = entry != nil
                if let entry {
                    session.exercises[exerciseIndex].sets[setIndex].weightKilograms = entry.weightKg ?? ""
                    session.exercises[exerciseIndex].sets[setIndex].reps = entry.reps.map(String.init) ?? ""
                    session.exercises[exerciseIndex].sets[setIndex].distanceKilometers = entry.distanceKm ?? ""
                    if let kind = entry.setType {
                        session.exercises[exerciseIndex].sets[setIndex].setType = Self.setType(from: kind)
                    }
                } else if let recoveryScope {
                    let key = Self.setWriteKey(relation, number)
                    if let receipt = try await EditorDraftRecovery.shared.load(
                        WorkoutWriteRecovery.Receipt<Components.Schemas.SetEntryRequest>.self,
                        key: key, scope: recoveryScope), receipt.resourceID != nil {
                        // A confirmed row that no longer exists was deleted;
                        // never replay its old resource ID into the restored UI.
                        try await EditorDraftRecovery.shared.remove(key: key, scope: recoveryScope)
                    }
                }
            }
        }
        return session
    }

    /// Totals, streaks and the six-week trend, counted by the server.
    ///
    /// `today` is the device's own date: week and month boundaries are cut
    /// against it rather than the server's clock, so the figures agree with
    /// the calendar the user is looking at.
    func trainingStats(today: Date = Date()) async throws -> TrainingStats {
        let output = try await client.sessionsTrainingStatsRetrieve(
            query: .init(today: Self.dayString(today))
        )
        switch output {
        case .ok(let response):
            let stats = try response.body.json
            return TrainingStats(
                totalWorkouts: stats.totalWorkouts,
                completedThisWeek: stats.completedThisWeek,
                completedThisMonth: stats.completedThisMonth,
                currentStreakWeeks: stats.currentStreakWeeks,
                bestStreakWeeks: stats.bestStreakWeeks,
                sixWeekCounts: stats.sixWeekCounts,
                weeklyGoal: stats.weeklyGoal
            )
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// `YYYY-MM-DD` in the device's own calendar.
    nonisolated static func dayString(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d-%02d-%02d",
            parts.year ?? 0,
            parts.month ?? 0,
            parts.day ?? 0
        )
    }

    /// The GPS track a session recorded, in the order it was walked.
    ///
    /// Read back from the server rather than kept from the recording, so the
    /// map on a finished session draws the same track whether it was just
    /// stopped or opened from the history a month later.
    func route(sessionID: Int) async throws -> [RoutePoint] {
        var page: Int?
        var visited: Set<Int> = []
        var values: [RoutePoint] = []
        repeat {
            let output = try await client.sessionsRouteList(
                path: .init(id: sessionID),
                query: .init(page: page)
            )
            let response: Components.Schemas.PaginatedSessionRoutePointList
            switch output {
            case .ok(let success):
                response = try success.body.json
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
            values.append(contentsOf: response.results.compactMap(Self.routePoint(from:)))
            page = try nextPage(response.next, visited: &visited)
        } while page != nil
        return values
    }

    /// Coordinates cross as decimal strings, so a point the app cannot parse is
    /// dropped rather than drawn at the equator.
    private nonisolated static func routePoint(
        from payload: Components.Schemas.SessionRoutePoint
    ) -> RoutePoint? {
        guard let latitude = Double(payload.latitude),
              let longitude = Double(payload.longitude)
        else { return nil }

        return RoutePoint(
            latitude: latitude,
            longitude: longitude,
            recordedAt: payload.recordedAt,
            speedMetersPerSecond: payload.speedMps.flatMap(Double.init),
            altitudeMeters: payload.altitudeM.flatMap(Double.init)
        )
    }

    /// Uploads a recorded GPS track. The response carries the session with the
    /// server's own distance and pace, which is what the app displays; the
    /// device never computes either.
    @discardableResult
    func uploadRoute(
        _ points: [RoutePoint],
        sessionID: Int
    ) async throws -> SessionRouteSummary {
        guard !points.isEmpty else {
            throw APIServiceError.malformedResponse
        }

        let payload = points.map { point in
            Components.Schemas.SessionRoutePointRequest(
                latitude: Self.coordinateString(point.latitude),
                longitude: Self.coordinateString(point.longitude),
                recordedAt: point.recordedAt,
                speedMps: point.speedMetersPerSecond.map {
                    String(format: "%.2f", max(0, $0))
                },
                altitudeM: point.altitudeMeters.map {
                    String(format: "%.2f", $0)
                }
            )
        }

        let output = try await client.sessionsRouteCreate(
            path: .init(id: sessionID),
            body: .json(
                Components.Schemas.SessionRouteUploadRequest(points: payload)
            )
        )
        switch output {
        case .ok(let response):
            let session = try response.body.json
            return SessionRouteSummary(
                distanceKilometers: session.routeDistanceKm,
                paceSecondsPerKilometer: session.paceSecondsPerKm,
                movingPaceSecondsPerKilometer: session.movingPaceSecondsPerKm,
                averageSpeedKilometersPerHour: session.averageSpeedKmh,
                maxSpeedKilometersPerHour: session.maxSpeedKmh,
                movingSeconds: session.movingSeconds,
                elevationGainMeters: session.elevationGainM,
                elevationLossMeters: session.elevationLossM,
                splits: session.splits.map {
                    SessionSplit(
                        number: Int($0.number),
                        seconds: $0.seconds,
                        distanceKilometers: $0.distanceKm
                    )
                }
            )
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// Six decimal places is roughly a tenth of a metre and matches the
    /// contract's `^-?\d{0,3}(?:\.\d{0,6})?$` style decimal strings.
    private static func coordinateString(_ value: Double) -> String {
        String(format: "%.6f", value)
    }

    /// How an exercise has progressed over every set ever logged for it.
    ///
    /// The server returns each set; they are grouped into days here so a
    /// chart shows one point per training day rather than one per set. The
    /// weights and volumes themselves are the server's numbers.
    func liftProgress(
        exerciseID: Int,
        exerciseName: String,
        workoutName: String
    ) async throws -> LiftProgressSeries {
        let output = try await client.progressExercisesList(
            path: .init(exerciseId: exerciseID),
            query: .init(workoutName: workoutName)
        )
        let points: [Components.Schemas.ExerciseProgressPoint]
        switch output {
        case .ok(let response):
            points = try response.body.json
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }

        // Grouped by session rather than by date: two workouts trained on the
        // same day are two points, not one.
        var bySession: [Int: (date: Date, heaviest: Double, volume: Double)] = [:]

        for point in points {
            guard let weight = Double(point.weightKg),
                  let volume = Double(point.volumeKg) else {
                continue
            }
            var entry = bySession[point.session]
                ?? (date: point.completedAt, heaviest: 0, volume: 0)
            entry.date = min(entry.date, point.completedAt)
            entry.heaviest = max(entry.heaviest, weight)
            entry.volume += volume
            bySession[point.session] = entry
        }

        let days = bySession.values
            .map {
                LiftProgressSeries.Day(
                    date: $0.date,
                    heaviestKilograms: $0.heaviest,
                    volumeKilograms: $0.volume
                )
            }
            .sorted { $0.date < $1.date }

        return LiftProgressSeries(
            exerciseID: exerciseID,
            exerciseName: exerciseName,
            days: days
        )
    }

    /// Records the cardio finisher performed after a session's exercises.
    ///
    /// Written onto the session that just finished rather than starting a new
    /// one, because a workout and the cardio after it are one training session.
    func recordCardio(
        sessionID: Int,
        machine: CardioMachine,
        seconds: Int,
        distanceKilometers: Double?
    ) async throws {
        // One component now, shared by the request body, the workout and the
        // session. It used to be three names for the same eight machines, so
        // this line named a type of its own that happened to hold the same
        // values as the one two functions below.
        guard let machineValue = Components.Schemas.CardioMachineEnum(
            rawValue: machine.rawValue
        ) else {
            throw APIServiceError.malformedResponse
        }

        let output = try await client.sessionsCardioCreate(
            path: .init(id: sessionID),
            body: .json(
                Components.Schemas.SessionCardioRequest(
                    machine: machineValue,
                    seconds: seconds,
                    distanceKm: distanceKilometers.map {
                        String(format: "%.3f", $0)
                    }
                )
            )
        )
        switch output {
        case .ok:
            return
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// Records set during a session, as judged by the backend against every
    /// set logged before it.
    func personalRecords(sessionID: Int) async throws -> [PersonalRecord] {
        let output = try await client.sessionsRecordsList(
            path: .init(id: sessionID)
        )
        let records: [Components.Schemas.PersonalRecord]
        switch output {
        case .ok(let response):
            records = try response.body.json
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }

        return records.compactMap { record in
            let kind: PersonalRecord.Kind
            switch record.kind.value1 {
            case .heaviestWeight: kind = .heaviestWeight
            case .bestEstimated1rm: kind = .estimatedOneRepMax
            }
            return PersonalRecord(
                exerciseID: record.exercise,
                exerciseName: record.exerciseName,
                kind: kind,
                valueKilograms: record.value,
                previousValueKilograms: record.previousValue,
                reps: record.reps
            )
        }
    }

    /// Past completed sessions for a workout, newest first, for showing how a
    /// run has progressed. Only sessions that actually recorded a route are
    /// returned, since the rest have nothing to plot.
    func sessionHistory(
        workoutName: String,
        limit: Int = 20
    ) async throws -> [SessionHistoryPoint] {
        // Matched by name rather than by template id, so a workout's history
        // is everything the user called by that name.
        let output = try await client.sessionsList(
            query: .init(status: .completed, workoutName: workoutName)
        )
        let page: Components.Schemas.PaginatedWorkoutSessionList
        switch output {
        case .ok(let response):
            page = try response.body.json
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }

        return page.results
            .compactMap { session -> SessionHistoryPoint? in
                guard let endedAt = session.endedAt ?? session.startedAt,
                      let distance = session.routeDistanceKm,
                      distance > 0 else {
                    return nil
                }
                return SessionHistoryPoint(
                    sessionID: session.id,
                    date: endedAt,
                    distanceKilometers: distance,
                    paceSecondsPerKilometer: session.movingPaceSecondsPerKm
                        ?? session.paceSecondsPerKm,
                    elevationGainMeters: session.elevationGainM
                )
            }
            .sorted { $0.date < $1.date }
            .suffix(limit)
            .map { $0 }
    }

    /// Completed sessions, newest first, for choosing one to post.
    ///
    /// All pages are followed rather than the first taken. The list declares no
    /// ordering, so a first page could as easily hold the oldest sessions as the
    /// newest, and a picker built on that assumption would quietly offer the
    /// wrong ones. Unlike `sessionHistory` this keeps sessions with no route:
    /// a lifting session has nothing to plot but is very much worth posting.
    ///
    /// `pageLimit` stops a picker from reading a training history of any length
    /// to fill a list nobody scrolls to the end of. It bounds the work without
    /// assuming an order: whatever those pages hold is still sorted by date
    /// before the newest are returned. Raising it costs a round-trip a page.
    /// The proper fix is an ordering parameter on the endpoint, which the
    /// contract does not have.
    func completedSessions(
        pageLimit: Int = 5,
        since: Date? = nil
    ) async throws -> [PostableSession] {
        var page: Int?
        var visited: Set<Int> = []
        var values: [Components.Schemas.WorkoutSession] = []
        repeat {
            let output = try await client.sessionsList(
                query: .init(
                    page: page,
                    since: since.map(Self.dayString),
                    status: .completed
                )
            )
            let response: Components.Schemas.PaginatedWorkoutSessionList
            switch output {
            case .ok(let success):
                response = try success.body.json
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
            values.append(contentsOf: response.results)
            page = try nextPage(response.next, visited: &visited)
        } while page != nil && visited.count < pageLimit

        return values
            .compactMap { session -> PostableSession? in
                // Both timestamps are nullable. One with neither cannot be
                // placed in the list, and the date is what each row is sorted
                // and labelled by.
                guard let performedAt = session.endedAt ?? session.startedAt else {
                    return nil
                }
                return PostableSession(
                    sessionID: session.id,
                    workoutServerID: session.workout,
                    // Null once the workout behind the session is deleted --
                    // the same case workoutType below is nil for. Labelled
                    // rather than blank, as DayWorkoutView already does.
                    workoutName: session.workoutName
                        ?? String(localized: "Workout", bundle: .app, locale: .app, comment: "Stands in for the name of a workout that was deleted"),
                    performedAt: performedAt,
                    durationSeconds: session.durationSeconds,
                    routeDistanceKilometers: session.routeDistanceKm,
                    // A string rather than the enum, because the session
                    // borrows it from a workout that may have been deleted.
                    // An unrecognised value is left nil rather than guessed.
                    workoutType: session.workoutType
                        .flatMap { WorkoutType(rawValue: $0) },
                    loggedSetCount: session.loggedSetCount,
                    activitySummary: Self.activitySummary(of: session),
                    healthSummary: session.healthSummary.map { HealthWorkoutSummary(api: $0.value1) }
                )
            }
            .sorted { $0.performedAt > $1.performedAt }
    }

    // MARK: - Last time

    /// What was lifted the last time this workout was trained, by exercise id.
    ///
    /// Three requests whatever the workout holds: the session, its exercises,
    /// and its sets. The progress endpoint would have been one request per
    /// exercise, and each returns that exercise's entire history — every set
    /// ever logged — to read the last few rows of it.
    ///
    /// Matched by workout *name*, the way the rest of this file matches
    /// history, so "Push Day" recognises itself across the templates a repeat
    /// creates rather than only within one record.
    func previousSets(
        workoutName: String,
        excludingSessionID: Int?,
        pageLimit: Int = 3,
        sessionsToTry: Int = 5
    ) async throws -> [Int: [PreviousSet]] {
        // Walked back rather than taking the newest, because a session can be
        // started and finished without a single set being logged. Three such
        // Push Days in a row is real data from this account, and stopping at
        // the first would have shown nothing while a usable session sat just
        // behind them.
        let candidates = try await recentCompletedSessionIDs(
            workoutName: workoutName,
            excluding: excludingSessionID,
            pageLimit: pageLimit
        ).prefix(sessionsToTry)

        for sessionID in candidates {
            let sets = try await loggedSets(inSession: sessionID)
            if !sets.isEmpty { return sets }
        }
        return [:]
    }

    /// What this user last lifted, per exercise, in one request.
    ///
    /// Replaces walking recent sessions until one of them turns out to have
    /// logged something. That walk cost a round trip per attempt and gave up
    /// after five, which on a real account was five short: nine Push Days had
    /// been started and abandoned, and the session with the numbers in it was
    /// tenth. The server does it as one pass over the sets themselves, so a
    /// run of empty sessions is not something the client has to outlast.
    func previousSets(excludingSessionID: Int?) async throws -> [Int: [PreviousSet]] {
        let output = try await client.sessionsPreviousSetsList(
            query: .init(excludeSession: excludingSessionID)
        )
        switch output {
        case .ok(let response):
            var result: [Int: [PreviousSet]] = [:]
            for row in try response.body.json {
                result[row.exercise, default: []].append(
                    PreviousSet(
                        setNumber: row.setNumber,
                        weightKilograms: row.weightKg.flatMap { Decimal(string: $0) },
                        reps: row.reps,
                        setType: row.setType.map { Self.setType(from: $0.value1) }
                    )
                )
            }
            // By set number, so set two's hint is set two's and not whichever
            // row the database happened to return first.
            for exercise in result.keys {
                result[exercise]?.sort { $0.setNumber < $1.setNumber }
            }
            return result
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    /// The sets logged in one session, by exercise. Empty when the session
    /// recorded nothing, which is what makes it worth skipping.
    private func loggedSets(
        inSession sessionID: Int
    ) async throws -> [Int: [PreviousSet]] {
        async let relationsRequest = fetchSessionExercises(session: sessionID)
        async let entriesRequest = fetchSetEntries(session: sessionID)
        let (relations, entries) = try await (relationsRequest, entriesRequest)

        // The sets name the row that joined an exercise to the session, not the
        // exercise, so that hop has to be undone before they can be looked up
        // by the exercise the screen is drawing.
        let exerciseByRelation = Dictionary(
            relations.map { ($0.id, $0.exercise) },
            uniquingKeysWith: { first, _ in first }
        )

        var result: [Int: [PreviousSet]] = [:]
        for entry in entries {
            guard let exerciseID = exerciseByRelation[entry.sessionExercise] else {
                continue
            }
            // A row with neither number is a set that was planned and never
            // logged. Counting it would make a session look usable and then
            // hint with blanks.
            guard entry.weightKg != nil || entry.reps != nil else { continue }
            result[exerciseID, default: []].append(
                PreviousSet(
                    setNumber: Int(entry.setNumber),
                    weightKilograms: entry.weightKg.flatMap { Decimal(string: $0) },
                    reps: entry.reps.map(Int.init)
                )
            )
        }
        for key in result.keys {
            result[key]?.sort { $0.setNumber < $1.setNumber }
        }
        return result
    }

    /// What was logged in one finished session, exercise by exercise.
    ///
    /// The same two reads the previous-set hints use, kept whole here rather
    /// than reduced to one set per exercise, because this is the record of the
    /// session itself and every set belongs in it.
    func sessionOverview(
        sessionID: Int,
        performedAt: Date
    ) async throws -> SessionOverview {
        async let relationsRequest = fetchSessionExercises(session: sessionID)
        async let entriesRequest = fetchSetEntries(session: sessionID)
        let (relations, entries) = try await (relationsRequest, entriesRequest)

        var setsByRelation: [Int: [PreviousSet]] = [:]
        for entry in entries {
            setsByRelation[entry.sessionExercise, default: []].append(
                PreviousSet(
                    setNumber: Int(entry.setNumber),
                    weightKilograms: entry.weightKg.flatMap { Decimal(string: $0) },
                    reps: entry.reps.map(Int.init),
                    setType: entry.setType.map(Self.setType(from:))
                )
            )
        }

        let lines = relations
            .sorted { ($0.order ?? 1, $0.id) < ($1.order ?? 1, $1.id) }
            .map { relation in
                SessionOverview.Line(
                    exerciseID: relation.exercise,
                    name: relation.exerciseName,
                    sets: (setsByRelation[relation.id] ?? [])
                        .sorted { $0.setNumber < $1.setNumber }
                )
            }

        return SessionOverview(
            sessionID: sessionID,
            performedAt: performedAt,
            lines: lines
        )
    }

    /// The most recent finished session of this workout, excluding one.
    ///
    /// The exclusion is the session being trained right now: it is created
    /// before its first set is logged, so without this the hint would come
    /// from today and read as "you have already done this".
    private func recentCompletedSessionIDs(
        workoutName: String,
        excluding: Int?,
        pageLimit: Int
    ) async throws -> [Int] {
        var page: Int?
        var visited: Set<Int> = []
        var found: [(id: Int, at: Date)] = []

        repeat {
            let output = try await client.sessionsList(
                query: .init(page: page, status: .completed, workoutName: workoutName)
            )
            let response: Components.Schemas.PaginatedWorkoutSessionList
            switch output {
            case .ok(let success):
                response = try success.body.json
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
            for session in response.results {
                guard session.id != excluding,
                      let at = session.endedAt ?? session.startedAt else { continue }
                found.append((session.id, at))
            }
            page = try nextPage(response.next, visited: &visited)
        } while page != nil && visited.count < pageLimit

        return found.sorted { $0.at > $1.at }.map(\.id)
    }

    private func fetchSetEntries(
        session: Int
    ) async throws -> [Components.Schemas.SetEntry] {
        var page: Int?
        var visited: Set<Int> = []
        var values: [Components.Schemas.SetEntry] = []
        repeat {
            let output = try await client.setEntriesList(
                query: .init(page: page, session: session)
            )
            let response: Components.Schemas.PaginatedSetEntryList
            switch output {
            case .ok(let success):
                response = try success.body.json
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
            values.append(contentsOf: response.results)
            page = try nextPage(response.next, visited: &visited)
        } while page != nil
        return values
    }

    func deleteSetEntry(id: Int) async throws {
        let output = try await client.setEntriesDestroy(path: .init(id: id))
        switch output {
        case .noContent:
            return
        case .undocumented(404, _):
            return // A lost DELETE reply is safe to retry: the row is already gone.
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    func isSessionActive(id: Int) async throws -> Bool {
        let output = try await client.sessionsRetrieve(path: .init(id: id))
        switch output {
        case .ok(let response): return try response.body.json.status.value1 == .active
        case .undocumented(let statusCode, _):
            if statusCode == 404 { return false }
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    func endSession(id: Int, endedAt: Date? = nil) async throws {
        let output = try await client.sessionsEndCreate(
            path: .init(id: id), body: .json(.init(endedAt: endedAt))
        )
        switch output {
        case .ok:
            return
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    func discardSession(id: Int) async throws {
        let output = try await client.sessionsDestroy(path: .init(id: id))
        switch output {
        case .noContent:
            return
        case .undocumented(let statusCode, _):
            throw APIServiceError.undocumentedStatus(statusCode)
        }
    }

    // MARK: - Activities logged afterwards

    /// Logs a finished activity in one request; answers the new session's id.
    ///
    /// The idempotency key is worked out from what is being logged, so tapping
    /// Save again after an answer that never arrived replays the session the
    /// first tap made instead of logging the match twice. Logging the same
    /// thing again on purpose -- same start, same length, same everything --
    /// is the same session, so nothing is lost by that.
    func logActivity(_ entry: ActivityLogEntry, workoutServerID: Int?, scheduledDate: String) async throws -> Int {
        let request = Components.Schemas.ActivityLogRequest(
            workout: workoutServerID.map(Int64.init),
            workoutName: workoutServerID == nil ? entry.workoutName : nil,
            activity: entry.activity.rawValue,
            scheduledDate: scheduledDate,
            startedAt: entry.startedAt,
            durationSeconds: entry.durationSeconds,
            perceivedEffort: entry.perceivedEffort,
            manualCaloriesKcal: entry.caloriesKilocalories,
            manualDistanceKm: entry.distanceKilometers.map(Self.decimalString),
            activityDetails: entry.details.isEmpty ? nil : .init(additionalProperties: try Self.detailsContainers(entry.details)),
            notes: entry.notes.isEmpty ? nil : entry.notes
        )
        let key = Self.idempotencyKey(for: [
            "log", workoutServerID.map(String.init) ?? entry.workoutName, entry.activity.rawValue, scheduledDate,
            String(entry.startedAt.timeIntervalSince1970), String(entry.durationSeconds),
            entry.perceivedEffort.map(String.init) ?? "", entry.caloriesKilocalories.map(String.init) ?? "",
            entry.distanceKilometers.map(Self.decimalString) ?? "", entry.notes,
            entry.details.values.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ","),
        ])
        let output = try await client.sessionsLogCreate(
            headers: .init(idempotencyKey: key.uuidString),
            body: .json(request)
        )
        switch output {
        case .created(let response):
            return try response.body.json.id
        case .undocumented(let statusCode, _) where statusCode == 404 || statusCode == 405:
            // A server from before this endpoint routes `log` to a session's
            // own URL, where a POST is not allowed. Saying "HTTP 405" told
            // nobody that the server is what needs updating.
            throw ActivityLogUnsupported()
        case .undocumented(let statusCode, let payload):
            throw await RepbaseAPIHTTPError.decode(statusCode: statusCode, payload: payload)
        }
    }

    struct ActivityLogUnsupported: LocalizedError {
        var errorDescription: String? { SaveFailure.logNotSupported }
    }

    /// Saves how a finished session felt onto it. Answers false when the
    /// server took the request but kept none of it, which is what a server
    /// from before these fields does: it ignores what it does not know.
    func saveSessionFeedback(_ feedback: SessionFeedback, sessionID: Int) async throws -> Bool {
        let output = try await client.sessionsPartialUpdate(
            path: .init(id: sessionID),
            body: .json(.init(
                perceivedEffort: feedback.perceivedEffort,
                manualCaloriesKcal: feedback.caloriesKilocalories,
                manualDistanceKm: feedback.distanceKilometers.map(Self.decimalString),
                notes: feedback.notes.isEmpty ? nil : feedback.notes,
                activityDetails: feedback.details.isEmpty ? nil : .init(additionalProperties: try Self.detailsContainers(feedback.details))
            ))
        )
        switch output {
        case .ok(let response):
            return try response.body.json.isManualEntry != nil
        case .undocumented(let statusCode, let payload):
            throw await RepbaseAPIHTTPError.decode(statusCode: statusCode, payload: payload)
        }
    }

    /// The activity a template is, from the server when it says, else the
    /// one its type always meant.
    private static func activity(of template: Components.Schemas.WorkoutTemplate) -> WorkoutActivity {
        WorkoutActivity(serverValue: template.activity, family: workoutType(from: template.workoutType))
    }

    /// Everything a session recorded beyond its sets. Every field is optional
    /// in the contract, so a server from before them gives an empty summary.
    private static func activitySummary(of session: Components.Schemas.WorkoutSession) -> SessionActivitySummary {
        let family = session.workoutType.flatMap { WorkoutType(rawValue: $0) } ?? .lifting
        var details = ActivityDetails()
        for (key, container) in session.activityDetails?.additionalProperties ?? [:] {
            guard let field = ActivityDetailField(rawValue: key) else { continue }
            switch container.value {
            case let number as Int: details[field] = .integer(number)
            case let number as Double where number.rounded() == number: details[field] = .integer(Int(number))
            case let text as String: details[field] = .text(text)
            default: continue
            }
        }
        return SessionActivitySummary(
            activity: session.activity.map { WorkoutActivity(serverValue: $0, family: family) },
            perceivedEffort: session.perceivedEffort,
            manualCaloriesKilocalories: session.manualCaloriesKcal,
            manualDistanceKilometers: session.manualDistanceKm.flatMap(Double.init),
            measuredDistanceKilometers: session.routeDistanceKm ?? session.healthDistanceKm.flatMap(Double.init),
            details: details,
            notes: session.notes ?? "",
            isManualEntry: session.isManualEntry ?? false
        )
    }

    private static func detailsContainers(_ details: ActivityDetails) throws -> [String: OpenAPIValueContainer] {
        try details.values.mapValues { value in
            switch value {
            case .integer(let number): try OpenAPIValueContainer(unvalidatedValue: number)
            case .text(let text): try OpenAPIValueContainer(unvalidatedValue: text)
            }
        }
    }

    /// "4.989": three decimals at most, as the contract's pattern allows.
    private static func decimalString(_ value: Decimal) -> String {
        var value = value
        var rounded = Decimal()
        NSDecimalRound(&rounded, &value, 3, .plain)
        return NSDecimalNumber(decimal: rounded).stringValue
    }

    /// A UUID that is the same for the same parts, from their SHA-256.
    private static func idempotencyKey(for parts: [String]) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(parts.joined(separator: "\u{1F}").utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    // MARK: - Pagination

    private func fetchAllRecurrences() async throws -> [Components.Schemas.WorkoutRecurrence] {
        var page: Int?
        var visited: Set<Int> = []
        var values: [Components.Schemas.WorkoutRecurrence] = []
        repeat {
            let output = try await client.recurrencesList(query: .init(page: page))
            let response: Components.Schemas.PaginatedWorkoutRecurrenceList
            switch output {
            case .ok(let success):
                response = try success.body.json
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
            values.append(contentsOf: response.results)
            page = try nextPage(response.next, visited: &visited)
        } while page != nil
        return values
    }

    private func fetchAllSchedules() async throws -> [Components.Schemas.WorkoutSchedule] {
        var page: Int?
        var visited: Set<Int> = []
        var values: [Components.Schemas.WorkoutSchedule] = []
        repeat {
            let output = try await client.schedulesList(query: .init(page: page))
            let response: Components.Schemas.PaginatedWorkoutScheduleList
            switch output {
            case .ok(let success):
                response = try success.body.json
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
            values.append(contentsOf: response.results)
            page = try nextPage(response.next, visited: &visited)
        } while page != nil
        return values
    }

    private func fetchAllWorkouts() async throws -> [Components.Schemas.WorkoutTemplate] {
        var page: Int?
        var visited: Set<Int> = []
        var values: [Components.Schemas.WorkoutTemplate] = []
        repeat {
            let output = try await client.workoutsList(query: .init(page: page))
            let response: Components.Schemas.PaginatedWorkoutTemplateList
            switch output {
            case .ok(let success):
                response = try success.body.json
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
            values.append(contentsOf: response.results)
            page = try nextPage(response.next, visited: &visited)
        } while page != nil
        return values
    }


    /// The exercises belonging to one session.
    ///
    /// Narrowed by the server. The whole table used to come down so the caller
    /// could pick out one session's rows, which is work the database does in an
    /// indexed lookup and which grew with the account's entire history.
    private func fetchSessionExercises(
        session: Int
    ) async throws -> [Components.Schemas.SessionExercise] {
        var page: Int?
        var visited: Set<Int> = []
        var values: [Components.Schemas.SessionExercise] = []
        repeat {
            let output = try await client.sessionExercisesList(
                query: .init(page: page, session: session)
            )
            let response: Components.Schemas.PaginatedSessionExerciseList
            switch output {
            case .ok(let success):
                response = try success.body.json
            case .undocumented(let statusCode, _):
                throw APIServiceError.undocumentedStatus(statusCode)
            }
            values.append(contentsOf: response.results)
            page = try nextPage(response.next, visited: &visited)
        } while page != nil
        return values
    }

    private func nextPage(
        _ next: String?,
        visited: inout Set<Int>
    ) throws -> Int? {
        guard let next else { return nil }
        guard let url = URL(string: next, relativeTo: configuration.serverURL)?.absoluteURL,
              Self.sameOrigin(url, configuration.serverURL),
              let components = URLComponents(
                url: url,
                resolvingAgainstBaseURL: false
              ),
              let pageValue = components.queryItems?
                .first(where: { $0.name == "page" })?.value,
              let page = Int(pageValue),
              page > 0,
              visited.insert(page).inserted else {
            throw APIServiceError.untrustedPaginationURL
        }
        return page
    }

    private static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.scheme?.lowercased() == rhs.scheme?.lowercased()
            && lhs.host?.lowercased() == rhs.host?.lowercased()
            && effectivePort(lhs) == effectivePort(rhs)
    }

    private static func effectivePort(_ url: URL) -> Int? {
        if let port = url.port { return port }
        return url.scheme?.lowercased() == "https" ? 443 : 80
    }

    private static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func safeSetCount(_ value: Int64?) -> Int? {
        guard let value else { return nil }
        guard value >= 0, let count = Int(exactly: value) else { return 0 }
        return count
    }

    private static func makeSetDrafts(types: [WorkoutSetType]) -> [WorkoutSetDraft] {
        types.enumerated().map { WorkoutSetDraft(setNumber: $0.offset + 1, setType: $0.element) }
    }

    /// Maps the generated `workout_type` enum onto the app-facing type. An
    /// unrecognized or absent value falls back to lifting, matching the
    /// backend default for records created before the field existed.
    private static func workoutType(
        from value: Components.Schemas.WorkoutTypeEnum?
    ) -> WorkoutType {
        guard let value else { return .lifting }
        switch value {
        case .lifting: return .lifting
        case .running: return .running
        case .biking: return .biking
        case .swimming: return .swimming
        }
    }

    /// Reads a cardio finisher. Null means the workout ends with its exercises.
    private static func cardioMachine(
        from payload: Components.Schemas.WorkoutTemplate.CardioMachinePayload?
    ) -> CardioMachine? {
        guard let payload else { return nil }
        switch payload {
        case .CardioMachineEnum(let value):
            return CardioMachine(rawValue: value.rawValue)
        case .NullEnum:
            return nil
        }
    }

    private static func cardioEnum(
        _ machine: CardioMachine
    ) -> Components.Schemas.CardioMachineEnum? {
        Components.Schemas.CardioMachineEnum(rawValue: machine.rawValue)
    }

    private static func workoutTypePayload(
        _ type: WorkoutType
    ) -> Components.Schemas.WorkoutTypeEnum {
        switch type {
        case .lifting: return .lifting
        case .running: return .running
        case .biking: return .biking
        case .swimming: return .swimming
        }
    }
}
