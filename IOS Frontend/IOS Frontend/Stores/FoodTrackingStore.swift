//
//  FoodTrackingStore.swift
//  IOS Frontend
//
//  Backend-backed food logging. Every meal, food, recipe and goal on these
//  screens is a row on the server; nothing is kept only on the phone.
//

import Foundation
import Observation

@MainActor
@Observable
final class FoodTrackingStore {
    nonisolated struct MealLogEvent: Equatable, Sendable {
        let id: UUID
        let date: Date
        let mealID: FoodMeal.ID
        let before: NutritionAmount
        let after: NutritionAmount
        let beforeMealCount: Int
        let afterMealCount: Int
        var shouldCelebrate: Bool
    }

    private var repository: FoodAPIRepository?
    /// Built beside the food repository and from the same credentials. The
    /// picker used to make its own and point it at a third party; a screen
    /// holding its own API client is how that went unnoticed.
    private var catalogue: FoodDatabaseRepository?
    private var connectionGeneration = UUID()
    private let daySync = FoodDaySyncCoordinator()
    private var dayRequests: [String: Task<[FoodMeal]?, Never>] = [:]
    /// Days a screen asked for before there was a server to ask.
    private var pendingDays: Set<String> = []

    /// Meals by `YYYY-MM-DD`, exactly as the server groups them.
    private(set) var days: [String: [FoodMeal]] = [:]
    private(set) var savedMeals: [SavedFoodMeal] = []
    private(set) var cookbooks: [Cookbook] = []
    private(set) var cookbookError: String?
    private(set) var isLoadingCookbooks = false
    private var librarySync = CookbookSyncGate()
    private var activeCookbookID: Int?
    private var libraryReadID = UUID()
    private var lastCookbooksRefresh: Date?
    private var recipeRefreshDates: [Int: Date] = [:]
    private var currentLibraryCookbookID: Int?
    private(set) var recentFoods: [FoodEntry] = []
    private(set) var goals: NutritionGoals = .default
    private(set) var isLoading = false
    private(set) var isSaving = false
    private(set) var errorMessage: String?
    /// A successful server write Home can consume once when it becomes visible.
    /// The snapshots let Home animate from the last confirmed value even when
    /// Food dismissed before the request itself finished.
    private(set) var latestMealLogEvent: MealLogEvent?

    var isConnected: Bool { repository != nil }

    init() {}

    // MARK: - Reading

    func meals(on date: Date) -> [FoodMeal] {
        days[dateKey(for: date)] ?? []
    }

    func total(on date: Date) -> NutritionAmount {
        meals(on: date).reduce(.zero) { $0 + $1.totalNutrition }
    }

    func loggedMealCount(on date: Date) -> Int {
        meals(on: date).filter { !$0.entries.isEmpty }.count
    }

    func consumeLatestMealLog(on date: Date) -> MealLogEvent? {
        guard let event = latestMealLogEvent,
              Calendar.current.isDate(event.date, inSameDayAs: date) else {
            return nil
        }
        latestMealLogEvent = nil
        return event
    }

    /// Food may already have presented the large completion burst before Home
    /// becomes visible. The before/after event is still left for Home to
    /// animate, but its confetti is suppressed so one meal never celebrates
    /// twice merely because the user changed tabs.
    func markMealLogCelebrated(_ id: UUID) {
        guard latestMealLogEvent?.id == id else { return }
        latestMealLogEvent?.shouldCelebrate = false
    }

    func hasLoggedFood(on date: Date) -> Bool {
        meals(on: date).contains { !$0.entries.isEmpty }
    }

    // MARK: - The server

    func connect(configuration: APIConfiguration, token: String) async {
        let generation = UUID()
        connectionGeneration = generation
        repository = nil
        catalogue = nil
        resetDayReads()
        days = [:]
        isSaving = false
        latestMealLogEvent = nil
        isLoading = true
        errorMessage = nil
        defer { if connectionGeneration == generation { isLoading = false } }

        do {
            catalogue = try FoodDatabaseRepository(
                configuration: configuration,
                token: token
            )
            let repository = try FoodAPIRepository(
                configuration: configuration,
                token: token,
                recoveryScope: EditorDraftRecovery.shared.scope
            )
            self.repository = repository

            let today = Date()
            let start = dateKey(for: today.addingTimeInterval(-14 * 86_400))
            let end = dateKey(for: today.addingTimeInterval(7 * 86_400))
            guard let read = daySync.beginRead("initial") else { return }
            defer { daySync.endRead(read) }
            // A fortnight back and a week forward, not a month either way.
            // Sixty-two days of meals were read on every sign-in to draw one,
            // and any day outside this window is fetched by `ensureDay` the
            // moment a screen asks for it. Backwards is wider than forwards
            // because meals are logged after eating; the forward days are for
            // meal prep, which is planned a week out rather than a month.
            let loaded = try await repository.days(
                from: start,
                to: end
            )
            // Started together rather than awaited one after another. These
            // four reads do not depend on each other, and run sequentially they
            // cost four round-trips of latency to show one screen.
            async let targetsRequest = repository.goals()
            async let recentRequest = repository.recentFoods()
            let (targets, recent) = try await (
                targetsRequest,
                recentRequest
            )

            guard connectionGeneration == generation else { return }
            mergeDays(loaded, from: start, to: end, read: read)
            goals = targets
            recentFoods = recent

            // Whatever was on screen while this was still connecting. Only
            // days something actually asked for: laying slots down on every
            // day a widget merely summarised would write four rows a day for
            // people who never open Food.
            let waiting = pendingDays
            pendingDays = []
            for key in waiting {
                openDay(key, using: repository)
            }
        } catch {
            guard connectionGeneration == generation else { return }
            // The authenticated client, if created, can still fetch a
            // cookbook when an unrelated day or goals request failed.
            errorMessage = error.userFacingMessage
        }
    }

    func disconnect() {
        connectionGeneration = UUID()
        resetDayReads()
        repository = nil
        catalogue = nil
        pendingDays = []
        days = [:]
        // One user's month must never be shown to the next, and a month marked
        // loaded would stop the new account's from being read at all.
        loadedMonths = []
        isLoadingMonth = false
        savedMeals = []
        cookbooks = []
        activeCookbookID = nil
        lastCookbooksRefresh = nil
        recipeRefreshDates = [:]
        libraryReadID = UUID()
        cookbookError = nil
        isLoadingCookbooks = false
        librarySync.wrote()
        recentFoods = []
        goals = .default
        isLoading = false
        isSaving = false
        errorMessage = nil
        latestMealLogEvent = nil
    }

    /// Signing out. Named `reset` because that is what the app calls it.
    func reset() {
        disconnect()
    }

    // MARK: - Days

    /// Opens a day, laying down its empty meal slots the first time.
    ///
    /// The slots are the server's, not four the app draws while it waits: a
    /// meal the app invented has no id, and the first food logged into it would
    /// have nowhere to go.
    /// Months already asked for, so opening the month view twice does not ask
    /// twice and flicking back and forth does not re-read what is in hand.
    private var loadedMonths: Set<String> = []
    private(set) var isLoadingMonth = false

    /// Reads a whole month in one request.
    ///
    /// Not thirty calls to `ensureDay`. The month grid wants every day at
    /// once, and the range endpoint already exists for exactly this; asking
    /// per day would be thirty round trips to fill one screen.
    func ensureMonth(_ date: Date) async {
        guard let repository else { return }
        let calendar = Calendar.current
        guard let month = calendar.dateInterval(of: .month, for: date) else { return }

        let key = dateKey(for: month.start)
        guard !loadedMonths.contains(key) else { return }
        guard let read = daySync.beginRead("month:\(key)") else { return }
        let end = dateKey(for: month.end.addingTimeInterval(-1))

        let generation = connectionGeneration
        isLoadingMonth = true
        defer {
            daySync.endRead(read)
            if connectionGeneration == generation { isLoadingMonth = daySync.hasMonthReads }
        }

        do {
            let loaded = try await repository.days(
                from: dateKey(for: month.start),
                // `end` is inclusive on the server and `month.end` is the
                // first instant of the next month, so step back a day rather
                // than reading one that belongs to the month after.
                to: end
            )
            guard connectionGeneration == generation else { return }
            if mergeDays(loaded, from: key, to: end, read: read) {
                loadedMonths.insert(key)
            }
        } catch {
            report(error, generation: generation)
        }
    }

    func ensureDay(_ date: Date) {
        let key = dateKey(for: date)
        guard let repository else {
            // Asked for before signing in finished. Remembered rather than
            // dropped: a screen asks for its day once, when it appears, and a
            // silent return would leave that day with no slots to log into
            // until something else happened to move the date.
            pendingDays.insert(key)
            return
        }
        openDay(key, using: repository)
    }

    private func openDay(_ key: String, using repository: FoodAPIRepository) {
        let generation = connectionGeneration
        Task {
            guard connectionGeneration == generation else { return }
            _ = await loadDay(key, using: repository)
        }
    }

    private func loadDay(_ key: String, using repository: FoodAPIRepository) async -> [FoodMeal]? {
        if daySync.isWriting(key) {
            pendingDays.insert(key)
            return nil
        }
        if let request = dayRequests[key] { return await request.value }
        guard let read = daySync.beginEnsureDay(key) else { return nil }
        let generation = connectionGeneration
        let request = Task { () -> [FoodMeal]? in
            defer {
                if daySync.endRead(read) { dayRequests[key] = nil }
            }
            guard connectionGeneration == generation, daySync.isCurrent(read),
                  !Task.isCancelled else { return nil }
            do {
                let meals = try await repository.openDay(key)
                guard connectionGeneration == generation, !Task.isCancelled,
                      daySync.accept(read, day: key) else { return nil }
                days[key] = meals
                pendingDays.remove(key)
                return meals
            } catch {
                if daySync.isCurrent(read), !Task.isCancelled {
                    report(error, generation: generation)
                }
                return nil
            }
        }
        dayRequests[key] = request
        return await request.value
    }

    private func resetDayReads() {
        daySync.reset()
        for request in dayRequests.values { request.cancel() }
        dayRequests = [:]
        loadedMonths = []
        isLoadingMonth = false
    }

    @discardableResult
    private func mergeDays(_ loaded: [String: [FoodMeal]], from start: String, to end: String,
                           read: FoodDaySyncCoordinator.Read) -> Bool {
        // Missing keys in a range response also represent confirmed empty days.
        let keys = Set(loaded.keys).union(days.keys.filter { $0 >= start && $0 <= end })
        var complete = true
        for key in keys {
            if daySync.accept(read, day: key) { days[key] = loaded[key] ?? [] }
            else { complete = false }
        }
        return complete
    }

    private func beginDayWrite(_ keys: Set<String>) -> FoodDaySyncCoordinator.Write {
        let write = daySync.beginWrite(days: keys)
        for key in keys { dayRequests.removeValue(forKey: key)?.cancel() }
        return write
    }

    private func finishDayWrite(_ write: FoodDaySyncCoordinator.Write) {
        guard daySync.endWrite(write), let repository else { return }
        for key in write.days where pendingDays.remove(key) != nil {
            openDay(key, using: repository)
        }
    }

    // MARK: - Meals

    func addMeal(on date: Date) {
        let key = dateKey(for: date)
        let next = (days[key]?.count ?? 0) + 1
        perform(on: date) { repository in
            try await repository.addMeal(named: "Meal \(next)", on: key)
        } merge: { meals, added in
            meals.append(added)
        }
    }

    func renameMeal(id: FoodMeal.ID, to name: String, on date: Date) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let serverID = mealServerID(id, on: date) else { return }
        perform(on: date) { repository in
            try await repository.renameMeal(serverID, to: name)
        } merge: { meals, renamed in
            Self.replace(renamed, in: &meals)
        }
    }

    func removeMeal(id: FoodMeal.ID, on date: Date) {
        guard let serverID = mealServerID(id, on: date) else { return }
        perform(on: date) { repository in
            try await repository.deleteMeal(serverID)
        } merge: { meals, _ in
            meals.removeAll { $0.serverID == serverID }
        }
    }

    // MARK: - Foods

    @discardableResult
    func saveFood(
        _ food: FoodEntry,
        in mealID: FoodMeal.ID,
        on date: Date,
        celebrates: Bool = true
    ) async -> Bool {
        guard let repository else {
            errorMessage = SaveFailure.notConnected
            return false
        }
        guard !isSaving else {
            errorMessage = SaveFailure.alreadySaving
            return false
        }
        // The meal has no server id yet, so there is nothing to attach food to.
        // Naming it beats "please try again", which never fixes this one.
        guard let serverID = mealServerID(mealID, on: date) else {
            errorMessage = String(
                localized: "That meal hasn't finished being created yet. Try again in a moment.",
                bundle: .app,
                locale: .app
            )
            return false
        }
        let generation = connectionGeneration
        let before = total(on: date)
        let beforeMealCount = loggedMealCount(on: date)
        let write = beginDayWrite([dateKey(for: date)])
        defer { finishDayWrite(write) }
        isSaving = true
        errorMessage = nil
        defer { if connectionGeneration == generation { isSaving = false } }
        do {
            let saved = try await repository.saveFood(food, inMeal: serverID)
            guard connectionGeneration == generation else { return false }
            let key = dateKey(for: date)
            if let index = days[key]?.firstIndex(where: { $0.serverID == serverID }) {
                if let entryIndex = days[key]?[index].entries.firstIndex(where: { $0.serverID == saved.serverID }) {
                    days[key]?[index].entries[entryIndex] = saved
                } else {
                    days[key]?[index].entries.append(saved)
                }
            }
            latestMealLogEvent = MealLogEvent(
                id: UUID(), date: Calendar.current.startOfDay(for: date), mealID: mealID,
                before: before, after: total(on: date),
                beforeMealCount: beforeMealCount, afterMealCount: loggedMealCount(on: date),
                shouldCelebrate: celebrates
            )
            refreshRecentFoods()
            return true
        } catch {
            report(error, generation: generation)
            return false
        }
    }

    func removeFood(id: FoodEntry.ID, from mealID: FoodMeal.ID, on date: Date) {
        guard let mealServerID = mealServerID(mealID, on: date),
              let entryServerID = days[dateKey(for: date)]?
                .first(where: { $0.serverID == mealServerID })?
                .entries.first(where: { $0.id == id })?.serverID
        else { return }

        perform(on: date) { repository in
            try await repository.deleteFood(entryServerID)
        } merge: { meals, _ in
            guard let index = meals.firstIndex(where: { $0.serverID == mealServerID })
            else { return }
            meals[index].entries.removeAll { $0.serverID == entryServerID }
        }
    }

    // MARK: - Recipes

    func refreshCookbooks() async {
        guard let repository else { return }
        let generation = connectionGeneration
        let revision = librarySync.beginRead()
        do {
            let loaded = try await repository.cookbooks()
            guard generation == connectionGeneration, librarySync.accepts(revision) else { return }
            cookbooks = loaded
            lastCookbooksRefresh = Date()
            cookbookError = nil
        } catch {
            guard generation == connectionGeneration else { return }
            cookbookError = error.userFacingMessage
        }
    }

    func reloadCookbookLibrary(cookbookID: Int? = nil, minimumInterval: TimeInterval = 0, afterWrite: Bool = false) async {
        guard let repository else { cookbookError = SaveFailure.notConnected; return }
        if !afterWrite && isLoadingCookbooks && currentLibraryCookbookID == cookbookID { return }
        activeCookbookID = cookbookID
        let recipesAreFresh = cookbookID.map { id in
            recipeRefreshDates[id].map { Date().timeIntervalSince($0) < minimumInterval } ?? false
        } ?? true
        if minimumInterval > 0, cookbookError == nil,
           let booksDate = lastCookbooksRefresh, Date().timeIntervalSince(booksDate) < minimumInterval,
           recipesAreFresh { return }
        let shouldLoadBooks = minimumInterval == 0
            || lastCookbooksRefresh.map { Date().timeIntervalSince($0) >= minimumInterval } != false
        let generation = connectionGeneration
        let revision = librarySync.beginRead()
        let readID = UUID()
        libraryReadID = readID
        currentLibraryCookbookID = cookbookID
        isLoadingCookbooks = true
        defer { if generation == connectionGeneration, libraryReadID == readID { isLoadingCookbooks = false } }
        do {
            async let books: [Cookbook]? = shouldLoadBooks ? try await repository.cookbooks() : nil
            let recipes: [SavedFoodMeal]?
            if let cookbookID { recipes = try await repository.savedMeals(cookbookID: cookbookID) }
            else { recipes = nil }
            let loadedBooks = try await books
            guard generation == connectionGeneration, librarySync.accepts(revision) else { return }
            if let loadedBooks {
                cookbooks = loadedBooks
                lastCookbooksRefresh = Date()
            }
            if let cookbookID, let recipes {
                savedMeals.removeAll { $0.cookbookID == cookbookID }
                savedMeals.append(contentsOf: recipes)
                recipeRefreshDates[cookbookID] = Date()
            }
            cookbookError = nil
        } catch {
            guard generation == connectionGeneration, librarySync.accepts(revision) else { return }
            cookbookError = error.userFacingMessage
        }
    }

    func reloadAllSavedRecipes() async {
        guard let repository else { cookbookError = SaveFailure.notConnected; return }
        let generation = connectionGeneration
        let revision = librarySync.beginRead()
        do {
            async let recipesRequest = repository.savedMeals()
            async let booksRequest = repository.cookbooks()
            let (recipes, books) = try await (recipesRequest, booksRequest)
            guard generation == connectionGeneration, librarySync.accepts(revision) else { return }
            savedMeals = recipes
            cookbooks = books
            lastCookbooksRefresh = Date()
            cookbookError = nil
        } catch {
            guard generation == connectionGeneration, librarySync.accepts(revision) else { return }
            cookbookError = error.userFacingMessage
        }
    }

    func createCookbook(name: String, key: UUID) async -> Cookbook? {
        guard let repository, !isSaving else {
            cookbookError = self.repository == nil ? SaveFailure.notConnected : SaveFailure.alreadySaving
            return nil
        }
        let generation = connectionGeneration
        librarySync.wrote()
        isSaving = true
        cookbookError = nil
        defer { if generation == connectionGeneration { librarySync.wrote(); isSaving = false } }
        do {
            let book = try await repository.createCookbook(name: name, key: key)
            guard generation == connectionGeneration else { return nil }
            cookbooks.removeAll { $0.id == book.id }
            cookbooks.append(book)
            cookbooks.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            return book
        } catch {
            guard generation == connectionGeneration else { return nil }
            cookbookError = error.userFacingMessage
            return nil
        }
    }

    func renameCookbook(_ book: Cookbook, name: String) async -> Bool {
        guard let repository, !isSaving else {
            cookbookError = self.repository == nil ? SaveFailure.notConnected : SaveFailure.alreadySaving
            return false
        }
        let generation = connectionGeneration
        librarySync.wrote()
        isSaving = true
        cookbookError = nil
        defer { if generation == connectionGeneration { librarySync.wrote(); isSaving = false } }
        do {
            let saved = try await repository.renameCookbook(book.id, name: name)
            guard generation == connectionGeneration else { return false }
            cookbooks.removeAll { $0.id == saved.id }
            cookbooks.append(saved)
            cookbooks.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            return true
        } catch {
            guard generation == connectionGeneration else { return false }
            cookbookError = error.userFacingMessage
            return false
        }
    }

    func deleteCookbook(_ book: Cookbook) async -> Bool {
        guard let repository, !isSaving else {
            cookbookError = self.repository == nil ? SaveFailure.notConnected : SaveFailure.alreadySaving
            return false
        }
        let generation = connectionGeneration
        librarySync.wrote()
        isSaving = true
        cookbookError = nil
        defer { if generation == connectionGeneration { librarySync.wrote(); isSaving = false } }
        do {
            try await repository.deleteCookbook(book.id)
            guard generation == connectionGeneration else { return false }
            cookbooks.removeAll { $0.id == book.id }
            return true
        } catch {
            guard generation == connectionGeneration else { return false }
            cookbookError = error.userFacingMessage
            return false
        }
    }

    func moveRecipe(_ recipe: SavedFoodMeal, to book: Cookbook) async -> Bool {
        guard let repository, let id = recipe.serverID, !isSaving else {
            cookbookError = self.repository == nil ? SaveFailure.notConnected : SaveFailure.alreadySaving
            return false
        }
        let generation = connectionGeneration
        librarySync.wrote()
        isSaving = true
        cookbookError = nil
        defer { if generation == connectionGeneration { librarySync.wrote(); isSaving = false } }
        do {
            let moved = try await repository.moveRecipe(id, to: book.id)
            guard generation == connectionGeneration else { return false }
            if let index = savedMeals.firstIndex(where: { $0.serverID == id }) { savedMeals[index] = moved }
            await refreshCookbooks()
            return true
        } catch {
            guard generation == connectionGeneration else { return false }
            cookbookError = error.userFacingMessage
            return false
        }
    }

    func saveReusableMeal(_ savedMeal: SavedFoodMeal) async -> Bool {
        guard let repository else {
            errorMessage = SaveFailure.notConnected
            return false
        }
        guard !isSaving else {
            errorMessage = SaveFailure.alreadySaving
            return false
        }
        let generation = connectionGeneration
        librarySync.wrote()
        isSaving = true
        errorMessage = nil
        defer { if connectionGeneration == generation { librarySync.wrote(); isSaving = false } }
        do {
            let saved = try await repository.saveRecipe(savedMeal)
            guard connectionGeneration == generation else { return false }
            if let index = savedMeals.firstIndex(where: {
                $0.serverID == saved.serverID
            }) {
                savedMeals[index] = saved
            } else {
                savedMeals.append(saved)
            }
            savedMeals.sort {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            await refreshCookbooks()
            return true
        } catch {
            report(error, generation: generation)
            return false
        }
    }

    func removeReusableMeal(id: SavedFoodMeal.ID) {
        guard let repository,
              let serverID = savedMeals.first(where: { $0.id == id })?.serverID
        else { return }
        let generation = connectionGeneration
        librarySync.wrote()
        Task {
            defer { if connectionGeneration == generation { librarySync.wrote() } }
            do {
                try await repository.deleteRecipe(serverID)
                guard connectionGeneration == generation else { return }
                savedMeals.removeAll { $0.serverID == serverID }
                await refreshCookbooks()
            } catch {
                report(error, generation: generation)
            }
        }
    }

    /// Copies a recipe into the same numbered meal on every date chosen.
    ///
    /// One request for the whole set: the server applies them in a transaction,
    /// so a week of meal prep either lands or does not, rather than leaving the
    /// app to work out which days went through.
    /// What applying a planned day actually managed to write.
    ///
    /// Each slot is its own request, so a plan can half-succeed. Saying "done"
    /// over a day that took two of four meals would be a lie the user only
    /// discovers by counting.
    nonisolated struct PlanOutcome: Sendable {
        var applied: [String] = []
        var failed: [String] = []
        var errorMessage: String?

        var isCompleteSuccess: Bool { failed.isEmpty && errorMessage == nil }
    }

    /// Writes a planned day: each saved meal into its own numbered slot.
    ///
    /// One request per slot, because the endpoint copies one recipe into one
    /// meal number across dates — there is no operation that takes a whole
    /// day's plan at once, so the loop is the contract's shape, not a choice.
    func applyPlan(
        _ slots: [(meal: SavedFoodMeal, number: Int)],
        to date: Date
    ) async -> PlanOutcome {
        guard let repository, !isSaving else {
            return PlanOutcome(errorMessage: String(localized: "Not connected to Rytivo.", bundle: .app, locale: .app))
        }

        let generation = connectionGeneration
        let key = dateKey(for: date)
        let write = beginDayWrite([key])
        defer { finishDayWrite(write) }
        isSaving = true
        defer { if connectionGeneration == generation { isSaving = false } }

        var outcome = PlanOutcome()
        for slot in slots {
            guard connectionGeneration == generation else { return outcome }
            guard let serverID = slot.meal.serverID else {
                outcome.failed.append(slot.meal.name)
                continue
            }
            do {
                _ = try await repository.applyRecipe(
                    serverID,
                    toDates: [key],
                    mealNumber: slot.number
                )
                outcome.applied.append(slot.meal.name)
            } catch {
                outcome.failed.append(slot.meal.name)
                // The first failure's wording, not the last: later slots often
                // fail for the same reason and the first is the one that
                // explains it.
                if outcome.errorMessage == nil {
                    outcome.errorMessage = error.userFacingMessage
                }
            }
        }

        guard connectionGeneration == generation else { return outcome }
        // Read the day back rather than assuming what landed. Some slots may
        // have been written and some not, and the server knows which.
        finishDayWrite(write)
        _ = await loadDay(key, using: repository)
        guard connectionGeneration == generation else { return outcome }
        if !outcome.applied.isEmpty {
            RepbaseCelebrations.show(.mealLogged)
        }
        return outcome
    }

    func applyReusableMeal(
        _ savedMeal: SavedFoodMeal,
        to dates: [Date],
        mealNumber: Int
    ) {
        guard let repository, !isSaving,
              let serverID = savedMeal.serverID,
              mealNumber > 0,
              !dates.isEmpty
        else { return }

        let dateKeys = dates.map(dateKey(for:))
        let keys = Array(Set(dateKeys)).sorted()
        var snapshots: [String: (date: Date, total: NutritionAmount, mealCount: Int)] = [:]
        for (date, key) in zip(dates, dateKeys) {
            snapshots[key] = (
                Calendar.current.startOfDay(for: date),
                total(on: date),
                loggedMealCount(on: date)
            )
        }
        let generation = connectionGeneration
        let write = beginDayWrite(Set(keys))
        isSaving = true
        Task {
            defer { finishDayWrite(write) }
            defer { if connectionGeneration == generation { isSaving = false } }
            guard connectionGeneration == generation else { return }
            do {
                _ = try await repository.applyRecipe(
                    serverID,
                    toDates: keys,
                    mealNumber: mealNumber
                )
                guard connectionGeneration == generation else { return }
                finishDayWrite(write)
                // The reply names only the meals written into, and applying to
                // a day that had none also builds the ones before it. Each day
                // is re-read whole so the screens learn about those too.
                for key in keys {
                    guard connectionGeneration == generation else { return }
                    guard let meals = await loadDay(key, using: repository) else { continue }
                    guard connectionGeneration == generation else { return }
                    if let before = snapshots[key],
                       meals.indices.contains(mealNumber - 1) {
                        let appliedMeal = meals[mealNumber - 1]
                        latestMealLogEvent = MealLogEvent(
                            id: UUID(),
                            date: before.date,
                            mealID: appliedMeal.id,
                            before: before.total,
                            after: meals.reduce(.zero) { $0 + $1.totalNutrition },
                            beforeMealCount: before.mealCount,
                            afterMealCount: meals.filter { !$0.entries.isEmpty }.count,
                            shouldCelebrate: true
                        )
                    }
                }
                refreshRecentFoods()
            } catch {
                report(error, generation: generation)
            }
        }
    }

    // MARK: - Repeating a day

    /// Whether to offer repeating the previous day onto `date`.
    ///
    /// The day itself must be empty. The server refuses to copy onto a day
    /// that already has food rather than risk doubling it, so a button that
    /// could only fail is not worth showing.
    ///
    /// The day before is checked only when it happens to be loaded. Days
    /// arrive a calendar month at a time, so on the first of a month the day
    /// before is not in hand -- and hiding the button then would hide it on
    /// the very morning it is most useful. Not knowing is treated as "offer
    /// it" and the server gets the final say.
    func canCopyPreviousDay(onto date: Date) -> Bool {
        guard !hasLoggedFood(on: date) else { return false }
        guard let previous = Calendar.current.date(
            byAdding: .day, value: -1, to: date
        ) else { return false }

        guard let known = days[dateKey(for: previous)] else { return true }
        return known.contains { !$0.entries.isEmpty }
    }

    /// Copies the day before `date` onto it.
    ///
    /// For the person who eats much the same thing every day and would
    /// otherwise retype it each morning. The server does the copying and
    /// answers with the whole day, so this replaces the day rather than
    /// merging into it and there is no window where half of it has arrived.
    func copyPreviousDay(onto date: Date) {
        guard let repository, !isSaving else { return }
        let calendar = Calendar.current
        guard let previous = calendar.date(
            byAdding: .day, value: -1, to: date
        ) else { return }

        let key = dateKey(for: date)
        let sourceKey = dateKey(for: previous)
        let startOfDay = calendar.startOfDay(for: date)
        let before = total(on: date)
        let beforeMealCount = loggedMealCount(on: date)
        let generation = connectionGeneration
        let write = beginDayWrite([key])
        isSaving = true
        Task {
            defer { finishDayWrite(write) }
            defer { if connectionGeneration == generation { isSaving = false } }
            guard connectionGeneration == generation else { return }
            do {
                let meals = try await repository.copyDay(from: sourceKey, to: key)
                guard connectionGeneration == generation else { return }
                days[key] = meals
                // Announced the same way logging a meal by hand is, so the
                // day's progress animates instead of jumping.
                if let landed = meals.first(where: { !$0.entries.isEmpty }) {
                    latestMealLogEvent = MealLogEvent(
                        id: UUID(),
                        date: startOfDay,
                        mealID: landed.id,
                        before: before,
                        after: meals.reduce(.zero) { $0 + $1.totalNutrition },
                        beforeMealCount: beforeMealCount,
                        afterMealCount: meals.filter { !$0.entries.isEmpty }.count,
                        shouldCelebrate: true
                    )
                }
                refreshRecentFoods()
            } catch {
                report(error, generation: generation)
            }
        }
    }

    // MARK: - Goals

    func updateGoals(_ goals: NutritionGoals) async -> Bool {
        guard let repository else {
            errorMessage = SaveFailure.notConnected
            return false
        }
        guard !isSaving else {
            errorMessage = SaveFailure.alreadySaving
            return false
        }
        let generation = connectionGeneration
        isSaving = true
        errorMessage = nil
        defer { if connectionGeneration == generation { isSaving = false } }
        do {
            let saved = try await repository.saveGoals(goals)
            guard connectionGeneration == generation else { return false }
            self.goals = saved
            return true
        } catch {
            report(error, generation: generation)
            return false
        }
    }

    // MARK: - Keys

    func dateKey(for date: Date) -> String {
        let components = Calendar.current.dateComponents(
            [.year, .month, .day],
            from: date
        )
        return String(
            format: "%04d-%02d-%02d",
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0
        )
    }

    // MARK: - Plumbing

    /// Sends one change, then folds the server's answer into the day it belongs
    /// to. The screens never show a number the server has not confirmed, which
    /// is what keeps a failed write from leaving a total nobody can explain.
    private func perform<Result>(
        on date: Date,
        _ send: @escaping (FoodAPIRepository) async throws -> Result,
        merge: @escaping (inout [FoodMeal], Result) -> Void,
        onSuccess: (() -> Void)? = nil
    ) {
        guard let repository, !isSaving else { return }
        let key = dateKey(for: date)
        let generation = connectionGeneration
        let write = beginDayWrite([key])
        isSaving = true
        Task {
            defer { finishDayWrite(write) }
            defer { if connectionGeneration == generation { isSaving = false } }
            guard connectionGeneration == generation else { return }
            do {
                let result = try await send(repository)
                guard connectionGeneration == generation else { return }
                var meals = days[key] ?? []
                merge(&meals, result)
                days[key] = meals
                onSuccess?()
            } catch {
                report(error, generation: generation)
            }
        }
    }

    private func mealServerID(_ id: FoodMeal.ID, on date: Date) -> Int? {
        days[dateKey(for: date)]?.first(where: { $0.id == id })?.serverID
    }

    private static func replace(_ meal: FoodMeal, in meals: inout [FoodMeal]) {
        guard let index = meals.firstIndex(where: { $0.serverID == meal.serverID })
        else { return }
        meals[index] = meal
    }

    /// Re-read the saved meals, without the four other requests connect makes.
    ///
    /// Saving somebody else's meal from a post adds a row this store holds
    /// but did not write, so there has to be something to call that is not
    /// the whole first-load.
    func reloadSavedMeals(destination: Int? = nil) async {
        // Supersede a pre-save read even when the picker was loading this
        // same cookbook. Its result could otherwise hide the new recipe.
        librarySync.wrote()
        lastCookbooksRefresh = nil
        recipeRefreshDates = [:]
        let selection = destination ?? activeCookbookID
        await reloadCookbookLibrary(cookbookID: selection, afterWrite: true)
    }

    private func refreshRecentFoods() {

        guard let repository else { return }
        let generation = connectionGeneration
        Task {
            let recent = try? await repository.recentFoods()
            guard connectionGeneration == generation, let recent else { return }
            recentFoods = recent
        }
    }

    private func report(_ error: Error, generation: UUID) {
        guard connectionGeneration == generation else { return }
        errorMessage = error.userFacingMessage
    }
}

extension FoodTrackingStore {
    /// Sample data for previews. Nothing here has a server id, because none of
    /// it came from one.
    static var preview: FoodTrackingStore {
        let store = FoodTrackingStore()
        let today = Date()

        // Individual ingredients rather than combined dishes, so the breakdown
        // demonstrates foods being categorized by what they actually are.
        let breakfast = FoodMeal(name: "Meal 1", entries: [
            FoodEntry(
                name: "Greek yogurt",
                nutritionPerServing: NutritionAmount(
                    calories: 120, proteinGrams: 20, carbohydrateGrams: 9, fatGrams: 0
                )
            ),
            FoodEntry(
                name: "Blueberries",
                nutritionPerServing: NutritionAmount(
                    calories: 85, proteinGrams: 1, carbohydrateGrams: 21, fatGrams: 0
                )
            )
        ])
        let lunch = FoodMeal(name: "Meal 2", entries: [
            FoodEntry(
                name: "Grilled chicken breast",
                nutritionPerServing: NutritionAmount(
                    calories: 280, proteinGrams: 52, carbohydrateGrams: 0, fatGrams: 6
                )
            ),
            FoodEntry(
                name: "White rice",
                nutritionPerServing: NutritionAmount(
                    calories: 330, proteinGrams: 6, carbohydrateGrams: 72, fatGrams: 4
                )
            )
        ])
        let snack = FoodMeal(name: "Meal 3", entries: [
            FoodEntry(
                name: "Almonds",
                nutritionPerServing: NutritionAmount(
                    calories: 160, proteinGrams: 6, carbohydrateGrams: 6, fatGrams: 14
                )
            )
        ])

        store.days[store.dateKey(for: today)] = [
            breakfast, lunch, snack, FoodMeal(name: "Meal 4")
        ]
        store.savedMeals = [
            SavedFoodMeal(
                name: "Chicken rice bowl",
                ingredients: [
                    FoodEntry(
                        name: "Chicken breast",
                        nutritionPerServing: NutritionAmount(
                            calories: 280, proteinGrams: 52,
                            carbohydrateGrams: 0, fatGrams: 6
                        )
                    ),
                    FoodEntry(
                        name: "Rice and vegetables",
                        nutritionPerServing: NutritionAmount(
                            calories: 330, proteinGrams: 6,
                            carbohydrateGrams: 72, fatGrams: 4
                        )
                    )
                ],
                // Written out, because a sample library where nothing has a
                // recipe cannot show what a saved recipe looks like -- and
                // the preview flag that reaches this editor is the same one
                // that swaps the real library for this, so it is the only
                // saved recipe a screenshot can ever reach.
                cookingInstructions: """
                    1. Poach the chicken for 15 minutes, then shred it.
                    2. Rice on first — it takes the longest.
                    3. Toss the vegetables in the pan the chicken came out of.
                    """
            ),
            // Deliberately without one. The list says which saved meals carry
            // a method, and a library where every meal has a recipe cannot
            // show that: one row reading "· recipe" proves nothing unless
            // there is a row beside it that does not.
            SavedFoodMeal(
                name: "Yoghurt bowl",
                ingredients: [
                    FoodEntry(
                        name: "Greek yoghurt",
                        nutritionPerServing: NutritionAmount(
                            calories: 130, proteinGrams: 22,
                            carbohydrateGrams: 8, fatGrams: 1
                        )
                    ),
                    FoodEntry(
                        name: "Mixed berries",
                        nutritionPerServing: NutritionAmount(
                            calories: 70, proteinGrams: 1,
                            carbohydrateGrams: 17, fatGrams: 0
                        )
                    )
                ]
            )
        ]
        for index in store.savedMeals.indices { store.savedMeals[index].cookbookID = 1 }
        store.cookbooks = [
            Cookbook(id: 1, name: "Weeknight favorites", recipeCount: 2, capacity: 20),
            Cookbook(id: 2, name: "Breakfast ideas", recipeCount: 0, capacity: 20),
            Cookbook(id: 3, name: "Sunday meal prep", recipeCount: 20, capacity: 20)
        ]
        store.recentFoods = breakfast.entries + lunch.entries + snack.entries
        return store
    }
    /// Foods from the public catalogue, through Repbase.
    ///
    /// Unavailable is distinct from no matches; recents/manual entry remain
    /// usable. Discard results belonging to an earlier account connection.
    func searchCatalogue(_ query: String) async throws -> [FoodCatalogueCandidate] {
        guard isConnected, let catalogue else { throw URLError(.notConnectedToInternet) }
        let generation = connectionGeneration
        do {
            let results = try await catalogue.search(query)
            guard generation == connectionGeneration, !Task.isCancelled else { throw CancellationError() }
            return results
        } catch {
            // Failed requests can finish after sign-out too. Do not show the
            // previous account's failure in the next account's picker.
            guard generation == connectionGeneration, !Task.isCancelled else { throw CancellationError() }
            throw error
        }
    }

    /// Discovery never supplies guessed calories/macros or a guessed portion.
    /// Resolve the chosen identity against complete product details first.
    func catalogueDetails(for candidate: FoodCatalogueCandidate) async throws -> FoodDatabaseResult? {
        guard isConnected, let catalogue else { throw URLError(.notConnectedToInternet) }
        let generation = connectionGeneration
        do {
            let result = try await catalogue.details(for: candidate)
            guard generation == connectionGeneration, !Task.isCancelled else { throw CancellationError() }
            return result
        } catch {
            guard generation == connectionGeneration, !Task.isCancelled else { throw CancellationError() }
            throw error
        }
    }
}
